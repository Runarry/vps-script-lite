#!/usr/bin/env bash
# Global CLI flags are consumed by the sourced command helper library.
# shellcheck disable=SC2034

set -Eeuo pipefail
IFS=$'\n\t'

VPS_DNS_PROJECT_ROOT="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/../.." && pwd -P)"
readonly VPS_DNS_PROJECT_ROOT
# shellcheck source=../../lib/command.sh
source "${VPS_DNS_PROJECT_ROOT}/lib/command.sh"
# shellcheck source=../../lib/dns-networkd.sh
source "${VPS_DNS_PROJECT_ROOT}/lib/dns-networkd.sh"
vps_cmd_init "network dns" "$VPS_DNS_PROJECT_ROOT"

VPS_DNS_BACKEND=""
VPS_DNS_NM_CONNECTION=""
VPS_DNS_NM_DEVICE=""
VPS_DNS_TEST_DOMAIN="example.com"
declare -a VPS_DNS_SERVERS=()

vps_dns_path() { vps_cmd_system_path "$1"; }

vps_dns_join_servers() {
    local IFS=' '
    printf '%s' "${VPS_DNS_SERVERS[*]}"
}

vps_dns_atomic_write() {
    local target="$1" mode="$2" mapped parent
    if [[ "${VPSCTL_DRY_RUN:-0}" == "1" ]]; then
        cat >/dev/null
        vps_cmd_info "演练：将替换 $target（权限 $mode）"
        return 0
    fi
    mapped="$(vps_dns_path "$target")" || return $?
    vps_cmd_require_no_symlink_components "$mapped" || return $?
    parent="${mapped%/*}"
    [[ -d "$parent" ]] || mkdir -p -- "$parent" || return 20
    vps_cmd_atomic_write "$target" "$mode" || return 20
}

vps_dns_require_writable_target() {
    local logical="$1" mapped parent options probe
    mapped="$(vps_dns_path "$logical")" || return 10
    vps_cmd_require_no_symlink_components "$mapped" || return $?
    if [[ -e "$mapped" && ! -f "$mapped" ]]; then
        vps_cmd_error "受管 DNS 目标必须是普通文件：$logical"
        return 3
    fi
    parent="${mapped%/*}"
    probe="$parent"
    while [[ ! -e "$probe" && "$probe" != / ]]; do
        probe="${probe%/*}"
        [[ -n "$probe" ]] || probe=/
    done
    if [[ ! -d "$probe" ]]; then
        vps_cmd_error "受管 DNS 目标的上级路径不是目录：$probe"
        return 3
    fi
    if command -v findmnt >/dev/null 2>&1; then
        if options="$(findmnt -no OPTIONS --target "$probe" 2>/dev/null)"; then :; else
            vps_cmd_error "无法确定 $logical 所在文件系统的挂载选项"
            return 20
        fi
        if [[ ",$options," == *,ro,* ]]; then
            vps_cmd_error "受管 DNS 目标位于只读挂载点：$logical"
            return 3
        fi
    fi
}

vps_dns_usage() {
    cat <<'EOF'
用法：vpsctl [全局选项] network dns [动作] [选项]

动作：
  show                         显示当前 DNS 后端与服务器
  test --server IP [...]       通过每个指定服务器查询域名
  set --server IP [...]        所有候选服务器测试通过后替换 DNS
  refresh                      重新加载权威 DNS 后端并刷新缓存
  verify                       验证已配置服务器和系统解析
  restore [--backup PATH]      恢复最新备份或指定备份
  help                         显示此帮助

test/set 选项：
  --server IP                  候选 DNS 服务器，可重复指定
  --test-domain DOMAIN         测试查询域名（默认：example.com）

可直接运行脚本时使用的全局选项：
  --dry-run                    仅演练，不写入系统
  --install-deps               明确允许安装缺失依赖
  --yes                        自动同意普通确认
  --non-interactive            禁止读取终端输入
  --quiet                      减少非必要输出
  --verbose                    显示详细诊断
  --no-color                   禁用 ANSI 颜色
  --                           结束全局选项解析

未指定动作时，TTY 中显示子菜单；非交互环境等同于 show。
EOF
}

vps_dns_require_linux() {
    [[ "${VPSCTL_TESTING:-0}" == "1" || "$(uname -s 2>/dev/null || true)" == "Linux" ]] && return 0
    vps_cmd_error "network dns 仅支持 Linux"
    return 3
}

