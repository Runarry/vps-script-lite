#!/usr/bin/env bash

declare -a VPS_DNS_NETWORKD_TARGETS=() VPS_DNS_NETWORKD_LINKS=()

vps_dns_networkd_valid_target() {
    [[ "$1" =~ ^/etc/systemd/network/[a-zA-Z0-9_@:+.-]+\.network\.d/90-vpsctl-dns\.conf$ ]]
}

vps_dns_networkd_version() {
    local version
    version="$(networkctl --version)" || return 20
    [[ "$version" =~ ^systemd[[:space:]]+([0-9]+) ]] || return 20
    printf '%s\n' "${BASH_REMATCH[1]}"
}

vps_dns_networkd_content() {
    local major section
    vps_dns_networkd_valid_target "$1" || return 10
    major="$(vps_dns_networkd_version)" || return 20
    for section in DHCPv4 DHCPv6 IPv6AcceptRA; do
        printf '[%s]\nUseDNS=no\n' "$section"
        if ((major >= 257)); then printf 'UseDNR=no\n'; fi
    done
}

vps_dns_networkd_resolved_links() {
    local output line index name token ip
    local header='^Link[[:space:]]+([0-9]+)[[:space:]]+\(([^)]+)\):[[:space:]]*(.*)$'
    local -a tokens=()
    output="$(LC_ALL=C resolvectl dns)" || return 20
    while IFS= read -r line; do
        case "$line" in Global:* | '') continue ;; esac
        [[ "$line" =~ $header ]] || { vps_cmd_error "无法读取 resolved 链路：$line"; return 20; }
        index="${BASH_REMATCH[1]}" name="${BASH_REMATCH[2]}"
        IFS=$' \t' read -r -a tokens <<<"${BASH_REMATCH[3]}"
        printf '%s\t%s\t' "$index" "$name"
        for token in "${tokens[@]}"; do
            ip="$(vps_dns_resolved_server_ip "$token")" || {
                vps_cmd_error "无法确认接口 $name 的 DNS 地址：$token"
                return 3
            }
            if [[ "$ip" == ::1 || "$ip" == 127.* ]]; then continue; fi
            printf '%s ' "$ip"
        done
        printf '\n'
    done <<<"$output"
}

vps_dns_networkd_active() {
    local rc
    systemctl is-active --quiet systemd-networkd && return 0
    rc=$?
    case "$rc" in 3 | 4) return 1 ;; esac
    vps_cmd_error '无法确认 systemd-networkd 的运行状态'
    return 20
}

# stdin for the helper is networkd's inventory; fd 3 carries resolved's per-link
# DNS for discovery. Both commands must succeed before any result is consumed.
vps_dns_networkd_inventory() {
    local inventory etc
    command -v networkctl >/dev/null || {
        vps_cmd_error '读取 systemd-networkd 链路需要 networkctl'
        return 3
    }
    if ! command -v python3 >/dev/null; then
        vps_cmd_ensure_tools network-dns python3 >&2 || return $?
        command -v python3 >/dev/null || { vps_cmd_error '读取 systemd-networkd 配置需要 python3'; return 3; }
    fi
    inventory="$(LC_ALL=C networkctl --json=short status)" || {
        vps_cmd_error '无法读取 systemd-networkd 链路状态'
        return 20
    }
    etc="$(vps_dns_path /etc)" || return 20
    python3 -B "$VPS_DNS_PROJECT_ROOT/lib/dns_networkd.py" "${etc%etc}" "$@" <<<"$inventory"
}

