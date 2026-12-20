#!/bin/sh
# SPDX-License-Identifier: MIT
# SPDX-FileCopyrightText: 2026 Samson <https://github.com/samson1357924>
set -eu
root=$(CDPATH="" cd -- "$(dirname -- "$0")/../.." && pwd)
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT HUP INT TERM
cat > "$tmp/systemctl" << 'STUB'
#!/bin/sh
printf '%s\n' "$*" >> "$CALLS"
if [ "$STOP_STATUS" != 0 ]; then
    echo 'stub stop failure' >&2
fi
exit "$STOP_STATUS"
STUB
chmod +x "$tmp/systemctl"
export PATH="$tmp:$PATH" CALLS="$tmp/calls" STOP_STATUS=0
hook="$root/fingerprint/systemd/fprintd-sleep.sh"
sh "$hook" pre suspend > "$tmp/out" 2> "$tmp/err"
grep -Fx 'stop fprintd.service' "$CALLS" > /dev/null
grep -F 'pre suspend: stop succeeded' "$tmp/out" > /dev/null
test ! -s "$tmp/err"
: > "$CALLS"
STOP_STATUS=7
export STOP_STATUS
sh "$hook" pre hibernate > "$tmp/out" 2> "$tmp/err"
grep -Fx 'stop fprintd.service' "$CALLS" > /dev/null
grep -F 'stub stop failure' "$tmp/err" > /dev/null
grep -F 'pre hibernate: stop failed (status 7)' "$tmp/err" > /dev/null
: > "$CALLS"
sh "$hook" post suspend > "$tmp/out" 2> "$tmp/err"
grep -F 'post suspend: resumed' "$tmp/out" > /dev/null
test ! -s "$CALLS"
sh "$hook" unexpected suspend > "$tmp/out" 2> "$tmp/err"
test ! -s "$CALLS"
test ! -s "$tmp/out"
test ! -s "$tmp/err"
printf '%s\n' 'fprintd sleep hook tests passed'
