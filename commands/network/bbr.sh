#!/usr/bin/env bash
# Global CLI flags are consumed by the sourced command helper library.
# shellcheck disable=SC2034

set -Eeuo pipefail
IFS=$'\n\t'
umask 022

BBR_PROJECT_ROOT="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/../.." && pwd -P)"
readonly BBR_PROJECT_ROOT
readonly BBR_MANAGED_MARKER='# Managed by vpsctl network bbr.'

# shellcheck source=../../lib/command.sh
source "${BBR_PROJECT_ROOT}/lib/command.sh"

BBR_ACTION=""
BBR_ALGORITHM=""
BBR_QDISC=""
BBR_APPLY_LIVE_QDISC=0

BBR_SYSCTL_FILE=""
BBR_MODULES_FILE=""
BBR_ORIGINAL_FILE=""

BBR_TX_ACTIVE=0
BBR_TX_ROLLBACK_NEEDED=0
BBR_TX_ALGORITHM=""
BBR_TX_QDISC=""
BBR_TX_SYSCTL_PRESENT=0
BBR_TX_SYSCTL_B64=""
BBR_TX_MODULES_PRESENT=0
BBR_TX_MODULES_B64=""
BBR_TX_ORIGINAL_PRESENT=0
BBR_TX_ORIGINAL_B64=""
BBR_TX_LIVE_QDISC_CAPTURED=0
BBR_TX_LIVE_INTERFACE=""
BBR_TX_LIVE_QDISC=""
BBR_TX_LIVE_LEAF_QDISC=""
BBR_LIVE_INSPECTED_ROOT=""
BBR_LIVE_INSPECTED_LEAF=""
BBR_LIVE_INSPECTED_ERROR=""
BBR_ORIGINAL_LOADED=0
BBR_ORIGINAL_VERSION=""
BBR_ORIGINAL_LIVE_PRESENT=0
BBR_ORIGINAL_LIVE_INTERFACE=""
BBR_ORIGINAL_LIVE_QDISC=""

bbr_usage() {
    cat <<'EOF'
管理 TCP 拥塞控制算法与默认队列规则（qdisc）。

用法：
  bbr.sh [global-options] status
  bbr.sh [global-options] enable [--algorithm ALG] [--qdisc QDISC] [--apply-live-qdisc]
  bbr.sh [global-options] set --algorithm ALG --qdisc QDISC [--apply-live-qdisc]
  bbr.sh [global-options] restore

操作：
  status               显示当前内核状态和已保存的配置状态
  enable               启用配置，默认使用 bbr 与 fq
  set                  选择当前内核可用的 TCP 算法与默认 qdisc
  restore              恢复首次修改前保存的状态

选项：
  --algorithm ALG      指定当前内核列出的 TCP 算法
  --qdisc QDISC        指定默认 qdisc（例如 fq 或 fq_codel）
  --apply-live-qdisc   立即替换默认路由网卡的 root qdisc
  --install-deps       明确允许安装缺失的系统工具
  --dry-run            仅显示计划，不修改系统
  --yes                 自动同意普通确认提示
  --non-interactive    禁止从终端读取输入
  --quiet              隐藏非必要信息
  --verbose            显示更多诊断信息
  --no-color           禁用彩色输出
  --                    停止解析选项
  -h, --help           显示此帮助

本命令不会安装或切换内核，仅配置当前运行内核。持久化设置写入
/etc/sysctl.d/90-vpsctl-bbr.conf 和
/etc/modules-load.d/90-vpsctl-bbr.conf。立即替换 root qdisc 可能造成短暂网络波动。
EOF
}

bbr_die_usage() {
    vps_cmd_error "$1"
    return 2
}

bbr_require_linux() {
    [[ "${VPSCTL_TESTING:-0}" == "1" || "$(uname -s 2>/dev/null || true)" == "Linux" ]] && return 0
    vps_cmd_error "network bbr 仅支持 Linux"
    return 3
}

bbr_parse_args() {
    local positional=()

    : "${VPSCTL_DRY_RUN:=0}"
    : "${VPSCTL_ASSUME_YES:=0}"
    : "${VPSCTL_NON_INTERACTIVE:=0}"
    : "${VPSCTL_INSTALL_DEPS:=0}"

    while (($# > 0)); do
        case "$1" in
            --dry-run)
                VPSCTL_DRY_RUN=1
                ;;
            --yes)
                VPSCTL_ASSUME_YES=1
                ;;
            --non-interactive)
                VPSCTL_NON_INTERACTIVE=1
                ;;
            --quiet)
                VPSCTL_QUIET=1
                ;;
            --verbose)
                VPSCTL_VERBOSE=1
                ;;
            --no-color)
                VPSCTL_NO_COLOR=1
                ;;
            -h | --help)
                BBR_ACTION="help"
                shift
                (($# == 0)) || bbr_die_usage "--help 不接受其他参数"
                return $?
                ;;
            --algorithm)
                (($# >= 2)) || {
                    bbr_die_usage "--algorithm 缺少参数值"
                    return $?
                }
                BBR_ALGORITHM="$2"
                shift
                ;;
            --qdisc)
                (($# >= 2)) || {
                    bbr_die_usage "--qdisc 缺少参数值"
                    return $?
                }
                BBR_QDISC="$2"
                shift
                ;;
            --apply-live-qdisc)
                BBR_APPLY_LIVE_QDISC=1
                ;;
            --install-deps)
                VPSCTL_INSTALL_DEPS=1
                ;;
            --)
                shift
                positional+=("$@")
                break
                ;;
            -*)
                bbr_die_usage "未知选项：$1"
                return $?
                ;;
            *)
                positional+=("$1")
                ;;
        esac
        shift
    done

    ((${#positional[@]} <= 1)) || {
        bbr_die_usage "多余参数：${positional[1]}"
        return $?
    }
    if ((${#positional[@]} == 1)); then
        BBR_ACTION="${positional[0]}"
    fi
}

bbr_validate_name() {
    [[ "$1" =~ ^[a-zA-Z0-9][a-zA-Z0-9_-]*$ ]]
}

bbr_proc_path() {
    local key="$1"
    printf '%s\n' "$(vps_cmd_system_path "/proc/sys/${key//./\/}")"
}

bbr_sysctl_read() {
    local key="$1"
    local path value

    path="$(bbr_proc_path "$key")"
    if [[ -r "$path" ]]; then
        value="$(<"$path")"
        vps_cmd_trim "$value"
        return 0
    fi
    if [[ "${VPSCTL_TESTING:-0}" == "1" ]]; then
        return 1
    fi
    command -v sysctl >/dev/null 2>&1 || return 1
    value="$(sysctl -n "$key" 2>/dev/null)" || return 1
    vps_cmd_trim "$value"
}

bbr_current_algorithm() {
    bbr_sysctl_read net.ipv4.tcp_congestion_control
}

bbr_current_qdisc() {
    bbr_sysctl_read net.core.default_qdisc
}

bbr_available_algorithms() {
    bbr_sysctl_read net.ipv4.tcp_available_congestion_control
}

bbr_algorithm_available() {
    local requested="$1"
    local available item
    local -a items=()

    available="$(bbr_available_algorithms)" || return 1
    IFS=' ' read -r -a items <<<"$available"
    for item in "${items[@]}"; do
        [[ "$item" == "$requested" ]] && return 0
    done
    return 1
}

bbr_ensure_dependencies() {
    local action="$1"
    local algorithm="${2:-}"
    local -a tools=()

    case "$action" in
        status)
            [[ "${VPSCTL_INSTALL_DEPS:-0}" == "1" ]] || return 0
            tools=(sysctl ip tc)
            ;;
        enable | set)
            tools=(sysctl base64)
            [[ "${VPSCTL_DRY_RUN:-0}" == "1" ]] || tools+=(flock)
            if [[ "$BBR_APPLY_LIVE_QDISC" == "1" ]]; then
                tools+=(ip tc python3)
            fi
            ;;
        restore)
            tools=(sysctl base64 ip tc)
            [[ "${VPSCTL_DRY_RUN:-0}" == "1" ]] || tools+=(flock)
            ;;
        *)
            return 0
            ;;
    esac

    vps_cmd_ensure_tools network-bbr "${tools[@]}" || return $?
    [[ "${VPS_CMD_DEPENDENCIES_PLANNED:-0}" != "1" ]] || return 0
    if [[ "$algorithm" == "bbr" ]] && ! bbr_algorithm_available bbr; then
        vps_cmd_ensure_tools network-bbr modprobe
    fi
}

bbr_stop_after_dependency_plan() {
    [[ "${VPS_CMD_DEPENDENCIES_PLANNED:-0}" == "1" ]] || return 1
    vps_cmd_info "依赖仅完成安装计划；请安装依赖后重新运行以查看完整计划"
}

bbr_module_loadable() {
    local release modules_dep

    if [[ "${VPSCTL_TESTING:-0}" == "1" ]]; then
        modules_dep="$(vps_cmd_system_path /lib/modules/modules.dep 2>/dev/null || true)"
        [[ -r "$modules_dep" ]] || return 1
        grep -Eq '(^|/)tcp_bbr\.ko(\.[^[:space:]:]+)?:' "$modules_dep"
        return $?
    fi
    if command -v modinfo >/dev/null 2>&1; then
        modinfo tcp_bbr >/dev/null 2>&1
        return $?
    fi
    release="$(uname -r 2>/dev/null || true)"
    [[ -n "$release" ]] || return 1
    modules_dep="/lib/modules/${release}/modules.dep"
    [[ -r "$modules_dep" ]] || return 1
    grep -Eq '(^|/)tcp_bbr\.ko(\.[^[:space:]:]+)?:' "$modules_dep"
}

bbr_module_state_label() {
    local mapped

    mapped="$(vps_cmd_system_path /sys/module/tcp_bbr 2>/dev/null || true)"
    if [[ -n "$mapped" && -d "$mapped" ]]; then
        printf '已加载\n'
    elif bbr_algorithm_available bbr 2>/dev/null; then
        printf '可用\n'
    elif bbr_module_loadable 2>/dev/null; then
        printf '未加载（可用）\n'
    else
        printf '不可用\n'
    fi
}

bbr_status() {
    local algorithm algorithm_style qdisc qdisc_style available available_style
    local module_state module_style interface interface_style root_qdisc root_style mq_leaf=""

    algorithm="$(bbr_current_algorithm 2>/dev/null || printf '未知')"
    qdisc="$(bbr_current_qdisc 2>/dev/null || printf '未知')"
    available="$(bbr_available_algorithms 2>/dev/null || printf '未知')"
    algorithm_style="emphasis"
    qdisc_style="emphasis"
    available_style="info"
    [[ "$algorithm" != "未知" ]] || algorithm_style="error"
    [[ "$qdisc" != "未知" ]] || qdisc_style="error"
    [[ "$available" != "未知" ]] || available_style="warning"

    module_state="$(bbr_module_state_label)"
    case "$module_state" in
        已加载) module_style="success" ;;
        可用 | 未加载（可用）) module_style="info" ;;
        *) module_style="warning" ;;
    esac
    interface="$(bbr_default_interface 2>/dev/null || printf '不可用')"
    interface_style="info"
    [[ "$interface" != "不可用" ]] || interface_style="warning"
    root_qdisc="不可用"
    root_style="warning"
    if [[ "$interface" != "不可用" ]] && command -v tc >/dev/null 2>&1; then
        root_qdisc="$(bbr_interface_root_qdisc "$interface" 2>/dev/null || printf '不可用')"
        if [[ "$root_qdisc" == "mq" ]]; then
            mq_leaf="$(bbr_interface_mq_leaf_qdisc "$interface" 2>/dev/null || true)"
            [[ -z "$mq_leaf" ]] || root_qdisc="mq (${mq_leaf})"
        fi
        [[ "$root_qdisc" == "不可用" ]] || root_style="emphasis"
    fi

    vps_cmd_status "当前拥塞控制算法" "$algorithm" "$algorithm_style"
    vps_cmd_status "默认 qdisc" "$qdisc" "$qdisc_style"
    vps_cmd_status "内核可用算法" "$available" "$available_style"
    vps_cmd_status "BBR 模块" "$module_state" "$module_style"
    vps_cmd_status "默认路由网卡" "$interface" "$interface_style"
    vps_cmd_status "网卡 root qdisc" "$root_qdisc" "$root_style"
    if [[ -f "$BBR_SYSCTL_FILE" ]]; then
        vps_cmd_status "sysctl 持久化配置" "已存在" success
    else
        vps_cmd_status "sysctl 持久化配置" "缺失" warning
    fi
    if [[ -f "$BBR_MODULES_FILE" ]]; then
        vps_cmd_status "modules-load 持久化配置" "已存在" success
    else
        vps_cmd_status "modules-load 持久化配置" "缺失" warning
    fi
    if [[ -f "$BBR_ORIGINAL_FILE" ]]; then
        vps_cmd_status "原始状态" "已保存" success
    else
        vps_cmd_status "原始状态" "未保存" warning
    fi
}

