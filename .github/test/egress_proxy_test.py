#!/usr/bin/env python3
"""Offline checks for jcode-sandbox-egress, the sandbox's only internet door.

Everything here is decided before a socket is dialled, so this runs with no
network: what is asserted is the policy, which is the part that has to be right.
"""
import json
import os
import socket
import subprocess
import sys
import tempfile
import time

ROOT = os.path.dirname(os.path.dirname(os.path.dirname(os.path.abspath(__file__))))
PROXY = os.path.join(ROOT, "private_dot_local", "bin", "executable_jcode-sandbox-egress")

FAILURES = []


def check(name, ok, detail=""):
    print(f"{'PASS' if ok else 'FAIL'}  {name}{'  ' + detail if detail else ''}")
    if not ok:
        FAILURES.append(name)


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


def start(work, allowlist_lines, tag):
    allow = os.path.join(work, f"allowlist-{tag}")
    with open(allow, "w", encoding="utf-8") as fh:
        fh.write("\n".join(allowlist_lines) + "\n")
    sock = os.path.join(work, f"proxy-{tag}.sock")
    log = os.path.join(work, f"egress-{tag}.log")
    proc = subprocess.Popen(
        [sys.executable, PROXY, "--socket", sock, "--allowlist", allow,
         "--log", log, "--session", tag],
        stdout=subprocess.DEVNULL, stderr=subprocess.PIPE,
    )
    for _ in range(100):
        if os.path.exists(sock):
            break
        if proc.poll() is not None:
            raise SystemExit(f"proxy exited: {proc.stderr.read().decode()}")
        time.sleep(0.05)
    return proc, sock, log


def main():
    with tempfile.TemporaryDirectory() as work:
        proc, sock, log = start(work, ["example.com", "localhost", "127.0.0.1"], "main")
        try:
            body = request(sock, connect_line("example.com", 443, method="GET"))
            check("plain GET is refused", body.startswith("HTTP/1.1 405"), body.splitlines()[0] if body else "")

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
            proc.terminate()
            proc.wait(timeout=5)

        with open(log, encoding="utf-8") as fh:
            audit = fh.read()
        for reason in ("non-connect", "port", "allowlist", "address"):
            check(f"audit records the {reason} refusal", f"\tdeny\t{reason}" in audit or
                  f"deny\t{reason}" in audit)

        # Fail closed: no allowlist entries means no host is reachable, and a
        # missing file means the same thing.
        proc, sock, log = start(work, [], "empty")
        try:
            body = request(sock, connect_line("example.com", 443))
            check("empty allowlist refuses everything", "X-Denied: not-allowlisted" in body,
                  body.splitlines()[0] if body else "")
        finally:
            proc.terminate()
            proc.wait(timeout=5)

        missing_sock = os.path.join(work, "missing.sock")
        proc = subprocess.Popen(
            [sys.executable, PROXY, "--socket", missing_sock,
             "--allowlist", os.path.join(work, "does-not-exist"),
             "--log", log, "--session", "missing"],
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
            proc.terminate()
            proc.wait(timeout=5)

        # "*" is the public internet, not "everything": no host check, but the
        # port, the CONNECT-only rule and the address guard all still apply.
        proc, sock, log = start(work, ["*"], "star")
        try:
            body = request(sock, connect_line("example.com", 443))
            check("star allows a public host past the allowlist",
                  "not-allowlisted" not in body, body.splitlines()[0] if body else "")

            body = request(sock, connect_line("localhost", 443))
            check("star still refuses a name resolving to loopback",
                  "X-Denied: private-address" in body, body.splitlines()[0] if body else "")

            body = request(sock, connect_line("127.0.0.1", 443))
            check("star still refuses a loopback literal",
                  "X-Denied: private-address" in body, body.splitlines()[0] if body else "")

            body = request(sock, connect_line("10.1.2.3", 443))
            check("star still refuses a private address",
                  "X-Denied: private-address" in body, body.splitlines()[0] if body else "")

            body = request(sock, connect_line("169.254.169.254", 443))
            check("star still refuses the cloud metadata address",
                  "X-Denied: private-address" in body, body.splitlines()[0] if body else "")

            body = request(sock, connect_line("example.com", 80))
            check("star still refuses a non-443 port", "X-Denied: port" in body,
                  body.splitlines()[0] if body else "")

            body = request(sock, connect_line("example.com", 443, method="GET"))
            check("star still refuses plain HTTP", body.startswith("HTTP/1.1 405"),
                  body.splitlines()[0] if body else "")

            # "Any public address" includes the two literal forms. A literal
            # cannot be refused by a name list and must not be: the guard is
            # what decides, so a public address is exactly what this allows.
            for literal in ("93.184.215.14", "2606:4700::6810:84e5"):
                body = request(sock, connect_line(literal, 443))
                check(f"star allows the public literal {literal}",
                      "X-Denied" not in body, body.splitlines()[0] if body else "")

            for literal in ("::1", "fd00::1", "fe80::1", "::ffff:127.0.0.1",
                            "::ffff:10.0.0.1", "::ffff:100.64.0.1"):
                body = request(sock, connect_line(literal, 443))
                check(f"star refuses the private literal {literal}",
                      "X-Denied: private-address" in body,
                      body.splitlines()[0] if body else "")
        finally:
            proc.terminate()
            proc.wait(timeout=5)

    if FAILURES:
        print(json.dumps({"failed": FAILURES}))
        return 1
    print("all egress proxy checks passed")
    return 0


if __name__ == "__main__":
    sys.exit(main())
