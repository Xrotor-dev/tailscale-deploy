# Tailscale 一键部署

VPS 部署脚本。Tailscale 节点为必选组件，自建 DERP 中继为可选组件（frp 部署见 [frp-deploy](https://github.com/Xrotor-dev/frp-deploy)）：

| 组件 | 作用 |
|------|------|
| Tailscale 节点 | VPS 以标签 `tag:relay` 加入 tailnet，默认开启 Peer Relay |
| 自建 DERP | derper 中继，IP 自签证书 + 证书指纹校验，只允许本 tailnet 设备使用 |

## 一键部署

以 root 登录 VPS 后执行：

```bash
wget -O deploy.sh https://raw.githubusercontent.com/Xrotor-dev/tailscale-deploy/main/deploy.sh && bash deploy.sh
```

没有 wget 时：

```bash
curl -fsSL -o deploy.sh https://raw.githubusercontent.com/Xrotor-dev/tailscale-deploy/main/deploy.sh && bash deploy.sh
```

- 系统：Debian 12 / 13，Ubuntu 22.04 / 24.04 / 26.04，AlmaLinux 9 / 10；amd64 / arm64；部署时默认开启 TCP BBR（系统不支持时自动跳过）；建议在 `tmux` / `screen` 中运行
- 部署 Tailscale 前，先在 tailnet 策略中定义标签 `tag:relay`（见下节），否则登录失败
- 按提示填写项目名称、选择是否部署 DERP 与各项参数，回车使用默认值；确认摘要后才开始部署
- 不支持 `curl ... | bash` 方式执行（交互输入需要终端）
- 系统更新、防火墙与 SSH 加固请先用 [server-hardening](https://github.com/Xrotor-dev/server-hardening) 完成

## 部署前：定义标签

在 <https://login.tailscale.com/admin/acls> 的现有策略中加入（已有 `tagOwners` 时只加其中一行）并保存：

```jsonc
"tagOwners": {
	"tag:relay": ["autogroup:admin"],
},
```

浏览器登录与 auth key 均可；auth key 可在 Settings → Keys 生成时直接选择标签 `tag:relay`。

## 放行端口

| 用途 | 端口（默认） | 要求 |
|------|------|------|
| tailscaled 直连 | UDP 41641 | 建议 |
| Peer Relay | UDP 40000 | 开启时必须 |
| DERP HTTPS | TCP 8443 | 部署 DERP 时必须 |
| DERP STUN | UDP 3478 | 部署 DERP 时必须 |
| ICMP | — | 部署 DERP 时必须（入站与出站） |

- 在服务商云防火墙 / 安全组放行；UDP 端口按 UDP 协议放行；DERP 使用 IPv6 时同时放行 IPv6
- 本机 UFW 或 firewalld 已启用时，脚本在各组件部署完成后自动放行对应端口（UFW 规则注释 `tailscale-deploy:组件`，firewalld 服务名 `tailscale-deploy-组件`，组件为 `ts` / `derp`）

## 部署后

导出文件在 `/root/<项目名称>/`（含网络配置信息，下载后删除：`rm -rf /root/<项目名称>`）：

| 文件 | 内容 |
|------|------|
| `tailscale-acl.json` | 完整的 tailnet 策略 |
| `derp-region-<RegionID>.txt` | 本机的 DERP 区域片段，多台 VPS 合并用 |
| `部署摘要.txt` | 服务状态、地址、放行清单、后续步骤 |

### Tailscale 策略

- 第一台 VPS：在 <https://login.tailscale.com/admin/acls> 用 `tailscale-acl.json` 替换全部内容并保存（会覆盖现有策略）
- 其余各台：只把各自的 `derp-region-<RegionID>.txt` 粘贴到 `derpMap` → `Regions`，与已有区域用逗号分隔；RegionID 不能重复

| 段落 | 作用 |
|------|------|
| `grants` | 本人设备之间互通；本人设备可连接 VPS 的 TCP 22 与使用 Peer Relay；VPS 不能主动连接本人设备 |
| `ssh` | Tailscale SSH 官方默认规则（登录前需浏览器确认身份） |
| `derpMap` | 自建 DERP 区域，`CertName` 固定证书指纹 |
| `tests` | 保存时检查 VPS 不能连接本人设备的 22 / 445 / 3389 / 5900；未识别登录账号时为注释状态 |

在 tailnet 内其他设备上验证：

```bash
tailscale netcheck                   # 应列出自建 DERP 区域及延迟
tailscale ping <VPS 的 tailnet 名称>
tailscale status | grep peer-relay   # 经本机中继时可见
```

## 下载来源与离线包

| 内容 | 可选来源（第一项为默认） |
|------|------|
| Go（编译 derper） | `go.dev`、`golang.google.cn`、中科大镜像、南京大学镜像、自定义 |
| Go 模块（GOPROXY） | 默认 `proxy.golang.org`（Go 官方）、不经代理（direct，需要 git）、`goproxy.cn`、`goproxy.io`、自定义 |
| Tailscale | 官方软件源（APT / RPM）、官方静态包 |

在线下载均校验官方 SHA256（RPM 软件源校验 GPG 签名，Go 模块经官方校验数据库校验）。服务器无法访问时，把下列文件放在 `deploy.sh` 同一目录，启动时自动识别（离线包不做来源校验）：

| 文件名 | 用途 |
|------|------|
| `tailscale_<版本>_amd64.tgz` | Tailscale 静态包 |
| `go<版本>.linux-amd64.tar.gz` | 编译 derper 用的 Go |

arm64 服务器把 `_amd64.tgz`、`linux-amd64` 中的 amd64 替换为 arm64。

## 常用命令

| 命令 | 说明 |
|------|------|
| `bash deploy.sh` | 重新部署（DERP 证书更换，需更新 `derpMap`） |
| `bash deploy.sh --self-test` | 只在临时目录生成配置并自检，不修改系统 |
| `journalctl -u derper -f` | DERP 日志 |
| `tailscale status` | Tailscale 状态 |

## 文件位置

| 用途 | 路径 |
|------|------|
| DERP | `/etc/derper/`、`/var/lib/derper/`、`/usr/local/bin/derper`、`/etc/systemd/system/derper.service` |
| Tailscale 端口 | `/etc/default/tailscaled`（`PORT`） |
| TCP BBR 设置（系统全局，卸载时保留） | `/etc/sysctl.d/99-bbr.conf`、`/etc/modules-load.d/bbr.conf` |
| 导出文件 | `/root/<项目名称>/` |

## 卸载

DERP：

```bash
systemctl disable --now derper && rm -f /etc/systemd/system/derper.service /usr/local/bin/derper && rm -rf /etc/derper /var/lib/derper && userdel derper
```

Tailscale：先执行 `tailscale logout`，从软件源安装时再执行 `apt-get purge -y tailscale`（AlmaLinux 为 `dnf remove -y tailscale`）；然后在后台 Machines 页删除该 VPS，并从 `derpMap` 中删除其区域。

UFW：`ufw status numbered` 查看注释为 `tailscale-deploy:…` 的规则，用 `ufw delete <编号>` 逐条删除。

firewalld：对 `tailscale-deploy-ts` 与 `tailscale-deploy-derp` 分别执行（未部署的组件跳过）：

```bash
firewall-cmd --permanent --remove-service=tailscale-deploy-ts && firewall-cmd --permanent --delete-service=tailscale-deploy-ts && firewall-cmd --reload
```

## 常见问题

**Tailscale 登录失败（tags invalid or not permitted）**：策略中尚未定义 `tag:relay`，按「部署前：定义标签」添加后重试。

**derper 编译失败**：编译时需要下载 Go 模块，失败时可按提示重试；中国大陆服务器无法访问 `proxy.golang.org`，重新部署时改选 `goproxy.cn`。
