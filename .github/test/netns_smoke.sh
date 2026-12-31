#!/bin/bash
# Enter the sandbox the way a session does and check the network from inside.
#
# `.github/test/egress_proxy_test.py` covers the proxy's policy: what it
# refuses, before it dials. What no unit test can reach is the wiring around it
# - ai-jail's network namespace, the ports it forwards into it, the proxy
# listening on a port the kernel chose, and the order they come up - so this
# asserts that half: the box has no address and no route, the egress door
# carries an allowlisted host, it refuses a host that is not listed, going
# around the door fails, and a host loopback service that was not forwarded is
# not reachable.
#
# Skips with exit 0 when the host cannot do namespaces (no bwrap, AppArmor
# blocking them, no internet to prove the positive case, no ai-jail). A runner
# that cannot nest namespaces is not a bug in the sandbox, so this never fails
# for it; the SKIP line in the log is the signal.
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
        printf -- '--- net-proxy log:\n' >&2
        tail -6 "$WORK"/logs/net-proxy.*.log >&2 2>/dev/null || true
    fi
    exit 1
}

[ -x "$WRAPPER" ] || fail "$WRAPPER is missing"
[ -x "$EGRESS" ] || fail "$EGRESS is missing"
command -v bwrap >/dev/null 2>&1 || skip "bwrap is not installed"
command -v curl >/dev/null 2>&1 || skip "curl is not installed"

# ai-jail is the box. Resolved to a real binary, not a shim: a mise shim is a
# symlink to mise itself, and the wrapper's override path takes the result as
# the binary to run.
AI_JAIL="${JCODE_SANDBOX_AI_JAIL:-}"
if [ -z "$AI_JAIL" ]; then
    cand="$(command -v ai-jail 2>/dev/null || true)"
    if [ -n "$cand" ] && [ "$(basename "$(readlink -f "$cand")")" != mise ]; then
        AI_JAIL="$(readlink -f "$cand")"
    fi
fi
if [ -z "$AI_JAIL" ]; then
    AI_JAIL="$(find "${MISE_DATA_DIR:-$HOME/.local/share/mise}/installs" \
        -maxdepth 3 -type f -name ai-jail 2>/dev/null | sort -V | tail -1)"
fi
[ -n "$AI_JAIL" ] || skip "ai-jail is not installed (chezmoi apply pins it)"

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
# state scope depends on: --exec is not `acp`. `wrap` is the wrapper's own
# subcommands (pool, --status), which take no --exec.
box() {
    JCODE_SANDBOX_WORKSPACE="$WORK/ws" \
    JCODE_SANDBOX_STATE="$WORK/state" \
    JCODE_SANDBOX_CACHE="$WORK/cache" \
    JCODE_SANDBOX_LOGDIR="$WORK/logs" \
    JCODE_SANDBOX_ALLOWLIST="$WORK/allowlist" \
    JCODE_SANDBOX_EGRESS="$EGRESS" \
    JCODE_SANDBOX_AI_JAIL="$AI_JAIL" \
        "$WRAPPER" --exec "$@"
}

wrap() {
    JCODE_SANDBOX_WORKSPACE="$WORK/ws" \
    JCODE_SANDBOX_STATE="$WORK/state" \
    JCODE_SANDBOX_CACHE="$WORK/cache" \
    JCODE_SANDBOX_LOGDIR="$WORK/logs" \
    JCODE_SANDBOX_ALLOWLIST="$WORK/allowlist" \
    JCODE_SANDBOX_EGRESS="$EGRESS" \
    JCODE_SANDBOX_AI_JAIL="$AI_JAIL" \
        "$WRAPPER" "$@"
}

jbox() {
    JCODE_SANDBOX_WORKSPACE="$WORK/ws" \
    JCODE_SANDBOX_STATE="$WORK/state" \
    JCODE_SANDBOX_CACHE="$WORK/cache" \
    JCODE_SANDBOX_LOGDIR="$WORK/logs" \
    JCODE_SANDBOX_ALLOWLIST="$WORK/allowlist" \
    JCODE_SANDBOX_EGRESS="$EGRESS" \
    JCODE_SANDBOX_AI_JAIL="$AI_JAIL" \
        "$WRAPPER" "$@"
}

printf 'netns smoke: allowlist=%s blocked=%s\n' "$ALLOWED" "$BLOCKED"

