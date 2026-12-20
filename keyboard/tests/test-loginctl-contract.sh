#!/usr/bin/env bash
# SPDX-License-Identifier: MIT
# SPDX-FileCopyrightText: 2026 Samson <https://github.com/samson1357924>
set -eu
root=$(cd "$(dirname "$0")/../.." && pwd)
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT
cat > "$tmp/cat" << 'EOF'
#!/usr/bin/env bash
echo systemd
EOF
cat > "$tmp/loginctl" << 'EOF'
#!/usr/bin/env bash
if [ "${SCENARIO:-}" = "$1" ]; then exit 1; fi
case "$1:$2" in
 list-sessions:*) printf '1\n2\n' ;;
 list-seats:*) printf 'seat0\nseat1\n' ;;
 show-session:1) printf 'User=1000\nName=test\n' ;;
 show-session:2) if [ "${SCENARIO:-}" = session ]; then exit 1; fi ;;
 show-user:*) printf '1000\n'; [ "${SCENARIO:-}" != user ] ;;
 show-seat:seat0)
    if [ "${SCENARIO:-}" = idle ]; then echo ActiveSession=; exit 0; fi
    printf 'ActiveSession=1\n'; [ "${SCENARIO:-}" != seat ] ;;
 show-seat:seat1)
    [ "$5" = --all ] || exit 1
    case "${SCENARIO:-}" in
        missing) exit 0 ;;
        wrong) echo Other= ;;
        duplicate) printf 'ActiveSession=1\nActiveSession=\n' ;;
        unverified) echo ActiveSession=2 ;;
        *) echo ActiveSession= ;;
    esac ;;
esac
EOF
chmod +x "$tmp/cat" "$tmp/loginctl"
export PATH="$tmp:$PATH"
bash "$root/keyboard/tests/loginctl-contract-check.sh" > /dev/null
SCENARIO=idle bash "$root/keyboard/tests/loginctl-contract-check.sh" --allow-idle | grep -q "^SKIP:"
for scenario in missing wrong duplicate list-sessions list-seats session user seat unverified; do
    if SCENARIO=$scenario bash "$root/keyboard/tests/loginctl-contract-check.sh" --allow-idle > /dev/null; then
        echo "FAIL: $scenario query error accepted" >&2
        exit 1
    fi
done
echo 'loginctl contract fixtures passed'
