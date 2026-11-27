#!/usr/bin/env bash
# Opt-in acceptance with real nftables, routing and sockets on host-vps-scripts.
set -Eeuo pipefail
ROOT="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/../.." && pwd -P)"
FIXTURE="$ROOT/tests/integration/ix-relay-fixture.py"
fail() { printf 'FAIL: %s\n' "$*" >&2; exit 1; }
ok() { printf 'PASS: %s\n' "$*"; }
[[ ${IX_RELAY_REAL_TEST:-0} == 1 ]] || { printf 'SKIP: set IX_RELAY_REAL_TEST=1 on host-vps-scripts\n'; exit; }
((EUID == 0)) || fail 'root required to create isolated network namespaces'
for tool in ip nft python3 sysctl; do command -v "$tool" >/dev/null || fail "missing $tool"; done

WORK="${IX_RELAY_RESULT_DIR:-$(mktemp -d /var/tmp/ix-relay-real.XXXXXX)}"
mkdir -p "$WORK"
WORK="$(cd -- "$WORK" && pwd -P)"
SYSTEM="$WORK/system"
[[ ! -e $SYSTEM ]] || fail "evidence directory already used: $WORK"
PREFIX="ixa-${BASHPID}"
CLIENT="$PREFIX-c" RELAY="$PREFIX-r" PRIVATE_A="$PREFIX-a" PRIVATE_B="$PREFIX-b" PUBLIC="$PREFIX-p"
NAMESPACES=() CHILDREN=()
cleanup() {
    local status=$? pid ns
    if ((status != 0)); then
        printf 'FAIL: IX relay evidence in %s\n' "$WORK" >&2
    fi
    for pid in "${CHILDREN[@]}"; do kill "$pid" 2>/dev/null || true; done
    for pid in "${CHILDREN[@]}"; do wait "$pid" 2>/dev/null || true; done
    for ns in "${NAMESPACES[@]}"; do ip netns del "$ns" || status=1; done
    exit "$status"
}
trap cleanup EXIT
trap 'exit 130' INT
trap 'exit 143' TERM
trap 'printf "FAIL: line %s: %s\n" "$LINENO" "$BASH_COMMAND" >&2' ERR

