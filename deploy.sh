#!/usr/bin/env bash
# =============================================================================
# deploy.sh
#   Tailscale 节点（Peer Relay / 自建 DERP）交互式一键部署
#
#   适用系统：Debian 12 / 13，Ubuntu 22.04 / 24.04 / 26.04，AlmaLinux 9 / 10；amd64 / arm64；systemd
#   运行方式：以 root 身份在交互式 SSH 终端中执行
#       bash deploy.sh               交互式部署（再次运行即重新部署）
#       bash deploy.sh --self-test   只在临时目录生成配置并自检，不修改系统
#       bash deploy.sh --help
#
#   默认开启 TCP BBR（不询问；内核不支持时跳过，不影响部署）。
#
#   原则：不升级系统；不修改 SSH 配置（系统加固请用 server-hardening）；
#         本机 UFW / firewalld 已启用时只放行所部署组件的端口；所有密钥只写入本机与导出目录。
# =============================================================================

SCRIPT_DIR="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd -P)"
LOCK_FILE=/run/lock/tailscale-deploy.lock
# 本机防火墙规则的标识，重新部署时按它删除后重新添加：
# UFW 规则的注释为「tailscale-deploy:组件」，firewalld 的服务名称为「tailscale-deploy-组件」
FW_TAG=tailscale-deploy
OS_SUPPORTED='Debian 12 / 13，Ubuntu 22.04 / 24.04 / 26.04，AlmaLinux 9 / 10'
TS_MIN_RELAY=1.86.0
# 导出目录为 /root/<项目名称>；目录内的标记文件表示由本脚本创建，重新部署时可以覆盖
EXPORT_MARK=.deploy-export

# ---------------------------------------------------------------- 全局状态 ----
WORK=""; HELPER=""
POLICY_ACTIVE=0; POLICY_HAD=0
PHASE='初始化'
FW_LINES=(); CLAIMED=(); FW_COMP=""; FW_OPENED=()
APT_OPTS=(-o DPkg::Lock::Timeout=600 -o Acquire::Retries=3 -o Acquire::http::Timeout=30 -o Acquire::https::Timeout=30)
PKG_UPDATED=0
PKG=apt; ARCH=""; OS_ID=""; CODENAME=""; OS_NAME=""; SERVER_IP=""
PROJECT=""; EXPORT_ROOT=""
CURRENT_HOST=""; NEW_HOST=""; CHANGE_HOST=0; PRESERVE_CLOUD=0
WANT_DERP=0
DONE_TS=0; DONE_DERP=0; EXPORTED=0
OFF_TS=(); OFF_GO=()

# Tailscale
TS_SRC=""; TS_LOCAL=""; TS_VER_HINT=""; TS_INSTALLED_VER=""; TS_TARGET_VER=""
TS_DEB=""; TS_DEB_VER=""; TS_DEB_SHA=""
TS_PORT=41641; TS_LOGIN=url; TS_AUTHKEY=""; TS_HOSTNAME=""
TS_ACCEPT_DNS=0; TS_SSH=0; TS_IP4=""
TS_TAG=tag:relay; TS_TAGGED=0; TS_OWNER=""
RELAY_ENABLE=0; RELAY_PORT=0; RELAY_STATIC=0

# DERP
GO_SRC=""; GO_LOCAL=""; GO_BASE=""; GO_BIN=""; KEEP_GO=0
GOPROXY_URL=""; GO_SUMDB=sum.golang.org; DERP_PORT=0; STUN_PORT=0; DERP_CERT_DAYS=3650
DERP_REGION_ID=0; DERP_REGION_CODE=""; DERP_REGION_NAME=""; DERP_OMIT=0; DERP_IPV6=none
DERP_CERTNAME=""; DERP_USER=derper

# TCP BBR（部署时默认开启）
BBR_DESC=""

# ----------------------------------------------------------------- 输出交互 ----
# 输出风格：[信息] 蓝、[完成] 绿、[注意] 黄、[错误] 红；「==> 标题」为步骤；「? 」开头为需要输入
RED=$'\033[0;31m'; GREEN=$'\033[0;32m'; YELLOW=$'\033[1;33m'
BLUE=$'\033[0;34m'; BOLD=$'\033[1m'; NC=$'\033[0m'
LINE='------------------------------------------------------------'
banner() { printf '\n%s%s==\n   %s\n%s==%s\n' "$BOLD" "${LINE//-/=}" "$*" "${LINE//-/=}" "$NC"; }
step()  { printf '\n%s==> %s%s\n' "$BLUE$BOLD" "$*" "$NC"; }
sub()   { printf '\n  %s：\n' "$*"; }
# hint 文本：步骤内的说明（缩进两格，不带标签）
hint()  { printf '  %s\n' "$*"; }
note()  { printf '%s %s\n' "${BLUE}[信息]${NC}" "$*"; }
# 摘要框：frame_open 标题 [颜色]、frame_close [颜色]
frame_open()  { printf '\n%s==================== %s ====================%s\n' "${2:-$BOLD}" "$1" "$NC"; }
frame_close() { printf '%s==================================================%s\n' "${1:-$BOLD}" "$NC"; }
# recommend 第一行 [后续行...]：显示推荐的默认设置
recommend() {
    local l
    printf '%s %s\n' "${BLUE}[推荐]${NC}" "$1"; shift
    for l in "$@"; do printf '       %s\n' "$l"; done
}
ok()    { printf '%s %s\n' "${GREEN}[完成]${NC}" "$*"; }
warn()  { printf '%s %s\n' "${YELLOW}[注意]${NC}" "$*" >&2; }
die()   { printf '%s %s\n' "${RED}[错误]${NC}" "$*" >&2; exit 1; }

# 读取一行输入，提示以「? 」开头
read_q() {
    local __dest=$1 __prompt=$2 __hidden=${3-}
    if [[ $__hidden == hidden ]]; then
        IFS= read -r -s -p "$BOLD?$NC ${__prompt}" "$__dest" || die '输入已中断。'
        printf '\n'
    else
        IFS= read -r -p "$BOLD?$NC ${__prompt}" "$__dest" || die '输入已中断。'
    fi
}

ask() {
    local __dest=$1 __prompt=$2 __default=${3-} __reply
    if [[ -n $__default ]]; then
        read_q __reply "$__prompt [默认: $__default]: "
    else
        read_q __reply "$__prompt: "
    fi
    printf -v "$__dest" '%s' "${__reply:-$__default}"
}

ask_hidden() {
    local __dest=$1 __prompt=$2 __reply
    read_q __reply "$__prompt: " hidden
    printf -v "$__dest" '%s' "$__reply"
}

yesno() {
    local __prompt=$1 __default=${2:-n} __reply
    while :; do
        if [[ $__default == y ]]; then
            read_q __reply "$__prompt [Y/n]: "
        else
            read_q __reply "$__prompt [y/N]: "
        fi
        case ${__reply:-$__default} in
            y|Y|yes|YES|是) return 0 ;;
            n|N|no|NO|否) return 1 ;;
            *) warn '请输入 y 或 n' ;;
        esac
    done
}