bbr_encode_file() {
    local path="$1" encoded
    command -v base64 >/dev/null 2>&1 || return 3
    encoded="$(base64 "$path")" || return $?
    printf '%s' "${encoded//$'\n'/}"
}

bbr_atomic_write_path() {
    local physical_path="$1"
    local mode="$2"
    local logical_path="$physical_path"

    if [[ "${VPSCTL_TESTING:-0}" == "1" ]]; then
        logical_path="${physical_path#"$VPSCTL_SYSTEM_ROOT"}"
    fi
    if [[ "${VPSCTL_DRY_RUN:-0}" == "1" ]]; then
        cat >/dev/null
        vps_cmd_info "演练：将以权限 ${mode} 原子写入 ${logical_path}"
        return 0
    fi
    vps_cmd_atomic_write "$logical_path" "$mode"
}

bbr_logical_path() {
    local physical_path="$1"

    if [[ "${VPSCTL_TESTING:-0}" == "1" ]]; then
        printf '%s\n' "${physical_path#"$VPSCTL_SYSTEM_ROOT"}"
    else
        printf '%s\n' "$physical_path"
    fi
}

bbr_file_has_managed_marker() {
    local path="$1"
    local line

    [[ -f "$path" ]] || return 1
    while IFS= read -r line || [[ -n "$line" ]]; do
        [[ "$line" == "$BBR_MANAGED_MARKER" ]] && return 0
    done <"$path"
    return 1
}

bbr_file_matches_snapshot() {
    local path="$1"
    local expected_present="$2"
    local expected_b64="$3"
    local actual_b64

    if [[ "$expected_present" == "0" ]]; then
        [[ ! -e "$path" && ! -L "$path" ]]
        return $?
    fi
    [[ "$expected_present" == "1" && -f "$path" && ! -L "$path" ]] || return 1
    actual_b64="$(bbr_encode_file "$path")" || return $?
    [[ "$actual_b64" == "$expected_b64" ]]
}

bbr_file_matches_saved_original() {
    local path="$1"

    [[ "$BBR_ORIGINAL_LOADED" == "1" ]] || return 1
    case "$path" in
        "$BBR_SYSCTL_FILE")
            bbr_file_matches_snapshot "$path" "$BBR_ORIGINAL_SYSCTL_PRESENT" "$BBR_ORIGINAL_SYSCTL_B64"
            ;;
        "$BBR_MODULES_FILE")
            bbr_file_matches_snapshot "$path" "$BBR_ORIGINAL_MODULES_PRESENT" "$BBR_ORIGINAL_MODULES_B64"
            ;;
        *)
            return 1
            ;;
    esac
}

bbr_file_is_unmanaged() {
    local path="$1"

    [[ -e "$path" || -L "$path" ]] || return 1
    bbr_file_has_managed_marker "$path" && return 1
    bbr_file_matches_saved_original "$path" && return 1
    return 0
}

bbr_backup_unmanaged_persistence() {
    local path logical_path

    for path in "$BBR_SYSCTL_FILE" "$BBR_MODULES_FILE"; do
        if bbr_file_is_unmanaged "$path" && [[ -f "$path" && ! -L "$path" ]]; then
            logical_path="$(bbr_logical_path "$path")"
            if [[ "$VPSCTL_DRY_RUN" == "1" ]]; then
                vps_cmd_info "演练：覆盖前将备份未受管文件 ${logical_path}"
            else
                vps_cmd_backup_file bbr "$logical_path" >/dev/null || return $?
            fi
        fi
    done
}

bbr_validate_restore_ownership() {
    local path logical_path

    for path in "$BBR_SYSCTL_FILE" "$BBR_MODULES_FILE"; do
        if bbr_file_is_unmanaged "$path"; then
            logical_path="$(bbr_logical_path "$path")"
            vps_cmd_error "文件已不再由 vpsctl 管理，拒绝覆盖恢复：${logical_path}"
            return 3
        fi
    done
}

bbr_snapshot_file() {
    local path="$1"
    local present_name="$2"
    local content_name="$3"
    local encoded=""

    if [[ -f "$path" ]]; then
        encoded="$(bbr_encode_file "$path")" || return $?
        printf -v "$present_name" '%s' 1
        printf -v "$content_name" '%s' "$encoded"
    else
        printf -v "$present_name" '%s' 0
        printf -v "$content_name" '%s' ""
    fi
}

bbr_restore_file_snapshot() {
    local path="$1"
    local mode="$2"
    local present="$3"
    local encoded="$4"

    if [[ "$present" == "1" ]]; then
        printf '%s' "$encoded" | base64 -d | bbr_atomic_write_path "$path" "$mode"
    else
        vps_cmd_run rm -f -- "$path"
    fi
}