r() { ip netns exec "$RELAY" "$@"; }
relay() { r env IX_RELAY_ROOT="$SYSTEM" bash "$ROOT/scripts/ix-relay.sh" --no-systemd --yes "$@"; }
wait_ready() {
    local marker="$1" pid="$2" attempt
    for ((attempt = 0; attempt < 100; attempt++)); do
        [[ -e $marker ]] && return
        kill -0 "$pid" 2>/dev/null || fail "fixture exited while waiting for $marker"
        sleep 0.05
    done
    fail "timeout waiting for $marker"
}
link() {
    local iface="$1" peer="$2" local_addr="$3" peer_addr="$4"
    ip -n "$RELAY" link add "$iface" type veth peer name eth0 netns "$peer"
    ip -n "$RELAY" addr add "$local_addr" dev "$iface" noprefixroute
    ip -n "$peer" addr add "$peer_addr" dev eth0
    ip -n "$RELAY" link set "$iface" up
    ip -n "$peer" link set eth0 up
}
start_server() {
    local ns="$1" name="$2" ip="${3:-10.20.0.2}" port="${4:-2443}"
    ip netns exec "$ns" python3 "$FIXTURE" serve "$ip" "$port" "$name" "$WORK/$name.ready" >"$WORK/$name.log" 2>&1 &
    CHILDREN+=("$!")
    wait_ready "$WORK/$name.ready" "$!"
}
probe() {
    ip netns exec "$CLIENT" python3 "$FIXTURE" probe 192.0.2.1 "$@"
}
probe_both() {
    local port="$1" label="$2" expected="$3"
    probe "$port" tcp "$label-tcp" "$expected"
    probe "$port" udp "$label-udp" "$expected"
}
start_held() {
    local port="$1" label="$2" expected="$3"
    ip netns exec "$CLIENT" python3 "$FIXTURE" hold 192.0.2.1 "$port" "$label" "$expected" \
        "$WORK/$label.ready" "$WORK/$label.resume" >"$WORK/$label.log" 2>&1 &
    HELD_PID=$!
    CHILDREN+=("$HELD_PID")
    wait_ready "$WORK/$label.ready" "$HELD_PID"
}
finish_held() {
    local label="$1"
    touch "$WORK/$label.resume"
    if ! wait "$HELD_PID"; then cat "$WORK/$label.log"; fail "held traffic test for $label"; fi
    cat "$WORK/$label.log"
    if grep -Fq "|$label-held-after" "$WORK/landing-a.log" "$WORK/landing-b.log" "$WORK/public.log"; then
        fail "traffic reached a landing after $label, despite probe timing out"
    fi
}
snap() {
    local dest="$WORK/$1"
    mkdir -p "$dest"
    relay list --json >"$dest/state.json"
    r nft -s list ruleset >"$dest/nft"
    r ip -o -4 route show table all | LC_ALL=C sort >"$dest/routes"
    r ip -o -4 rule show >"$dest/policy"
    r sysctl -n net.ipv4.ip_forward net.ipv4.conf.{all,default,lo,wan0,lan2,lan3,pub0}.rp_filter >"$dest/sysctl"
}
unchanged() {
    diff -ru "$WORK/$1" "$WORK/$2" || fail "system snapshot changed between $1 and $2"
}
restored() {
    diff -ru --exclude=state.json "$WORK/$1" "$WORK/$2" || fail 'restored runtime differs from backup'
    python3 - "$WORK/$1/state.json" "$WORK/$2/state.json" <<'PY'
import json, sys
with open(sys.argv[1], encoding="utf-8") as file:
    before = json.load(file)
with open(sys.argv[2], encoding="utf-8") as file:
    after = json.load(file)
assert after.pop("next_id") >= before.pop("next_id"), "rollback reset rule ID allocation"
assert before == after, "rollback changed persisted rule configuration"
PY
}
foreign() {
    r nft -s list table ip foreign_ix
    r ip -4 route show table main
    r ip -4 route show table 19000
    r ip -o -4 rule show priority 10000
    r sysctl -n net.ipv4.conf.{all,default,lo,pub0}.rp_filter
}
reject() {
    local name="$1"
    shift
    if relay "$@" >"$WORK/reject-$name.log" 2>&1; then fail "accepted $name"; fi
    [[ -s $WORK/reject-$name.log ]] || fail "no failure diagnostic for $name"
}
rule_id() {
    relay list --json | python3 -c '
import json, sys
port, protocol = sys.argv[1:]
rule, = [rule for rule in json.load(sys.stdin)["rules"]
         if rule["listen_start"] == int(port) and rule["protocol"] == protocol]
print(rule["id"])
' "$1" "$2"
}

nft -s list ruleset >"$WORK/host-nft.before"
ip -4 route show table main >"$WORK/host-main.before"
for ns in "$CLIENT" "$RELAY" "$PRIVATE_A" "$PRIVATE_B" "$PUBLIC"; do
    ip netns add "$ns"
    NAMESPACES+=("$ns")
    ip -n "$ns" link set lo up
done
link wan0 "$CLIENT" 192.0.2.1/24 192.0.2.2/24
link lan2 "$PRIVATE_A" 10.20.0.1/24 10.20.0.2/24
link lan3 "$PRIVATE_B" 10.20.0.3/24 10.20.0.2/24
link pub0 "$PUBLIC" 198.51.100.1/24 198.51.100.2/24
ip -n "$RELAY" addr add 10.20.0.11/24 dev lan2 noprefixroute
ip -n "$RELAY" addr add 10.20.0.13/24 dev lan3 noprefixroute
ip -n "$PUBLIC" addr add 10.20.0.2/32 dev lo
ip -n "$RELAY" route add 192.0.2.0/24 dev wan0 src 192.0.2.1
ip -n "$RELAY" route add 198.51.100.0/24 dev pub0 src 198.51.100.1
ip -n "$RELAY" route add 10.20.0.0/24 dev lan2 src 10.20.0.1 metric 100
ip -n "$RELAY" route add 10.20.0.0/24 dev lan3 src 10.20.0.3 metric 200
ip -n "$RELAY" route add default via 198.51.100.2 dev pub0
ip -n "$RELAY" route add 10.20.0.2/32 via 198.51.100.2 dev pub0
ip -n "$PUBLIC" route add 192.0.2.0/24 via 198.51.100.1
ip -n "$PUBLIC" route add 10.20.0.0/24 via 198.51.100.1
r sysctl -qw net.ipv4.ip_forward=0
r sysctl -qw net.ipv4.conf.{all,default,lo,wan0,lan2,lan3,pub0}.rp_filter=1
r nft add table ip foreign_ix
r nft add chain ip foreign_ix marker
r nft 'add rule ip foreign_ix marker counter comment "foreign firewall sentinel"'
r ip -4 rule add priority 10000 fwmark 0x1234 lookup 19000
r ip -4 route add table 19000 203.0.113.0/24 via 198.51.100.2 dev pub0
foreign >"$WORK/foreign.before"
main_route=$(r ip -4 route get 10.20.0.2)
[[ $main_route == *'dev pub0'* ]] || fail "decoy public path not selected by main: $main_route"
start_server "$PRIVATE_A" landing-a
start_server "$PRIVATE_B" landing-b
start_server "$PUBLIC" public
start_server "$RELAY" relay-local 192.0.2.1 20100
r python3 "$FIXTURE" probe 10.20.0.2 2443 tcp main-route 'public|198.51.100.1'
snap pristine

