#!/usr/bin/env python3
"""Checks for jcode-sandbox-egress, the sandbox's only internet door.

The policy is asserted against the module's own decisions (no sockets, no
resolver), and one live tunnel over loopback proves that bytes cross and that a
quiet transfer is not cut by the connect deadline. Nothing here reaches the
internet: the tunnel case dials a listener this script just opened, which is why
the proxy is started with `--allow-private-destinations`.

The listener itself is checked twice: a unix socket, which is how these checks
drive it, and a loopback port chosen by the kernel, which is the form the sandbox
uses (ai-jail forwards host loopback ports into the namespace and nothing else,
so a path socket cannot cross).
"""
import importlib.util
import ipaddress
import json
import os
import socket
import struct
import subprocess
import sys
import tempfile
import threading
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


def audit_has(path, needle, timeout=3.0):
    """Read the audit log until the line shows up, or the budget runs out.

    The proxy writes a decision before it answers, so the line is normally there
    when the reply arrives. This still reads with a budget: the assertion is
    about the record existing, not about the filesystem keeping up with a
    connection another process just handled.
    """
    deadline = time.monotonic() + timeout
    while True:
        try:
            with open(path, encoding="utf-8") as fh:
                if needle in fh.read():
                    return True
        except OSError:
            pass
        if time.monotonic() >= deadline:
            return False
        time.sleep(0.05)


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
               "::ffff:127.0.0.1", "::ffff:10.0.0.1", "::ffff:100.64.0.1",
               # Addresses that carry an IPv4 address inside an IPv6 one. A host
               # with NAT64 would otherwise reach RFC1918 through the prefix.
               "::ffff:169.254.169.254", "64:ff9b::a00:1", "64:ff9b:1::a00:1",
               "2002:7f00:1::"]
    for literal in allowed:
        check(f"guard allows the public address {literal}",
              proxy.address_allowed(ipaddress.ip_address(literal)))
    for literal in refused:
        check(f"guard refuses the private address {literal}",
              not proxy.address_allowed(ipaddress.ip_address(literal)))


def check_log_fields(proxy):
    """The audit log is tab separated and line oriented: neither may be forged."""
    fields = ["session", "PRI\tdeny\tallowlist\tvictim", "line\rwith\rreturns",
              "null\x00and\x1bbell", """quote"""]
    rendered = [proxy.log_field(f) for f in fields]
    check("a tab in a field is escaped", "\t" not in rendered[1], rendered[1])
    check("a carriage return is escaped", "\r" not in rendered[2], rendered[2])
    check("other control characters are escaped",
          "\x00" not in rendered[3] and "\x1b" not in rendered[3], rendered[3])
    check("an escaped field is still readable",
          rendered[1].startswith("PRI") and "deny" in rendered[1], rendered[1])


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

        # A head that never reaches its blank line inside the budget used to be
        # forwarded as if it were a finished CONNECT, upstream headers and all.
        many = (b"CONNECT example.com:443 HTTP/1.1\r\n"
                + b"X-Pad: y\r\n" * 200 + b"\r\n")
        body = request(sock, many)
        check("an over-long head is refused with 431",
              body.startswith("HTTP/1.1 431"), body.splitlines()[0] if body else "")

        # The line limit is not the size limit: 40 short headers are under it and
        # still add up to more than the byte budget.
        fat = b"CONNECT example.com:443 HTTP/1.1\r\n"
        fat += b"".join(b"X-Pad%d: %s\r\n" % (n, b"y" * 480) for n in range(40))
        fat += b"\r\n"
        body = request(sock, fat)
        check("a head over the byte budget is refused with 431",
              body.startswith("HTTP/1.1 431"), body.splitlines()[0] if body else "")

        # The audit log is the record of what happened; a request line that
        # carries tabs must not be able to add a row that did not.
        request(sock, b"PRI\tdeny\tallowlist\tvictim\r\nHost: x\r\n\r\n")
    finally:
        stop(proc)

    with open(log, encoding="utf-8") as fh:
        audit = fh.read()
    for reason in ("non-connect", "port", "allowlist", "address", "headers"):
        check(f"audit records the {reason} refusal",
              f"deny\t{reason}" in audit)
    forged = [row for row in audit.splitlines() if "deny\tallowlist\tvictim" in row]
    check("a request line cannot forge an audit row", not forged,
          json.dumps(forged[:1]))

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

        # The audit line is written when the decision is made; the byte counts
        # arrive in a close line once the tunnel ends, so close both ends and
        # give the handler a moment before the proxy is stopped.
        client.close()
        client = None
        server_side.close()
        server_side = None
        deadline = time.time() + 5
        while time.time() < deadline:
            with open(log, encoding="utf-8") as fh:
                audit = fh.read()
            if "close\t127.0.0.1" in audit:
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
              for line in audit.splitlines() if "close\t" in line]
    check("the close line carries both byte counts",
          any(pair == [sent, received] for pair in counts), json.dumps(counts))