vps_dns_is_ipv4() {
    local value="$1" part
    local -a parts=()
    [[ "$value" =~ ^[0-9]+(\.[0-9]+){3}$ ]] || return 1
    IFS='.' read -r -a parts <<<"$value"
    ((${#parts[@]} == 4)) || return 1
    for part in "${parts[@]}"; do
        [[ "$part" =~ ^(0|[1-9][0-9]{0,2})$ ]] || return 1
        ((10#$part <= 255)) || return 1
    done
}

vps_dns_is_ipv6() {
    local value="${1,,}" left right item ipv4_tail prefix
    local -a left_parts=() right_parts=() all_parts=()
    if [[ "$value" == *.* ]]; then
        ipv4_tail="${value##*:}"
        vps_dns_is_ipv4 "$ipv4_tail" || return 1
        prefix="${value%:*}"
        value="${prefix}:0:0"
    fi
    [[ "$value" == *:* && "$value" =~ ^[0-9a-f:]+$ ]] || return 1
    [[ "$value" != *:::* ]] || return 1
    if [[ "$value" == *::* ]]; then
        [[ "${value#*::}" != *::* ]] || return 1
        left="${value%%::*}"
        right="${value#*::}"
        [[ -z "$left" ]] || IFS=':' read -r -a left_parts <<<"$left"
        [[ -z "$right" ]] || IFS=':' read -r -a right_parts <<<"$right"
        ((${#left_parts[@]} + ${#right_parts[@]} < 8)) || return 1
        all_parts=("${left_parts[@]}" "${right_parts[@]}")
    else
        IFS=':' read -r -a all_parts <<<"$value"
        ((${#all_parts[@]} == 8)) || return 1
    fi
    for item in "${all_parts[@]}"; do
        [[ "$item" =~ ^[0-9a-f]{1,4}$ ]] || return 1
    done
}

vps_dns_validate_server() {
    vps_dns_is_ipv4 "$1" || vps_dns_is_ipv6 "$1"
}

# resolvectl 可在地址后显示端口、网卡作用域和 TLS 服务器名。
vps_dns_resolved_server_ip() {
    local address="${1%%#*}"
    if [[ "$address" == \[*\]* ]]; then
        address="${address#\[}"
        address="${address%%\]*}"
    fi
    address="${address%%\%*}"
    if [[ "$address" =~ ^([0-9.]+):[0-9]+$ ]]; then address="${BASH_REMATCH[1]}"; fi
    vps_dns_validate_server "$address" || return 1
    printf '%s\n' "$address"
}

vps_dns_parse_servers() {
    VPS_DNS_SERVERS=()
    VPS_DNS_TEST_DOMAIN="example.com"
    while (($# > 0)); do
        case "$1" in
            --server)
                (($# >= 2)) || {
                    vps_cmd_error "--server 需要 IP 地址"
                    return 2
                }
                vps_dns_validate_server "$2" || {
                    vps_cmd_error "DNS 服务器地址无效：$2"
                    return 2
                }
                local existing duplicate=0
                for existing in "${VPS_DNS_SERVERS[@]}"; do [[ "$existing" == "$2" ]] && duplicate=1; done
                if ((duplicate == 0)); then
                    ((${#VPS_DNS_SERVERS[@]} < 3)) || {
                        vps_cmd_error "最多允许三个不同的 --server 值"
                        return 2
                    }
                    VPS_DNS_SERVERS+=("$2")
                fi
                shift 2
                ;;
            --test-domain)
                (($# >= 2)) || {
                    vps_cmd_error "--test-domain 需要域名"
                    return 2
                }
                [[ "$2" =~ ^([A-Za-z0-9_][A-Za-z0-9_-]{0,62}\.)*[A-Za-z0-9_][A-Za-z0-9_-]{0,62}\.?$ ]] || {
                    vps_cmd_error "测试域名无效：$2"
                    return 2
                }
                VPS_DNS_TEST_DOMAIN="$2"
                shift 2
                ;;
            --install-deps)
                # 兼容旧的动作级写法；依赖授权统一使用公共全局标志。
                VPSCTL_INSTALL_DEPS=1
                shift
                ;;
            -h | --help)
                vps_dns_usage
                return 64
                ;;
            *)
                vps_cmd_error "未知选项：$1"
                return 2
                ;;
        esac
    done
    ((${#VPS_DNS_SERVERS[@]} > 0)) || {
        vps_cmd_error "至少需要一个 --server"
        return 2
    }
}

vps_dns_query_tool() {
    local tool
    for tool in dig drill nslookup; do
        command -v "$tool" >/dev/null 2>&1 && {
            printf '%s\n' "$tool"
            return 0
        }
    done
    return 1
}

vps_dns_install_query_tool() {
    vps_cmd_ensure_tools network-dns dns-query
}

vps_dns_output_has_address() {
    local tool="$1" record_type="$2" output="$3" address
    while IFS= read -r address; do
        case "$record_type" in
            A) vps_dns_is_ipv4 "$address" && return 0 ;;
            AAAA) vps_dns_is_ipv6 "$address" && return 0 ;;
            *) vps_dns_validate_server "$address" && return 0 ;;
        esac
    done < <(awk -v tool="$tool" -v record_type="$record_type" '
        tool == "dig" || tool == "drill" {
            if ($0 ~ /^;;[[:space:]]*->>HEADER<<-/) {
                noerror=0
                for (i=1; i<NF; i++) {
                    if ($i == "status:" || $i == "rcode:") {
                        code=$(i+1)
                        sub(/,$/, "", code)
                        noerror=(code == "NOERROR")
                    }
                }
            }
            if ($0 ~ /^;;[[:space:]]*ANSWER SECTION:/) {
                answer=1
                next
            }
            if ($0 ~ /^;/) answer=0
            if (noerror && answer && $3 == "IN" && $4 == record_type) print $5
            next
        }
        tool == "nslookup" {
            if ($1 == "Server:") answer=0
            if ($1 == "Name:") answer=1
            if (answer && $1 == "Address:") print $2
            if (answer && $1 == "Address" && $2 ~ /^[0-9]+:$/) print $3
            next
        }
        tool == "host" {
            if ($2 == "has" && $3 == "address") print $4
            if ($2 == "has" && $3 == "IPv6" && $4 == "address") print $5
            next
        }
        tool == "getent" { print $1 }
    ' <<<"$output")
    return 1
}

vps_dns_query() {
    local tool="$1" server="$2" domain="$3" output record_type
    local -a server_args=()
    case "$tool" in
        dig | drill) [[ -z "$server" ]] || server_args=("@$server") ;;
        nslookup | host) [[ -z "$server" ]] || server_args=("$server") ;;
        *) return 3 ;;
    esac
    for record_type in A AAAA; do
        case "$tool" in
            dig)
                if output="$(dig +time=3 +tries=1 +noall +comments +answer "${server_args[@]}" "$domain" "$record_type" 2>/dev/null)"; then :; else continue; fi
                ;;
            drill)
                if output="$(drill "${server_args[@]}" "$domain" "$record_type" 2>/dev/null)"; then :; else continue; fi
                ;;
            nslookup)
                if output="$(nslookup -timeout=3 "-type=$record_type" "$domain" "${server_args[@]}" 2>/dev/null)"; then :; else continue; fi
                ;;
            host)
                if output="$(host -W 3 -t "$record_type" "$domain" "${server_args[@]}" 2>/dev/null)"; then :; else continue; fi
                ;;
        esac
        vps_dns_output_has_address "$tool" "$record_type" "$output" && return 0
    done
    return 1
}

vps_dns_test_candidates() {
    local tool server failed=0
    tool="$(vps_dns_query_tool 2>/dev/null || true)"
    if [[ -z "$tool" ]]; then
        if vps_dns_install_query_tool; then :; else return $?; fi
        tool="$(vps_dns_query_tool 2>/dev/null || true)"
        if [[ -z "$tool" && "${VPSCTL_DRY_RUN:-0}" == "1" ]]; then
            vps_cmd_info "演练：安装依赖后将查询候选 DNS 服务器"
            return 0
        fi
    fi
    for server in "${VPS_DNS_SERVERS[@]}"; do
        if vps_dns_query "$tool" "$server" "$VPS_DNS_TEST_DOMAIN"; then
            vps_cmd_success "$server 已通过 $tool 正确响应 $VPS_DNS_TEST_DOMAIN"
        else
            vps_cmd_error "$server 对 $VPS_DNS_TEST_DOMAIN 的定向查询失败"
            failed=1
        fi
    done
    ((failed == 0)) || return 20
}

vps_dns_resolv_link_owner() {
    local resolv target
    resolv="$(vps_dns_path /etc/resolv.conf)"
    [[ -L "$resolv" ]] || {
        printf 'regular\n'
        return 0
    }
    target="$(readlink "$resolv" 2>/dev/null || true)"
    case "$target" in
        *systemd/resolve/*) printf 'systemd-resolved\n' ;;
        *NetworkManager/*) printf 'networkmanager\n' ;;
        *run/resolvconf/* | *resolvconf/run/*) printf 'openresolv\n' ;;
        *) printf 'unknown\n' ;;
    esac
}

vps_dns_default_device() {
    local line token previous=""
    local -a tokens=()
    command -v ip >/dev/null 2>&1 || return 1
    while IFS= read -r line; do
        previous=""
        IFS=$' \t' read -r -a tokens <<<"$line"
        for token in "${tokens[@]}"; do
            [[ "$previous" == "dev" ]] && {
                printf '%s\n' "$token"
                return 0
            }
            previous="$token"
        done
    done < <(ip route show default 2>/dev/null)
    return 1
}

vps_dns_valid_nm_identity() {
    local connection="$1" device="$2"

    [[ -n "$connection" && "$connection" != -* && "$connection" != *$'\r'* && "$connection" != *$'\n'* ]] || return 1
    [[ "$device" =~ ^[A-Za-z0-9_.:-]{1,15}$ ]]
}

vps_dns_detect_backend() {
    local device="" connection="" owner resolvconf_version=""
    VPS_DNS_BACKEND="plain"
    VPS_DNS_NM_CONNECTION=""
    VPS_DNS_NM_DEVICE=""
    owner="$(vps_dns_resolv_link_owner)"
    if command -v nmcli >/dev/null 2>&1; then
        device="$(vps_dns_default_device 2>/dev/null || true)"
        if [[ -n "$device" ]]; then
            if connection="$(nmcli --escape no -g GENERAL.CONNECTION device show "$device" 2>/dev/null | head -n 1)"; then :; else connection=""; fi
            if [[ -n "$connection" && "$connection" != "--" ]]; then
                if ! vps_dns_valid_nm_identity "$connection" "$device"; then
                    VPS_DNS_BACKEND="conflict"
                    return 0
                fi
                if [[ "$owner" != regular && "$owner" != networkmanager && "$owner" != systemd-resolved ]]; then
                    VPS_DNS_BACKEND="conflict"
                    return 0
                fi
                VPS_DNS_BACKEND="networkmanager"
                VPS_DNS_NM_CONNECTION="$connection"
                VPS_DNS_NM_DEVICE="$device"
                return 0
            fi
        fi
    fi
    if [[ "$owner" == systemd-resolved ]]; then
        VPS_DNS_BACKEND="systemd-resolved"
        return 0
    fi
    if command -v resolvconf >/dev/null 2>&1; then
        if [[ "$owner" != regular && "$owner" != openresolv ]]; then
            VPS_DNS_BACKEND="conflict"
            return 0
        fi
        resolvconf_version="$(resolvconf --version 2>&1 || true)"
        if [[ "${resolvconf_version,,}" == *openresolv* ]]; then
            VPS_DNS_BACKEND="openresolv"
        else
            VPS_DNS_BACKEND="debian-resolvconf"
        fi
        return 0
    fi
    [[ "$owner" == unknown ]] && VPS_DNS_BACKEND="unsafe-symlink"
    return 0
}

vps_dns_alpine_plain_dhcp_conflict() {
    local backend="${1:-${VPS_DNS_BACKEND:-}}" interfaces udhcpc_conf dhcpcd_conf run_dir pid_file
    local udhcpc_resolv_disabled=0 dhcpcd_resolv_disabled=0

    [[ "${VPSCTL_ENV_OS_ID:-}" == "alpine" && "$backend" == "plain" ]] || return 1
    udhcpc_conf="$(vps_dns_path /etc/udhcpc/udhcpc.conf)" || return 1
    if [[ -r "$udhcpc_conf" ]] && awk '
        /^[[:space:]]*RESOLV_CONF[[:space:]]*=[[:space:]]*["'"'"']?no["'"'"']?[[:space:]]*(#.*)?$/ { found=1 }
        END { exit(found ? 0 : 1) }
    ' "$udhcpc_conf"; then
        udhcpc_resolv_disabled=1
    fi
    dhcpcd_conf="$(vps_dns_path /etc/dhcpcd.conf)" || return 1
    if [[ -r "$dhcpcd_conf" ]] && awk '
        /^[[:space:]]*nohook[[:space:]]+/ {
            for (i=2; i<=NF; i++) if ($i == "resolv.conf") found=1
        }
        END { exit(found ? 0 : 1) }
    ' "$dhcpcd_conf"; then
        dhcpcd_resolv_disabled=1
    fi
    interfaces="$(vps_dns_path /etc/network/interfaces)" || return 1
    if [[ -r "$interfaces" ]] && awk '
        /^[[:space:]]*iface[[:space:]]+[^[:space:]]+[[:space:]]+inet6?[[:space:]]+dhcp([[:space:]]|$)/ { found=1 }
        END { exit(found ? 0 : 1) }
    ' "$interfaces"; then
        ((udhcpc_resolv_disabled == 1)) || return 0
    fi
    run_dir="$(vps_dns_path /run)" || return 1
    for pid_file in "$run_dir"/udhcpc.*.pid; do
        [[ ! -f "$pid_file" ]] || ((udhcpc_resolv_disabled == 1)) || return 0
    done
    for pid_file in "$run_dir"/dhcpcd*.pid; do
        [[ ! -f "$pid_file" ]] || ((dhcpcd_resolv_disabled == 1)) || return 0
    done
    return 1
}

vps_dns_read_servers() {
    local file line key value
    file="$(vps_dns_path /etc/resolv.conf)"
    [[ -r "$file" ]] || return 0
    while IFS= read -r line || [[ -n "$line" ]]; do
        IFS=$' \t' read -r key value _ <<<"$line"
        [[ "$key" == "nameserver" && -n "${value:-}" ]] && printf '%s\n' "$value"
    done <"$file"
}

vps_dns_backend_display() {
    case "$1" in
        networkmanager) printf 'NetworkManager' ;;
        systemd-resolved) printf 'systemd-resolved' ;;
        openresolv) printf 'openresolv' ;;
        debian-resolvconf) printf '旧版 Debian resolvconf（仅支持查看和刷新）' ;;
        plain) printf '静态 /etc/resolv.conf' ;;
        conflict) printf 'DNS 所有权冲突' ;;
        unsafe-symlink) printf '不安全的 resolv.conf 符号链接' ;;
        *) printf '%s' "$1" ;;
    esac
}

vps_dns_show() {
    local servers server
    vps_dns_detect_backend
    if servers="$(vps_dns_effective_servers)"; then :; else return 20; fi
    vps_cmd_status "DNS 后端" "$(vps_dns_backend_display "$VPS_DNS_BACKEND")" emphasis
    [[ -z "$VPS_DNS_NM_CONNECTION" ]] || vps_cmd_status "默认连接" "$VPS_DNS_NM_CONNECTION" info
    if [[ -n "$servers" ]]; then
        while IFS= read -r server; do
            [[ -n "$server" ]] && vps_cmd_status "活动服务器" "$server" emphasis
        done <<<"$servers"
    else
        vps_cmd_status "活动服务器" "未检测到" warning
    fi
}

vps_dns_backup_root() { vps_dns_path /var/lib/vpsctl/backups/network/dns; }

vps_dns_backup_resolved_files() (
    local root="$1" source="$2" directory manifest target mapped mode index=0
    local -a targets=("$source" "${VPS_DNS_NETWORKD_TARGETS[@]}")
    local -A seen=()

    umask 077
    directory="$(mktemp -d "${root}/$(date -u +%Y%m%dT%H%M%SZ).XXXXXX")" || return 20
    manifest="$directory/manifest"
    {
        printf '%s\n' "${#targets[@]}" || return 20
        for target in "${targets[@]}"; do
            index=$((index + 1))
            if ((index > 1)); then vps_dns_networkd_valid_target "$target" || return 20; fi
            [[ -z "${seen[$target]:-}" ]] || return 20
            seen[$target]=1
            mapped="$(vps_dns_path "$target")" || return $?
            vps_cmd_require_no_symlink_components "$mapped" || return $?
            if [[ -f "$mapped" ]]; then
                mode="$(stat -c '%a' -- "$mapped")" || return 20
                [[ "$mode" =~ ^[0-7]{1,4}$ ]] || return 20
                mode="000$mode"
                cat -- "$mapped" >"$directory/$index.conf" || return 20
                printf 'file\t%s\t%s\n' "${mode: -4}" "$target" || return 20
            else
                [[ ! -e "$mapped" ]] || return 3
                printf 'absent\t-\t%s\n' "$target" || return 20
            fi
        done
    } >"$manifest" || return 20
    printf '%s\n' "$manifest"
)

vps_dns_backup_current() {
    local backend="$1" source backup root kind="file" state_logical property value metadata_logical
    VPS_DNS_BACKUP_PATH=""
    root="$(vps_dns_backup_root)" || return $?
    case "$backend" in
        systemd-resolved) source="/etc/systemd/resolved.conf.d/90-vpsctl-dns.conf" ;;
        openresolv) source="/etc/resolvconf.conf" ;;
        *) source="/etc/resolv.conf" ;;
    esac
    if [[ "${VPSCTL_DRY_RUN:-0}" == "1" ]]; then
        vps_cmd_info "演练：将备份 $backend 的 DNS 状态"
        return 0
    fi
    vps_cmd_require_no_symlink_components "$root" || return $?
    mkdir -p -- "$root" || return 20
    vps_cmd_require_no_symlink_components "$root" || return $?
    chmod 0700 -- "$root" || return 20
    state_logical="/var/lib/vpsctl/backups/network/dns/.current-state"
    if [[ "$backend" == "networkmanager" ]]; then
        kind="networkmanager"
        {
            printf 'connection=%s\n' "$VPS_DNS_NM_CONNECTION"
            printf 'device=%s\n' "$VPS_DNS_NM_DEVICE"
            for property in ipv4.dns ipv4.ignore-auto-dns ipv4.dns-search ipv4.dns-options ipv6.dns ipv6.ignore-auto-dns ipv6.dns-search ipv6.dns-options; do
                if value="$(nmcli --escape no -g "$property" connection show "$VPS_DNS_NM_CONNECTION" 2>/dev/null)"; then :; else return 20; fi
                value="${value//$'\n'/ }"
                printf '%s=%s\n' "$property" "$value"
            done
        } | vps_dns_atomic_write "$state_logical" 0600 || return 20
        backup="$(vps_cmd_backup_file "dns" "$state_logical")" || return $?
        source="@networkmanager"
    elif [[ "$backend" == systemd-resolved ]] && ((${#VPS_DNS_NETWORKD_TARGETS[@]} > 0)); then
        kind="resolved-files"
        backup="$(vps_dns_backup_resolved_files "$root" "$source")" || return $?
    elif [[ -f "$(vps_dns_path "$source")" && ! -L "$(vps_dns_path "$source")" ]]; then
        backup="$(vps_cmd_backup_file "dns" "$source")" || return $?
    else
        kind="absent"
        printf 'VPSCTL_DNS_TARGET_WAS_ABSENT\n' | vps_dns_atomic_write "$state_logical" 0600 || return 20
        backup="$(vps_cmd_backup_file "dns" "$state_logical")" || return $?
    fi
    metadata_logical="${backup%/*}/metadata"
    if [[ "${VPSCTL_TESTING:-0}" == "1" ]]; then
        metadata_logical="${metadata_logical#"${VPSCTL_SYSTEM_ROOT%/}"}"
    fi
    {
        printf 'backend=%s\n' "$backend"
        printf 'kind=%s\n' "$kind"
        printf 'target=%s\n' "$source"
        printf 'backup=%s\n' "$backup"
    } | vps_dns_atomic_write "$metadata_logical" 0600 || return 20
    {
        printf 'backend=%s\n' "$backend"
        printf 'kind=%s\n' "$kind"
        printf 'target=%s\n' "$source"
        printf 'backup=%s\n' "$backup"
    } | vps_dns_atomic_write /var/lib/vpsctl/backups/network/dns/latest 0600 || return 20
    VPS_DNS_BACKUP_PATH="$backup"
}

vps_dns_collect_search() {
    local file line rest
    file="$(vps_dns_path /etc/resolv.conf)"
    [[ -r "$file" ]] || return 0
    while IFS= read -r line || [[ -n "$line" ]]; do
        if [[ "$line" =~ ^[[:space:]]*search[[:space:]]+ ]]; then
            rest="${line#*search}"
            rest="${rest#${rest%%[![:space:]]*}}"
            printf '%s\n' "$rest"
            return 0
        fi
    done <"$file"
}

vps_dns_collect_options() {
    local file line rest
    file="$(vps_dns_path /etc/resolv.conf)"
    [[ -r "$file" ]] || return 0
    while IFS= read -r line || [[ -n "$line" ]]; do
        if [[ "$line" =~ ^[[:space:]]*options[[:space:]]+ ]]; then
            rest="${line#*options}"
            rest="${rest#${rest%%[![:space:]]*}}"
            printf '%s\n' "$rest"
            return 0
        fi
    done <"$file"
}

vps_dns_plain_content() {
    local file line inserted=0 server output=""
    file="$(vps_dns_path /etc/resolv.conf)"
    if [[ -r "$file" ]]; then
        while IFS= read -r line || [[ -n "$line" ]]; do
            if [[ "$line" =~ ^[[:space:]]*nameserver[[:space:]]+ ]]; then
                if ((inserted == 0)); then
                    for server in "${VPS_DNS_SERVERS[@]}"; do output+="nameserver ${server}"$'\n'; done
                    inserted=1
                fi
                continue
            fi
            output+="$line"$'\n'
        done <"$file" || return 20
    fi
    if ((inserted == 0)); then
        for server in "${VPS_DNS_SERVERS[@]}"; do output+="nameserver ${server}"$'\n'; done
    fi
    printf '%s' "$output"
}

vps_dns_write_plain() {
    local content
    # 末尾标记保留生成内容的换行；生成失败时不进入写入。
    content="$(vps_dns_plain_content && printf '.')" || return 20
    printf '%s' "${content%.}" | vps_dns_atomic_write /etc/resolv.conf 0644 || return 20
}

vps_dns_resolved_content() {
    local joined
    joined="$(vps_dns_join_servers)"
    printf '[Resolve]\nDNS=\nDNS=%s\nFallbackDNS=\nDomains=~.\n' "$joined"
}

vps_dns_write_resolved() {
    local content target
    content="$(vps_dns_resolved_content && printf '.')" || return 20
    printf '%s' "${content%.}" | vps_dns_atomic_write /etc/systemd/resolved.conf.d/90-vpsctl-dns.conf 0644 || return 20
    for target in "${VPS_DNS_NETWORKD_TARGETS[@]}"; do
        if content="$(vps_dns_networkd_content "$target" && printf '.')" &&
            printf '%s' "${content%.}" | vps_dns_atomic_write "$target" 0644; then
            continue
        fi
        vps_cmd_error "全局 DNS 已写入，但未能写入 $target"
        vps_dns_report_restore
        return 30
    done
}

vps_dns_openresolv_content() {
    local file line output="" joined
    file="$(vps_dns_path /etc/resolvconf.conf)"
    if [[ -r "$file" ]]; then
        while IFS= read -r line || [[ -n "$line" ]]; do
            [[ "$line" =~ ^[[:space:]]*(name_servers|name_server_blacklist)[[:space:]]*= ]] && continue
            case "$line" in
                'replace="$replace nameserver/*/"' | "replace='\$replace nameserver/*/'") continue ;;
            esac
            output+="$line"$'\n'
        done <"$file" || return 20
    fi
    joined="$(vps_dns_join_servers)"
    output+="name_servers=\"${joined}\""$'\n'
    output+='replace="$replace nameserver/*/"'$'\n'
    printf '%s' "$output"
}

vps_dns_write_openresolv() {
    local content
    content="$(vps_dns_openresolv_content && printf '.')" || return 20
    printf '%s' "${content%.}" | vps_dns_atomic_write /etc/resolvconf.conf 0644 || return 20
}

vps_dns_nm_target_args() {
    local -n target_args="$1"
    local server search options v4="" v6=""
    for server in "${VPS_DNS_SERVERS[@]}"; do
        if vps_dns_is_ipv4 "$server"; then v4+="${v4:+ }$server"; else v6+="${v6:+ }$server"; fi
    done
    search="$(vps_dns_collect_search)" || return 20
    options="$(vps_dns_collect_options)" || return 20
    options="${options//$'\t'/ }"
    while [[ "$options" == *"  "* ]]; do options="${options//  / }"; done
    options="${options// /,}"
    target_args=(
        ipv4.dns "$v4" ipv4.ignore-auto-dns yes ipv6.dns "$v6" ipv6.ignore-auto-dns yes
        ipv4.dns-search "$search" ipv6.dns-search "$search"
        ipv4.dns-options "$options" ipv6.dns-options "$options"
    )
}

vps_dns_write_nm() {
    local -a nm_args=()
    vps_dns_nm_target_args nm_args || return 20
    vps_cmd_run nmcli connection modify "$VPS_DNS_NM_CONNECTION" "${nm_args[@]}" || return 20
}

vps_dns_nm_normalize_property() {
    local property="$1" value="$2"
    local -a values=()
    case "$property" in
        *.ignore-auto-dns)
            case "${value,,}" in
                yes | true | on) printf 'yes' ;;
                no | false | off) printf 'no' ;;
                *) return 1 ;;
            esac
            ;;
        *)
            value="${value//,/ }"
            value="${value//$'\n'/ }"
            IFS=$' \t' read -r -a values <<<"$value"
            if ((${#values[@]} == 1)) && [[ "${values[0]}" == -- ]]; then values=(); fi
            local IFS=' '
            printf '%s' "${values[*]}"
            ;;
    esac
}

vps_dns_nm_config_matches() {
    local index property actual expected resolv
    local -a nm_args=()
    resolv="$(vps_dns_path /etc/resolv.conf)" || return 1
    [[ -r "$resolv" ]] || return 1
    vps_dns_nm_target_args nm_args || return 1
    for ((index = 0; index < ${#nm_args[@]}; index += 2)); do
        property="${nm_args[$index]}"
        actual="$(nmcli --escape no -g "$property" connection show "$VPS_DNS_NM_CONNECTION" 2>/dev/null)" || return 1
        actual="$(vps_dns_nm_normalize_property "$property" "$actual")" || return 1
        expected="$(vps_dns_nm_normalize_property "$property" "${nm_args[$((index + 1))]}")" || return 1
        [[ "$actual" == "$expected" ]] || return 1
    done
}

vps_dns_file_matches() {
    local target="$1" file actual expected
    shift
    file="$(vps_dns_path "$target")" || return 1
    [[ -f "$file" && -r "$file" && ! -L "$file" ]] || return 1
    actual="$(cat -- "$file")" || return 1
    expected="$("$@")" || return 1
    [[ "$actual" == "$expected" ]]
}

vps_dns_config_matches() {
    local backend="$1" target
    case "$backend" in
        networkmanager) vps_dns_nm_config_matches; return $? ;;
        systemd-resolved)
            vps_dns_file_matches /etc/systemd/resolved.conf.d/90-vpsctl-dns.conf vps_dns_resolved_content || return 1
            for target in "${VPS_DNS_NETWORKD_TARGETS[@]}"; do
                vps_dns_file_matches "$target" vps_dns_networkd_content "$target" || return 1
            done
            ;;
        openresolv) vps_dns_file_matches /etc/resolvconf.conf vps_dns_openresolv_content ;;
        plain) vps_dns_file_matches /etc/resolv.conf vps_dns_plain_content ;;
        *) return 1 ;;
    esac
}

vps_dns_refresh_backend() {
    local backend="${1:-}"
    [[ -n "$backend" ]] || {
        vps_dns_detect_backend
        backend="$VPS_DNS_BACKEND"
    }
    case "$backend" in
        networkmanager)
            [[ -n "$VPS_DNS_NM_DEVICE" ]] || {
                vps_cmd_error "NetworkManager 默认设备未知"
                return 3
            }
            vps_cmd_run nmcli connection reload || return 20
            vps_cmd_run nmcli device reapply "$VPS_DNS_NM_DEVICE" || return 20
            ;;
        systemd-resolved)
            if [[ $# == 0 ]]; then vps_dns_networkd_discover managed || return $?; fi
            vps_cmd_run systemctl restart systemd-resolved || return 20
            vps_dns_networkd_refresh "${2:-reapply}" || return 20
            ;;
        openresolv) vps_cmd_run resolvconf -u || return 20 ;;
        debian-resolvconf | conflict | unsafe-symlink)
            vps_cmd_error "DNS 后端所有权不明确，无法安全刷新"
            return 3
            ;;
        plain) : ;;
    esac
    if command -v resolvectl >/dev/null 2>&1; then
        vps_cmd_run resolvectl flush-caches || return 20
    elif command -v systemd-resolve >/dev/null 2>&1; then
        vps_cmd_run systemd-resolve --flush-caches || return 20
    fi
}