bbr_begin_transaction() {
    BBR_TX_ROLLBACK_NEEDED=0
    BBR_TX_LIVE_QDISC_CAPTURED=0
    BBR_TX_LIVE_INTERFACE=""
    BBR_TX_LIVE_QDISC=""
    BBR_TX_LIVE_LEAF_QDISC=""
    BBR_TX_ALGORITHM="$(bbr_current_algorithm)" || {
        vps_cmd_error "无法读取当前 TCP 拥塞控制算法"
        return 3
    }
    BBR_TX_QDISC="$(bbr_current_qdisc)" || {
        vps_cmd_error "无法读取当前默认 qdisc"
        return 3
    }
    bbr_snapshot_file "$BBR_SYSCTL_FILE" BBR_TX_SYSCTL_PRESENT BBR_TX_SYSCTL_B64 || return $?
    bbr_snapshot_file "$BBR_MODULES_FILE" BBR_TX_MODULES_PRESENT BBR_TX_MODULES_B64 || return $?
    bbr_snapshot_file "$BBR_ORIGINAL_FILE" BBR_TX_ORIGINAL_PRESENT BBR_TX_ORIGINAL_B64 || return $?
    BBR_TX_ACTIVE=1
}

bbr_mark_transaction_dirty() {
    [[ "$BBR_TX_ACTIVE" == "1" ]] || return 70
    # Loaded kernel modules can be shared by other users and are intentionally
    # not unloaded on rollback. Mark only before changing vpsctl-managed files
    # or sysctl/qdisc state; dry-run never creates state that needs restoring.
    [[ "$VPSCTL_DRY_RUN" == "1" ]] || BBR_TX_ROLLBACK_NEEDED=1
}

bbr_rollback() {
    local failed=0

    [[ "$BBR_TX_ACTIVE" == "1" && "$BBR_TX_ROLLBACK_NEEDED" == "1" ]] || return 0
    vps_cmd_warning "变更失败，正在恢复此前的运行状态和文件"
    bbr_restore_file_snapshot "$BBR_SYSCTL_FILE" 0644 "$BBR_TX_SYSCTL_PRESENT" "$BBR_TX_SYSCTL_B64" || failed=1
    bbr_restore_file_snapshot "$BBR_MODULES_FILE" 0644 "$BBR_TX_MODULES_PRESENT" "$BBR_TX_MODULES_B64" || failed=1
    bbr_restore_file_snapshot "$BBR_ORIGINAL_FILE" 0600 "$BBR_TX_ORIGINAL_PRESENT" "$BBR_TX_ORIGINAL_B64" || failed=1
    vps_cmd_run sysctl -w "net.ipv4.tcp_congestion_control=${BBR_TX_ALGORITHM}" >/dev/null || failed=1
    vps_cmd_run sysctl -w "net.core.default_qdisc=${BBR_TX_QDISC}" >/dev/null || failed=1
    if [[ "$BBR_TX_LIVE_QDISC_CAPTURED" == "1" ]]; then
        if [[ "$BBR_TX_LIVE_QDISC" == "mq" && -n "$BBR_TX_LIVE_LEAF_QDISC" && "$BBR_TX_LIVE_LEAF_QDISC" != "$BBR_TX_QDISC" ]]; then
            vps_cmd_run sysctl -w "net.core.default_qdisc=${BBR_TX_LIVE_LEAF_QDISC}" >/dev/null || failed=1
            vps_cmd_run tc qdisc replace dev "$BBR_TX_LIVE_INTERFACE" root mq || failed=1
            vps_cmd_run sysctl -w "net.core.default_qdisc=${BBR_TX_QDISC}" >/dev/null || failed=1
        else
            vps_cmd_run tc qdisc replace dev "$BBR_TX_LIVE_INTERFACE" root "$BBR_TX_LIVE_QDISC" || failed=1
        fi
    fi
    BBR_TX_ACTIVE=0
    BBR_TX_ROLLBACK_NEEDED=0
    BBR_TX_LIVE_LEAF_QDISC=""
    ((failed == 0))
}

bbr_write_original_record() {
    local algorithm="$1"
    local qdisc="$2"
    local sysctl_present="$3"
    local sysctl_b64="$4"
    local modules_present="$5"
    local modules_b64="$6"
    local live_present="$7"
    local live_interface="$8"
    local live_qdisc="$9"

    {
        printf 'version=2\n'
        printf 'algorithm=%s\n' "$algorithm"
        printf 'qdisc=%s\n' "$qdisc"
        printf 'sysctl_present=%s\n' "$sysctl_present"
        printf 'sysctl_b64=%s\n' "$sysctl_b64"
        printf 'modules_present=%s\n' "$modules_present"
        printf 'modules_b64=%s\n' "$modules_b64"
        printf 'live_present=%s\n' "$live_present"
        printf 'live_interface=%s\n' "$live_interface"
        printf 'live_qdisc=%s\n' "$live_qdisc"
    } | bbr_atomic_write_path "$BBR_ORIGINAL_FILE" 0600
}

bbr_save_original() {
    local sysctl_present modules_present sysctl_b64 modules_b64

    [[ ! -e "$BBR_ORIGINAL_FILE" ]] || return 0
    bbr_snapshot_file "$BBR_SYSCTL_FILE" sysctl_present sysctl_b64 || return $?
    bbr_snapshot_file "$BBR_MODULES_FILE" modules_present modules_b64 || return $?
    bbr_write_original_record \
        "$BBR_TX_ALGORITHM" "$BBR_TX_QDISC" \
        "$sysctl_present" "$sysctl_b64" \
        "$modules_present" "$modules_b64" \
        "$BBR_TX_LIVE_QDISC_CAPTURED" "$BBR_TX_LIVE_INTERFACE" "$BBR_TX_LIVE_QDISC"
}

bbr_extend_original_live_snapshot() {
    [[ "$BBR_ORIGINAL_LOADED" == "1" ]] || return 70
    [[ "$BBR_ORIGINAL_LIVE_PRESENT" == "0" ]] || return 0
    [[ "$BBR_TX_LIVE_QDISC_CAPTURED" == "1" ]] || return 0

    bbr_write_original_record \
        "$BBR_ORIGINAL_ALGORITHM" "$BBR_ORIGINAL_QDISC" \
        "$BBR_ORIGINAL_SYSCTL_PRESENT" "$BBR_ORIGINAL_SYSCTL_B64" \
        "$BBR_ORIGINAL_MODULES_PRESENT" "$BBR_ORIGINAL_MODULES_B64" \
        1 "$BBR_TX_LIVE_INTERFACE" "$BBR_TX_LIVE_QDISC" || return $?
    BBR_ORIGINAL_VERSION=2
    BBR_ORIGINAL_LIVE_PRESENT=1
    BBR_ORIGINAL_LIVE_INTERFACE="$BBR_TX_LIVE_INTERFACE"
    BBR_ORIGINAL_LIVE_QDISC="$BBR_TX_LIVE_QDISC"
}

bbr_validate_base64() {
    local value="$1"

    command -v base64 >/dev/null 2>&1 || return 3
    printf '%s' "$value" | base64 -d >/dev/null 2>&1
}

bbr_validate_interface_name() {
    [[ "$1" =~ ^[a-zA-Z0-9][a-zA-Z0-9_.:@-]{0,14}$ ]]
}

