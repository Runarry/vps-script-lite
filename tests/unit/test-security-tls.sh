#!/usr/bin/env bash

set -Eeuo pipefail
IFS=$'\n\t'

TEST_ROOT="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/../.." && pwd -P)"
TEST_TMP="$(mktemp -d "${TMPDIR:-/tmp}/vpsctl-tls-test.XXXXXX")"
readonly TEST_ROOT TEST_TMP
readonly MOCK_BIN="${TEST_TMP}/mock-bin"
readonly SYSTEM_ROOT="${TEST_TMP}/system-root"
readonly FIXTURES="${TEST_TMP}/fixtures"
readonly MOCK_LOG="${TEST_TMP}/mock.log"
readonly TLS_TEST_STATE="${SYSTEM_ROOT}/var/lib/vpsctl/security/tls"
REAL_OPENSSL="$(command -v openssl)"
REAL_RM="$(command -v rm)"
REAL_CP="$(command -v cp)"
REAL_MV="$(command -v mv)"
readonly REAL_OPENSSL REAL_RM REAL_CP REAL_MV

cleanup() { rm -rf -- "$TEST_TMP"; }
trap cleanup EXIT

fail() { printf 'FAIL: %s\n' "$1" >&2; exit 1; }
assert_contains() { [[ "$1" == *"$2"* ]] || fail "$3: missing '$2'"; }
assert_not_contains() { [[ "$1" != *"$2"* ]] || fail "$3: unexpected '$2'"; }
assert_status() {
    local expected="$1" message="$2" output status=0
    shift 2
    output="$("$@" 2>&1)" || status=$?
    [[ "$status" == "$expected" ]] || fail "$message: expected $expected, got $status; output: $output"
    TLS_TEST_OUTPUT="$output"
}
assert_file() { [[ -f "$1" && ! -L "$1" ]] || fail "$2: missing regular file $1"; }
assert_no_lego() { ! grep -q '^lego ' "$MOCK_LOG" || fail "$1"; }

make_mock() {
    local name="$1"
    shift
    printf '#!/usr/bin/env bash\n%s\n' "$*" >"${MOCK_BIN}/${name}"
    chmod +x -- "${MOCK_BIN}/${name}"
}

mkdir -p -- "$MOCK_BIN" "$SYSTEM_ROOT" "$FIXTURES"
: >"$MOCK_LOG"

make_mock systemctl '
printf "systemctl" >>"${MOCK_LOG}"
printf " %s" "$@" >>"${MOCK_LOG}"
printf "\n" >>"${MOCK_LOG}"
case "${1:-}" in
    is-active) [[ -e "${VPSCTL_SYSTEM_ROOT}/run/tls-timer-active" ]] ;;
    is-enabled) [[ -e "${VPSCTL_SYSTEM_ROOT}/run/tls-timer-enabled" ]] ;;
    show)
        if [[ -e "${VPSCTL_SYSTEM_ROOT}/run/tls-query-fail" ]]; then
            printf "Failed to connect to bus: Permission denied\n" >&2
            exit 1
        fi
        [[ ! -e "${VPSCTL_SYSTEM_ROOT}/run/tls-query-empty" ]] || exit 0
        load_state=not-found unit_state="" active_state=inactive
        if [[ -e "${VPSCTL_SYSTEM_ROOT}/etc/systemd/system/vpsctl-tls-renew.timer" ||
            -e "${VPSCTL_SYSTEM_ROOT}/run/tls-timer-enabled" ||
            -e "${VPSCTL_SYSTEM_ROOT}/run/tls-timer-active" ]]; then
            load_state=loaded unit_state=disabled
        fi
        [[ ! -e "${VPSCTL_SYSTEM_ROOT}/run/tls-timer-enabled" ]] || unit_state=enabled
        [[ ! -e "${VPSCTL_SYSTEM_ROOT}/run/tls-timer-active" ]] || active_state=active
        printf "UnitFileState=%s\nActiveState=%s\nLoadState=%s\n" "$unit_state" "$active_state" "$load_state"
        ;;
    cat)
        [[ -e "${VPSCTL_SYSTEM_ROOT}/run/mock-systemd/${2:-}" ]] || exit 1
        ;;
    enable)
        : >"${VPSCTL_SYSTEM_ROOT}/run/tls-timer-enabled"
        [[ " $* " != *" --now "* ]] || : >"${VPSCTL_SYSTEM_ROOT}/run/tls-timer-active"
        ;;
    disable)
        if [[ -e "${VPSCTL_SYSTEM_ROOT}/run/tls-disable-fail" ]]; then
            printf "mock timer disable failed\n" >&2
            exit 1
        fi
        rm -f -- "${VPSCTL_SYSTEM_ROOT}/run/tls-timer-enabled"
        [[ " $* " != *" --now "* ]] || rm -f -- "${VPSCTL_SYSTEM_ROOT}/run/tls-timer-active"
        ;;
    daemon-reload) [[ ! -e "${VPSCTL_SYSTEM_ROOT}/run/tls-reload-fail" ]] ;;
    try-reload-or-restart|restart) ;;
    *) exit 0 ;;
esac'

make_mock rm '
for target in "$@"; do
    case "$target" in
        "${VPSCTL_SYSTEM_ROOT}/etc/systemd/system/vpsctl-tls-renew.timer"|"${VPSCTL_SYSTEM_ROOT}/etc/systemd/system/vpsctl-tls-renew.service")
            printf "rm %s\n" "$target" >>"${MOCK_LOG}"
            if [[ -f "${VPSCTL_SYSTEM_ROOT}/run/tls-remove-fail" &&
                "$target" == "$(<"${VPSCTL_SYSTEM_ROOT}/run/tls-remove-fail")" ]]; then
                printf "mock unit removal failed\n" >&2
                exit 1
            fi
            ;;
        "${VPSCTL_SYSTEM_ROOT}/var/lib/vpsctl/security/tls/live/"crt-*"/fullchain.pem"|"${VPSCTL_SYSTEM_ROOT}/var/lib/vpsctl/security/tls/live/"crt-*"/privkey.pem"|"${VPSCTL_SYSTEM_ROOT}/var/lib/vpsctl/security/tls/certs/"crt-*"/metadata")
            printf "tls-remove %s\n" "$target" >>"${MOCK_LOG}"
            if [[ -f "${VPSCTL_SYSTEM_ROOT}/run/tls-restore-remove-fail" &&
                "${target##*/}" == "$(<"${VPSCTL_SYSTEM_ROOT}/run/tls-restore-remove-fail")" ]]; then
                exit 1
            fi
            ;;
    esac
done
exec "$REAL_RM" "$@"'

make_mock cp '
source_path="${@: -2:1}"
target="${@: -1}"
case "$target" in
    "${VPSCTL_SYSTEM_ROOT}/var/lib/vpsctl/backups/security/tls/"*)
        if [[ -f "${VPSCTL_SYSTEM_ROOT}/run/tls-backup-copy-fail" &&
            "${target##*/}" == "$(<"${VPSCTL_SYSTEM_ROOT}/run/tls-backup-copy-fail")" ]]; then
            exit 1
        fi
        ;;
esac
case "$source_path" in
    "${VPSCTL_SYSTEM_ROOT}/var/lib/vpsctl/backups/security/tls/"*)
        printf "tls-restore-copy %s\n" "${source_path##*/}" >>"${MOCK_LOG}"
        if [[ -f "${VPSCTL_SYSTEM_ROOT}/run/tls-restore-copy-fail" &&
            "${source_path##*/}" == "$(<"${VPSCTL_SYSTEM_ROOT}/run/tls-restore-copy-fail")" ]]; then
            printf "partial restore copy\n" >"$target"
            exit 1
        fi
        ;;
esac
exec "$REAL_CP" "$@"'

make_mock mv '
source_path="${@: -2:1}"
target="${@: -1}"
case "$target" in
    "${VPSCTL_SYSTEM_ROOT}/var/lib/vpsctl/security/tls/live/"crt-*"/fullchain.pem"|"${VPSCTL_SYSTEM_ROOT}/var/lib/vpsctl/security/tls/live/"crt-*"/privkey.pem"|"${VPSCTL_SYSTEM_ROOT}/var/lib/vpsctl/security/tls/certs/"crt-*"/metadata")
        if [[ "${source_path##*/}" == ."${target##*/}".restore.* ]]; then
            printf "tls-restore %s\n" "$target" >>"${MOCK_LOG}"
            if [[ -f "${VPSCTL_SYSTEM_ROOT}/run/tls-restore-rename-fail" &&
                "${target##*/}" == "$(<"${VPSCTL_SYSTEM_ROOT}/run/tls-restore-rename-fail")" ]]; then
                exit 1
            fi
            exec "$REAL_MV" "$@"
        fi
        printf "tls-write %s\n" "$target" >>"${MOCK_LOG}"
        if [[ -f "${VPSCTL_SYSTEM_ROOT}/run/tls-write-fail" ]]; then
            fault="$(<"${VPSCTL_SYSTEM_ROOT}/run/tls-write-fail")"
            if [[ "$target" == "$fault" || "${target##*/}" == "$fault" ]]; then
                printf "%s\n" "$target" >"${VPSCTL_SYSTEM_ROOT}/run/tls-failed-write"
                exit 1
            fi
        fi
        ;;
