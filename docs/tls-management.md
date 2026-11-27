# TLS 证书管理

`security tls` 维护本机域名 TLS 证书：导入用户提供的证书与私钥，或通过 ACME 申请并续期公有 CA 证书。证书以稳定、无符号链接的 live 路径对外提供，供代理等功能按文件系统契约消费。本命令不调用其他公开功能脚本，也不改写 Nginx、Caddy 或代理配置。

本功能处于 `experimental` 生命周期，要求 Bash 4.4+ 与 Linux。导入、查看不依赖 systemd；续期 timer 仅支持 systemd。ACME 客户端使用 lego v5，支持 `x86_64`/`aarch64`。纯导入用户不会下载 lego。

## 接口

```text
vpsctl security tls status [--json]
vpsctl security tls list [--json]
vpsctl security tls show --id ID [--json]
vpsctl security tls paths --id ID

vpsctl security tls import --name NAME --cert-file FILE --key-file FILE
    [--chain-file FILE] [--reload none|proxy]
vpsctl security tls replace --id ID --cert-file FILE --key-file FILE
    [--chain-file FILE] [--reload none|proxy]
vpsctl security tls delete --id ID --confirm-delete

vpsctl security tls issue --domain DOMAIN [--domain DOMAIN ...]
    --challenge http-01|dns-01 [--ca letsencrypt|zerossl] --email EMAIL
    [--dns-provider cloudflare|aliyun|tencent|dnspod|huawei]
    [--dns-credential-file FILE] [--staging]
    [--reload none|proxy]
vpsctl security tls renew [--id ID | --all] [--force]
vpsctl security tls credentials --id ID --dns-credential-file FILE

vpsctl security tls timer status|enable|disable
vpsctl [--yes] security tls uninstall [--confirm-uninstall REMOVE-VPSCTL-TLS]
vpsctl security tls uninstall --purge --confirm-uninstall REMOVE-VPSCTL-TLS
    --confirm-purge
```

无参数且连接交互终端时进入编号菜单；无参数非交互调用等同于人类可读的 `status`。菜单执行真实动作，不提供 dry-run 或机器格式开关。

帮助、`status`、`list`、`show` 和 `paths` 允许普通用户执行；读不到私钥目录时该项显示为权限不足，不把私钥写入 stdout、日志或 JSON。所有变更动作需要 root。普通 `uninstall` 可用全局 `--yes` 或兼容的 `--confirm-uninstall REMOVE-VPSCTL-TLS` 授权，交互未授权时确认一次；`--yes` 不替代删除及 purge 的专用确认，CLI purge 仍需 `--confirm-uninstall REMOVE-VPSCTL-TLS --purge --confirm-purge`。

`status --json` 的顶层包含 `schema_version: 1`，并报告 lego 安装状态、timer、证书列表（域名、来源、指纹、到期、live 路径）以及即将到期计数。私钥内容不会出现在任何输出中。

## 存储布局

| 用途 | 路径 |
| --- | --- |
| 状态与证书 | `/var/lib/vpsctl/security/tls/` |
| live 证书 | `/var/lib/vpsctl/security/tls/live/<id>/fullchain.pem`（0640） |
| live 私钥 | `/var/lib/vpsctl/security/tls/live/<id>/privkey.pem`（0600） |
| 历史版本 | `/var/lib/vpsctl/security/tls/certs/<id>/archive/<fingerprint>/` |
| DNS 凭证 | `/var/lib/vpsctl/security/tls/credentials/<id>.env`（0600） |
| 备份 | `/var/lib/vpsctl/backups/security/tls/` |
| lego 二进制 | `/usr/local/libexec/vpsctl/lego` |
| 续期 timer | `vpsctl-tls-renew.timer` / `vpsctl-tls-renew.service` |

live 路径必须是普通文件的原子替换，不能使用符号链接。项目拒绝路径中的符号链接组件。证书 ID 形如 `crt-` 加 16 位小写十六进制。`--name` 只用于展示。

写入顺序：获取锁、校验 PEM 与未加密私钥、确认公钥匹配、确认 SAN 覆盖声明域名、备份旧 live 与 metadata、写入 fingerprint 归档、原子替换 live、写入 metadata。备份复制失败返回 `20`，不变更当前文件。live 或 metadata 写入失败时，逐项原子恢复证书、私钥和 metadata；原先缺失的文件恢复为缺失，首次导入或签发则撤销本次写入的三个当前文件。恢复完整保留原失败码，恢复不完整返回 `30` 并输出备份 ID 或未恢复路径。归档、ACME 账户和凭证不参与这一步恢复；代理 reload/restart 失败不回滚已提交证书，并返回 `30`。metadata 与 live 指纹不一致时，写操作拒绝覆盖。

