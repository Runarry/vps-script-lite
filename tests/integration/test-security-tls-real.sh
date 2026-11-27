#!/usr/bin/env bash
# Opt-in destructive acceptance for the dedicated host-vps-scripts machine.

set -Eeuo pipefail
IFS=$'\n\t'
umask 077

TEST_ROOT="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/../.." && pwd -P)"
readonly TEST_ROOT
readonly TLS_STATE=/var/lib/vpsctl/security/tls
readonly TLS_BACKUPS=/var/lib/vpsctl/backups/security/tls
readonly TLS_TIMER=vpsctl-tls-renew.timer
readonly TLS_SERVICE=vpsctl-tls-renew.service
readonly PRIVATE_KEY_PEM='-----BEGIN [A-Z0-9 ]*PRIVATE KEY-----'

[[ "${VPSCTL_REAL_TLS_TEST:-0}" == 1 ]] || {
    printf 'SKIP: set VPSCTL_REAL_TLS_TEST=1 on the dedicated host\n'
    exit 0
}
[[ "${EUID:-$(id -u)}" == 0 ]] || {
    printf 'FAIL: real TLS acceptance requires root\n' >&2
    exit 4
}

for tool in bash openssl sha256sum systemctl; do
    command -v "$tool" >/dev/null 2>&1 || {
        printf 'FAIL: required acceptance tool is missing: %s\n' "$tool" >&2
        exit 3
    }
done

fail() {
    printf 'FAIL: %s\n' "$1" >&2
    exit 20
}

run_tls() {
    bash "$TEST_ROOT/bin/vpsctl" --no-color --non-interactive security tls "$@"
}

timer_units_absent() {
    local unit load_state
    for unit in "$TLS_TIMER" "$TLS_SERVICE"; do
        [[ ! -e "/etc/systemd/system/$unit" && ! -L "/etc/systemd/system/$unit" ]] || return 1
        load_state="$(systemctl show --property=LoadState --value "$unit")" || return 1
        [[ "$load_state" == not-found ]] || return 1
    done
}

timer_units_absent || fail 'real TLS acceptance requires unused vpsctl-tls-renew systemd units'

temp_dir="$(mktemp -d)"
imported_id=""
staging_id=""
timer_owned=0

cleanup() {
    local status=$? cleanup_status=0 id manifest
    trap - EXIT
    trap '' HUP INT TERM
    if ((timer_owned)); then
        if ! run_tls uninstall --confirm-uninstall REMOVE-VPSCTL-TLS >/dev/null || ! timer_units_absent; then
            cleanup_status=20
        fi
    fi
    for id in "$imported_id" "$staging_id"; do
        [[ -n "$id" ]] || continue
        run_tls delete --id "$id" --confirm-delete >/dev/null || cleanup_status=20
        # Renewal and deletion retain backups. Remove only backups of this run's records.
        for manifest in "$TLS_BACKUPS"/bak-*/manifest; do
            [[ -f "$manifest" && ! -L "$manifest" && ! -L "${manifest%/*}" ]] || continue
            if grep -Fxq -- $'id\t'"$id" "$manifest"; then
                rm -rf -- "${manifest%/*}" || cleanup_status=20
            fi
        done
    done
    if [[ -n "$staging_id" ]]; then
        rm -f -- "$TLS_STATE/account/certificates/$staging_id".* || cleanup_status=20
    fi
    rm -rf -- "$temp_dir" || cleanup_status=20
    if ((cleanup_status)); then
        printf 'FAIL: could not clean up real TLS acceptance resources\n' >&2
    fi
    ((status == 0)) || exit "$status"
    ((cleanup_status == 0)) || exit "$cleanup_status"
}
trap cleanup EXIT
trap 'exit 129' HUP
trap 'exit 130' INT
trap 'exit 143' TERM

check_staging_output() {
    local step="$1" status="$2" output="$3"
    [[ ! "$output" =~ $PRIVATE_KEY_PEM ]] || fail "$step printed private key material"
    if ((status != 0)); then
        printf '%s\n' "$output" >&2
        fail "$step failed (exit $status)"
    fi
}

