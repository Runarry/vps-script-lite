"""TCP/UDP landing servers and probes for test-ix-relay-real.sh."""

import argparse
import errno
import os
import pty
import select
import socket
import socketserver
import threading
import time
from contextlib import ExitStack
from pathlib import Path


def serve(address, port, name, ready):
    def reply(peer, payload):
        message = f"{name}|{peer[0]}|".encode() + payload
        os.write(1, message)
        return message

    class TCP(socketserver.StreamRequestHandler):
        def handle(self):
            for payload in self.rfile:
                self.wfile.write(reply(self.client_address, payload))

    class UDP(socketserver.BaseRequestHandler):
        def handle(self):
            payload, sock = self.request
            sock.sendto(reply(self.client_address, payload), self.client_address)

    with socketserver.ThreadingTCPServer((address, port), TCP) as tcp:
        with socketserver.ThreadingUDPServer((address, port), UDP) as udp:
            threading.Thread(target=tcp.serve_forever, daemon=True).start()
            ready.touch()
            udp.serve_forever()


def connect(protocol, address, port):
    kind = socket.SOCK_STREAM if protocol == "tcp" else socket.SOCK_DGRAM
    sock = socket.socket(socket.AF_INET, kind)
    sock.settimeout(1.2)
    try:
        sock.connect((address, port))
    except OSError:
        sock.close()
        raise
    return sock


def exchange(sock, label):
    sock.sendall((label + "\n").encode())
    response = sock.recv(256).decode().rstrip("\n")
    return response or "BLOCKED"


def check(protocol, port, label, result, expected):
    wanted = expected if expected == "BLOCKED" else f"{expected}|{label}"
    if result != wanted:
        raise SystemExit(f"FAIL: {protocol}/{port} {label}: wanted {wanted}, got {result}")
    print(f"PASS: {protocol}/{port} {label}: {result}", flush=True)


def probe(address, port, protocol, label, expected):
    try:
        with connect(protocol, address, port) as sock:
            result = exchange(sock, label)
    except OSError:
        result = "BLOCKED"
    check(protocol, port, label, result, expected)


def hold(address, port, label, expected, ready, resume):
    with ExitStack() as opened:
        connections = {}
        for protocol in ("tcp", "udp"):
            sock = opened.enter_context(connect(protocol, address, port))
            connections[protocol] = sock
            check(protocol, port, label, exchange(sock, label), expected)
        ready.touch()
        deadline = time.monotonic() + 20
        while not resume.exists():
            if time.monotonic() >= deadline:
                raise SystemExit(f"FAIL: timed out waiting for held flows at {port}")
            time.sleep(0.05)
        for protocol, sock in connections.items():
            try:
                result = exchange(sock, label + "-held-after")
            except OSError:
                result = "BLOCKED"
            check(protocol, port, label + "-held-after", result, "BLOCKED")


def menu(script, ingress, egress):
    steps = iter((
        ("选择: ", "1"),
        ("名称 []: ", "IX 交互选择"),
        ("协议 tcp/udp/both [both]: ", ""),
        ("入口端口或范围 []: ", "20010-20012"),
        ("目标 IPv4 []: ", "10.20.0.2"),
        ("目标端口 []: ", "2443"),
        ("入口接口（编号或名称）: ", ingress),
        ("出口接口（编号或名称）: ", egress),
        ("源 IPv4", "2"),
        ("网关 auto/direct/IPv4 [auto]: ", "direct"),
        ("应用以上配置？[y/N]: ", "y"),
        ("选择: ", "0"),
    ))
    pid, fd = pty.fork()
    if pid == 0:
        os.execvp("bash", ["bash", script, "--no-systemd"])
    reaped = False
    try:
        remaining = b""
        step = next(steps)
        deadline = time.monotonic() + 15
        while time.monotonic() < deadline:
            if not select.select([fd], [], [], 0.25)[0]:
                continue
            try:
                chunk = os.read(fd, 4096)
            except OSError as error:
                if error.errno != errno.EIO:
                    raise
                break
            if not chunk:
                break
            os.write(1, chunk)
            remaining += chunk
            if step is not None and step[0].encode() in remaining:
                earlier, remaining = remaining.split(step[0].encode(), 1)
                if step[0] == "源 IPv4" and not all(
                    entry in earlier for entry in (b"1: 10.20.0.1\r\n", b"2: 10.20.0.11\r\n")
                ):
                    raise SystemExit("FAIL: IX menu did not offer the two numbered source IPv4 addresses")
                os.write(fd, (step[1] + "\n").encode())
                step = next(steps, None)
        else:
            raise SystemExit(f"FAIL: IX menu timed out at {step}")
        _, status = os.waitpid(pid, 0)
        reaped = True
        if step is not None or status:
            raise SystemExit(f"FAIL: IX menu exited with status {status} at {step}")
    finally:
        os.close(fd)
        if not reaped:
            os.kill(pid, 15)
            os.waitpid(pid, 0)


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    actions = parser.add_subparsers(dest="action", required=True)
    server = actions.add_parser("serve")
    client = actions.add_parser("probe")
    held = actions.add_parser("hold")
    interactive = actions.add_parser("menu")
    for action in (server, client, held):
        action.add_argument("address")
        action.add_argument("port", type=int)
    server.add_argument("name")
    server.add_argument("ready", type=Path)
    client.add_argument("protocol", choices=("tcp", "udp"))
    for action in (client, held):
        action.add_argument("label")
        action.add_argument("expected")
    held.add_argument("ready", type=Path)
    held.add_argument("resume", type=Path)
    for argument in ("script", "ingress", "egress"):
        interactive.add_argument(argument)
    args = vars(parser.parse_args())
    action = args.pop("action")
    {"serve": serve, "probe": probe, "hold": hold, "menu": menu}[action](**args)


if __name__ == "__main__":
    main()