vps_dns_effective_servers() {
    local output line rest token owner
    local IFS=$' \t\n'
    case "${VPS_DNS_BACKEND:-plain}" in
        networkmanager)
            owner="$(vps_dns_resolv_link_owner)"
            if [[ "$owner" == systemd-resolved ]]; then
                if output="$(resolvectl dns 2>/dev/null)"; then :; else return 20; fi
                output="$(while IFS= read -r line; do
                    rest="${line#*:}"
                    printf '%s ' "$rest"
                done <<<"$output")"
            else
                if output="$(nmcli --escape no -g IP4.DNS,IP6.DNS device show 2>/dev/null)"; then :; else return 20; fi
                output="${output//,/ }"
            fi
            ;;
        systemd-resolved)
            if output="$(resolvectl dns 2>/dev/null)"; then :; else return 20; fi
            output="$(while IFS= read -r line; do
                rest="${line#*:}"
                printf '%s ' "$rest"
            done <<<"$output")"
            ;;
        *)
            vps_dns_read_servers
            return 0
            ;;
    esac
    output="${output//$'\n'/ }"
    for token in $output; do
        [[ "$token" == -- ]] && continue
        vps_dns_resolved_server_ip "$token" || return 20
    done
    return 0
}

vps_dns_verify_servers() {
    local actual server line found missing=0 extra=0 expected
    if actual="$(vps_dns_effective_servers)"; then :; else return 20; fi
    for server in "${VPS_DNS_SERVERS[@]}"; do
        found=0
        while IFS= read -r line; do [[ "$line" == "$server" ]] && found=1; done <<<"$actual"
        if ((found == 0)); then
            vps_cmd_error "已配置的服务器未生效：$server"
            missing=1
        fi
    done
    while IFS= read -r line; do
        [[ -n "$line" ]] || continue
        if vps_dns_is_ipv4 "$line" && [[ "$line" == 127.* ]]; then continue; fi
        [[ "$line" == "::1" ]] && continue
        found=0
        for expected in "${VPS_DNS_SERVERS[@]}"; do [[ "$line" == "$expected" ]] && found=1; done
        if ((found == 0)); then
            vps_cmd_error "检测到非预期的活动上游 DNS 服务器：$line"
            extra=1
        fi
    done <<<"$actual"
    ((missing == 0 && extra == 0)) || return 20
}

