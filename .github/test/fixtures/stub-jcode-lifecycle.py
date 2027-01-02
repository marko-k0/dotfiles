#!/usr/bin/env python3
"""Stand-in for jcode's daemon lifecycle, for the pool ownership test.

Only `server start` and `server stop` are implemented, and only the parts the
keeper observes: a held lock, a socket, a pid. `start` forks a holder that takes
run/jcode-daemon.lock, binds run/jcode.sock and sleeps; `stop` kills it. That is
enough to assert who owns a pool and whether it comes back after a crash,
without a model, a credential or a real jcode binary.
"""
import fcntl
import os
import socket
import subprocess
import sys
import time

run = os.environ["JCODE_RUNTIME_DIR"]
lock = os.path.join(run, "jcode-daemon.lock")
sock = os.path.join(run, "jcode.sock")
pidf = os.path.join(run, "stub-daemon.pid")


def daemon_up():
    """True when something else holds the daemon lock."""
    try:
        with open(lock, "a+") as handle:
            fcntl.flock(handle, fcntl.LOCK_EX | fcntl.LOCK_NB)
            fcntl.flock(handle, fcntl.LOCK_UN)
        return False
    except OSError:
        return True


def hold():
    handle = open(lock, "a+")
    fcntl.flock(handle, fcntl.LOCK_EX)
    server = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
    try:
        os.unlink(sock)
    except FileNotFoundError:
        pass
    server.bind(sock)
    server.listen(8)
    with open(pidf, "w") as out:
        out.write(str(os.getpid()))
    # A crash has to be simulated from inside the box, because the daemon's pid
    # is namespaced and not addressable from the host. The test asks for one by
    # giving the holder a lifetime.
    lifetime = os.environ.get("STUB_CRASH_AFTER")
    if lifetime:
        time.sleep(float(lifetime))
        return
    while True:
        time.sleep(3600)


def main():
    # __hold is the holder itself, not a subcommand: check it before anything
    # else, or the filter below hides it.
    if "__hold" in sys.argv[1:]:
        hold()
        return 0
    args = [a for a in sys.argv[1:] if not a.startswith("--")]
    if not args or args[0] != "server":
        # Used as the client too, by the smoke test, to report which state a launch
        # used without starting an agent.
        print(os.environ["JCODE_RUNTIME_DIR"], end="")
        return 0
    action = args[1] if len(args) > 1 else "start"
    if action == "start":
        if daemon_up():
            return 0
        subprocess.Popen(
            [sys.executable, os.path.abspath(__file__), "__hold"],
            start_new_session=True,
            stdout=subprocess.DEVNULL,
            stderr=subprocess.DEVNULL,
        )
        for _ in range(50):
            if daemon_up() and os.path.exists(sock):
                return 0
            time.sleep(0.1)
        return 1
    if action == "stop":
        try:
            with open(pidf) as handle:
                os.kill(int(handle.read().strip()), 15)
        except (OSError, ValueError):
            pass
        for _ in range(50):
            if not daemon_up():
                break
            time.sleep(0.1)
        try:
            os.unlink(sock)
        except FileNotFoundError:
            pass
        try:
            os.unlink(pidf)
        except FileNotFoundError:
            pass
        return 0
    return 0


if __name__ == "__main__":
    sys.exit(main())
