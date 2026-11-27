#!/usr/bin/env bash
# The download must be usable as a single file, independent of this checkout.
set -Eeuo pipefail
ROOT="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/../.." && pwd -P)"
TMP="$(mktemp -d)"
trap 'rm -rf -- "$TMP"' EXIT
fail() { printf 'FAIL: %s\n' "$*" >&2; exit 1; }
cp "$ROOT/scripts/ix-relay.sh" "$TMP/ix-relay.sh"
cd "$TMP"
export IX_RELAY_ROOT="$TMP/system"

bash ix-relay.sh --help >help.out
for action in add edit apply list status recover; do
    grep -qw "$action" help.out || fail "standalone help omits $action"
done
if bash ix-relay.sh enable unexpected-id >bad-id.log 2>&1; then fail 'accepted a nonnumeric rule ID'; fi
printf 'PASS: standalone help and invalid ID parsing\n'
if ((EUID != 0)); then printf 'SKIP: persisted IX state checks require root\n'; exit; fi
for tool in ip nft ss; do
    if ! command -v "$tool" >/dev/null; then printf 'SKIP: persisted IX state checks require %s\n' "$tool"; exit; fi
done
bash ix-relay.sh list --json >list.json
python3 - list.json <<'PY'
import json, sys
with open(sys.argv[1], encoding="utf-8") as file:
    assert json.load(file)["rules"] == [], "fresh standalone list is not empty"
PY
if bash ix-relay.sh --yes --no-systemd add --listen-port 20001 >missing-fields.log 2>&1; then fail 'accepted an incomplete rule'; fi
[[ ! -e "$IX_RELAY_ROOT/etc/ix-relay/state.json" ]] || fail 'read-only or invalid standalone commands persisted state'
printf 'PASS: fresh standalone JSON list and rejection of incomplete rules\n'