vps_dns_verify_system_resolution() {
    local tool output

    if command -v getent >/dev/null 2>&1; then
        output="$(getent ahosts "$VPS_DNS_TEST_DOMAIN" 2>/dev/null)" || return 1
        vps_dns_output_has_address getent "" "$output"
        return $?
    elif command -v host >/dev/null 2>&1; then
        tool=host
    else
        tool="$(vps_dns_query_tool 2>/dev/null || true)"
        if [[ -z "$tool" ]]; then
            vps_dns_install_query_tool || return $?
            tool="$(vps_dns_query_tool 2>/dev/null || true)"
            if [[ -z "$tool" && "${VPSCTL_DRY_RUN:-0}" == "1" ]]; then
                vps_cmd_info "演练：安装依赖后将验证系统解析链路"
                return 0
            fi
        fi
        [[ -n "$tool" ]] || {
            vps_cmd_error "没有可用于验证系统解析链路的工具"
            return 3
        }
    fi
    vps_cmd_info "getent 不可用，使用 $tool 检查默认 DNS 配置"
    vps_dns_query "$tool" "" "$VPS_DNS_TEST_DOMAIN"
}

vps_dns_verify() {
    local server effective resolution="系统解析"
    [[ -n "${VPS_DNS_BACKEND:-}" ]] || vps_dns_detect_backend
    if ((${#VPS_DNS_SERVERS[@]} == 0)); then
        if effective="$(vps_dns_effective_servers)"; then :; else return 20; fi
        while IFS= read -r server; do [[ -n "$server" ]] && VPS_DNS_SERVERS+=("$server"); done <<<"$effective"
    fi
    ((${#VPS_DNS_SERVERS[@]} > 0)) || {
        vps_cmd_error "未检测到活动 DNS 服务器"
        return 10
    }
    vps_dns_verify_servers || return 20
    command -v getent >/dev/null 2>&1 || resolution="默认 DNS 解析"
    vps_dns_verify_system_resolution || {
        vps_cmd_error "$resolution $VPS_DNS_TEST_DOMAIN 失败"
        return 20
    }
    vps_cmd_success "DNS 服务器与${resolution}验证通过"
}

vps_dns_report_restore() {
    local command='vpsctl network dns restore'
    if [[ -n "${VPS_DNS_BACKUP_PATH:-}" ]]; then
        printf -v command '%s --backup %q' "$command" "$VPS_DNS_BACKUP_PATH"
    fi
    vps_cmd_error "可执行恢复命令：$command"
}

vps_dns_set() {
    local backend status managed_target="" target
    if vps_dns_test_candidates; then :; else
        status=$?
        [[ "$status" == 64 ]] && {
            vps_cmd_info "DNS 操作已取消，未做更改"
            return 0
        }
        vps_cmd_error "候选服务器测试失败，未写入任何配置"
        return "$status"
    fi
    if [[ "${VPSCTL_DRY_RUN:-0}" != "1" ]]; then
        if vps_cmd_confirm "是否使用已通过测试的服务器替换系统 DNS 配置？"; then :; else
            status=$?
            if [[ "$status" == 1 ]]; then
                vps_cmd_info "DNS 更改已取消，未做更改"
                return 0
            fi
            return "$status"
        fi
        vps_cmd_require_root || return $?
    fi
    vps_dns_detect_backend
    backend="$VPS_DNS_BACKEND"
    case "$backend" in
        debian-resolvconf)
            vps_cmd_error "检测到旧版 Debian resolvconf 所有权，拒绝不安全的修改"
            return 3
            ;;
        conflict | unsafe-symlink)
            vps_cmd_error "resolv.conf 所有权冲突或未知，拒绝修改"
            return 3
            ;;
    esac
    if vps_dns_alpine_plain_dhcp_conflict "$backend"; then
        vps_cmd_error "Alpine DHCP 会覆盖静态 /etc/resolv.conf；请先配置 openresolv，或为 udhcpc 设置 RESOLV_CONF=\"no\"、为 dhcpcd 设置 'nohook resolv.conf'"
        return 3
    fi
    case "$backend" in
        systemd-resolved) managed_target="/etc/systemd/resolved.conf.d/90-vpsctl-dns.conf" ;;
        openresolv) managed_target="/etc/resolvconf.conf" ;;
        plain) managed_target="/etc/resolv.conf" ;;
    esac
    if [[ "$backend" == systemd-resolved ]]; then
        command -v resolvectl >/dev/null 2>&1 && command -v systemctl >/dev/null 2>&1 || {
            vps_cmd_error "systemd-resolved 后端需要 resolvectl 和 systemctl"
            return 3
        }
    fi
    if [[ -n "$managed_target" && -L "$(vps_dns_path "$managed_target")" ]]; then
        vps_cmd_error "受管 DNS 目标是符号链接，拒绝替换：$managed_target"
        return 3
    fi
    if [[ -n "$managed_target" ]]; then vps_dns_require_writable_target "$managed_target" || return $?; fi
    if [[ "${VPSCTL_DRY_RUN:-0}" != "1" ]]; then
        vps_cmd_ensure_tools network-dns flock || return $?
        vps_cmd_lock "network-dns" || return $?
        trap 'vps_cmd_unlock; trap - RETURN' RETURN
    fi
    if [[ "$backend" == systemd-resolved ]]; then
        vps_dns_networkd_discover || return $?
        for target in "${VPS_DNS_NETWORKD_TARGETS[@]}"; do
            vps_dns_require_writable_target "$target" || return $?
        done
    fi
    if [[ "${VPSCTL_DRY_RUN:-0}" != "1" ]]; then
        if vps_dns_config_matches "$backend" && vps_dns_verify >/dev/null 2>&1; then
            vps_cmd_success "DNS 配置已一致且验证通过，无需重新应用"
            return 0
        fi
        vps_dns_backup_current "$backend" || return 20
    fi
    case "$backend" in
        networkmanager) vps_dns_write_nm || return 20 ;;
        systemd-resolved) vps_dns_write_resolved || return $? ;;
        openresolv) vps_dns_write_openresolv || return 20 ;;
        plain) vps_dns_write_plain || return 20 ;;
    esac
    if ! vps_dns_refresh_backend "$backend" changed; then
        vps_cmd_error "DNS 已写入但刷新失败"
        vps_dns_report_restore
        return 30
    fi
    if [[ "${VPSCTL_DRY_RUN:-0}" != "1" ]] && ! vps_dns_verify; then
        vps_cmd_warning "更改后验证失败，新配置已保留"
        vps_dns_report_restore
        return 30
    fi
    return 0
}

