#!/usr/bin/env bash
# Standalone IX IPv4 relay. Requires Bash, Python >= 3.9, iproute2 and nftables.
# Owned resources: table ip ix_relay; mark 0x49580001..0x49580fff;
# routing tables / rule priorities 24001..28095. No default route is changed.
set -euo pipefail
IX_RELAY_SELF="$(readlink -f -- "$0")"
export IX_RELAY_SELF
exec python3 - "$@" <<'PY'
import argparse
import copy
import datetime
import fcntl
import hashlib
import ipaddress
import json
import os
from pathlib import Path
import re
import shutil
import subprocess
import sys

VERSION = 1
BASE = 24000
LIMIT = 4095
MARK = 0x49580000
MASK = 0xfffff000
OWNER = 'ix-relay:v1'
ROOT = os.environ.get('IX_RELAY_ROOT', '')
if ROOT and (not os.path.isabs(ROOT) or os.path.normpath(ROOT) != ROOT):
    sys.exit('IX_RELAY_ROOT must be a normalized absolute path')
ROOT = ROOT.rstrip('/')
CONFIG = Path(ROOT + '/etc/ix-relay')
STATE = CONFIG / 'state.json'
NFT = CONFIG / 'rules.nft'
RUNTIME = Path(ROOT + '/usr/local/lib/ix-relay/ix-relay.sh')
UNIT = Path(ROOT + '/etc/systemd/system/ix-relay.service')
LOCK = Path(ROOT + '/run/ix-relay.lock')
FILES = [STATE, NFT, RUNTIME, UNIT]


class Error(Exception):
    pass


def run(args, data=None, check=True):
    p = subprocess.run(args, input=data, text=True, stdout=subprocess.PIPE,
                       stderr=subprocess.PIPE)
    if check and p.returncode:
        raise Error('{}: {}'.format(' '.join(args), p.stderr.strip() or p.stdout.strip()))
    return p


def ipjson(*args):
    # Numeric output also detects collisions when /etc/iproute2/rt_tables gives
    # an unrelated table in our reserved range a symbolic name.
    return json.loads(run(['ip', '-j', '-4', '-N', *args]).stdout)


def atomic(path, data, mode=0o600):
    path.parent.mkdir(parents=True, exist_ok=True)
    tmp = path.with_name(path.name + '.tmp')
    with open(tmp, 'w', encoding='utf-8') as f:
        f.write(data)
        f.flush()
        os.fsync(f.fileno())
    os.chmod(tmp, mode)
    os.replace(tmp, path)


def dumps(value):
    return json.dumps(value, ensure_ascii=False, indent=2) + '\n'


def read_state():
    if not STATE.exists():
        return {'version': VERSION, 'rules': [], 'sysctl_original': {}}
    state = json.loads(STATE.read_text())
    if state.get('version') != VERSION or not isinstance(state.get('rules'), list):
        raise Error('Unsupported or damaged state: ' + str(STATE))
    return state


def interfaces():
    result = []
    for item in ipjson('addr', 'show'):
        addresses = [a['local'] + '/' + str(a['prefixlen'])
                     for a in item.get('addr_info', []) if a['family'] == 'inet']
        if addresses:
            result.append({'name': item['ifname'], 'up': 'UP' in item.get('flags', []),
                           'addresses': addresses})
    return result


def number(value):
    return int(str(value), 0) if isinstance(value, str) else int(value)


def reserved(value):
    try:
        return BASE < number(value) <= BASE + LIMIT
    except (ValueError, TypeError):
        return False


def resources():
    routes = [r for r in ipjson('route', 'show', 'table', 'all')
              if reserved(r.get('table', 254))]
    rules = [r for r in ipjson('rule', 'show')
             if reserved(r.get('priority', -1)) or reserved(r.get('table', -1))
             or (number(r.get('fwmark', 0)) & MASK) == MARK]
    return routes, rules


def nft_current():
    tables = json.loads(run(['nft', '-j', 'list', 'tables']).stdout)
    found = any(x.get('table', {}).get('family') == 'ip' and
                x.get('table', {}).get('name') == 'ix_relay'
                for x in tables['nftables'])
    if not found:
        return None
    return json.loads(run(['nft', '-j', 'list', 'table', 'ip', 'ix_relay']).stdout)