esac
exec "$REAL_MV" "$@"'

make_mock openssl '
if [[ " $* " == *" -checkend "* ]]; then
    printf "openssl" >>"${MOCK_LOG}"
    printf " %s" "$@" >>"${MOCK_LOG}"
    printf "\n" >>"${MOCK_LOG}"
fi
exec "$REAL_OPENSSL" "$@"'

make_mock ss '
if [[ -e "${VPSCTL_SYSTEM_ROOT}/run/port80" ]]; then
    printf "LISTEN 0 128 *:80\n"
fi
exit 0'

make_mock curl '
printf "curl" >>"${MOCK_LOG}"
printf " %s" "$@" >>"${MOCK_LOG}"
printf "\n" >>"${MOCK_LOG}"
exit 1'

make_mock flock 'exit 0'
make_mock nft '[[ "$*" == "-j list tables" ]] || exit 99; printf "{\"nftables\":[]}\n"'

make_mock lego '
set -eu
mock_error() { printf "mock lego v5: %s\n" "$1" >&2; exit 1; }
printf "lego" >>"$MOCK_LOG"
printf " %s" "$@" >>"$MOCK_LOG"
printf "\n" >>"$MOCK_LOG"
[[ "${1:-}" == run ]] || mock_error "expected run before its options"
shift
declare -A options=()
while (($# > 0)); do
    case "$1" in
        --accept-tos|--http|--renew-force) options["$1"]=1; shift ;;
        --cert.name|--dns|--domains|--email|--http.address|--path|--renew-days|--server)
            [[ -n "${2:-}" && "$2" != --* ]] || mock_error "missing value for $1"
            options["$1"]="$2"
            shift 2
            ;;
        *) mock_error "unexpected argument $1" ;;
    esac
done
id="${options[--cert.name]:-}"
path="${options[--path]:-}"
provider="${options[--dns]:-}"
[[ "$id" =~ ^crt-[0-9a-f]{16}$ ]] || mock_error "expected a vpsctl certificate ID"
[[ -n "$path" && -n "${options[--domains]:-}" && -n "${options[--email]:-}" &&
    -n "${options[--server]:-}" && -n "${options[--accept-tos]:-}" ]] || mock_error "missing required options"
[[ "${options[--renew-days]:-30}" == 30 ]] || mock_error "expected a 30-day renewal window"
if [[ -n "${options[--http]:-}" ]]; then
    [[ "${options[--http.address]:-}" == :80 && -z "$provider" ]] || mock_error "invalid HTTP-01 options"
else
    [[ -z "${options[--http.address]:-}" ]] || mock_error "unexpected HTTP address"
    case "$provider" in
        cloudflare) [[ -n "${CF_DNS_API_TOKEN:-}" ]] || mock_error "missing Cloudflare token" ;;
        tencentcloud)
            [[ -n "${MOCK_LEGO_DNS_ID:-}" && -n "${MOCK_LEGO_DNS_KEY:-}" &&
                "${TENCENTCLOUD_SECRET_ID:-}" == "$MOCK_LEGO_DNS_ID" &&
                "${TENCENTCLOUD_SECRET_KEY:-}" == "$MOCK_LEGO_DNS_KEY" ]] || mock_error "unexpected Tencent Cloud credentials"
            ;;
        alidns|huaweicloud) ;;
        *) mock_error "unexpected DNS provider" ;;
    esac
fi
[[ -f "${MOCK_LEGO_CERT:-}" && -f "${MOCK_LEGO_KEY:-}" ]] || mock_error "missing certificate fixtures"
mkdir -p -- "${path}/certificates"
base="${path}/certificates/${id}"
for suffix in crt key; do
    source_path="$MOCK_LEGO_CERT"
    [[ "$suffix" != key ]] || source_path="$MOCK_LEGO_KEY"
    if [[ "${MOCK_LEGO_SYMLINK:-}" == "$suffix" ]]; then
        ln -sfn -- "$source_path" "${base}.${suffix}"
    else
        cp --remove-destination -- "$source_path" "${base}.${suffix}"
    fi
done
# Only inject .pem when exercising a pre-existing combined file.
if [[ -n "${MOCK_LEGO_LEGACY_PEM:-}" ]]; then
    cp -- "$MOCK_LEGO_LEGACY_PEM" "${base}.pem"
fi'

export PATH="${MOCK_BIN}:/usr/bin:/bin"
export VPSCTL_TESTING=1 VPSCTL_SYSTEM_ROOT="$SYSTEM_ROOT"
export VPSCTL_ENV_KERNEL_NAME=Linux VPSCTL_ENV_INIT=systemd VPSCTL_ENV_ARCH=x86_64
export VPSCTL_DRY_RUN=0 VPSCTL_INSTALL_DEPS=0 VPSCTL_ASSUME_YES=1 VPSCTL_NON_INTERACTIVE=1
export VPSCTL_QUIET=0 VPSCTL_VERBOSE=0 VPSCTL_NO_COLOR=1
export MOCK_LOG REAL_OPENSSL REAL_RM REAL_CP REAL_MV

run_tls() {
    bash "$TEST_ROOT/commands/security/tls.sh" --no-color --non-interactive "$@"
}

run_tls_with_mock_days() (
    # shellcheck source=../../commands/security/tls.sh
    source "$TEST_ROOT/commands/security/tls.sh"
    # Called indirectly by tls_main through the inventory commands.
    # shellcheck disable=SC2317
    tls_days_remaining() {
        printf 'mock-days %s\n' "$1" >>"$MOCK_LOG"
        [[ -n "${TLS_TEST_DAYS_RESULT:-}" ]] || return 20
        printf '%s\n' "$TLS_TEST_DAYS_RESULT"
    }
    tls_main --no-color --non-interactive "$@"
)

run_tls_renew_one() (
    # shellcheck source=../../commands/security/tls.sh
    source "$TEST_ROOT/commands/security/tls.sh"
    vps_cmd_init "security tls" "$TLS_PROJECT_ROOT"
    tls_init_paths
    tls_renew_one "$1" 1
)

tls_test_record_state() {
    local id="$1" path
    for path in "${TLS_TEST_STATE}/live/${id}/fullchain.pem" \
        "${TLS_TEST_STATE}/live/${id}/privkey.pem" \
        "${TLS_TEST_STATE}/certs/${id}/metadata"; do
        if [[ -f "$path" && ! -L "$path" ]]; then
            sha256sum -- "$path"
            stat -c '%a:%u:%g:%Y' -- "$path"
        else
            [[ ! -e "$path" && ! -L "$path" ]] || fail "unexpected file type: $path"
            printf 'absent %s\n' "$path"
        fi
    done
}

tls_test_material_tree() {
    local directory
    for directory in "${TLS_TEST_STATE}/live" "${TLS_TEST_STATE}/certs" "${SYSTEM_ROOT}/var/lib/vpsctl/backups/security/tls"; do
        [[ ! -d "$directory" ]] || find "$directory" -mindepth 1 -printf '%y %m %p\n' -type f -exec sha256sum -- {} +
    done | sort
}

reset_system() {
    rm -rf -- "$SYSTEM_ROOT"
    mkdir -p -- "$SYSTEM_ROOT/run" "$SYSTEM_ROOT/usr/local/libexec/vpsctl" "$FIXTURES"
    : >"$MOCK_LOG"
}

make_cert() {
    local name="$1" days="${2:-2}" fixture="${3:-$1}"
    local dir="${FIXTURES}/${fixture}"
    mkdir -p -- "$dir"
    openssl req -x509 -newkey rsa:2048 -nodes -days "$days" -subj "/CN=${name}" \
        -addext "subjectAltName=DNS:${name}" \
        -keyout "$dir/key.pem" -out "$dir/cert.pem" >/dev/null 2>&1 \
        || fail "failed to generate fixture certificate $name"
}

make_expired_cert() {
    local dir="${FIXTURES}/expired.example"
    mkdir -p -- "$dir"
    openssl req -x509 -newkey rsa:2048 -nodes \
        -subj "/CN=expired.example" \
        -addext "subjectAltName=DNS:expired.example" \
        -not_before 19990101000000Z -not_after 20000102000000Z \
        -keyout "$dir/key.pem" -out "$dir/cert.pem" >/dev/null 2>&1 \
        || fail "failed to generate expired certificate"
}