vps_dns_restore_resolved_files() {
    local backup="$1" source="$2" count line state mode target mapped payload retry index=0 changed=0
    local -n refresh_mode="$3"
    local -a targets=() modes=() paths=()
    local -A seen=()

    [[ "${backup##*/}" == manifest ]] || return 10
    {
        IFS= read -r count || return 10
        while IFS= read -r line || [[ -n "$line" ]]; do
            IFS=$'\t' read -r state mode target <<<"$line"
            [[ "$line" == "$state"$'\t'"$mode"$'\t'"$target" ]] || return 10
            index=$((index + 1))
            if ((index == 1)); then
                [[ "$target" == "$source" ]] || return 10
            else
                vps_dns_networkd_valid_target "$target" || return 10
            fi
            [[ -z "${seen[$target]:-}" ]] || return 10
            seen[$target]=1
            payload="${backup%/*}/$index.conf"
            case "$state" in
                file) [[ "$mode" =~ ^[0-7]{4}$ && -f "$payload" && ! -L "$payload" && -r "$payload" ]] || return 10 ;;
                absent) [[ "$mode" == - && ! -e "$payload" && ! -L "$payload" ]] || return 10 ;;
                *) return 10 ;;
            esac
            vps_dns_require_writable_target "$target" || return $?
            mapped="$(vps_dns_path "$target")" || return $?
            targets+=("$target")
            modes+=("$mode")
            paths+=("$mapped")
        done
    } <"$backup" || return 10
    [[ "$index" == "$count" && "$index" -gt 1 ]] || return 10

    for index in "${!targets[@]}"; do
        target="${targets[index]}"
        mapped="${paths[index]}"
        mode="${modes[index]}"
        if [[ "$mode" == - ]]; then
            if [[ ! -e "$mapped" ]]; then
                # Retrying after a partial restore can require reapplying an
                # already removed drop-in even if reload sees no disk change.
                if ((index > 0)); then refresh_mode=reapply; fi
                [[ "${VPSCTL_DRY_RUN:-0}" == "1" ]] || continue
            fi
            if vps_cmd_run rm -f -- "$mapped"; then changed=1; continue; fi
        elif vps_dns_atomic_write "$target" "$mode" <"${backup%/*}/$((index + 1)).conf"; then
            changed=1
            continue
        fi
        vps_cmd_error "无法恢复 DNS 配置文件：$target"
        if ((changed)) && [[ "${VPSCTL_DRY_RUN:-0}" != "1" ]]; then
            vps_cmd_warning "已恢复部分 DNS 配置文件"
            printf -v retry '%q' "$backup"
            vps_cmd_error "可执行重试命令：vpsctl network dns restore --backup $retry"
            return 30
        fi
        return 20
    done
    VPS_DNS_NETWORKD_TARGETS=("${targets[@]:1}")
}