ask_int() {
    local __dest=$1 __prompt=$2 __default=$3 __min=$4 __max=$5 __value
    while :; do
        ask __value "$__prompt" "$__default"
        if [[ $__value =~ ^[0-9]{1,8}$ ]] && (( 10#$__value >= __min && 10#$__value <= __max )); then
            printf -v "$__dest" '%s' "$((10#$__value))"
            return 0
        fi
        warn "请输入 ${__min}～${__max} 之间的整数。"
    done
}

# choose_key 变量名 标题 默认键 键1 说明1 键2 说明2 ...
choose_key() {
    local __dest=$1 __title=$2 __defkey=$3; shift 3
    local -a __keys=() __labels=()
    local __i __def=1 __n
    while (( $# >= 2 )); do __keys+=("$1"); __labels+=("$2"); shift 2; done
    printf '  %s\n' "$__title"
    for __i in "${!__keys[@]}"; do
        printf '    %d) %s\n' "$((__i + 1))" "${__labels[__i]}"
        if [[ ${__keys[__i]} == "$__defkey" ]]; then __def=$((__i + 1)); fi
    done
    ask_int __n '请选择' "$__def" 1 "${#__keys[@]}"
    printf -v "$__dest" '%s' "${__keys[__n - 1]}"
}

# pick_file 变量名 标题 文件...
pick_file() {
    local __dest=$1 __title=$2; shift 2
    local -a __files=("$@")
    local __i __n
    if (( ${#__files[@]} == 1 )); then
        printf -v "$__dest" '%s' "${__files[0]}"
        note "使用：${__files[0]##*/}"
        return 0
    fi
    printf '  %s\n' "$__title"
    for __i in "${!__files[@]}"; do printf '    %d) %s\n' "$((__i + 1))" "${__files[__i]##*/}"; done
    ask_int __n '请选择（默认最新）' "${#__files[@]}" 1 "${#__files[@]}"
    printf -v "$__dest" '%s' "${__files[__n - 1]}"
}

tf() { if (( $1 )); then printf 'true'; else printf 'false'; fi; }
yn() { if (( $1 )); then printf '是'; else printf '否'; fi; }
ver_ge() { [[ "$(printf '%s\n%s\n' "$2" "$1" | sort -V | head -n 1)" == "$2" ]]; }

# ------------------------------------------------------------ 端口与放行清单 ----
# fw_add 协议 端口 必须|建议 用途：记入放行清单（所属组件取自 FW_COMP）
fw_add() { FW_LINES+=("$1|$2|$3|$4|$FW_COMP"); }

port_claimed() {
    local key="$1:$2" k
    for k in "${CLAIMED[@]}"; do
        if [[ $k == "$key" ]]; then return 0; fi
    done
    return 1
}

# port_busy 协议 端口：本机是否已有其他程序监听该端口
# （本脚本部署的 derper / tailscaled 除外：重新部署时会重启它们）
port_busy() {
    local flag=t out
    if [[ $1 == UDP ]]; then flag=u; fi
    out=$(ss -H -ln${flag}p "sport = :$2" 2>/dev/null || true)
    [[ -n $out && $out != *'"derper"'* && $out != *'"tailscaled"'* ]]
}

# ask_port 变量名 用途 默认值 协议 范围(open|suggest)
ask_port() {
    local __dest=$1 __label=$2 __default=$3 __proto=$4 __scope=$5
    local __hint __v
    case $__scope in
        open)    __hint="${__proto}，需在服务商云防火墙 / 安全组放行" ;;
        suggest) __hint="${__proto}，建议在服务商云防火墙 / 安全组放行" ;;
        *) die '内部错误：未知的端口类型。' ;;
    esac
    while :; do
        ask_int __v "$__label（$__hint）" "$__default" 1 65535
        if port_claimed "$__proto" "$__v"; then
            warn "${__proto} ${__v} 已分配给其他服务。"
            continue
        fi
        if port_busy "$__proto" "$__v"; then
            warn "${__proto} ${__v} 已被本机其他程序占用。"
            continue
        fi
        CLAIMED+=("$__proto:$__v")
        if [[ $__scope == open ]]; then
            fw_add "$__proto" "$__v" '必须' "$__label"
        else
            fw_add "$__proto" "$__v" '建议' "$__label"
        fi
        break
    done
    printf -v "$__dest" '%s' "$__v"
}

firewall_text() {
    local l proto port need purpose comp udp=0
    printf '  服务商云防火墙 / 安全组需放行的入站规则：\n'
    printf '  协议   端口    要求 / 用途\n'
    if (( ${#FW_LINES[@]} == 0 )); then
        printf '  （无）\n'
    fi
    for l in "${FW_LINES[@]}"; do
        IFS='|' read -r proto port need purpose comp <<<"$l"
        printf '  %-6s %-7s %s：%s\n' "$proto" "$port" "$need" "$purpose"
        if [[ $proto == UDP ]]; then udp=1; fi
    done
    if (( WANT_DERP )); then
        printf '  %-6s %-7s %s\n' 'ICMP' '-' '必须：DERP 需要（入站与出站）'
    fi
    if (( WANT_DERP )) && [[ $DERP_IPV6 != none ]]; then
        printf '  DERP 的端口与 ICMP 需同时放行 IPv6（%s）。\n' "$DERP_IPV6"
    fi
    if (( udp )); then printf '  UDP 端口的放行规则须选择 UDP 协议。\n'; fi
}

detect_local_firewall() {
    local kind
    kind=$(fw_active)
    if [[ -n $kind ]]; then
        note "本机 $kind 已启用：各组件部署完成后，自动放行上表中的 TCP / UDP 端口"
    elif systemctl is-active --quiet nftables.service 2>/dev/null; then
        warn '本机防火墙 nftables 正在运行，请确认上述端口已放行（本脚本只自动处理 UFW 与 firewalld）。'
    fi
    return 0
}

# 正在运行的本机防火墙：输出 UFW 或 firewalld，都没有启用时输出为空
fw_active() {
    if command -v ufw >/dev/null 2>&1 && [[ $(ufw status 2>/dev/null || true) == 'Status: active'* ]]; then
        printf 'UFW'
    elif command -v firewall-cmd >/dev/null 2>&1 && firewall-cmd --state >/dev/null 2>&1; then
        printf 'firewalld'
    fi
}

# fw_ports 组件(ts|derp)：该组件需要放行的端口（端口/协议，UFW 与 firewalld 写法相同）
fw_ports() {
    local l proto port need purpose comp
    for l in "${FW_LINES[@]}"; do
        IFS='|' read -r proto port need purpose comp <<<"$l"
        if [[ $comp == "$1" ]]; then printf '%s/%s\n' "$port" "${proto,,}"; fi
    done
}

# fw_remove_ours UFW|firewalld 组件：删除本脚本为该组件添加的规则
fw_remove_ours() {
    local rule svc="$FW_TAG-$2"
    if [[ $1 == UFW ]]; then
        while read -r rule; do
            ufw delete allow "$rule" >/dev/null 2>&1 || true
        done < <(ufw show added 2>/dev/null | sed -nE "s/^ufw allow ([0-9]+\/(tcp|udp)) comment '${FW_TAG}:$2'$/\1/p")
    elif [[ " $(firewall-cmd --permanent --get-services 2>/dev/null || true) " == *" $svc "* ]]; then
        firewall-cmd --permanent --remove-service="$svc" >/dev/null 2>&1 || true
        firewall-cmd --permanent --delete-service="$svc" >/dev/null 2>&1 || true
    fi
}

# setup_firewall 组件：本机防火墙已启用时放行该组件的端口；先删除该组件已有的规则，只保留本次的端口
# firewalld：每个组件建立一个服务（包含所需端口），加入默认区域
setup_firewall() {
    local p t="" proto kind svc="$FW_TAG-$1"
    kind=$(fw_active)
    if [[ -z $kind ]]; then return 0; fi
    fw_remove_ours "$kind" "$1"
    if [[ $kind == firewalld ]]; then firewall-cmd --permanent --new-service="$svc" >/dev/null; fi
    while read -r p; do
        [[ -n $p ]] || continue
        if [[ $kind == UFW ]]; then
            ufw allow "$p" comment "$FW_TAG:$1" >/dev/null
        else
            firewall-cmd --permanent --service="$svc" --add-port="$p" >/dev/null
        fi
        proto=${p#*/}
        FW_OPENED+=("${proto^^} ${p%/*}")
        t+="${t:+、}${proto^^} ${p%/*}"
    done < <(fw_ports "$1")
    if [[ $kind == firewalld ]]; then
        firewall-cmd --permanent --add-service="$svc" >/dev/null
        firewall-cmd --reload >/dev/null
    fi
    if [[ -n $t ]]; then ok "本机 $kind 已放行：$t"; fi
}

# ------------------------------------------------------------------ 清理 ----
restore_policy() {
    if (( POLICY_ACTIVE )); then
        rm -f /usr/sbin/policy-rc.d || return 1
        if (( POLICY_HAD )); then cp -a "$WORK/policy-rc.d.saved" /usr/sbin/policy-rc.d || return 1; fi
        POLICY_ACTIVE=0
    fi
    return 0
}

on_exit() {
    local status=$?
    trap - ERR
    set +e
    if ! restore_policy; then
        printf '\n%s 临时服务启动策略未恢复，已保留工作目录：%s\n' "${RED}[错误]${NC}" "$WORK" >&2
        printf '请用其中的 policy-rc.d.saved 恢复 /usr/sbin/policy-rc.d（备份文件不存在时，直接删除 policy-rc.d）。\n' >&2
        exit "$status"
    fi
    if (( status != 0 && EXPORTED )); then
        note "已完成组件的导出文件：$EXPORT_ROOT（未完成的组件见 部署摘要.txt）"
    fi
    if [[ -n $WORK && -d $WORK ]]; then rm -rf -- "$WORK"; fi
    exit "$status"
}

fail_trap() {
    printf '%s 阶段「%s」在脚本第 %s 行出错（状态码 %s）。\n' "${RED}[错误]${NC}" "$PHASE" "$2" "$1" >&2
    printf '（为避免泄露密钥，不显示出错命令；请查看上方输出。）\n' >&2
    exit "$1"
}

# --------------------------------------------------------------- 软件包 ----
# --whatprovides：AlmaLinux 默认安装的 curl-minimal、coreutils-single 也算已安装
pkg_installed() {
    if [[ $PKG == dnf ]]; then
        rpm -q --whatprovides "$1" >/dev/null 2>&1
    else
        [[ $(dpkg-query -W -f='${Status}' "$1" 2>/dev/null || true) == 'install ok installed' ]]
    fi
}

# 系统自动更新（apt-daily / unattended-upgrades）或其他 apt/dpkg 进程是否在运行
# （unattended-upgrades 由 apt-daily-upgrade.service 运行；不按进程名 unattended-upgr 判断，
#   因为常驻的 unattended-upgrade-shutdown 进程也叫这个名字，会导致一直等待）
apt_busy() {
    local u s
    for u in apt-daily.service apt-daily-upgrade.service; do
        s=$(systemctl show -p ActiveState --value "$u" 2>/dev/null || true)
        case $s in active|activating|deactivating|reloading) return 0 ;; esac
    done
    if command -v pgrep >/dev/null 2>&1 && pgrep -x 'apt|apt-get|dpkg' >/dev/null 2>&1; then
        return 0
    fi
    return 1
}

wait_apt_idle() {
    local waited=0
    if ! apt_busy; then return 0; fi
    warn '系统自动更新（apt-daily / unattended-upgrades）或其他 apt 进程正在运行，等待结束。'
    while apt_busy; do
        sleep 10
        waited=$((waited + 10))
        if (( waited % 60 == 0 )); then note "已等待 $((waited / 60)) 分钟"; fi
        if (( waited % 900 == 0 )) && ! yesno '继续等待？' y; then return 1; fi
    done
    ok '其他 apt 进程已结束'
}

# apt 输出过滤：显示下载、安装与错误行；
# 下载超过 5 秒时，按 APT::Status-Fd 的 dlstatus 每 10% 或每 15 秒显示一次进度。
apt_filter() {
    local kind=$1 line st pct last=-1 t0=$SECONDS tl=$SECONDS
    local pat='^(Get:|Err:|E:|W:|Unpacking |Setting up |Processing triggers |dpkg: |Errors were )'
    if [[ $kind == update ]]; then pat='^(Err:|E:|W:)'; fi
    while IFS= read -r line || [[ -n $line ]]; do
        if [[ $line == *dlstatus:* ]]; then
            st=${line#*dlstatus:}
            line=${line%%dlstatus:*}
            pct=${st#*:}
            pct=${pct%%[.:]*}
            if [[ $pct =~ ^[0-9]+$ ]] && (( SECONDS - t0 >= 5 )) \
                && (( pct >= last + 10 || (SECONDS - tl >= 15 && pct < 100) || (pct == 100 && last >= 0 && last < 100) )); then
                printf '    下载进度 %s%%，已用 %s 秒\n' "$pct" "$((SECONDS - t0))"
                last=$pct
                tl=$SECONDS
            fi
            [[ -n $line ]] || continue
        fi
        if [[ $line =~ $pat ]]; then printf '    %s\n' "$line"; fi
    done
}

# run_apt update|install apt-get参数...：实时显示 apt 的下载进度、安装与错误输出
run_apt() {
    local kind=$1 rc
    shift
    if DEBIAN_FRONTEND=noninteractive NEEDRESTART_MODE=l apt-get "${APT_OPTS[@]}" -o APT::Status-Fd=3 "$@" \
        </dev/null 2>&1 3>&1 | tee "$WORK/apt.log" | apt_filter "$kind"; then
        rc=0
    else
        rc=${PIPESTATUS[0]}
    fi
    return "$rc"
}

# 更新软件包索引（不升级系统）；force：已更新过时也重新更新
pkg_update() {
    if (( PKG_UPDATED )) && [[ ${1-} != force ]]; then return 0; fi
    if [[ $PKG == dnf ]]; then
        note '更新软件源（dnf makecache）'
        dnf -q -y makecache </dev/null || return 1
    else
        wait_apt_idle || return 1
        note '更新软件源（apt-get update）'
        run_apt update update --error-on=any || return 1
    fi
    PKG_UPDATED=1
}

# 安装期间临时阻止软件包脚本自动启动/重启服务，结束后恢复。
policy_guard_on() {
    POLICY_HAD=0
    if [[ -e /usr/sbin/policy-rc.d || -L /usr/sbin/policy-rc.d ]]; then
        cp -a /usr/sbin/policy-rc.d "$WORK/policy-rc.d.saved" || return 1
        POLICY_HAD=1
    fi
    POLICY_ACTIVE=1
    printf '#!/bin/sh\n# deploy.sh temporary guard, restored on exit.\nexit 101\n' > "$WORK/policy-rc.d.new" || return 1
    chmod 755 "$WORK/policy-rc.d.new" || return 1
    rm -f /usr/sbin/policy-rc.d || return 1
    cp -p "$WORK/policy-rc.d.new" /usr/sbin/policy-rc.d
}

pkg_install() {
    local rc=0
    pkg_update || return 1
    if [[ $PKG == dnf ]]; then
        dnf -y --setopt=install_weak_deps=False install "$@" </dev/null
        return
    fi
    wait_apt_idle || return 1
    policy_guard_on || { restore_policy; return 1; }
    run_apt install -o Dpkg::Options::=--force-confdef -o Dpkg::Options::=--force-confold \
        install -y --no-install-recommends "$@" || rc=$?
    restore_policy || return 1
    return "$rc"
}

# 按系统的 SELinux 策略设置文件标签（AlmaLinux 默认启用 SELinux；没有 SELinux 的系统跳过）
fix_labels() {
    if command -v restorecon >/dev/null 2>&1; then
        restorecon -RF "$@" || warn 'SELinux 标签设置失败。'
    fi
}

# -------------------------------------------------------------- 下载与校验 ----
fetch() {
    local url=$1 out=$2 mode=${3-}
    # 60 秒内平均速度低于 1 KB/s 视为卡住，中止后重试
    local -a opts=(-fL --retry 3 --retry-delay 2 --connect-timeout 15 --max-time 3600
                   --speed-limit 1024 --speed-time 60
                   --proto '=https' --proto-redir '=https' -A 'deploy.sh' -o "$out")
    if [[ $mode == quiet ]]; then opts+=(-sS); else opts+=(--progress-bar); fi
    curl "${opts[@]}" "$url"
}

# fetch_big URL 输出文件：显示进度条，失败后询问是否重试
fetch_big() {
    local url=$1 out=$2
    while ! fetch "$url" "$out"; do
        warn "下载失败：$url"
        if ! yesno '重试？' y; then return 1; fi
    done
}

verify_sha256() {
    local file=$1 want=${2,,} got
    [[ $want =~ ^[0-9a-f]{64}$ ]] || die "缺少有效的 SHA256：${file##*/}"
    got=$(sha256sum -- "$file" | awk '{print $1}')
    [[ $got == "$want" ]] || die "SHA256 校验失败：${file##*/}（文件可能被篡改或下载不完整）"
    ok "SHA256 校验通过：${file##*/}"
}

ensure_system_user() {
    if getent passwd "$1" >/dev/null; then return 0; fi
    if getent group "$1" >/dev/null; then
        useradd --system --gid "$1" --no-create-home --home-dir /nonexistent --shell /usr/sbin/nologin "$1"
    else
        useradd --system --user-group --no-create-home --home-dir /nonexistent --shell /usr/sbin/nologin "$1"
    fi
}

cap_lines() {
    local p
    for p in "$@"; do
        if (( p < 1024 )); then
            printf 'CapabilityBoundingSet=CAP_NET_BIND_SERVICE\nAmbientCapabilities=CAP_NET_BIND_SERVICE\n'
            return 0
        fi
    done
    printf 'CapabilityBoundingSet=\nAmbientCapabilities=\n'
}

# -------------------------------------------------------- 内嵌 Python 工具 ----
py() { python3 "$HELPER" "$@"; }

make_helper() {
    HELPER="$WORK/helper.py"
    cat > "$HELPER" <<'PY'
import sys, re, json, tarfile, pathlib, ipaddress, hashlib, base64, shutil

P = pathlib.Path
MAX_FILE = 512 * 1024 * 1024
MAX_TOTAL = 3 * 1024 * 1024 * 1024


def fail(msg):
    sys.stderr.write(msg + '\n')
    sys.exit(1)


def q(v):
    return json.dumps(str(v), ensure_ascii=False)


def flag(c, k):
    return str(c.get(k, '0')).strip().lower() in ('1', 'true', 'yes')


def read_fields():
    raw = sys.stdin.buffer.read().decode('utf-8')
    parts = raw.split('\0')
    if parts and parts[-1] == '':
        parts.pop()
    if len(parts) % 2:
        fail('内部字段流不完整')
    return dict(zip(parts[::2], parts[1::2]))


def public_v4(s):
    try:
        a = ipaddress.ip_address(s.strip())
    except ValueError:
        return False
    return a.version == 4 and a.is_global and not a.is_multicast


def clean_name(name):
    while name.startswith('./'):
        name = name[2:]
    if name in ('', '.'):
        return None
    p = pathlib.PurePosixPath(name)
    if p.is_absolute() or '..' in p.parts or '\\' in name:
        fail('安装包中包含不安全的路径：' + name)
    return str(p)


def write_text(path, text):
    P(path).write_bytes(text.encode('utf-8'))


# ---------- 解压：只取指定文件 ----------
def extract_files(archive, dest, specs):
    wanted = {}
    for s in specs:
        member, sep, out = s.partition('=')
        if not sep or not out or '/' in out:
            fail('内部参数错误')
        wanted[member] = out
    dest = P(dest)
    dest.mkdir(parents=True, exist_ok=True)
    found, total = set(), 0
    with tarfile.open(archive, 'r|*') as tf:
        for count, m in enumerate(tf, 1):
            if count > 50000:
                fail('安装包条目数量异常')
            name = clean_name(m.name)
            if name is None:
                continue
            total += max(m.size, 0)
            if m.size > MAX_FILE or total > MAX_TOTAL:
                fail('安装包解压尺寸异常')
            if name not in wanted:
                continue
            if not m.isfile():
                fail('目标不是普通文件：' + name)
            if name in found:
                fail('安装包含重复条目：' + name)
            src = tf.extractfile(m)
            if src is None:
                fail('读取失败：' + name)
            out = dest / wanted[name]
            with src, out.open('xb') as fh:
                shutil.copyfileobj(src, fh, 1 << 20)
            out.chmod(0o644 if out.suffix in ('.service', '.defaults') else 0o755)
            found.add(name)
    missing = [k for k in wanted if k not in found]
    if missing:
        fail('安装包中缺少：' + ', '.join(missing))


# ---------- 解压：完整目录树（Go），跳过链接与特殊文件 ----------
def extract_tree(archive, dest, top):
    dest = P(dest)
    dest.mkdir(parents=True, exist_ok=True)
    total, count = 0, 0
    with tarfile.open(archive, 'r:*') as tf:
        members = []
        for m in tf:
            count += 1
            if count > 100000:
                fail('安装包条目数量异常')
            name = clean_name(m.name)
            if name is None:
                continue
            if name != top and not name.startswith(top + '/'):
                fail('安装包目录结构异常：' + name)
            if not (m.isfile() or m.isdir()):
                continue
            total += max(m.size, 0)
            if m.size > MAX_FILE or total > MAX_TOTAL:
                fail('安装包解压尺寸异常')
            members.append((name, m))
        for name, m in members:
            out = dest / name
            if m.isdir():
                out.mkdir(parents=True, exist_ok=True)
                continue
            out.parent.mkdir(parents=True, exist_ok=True)
            src = tf.extractfile(m)
            if src is None:
                fail('读取失败：' + name)
            with src, out.open('xb') as fh:
                shutil.copyfileobj(src, fh, 1 << 20)
            out.chmod(0o755 if m.mode & 0o111 else 0o644)


def elf_arch(path, arch):
    machine = {'amd64': 62, 'arm64': 183}[arch]
    with open(path, 'rb') as f:
        h = f.read(20)
    if len(h) != 20 or h[:6] != b'\x7fELF\x02\x01' or int.from_bytes(h[18:20], 'little') != machine:
        fail('不是匹配本机架构的 64 位 Linux 程序：' + path)


# ---------- Tailscale ACL ----------
def strip_hujson(text):
    return '\n'.join(l for l in text.splitlines() if not l.lstrip().startswith('//'))


RELAY_TAG = 'tag:relay'
TEST_PORTS = (22, 445, 3389, 5900)


def derp_region_lines(c, ind):
    """自建 DERP 区域 "RegionID": {...}，每行缩进 ind 个制表符；节点名称即 RegionID"""
    rid = int(c['region_id'])
    t = '\t' * ind
    return [
        t + '"%d": {' % rid,
        t + '\t"RegionID":   %d,' % rid,
        t + '\t"RegionCode": %s,' % q(c['region_code']),
        t + '\t"RegionName": %s,' % q(c['region_name']),
        t + '\t"Nodes": [',
        t + '\t\t{',
        t + '\t\t\t"Name":     %s,' % q(str(rid)),
        t + '\t\t\t"RegionID": %d,' % rid,
        t + '\t\t\t"HostName": %s,' % q(c['server_ip']),
        t + '\t\t\t"IPv4":     %s,' % q(c['server_ip']),
        t + '\t\t\t"IPv6":     %s,' % q(c.get('server_ip6') or 'none'),
        t + '\t\t\t"DERPPort": %d,' % int(c['derp_port']),
        t + '\t\t\t"STUNPort": %d,' % int(c['stun_port']),
        t + '\t\t\t"CertName": %s' % q(c['cert_name']),
        t + '\t\t}',
        t + '\t]',
        t + '}',
    ]


def check_region(region, rid):
    node = region['Nodes'][0]
    assert region['RegionID'] == rid and len(region['Nodes']) == 1
    assert node['Name'] == str(rid) and node['RegionID'] == rid
    assert re.fullmatch(r'sha256-raw:[0-9a-f]{64}', node['CertName'])


def build_acl(out, c):
    relay, derp = flag(c, 'relay'), flag(c, 'derp')
    owner = c.get('owner', '')
    if owner and not re.fullmatch(r'[^\s"\\:,]+@[^\s"\\:,]+', owner):
        fail('登录账号格式不正确')
    L = []
    a = L.append
    a('// Tailscale 访问控制策略（Policy file）')
    a('// 由 deploy.sh 生成于 %s。本机：%s（Tailscale IP %s，标签 %s）' % (c['date'], c['hostname'], c['ts_ip'], RELAY_TAG))
    a('//')
    a('// 格式：HuJSON（允许 // 注释的 JSON）。')
    a('// 使用：在 https://login.tailscale.com/admin/acls 的 JSON editor 中替换全部内容并保存（会覆盖现有策略）。')
    if derp:
        a('// 多台 VPS：只粘贴第一台的本文件；其余各台把各自的 derp-region-<RegionID>.txt 合并到 derpMap → Regions。')
    a('{')
    sections = []
    sections.append([
        '\t// 标签：%s 标记部署 Peer Relay / DERP 的公网 VPS，只有管理员可以分配' % RELAY_TAG,
        '\t"tagOwners": {',
        '\t\t%s: ["autogroup:admin"]' % q(RELAY_TAG),
        '\t}',
    ])
    g = [
        '\t"grants": [',
        '\t\t// 本人名下的设备之间互通；带标签的 VPS 不在其中',
        '\t\t{',
        '\t\t\t"src": ["autogroup:member"],',
        '\t\t\t"dst": ["autogroup:member"],',
        '\t\t\t"ip":  ["*"]',
        '\t\t},',
        '\t\t// 本人设备可经 tailnet 连接 VPS 的 SSH（备用管理通道），VPS 也因此能识别本人设备',
        '\t\t//（自建 DERP 的 --verify-clients 依赖这一点）。VPS 不能主动连接本人设备。',
        '\t\t{',
        '\t\t\t"src": ["autogroup:member"],',
        '\t\t\t"dst": [%s],' % q(RELAY_TAG),
        '\t\t\t"ip":  ["tcp:22"]',
        '\t\t}' + (',' if relay else ''),
    ]
    if relay:
        g += [
            '\t\t// Peer Relay：本人设备可经 %s 的 VPS 中继流量（端到端加密，VPS 无法解密）' % RELAY_TAG,
            '\t\t{',
            '\t\t\t"src": ["autogroup:member"],',
            '\t\t\t"dst": [%s],' % q(RELAY_TAG),
            '\t\t\t"app": {',
            '\t\t\t\t"tailscale.com/cap/relay": []',
            '\t\t\t}',
            '\t\t}',
        ]
    g.append('\t]')
    sections.append(g)
    sections.append([
        '\t// Tailscale SSH（官方默认规则）：本人可登录本人名下开启了 Tailscale SSH 的设备，',
        '\t// 登录前需在浏览器确认身份（check）。带标签的 VPS 不在其中。',
        '\t"ssh": [',
        '\t\t{',
        '\t\t\t"action": "check",',
        '\t\t\t"src":    ["autogroup:member"],',
        '\t\t\t"dst":    ["autogroup:self"],',
        '\t\t\t"users":  ["autogroup:nonroot", "root"]',
        '\t\t}',
        '\t]',
    ])
    if derp:
        rid = int(c['region_id'])
        sections.append([
            '\t// 自建 DERP：CertName 固定自签证书的 SHA256 指纹，客户端据此校验服务器。证书到期后需更新。',
            '\t"derpMap": {',
            '\t\t// false：保留官方 DERP 作为备用；true：只使用自建 DERP',
            '\t\t"OmitDefaultRegions": %s,' % ('true' if flag(c, 'omit') else 'false'),
            '\t\t"Regions": {',
        ] + derp_region_lines(c, 3) + [
            '\t\t}',
            '\t}',
        ])
    tests = [
        '\t"tests": [',
        '\t\t{',
        '\t\t\t"src":  %s,' % q(RELAY_TAG),
        '\t\t\t"deny": [%s]' % ', '.join(q('%s:%d' % (owner or '<登录账号>', n)) for n in TEST_PORTS),
        '\t\t}',
        '\t]',
    ]
    test_note = '\t// 测试：保存策略时检查；VPS 能连接本人设备的下列端口时，后台拒绝保存'
    if owner:
        sections.append([test_note] + tests)
    for i, sec in enumerate(sections):
        if i:
            a('')
        if i < len(sections) - 1 or not owner:
            sec[-1] += ','      # HuJSON 允许末尾逗号；未识别账号时为取消注释 tests 预留
        L.extend(sec)
    if not owner:
        a('')
        a(test_note)
        a('\t// 未能识别 Tailscale 登录账号：将 <登录账号> 替换为登录账号后取消注释')
        L.extend('\t// ' + l[1:] for l in tests)
    a('}')
    text = '\n'.join(L) + '\n'
    data = json.loads(re.sub(r',(\s*[}\]])', r'\1', strip_hujson(text)))
    assert data['tagOwners'] == {RELAY_TAG: ['autogroup:admin']}
    assert data['grants'][0] == {'src': ['autogroup:member'], 'dst': ['autogroup:member'], 'ip': ['*']}
    assert all(set(x['src']) == {'autogroup:member'} for x in data['grants'])
    if relay:
        assert data['grants'][2]['app'] == {'tailscale.com/cap/relay': []}
    if derp:
        check_region(data['derpMap']['Regions'][str(rid)], rid)
    assert data['ssh'] == [{'action': 'check', 'src': ['autogroup:member'], 'dst': ['autogroup:self'],
                            'users': ['autogroup:nonroot', 'root']}]
    assert ('tests' in data) == bool(owner)
    write_text(out, text)


def build_derp_region(out, c):
    rid = int(c['region_id'])
    L = [
        '// 自建 DERP 区域 %d（%s），由 deploy.sh 生成于 %s。' % (rid, c['region_name'], c['date']),
        '// 合并：把下面整段粘贴到策略文件 derpMap → Regions 中，与已有区域之间用逗号分隔；RegionID 不能重复。',
    ] + derp_region_lines(c, 0)
    text = '\n'.join(L) + '\n'
    check_region(json.loads('{' + strip_hujson(text) + '}')[str(rid)], rid)
    write_text(out, text)


# ---------- hosts ----------
def hosts(src, dest, name):
    text = P(src).read_text(encoding='utf-8') if P(src).exists() else ''
    result, done, has_localhost = [], False, False
    for line in text.splitlines():
        head, sep, comment = line.partition('#')
        tokens = head.split()
        if tokens and tokens[0] == '127.0.0.1' and 'localhost' in tokens[1:]:
            has_localhost = True
        if tokens and tokens[0] == '127.0.1.1':
            names = [name] + [t for t in tokens[1:] if t != name]
            line = '127.0.1.1\t' + ' '.join(dict.fromkeys(names))
            if sep:
                line += '  #' + comment
            done = True
        result.append(line)
    if not has_localhost:
        result.insert(0, '127.0.0.1\tlocalhost')
    if not done:
        result.append('127.0.1.1\t' + name)
    write_text(dest, '\n'.join(result) + '\n')


def set_env(path, key, value):
    p = P(path)
    lines = p.read_text(encoding='utf-8').splitlines() if p.exists() else []
    pat = re.compile(r'^\s*' + re.escape(key) + r'\s*=')
    new, found = [], False
    for line in lines:
        if pat.match(line) and not found:
            found = True
            new.append('%s="%s"' % (key, value))
        else:
            new.append(line)
    if not found:
        new.append('%s="%s"' % (key, value))
    write_text(p, '\n'.join(new) + '\n')


def main():
    a = sys.argv[1:]
    if not a:
        fail('缺少子命令')
    cmd, args = a[0], a[1:]
    if cmd == 'ipv4':
        sys.exit(0 if public_v4(args[0]) else 1)
    elif cmd == 'ipv6':
        try:
            a6 = ipaddress.IPv6Address(args[0].strip())
        except ValueError:
            sys.exit(1)
        sys.exit(0 if a6.is_global and not a6.is_multicast and not a6.ipv4_mapped else 1)
    elif cmd == 'ts-self':
        # tailscale status --json → 第一行：本机是否带指定标签（1/0）；第二行：唯一的登录账号（无法确定时为空）
        try:
            d = json.loads(sys.stdin.read())
        except ValueError:
            sys.exit(1)
        tags = (d.get('Self') or {}).get('Tags') or []
        names = set()
        for u in (d.get('User') or {}).values():
            n = str((u or {}).get('LoginName', ''))
            if re.fullmatch(r'[^\s"\\:,]+@[^\s"\\:,]+', n):
                names.add(n)
        print('1' if args[0] in tags else '0')
        print(names.pop() if len(names) == 1 else '')
    elif cmd == 'hostname-valid':
        sys.exit(0 if re.fullmatch(r'[A-Za-z0-9](?:[A-Za-z0-9-]{0,61}[A-Za-z0-9])?', args[0]) else 1)
    elif cmd == 'extract-files':
        extract_files(args[0], args[1], args[2:])
    elif cmd == 'extract-tree':
        extract_tree(args[0], args[1], args[2])
    elif cmd == 'elf-arch':
        elf_arch(args[0], args[1])
    elif cmd == 'first-hex':
        m = re.search(r'\b[0-9a-fA-F]{64}\b', P(args[0]).read_text(encoding='utf-8', errors='replace'))
        if not m:
            fail('缺少 SHA256')
        print(m.group(0).lower())
    elif cmd == 'go-latest':
        data = json.loads(P(args[0]).read_text(encoding='utf-8'))
        for rel in data:
            if not rel.get('stable'):
                continue
            for f in rel.get('files', []):
                if f.get('os') == args[1] and f.get('arch') == args[2] and f.get('kind') == 'archive' \
                        and str(f.get('filename', '')).endswith('.tar.gz') \
                        and re.fullmatch(r'[0-9a-f]{64}', str(f.get('sha256', ''))) \
                        and re.fullmatch(r'go[0-9][0-9A-Za-z.]*\.%s-%s\.tar\.gz' % (args[1], args[2]), f['filename']):
                    print(rel['version'], f['filename'], f['sha256'])
                    return
        fail('未找到匹配的 Go 安装包')
    elif cmd == 'ts-json-version':
        d = json.loads(P(args[0]).read_text(encoding='utf-8'))
        v = str(d.get('TarballsVersion') or d.get('Version') or '')
        if not re.fullmatch(r'[0-9]+\.[0-9]+\.[0-9]+', v):
            fail('无法识别版本号')
        print(v)
    elif cmd == 'deb-latest':
        # APT 软件源 Packages 索引中指定软件包的最高版本：版本 路径 大小 SHA256
        best = None
        text = P(args[0]).read_text(encoding='utf-8', errors='replace')
        for block in re.split(r'\n\s*\n', text):
            f = {}
            for line in block.splitlines():
                k, sep, v = line.partition(':')
                if sep and not line[:1].isspace():
                    f[k.strip()] = v.strip()
            ver, fn, size, sha = (f.get(k, '') for k in ('Version', 'Filename', 'Size', 'SHA256'))
            if f.get('Package') != args[1] or not re.fullmatch(r'[0-9]+\.[0-9]+\.[0-9]+', ver):
                continue
            if not re.fullmatch(r'pool/[A-Za-z0-9._+~-]+\.deb', fn) or not size.isdigit() \
                    or not re.fullmatch(r'[0-9a-fA-F]{64}', sha):
                continue
            key = tuple(int(x) for x in ver.split('.'))
            if best is None or key > best[0]:
                best = (key, ver, fn, size, sha.lower())
        if best is None:
            fail('索引中缺少 %s' % args[1])
        print(*best[1:])
    elif cmd == 'pgp-check':
        b = P(args[0]).read_bytes()
        sys.exit(0 if len(b) > 100 and b[0] in (0x98, 0x99, 0x9a, 0xc6) else 1)
    elif cmd == 'cert-sha256':
        text = P(args[0]).read_text(encoding='ascii')
        m = re.search(r'-----BEGIN CERTIFICATE-----(.+?)-----END CERTIFICATE-----', text, re.S)
        if not m:
            fail('不是 PEM 证书')
        print(hashlib.sha256(base64.b64decode(''.join(m.group(1).split()))).hexdigest())
    elif cmd == 'set-env':
        set_env(args[0], args[1], args[2])
    elif cmd == 'hosts':
        hosts(args[0], args[1], args[2])
    elif cmd == 'build-acl':
        build_acl(args[0], read_fields())
    elif cmd == 'build-derp-region':
        build_derp_region(args[0], read_fields())
    else:
        fail('未知子命令：' + cmd)


if __name__ == '__main__':
    main()
PY
}

# ------------------------------------------------------------------ 预检 ----
# os_pkg ID VERSION_ID：支持的系统输出软件包管理器（apt / dnf），不支持时返回非 0
os_pkg() {
    case "$1:$2" in
        debian:12|debian:13|ubuntu:22.04|ubuntu:24.04|ubuntu:26.04) printf 'apt' ;;
        almalinux:9|almalinux:9.*|almalinux:10|almalinux:10.*) printf 'dnf' ;;
        *) return 1 ;;
    esac
}

preflight() {
    local os_ver
    [[ $EUID -eq 0 ]] || die '请以 root 身份运行。'
    [[ -t 0 && -t 1 ]] || die '请在交互式终端中运行（不支持管道或重定向输入）。'
    [[ -r /etc/os-release ]] || die '无法识别操作系统（缺少 /etc/os-release）。'
    OS_ID=$(. /etc/os-release && printf '%s' "${ID-}")
    os_ver=$(. /etc/os-release && printf '%s' "${VERSION_ID-}")
    OS_NAME=$(. /etc/os-release && printf '%s' "${PRETTY_NAME-}")
    CODENAME=$(. /etc/os-release && printf '%s' "${VERSION_CODENAME-}")
    PKG=$(os_pkg "$OS_ID" "$os_ver") || die "不支持当前系统：${OS_NAME:-未知}。支持：$OS_SUPPORTED。"
    if [[ $PKG == apt ]]; then
        [[ $CODENAME =~ ^[a-z]+$ ]] || die '无法识别系统版本代号。'
    fi
    [[ -d /run/systemd/system ]] || die '需要由 systemd 管理的系统（不支持普通容器或 chroot）。'
    case $(uname -m) in
        x86_64) ARCH=amd64 ;;
        aarch64|arm64) ARCH=arm64 ;;
        *) die "只支持 amd64 / arm64，当前为 $(uname -m)。" ;;
    esac
    command -v flock >/dev/null 2>&1 || die '缺少 flock（util-linux），请先安装。'
    exec 9>"$LOCK_FILE"
    flock -n 9 || die '另一个部署脚本正在运行。'
}

# 启动后先更新软件源（只刷新软件包索引，不升级系统）
update_sources() {
    PHASE='更新软件源'
    if pkg_update; then
        ok '软件源已更新'
        return 0
    fi
    warn '软件源更新失败（见上方输出）。'
    if ! yesno '使用现有的软件包索引继续？' n; then die '已退出，系统未修改。'; fi
    PKG_UPDATED=1
}

ensure_base_deps() {
    local p
    local -a need=(curl ca-certificates openssl python3 tar gzip util-linux) missing=()
    PHASE='安装基础依赖'
    if [[ $PKG == dnf ]]; then need+=(iproute procps-ng); else need+=(iproute2 procps); fi
    for p in "${need[@]}"; do
        if ! pkg_installed "$p"; then missing+=("$p"); fi
    done
    if (( ${#missing[@]} == 0 )); then
        ok '基础依赖已就绪'
        return 0
    fi
    note "安装基础依赖：${missing[*]}"
    pkg_install "${missing[@]}" || die '基础依赖安装失败（见上方输出）。'
    ok '基础依赖已安装'
}

list_files() {
    local -n __arr=$1
    local __pat=$2 __f
    __arr=()
    while IFS= read -r -d '' __f; do __arr+=("$__f"); done \
        < <(find "$SCRIPT_DIR" -maxdepth 1 -type f -name "$__pat" -print0 | sort -zV)
}

scan_offline() {
    local -a all=()
    list_files OFF_TS "tailscale_*_${ARCH}.tgz"
    list_files OFF_GO "go*.linux-${ARCH}.tar.gz"
    all=("${OFF_TS[@]}" "${OFF_GO[@]}")
    if (( ${#all[@]} )); then
        note "离线包（$SCRIPT_DIR）："
        printf '         %s\n' "${all[@]##*/}"
    else
        note '未找到离线包，安装包将在线下载'
    fi
    if [[ -n ${SSH_CONNECTION:-} && -z ${TMUX:-} && ${TERM:-} != screen* ]]; then
        note '建议在 tmux / screen 中运行，防止 SSH 断线中断部署'
    fi
}

# -------------------------------------------------------------- 交互收集 ----
# label_clean 文本：转成只含字母、数字、点、连字符的名称（最多 40 位）
label_clean() {
    local s
    s=$(printf '%s' "${1:0:80}" | LC_ALL=C sed -E 's/[^A-Za-z0-9.-]+/-/g; s/^[.-]+//')
    s=${s:0:40}
    while [[ $s == *[.-] ]]; do s=${s%?}; done
    printf '%s' "${s:-server}"
}

label_valid() { [[ $1 =~ ^[A-Za-z0-9]([A-Za-z0-9.-]{0,38}[A-Za-z0-9])?$ ]]; }

# project_dir_free 名称 [上级目录]：<上级目录>/<名称>（默认 /root）不存在，或是本脚本创建的导出目录
project_dir_free() {
    local d=${2:-/root}/$1
    [[ ! -e $d && ! -L $d ]] || [[ -d $d && ! -L $d && -f $d/$EXPORT_MARK ]]
}

collect_project() {
    local def
    step '项目名称'
    def=$(label_clean "tailscale-$(hostnamectl --static 2>/dev/null || hostname 2>/dev/null || true)")
    hint '项目名称用于导出目录 /root/<项目名称>。'
    while :; do
        ask PROJECT '项目名称（字母、数字、点、连字符，最多 40 位）' "$def"
        if ! label_valid "$PROJECT"; then
            warn '格式不正确：只能包含字母、数字、点、连字符，且首尾须为字母或数字。'
            continue
        fi
        if ! project_dir_free "$PROJECT"; then
            warn "/root/$PROJECT 已存在，且不是本脚本的导出目录；请更换项目名称。"
            continue
        fi
        break
    done
    EXPORT_ROOT=/root/$PROJECT
    if [[ -d $EXPORT_ROOT ]]; then note "导出目录 $EXPORT_ROOT 已存在，同名文件将被覆盖"; fi
}

collect_hostname() {
    step '系统主机名'
    CURRENT_HOST=$(hostnamectl --static 2>/dev/null || true)
    if [[ -z $CURRENT_HOST ]]; then CURRENT_HOST=$(hostname); fi
    NEW_HOST=$CURRENT_HOST
    note "当前主机名：$CURRENT_HOST"
    if yesno '修改系统主机名？' n; then
        while :; do
            ask NEW_HOST '新主机名（字母、数字、连字符，1～63 位，不能以连字符开头或结尾）' ''
            if py hostname-valid "$NEW_HOST"; then break; fi
            warn '主机名格式不正确：只能包含字母、数字、连字符，且首尾须为字母或数字。'
        done
        if [[ $NEW_HOST != "$CURRENT_HOST" ]]; then CHANGE_HOST=1; fi
        if (( CHANGE_HOST )) && { [[ -d /etc/cloud ]] || command -v cloud-init >/dev/null 2>&1; }; then
            PRESERVE_CLOUD=1
            note '检测到 cloud-init，将设置 preserve_hostname，防止重启后主机名被还原'
        fi
    fi
}

collect_components() {
    step '选择组件'
    hint 'Tailscale 节点为必选组件；自建 DERP 中继为可选组件。'
    if yesno '部署自建 DERP 中继（derper）？' y; then WANT_DERP=1; fi
}

# ensure_server_ip [inline]：inline 表示在当前步骤内询问，不另起一步
ensure_server_ip() {
    local cand="" a v url
    if [[ -n $SERVER_IP ]]; then return 0; fi
    if [[ ${1-} == inline ]]; then sub '服务器公网 IPv4'; else step '服务器公网 IPv4'; fi
    while read -r a; do
        if py ipv4 "$a"; then cand=$a; break; fi
    done < <({ ip -4 -o addr show scope global 2>/dev/null || true; } | awk '{split($4, p, "/"); print p[1]}')
    if [[ -n $cand ]]; then
        note "检测到公网 IPv4：$cand"
    else
        note '本机网卡无公网 IPv4，正在查询公网出口地址……'
        # 多个来源依次尝试；4.ipw.cn、myip.ipip.net 在中国大陆可用
        for url in https://api.ipify.org https://4.ipw.cn https://myip.ipip.net https://ipv4.icanhazip.com; do
            v=$(curl --noproxy '*' -4 -fsS --connect-timeout 3 --max-time 5 "$url" 2>/dev/null \
                | grep -oE '([0-9]{1,3}\.){3}[0-9]{1,3}' | head -n 1 || true)
            if [[ -n $v ]] && py ipv4 "$v"; then cand=$v; break; fi
        done
        if [[ -n $cand ]]; then note "公网出口地址：$cand"; else warn '公网出口地址查询失败，请手动输入。'; fi
    fi
    while :; do
        ask SERVER_IP '服务器公网 IPv4（请与服务商控制台核对）' "$cand"
        if py ipv4 "$SERVER_IP"; then break; fi
        warn '请输入有效的公网 IPv4 地址。'
    done
}

ts_installed_version() {
    if ! command -v tailscale >/dev/null 2>&1; then return 0; fi
    { tailscale version 2>/dev/null || true; } | head -n 1 | sed -nE 's/^([0-9]+\.[0-9]+\.[0-9]+).*/\1/p'
}

collect_tailscale() {
    local base other
    local -a args=()
    step 'Tailscale 节点'
    FW_COMP=ts

    sub '安装'
    args+=(repo '官方软件源 pkgs.tailscale.com（推荐）')
    if (( ${#OFF_TS[@]} )); then args+=(local "脚本目录下的离线静态包（${#OFF_TS[@]} 个）"); fi
    args+=(static '官方静态包 pkgs.tailscale.com')
    choose_key TS_SRC 'Tailscale 安装方式：' repo "${args[@]}"
    TS_VER_HINT=""
    case $TS_SRC in
        local)
            pick_file TS_LOCAL '请选择 Tailscale 离线包：' "${OFF_TS[@]}"
            base=${TS_LOCAL##*/}
            if [[ $base =~ ^tailscale_([0-9]+\.[0-9]+\.[0-9]+)_${ARCH}\.tgz$ ]]; then
                TS_VER_HINT=${BASH_REMATCH[1]}
            else
                die "无法从文件名识别 Tailscale 版本：$base"
            fi
            ;;
    esac
    if [[ -n $TS_VER_HINT ]] && ! ver_ge "$TS_VER_HINT" "$TS_MIN_RELAY"; then
        warn "Tailscale $TS_VER_HINT 低于 $TS_MIN_RELAY，不支持 Peer Relay。"
    fi
    ask_port TS_PORT 'tailscaled 直连端口' 41641 UDP suggest

    sub '登录'
    hint "本机以标签 $TS_TAG 登录；登录前须在 tailnet 策略的 tagOwners 中定义 $TS_TAG（见 README）。"
    TS_LOGIN=url; TS_AUTHKEY=""
    choose_key TS_LOGIN '登录方式：' url \
        url '浏览器登录（显示登录链接）' \
        key 'auth key（管理后台 Settings → Keys 生成）'
    if [[ $TS_LOGIN == key ]]; then ask_ts_authkey; fi
    while :; do
        ask TS_HOSTNAME '本机在 tailnet 中的名称' "$NEW_HOST"
        if py hostname-valid "$TS_HOSTNAME"; then break; fi
        warn '名称格式不正确：只能包含字母、数字、连字符，且首尾须为字母或数字。'
    done

    sub 'Peer Relay 中继'
    RELAY_ENABLE=0; RELAY_PORT=0; RELAY_STATIC=0
    if yesno '开启 Peer Relay？' y; then
        RELAY_ENABLE=1
        ask_port RELAY_PORT 'Peer Relay 端口' 40000 UDP open
    fi

    sub '其他设置'
    TS_ACCEPT_DNS=0; TS_SSH=0
    other='不接受 tailnet DNS；不开启 Tailscale SSH'
    if (( RELAY_ENABLE )); then other+='；Peer Relay 自动发现公网地址'; fi
    recommend "$other"
    if ! yesno '使用推荐设置？' y; then
        if yesno '接受 tailnet DNS（MagicDNS）？' n; then TS_ACCEPT_DNS=1; fi
        if yesno '开启 Tailscale SSH？' n; then TS_SSH=1; fi
        if (( RELAY_ENABLE )) && yesno 'Peer Relay 通告静态地址（公网 IP:端口）？' n; then
            ensure_server_ip inline
            RELAY_STATIC=1
        fi
    fi
}

ask_ts_authkey() {
    while :; do
        ask_hidden TS_AUTHKEY 'auth key（输入内容不显示）'
        if [[ $TS_AUTHKEY =~ ^tskey-[A-Za-z0-9_-]+$ ]]; then break; fi
        warn 'auth key 格式不正确，应以 tskey- 开头。'
    done
}

collect_derp() {
    local def code sel v6
    local -a args=()
    step '自建 DERP 中继'
    FW_COMP=derp
    hint 'derper 在本机编译（与 Tailscale 同版本），需要下载 Go 与 Go 模块。'

    sub 'Go 编译环境'
    GO_SRC=online; GO_BASE=""; GO_LOCAL=""; KEEP_GO=0
    def=godev
    if (( ${#OFF_GO[@]} )); then args+=(local "脚本目录下的 Go 离线包（${#OFF_GO[@]} 个）"); def=local; fi
    args+=(godev  '在线下载：go.dev（Go 官方）'
           google '在线下载：golang.google.cn（Go 官方中国站点）'
           ustc   '在线下载：mirrors.ustc.edu.cn/golang（中国科学技术大学镜像）'
           nju    '在线下载：mirror.nju.edu.cn/golang（南京大学镜像）'
           custom '在线下载：自定义镜像地址')
    choose_key sel 'Go 来源（在线下载均校验官方 SHA256）：' "$def" "${args[@]}"
    case $sel in
        local)  GO_SRC=local; pick_file GO_LOCAL '请选择 Go 离线包：' "${OFF_GO[@]}" ;;
        google) GO_BASE=https://golang.google.cn/dl/ ;;
        ustc)   GO_BASE=https://mirrors.ustc.edu.cn/golang/ ;;
        nju)    GO_BASE=https://mirror.nju.edu.cn/golang/ ;;
        godev)  GO_BASE=https://go.dev/dl/ ;;
        custom)
            while :; do
                ask GO_BASE '镜像目录地址（https:// 开头、/ 结尾，其下直接是 go*.linux-*.tar.gz）' ''
                if [[ $GO_BASE =~ ^https://[^[:space:]]+/$ ]]; then break; fi
                warn '地址格式不正确：须以 https:// 开头，以 / 结尾。'
            done
            ;;
    esac
    hint 'Go 模块是编译 derper 所需的依赖；所有下载方式均通过 Go 官方校验数据库验证。'
    choose_key sel 'Go 模块下载方式（GOPROXY）：' official \
        official  'proxy.golang.org（Go 官方默认代理）' \
        direct    '不经代理：直接从各依赖的源码仓库下载（需要 git，较慢）' \
        goproxycn '经 https://goproxy.cn 下载（第三方，中国大陆可用）' \
        goproxyio '经 https://goproxy.io 下载（第三方）' \
        custom    '自定义代理地址'
    GO_SUMDB=sum.golang.org
    case $sel in
        official)  GOPROXY_URL='https://proxy.golang.org,direct' ;;
        direct)    GOPROXY_URL=direct ;;
        goproxycn) GOPROXY_URL='https://goproxy.cn,direct'; GO_SUMDB=sum.golang.google.cn ;;
        goproxyio) GOPROXY_URL='https://goproxy.io,direct'; GO_SUMDB=sum.golang.google.cn ;;
        custom)
            while :; do
                ask GOPROXY_URL 'GOPROXY 值（例如 https://example.com/goproxy/,direct）' ''
                if [[ $GOPROXY_URL =~ ^https://[^[:space:]]+$ ]]; then break; fi
                warn '需要以 https:// 开头。'
            done
            ;;
    esac

    sub '端口'
    ask_port DERP_PORT 'DERP HTTPS 端口' 8443 TCP open
    ask_port STUN_PORT 'DERP STUN 端口' 3478 UDP open
    DERP_IPV6=none
    v6=$(detect_ipv6)
    if [[ -n $v6 ]]; then
        note "检测到公网 IPv6：$v6"
        if yesno 'DERP 同时使用该 IPv6 地址？（上述端口需在服务商云防火墙 / 安全组同样放行 IPv6）' y; then DERP_IPV6=$v6; fi
    fi

    sub '区域'
    code=${NEW_HOST,,}
    if [[ ! $code =~ ^[a-z0-9][a-z0-9-]{0,31}$ ]]; then code=""; fi
    ask_int DERP_REGION_ID 'RegionID（900～999，多台 VPS 不能重复）' 900 900 999
    while :; do
        ask DERP_REGION_CODE 'RegionCode（小写字母、数字、连字符，最多 32 位）' "$code"
        if [[ $DERP_REGION_CODE =~ ^[a-z0-9][a-z0-9-]{0,31}$ ]]; then break; fi
        warn '格式不正确：只能包含小写字母、数字、连字符，且首位须为字母或数字。'
    done
    while :; do
        ask DERP_REGION_NAME 'RegionName（显示于 tailscale netcheck）' "$NEW_HOST"
        if [[ -n $DERP_REGION_NAME && ${#DERP_REGION_NAME} -le 64 && ! $DERP_REGION_NAME =~ [[:cntrl:]] ]]; then break; fi
        warn '名称不能为空，最多 64 个字符。'
    done

    sub '其他设置'
    DERP_CERT_DAYS=3650; DERP_OMIT=0
    recommend '证书 3650 天；保留官方 DERP；编译后不保留 Go'
    if ! yesno '使用推荐设置？' y; then
        ask_int DERP_CERT_DAYS 'DERP 自签证书有效天数' 3650 30 36500
        if yesno '仅使用自建 DERP（禁用官方 DERP）？' n; then DERP_OMIT=1; fi
        if yesno '编译后保留 Go 到 /usr/local/go？' n; then KEEP_GO=1; fi
    fi
}

show_summary() {
    local ts_desc go_desc login_desc relay_desc
    frame_open '配置摘要'
    case $TS_SRC in
        repo)  ts_desc='官方软件源' ;;
        local) ts_desc="离线静态包 ${TS_LOCAL##*/}" ;;
        *)     ts_desc='在线下载官方静态包' ;;
    esac
    case $GO_SRC in
        local)  go_desc="Go 离线包 ${GO_LOCAL##*/}" ;;
        *)      go_desc="在线下载 Go（$GO_BASE）" ;;
    esac
    login_desc='浏览器登录链接'
    if [[ $TS_LOGIN == key ]]; then login_desc='auth key'; fi
    relay_desc='不开启'
    if (( RELAY_ENABLE )); then relay_desc="开启，UDP $RELAY_PORT"; fi

    sub '系统'
    printf '  项目名称     : %s；导出目录：%s\n' "$PROJECT" "$EXPORT_ROOT"
    if (( CHANGE_HOST )); then
        printf '  主机名       : %s → %s\n' "$CURRENT_HOST" "$NEW_HOST"
    else
        printf '  主机名       : %s（不修改）\n' "$CURRENT_HOST"
    fi
    if [[ -n $SERVER_IP ]]; then printf '  公网 IPv4    : %s\n' "$SERVER_IP"; fi
    printf '  TCP BBR      : 自动开启（系统不支持时跳过）\n'
    sub 'Tailscale'
    printf '  安装方式     : %s；直连端口：UDP %s\n' "$ts_desc" "$TS_PORT"
    printf '  登录         : %s；tailnet 名称：%s；标签：%s\n' "$login_desc" "$TS_HOSTNAME" "$TS_TAG"
    printf '  Peer Relay   : %s；接受 DNS：%s；Tailscale SSH：%s\n' "$relay_desc" "$(yn "$TS_ACCEPT_DNS")" "$(yn "$TS_SSH")"
    if (( WANT_DERP )); then
        sub 'DERP'
        printf '  derper       : 本机编译；%s；Go 模块：%s；校验数据库 %s\n' "$go_desc" \
            "$( if [[ $GOPROXY_URL == direct ]]; then printf '不经代理（direct）'; else printf 'GOPROXY %s' "$GOPROXY_URL"; fi )" "$GO_SUMDB"
        printf '  HTTPS        : TCP %s；STUN：UDP %s；IPv6：%s；证书：%s 天\n' "$DERP_PORT" "$STUN_PORT" \
            "$( if [[ $DERP_IPV6 == none ]]; then printf '不使用'; else printf '%s' "$DERP_IPV6"; fi )" "$DERP_CERT_DAYS"
        printf '  DERP 区域    : %s / %s / %s；仅使用自建 DERP：%s\n' "$DERP_REGION_ID" "$DERP_REGION_CODE" "$DERP_REGION_NAME" "$(yn "$DERP_OMIT")"
    fi
    frame_close
    printf '\n'
    firewall_text
    detect_local_firewall
}

# ------------------------------------------------------- 证书与配置生成 ----
make_derp_cert() {
    local d=$1 crt key san
    crt="$d/$SERVER_IP.crt"; key="$d/$SERVER_IP.key"
    install -d -m 700 "$d"
    openssl req -x509 -newkey ec -pkeyopt ec_paramgen_curve:P-256 -nodes -sha256 \
        -days "$DERP_CERT_DAYS" -subj "/CN=$SERVER_IP" \
        -addext "subjectAltName=IP:$SERVER_IP" \
        -addext 'basicConstraints=critical,CA:FALSE' \
        -addext 'keyUsage=critical,digitalSignature' \
        -addext 'extendedKeyUsage=serverAuth' \
        -keyout "$key" -out "$crt" 2>/dev/null
    san=$(openssl x509 -in "$crt" -noout -ext subjectAltName 2>/dev/null || true)
    [[ $san == *"IP Address:$SERVER_IP"* ]] || die 'DERP 证书缺少 IP SAN。'
    DERP_CERTNAME="sha256-raw:$(openssl x509 -in "$crt" -outform DER | sha256sum | awk '{print $1}')"
}

# acl_fields：生成 ACL 与 DERP 区域片段共用的字段
acl_fields() {
    printf '%s\0' \
        date "$(date '+%Y-%m-%d %H:%M')" hostname "$TS_HOSTNAME" ts_ip "$TS_IP4" owner "$TS_OWNER" \
        relay "$RELAY_ENABLE" derp "$WANT_DERP" omit "$DERP_OMIT" \
        region_id "$DERP_REGION_ID" region_code "$DERP_REGION_CODE" region_name "$DERP_REGION_NAME" \
        server_ip "$SERVER_IP" server_ip6 "$DERP_IPV6" derp_port "$DERP_PORT" stun_port "$STUN_PORT" \
        cert_name "$DERP_CERTNAME"
}

render_acl() { acl_fields | py build-acl "$1"; }
render_region() { acl_fields | py build-derp-region "$1"; }

# 第一个公网 IPv6 地址（网卡上 scope global，排除临时、未就绪地址与内网地址）
detect_ipv6() {
    local a
    while read -r a; do
        a=${a%%/*}
        if py ipv6 "$a"; then printf '%s' "$a"; return 0; fi
    done < <(ip -6 -o addr show scope global -deprecated -tentative 2>/dev/null | awk '{print $4}' || true)
    return 0
}

# ------------------------------------------------- 下载阶段（不修改系统）----
# 官方 APT 软件源（Debian / Ubuntu）
stage_ts_apt() {
    local dir=$1 ver file size sum
    fetch "https://pkgs.tailscale.com/stable/${OS_ID}/${CODENAME}.noarmor.gpg" "$dir/keyring.gpg" quiet \
        || die '下载 Tailscale 软件源签名密钥失败（请检查本机能否访问 pkgs.tailscale.com）。'
    py pgp-check "$dir/keyring.gpg" || die '下载到的 Tailscale 软件源签名密钥格式不正确。'
    # 安装包在此预先下载（显示进度），安装阶段由 apt 按签名索引核对后直接使用
    fetch "https://pkgs.tailscale.com/stable/${OS_ID}/dists/${CODENAME}/main/binary-${ARCH}/Packages" "$dir/Packages" quiet \
        || die '下载 Tailscale 软件源索引失败（请检查本机能否访问 pkgs.tailscale.com）。'
    read -r ver file size sum < <(py deb-latest "$dir/Packages" tailscale) \
        || die '无法从 Tailscale 软件源索引识别版本。'
    TS_DEB="$dir/tailscale_${ver}_${ARCH}.deb"
    note "下载 Tailscale $ver（约 $(( (size + 500000) / 1000000 )) MB，pkgs.tailscale.com）"
    fetch_big "https://pkgs.tailscale.com/stable/${OS_ID}/$file" "$TS_DEB" \
        || die '已停止，未部署任何组件。'
    [[ $(stat -c %s "$TS_DEB") == "$size" ]] || die 'Tailscale 安装包大小与软件源索引不符。'
    verify_sha256 "$TS_DEB" "$sum"
    TS_DEB_VER=$ver; TS_DEB_SHA=$sum; TS_TARGET_VER=$ver
}

# 官方 RPM 软件源（AlmaLinux 与 Tailscale 官方安装脚本一样使用 fedora 源；软件包与索引均校验 GPG 签名）
stage_ts_dnf() {
    local dir=$1 ver
    install -d -m 700 "$dir/repos"
    cat > "$dir/repos/tailscale.repo" <<'EOF'
[tailscale-stable]
name=Tailscale stable
baseurl=https://pkgs.tailscale.com/stable/fedora/$basearch
enabled=1
type=rpm
repo_gpgcheck=1
gpgcheck=1
gpgkey=https://pkgs.tailscale.com/stable/fedora/repo.gpg
EOF
    note '查询 Tailscale 最新版本（pkgs.tailscale.com）'
    ver=$(dnf -q -y --setopt=reposdir="$dir/repos" --disablerepo='*' --enablerepo=tailscale-stable \
            repoquery --latest-limit=1 --qf '%{version}' tailscale </dev/null \
          | grep -xE '[0-9]+\.[0-9]+\.[0-9]+' | tail -n 1 || true)
    [[ -n $ver ]] || die '无法从 Tailscale 软件源取得版本（请检查本机能否访问 pkgs.tailscale.com）。'
    note "Tailscale 版本：$ver（安装阶段由 dnf 下载）"
    TS_TARGET_VER=$ver
}

stage_tailscale() {
    local dir=$WORK/ts tgz ver top
    install -d -m 700 "$dir"
    TS_TARGET_VER=""
    case $TS_SRC in
        repo) "stage_ts_$PKG" "$dir" ;;
        local|static)
            if [[ $TS_SRC == local ]]; then
                tgz=$TS_LOCAL; ver=$TS_VER_HINT
                note "使用离线包 ${tgz##*/}（未联网校验来源）"
            else
                fetch 'https://pkgs.tailscale.com/stable/?mode=json' "$dir/pkgs.json" quiet \
                    || die '无法获取 Tailscale 最新版本信息（请检查本机能否访问 pkgs.tailscale.com）。'
                ver=$(py ts-json-version "$dir/pkgs.json") || die '无法识别 Tailscale 版本号。'
                tgz="$dir/tailscale_${ver}_${ARCH}.tgz"
                note "下载 Tailscale $ver 静态包（pkgs.tailscale.com）"
                fetch_big "https://pkgs.tailscale.com/stable/tailscale_${ver}_${ARCH}.tgz" "$tgz" \
                    || die '已停止，未部署任何组件。'
                fetch "https://pkgs.tailscale.com/stable/tailscale_${ver}_${ARCH}.tgz.sha256" "$dir/tgz.sha256" quiet \
                    || die '下载 Tailscale 校验文件失败。'
                verify_sha256 "$tgz" "$(py first-hex "$dir/tgz.sha256")"
            fi
            top="tailscale_${ver}_${ARCH}"
            py extract-files "$tgz" "$dir" "$top/tailscale=tailscale" "$top/tailscaled=tailscaled" \
                "$top/systemd/tailscaled.service=tailscaled.service" "$top/systemd/tailscaled.defaults=tailscaled.defaults"
            py elf-arch "$dir/tailscale" "$ARCH"
            py elf-arch "$dir/tailscaled" "$ARCH"
            TS_TARGET_VER=$ver
            ;;
    esac
    if [[ ! $TS_TARGET_VER =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]]; then TS_TARGET_VER=""; fi
    ok 'Tailscale 安装文件已准备好'
}

prepare_go() {
    local json ver file sum
    case $GO_SRC in
        local)
            note "解压 ${GO_LOCAL##*/}（未联网校验来源）"
            py extract-tree "$GO_LOCAL" "$WORK/goroot" go
            GO_BIN=$WORK/goroot/go/bin/go
            ;;
        online)
            # 版本与 SHA256 取自 Go 官方：选 go.dev / 自定义时先查 go.dev，选中国站点或镜像时先查 golang.google.cn
            json=$WORK/go-dl.json
            local -a info=(https://go.dev/dl/?mode=json https://golang.google.cn/dl/?mode=json)
            case $GO_BASE in
                https://golang.google.cn/*|https://mirrors.ustc.edu.cn/*|https://mirror.nju.edu.cn/*)
                    info=("${info[1]}" "${info[0]}") ;;
            esac
            if ! fetch "${info[0]}" "$json" quiet 2>/dev/null; then
                fetch "${info[1]}" "$json" quiet \
                    || die '无法获取 Go 版本信息（go.dev 与 golang.google.cn 都无法访问，可改用 Go 离线包）。'
            fi
            read -r ver file sum < <(py go-latest "$json" linux "$ARCH") || die '无法识别最新 Go 版本。'
            note "下载 $file（$GO_BASE）"
            fetch_big "${GO_BASE}${file}" "$WORK/$file" || die "下载 Go 失败：${GO_BASE}${file}"
            verify_sha256 "$WORK/$file" "$sum"
            py extract-tree "$WORK/$file" "$WORK/goroot" go
            GO_BIN=$WORK/goroot/go/bin/go
            ;;
    esac
    "$GO_BIN" version >/dev/null 2>&1 || die "Go 无法运行：$GO_BIN"
    note "Go：$("$GO_BIN" version)"
}

build_derper() {
    local mod=tailscale.com/cmd/derper@latest
    local -a envs
    if [[ -n $TS_TARGET_VER ]]; then mod="tailscale.com/cmd/derper@v$TS_TARGET_VER"; fi
    install -d -m 700 "$WORK/gohome" "$WORK/derp"
    envs=(HOME="$WORK/gohome" PATH="$(dirname "$GO_BIN"):/usr/local/bin:/usr/bin:/bin"
          GOPATH="$WORK/gopath" GOMODCACHE="$WORK/gopath/pkg/mod" GOCACHE="$WORK/gocache"
          GOBIN="$WORK/derp" GOPROXY="$GOPROXY_URL" GOSUMDB="$GO_SUMDB"
          GOTOOLCHAIN=auto GOFLAGS=-modcacherw CGO_ENABLED=0)
    while :; do
        note "编译 $mod（需下载依赖，约数分钟）"
        if env -i "${envs[@]}" "$GO_BIN" install -trimpath -ldflags='-s -w' "$mod"; then break; fi
        if [[ $mod != *@latest ]] && yesno '编译失败，改用 derper@latest 重试？' y; then
            mod=tailscale.com/cmd/derper@latest
            continue
        fi
        if yesno '编译失败，重试？' y; then continue; fi
        die 'derper 编译失败，请检查 Go 模块下载方式（GOPROXY）是否可访问；中国大陆服务器可改选 goproxy.cn。'
    done
    [[ -x $WORK/derp/derper ]] || die '未找到编译生成的 derper。'
    py elf-arch "$WORK/derp/derper" "$ARCH"
}

stage_derp() {
    prepare_go
    # 不经代理（direct）时，Go 直接从源码仓库拉取依赖，需要 git
    if [[ $GOPROXY_URL == direct ]] && ! command -v git >/dev/null 2>&1; then
        note '安装 git（不经代理下载 Go 模块需要）'
        pkg_install git || die 'git 安装失败（见上方输出）。'
    fi
    build_derper
    make_derp_cert "$WORK/derp/cert"
    ok 'derper 程序与自签证书已准备好'
}

stage_all() {
    PHASE='下载并校验安装包'
    step '下载并校验安装包'
    stage_tailscale
    if (( WANT_DERP )); then stage_derp; fi
    return 0
}

# ----------------------------------------------------------- 安装阶段 ----
apply_hostname() {
    if (( ! CHANGE_HOST )); then return 0; fi
    PHASE='修改主机名'
    step '修改主机名'
    py hosts /etc/hosts "$WORK/hosts.new" "$NEW_HOST"
    # 通过原文件写入，保留 /etc/hosts 的权限与可能存在的挂载
    cat "$WORK/hosts.new" > /etc/hosts
    hostnamectl set-hostname "$NEW_HOST"
    [[ $(hostnamectl --static) == "$NEW_HOST" ]] || die '主机名修改后与输入不一致，请检查 hostnamectl。'
    if (( PRESERVE_CLOUD )); then
        install -d -m 755 /etc/cloud/cloud.cfg.d
        printf '# Written by deploy.sh: keep the manually set hostname across reboots.\npreserve_hostname: true\nmanage_etc_hosts: false\n' \
            > /etc/cloud/cloud.cfg.d/99-deploy-preserve-hostname.cfg
        chmod 644 /etc/cloud/cloud.cfg.d/99-deploy-preserve-hostname.cfg
    fi
    ok "主机名已改为 $NEW_HOST"
}

# ------------------------------------------------------------------- BBR ----
# 默认开启 TCP BBR，不询问：改善 DERP（TCP）中继流量。
# 在启动服务前执行，让之后建立的连接都使用 BBR。系统不支持时只提示，不中断部署。
enable_bbr() {
    PHASE='开启 BBR'
    step '开启 TCP BBR'
    modprobe tcp_bbr >/dev/null 2>&1 || true
    { printf 'fq\n' > /proc/sys/net/core/default_qdisc; } 2>/dev/null || true
    { printf 'bbr\n' > /proc/sys/net/ipv4/tcp_congestion_control; } 2>/dev/null || true
    if [[ $(cat /proc/sys/net/ipv4/tcp_congestion_control 2>/dev/null) != bbr ]]; then
        BBR_DESC='未开启（系统不支持）'
        warn '无法开启 BBR（内核不支持，或 OpenVZ / LXC 等容器不允许修改），已跳过，不影响部署。'
        return 0
    fi
    # 开机时自动加载模块并开启
    install -d -m 755 /etc/modules-load.d /etc/sysctl.d
    printf 'tcp_bbr\n' > /etc/modules-load.d/bbr.conf
    printf 'net.core.default_qdisc = fq\nnet.ipv4.tcp_congestion_control = bbr\n' > /etc/sysctl.d/99-bbr.conf
    chmod 644 /etc/modules-load.d/bbr.conf /etc/sysctl.d/99-bbr.conf
    BBR_DESC='已开启'
    ok 'BBR 已开启，重启后仍然有效'
}

ts_login() {
    local -a args
    # --reset：本机已登录过时（重新部署），按本次选择的设置覆盖，未列出的 up 参数恢复默认
    args=(up --reset "--hostname=$TS_HOSTNAME" "--advertise-tags=$TS_TAG" "--accept-dns=$(tf "$TS_ACCEPT_DNS")"
          "--ssh=$(tf "$TS_SSH")" --timeout=10m)
    if [[ $TS_LOGIN == key ]]; then
        printf '%s' "$TS_AUTHKEY" > "$WORK/ts-authkey"
        chmod 600 "$WORK/ts-authkey"
        args+=("--auth-key=file:$WORK/ts-authkey")
    else
        note '请在 10 分钟内用浏览器打开下方链接完成登录'
    fi
    while ! tailscale "${args[@]}"; do
        warn "Tailscale 登录未完成。提示 tags invalid or not permitted 时，先在 tailnet 策略的 tagOwners 中定义 $TS_TAG。"
        if ! yesno '重试？' y; then die 'Tailscale 未登录，部署已停止。'; fi
        if [[ $TS_LOGIN == key ]] && yesno '重新输入 auth key？' n; then
            ask_ts_authkey
            printf '%s' "$TS_AUTHKEY" > "$WORK/ts-authkey"
        fi
    done
    rm -f -- "$WORK/ts-authkey"
    TS_AUTHKEY=""
}

ts_relay() {
    local v
    v=$(ts_installed_version)
    if (( ! RELAY_ENABLE )); then
        # 未开启 Peer Relay：清空端口设置（tailscale set 的设置持久保存，up --reset 不会清除）
        if [[ -z $v ]] || ver_ge "$v" "$TS_MIN_RELAY"; then
            tailscale set --relay-server-port= >/dev/null 2>&1 || true
        fi
        return 0
    fi
    if [[ -n $v ]] && ! ver_ge "$v" "$TS_MIN_RELAY"; then
        warn "当前 Tailscale $v 不支持 Peer Relay（需要 $TS_MIN_RELAY 及以上），已跳过。"
        RELAY_ENABLE=0
        return 0
    fi
    tailscale set "--relay-server-port=$RELAY_PORT" || die '开启 Peer Relay 失败。'
    if (( RELAY_STATIC )); then
        tailscale set "--relay-server-static-endpoints=$SERVER_IP:$RELAY_PORT" || die '设置 Peer Relay 静态地址失败。'
    else
        # 不使用静态地址：清空该设置
        tailscale set --relay-server-static-endpoints= >/dev/null 2>&1 || true
    fi
    ok "Peer Relay 已开启：UDP $RELAY_PORT"
}

# 预先下载的安装包与 apt 已验证签名的索引核对 SHA256，一致则放入 apt 缓存（apt 按大小识别缓存，不重复下载）
ts_cache_deb() {
    local want dir=/var/cache/apt/archives/ D=""
    [[ -n $TS_DEB && -f $TS_DEB ]] || return 1
    want=$(apt-cache show "tailscale=$TS_DEB_VER" 2>/dev/null | sed -n 's/^SHA256: *//p' | head -n 1 || true)
    if [[ ${want,,} != "$TS_DEB_SHA" ]]; then
        warn '已下载的 Tailscale 安装包与软件源签名索引不一致，改由 apt 下载。'
        return 1
    fi
    eval "$(apt-config shell D Dir::Cache::Archives/d 2>/dev/null || true)"
    if [[ -n $D && -d $D ]]; then dir=${D%/}/; fi
    install -m 644 "$TS_DEB" "${dir}tailscale_${TS_DEB_VER}_${ARCH}.deb" || return 1
}

install_ts_apt() {
    install -m 644 "$WORK/ts/keyring.gpg" /usr/share/keyrings/tailscale-archive-keyring.gpg
    printf 'deb [signed-by=/usr/share/keyrings/tailscale-archive-keyring.gpg] https://pkgs.tailscale.com/stable/%s %s main\n' \
        "$OS_ID" "$CODENAME" > /etc/apt/sources.list.d/tailscale.list
    chmod 644 /etc/apt/sources.list.d/tailscale.list
    pkg_update force || warn '部分软件源更新失败（见上方输出），继续安装 Tailscale。'
    if ts_cache_deb; then
        note "安装 Tailscale ${TS_DEB_VER}（使用已下载的安装包）"
        pkg_install "tailscale=$TS_DEB_VER" || die 'Tailscale 安装失败（见上方输出）。'
    else
        note '安装 Tailscale（由 apt 下载）'
        pkg_install tailscale || die 'Tailscale 安装失败（见上方输出）。'
    fi
}

install_ts_dnf() {
    install -m 644 "$WORK/ts/repos/tailscale.repo" /etc/yum.repos.d/tailscale.repo
    note "安装 Tailscale $TS_TARGET_VER"
    pkg_install "tailscale-$TS_TARGET_VER" || die 'Tailscale 安装失败（见上方输出）。'
}

install_tailscale() {
    local i
    PHASE='安装 Tailscale'
    step '安装并登录 Tailscale'
    case $TS_SRC in
        repo) "install_ts_$PKG" ;;
        local|static)
            install -m 755 "$WORK/ts/tailscaled" /usr/sbin/tailscaled
            install -m 755 "$WORK/ts/tailscale" /usr/bin/tailscale
            install -m 644 "$WORK/ts/tailscaled.service" /etc/systemd/system/tailscaled.service
            install -m 644 "$WORK/ts/tailscaled.defaults" /etc/default/tailscaled
            fix_labels /usr/sbin/tailscaled /usr/bin/tailscale /etc/systemd/system/tailscaled.service /etc/default/tailscaled
            ;;
    esac
    py set-env /etc/default/tailscaled PORT "$TS_PORT"
    systemctl daemon-reload
    systemctl enable tailscaled.service >/dev/null 2>&1 || warn '无法设置 tailscaled 开机自启，请检查 systemctl status tailscaled。'
    systemctl restart tailscaled.service || die 'tailscaled 启动失败，请查看 journalctl -u tailscaled。'
    for i in $(seq 1 30); do
        if [[ -S /run/tailscale/tailscaled.sock ]] && tailscale version >/dev/null 2>&1; then break; fi
        sleep 1
    done
    TS_INSTALLED_VER=$(ts_installed_version)
    note "Tailscale 版本：${TS_INSTALLED_VER:-未知}"
    ts_login
    ts_relay
    TS_IP4=""
    for i in $(seq 1 20); do
        TS_IP4=$(tailscale ip -4 2>/dev/null | head -n 1 || true)
        if [[ $TS_IP4 =~ ^100\.[0-9.]+$ ]]; then break; fi
        TS_IP4=""
        sleep 1
    done
    [[ -n $TS_IP4 ]] || die '无法获取本机的 Tailscale IPv4 地址。'
    ts_self_info
    ok "Tailscale 已登录：$TS_HOSTNAME（$TS_IP4）"
}

# 本机是否带 $TS_TAG 标签，以及 tailnet 的登录账号（写入 ACL tests）
ts_self_info() {
    local info
    TS_TAGGED=0; TS_OWNER=""
    info=$(tailscale status --json 2>/dev/null | py ts-self "$TS_TAG" 2>/dev/null || true)
    if [[ ${info%%$'\n'*} == 1 ]]; then TS_TAGGED=1; fi
    if [[ $info == *$'\n'* ]]; then TS_OWNER=${info#*$'\n'}; fi
    if (( ! TS_TAGGED )); then
        warn "本机未带标签 $TS_TAG，导出的 ACL 规则不会作用于本机；请在后台 Machines 页为本机添加该标签。"
    fi
    if [[ -z $TS_OWNER ]]; then
        warn '未能识别 tailnet 登录账号，导出的 ACL 中 tests 段为注释状态。'
    fi
}

write_derper_unit() {
    local user_lines="" caps=""
    if [[ $DERP_USER == derper ]]; then
        user_lines=$'User=derper\nGroup=derper'
        caps=$(cap_lines "$DERP_PORT")
    fi
    cat <<EOF
[Unit]
Description=Tailscale DERP relay server (deploy.sh)
Wants=network-online.target tailscaled.service
After=network-online.target tailscaled.service

[Service]
Type=simple
${user_lines}
Environment=HOME=/var/lib/derper
StateDirectory=derper
StateDirectoryMode=0700
ExecStart=/usr/local/bin/derper -c /var/lib/derper/derper.key -a :${DERP_PORT} -http-port -1 -stun-port ${STUN_PORT} -hostname ${SERVER_IP} -certmode manual -certdir /etc/derper/certs -verify-clients
Restart=on-failure
RestartSec=5
TimeoutStopSec=15
UMask=0077
LimitNOFILE=1048576
NoNewPrivileges=true
PrivateTmp=true
ProtectHome=true
ProtectSystem=strict
ReadOnlyPaths=/etc/derper
RestrictAddressFamilies=AF_INET AF_INET6 AF_UNIX AF_NETLINK
${caps}

[Install]
WantedBy=multi-user.target
EOF
}

derp_selfcheck() {
    local i got page
    for i in $(seq 1 20); do
        if systemctl is-active --quiet derper.service; then
            got=$(timeout 5 openssl s_client -connect "127.0.0.1:$DERP_PORT" </dev/null 2>/dev/null \
                  | openssl x509 -outform DER 2>/dev/null | sha256sum | awk '{print $1}' || true)
            page=$(curl --noproxy '*' -fsk --max-time 5 "https://127.0.0.1:$DERP_PORT/" 2>/dev/null || true)
            if [[ "sha256-raw:$got" == "$DERP_CERTNAME" && $page == *DERP* ]]; then return 0; fi
        fi
        sleep 1
    done
    return 1
}

install_derper() {
    local crt=/etc/derper/certs/$SERVER_IP.crt key=/etc/derper/certs/$SERVER_IP.key
    PHASE='安装 DERP 中继'
    step '安装自建 DERP 中继'
    ensure_system_user derper
    install -d -o root -g derper -m 750 /etc/derper /etc/derper/certs
    install -m 755 "$WORK/derp/derper" /usr/local/bin/derper
    install -o root -g derper -m 644 "$WORK/derp/cert/$SERVER_IP.crt" "$crt"
    install -o root -g derper -m 640 "$WORK/derp/cert/$SERVER_IP.key" "$key"
    DERP_USER=derper
    if ! runuser -u derper -- tailscale status --json >/dev/null 2>&1; then
        warn 'derper 账户无法访问 tailscaled（--verify-clients 需要），改为以 root 运行。'
        DERP_USER=root
    fi
    write_derper_unit > "$WORK/derper.service"
    install -m 644 "$WORK/derper.service" /etc/systemd/system/derper.service
    fix_labels /usr/local/bin/derper /etc/derper /etc/systemd/system/derper.service
    systemctl daemon-reload
    # restart：重新部署时让已在运行的 derper 加载新程序与新证书
    systemctl restart derper.service || die 'derper 启动失败，请查看 journalctl -u derper。'
    if ! derp_selfcheck; then
        journalctl -u derper.service -n 20 --no-pager >&2 || true
        die 'DERP 自检失败（HTTPS 无响应，或证书指纹与预期不符）。'
    fi
    systemctl enable derper.service >/dev/null 2>&1
    ok "DERP 已运行：HTTPS TCP $DERP_PORT，STUN UDP $STUN_PORT（运行身份：$DERP_USER）"
}

keep_go_install() {
    if (( ! KEEP_GO )); then return 0; fi
    if [[ -e /usr/local/go ]]; then
        warn '/usr/local/go 已存在，未覆盖，本次编译用的 Go 不保留。'
        return 0
    fi
    mv "$WORK/goroot/go" /usr/local/go
    # 解压时目录按 umask 077 建为 0700，放开读取与进入权限，其他用户才能使用 Go
    chmod -R go=rX /usr/local/go
    printf 'export PATH="$PATH:/usr/local/go/bin"\n' > /etc/profile.d/go-path.sh
    chmod 644 /etc/profile.d/go-path.sh
    ok 'Go 已保留到 /usr/local/go（重新登录后生效）'
}

# ------------------------------------------------------------ 导出与报告 ----
# 每个组件部署完成后立即导出对应文件，并刷新部署摘要
export_dir() {
    if (( ! EXPORTED )); then
        project_dir_free "$PROJECT" || die "$EXPORT_ROOT 已被其他程序占用（不是本脚本的导出目录），未写入。"
        install -d -m 700 "$EXPORT_ROOT"
        printf '由 deploy.sh 创建的导出目录（含网络配置信息）。\n' > "$EXPORT_ROOT/$EXPORT_MARK"
    fi
    EXPORTED=1
}

export_acl() {
    PHASE='导出 Tailscale ACL'
    export_dir
    render_acl "$EXPORT_ROOT/tailscale-acl.json"
    chmod 600 "$EXPORT_ROOT/tailscale-acl.json"
    ok "已导出：$EXPORT_ROOT/tailscale-acl.json"
    if (( DONE_DERP )); then
        render_region "$EXPORT_ROOT/derp-region-$DERP_REGION_ID.txt"
        chmod 600 "$EXPORT_ROOT/derp-region-$DERP_REGION_ID.txt"
        ok "已导出：$EXPORT_ROOT/derp-region-$DERP_REGION_ID.txt"
    fi
}

svc_state() { systemctl is-active "$1" 2>/dev/null || true; }

write_summary_file() {
    local f="$EXPORT_ROOT/部署摘要.txt" n=1
    local -a pending=()
    export_dir
    if (( ! DONE_TS )); then pending+=(Tailscale); fi
    if (( WANT_DERP && ! DONE_DERP )); then pending+=(DERP); fi
    {
        printf '部署摘要（%s）\n' "$(date '+%Y-%m-%d %H:%M:%S')"
        printf '==================================================\n'
        printf '  项目名称     : %s\n' "$PROJECT"
        printf '  主机名       : %s\n' "$NEW_HOST"
        if [[ -n $SERVER_IP ]]; then printf '  公网 IPv4    : %s\n' "$SERVER_IP"; fi
        printf '  TCP BBR      : %s\n' "$BBR_DESC"
        if (( DONE_TS )); then
            printf '\n[Tailscale %s] 服务状态：%s\n' "$TS_INSTALLED_VER" "$(svc_state tailscaled.service)"
            printf '  tailnet 名称 : %s；Tailscale IP：%s；标签：%s\n' "$TS_HOSTNAME" "$TS_IP4" \
                "$( if (( TS_TAGGED )); then printf '%s' "$TS_TAG"; else printf '无（需在后台添加 %s）' "$TS_TAG"; fi )"
            printf '  直连端口     : UDP %s；Peer Relay：%s\n' "$TS_PORT" "$( if (( RELAY_ENABLE )); then printf 'UDP %s' "$RELAY_PORT"; else printf '未开启'; fi )"
            if [[ -f $EXPORT_ROOT/tailscale-acl.json ]]; then printf '  ACL 策略文件 : %s/tailscale-acl.json\n' "$EXPORT_ROOT"; fi
        fi
        if (( DONE_DERP )); then
            printf '\n[DERP] 服务状态：%s（运行身份：%s）\n' "$(svc_state derper.service)" "$DERP_USER"
            printf '  HTTPS        : %s:%s（TCP）；STUN：%s:%s（UDP）\n' "$SERVER_IP" "$DERP_PORT" "$SERVER_IP" "$STUN_PORT"
            if [[ $DERP_IPV6 != none ]]; then printf '  IPv6         : %s\n' "$DERP_IPV6"; fi
            printf '  RegionID     : %s；证书指纹：%s\n' "$DERP_REGION_ID" "$DERP_CERTNAME"
            printf '  区域片段     : %s/derp-region-%s.txt（多台 VPS 合并 derpMap 用）\n' "$EXPORT_ROOT" "$DERP_REGION_ID"
        fi
        if (( ${#FW_OPENED[@]} )); then
            printf '\n  本机防火墙   : %s 已放行：%s' "$(fw_active)" "${FW_OPENED[0]}"
            if (( ${#FW_OPENED[@]} > 1 )); then printf '、%s' "${FW_OPENED[@]:1}"; fi
            printf '\n'
        fi
        if (( ${#pending[@]} )); then printf '\n尚未完成：%s\n' "${pending[*]}"; fi
        printf '\n'
        firewall_text
        printf '\n下一步：\n'
        printf '  %d. 在服务商云防火墙 / 安全组按上表放行入站端口。\n' "$((n++))"
        printf '  %d. 用 scp / SFTP / WinSCP 下载 %s 中的文件。\n' "$((n++))" "$EXPORT_ROOT"
        if (( DONE_TS && ! TS_TAGGED )); then
            printf '  %d. Tailscale：在 https://login.tailscale.com/admin/machines 为 %s 添加标签 %s，并选择 Disable key expiry。\n' "$((n++))" "$TS_HOSTNAME" "$TS_TAG"
        fi
        if [[ -f $EXPORT_ROOT/tailscale-acl.json ]] && (( DONE_TS )); then
            printf '  %d. Tailscale：打开 https://login.tailscale.com/admin/acls ，用 tailscale-acl.json 替换全部内容并保存（会覆盖现有策略）。\n' "$((n++))"
            if (( DONE_DERP )); then
                printf '     已为其他 VPS 配置过策略时，不要替换，仅将 derp-region-%s.txt 合并到 derpMap → Regions。\n' "$DERP_REGION_ID"
            fi
            if [[ -z $TS_OWNER ]]; then
                printf '     未能识别登录账号，tests 段为注释状态，按文件中的说明填写后启用。\n'
            fi
        fi
        if (( DONE_TS )); then
            printf '  %d. 在 tailnet 内其他设备上验证：\n' "$((n++))"
            if (( DONE_DERP )); then printf '       tailscale netcheck                   # 应列出 %s 及延迟\n' "$DERP_REGION_NAME"; fi
            printf '       tailscale ping %s\n' "$TS_HOSTNAME"
            if (( RELAY_ENABLE )); then printf '       tailscale status | grep peer-relay   # 经本机中继时可见\n'; fi
        fi
        printf '  %d. %s 含网络配置信息，下载后删除：rm -rf %s\n' "$((n++))" "$EXPORT_ROOT" "$EXPORT_ROOT"
    } > "$f"
    chmod 600 "$f"
}

# ----------------------------------------------------------------- 自检 ----
self_test() {
    local r a f
    set -Eeuo pipefail
    umask 077
    command -v python3 >/dev/null 2>&1 || die '自检需要 python3。'
    command -v openssl >/dev/null 2>&1 || die '自检需要 openssl。'
    WORK=$(mktemp -d)
    trap on_exit EXIT
    trap 'fail_trap "$?" "$LINENO"' ERR
    make_helper
    PHASE='自检'
    SERVER_IP=203.0.113.10; ARCH=amd64; NEW_HOST=test-server; PROJECT=test-proj
    for f in debian:12:apt debian:13:apt ubuntu:22.04:apt ubuntu:24.04:apt ubuntu:26.04:apt \
             almalinux:9.7:dnf almalinux:10.1:dnf; do
        IFS=: read -r r a f <<<"$f"
        [[ $(os_pkg "$r" "$a") == "$f" ]] || die "自检异常：$r $a 未被识别为支持的系统。"
    done
    ! os_pkg debian 11 >/dev/null || die '自检异常：不支持的系统被接受。'
    ! os_pkg almalinux 8.10 >/dev/null || die '自检异常：不支持的系统被接受。'

    # 项目名称与导出目录
    [[ $(label_clean 'My VPS_01!') == My-VPS-01 ]] || die '自检异常：项目名称清理不正确。'
    [[ $(label_clean '...') == server ]] || die '自检异常：空项目名称未使用默认值。'
    label_valid node-01 || die '自检异常：合法项目名称被拒绝。'
    ! label_valid 'bad;name' || die '自检异常：非法项目名称被接受。'
    ! label_valid '-bad' || die '自检异常：以连字符开头的项目名称被接受。'
    install -d "$WORK/root/mine" "$WORK/root/other"
    : > "$WORK/root/mine/$EXPORT_MARK"
    project_dir_free new "$WORK/root" || die '自检异常：不存在的导出目录被拒绝。'
    project_dir_free mine "$WORK/root" || die '自检异常：本脚本的导出目录被拒绝。'
    ! project_dir_free other "$WORK/root" || die '自检异常：其他程序的目录被当成导出目录。'

    DERP_CERT_DAYS=3650
    make_derp_cert "$WORK/derp/cert"
    [[ $DERP_CERTNAME == "sha256-raw:$(py cert-sha256 "$WORK/derp/cert/$SERVER_IP.crt")" ]] || die '自检异常：证书指纹不一致。'

    TS_HOSTNAME=test-server; TS_IP4=100.64.0.1; RELAY_ENABLE=1; WANT_DERP=1; DERP_OMIT=0
    DERP_REGION_ID=901; DERP_REGION_CODE=test; DERP_REGION_NAME='Test DERP'; DERP_PORT=8443; STUN_PORT=3478
    DERP_IPV6=2001:db8::10; TS_OWNER=owner@example.com
    render_acl "$WORK/acl.json"
    render_region "$WORK/derp-region-901.txt"
    grep -q '"owner@example.com:3389"' "$WORK/acl.json" || die '自检异常：ACL 缺少 tests。'
    RELAY_ENABLE=0; WANT_DERP=0; DERP_IPV6=none; TS_OWNER=''
    render_acl "$WORK/acl-min.json"
    grep -q '^	// "tests": \[' "$WORK/acl-min.json" || die '自检异常：未识别登录账号时 tests 应为注释。'
    py ipv6 2001:4860:4860::8888 || die '自检异常：公网 IPv6 校验失败。'
    ! py ipv6 fd00::1 || die '自检异常：内网 IPv6 被当成公网地址。'
    [[ $(printf '{"Self":{"Tags":["tag:relay"],"UserID":2},"User":{"1":{"LoginName":"owner@example.com"},"2":{"LoginName":"tagged-devices"}}}' \
        | py ts-self tag:relay) == $'1\nowner@example.com' ]] || die '自检异常：标签与登录账号识别不正确。'

    printf '127.0.0.1 localhost\n127.0.1.1 debian alias\n::1 localhost ip6-localhost\n10.0.0.2 keep-me # custom\n' > "$WORK/hosts.in"
    py hosts "$WORK/hosts.in" "$WORK/hosts.out" newhost
    grep -q $'^127.0.1.1\tnewhost debian alias$' "$WORK/hosts.out" || die '自检异常：hosts 处理结果不正确。'
    grep -q '10.0.0.2 keep-me # custom' "$WORK/hosts.out" || die '自检异常：hosts 丢失了自定义条目。'
    ! py ipv4 10.0.0.1 || die '自检异常：私有地址被当成公网地址。'
    ! py ipv4 100.64.0.1 || die '自检异常：CGNAT 地址被当成公网地址。'
    py ipv4 8.8.8.8 || die '自检异常：公网地址校验失败。'
    py hostname-valid 'node-01' || die '自检异常：合法主机名被拒绝。'
    ! py hostname-valid 'bad;name' || die '自检异常：非法主机名被接受。'
    ok '自检通过：系统识别、项目名称与导出目录、DERP 证书指纹、Tailscale ACL、hosts 与输入校验'
    printf '自检不修改系统，不测试网络连通性。\n'
}

# ------------------------------------------------------------------ 主流程 ----
usage() {
    printf '用法：\n'
    printf '  bash deploy.sh               交互式部署 Tailscale（Peer Relay、自建 DERP）\n'
    printf '  bash deploy.sh --self-test   在临时目录生成配置并自检，不修改系统\n'
    printf '  bash deploy.sh --help        显示本帮助\n'
    printf '支持 %s（amd64、arm64），需要 root 在交互式终端运行。\n' "$OS_SUPPORTED"
    printf '离线包放在脚本同一目录即可识别，详见 README.md。\n'
}

main() {
    set -Eeuo pipefail
    umask 077
    preflight
    WORK=$(mktemp -d /root/.deploy-work.XXXXXXXX)
    trap on_exit EXIT
    trap 'fail_trap "$?" "$LINENO"' ERR
    trap 'exit 130' INT
    trap 'exit 143' TERM
    trap 'exit 129' HUP

    banner 'Tailscale 一键部署'

    step '准备工作'
    note "系统：${OS_NAME:-未知} / $ARCH"
    update_sources
    ensure_base_deps
    make_helper
    scan_offline

    PHASE='收集部署选项'
    collect_project
    collect_hostname
    collect_components
    if (( WANT_DERP )); then ensure_server_ip; fi
    collect_tailscale
    if (( WANT_DERP )); then collect_derp; fi

    show_summary
    if ! yesno '开始部署？' y; then
        note '已取消，未部署任何组件'
        exit 0
    fi

    stage_all

    PHASE='安装系统组件'
    apply_hostname
    enable_bbr
    install_tailscale
    setup_firewall ts
    DONE_TS=1
    if (( ! WANT_DERP )); then export_acl; fi
    write_summary_file
    if (( WANT_DERP )); then
        install_derper
        setup_firewall derp
        DONE_DERP=1
        export_acl
        write_summary_file
    fi
    if (( WANT_DERP )); then keep_go_install; fi
    write_summary_file

    PHASE='完成'
    frame_open '部署完成' "$GREEN$BOLD"
    tail -n +3 "$EXPORT_ROOT/部署摘要.txt"
    frame_close "$GREEN$BOLD"
}

if [[ ${BASH_SOURCE[0]} == "$0" ]]; then
    case ${1-} in
        '') main ;;
        --self-test) self_test ;;
        -h|--help) usage ;;
        *) usage; exit 2 ;;
    esac
fi