`self uninstall` 不得删除上述路径。`tls uninstall` 只停用并删除续期 unit，支持 `vpsctl --yes security tls uninstall`；菜单清库只进行一次说明完整删除范围的强确认；`--purge` 再删除 live、账户、凭证和 lego 二进制，保留 backups。

## 导入与替换

导入要求绝对路径的普通文件，拒绝符号链接。证书不能过期，私钥必须未加密且与证书匹配。可选 `--chain-file` 会拼到 fullchain 末尾。域名集合取自证书 SAN（必要时回退 CN）。`--reload proxy` 写入 metadata，并在本次成功后尝试重载已知代理 unit。

非交互删除必须传入 `--confirm-delete`。若 `/var/lib/vpsctl/service/proxy/nodes.json` 中存在 `managed` 引用该证书 ID，删除会拒绝，要求先改节点。

## ACME 申请与续期

在线安装从 GitHub Release 下载 lego `v5.4.1` 对应的 `linux_amd64` 或 `linux_arm64` 资产，并用官方 checksums 文件校验。使用离线包时，lego 的版本和校验摘要取自离线清单。`issue` 可按需安装 lego。系统工具（`openssl`、`curl`、`tar`、`sha256sum`、`ss`、`flock`）仍按 `--install-deps` 规则处理。