verify_staging_chain() {
    local id="$1" domain="$2" fullchain="$TLS_STATE/live/$1/fullchain.pem"
    local leaf="$temp_dir/leaf.pem" issuers="$temp_dir/issuers.pem" verification fingerprint archived
    [[ -f "$fullchain" && ! -L "$fullchain" ]] || fail 'staging live fullchain is missing or is a symlink'
    if grep -Eq -- "$PRIVATE_KEY_PEM" "$fullchain"; then
        fail 'staging live fullchain contains private key material'
    fi
    awk -v leaf="$leaf" -v issuers="$issuers" '
        /^-----BEGIN CERTIFICATE-----\r?$/ { count++ }
        count == 1 { print > leaf }
        count > 1 { print > issuers }
        END { if (count < 2) exit 1 }
    ' "$fullchain" || fail 'staging live fullchain did not include the leaf and an issuer certificate'
    verification="$(openssl verify -partial_chain -trusted "$issuers" -verify_hostname "$domain" \
        -purpose sslserver -show_chain "$leaf")" || fail 'staging live chain did not verify for the requested domain'
    [[ "$verification" == *'depth=1:'* ]] || fail 'staging live chain did not verify through an issuer'

    fingerprint="$(openssl x509 -in "$leaf" -outform DER | sha256sum)" || fail 'could not fingerprint staging leaf'
    fingerprint="${fingerprint%% *}"
    archived="$TLS_STATE/certs/$id/archive/$fingerprint/fullchain.pem"
    [[ -f "$archived" && ! -L "$archived" ]] || fail 'staging archive is missing or is a symlink'
    cmp -s -- "$fullchain" "$archived" || fail 'staging live and archived fullchains differ'
    printf '%s\n' "$fingerprint"
}

test_staging() {
    local domain="$VPSCTL_TLS_TEST_DOMAIN" email="$VPSCTL_TLS_TEST_EMAIL"
    local output status=0 live_chain first_fingerprint renewed_fingerprint first_hash

    # A successful issue creates the renewal units again.
    timer_owned=1
    output="$(run_tls issue --domain "$domain" --challenge http-01 --ca letsencrypt --staging --email "$email" 2>&1)" || status=$?
    if [[ "$output" =~ 已申请证书[[:space:]]+(crt-[0-9a-f]{16}) ]]; then
        staging_id="${BASH_REMATCH[1]}"
    fi
    check_staging_output 'HTTP-01 staging issue' "$status" "$output"
    [[ -n "$staging_id" ]] || fail 'staging issue did not return a certificate ID'
    systemctl is-enabled --quiet "$TLS_TIMER" || fail 'staging issue did not enable the renewal timer'

    live_chain="$TLS_STATE/live/$staging_id/fullchain.pem"
    first_fingerprint="$(verify_staging_chain "$staging_id" "$domain")"
    first_hash="$(sha256sum -- "$live_chain")"

    output="$(run_tls renew --id "$staging_id" 2>&1)" || status=$?
    check_staging_output 'ordinary staging renewal' "$status" "$output"
    [[ "$output" == *跳过续期* ]] || fail 'ordinary staging renewal did not report skipping the fresh certificate'
    [[ "$(sha256sum -- "$live_chain")" == "$first_hash" ]] || fail 'ordinary staging renewal changed the live chain'

    output="$(run_tls renew --id "$staging_id" --force 2>&1)" || status=$?
    check_staging_output 'forced staging renewal' "$status" "$output"
    renewed_fingerprint="$(verify_staging_chain "$staging_id" "$domain")"
    [[ "$renewed_fingerprint" != "$first_fingerprint" ]] || fail 'forced staging renewal did not update the leaf certificate'
}

openssl req -x509 -newkey rsa:2048 -nodes -days 2 -subj "/CN=real.example" \
    -addext "subjectAltName=DNS:real.example" \
    -keyout "$temp_dir/key.pem" -out "$temp_dir/cert.pem" >/dev/null 2>&1

output="$(run_tls import \
    --name real-example --cert-file "$temp_dir/cert.pem" --key-file "$temp_dir/key.pem")"
[[ "$output" =~ crt-[0-9a-f]{16} ]] || fail 'import did not return a certificate ID'
imported_id="${BASH_REMATCH[0]}"
[[ -f "$TLS_STATE/live/$imported_id/fullchain.pem" ]] || fail 'live fullchain missing after import'

timer_owned=1
run_tls timer enable
systemctl is-enabled --quiet "$TLS_TIMER" || fail 'timer was not enabled'

bash "$TEST_ROOT/bin/vpsctl" --no-color --yes --non-interactive security tls uninstall
timer_units_absent || fail 'ordinary uninstall retained renewal units'
timer_owned=0
[[ -f "$TLS_STATE/live/$imported_id/fullchain.pem" && -f "$TLS_STATE/live/$imported_id/privkey.pem" ]] ||
    fail 'ordinary uninstall removed certificate or private key'

missing=()
for variable in VPSCTL_TLS_TEST_DOMAIN VPSCTL_TLS_TEST_EMAIL; do
    [[ -n "${!variable:-}" ]] || missing+=("$variable")
done
if ((${#missing[@]})); then
    printf 'SKIP: HTTP-01 staging acceptance requires'
    printf ' %s' "${missing[@]}"
    printf '\n'
else
    test_staging
fi

cleanup
printf 'PASS: security tls real import, timer and --yes uninstall preserving certificate/private key\n'
if [[ -n "$staging_id" ]]; then
    printf 'PASS: real HTTP-01 staging issue, ordinary renewal skip, and forced renewal with certificate-only live and archived chains\n'
fi