vps_dns_restore() {
    local selected="" record root target="" backup="" key value kind="" saved_backend="" current_backend connection="" device="" metadata selected_parent root_real status
    local backend_count=0 kind_count=0 target_count=0 backup_count=0 latest_backend="" latest_kind="" latest_target="" latest_record latest_after_lock retry
    local -a nm_args=()
    local -a nm_properties=(ipv4.dns ipv4.ignore-auto-dns ipv4.dns-search ipv4.dns-options ipv6.dns ipv6.ignore-auto-dns ipv6.dns-search ipv6.dns-options)
    local -A nm_seen=()
    local property networkd_refresh_mode=changed
    VPS_DNS_NETWORKD_TARGETS=()
    VPS_DNS_NETWORKD_LINKS=()
    while (($# > 0)); do
        case "$1" in
            --backup)
                (($# >= 2)) || {
                    vps_cmd_error "--backup 需要路径"
                    return 2
                }
                selected="$2"
                shift 2
                ;;
            *)
                vps_cmd_error "未知 restore 选项：$1"
                return 2
                ;;
        esac
    done
    [[ "${VPSCTL_DRY_RUN:-0}" == "1" ]] || vps_cmd_require_root || return $?
    root="$(vps_dns_backup_root)" || return 10
    vps_cmd_require_no_symlink_components "$root" || return 10
    [[ -d "$root" ]] || {
        vps_cmd_error "DNS 备份根目录缺失或不安全"
        return 10
    }
    record="${root}/latest"
    if [[ -z "$selected" ]]; then
        [[ -f "$record" && -r "$record" && ! -L "$record" ]] || {
            vps_cmd_error "最新 DNS 备份元数据缺失或不安全"
            return 10
        }
        latest_record="$(cat -- "$record" && printf '.')" || return 10
        while IFS='=' read -r key value || [[ -n "$key$value" ]]; do
            case "$key" in
                backend)
                    latest_backend="$value"
                    backend_count=$((backend_count + 1))
                    ;;
                kind)
                    latest_kind="$value"
                    kind_count=$((kind_count + 1))
                    ;;
                target)
                    latest_target="$value"
                    target_count=$((target_count + 1))
                    ;;
                backup)
                    backup="$value"
                    backup_count=$((backup_count + 1))
                    ;;
                *) return 10 ;;
            esac
        done < <(printf '%s' "${latest_record%.}")
        [[ "$backend_count" == 1 && "$kind_count" == 1 && "$target_count" == 1 && "$backup_count" == 1 ]] || return 10
    else
        backup="$selected"
    fi
    [[ "$backup" == /* && -f "$backup" && -r "$backup" && ! -L "$backup" ]] || {
        vps_cmd_error "备份文件缺失或不安全"
        return 10
    }
    vps_cmd_require_no_symlink_components "$backup" || return 10
    root_real="$(cd -- "$root" && pwd -P)" || return 10
    selected_parent="$(cd -- "${backup%/*}" && pwd -P)" || return 10
    [[ "$selected_parent" == "$root_real"/* ]] || {
        vps_cmd_error "备份路径超出固定 DNS 备份根目录"
        return 10
    }
    backup="${selected_parent}/${backup##*/}"
    metadata="${selected_parent}/metadata"
    [[ -f "$metadata" && -r "$metadata" && ! -L "$metadata" ]] || {
        vps_cmd_error "备份元数据缺失或不安全"
        return 10
    }
    backend_count=0 kind_count=0 target_count=0 backup_count=0
    while IFS='=' read -r key value || [[ -n "$key$value" ]]; do
        case "$key" in
            backend)
                saved_backend="$value"
                backend_count=$((backend_count + 1))
                ;;
            kind)
                kind="$value"
                kind_count=$((kind_count + 1))
                ;;
            target)
                target="$value"
                target_count=$((target_count + 1))
                ;;
            backup)
                [[ "$value" == "$backup" ]] || return 10
                backup_count=$((backup_count + 1))
                ;;
            *) return 10 ;;
        esac
    done <"$metadata"
    [[ "$backend_count" == 1 && "$kind_count" == 1 && "$target_count" == 1 && "$backup_count" == 1 ]] || return 10
    if [[ -z "$selected" ]]; then
        [[ "$latest_backend" == "$saved_backend" && "$latest_kind" == "$kind" && "$latest_target" == "$target" ]] || return 10
    fi
    case "$saved_backend:$kind:$target" in
        networkmanager:networkmanager:@networkmanager | systemd-resolved:file:/etc/systemd/resolved.conf.d/90-vpsctl-dns.conf | systemd-resolved:absent:/etc/systemd/resolved.conf.d/90-vpsctl-dns.conf | systemd-resolved:resolved-files:/etc/systemd/resolved.conf.d/90-vpsctl-dns.conf | openresolv:file:/etc/resolvconf.conf | openresolv:absent:/etc/resolvconf.conf | plain:file:/etc/resolv.conf | plain:absent:/etc/resolv.conf) ;;
        *)
            vps_cmd_error "DNS 备份元数据组合无效"
            return 10
            ;;
    esac
    vps_dns_detect_backend
    current_backend="$VPS_DNS_BACKEND"
    [[ "$current_backend" == "$saved_backend" ]] || {
        vps_cmd_error "当前 DNS 权威后端与备份后端不匹配"
        return 3
    }
    if [[ "$target" == /* && "$kind" != resolved-files ]]; then vps_dns_require_writable_target "$target" || return $?; fi
    if [[ "${VPSCTL_DRY_RUN:-0}" != "1" ]]; then
        vps_cmd_ensure_tools network-dns flock || return $?
        if vps_cmd_confirm "是否从 $backup 恢复 DNS 配置？"; then :; else
            status=$?
            if [[ "$status" == 1 ]]; then
                vps_cmd_info "DNS 恢复已取消，未做更改"
                return 0
            fi
            return "$status"
        fi
        vps_cmd_lock "network-dns" || return $?
        trap 'vps_cmd_unlock; trap - RETURN' RETURN
        if [[ -z "$selected" ]]; then
            if [[ ! -f "$record" || ! -r "$record" || -L "$record" ]] ||
                ! latest_after_lock="$(cat -- "$record" && printf '.')" || [[ "$latest_after_lock" != "$latest_record" ]]; then
                vps_cmd_error "最新 DNS 备份已变化，请重新执行恢复"
                return 3
            fi
        fi
    fi
    case "$kind" in
        resolved-files)
            if vps_dns_restore_resolved_files "$backup" "$target" networkd_refresh_mode; then :; else
                status=$?
                [[ "$status" != 10 ]] || vps_cmd_error "DNS 备份清单或文件无效：$backup"
                return "$status"
            fi
            ;;
        networkmanager)
            while IFS='=' read -r key value; do
                case "$key" in
                    connection)
                        [[ -z "${nm_seen[connection]:-}" ]] || return 10
                        nm_seen[connection]=1
                        connection="$value"
                        ;;
                    device)
                        [[ -z "${nm_seen[device]:-}" ]] || return 10
                        nm_seen[device]=1
                        device="$value"
                        ;;
                    ipv4.dns | ipv4.ignore-auto-dns | ipv4.dns-search | ipv4.dns-options | ipv6.dns | ipv6.ignore-auto-dns | ipv6.dns-search | ipv6.dns-options)
                        [[ -z "${nm_seen[$key]:-}" ]] || return 10
                        nm_seen[$key]=1
                        nm_args+=("$key" "$value")
                        ;;
                    *) return 10 ;;
                esac
            done <"$backup"
            [[ "${nm_seen[connection]:-}" == 1 && "${nm_seen[device]:-}" == 1 ]] && vps_dns_valid_nm_identity "$connection" "$device" || {
                vps_cmd_error "NetworkManager 备份中的 connection 或 device 无效"
                return 10
            }
            for property in "${nm_properties[@]}"; do [[ "${nm_seen[$property]:-}" == 1 ]] || {
                vps_cmd_error "NetworkManager 备份缺少 $property"
                return 10
            }; done
            VPS_DNS_NM_CONNECTION="$connection"
            VPS_DNS_NM_DEVICE="$device"
            vps_cmd_run nmcli connection modify "$connection" "${nm_args[@]}" || return 20
            ;;
        absent)
            vps_cmd_run rm -f -- "$(vps_dns_path "$target")" || return 20
            ;;
        file)
            if [[ "${VPSCTL_DRY_RUN:-0}" != "1" && -f "$(vps_dns_path "$target")" ]]; then
                vps_cmd_backup_file "dns" "$target" >/dev/null || return 20
            fi
            vps_dns_atomic_write "$target" 0644 <"$backup" || return 20
            ;;
    esac
    if vps_dns_refresh_backend "$saved_backend" "$networkd_refresh_mode"; then :; else
        status=$?
        if [[ "${VPSCTL_DRY_RUN:-0}" == "1" ]]; then
            vps_cmd_error "无法规划 DNS 后端刷新"
            return "$status"
        fi
        printf -v retry '%q' "$backup"
        vps_cmd_warning "DNS 已恢复，但刷新失败"
        vps_cmd_error "可执行重试命令：vpsctl network dns restore --backup $retry"
        return 30
    fi
    if [[ "${VPSCTL_DRY_RUN:-0}" == "1" ]]; then
        vps_cmd_info "演练：将从 $backup 恢复 DNS 配置"
    else
        vps_cmd_success "已从 $backup 恢复 DNS 配置"
    fi
}

vps_dns_prompt_test_args() {
    local raw token domain_choice domain
    local -a tokens=() args=()

    vps_cmd_warning "请仅使用可信的 DNS 服务器 IP 地址。"
    raw="$(vps_cmd_prompt_value "输入一至三个 DNS 服务器（空格或逗号分隔）" "1.1.1.1 8.8.8.8")" || return $?
    raw="${raw//,/ }"
    IFS=$' \t' read -r -a tokens <<<"$raw"
    for token in "${tokens[@]}"; do
        [[ -n "$token" ]] && args+=(--server "$token")
    done
    domain_choice="$(vps_cmd_prompt_select \
        "选择测试域名" example \
        example "使用 example.com" \
        custom "输入自定义域名")" || return $?
    if [[ "$domain_choice" == "custom" ]]; then
        domain="$(vps_cmd_prompt_value "输入测试域名" example.com)" || return $?
        args+=(--test-domain "$domain")
    fi
    vps_dns_parse_servers "${args[@]}"
}

vps_dns_menu_snapshot() {
    local servers="" first="未检测到"

    vps_dns_detect_backend || true
    servers="$(vps_dns_effective_servers 2>/dev/null || true)"
    if [[ -n "$servers" ]]; then
        first="${servers%%$'\n'*}"
        [[ -n "$first" ]] || first="未检测到"
    fi
    printf '当前  %s  ·  服务器 %s' "$(vps_dns_backend_display "${VPS_DNS_BACKEND:-未知}")" "$first"
}

vps_dns_menu() {
    local choice status=0 prompt_status action_status snapshot

    while true; do
        snapshot="$(vps_dns_menu_snapshot 2>/dev/null || true)"
        [[ -z "$snapshot" ]] || printf ' %s\n' "$snapshot" >&2
        choice="$(vps_cmd_prompt_select \
            "DNS 管理" show \
            show "显示状态" \
            test "测试服务器" \
            set "设置服务器" \
            verify "验证配置" \
            refresh "刷新后端" \
            restore "恢复最新备份" \
            quit "退出")" || {
                prompt_status=$?
                ((prompt_status == 130)) && return "$status"
                return "$prompt_status"
            }
        case "$choice" in
            show) vps_dns_show || status=$? ;;
            test | set)
                if vps_dns_prompt_test_args; then
                    if [[ "$choice" == test ]]; then
                        vps_dns_test_candidates || status=$?
                    else
                        vps_dns_set || status=$?
                    fi
                else
                    action_status=$?
                    [[ "$action_status" == "130" ]] || status="$action_status"
                fi
                ;;
            verify)
                VPS_DNS_SERVERS=()
                VPS_DNS_BACKEND=""
                vps_dns_verify || status=$?
                ;;
            refresh)
                if vps_cmd_require_root; then
                    vps_dns_refresh_backend || status=$?
                else
                    status=$?
                fi
                ;;
            restore) vps_dns_restore || status=$? ;;
            quit) return "$status" ;;
            *)
                vps_cmd_error "交互选择返回了未知 DNS 动作：${choice}"
                return 70
                ;;
        esac
    done
}

vps_dns_parse_standalone_globals() {
    VPS_DNS_ARGS=()
    while (($# > 0)); do
        case "$1" in
            --dry-run) VPSCTL_DRY_RUN=1 ;;
            --install-deps) VPSCTL_INSTALL_DEPS=1 ;;
            --yes) VPSCTL_ASSUME_YES=1 ;;
            --non-interactive) VPSCTL_NON_INTERACTIVE=1 ;;
            --quiet) VPSCTL_QUIET=1 ;;
            --verbose) VPSCTL_VERBOSE=1 ;;
            --no-color) VPSCTL_NO_COLOR=1 ;;
            --)
                shift
                VPS_DNS_ARGS=("$@")
                return 0
                ;;
            *)
                VPS_DNS_ARGS=("$@")
                return 0
                ;;
        esac
        shift
    done
}

vps_dns_main() {
    local action status
    vps_dns_parse_standalone_globals "$@"
    set -- "${VPS_DNS_ARGS[@]}"
    action="${1:-}"
    if [[ "$action" == help || "$action" == -h || "$action" == --help ]]; then
        (($# == 1)) || {
            vps_cmd_error "help 不接受额外参数"
            return 2
        }
        vps_dns_usage
        return 0
    fi
    vps_dns_require_linux || return $?
    if [[ -z "$action" ]]; then
        if [[ "${VPSCTL_NON_INTERACTIVE:-0}" != "1" && -t 0 && -t 1 ]]; then vps_dns_menu; else vps_dns_show; fi
        return $?
    fi
    shift || true
    case "$action" in
        show)
            (($# == 0)) || {
                vps_cmd_error "show 不接受选项"
                return 2
            }
            vps_dns_show
            ;;
        test)
            if vps_dns_parse_servers "$@"; then :; else
                status=$?
                [[ "$status" == 64 ]] && return 0
                return "$status"
            fi
            if vps_dns_test_candidates; then return 0; else
                status=$?
                [[ "$status" == 64 ]] && return 0
                return "$status"
            fi
            ;;
        set)
            if vps_dns_parse_servers "$@"; then :; else
                status=$?
                [[ "$status" == 64 ]] && return 0
                return "$status"
            fi
            vps_dns_set
            ;;
        refresh)
            (($# == 0)) || {
                vps_cmd_error "refresh 不接受选项"
                return 2
            }
            vps_cmd_require_root && vps_dns_refresh_backend
            ;;
        verify)
            (($# == 0)) || {
                vps_cmd_error "verify 不接受选项"
                return 2
            }
            VPS_DNS_SERVERS=()
            vps_dns_verify
            ;;
        restore) vps_dns_restore "$@" ;;
        *)
            vps_cmd_error "未知 DNS 动作：$action"
            vps_dns_usage >&2
            return 2
            ;;
    esac
}

if [[ "${BASH_SOURCE[0]}" == "$0" ]]; then
    vps_dns_main "$@"
fi