def fingerprint(value):
    def clean(obj):
        if isinstance(obj, list):
            return [clean(x) for x in obj if not (isinstance(x, dict) and 'metainfo' in x)]
        if isinstance(obj, dict):
            return {k: ({} if k == 'counter' else clean(v)) for k, v in obj.items()
                    if k not in ('handle', 'packets', 'bytes')}
        return obj
    return hashlib.sha256(json.dumps(clean(value), sort_keys=True).encode()).hexdigest()


def normalized_route(r):
    kind = r.get('type', 'unicast')
    if kind in ('7', 7):
        kind = 'unreachable'
    return (number(r.get('table', 254)), kind,
            r.get('dst', 'default'), r.get('dev'), r.get('gateway'), r.get('prefsrc'))


def expected_routes(state):
    expected = set()
    for r in state['rules']:
        if r['enabled']:
            table = BASE + r['id']
            expected.add((table, 'unreachable', 'default', None, None, None))
            expected.add((table, 'unicast', r['target'], r['out_interface'],
                          r.get('resolved_gateway'), r['source_ip']))
    return expected


def check_ownership(state, verify_files=True):
    current = nft_current()
    if current is not None and (not state.get('nft_fingerprint') or
                               fingerprint(current) != state['nft_fingerprint']):
        raise Error('Existing table ip ix_relay is unrecognized or was modified; refusing to overwrite it')
    routes, rules = resources()
    expected = expected_routes(state)
    for route in routes:
        if normalized_route(route) not in expected or route.get('protocol') not in ('static', '4', 4) or \
                set(route) - {'table', 'type', 'dst', 'dev', 'gateway', 'prefsrc', 'protocol', 'scope', 'flags'}:
            raise Error('Foreign or modified route in reserved table: ' + json.dumps(route))
    active = {BASE + r['id']: r for r in state['rules'] if r['enabled']}
    seen = set()
    for rule in rules:
        table = number(rule.get('table', -1))
        r = active.get(table)
        if not r or table in seen or rule.get('priority') != table or \
                number(rule.get('fwmark', 0)) != MARK + r['id'] or \
                number(rule.get('fwmask', 0xffffffff)) != 0xffffffff or \
                rule.get('src', 'all') != 'all' or rule.get('dst', 'all') != 'all' or \
                set(rule) - {'priority', 'src', 'dst', 'fwmark', 'fwmask', 'table', 'protocol'}:
            raise Error('Foreign or modified policy rule in reserved range: ' + json.dumps(rule))
        seen.add(table)
    for path in [NFT, RUNTIME, UNIT]:
        if verify_files and path.exists() and not STATE.exists():
            raise Error('Unrecognized existing file: ' + str(path))
    return current, routes, rules


def ipv4(value, label):
    try:
        address = ipaddress.IPv4Address(value)
    except ipaddress.AddressValueError:
        raise Error(label + ' must be an IPv4 address')
    if address.is_unspecified or address.is_loopback or address.is_multicast or \
            address.is_link_local or str(address) == '255.255.255.255':
        raise Error(label + ' must be a routable unicast IPv4 address')
    return str(address)


def ports(value):
    if not re.fullmatch(r'[0-9]+(?:-[0-9]+)?', str(value)):
        raise Error('Port must be PORT or START-END')
    parts = [int(x) for x in str(value).split('-')]
    low, high = parts[0], parts[-1]
    if not 1 <= low <= high <= 65535:
        raise Error('Ports must be between 1 and 65535 in ascending order')
    return low, high


def protocols(rule):
    return ['tcp', 'udp'] if rule['protocol'] == 'both' else [rule['protocol']]


def listening_ports():
    result = []
    for proto, opts in [('tcp', '-Hlnpt'), ('udp', '-Hlnpu')]:
        for line in run(['ss', opts]).stdout.splitlines():
            fields = line.split()
            if len(fields) < 5:
                continue
            endpoint = fields[3]
            address, _, port = endpoint.rpartition(':')
            if port.isdigit():
                result.append((proto, address.strip('[]'), int(port)))
    return result