plant_lego() {
    local sha
    install -m 0755 -- "${MOCK_BIN}/lego" "${SYSTEM_ROOT}/usr/local/libexec/vpsctl/lego"
    mkdir -p -- "${SYSTEM_ROOT}/var/lib/vpsctl/security/tls"
    sha="$(sha256sum -- "${SYSTEM_ROOT}/usr/local/libexec/vpsctl/lego" | awk '{print $1}')"
    printf 'tag=v5.4.1\nasset=lego_v5.4.1_linux_amd64.tar.gz\nsha256=%s\n' "$sha" \
        >"${SYSTEM_ROOT}/var/lib/vpsctl/security/tls/lego.meta"
}

imported_id() {
    grep -Eo 'crt-[0-9a-f]{16}' <<<"$1" | head -n 1
}

test_help_and_status() {
    local output
    reset_system
    output="$(run_tls --help)"
    assert_contains "$output" "import" "help lists import"
    assert_contains "$output" "issue" "help lists issue"
    assert_status 2 "unknown action" run_tls nope
    output="$(run_tls status --json)"
    assert_contains "$output" '"schema_version":1' "empty json schema"
    assert_contains "$output" '"total":0' "empty count"
    assert_not_contains "$output" "BEGIN PRIVATE" "status json has no private key"
    assert_status 2 "duplicate json" run_tls status --json --json
}

test_import_replace_delete() {
    local output id live_cert live_key
    reset_system
    make_cert example.com
    assert_status 2 "import missing files" run_tls import --name example
    assert_status 2 "relative cert path" run_tls import --name example \
        --cert-file cert.pem --key-file "${FIXTURES}/example.com/key.pem"
    output="$(run_tls import --name example --cert-file "${FIXTURES}/example.com/cert.pem" \
        --key-file "${FIXTURES}/example.com/key.pem")"
    id="$(imported_id "$output")"
    [[ "$id" =~ ^crt-[0-9a-f]{16}$ ]] || fail "import did not print certificate id"
    live_cert="${SYSTEM_ROOT}/var/lib/vpsctl/security/tls/live/${id}/fullchain.pem"
    live_key="${SYSTEM_ROOT}/var/lib/vpsctl/security/tls/live/${id}/privkey.pem"
    assert_file "$live_cert" "imported fullchain"
    assert_file "$live_key" "imported privkey"
    [[ "$(stat -c '%a' "$live_key")" == 600 ]] || fail "privkey mode is not 0600"
    output="$(run_tls show --id "$id")"
    assert_contains "$output" "example.com" "show lists domain"
    output="$(run_tls paths --id "$id")"
    assert_contains "$output" "/var/lib/vpsctl/security/tls/live/${id}/fullchain.pem" "paths fullchain"
    assert_contains "$output" "/var/lib/vpsctl/security/tls/live/${id}/privkey.pem" "paths privkey"
    output="$(run_tls status --json)"
    assert_contains "$output" '"imported":1' "json imported count"
    assert_not_contains "$output" "BEGIN PRIVATE" "json still has no key"

    make_cert www.example.com
    run_tls replace --id "$id" --cert-file "${FIXTURES}/www.example.com/cert.pem" \
        --key-file "${FIXTURES}/www.example.com/key.pem"
    output="$(run_tls show --id "$id")"
    assert_contains "$output" "www.example.com" "replace updated SAN"

    assert_status 2 "delete without confirm" run_tls delete --id "$id"
    run_tls delete --id "$id" --confirm-delete
    assert_status 3 "deleted cert missing" run_tls show --id "$id"
}

test_commit_backup_and_restore() {
    local output id before file live_key
    reset_system
    make_cert commit-old.example
    make_cert commit-new.example
    output="$(run_tls import --name commit-old --cert-file "${FIXTURES}/commit-old.example/cert.pem" \
        --key-file "${FIXTURES}/commit-old.example/key.pem")"
    id="$(imported_id "$output")"
    live_key="${SYSTEM_ROOT}/var/lib/vpsctl/security/tls/live/${id}/privkey.pem"
    chmod 0640 -- "$live_key"
    before="$(tls_test_record_state "$id")"
    for file in fullchain.pem privkey.pem metadata; do
        printf '%s\n' "$file" >"${SYSTEM_ROOT}/run/tls-backup-copy-fail"
        : >"$MOCK_LOG"
        assert_status 20 "failed backup $file stops replacement" run_tls replace --id "$id" \
            --cert-file "${FIXTURES}/commit-new.example/cert.pem" --key-file "${FIXTURES}/commit-new.example/key.pem"
        [[ "$(tls_test_record_state "$id")" == "$before" ]] || fail "backup failure changed current files"
        assert_not_contains "$(<"$MOCK_LOG")" 'tls-write ' "backup failure prevented current writes"
        assert_not_contains "$TLS_TEST_OUTPUT" '已备份当前证书' "failed backup not reported as successful"
    done
    rm -f -- "${SYSTEM_ROOT}/run/tls-backup-copy-fail"
    for file in fullchain.pem privkey.pem metadata; do
        printf '%s\n' "$file" >"${SYSTEM_ROOT}/run/tls-write-fail"
        assert_status 20 "failed $file write restores old record" run_tls replace --id "$id" \
            --cert-file "${FIXTURES}/commit-new.example/cert.pem" --key-file "${FIXTURES}/commit-new.example/key.pem"
        [[ "$(tls_test_record_state "$id")" == "$before" ]] || fail "$file failure did not restore bytes and attributes"
        assert_not_contains "$TLS_TEST_OUTPUT" '已替换证书' "failed replacement has no success message"
    done
    rm -f -- "$live_key"
    before="$(tls_test_record_state "$id")"
    : >"$MOCK_LOG"
    assert_status 20 "missing original key is restored as absent" run_tls replace --id "$id" \
        --cert-file "${FIXTURES}/commit-new.example/cert.pem" --key-file "${FIXTURES}/commit-new.example/key.pem"
    assert_contains "$TLS_TEST_OUTPUT" '已备份当前证书' "partial backup succeeded before current writes"
    assert_contains "$(<"$MOCK_LOG")" "tls-write $live_key" "replacement wrote the previously absent key"
    assert_contains "$(<"$MOCK_LOG")" "tls-remove $live_key" "restore removed the previously absent key"
    [[ "$(tls_test_record_state "$id")" == "$before" ]] || fail "rollback retained a key absent from the backup"
    rm -f -- "${SYSTEM_ROOT}/run/tls-write-fail"
    assert_status 0 "delete still accepts a partial backup" run_tls delete --id "$id" --confirm-delete
}

test_commit_restore_failure() {
    local output id live before_key before_meta backup_id file fault leftover
    for fault in copy rename; do
        reset_system
        output="$(run_tls import --name restore --cert-file "${FIXTURES}/commit-old.example/cert.pem" \
            --key-file "${FIXTURES}/commit-old.example/key.pem")"
        id="$(imported_id "$output")"
        live="${SYSTEM_ROOT}/var/lib/vpsctl/security/tls/live/${id}"
        before_key="$(sha256sum -- "$live/privkey.pem")"
        before_meta="$(sha256sum -- "${SYSTEM_ROOT}/var/lib/vpsctl/security/tls/certs/${id}/metadata")"
        printf 'metadata\n' >"${SYSTEM_ROOT}/run/tls-write-fail"
        printf 'fullchain.pem\n' >"${SYSTEM_ROOT}/run/tls-restore-${fault}-fail"
        : >"$MOCK_LOG"
        assert_status 30 "restore $fault failure returns partial completion" run_tls replace --id "$id" \
            --cert-file "${FIXTURES}/commit-new.example/cert.pem" --key-file "${FIXTURES}/commit-new.example/key.pem"
        assert_contains "$TLS_TEST_OUTPUT" "恢复证书文件失败：$live/fullchain.pem" "restore failure identifies path"
        backup_id="$(grep -Eo 'bak-[0-9]{8}T[0-9]{6}Z-[0-9a-f]{16}' <<<"$TLS_TEST_OUTPUT" | head -n 1)"
        [[ -n "$backup_id" ]] || fail "restore failure omitted backup ID"
        for file in fullchain.pem privkey.pem metadata; do
            assert_file "${SYSTEM_ROOT}/var/lib/vpsctl/backups/security/tls/${backup_id}/${file}" "recovery backup retained"
        done
        cmp -s -- "${FIXTURES}/commit-new.example/cert.pem" "$live/fullchain.pem" \
            || fail "restore $fault failure truncated or changed the current cert"
        [[ "$(sha256sum -- "$live/privkey.pem")" == "$before_key" ]] || fail "restore stopped before old key"
        [[ "$(sha256sum -- "${SYSTEM_ROOT}/var/lib/vpsctl/security/tls/certs/${id}/metadata")" == "$before_meta" ]] || fail "restore changed old metadata"
        assert_contains "$(<"$MOCK_LOG")" "tls-restore ${SYSTEM_ROOT}/var/lib/vpsctl/security/tls/certs/${id}/metadata" "restore attempted metadata after cert failure"
        if [[ "$fault" == copy ]]; then
            assert_not_contains "$(<"$MOCK_LOG")" "tls-restore $live/fullchain.pem" "incomplete restore copy was never installed"
        else
            assert_contains "$(<"$MOCK_LOG")" "tls-restore $live/fullchain.pem" "restore rename failure was exercised"
        fi
        leftover="$(find "$live" "${SYSTEM_ROOT}/var/lib/vpsctl/security/tls/certs/${id}" -name '.*.restore.*' -print)"
        [[ -z "$leftover" ]] || fail "restore $fault failure left temporary files: $leftover"
    done
}

