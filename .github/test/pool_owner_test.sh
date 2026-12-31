#!/bin/bash
# Who owns a pool, and does it come back when it dies?
#
# The daemon runs tool calls in the namespace it was started in, so it must not
# belong to a session: a session ends and takes every other client's daemon with
# it, and whichever client notices first quietly becomes the new owner in its own
# box. The owner here is a detached keeper, and the client side of that (a
# read-only runtime directory) is asserted in netns_smoke.sh, where a box exists.
#
# No internet and no real jcode: a stub that speaks only `server start` and
# `server stop` is enough, which is what makes this a CI step at all. A daemon
# inside a box has a namespaced pid, so a crash is simulated with a holder that
# expires on its own rather than being killed from the outside.
set -uo pipefail

ROOT="$(cd "$(dirname "$0")/../.." && pwd)"
WRAPPER="$ROOT/private_dot_local/bin/executable_jcode-sandbox"
STUB_SRC="$ROOT/.github/test/fixtures/stub-jcode-lifecycle.py"

note() { printf '  %s\n' "$*"; }
fail() {
    printf 'FAIL: %s\n' "$*" >&2
    if [ -n "${WORK:-}" ] && [ -f "$WORK/state/sessions/pool-lab/owner.log" ]; then
        printf -- '--- owner.log:\n' >&2
        tail -10 "$WORK/state/sessions/pool-lab/owner.log" >&2
    fi
    exit 1
}

[ -x "$WRAPPER" ] || fail "$WRAPPER is missing"
command -v python3 >/dev/null 2>&1 || fail "python3 is not installed"
command -v flock >/dev/null 2>&1 || fail "flock is not installed"

WORK="$(mktemp -d)"
# Keepers are detached on purpose, so they outlive this script: stop them here or
# a CI runner keeps a box and a stub daemon after the step ends.
cleanup() {
    sb pool stop lab >/dev/null 2>&1 || true
    # The proxies this script started by hand to stand in for orphans are stopped
    # by pid, never by a pattern: a pattern would reach a real pool of the same
    # name on this machine and take a live session's door with it.
    if [ "${#HAND_STARTED[@]}" -gt 0 ]; then
        kill "${HAND_STARTED[@]}" 2>/dev/null || true
    fi
    rm -rf "$WORK"
}
HAND_STARTED=()
trap cleanup EXIT
mkdir -p "$WORK/ws" "$WORK/logs"
POOL="$WORK/state/sessions/pool-lab"
RUN="$POOL/run"
LOCK="$RUN/jcode-daemon.lock"

# The stub has to live in the workspace: that is the only path a launch of this
# wrapper is guaranteed to see, and a fake jcode outside it would not resolve.
STUB="$WORK/ws/jcode-stub"
cp "$STUB_SRC" "$STUB"
chmod +x "$STUB"
cd "$WORK/ws" || fail "could not enter $WORK/ws"

sb() {
    JCODE_SANDBOX_WORKSPACE="$WORK/ws" \
    JCODE_SANDBOX_STATE="$WORK/state" \
    JCODE_SANDBOX_CACHE="$WORK/cache" \
    JCODE_SANDBOX_LOGDIR="$WORK/logs" \
    JCODE_SANDBOX_NETWORK=shared \
    JCODE_SANDBOX_BIN="$STUB" \
        "$WRAPPER" "$@"
}

daemon_up() {
    [ -f "$LOCK" ] && [ -S "$RUN/jcode.sock" ] &&
        ! flock -n "$LOCK" true 2>/dev/null
}

wait_for() {
    local what=$1
    for _ in $(seq 1 100); do
        "$what" && return 0
        sleep 0.2
    done
    return 1
}

keeper_pid() { cat "$POOL/owner.pid" 2>/dev/null || true; }
stub_pid() { cat "$RUN/stub-daemon.pid" 2>/dev/null || true; }

printf 'pool owner: %s\n' "$WORK"

# 1. Nothing is running yet.
sb pool status lab >"$WORK/status-0" 2>&1 || fail "pool status failed"
grep -q '^keeper: stopped$' "$WORK/status-0" || fail "a pool reported a keeper before one was started"
grep -q '^daemon: stopped$' "$WORK/status-0" || fail "a pool reported a daemon before one was started"
note "status before start reports stopped"

# 2. Starting a pool leaves a keeper that owns the daemon.
sb pool start lab >"$WORK/start" 2>&1 || fail "pool start failed: $(cat "$WORK/start")"
wait_for daemon_up || fail "the daemon never came up after pool start"
KEEPER="$(keeper_pid)"
[ -n "$KEEPER" ] || fail "the keeper did not record its pid"
kill -0 "$KEEPER" 2>/dev/null || fail "the recorded keeper pid $KEEPER is not running"
# Detached: its session id is its own, so no terminal signal reaches it.
SID="$(ps -o sid= -p "$KEEPER" 2>/dev/null | tr -d ' ')"
[ "$SID" = "$KEEPER" ] || fail "the keeper (pid $KEEPER) is not a session leader (sid ${SID:-none})"
sb pool status lab >"$WORK/status-1" 2>&1
grep -q '^keeper: running$' "$WORK/status-1" || fail "status does not see the keeper running"
grep -q '^daemon: running$' "$WORK/status-1" || fail "status does not see the daemon running"
note "keeper $KEEPER owns the daemon, in its own session"

