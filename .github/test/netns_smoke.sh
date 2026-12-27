#!/bin/bash
# Enter the sandbox the way a session does and check the network from inside.
#
# `.github/test/egress_proxy_test.py` covers the proxy's policy: what it
# refuses, before it dials. What no unit test can reach is the wiring around it
# - `--unshare-net`, the per-door gost relays, the socket bindings, and the
# order they come up - so this asserts that half: the box has no address and no
# route, the egress door carries an allowlisted host, it refuses a host that is
# not listed, and going around the door fails.
#
# Skips with exit 0 when the host cannot do namespaces (no bwrap, AppArmor
# blocking them, no internet to prove the positive case). A runner that cannot
# nest namespaces is not a bug in the sandbox, so this never fails for it; the
# SKIP line in the log is the signal.
set -uo pipefail

ROOT="$(cd "$(dirname "$0")/../.." && pwd)"
WRAPPER="$ROOT/private_dot_local/bin/executable_jcode-sandbox"
EGRESS="$ROOT/private_dot_local/bin/executable_jcode-sandbox-egress"
ALLOWED=example.com
BLOCKED=example.net

skip() { printf 'SKIP: %s\n' "$*"; exit 0; }
note() { printf '  %s\n' "$*"; }
# Both logs, because a refusal that never happened and a tunnel that never came
# up look the same from curl's side.
fail() {
    printf 'FAIL: %s\n' "$*" >&2
    if [ -n "${WORK:-}" ] && [ -d "$WORK/logs" ]; then
        printf -- '--- net-egress.log:\n' >&2
        tail -6 "$WORK/logs/net-egress.log" >&2 2>/dev/null || true
        printf -- '--- net-proxy.log:\n' >&2
        tail -6 "$WORK/logs/net-proxy.log" >&2 2>/dev/null || true
    fi
    exit 1
}

[ -x "$WRAPPER" ] || fail "$WRAPPER is missing"
[ -x "$EGRESS" ] || fail "$EGRESS is missing"
command -v bwrap >/dev/null 2>&1 || skip "bwrap is not installed"
command -v curl >/dev/null 2>&1 || skip "curl is not installed"

# gost carries the relays. Resolved to a real binary, not a shim: a mise shim
# is a symlink to mise itself, and the wrapper's override path takes the result
# as the binary to run.
GOST="${JCODE_SANDBOX_GOST:-}"
if [ -z "$GOST" ]; then
    cand="$(command -v gost 2>/dev/null || true)"
    if [ -n "$cand" ] && [ "$(basename "$(readlink -f "$cand")")" != mise ]; then
        GOST="$(readlink -f "$cand")"
    fi
fi
if [ -z "$GOST" ]; then
    GOST="$(find "${MISE_DATA_DIR:-$HOME/.local/share/mise}/installs" \
        -maxdepth 3 -type f -name gost 2>/dev/null | sort | tail -1)"
fi
[ -n "$GOST" ] || skip "gost is not installed (chezmoi apply pins it)"

# An unprivileged network namespace needs either a user namespace or a helper
# the kernel trusts. bwrap gets one where `unshare -n` does not (Ubuntu's
# AppArmor profile), so this asks bwrap itself rather than inspecting sysctls.
bwrap --unshare-net --dev-bind / / true 2>/dev/null ||
    skip "this host does not allow an unprivileged network namespace"

WORK="$(mktemp -d)"
trap 'rm -rf "$WORK"' EXIT
mkdir -p "$WORK/ws" "$WORK/state" "$WORK/cache" "$WORK/logs"
printf '%s\n' "$ALLOWED" > "$WORK/allowlist"
cd "$WORK/ws" || fail "could not enter $WORK/ws"

# Everything the wrapper writes stays under $WORK: no host state, no real log
# directory, and a state directory this test owns.
#
# `box` runs an arbitrary command with --exec. `jbox` runs jcode itself (here a
# stub) the way a session does, which is the only way to exercise the mode the
# state scope depends on: --exec is not `acp`.
box() {
    JCODE_SANDBOX_WORKSPACE="$WORK/ws" \
    JCODE_SANDBOX_STATE="$WORK/state" \
    JCODE_SANDBOX_CACHE="$WORK/cache" \
    JCODE_SANDBOX_LOGDIR="$WORK/logs" \
    JCODE_SANDBOX_ALLOWLIST="$WORK/allowlist" \
    JCODE_SANDBOX_EGRESS="$EGRESS" \
    JCODE_SANDBOX_GOST="$GOST" \
        "$WRAPPER" --exec "$@"
}

jbox() {
    JCODE_SANDBOX_WORKSPACE="$WORK/ws" \
    JCODE_SANDBOX_STATE="$WORK/state" \
    JCODE_SANDBOX_CACHE="$WORK/cache" \
    JCODE_SANDBOX_LOGDIR="$WORK/logs" \
    JCODE_SANDBOX_ALLOWLIST="$WORK/allowlist" \
    JCODE_SANDBOX_EGRESS="$EGRESS" \
    JCODE_SANDBOX_GOST="$GOST" \
        "$WRAPPER" "$@"
}