bbr_load_original() {
    local line key value required
    local -A seen=()

    BBR_ORIGINAL_LOADED=0
    BBR_ORIGINAL_VERSION=""
    BBR_ORIGINAL_ALGORITHM=""
    BBR_ORIGINAL_QDISC=""
    BBR_ORIGINAL_SYSCTL_PRESENT=""
    BBR_ORIGINAL_SYSCTL_B64=""
    BBR_ORIGINAL_MODULES_PRESENT=""
    BBR_ORIGINAL_MODULES_B64=""
    BBR_ORIGINAL_LIVE_PRESENT=0
    BBR_ORIGINAL_LIVE_INTERFACE=""
    BBR_ORIGINAL_LIVE_QDISC=""

    [[ -r "$BBR_ORIGINAL_FILE" ]] || {
        vps_cmd_error "尚未保存原始状态"
        return 3
    }
    while IFS= read -r line; do
        [[ "$line" == *=* ]] || {
            vps_cmd_error "已保存的原始状态含有格式错误的行"
            return 10
        }
        key="${line%%=*}"
        value="${line#*=}"
        case "$key" in
            version | algorithm | qdisc | sysctl_present | sysctl_b64 | modules_present | modules_b64 | live_present | live_interface | live_qdisc) ;;
            *)
                vps_cmd_error "已保存的原始状态含有未知键：${key}"
                return 10
                ;;
        esac
        [[ -z "${seen[$key]+x}" ]] || {
            vps_cmd_error "已保存的原始状态含有重复键：${key}"
            return 10
        }
        seen["$key"]=1
        case "$key" in
            version) BBR_ORIGINAL_VERSION="$value" ;;
            algorithm) BBR_ORIGINAL_ALGORITHM="$value" ;;
            qdisc) BBR_ORIGINAL_QDISC="$value" ;;
            sysctl_present) BBR_ORIGINAL_SYSCTL_PRESENT="$value" ;;
            sysctl_b64) BBR_ORIGINAL_SYSCTL_B64="$value" ;;
            modules_present) BBR_ORIGINAL_MODULES_PRESENT="$value" ;;
            modules_b64) BBR_ORIGINAL_MODULES_B64="$value" ;;
            live_present) BBR_ORIGINAL_LIVE_PRESENT="$value" ;;
            live_interface) BBR_ORIGINAL_LIVE_INTERFACE="$value" ;;
            live_qdisc) BBR_ORIGINAL_LIVE_QDISC="$value" ;;
        esac
    done <"$BBR_ORIGINAL_FILE"

    for required in version algorithm qdisc sysctl_present sysctl_b64 modules_present modules_b64; do
        [[ -n "${seen[$required]+x}" ]] || {
            vps_cmd_error "已保存的原始状态缺少键：${required}"
            return 10
        }
    done
    [[ "$BBR_ORIGINAL_VERSION" == "1" || "$BBR_ORIGINAL_VERSION" == "2" ]] || {
        vps_cmd_error "已保存的原始状态格式版本不受支持"
        return 10
    }
    if [[ "$BBR_ORIGINAL_VERSION" == "1" ]]; then
        for required in live_present live_interface live_qdisc; do
            [[ -z "${seen[$required]+x}" ]] || {
                vps_cmd_error "version=1 的原始状态不能包含 live qdisc 键"
                return 10
            }
        done
        BBR_ORIGINAL_LIVE_PRESENT=0
        BBR_ORIGINAL_LIVE_INTERFACE=""
        BBR_ORIGINAL_LIVE_QDISC=""
    else
        for required in live_present live_interface live_qdisc; do
            [[ -n "${seen[$required]+x}" ]] || {
                vps_cmd_error "已保存的原始状态缺少键：${required}"
                return 10
            }
        done
    fi
    bbr_validate_name "$BBR_ORIGINAL_ALGORITHM" && bbr_validate_name "$BBR_ORIGINAL_QDISC" || {
        vps_cmd_error "已保存的原始状态含有无效内核设置"
        return 10
    }
    [[ "$BBR_ORIGINAL_SYSCTL_PRESENT" =~ ^[01]$ && "$BBR_ORIGINAL_MODULES_PRESENT" =~ ^[01]$ ]] || {
        vps_cmd_error "已保存的原始状态含有无效文件元数据"
        return 10
    }
    bbr_validate_base64 "$BBR_ORIGINAL_SYSCTL_B64" && bbr_validate_base64 "$BBR_ORIGINAL_MODULES_B64" || {
        vps_cmd_error "已保存的原始状态含有无效 base64 数据"
        return 10
    }
    if [[ "$BBR_ORIGINAL_SYSCTL_PRESENT" == "0" && -n "$BBR_ORIGINAL_SYSCTL_B64" ]] ||
        [[ "$BBR_ORIGINAL_MODULES_PRESENT" == "0" && -n "$BBR_ORIGINAL_MODULES_B64" ]]; then
        vps_cmd_error "已保存的原始状态为缺失文件记录了内容"
        return 10
    fi
    [[ "$BBR_ORIGINAL_LIVE_PRESENT" =~ ^[01]$ ]] || {
        vps_cmd_error "已保存的原始状态含有无效 live qdisc 元数据"
        return 10
    }
    if [[ "$BBR_ORIGINAL_LIVE_PRESENT" == "1" ]]; then
        bbr_validate_interface_name "$BBR_ORIGINAL_LIVE_INTERFACE" && bbr_validate_name "$BBR_ORIGINAL_LIVE_QDISC" || {
            vps_cmd_error "已保存的原始状态含有无效 live qdisc 值"
            return 10
        }
    elif [[ -n "$BBR_ORIGINAL_LIVE_INTERFACE" || -n "$BBR_ORIGINAL_LIVE_QDISC" ]]; then
        vps_cmd_error "已保存的原始状态为缺失的 live qdisc 快照记录了值"
        return 10
    fi
    BBR_ORIGINAL_LOADED=1
}

bbr_persistence_matches_saved_original() {
    [[ "$BBR_ORIGINAL_LOADED" == "1" ]] || return 1
    bbr_file_matches_saved_original "$BBR_SYSCTL_FILE" || return 1
    bbr_file_matches_saved_original "$BBR_MODULES_FILE"
}

bbr_runtime_matches_saved_original() {
    local algorithm qdisc

    algorithm="$(bbr_current_algorithm)" || return 1
    qdisc="$(bbr_current_qdisc)" || return 1
    [[ "$algorithm" == "$BBR_ORIGINAL_ALGORITHM" && "$qdisc" == "$BBR_ORIGINAL_QDISC" ]]
}

bbr_live_matches_saved_original() {
    local current_qdisc

    [[ "$BBR_ORIGINAL_LIVE_PRESENT" == "1" ]] || return 0
    command -v ip >/dev/null 2>&1 && command -v tc >/dev/null 2>&1 || return 1
    ip link show dev "$BBR_ORIGINAL_LIVE_INTERFACE" >/dev/null 2>&1 || return 1
    current_qdisc="$(bbr_interface_root_qdisc "$BBR_ORIGINAL_LIVE_INTERFACE")" || return 1
    [[ "$current_qdisc" == "$BBR_ORIGINAL_LIVE_QDISC" ]] || return 1
    bbr_inspect_live_qdisc "$BBR_ORIGINAL_LIVE_INTERFACE" || return 1
    [[ "$BBR_LIVE_INSPECTED_ROOT" == "$BBR_ORIGINAL_LIVE_QDISC" ]] || return 1
    if [[ "$BBR_ORIGINAL_LIVE_QDISC" == "mq" ]]; then
        [[ "$BBR_LIVE_INSPECTED_LEAF" == "$BBR_ORIGINAL_QDISC" ]] || return 1
    fi
    return 0
}

bbr_load_algorithm_module() {
    local algorithm="$1"

    bbr_algorithm_available "$algorithm" && return 0
    if [[ "$algorithm" != "bbr" ]]; then
        vps_cmd_error "当前运行内核不可用 TCP 算法：${algorithm}"
        return 3
    fi
    command -v modprobe >/dev/null 2>&1 || {
        vps_cmd_error "bbr 不可用，且系统未安装 modprobe"
        return 3
    }
    vps_cmd_run modprobe tcp_bbr || {
        vps_cmd_error "加载 tcp_bbr 失败"
        return 20
    }
    if [[ "$VPSCTL_DRY_RUN" == "1" ]]; then
        vps_cmd_info "演练模式无法在加载 tcp_bbr 后重新检查算法"
        return 0
    fi
    bbr_algorithm_available "$algorithm" || {
        vps_cmd_error "加载 tcp_bbr 后 TCP 算法仍不可用：${algorithm}"
        return 3
    }
}

bbr_prepare_qdisc() {
    local qdisc="$1"

    command -v modprobe >/dev/null 2>&1 || return 0
    if ! vps_cmd_run modprobe "sch_${qdisc}"; then
        vps_cmd_verbose "sch_${qdisc} 可能已内置或不可用，将以 sysctl 校验结果为准"
    fi
}

bbr_sysctl_content() {
    local algorithm="$1"
    local qdisc="$2"

    printf '%s\n' "$BBR_MANAGED_MARKER" || return $?
    printf 'net.ipv4.tcp_congestion_control = %s\n' "$algorithm" || return $?
    printf 'net.core.default_qdisc = %s\n' "$qdisc"
}

bbr_modules_content() {
    local algorithm="$1"
    local qdisc="$2"

    printf '%s\n' "$BBR_MANAGED_MARKER" || return $?
    if [[ "$algorithm" == "bbr" ]]; then
        printf 'tcp_bbr\n' || return $?
    fi
    printf 'sch_%s\n' "$qdisc"
}

bbr_write_managed_files() {
    local algorithm="$1"
    local qdisc="$2"

    bbr_sysctl_content "$algorithm" "$qdisc" | bbr_atomic_write_path "$BBR_SYSCTL_FILE" 0644 || return $?
    bbr_modules_content "$algorithm" "$qdisc" | bbr_atomic_write_path "$BBR_MODULES_FILE" 0644
}

bbr_requested_state_matches() {
    local algorithm="$1"
    local qdisc="$2"
    local path expected actual current_algorithm current_qdisc interface live_qdisc

    [[ "$BBR_ORIGINAL_LOADED" == "1" ]] || return 1
    for path in "$BBR_SYSCTL_FILE" "$BBR_MODULES_FILE"; do
        [[ -f "$path" && ! -L "$path" ]] || return 1
        if [[ "$path" == "$BBR_SYSCTL_FILE" ]]; then
            expected="$(bbr_sysctl_content "$algorithm" "$qdisc" | base64)" || return 1
        else
            expected="$(bbr_modules_content "$algorithm" "$qdisc" | base64)" || return 1
        fi
        actual="$(bbr_encode_file "$path")" || return 1
        [[ "$actual" == "${expected//$'\n'/}" ]] || return 1
    done
    current_algorithm="$(bbr_current_algorithm)" || return 1
    current_qdisc="$(bbr_current_qdisc)" || return 1
    [[ "$current_algorithm" == "$algorithm" && "$current_qdisc" == "$qdisc" ]] || return 1
    if [[ "$BBR_APPLY_LIVE_QDISC" == "1" ]]; then
        [[ "$BBR_ORIGINAL_LIVE_PRESENT" == "1" ]] || return 1
        interface="$(bbr_default_interface)" || return 1
        live_qdisc="$(bbr_interface_root_qdisc "$interface")" || return 1
        bbr_inspect_live_qdisc "$interface" || return 1
        if [[ "$BBR_LIVE_INSPECTED_ROOT" == "mq" ]]; then
            [[ "$live_qdisc" == "mq" && "$BBR_LIVE_INSPECTED_LEAF" == "$qdisc" ]] || return 1
        else
            [[ "$live_qdisc" == "$qdisc" && "$BBR_LIVE_INSPECTED_ROOT" == "$qdisc" ]] || return 1
        fi
    fi
    return 0
}