def resolve_gateway(rule, iface):
    target = ipaddress.IPv4Address(rule['target'])
    networks = [ipaddress.IPv4Interface(a).network for a in iface['addresses']]
    gateway = rule['gateway']
    if gateway == 'direct':
        return None
    if gateway == 'auto':
        if any(target in network for network in networks):
            return None
        found = run(['ip', '-j', '-4', 'route', 'get', rule['target'], 'from',
                     rule['source_ip'], 'oif', rule['out_interface']], check=False)
        if found.returncode == 0:
            data = json.loads(found.stdout)
            if data and data[0].get('dev') == rule['out_interface'] and data[0].get('gateway'):
                gateway = data[0]['gateway']
            else:
                raise Error('Cannot infer gateway on ' + rule['out_interface'] + '; choose direct or an explicit IPv4 gateway')
        else:
            raise Error('No route on selected output interface; choose direct or an explicit IPv4 gateway')
    gateway = ipv4(gateway, 'Gateway')
    if not any(ipaddress.IPv4Address(gateway) in network for network in networks):
        raise Error('Gateway is not on a connected IPv4 subnet of ' + rule['out_interface'])
    if gateway in [a.split('/')[0] for a in iface['addresses']]:
        raise Error('Gateway cannot be a local address')
    return gateway


def validate(state):
    live = {i['name']: i for i in interfaces()}
    local = {a.split('/')[0] for i in live.values() for a in i['addresses']}
    listeners = listening_ports()
    ids = set()
    for r in state['rules']:
        if not isinstance(r['id'], int) or not 1 <= r['id'] <= LIMIT or r['id'] in ids:
            raise Error('Invalid or duplicate rule ID')
        ids.add(r['id'])
        if not isinstance(r['name'], str) or not r['name'].strip() or len(r['name']) > 80:
            raise Error('Name must contain 1..80 characters')
        if r['protocol'] not in ('tcp', 'udp', 'both') or type(r['enabled']) is not bool:
            raise Error('Invalid protocol or enabled flag')
        ports(str(r['listen_start']) + '-' + str(r['listen_end']))
        ports(r['target_port'])
        r['target'] = ipv4(r['target'], 'Target')
        r['source_ip'] = ipv4(r['source_ip'], 'Source')
        if r['target'] in local:
            raise Error('Target is a local address; refusing relay loop')
        if r['gateway'] not in ('auto', 'direct'):
            ipv4(r['gateway'], 'Gateway')
        for key in ('in_interface', 'out_interface'):
            if not re.fullmatch(r'[a-zA-Z0-9_.:@-]{1,15}', r[key]):
                raise Error('Invalid interface name')
        if not r['enabled']:
            continue
        for key in ('in_interface', 'out_interface'):
            if r[key] not in live or not live[r[key]]['up']:
                raise Error('Interface is missing, down, or has no IPv4 address: ' + r[key])
        if r['source_ip'] not in [a.split('/')[0] for a in live[r['out_interface']]['addresses']]:
            raise Error('Source IPv4 is not present on ' + r['out_interface'])
        incoming = {a.split('/')[0] for a in live[r['in_interface']]['addresses']}
        # Port 22 remains protected even if sshd currently has no listener.
        ssh_port = os.environ.get('SSH_CONNECTION', '').split()
        protected = {22}
        if len(ssh_port) == 4 and ssh_port[-1].isdigit():
            protected.add(int(ssh_port[-1]))
        if 'tcp' in protocols(r) and any(r['listen_start'] <= p <= r['listen_end'] for p in protected):
            raise Error('Ingress range includes a protected SSH port')
        for proto, address, port in listeners:
            if proto in protocols(r) and r['listen_start'] <= port <= r['listen_end'] and \
                    (address in ('*', '0.0.0.0', '::') or address in incoming):
                raise Error('Ingress port conflicts with a local {} listener: {}'.format(proto, port))
        r['resolved_gateway'] = resolve_gateway(r, live[r['out_interface']])
    enabled = [r for r in state['rules'] if r['enabled']]
    for n, a in enumerate(enabled):
        for b in enabled[n + 1:]:
            if a['in_interface'] == b['in_interface'] and set(protocols(a)) & set(protocols(b)) and \
                    max(a['listen_start'], b['listen_start']) <= min(a['listen_end'], b['listen_end']):
                raise Error('Overlapping ingress ports on the same interface: {} and {}'.format(a['id'], b['id']))