test_commit_first_write_failures() {
    local entry file id path output
    for entry in import issue; do
        for file in fullchain.pem privkey.pem metadata; do
            reset_system
            printf '%s\n' "$file" >"${SYSTEM_ROOT}/run/tls-write-fail"
            if [[ "$entry" == import ]]; then
                assert_status 20 "first import $file failure cleaned up" run_tls import --name first \
                    --cert-file "${FIXTURES}/commit-new.example/cert.pem" --key-file "${FIXTURES}/commit-new.example/key.pem"
            else
                plant_lego
                export MOCK_LEGO_CERT="${FIXTURES}/commit-new.example/cert.pem"
                export MOCK_LEGO_KEY="${FIXTURES}/commit-new.example/key.pem"
                assert_status 20 "first issue $file failure cleaned up" run_tls issue --domain commit-new.example \
                    --challenge http-01 --email ops@example.com
            fi
            id="$(imported_id "$(<"${SYSTEM_ROOT}/run/tls-failed-write")")"
            for path in "${SYSTEM_ROOT}/var/lib/vpsctl/security/tls/live/${id}/fullchain.pem" \
                "${SYSTEM_ROOT}/var/lib/vpsctl/security/tls/live/${id}/privkey.pem" \
                "${SYSTEM_ROOT}/var/lib/vpsctl/security/tls/certs/${id}/metadata"; do
                [[ ! -e "$path" && ! -L "$path" ]] || fail "$entry retained $path"
            done
            output="$(run_tls list --json)"
            assert_contains "$output" '"certificates":[]' "failed first commit leaves no inventory record"
        done
    done
    unset MOCK_LEGO_CERT MOCK_LEGO_KEY
    reset_system
    printf 'metadata\n' >"${SYSTEM_ROOT}/run/tls-write-fail"
    printf 'fullchain.pem\n' >"${SYSTEM_ROOT}/run/tls-restore-remove-fail"
    assert_status 30 "first commit cleanup failure propagates" run_tls import --name first \
        --cert-file "${FIXTURES}/commit-new.example/cert.pem" --key-file "${FIXTURES}/commit-new.example/key.pem"
    id="$(imported_id "$(<"${SYSTEM_ROOT}/run/tls-failed-write")")"
    path="${SYSTEM_ROOT}/var/lib/vpsctl/security/tls/live/${id}"
    assert_contains "$TLS_TEST_OUTPUT" "恢复证书文件失败：$path/fullchain.pem" "cleanup failure identifies unrestored path"
    assert_file "$path/fullchain.pem" "failed deletion leaves cert for recovery"
    [[ ! -e "$path/privkey.pem" ]] || fail "cleanup stopped before key deletion"
    assert_contains "$(<"$MOCK_LOG")" "tls-remove ${SYSTEM_ROOT}/var/lib/vpsctl/security/tls/certs/${id}/metadata" "cleanup attempted metadata after cert failure"
}

test_commit_renew_failures() {
    local output id before next_id next_account before_next_account live fixture index
    local -a ids=()
    reset_system
    plant_lego
    for index in 0 1; do
        fixture="commit-renew-${index}"
        make_cert commit-renew.example 40 "$fixture"
        export MOCK_LEGO_CERT="${FIXTURES}/${fixture}/cert.pem"
        export MOCK_LEGO_KEY="${FIXTURES}/${fixture}/key.pem"
        output="$(run_tls issue --domain commit-renew.example --challenge http-01 --email ops@example.com)"
        ids+=("$(imported_id "$output")")
    done
    [[ "${ids[0]}" != "${ids[1]}" ]] || fail "same domain was assigned the same record ID"
    for index in 0 1; do
        fixture="${FIXTURES}/commit-renew-${index}/cert.pem"
        cmp -s -- "$fixture" "${TLS_TEST_STATE}/account/certificates/${ids[index]}.crt" \
            || fail "same-domain issue overwrote the account certificate for ${ids[index]}"
        cmp -s -- "$fixture" "${TLS_TEST_STATE}/live/${ids[index]}/fullchain.pem" \
            || fail "same-domain issue installed the wrong certificate for ${ids[index]}"
    done
    mapfile -t ids < <(printf '%s\n' "${ids[@]}" | sort)
    id="${ids[0]}" next_id="${ids[1]}"
    before="$(tls_test_record_state "$id")"
    next_account="${TLS_TEST_STATE}/account/certificates/${next_id}.crt"
    before_next_account="$(sha256sum -- "$next_account")"
    make_cert commit-renew.example 40 commit-renew-new
    export MOCK_LEGO_CERT="${FIXTURES}/commit-renew-new/cert.pem"
    export MOCK_LEGO_KEY="${FIXTURES}/commit-renew-new/key.pem"
    printf '%s\n' "${SYSTEM_ROOT}/var/lib/vpsctl/security/tls/certs/${id}/metadata" >"${SYSTEM_ROOT}/run/tls-write-fail"
    assert_status 20 "renew caller preserves original write failure" run_tls_renew_one "$id"
    [[ "$(tls_test_record_state "$id")" == "$before" ]] || fail "renew caller did not restore record"
    assert_status 30 "renew command preserves failure aggregation" run_tls renew --id "$id" --force
    [[ "$(tls_test_record_state "$id")" == "$before" ]] || fail "renew command did not restore record"
    [[ "$(sha256sum -- "$next_account")" == "$before_next_account" ]] || fail "renew changed another record with the same domain"
    assert_status 30 "renew-all aggregates failure and continues" run_tls renew --all --force
    [[ "$(tls_test_record_state "$id")" == "$before" ]] || fail "renew-all did not restore failed record"
    assert_contains "$TLS_TEST_OUTPUT" "已续期证书 $next_id" "renew-all continues after failed commit"
    cmp -s -- "$MOCK_LEGO_CERT" "${SYSTEM_ROOT}/var/lib/vpsctl/security/tls/live/${next_id}/fullchain.pem" \
        || fail "renew-all did not update next cert"
    printf 'fullchain.pem\n' >"${SYSTEM_ROOT}/run/tls-restore-copy-fail"
    assert_status 30 "renew caller propagates incomplete restoration" run_tls_renew_one "$id"
    live="${SYSTEM_ROOT}/var/lib/vpsctl/security/tls/live/${id}"
    assert_contains "$TLS_TEST_OUTPUT" "恢复证书文件失败：$live/fullchain.pem" "renew exposes restore diagnostic"
    unset MOCK_LEGO_CERT MOCK_LEGO_KEY
}

