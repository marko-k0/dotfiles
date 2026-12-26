#!/usr/bin/env python3
"""Checks for jcode-sandbox-egress, the sandbox's only internet door.

The policy is asserted against the module's own decisions (no sockets, no
resolver), and one live tunnel over loopback proves that bytes cross and that a
quiet transfer is not cut by the connect deadline. Nothing here reaches the
internet: the tunnel case dials a listener this script just opened, which is why
the proxy is started with `--allow-private-destinations`.
"""
import importlib.util
import ipaddress
import json
import os
import socket
import subprocess
import sys
import tempfile
import time
from importlib.machinery import SourceFileLoader

# Importing the proxy writes a __pycache__ next to it, and the file it imports
# has no .py suffix, so the cache lands in the checkout under a mangled name.
# The test has no use for bytecode and should not leave files behind.
sys.dont_write_bytecode = True

ROOT = os.path.dirname(os.path.dirname(os.path.dirname(os.path.abspath(__file__))))
PROXY = os.path.join(ROOT, "private_dot_local", "bin", "executable_jcode-sandbox-egress")

FAILURES = []


def check(name, ok, detail=""):
    print(f"{'PASS' if ok else 'FAIL'}  {name}{'  ' + detail if detail else ''}")
    if not ok:
        FAILURES.append(name)


def load_proxy():
    """Import the proxy as a module so its decisions can be called directly.

    The file has no `.py` suffix, so the loader is named explicitly.
    """
    loader = SourceFileLoader("jcode_sandbox_egress", PROXY)
    spec = importlib.util.spec_from_loader(loader.name, loader)
    if spec is None:
        raise SystemExit(f"cannot load {PROXY}")
    module = importlib.util.module_from_spec(spec)
    loader.exec_module(module)
    return module


def request(sock_path, payload):
    client = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
    client.settimeout(5)
    client.connect(sock_path)
    client.sendall(payload)
    chunks = []
    try:
        while True:
            data = client.recv(4096)
            if not data:
                break
            chunks.append(data)
    except TimeoutError:
        pass
    client.close()
    return b"".join(chunks).decode("latin-1")


def connect_line(host, port, method="CONNECT"):
    if method == "CONNECT":
        return f"CONNECT {host}:{port} HTTP/1.1\r\nHost: {host}:{port}\r\n\r\n".encode()
    return f"{method} http://{host}/ HTTP/1.1\r\nHost: {host}\r\n\r\n".encode()


def start(work, allowlist_lines, tag, extra=()):
    allow = os.path.join(work, f"allowlist-{tag}")
    with open(allow, "w", encoding="utf-8") as fh:
        fh.write("\n".join(allowlist_lines) + ("\n" if allowlist_lines else ""))
    sock = os.path.join(work, f"proxy-{tag}.sock")
    log = os.path.join(work, f"egress-{tag}.log")
    proc = subprocess.Popen(
        [sys.executable, PROXY, "--socket", sock, "--allowlist", allow,
         "--log", log, "--session", tag, *extra],
        stdout=subprocess.DEVNULL, stderr=subprocess.PIPE,
    )
    for _ in range(100):
        if os.path.exists(sock):
            break
        if proc.poll() is not None:
            raise SystemExit(f"proxy exited: {proc.stderr.read().decode()}")
        time.sleep(0.05)
    return proc, sock, log


def stop(proc):
    proc.terminate()
    proc.wait(timeout=5)