def nft_script(state, replace=False, guard_only=False):
    lines = ['delete table ip ix_relay'] if replace else []
    lines += ['table ip ix_relay {', ' comment "' + OWNER + '"',
              ' chain prerouting_mark { type filter hook prerouting priority -150; policy accept;']
    active = [] if guard_only else [r for r in state['rules'] if r['enabled']]
    for r in active:
        for proto in protocols(r):
            port = str(r['listen_start']) if r['listen_start'] == r['listen_end'] else '{}-{}'.format(r['listen_start'], r['listen_end'])
            lines.append('  iifname {} fib daddr type local ct state new ct mark 0 {} dport {} ct mark set {}'.format(
                json.dumps(r['in_interface']), proto, port, hex(MARK + r['id'])))
    lines += ['  ct direction original ct mark & {} == {} meta mark set ct mark'.format(hex(MASK), hex(MARK)),
              ' }', ' chain prerouting_nat { type nat hook prerouting priority -100; policy accept;']
    for r in active:
        for proto in protocols(r):
            lines.append('  ct direction original ct mark {} meta l4proto {} dnat to {}:{}'.format(
                hex(MARK + r['id']), proto, r['target'], r['target_port']))
    lines += [' }', ' chain guard { type filter hook forward priority -10; policy accept;']
    for r in active:
        mark = hex(MARK + r['id'])
        for proto in protocols(r):
            lines.append('  ct direction original ct mark {} meta mark {} iifname {} oifname {} ip daddr {} {} dport {} accept'.format(
                mark, mark, json.dumps(r['in_interface']), json.dumps(r['out_interface']), r['target'], proto, r['target_port']))
        lines.append('  ct direction reply ct mark {} iifname {} oifname {} accept'.format(
            mark, json.dumps(r['out_interface']), json.dumps(r['in_interface'])))
    lines += ['  ct mark & {} == {} drop'.format(hex(MASK), hex(MARK)),
              ' }', ' chain postrouting_nat { type nat hook postrouting priority 100; policy accept;']
    for r in active:
        lines.append('  ct direction original ct mark {} oifname {} ip daddr {} snat to {}'.format(
            hex(MARK + r['id']), json.dumps(r['out_interface']), r['target'], r['source_ip']))
    return '\n'.join(lines + [' }', '}', ''])


def sysread(key):
    # Interface names can contain dots, so never translate the complete key.
    if key == 'net.ipv4.ip_forward':
        path = '/proc/sys/net/ipv4/ip_forward'
    else:
        iface = key[len('net.ipv4.conf.'):-len('.rp_filter')]
        path = '/proc/sys/net/ipv4/conf/' + iface + '/rp_filter'
    return Path(path).read_text().strip()


def syswrite(key, value):
    if key == 'net.ipv4.ip_forward':
        path = '/proc/sys/net/ipv4/ip_forward'
    else:
        iface = key[len('net.ipv4.conf.'):-len('.rp_filter')]
        path = '/proc/sys/net/ipv4/conf/' + iface + '/rp_filter'
    Path(path).write_text(str(value) + '\n')


def wanted_sysctls(state):
    keys = {'net.ipv4.ip_forward': '1'} if any(r['enabled'] for r in state['rules']) else {}
    for r in state['rules']:
        if r['enabled']:
            for iface in (r['in_interface'], r['out_interface']):
                keys['net.ipv4.conf.' + iface + '.rp_filter'] = '2'
    return keys


def route_add(route):
    table, kind, dst, dev, gateway, source = normalized_route(route)
    args = ['ip', '-4', 'route', 'add']
    if kind != 'unicast':
        args.append(kind)
    args += [dst, 'table', str(table), 'proto', 'static']
    if gateway:
        args += ['via', gateway, 'onlink']
    if dev:
        args += ['dev', dev]
    if source:
        args += ['src', source]
    run(args)


def clear_routes():
    routes, rules = resources()
    for rule in rules:
        run(['ip', '-4', 'rule', 'del', 'priority', str(rule['priority'])])
    for table in sorted({number(r['table']) for r in routes}):
        run(['ip', '-4', 'route', 'flush', 'table', str(table)])


def install_routes(state):
    clear_routes()
    for r in state['rules']:
        if r['enabled']:
            table = BASE + r['id']
            route_add({'table': table, 'type': 'unreachable', 'dst': 'default'})
            route_add({'table': table, 'dst': r['target'], 'dev': r['out_interface'],
                       'gateway': r.get('resolved_gateway'), 'prefsrc': r['source_ip']})
            run(['ip', '-4', 'rule', 'add', 'priority', str(table), 'fwmark',
                 hex(MARK + r['id']) + '/0xffffffff', 'table', str(table)])


def service_state():
    result = run(['systemctl', 'is-enabled', 'ix-relay.service'], check=False)
    value = result.stdout.strip()
    if value not in ('enabled', 'disabled', 'not-found', ''):
        raise Error('Unsupported existing service enable state: ' + value)
    return value