签发和续期都通过 `lego run`。vpsctl 以记录 ID 作为 `--cert.name`，因此同一域名的测试和生产记录各自使用独立的 lego 证书文件。证书链取自 `.crt`，私钥取自 `.key`。[lego v5 CLI 指南](https://go-acme.github.io/lego/migration/cli/)

- `--ca` 默认 `letsencrypt`。`--staging` 只用于 Let's Encrypt staging，不得用于生产。
- Let's Encrypt 和 ZeroSSL 均要求有效的 `--email`。lego 注册 ZeroSSL 账户时，会使用邮箱自动取得外部账户绑定凭据（EAB）。[lego 的 ZeroSSL 账户说明](https://go-acme.github.io/lego/advanced/caservers/#zerossl)
- HTTP-01：lego 临时监听 `:80`。若 80 已被占用则失败并提示改用 DNS-01，不抢占已有服务。nftables 开启时临时申请 80/TCP 放行，成功、失败及可捕获中断后释放；已有人工规则和其他服务引用继续保留，详见 [nftables 管理](nftables-management.md)。
- 通配符域名如 `*.example.com` 需要使用 DNS-01。支持 Cloudflare、阿里云、腾讯云和华为云。`dnspod` 是 `tencent` 的别名，两者都用腾讯云 DNSPod API，凭证文件须包含 `TENCENTCLOUD_SECRET_ID` 和 `TENCENTCLOUD_SECRET_KEY`。文件仅允许当前提供商支持的键。[lego 的腾讯云 DNS 凭证说明](https://go-acme.github.io/lego/dns/tencentcloud/)
- 本功能不把域名解析到本机；HTTP-01 检查端口占用并维护本机 nftables 临时需求，域名 DNS 与上游访问策略仍需预先配置。
- 首次成功的 ACME 签发会幂等启用续期 timer。

旧 DNSPod 记录若使用 `DNSPOD_API_KEY`，请申请腾讯云 API 密钥，将新凭据保存到权限为 `0600` 的文件，再用 `vpsctl security tls credentials --id ID --dns-credential-file /绝对路径/tencent.env` 更新该记录的凭据。旧 token 无法通过改键名转换为腾讯云密钥。

`renew --all` 默认只处理已进入 30 天续期窗口的 ACME 证书。`--force` 忽略有效期，并传给 lego `--renew-force`。lego 成功退出且完整证书链和独立私钥均与各自的 live 文件逐字节一致时，跳过提交证书、创建备份、写归档和重载代理。批量续期有失败时返回 `30` 并列出失败 ID。systemd timer 每天两次触发 `vpsctl security tls renew --all`，并带随机延迟。

旧 ACME 记录若尚无按 ID 命名的 lego 证书，进入续期窗口或强制续期时会沿用原 CA、环境、邮箱和域名签发，并继续使用原记录 ID 和 live 路径。

`--reload proxy` 部署新证书后，若存在 `vpsctl-proxy-sing-box` 或 `vpsctl-proxy-xray` 的 systemd unit / OpenRC 脚本，则对其执行 try-reload-or-restart 或 restart。

## 排查历史证书链中的私钥

旧版签发或续期可能将 lego 的证书与私钥组合文件写成 `fullchain.pem`。升级后检查 live、归档和备份。下面的命令仅列出命中文件的路径。

```bash
sudo find /var/lib/vpsctl/security/tls/live /var/lib/vpsctl/security/tls/certs \
    /var/lib/vpsctl/backups/security/tls -type f -name fullchain.pem \
    -exec grep -lE -- '-----BEGIN .*PRIVATE KEY-----' {} +
```

1. 暂停已启用的续期 timer，等正在进行的 TLS 写操作结束。逐个处理已确认命中的普通文件。在 root Bash 中将 `file` 设为该文件的绝对路径。以下命令在同一目录生成仅 root 可读写的候选文件，按原顺序提取证书块。

   ```bash
   cert_blocks() {
       awk '
           /^-----BEGIN CERTIFICATE-----[[:space:]]*$/ {
               if (block) exit 1
               block = 1
           }
           block { print }
           /^-----END CERTIFICATE-----[[:space:]]*$/ {
               if (!block) exit 1
               block = 0
               count++
           }
           END { if (block || !count) exit 1 }
       ' "$1"
   }
   umask 077
   clean=$(mktemp "${file%/*}/.fullchain.XXXXXX")
   cert_blocks "$file" >"$clean"
   ```

2. 对原文件和候选分别运行 `openssl x509 -in FILE -noout -fingerprint -sha256`，确认叶证书指纹一致。用 `cmp -s -- "$clean" <(cert_blocks "$file")` 确认证书块的内容、数量和顺序均一致。用 `grep -qE` 检测上面的私钥标记，确认退出码为 `1`，再用 `openssl crl2pkcs7 -nocrl -certfile "$clean" -out /dev/null` 解析整条链。提取或校验失败时删除候选、保留原件，并核对 CA 提供的完整证书链。
3. 校验通过后，为候选设置原文件的属主、属组和权限，再用 `mv -- "$clean" "$file"` 原子替换该 `fullchain.pem`。保留配套的 `privkey.pem` 与 metadata。对 ACME 记录使用 `replace` 会将其转为 `imported` 并跳过自动续期。处理完实际使用的 live 文件后，重载相关服务，验证服务提供的证书链，再恢复此前启用的 timer。

若确认私钥外泄或无法排除泄露，保留仅含旧叶证书的副本用于撤销。先用新私钥重新签发并核对公钥已变更。ACME 记录可运行 `vpsctl security tls renew --id ID --force`。替换各服务及已分发副本的证书和私钥，验证部署后向原 CA 撤销受影响的旧证书，包括复用同一旧私钥的证书。检查归档、签发缓存、本次续期生成的备份和外部快照，清退含旧钥的副本，并更新用于恢复的备份。必须保留的旧备份应限制访问，并在恢复时排除旧证书和私钥。[Let's Encrypt 撤销说明](https://letsencrypt.org/docs/revoking/) · [ZeroSSL ACME 撤销说明](https://help.zerossl.com/hc/en-us/articles/900005244486-Revoking-Certificates-Issued-via-ACME)

## 代理消费

其他功能不得 exec 本命令。代理可通过 live 路径引用证书：

```text
vpsctl service proxy node add --profile vless-ws-tls --sni example.com \
    --cert-mode managed --cert-id crt-...
```

节点配置保存证书 ID 与 live 逻辑路径。续期只替换 live 文件内容，路径不变。续期后证书指纹变化会使分享 URI 中的证书固定值变化。完整节点接口见[代理管理](proxy-management.md)。

## 验收

所有语法、单元、集成和真实功能验证只能通过 `ssh host-vps-scripts` 在专用环境执行。默认套件覆盖参数、dry-run、导入校验、替换、删除确认、漂移拒绝、timer unit、mock lego 申请和续期、凭证权限与私钥隔离。设置 `VPSCTL_REAL_TLS_TEST=1` 后，`tests/integration/test-security-tls-real.sh` 执行真实导入与 timer 验证。若同时设置 `VPSCTL_TLS_TEST_DOMAIN` 和 `VPSCTL_TLS_TEST_EMAIL`，还会用 Let's Encrypt staging 执行真实的 HTTP-01 签发、续期跳过和强制续期，并检查 live 与归档。测试域名应公网解析到专用主机，外部 TCP 80 可达且本机该端口空闲。不得把私钥、DNS token 或未脱敏主机名提交到仓库。