printf 'netns smoke: allowlist=%s blocked=%s\n' "$ALLOWED" "$BLOCKED"

# 1. No address and no route: the box reaches the network only through the
#    doors, so a route here would mean the isolation silently did nothing.
routes="$(box ip -o route 2>&1)" || fail "could not inspect routes in the box: $routes"
[ -z "$routes" ] || fail "the box has a route table:
$routes"
note "no routes"

addrs="$(box ip -o -4 addr show scope global 2>&1)" ||
    fail "could not inspect addresses in the box: $addrs"
[ -z "$addrs" ] || fail "the box has a global address:
$addrs"
note "no global address"

# 2. Around the door. With no route this can only fail, and it is the assertion
#    that catches an accidental host namespace (where it would succeed).
code="$(box curl -sS -o /dev/null -w '%{http_code}' --noproxy '*' \
    --max-time 8 "https://$ALLOWED" 2>/dev/null)"
[ "$code" = "000" ] || [ -z "$code" ] ||
    fail "a direct request to $ALLOWED reached the network (status $code) without the door"
note "direct egress is impossible"

# 3. The positive case needs real internet. Without it the refusals below are
#    still meaningful, but the tunnel is not, so skip rather than half-test.
curl -sS -o /dev/null --max-time 15 "https://$ALLOWED" 2>/dev/null ||
    skip "no internet from this host to $ALLOWED, so the tunnel cannot be proven"

code="$(box curl -sS -o /dev/null -w '%{http_code}' --max-time 25 \
    "https://$ALLOWED" 2>/dev/null)"
[ "$code" = "200" ] || fail "the door did not carry $ALLOWED (status ${code:-none})"
grep -q "allow	$ALLOWED" "$WORK/logs/net-egress.log" 2>/dev/null ||
    fail "no 'allow $ALLOWED' line in the audit log, so the tunnel did not go through the door"
note "$ALLOWED -> 200 through the door, and the audit log has the allow line"

# 4. A host that is not in the allowlist is refused. The proxy answers the
#    CONNECT itself, so this refuses whether or not the host would have
#    resolved; the audit line is the assertion, because curl reports the same
#    empty status for "refused" and "relay not up yet". No retry here: the
#    launcher waits for its relays before running the command, and this failing
#    is how that regresses.
box curl -sS -o /dev/null -w '%{http_code}' --max-time 15 \
    "https://$BLOCKED" >"$WORK/blocked-status" 2>/dev/null || true
code="$(cat "$WORK/blocked-status" 2>/dev/null)"
[ "$code" != "200" ] || fail "the door carried $BLOCKED, which is not in the allowlist"
grep -q "deny	allowlist	$BLOCKED" "$WORK/logs/net-egress.log" 2>/dev/null ||
    fail "no 'deny allowlist $BLOCKED' line in $WORK/logs/net-egress.log:
$(cat "$WORK/logs/net-egress.log" 2>/dev/null || echo '(no log)')"
note "$BLOCKED refused, and the refusal is in the audit log"

# 5. The doors the session was not granted are not in it: the box sees exactly
#    the sockets this launch mounted, not the session directory the host keeps.
#    A listing that grows is a door that leaked into every session.
doors="$(box sh -c 'ls /run/jcode-sandbox' 2>&1)" ||
    fail "the door directory is missing in the box: $doors"
[ "$doors" = "$(printf 'llm.sock\nweb.sock')" ] ||
    fail "the box sees doors it was not given: $(echo "$doors" | tr '\n' ' ')"
box sh -c 'test -S /run/jcode-sandbox/web.sock' ||
    fail "the egress door is not a socket in the box"
note "doors: $(echo "$doors" | tr '\n' ' ')"

# 6. The daemon. An interactive session's tools run in the daemon, not in the
#    client, so its socket has to work inside the namespace and a host session's
#    daemon has to stay outside it. jcode's transport is a path socket under
#    $JCODE_RUNTIME_DIR, and path sockets are not namespace-scoped, so
#    --unshare-net leaves them working. That is worth asserting: an abstract
#    socket would be scoped to the namespace, and this is the check that would
#    notice the day the transport changes shape.
runtime="$(box sh -c 'printf %s "${JCODE_RUNTIME_DIR:-}"')" ||
    fail "could not read JCODE_RUNTIME_DIR in the box"
[ -n "$runtime" ] ||
    fail "the box has no JCODE_RUNTIME_DIR, so a daemon writes its socket wherever HOME points"