A=(--name 'IX 私网 A' --in-interface wan0 --listen-port 20010-20012 --target 10.20.0.2 \
    --target-port 2443 --protocol both --out-interface lan2 --source-ip 10.20.0.11 --gateway direct)
B=(--name 'IX 私网 B' --in-interface wan0 --listen-port 20020 --target 10.20.0.2 \
    --target-port 2443 --protocol both --out-interface lan3 --source-ip 10.20.0.13 --gateway auto)
r ip -4 rule add priority 24001 fwmark 0x7182 lookup 19000
snap foreign-policy-before
reject policy-slot-collision add "${A[@]}"
snap foreign-policy-after
unchanged foreign-policy-before foreign-policy-after
r ip -4 rule del priority 24001 fwmark 0x7182 lookup 19000
r nft add table ip ix_relay
r nft add chain ip ix_relay foreign_owner
snap foreign-table-before
reject nft-ownership-collision add "${A[@]}"
snap foreign-table-after
unchanged foreign-table-before foreign-table-after
r nft delete table ip ix_relay
ok 'policy and nft ownership collisions leave state, routes, firewall and sysctls intact'

relay interfaces --json >"$WORK/interfaces.json"
read -r MENU_IN MENU_OUT < <(python3 - "$WORK/interfaces.json" <<'PY'
import json, sys
with open(sys.argv[1], encoding="utf-8") as file:
    indexes = {iface["name"]: index for index, iface in enumerate(json.load(file), 1)}
print(indexes["wan0"], indexes["lan2"])
PY
)
if ! r env IX_RELAY_ROOT="$SYSTEM" python3 "$FIXTURE" menu "$ROOT/scripts/ix-relay.sh" "$MENU_IN" "$MENU_OUT" \
    >"$WORK/menu.log" 2>&1; then cat "$WORK/menu.log"; fail 'interactive add or exit'; fi
relay add "${B[@]}"
relay list --json >"$WORK/installed.json"
read -r A_ID B_ID < <(python3 - "$WORK/installed.json" <<'PY'
import json, sys
with open(sys.argv[1], encoding="utf-8") as file:
    rules = {rule["out_interface"]: rule for rule in json.load(file)["rules"]}
assert set(rules) == {"lan2", "lan3"}, rules
assert rules["lan2"]["name"] == "IX 交互选择", rules
assert rules["lan2"]["source_ip"] == "10.20.0.11", rules
assert rules["lan3"]["source_ip"] == "10.20.0.13", rules
assert all(rule["enabled"] for rule in rules.values()), rules
print(rules["lan2"]["id"], rules["lan3"]["id"])
PY
)
probe_both 20010 range-first 'landing-a|10.20.0.11'
probe_both 20012 range-last 'landing-a|10.20.0.11'
probe_both 20020 alternate-private 'landing-b|10.20.0.13'
probe 20009 tcp below-range BLOCKED
probe 20013 udp above-range BLOCKED
ip netns exec "$PUBLIC" python3 "$FIXTURE" probe 198.51.100.1 20011 tcp wrong-ingress BLOCKED
ok 'two active exits reach the same private destination with distinct SNAT addresses'

