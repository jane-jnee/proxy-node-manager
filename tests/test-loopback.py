"""Check a generated two-node sing-box fixture using IPv4 loopback only.

Usage: python test-loopback.py /path/to/sing-box fixture.json
"""

import json
import socket
import struct
import subprocess
import sys
import tempfile
import time
from contextlib import ExitStack
from pathlib import Path


HOST = "127.0.0.1"
EXPECTED = {
    "pnm-socks-1111111111111111": HOST,
    "pnm-socks-2222222222222222": "127.0.0.2",
}
FLAGS = getattr(subprocess, "CREATE_NO_WINDOW", 0)


def read_exact(sock, size):
    data = bytearray()
    while len(data) < size:
        part = sock.recv(size - len(data))
        if not part:
            raise RuntimeError("unexpected EOF")
        data.extend(part)
    return bytes(data)


def connect_client(proc, port):
    deadline = time.monotonic() + 8
    while proc.poll() is None:
        try:
            return socket.create_connection((HOST, port), timeout=5)
        except ConnectionRefusedError:
            if time.monotonic() >= deadline:
                raise
            time.sleep(0.05)
    raise RuntimeError(f"sing-box exited during startup ({proc.returncode})")


def check_node(proc, tag, port, server):
    with connect_client(proc, port) as client:
        client.sendall(b"\x05\x01\x00")
        if read_exact(client, 2) != b"\x05\x00":
            raise RuntimeError(f"{tag} failed SOCKS5 negotiation")
        addr = socket.inet_aton(HOST) + struct.pack("!H", server.getsockname()[1])
        client.sendall(b"\x05\x01\x00\x01" + addr)
        reply = read_exact(client, 4)
        if reply[:3] != b"\x05\x00\x00":
            raise RuntimeError(f"{tag} SOCKS5 CONNECT failed ({reply.hex()})")
        size = read_exact(client, 1)[0] if reply[3] == 3 else {1: 4, 4: 16}[reply[3]]
        read_exact(client, size + 2)
        message = tag.encode("ascii")
        client.sendall(message)
        peer, (source, _) = server.accept()
        with peer:
            peer.settimeout(5)
            peer.sendall(read_exact(peer, len(message)))
            if read_exact(client, len(message)) != message:
                raise RuntimeError(f"{tag} echo mismatch")
            if source != EXPECTED[tag]:
                raise RuntimeError(f"{tag} expected {EXPECTED[tag]}, got {source}")
            print(f"PASS {tag} -> {source} (TCP echo)")


def run(binary, config, folder, server):
    nodes = config["inbounds"]
    if (len(nodes) != 2 or {n["tag"] for n in nodes} != set(EXPECTED)
            or any(n["type"] != "socks" or n.get("users") for n in nodes)
            or any(o["type"] != "direct" for o in config["outbounds"])
            or set(config) - {"log", "inbounds", "outbounds", "route", "dns"}
            or config.get("route", {}).get("rule_set")
            or any(s.get("type") != "local" for s in config.get("dns", {}).get("servers", []))):
        raise ValueError("use the isolated, two-node local test fixture only")
    config["log"] = {"level": "warn"}
    for source in EXPECTED.values():
        with socket.socket(socket.AF_INET, socket.SOCK_STREAM) as probe:
            try:
                probe.bind((source, 0))
            except OSError as exc:
                raise RuntimeError(f"system cannot bind {source}, use a Linux test host") from exc

    # Reserve distinct ports until the config has passed the parser.
    with ExitStack() as reserved:
        for node in nodes:
            sock = reserved.enter_context(socket.socket(socket.AF_INET, socket.SOCK_STREAM))
            sock.bind((HOST, 0))
            node.update(listen=HOST, listen_port=sock.getsockname()[1])
        (folder / "config.json").write_text(json.dumps(config), encoding="utf-8")
        subprocess.run([binary, "check", "-c", "config.json"], cwd=folder,
                       timeout=10, check=True, creationflags=FLAGS)

    proc = subprocess.Popen([binary, "run", "-c", "config.json"], cwd=folder,
                            stdin=subprocess.DEVNULL, creationflags=FLAGS)
    try:
        for node in nodes:
            check_node(proc, node["tag"], node["listen_port"], server)
    finally:
        if proc.poll() is None:
            proc.terminate()
        try:
            proc.wait(timeout=5)
        except subprocess.TimeoutExpired:
            proc.kill()
            proc.wait()


if __name__ == "__main__":
    if len(sys.argv) != 3:
        sys.exit("usage: test-loopback.py /path/to/sing-box fixture.json")
    fixture = json.loads(Path(sys.argv[2]).read_text(encoding="utf-8-sig"))
    with tempfile.TemporaryDirectory() as tmp, socket.socket(socket.AF_INET, socket.SOCK_STREAM) as listener:
        listener.bind((HOST, 0))
        listener.listen()
        listener.settimeout(5)
        run(str(Path(sys.argv[1]).resolve(strict=True)), fixture, Path(tmp), listener)
