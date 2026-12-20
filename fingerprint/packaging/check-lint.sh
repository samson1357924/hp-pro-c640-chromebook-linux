#!/usr/bin/env bash
# Both namcap and rpmlint can report E: diagnostics independently of status.
# Preserve the tool's output and fail on execution errors as well.
set -eu
rc=0
output="$("$@" 2>&1)" || rc=$?
printf '%s\n' "$output"
if [ "$rc" -ne 0 ]; then
    printf '::error::%s exited with status %d\n' "$1" "$rc" >&2
    exit "$rc"
fi
if [[ "$output" =~ (^|[[:space:]:])E:([[:space:]]|$) ]]; then
    printf '::error::%s reported errors\n' "$1" >&2
    exit 1
fi