snap rejected-before
reject overlapping-port edit "$B_ID" --listen-port 20012 --protocol udp
reject wrong-source-interface edit "$B_ID" --source-ip 10.20.0.11
reject invalid-egress-interface edit "$B_ID" --out-interface absent0
reject local-target edit "$B_ID" --target 192.0.2.1
reject offlink-gateway edit "$B_ID" --gateway 203.0.113.7
reject tcp-listener-conflict edit "$B_ID" --listen-port 20100 --protocol tcp
reject udp-listener-conflict edit "$B_ID" --listen-port 20100 --protocol udp
snap rejected-after
unchanged rejected-before rejected-after
ok 'invalid edits and local TCP/UDP listener collisions leave active resources intact'

A_TABLE=$((24000 + A_ID))
r ip -4 route show table "$A_TABLE" >"$WORK/private-a-policy-table"
grep -Eq '^unreachable default( |$)' "$WORK/private-a-policy-table" || fail 'dedicated table permits fallback'
r ip -4 route del 10.20.0.2/32 table "$A_TABLE"
probe 20011 udp dedicated-route-missing BLOCKED
if grep -Fq '|dedicated-route-missing' "$WORK/public.log"; then fail 'marked traffic used public fallback'; fi
relay apply
probe 20011 udp dedicated-route-restored 'landing-a|10.20.0.11'
ok 'missing marked /32 fails closed and apply repairs it'

snap stable-before
relay apply
r env IX_RELAY_ROOT="$SYSTEM" bash "$SYSTEM/usr/local/lib/ix-relay/ix-relay.sh" --no-systemd apply --boot
snap stable-after
unchanged stable-before stable-after
probe 20020 tcp repeated-apply 'landing-b|10.20.0.13'
ok 'repeated apply and standalone installed runtime preserve the two active exits'

