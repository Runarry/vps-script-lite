"""Read networkctl's inventory and select active DNS configuration targets."""

import ipaddress
import json
import os
import re
import shlex
import sys
from collections import defaultdict
from pathlib import Path


NETWORK_DIRS = (
    "/lib/systemd/network",
    "/usr/lib/systemd/network",
    "/usr/local/lib/systemd/network",
    "/run/systemd/network",
    "/etc/systemd/network",
)
DROPIN = "90-vpsctl-dns.conf"
DYNAMIC_SOURCES = {"DHCPv4", "DHCPv6", "NDisc"}
VPN_TYPES = {"tun", "tap", "wireguard", "xfrm", "ppp"}
OFFLINE = {"missing", "off", "no-carrier", "dormant"}
TRUE = {"true", "yes", "on", "1"}
FALSE = {"false", "no", "off", "0"}


class Conflict(Exception):
    """The current upstream cannot be replaced by the managed drop-in."""


def mapped(root, logical):
    return root / str(logical).lstrip("/")


def assignments(path):
    """Network files allow repeated sections/keys and backslash continuations."""
    section = continued = ""
    with path.open(encoding="utf-8-sig") as source:
        for raw in source:
            line = raw.strip()
            if not line or line.startswith(("#", ";")):
                continue
            line = continued + line
            if line.endswith("\\"):
                continued = line[:-1] + " "
                continue
            continued = ""
            if line.startswith("[") and line.endswith("]"):
                section = line[1:-1]
            elif "=" in line:
                key, value = line.split("=", 1)
                yield section, key.strip(), value.strip()


def profile_settings(root, profile):
    # Like networkd, choose the highest-priority file for each drop-in name,
    # then apply the winning files in lexical order after the main file.
    dropins = {}
    for directory in NETWORK_DIRS:
        location = mapped(root, directory) / (profile.name + ".d")
        try:
            for file in location.iterdir():
                if file.name.endswith(".conf") and not file.name.startswith("."):
                    dropins[file.name] = file
        except FileNotFoundError:
            continue

    network = {}
    static = set()
    later = {}
    for basename, path in [("", mapped(root, profile)), *sorted(dropins.items())]:
        for section, key, value in assignments(path):
            if section == "Network":
                if key == "DNS":
                    if value:
                        static.update(shlex.split(value))
                    else:
                        static.clear()
                else:
                    network[key] = value.lower()
            if section in ("DHCP", "DHCPv4") and key == "UseDNS" and value.lower() in TRUE | FALSE:
                network[section + ".UseDNS"] = value.lower()
            # [DHCP] supplies only defaults when [DHCPv4]/[DHCPv6] specify UseDNS.
            if (basename > DROPIN and section in ("DHCPv4", "DHCPv6", "IPv6AcceptRA")
                    and key in ("UseDNS", "UseDNR")):
                later[section, key] = (value.lower(), path.name)
    return network, static, later


def dynamic_profile(network):
    dhcp = network.get("DHCP")
    if dhcp in TRUE or dhcp in ("ipv4", "ipv6", "both", "v4", "v6"):
        return True
    if network.get("LinkLocalAddressing") in FALSE | {"ipv4"}:
        return False
    accept_ra = network.get("IPv6AcceptRA")
    if accept_ra:
        return accept_ra in TRUE
    # networkd normally accepts RA on a host, except on bridge/bond ports and
    # when the interface is configured as an IPv6 router.
    return not (network.get("Bridge") or network.get("Bond")
                or network.get("IPForward") in TRUE | {"ipv6"}
                or network.get("IPv6Forwarding") in TRUE
                or network.get("IPv6SendRA") in TRUE)


def address(token):
    token = token.partition("#")[0]
    if token.startswith("["):
        token = token[1:].split("]", 1)[0]
    elif "." in token and token.count(":") == 1:
        token = token.split(":", 1)[0]
    return ipaddress.ip_address(token.partition("%")[0])


def legacy_dns(root, index, kind):
    file = root / "run/systemd/netif" / kind / str(index)
    try:
        return [address(item) for _, key, value in assignments(file)
                if key == "DNS" for item in value.split()]
    except FileNotFoundError:
        return []