# 1. No address and no route: the box reaches the network only through the
#    doors, so a route here would mean the isolation silently did nothing.
#    /proc is read rather than `ip`: ai-jail's seccomp filter blocks the netlink
#    socket, so `ip route` cannot even inspect its own namespace (measured:
#    "Cannot open netlink socket: Operation not permitted").
routes="$(box awk 'NR > 1 && NF' /proc/net/route 2>&1)" ||
    fail "could not read /proc/net/route in the box: $routes"
[ -z "$routes" ] || fail "the box has a route table:
$routes"
note "no routes"

#    An empty route table only means nothing is routed; the interface list says
#    there is nothing to route over either.
# shellcheck disable=SC2016  # the awk program is the box's, not this shell's
interfaces="$(box awk -F: 'NR > 2 { name = $1; gsub(/[ \t]/, "", name); if (name != "" && name != "lo") print name }' /proc/net/dev 2>&1)" ||
    fail "could not read /proc/net/dev in the box: $interfaces"
[ -z "$interfaces" ] || fail "the box has an interface besides lo: $(echo "$interfaces" | tr '\n' ' ')"
note "only lo"

#    The same two answers through the wrapper's own report, which is what a user
#    actually reads. It used to ask `ip route`, and inside the box that fails for
#    the seccomp reason above, so --status printed "no routes" from its fallback in
#    both modes: right by accident here, wrong in shared mode. The report has to
#    agree with the box and it must not depend on what is installed in it.
status="$(wrap --status 2>&1)" || fail "--status failed: $status"
status_routes="$(printf '%s\n' "$status" | awk '/^--- routes:$/ { getline; print }')"
status_ifaces="$(printf '%s\n' "$status" | awk '/^--- interfaces:$/ { getline; print }')"
[ "$status_routes" = 0 ] ||
    fail "--status reports '${status_routes}' routes in the box, expected 0"
case "$status_ifaces" in
    lo|lo\ *) ;;
    *) fail "--status reports interfaces '$status_ifaces', expected only lo" ;;
esac
note "--status agrees: no routes, only lo"

#    A terminal is the case a pipe cannot reach, and it is where this broke:
#    ai-jail refuses `--exec` when stdout is a terminal unless the terminal is
#    passed through, so `jcode` and `--status` both failed in a real terminal
#    while every check above passed. `script` makes a pty without CI needing
#    one, and the pty also puts the launch on the foreground branch of run_box,
#    which nothing else here exercises.
if command -v script >/dev/null 2>&1; then
    pty_cmd=(env
        JCODE_SANDBOX_WORKSPACE="$WORK/ws"
        JCODE_SANDBOX_STATE="$WORK/state"
        JCODE_SANDBOX_CACHE="$WORK/cache"
        JCODE_SANDBOX_LOGDIR="$WORK/logs"
        JCODE_SANDBOX_ALLOWLIST="$WORK/allowlist"
        JCODE_SANDBOX_EGRESS="$EGRESS"
        JCODE_SANDBOX_AI_JAIL="$AI_JAIL"
        "$WRAPPER" --status)
    pty_status="$(script -qec "$(printf '%q ' "${pty_cmd[@]}")" /dev/null 2>&1)" ||
        fail "--status failed on a terminal:
$pty_status"
    case "$pty_status" in
        *terminal-passthrough*)
            fail "--status on a terminal was refused instead of passed through:
$pty_status" ;;
        *'--- routes:'*) ;;
        *) fail "--status on a terminal did not report the box:
$pty_status" ;;
    esac
    note "--status works on a terminal"
else
    note "script(1) not installed; skipped the terminal check"
fi

# 1b. TMPDIR is inherited by the box and the path it names is not mounted there.
#    A caller that exports its own scratch directory (jcode does: ~/.jcode/scratch)
#    used to get a box where mktemp and every tool honouring TMPDIR failed with
#    "No such file or directory"; k3d broke on exactly that when it wrote its
#    hosts file. The wrapper points the three names at the box's own /tmp.
unmapped_tmp=/tmp/unmapped-tmpdir
rm -rf "$unmapped_tmp"
mkdir -p "$unmapped_tmp"
trap 'rm -rf "$WORK" "$unmapped_tmp"' EXIT
tmp_probe="$(export TMPDIR="$unmapped_tmp" TMP="$unmapped_tmp" TEMP="$unmapped_tmp"
    box sh -c 'printf "TMPDIR=%s\n" "$TMPDIR"; printf "made=%s\n" "$(mktemp -q)"' 2>&1)" ||
    fail "could not probe TMPDIR in the box:
$tmp_probe"
case "$tmp_probe" in
    *"TMPDIR=/tmp"*) ;;
    *) fail "the box kept the caller's unmounted TMPDIR:
$tmp_probe" ;;
esac
case "$tmp_probe" in
    *"made=/tmp/"*) ;;
    *) fail "mktemp does not work in the box:
$tmp_probe" ;;
esac
note "TMPDIR points inside the box and mktemp works"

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

# 5. The doors are the ports this launch named, and nothing else. ai-jail
#    forwards a host loopback port into the namespace, so a host service on a
#    port that was not forwarded has to stay unreachable; otherwise "a door" is
#    whatever happens to be listening out there. The positive half - a named
#    port does answer - is section 4, where the proxy refuses a host it was
#    asked about, which it can only do if the request reached it.
PUB_PORT=1
gateway=""
for cand in 45123 45124 45125 45126; do
    python3 -m http.server "$cand" --bind 127.0.0.1 >"$WORK/logs/host-http.log" 2>&1 &
    host_http=$!
    sleep 0.5
    # Silent on failure: which candidate answers is the question, and a port
    # someone else holds is the expected way to move to the next one.
    if curl -sS -o /dev/null --max-time 3 "http://127.0.0.1:$cand/" 2>/dev/null; then
        PUB_PORT=$cand
        gateway=$host_http
        break
    fi
    # The port was taken, or the server did not start: try the next one.
    kill "$host_http" 2>/dev/null
done
if [ -n "$gateway" ]; then
    code="$(box curl -sS -o /dev/null -w '%{http_code}' --noproxy '*' \
        --max-time 5 "http://127.0.0.1:$PUB_PORT/" 2>/dev/null)"
    [ -z "$code" ] || [ "$code" = "000" ] ||
        fail "host loopback port $PUB_PORT is reachable in the box (status $code) but was never forwarded"
    kill "$gateway" 2>/dev/null
    note "a host loopback service that was not forwarded is unreachable"
else
    note "no free loopback port to test the un-forwarded case, skipped that check"
fi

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

# The pool's lock is held by the keeper and by nothing the keeper started.  Both
# lock descriptors are closed for the box and for the egress proxy because the
# proxy outlives a wrapper that is killed outright: a proxy holding keeper.lock
# would keep a killed keeper's pool dead, since every replacement would find the
# lock taken. Asserted through /proc because that is where the answer is.
pool_state="$WORK/state/sessions/pool-acp"
keeper_pid="$(cat "$pool_state/owner.pid" 2>/dev/null)" ||
    fail "the acp pool has no owner.pid"
# The keeper's own proxy, selected by the session argument it was started with
# rather than by "any proxy for this pool": clients of a pool have proxies too,
# and those belong to the client's lifetime.
session_proxies() {
    local p cmd
    for p in /proc/[0-9]*; do
        # The braces matter: the redirection is what fails when a pid is gone,
        # and its message is printed by the shell, not by `tr`.
        cmd="$( { tr '\0' ' ' <"$p/cmdline"; } 2>/dev/null ) " || continue
        case "$cmd" in *jcode-sandbox-egress*) ;; *) continue ;; esac
        case "$cmd" in *"--session $1 "*) printf '%s\n' "${p#/proc/}" ;; esac
    done
}
keeper_proxy="$(session_proxies "pool-acp-$keeper_pid")"
[ -n "$keeper_proxy" ] ||
    fail "the acp pool has no egress proxy, so the lock holders prove nothing"
holders="$(for f in /proc/[0-9]*/fd/*; do
    if [ "$(readlink "$f" 2>/dev/null)" = "$pool_state/keeper.lock" ]; then
        f="${f#/proc/}"
        printf '%s\n' "${f%%/*}"
    fi
done | sort -u | tr '\n' ' ')"
[ "$holders" = "$keeper_pid " ] ||
    fail "keeper.lock is held by '$holders', not only by keeper $keeper_pid"
note "the pool lock is held by the keeper, not by its proxy or its box"
JCODE_SANDBOX_POOL=acp wrap pool stop acp >/dev/null 2>&1 || true
# The keeper's proxy outlives a keeper killed outright, because the box and the
# daemon inside it do and they still need a door; a stop is what reaps it.
for pid in $keeper_proxy; do
    kill -0 "$pid" 2>/dev/null &&
        fail "the pool's egress proxy $pid outlived pool stop"