bbr_prepare_directories() {
    local directory

    for directory in "${BBR_SYSCTL_FILE%/*}" "${BBR_MODULES_FILE%/*}" "${BBR_ORIGINAL_FILE%/*}"; do
        bbr_require_safe_system_path "$directory" || return $?
        vps_cmd_run mkdir -p -- "$directory" || return 20
    done
    vps_cmd_run chmod 0700 -- "${BBR_ORIGINAL_FILE%/*}" || return 20
}

bbr_validate_managed_paths() {
    local path

    for path in "$BBR_SYSCTL_FILE" "$BBR_MODULES_FILE" "$BBR_ORIGINAL_FILE"; do
        bbr_require_safe_system_path "$path" || return $?
    done
}

bbr_require_safe_system_path() {
    local path="$1"
    local status

    if vps_cmd_require_no_symlink_components "$path" 2>/dev/null; then
        return 0
    else
        status=$?
    fi
    vps_cmd_error "系统路径包含符号链接，拒绝继续：$(bbr_logical_path "$path")"
    return "$status"
}

bbr_apply_runtime() {
    local algorithm="$1"
    local qdisc="$2"
    local actual

    vps_cmd_run sysctl -w "net.ipv4.tcp_congestion_control=${algorithm}" >/dev/null || return 20
    vps_cmd_run sysctl -w "net.core.default_qdisc=${qdisc}" >/dev/null || return 20
    [[ "$VPSCTL_DRY_RUN" == "1" ]] && return 0

    actual="$(bbr_current_algorithm)" || return 20
    [[ "$actual" == "$algorithm" ]] || return 20
    actual="$(bbr_current_qdisc)" || return 20
    [[ "$actual" == "$qdisc" ]] || return 20
}

bbr_default_interface() {
    local output token expect_device=0
    local -a tokens=()

    command -v ip >/dev/null 2>&1 || return 3
    output="$(ip route show default 2>/dev/null)" || return 3
    output="${output%%$'\n'*}"
    IFS=' ' read -r -a tokens <<<"$output"
    for token in "${tokens[@]}"; do
        if ((expect_device)); then
            printf '%s\n' "$token"
            return 0
        fi
        [[ "$token" == "dev" ]] && expect_device=1
    done
    return 3
}

bbr_interface_root_qdisc() {
    local interface="$1"
    local output line token previous qdisc_name is_root
    local -a tokens=()

    output="$(tc qdisc show dev "$interface" 2>/dev/null)" || return 1
    while IFS= read -r line; do
        previous=""
        qdisc_name=""
        is_root=0
        IFS=' ' read -r -a tokens <<<"$line"
        for token in "${tokens[@]}"; do
            [[ "$previous" == "qdisc" ]] && qdisc_name="$token"
            [[ "$token" == "root" ]] && is_root=1
            previous="$token"
        done
        if ((is_root)) && [[ -n "$qdisc_name" ]]; then
            printf '%s\n' "$qdisc_name"
            return 0
        fi
    done <<<"$output"
    return 1
}

bbr_interface_mq_leaf_qdisc() {
    local interface="$1"
    local output line token previous qdisc_name handle parent_value is_root
    local root_qdisc="" root_handle="" parent_prefix="" leaf_qdisc=""
    local -a tokens=()

    output="$(tc qdisc show dev "$interface" 2>/dev/null)" || return 1
    while IFS= read -r line; do
        previous=""
        qdisc_name=""
        handle=""
        is_root=0
        IFS=' ' read -r -a tokens <<<"$line"
        for token in "${tokens[@]}"; do
            if [[ "$previous" == "qdisc" ]]; then
                qdisc_name="$token"
            elif [[ -n "$qdisc_name" && -z "$handle" ]]; then
                handle="$token"
            fi
            [[ "$token" == "root" ]] && is_root=1
            previous="$token"
        done
        if ((is_root)) && [[ -n "$qdisc_name" ]]; then
            root_qdisc="$qdisc_name"
            root_handle="$handle"
            break
        fi
    done <<<"$output"

    [[ "$root_qdisc" == "mq" && "$root_handle" =~ ^[0-9a-fA-F]{1,4}:$ ]] || return 1
    if [[ "$root_handle" == "0:" ]]; then
        parent_prefix=":"
    else
        parent_prefix="$root_handle"
    fi

    while IFS= read -r line; do
        previous=""
        qdisc_name=""
        parent_value=""
        is_root=0
        IFS=' ' read -r -a tokens <<<"$line"
        for token in "${tokens[@]}"; do
            [[ "$previous" == "qdisc" ]] && qdisc_name="$token"
            [[ "$previous" == "parent" ]] && parent_value="$token"
            [[ "$token" == "root" ]] && is_root=1
            previous="$token"
        done
        ((is_root)) && continue
        [[ -n "$qdisc_name" && "$qdisc_name" != "ingress" && "$qdisc_name" != "clsact" ]] || continue
        [[ "$parent_value" == ffff:* ]] && continue
        if [[ "$parent_value" == "${parent_prefix}"* ]] && [[ "${parent_value#"$parent_prefix"}" =~ ^[0-9a-fA-F]+$ ]]; then
            if [[ -z "$leaf_qdisc" ]]; then
                leaf_qdisc="$qdisc_name"
            elif [[ "$leaf_qdisc" != "$qdisc_name" ]]; then
                return 1
            fi
        else
            return 1
        fi
    done <<<"$output"

    [[ -n "$leaf_qdisc" ]] || return 1
    printf '%s\n' "$leaf_qdisc"
}

bbr_capture_live_qdisc() {
    command -v tc >/dev/null 2>&1 || {
        vps_cmd_error "--apply-live-qdisc 需要 tc"
        return 3
    }
    BBR_TX_LIVE_INTERFACE="$(bbr_default_interface)" || {
        vps_cmd_error "无法确定默认路由网卡"
        return 3
    }
    BBR_TX_LIVE_QDISC="$(bbr_interface_root_qdisc "$BBR_TX_LIVE_INTERFACE")" || {
        vps_cmd_error "无法读取 ${BBR_TX_LIVE_INTERFACE} 当前的 root qdisc"
        return 3
    }
    bbr_validate_name "$BBR_TX_LIVE_QDISC" || {
        vps_cmd_error "当前 root qdisc 类型不安全：${BBR_TX_LIVE_QDISC}"
        return 3
    }
    bbr_guard_live_qdisc "$BBR_TX_LIVE_INTERFACE" || return $?
    BBR_TX_LIVE_LEAF_QDISC="$BBR_LIVE_INSPECTED_LEAF"
    BBR_TX_LIVE_QDISC_CAPTURED=1
}