mkdir "$WORK/inject"
cat >"$WORK/inject/nft" <<'SH'
#!/usr/bin/env bash
set -Eeuo pipefail
if [[ $# == 2 && $1 == -f && $2 == - && ! -e $IX_TEST_NFT_AT_FAILURE ]]; then
    if [[ ! -e $IX_TEST_NFT_AT_FAILURE.guard ]]; then
        touch "$IX_TEST_NFT_AT_FAILURE.guard"
        exec "$IX_TEST_REAL_NFT" "$@"
    fi
    "$IX_TEST_REAL_NFT" "$@"
    "$IX_TEST_REAL_NFT" -s list ruleset >"$IX_TEST_NFT_AT_FAILURE"
    printf 'injected failure after applying candidate nft batch\n' >&2
    exit 81
fi
exec "$IX_TEST_REAL_NFT" "$@"
SH
chmod +x "$WORK/inject/nft"
snap rollback-before
cp "$SYSTEM/etc/ix-relay/rules.nft" "$WORK/persistent-nft.before"
real_nft=$(command -v nft)
if PATH="$WORK/inject:$PATH" IX_TEST_REAL_NFT="$real_nft" IX_TEST_NFT_AT_FAILURE="$WORK/nft-at-failure" \
    relay edit "$A_ID" --out-interface lan3 --source-ip 10.20.0.13 >"$WORK/injected-failure.log" 2>&1; then
    fail 'mutating apply reported success after injected nft commit failure'
fi
[[ -s $WORK/nft-at-failure ]] || fail 'injection did not reach candidate nft commit'
if cmp -s "$WORK/rollback-before/nft" "$WORK/nft-at-failure"; then fail 'injection did not change live nft'; fi
snap rollback-after
restored rollback-before rollback-after
cmp -s "$WORK/persistent-nft.before" "$SYSTEM/etc/ix-relay/rules.nft" || fail 'persistent nft rules changed after rollback'
probe_both 20010 rolled-back-a 'landing-a|10.20.0.11'
probe 20020 udp rolled-back-b 'landing-b|10.20.0.13'
ok 'one-shot failure after real nft commit restores old traffic paths, runtime resources and disk state'

relay edit "$A_ID" --out-interface lan3 --source-ip 10.20.0.13 >"$WORK/recovery-candidate.log" 2>&1
backup=$(sed -n 's/^Backup: //p' "$WORK/recovery-candidate.log")
[[ -s $backup/snapshot.json ]] || fail 'no backup for successful edit'
EDITED_ID=$(rule_id 20010 both)
start_held 20010 recover-edit 'landing-b|10.20.0.13'
relay recover "$backup"
snap recovered
restored rollback-before recovered
[[ $(rule_id 20010 both) == "$A_ID" ]] || fail 'recovered rule is missing its original ID'
probe 20010 tcp recovered-egress 'landing-a|10.20.0.11'
relay add "${B[@]}" --listen-port 20030
NEW_ID=$(rule_id 20030 both)
finish_held recover-edit
((NEW_ID > EDITED_ID)) || fail 'recovery reused an ID while old flows could still carry its mark'
probe 20030 tcp new-after-recovery 'landing-b|10.20.0.13'
relay delete "$NEW_ID"
ok 'explicit recovery restores earlier paths and prevents stale traffic from matching new rules'

start_held 20011 disable 'landing-a|10.20.0.11'
relay disable "$A_ID"
finish_held disable
probe_both 20011 disabled BLOCKED
probe 20020 tcp surviving-after-disable 'landing-b|10.20.0.13'
relay enable "$A_ID"
probe 20012 tcp enabled 'landing-a|10.20.0.11'
start_held 20020 delete 'landing-b|10.20.0.13'
relay delete "$B_ID"
finish_held delete
probe_both 20020 deleted BLOCKED
probe 20010 udp surviving-after-delete 'landing-a|10.20.0.11'

relay add "${A[@]}" --listen-port 20030 --protocol tcp
probe 20030 tcp tcp-only 'landing-a|10.20.0.11'
probe 20030 udp tcp-only-wrong-protocol BLOCKED
relay add "${B[@]}" --listen-port 20030 --protocol udp
probe 20030 tcp shared-port-tcp 'landing-a|10.20.0.11'
probe 20030 udp shared-port-udp 'landing-b|10.20.0.13'
relay delete "$(rule_id 20030 tcp)"
probe 20030 tcp udp-only-wrong-protocol BLOCKED
probe 20030 udp udp-only 'landing-b|10.20.0.13'
relay delete "$(rule_id 20030 udp)"
ok 'TCP-only and UDP-only rules can use one port and direct the protocols to different interfaces'

[[ $(cat "$WORK/public.log") == 'public|198.51.100.1|main-route' ]] || fail 'private relay traffic leaked to public landing'
relay apply >"$WORK/before-gateway.log" 2>&1
before_gateway=$(sed -n 's/^Backup: //p' "$WORK/before-gateway.log")
[[ -s $before_gateway/snapshot.json ]] || fail 'no snapshot before introducing routed interface'
relay add "${B[@]}" --name 'IX routed exit' --listen-port 20040 --out-interface pub0 --source-ip 198.51.100.1
GATEWAY_ID=$(rule_id 20040 both)
r ip -4 route show table "$((24000 + GATEWAY_ID))" >"$WORK/public-policy-table"
grep -Fq '10.20.0.2 via 198.51.100.2 dev pub0' "$WORK/public-policy-table" || fail 'auto gateway missing from dedicated routing table'
probe_both 20040 gateway-auto 'public|198.51.100.1'
relay recover "$before_gateway"
[[ $(r sysctl -n net.ipv4.conf.pub0.rp_filter) == 1 ]] || fail 'older recovery did not restore released gateway interface rp_filter'
probe 20040 udp older-recovery-removed-gateway BLOCKED
ok 'an explicitly selected routed interface uses its gateway for both protocols'

relay delete "$A_ID"
snap empty
for component in routes policy sysctl; do
    cmp -s "$WORK/pristine/$component" "$WORK/empty/$component" || fail "last delete left changed $component"
done
ok 'disable, re-enable and delete handle fresh and established TCP/UDP, restoring sysctls when empty'

foreign >"$WORK/foreign.after"
cmp -s "$WORK/foreign.before" "$WORK/foreign.after" || fail 'foreign netns routes, nft table or sysctls changed'
nft -s list ruleset >"$WORK/host-nft.after"
ip -4 route show table main >"$WORK/host-main.after"
cmp -s "$WORK/host-nft.before" "$WORK/host-nft.after" || fail 'host firewall changed'
cmp -s "$WORK/host-main.before" "$WORK/host-main.after" || fail 'host main routes changed'
ok "host and foreign resources preserved; acceptance evidence in $WORK"