def read_response(sock, split=True):
    """Read the proxy's 200 reply, leaving anything after it alone."""
    reply = b""
    while b"\r\n\r\n" not in reply:
        chunk = sock.recv(4096)
        if not chunk:
            break
        reply += chunk
    if not split:
        return reply
    head, _, rest = reply.partition(b"\r\n\r\n")
    return head, rest


def listener():
    sock = socket.socket(socket.AF_INET, socket.SOCK_STREAM)
    sock.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1)
    sock.bind(("127.0.0.1", 0))
    sock.listen(1)
    sock.settimeout(10)
    return sock, sock.getsockname()[1]


def check_tunnel_edges(work):
    """The two framing cases a pump that ignores TCP semantics gets wrong."""
    payload = b"first-flight-pipelined-with-connect"
    upstream, port = listener()
    proc, sock, log = start(work, ["*"], "pipelined",
                            extra=("--allow-private-destinations",
                                   "--allow-port", str(port), "--connect-timeout", "1"))
    client = None
    server_side = None
    try:
        client = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
        client.settimeout(10)
        client.connect(sock)
        # One write: the CONNECT head and the first bytes of the tunnel together.
        # A buffered reader holds the tail and the tunnel then carries nothing.
        client.sendall(connect_line("127.0.0.1", port) + payload)
        head, rest = read_response(client)
        check("the tunnel is established", head.startswith(b"HTTP/1.1 200"),
              head.split(b"\r\n")[0].decode("latin-1", "replace"))
        server_side, _ = upstream.accept()
        server_side.settimeout(10)
        got = rest
        while len(got) < len(payload):
            chunk = server_side.recv(4096)
            if not chunk:
                break
            got += chunk
        check("bytes pipelined with the CONNECT reach the upstream", got == payload,
              got[:48].decode("latin-1", "replace"))
    finally:
        for sock_obj in (client, server_side, upstream):
            if sock_obj is not None:
                sock_obj.close()
        stop(proc)

    # A client that half-closes has finished sending, not finished reading: the
    # response still has to arrive. Tearing both sockets down on EOF loses it.
    upstream, port = listener()
    proc, sock, log = start(work, ["*"], "halfclose",
                            extra=("--allow-private-destinations",
                                   "--allow-port", str(port), "--connect-timeout", "1"))
    client = None
    server_side = None
    reply = b""
    try:
        client = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
        client.settimeout(10)
        client.connect(sock)
        client.sendall(connect_line("127.0.0.1", port)
                       + b"a-request-whose-body-ends-here")
        # Half-close before reading: the point is that a client which finished
        # sending still receives its answer, so the close has to come first.
        client.shutdown(socket.SHUT_WR)
        head, rest = read_response(client)
        check("the half-close tunnel is established", head.startswith(b"HTTP/1.1 200"),
              head.split(b"\r\n")[0].decode("latin-1", "replace"))
        server_side, _ = upstream.accept()
        server_side.settimeout(10)
        seen = rest
        while True:
            chunk = server_side.recv(4096)
            if not chunk:
                break
            seen += chunk
        check("the upstream sees the client's half-close",
              seen == b"a-request-whose-body-ends-here",
              seen[:48].decode("latin-1", "replace"))
        server_side.sendall(b"response-after-half-close")
        while len(reply) < len(b"response-after-half-close"):
            chunk = client.recv(4096)
            if not chunk:
                break
            reply += chunk
        check("the response survives the client's half-close",
              reply == b"response-after-half-close",
              reply[:48].decode("latin-1", "replace") or "(nothing came back)")
    finally:
        for sock_obj in (client, server_side, upstream):
            if sock_obj is not None:
                sock_obj.close()
        stop(proc)