case "$runtime" in
    "$WORK/state"/*) ;;
    *) fail "JCODE_RUNTIME_DIR is $runtime, outside this session's state: a daemon there is shared with the host" ;;
esac
box sh -c 'test -d "$JCODE_RUNTIME_DIR"' ||
    fail "JCODE_RUNTIME_DIR is missing in the box, so the daemon cannot create its socket"
if box sh -c 'command -v python3 >/dev/null 2>&1'; then
    box python3 -c '
import os, socket, threading
path = os.path.join(os.environ["JCODE_RUNTIME_DIR"], "probe.sock")
srv = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
srv.bind(path)
srv.listen(1)

def serve():
    conn, _ = srv.accept()
    conn.sendall(conn.recv(16))
    conn.close()

t = threading.Thread(target=serve)
t.start()
cli = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
cli.connect(path)
cli.sendall(b"ping")
assert cli.recv(16) == b"ping", "the daemon transport did not echo"
t.join()
cli.close()
srv.close()
os.unlink(path)
' || fail "a unix socket under JCODE_RUNTIME_DIR does not round-trip in the box"
    note "unix socket round-trip under JCODE_RUNTIME_DIR"
else
    note "python3 is not in the box, so the socket round-trip was not attempted"
fi

# The socket a host session's daemon listens on: /run is a tmpfs in the box and
# $XDG_RUNTIME_DIR is not mounted, so the path does not exist there. This is what
# stops a sandboxed session from driving, or being driven by, the host daemon.
host_rt="${XDG_RUNTIME_DIR:-/run/user/$(id -u)}"
box sh -c 'test ! -e "$1"' _ "$host_rt/jcode.sock" ||
    fail "the host daemon socket $host_rt/jcode.sock is visible in the box"
note "host daemon socket not reachable"

# 7. State scope. A daemon executes tool calls in the box it was started in, so
#    two sessions sharing one daemon means the second session's tools run inside
#    the first session's box, with its workspace, allowlist and doors. Interactive
#    sessions share (that is what --resume needs), ACP clients share one pool by
#    default because a daemon per worker is a process per worker, and the opt-outs
#    are explicit so a caller that cares about isolation can say so.
shared_rt="$(box sh -c 'printf %s "$JCODE_RUNTIME_DIR"')"
case "$shared_rt" in
    "$WORK/state"/*) ;;
    *) fail "an interactive launch uses $shared_rt, not the shared state under $WORK/state" ;;
esac
# The stub lives in the workspace, which the box can see; the $JCODE_RUNTIME_DIR
# in it is meant for the box to expand, not this shell.
stub="$WORK/ws/jcode-stub"
# shellcheck disable=SC2016
printf '#!/bin/sh\nprintf %%s "$JCODE_RUNTIME_DIR"\n' > "$stub"
chmod +x "$stub"

# An acp client pools by default, which means it brings the pool up before it
# runs: that needs a stub that can actually own a daemon, so this launch gets the
# lifecycle stub rather than the printing one. The pool it starts is cleaned up
# with `pool stop` at the end of this section.
lifecycle="$WORK/ws/jcode-lifecycle"
cp "$ROOT/.github/test/fixtures/stub-jcode-lifecycle.py" "$lifecycle"
chmod +x "$lifecycle"
acp_rt="$(JCODE_SANDBOX_BIN="$lifecycle" jbox acp --x 2>/dev/null)" ||
    fail "an acp launch did not report its runtime dir"
case "$acp_rt" in
    "$WORK/state/sessions/pool-acp/"*) ;;
    *) fail "acp uses $acp_rt, not the default pool: workers would each start a daemon" ;;
esac
JCODE_SANDBOX_POOL=acp box sh -c 'test -S "$1"' _ "$acp_rt/jcode.sock" ||
    fail "the client box does not see the pooled daemon socket"
JCODE_SANDBOX_POOL=acp box sh -c 'touch "$1/probe" 2>/dev/null && exit 1 || exit 0' _ "$acp_rt" ||
    fail "a pooled client can write into the pool runtime dir"
note "acp shares the default pool, read-only in the client box"
JCODE_SANDBOX_POOL=acp box pool stop acp >/dev/null 2>&1 || true

a="$(JCODE_SANDBOX_POOL=none JCODE_SANDBOX_BIN="$stub" jbox acp --x)" ||
    fail "an opted-out acp launch did not report its runtime dir"
b="$(JCODE_SANDBOX_POOL=none JCODE_SANDBOX_BIN="$stub" jbox acp --x)" ||
    fail "a second opted-out acp launch did not report its runtime dir"
[ "$a" != "$shared_rt" ] ||
    fail "JCODE_SANDBOX_POOL=none reused the shared state: two boxes would share one daemon"
[ "$a" != "$b" ] ||
    fail "JCODE_SANDBOX_POOL=none gave two launches the same state ($a): concurrent sessions would share a daemon"
case "$a" in
    "$WORK/state/sessions/session-"*) ;;
    *) fail "per-client state is $a, outside the sessions directory of $WORK/state" ;;
esac
# The directory is this launch's own and has to be gone afterwards, or every
# killed worker would leave a home directory behind.
[ -n "$a" ] && [ ! -e "$(dirname "$a")" ] ||
    fail "the per-client state $(dirname "$a") was not removed on exit"
note "per-client state is separate and removed on exit"

printf 'all netns smoke checks passed\n'