test_status_days_cache() {
    local output baseline expected id checks baseline_checks
    reset_system
    make_cert cache-fresh.example 40
    make_cert cache-soon.example 2
    output="$(run_tls import --name fresh --cert-file "${FIXTURES}/cache-fresh.example/cert.pem" \
        --key-file "${FIXTURES}/cache-fresh.example/key.pem")"
    id="$(imported_id "$output")"
    run_tls import --name soon --cert-file "${FIXTURES}/cache-soon.example/cert.pem" \
        --key-file "${FIXTURES}/cache-soon.example/key.pem" >/dev/null
    : >"$MOCK_LOG"
    baseline="$(run_tls list --json)"
    baseline_checks="$(grep -c '^openssl .* -checkend ' "$MOCK_LOG" || true)"
    [[ "$baseline_checks" -gt 0 ]] || fail "list json did not calculate certificate days"
    expected='{"schema_version":1,"lego_installed":false,"lego_version":null,"timer":{"supported":true,"enabled":false,"active":false},"counts":{"total":2,"imported":2,"acme":0,"expiring_soon":1},"certificates":'
    expected+="${baseline#*\"certificates\":}"
    : >"$MOCK_LOG"
    output="$(run_tls status --json)"
    [[ "$output" == "$expected" ]] || fail "cached status changed JSON fields, counts, or certificate order: $output"
    checks="$(grep -c '^openssl .* -checkend ' "$MOCK_LOG" || true)"
    [[ "$checks" == "$baseline_checks" ]] || fail "status JSON repeated certificate day calculations: $checks vs $baseline_checks"
    : >"$MOCK_LOG"
    run_tls status >/dev/null
    checks="$(grep -c '^openssl .* -checkend ' "$MOCK_LOG" || true)"
    [[ "$checks" == "$baseline_checks" ]] || fail "human status changed certificate day calculations"
    : >"$MOCK_LOG"
    output="$(run_tls show --json --id "$id")"
    assert_not_contains "$output" '"days_remaining":null' "independent show still calculates days"
    checks="$(grep -Fc "openssl x509 -in ${SYSTEM_ROOT}/var/lib/vpsctl/security/tls/live/${id}/fullchain.pem -noout -checkend 0" "$MOCK_LOG" || true)"
    [[ "$checks" == 1 ]] || fail "independent show did not calculate certificate days once"

    : >"$MOCK_LOG"
    baseline="$(run_tls_with_mock_days list --json)"
    assert_contains "$baseline" '"days_remaining":null,"expiring_soon":false' "empty days stay null"
    checks="$(grep -c '^mock-days ' "$MOCK_LOG" || true)"
    [[ "$checks" == 2 ]] || fail "independent list skipped empty day calculations"
    expected='{"schema_version":1,"lego_installed":false,"lego_version":null,"timer":{"supported":true,"enabled":false,"active":false},"counts":{"total":2,"imported":2,"acme":0,"expiring_soon":0},"certificates":'
    expected+="${baseline#*\"certificates\":}"
    : >"$MOCK_LOG"
    output="$(run_tls_with_mock_days status --json)"
    [[ "$output" == "$expected" ]] || fail "cached empty days changed status JSON: $output"
    checks="$(grep -c '^mock-days ' "$MOCK_LOG" || true)"
    [[ "$checks" == 2 ]] || fail "status recalculated cached empty days: $checks calls"
    : >"$MOCK_LOG"
    output="$(run_tls_with_mock_days show --json --id "$id")"
    assert_contains "$output" '"days_remaining":null,"expiring_soon":false' "independent show handles empty days"
    checks="$(grep -c '^mock-days ' "$MOCK_LOG" || true)"
    [[ "$checks" == 1 ]] || fail "independent show skipped empty day calculation"
    : >"$MOCK_LOG"
    output="$(TLS_TEST_DAYS_RESULT=0 run_tls_with_mock_days status --json)"
    assert_contains "$output" '"expiring_soon":2' "zero days count as expiring"
    assert_contains "$output" '"days_remaining":0,"expiring_soon":true' "cached zero days remain numeric"
    assert_not_contains "$output" '"days_remaining":null' "zero days are not empty values"
    checks="$(grep -c '^mock-days ' "$MOCK_LOG" || true)"
    [[ "$checks" == 2 ]] || fail "status recalculated cached zero days: $checks calls"
}

test_validation_failures() {
    local output id before
    local leaf="${FIXTURES}/a.example/cert.pem" leaf_key="${FIXTURES}/a.example/key.pem"
    local other="${FIXTURES}/b.example/cert.pem" other_key="${FIXTURES}/b.example/key.pem"
    local chain="${FIXTURES}/chain.pem" mixed="${FIXTURES}/mixed.pem"
    local -a archived=()
    reset_system
    make_expired_cert
    assert_status 10 "expired cert rejected" run_tls import --name expired \
        --cert-file "${FIXTURES}/expired.example/cert.pem" \
        --key-file "${FIXTURES}/expired.example/key.pem"

    make_cert a.example
    make_cert b.example
    assert_status 10 "mismatched key rejected" run_tls import --name mismatch \
        --cert-file "$leaf" --key-file "$other_key"

    openssl genrsa -aes128 -passout pass:secret -out "${FIXTURES}/enc.key" 2048 >/dev/null 2>&1 \
        || fail "encrypted key fixture"
    assert_status 10 "encrypted key rejected" run_tls import --name enc \
        --cert-file "$leaf" --key-file "${FIXTURES}/enc.key"

    cat -- "$leaf" "$other" >"$chain"
    output="$(run_tls import --name chain --cert-file "$chain" --key-file "$leaf_key")"
    id="$(imported_id "$output")"
    archived=("${TLS_TEST_STATE}/certs/${id}/archive/"*/fullchain.pem)
    [[ "${#archived[@]}" == 1 ]] || fail "import created multiple archive chains"
    cmp -s -- "$chain" "${TLS_TEST_STATE}/live/${id}/fullchain.pem" || fail "live fullchain lost PEM blocks"
    cmp -s -- "$chain" "${archived[0]}" || fail "archived fullchain lost PEM blocks"

    cat -- "$other" "$other_key" >"$mixed"
    before="$(tls_test_material_tree)"
    : >"$MOCK_LOG"
    assert_status 10 "import rejects a private key in the certificate file" run_tls import --name mixed \
        --cert-file "$mixed" --key-file "$other_key"
    assert_status 10 "replace rejects a private key in the certificate file" run_tls replace --id "$id" \
        --cert-file "$mixed" --key-file "$other_key"
    assert_status 10 "replace rejects a private key in the chain file" run_tls replace --id "$id" \
        --cert-file "$other" --key-file "$other_key" --chain-file "$mixed"
    [[ "$(tls_test_material_tree)" == "$before" ]] || fail "rejected certificate material changed live, archive, or backup files"
    assert_not_contains "$(<"$MOCK_LOG")" 'tls-write ' "rejected certificate material prevented record writes"
}

test_dry_run_does_not_write() {
    local leftover
    reset_system
    make_cert dry.example
    run_tls --dry-run import --name dry \
        --cert-file "${FIXTURES}/dry.example/cert.pem" \
        --key-file "${FIXTURES}/dry.example/key.pem"
    leftover="$(find "${SYSTEM_ROOT}/var/lib/vpsctl/security/tls/live" -type f 2>/dev/null || true)"
    [[ -z "$leftover" ]] || fail "dry-run import wrote live files"
}

test_drift_rejects_writes() {
    local output id live
    reset_system
    make_cert drift.example
    output="$(run_tls import --name drift --cert-file "${FIXTURES}/drift.example/cert.pem" \
        --key-file "${FIXTURES}/drift.example/key.pem")"
    id="$(imported_id "$output")"
    live="${SYSTEM_ROOT}/var/lib/vpsctl/security/tls/live/${id}/fullchain.pem"
    make_cert other.example
    cp -- "${FIXTURES}/other.example/cert.pem" "$live"
    assert_status 30 "drift blocks replace" run_tls replace --id "$id" \
        --cert-file "${FIXTURES}/other.example/cert.pem" \
        --key-file "${FIXTURES}/other.example/key.pem"
    assert_contains "$TLS_TEST_OUTPUT" "状态为 drift" "drift diagnostic"
}