def check_reset(work):
    """An upstream reset has to release both directions, not half of one."""
    upstream, port = listener()
    proc, sock, log = start(work, ["*"], "reset",
                            extra=("--allow-private-destinations",
                                   "--allow-port", str(port), "--connect-timeout", "1"))
    client = None
    audit = ""
    try:
        client = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
        client.settimeout(10)
        client.connect(sock)
        client.sendall(connect_line("127.0.0.1", port))
        head, _ = read_response(client)
        check("the reset tunnel is established", head.startswith(b"HTTP/1.1 200"),
              head.split(b"\r\n")[0].decode("latin-1", "replace"))
        server_side, _ = upstream.accept()
        # A close with SO_LINGER 0 sends a reset, which is not an orderly EOF.
        server_side.setsockopt(socket.SOL_SOCKET, socket.SO_LINGER,
                               struct.pack("ii", 1, 0))
        server_side.close()
        # The handler must return on its own: if the reset only half-closed, the
        # forward pump stays blocked in recv and the close line never lands.
        deadline = time.time() + 5
        while time.time() < deadline:
            with open(log, encoding="utf-8") as fh:
                audit = fh.read()
            if "close\t127.0.0.1" in audit:
                break
            time.sleep(0.05)
        check("the tunnel is logged as closed after a reset",
              "close\t127.0.0.1" in audit, audit.splitlines()[-1] if audit else "(no log)")
    finally:
        if client is not None:
            client.close()
        upstream.close()
        stop(proc)


def check_high_fd(proxy):
    """The pump has to work past FD_SETSIZE, which select() refuses.

    A busy session reaches descriptor numbers above 1024 with a few hundred
    tunnels, and the old select() call failed there after the 200 had been
    sent. Here a real socket is pushed above the limit and pumped.
    """
    import resource

    fd_target = 1100
    # Room for the sockets the check itself opens on top of the one it pushes
    # there: without it a limit raised to exactly 1100 fails with EMFILE, and
    # that used to abort every remaining test rather than skipping.
    headroom = 64
    soft, hard = resource.getrlimit(resource.RLIMIT_NOFILE)
    needed = fd_target + headroom
    if hard != resource.RLIM_INFINITY and hard < needed:
        print(f"SKIP  the pump past FD_SETSIZE (hard limit {hard} < {needed})")
        return
    try:
        resource.setrlimit(resource.RLIMIT_NOFILE, (needed, hard))
        raised, _ = resource.getrlimit(resource.RLIMIT_NOFILE)
    except (ValueError, OSError):
        print("SKIP  the pump past FD_SETSIZE (cannot raise the file limit)")
        return
    if raised < needed:
        print(f"SKIP  the pump past FD_SETSIZE (limit only reaches {raised})")
        return

    pairs = []
    src = peer = dst = sink = wake_r = wake_w = None
    try:
        # Kept, not dropped: an unreferenced pair is collected and its
        # descriptors reused, so the numbers would never climb.
        while True:
            pair = socket.socketpair()
            pairs.append(pair)
            if pair[0].fileno() >= fd_target:
                src, peer = pair
                break
        check("the test socket is above FD_SETSIZE", src.fileno() >= 1024,
              f"fd={src.fileno()}")
        dst, sink = socket.socketpair()
        wake_r, wake_w = socket.socketpair()
        pairs.extend([(dst, sink), (wake_r, wake_w)])
        counter = [0]
        failures = []

        def run():
            try:
                proxy.pump(src, dst, counter, wake_r, wake_w)
            except Exception as exc:  # noqa: BLE001 - the point is no exception
                failures.append(repr(exc))

        worker = threading.Thread(target=run)
        worker.start()
        peer.sendall(b"past-fd-setsize")
        got = b""
        while len(got) < len(b"past-fd-setsize"):
            chunk = sink.recv(4096)
            if not chunk:
                break
            got += chunk
        peer.shutdown(socket.SHUT_WR)
        worker.join(5)
        check("a tunnel above FD_SETSIZE still carries bytes",
              got == b"past-fd-setsize" and not failures,
              failures[0] if failures else got.decode("latin-1", "replace"))
    except OSError as exc:
        # Running out of descriptors is a property of this machine's limits, not
        # a verdict on the pump, and it must not take the rest of the suite down.
        print(f"SKIP  the pump past FD_SETSIZE ({exc})")
    finally:
        for pair in pairs:
            for sock_obj in pair:
                sock_obj.close()
        resource.setrlimit(resource.RLIMIT_NOFILE, (soft, hard))


