#!/usr/bin/env bash
# Probe the omnigent HTTP API's authentication posture.
#
# Not part of CI: it needs a live server. Run it against a machine before and
# after enabling accounts mode (`OMNIGENT_AUTH_ENABLED=1`):
#
#   .github/test/probe_omnigent_api.sh --expect closed
#   .github/test/probe_omnigent_api.sh https://ct0.example.ts.net --expect closed
#
# `--expect open` passes while the server is still a single-user local host;
# `--expect closed` passes when the control plane answers 401/403 without
# credentials. Any other answer (connection refused, 404, 500) is reported as an
# error instead of being counted as protection, because a broken server is not a
# secured one.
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

base=""
expect=""
while [ "$#" -gt 0 ]; do
    case "$1" in
        --expect)
            if [ "$#" -lt 2 ]; then
                echo "ERROR: --expect needs a value (open or closed)" >&2
                usage
            fi
            expect="$2"
            shift 2
            ;;
        --expect=*)
            expect="${1#*=}"
            shift
            ;;
        -h|--help)
            usage
            ;;
        http://*|https://*)
            if [ -n "$base" ]; then
                echo "ERROR: only one base URL is accepted" >&2
                usage
            fi
            base="$1"
            shift
            ;;
        *)
            echo "ERROR: unknown argument: $1" >&2
            usage
            ;;
    esac
done
base="${base:-http://127.0.0.1:6767}"
expect="${expect:-open}"
case "$expect" in
    open|closed) ;;
    *)
        echo "ERROR: --expect must be 'open' or 'closed', got '${expect}'" >&2
        usage
        ;;
esac

work=$(mktemp -d)
body_file="$work/body"
session_id=""

rm_session() {
    [ -n "$session_id" ] || return 0
    local delete_status
    delete_status=$(curl -s -o /dev/null -w '%{http_code}' --max-time 10 \
        -X DELETE "${auth[@]}" "${base}/v1/sessions/${session_id}") || delete_status=000
    case "$delete_status" in
        200|204) ;;
        *) echo "WARNING: could not delete probe session ${session_id} (HTTP ${delete_status}); remove it by hand" >&2 ;;
    esac
    session_id=""
}

# Cleanup runs on any exit, including Ctrl-C between create and delete.
trap 'rm_session; rm -rf "$work"' EXIT

auth=()
if [ -n "${OMNIGENT_TOKEN:-}" ]; then
    # argv is world readable through /proc/<pid>/cmdline, so the token goes in a
    # file inside the 0700 work dir and curl reads the header from there.
    printf 'Authorization: Bearer %s\n' "$OMNIGENT_TOKEN" > "$work/auth_header"
    auth=(-H "@$work/auth_header")
fi

# code METHOD PATH [BODY] -> prints the HTTP status, body lands in $body_file
code() {
    local method=$1 path=$2 payload=${3:-}
    if [ -n "$payload" ]; then
        curl -s -o "$body_file" -w '%{http_code}' --max-time 10 \
            -X "$method" "${auth[@]}" -H 'Content-Type: application/json' \
            -d "$payload" "${base}${path}" || echo 000
    else
        curl -s -o "$body_file" -w '%{http_code}' --max-time 10 \
            -X "$method" "${auth[@]}" "${base}${path}" || echo 000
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
case "$status_hosts" in
    200) verdict=open ;;
    401|403) verdict=closed ;;
    000)
        echo "ERROR: ${base} did not answer (connection failed or timed out)" >&2
        exit 2
        ;;
    *)
        echo "ERROR: GET ${base}/v1/hosts returned ${status_hosts}; expected 200, 401 or 403" >&2
        exit 2
        ;;
esac

host_id=""
if [ "$verdict" = "open" ]; then
    host_id=$(json_field hosts host_id)
fi

status_root=skip
status_etc=skip
if [ -n "$host_id" ]; then
    status_root=$(code GET "/v1/hosts/${host_id}/filesystem")
    status_etc=$(code GET "/v1/hosts/${host_id}/filesystem/etc")
fi

status_create=skip
status_envs=skip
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
            if [ -z "$session_id" ]; then
                echo "WARNING: session created but its id was not returned; it may need manual removal" >&2
            fi
        fi
    fi
fi
if [ -n "$session_id" ]; then
    status_envs=$(code GET "/v1/sessions/${session_id}/resources/environments")
    rm_session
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