def legacy_dynamic_dns(root, index, network, static):
    # 249 serializes static/runtime DNS first, then the complete DHCPv4 DNS
    # option, DHCPv6, and finally RDNSS. Its JSON does not report ConfigSource.
    use_dns = network.get("DHCPv4.UseDNS", network.get("DHCP.UseDNS"))
    if network.get("DHCP") not in TRUE | {"both", "ipv4", "v4"} or use_dns in FALSE:
        return set()
    lease = legacy_dns(root, index, "leases")
    published = legacy_dns(root, index, "links")
    if not lease:
        return set()
    positions = [i for i in range(len(published)) if published[i:i + len(lease)] == lease]
    if len(positions) != 1:
        return set()
    first = positions[0]
    configured = {address(token) for token in static}
    # A repeated address in the prefix is also supplied statically/by a runtime
    # client and cannot be removed by turning off learned DNS.
    return set(published[first:]) - set(published[:first]) - configured


def reject(name, extras, source):
    if extras:
        ips = " ".join(str(ip) for ip in sorted(extras, key=str))
        raise Conflict(f"接口 {name} 的额外 DNS {ips} 来自{source}")


def link_identity(link):
    name = link["Name"]
    state = link.get("AdministrativeState") or link["SetupState"]
    if not name or any(c.isspace() for c in name):
        raise ValueError(f"无法识别接口名称 {name!r}")
    profile = Path(link.get("NetworkFile") or "")
    target = ""
    if (str(profile.parent) in NETWORK_DIRS and re.fullmatch(r"[A-Za-z0-9_@:+.\-]+\.network", profile.name)):
        target = f"/etc/systemd/network/{profile.name}.d/{DROPIN}"
    return name, state, profile, target


def discover(root, interfaces, candidates):
    resolved = {}
    with os.fdopen(3) as records:
        for line in records:
            if not line.strip():
                continue
            index, name, ips = line.rstrip("\n").split("\t")
            resolved[int(index), name] = {ipaddress.ip_address(ip) for ip in ips.split()}
    profiles = {}
    for link in interfaces:
        name, state, profile, target = link_identity(link)
        index = link["Index"]
        extras = resolved.pop((index, name), set()) - candidates
        if not target or state not in {"configured", "configuring"}:
            reject(name, extras, "未确认的管理器或链路配置")
            continue
        if any(link.get(key) in VPN_TYPES for key in ("Kind", "Type", "Driver")):
            reject(name, extras, "VPN 链路")
            continue
        if link.get("Type") in {"loopback", "can"}:
            reject(name, extras, "不使用 DHCP 或路由通告的链路")
            continue
        if not extras and link.get("OperationalState") in OFFLINE:
            continue
        if profile not in profiles:
            profiles[profile] = profile_settings(root, profile)
        network, static, later = profiles[profile]
        sources = defaultdict(set)
        for item in link.get("DNS", []):
            ip = ipaddress.ip_address(bytes(item["Address"]))
            sources[ip].add(item.get("ConfigSource"))
        for resolver in link.get("DNR", []):
            for packed in resolver.get("Addresses", []):
                sources[ipaddress.ip_address(bytes(packed))].add(resolver.get("ConfigSource"))
        legacy = set()
        if extras and "AdministrativeState" not in link:
            legacy = legacy_dynamic_dns(root, index, network, static)
        for ip in extras:
            if ip not in legacy and (not sources[ip] or not sources[ip] <= DYNAMIC_SOURCES):
                reject(name, {ip}, "静态配置或无法确认的来源")
        if dynamic_profile(network) or any(s & DYNAMIC_SOURCES for s in sources.values()):
            for (section, key), (value, filename) in later.items():
                if value not in FALSE:
                    raise Conflict(f"接口 {name} 的 {filename} 会覆盖 [{section}] {key}=no")
            print(name, state, target, sep="\t")
    for (_, name), ips in resolved.items():
        reject(name, ips - candidates, "未确认的管理器")


def main():
    root, action, *args = sys.argv[1:]
    interfaces = json.load(sys.stdin)["Interfaces"]
    if not isinstance(interfaces, list):
        raise ValueError("Interfaces 字段无效")
    if action == "discover":
        discover(Path(root), interfaces, {ipaddress.ip_address(ip) for ip in args})
    else:
        for link in interfaces:
            name, state, _, target = link_identity(link)
            if action == "waiting":
                if name in args and state not in {"unmanaged", "linger"}:
                    print(name, state, target, sep="\t")
            elif target in args and state not in {"unmanaged", "linger"} and link.get("OperationalState") not in OFFLINE:
                print(name, state, target, sep="\t")


if __name__ == "__main__":
    try:
        main()
    except Conflict as error:
        print(error, file=sys.stderr)
        sys.exit(3)
    except (KeyError, OSError, TypeError, ValueError) as error:
        print(f"无法读取 systemd-networkd 配置或链路状态：{error}", file=sys.stderr)
        sys.exit(20)