# The historical BBR snapshot stores only a qdisc type. It cannot recover
# custom options, non-default children, or root classifiers, so those belong to
# tune. Kernel-default mq with uniform intrinsic default leaves is allowed and
# refreshed in place via root mq after updating default_qdisc.
bbr_inspect_live_qdisc() {
    local interface="$1" state_path tree filters parent_filters='[]' handle
    local inspect_output="" inspect_tag="" inspect_val1="" inspect_val2="" status=0

    BBR_LIVE_INSPECTED_ROOT=""
    BBR_LIVE_INSPECTED_LEAF=""
    BBR_LIVE_INSPECTED_ERROR=""

    command -v python3 >/dev/null 2>&1 || {
        BBR_LIVE_INSPECTED_ERROR="missing python3"
        return 3
    }
    state_path="$(vps_cmd_system_path /var/lib/vpsctl/network/tune/egress.json)" || return $?
    if ! vps_cmd_require_no_symlink_components "$state_path" 2>/dev/null; then
        status=$?
        BBR_LIVE_INSPECTED_ERROR="symlink:${state_path}"
        return "$status"
    fi
    tree="$(tc -j qdisc show dev "$interface")" || return 20
    filters="$(tc -j filter show dev "$interface" root)" || return 20
    handle="$(python3 -c 'import json,sys; d=json.loads(sys.argv[1]); print(next((q.get("handle", "0:") for q in d if isinstance(q, dict) and q.get("root")), "0:") if isinstance(d, list) else "0:")' "$tree" 2>/dev/null)" || return 20
    if [[ -n "$handle" && "$handle" != "0:" ]]; then
        parent_filters="$(tc -j filter show dev "$interface" parent "$handle")" || return 20
    fi
    if inspect_output="$(python3 - "$interface" "$state_path" "$tree" "$filters" "$parent_filters" "$(vps_cmd_system_path "/sys/class/net/${interface}/mtu")" <<'PY'
import json
import pathlib
import re
import sys

iface, state_path, tree_text, filters_text, parent_filters_text, mtu_path = sys.argv[1:]

HANDLE_RE = re.compile(r"^[0-9a-fA-F]{1,4}:$")
CHILD_PARENT_RE = re.compile(r"^([0-9a-fA-F]{0,4}):([0-9a-fA-F]{1,4})$")


def validate_default_qdisc(node, defaults, allow_pfifo_fast=False):
    kind = node.get("kind")
    allowed = dict(defaults)
    if allow_pfifo_fast:
        allowed["pfifo_fast"] = {
            "bands": 3,
            "priomap": [1, 2, 2, 2, 1, 2, 0, 0, 1, 1, 1, 1, 1, 1, 1, 1],
        }
    if kind not in allowed:
        raise ValueError("unsupported queue kind: " + str(kind))
    expected = allowed[kind]
    options = node.get("options", {})
    if not isinstance(options, dict):
        raise ValueError("invalid queue options")
    if options and kind == "fq_codel" and not options.get("ecn", False):
        raise ValueError("custom noecn queue")
    if options and kind == "fq" and "low_rate_threshold" not in options:
        raise ValueError("custom zero low_rate_threshold")
    for raw_key, value in options.items():
        key = raw_key.strip()
        if kind == "fq_codel" and key in ("target", "interval"):
            # CoDel stores 1024 ns ticks and floors its integer-us dump.
            target = expected[key]
            if value in (target, target * 1000 // 1024 * 1024 // 1000):
                continue
        if key not in expected or expected[key] != value:
            raise ValueError("custom queue option: " + key)


try:
    path = pathlib.Path(state_path)
    if path.exists():
        state = json.loads(path.read_text())
        if state.get("schema_version") != 1 or not isinstance(state.get("interfaces"), dict):
            raise ValueError("invalid ownership state")
        record = state["interfaces"].get(iface)
        if record and record.get("enabled", True):
            raise ValueError("owned by network tune")

    if json.loads(filters_text) or json.loads(parent_filters_text):
        raise ValueError("root filters present")

    tree = [
        q for q in json.loads(tree_text)
        if q.get("kind") not in ("ingress", "clsact")
        and not str(q.get("parent", "")).startswith("ffff:")
    ]
    roots = [q for q in tree if q.get("root")]
    if len(roots) != 1:
        raise ValueError("missing or ambiguous root qdisc")
    root = roots[0]
    children = [q for q in tree if not q.get("root")]

    mtu = int(pathlib.Path(mtu_path).read_text()) if pathlib.Path(mtu_path).exists() else 1500
    defaults = {
        "noqueue": {},
        "fq": {"limit": 10000, "flow_limit": 100, "buckets": 1024,
               "orphan_mask": 1023, "quantum": 2 * (mtu + 14),
               "initial_quantum": 10 * (mtu + 14), "pacing": True,
               "low_rate_threshold": 68750, "refill_delay": 40000,
               "timer_slack": 10000, "horizon": 10000000, "horizon_drop": None,
               "bands": 3, "priomap": [1, 2, 2, 2, 1, 2, 0, 0, 1, 1, 1, 1, 1, 1, 1, 1],
               "weights": [589824, 196608, 65536]},
        "fq_codel": {"limit": 10240, "flows": 1024, "quantum": mtu + 14,
                     "target": 5000, "interval": 100000, "memory_limit": 33554432,
                     "ecn": True, "drop_batch": 64},
    }

    if root.get("kind") == "mq":
        root_handle = str(root.get("handle", ""))
        if not HANDLE_RE.fullmatch(root_handle):
            raise ValueError("invalid mq root handle")
        root_options = root.get("options", {})
        if not isinstance(root_options, dict) or root_options:
            raise ValueError("custom mq root options")
        if not children:
            raise ValueError("mq missing default child queues")
        expected_major = "" if root_handle == "0:" else root_handle[:-1].lower()
        seen_minors = set()
        leaf_kinds = set()
        for child in children:
            parent = str(child.get("parent", ""))
            match = CHILD_PARENT_RE.fullmatch(parent)
            if not match or match.group(1).lower() != expected_major:
                raise ValueError("non-direct mq child queue")
            minor = int(match.group(2), 16)
            if minor <= 0 or minor in seen_minors:
                raise ValueError("invalid mq child parent: " + parent)
            seen_minors.add(minor)
            if str(child.get("handle", "")) != "0:":
                raise ValueError("customized mq child handle: " + str(child.get("handle", "")))
            if child.get("kind") == "noqueue":
                raise ValueError("unsupported mq child kind: noqueue")
            validate_default_qdisc(child, defaults, allow_pfifo_fast=True)
            leaf_kinds.add(child["kind"])
        if len(leaf_kinds) != 1:
            raise ValueError("mixed mq child queues: " + ",".join(sorted(leaf_kinds)))
        print(f"ok\tmq\t{next(iter(leaf_kinds))}")
    else:
        if children:
            kinds = ",".join(str(q.get("kind", "unknown")) for q in tree)
            raise ValueError("queue tree with child qdiscs: " + kinds)
        validate_default_qdisc(root, defaults, allow_pfifo_fast=False)
        print(f"ok\t{root['kind']}\t")
except (ValueError, TypeError, KeyError, OSError) as exc:
    reason = str(exc).replace("\t", " ").replace("\r", " ").replace("\n", " ")
    print(f"err\t{reason}")
    sys.exit(1)
PY
    )"; then
        IFS=$'\t' read -r inspect_tag inspect_val1 inspect_val2 <<<"$inspect_output"
        [[ "$inspect_tag" == "ok" && -n "$inspect_val1" ]] || return 20
        BBR_LIVE_INSPECTED_ROOT="$inspect_val1"
        BBR_LIVE_INSPECTED_LEAF="$inspect_val2"
        return 0
    else
        IFS=$'\t' read -r inspect_tag inspect_val1 <<<"$inspect_output"
        if [[ "$inspect_tag" == "err" ]]; then
            BBR_LIVE_INSPECTED_ERROR="$inspect_val1"
        fi
        return 10
    fi
}

