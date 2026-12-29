# VPS Script Lite

面向日常 VPS 部署与维护的模块化脚本项目。

项目采用“一个管理入口、多个独立命令”的结构：管理入口只负责参数解析、固定命令登记、公共上下文和分发；每项实际功能原则上由一个公开入口脚本实现，复杂入口可拆为不单独分发的私有子模块。这样既能通过统一入口使用，也能单独运行、测试和排错。

> 当前版本为 0.14.2，提供网络、系统内核、重装与 DD、Swap、系统清理、访问、TLS 证书、代理、TCPing 探测监听、iperf3 测速服务端与服务器测试入口。支持演练的系统变更命令应先使用 `--dry-run` 并阅读对应恢复说明；内核变更需提前确认带外控制台或救援入口可用。重装与服务器测试会下载并运行第三方代码，不支持演练；重装在重启后可清除目标磁盘数据，服务器测试会产生明显 CPU/磁盘/网络负载。

应用、功能与 GitHub Release 分发统一使用 `0.14.2`。仓库根 `VERSION` 是规范版本源，tag 为 `v0.14.2`；发布资产、安装目录、`vpsctl self` 与命令行版本展示均使用同一版本号。

`v0.14.2` 修复在无任何现有 Swap 的 systemd 主机上执行 `system swap set` / `disable` 时，因 `systemctl list-unit-files --type=swap` 空结果返回退出码 `1` 而静默失败的问题，合并单元文件查询并在查询异常时输出明确错误。

`v0.14.1` 兼容多队列网卡的内核默认 `mq` 队列树，使 `network bbr --apply-live-qdisc` 在保留多队列结构的同时刷新默认子队列，改进守卫报错与 BBR 模块未加载状态展示，并补齐 `network dns` 的 systemd-networkd 自动 DNS 覆盖备份与恢复支持。

`v0.14.0` 移除整机备份、Docker 备份与恢复、备份仓库和 Fail2ban 管理入口。启用过定时备份的主机，请先按下方升级说明停用旧任务。本版还新增独立的 IX 多网卡中转脚本，并将 DNSPod 的证书签发和续期统一到腾讯云 DNS API。

`v0.13.0` 新增 `vpsctl network tune` 和 PO0 单文件调优入口，提供 TCP 缓冲区估算与手动设置、网卡总出口整形、端口总额及每条 TCP 流限速。三项功能独立配置并可叠加，支持演练、持久化、失败回滚、旧优化服务接管与 BBR 队列保护。需要 Linux/systemd、Python 3.9 或更新版本；安装或升级管理器不会自动应用网络参数。用法及实际验收范围见[网络调优](docs/network-tuning.md)。

