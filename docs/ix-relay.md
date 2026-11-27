# IX 多网卡中转脚本

`scripts/ix-relay.sh` 是独立单文件入口，适用于带多个内网的 Linux IX 中转机。每条线路分别保存入站网卡、出口网卡、出口源 IPv4 和落地地址，选择范围包含没有默认路由的内网网卡。公网转发填写落地公网 IPv4，内网转发填写落地内网 IPv4，再选择相应出口；不根据地址名称猜测线路。

需要 Bash、Python 3.9 或更新版本、nftables、iproute2 和 systemd。脚本内置 Python 标准库运行时，不依赖 vpsctl、PO0 脚本或代理内核。当前只处理 IPv4 TCP／UDP 端口转发，不导入节点 URI，也不管理 BGP、隧道或代理凭据。

```bash
sudo bash ix-relay.sh
bash ix-relay.sh --help
sudo bash ix-relay.sh interfaces
sudo bash ix-relay.sh status
```

无参数进入交互菜单。新增、编辑线路时可以按编号选择网卡及其 IPv4 地址。每条线路的入站端口可以是单端口或 `START-END` 区间；区间内全部端口映射到同一个落地端口。同一入站网卡上的同协议重叠端口、本机监听占用和指向本机的目标会被拒绝。

## 选择公网或内网

假设客户端从 `eth0` 进入 IX，IX 的 `eth1` 和 `eth2` 分别连接两个内网，落地机在 `eth2` 对应的网络中：

| 项目 | 示例值 | 含义 |
| --- | --- | --- |
| 入站网卡 | `eth0` | 客户端流量实际进入的网卡 |
| 入站端口 | `20001` | 客户端连接的 IX 端口 |
| 落地 IPv4 | `10.20.0.2` | 落地机在所选内网中的地址 |
| 落地端口 | `443` | 落地服务端口 |
| 出口网卡 | `eth2` | IX 通向该内网的网卡 |
| 出口源 IP | `10.20.0.1` | IX 自己在 `eth2` 上的地址，用于 SNAT |

示例地址和网卡必须替换为实际值。出口源 IP 属于 IX 本机，不能填写落地机的地址。落地服务需要监听所填 IPv4／端口，客户端使用 IX 的公网入口和入站端口，保留原节点凭据及 TLS 名称。

对应的非交互新增命令：

```bash
sudo bash ix-relay.sh --yes add \
  --name '内网落地' \
  --in-interface eth0 --listen-port 20001 \
  --target 10.20.0.2 --target-port 443 --protocol both \
  --out-interface eth2 --source-ip 10.20.0.1 --gateway direct
```

公网转发使用相同命令，将目标改为落地公网 IPv4，并选择公网出口网卡及该网卡的本机源 IP。转发规则之间可以使用不同出口。服务商另有端口映射时，入站端口填写映射到 IX 网卡上的端口，脚本不修改服务商映射。

网关选项：

- `auto`：默认值，根据所选出口的地址和现有路由解析下一跳。
- `direct`：目标在该网卡的直连网络，直接交给该出口。
- IPv4 地址：经所选网卡上的指定网关转发，适用于跨网段的内网或公网出口。

仅填写 SNAT 地址不足以决定出口。脚本为各线路建立独立策略路由，按所选网卡和网关将流量送往目标；系统默认路由保持原样。无法确认出口、地址或网关时会在应用前报错。

## 管理线路

以下各行是独立命令示例，规则编号以当前列表为准。

```bash
sudo bash ix-relay.sh list --json
sudo bash ix-relay.sh --yes edit 1 --out-interface eth1 --source-ip 10.10.0.1 --gateway auto
sudo bash ix-relay.sh --yes disable 1
sudo bash ix-relay.sh --yes enable 1
sudo bash ix-relay.sh --yes delete 1
sudo bash ix-relay.sh --yes apply
```

将示例 ID 替换为列表中的线路编号。编辑仅修改指定字段；更换落地内网时应同时核对目标地址、出口源 IP 和网关。修改目标、端口、协议、网卡、源 IP 或网关时会分配新编号，并显示原编号与新编号；仅修改名称保持编号不变。已使用的编号不复用，恢复旧备份也保留编号上限，防止旧连接套用到新线路。已有连接可能因停用、删除或修改出口中断，需要客户端重连；脚本不清空系统 conntrack。

## 系统行为与恢复

配置保存到 `/etc/ix-relay/`，独立运行时复制到 `/usr/local/lib/ix-relay/ix-relay.sh`，由 `ix-relay.service` 开机重新应用。后续删除最初下载的脚本不会删除已安装运行时。

规则只管理 `ip ix_relay` 表。每条线路使用 `0x49580000 | ID` 连接／数据包标记及 `24000 + ID` 路由表、策略规则优先级，ID 范围为 1–4095。已有外部配置占用相关资源时拒绝应用，不清空其他路由表或 nftables 表。连接的原方向按所选出口发送，回包使用系统返回客户端的路由；该回程路由需要已配置正确。出口保护避免受管连接在指定出口不可用或线路停用后改走其他网络。

脚本启用 IPv4 转发，并将实际参与网卡的反向路径检查设为宽松模式，原值纳入恢复材料；启动服务时重新应用这些值。停止使用某张网卡时恢复其原值，最后一条启用线路停用后恢复接管前的 IPv4 转发值。不会给系统增加默认 INPUT／FORWARD 丢弃策略，也不会修改其他防火墙的放行规则。已有 PO0、vpsctl、UFW 或其他防火墙的 DROP 仍可能阻止转发，需要在对应管理器中放行。IX 脚本不接管 PO0 的配置或自动迁移原线路。

每次修改保存恢复材料并显示备份目录；应用失败时恢复原规则、策略路由、状态、系统参数和服务配置。手动恢复使用该次输出的实际目录：

```bash
sudo bash ix-relay.sh --yes recover /etc/ix-relay/backups/实际备份目录
```

恢复较早备份会撤销其后的 IX 配置。恢复到首次安装之前仍保留空状态和用于丢弃旧受管连接的保护规则，防止旧连接沿系统默认路由继续转发。恢复结果以命令输出为准；若恢复步骤失败，需要保留输出及备份目录用于排查。

## 验证

所有项目执行、静态检查和真实网络验证必须通过 `ssh host-vps-scripts`。`tests/unit/test-ix-relay.sh` 是定向检查入口；`tests/integration/test-ix-relay-real.sh` 使用隔离网络命名空间验证多出口 TCP／UDP。测试使用 `IX_RELAY_ROOT` 隔离文件，通过 `--no-systemd` 跳过命名空间内的服务管理，不将此模式当作真实 systemd 验证。实际执行结果与限制记录在 [IX 验收记录](ix-relay-validation.md)。
