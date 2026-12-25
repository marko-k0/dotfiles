#!/bin/sh
# Stub `fish` for .github/test/fisher_bootstrap.sh.
#
# FISHER_STUB_INSTALLED  "yes" when `functions -q fisher` should succeed
# FISHER_STUB_LIST       output of `fisher list`
# FISHER_STUB_RECORD     file that receives the bootstrap handed to fish
#
# Any other invocation is treated as the plugin body: it records the bootstrap
# (when one was passed) and prints a marker instead of running fisher.
if [ "$#" -eq 2 ] && [ "$1" = "-c" ]; then
    case "$2" in
        "functions -q fisher")
            if [ "${FISHER_STUB_INSTALLED:-no}" = yes ]; then
                exit 0
            fi
            exit 1
            ;;
        "fisher list")
            printf '%s\n' "${FISHER_STUB_LIST:-}"
            exit 0
            ;;
    esac
fi

if [ -n "${FISHER_BOOTSTRAP:-}" ]; then
    cp "$FISHER_BOOTSTRAP" "${FISHER_STUB_RECORD:?FISHER_STUB_RECORD is required}"
fi
echo FISH-BODY-RAN
exit 0