def snapshot(old, new, no_systemd):
    current, routes, rules = check_ownership(old)
    keys = set(wanted_sysctls(new)) | set(old.get('sysctl_original', {}))
    sysctls = {}
    for key in keys:
        try:
            sysctls[key] = sysread(key)
        except FileNotFoundError:
            pass
    backup = CONFIG / 'backups' / datetime.datetime.now(datetime.timezone.utc).strftime('%Y%m%dT%H%M%S.%fZ')
    backup.mkdir(parents=True, mode=0o700)
    files = {}
    for i, path in enumerate(FILES):
        if path.exists():
            shutil.copy2(path, backup / str(i))
            files[str(path)] = {'saved': str(i), 'mode': path.stat().st_mode & 0o777}
        else:
            files[str(path)] = None
    saved = {'version': VERSION, 'root': ROOT, 'files': files, 'routes': routes,
             'rules': rules, 'sysctls': sysctls, 'nft': None,
             'service': None if no_systemd else service_state(), 'state': old,
             'candidate': new, 'next_id': new.get('next_id', 1),
             'known_fingerprints': [fingerprint(current)] if current is not None else []}
    if current is not None:
        saved['nft'] = run(['nft', 'list', 'table', 'ip', 'ix_relay']).stdout
    atomic(backup / 'snapshot.json', dumps(saved))
    return backup, saved


def transaction_nft(script, backup, saved):
    try:
        run(['nft', '-f', '-'], script)
    finally:
        # Also journal a successfully installed batch when its command wrapper
        # reports an error afterward. This lets recover recognize partial work.
        current = nft_current()
        if current is not None:
            value = fingerprint(current)
            if value not in saved['known_fingerprints']:
                saved['known_fingerprints'].append(value)
                atomic(backup / 'snapshot.json', dumps(saved))


def restore(backup, saved, no_systemd):
    current_state = read_state()
    high_water = max(saved.get('next_id', 1), current_state.get('next_id', 1),
                     saved['state'].get('next_id', 1))
    # Hold a dropping guard while routing state is restored.
    current = nft_current()
    transaction_nft(nft_script({'rules': []}, current is not None, True), backup, saved)
    clear_routes()
    for route in saved['routes']:
        route_add(route)
    for rule in saved['rules']:
        run(['ip', '-4', 'rule', 'add', 'priority', str(rule['priority']),
             'fwmark', hex(number(rule['fwmark'])) + '/0xffffffff', 'table', str(rule['table'])])
    # A newer configuration may have touched interfaces that did not exist in
    # this backup. Restore their recorded originals before discarding that state.
    restore_sysctls = dict(current_state.get('sysctl_original', {}))
    restore_sysctls.update(saved['sysctls'])
    for key, value in sorted(restore_sysctls.items(), key=lambda pair: pair[0] != 'net.ipv4.ip_forward'):
        try:
            syswrite(key, value)
        except FileNotFoundError:
            pass
    if not no_systemd and saved['files'][str(UNIT)] is None:
        active = run(['systemctl', 'show', '--property=ActiveState', '--value',
                      'ix-relay.service'], check=False).stdout.strip()
        if active and active not in ('inactive', 'failed'):
            # A oneshot with RemainAfterExit remains active after its unit is
            # removed; stop it first so a later installation can start normally.
            run(['systemctl', 'stop', 'ix-relay.service'])
    for path in FILES:
        item = saved['files'][str(path)]
        if item is None:
            path.unlink(missing_ok=True)
        else:
            atomic(path, (backup / item['saved']).read_text(), item['mode'])
    if not no_systemd:
        run(['systemctl', 'daemon-reload'])
        if saved['service'] == 'enabled':
            run(['systemctl', 'enable', 'ix-relay.service'])
        else:
            run(['systemctl', 'disable', 'ix-relay.service'], check=False)
    # Retain a guard after restoring an empty installation: stale tagged flows
    # must never fall back into the main routing table.
    if saved['nft'] is not None:
        transaction_nft('delete table ip ix_relay\n' + saved['nft'], backup, saved)
    # Restoring an older backup must never reuse a retired conntrack mark.
    # Even a failed first install may briefly have accepted marked connections.
    restored = copy.deepcopy(saved['state'])
    restored['next_id'] = high_water
    restored['nft_fingerprint'] = fingerprint(nft_current())
    atomic(STATE, dumps(restored))


