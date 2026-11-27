# IX 多网卡中转验收记录

日期：2026-11-17。所有脚本执行、语法、静态检查和功能验收均通过 `ssh host-vps-scripts` 完成，本机仅编辑和审阅文件。

环境：Debian 13、Linux 6.12.116、Python 3.13.5、nftables 1.1.3、iproute2 6.15.0。

最终 `scripts/ix-relay.sh` SHA-256：`414d099a393add37d8bcd11e92759d910b1457feb835ad6fa6d4dfe5395eb8db`。

## 结果

| 范围 | 结果与证据 |
| --- | --- |
| 独立入口及静态检查 | PASS：脚本复制到仓库外可以运行帮助、读取空状态并拒绝缺少字段的新增。新增 Shell 文件通过 `bash -n` 和 ShellCheck，Python 网络夹具通过编译检查，修改后的 `tests/run.sh` 通过远端语法检查。 |
| 交互菜单 | PASS：真实 PTY 按编号选择非默认入站／出口网卡和第二个 IPv4 地址，保存线路并完成实际流量探测。 |
| 多内网与源地址 | PASS：五个网络命名空间模拟客户端、IX、两个私网落地和公网出口；两个私网使用相同目标 `10.20.0.2`。主路由指向公网诱饵，指定 `lan2`、`lan3` 的 TCP／UDP 仍分别到达正确落地，源地址为所选的 `10.20.0.11`、`10.20.0.13`。 |
| 协议、端口与冲突 | PASS：端口区间首尾、区间之外、错误入站网卡、同入口端口 TCP／UDP 分别走不同内网；实际本机监听占用、错误源地址等无效编辑被拒绝且原状态与流量保留。 |
| 出口失效与旧连接 | PASS：移除专用目标路由后流量被阻止，重新应用后恢复；停用、删除、恢复旧路径后，已建立的 TCP／UDP 连接没有改走默认公网出口，也没有套用到后来新增的线路。 |
| 公网网关 | PASS：显式选择 `pub0` 和 `gateway auto` 后，TCP／UDP 经过解析出的网关到达公网侧落地，源 IP 符合选择。 |
| 失败回滚与备份恢复 | PASS：在真正提交 nft 规则后注入一次失败，原路线、规则和磁盘状态恢复，流量继续可用。手动恢复旧备份保留已使用编号上限，并恢复后来才参与转发的网卡原 `rp_filter`。 |
| 资源归属 | PASS：外部 nft 表、主路由、策略规则及无关接口参数保持原样；通过 `rt_tables` 别名占用保留路由表时，应用拒绝且完整快照不变。 |
| 真实 systemd | PASS：宿主机上使用两个专用 dummy 接口安装独立运行时和真实服务，移除受管运行规则及策略路由后，由 `systemctl start` 重新建立；`reload` 成功且不改写相同单元文件。恢复首次安装前备份后服务为 inactive，测试配置清理后 nft、路由、策略规则和转发开关与原快照一致。 |

## 证据与复用范围

远端证据根目录为 `/var/tmp/ix-relay-accept-20261117/`：

- `tester/second-run.log` 与 `tester/second/`：完整多出口网络验收，脚本版本 `d06b79c67e74282268431182edf3493c70893adff1d3c58bb600eefafd665c03`。
- `tester/focused-run.log` 与 `tester/focused/`：针对后续路由表别名识别、旧备份恢复时释放新接口参数的定向验证，脚本版本 `a1ef69250d369d43c82989bd29c3c4af5af496d445b8353b71197ac701d13709`。其余网络行为复用上一轮结果。
- `parent/systemd-recovery-final.log` 与 `parent/service-recovery-final/`：最终脚本的真实服务安装、启动、重载、恢复与宿主状态对比。最后两项改动仅涉及跳过相同单元文件写入，以及删除新服务前先停止活跃单元，未改变转发或路由逻辑。

定向测试入口：

```bash
bash tests/unit/test-ix-relay.sh
IX_RELAY_REAL_TEST=1 IX_RELAY_RESULT_DIR=/var/tmp/ix-relay-new-evidence \
  bash tests/integration/test-ix-relay-real.sh
```

以上命令必须通过 `ssh host-vps-scripts` 执行，真实网络验收需 root，每次使用新的证据目录。网络测试结束后清理命名空间和夹具进程。命名空间内使用 `--no-systemd`；服务结论来自另行执行的真实宿主 systemd 验收，未将跳过服务管理的测试计作服务通过。

本轮没有运行项目全量套件、实际重启机器、其他发行版／内核矩阵、用户 IX 机器部署或线路吞吐测试。开机恢复结论限定为真实服务启用，以及服务对已清空运行规则的实际重建；没有声称完成机器重启验收。