test_issue_renew_and_timer() {
    local output id live_cert live_key before calls
    local legacy="${FIXTURES}/acme-legacy.pem" proxy_unit=vpsctl-proxy-sing-box.service
    reset_system
    make_cert acme.example
    make_cert acme.example 40 acme-renewed
    plant_lego
    export MOCK_LEGO_CERT="${FIXTURES}/acme.example/cert.pem"
    export MOCK_LEGO_KEY="${FIXTURES}/acme.example/key.pem"
    cat -- "$MOCK_LEGO_CERT" "$MOCK_LEGO_KEY" >"$legacy"
    mkdir -p -- "${SYSTEM_ROOT}/run/mock-systemd"
    : >"${SYSTEM_ROOT}/run/mock-systemd/${proxy_unit}"
    output="$(MOCK_LEGO_LEGACY_PEM="$legacy" run_tls issue --domain acme.example --challenge http-01 \
        --email ops@example.com --reload proxy)"
    id="$(imported_id "$output")"
    [[ -n "$id" ]] || fail "issue did not print id"
    live_cert="${TLS_TEST_STATE}/live/${id}/fullchain.pem"
    live_key="${TLS_TEST_STATE}/live/${id}/privkey.pem"
    assert_file "$live_cert" "issued live cert"
    assert_file "$live_key" "issued live key"
    cmp -s -- "$MOCK_LEGO_CERT" "$live_cert" || fail "issue used the legacy combined .pem file"
    cmp -s -- "$MOCK_LEGO_KEY" "$live_key" || fail "issue did not install the separate .key file"
    assert_file "${SYSTEM_ROOT}/etc/systemd/system/vpsctl-tls-renew.timer" "timer unit written"
    assert_contains "$(<"${SYSTEM_ROOT}/etc/systemd/system/vpsctl-tls-renew.timer")" "Managed by vpsctl security tls" "timer marker"
    [[ -e "${SYSTEM_ROOT}/run/tls-timer-enabled" ]] || fail "issue did not enable timer"

    cp -- "$legacy" "${TLS_TEST_STATE}/account/certificates/${id}.pem"
    cat -- "${FIXTURES}/acme-renewed/cert.pem" "$MOCK_LEGO_CERT" >"${FIXTURES}/acme-renewed/fullchain.pem"
    export MOCK_LEGO_CERT="${FIXTURES}/acme-renewed/fullchain.pem"
    export MOCK_LEGO_KEY="${FIXTURES}/acme-renewed/key.pem"
    : >"$MOCK_LOG"
    run_tls renew --id "$id"
    calls="$(<"$MOCK_LOG")"
    assert_contains "$calls" '--renew-days 30' "ordinary renewal passed the 30-day window"
    assert_not_contains "$calls" '--renew-force' "ordinary renewal left force off"
    assert_contains "$calls" "systemctl try-reload-or-restart $proxy_unit" "changed renewal reloaded proxy"
    cmp -s -- "$MOCK_LEGO_CERT" "$live_cert" || fail "renew did not install the new .crt in the presence of a legacy .pem"
    cmp -s -- "$MOCK_LEGO_KEY" "$live_key" || fail "renew did not install the new .key"

    : >"$MOCK_LOG"
    output="$(run_tls renew --id "$id" 2>&1)"
    assert_contains "$output" "跳过续期" "fresh cert skipped"
    assert_no_lego "fresh certificate invoked lego"

    before="$(tls_test_material_tree)"
    : >"$MOCK_LOG"
    run_tls renew --id "$id" --force
    calls="$(<"$MOCK_LOG")"
    assert_contains "$calls" '--renew-force' "forced renewal called lego despite a fresh certificate"
    assert_not_contains "$calls" 'tls-write ' "identical material required no record writes"
    assert_not_contains "$calls" 'systemctl try-reload-or-restart' "identical material required no proxy reload"
    assert_not_contains "$calls" 'systemctl restart' "identical material required no proxy restart"
    [[ "$(tls_test_material_tree)" == "$before" ]] || fail "identical material changed live, archive, or backup files"
    output="$(run_tls show --json --id "$id")"
    assert_contains "$output" '"source":"acme"' "forced renew keeps acme source"

    : >"${SYSTEM_ROOT}/run/port80"
    assert_status 3 "http-01 busy port" run_tls issue --domain busy.example --challenge http-01 --email ops@example.com
    rm -f -- "${SYSTEM_ROOT}/run/port80"

    run_tls timer disable
    [[ ! -e "${SYSTEM_ROOT}/run/tls-timer-enabled" ]] || fail "timer disable left enabled"
    run_tls timer enable
    [[ -e "${SYSTEM_ROOT}/run/tls-timer-enabled" ]] || fail "timer enable failed"
    unset MOCK_LEGO_CERT MOCK_LEGO_KEY
}

test_lego_output_validation() {
    local output id before bad_output cert link issue_status
    local mixed="${FIXTURES}/acme-mixed.pem"
    local -a issue_args=(issue --domain acme-invalid.example --challenge http-01 --email ops@example.com)
    reset_system
    make_cert acme-invalid.example 40
    plant_lego
    export MOCK_LEGO_CERT="${FIXTURES}/acme-invalid.example/cert.pem"
    export MOCK_LEGO_KEY="${FIXTURES}/acme-invalid.example/key.pem"
    cat -- "$MOCK_LEGO_CERT" "$MOCK_LEGO_KEY" >"$mixed"

    output="$(run_tls "${issue_args[@]}")"
    id="$(imported_id "$output")"
    before="$(tls_test_material_tree)"
    : >"$MOCK_LOG"
    for bad_output in combined crt key; do
        if [[ "$bad_output" == combined ]]; then
            cert="$mixed" link="" issue_status=10
        else
            cert="$MOCK_LEGO_CERT" link="$bad_output" issue_status=20
        fi
        MOCK_LEGO_CERT="$cert" MOCK_LEGO_SYMLINK="$link" \
            assert_status "$issue_status" "issue rejects invalid lego $bad_output output" run_tls "${issue_args[@]}"
        MOCK_LEGO_CERT="$cert" MOCK_LEGO_SYMLINK="$link" \
            assert_status 30 "renew rejects invalid lego $bad_output output" run_tls renew --id "$id" --force
        [[ "$(tls_test_material_tree)" == "$before" ]] || fail "invalid lego $bad_output changed live, archive, or backup files"
    done
    assert_not_contains "$(<"$MOCK_LOG")" 'tls-write ' "invalid lego output prevented record writes"
    unset MOCK_LEGO_CERT MOCK_LEGO_KEY
}

test_timer_disable_failures_and_idempotence() {
    reset_system
    run_tls timer enable
    : >"${SYSTEM_ROOT}/run/tls-disable-fail"
    assert_status 20 "timer disable failure propagates" run_tls timer disable
    assert_not_contains "$TLS_TEST_OUTPUT" "已停用" "failed timer disable has no success message"
    assert_file "${SYSTEM_ROOT}/run/tls-timer-active" "failed disable kept timer active"
    : >"${SYSTEM_ROOT}/run/tls-query-fail"
    : >"$MOCK_LOG"
    assert_status 20 "timer query failure is not absence" run_tls timer disable
    assert_not_contains "$TLS_TEST_OUTPUT" "已停用" "failed timer query has no success message"
    assert_not_contains "$(<"$MOCK_LOG")" "systemctl disable" "query failure prevented disable"
    : >"$MOCK_LOG"
    assert_status 0 "timer disable dry-run skips failed queries" run_tls --dry-run timer disable
    [[ ! -s "$MOCK_LOG" ]] || fail "timer disable dry-run invoked systemctl"
    assert_file "${SYSTEM_ROOT}/run/tls-timer-active" "dry-run kept timer active"
    rm -f -- "${SYSTEM_ROOT}/run/tls-query-fail" "${SYSTEM_ROOT}/run/tls-disable-fail"
    run_tls timer disable
    : >"${SYSTEM_ROOT}/run/tls-disable-fail"
    : >"$MOCK_LOG"
    assert_status 0 "already disabled inactive timer is idempotent" run_tls timer disable
    assert_not_contains "$(<"$MOCK_LOG")" "systemctl disable" "disabled inactive timer needs no disable"
    run_tls timer enable
    rm -f -- "${SYSTEM_ROOT}/run/tls-timer-enabled"
    assert_status 20 "disabled active timer still needs stop" run_tls timer disable
    assert_file "${SYSTEM_ROOT}/run/tls-timer-active" "failed stop kept disabled timer active"
    reset_system
    : >"${SYSTEM_ROOT}/run/tls-disable-fail"
    assert_status 0 "known absent timer is idempotent" run_tls timer disable
    assert_not_contains "$(<"$MOCK_LOG")" "systemctl disable" "absent timer needs no disable"
    : >"${SYSTEM_ROOT}/run/tls-query-empty"
    assert_status 20 "empty query output is not known absence" run_tls timer disable
}

test_dns_credentials_and_secrets() {
    local output id cred cred_mode
    reset_system
    make_cert dns.example 40
    plant_lego
    export MOCK_LEGO_CERT="${FIXTURES}/dns.example/cert.pem"
    export MOCK_LEGO_KEY="${FIXTURES}/dns.example/key.pem"
    cred="${FIXTURES}/cf.env"
    printf 'CF_DNS_API_TOKEN=super-secret-token\nUNKNOWN=1\n' >"$cred"
    assert_status 10 "unknown credential key" run_tls issue --domain dns.example --challenge dns-01 \
        --dns-provider cloudflare --dns-credential-file "$cred" --email ops@example.com
    printf 'CF_DNS_API_TOKEN=super-secret-token\n' >"$cred"
    output="$(run_tls issue --domain dns.example --challenge dns-01 --dns-provider cloudflare --dns-credential-file "$cred" --email ops@example.com)"
    id="$(imported_id "$output")"
    assert_not_contains "$output" "super-secret-token" "issue output leaked token"
    cred_mode="$(stat -c '%a' "${SYSTEM_ROOT}/var/lib/vpsctl/security/tls/credentials/${id}.env")"
    [[ "$cred_mode" == 600 ]] || fail "credential file mode is not 0600"
    unset MOCK_LEGO_CERT MOCK_LEGO_KEY
}

