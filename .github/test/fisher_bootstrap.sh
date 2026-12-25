#!/usr/bin/env bash
# Offline tests for the Fisher bootstrap in run_after_10_fish.sh.
# `curl` and `fish` are replaced by the stubs in fixtures/, so the retry,
# rejection and no-op paths run in CI without network access or a fish install.
set -uo pipefail

repo="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
hook="$repo/.chezmoiscripts/run_after_10_fish.sh"
fixtures="$repo/.github/test/fixtures"
work="$(mktemp -d)"
trap 'rm -rf "$work"' EXIT

total=0
fails=0
case_fails=0
fail() { echo "  FAIL: $*" >&2; case_fails=$((case_fails + 1)); }
check() { total=$((total + 1)); }
end_case() {
    if [ "$case_fails" -eq 0 ]; then echo "ok: $name"; else fails=$((fails + case_fails)); fi
    case_fails=0
}

# Sets $bin, $home, $tmpd, $log and the stub environment for case $1, and puts
# the stubs on PATH under the names the hook calls.
new_case() {
    name="$1"
    bin="$work/$name/bin"
    home="$work/$name/home"
    tmpd="$work/$name/tmp"
    log="$work/$name/log"
    mkdir -p "$bin" "$home/.config/fish" "$tmpd"

    cp "$fixtures/stub-curl.sh" "$bin/curl"
    cp "$fixtures/stub-fish.sh" "$bin/fish"
    chmod +x "$bin/curl" "$bin/fish"

    printf 'jorgebucaran/nvm.fish\n' > "$home/.config/fish/fish_plugins"

    export FISHER_STUB_CALLS="$work/$name/calls"
    export FISHER_STUB_RECORD="$work/$name/sourced.fish"
    : > "$FISHER_STUB_CALLS"
}

run_hook() {
    HOME="$home" TMPDIR="$tmpd" PATH="$bin:$PATH" bash "$hook" > "$log" 2>&1
    rc=$?
}

calls() { wc -l < "$FISHER_STUB_CALLS" | tr -d ' '; }
tmp_left() { find "$tmpd" -mindepth 1 | wc -l | tr -d ' '; }
retry_lines() { grep -c 'did not validate' "$log" || true; }

# ---- 1. two invalid responses, then a valid one: bootstrap succeeds
new_case retry-then-ok
export FISHER_STUB_SEQUENCE=ERROR,ERROR,OK FISHER_STUB_INSTALLED=no
run_hook
check; [ "$rc" -eq 0 ] || fail "exit $rc, expected 0"
check; [ "$(calls)" -eq 3 ] || fail "$(calls) download attempts, expected 3"
check; [ "$(retry_lines)" -eq 2 ] || fail "$(retry_lines) retry log lines, expected 2"
check; grep -q FISH-BODY-RAN "$log" || fail "fish body never ran"
check; grep -q real-fisher "$FISHER_STUB_RECORD" 2>/dev/null ||
    fail "the file handed to fish is not the valid download"
check; [ "$(tmp_left)" -eq 0 ] || fail "temp file left behind"
end_case

# ---- 2. every response invalid: five attempts, clear error, no leftovers
new_case always-invalid
export FISHER_STUB_SEQUENCE=ERROR,ERROR,ERROR,ERROR,ERROR FISHER_STUB_INSTALLED=no
run_hook
check; [ "$rc" -ne 0 ] || fail "exited 0, expected failure"
check; [ "$(calls)" -eq 5 ] || fail "$(calls) download attempts, expected 5"
check; grep -q 'ERROR: could not download Fisher' "$log" || fail "no ERROR line for the download"
check; grep -q raw.githubusercontent.com "$log" || fail "the ERROR line does not name the URL"
check; grep -q FISH-BODY-RAN "$log" && fail "fish ran despite a failed download"
check; [ "$(tmp_left)" -eq 0 ] || fail "temp file left behind on failure"
end_case

# ---- 3. Fisher already installed with plugin drift: no download at all
new_case installed-drift
export FISHER_STUB_SEQUENCE=OK FISHER_STUB_INSTALLED=yes
export FISHER_STUB_LIST=PatrickF1/fzf.fish
run_hook
check; [ "$rc" -eq 0 ] || fail "exit $rc, expected 0"
check; [ "$(calls)" -eq 0 ] || fail "$(calls) downloads although Fisher is installed"
check; grep -q FISH-BODY-RAN "$log" || fail "fisher update never ran"
end_case

# ---- 4. Fisher installed and the plugin list already matches: no-op path
new_case installed-match
export FISHER_STUB_SEQUENCE=OK FISHER_STUB_INSTALLED=yes
export FISHER_STUB_LIST=jorgebucaran/nvm.fish
run_hook
check; [ "$rc" -eq 0 ] || fail "exit $rc, expected 0"
check; [ "$(calls)" -eq 0 ] || fail "$(calls) downloads on the no-op path"
check; grep -q 'plugins match fish_plugins' "$log" || fail "no-op path not taken"
check; grep -q FISH-BODY-RAN "$log" && fail "fisher ran on the no-op path"
end_case

if [ "$fails" -ne 0 ]; then
    echo "$fails assertion(s) failed of $total" >&2
    exit 1
fi
echo "fisher bootstrap: $total assertions passed"