# The keeper records its own start time next to the pid, so a pid file that
# outlived the keeper cannot be read as "whatever process has that number now".
[ -s "$POOL/owner.since" ] || fail "the keeper did not record its start time"
keeper_stat="$(cat "/proc/$KEEPER/stat")"
keeper_stat="${keeper_stat##*) }"
read -ra keeper_fields <<<"$keeper_stat"
# Zero-based: index 0 is field 3 of /proc/<pid>/stat, so field 22 (start time) is 19.
[ "$(cat "$POOL/owner.since")" = "${keeper_fields[19]}" ] ||
    fail "the recorded start time is not this keeper's"
note "the keeper records an identity, not just a pid"

# 2b. A client sees the pooled socket and cannot create one of its own: that is
#     what stops a session from quietly becoming the daemon's owner when it finds
#     the pool down.
JCODE_SANDBOX_POOL=lab sb --exec sh -c '
    test -S "$JCODE_RUNTIME_DIR/jcode.sock" || { echo "no pooled socket visible"; exit 1; }
    if touch "$JCODE_RUNTIME_DIR/probe" 2>/dev/null; then
        echo "the pool runtime dir is writable in the client box"
        exit 1
    fi
' >"$WORK/ro" 2>&1 || fail "a pooled client is not read-only over the pool: $(cat "$WORK/ro")"
note "a client sees the socket and cannot create one"

# 3. Starting again is a no-op, not a second keeper.
sb pool start lab >"$WORK/start2" 2>&1 || fail "a second pool start failed: $(cat "$WORK/start2")"
[ "$(keeper_pid)" = "$KEEPER" ] || fail "a second pool start replaced the keeper"
note "a second start reuses the keeper"

# 3b. A keeper started by another route - the systemd unit, or a client that lost
#     the start race - has to stand down, or two of them share one owner.pid and
#     both restart the same daemon. The lock is what decides it.
JCODE_SANDBOX_POOL_KEEPER=1 sb pool run lab >"$WORK/keeper2" 2>&1 ||
    fail "a second keeper did not exit cleanly: $(cat "$WORK/keeper2")"
grep -q 'a keeper already owns' "$WORK/keeper2" ||
    fail "a second keeper did not say why it stood down: $(cat "$WORK/keeper2")"
[ "$(keeper_pid)" = "$KEEPER" ] || fail "a second keeper took over owner.pid"
note "a second keeper stands down instead of sharing the pool"

# 4. A daemon that dies must come back without anyone asking. The stub holder is
#    given a lifetime so it can exit on its own; its pid is namespaced, so this is
#    the only way to make it crash from outside the box.
sb pool stop lab >/dev/null 2>&1
JCODE_SANDBOX_ENV_PASSTHROUGH=STUB_CRASH_AFTER STUB_CRASH_AFTER=3 \
    sb pool start lab >"$WORK/start-crash" 2>&1 ||
    fail "pool start with a crash timer failed: $(cat "$WORK/start-crash")"
wait_for daemon_up || fail "the daemon never came up for the crash test"
FIRST="$(stub_pid)"
[ -n "$FIRST" ] || fail "the stub daemon did not record its pid"
for _ in $(seq 1 100); do
    SECOND="$(stub_pid)"
    [ -n "$SECOND" ] && [ "$SECOND" != "$FIRST" ] && break
    sleep 0.2
done
[ -n "${SECOND:-}" ] && [ "$SECOND" != "$FIRST" ] ||
    fail "the keeper did not restart the daemon after it exited (still $FIRST)"
wait_for daemon_up || fail "the daemon is not up after the restart"
note "daemon crash recovered without a client: $FIRST -> $SECOND"
sb pool stop lab >/dev/null 2>&1

# 5. Two ways for a keeper to die, because they need different outcomes.
#    5a: only the keeper process dies. The box it started is a child of a subshell
#        of it, so bwrap and the daemon can outlive it; the next start must adopt
#        that daemon with a fresh keeper rather than leave it unowned.
#    5b: the keeper's whole session dies. Nothing is left, so the next start has to
#        build both.
sb pool start lab >"$WORK/start3" 2>&1 || fail "pool start failed after the crash test: $(cat "$WORK/start3")"
sleep 1
KEEPER="$(keeper_pid)"
[ -n "$KEEPER" ] || fail "no keeper recorded before the kill test"
kill -KILL "$KEEPER" 2>/dev/null
sleep 1
sb pool start lab >"$WORK/start4" 2>&1 ||
    fail "pool start failed after the keeper was killed: $(cat "$WORK/start4")"