def check_policy(proxy):
    """Pure decisions: no resolver, no socket, no network."""
    with tempfile.TemporaryDirectory() as work:
        def write(lines):
            path = os.path.join(work, "allowlist")
            with open(path, "w", encoding="utf-8") as fh:
                fh.write("\n".join(lines) + "\n")
            return path

        exact, suffix, allow_all = proxy.load_allowlist(
            write(["Example.COM", ".corp.example", "*.wild.example", "*"]))
        check("allowlist keeps a bare * as allow-all", allow_all)
        check("allowlist lowercases exact entries", "example.com" in exact)
        check("allowlist turns .corp.example into a suffix", ".corp.example" in suffix)
        check("allowlist turns *.wild.example into a suffix", ".wild.example" in suffix)

        exact, suffix, allow_all = proxy.load_allowlist(write(["# comment", ""]))
        check("an empty allowlist denies everything",
              not exact and not suffix and not allow_all)
        check("a missing allowlist file denies everything",
              proxy.load_allowlist(os.path.join(work, "does-not-exist")) == (set(), set(), False))

        exact, suffix, _ = proxy.load_allowlist(write(["example.com", ".corp.example"]))
        check("exact entry allows the host", proxy.host_allowed("example.com", exact, suffix, False))
        check("exact entry does not allow a subdomain",
              not proxy.host_allowed("api.example.com", exact, suffix, False))
        check("suffix entry allows a subdomain",
              proxy.host_allowed("api.corp.example", exact, suffix, False))
        check("suffix entry does not allow the bare domain",
              not proxy.host_allowed("corp.example", exact, suffix, False))
        check("a bare * allows any host", proxy.host_allowed("anything.test", set(), set(), True))

    allowed = ["93.184.215.14", "1.1.1.1", "2606:4700::6810:84e5"]
    refused = ["127.0.0.1", "127.1.2.3", "0.0.0.0", "10.1.2.3", "172.16.0.1",
               "192.168.1.1", "169.254.169.254", "100.64.0.1", "100.127.255.254",
               "224.0.0.1", "240.0.0.1", "::1", "fd00::1", "fe80::1",
               "::ffff:127.0.0.1", "::ffff:10.0.0.1", "::ffff:100.64.0.1"]
    for literal in allowed:
        check(f"guard allows the public address {literal}",
              proxy.address_allowed(ipaddress.ip_address(literal)))
    for literal in refused:
        check(f"guard refuses the private address {literal}",
              not proxy.address_allowed(ipaddress.ip_address(literal)))


def check_live(work):
    """Decisions taken before a dial: these answer with no network at all."""
    proc, sock, log = start(work, ["example.com", "localhost", "127.0.0.1"], "main")
    try:
        body = request(sock, connect_line("example.com", 443, method="GET"))
        check("plain GET is refused", body.startswith("HTTP/1.1 405"),
              body.splitlines()[0] if body else "")

        body = request(sock, connect_line("example.com", 80))
        check("port 80 is refused", "X-Denied: port" in body, body.splitlines()[0] if body else "")

        body = request(sock, connect_line("not-listed.example", 443))
        check("unlisted host is refused", "X-Denied: not-allowlisted" in body,
              body.splitlines()[0] if body else "")

        body = request(sock, connect_line("localhost", 443))
        check("allowlisted name resolving to loopback is refused",
              "X-Denied: private-address" in body, body.splitlines()[0] if body else "")

        body = request(sock, connect_line("127.0.0.1", 443))
        check("allowlisted loopback literal is refused",
              "X-Denied: private-address" in body, body.splitlines()[0] if body else "")

        body = request(sock, connect_line("10.0.0.1", 443))
        check("allowlisted private address is refused",
              "X-Denied: not-allowlisted" in body, body.splitlines()[0] if body else "")
    finally:
        stop(proc)

    with open(log, encoding="utf-8") as fh:
        audit = fh.read()
    for reason in ("non-connect", "port", "allowlist", "address"):
        check(f"audit records the {reason} refusal",
              f"deny\t{reason}" in audit)

    # Fail closed: no allowlist entries means no host is reachable.
    proc, sock, log = start(work, [], "empty")
    try:
        body = request(sock, connect_line("example.com", 443))
        check("empty allowlist refuses everything", "X-Denied: not-allowlisted" in body,
              body.splitlines()[0] if body else "")
    finally:
        stop(proc)

    missing_sock = os.path.join(work, "missing.sock")
    proc = subprocess.Popen(
        [sys.executable, PROXY, "--socket", missing_sock,
         "--allowlist", os.path.join(work, "does-not-exist"),
         "--log", os.path.join(work, "missing.log"), "--session", "missing"],
        stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL,
    )
    try:
        for _ in range(100):
            if os.path.exists(missing_sock):
                break
            time.sleep(0.05)
        body = request(missing_sock, connect_line("example.com", 443))
        check("missing allowlist file refuses everything",
              "X-Denied: not-allowlisted" in body, body.splitlines()[0] if body else "")
    finally:
        stop(proc)

    # "*" is the public internet, not "everything": the port and CONNECT rules
    # still decide, and the address guard still refuses what it always refuses.
    proc, sock, log = start(work, ["*"], "star")
    try:
        body = request(sock, connect_line("example.com", 80))
        check("star still refuses a non-443 port", "X-Denied: port" in body,
              body.splitlines()[0] if body else "")

        body = request(sock, connect_line("example.com", 443, method="GET"))
        check("star still refuses plain HTTP", body.startswith("HTTP/1.1 405"),
              body.splitlines()[0] if body else "")

        for literal in ("127.0.0.1", "10.1.2.3", "169.254.169.254", "::1",
                        "fd00::1", "::ffff:127.0.0.1"):
            body = request(sock, connect_line(literal, 443))
            check(f"star refuses the private literal {literal}",
                  "X-Denied: private-address" in body, body.splitlines()[0] if body else "")
    finally:
        stop(proc)