bbr_guard_live_qdisc() {
    local interface="$1" status=0

    if bbr_inspect_live_qdisc "$interface"; then
        return 0
    else
        status=$?
    fi
    if [[ "$status" == "3" && "$BBR_LIVE_INSPECTED_ERROR" == "missing python3" ]]; then
        vps_cmd_error "保护完整 live qdisc 需要 python3；普通非 live BBR 设置不受影响"
        return 3
    fi
    if [[ "$BBR_LIVE_INSPECTED_ERROR" == symlink:* ]]; then
        vps_cmd_error "系统路径包含符号链接，拒绝继续：$(bbr_logical_path "${BBR_LIVE_INSPECTED_ERROR#symlink:}")"
        return "$status"
    fi
    if [[ "$status" == "10" ]]; then
        if [[ -n "$BBR_LIVE_INSPECTED_ERROR" ]]; then
            vps_cmd_error "拒绝覆盖网卡 ${interface} 上受管或包含自定义参数/子队列的 live qdisc（${BBR_LIVE_INSPECTED_ERROR}）；请使用 network tune 管理完整队列，或省略 --apply-live-qdisc 仅修改默认值"
        else
            vps_cmd_error "拒绝覆盖网卡 ${interface} 上受管或包含自定义参数/子队列的 live qdisc；请使用 network tune 管理完整队列，或省略 --apply-live-qdisc 仅修改默认值"
        fi
        return 10
    fi
    return "$status"
}

bbr_apply_live_qdisc() {
    local qdisc="$1"

    [[ "$BBR_TX_LIVE_QDISC_CAPTURED" == "1" ]] || {
        vps_cmd_error "替换前未记录 live qdisc 状态"
        return 70
    }
    if [[ "$BBR_TX_LIVE_QDISC" == "mq" ]]; then
        vps_cmd_run tc qdisc replace dev "$BBR_TX_LIVE_INTERFACE" root mq
    else
        vps_cmd_run tc qdisc replace dev "$BBR_TX_LIVE_INTERFACE" root "$qdisc"
    fi
}

bbr_restore_saved_live_qdisc() {
    [[ "$BBR_ORIGINAL_LIVE_PRESENT" == "1" ]] || return 0
    command -v ip >/dev/null 2>&1 && command -v tc >/dev/null 2>&1 || {
        vps_cmd_error "ip 或 tc 不可用，无法恢复已保存的 live qdisc"
        return 20
    }
    ip link show dev "$BBR_ORIGINAL_LIVE_INTERFACE" >/dev/null 2>&1 || {
        vps_cmd_error "网卡已消失，无法恢复已保存的 live qdisc：${BBR_ORIGINAL_LIVE_INTERFACE}"
        return 20
    }
    bbr_guard_live_qdisc "$BBR_ORIGINAL_LIVE_INTERFACE" || return $?
    vps_cmd_run tc qdisc replace dev "$BBR_ORIGINAL_LIVE_INTERFACE" root "$BBR_ORIGINAL_LIVE_QDISC" || {
        vps_cmd_error "无法将 ${BBR_ORIGINAL_LIVE_INTERFACE} 的 root qdisc 恢复为 ${BBR_ORIGINAL_LIVE_QDISC}"
        return 20
    }
}

bbr_confirm_apply() {
    local algorithm="$1" qdisc="$2" path
    shift 2

    printf '本次 BBR 变更：\n  TCP 算法：%s → %s\n  默认 qdisc：%s → %s\n' \
        "$BBR_TX_ALGORITHM" "$algorithm" "$BBR_TX_QDISC" "$qdisc" >&2
    for path in "$BBR_SYSCTL_FILE" "$BBR_MODULES_FILE"; do
        printf '  持久化文件：%s\n' "$(bbr_logical_path "$path")" >&2
    done
    if (($# > 0)); then
        vps_cmd_warning "检测到未受管的 BBR 持久化文件，将先备份再覆盖："
        for path in "$@"; do
            printf '  %s\n' "$(bbr_logical_path "$path")" >&2
        done
        printf '  备份目录：/var/lib/vpsctl/backups/network/bbr/\n' >&2
    fi
    if [[ "$BBR_APPLY_LIVE_QDISC" == "1" ]]; then
        if [[ "$BBR_TX_LIVE_QDISC" == "mq" ]]; then
            printf '  网卡 %s 的 root qdisc：mq (%s) → mq (%s)（重建多队列默认子队列，立即应用）\n' \
                "$BBR_TX_LIVE_INTERFACE" "${BBR_TX_LIVE_LEAF_QDISC:-未知}" "$qdisc" >&2
        else
            printf '  网卡 %s 的 root qdisc：%s → %s（立即应用）\n' \
                "$BBR_TX_LIVE_INTERFACE" "$BBR_TX_LIVE_QDISC" "$qdisc" >&2
        fi
        vps_cmd_warning "立即替换 root qdisc 可能造成短暂网络波动或连接中断。"
    else
        printf '  当前网卡的 root qdisc 保持不变。\n' >&2
    fi
    vps_cmd_confirm "是否应用以上 BBR 变更？"
}

bbr_apply_settings() {
    local algorithm="$1"
    local qdisc="$2"
    local status=0
    local locked=0
    local path
    local -A unmanaged_paths=()

    bbr_validate_name "$algorithm" || {
        vps_cmd_error "TCP 算法名称无效：${algorithm}"
        return 10
    }
    bbr_validate_name "$qdisc" || {
        vps_cmd_error "qdisc 名称无效：${qdisc}"
        return 10
    }
    bbr_ensure_dependencies "${BBR_ACTION:-set}" "$algorithm" || return $?
    if bbr_stop_after_dependency_plan; then
        return 0
    fi
    vps_cmd_require_root || return $?
    if [[ "$VPSCTL_DRY_RUN" != "1" ]]; then
        vps_cmd_lock network-qdisc || return $?
        locked=1
    fi
    bbr_validate_managed_paths || status=$?
    if ((status == 0)); then
        if [[ -e "$BBR_ORIGINAL_FILE" ]]; then
            bbr_load_original || status=$?
        else
            BBR_ORIGINAL_LOADED=0
        fi
    fi
    if ((status == 0 && locked == 1)) && bbr_requested_state_matches "$algorithm" "$qdisc"; then
        vps_cmd_unlock || return $?
        vps_cmd_success "已处于请求状态，无需重复应用"
        return 0
    fi
    ((status != 0)) || bbr_begin_transaction || status=$?
    if ((status == 0)) && [[ "$BBR_APPLY_LIVE_QDISC" == "1" ]]; then
        bbr_capture_live_qdisc || status=$?
    fi
    if ((status == 0)); then
        for path in "$BBR_SYSCTL_FILE" "$BBR_MODULES_FILE"; do
            if bbr_file_is_unmanaged "$path"; then
                unmanaged_paths["$path"]=1
            fi
        done
        if bbr_confirm_apply "$algorithm" "$qdisc" "${!unmanaged_paths[@]}"; then
            :
        else
            status=$?
            BBR_TX_ACTIVE=0
            BBR_TX_ROLLBACK_NEEDED=0
            ((locked == 0)) || vps_cmd_unlock
            if ((status == 1)); then
                vps_cmd_info "未进行任何更改"
                return 0
            fi
            return "$status"
        fi
        bbr_validate_managed_paths || status=$?
    fi
    if ((status == 0)); then
        for path in "$BBR_SYSCTL_FILE" "$BBR_MODULES_FILE"; do
            if bbr_file_is_unmanaged "$path" && [[ -z "${unmanaged_paths[$path]+set}" ]]; then
                vps_cmd_error "确认后出现未受管持久化文件，请重新执行操作：$(bbr_logical_path "$path")"
                status=3
                break
            fi
        done
    fi
    ((status != 0)) || bbr_backup_unmanaged_persistence || status=$?
    ((status != 0)) || bbr_load_algorithm_module "$algorithm" || status=$?
    ((status != 0)) || bbr_prepare_qdisc "$qdisc" || status=$?
    ((status != 0)) || bbr_mark_transaction_dirty || status=$?
    ((status != 0)) || bbr_prepare_directories || status=$?
    ((status != 0)) || bbr_save_original || status=$?
    if ((status == 0)) && [[ "$BBR_APPLY_LIVE_QDISC" == "1" && "$BBR_ORIGINAL_LOADED" == "1" ]]; then
        bbr_extend_original_live_snapshot || status=$?
    fi
    ((status != 0)) || bbr_write_managed_files "$algorithm" "$qdisc" || status=$?
    if ((status == 0)); then
        if bbr_apply_runtime "$algorithm" "$qdisc"; then
            :
        else
            status=$?
            vps_cmd_error "应用或校验运行时 sysctl 设置失败"
        fi
    fi
    if ((status == 0)) && [[ "$BBR_APPLY_LIVE_QDISC" == "1" ]]; then
        bbr_apply_live_qdisc "$qdisc" || status=$?
    fi

    if ((status != 0)) && [[ "$BBR_TX_ROLLBACK_NEEDED" == "1" ]]; then
        bbr_rollback || status=30
    fi
    BBR_TX_ACTIVE=0
    BBR_TX_ROLLBACK_NEEDED=0
    ((locked == 0)) || vps_cmd_unlock
    ((status == 0)) || return "$status"
    vps_cmd_success "已应用 TCP 算法 ${algorithm}，默认 qdisc 为 ${qdisc}"
}

bbr_restore() {
    local status=0
    local locked=0
    local partial_status=0

    bbr_ensure_dependencies restore || return $?
    if bbr_stop_after_dependency_plan; then
        return 0
    fi
    vps_cmd_require_root || return $?
    bbr_load_original || return $?
    if [[ "$BBR_ORIGINAL_ALGORITHM" == "bbr" ]] && ! bbr_algorithm_available bbr; then
        bbr_ensure_dependencies restore "$BBR_ORIGINAL_ALGORITHM" || return $?
        if bbr_stop_after_dependency_plan; then
            return 0
        fi
    fi
    bbr_validate_managed_paths || return $?
    bbr_validate_restore_ownership || return $?
    if bbr_persistence_matches_saved_original && bbr_runtime_matches_saved_original && bbr_live_matches_saved_original; then
        vps_cmd_success "TCP、qdisc 和持久化配置已处于原始状态"
        return 0
    fi
    if vps_cmd_confirm "是否恢复首次保存的 TCP 与 qdisc 状态？"; then
        :
    else
        status=$?
        if ((status == 1)); then
            vps_cmd_info "未进行任何更改"
            return 0
        fi
        return "$status"
    fi

    if [[ "$VPSCTL_DRY_RUN" != "1" ]]; then
        vps_cmd_lock network-qdisc || return $?
        locked=1
    fi
    bbr_validate_managed_paths || status=$?
    ((status != 0)) || bbr_validate_restore_ownership || status=$?
    if ((status == 0)) && [[ "$BBR_ORIGINAL_LIVE_PRESENT" == "1" ]] &&
        ip link show dev "$BBR_ORIGINAL_LIVE_INTERFACE" >/dev/null 2>&1; then
        # Ownership/rich-tree conflicts are known before touching persistence
        # or sysctl. Keep historical partial restore for a disappeared device.
        bbr_guard_live_qdisc "$BBR_ORIGINAL_LIVE_INTERFACE" || status=$?
    fi
    ((status != 0)) || bbr_begin_transaction || status=$?
    ((status != 0)) || bbr_load_algorithm_module "$BBR_ORIGINAL_ALGORITHM" || status=$?
    ((status != 0)) || bbr_prepare_qdisc "$BBR_ORIGINAL_QDISC" || status=$?
    ((status != 0)) || bbr_mark_transaction_dirty || status=$?
    ((status != 0)) || bbr_prepare_directories || status=$?
    ((status != 0)) || bbr_restore_file_snapshot "$BBR_SYSCTL_FILE" 0644 "$BBR_ORIGINAL_SYSCTL_PRESENT" "$BBR_ORIGINAL_SYSCTL_B64" || status=$?
    ((status != 0)) || bbr_restore_file_snapshot "$BBR_MODULES_FILE" 0644 "$BBR_ORIGINAL_MODULES_PRESENT" "$BBR_ORIGINAL_MODULES_B64" || status=$?
    if ((status == 0)); then
        if bbr_apply_runtime "$BBR_ORIGINAL_ALGORITHM" "$BBR_ORIGINAL_QDISC"; then
            :
        else
            status=$?
            vps_cmd_error "恢复或校验运行时 sysctl 设置失败"
        fi
    fi

    if ((status != 0)) && [[ "$BBR_TX_ROLLBACK_NEEDED" == "1" ]]; then
        bbr_rollback || status=30
    fi
    BBR_TX_ACTIVE=0
    BBR_TX_ROLLBACK_NEEDED=0
    if ((status == 0)) && [[ "$BBR_ORIGINAL_LIVE_PRESENT" == "1" ]]; then
        bbr_restore_saved_live_qdisc || partial_status=30
    fi
    ((locked == 0)) || vps_cmd_unlock
    ((status == 0)) || return "$status"
    ((partial_status == 0)) || return "$partial_status"
    vps_cmd_success "已恢复 TCP 算法 ${BBR_ORIGINAL_ALGORITHM} 和 qdisc ${BBR_ORIGINAL_QDISC}"
}

bbr_prompt_algorithm() {
    local available current item label default_algorithm
    local -a algorithms=() options=()

    available="$(bbr_available_algorithms)" || {
        vps_cmd_error "无法读取当前内核可用的 TCP 算法"
        return 3
    }
    IFS=' ' read -r -a algorithms <<<"$available"
    ((${#algorithms[@]} > 0)) || {
        vps_cmd_error "当前内核没有报告可用的 TCP 算法"
        return 3
    }
    current="$(bbr_current_algorithm 2>/dev/null || true)"
    default_algorithm="${algorithms[0]}"
    for item in "${algorithms[@]}"; do
        [[ "$item" == "$current" ]] && default_algorithm="$item"
        label="$item"
        [[ "$item" != "$current" ]] || label+="（当前）"
        options+=("$item" "$label")
    done
    vps_cmd_prompt_select "选择 TCP 拥塞控制算法" "$default_algorithm" "${options[@]}"
}

bbr_prompt_qdisc() {
    local current default_qdisc selected item label
    local -a qdiscs=(fq fq_codel) options=()

    current="$(bbr_current_qdisc 2>/dev/null || true)"
    if [[ -n "$current" && "$current" != "fq" && "$current" != "fq_codel" ]] && bbr_validate_name "$current"; then
        qdiscs+=("$current")
    fi
    default_qdisc="fq"
    for item in "${qdiscs[@]}"; do
        [[ "$item" == "$current" ]] && default_qdisc="$item"
        label="$item"
        [[ "$item" != "$current" ]] || label+="（当前）"
        options+=("$item" "$label")
    done
    options+=(manual "手动输入")
    selected="$(vps_cmd_prompt_select "选择默认 qdisc" "$default_qdisc" "${options[@]}")" || return $?
    if [[ "$selected" == "manual" ]]; then
        vps_cmd_prompt_value "输入默认 qdisc" "${current:-fq}"
    else
        printf '%s\n' "$selected"
    fi
}

bbr_prompt_live_qdisc() {
    local choice

    BBR_APPLY_LIVE_QDISC=0
    choice="$(vps_cmd_prompt_select \
        "是否立即应用到默认路由网卡的 root qdisc" keep \
        keep "不立即应用（仅修改默认值）" \
        apply "立即应用 root qdisc")" || return $?
    [[ "$choice" == "apply" ]] || return 0
    BBR_APPLY_LIVE_QDISC=1
}

bbr_menu_snapshot() {
    local algorithm="未知" qdisc="未知" module="不可用"

    algorithm="$(bbr_current_algorithm 2>/dev/null || true)"
    [[ -n "$algorithm" ]] || algorithm="未知"
    qdisc="$(bbr_current_qdisc 2>/dev/null || true)"
    [[ -n "$qdisc" ]] || qdisc="未知"
    module="$(bbr_module_state_label 2>/dev/null || printf '不可用')"
    printf '当前  %s  ·  qdisc %s  ·  模块 %s' "$algorithm" "$qdisc" "$module"
}

bbr_interactive_menu() {
    local choice algorithm qdisc status=0 prompt_status action_status snapshot

    while true; do
        snapshot="$(bbr_menu_snapshot 2>/dev/null || true)"
        [[ -z "$snapshot" ]] || printf ' %s\n' "$snapshot" >&2
        choice="$(vps_cmd_prompt_select \
            "BBR 网络管理" status \
            status "查看状态" \
            enable "启用 BBR + fq" \
            set "选择算法和 qdisc" \
            restore "恢复原始状态" \
            quit "退出")" || {
                prompt_status=$?
                ((prompt_status == 130)) && return "$status"
                return "$prompt_status"
            }
        case "$choice" in
            status)
                bbr_status || status=$?
                ;;
            enable)
                if bbr_prompt_live_qdisc; then
                    bbr_apply_settings bbr fq || status=$?
                else
                    action_status=$?
                    [[ "$action_status" == "130" ]] || status="$action_status"
                fi
                ;;
            set)
                if algorithm="$(bbr_prompt_algorithm)"; then
                    :
                else
                    action_status=$?
                    [[ "$action_status" == "130" ]] || status="$action_status"
                    continue
                fi
                if qdisc="$(bbr_prompt_qdisc)"; then
                    :
                else
                    action_status=$?
                    [[ "$action_status" == "130" ]] || status="$action_status"
                    continue
                fi
                if bbr_prompt_live_qdisc; then
                    bbr_apply_settings "$algorithm" "$qdisc" || status=$?
                else
                    action_status=$?
                    [[ "$action_status" == "130" ]] || status="$action_status"
                fi
                ;;
            restore)
                bbr_restore || status=$?
                ;;
            quit)
                return "$status"
                ;;
            *)
                vps_cmd_error "交互选择返回了未知 BBR 动作：${choice}"
                return 70
                ;;
        esac
    done
}