vps_dns_networkd_discover() {
    local directory file target links rows name state ips index ip expected status
    local -a addresses=()
    local -A seen=()
    VPS_DNS_NETWORKD_TARGETS=()
    VPS_DNS_NETWORKD_LINKS=()
    if [[ "${1:-}" == managed ]]; then
        directory="$(vps_dns_path /etc/systemd/network)" || return 20
        for file in "$directory"/*.network.d/90-vpsctl-dns.conf; do
            [[ -f "$file" ]] || continue
            target="/etc/systemd/network/${file#"$directory"/}"
            vps_dns_networkd_valid_target "$target" || return 10
            VPS_DNS_NETWORKD_TARGETS+=("$target")
        done
        return 0
    fi
    links="$(vps_dns_networkd_resolved_links)" || return $?
    if vps_dns_networkd_active; then
        rows="$(vps_dns_networkd_inventory discover "${VPS_DNS_SERVERS[@]}" 3<<<"$links")" || return $?
    else
        status=$?
        [[ "$status" == 1 ]] || return "$status"
        while IFS=$'\t' read -r index name ips; do
            IFS=' ' read -r -a addresses <<<"$ips"
            for ip in "${addresses[@]}"; do
                for expected in "${VPS_DNS_SERVERS[@]}"; do [[ "$expected" != "$ip" ]] || continue 2; done
                vps_cmd_error "接口 $name 的额外 DNS $ip 不由 systemd-networkd 管理"
                return 3
            done
        done <<<"$links"
        return 0
    fi
    while IFS=$'\t' read -r name state target; do
        [[ -n "$name" ]] || continue
        vps_dns_networkd_valid_target "$target" || return 10
        VPS_DNS_NETWORKD_LINKS+=("$name")
        if [[ -z "${seen[$target]:-}" ]]; then
            seen[$target]=1
            VPS_DNS_NETWORKD_TARGETS+=("$target")
        fi
    done <<<"$rows"
}

vps_dns_networkd_refresh() {
    local rows name state target deadline waiting status version
    local -a reload_args=(reload)
    ((${#VPS_DNS_NETWORKD_TARGETS[@]})) || return 0
    if vps_dns_networkd_active; then :; else
        status=$?
        [[ "$status" == 1 ]] && return 0
        return "$status"
    fi
    rows="$(vps_dns_networkd_inventory matching "${VPS_DNS_NETWORKD_TARGETS[@]}")" || return $?
    VPS_DNS_NETWORKD_LINKS=()
    while IFS=$'\t' read -r name state target; do
        [[ -z "$name" ]] || VPS_DNS_NETWORKD_LINKS+=("$name")
    done <<<"$rows"
    version="$(vps_dns_networkd_version)" || return 20
    if ((version >= 262)); then reload_args+=(--no-reconfigure); fi
    vps_cmd_run networkctl "${reload_args[@]}" || return 20
    ((${#VPS_DNS_NETWORKD_LINKS[@]})) || return 0
    # Before v262 reload itself reapplies each changed file. Explicitly
    # reconfiguring it again would drop newly acquired leases a second time.
    if ((version >= 262)) || [[ "${1:-}" != changed ]]; then
        vps_cmd_run networkctl reconfigure "${VPS_DNS_NETWORKD_LINKS[@]}" || return 20
    elif [[ "${VPSCTL_DRY_RUN:-0}" == 1 ]]; then
        local IFS=' '
        vps_cmd_info "演练：networkctl reload 将重新配置接口 ${VPS_DNS_NETWORKD_LINKS[*]}"
    fi
    [[ "${VPSCTL_DRY_RUN:-0}" != 1 ]] || return 0
    deadline=$((SECONDS + 20))
    while :; do
        rows="$(vps_dns_networkd_inventory waiting "${VPS_DNS_NETWORKD_LINKS[@]}")" || return $?
        waiting=""
        while IFS=$'\t' read -r name state target; do
            [[ -n "$name" && "$state" != configured ]] || continue
            [[ "$state" != failed ]] || { vps_cmd_error "接口 $name 重新配置失败"; return 20; }
            waiting="$name"
        done <<<"$rows"
        [[ -n "$waiting" ]] || return 0
        ((SECONDS < deadline)) || { vps_cmd_error "等待接口 $waiting 完成重新配置超时"; return 20; }
        sleep 0.25
    done
}
