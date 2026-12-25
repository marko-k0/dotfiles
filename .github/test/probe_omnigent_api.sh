#!/usr/bin/env bash
# Probe the omnigent HTTP API's authentication posture.
#
# Not part of CI: it needs a live server. Run it against a machine before and
# after enabling accounts mode (`OMNIGENT_AUTH_ENABLED=1`):
#
#   .github/test/probe_omnigent_api.sh http://127.0.0.1:6767 --expect closed
#
# `--expect open` passes while the server is still a single-user local host;
# `--expect closed` passes once the probes answer 401/403. A local server that
# answers 200 without credentials is the finding this script documents: the API
# is then reachable by any local process (including an agent inside a bwrap
# sandbox, which shares the network namespace) and, behind `tailscale serve`, by
# any device on the tailnet.
#
# The probe creates one session with `workspace: "/"` and deletes it again,
# because a relative-cwd agent imposes no workspace boundary. It does not run a
# turn, so it never launches a harness.
#
# Environment variables:
#   OMNIGENT_TOKEN   bearer token to send, e.g. from `POST /auth/login`.
#                    Empty means "send no credentials", which is the point.
set -uo pipefail

usage() {
    echo "usage: $0 [base-url] [--expect open|closed]" >&2
    exit 2
}

base=${1:-http://127.0.0.1:6767}
expect=open
if [ "${3:-}" = open ] || [ "${3:-}" = closed ]; then
    expect=$3
fi
case "$base" in
    http://*|https://*) ;;
    *) usage ;;
esac
case "$expect" in
    open|closed) ;;
    *) usage ;;
esac

work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT
body_file="$work/body"

auth=()
if [ -n "${OMNIGENT_TOKEN:-}" ]; then
    auth=(-H "Authorization: Bearer ${OMNIGENT_TOKEN}")
fi

# code METHOD PATH [BODY] -> prints the HTTP status, body lands in $body_file
code() {
    local method=$1 path=$2 payload=${3:-}
    if [ -n "$payload" ]; then
        curl -s -o "$body_file" -w '%{http_code}' --max-time 10 \
            -X "$method" "${auth[@]}" -H 'Content-Type: application/json' \
            -d "$payload" "${base}${path}"
    else
        curl -s -o "$body_file" -w '%{http_code}' --max-time 10 \
            -X "$method" "${auth[@]}" "${base}${path}"
    fi
}

json_field() {
    python3 - "$body_file" "$@" <<'PY'
import json, sys
path, *keys = sys.argv[1:]
try:
    value = json.load(open(path))
except Exception:
    print("")
    raise SystemExit
for key in keys:
    if isinstance(value, dict):
        value = value.get(key)
    elif isinstance(value, list) and value:
        value = value[0].get(key) if isinstance(value[0], dict) else None
    else:
        value = None
print(value or "")
PY
}

status_hosts=$(code GET /v1/hosts)
verdict=closed
[ "$status_hosts" = "200" ] && verdict=open

host_id=""
[ "$verdict" = "open" ] && host_id=$(json_field hosts host_id)

status_root=skip
status_etc=skip
if [ -n "$host_id" ]; then
    status_root=$(code GET "/v1/hosts/${host_id}/filesystem")
    status_etc=$(code GET "/v1/hosts/${host_id}/filesystem/etc")
fi

status_create=skip
status_envs=skip
session_id=""
if [ "$verdict" = "open" ]; then
    code GET '/v1/agents?limit=50' >/dev/null
    agent_id=$(python3 - "$body_file" <<'PY'
import json, sys
try:
    agents = json.load(open(sys.argv[1])).get("data") or []
except Exception:
    agents = []
pick = next((a for a in agents if (a.get("harness") or "").endswith("-native")), None)
print(pick["id"] if pick else "")
PY
)
    if [ -n "$agent_id" ]; then
        status_create=$(code POST /v1/sessions "{\"agent_id\":\"${agent_id}\",\"workspace\":\"/\"}")
        if [ "$status_create" = "201" ]; then
            session_id=$(json_field id)
        fi
    fi
fi
if [ -n "$session_id" ]; then
    status_envs=$(code GET "/v1/sessions/${session_id}/resources/environments")
    code DELETE "/v1/sessions/${session_id}" >/dev/null
fi

printf '%-42s %s\n' "GET /v1/hosts" "$status_hosts"
printf '%-42s %s\n' "GET /v1/hosts/<id>/filesystem" "$status_root"
printf '%-42s %s\n' "GET /v1/hosts/<id>/filesystem/etc" "$status_etc"
printf '%-42s %s\n' "POST /v1/sessions (workspace /)" "$status_create"
printf '%-42s %s\n' "GET .../resources/environments" "$status_envs"
printf '%-42s %s\n' "verdict" "$verdict"

if [ "$verdict" = "$expect" ]; then
    echo "OK: posture is '${expect}'"
    exit 0
fi
echo "MISMATCH: expected '${expect}', observed '${verdict}'" >&2
exit 1
