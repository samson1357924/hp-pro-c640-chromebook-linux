#!/usr/bin/env bash
# SPDX-License-Identifier: MIT
# SPDX-FileCopyrightText: 2026 Samson <https://github.com/samson1357924>
set -eu
helper=$(dirname "$0")/check-lint.sh
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT
cat > "$tmp/tool" << 'EOF'
#!/usr/bin/env bash
echo stdout-marker
echo stderr-marker >&2
case "$1" in
 stdout-error) echo "E: error" ;;
 warning) echo 'W: warning' ;;
 error) echo 'E: error' >&2 ;;
 exit) exit 42 ;;
esac
EOF
chmod +x "$tmp/tool"
check() {
    expected=$1
    shift
    rc=0
    bash "$helper" "$@" > "$tmp/log" 2>&1 || rc=$?
    if [ "$1" = "$tmp/tool" ]; then
        grep -Fxq stdout-marker "$tmp/log"
        grep -Fxq stderr-marker "$tmp/log"
    fi
    if [ "$rc" -ne "$expected" ]; then
        echo "Expected exit $expected, got $rc" >&2
        exit 1
    fi
}
check 0 "$tmp/tool" clean
check 0 "$tmp/tool" warning
check 1 "$tmp/tool" error
check 1 "$tmp/tool" stdout-error
check 42 "$tmp/tool" exit
check 127 "$tmp/missing"
echo 'packaging lint fixtures passed'
