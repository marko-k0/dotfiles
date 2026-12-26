#!/bin/sh
# Stub `curl` for .github/test/fisher_bootstrap.sh.
#
# FISHER_STUB_CALLS     file that records one line per call
# FISHER_STUB_SEQUENCE  comma-separated bodies to serve: OK (a fisher function)
#                       or ERROR (an XML error page). Calls past the list serve
#                       an error page.
# Requires `-o <file>`, like the hook under test uses.
counter="${FISHER_STUB_CALLS:?FISHER_STUB_CALLS is required}"
sequence="${FISHER_STUB_SEQUENCE:-}"

n=$(( $(wc -l < "$counter") + 1 ))
echo x >> "$counter"

target=
while [ $# -gt 0 ]; do
    case "$1" in
        -o) target="$2"; shift 2 ;;
        *) shift ;;
    esac
done
if [ -z "$target" ]; then
    echo "stub curl: no -o target, the hook is not downloading to a file" >&2
    exit 2
fi

body=ERROR
index=1
for item in $(printf '%s' "$sequence" | tr ',' ' '); do
    if [ "$index" -eq "$n" ]; then
        body="$item"
    fi
    index=$((index + 1))
done

if [ "$body" = OK ]; then
    printf 'function fisher --argument-names cmd\n    echo real-fisher\nend\n' > "$target"
else
    printf '<?xml version="1.0"?><Error><Code>503</Code></Error>\n' > "$target"
fi