def unit_text():
    # systemd startup invokes the installed copy; there is no checkout dependency.
    environment = 'Environment="IX_RELAY_ROOT=' + ROOT + '"\n' if ROOT else ''
    executable = str(RUNTIME).replace('%', '%%')
    return ('# ' + OWNER + '\n[Unit]\nDescription=IX IPv4 relay\n'
            'Wants=network-online.target\nAfter=network-online.target\n\n'
            '[Service]\nType=oneshot\nRemainAfterExit=yes\n' + environment +
            'ExecStart=/bin/bash "' + executable + '" apply --boot\n'
            'ExecReload=/bin/bash "' + executable + '" apply --boot\n\n'
            '[Install]\nWantedBy=multi-user.target\n')


def commit(old, new, no_systemd, boot=False):
    validate(new)
    current, _, _ = check_ownership(old)
    script = nft_script(new, current is not None)
    run(['nft', '-c', '-f', '-'], script)
    backup, saved = snapshot(old, new, no_systemd or boot)
    print('Backup: ' + str(backup), file=sys.stderr)
    try:
        # Prevent existing tagged flows from escaping while tables are replaced.
        transaction_nft(nft_script({'rules': []}, current is not None, True), backup, saved)
        desired = wanted_sysctls(new)
        originals = new.setdefault('sysctl_original', {})
        # Enabling ip_forward can reset other IPv4 sysctls. Capture every
        # original from the pre-mutation snapshot before writing anything.
        for key in desired:
            originals.setdefault(key, saved['sysctls'][key])
        for key, value in desired.items():
            syswrite(key, value)
        for key in list(originals):
            if key not in desired:
                try:
                    syswrite(key, originals[key])
                except FileNotFoundError:
                    pass
                del originals[key]
        install_routes(new)
        transaction_nft(nft_script(new, True), backup, saved)
        new['nft_fingerprint'] = fingerprint(nft_current())
        atomic(NFT, nft_script(new))
        source = Path(os.environ['IX_RELAY_SELF'])
        if source != RUNTIME:
            atomic(RUNTIME, source.read_text(), 0o755)
        unit = unit_text()
        if not UNIT.exists() or UNIT.read_text() != unit or (UNIT.stat().st_mode & 0o777) != 0o644:
            atomic(UNIT, unit, 0o644)
        atomic(STATE, dumps(new))
        if not no_systemd and not boot:
            run(['systemctl', 'daemon-reload'])
            run(['systemctl', 'enable', 'ix-relay.service'])
    except BaseException as exc:
        try:
            restore(backup, saved, no_systemd or boot)
        except BaseException as rollback:
            raise Error('Apply failed: {}; rollback failed: {}. Recover with: {} recover {}'.format(
                exc, rollback, os.environ['IX_RELAY_SELF'], backup)) from exc
        raise Error('Apply failed; previous configuration restored: ' + str(exc)) from exc
    for r in new['rules']:
        if r['enabled']:
            print('Rule {}: {} -> {}:{} via {} ({}, source {})'.format(
                r['id'], r['in_interface'], r['target'], r['target_port'], r['out_interface'],
                r.get('resolved_gateway') or 'direct', r['source_ip']))
    print('Applied. Existing firewall policies may still require FORWARD allowances; SSH and main routes were not changed.')


def display(state):
    for r in state['rules']:
        print('{id}: {name} [{enabled}] {protocol} {in_interface}:{listen_start}-{listen_end} -> '
              '{target}:{target_port} via {out_interface} src {source_ip} gateway {gateway}'.format(**r))
    if not state['rules']:
        print('No relay rules.')


def parse():
    parser = argparse.ArgumentParser(description='Standalone IPv4 IX relay with explicit input/output interfaces.')
    parser.add_argument('--yes', action='store_true', help='Confirm unattended mutations')
    parser.add_argument('--no-systemd', action='store_true', help='Do not manage systemd (e.g. network namespaces)')
    actions = parser.add_subparsers(dest='action')
    for action in ('add', 'edit'):
        p = actions.add_parser(action)
        if action == 'edit':
            p.add_argument('id', type=int)
        for option in ('name', 'in-interface', 'listen-port', 'target', 'target-port',
                       'protocol', 'out-interface', 'source-ip', 'gateway'):
            p.add_argument('--' + option)
    for action in ('enable', 'disable', 'delete'):
        actions.add_parser(action).add_argument('id', type=int)
    for action in ('list', 'status', 'interfaces'):
        actions.add_parser(action).add_argument('--json', action='store_true')
    p = actions.add_parser('apply')
    p.add_argument('--boot', action='store_true', help=argparse.SUPPRESS)
    actions.add_parser('recover').add_argument('backup')
    # Global switches are deliberately accepted on either side of the verb.
    argv = sys.argv[1:]
    prefix = [s for s in ('--yes', '--no-systemd') if s in argv]
    return parser.parse_args(prefix + [a for a in argv if a not in prefix])