def check_tunnel(work):
    """A real tunnel over loopback: bytes cross, and idleness does not kill it."""
    upstream = socket.socket(socket.AF_INET, socket.SOCK_STREAM)
    upstream.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1)
    upstream.bind(("127.0.0.1", 0))
    upstream.listen(1)
    upstream.settimeout(10)
    port = upstream.getsockname()[1]

    proc, sock, log = start(work, ["*"], "tunnel",
                            extra=("--allow-private-destinations",
                                   "--allow-port", str(port),
                                   "--connect-timeout", "1"))
    client = None
    server_side = None
    audit = ""
    try:
        client = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
        client.settimeout(10)
        client.connect(sock)
        client.sendall(connect_line("127.0.0.1", port))
        reply = b""
        while b"\r\n\r\n" not in reply:
            chunk = client.recv(4096)
            if not chunk:
                break
            reply += chunk
        check("the tunnel is established", reply.startswith(b"HTTP/1.1 200"),
              reply.split(b"\r\n")[0].decode("latin-1", "replace"))

        server_side, _ = upstream.accept()
        server_side.settimeout(10)

        # The connect deadline is 1s here. A tunnel that kept it would be torn
        # down while quiet, which is the regression this pins.
        time.sleep(2.0)

        client.sendall(b"ping-through-the-tunnel")
        received = b""
        while len(received) < len(b"ping-through-the-tunnel"):
            chunk = server_side.recv(4096)
            if not chunk:
                break
            received += chunk
        check("client bytes reach the upstream", received == b"ping-through-the-tunnel",
              received[:40].decode("latin-1", "replace"))

        server_side.sendall(b"pong-back")
        back = b""
        while len(back) < len(b"pong-back"):
            chunk = client.recv(4096)
            if not chunk:
                break
            back += chunk
        check("upstream bytes reach the client", back == b"pong-back",
              back[:40].decode("latin-1", "replace"))

        # The audit line is written when the tunnel closes, so close both ends
        # and give the handler a moment before the proxy is stopped.
        client.close()
        client = None
        server_side.close()
        server_side = None
        deadline = time.time() + 5
        while time.time() < deadline:
            with open(log, encoding="utf-8") as fh:
                audit = fh.read()
            if "allow\t127.0.0.1" in audit:
                break
            time.sleep(0.05)
    finally:
        for sock_obj in (client, server_side, upstream):
            if sock_obj is not None:
                sock_obj.close()
        stop(proc)

    check("audit records the allowed tunnel", "allow\t127.0.0.1" in audit)
    sent = str(len(b"ping-through-the-tunnel"))
    received = str(len(b"pong-back"))
    counts = [line.split("\t")[-3:-1]
              for line in audit.splitlines() if "allow\t" in line]
    check("audit carries both byte counts on one line",
          any(pair == [sent, received] for pair in counts), json.dumps(counts))


def main():
    proxy = load_proxy()
    check_policy(proxy)
    with tempfile.TemporaryDirectory() as work:
        check_live(work)
        check_tunnel(work)

    if FAILURES:
        print(json.dumps({"failed": FAILURES}))
        return 1
    print("all egress proxy checks passed")
    return 0


if __name__ == "__main__":
    sys.exit(main())
