#!/usr/bin/env bash
# SPDX-License-Identifier: MIT
# SPDX-FileCopyrightText: 2026 Samson <https://github.com/samson1357924>
set -eu
helper=$(dirname "$0")/check-lint.sh
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT
cat > "$tmp/tool" << 'EOF'
#!/usr/bin/env bash
case "$1" in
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
    bash "$helper" "$@" > /dev/null 2>&1 || rc=$?
    if [ "$rc" -ne "$expected" ]; then
        echo "Expected exit $expected, got $rc" >&2
        exit 1
    fi
}
check 0 "$tmp/tool" clean
check 0 "$tmp/tool" warning
check 1 "$tmp/tool" error
check 42 "$tmp/tool" exit
check 127 "$tmp/missing"
echo 'packaging lint fixtures passed'