def selected(state, rid):
    for r in state['rules']:
        if r['id'] == rid:
            return r
    raise Error('Unknown rule ID: ' + str(rid))


def mutate(args, state):
    new = copy.deepcopy(state)
    if args.action == 'add':
        ids = {r['id'] for r in state['rules']}
        # IDs are never reused, including deleted IDs: lingering conntrack marks
        # must not become owned by a different rule.
        rid = max(new.get('next_id', 1), max(ids, default=0) + 1)
        if rid > LIMIT:
            raise Error('Rule ID namespace exhausted; IDs cannot be reused while conntrack may persist')
        r = {'id': rid, 'enabled': True, 'gateway': 'auto'}
        new['next_id'] = rid + 1
        new['rules'].append(r)
    elif args.action in ('edit', 'enable', 'disable', 'delete'):
        r = selected(new, args.id)
    if args.action in ('add', 'edit'):
        for key in ('name', 'in_interface', 'target', 'protocol', 'out_interface', 'source_ip', 'gateway'):
            value = getattr(args, key)
            if value is not None:
                r[key] = value
            elif key not in r:
                raise Error('Missing --' + key.replace('_', '-'))
        if args.listen_port is not None:
            r['listen_start'], r['listen_end'] = ports(args.listen_port)
        if args.target_port is not None:
            low, high = ports(args.target_port)
            if low != high:
                raise Error('Target port must be a single port')
            r['target_port'] = low
        if 'listen_start' not in r or 'target_port' not in r:
            raise Error('Missing --listen-port or --target-port')
        # An edit gets a fresh mark when its packet mapping changes, so old NAT
        # conntrack entries cannot accidentally be accepted by the new rule.
        if args.action == 'edit':
            old = selected(state, args.id)
            mapping = ('in_interface', 'out_interface', 'source_ip', 'target', 'target_port',
                       'listen_start', 'listen_end', 'protocol', 'gateway')
            if any(r[k] != old[k] for k in mapping):
                rid = max(new.get('next_id', 1), max(x['id'] for x in new['rules']) + 1)
                if rid > LIMIT:
                    raise Error('Rule ID namespace exhausted')
                r['id'] = rid
                new['next_id'] = rid + 1
                print('Edited mapping receives new rule ID {} (previous ID {}).'.format(rid, args.id))
    elif args.action == 'delete':
        new['rules'].remove(r)
    elif args.action in ('enable', 'disable'):
        r['enabled'] = args.action == 'enable'
    return new


def choose_interface(label, live, current=None):
    for i, iface in enumerate(live, 1):
        print('{}: {} {} {}'.format(i, iface['name'], 'UP' if iface['up'] else 'DOWN', ', '.join(iface['addresses'])))
    answer = input(label + (' [' + current + ']' if current else '') + ': ').strip()
    if not answer and current:
        return current
    if answer.isdigit() and 1 <= int(answer) <= len(live):
        return live[int(answer) - 1]['name']
    return answer