NEW_KEEPER="$(keeper_pid)"
[ -n "$NEW_KEEPER" ] && [ "$NEW_KEEPER" != "$KEEPER" ] ||
    fail "no new keeper took over after $KEEPER was killed"
wait_for daemon_up || fail "the daemon is not up under a new keeper"
note "keeper death recovered: $KEEPER -> $NEW_KEEPER"

kill -KILL -- "-$NEW_KEEPER" 2>/dev/null || kill -KILL "$NEW_KEEPER" 2>/dev/null
sleep 2
sb pool start lab >"$WORK/start5" 2>&1 ||
    fail "pool start failed after the whole keeper session was killed: $(cat "$WORK/start5")"
FRESH="$(keeper_pid)"
[ -n "$FRESH" ] && [ "$FRESH" != "$NEW_KEEPER" ] ||
    fail "no keeper after the session was killed"
wait_for daemon_up || fail "the daemon is not up after a session kill"
note "keeper session death recovered: $NEW_KEEPER -> $FRESH"

# 6. Stopping a pool takes the daemon with it, so the next launch does not think
#    the pool is still owned.
sb pool stop lab >"$WORK/stop" 2>&1 || fail "pool stop failed: $(cat "$WORK/stop")"
if daemon_up; then
    fail "the daemon outlived pool stop"
fi
sb pool status lab >"$WORK/status-2" 2>&1
grep -q '^keeper: stopped$' "$WORK/status-2" || fail "status still reports a keeper after stop"
grep -q '^daemon: stopped$' "$WORK/status-2" || fail "status still reports a daemon after stop"
note "stop takes the keeper and the daemon"

# 6b. Stopping is not "signal whatever the pid file names": a keeper killed
#     outright leaves the file behind, and by the time a stop runs that number can
#     belong to an unrelated process. The forged entry names a real process whose
#     start time is not the recorded one, so neither check accepts it.
sleep 30 &
bystander=$!
printf '%s\n' "$bystander" >"$POOL/owner.pid"
printf '0\n' >"$POOL/owner.since"
sb pool stop lab >"$WORK/stop-forged" 2>&1 ||
    fail "pool stop with a forged pid file failed: $(cat "$WORK/stop-forged")"
kill -0 "$bystander" 2>/dev/null ||
    fail "pool stop signalled $bystander, which is not this pool's keeper"
kill "$bystander" 2>/dev/null
wait "$bystander" 2>/dev/null
[ -e "$POOL/owner.pid" ] && fail "pool stop left the forged owner.pid in place"
note "a pid file that points at another process is not signalled"

# 6c. A keeper's proxy outlives its keeper, and a box that died on its own leaves
#     it with nothing to serve, so a stop has to reap it even when the daemon is
#     already down: that is the path an early return would skip. Two proxies are
#     started by hand, one for this pool and one for a pool whose name this one is
#     a prefix of, because a prefix match would take the second one's door too.
EGRESS="$ROOT/private_dot_local/bin/executable_jcode-sandbox-egress"
: >"$WORK/allowlist"
"$EGRESS" --listen 127.0.0.1:0 --allowlist "$WORK/allowlist" \
    --log "$WORK/logs/orphan.log" --session "pool-lab-999999" >/dev/null 2>&1 &
mine=$!
"$EGRESS" --listen 127.0.0.1:0 --allowlist "$WORK/allowlist" \
    --log "$WORK/logs/orphan.log" --session "pool-lab-extra-999998" >/dev/null 2>&1 &
theirs=$!
HAND_STARTED=("$mine" "$theirs")
sleep 1
if ! kill -0 "$mine" 2>/dev/null || ! kill -0 "$theirs" 2>/dev/null; then
    fail "the hand-started proxies did not come up"
fi
sb pool stop lab >/dev/null 2>&1
kill -0 "$mine" 2>/dev/null && fail "pool stop left the pool's proxy $mine listening"
kill -0 "$theirs" 2>/dev/null || fail "pool stop took another pool's proxy $theirs with it"
kill "$theirs" 2>/dev/null
wait "$theirs" 2>/dev/null
HAND_STARTED=("$mine")
note "stop reaps the pool's proxy, and only that one"

# 7. A client that must not start anything says so instead of failing obscurely.
JCODE_SANDBOX_POOL=lab JCODE_SANDBOX_POOL_AUTOSTART=0 sb --exec true >"$WORK/noauto" 2>&1 &&
    fail "a pooled client with autostart off did not complain about a stopped pool"
grep -q 'pool lab is not running' "$WORK/noauto" ||
    fail "the autostart-off refusal does not say what to do: $(cat "$WORK/noauto")"
note "autostart off fails closed with the command to run"

printf 'all pool owner checks passed\n'