done
note "stop takes the pool's egress proxy with it"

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

# 8. A live per-client launch is not pruned, even with no daemon in it: `--exec`
#    and `jcode run` never start one, so the daemon lock cannot be the liveness
#    signal. The launch holds its own lock for as long as it runs, and the next
#    launch prunes by that.
JCODE_SANDBOX_SESSION=1 JCODE_SANDBOX_WORKSPACE="$WORK/ws" \
    JCODE_SANDBOX_STATE="$WORK/state" JCODE_SANDBOX_CACHE="$WORK/cache" \
    JCODE_SANDBOX_LOGDIR="$WORK/logs" JCODE_SANDBOX_ALLOWLIST="$WORK/allowlist" \
    JCODE_SANDBOX_EGRESS="$EGRESS" JCODE_SANDBOX_AI_JAIL="$AI_JAIL" \
    "$WRAPPER" --exec sleep 30 >/dev/null 2>&1 &
live_pid=$!
sleep 2
# This launch prunes as it starts and removes its own state when it exits, so
# what is left afterwards is exactly what pruning decided to keep.
JCODE_SANDBOX_POOL=none JCODE_SANDBOX_BIN="$stub" box true >/dev/null 2>&1 ||
    fail "a prune launch failed (box() already passes --exec, so a second one made the command '--exec')"
survivors=0
for d in "$WORK"/state/sessions/session-*; do
    [ -d "$d" ] || continue
    flock -n "$d/session.lock" true 2>/dev/null || survivors=$((survivors + 1))
done
[ "$survivors" -ge 1 ] ||
    fail "a launch that is still running lost its state directory to pruning"
note "a running launch keeps its state while another launch prunes"
kill "$live_pid" 2>/dev/null || true
wait "$live_pid" 2>/dev/null || true

# 9. A session cannot turn the providers copy into a host-file overwrite. Its
#    home is writable, so the path can be a link to anything on the host; the
#    install has to replace the link rather than write through it.
hostish="$WORK/host-file"
printf 'do not touch\n' > "$hostish"
mkdir -p "$WORK/state/home"
ln -sfn "$hostish" "$WORK/state/home/config.toml"
box true >"$WORK/symlink-run" 2>&1 ||
    fail "a launch with a symlinked providers file failed: $(cat "$WORK/symlink-run")"
[ -L "$WORK/state/home/config.toml" ] &&
    fail "the providers file is still a symlink after a launch"
[ "$(cat "$hostish")" = "do not touch" ] ||
    fail "a launch wrote through the providers symlink into a host file"
note "a symlinked providers file is replaced, not followed"

# With no host config to install, a session's own saved config survives: the
# install is "copy the host's file in", not "reset this file every launch".
# HOME is faked to hide the host's config, so the toolchain that runs the proxy
# (a mise shim on PATH) is told where it lives instead of looking under $HOME.
fakehome="$WORK/fakehome"
realhome="$HOME"
mkdir -p "$fakehome" "$WORK/state/home"
printf 'sandbox-only = true\n' >"$WORK/state/home/config.toml"
HOME="$fakehome" \
MISE_DATA_DIR="$realhome/.local/share/mise" \
MISE_CONFIG_DIR="$realhome/.config/mise" \
MISE_CACHE_DIR="$realhome/.cache/mise" \
MISE_STATE_DIR="$realhome/.local/state/mise" \
JCODE_SANDBOX_WORKSPACE="$WORK/ws" JCODE_SANDBOX_STATE="$WORK/state" \
JCODE_SANDBOX_CACHE="$WORK/cache" JCODE_SANDBOX_LOGDIR="$WORK/logs" \
JCODE_SANDBOX_ALLOWLIST="$WORK/allowlist" JCODE_SANDBOX_EGRESS="$EGRESS" \
JCODE_SANDBOX_AI_JAIL="$AI_JAIL" \
    "$WRAPPER" --exec true >"$WORK/keep-run" 2>&1 ||
    fail "a launch with no host config failed: $(cat "$WORK/keep-run")"
grep -qx 'sandbox-only = true' "$WORK/state/home/config.toml" ||
    fail "a launch without a host config replaced the sandbox's own config"
note "a sandbox-saved config survives a launch that has no host config"

printf 'all netns smoke checks passed\n'