test_dnspod_credentials_migration() {
    local output id saved_cred
    local legacy="${FIXTURES}/dnspod-legacy.env" current="${FIXTURES}/dnspod-current.env"
    local old_key=fixture-legacy-token first_key=fixture-first-key next_key=fixture-updated-key
    local -a issue_args=(issue --domain dnspod.example --challenge dns-01 --dns-provider dnspod --email ops@example.com)
    reset_system
    make_cert dnspod.example 40
    plant_lego
    export MOCK_LEGO_CERT="${FIXTURES}/dnspod.example/cert.pem"
    export MOCK_LEGO_KEY="${FIXTURES}/dnspod.example/key.pem"
    printf 'DNSPOD_API_KEY=%s\n' "$old_key" >"$legacy"
    assert_status 10 "legacy DNSPod credentials cannot issue" run_tls "${issue_args[@]}" --dns-credential-file "$legacy"
    assert_no_lego "legacy DNSPod issue reached lego"
    assert_contains "$TLS_TEST_OUTPUT" 'DNSPOD_API_KEY' "legacy issue identifies the old key name"
    assert_contains "$TLS_TEST_OUTPUT" 'TENCENTCLOUD_SECRET_ID' "legacy issue names the Tencent Cloud ID"
    assert_contains "$TLS_TEST_OUTPUT" 'TENCENTCLOUD_SECRET_KEY' "legacy issue names the Tencent Cloud key"
    assert_not_contains "$TLS_TEST_OUTPUT" "$old_key" "legacy issue diagnostic omitted the token value"

    printf 'TENCENTCLOUD_SECRET_ID=fixture-first-id\nTENCENTCLOUD_SECRET_KEY=%s\n' "$first_key" >"$current"
    output="$(MOCK_LEGO_DNS_ID=fixture-first-id MOCK_LEGO_DNS_KEY="$first_key" \
        run_tls "${issue_args[@]}" --dns-credential-file "$current")"
    id="$(imported_id "$output")"
    assert_not_contains "$output" "$first_key" "DNSPod issue output omitted the key value"
    assert_contains "$(<"$MOCK_LOG")" '--dns tencentcloud' "DNSPod uses lego Tencent Cloud provider"
    saved_cred="${TLS_TEST_STATE}/credentials/${id}.env"
    assert_file "$saved_cred" "DNSPod issue saved credentials"
    cp -- "$legacy" "$saved_cred"
    : >"$MOCK_LOG"
    assert_status 30 "existing legacy DNSPod credentials cannot renew" run_tls renew --id "$id" --force
    assert_no_lego "legacy DNSPod renew reached lego"
    assert_contains "$TLS_TEST_OUTPUT" 'DNSPOD_API_KEY' "legacy renewal identifies the old key name"
    assert_contains "$TLS_TEST_OUTPUT" "credentials --id $id" "legacy renewal explains how to update the record"
    assert_not_contains "$TLS_TEST_OUTPUT" "$old_key" "legacy renewal diagnostic omitted the token value"

    printf 'TENCENTCLOUD_SECRET_ID=fixture-next-id\nTENCENTCLOUD_SECRET_KEY=%s\n' "$next_key" >"$current"
    assert_status 0 "credentials command updates existing DNSPod record" run_tls credentials --id "$id" --dns-credential-file "$current"
    assert_not_contains "$(<"$saved_cred")" 'DNSPOD_API_KEY' "credentials update removes the legacy key"
    [[ "$(stat -c '%a' -- "$saved_cred")" == 600 ]] || fail "updated credentials mode is not 0600"
    MOCK_LEGO_DNS_ID=fixture-next-id MOCK_LEGO_DNS_KEY="$next_key" \
        assert_status 0 "renew uses updated DNSPod credentials" run_tls renew --id "$id" --force
    assert_contains "$(<"$MOCK_LOG")" '--dns tencentcloud' "DNSPod renew uses lego Tencent Cloud provider"
    assert_not_contains "$TLS_TEST_OUTPUT" "$next_key" "updated credential value omitted from renew output"
    unset MOCK_LEGO_CERT MOCK_LEGO_KEY
}

test_uninstall_keeps_backups() {
    local output id timer="${SYSTEM_ROOT}/etc/systemd/system/vpsctl-tls-renew.timer"
    reset_system
    make_cert keep.example
    output="$(run_tls import --name keep --cert-file "${FIXTURES}/keep.example/cert.pem" \
        --key-file "${FIXTURES}/keep.example/key.pem")"
    id="$(imported_id "$output")"
    run_tls timer enable
    VPSCTL_ASSUME_YES=0 assert_status 3 "uninstall requires noninteractive authorization" run_tls uninstall
    assert_status 2 "yes rejects wrong uninstall token" run_tls --yes uninstall --confirm-uninstall WRONG
    assert_status 2 "yes rejects missing uninstall token" run_tls --yes uninstall --confirm-uninstall
    assert_status 2 "yes rejects empty uninstall token" run_tls --yes uninstall --confirm-uninstall ''
    assert_status 2 "yes cannot authorize purge" run_tls --yes uninstall --purge
    assert_status 2 "purge confirmation still needs uninstall token" run_tls --yes uninstall --purge --confirm-purge
    assert_status 2 "purge token still needs purge confirmation" run_tls --yes uninstall --purge --confirm-uninstall REMOVE-VPSCTL-TLS
    assert_file "$timer" "rejected uninstall kept timer"
    assert_file "${SYSTEM_ROOT}/run/tls-timer-active" "rejected uninstall kept timer running"
    assert_file "${SYSTEM_ROOT}/var/lib/vpsctl/security/tls/live/${id}/fullchain.pem" "rejected purge kept cert"
    VPSCTL_ASSUME_YES=0 assert_status 0 "plain uninstall dry-run needs no confirmation" run_tls --dry-run uninstall
    assert_file "$timer" "dry-run kept timer"
    VPSCTL_ASSUME_YES=0 run_tls --yes uninstall
    [[ ! -e "$timer" ]] || fail "yes uninstall retained timer"
    assert_file "${SYSTEM_ROOT}/var/lib/vpsctl/security/tls/live/${id}/fullchain.pem" "yes uninstall kept cert"
    run_tls timer enable
    VPSCTL_ASSUME_YES=0 run_tls uninstall --confirm-uninstall REMOVE-VPSCTL-TLS
    [[ ! -e "$timer" ]] || fail "legacy uninstall retained timer"
    assert_file "${SYSTEM_ROOT}/var/lib/vpsctl/security/tls/live/${id}/fullchain.pem" "plain uninstall kept cert"
    VPSCTL_ASSUME_YES=0 run_tls uninstall --purge --confirm-uninstall REMOVE-VPSCTL-TLS --confirm-purge
    [[ ! -e "${SYSTEM_ROOT}/var/lib/vpsctl/security/tls/live/${id}/fullchain.pem" ]] || fail "purge left live cert"
    [[ -d "${SYSTEM_ROOT}/var/lib/vpsctl/backups/security/tls" ]] || fail "purge removed backups"
}