`v0.12.2` 修复 BIOS GRUB 安装/修复时，已有签名 EFI 模块必须随 `grub-common` 升级却被拒绝的问题。仅允许受信来源、未锁定且精确依赖匹配的配套升级，保留删除限制，并将原签名模块纳入备份和安装后校验。详见[系统内核管理](docs/kernel-management.md)及[真实验收记录](docs/kernel-grub-install-validation.md#2026-11-14已有签名-efi-模块的配套升级)。

`v0.12.0` 统一使用原生 nftables，移除 UFW/RFW 命令和发布资产，提供双栈访问控制、临时授权、连接防护及自动服务联动。升级管理器后，通过 `vpsctl network nftables enable` 备份旧状态、重建服务规则并退役旧后端；旧手工规则不会自动导入。接口与恢复说明见 [nftables 管理](docs/nftables-management.md)，真机验证范围见[验收记录](docs/nftables-validation.md)。

离线包继续覆盖 Debian 12/13、Ubuntu 22.04/24.04 的 amd64/arm64，共 8 种目标。构建时统一获取上游最新稳定程序和对应系统源依赖，支持离线首次安装、同版本补全、跨版本升级及缓存恢复。使用方法见[离线安装与更新](#离线安装与更新)，验证范围及 ARM 仿真限制见[离线验收记录](docs/offline-validation.md)。

## 文档

- [架构与目录](docs/architecture.md)：组件边界、调用关系和目录用途。
- [脚本开发规范](docs/script-conventions.md)：命名、接口、日志、退出码、安全与质量要求。
- [命令登记规范](docs/command-registry.md)：新增命令时必须维护的元数据和清单格式。
- [开发与验收流程](docs/development-workflow.md)：从设计、实现到测试和评审的流程。
- [主管理脚本与 UI](docs/manager-ui.md)：启动检测、菜单结构、非交互模式和扩展方式。
- [网络设置](docs/network-settings.md)：BBR、DNS、IP 地址族偏好、nftables 和网络调优的接口及恢复要求。
- TCP 缓冲区估算、网卡出口队列和源端口出口限速见[网络调优](docs/network-tuning.md)。
- [nftables 管理](docs/nftables-management.md)：防火墙规则、服务联动、临时租约与恢复边界。
- [系统内核管理](docs/kernel-management.md)：发行版官方内核与 XanMod BBRv3 的安装、固定默认版本、按版本卸载和恢复；另见[验收记录](docs/kernel-validation.md)。
- [系统重装与 DD](docs/reinstall-management.md)：Linux、Windows 与 RAW DD 快捷菜单、上游参数透传、取消重装及工具缓存清理。
- [Swap 管理](docs/swap-management.md)：内存与 Swap 状态、自动容量、磁盘 Swap 替换和关闭、开机配置及失败恢复。
- [系统清理](docs/system-clean.md)：脚本残留、按需功能包、软件包缓存、临时文件与归档 journal 的清理范围和演练；另见[验收记录](docs/system-clean-validation.md)。
- [代理管理](docs/proxy-management.md)：Xray/sing-box 内核、节点、出口关联、端口转发、订阅、证书、日志与时间同步。
- [代理机器接口](docs/proxy-machine-api.md)：可信本机 Agent 的 JSON 快照、版本冲突检查、原生变更与请求回执。
- [TCPing 测试站点](docs/tcping-management.md)：按需管理独立的 TCP 探测监听服务及其端口。
- [iperf3 测速服务端](docs/iperf3-management.md)：安装、更新、启停及卸载 TCP/UDP 测速服务，联动原生 nftables。
- [访问管理](docs/access-management.md)：用户、密码、公钥与 SSH 双端口验证事务、防火墙协同和恢复。
- [TLS 证书管理](docs/tls-management.md)：域名证书导入、ACME 申请与自动续期。
- [服务器测试](docs/server-testing.md)：NodeQuality 与 TcpQuality 的上游来源、负载、报告上传、清理和退出码边界。
- [优化评审与验收记录](docs/optimization-review-2026-09-30.md#当前处理状态)：已完成范围、剩余候选及各轮验证证据。
- [v0.13.0 发布验收](docs/release-0.13.0-validation.md)：网络调优、完整在线与离线资产、公开安装升级及恢复记录。
- [v0.12.2 发布记录](docs/release-0.12.2-validation.md)：签名 EFI GRUB 配套升级修复、完整构建资产及本次验证范围。
- [v0.12.1 发布验收](docs/release-0.12.1-validation.md)：Alpine 密钥访问、完整资产、离线系统依赖、实际升级和恢复记录。
- [v0.12.0 发布验收](docs/release-0.12.0-validation.md)：原生防火墙分发、8 个离线包、公开资产、实际升级和恢复记录。
- [v0.11.0 发布验收](docs/release-0.11.0-validation.md)：8 个离线包、公开资产、实际升级和恢复记录。
- [v0.10.0 发布验收](docs/release-0.10.0-validation.md)：备份功能分发、发布资产、实际升级和恢复记录。
- [v0.9.1 发布验收](docs/release-0.9.1-validation.md)：上一版系统清理、发布资产、实际升级和恢复记录。
- [v0.8.19 发布验收](docs/release-0.8.19-validation.md)：上一版统一服务自启查询、发布资产、实际升级和恢复记录。
- [v0.8.18 发布验收](docs/release-0.8.18-validation.md)：TCPing 首次安装提示修复、发布资产、实际升级和恢复记录。
- [v0.8.17 发布验收](docs/release-0.8.17-validation.md)：BIOS 环境 EFI 控制包替换、发布资产、安装升级和恢复记录。
- [v0.8.16 发布验收](docs/release-0.8.16-validation.md)：上一版 Btrfs 内核管理兼容、发布资产、安装升级和测试环境恢复记录。
- [v0.8.15 发布验收](docs/release-0.8.15-validation.md)：更早版本的发布资产、机器接口、实际升级、公开安装和测试环境恢复记录。
- [v0.8.14 发布验收](docs/release-0.8.14-validation.md)：更早版本的发布资产与验收记录。

## 安装

核心管理入口支持 Alpine Linux 3.20 及更新版本的 `x86_64`、`aarch64` 主机。最小化 Alpine 镜像应先安装启动和下载所需工具：

```bash
apk add --no-cache bash curl ca-certificates
```

这里的“核心支持”覆盖安装、自管理、环境检测、帮助、清单和命令分发，不代表每个领域功能都支持 Alpine/OpenRC/musl。关键功能边界如下：

| 功能 | Alpine 3.20+ 边界 |
| --- | --- |
| 核心管理入口 | `x86_64`、`aarch64` 支持；要求 Bash 4.4+，安装/更新需要 `curl` 和 CA 证书 |
| `network bbr` | 支持入口与依赖安装；实际变更仍要求内核暴露所选拥塞控制和 qdisc 能力 |
| `network dns` | 支持静态 `/etc/resolv.conf` 与 openresolv；检测到 Alpine DHCP 可能回写 plain 后端时，会在零写入状态拒绝并要求 openresolv，或明确禁用 udhcpc/dhcpcd 的 DNS hook |
| `network nftables` | 写操作要求内核提供 nftables，开机恢复支持 systemd/OpenRC；具体平台验证范围以当前验收记录为准 |
| `network tune` | Python 3 可用时提供只读查询和估算。实际调优要求 Linux/systemd 和相应内核能力 |
| `security access` | OpenRC 支持密钥添加/生成、自动启用公钥认证、root/密码登录策略及对应备份恢复；账户管理和 SSH 端口事务仍限 systemd，实际验收见[访问管理](docs/access-management.md) |
| `security tls` | 导入与查看支持 Alpine；续期 timer 需要 systemd；ACME 的 lego 二进制仅 `x86_64`/`aarch64` |
| `system kernel` | `status` 可只读查询当前运行内核；内核包及 GRUB 变更不支持 Alpine，仅支持 Debian/Ubuntu amd64 上的 APT/dpkg；自动切换限可识别的标准 GRUB 2 |
| `system reinstall` | Linux 上提供快捷菜单、上游参数透传、状态、取消和卸载；重装目标与安装依赖由运行时下载的官方 reinstall 决定 |
| `system swap` | 状态只读；变更要求可识别的 systemd/OpenRC swap 开机路径与普通磁盘 Swap，新文件所在文件系统限 ext2/3/4 或 XFS；不接管 zram 或独立管理器 |
| `system clean` | 软件包缓存使用 `apk --no-network cache clean`，缓存未启用时无需清理；`temp` 需可用的 systemd-tmpfiles，`journal` 需 journalctl，不因核心支持而保证这些工具存在 |
| `network ip-policy` | 不支持 Alpine 的 musl；该入口只管理 glibc `getaddrinfo()` 的 `/etc/gai.conf` 排序 |
| `service proxy` | 支持 OpenRC 与 systemd；具体内核、协议、架构和依赖仍按代理功能文档与运行时门禁判断 |
| `service tcping` | Linux 上支持 systemd 与 OpenRC `supervise-daemon`；运行需要 Python 3，帮助与状态可在没有服务管理器时查看 |
| `service iperf3` | systemd/OpenRC，使用系统软件源的 iperf3，帮助与状态可在没有服务管理器时查看；卸载保留软件包 |
| `test nodequality` / `test tcpquality` | vpsctl 包装入口要求 Linux/root，但运行时下载的第三方脚本会自行决定依赖和发行版兼容性；核心支持不构成其 Alpine 兼容承诺 |

在受支持的 Linux VPS 的 root shell 中可使用一行命令安装最新 GitHub Release：

```bash
curl -fsSL https://github.com/Runarry/vps-script-lite/releases/latest/download/vpsctl.sh | bash
```

仓库 `master` 的 `vpsctl.sh` 也会安装最新已发布版本，不会安装未发布的源码功能。它先读取 Release 清单、校验并运行同一版本的安装器，再由该安装器校验对应的包格式。若旧源码入口报 `unsupported manifest schema`，请改用上面的 Release 地址；该报错可能只是源码与已发布清单格式不同，不需要先卸载。

**自 v0.8.10 起采用 manifest schema 2，与 v0.8.9 按领域打包的 schema 1 不兼容。** v0.8.10 及之后的 schema 2 版本可通过 `vpsctl self update` 升级到 v0.14.2。从 v0.8.9 迁移时，请先下载并校验 v0.14.2 的安装器和 manifest，再运行 `vpsctl --non-interactive self uninstall --confirm-uninstall`（不加 `--purge`），然后执行新安装器。直接重跑安装器只会启动已有管理器；不要用旧版 `self update` 跨格式升级。普通卸载保留已部署服务、配置、功能状态和备份；反向迁移也使用普通卸载再安装。

旧版的整机和 Docker 定时备份独立于管理器，升级后仍可运行。若启用了这些任务，请在升级到 v0.14.0 前，以 root 在旧版中执行对应命令。

```bash
vpsctl --yes system backup uninstall
vpsctl --yes system backup-docker uninstall
```

卸载停用对应调度并移除未使用的运行副本，保留配置、凭据、仓库和已有备份。详见 [v0.13.0 备份文档](https://github.com/Runarry/vps-script-lite/blob/v0.13.0/docs/backup-management.md#定时执行和保留)。

安装后使用快捷命令 `vpsctl`。启动 `vpsctl` 只读取本地已安装内容，不联网检查更新；完成上述首次迁移后，需要查看或执行同格式分发更新时显式运行：

```text
vpsctl self status
vpsctl self update
vpsctl self update --version vX.Y.Z  # 替换为已发布的同格式版本
```

`curl | bash` 的初始执行信任边界包括 HTTPS、GitHub、仓库及 Release 发布权限，以及当前 `latest` 指向的 `vpsctl.sh`；同一 Release 中的校验清单只能在安装器已经开始执行后保护后续资产，不能倒过来证明安装器自身可信。更稳妥的方式是先下载安装器和清单，检查来源、版本、SHA-256 与脚本内容，再执行本地文件：

```bash
tmp_dir="$(mktemp -d)"
# v0.14.2 使用 schema 2；从 v0.8.9 迁移时先校验本版本安装器和清单。
base_url="https://github.com/Runarry/vps-script-lite/releases/download/v0.14.2"
curl -fL "$base_url/vpsctl.sh" -o "$tmp_dir/vpsctl.sh"
curl -fL "$base_url/vpsctl-manifest.tsv" -o "$tmp_dir/vpsctl-manifest.tsv"
awk -F '\t' '$1 == "asset" && $2 == "launcher" { print $4 "  vpsctl.sh" }' \
  "$tmp_dir/vpsctl-manifest.tsv" | (cd "$tmp_dir" && sha256sum -c -)
less "$tmp_dir/vpsctl.sh"
# 确认后在 root shell 中使用已校验的固定 tag manifest：
bash "$tmp_dir/vpsctl.sh" --verified-manifest "$tmp_dir/vpsctl-manifest.tsv"
```

固定安装布局为：

- 快捷入口：`/usr/local/bin/vpsctl`
- 不可变版本目录：`/usr/local/lib/vpsctl/releases/<version>/`
- 当前版本指针：`/usr/local/lib/vpsctl/current`
- 安装器、自更新和分发缓存元数据：`/var/lib/vpsctl/self/`

交互菜单内跨版本更新完整成功后，会自动进入新版本主菜单，保留 `--no-color` 和 `--no-clear`。同版本更新或取消操作继续当前菜单；self 操作返回 `30`、卸载已移除入口或当前版本指针时，结束旧菜单并保留退出码。

`self update` 跨版本更新完整提交成功后，会删除所有可验证归属的受管历史 release，仅保留当前版本，不保留自动回退版本；需要回退时重新安装指定 Release。新版本提交完成前发生失败时仍保留原版本；若提交后历史版本清理失败，新版本保持激活，命令报错并返回 `30`，下次成功跨版本更新会再次尝试清理。同版本更新不执行清理，默认在线更新只同步 self 缓存；临时目录、不受管或异常条目以及功能状态与备份均不在清理范围内。self manifest 和入口校验值是可恢复缓存，缺失或普通文件内容损坏不阻断更新与普通卸载；更新从当前已校验入口及 release manifest 保存临时回滚材料并修复缓存。当前代码或入口损坏、归属不明，以及这两项缓存路径为链接或异常文件类型仍会拒绝。

安装和更新不再保存 `/var/lib/vpsctl/self/vpsctl.sh` 副本。旧版本遗留的副本不会被读取、校验或同步，也不影响更新与普通卸载；`system clean vpsctl` 可清除经核验的旧普通文件，`self uninstall --purge` 仍会随 self 目录将其清除。

schema 2 分发中，`core` 仅包含入口、版本、环境检测、注册表、UI、分发逻辑（含离线资源支持）和 `self` 命令。默认在线安装时，每个非 self 公开命令单独发布 `<domain>-<action>` bundle，例如 `network-bbr`；首次执行功能（包括功能帮助）时才下载该功能及其固定共享依赖，浏览全局帮助、清单、环境、版本、菜单和 `self status` 不下载功能。所有功能依赖 `shared-command`；nftables、访问、TLS、代理、TCP 探测监听和 iperf3 另依赖 `shared-nftables`，两项服务器测试另依赖 `shared-server-test`。已缓存功能可离线重复使用；`service tcping uninstall` 与 `service iperf3 uninstall` 成功后只删除自身功能包缓存，下次调用会重新下载该包。默认在线跨版本 `self update` 只获取 manifest、安装器和 core，新版本的功能重新按需下载，不预取旧缓存。文件名、版本、SHA-256、路径和文件类型校验仍保留，失败临时下载不会成为有效缓存。

`network nftables` 还会缓存同版本的 `service-proxy` 脚本包，用于在移除旧 UFW 前更新已经安装的代理中转后台运行时。这项依赖只提供迁移所需脚本，不安装 Xray/sing-box 二进制或代理服务，也不重启现有代理。

如果旧版升级后启动报 `current/bin/vpsctl: Permission denied`，可能是 core 入口缺少执行位。可在 root shell 中恢复并检查：

```bash
chmod 0755 /usr/local/lib/vpsctl/current/bin/vpsctl
vpsctl --version
```

修复后的构建统一发布权限，升级在切换 `current` 前设置目录 `0755`、普通文件 `0644` 和入口 `0755`，设置失败则保留旧版本；安装器也会修复经校验后复用的版本目录。对应测试与恢复范围见[分发权限验收记录](docs/distribution-validation.md)。

卸载命令为：

```text
vpsctl --yes self uninstall
vpsctl --yes self uninstall --purge
```

普通卸载删除分发入口和已安装的分发文件，但不触碰 `/etc/vpsctl/`、功能状态与备份、各功能已经安装的组件或 `/usr/local/libexec/`。`--purge` 只扩大删除范围，额外删除 `/var/lib/vpsctl/self/` 中的 self 元数据。普通卸载和 purge 均只需一次授权：全局 `--yes`、兼容的 `--confirm-uninstall` 或 `--confirm-purge` 任一项即可；`--confirm-purge` 必须与 `--purge` 一起使用，否则返回 `2`。旧的 `--purge --confirm-uninstall --confirm-purge` 组合继续有效。未预先授权时，交互模式用一次提示说明并确认完整删除范围，非交互模式返回 `3`；交互取消返回 `130`。

### 离线安装与更新

Release 额外提供 8 个离线包：Debian 12、13 和 Ubuntu 22.04、24.04，各支持 `amd64`、`arm64`。文件名为 `vpsctl-offline-<VERSION>-<OS>-<OS_VERSION>-<ARCH>.tar.gz`，归档校验清单为 `vpsctl-offline-SHA256SUMS`；必须选择与目标主机系统、版本和架构一致的包，Alpine 不在离线包范围内。

在联网机器下载对应归档与校验清单，传到目标 VPS；下面以 Debian 13 / amd64 为例，`X.Y.Z` 替换为实际 Release 版本。确认归档校验通过后，解压到空目录并在 root shell 中执行：

```bash
sha256sum --ignore-missing --check vpsctl-offline-SHA256SUMS
mkdir -p /root/vpsctl-offline
tar -xzf vpsctl-offline-X.Y.Z-debian-13-amd64.tar.gz -C /root/vpsctl-offline
cd /root/vpsctl-offline
bash ./vpsctl.sh --offline-dir /root/vpsctl-offline
```

已有管理器支持该选项时，可从新包的绝对解压目录更新；`--yes` 用于预先授权，`--offline-dir` 与 `--version` 互斥，目标版本由包内清单确定。旧入口不认识该选项时，使用上面的包内安装器：

```bash
vpsctl --yes self update --offline-dir /root/vpsctl-offline
```

同版本导入可将在线安装补全为离线安装，但包内 manifest 必须与已安装版本完全一致；跨版本导入从本地更新全部项目 bundle。成功后资源保存在 `/usr/local/lib/vpsctl/releases/<version>/.offline/`，原归档与解压目录可以删除。清理或卸载功能包缓存后，再次调用会从这里恢复；本地资源缺失或校验失败会报错，不回退联网下载。未指定 `--offline-dir` 的 `self update` 仍按原有在线流程执行。

包内包含全部项目脚本，以及网络设置、nftables、SSH、Xray/sing-box、TCPing/iperf3、lego/TLS、Swap 和清理所需的上游资产与系统依赖。Xray、sing-box、lego 使用构建开始时分别解析的最新稳定版，同次构建各架构版本一致；离线调用仅能使用包内版本，请求其他 tag 或预发布通道会报错。系统包取自对应发行版构建时的软件源，并包含完整依赖闭包。导入资源不会预装全部功能依赖；功能仍按需从本地 APT 仓库安装依赖，非交互调用继续使用全局 `--install-deps` 授权。

离线包免去上述安装内容的外网下载，不改变服务本身的联网要求：ACME 申请与续期、DNS、NTP 和实际业务通信仍需可达的服务。内核、重装和第三方综合测试虽包含本项目入口，其外部依赖未纳入完整离线范围。构建流程见[Release 资产与发布流程](docs/development-workflow.md#4-release-资产与发布流程)。

## 从源码树运行主管理脚本

在 Linux VPS、WSL 或其他 Bash 4.4+ 的 GNU/Linux 环境中运行：

```text
bash bin/vpsctl
```

常用内置命令：

```text
bash bin/vpsctl env
bash bin/vpsctl list
bash bin/vpsctl --help
```

功能命令采用以下统一模型：

```text
vpsctl [global-options] <domain> <action> [command-options]
```

当前网络、安全、服务与服务器测试入口包括：

```text
bash bin/vpsctl network bbr status
bash bin/vpsctl network dns show
bash bin/vpsctl network ip-policy status
bash bin/vpsctl network nftables status
bash bin/vpsctl network tune status
bash bin/vpsctl system kernel status
bash bin/vpsctl system kernel install --type official --confirm-install INSTALL-KERNEL
bash bin/vpsctl system kernel switch --release RELEASE --confirm-switch SWITCH-KERNEL
bash bin/vpsctl system kernel uninstall --release RELEASE --confirm-uninstall REMOVE-KERNEL
bash bin/vpsctl system reinstall
bash bin/vpsctl system reinstall status
bash bin/vpsctl system reinstall run -- debian 13
bash bin/vpsctl system reinstall reset
bash bin/vpsctl --yes system reinstall uninstall
bash bin/vpsctl system swap status
bash bin/vpsctl --yes system swap set
bash bin/vpsctl --yes system swap set --size 2G
bash bin/vpsctl --yes system swap disable
bash bin/vpsctl system clean status
bash bin/vpsctl --yes --non-interactive system clean safe
bash bin/vpsctl security access status
bash bin/vpsctl security tls status
bash bin/vpsctl service proxy status
bash bin/vpsctl service proxy profiles
bash bin/vpsctl service proxy node core set --id NODE_ID --core xray --confirm-disruptive
bash bin/vpsctl service proxy relay status
bash bin/vpsctl service proxy dns show --json
bash bin/vpsctl service tcping status
bash bin/vpsctl service tcping start --port 18080
bash bin/vpsctl service tcping stop
bash bin/vpsctl --yes service tcping uninstall
bash bin/vpsctl --install-deps service iperf3 start --port 5201
bash bin/vpsctl service iperf3 status
bash bin/vpsctl service iperf3 stop
bash bin/vpsctl --yes service iperf3 uninstall
bash bin/vpsctl test nodequality
bash bin/vpsctl test tcpquality
```

`system reinstall` 无参数在交互 TTY 中进入快捷菜单；无 TTY 或设置 `--non-interactive` 时显示本地帮助。显式 `menu` 必须具备交互 TTY；独立入口 `bash commands/system/reinstall.sh` 提供相同流程。快捷菜单按编号选择常用 Linux、Windows 或 RAW DD 镜像，设置登录方式与端口，显示隐藏密码的摘要，并要求明确确认安装，默认拒绝；`--yes` 不能替代这次确认。

快捷安装的上游准备成功后，可选择立即重启、稍后重启（默认）或取消重装；选择立即重启即授权，不再追加确认，输入 `q` 或遇到 EOF 按稍后重启处理。直接 `run [--] <上游参数…>` 继续原样传递参数和退出状态，每次下载官方最新 reinstall，且不主动重启。失败时保留恢复材料；`uninstall` 仍先取消待执行的重装，再删除工具及专属缓存，重装后的 Linux 可重新安装 vpsctl 清理残留。常用版本、RAW 安装环境账户与最终镜像账户的区别、非交互方式及恢复边界见[系统重装与 DD](docs/reinstall-management.md)。

直接运行 `bash bin/vpsctl system kernel` 会进入内核管理菜单，按编号查看版本状态、安装/更新、固定默认启动版本或卸载指定版本。菜单默认推荐发行版官方标准内核；直接 CLI 省略 `--type` 时仍默认 XanMod，以兼容旧调用。Debian 还提供 Cloud，Ubuntu LTS 在适配候选存在时提供 HWE。安装不会删除旧内核，切换不会重启；应在重启核对目标版本后再卸载旧版本。

`system swap` 无参数在交互 TTY 中进入 Swap 菜单；无 TTY 或使用 `--non-interactive` 时显示状态。普通用户可查看 RAM、所有活动 Swap 的容量与使用量、开机配置及建议容量。`set` 默认按 `ceil(2 × MemTotal / GiB)` 计算整 GiB 容量，限制在 1～8 GiB；也可指定整数二进制 `M`/`G` 容量，最小 64 MiB。设置和关闭各确认一次，自动化使用全局 `--yes`；演练只读，且不修改任何 sysctl。

设置会在 `/var/lib/vpsctl/system/swap/` 用 `dd` 创建权限为 `0600` 的唯一候选文件，先启用新 Swap，再关闭旧的受支持磁盘 Swap。旧文件一直保留到 `/etc/fstab` 原子提交、systemd/OpenRC 开机配置刷新和验证成功后才删除；原 Swap 分区保留，并改为 `noauto`。创建时需额外容纳新容量与 256 MiB 余量，不能用即将删除的旧文件抵扣。`disable` 关闭全部受支持磁盘 Swap、删除经核验的旧普通文件，并禁用分区的开机启用。zram、自定义 swap unit 和独立管理器会在变更前拒绝。提交前失败尝试恢复配置与活动状态；提交后旧文件清理失败返回 `30` 并报告路径，不承诺恢复已删除文件的内容。完整范围与恢复步骤见 [Swap 管理](docs/swap-management.md)。

`system clean` 无参数在交互 TTY 中提供编号菜单，其他情况显示只读状态。`safe` 仅组合脚本残留、软件包缓存和按既有时效规则清理的临时文件；功能 bundle 和超过 30 天的归档 journal 必须单独选择。真实清理要求 root 和一次默认拒绝的普通确认，自动化使用 `--yes --non-interactive`。演练只展示候选与命令，不创建锁或运行清理；配置、功能状态、备份、证书、Swap 和恢复材料均保留。具体路径、平台和删除边界见[系统清理](docs/system-clean.md)。

直接运行 `bash bin/vpsctl service proxy` 会进入统一代理界面。界面首先同时显示 Xray 与 sing-box 的安装/运行状态、配置路径、各自节点数和节点总数，再按内核生命周期、服务控制、节点管理、中转管理、查看输出和系统工具等能力分组提供操作。节点管理包含将单个节点切换到另一兼容内核；中转管理按编号提供“出口管理 / 节点中转 / 纯端口转发 / 状态与刷新”。一个出口可供多个入口复用，节点 URI 不因关联而改变。交互过程对内核、节点、出口、模式和开关等固定值统一使用编号选择；地址、端口、名称等开放值则在输入后立即校验，不要求输入 `--core` 等 CLI 参数。订阅可按编号选择全部，或只输出当前确有普通节点或端口转发 URI 的 sing-box/Xray 范围。

`node core set` 只接受已经安装且支持该节点 profile 的另一内核，不会代为安装。切换保持客户端端点、凭据、TLS、传输和 IP 策略语义；重新生成的 URI 可能采用不同的字符串编码或参数顺序，自签名和导入证书的受管内部路径会随内核迁移。绑定的协议出口只有在该节点独占、没有端口转发引用且与目标内核兼容时才会一并迁移；共享、有端口转发或不兼容都会拒绝。切换会立即接管并可能短暂中断连接，非交互调用必须提供 `--confirm-disruptive`；目标服务的 active/enabled 状态按源服务可用性继承，任一步失败都会回滚节点、配置、中转、证书与服务状态。

代理菜单还提供 [sing-box DNS](docs/proxy-management.md#sing-box-dns)：默认使用系统 DNS 兼容模式，也可选择 UDP、TCP、DoT、DoH 或 Cloudflare DoH 预设。设置统一用于 sing-box 本机解析，保留节点 IP 策略，不修改系统 DNS；例如 `bash bin/vpsctl service proxy dns set --preset cloudflare-doh`。

先查看变更计划的示例：

```text
bash bin/vpsctl --dry-run --install-deps network bbr enable
bash bin/vpsctl --dry-run --install-deps network dns set --server 1.1.1.1 --server 1.0.0.1
bash bin/vpsctl --dry-run network ip-policy set --policy prefer_ipv4
bash bin/vpsctl --dry-run --install-deps network nftables enable
bash bin/vpsctl --dry-run network tune buffer set --recommended --rtt-ms 120 --tx-mbps 200
bash bin/vpsctl --dry-run --install-deps system kernel install --type official
bash bin/vpsctl --dry-run system swap set --size auto
bash bin/vpsctl --dry-run system swap disable
bash bin/vpsctl --dry-run system clean safe
bash bin/vpsctl --dry-run system clean bundles
bash bin/vpsctl --dry-run system clean journal
bash bin/vpsctl --dry-run security access ssh prepare --port 2222 --firewall manual
bash bin/vpsctl --dry-run security tls import --name example --cert-file /path/cert.pem --key-file /path/key.pem
bash bin/vpsctl --dry-run --install-deps service proxy install --core sing-box
bash bin/vpsctl --dry-run --install-deps service proxy install --core all --release-channel prerelease
bash bin/vpsctl service proxy update --core xray --version vX.Y.Z
```

在线模式下，代理内核安装和更新默认查询最新稳定版，也可用 `--release-channel prerelease` 选择最新预发布版，或用 `--version TAG` 精确选择稳定或预发布 Release；后两项互斥。`--core all` 可共享 release channel，但不能共享一个 `--version`，因为 Xray 与 sing-box 的 tag 空间不同。安装时选择的通道不会写入状态；以后不带版本选项执行 `update` 仍查询最新稳定版，但当目标低于当前版本时会在下载资产前成功跳过，不隐式降级。显式指定通道或 tag 允许回退，相同版本仍可重建配置。内核资产继续执行官方来源、唯一资产、SHA-256、解压目标、二进制版本和现有配置兼容性校验，更新完成后不会自动重启服务。

在主管理菜单中选择 BBR、DNS、IP 地址族偏好、nftables、网络调优、内核管理、重装与 DD、Swap 管理、系统清理、访问管理、TLS 证书、代理管理或两项服务器测试后，会直接进入对应功能入口，不再经过“命令详情”或输入 `r` 才运行的中间页；菜单选项执行的是真实动作，不提供演练、依赖授权、自动同意、非交互、静默或详细日志等执行型全局参数开关。系统内核菜单以官方标准内核为推荐安装项，并通过编号选择具体切换或卸载版本；代理内核的安装和更新会用编号选择最新稳定版（推荐）、最新预发布版或精确 Release tag。`--dry-run`、`--install-deps`、`--yes`、`--non-interactive`、`--quiet`、`--verbose` 只用于直接功能 CLI，并写在领域之前；重装与服务器测试明确拒绝 `--dry-run`，服务器测试也不承诺非交互自动化。子动作及选项见[网络设置](docs/network-settings.md)、[系统内核管理](docs/kernel-management.md)、[系统重装与 DD](docs/reinstall-management.md)、[Swap 管理](docs/swap-management.md)、[系统清理](docs/system-clean.md)、[访问管理](docs/access-management.md)、[TLS 证书管理](docs/tls-management.md)、[代理管理](docs/proxy-management.md)和[服务器测试](docs/server-testing.md)。机器可读格式开关、`--force` 和 `--confirm-*` 确认标志同样只用于直接 CLI，菜单中的危险动作改用明确的交互提示和必要的强确认短语。

依赖检查按用户当前选择的动作延迟执行：只有该动作实际缺少可安装工具时，真实执行的交互流程才询问是否安装，不会为其他菜单动作预装依赖；真实非交互安装仍必须显式提供 `--install-deps`；`--dry-run` 会直接展示缺失依赖和安装计划，无需该授权且不询问。该授权支持 `apt-get`、`dnf5`、`dnf`、`yum`、`apk`、`pacman` 和 `zypper`，实际安装需要 root，也不会绕过 Linux、init 系统、CPU 架构、内核能力或功能本体等平台门禁。它与 `--dry-run` 组合时只展示固定的软件包安装命令，不实际安装，部分动作会在依赖计划后安全停止并提示安装后重跑。上例中的 `--core` 是直接命令和非交互调用保留的高级消歧参数：只有一个符合条件的内核时通常可自动解析，存在多个候选时应显式指定。

## PO0 独立中转脚本

内网 PO0 可单独复制 [po0-relay.sh](scripts/po0-relay.sh)，运行 `sudo bash po0-relay.sh`，通过分组编号菜单管理多条 IPv4 TCP／UDP 端口转发。支持直接粘贴常见节点 URI，查看时获取替换为 PO0 公网 IPv4 和入站端口的分享链接；URI 功能按需使用 Python 3 标准库。支持单端口、端口区间，以及原 PO0 脚本生成配置的自动导入；不需要安装 vpsctl。使用和恢复说明见 [PO0 中转管理](docs/po0-relay.md)。

选择菜单 10 或运行 `bash po0-relay.sh tune --help` 可使用内置调优运行时。命令与 `vpsctl network tune` 共享同一套参数。见[网络调优](docs/network-tuning.md)。

## IX 多网卡中转脚本

多内网 IX 机器可单独复制 [ix-relay.sh](scripts/ix-relay.sh)，运行 `sudo bash ix-relay.sh`。每条 IPv4 TCP／UDP 线路独立选择入站网卡、出口网卡和出口源 IP，支持公网或内网落地。出口选择通过独立策略路由生效，保留系统默认路由；配置及服务与 PO0 分开。需要 Python 3.9 或更新版本、nftables、iproute2 和 systemd。使用示例、网关选择与恢复说明见 [IX 中转管理](docs/ix-relay.md)。

## 当前状态

- 规范：已建立。
- 目录骨架：已建立。
- 当前版本：0.14.2。
- 管理入口：提供环境检测、终端 UI、固定注册表和安全分发。
- 功能命令：提供 `network bbr`、`network dns`、`network ip-policy`、`network nftables`、`network tune`、`system kernel`、`system reinstall`、`system swap`、`system clean`、`security access`、`security tls`、`service proxy`、`service tcping`、`service iperf3`、`test nodequality` 和 `test tcpquality`；均处于 `experimental` 生命周期。
- nftables：以端口放行 / 禁止、IP 访问控制、服务联动、更多管理和启用/停用五项组织菜单，统一管理 IPv4/IPv6 规则及连接防护。只管理项目专属表，支持与独立 PO0 中转共存；旧 UFW/RFW 命令已移除，旧手工规则不自动导入。防护速率表示连接数或 UDP 包速率，不是带宽限速。接口和生命周期见 [nftables 管理](docs/nftables-management.md)。
- 公共函数库：提供环境检测、命令注册、终端 UI 及网络和服务命令所需公共能力。
- 验收说明：所有项目测试与验证统一通过 `ssh host-vps-scripts` 在专用真实环境中执行；不得在当前系统或 WSL 中测试。发布前仍须按对应功能文档完成真实环境验收。