def check_listener(work):
    """The port form: the kernel picks, the port is reported, policy is the same."""
    allow = os.path.join(work, "allowlist-listen")
    with open(allow, "w", encoding="utf-8") as fh:
        fh.write("example.com\n")
    log = os.path.join(work, "egress-listen.log")
    proc = subprocess.Popen(
        [sys.executable, PROXY, "--listen", "127.0.0.1:0", "--allowlist", allow,
         "--log", log, "--session", "listen"],
        stdout=subprocess.DEVNULL, stderr=subprocess.PIPE,
    )
    try:
        line = proc.stderr.readline().decode("latin-1").strip()
        check("a port listener reports the port it bound",
              line.startswith("egress proxy on 127.0.0.1:"), line)
        port = int(line.split()[3].rstrip(":").rsplit(":", 1)[1])
        with socket.create_connection(("127.0.0.1", port), timeout=5) as client:
            client.sendall(connect_line("example.net", 443))
            client.settimeout(5)
            reply = client.recv(4096).decode("latin-1")
        check("a port listener applies the allowlist", "403" in reply, reply.split("\r\n")[0])
        check("a refusal on the port listener is in the audit log",
              audit_has(log, "deny\tallowlist\texample.net"))
    finally:
        proc.terminate()
        proc.wait(timeout=5)

    for label, where in (("a wildcard address", "0.0.0.0:0"),
                         ("a host name", "localhost:0"),
                         ("an IPv6 address", "[::1]:0")):
        result = subprocess.run(
            [sys.executable, PROXY, "--listen", where, "--allowlist", allow,
             "--log", log],
            capture_output=True, text=True, timeout=30,
        )
        check(f"--listen refuses {label}", result.returncode != 0,
              result.stderr.strip().splitlines()[-1] if result.stderr.strip() else "")

    # The audit log is the point of the door, so a destination that cannot be
    # written has to stop the process rather than let traffic pass unrecorded.
    result = subprocess.run(
        [sys.executable, PROXY, "--listen", "127.0.0.1:0", "--allowlist", allow,
         "--log", os.path.join(work, "no-such-dir", "egress.log")],
        capture_output=True, text=True, timeout=30,
    )
    check("an unwritable audit log stops the proxy", result.returncode != 0,
          result.stderr.strip().splitlines()[-1] if result.stderr.strip() else "")


def main():
    proxy = load_proxy()
    check_policy(proxy)
    check_log_fields(proxy)
    check_high_fd(proxy)
    with tempfile.TemporaryDirectory() as work:
        check_listener(work)
        check_live(work)
        check_tunnel(work)
        check_tunnel_edges(work)
        check_reset(work)

    if FAILURES:
        print(json.dumps({"failed": FAILURES}))
        return 1
    print("all egress proxy checks passed")
    return 0


if __name__ == "__main__":
    sys.exit(main())