test_uninstall_failures_and_order() {
    local output id live_cert fault target
    local timer="${SYSTEM_ROOT}/etc/systemd/system/vpsctl-tls-renew.timer"
    local service="${SYSTEM_ROOT}/etc/systemd/system/vpsctl-tls-renew.service"
    local -a purge_args=(uninstall --purge --confirm-uninstall REMOVE-VPSCTL-TLS --confirm-purge) events=()
    reset_system
    make_cert uninstall-failure.example
    output="$(run_tls import --name failure --cert-file "${FIXTURES}/uninstall-failure.example/cert.pem" \
        --key-file "${FIXTURES}/uninstall-failure.example/key.pem")"
    id="$(imported_id "$output")"
    live_cert="${SYSTEM_ROOT}/var/lib/vpsctl/security/tls/live/${id}/fullchain.pem"
    run_tls timer enable
    : >"${SYSTEM_ROOT}/run/tls-query-fail"
    : >"$MOCK_LOG"
    assert_status 0 "purge dry-run skips failed queries" run_tls --dry-run "${purge_args[@]}"
    [[ ! -s "$MOCK_LOG" ]] || fail "purge dry-run invoked systemctl"
    assert_file "$timer" "purge dry-run kept timer"
    assert_file "$live_cert" "purge dry-run kept certificate"
    rm -f -- "${SYSTEM_ROOT}/run/tls-query-fail"
    for fault in tls-disable-fail tls-query-fail; do
        : >"${SYSTEM_ROOT}/run/${fault}"
        : >"$MOCK_LOG"
        assert_status 20 "uninstall propagates $fault" run_tls "${purge_args[@]}"
        assert_not_contains "$TLS_TEST_OUTPUT" "已卸载" "failed uninstall has no success message"
        assert_file "$timer" "failed uninstall kept timer unit"
        assert_file "$service" "failed uninstall kept service unit"
        assert_file "${SYSTEM_ROOT}/run/tls-timer-active" "failed uninstall kept timer running"
        assert_file "$live_cert" "failed timer removal blocked purge"
        assert_not_contains "$(<"$MOCK_LOG")" "rm $timer" "failed disable prevented unit deletion"
        assert_not_contains "$(<"$MOCK_LOG")" "systemctl daemon-reload" "failed disable prevented reload"
        rm -f -- "${SYSTEM_ROOT}/run/${fault}"
    done
    for target in "$timer" "$service"; do
        run_tls timer enable
        printf '%s\n' "$target" >"${SYSTEM_ROOT}/run/tls-remove-fail"
        : >"$MOCK_LOG"
        assert_status 30 "unit removal failure reports partial completion" run_tls "${purge_args[@]}"
        assert_not_contains "$TLS_TEST_OUTPUT" "已卸载" "partial uninstall has no success message"
        assert_file "$target" "failed unit deletion kept its file"
        assert_file "$live_cert" "failed unit deletion blocked purge"
        [[ ! -e "${SYSTEM_ROOT}/run/tls-timer-enabled" && ! -e "${SYSTEM_ROOT}/run/tls-timer-active" ]] || fail "unit deletion began before stop and disable"
        assert_not_contains "$(<"$MOCK_LOG")" "systemctl daemon-reload" "failed unit deletion prevented reload"
        if [[ "$target" == "$timer" ]]; then
            assert_file "$service" "first failed deletion kept second unit"
        else
            [[ ! -e "$timer" ]] || fail "partial service deletion failure retained timer unit"
        fi
        rm -f -- "${SYSTEM_ROOT}/run/tls-remove-fail"
    done
    run_tls timer enable
    : >"${SYSTEM_ROOT}/run/tls-reload-fail"
    : >"$MOCK_LOG"
    assert_status 30 "reload failure after unit deletion is partial completion" run_tls "${purge_args[@]}"
    assert_not_contains "$TLS_TEST_OUTPUT" "已卸载" "failed reload has no success message"
    [[ ! -e "$timer" && ! -e "$service" ]] || fail "reload ran before managed unit deletion"
    assert_file "$live_cert" "failed reload blocked purge"
    mapfile -t events < <(grep -E '^systemctl disable|^rm |^systemctl daemon-reload' "$MOCK_LOG")
    [[ "${events[*]}" == $'systemctl disable --now vpsctl-tls-renew.timer\n'"rm $timer"$'\n'"rm $service"$'\nsystemctl daemon-reload' ]] || fail "uninstall operation order changed: ${events[*]}"
    assert_status 20 "reload failure with nothing changed is external failure" run_tls "${purge_args[@]}"
    assert_file "$live_cert" "idempotent uninstall reload failure blocked purge"
    rm -f -- "${SYSTEM_ROOT}/run/tls-reload-fail"
    assert_status 0 "uninstall of known absent timer succeeds" run_tls "${purge_args[@]}"
    [[ ! -e "$live_cert" ]] || fail "successful timer removal did not allow purge"
}

test_uninstall_no_systemd_and_managed_protection() {
    local timer="${SYSTEM_ROOT}/etc/systemd/system/vpsctl-tls-renew.timer"
    local service="${SYSTEM_ROOT}/etc/systemd/system/vpsctl-tls-renew.service"
    reset_system
    run_tls timer enable
    printf '%s\n' "$timer" >"${SYSTEM_ROOT}/run/tls-remove-fail"
    : >"$MOCK_LOG"
    VPSCTL_ENV_INIT=openrc assert_status 20 "first deletion failure without systemd is external failure" run_tls uninstall
    assert_file "$timer" "failed non-systemd deletion kept timer"
    assert_file "$service" "failed non-systemd deletion kept service"
    assert_not_contains "$(<"$MOCK_LOG")" "systemctl" "non-systemd uninstall skipped systemctl"
    rm -f -- "${SYSTEM_ROOT}/run/tls-remove-fail"
    : >"$MOCK_LOG"
    VPSCTL_ENV_INIT=openrc assert_status 0 "non-systemd uninstall removes managed units" run_tls uninstall
    [[ ! -e "$timer" && ! -e "$service" ]] || fail "non-systemd uninstall retained managed units"
    assert_not_contains "$(<"$MOCK_LOG")" "systemctl" "non-systemd removal skipped systemctl"
    printf 'Unmanaged timer\n' >"$timer"
    ln -s -- "${FIXTURES}/missing.service" "$service"
    : >"$MOCK_LOG"
    VPSCTL_ENV_INIT=openrc assert_status 0 "uninstall preserves unmanaged files and links" run_tls uninstall
    [[ "$(<"$timer")" == 'Unmanaged timer' && -L "$service" ]] || fail "uninstall removed unmanaged file or broken symlink"
    [[ ! -s "$MOCK_LOG" ]] || fail "unmanaged non-systemd uninstall performed removal"
}

test_uninstall_menu_confirmation() {
    local command output id confirmations status=0 timer="${SYSTEM_ROOT}/etc/systemd/system/vpsctl-tls-renew.timer"
    command -v script >/dev/null 2>&1 || fail "uninstall menu tests require util-linux script"
    reset_system
    output="$(run_tls import --name menu --cert-file "${FIXTURES}/keep.example/cert.pem" \
        --key-file "${FIXTURES}/keep.example/key.pem")"
    id="$(imported_id "$output")"
    run_tls timer enable
    printf -v command 'env VPSCTL_ASSUME_YES=0 VPSCTL_NON_INTERACTIVE=0 bash %q --no-color' "$TEST_ROOT/commands/security/tls.sh"
    output="$(printf '12\n1\nn\n13\n' | script -q -e -c "$command" /dev/null 2>&1)" || status=$?
    [[ "$status" == 1 ]] || fail "cancel timer uninstall expected 1, got $status: $output"
    assert_file "$timer" "cancelled menu uninstall kept timer"
    assert_file "${SYSTEM_ROOT}/run/tls-timer-active" "cancelled menu uninstall kept timer running"
    status=0
    output="$(printf '12\n1\ny\n13\n' | script -q -e -c "$command" /dev/null 2>&1)" || status=$?
    [[ "$status" == 0 ]] || fail "menu timer uninstall failed with $status: $output"
    confirmations="$(grep -Fo '输入 y 确认' <<<"$output" | grep -c . || true)"
    [[ "$confirmations" == 1 ]] || fail "menu timer uninstall did not ask exactly once: $output"
    assert_not_contains "$output" '请输入 REMOVE-VPSCTL-TLS' "ordinary uninstall no longer requests a token"
    [[ ! -e "$timer" ]] || fail "menu uninstall retained timer"
    assert_file "${SYSTEM_ROOT}/var/lib/vpsctl/security/tls/live/${id}/fullchain.pem" "menu timer uninstall kept cert"
    run_tls timer enable
    output="$(printf '12\n2\nn\n13\n' | script -q -e -c "$command" /dev/null 2>&1)" || status=$?
    [[ "$status" == 0 ]] || fail "cancel purge menu failed with $status: $output"
    assert_file "$timer" "cancelled purge kept timer"
    assert_file "${SYSTEM_ROOT}/var/lib/vpsctl/security/tls/live/${id}/fullchain.pem" "cancelled purge kept cert"
    output="$(printf '12\n2\nREMOVE-VPSCTL-TLS\n13\n' | script -q -e -c "$command" /dev/null 2>&1)" || status=$?
    [[ "$status" == 0 ]] || fail "menu purge failed with $status: $output"
    confirmations="$(grep -Fo '请输入 REMOVE-VPSCTL-TLS' <<<"$output" | grep -c . || true)"
    [[ "$confirmations" == 1 ]] || fail "menu purge did not ask exactly once: $output"
    assert_contains "$output" '卸载续期 timer 和 lego，清除证书、私钥、ACME 账户及 DNS 凭证（保留备份）' "purge confirmation covers removal scope"
    [[ ! -e "$timer" && ! -e "${SYSTEM_ROOT}/var/lib/vpsctl/security/tls/live/${id}/fullchain.pem" ]] || fail "menu purge retained timer or cert"
    [[ -d "${SYSTEM_ROOT}/var/lib/vpsctl/backups/security/tls" ]] || fail "menu purge removed backups"
}

test_help_and_status
test_import_replace_delete
test_commit_backup_and_restore
test_commit_restore_failure
test_commit_first_write_failures
test_commit_renew_failures
test_status_days_cache
test_validation_failures
test_dry_run_does_not_write
test_drift_rejects_writes
test_issue_renew_and_timer
test_lego_output_validation
test_timer_disable_failures_and_idempotence
test_dns_credentials_and_secrets
test_dnspod_credentials_migration
test_uninstall_keeps_backups
test_uninstall_failures_and_order
test_uninstall_no_systemd_and_managed_protection
test_uninstall_menu_confirmation
printf 'PASS: security tls unit tests\n'