bbr_main() {
    local init_status

    if vps_cmd_init network-bbr "$BBR_PROJECT_ROOT"; then
        :
    else
        init_status=$?
        return "$init_status"
    fi
    BBR_SYSCTL_FILE="$(vps_cmd_system_path /etc/sysctl.d/90-vpsctl-bbr.conf)"
    BBR_MODULES_FILE="$(vps_cmd_system_path /etc/modules-load.d/90-vpsctl-bbr.conf)"
    BBR_ORIGINAL_FILE="$(vps_cmd_system_path /var/lib/vpsctl/network/bbr/original.conf)"

    bbr_parse_args "$@" || return $?
    if [[ "$BBR_ACTION" == "help" ]]; then
        bbr_usage
        return 0
    fi
    bbr_require_linux || return $?
    if [[ -z "$BBR_ACTION" ]]; then
        if [[ "${VPSCTL_INSTALL_DEPS:-0}" == "1" ]]; then
            bbr_ensure_dependencies status || return $?
            if bbr_stop_after_dependency_plan; then
                return 0
            fi
        fi
        if vps_cmd_is_interactive; then
            bbr_interactive_menu
        else
            bbr_status
        fi
        return $?
    fi

    case "$BBR_ACTION" in
        status)
            [[ -z "$BBR_ALGORITHM" && -z "$BBR_QDISC" && "$BBR_APPLY_LIVE_QDISC" == "0" ]] || {
                bbr_die_usage "status 不接受设置选项"
                return $?
            }
            bbr_ensure_dependencies status || return $?
            if bbr_stop_after_dependency_plan; then
                return 0
            fi
            bbr_status
            ;;
        enable)
            bbr_apply_settings "${BBR_ALGORITHM:-bbr}" "${BBR_QDISC:-fq}"
            ;;
        set)
            [[ -n "$BBR_ALGORITHM" ]] || {
                bbr_die_usage "set 需要 --algorithm"
                return $?
            }
            [[ -n "$BBR_QDISC" ]] || {
                bbr_die_usage "set 需要 --qdisc"
                return $?
            }
            bbr_apply_settings "$BBR_ALGORITHM" "$BBR_QDISC"
            ;;
        restore)
            [[ -z "$BBR_ALGORITHM" && -z "$BBR_QDISC" && "$BBR_APPLY_LIVE_QDISC" == "0" ]] || {
                bbr_die_usage "restore 不接受设置选项"
                return $?
            }
            bbr_restore
            ;;
        *)
            bbr_die_usage "未知操作：${BBR_ACTION}"
            ;;
    esac
}

if [[ "${BASH_SOURCE[0]}" == "$0" ]]; then
    bbr_main "$@"
fi