def menu(args):
    while True:
        print('\nIX 中转：1 添加  2 编辑  3 列表  4 启用  5 禁用  6 删除  7 状态  8 重新应用  0 退出')
        choice = input('选择: ').strip()
        if choice == '0':
            return
        action = {'1': 'add', '2': 'edit', '3': 'list', '4': 'enable', '5': 'disable',
                  '6': 'delete', '7': 'status', '8': 'apply'}.get(choice)
        if not action:
            continue
        try:
            state = read_state()
            if action in ('list', 'status'):
                display(state)
                if action == 'status':
                    print(dumps(status(state)))
                continue
            command = argparse.Namespace(action=action, boot=False)
            current = {}
            if action in ('edit', 'enable', 'disable', 'delete'):
                display(state)
                command.id = int(input('规则 ID: '))
                current = selected(state, command.id)
            if action in ('add', 'edit'):
                live = interfaces()
                for key, label, default in [('name', '名称', ''), ('protocol', '协议 tcp/udp/both', 'both'),
                                             ('listen_port', '入口端口或范围', ''), ('target', '目标 IPv4', ''),
                                             ('target_port', '目标端口', '')]:
                    prior = current.get(key, default)
                    if key == 'listen_port' and current:
                        prior = '{}-{}'.format(current['listen_start'], current['listen_end'])
                    value = input('{} [{}]: '.format(label, prior)).strip() or str(prior)
                    setattr(command, key, value)
                command.in_interface = choose_interface('入口接口（编号或名称）', live, current.get('in_interface'))
                command.out_interface = choose_interface('出口接口（编号或名称）', live, current.get('out_interface'))
                iface = next((x for x in live if x['name'] == command.out_interface), None)
                addresses = [a.split('/')[0] for a in iface['addresses']] if iface else []
                for index, address in enumerate(addresses, 1):
                    print('{}: {}'.format(index, address))
                default = current.get('source_ip', '')
                if default not in addresses:
                    default = addresses[0] if len(addresses) == 1 else ''
                answer = input('源 IPv4（编号或地址）[{}]: '.format(default)).strip() or default
                command.source_ip = addresses[int(answer) - 1] if answer.isdigit() and 1 <= int(answer) <= len(addresses) else answer
                default = current.get('gateway', 'auto')
                command.gateway = input('网关 auto/direct/IPv4 [{}]: '.format(default)).strip() or default
            new = mutate(command, state)
            validate(new)
            display(new)
            if input('应用以上配置？[y/N]: ').strip().lower() == 'y':
                commit(state, new, args.no_systemd)
        except (Error, ValueError, KeyError) as exc:
            print('错误: ' + str(exc), file=sys.stderr)


def status(state):
    routes, rules = resources()
    return {'state': state, 'interfaces': interfaces(), 'routes': routes,
            'policy_rules': rules, 'nft_present': nft_current() is not None}


def main():
    if sys.version_info < (3, 9):
        raise Error('Python 3.9 or later is required')
    args = parse()
    if os.geteuid() != 0:
        raise Error('Run as root')
    for binary in ('ip', 'nft', 'ss'):
        if not shutil.which(binary):
            raise Error('Required command is missing: ' + binary)
    if not args.no_systemd and args.action not in ('list', 'status', 'interfaces') and not shutil.which('systemctl'):
        raise Error('systemctl is missing; --no-systemd is available for environments without systemd')
    LOCK.parent.mkdir(parents=True, exist_ok=True)
    with open(LOCK, 'a') as lock:
        fcntl.flock(lock, fcntl.LOCK_EX)
        state = read_state()
        if args.action is None:
            if not sys.stdin.isatty():
                # Python's program occupies stdin, so interaction uses the tty.
                try:
                    sys.stdin = open('/dev/tty')
                except OSError:
                    raise Error('Interactive menu needs a terminal; use a CLI action with --yes')
            return menu(args)
        if args.action == 'interfaces':
            print(dumps(interfaces()))
            return
        if args.action in ('list', 'status'):
            if args.json or args.action == 'status':
                print(dumps(state if args.action == 'list' else status(state)))
            else:
                display(state)
            return
        if not args.yes and not getattr(args, 'boot', False):
            raise Error('CLI changes require --yes; run without an action for the interactive menu')
        if args.action == 'recover':
            backup = Path(args.backup).resolve()
            saved = json.loads((backup / 'snapshot.json').read_text())
            if saved.get('version') != VERSION or saved.get('root') != ROOT or \
                    set(saved.get('files', {})) != {str(p) for p in FILES}:
                raise Error('Backup belongs to a different installation or unsupported version')
            current = nft_current()
            known = set(saved.get('known_fingerprints', []))
            if state.get('nft_fingerprint'):
                known.add(state['nft_fingerprint'])
            if current is not None and fingerprint(current) not in known:
                raise Error('Current nft table is not a recognized transaction state; refusing recovery')
            recognized = copy.deepcopy(state)
            recognized['rules'] += saved['state']['rules'] + saved.get('candidate', {}).get('rules', [])
            if current is not None:
                recognized['nft_fingerprint'] = fingerprint(current)
            check_ownership(recognized, verify_files=False)
            validate(copy.deepcopy(saved['state']))
            restore(backup, saved, args.no_systemd)
            print('Recovered: ' + str(backup))
        else:
            commit(state, mutate(args, state), args.no_systemd, getattr(args, 'boot', False))


try:
    main()
except (Error, OSError, ValueError, KeyError) as exc:
    print('Error: ' + str(exc), file=sys.stderr)
    sys.exit(1)
except KeyboardInterrupt:
    print('Cancelled.', file=sys.stderr)
    sys.exit(130)
PY
