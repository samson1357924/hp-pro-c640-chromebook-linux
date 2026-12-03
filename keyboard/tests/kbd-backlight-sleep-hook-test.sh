#!/usr/bin/env bash
# SPDX-License-Identifier: MIT
# SPDX-FileCopyrightText: 2026 Samson <https://github.com/samson1357924>
# kbd-backlight-sleep-hook-test.sh - unit tests for the system-sleep hook.
#
# The hook now works through HANDOFF FILES, not by restoring brightness
# itself. No root, no real sysfs, no real D-Bus, no writes to real /run/user:
# everything lives in a temp dir and gdbus/sudo/loginctl/ectool are stubbed
# via PATH. The frozen-user.slice scenario is simulated by making gdbus/sudo
# fail immediately (STUB_FROZEN=1); the hook must never call them at all.
set -euo pipefail

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "$HERE/../.." && pwd)"
HOOK="$REPO_ROOT/keyboard/systemd/c640-kbd-backlight-sleep.sh"

TMP_DIR="$(mktemp -d)"
trap 'rm -rf "$TMP_DIR"' EXIT
STUB_DIR="$TMP_DIR/stubs"
STATE_DIR="$TMP_DIR/state"
FAKE_SYSFS="$TMP_DIR/brightness"
FAKE_MAX="$TMP_DIR/max_brightness"
HANDOFF_DIR="$TMP_DIR/handoff"
RUN_USER_ROOT="$TMP_DIR/run-user"
GDBUS_LOG="$TMP_DIR/gdbus.log"
ECTOOL_LOG="$TMP_DIR/ectool.log"
SUDO_LOG="$TMP_DIR/sudo.log"
LOGINCTL_LOG="$TMP_DIR/loginctl.log"
HOOK_ERR="$TMP_DIR/hook.err"
CHMOD_LOG="$TMP_DIR/chmod.log"
CHOWN_LOG="$TMP_DIR/chown.log"
MKTEMP_LOG="$TMP_DIR/mktemp.log"
MV_LOG="$TMP_DIR/mv.log"
CP_LOG="$TMP_DIR/cp.log"
STAT_COUNT="$TMP_DIR/stat-count"
PUBLISH_OUT="$TMP_DIR/publish.out"
HOOK_MARKER_DIR="$TMP_DIR/publish-markers"
FALLBACK_DIR="$TMP_DIR/tmp-fallback"
SUSPEND_FILE="$HANDOFF_DIR/c640-kbd-backlight.suspend"
RESUME_FILE="$HANDOFF_DIR/c640-kbd-backlight.resume"
HANDOFF_POINTER_FILE="$HANDOFF_DIR/c640-kbd-backlight.current"
CYCLE_FILE="$STATE_DIR/cycle"
# Stage 6: in pointer mode the live pair lives at <token>.suspend/.resume.
# Resolve through the pointer after every hook invocation so the EXISTING
# assertions keep checking the files the hook actually published; with no
# pointer (legacy fixtures / failed pre) this returns the fixed names.
handoff_path() {
    local dir="$1" kind="$2" token
    if [ -f "$dir/c640-kbd-backlight.current" ]; then
        token="$(cat "$dir/c640-kbd-backlight.current" 2> /dev/null || echo '')"
        token="${token%$'\n'}"
        if [[ "$token" =~ ^[0-9]{1,10}-[0-9]{1,10}-[0-9a-f]{6,12}$ ]]; then
            printf '%s/%s.%s\n' "$dir" "$token" "$kind"
            return 0
        fi
    fi
    printf '%s/c640-kbd-backlight.%s\n' "$dir" "$kind"
}
refresh_handoff_paths() {
    SUSPEND_FILE="$(handoff_path "$HANDOFF_DIR" suspend)"
    RESUME_FILE="$(handoff_path "$HANDOFF_DIR" resume)"
}
C640_TEST_TOKEN="1763800000-1000-a1b2c3d4e5f6"
C640_OLD_TOKEN="1763700000-1000-001122334455"
# The independent oracle runs with the runner's ORIGINAL PATH and the real
# interpreter, never with the stub PATH used to drive the hook.  Capture both
# before any stub is installed (the hook's own python3 is stubbed below).
CLEAN_PATH="$PATH"
REAL_PYTHON="$(command -v python3)"
ORACLE_PY="$TMP_DIR/dir-oracle.py"
mkdir -p "$STUB_DIR" "$STATE_DIR" "$HANDOFF_DIR" "$RUN_USER_ROOT" "$FALLBACK_DIR" \
    "$HOOK_MARKER_DIR"

passed=0
failed=0
ok() {
    printf 'PASS: %s\n' "$1"
    passed=$((passed + 1))
}
bad() {
    printf 'FAIL: %s\n' "$1" >&2
    failed=$((failed + 1))
}
assert_eq() {
    local label="$1" expected="$2" actual="$3"
    if [ "$actual" = "$expected" ]; then
        ok "$label"
    else
        bad "$label (expected '$expected', got '$actual')"
    fi
}
assert_file() {
    local label="$1" file="$2" expected="$3" actual
    actual="$(cat "$file" 2> /dev/null || echo '<missing>')"
    assert_eq "$label" "$expected" "$actual"
}
assert_absent() {
    local label="$1" file="$2"
    if [ -e "$file" ]; then
        bad "$label (file still exists)"
    else
        ok "$label"
    fi
}
assert_present() {
    local label="$1" file="$2"
    if [ -e "$file" ]; then
        ok "$label"
    else
        bad "$label (file missing)"
    fi
}
assert_empty_log() {
    local label="$1" file="$2" actual
    actual="$(cat "$file" 2> /dev/null || echo '')"
    assert_eq "$label" "" "$actual"
}
assert_mode() {
    local label="$1" expected="$2" file="$3" actual
    actual="$(stat -c %a "$file" 2> /dev/null || echo '<missing>')"
    assert_eq "$label" "$expected" "$actual"
}
assert_owner() {
    local label="$1" expected="$2" file="$3" actual
    actual="$(stat -c '%u:%g' "$file" 2> /dev/null || echo '<missing>')"
    assert_eq "$label" "$expected" "$actual"
}
# stat-only owner/mode checks pass even when the hook omits chmod/chown,
# because mktemp already creates a 0600 file owned by the current user. The
# recorded stub calls below are what make those hook steps falsifiable.
assert_log_matches() {
    local label="$1" file="$2" pattern="$3" actual
    actual="$(cat "$file" 2> /dev/null || echo '')"
    if printf '%s\n' "$actual" | grep -Eq -- "$pattern"; then
        ok "$label"
    else
        bad "$label (no match for '$pattern' in: $actual)"
    fi
}
# The hook must not touch any session/user bus or any brightness tool in post.
assert_no_bus_or_led_writes() {
    local tag="$1"
    assert_empty_log "gdbus never called ($tag)" "$GDBUS_LOG"
    assert_empty_log "sudo never called ($tag)" "$SUDO_LOG"
    assert_empty_log "ectool never called ($tag)" "$ECTOOL_LOG"
}
# Resume wire format is "<token> <epoch> <action> <committed_value>".  The
# committed value is the post-verified payload from the root marker; pass it
# as the 4th argument when a case needs to pin it, otherwise only its presence
# and 1..10 digit shape are checked.  Use resume_token()/resume_committed() to
# read individual fields for cross-checking.
assert_resume_flag() {
    local label="$1" action="$2" file="${3:-$RESUME_FILE}" value="${4:-}" content
    content="$(cat "$file" 2> /dev/null || echo '<missing>')"
    if [[ "$content" =~ ^[0-9]{1,10}-[0-9]{1,10}-[0-9a-f]{6,12}[[:space:]][0-9]+[[:space:]]"$action"[[:space:]]([0-9]{1,10})$ ]]; then
        if [ -z "$value" ] || [ "${BASH_REMATCH[1]}" = "$value" ]; then
            ok "$label"
            return 0
        fi
    fi
    bad "$label (expected '<token> <epoch> $action ${value:-<committed>}', got '$content')"
}

resume_token() {
    local file="${1:-$RESUME_FILE}" content
    content="$(cat "$file" 2> /dev/null || echo '')"
    if [[ "$content" =~ ^([0-9]{1,10}-[0-9]{1,10}-[0-9a-f]{6,12})[[:space:]][0-9]+[[:space:]][A-Za-z]+[[:space:]][0-9]{1,10}$ ]]; then
        printf '%s' "${BASH_REMATCH[1]}"
    fi
}

resume_committed() {
    local file="${1:-$RESUME_FILE}" content
    content="$(cat "$file" 2> /dev/null || echo '')"
    if [[ "$content" =~ ^[0-9]{1,10}-[0-9]{1,10}-[0-9a-f]{6,12}[[:space:]][0-9]+[[:space:]][A-Za-z]+[[:space:]]([0-9]{1,10})$ ]]; then
        printf '%s' "${BASH_REMATCH[1]}"
    fi
}

# Suspend wire format: "<token> <value> published".  This helper only validates
# the handoff; use suspend_token() to read the token for comparison with the
# root marker / resume flag.
assert_suspend_handoff() {
    local label="$1" value="$2" file="${3:-$SUSPEND_FILE}" content token val
    content="$(cat "$file" 2> /dev/null || echo '<missing>')"
    if [[ "$content" =~ ^([0-9]{1,10}-[0-9]{1,10}-[0-9a-f]{6,12})[[:space:]]([0-9]+)[[:space:]]published$ ]]; then
        token="${BASH_REMATCH[1]}"
        val="${BASH_REMATCH[2]}"
        if [ "$val" = "$value" ]; then
            ok "$label"
            return 0
        fi
    fi
    bad "$label (expected '<token> $value published', got '$content')"
}

suspend_token() {
    local file="${1:-$SUSPEND_FILE}" content
    content="$(cat "$file" 2> /dev/null || echo '')"
    if [[ "$content" =~ ^([0-9]{1,10}-[0-9]{1,10}-[0-9a-f]{6,12})[[:space:]][0-9]+[[:space:]]published$ ]]; then
        printf '%s' "${BASH_REMATCH[1]}"
    fi
}

# Root commit marker: "<token> <dev:ino> <value>" (legacy 2 columns are
# intentionally refused by the hook).  The 3rd argument is the committed
# value; it defaults to 7 to keep the older call sites unchanged.
assert_cycle_marker() {
    local label="$1" token="$2" value="${3:-7}" file="${4:-$CYCLE_FILE}" content
    content="$(cat "$file" 2> /dev/null || echo '<missing>')"
    if [ "$content" = "$token $(stat -c '%d:%i' "$SUSPEND_FILE" 2> /dev/null || echo '<missing>') $value" ]; then
        ok "$label"
    else
        bad "$label (expected '$token <suspend dev:ino> $value', got '$content')"
    fi
}

# Prime a committed cycle for POST-only cases (no pre in that case): write a
# suspend handoff plus its matching root commit marker without going through
# save_state, so root-state assertions stay meaningful.
prime_cycle() {
    local value="${1:-7}" token="${2:-$C640_TEST_TOKEN}" file="${3:-$SUSPEND_FILE}" ident
    mkdir -p "$HANDOFF_DIR"
    printf '%s %s published\n' "$token" "$value" > "$file"
    ident="$(stat -c '%d:%i' "$file")"
    printf '%s %s %s\n' "$token" "$ident" "$value" > "$CYCLE_FILE"
    chmod 600 "$CYCLE_FILE"
}
# A failed publish must not leave its temp file behind.
assert_no_handoff_temp() {
    local label="$1" dir="${2:-$HANDOFF_DIR}" found
    found="$(find "$dir" -maxdepth 1 -name '.c640-kbd-handoff.*' -print -quit 2> /dev/null || echo '')"
    if [ -n "$found" ]; then
        bad "$label (left $found behind)"
    else
        ok "$label"
    fi
}
# The fd publisher never calls `mv`; success is recorded as `OK dev:ino` on
# stdout.  A guard rejection must leave no publish record at all (an empty
# MV_LOG would be a vacuous pass with the new implementation).
assert_no_handoff_publish() {
    local label="$1" out
    out="$(cat "$PUBLISH_OUT" 2> /dev/null || echo '')"
    assert_eq "$label" "" "$out"
}
assert_text_matches() {
    local label="$1" text="$2" pattern="$3"
    if printf '%s\n' "$text" | grep -Eq -- "$pattern"; then
        ok "$label"
    else
        bad "$label (no match for '$pattern' in: $text)"
    fi
}
# dev:ino of the Nth recorded successful publish (1 = first).  pre now emits
# TWO `OK dev:ino` records (suspend, then root cycle marker), so `tail -n1`
# would bind to the wrong inode.  Phase C consumes the same records as
# PUBLISHED_IDENTITY.
published_identity() {
    local nth="${1:-1}"
    sed -n 's/^OK \([0-9][0-9]*:[0-9][0-9]*\)$/\1/p' "$PUBLISH_OUT" \
        2> /dev/null | sed -n "${nth}p"
}
assert_publish_identity() {
    local label="$1" file="$2" nth="${3:-1}" expected actual
    expected="$(stat -c '%d:%i' "$file" 2> /dev/null || echo '<missing>')"
    actual="$(published_identity "$nth")"
    assert_eq "$label" "$expected" "$actual"
}
# Independent oracle: a separate python3 program under the CLEAN_PATH reads
# every directory entry with lstat (name/dev/ino/mode/uid/gid) and hashes
# regular-file bytes.  It does not source the hook, use its stubs, or trust
# any hook log, so "zero mutation" comparisons cannot pass on empty logs.
cat > "$ORACLE_PY" << 'PY'
import hashlib
import os
import stat
import sys

root = sys.argv[1]
rows = []
for name in sorted(os.listdir(root)):
    path = os.path.join(root, name)
    st = os.lstat(path)
    digest = ""
    if stat.S_ISREG(st.st_mode):
        with open(path, "rb") as handle:
            digest = hashlib.sha256(handle.read()).hexdigest()
    rows.append("|".join((
        name,
        str(st.st_dev),
        str(st.st_ino),
        oct(stat.S_IMODE(st.st_mode)),
        str(st.st_uid),
        str(st.st_gid),
        digest,
    )))
sys.stdout.write("\n".join(rows))
if rows:
    sys.stdout.write("\n")
PY
snapshot_dir() {
    env -i PATH="$CLEAN_PATH" "$REAL_PYTHON" "$ORACLE_PY" "$1" 2> /dev/null \
        || echo '<unreadable>'
}
assert_snapshot_same() {
    local label="$1" dir="$2" expected="$3" actual
    actual="$(snapshot_dir "$dir")"
    assert_eq "$label" "$expected" "$actual"
}

# --- stubs -----------------------------------------------------------------
cat > "$STUB_DIR/gdbus" << 'STUB'
#!/bin/sh
printf 'gdbus %s | XDG=%s BUS=%s\n' "$*" "${XDG_RUNTIME_DIR:-}" "${DBUS_SESSION_BUS_ADDRESS:-}" >> "$STUB_GDBUS_LOG"
# Frozen user.slice simulation: any attempt to reach the session bus dies
# immediately, exactly like a frozen/timeout'd gdbus call on real S3 resume.
if [ "${STUB_FROZEN:-0}" = "1" ]; then
    exit 124
fi
case "$*" in
    *org.gnome.ScreenSaver*GetActive*)
        if [ "${STUB_GNOME_ACTIVE:-false}" = "true" ]; then
            printf '(true,)\n'
        else
            printf '(false,)\n'
        fi
        ;;
    *org.freedesktop.ScreenSaver*GetActive*)
        if [ "${STUB_FDO_ACTIVE:-false}" = "true" ]; then
            printf '(true,)\n'
        else
            printf '(false,)\n'
        fi
        ;;
esac
exit 0
STUB

# Drop "-u <user>" and run the rest as the current (unprivileged) test user.
# Any invocation at all is a bug in the new hook, so it is logged and, when
# frozen, fails immediately.
cat > "$STUB_DIR/sudo" << 'STUB'
#!/bin/sh
printf 'sudo %s\n' "$*" >> "$STUB_SUDO_LOG"
if [ "${STUB_FROZEN:-0}" = "1" ]; then
    exit 124
fi
if [ "${1:-}" = "-u" ]; then
    shift 2
fi
exec "$@"
STUB

# loginctl stub.  `list-sessions --no-legend` supplies only SESSION IDs; the
# real properties come from `show-session <id>` and the seat's active session
# from `show-seat <seat> -p ActiveSession` (Key=Value, no --value).  Each mode
# models a realistic host; an idle SSH session is Active=no/Remote=yes and a
# greeter is Class=greeter, neither of which may own the handoff.
# STUB_UID_FIELD defaults to the real schema `User=`; the legacy-UID
# sensitivity case flips ONLY that key to `UID=`, leaving every other
# property in the PASS state, so the hook's schema choice is falsifiable.
cat > "$STUB_DIR/loginctl" << 'STUB'
#!/bin/sh
printf 'loginctl %s\n' "$*" >> "${STUB_LOGINCTL_LOG:-/dev/null}"
_mode="${STUB_LOGINCTL_MODE:-none}"
_field="${STUB_UID_FIELD:-User}"
_me="$(id -u)"
_nobody="$(id -u nobody)"

_graphical() { # id uid seat type state
    printf 'Id=%s\nName=%s\n%s=%s\nSeat=%s\nTTY=tty7\nType=%s\nClass=user\nActive=yes\nRemote=no\nState=%s\n' \
        "$1" "$1" "$_field" "$2" "$3" "$4" "$5"
}
# Single-property override helper for the load-bearing gate cases: every
# property except the one under test stays in the PASS state, and the session
# IS its seat's ActiveSession.  That makes exactly one gate responsible for
# exclusion, so removing that gate must change the outcome.
_props() { # id uid seat type class active remote state
    printf 'Id=%s\nName=%s\n%s=%s\nSeat=%s\nTTY=tty7\nType=%s\nClass=%s\nActive=%s\nRemote=%s\nState=%s\n' \
        "$1" "$1" "$_field" "$2" "$3" "$4" "$5" "$6" "$7" "$8"
}
_idle_ssh() { # id uid
    printf 'Id=%s\nName=%s\n%s=%s\nSeat=seat0\nTTY=pts/0\nType=tty\nClass=user\nActive=no\nRemote=yes\nState=idle\n' \
        "$1" "$1" "$_field" "$2"
}
_greeter() { # id uid
    printf 'Id=%s\nName=%s\n%s=%s\nSeat=seat0\nTTY=tty2\nType=x11\nClass=greeter\nActive=yes\nRemote=no\nState=active\n' \
        "$1" "$1" "$_field" "$2"
}

_cmd="${1:-}"
if [ "$_cmd" = "show-session" ]; then
    case "$_mode:$2" in
        real:3 | idle-ssh:3 | pre-post-other:3 | bad-dir-mode:3)
            _graphical 3 "$_me" seat0 wayland active ;;
        closing:3) _graphical 3 "$_me" seat0 wayland closing ;;
        pre-post-other:7 | bad-dir-missing:3 | bad-dir-owner:3)
            _graphical "${2:-3}" "$_nobody" seat0 wayland active ;;
        idle-ssh:4) _idle_ssh 4 "$_nobody" ;;
        greeter-user:5) _greeter 5 "$_nobody" ;;
        greeter-user:6) _graphical 6 "$_me" seat0 x11 active ;;
        ambiguous:10) _graphical 10 "$_me" seat0 wayland active ;;
        ambiguous:11) _graphical 11 "$_nobody" seat1 x11 active ;;
        active-no:20) _props 20 "$_me" seat0 wayland user no no active ;;
        remote-yes:30) _props 30 "$_me" seat0 x11 user yes yes active ;;
        seat-active:41) _graphical 41 "$_me" seat0 wayland active ;;
        seat-active:42) _graphical 42 "$_me" seat0 x11 active ;;
        greeter-active:50) _greeter 50 "$_me" ;;
        greeter-active:51) _graphical 51 "$_me" seat0 x11 active ;;
        type-tty:60) _props 60 "$_me" seat0 tty user yes no active ;;
        c-prefix:c1) _graphical c1 "$_me" seat0 wayland active ;;
    esac
    exit 0
fi
if [ "$_cmd" = "show-seat" ]; then
    case "$_mode:$2" in
        real:seat0 | idle-ssh:seat0 | bad-dir-*:seat0 | closing:seat0)
            printf 'Name=seat0\nActiveSession=3\n' ;;
        pre-post-other:seat0) printf 'Name=seat0\nActiveSession=7\n' ;;
        greeter-user:seat0) printf 'Name=seat0\nActiveSession=6\n' ;;
        ambiguous:seat0) printf 'Name=seat0\nActiveSession=10\n' ;;
        ambiguous:seat1) printf 'Name=seat1\nActiveSession=11\n' ;;
        active-no:seat0) printf 'Name=seat0\nActiveSession=20\n' ;;
        remote-yes:seat0) printf 'Name=seat0\nActiveSession=30\n' ;;
        seat-active:seat0) printf 'Name=seat0\nActiveSession=41\n' ;;
        greeter-active:seat0) printf 'Name=seat0\nActiveSession=50\n' ;;
        type-tty:seat0) printf 'Name=seat0\nActiveSession=60\n' ;;
        c-prefix:seat0) printf 'Name=seat0\nActiveSession=c1\n' ;;
    esac
    exit 0
fi

# SESSION UID USER SEAT LEADER CLASS TTY IDLE SINCE (real column layout).
case "$_mode" in
    real | bad-dir-mode | closing)
        printf '3 %s %s seat0 %s user tty7 no 2026-11-25 08:00\n' "$_me" "$(id -nu)" "$_me" ;;
    bad-dir-missing | bad-dir-owner)
        printf '3 %s nobody seat0 %s user tty7 no 2026-11-25 08:00\n' "$_nobody" "$_nobody" ;;
    idle-ssh)
        printf '3 %s %s seat0 %s user tty7 no 2026-11-25 08:00\n' "$_me" "$(id -nu)" "$_me"
        printf '4 %s nobody seat0 %s user pts/0 yes 2026-11-25 09:00\n' "$_nobody" "$_nobody" ;;
    pre-post-other)
        printf '7 %s nobody seat0 %s user tty7 no 2026-11-25 08:00\n' "$_nobody" "$_nobody" ;;
    greeter-user)
        printf '5 %s nobody seat0 %s greeter tty2 no 2026-11-25 07:00\n' "$_nobody" "$_nobody"
        printf '6 %s %s seat0 %s user tty7 no 2026-11-25 08:00\n' "$_me" "$(id -nu)" "$_me" ;;
    ambiguous)
        printf '10 %s %s seat0 %s user tty7 no 2026-11-25 08:00\n' "$_me" "$(id -nu)" "$_me"
        printf '11 %s nobody seat1 %s user tty7 no 2026-11-25 08:00\n' "$_nobody" "$_nobody" ;;
    active-no)
        printf '20 %s %s seat0 %s user tty7 no 2026-11-25 08:00\n' "$_me" "$(id -nu)" "$_me" ;;
    remote-yes)
        printf '30 %s %s seat0 %s user tty7 no 2026-11-25 08:00\n' "$_me" "$(id -nu)" "$_me" ;;
    seat-active)
        printf '41 %s %s seat0 %s user tty7 no 2026-11-25 08:00\n' "$_me" "$(id -nu)" "$_me"
        printf '42 %s %s seat0 %s user tty7 no 2026-11-25 08:00\n' "$_me" "$(id -nu)" "$_me" ;;
    greeter-active)
        printf '50 %s %s seat0 %s greeter tty2 no 2026-11-25 07:00\n' "$_me" "$(id -nu)" "$_me"
        printf '51 %s %s seat0 %s user tty7 no 2026-11-25 08:00\n' "$_me" "$(id -nu)" "$_me" ;;
    type-tty)
        printf '60 %s %s seat0 %s user tty7 no 2026-11-25 08:00\n' "$_me" "$(id -nu)" "$_me" ;;
    c-prefix)
        # systemd's session_id_valid() also accepts c-prefixed IDs.
        printf 'c1 %s %s seat0 %s user tty7 no 2026-11-25 08:00\n' "$_me" "$(id -nu)" "$_me" ;;
    ambiguous-ids)
        # Malformed / reserved IDs.  show-session must NEVER be called for
        # any of them and _session_uid must fail closed with 0 candidates.
        printf 'c;1 %s %s seat0 %s user tty7 no 2026-11-25 08:00\n' "$_me" "$(id -nu)" "$_me"
        printf '../x %s %s seat0 %s user tty7 no 2026-11-25 08:00\n' "$_me" "$(id -nu)" "$_me"
        printf 'self %s %s seat0 %s user tty7 no 2026-11-25 08:00\n' "$_me" "$(id -nu)" "$_me"
        printf 'auto %s %s seat0 %s user tty7 no 2026-11-25 08:00\n' "$_me" "$(id -nu)" "$_me"
        # A whitespace-bearing raw ID: list-sessions column splitting leaves
        # "c" as the first field; show-session must not see the raw value.
        printf 'c 1 %s %s seat0 %s user tty7 no 2026-11-25 08:00\n' "$_me" "$(id -nu)" "$_me" ;;
esac
exit 0
STUB

cat > "$STUB_DIR/ectool" << 'STUB'
#!/bin/sh
printf 'ectool %s\n' "$*" >> "$STUB_ECTOOL_LOG"
if [ "${1:-}" = "pwmgetkblight" ]; then
    printf '100\n'
fi
exit 0
STUB
# Legacy chmod/chown stubs are kept to prove the fd publisher does NOT go
# back to pathname-based chmod/chown: those calls are now fchmod/fchown inside
# the pinned python helper.  They exec the real binaries so any other caller
# (save_state / the cycle-uid pin) still behaves normally.
cat > "$STUB_DIR/chmod" << 'STUB'
#!/bin/sh
printf 'chmod %s\n' "$*" >> "$STUB_CHMOD_LOG"
exec /bin/chmod "$@"
STUB
cat > "$STUB_DIR/chown" << 'STUB'
#!/bin/sh
printf 'chown %s\n' "$*" >> "$STUB_CHOWN_LOG"
exec /bin/chown "$@"
STUB
# Legacy mktemp stub: the fd publisher never calls mktemp, but save_state and
# the cycle-uid pin still use same-directory mktemp.  Kept so those root-only
# paths remain observable; the no-/tmp-fallback case now uses the independent
# directory oracle instead of this log.
cat > "$STUB_DIR/mktemp" << 'STUB'
#!/bin/sh
printf 'mktemp %s\n' "$*" >> "$STUB_MKTEMP_LOG"
exec /usr/bin/mktemp "$@"
STUB
# Legacy mv stub: save_state and the cycle-uid pin still use `mv -T -f --`.
# The handoff publisher now uses rename(dir_fd -> dir_fd) in python, so the
# handoff rename-failure sensitivity cases use the failpoint env instead of
# STUB_MV_FAIL (an empty MV_LOG would be a vacuous pass).
cat > "$STUB_DIR/mv" << 'STUB'
#!/bin/sh
printf 'mv %s\n' "$*" >> "${STUB_MV_LOG:-/dev/null}"
_fail=0
for _arg in "$@"; do
    case "$_arg" in
        *.c640-kbd-handoff.*)
            if [ "${STUB_MV_FAIL:-0}" = "1" ]; then
                _fail=1
            fi
            ;;
    esac
done
if [ "$_fail" = "1" ]; then
    exit 1
fi
exec /bin/mv "$@"
STUB
# Any cp call is a bug: cp follows a user-controlled symlink and would
# overwrite the victim outside the runtime directory.
cat > "$STUB_DIR/cp" << 'STUB'
#!/bin/sh
printf 'cp %s\n' "$*" >> "${STUB_CP_LOG:-/dev/null}"
exec /bin/cp "$@"
STUB
# python3 is a new pre/post runtime dependency.  STUB_PYTHON_FAIL=1 models an
# interpreter that cannot be executed; the hook must warn, return nonzero
# from _publish_handoff and leave the handoff directory untouched.  Otherwise
# pass through to the real interpreter captured before the stub PATH existed.
cat > "$STUB_DIR/python3" << STUB
#!/bin/sh
if [ "\${STUB_PYTHON_FAIL:-0}" = "1" ]; then
    printf 'python3 unavailable\n' >&2
    exit 127
fi
exec "$REAL_PYTHON" "\$@"
STUB
# `id -g` is a load-bearing part of the publish contract (fchown uid:gid).
# STUB_ID_G_FAIL=1 makes ONLY -g fail; `id -nu` (session validation) still
# works, so the gid failure is isolated and must fail closed before any temp.
cat > "$STUB_DIR/id" << 'STUB'
#!/bin/sh
if [ "${STUB_ID_G_FAIL:-0}" = "1" ]; then
    for _arg in "$@"; do
        if [ "$_arg" = "-g" ]; then
            printf 'id: cannot resolve gid\n' >&2
            exit 1
        fi
    done
fi
exec /usr/bin/id "$@"
STUB
# Optional TOCTOU simulation for the -T sensitivity case.  On the Nth full
# directory-identity stat (2 = the re-check just before the rename), replace
# a regular destination with a symlink to an outside dir.  `mv -T` then
# replaces that symlink in place; plain `mv -f` follows it and drops the temp
# file into the outside dir.  With no STUB_RACE_AT this is pure passthrough.
cat > "$STUB_DIR/stat" << 'STUB'
#!/bin/sh
_count_file="${STUB_STAT_COUNT_FILE:-/dev/null}"
case "$*" in
    *'%d:%i %a %u:%g'*)
        _n=0
        if [ -r "$_count_file" ]; then
            _n="$(cat "$_count_file" 2> /dev/null || echo 0)"
        fi
        case "$_n" in '' | *[!0-9]*) _n=0 ;; esac
        _n=$((_n + 1))
        printf '%s' "$_n" > "$_count_file" 2> /dev/null || true
        if [ "$_n" = "${STUB_RACE_AT:-0}" ] && [ -n "${STUB_RACE_LINK:-}" ]; then
            rm -f "$STUB_RACE_LINK" 2> /dev/null || true
            ln -s "$STUB_RACE_TARGET" "$STUB_RACE_LINK" 2> /dev/null || true
        fi
        ;;
esac
exec /bin/stat "$@"
STUB
chmod +x "$STUB_DIR/gdbus" "$STUB_DIR/sudo" "$STUB_DIR/ectool" "$STUB_DIR/loginctl" \
    "$STUB_DIR/chmod" "$STUB_DIR/chown" "$STUB_DIR/mktemp" \
    "$STUB_DIR/mv" "$STUB_DIR/cp" "$STUB_DIR/stat" \
    "$STUB_DIR/python3" "$STUB_DIR/id"

# A failing python3 STUB is not enough to exercise the hook's interpreter
# precheck: `command -v python3` still finds the stub and the reader fails with
# "reader error".  Build a PATH with every stub EXCEPT python3 plus the system
# tools the hook uses, so `command -v python3` genuinely fails and the product
# must emit its own "python3 unavailable" fail-closed WARN.
NO_PY_BIN="$TMP_DIR/no-python-bin"
mkdir -p "$NO_PY_BIN"
for _stub in gdbus sudo ectool loginctl chmod chown mktemp mv cp stat id; do
    ln -s "$STUB_DIR/$_stub" "$NO_PY_BIN/$_stub"
done
for _tool in cat mkdir rm awk grep sed date wc head env sh; do
    _tool_src="$(command -v "$_tool" 2> /dev/null || true)"
    if [ -n "$_tool_src" ]; then
        ln -s "$_tool_src" "$NO_PY_BIN/$_tool"
    fi
done

# 0. Fixture schema self-check: the stub itself must emit the REAL loginctl
#    session schema (User=<numeric uid>, never UID=).  Without this guard a
#    future edit could silently move the stub and the hook to the same wrong
#    schema and make all the resolution cases self-confirming green.
_fixture_props="$(PATH="$STUB_DIR:$PATH" STUB_LOGINCTL_MODE=real \
    "$STUB_DIR/loginctl" show-session 3 2> /dev/null || true)"
if printf '%s\n' "$_fixture_props" | grep -Eq '^User=[0-9]+$'; then
    ok "fixture schema: stub show-session prints numeric User="
else
    bad "fixture schema: no numeric User= in stub output ($_fixture_props)"
fi
if printf '%s\n' "$_fixture_props" | grep -Eq '^UID='; then
    bad "fixture schema: stub must not print UID= ($_fixture_props)"
else
    ok "fixture schema: stub does not print UID="
fi

# --- harness ----------------------------------------------------------------
# Empty HOOK_HANDOFF_DIR means "unset": the hook must resolve /run/user/<uid>
# itself (used by the loginctl-resolution and no-user cases).
HOOK_HANDOFF_DIR="$HANDOFF_DIR"
HOOK_SUDO_USER=""
HOOK_TMPDIR=""
STUB_FROZEN=0
STUB_MV_FAIL=0
STUB_RACE_AT=0
STUB_RACE_LINK=""
STUB_RACE_TARGET=""
STUB_PYTHON_FAIL=0
STUB_ID_G_FAIL=0
HOOK_FAILPOINT=""
HOOK_POINTER_FAILPOINT=""
HOOK_POINTER_READ_FAILPOINT=""
HOOK_POINTER_READ_COUNT_FILE=""
HOOK_POINTER_READ_CLOEXEC_FILE=""
HOOK_VERIFY_FAILPOINT=""
HOOK_VERIFY_SWAP_VALUE=""
HOOK_VERIFY_COUNT_FILE=""
HOOK_VERIFY_CLOEXEC_FILE=""
HOOK_TEST_MODE=""
# Wall-clock bound for EVERY hook invocation (seconds, 0 = no timeout).  The
# liveness cases lower it to prove the root verifier cannot block resume.
HOOK_TIMEOUT_S=0
# Per-case PATH override: empty means "$STUB_DIR:$PATH"; P8 sets NO_PY_BIN.
HOOK_PATH_OVERRIDE=""
HOOK_OUTSIDE="$TMP_DIR/boundary-victim"
STUB_GNOME_ACTIVE=false
STUB_FDO_ACTIVE=false
STUB_LOGINCTL_MODE=none
STUB_UID_FIELD=User

reset_case() {
    : > "$HOOK_ERR"
    : > "$GDBUS_LOG"
    : > "$ECTOOL_LOG"
    : > "$SUDO_LOG"
    : > "$LOGINCTL_LOG"
    : > "$CHMOD_LOG"
    : > "$CHOWN_LOG"
    : > "$MKTEMP_LOG"
    : > "$MV_LOG"
    : > "$CP_LOG"
    : > "$PUBLISH_OUT"
    rm -f "$HOOK_MARKER_DIR/fchmod" "$HOOK_MARKER_DIR/fchown"
    printf '0' > "$STAT_COUNT"
    rm -f "$STATE_DIR/state" "$STATE_DIR"/.state.* "$STATE_DIR/session-uid" \
        "$STATE_DIR"/.session-uid.* "$CYCLE_FILE" "$STATE_DIR"/.cycle.* \
        "$FAKE_SYSFS" "$FAKE_MAX"
    # The root marker publisher requires the state dir to be 0700 and owned
    # by the hook process (the test runner), same as production root:0.
    chmod 700 "$STATE_DIR" 2> /dev/null || true
    # The boundary cases deliberately make the handoff path a symlink or a
    # real directory; rm -f alone cannot clean those up for the next case.
    rm -f "$SUSPEND_FILE" "$RESUME_FILE" 2> /dev/null || true
    rm -rf "$SUSPEND_FILE" "$RESUME_FILE" 2> /dev/null || true
    rm -f "$CYCLE_FILE" 2> /dev/null || true
    rm -rf "$CYCLE_FILE" 2> /dev/null || true
    rm -f "$HANDOFF_DIR"/.c640-kbd-handoff.* "$STATE_DIR"/.c640-kbd-* \
        2> /dev/null || true
    rm -f "$HANDOFF_DIR/c640-kbd-backlight.suspend" "$HANDOFF_DIR/c640-kbd-backlight.resume" \
        2> /dev/null || true
    # Stage 6: unique per-cycle pairs and the pointer are per-case state too.
    rm -rf "$HANDOFF_POINTER_FILE" 2> /dev/null || true
    rm -f "$HANDOFF_POINTER_FILE" "$HANDOFF_DIR"/[0-9]*-[0-9]*-*.suspend \
        "$HANDOFF_DIR"/[0-9]*-[0-9]*-*.resume 2> /dev/null || true
    rm -f "$RUN_USER_ROOT"/[0-9]*/c640-kbd-backlight.current \
        "$RUN_USER_ROOT"/[0-9]*/[0-9]*-[0-9]*-*.suspend \
        "$RUN_USER_ROOT"/[0-9]*/[0-9]*-[0-9]*-*.resume 2> /dev/null || true
    refresh_handoff_paths
    # Verifier failpoints can leave a hardlink/symlink target in the handoff
    # dir; remove them so later liveness cases start from a clean entry set.
    rm -f "$HANDOFF_DIR"/.c640-kbd-verify* "$HANDOFF_DIR"/.c640-kbd-pointer-link.* \
        2> /dev/null || true
    # 9ag chmods the pinned dir to 0755; restore 0700 so later cases start
    # from the same clean state (even though the override path skips the check).
    if [ -d "$HANDOFF_DIR" ]; then
        chmod 700 "$HANDOFF_DIR"
    fi
    rm -rf "$TMP_DIR/boundary-target" "$TMP_DIR/boundary-victim" "$TMP_DIR/boundary-outside"
    # The dir-swap failpoint moves the pinned dir aside; remove that too.
    rm -rf "$HANDOFF_DIR.swapped"
    rm -rf "$RUN_USER_ROOT"
    mkdir -p "$RUN_USER_ROOT/$(id -u)"
    chmod 700 "$RUN_USER_ROOT/$(id -u)"
    printf '7\n' > "$FAKE_SYSFS"
    printf '100\n' > "$FAKE_MAX"
    HOOK_HANDOFF_DIR="$HANDOFF_DIR"
    HOOK_SUDO_USER=""
    HOOK_TMPDIR=""
    STUB_FROZEN=0
    STUB_GNOME_ACTIVE=false
    STUB_FDO_ACTIVE=false
    STUB_LOGINCTL_MODE=none
    STUB_UID_FIELD=User
    STUB_MV_FAIL=0
    STUB_RACE_AT=0
    STUB_RACE_LINK=""
    STUB_RACE_TARGET=""
    STUB_PYTHON_FAIL=0
    STUB_ID_G_FAIL=0
    HOOK_FAILPOINT=""
    HOOK_POINTER_FAILPOINT=""
    HOOK_POINTER_READ_FAILPOINT=""
    HOOK_POINTER_READ_COUNT_FILE=""
    HOOK_POINTER_READ_CLOEXEC_FILE=""
    HOOK_VERIFY_FAILPOINT=""
    HOOK_VERIFY_SWAP_VALUE=""
    HOOK_VERIFY_COUNT_FILE=""
    HOOK_VERIFY_CLOEXEC_FILE=""
    HOOK_TEST_MODE=""
    HOOK_TIMEOUT_S=0
    HOOK_PATH_OVERRIDE=""
    HOOK_OUTSIDE="$TMP_DIR/boundary-victim"
}

run_hook() {
    local -a env_args=(
        "PATH=${HOOK_PATH_OVERRIDE:-$STUB_DIR:$PATH}"
        "STUB_GDBUS_LOG=$GDBUS_LOG"
        "STUB_ECTOOL_LOG=$ECTOOL_LOG"
        "STUB_SUDO_LOG=$SUDO_LOG"
        "STUB_LOGINCTL_LOG=$LOGINCTL_LOG"
        "STUB_CHMOD_LOG=$CHMOD_LOG"
        "STUB_CHOWN_LOG=$CHOWN_LOG"
        "STUB_MKTEMP_LOG=$MKTEMP_LOG"
        "STUB_MV_LOG=$MV_LOG"
        "STUB_CP_LOG=$CP_LOG"
        "STUB_MV_FAIL=$STUB_MV_FAIL"
        "STUB_STAT_COUNT_FILE=$STAT_COUNT"
        "STUB_RACE_AT=$STUB_RACE_AT"
        "STUB_RACE_LINK=$STUB_RACE_LINK"
        "STUB_RACE_TARGET=$STUB_RACE_TARGET"
        "STUB_PYTHON_FAIL=$STUB_PYTHON_FAIL"
        "STUB_ID_G_FAIL=$STUB_ID_G_FAIL"
        "C640_KBD_PUBLISH_TEST_FAILPOINT=$HOOK_FAILPOINT"
        "C640_KBD_PUBLISH_TEST_OUTSIDE=$HOOK_OUTSIDE"
        "C640_KBD_PUBLISH_TEST_MARKER_DIR=$HOOK_MARKER_DIR"
        "C640_KBD_POINTER_TEST_FAILPOINT=${HOOK_POINTER_FAILPOINT:-}"
        "STUB_LOGINCTL_MODE=$STUB_LOGINCTL_MODE"
        "STUB_UID_FIELD=$STUB_UID_FIELD"
        "STUB_GNOME_ACTIVE=$STUB_GNOME_ACTIVE"
        "STUB_FDO_ACTIVE=$STUB_FDO_ACTIVE"
        "STUB_FROZEN=$STUB_FROZEN"
        "C640_KBD_SLEEP_SYSFS=$FAKE_SYSFS"
        "C640_KBD_SLEEP_STATE_DIR=$STATE_DIR"
        "C640_KBD_HANDOFF_DIR=$HOOK_HANDOFF_DIR"
        "C640_KBD_RUN_USER_ROOT=$RUN_USER_ROOT"
    )
    # SUDO_USER is unset by default (no stale hint from the test runner).  A
    # case may set HOOK_SUDO_USER to prove the hint cannot override loginctl.
    if [ -n "$HOOK_SUDO_USER" ]; then
        env_args+=("SUDO_USER=$HOOK_SUDO_USER")
    fi
    if [ -n "$HOOK_TMPDIR" ]; then
        env_args+=("TMPDIR=$HOOK_TMPDIR")
    fi
    # Verifier test knobs are injected only for cases that exercise them.  A
    # case must set HOOK_TEST_MODE=1 as well; without it the failpoints are
    # ignored by production code (and a WARN is logged).
    if [ -n "$HOOK_VERIFY_FAILPOINT" ]; then
        env_args+=("C640_KBD_VERIFY_TEST_FAILPOINT=$HOOK_VERIFY_FAILPOINT")
    fi
    if [ -n "$HOOK_VERIFY_SWAP_VALUE" ]; then
        env_args+=("C640_KBD_VERIFY_TEST_SWAP_VALUE=$HOOK_VERIFY_SWAP_VALUE")
    fi
    if [ -n "$HOOK_VERIFY_COUNT_FILE" ]; then
        env_args+=("C640_KBD_VERIFY_TEST_COUNT_FILE=$HOOK_VERIFY_COUNT_FILE")
    fi
    if [ -n "$HOOK_VERIFY_CLOEXEC_FILE" ]; then
        env_args+=("C640_KBD_VERIFY_TEST_CLOEXEC_FILE=$HOOK_VERIFY_CLOEXEC_FILE")
    fi
    # Pointer-reader knobs: distinct C640_KBD_POINTER_READ_TEST_* prefix and
    # still gated by C640_KBD_TEST_MODE=1 inside the hook.
    if [ -n "$HOOK_POINTER_READ_FAILPOINT" ]; then
        env_args+=("C640_KBD_POINTER_READ_TEST_FAILPOINT=$HOOK_POINTER_READ_FAILPOINT")
    fi
    if [ -n "$HOOK_POINTER_READ_COUNT_FILE" ]; then
        env_args+=("C640_KBD_POINTER_READ_TEST_COUNT_FILE=$HOOK_POINTER_READ_COUNT_FILE")
    fi
    if [ -n "$HOOK_POINTER_READ_CLOEXEC_FILE" ]; then
        env_args+=("C640_KBD_POINTER_READ_TEST_CLOEXEC_FILE=$HOOK_POINTER_READ_CLOEXEC_FILE")
    fi
    if [ -n "$HOOK_TEST_MODE" ]; then
        env_args+=("C640_KBD_TEST_MODE=$HOOK_TEST_MODE")
    fi
    # The old D-Bus knobs are removed so resolution is deterministic.
    local -a hook_cmd=(
        env -u SUDO_USER -u C640_KBD_SLEEP_USER -u C640_KBD_SLEEP_UID
        -u C640_KBD_SLEEP_BUS -u C640_KBD_SLEEP_DELAY
        -u C640_KBD_TEST_MODE -u C640_KBD_VERIFY_TEST_FAILPOINT
        -u C640_KBD_POINTER_TEST_FAILPOINT
        -u C640_KBD_VERIFY_TEST_SWAP_VALUE
        -u C640_KBD_VERIFY_TEST_COUNT_FILE
        -u C640_KBD_VERIFY_TEST_CLOEXEC_FILE
        -u C640_KBD_POINTER_READ_TEST_FAILPOINT
        -u C640_KBD_POINTER_READ_TEST_COUNT_FILE
        -u C640_KBD_POINTER_READ_TEST_CLOEXEC_FILE
        "${env_args[@]}" "$HOOK" "$@"
    )
    # Every invocation is wall-clock bounded when requested; a blocking-open
    # regression must show up as a timeout instead of hanging the suite.
    if [ "${HOOK_TIMEOUT_S:-0}" -gt 0 ] 2> /dev/null; then
        timeout -s KILL "$HOOK_TIMEOUT_S" "${hook_cmd[@]}" \
            >> "$PUBLISH_OUT" 2>> "$HOOK_ERR" || true
    else
        "${hook_cmd[@]}" >> "$PUBLISH_OUT" 2>> "$HOOK_ERR" || true
    fi
    refresh_handoff_paths
}

# Source the hook read-only and call its session resolver directly, so the
# return value of _session_uid itself is testable (not only its downstream
# handoff side effects).  The stub's loginctl is on PATH and logs every call.
_probe_session_uid() {
    (
        export PATH="$STUB_DIR:$PATH"
        export C640_KBD_SLEEP_SOURCE_ONLY=1
        export C640_KBD_RUN_USER_ROOT="$RUN_USER_ROOT"
        export STUB_LOGINCTL_MODE="$STUB_LOGINCTL_MODE"
        export STUB_UID_FIELD="$STUB_UID_FIELD"
        export STUB_LOGINCTL_LOG="$LOGINCTL_LOG"
        # shellcheck source=../systemd/c640-kbd-backlight-sleep.sh
        . "$HOOK"
        _session_uid
    ) 2>> "$HOOK_ERR"
}

# Source the hook read-only and call ONLY its fd publisher, bypassing the
# pointer reader entirely.  This is the only way to exercise the publisher's
# own directory O_NOFOLLOW guard: in the full hook the bounded reader rejects
# a symlinked handoff directory first.  stdout carries the OK record (asserted
# via PUBLISH_OUT) and stderr carries the "cannot publish ..." WARN.  Passing
# an empty uid makes _runtime_dir_ok check only existence, so the dirfd open
# is the sole guard, exactly as with a C640_KBD_HANDOFF_DIR override.
_publish_probe() {
    local probe_dir="$1" probe_out="$2"
    (
        export PATH="$STUB_DIR:$PATH"
        export C640_KBD_SLEEP_SOURCE_ONLY=1
        export C640_KBD_SLEEP_SYSFS="$FAKE_SYSFS"
        export C640_KBD_SLEEP_STATE_DIR="$STATE_DIR"
        export C640_KBD_RUN_USER_ROOT="$RUN_USER_ROOT"
        export STUB_PYTHON_FAIL=0
        # shellcheck source=../systemd/c640-kbd-backlight-sleep.sh
        . "$HOOK"
        _publish_handoff "$probe_dir/publish-probe.suspend" "7 published" "" ""
    ) > "$probe_out" 2>> "$HOOK_ERR"
}

if [ ! -f "$HOOK" ]; then
    printf 'FAIL: sleep hook not found at %s\n' "$HOOK" >&2
    exit 1
fi

# 1. pre stores the value in BOTH places; post only publishes the resume flag.
#    The brightness and the root state are left completely untouched.
reset_case
run_hook pre suspend
assert_mode "root state dir is 0700" "700" "$STATE_DIR"
assert_mode "root state file is 0600" "600" "$STATE_DIR/state"
assert_file "pre saves root state" "$STATE_DIR/state" "7"
assert_suspend_handoff "pre publishes suspend handoff" "7"
assert_mode "suspend handoff is 0600" "600" "$SUSPEND_FILE"
# The publish is now an fd-pinned rename; its success record is `OK dev:ino`.
assert_log_matches "publish records OK dev:ino" "$PUBLISH_OUT" '^OK [0-9]+:[0-9]+$'
assert_publish_identity "publish identity matches published inode" "$SUSPEND_FILE" 1
assert_empty_log "publish has no cp fallback" "$CP_LOG"
printf '0\n' > "$FAKE_SYSFS"
run_hook post suspend
assert_file "post does NOT write sysfs" "$FAKE_SYSFS" "0"
assert_file "post does NOT consume root state" "$STATE_DIR/state" "7"
assert_suspend_handoff "post does NOT change suspend handoff" "7"
assert_resume_flag "post publishes <epoch> suspend flag" "suspend"
assert_mode "resume handoff is 0600" "600" "$RESUME_FILE"
assert_no_bus_or_led_writes "pre/post delegate"

# 2. Frozen user.slice simulation: gdbus/sudo die with 124 the instant they are
#    called. The hook must never call them, must never restore or delete state,
#    and must return quickly so resume is not blocked.
reset_case
run_hook pre suspend
STUB_FROZEN=1
printf '0\n' > "$FAKE_SYSFS"
start_us="${EPOCHREALTIME/./}"
run_hook post suspend
end_us="${EPOCHREALTIME/./}"
elapsed_ms=$(((end_us - start_us) / 1000))
if [ "$elapsed_ms" -lt 2000 ]; then
    ok "frozen post returns quickly (${elapsed_ms}ms)"
else
    bad "frozen post blocked for ${elapsed_ms}ms"
fi
assert_file "frozen: brightness untouched" "$FAKE_SYSFS" "0"
assert_file "frozen: state untouched" "$STATE_DIR/state" "7"
assert_resume_flag "frozen: resume flag still written" "suspend"
assert_no_bus_or_led_writes "frozen"

# 3/4. A ScreenSaver answer is irrelevant in either direction: post never asks.
reset_case
run_hook pre suspend
printf '0\n' > "$FAKE_SYSFS"
STUB_GNOME_ACTIVE=true
run_hook post suspend
assert_file "active ScreenSaver: no sysfs write" "$FAKE_SYSFS" "0"
assert_file "active ScreenSaver: state retained" "$STATE_DIR/state" "7"
assert_no_bus_or_led_writes "active ScreenSaver"
reset_case
run_hook pre suspend
printf '0\n' > "$FAKE_SYSFS"
STUB_GNOME_ACTIVE=false
run_hook post suspend
assert_file "inactive ScreenSaver: no sysfs write" "$FAKE_SYSFS" "0"
assert_file "inactive ScreenSaver: state retained" "$STATE_DIR/state" "7"
assert_no_bus_or_led_writes "inactive ScreenSaver"

# 5. A brightness of 0 is a valid handoff value; post must not re-light.
reset_case
printf '0\n' > "$FAKE_SYSFS"
run_hook pre suspend
assert_file "0: root state" "$STATE_DIR/state" "0"
assert_suspend_handoff "0: suspend handoff" "0"
printf '5\n' > "$FAKE_SYSFS"
run_hook post suspend
assert_file "0: post does not write sysfs" "$FAKE_SYSFS" "5"
assert_file "0: state retained" "$STATE_DIR/state" "0"
assert_resume_flag "0: resume flag written" "suspend"

# 6. No state file: post still publishes the flag and never touches brightness.
#    Prime a committed cycle directly so no root state file is created by pre.
reset_case
printf '9\n' > "$FAKE_SYSFS"
prime_cycle 9
run_hook post suspend
assert_file "no state: brightness untouched" "$FAKE_SYSFS" "9"
assert_absent "no state: no root state created" "$STATE_DIR/state"
assert_resume_flag "no state: resume flag written" "suspend"

# 7. Clamping moved to the daemon: the handoff stores the raw value verbatim
#    even when max_brightness shrinks, and post neither clamps nor writes.
reset_case
printf '70\n' > "$FAKE_SYSFS"
run_hook pre suspend
assert_suspend_handoff "clamp: handoff stores raw 70" "70"
assert_file "clamp: root state stores raw 70" "$STATE_DIR/state" "70"
printf '0\n' > "$FAKE_SYSFS"
printf '50\n' > "$FAKE_MAX"
run_hook post suspend
assert_suspend_handoff "clamp: handoff unchanged after post" "70"
assert_file "clamp: post does not clamp/write" "$FAKE_SYSFS" "0"

# 8. ectool is a READ source in pre only; post must never invoke it.
reset_case
rm -f "$FAKE_SYSFS"
run_hook pre suspend
assert_file "ectool: pre reads via ectool" "$STATE_DIR/state" "100"
assert_suspend_handoff "ectool: handoff stores ectool reading" "100"
: > "$ECTOOL_LOG"
run_hook post suspend
assert_no_bus_or_led_writes "ectool post"
assert_file "ectool: state retained" "$STATE_DIR/state" "100"
assert_resume_flag "ectool: resume flag written" "suspend"

# 9. Without C640_KBD_HANDOFF_DIR, one active local graphical session (checked
#    with show-session + show-seat ActiveSession) supplies the uid.  The
#    handoff lands in $RUN_USER_ROOT/<uid>, 0600 and chowned to that user.
reset_case
HOOK_HANDOFF_DIR=""
STUB_LOGINCTL_MODE=real
_user_dir="$RUN_USER_ROOT/$(id -u)"
run_hook pre suspend
assert_suspend_handoff "loginctl: suspend handoff in uid runtime dir" "7" "$(handoff_path "$_user_dir" suspend)"
assert_mode "loginctl: suspend handoff 0600" "600" "$(handoff_path "$_user_dir" suspend)"
assert_owner "loginctl: suspend handoff chowned to session user" "$(id -u):$(id -g)" "$(handoff_path "$_user_dir" suspend)"
assert_file "loginctl: pre pins the chosen uid root-only" "$STATE_DIR/session-uid" "$(id -u)"
assert_mode "loginctl: cycle uid file is 0600" "600" "$STATE_DIR/session-uid"
# fchmod/fchown now happen inside the pinned python helper, so the old
# pathname-based chmod/chown log assertions would be vacuous.  The positive
# evidence is the `OK dev:ino` record plus the real stat mode/owner above;
# failpoints 9u/9y make the fchown/fchmod steps independently falsifiable.
assert_log_matches "loginctl: suspend publish identity recorded" "$PUBLISH_OUT" '^OK [0-9]+:[0-9]+$'
assert_publish_identity "loginctl: suspend identity matches inode" "$(handoff_path "$_user_dir" suspend)" 1
assert_log_matches "loginctl: selected session/seat logged" "$HOOK_ERR" "selected session 3 on seat seat0 for uid $(id -u)"
assert_log_matches "loginctl: handoff path logged" "$HOOK_ERR" "pre handoff dir $_user_dir for uid $(id -u)"
assert_log_matches "loginctl: show-session consulted" "$LOGINCTL_LOG" '^loginctl show-session 3$'
assert_log_matches "loginctl: show-seat ActiveSession consulted" "$LOGINCTL_LOG" '^loginctl show-seat seat0 -p ActiveSession$'
printf '0\n' > "$FAKE_SYSFS"
: > "$CHMOD_LOG"
: > "$CHOWN_LOG"
run_hook post suspend
assert_file "loginctl: post leaves sysfs alone" "$FAKE_SYSFS" "0"
assert_file "loginctl: state retained" "$STATE_DIR/state" "7"
assert_mode "loginctl: resume handoff 0600" "600" "$(handoff_path "$_user_dir" resume)"
assert_owner "loginctl: resume handoff chowned to session user" "$(id -u):$(id -g)" "$(handoff_path "$_user_dir" resume)"
assert_log_matches "loginctl: resume publish identity recorded" "$PUBLISH_OUT" '^OK [0-9]+:[0-9]+$'
assert_publish_identity "loginctl: resume identity matches inode" "$(handoff_path "$_user_dir" resume)" 3
assert_log_matches "loginctl: post handoff path logged" "$HOOK_ERR" "post handoff dir $_user_dir for uid $(id -u)"
if grep -q 'list-sessions --no-legend' "$LOGINCTL_LOG"; then
    ok "loginctl list-sessions --no-legend consulted"
else
    bad "loginctl was not consulted: $(cat "$LOGINCTL_LOG")"
fi
assert_empty_log "no gdbus calls (loginctl case)" "$GDBUS_LOG"
assert_empty_log "no sudo calls (loginctl case)" "$SUDO_LOG"
assert_empty_log "no ectool calls (loginctl case)" "$ECTOOL_LOG"

# 9b. A local graphical user session plus an IDLE SSH session.  The old
#     IDLE=yes/CLASS=active heuristic picked the SSH user (nobody); the
#     explicit Active/Remote/Class/Type/Seat properties must pick the local
#     graphical uid instead.
reset_case
HOOK_HANDOFF_DIR=""
STUB_LOGINCTL_MODE=idle-ssh
_nobody_uid="$(id -u nobody)"
mkdir -p "$RUN_USER_ROOT/$_nobody_uid"
chmod 700 "$RUN_USER_ROOT/$_nobody_uid"
_user_dir="$RUN_USER_ROOT/$(id -u)"
run_hook pre suspend
assert_suspend_handoff "idle-ssh: handoff in local graphical user's dir" "7" "$(handoff_path "$_user_dir" suspend)"
assert_absent "idle-ssh: no handoff in idle SSH user's dir" "$(handoff_path "$RUN_USER_ROOT/$_nobody_uid" suspend)"
assert_log_matches "idle-ssh: show-session checked both sessions" "$LOGINCTL_LOG" '^loginctl show-session 4$'
assert_log_matches "idle-ssh: selected session 3 on seat0" "$HOOK_ERR" "selected session 3 on seat seat0 for uid $(id -u)"
printf '0\n' > "$FAKE_SYSFS"
run_hook post suspend
assert_resume_flag "idle-ssh: resume flag written for graphical user" "suspend" "$(handoff_path "$_user_dir" resume)"
assert_absent "idle-ssh: no resume flag in SSH user's dir" "$(handoff_path "$RUN_USER_ROOT/$_nobody_uid" resume)"
assert_mode "idle-ssh: resume handoff only in graphical dir" "600" "$(handoff_path "$_user_dir" resume)"
assert_empty_log "idle-ssh: no gdbus calls" "$GDBUS_LOG"

# 9c. Greeter + user on the same seat: the greeter (Class=greeter) is never
#     a handoff owner even though it is Active=yes and local.
reset_case
HOOK_HANDOFF_DIR=""
STUB_LOGINCTL_MODE=greeter-user
mkdir -p "$RUN_USER_ROOT/$_nobody_uid"
chmod 700 "$RUN_USER_ROOT/$_nobody_uid"
_user_dir="$RUN_USER_ROOT/$(id -u)"
run_hook pre suspend
assert_suspend_handoff "greeter+user: handoff in the user session dir" "7" "$(handoff_path "$_user_dir" suspend)"
assert_absent "greeter+user: no handoff in greeter's dir" "$(handoff_path "$RUN_USER_ROOT/$_nobody_uid" suspend)"
assert_log_matches "greeter+user: show-session checked greeter" "$LOGINCTL_LOG" '^loginctl show-session 5$'
assert_log_matches "greeter+user: selected the user session" "$HOOK_ERR" "selected session 6 on seat seat0 for uid $(id -u)"
assert_log_matches "greeter+user: seat active session verified" "$LOGINCTL_LOG" '^loginctl show-seat seat0 -p ActiveSession$'

# 9d. Two active local graphical sessions on two different seats: no single
#     owner is safe.  Both pre and post fail closed; root state is still
#     saved and neither runtime dir receives a handoff.
reset_case
HOOK_HANDOFF_DIR=""
STUB_LOGINCTL_MODE=ambiguous
_user_dir="$RUN_USER_ROOT/$(id -u)"
_other_dir="$RUN_USER_ROOT/$_nobody_uid"
mkdir -p "$_user_dir" "$_other_dir"
chmod 700 "$_user_dir" "$_other_dir"
run_hook pre suspend
assert_file "ambiguous: root state still saved" "$STATE_DIR/state" "7"
assert_absent "ambiguous: no suspend handoff in seat0 user dir" "$(handoff_path "$_user_dir" suspend)"
assert_absent "ambiguous: no suspend handoff in seat1 user dir" "$(handoff_path "$_other_dir" suspend)"
assert_absent "ambiguous: no cycle uid pinned" "$STATE_DIR/session-uid"
assert_log_matches "ambiguous: fail-closed WARN names 2 candidates" "$HOOK_ERR" 'session selection fail-closed: 2 candidates'
assert_log_matches "ambiguous: fail-closed WARN names both sessions" "$HOOK_ERR" 'session 10 on seat seat0, session 11 on seat seat1'
assert_log_matches "ambiguous: show-session checked both seats" "$LOGINCTL_LOG" '^loginctl show-session 11$'
run_hook post suspend
assert_absent "ambiguous: no resume flag in seat0 user dir" "$(handoff_path "$_user_dir" resume)"
assert_absent "ambiguous: no resume flag in seat1 user dir" "$(handoff_path "$_other_dir" resume)"
assert_log_matches "ambiguous: post fails closed without cycle uid" "$HOOK_ERR" 'no cycle uid file'

# 9e. pre/post split: the session changes between the two phases.  post
#     WARNs about the change but still writes to the uid pinned by pre.
reset_case
HOOK_HANDOFF_DIR=""
STUB_LOGINCTL_MODE=real
_user_dir="$RUN_USER_ROOT/$(id -u)"
run_hook pre suspend
STUB_LOGINCTL_MODE=pre-post-other
: > "$HOOK_ERR"
run_hook post suspend
assert_resume_flag "pre/post split: resume flag uses pre's uid dir" "suspend" "$(handoff_path "$_user_dir" resume)"
assert_log_matches "pre/post split: WARN reports the changed session" "$HOOK_ERR" 'session changed since pre'
assert_absent "pre/post split: no resume flag in the new session's dir" "$(handoff_path "$RUN_USER_ROOT/$_nobody_uid" resume)"

# 9f. SUDO_USER is only a hint at most: a sudo issued from an SSH session
#     must not override the loginctl-verified local graphical user.
reset_case
HOOK_HANDOFF_DIR=""
STUB_LOGINCTL_MODE=idle-ssh
HOOK_SUDO_USER="$(id -nu nobody)"
mkdir -p "$RUN_USER_ROOT/$_nobody_uid"
chmod 700 "$RUN_USER_ROOT/$_nobody_uid"
_user_dir="$RUN_USER_ROOT/$(id -u)"
run_hook pre suspend
assert_suspend_handoff "SUDO_USER hint: handoff still in graphical user's dir" "7" "$(handoff_path "$_user_dir" suspend)"
assert_absent "SUDO_USER hint: no handoff in SUDO_USER's dir" "$(handoff_path "$RUN_USER_ROOT/$_nobody_uid" suspend)"

# 9g. Runtime dir validation: pre/post must never create, chmod or chown a
#     user runtime dir.  Missing, wrong-owner or world-writable dirs fail
#     closed with a WARN while the root diagnostic snapshot is still saved.
reset_case
HOOK_HANDOFF_DIR=""
STUB_LOGINCTL_MODE=bad-dir-missing
run_hook pre suspend
assert_file "runtime dir missing: root state still saved" "$STATE_DIR/state" "7"
assert_absent "runtime dir missing: no handoff" "$(handoff_path "$RUN_USER_ROOT/$_nobody_uid" suspend)"
assert_absent "runtime dir missing: hook did not create the dir" "$RUN_USER_ROOT/$_nobody_uid"
assert_log_matches "runtime dir missing: fail-closed WARN" "$HOOK_ERR" 'runtime dir .* missing/insecure'

reset_case
HOOK_HANDOFF_DIR=""
STUB_LOGINCTL_MODE=bad-dir-owner
mkdir -p "$RUN_USER_ROOT/$_nobody_uid"
chmod 700 "$RUN_USER_ROOT/$_nobody_uid"
run_hook pre suspend
assert_absent "runtime dir wrong owner: no handoff" "$(handoff_path "$RUN_USER_ROOT/$_nobody_uid" suspend)"
assert_log_matches "runtime dir wrong owner: fail-closed WARN" "$HOOK_ERR" 'runtime dir .* missing/insecure'
assert_mode "runtime dir wrong owner: hook did not chmod it" "700" "$RUN_USER_ROOT/$_nobody_uid"
assert_empty_log "runtime dir wrong owner: hook did not chown it" "$CHOWN_LOG"

reset_case
HOOK_HANDOFF_DIR=""
STUB_LOGINCTL_MODE=bad-dir-mode
_user_dir="$RUN_USER_ROOT/$(id -u)"
chmod 777 "$_user_dir"
run_hook pre suspend
assert_absent "runtime dir world-writable: no handoff" "$(handoff_path "$_user_dir" suspend)"
assert_log_matches "runtime dir world-writable: fail-closed WARN" "$HOOK_ERR" 'runtime dir .* missing/insecure'
assert_mode "runtime dir world-writable: hook did not tighten it" "777" "$_user_dir"

# post validates the pinned uid's runtime dir too.
reset_case
HOOK_HANDOFF_DIR=""
STUB_LOGINCTL_MODE=real
_user_dir="$RUN_USER_ROOT/$(id -u)"
run_hook pre suspend
chmod 777 "$_user_dir"
: > "$HOOK_ERR"
run_hook post suspend
assert_absent "runtime dir invalidated before post: no resume flag" "$(handoff_path "$_user_dir" resume)"
assert_log_matches "runtime dir invalidated before post: fail-closed WARN" "$HOOK_ERR" 'runtime dir .* missing/insecure'

# 9h. State=closing is not a live graphical session either.
reset_case
HOOK_HANDOFF_DIR=""
STUB_LOGINCTL_MODE=closing
_user_dir="$RUN_USER_ROOT/$(id -u)"
run_hook pre suspend
assert_absent "closing session: no handoff" "$(handoff_path "$_user_dir" suspend)"
assert_log_matches "closing session: fail-closed WARN" "$HOOK_ERR" 'session selection fail-closed: no active local graphical user session'

# 9i. Load-bearing gates.  Each stub below fails ONLY ONE gate (Active /
#     Remote / Class / Type / seat ActiveSession): all other properties are in
#     the PASS state and the session IS its seat's ActiveSession.  Removing
#     that one gate must turn the expected fail-closed result into a handoff.
reset_case
HOOK_HANDOFF_DIR=""
STUB_LOGINCTL_MODE=active-no
_user_dir="$RUN_USER_ROOT/$(id -u)"
run_hook pre suspend
assert_absent "gate Active=no: no handoff" "$(handoff_path "$_user_dir" suspend)"
assert_absent "gate Active=no: no cycle uid pinned" "$STATE_DIR/session-uid"
assert_log_matches "gate Active=no: fail-closed WARN" "$HOOK_ERR" 'session selection fail-closed: no active local graphical user session'

reset_case
HOOK_HANDOFF_DIR=""
STUB_LOGINCTL_MODE=remote-yes
_user_dir="$RUN_USER_ROOT/$(id -u)"
run_hook pre suspend
assert_absent "gate Remote=yes: no handoff" "$(handoff_path "$_user_dir" suspend)"
assert_absent "gate Remote=yes: no cycle uid pinned" "$STATE_DIR/session-uid"
assert_log_matches "gate Remote=yes: fail-closed WARN" "$HOOK_ERR" 'session selection fail-closed: no active local graphical user session'

reset_case
HOOK_HANDOFF_DIR=""
STUB_LOGINCTL_MODE=type-tty
_user_dir="$RUN_USER_ROOT/$(id -u)"
run_hook pre suspend
assert_absent "gate Type=tty: no handoff" "$(handoff_path "$_user_dir" suspend)"
assert_absent "gate Type=tty: no cycle uid pinned" "$STATE_DIR/session-uid"
assert_log_matches "gate Type=tty: fail-closed WARN" "$HOOK_ERR" 'session selection fail-closed: no active local graphical user session'

# Two graphical user sessions on the SAME seat, both otherwise perfect.  Only
# show-seat ActiveSession distinguishes them; removing that comparison makes
# two candidates and fail-closes instead of selecting session 41.
reset_case
HOOK_HANDOFF_DIR=""
STUB_LOGINCTL_MODE=seat-active
_user_dir="$RUN_USER_ROOT/$(id -u)"
run_hook pre suspend
assert_suspend_handoff "gate seat ActiveSession: handoff written" "7" "$(handoff_path "$_user_dir" suspend)"
assert_log_matches "gate seat ActiveSession: chose the seat's active session" "$HOOK_ERR" "selected session 41 on seat seat0 for uid $(id -u)"
assert_log_matches "gate seat ActiveSession: second session was examined" "$LOGINCTL_LOG" '^loginctl show-session 42$'
assert_log_matches "gate seat ActiveSession: show-seat consulted" "$LOGINCTL_LOG" '^loginctl show-seat seat0 -p ActiveSession$'

# Greeter and user on the same seat; the GREETER is the seat's ActiveSession,
# is Active=yes / Remote=no / Type=x11, so only Class=greeter excludes it.
reset_case
HOOK_HANDOFF_DIR=""
STUB_LOGINCTL_MODE=greeter-active
_user_dir="$RUN_USER_ROOT/$(id -u)"
run_hook pre suspend
assert_absent "gate Class=greeter: no handoff for greeter" "$(handoff_path "$_user_dir" suspend)"
assert_absent "gate Class=greeter: no cycle uid pinned" "$STATE_DIR/session-uid"
assert_log_matches "gate Class=greeter: greeter was examined" "$LOGINCTL_LOG" '^loginctl show-session 50$'
assert_log_matches "gate Class=greeter: show-seat agreed with greeter" "$LOGINCTL_LOG" '^loginctl show-seat seat0 -p ActiveSession$'
assert_log_matches "gate Class=greeter: fail-closed WARN" "$HOOK_ERR" 'session selection fail-closed: no active local graphical user session'

# 9j. Cycle uid pin file: 0644 must fail closed in post; a stale pin from a
#     previous cycle must be cleared before this cycle's failed selection so
#     post cannot reuse it.
reset_case
HOOK_HANDOFF_DIR=""
STUB_LOGINCTL_MODE=real
_user_dir="$RUN_USER_ROOT/$(id -u)"
run_hook pre suspend
# Tolerate a missing pin under a broken hook: the assertions below must still
# run (and fail) instead of aborting the whole suite via `set -e`.
chmod 644 "$STATE_DIR/session-uid" 2> /dev/null || true
: > "$HOOK_ERR"
run_hook post suspend
assert_absent "cycle uid 0644: no resume flag" "$(handoff_path "$_user_dir" resume)"
assert_log_matches "cycle uid 0644: post fails closed" "$HOOK_ERR" "$STATE_DIR/session-uid is not 0600"

reset_case
HOOK_HANDOFF_DIR=""
STUB_LOGINCTL_MODE=real
_user_dir="$RUN_USER_ROOT/$(id -u)"
run_hook pre suspend
assert_file "stale pin setup: previous cycle pinned uid" "$STATE_DIR/session-uid" "$(id -u)"
rm -f "$(handoff_path "$_user_dir" suspend)" "$(handoff_path "$_user_dir" resume)"
STUB_LOGINCTL_MODE=closing
: > "$HOOK_ERR"
run_hook pre suspend
assert_absent "stale pin: pre cleared the pin after failed selection" "$STATE_DIR/session-uid"
assert_absent "stale pin: no new handoff" "$(handoff_path "$_user_dir" suspend)"
: > "$HOOK_ERR"
run_hook post suspend
assert_absent "stale pin: post did not reuse the old uid" "$(handoff_path "$_user_dir" resume)"
assert_log_matches "stale pin: post fails closed without cycle uid" "$HOOK_ERR" 'no cycle uid file'

# 9k. post's _session_uid call is verification only.  A 0-candidate or
#     multi-candidate answer must NOT log "no handoff": post still publishes
#     the resume flag using the uid pinned by pre.
reset_case
HOOK_HANDOFF_DIR=""
STUB_LOGINCTL_MODE=real
_user_dir="$RUN_USER_ROOT/$(id -u)"
run_hook pre suspend
STUB_LOGINCTL_MODE=closing
: > "$HOOK_ERR"
run_hook post suspend
assert_resume_flag "post verification (0 candidates): resume flag still written" "suspend" "$(handoff_path "$_user_dir" resume)"
assert_log_matches "post verification (0 candidates): pinned uid still used" "$HOOK_ERR" 'verification only; pinned uid still used'
if grep -q 'no handoff' "$HOOK_ERR"; then
    bad "post verification (0 candidates): misleading 'no handoff' log"
else
    ok "post verification (0 candidates): no misleading 'no handoff' log"
fi

reset_case
HOOK_HANDOFF_DIR=""
STUB_LOGINCTL_MODE=real
_user_dir="$RUN_USER_ROOT/$(id -u)"
run_hook pre suspend
STUB_LOGINCTL_MODE=ambiguous
: > "$HOOK_ERR"
run_hook post suspend
assert_resume_flag "post verification (2 candidates): resume flag still written" "suspend" "$(handoff_path "$_user_dir" resume)"
assert_log_matches "post verification (2 candidates): pinned uid still used" "$HOOK_ERR" 'verification only; pinned uid still used'
if grep -q 'no handoff' "$HOOK_ERR"; then
    bad "post verification (2 candidates): misleading 'no handoff' log"
else
    ok "post verification (2 candidates): no misleading 'no handoff' log"
fi

# 9l. A vanished handoff dir must not be replaced by a /tmp stand-in: the
#     [ -d ] guard in _runtime_dir_ok / _publish_handoff rejects it before
#     any fd is opened.  The fd publisher never calls mktemp, so the oracle
#     inspects the fallback dir entry set directly (no vacuous log check).
reset_case
HOOK_HANDOFF_DIR="$TMP_DIR/vanished-handoff"
HOOK_TMPDIR="$FALLBACK_DIR"
_fallback_before="$(snapshot_dir "$FALLBACK_DIR")"
run_hook pre suspend
assert_absent "tmp fallback: no handoff at the vanished target" "$TMP_DIR/vanished-handoff/c640-kbd-backlight.suspend"
assert_absent "tmp fallback: nothing written into TMPDIR" "$FALLBACK_DIR/c640-kbd-backlight.suspend"
assert_snapshot_same "tmp fallback: fallback entry set unchanged" "$FALLBACK_DIR" "$_fallback_before"
assert_no_handoff_publish "tmp fallback: no publish record"
assert_log_matches "tmp fallback: fail-closed WARN" "$HOOK_ERR" 'handoff skipped \(fail-closed\)'

# 9m. Sensitivity for the finding #1 schema bug: flip ONLY the uid key from
#     the real `User=` to the legacy `UID=`.  Every other property (including
#     Active/Remote/Class/Type/Seat/State and show-seat) stays in the PASS
#     state, so a hook that reads the wrong key must fail closed here while
#     all the real-schema cases above stay green.
reset_case
HOOK_HANDOFF_DIR=""
STUB_LOGINCTL_MODE=real
STUB_UID_FIELD=UID
_user_dir="$RUN_USER_ROOT/$(id -u)"
run_hook pre suspend
assert_file "legacy-UID schema: root state still saved" "$STATE_DIR/state" "7"
assert_absent "legacy-UID schema: no suspend handoff" "$(handoff_path "$_user_dir" suspend)"
assert_absent "legacy-UID schema: no cycle uid pinned" "$STATE_DIR/session-uid"
assert_log_matches "legacy-UID schema: 0-candidate WARN" "$HOOK_ERR" 'session selection fail-closed: no active local graphical user session'
assert_log_matches "legacy-UID schema: show-session still consulted" "$LOGINCTL_LOG" '^loginctl show-session 3$'
printf '0\n' > "$FAKE_SYSFS"
run_hook post suspend
assert_absent "legacy-UID schema: no resume flag" "$(handoff_path "$_user_dir" resume)"

# 9n. Session IDs are strings, not decimal-only: systemd's session_id_valid()
#     accepts [A-Za-z0-9]+, e.g. c1.  The hook must call show-session c1,
#     accept ActiveSession=c1, select it, pin the uid in pre and write the
#     resume flag in post.
reset_case
HOOK_HANDOFF_DIR=""
STUB_LOGINCTL_MODE=c-prefix
_user_dir="$RUN_USER_ROOT/$(id -u)"
assert_eq "c-prefix id: _session_uid resolves uid" "$(id -u)" "$(_probe_session_uid)"
run_hook pre suspend
assert_suspend_handoff "c-prefix id: suspend handoff written" "7" "$(handoff_path "$_user_dir" suspend)"
assert_file "c-prefix id: uid pinned in pre" "$STATE_DIR/session-uid" "$(id -u)"
assert_log_matches "c-prefix id: selected session c1 on seat seat0" "$HOOK_ERR" "selected session c1 on seat seat0 for uid $(id -u)"
assert_log_matches "c-prefix id: show-session c1 consulted" "$LOGINCTL_LOG" '^loginctl show-session c1$'
assert_log_matches "c-prefix id: show-seat ActiveSession consulted" "$LOGINCTL_LOG" '^loginctl show-seat seat0 -p ActiveSession$'
printf '0\n' > "$FAKE_SYSFS"
: > "$HOOK_ERR"
run_hook post suspend
assert_resume_flag "c-prefix id: post wrote resume flag using pinned uid" "suspend" "$(handoff_path "$_user_dir" resume)"
assert_log_matches "c-prefix id: post used pinned uid dir" "$HOOK_ERR" "post handoff dir $_user_dir for uid $(id -u)"

# 9o. Negative session-ID cases: special characters, reserved aliases and
#     whitespace-bearing IDs must never be passed to `loginctl show-session`,
#     and _session_uid must fail closed with 0 candidates / no handoff.
reset_case
HOOK_HANDOFF_DIR=""
STUB_LOGINCTL_MODE=ambiguous-ids
assert_eq "ambiguous ids: _session_uid returns empty" "" "$(_probe_session_uid)"
assert_log_matches "ambiguous ids: 0-candidate WARN" "$HOOK_ERR" 'session selection fail-closed: no active local graphical user session'
for _bad_id in 'c;1' '../x' 'self' 'auto' 'c 1'; do
    if grep -Fqx "loginctl show-session $_bad_id" "$LOGINCTL_LOG"; then
        bad "ambiguous ids: show-session called for bad id '$_bad_id'"
    else
        ok "ambiguous ids: show-session never called for '$_bad_id'"
    fi
done
if grep -Eq '^loginctl show-session .*[[:space:]]' "$LOGINCTL_LOG"; then
    bad "ambiguous ids: show-session called with a whitespace-bearing id"
else
    ok "ambiguous ids: show-session never called with whitespace in id"
fi
: > "$HOOK_ERR"
run_hook pre suspend
assert_absent "ambiguous ids: no suspend handoff" "$(handoff_path "$RUN_USER_ROOT/$(id -u)" suspend)"
assert_absent "ambiguous ids: no cycle uid pinned" "$STATE_DIR/session-uid"
assert_file "ambiguous ids: root state still saved" "$STATE_DIR/state" "7"

# 9q. ROOT WRITE BOUNDARY - destination is a symlink to an OUTSIDE directory.
# The fd publisher rejects it via lstat(dir_fd) before creating any temp.
# The independent oracle compares the outside directory's full entry set
# (name/dev/ino/mode/uid/gid/sha256), so an empty log alone cannot pass.
reset_case
_target="$TMP_DIR/boundary-target"
mkdir -p "$_target"
printf 'SENTINEL\n' > "$_target/sentinel"
ln -s "$_target" "$SUSPEND_FILE"
_target_before="$(snapshot_dir "$_target")"
_handoff_before="$(snapshot_dir "$HANDOFF_DIR")"
run_hook pre suspend
if [ -L "$SUSPEND_FILE" ]; then
    ok "symlink-to-dir: destination symlink left intact"
else
    bad "symlink-to-dir: destination symlink was replaced/followed"
fi
assert_snapshot_same "symlink-to-dir: outside dir inode/content unchanged" "$_target" "$_target_before"
assert_snapshot_same "symlink-to-dir: handoff dir unchanged" "$HANDOFF_DIR" "$_handoff_before"
assert_no_handoff_publish "symlink-to-dir: guard rejected before publish"
assert_empty_log "symlink-to-dir: cp never called" "$CP_LOG"
assert_log_matches "symlink-to-dir: fail-closed WARN names unsafe entry" "$HOOK_ERR" 'unsafe destination entry'
assert_file "symlink-to-dir: root state still saved" "$STATE_DIR/state" "7"

# The same boundary applies to the post-phase resume flag.
reset_case
_target="$TMP_DIR/boundary-target"
mkdir -p "$_target"
ln -s "$_target" "$RESUME_FILE"
# Post verifies the commit marker before it publishes; give it a committed
# cycle so the resume destination guard is the step under test.
prime_cycle 7
_target_before="$(snapshot_dir "$_target")"
_handoff_before="$(snapshot_dir "$HANDOFF_DIR")"
run_hook post suspend
if [ -L "$RESUME_FILE" ]; then
    ok "symlink-to-dir: resume destination symlink left intact"
else
    bad "symlink-to-dir: resume destination symlink was replaced/followed"
fi
assert_snapshot_same "symlink-to-dir: post wrote nothing into outside dir" "$_target" "$_target_before"
assert_snapshot_same "symlink-to-dir: post handoff dir unchanged" "$HANDOFF_DIR" "$_handoff_before"
assert_no_handoff_publish "symlink-to-dir: post guard rejected before publish"
assert_empty_log "symlink-to-dir: post never called cp" "$CP_LOG"
assert_log_matches "symlink-to-dir: post fail-closed WARN" "$HOOK_ERR" 'unsafe destination entry'

# Same destination, but swapped AFTER the fd was opened (the old TOCTOU
# sensitivity case).  The `dir-swap` failpoint renames the whole handoff dir
# aside and creates a fresh dir at the old pathname.  Because the publisher
# holds the pinned fd, the file lands in the ORIGINAL dir and the replacement
# dir stays empty: this is the fd-based equivalent of `mv -T` protection.
reset_case
HOOK_FAILPOINT='dir-swap'
HOOK_TEST_MODE=1
_replacement_before="$(snapshot_dir "$HANDOFF_DIR")"
run_hook pre suspend
# The pointer publish is intentionally aborted by the failpoint, so the unique
# suspend file is found by name in the PINNED (swapped-aside) directory.
_swapped_suspend="$(find "$HANDOFF_DIR.swapped" -maxdepth 1 -name '*.suspend' -print -quit 2> /dev/null || echo '')"
[ -n "$_swapped_suspend" ] || _swapped_suspend="$HANDOFF_DIR.swapped/c640-kbd-backlight.suspend"
if [ -f "$_swapped_suspend" ]; then
    ok "dir-swap: handoff published into the pinned directory"
else
    bad "dir-swap: handoff was diverted by the pathname swap"
fi
assert_snapshot_same "dir-swap: new dir at original path stays empty" \
    "$HANDOFF_DIR" "$_replacement_before"
assert_suspend_handoff "dir-swap: pinned-dir handoff content" "7" "$_swapped_suspend"
assert_publish_identity "dir-swap: identity matches pinned inode" "$_swapped_suspend" 1
assert_no_handoff_temp "dir-swap: no temp in pinned dir" "$HANDOFF_DIR.swapped"
assert_no_handoff_temp "dir-swap: no temp in replacement dir" "$HANDOFF_DIR"
assert_empty_log "dir-swap: cp never called" "$CP_LOG"

# 9r. ROOT WRITE BOUNDARY - destination is a regular symlink to an external
# file.  The old cp fallback dereferenced it and overwrote the victim; the
# dir_fd lstat guard must reject the symlink before any temp is created.
reset_case
_outside="$TMP_DIR/boundary-outside"
mkdir -p "$_outside"
printf 'ORIGINAL\n' > "$_outside/victim"
ln -s "$_outside/victim" "$SUSPEND_FILE"
_outside_before="$(snapshot_dir "$_outside")"
run_hook pre suspend
assert_file "symlink-to-file: external victim not overwritten" "$_outside/victim" "ORIGINAL"
assert_snapshot_same "symlink-to-file: outside dir inode/content unchanged" "$_outside" "$_outside_before"
if [ -L "$SUSPEND_FILE" ]; then
    ok "symlink-to-file: destination symlink left intact"
else
    bad "symlink-to-file: destination symlink was replaced/followed"
fi
assert_no_handoff_publish "symlink-to-file: guard rejected before publish"
assert_empty_log "symlink-to-file: cp never called" "$CP_LOG"
assert_log_matches "symlink-to-file: fail-closed WARN names unsafe entry" "$HOOK_ERR" 'unsafe destination entry'
assert_no_handoff_temp "symlink-to-file: no temp left in handoff dir"

# Rename failure after a valid temp: no handoff, no cp fallback, and the
# handoff dir entry set is byte/inode-identical to the pre-run snapshot.
rm -f "$SUSPEND_FILE"
HOOK_FAILPOINT=rename
HOOK_TEST_MODE=1
_handoff_before="$(snapshot_dir "$HANDOFF_DIR")"
run_hook pre suspend
assert_absent "symlink-to-file: failed rename publishes no handoff" "$SUSPEND_FILE"
assert_snapshot_same "symlink-to-file: rename fail left dir identical" "$HANDOFF_DIR" "$_handoff_before"
assert_no_handoff_publish "symlink-to-file: no publish record after rename failure"
assert_empty_log "symlink-to-file: no cp fallback after rename failure" "$CP_LOG"
assert_no_handoff_temp "symlink-to-file: no temp after rename failure"
assert_log_matches "symlink-to-file: rename fail reason recorded" "$HOOK_ERR" 'injected rename failure'

# 9s. ROOT WRITE BOUNDARY - destination is a real directory.  The dir_fd
# guard must reject it explicitly before creating a temp.
reset_case
mkdir -p "$SUSPEND_FILE"
printf 'SENTINEL\n' > "$SUSPEND_FILE/keep"
_dest_before="$(snapshot_dir "$SUSPEND_FILE")"
run_hook pre suspend
if [ -d "$SUSPEND_FILE" ] && [ ! -L "$SUSPEND_FILE" ]; then
    ok "real-dir: destination directory left intact"
else
    bad "real-dir: destination directory was replaced"
fi
assert_snapshot_same "real-dir: destination dir inode/content unchanged" "$SUSPEND_FILE" "$_dest_before"
assert_no_handoff_publish "real-dir: guard rejected before publish"
assert_no_handoff_temp "real-dir: no temp left in handoff dir"
assert_empty_log "real-dir: cp never called" "$CP_LOG"
assert_log_matches "real-dir: fail-closed WARN names unsafe entry" "$HOOK_ERR" 'unsafe destination entry'

# 9t. ROOT WRITE BOUNDARY - rename fails after a valid temp.  Fail closed
# with no handoff, no publish record, no cp fallback, a WARN and zero
# mutation of the handoff directory entry set.
reset_case
HOOK_FAILPOINT=rename
HOOK_TEST_MODE=1
_handoff_before="$(snapshot_dir "$HANDOFF_DIR")"
run_hook pre suspend
assert_absent "rename fail: no suspend handoff published" "$SUSPEND_FILE"
assert_file "rename fail: root state still saved" "$STATE_DIR/state" "7"
assert_snapshot_same "rename fail: handoff dir entry set unchanged" "$HANDOFF_DIR" "$_handoff_before"
assert_no_handoff_publish "rename fail: no OK record"
assert_log_matches "rename fail: WARN cannot publish" "$HOOK_ERR" 'cannot publish .*\.suspend'
assert_log_matches "rename fail: reason recorded" "$HOOK_ERR" 'injected rename failure'
assert_empty_log "rename fail: no cp fallback" "$CP_LOG"
assert_no_handoff_temp "rename fail: temp cleaned up"

# 9u. FAILPOINT `ownership`: fchown in the pinned helper fails.  This must go
# through uid/gid resolution: with an explicit HANDOFF_DIR override the helper
# intentionally skips owner checks, so that path cannot falsify fchown at all.
# The old code merely warned and kept publishing with the wrong owner; now
# there must be no handoff and zero mutation of the runtime directory.
reset_case
HOOK_HANDOFF_DIR=""
STUB_LOGINCTL_MODE=real
HOOK_FAILPOINT=ownership
HOOK_TEST_MODE=1
_user_dir="$RUN_USER_ROOT/$(id -u)"
_dir_before="$(snapshot_dir "$_user_dir")"
run_hook pre suspend
assert_absent "ownership fail: no suspend handoff" "$(handoff_path "$_user_dir" suspend)"
assert_no_handoff_publish "ownership fail: no OK record"
assert_snapshot_same "ownership fail: handoff dir unchanged" "$_user_dir" "$_dir_before"
assert_log_matches "ownership fail: WARN names fchown failure" "$HOOK_ERR" 'injected fchown failure'
assert_file "ownership fail: fchown syscall reached" "$HOOK_MARKER_DIR/fchown" "called"
assert_no_handoff_temp "ownership fail: original temp cleaned up" "$_user_dir"
assert_file "ownership fail: root state still saved" "$STATE_DIR/state" "7"

# 9v. `id -g` fails while `id -nu` still succeeds: resolve_handoff_dir must
# fail closed BEFORE any temp is created (gid is part of the publish contract).
reset_case
HOOK_HANDOFF_DIR=""
STUB_LOGINCTL_MODE=real
STUB_ID_G_FAIL=1
_user_dir="$RUN_USER_ROOT/$(id -u)"
_dir_before="$(snapshot_dir "$_user_dir")"
run_hook pre suspend
assert_absent "id-g fail: no suspend handoff" "$(handoff_path "$_user_dir" suspend)"
assert_no_handoff_publish "id-g fail: no OK record"
assert_snapshot_same "id-g fail: runtime dir unchanged" "$_user_dir" "$_dir_before"
assert_log_matches "id-g fail: WARN names gid failure" "$HOOK_ERR" 'cannot resolve gid'
assert_file "id-g fail: root state still saved" "$STATE_DIR/state" "7"

# 9w. FAILPOINT `temp-symlink`: the temp pathname is swapped for a symlink to
# an outside victim after the fd is opened.  The helper must compare the
# lstat inode with its own fstat inode and refuse the rename.  Cleanup must
# NOT unlink the foreign inode, so the symlink survives untouched.
reset_case
_outside="$TMP_DIR/boundary-outside"
mkdir -p "$_outside"
printf 'ORIGINAL\n' > "$_outside/victim"
HOOK_FAILPOINT='temp-symlink'
HOOK_TEST_MODE=1
HOOK_OUTSIDE="$_outside/victim"
_outside_before="$(snapshot_dir "$_outside")"
run_hook pre suspend
assert_absent "temp-symlink: no handoff published" "$SUSPEND_FILE"
assert_no_handoff_publish "temp-symlink: no OK record"
assert_snapshot_same "temp-symlink: outside victim unchanged" "$_outside" "$_outside_before"
assert_log_matches "temp-symlink: WARN names identity mismatch" "$HOOK_ERR" 'temp identity changed'
_temp_path="$(find "$HANDOFF_DIR" -maxdepth 1 -name '.c640-kbd-handoff.*' -print -quit 2> /dev/null || echo '')"
if [ -n "$_temp_path" ] && [ -L "$_temp_path" ]; then
    ok "temp-symlink: foreign symlink left in place (only original inode cleaned)"
else
    bad "temp-symlink: foreign temp was removed or not a symlink ($_temp_path)"
fi
assert_eq "temp-symlink: symlink still points at outside victim" "$_outside/victim" \
    "$(readlink "$_temp_path" 2> /dev/null || echo '')"
assert_file "temp-symlink: root state still saved" "$STATE_DIR/state" "7"

# 9x. FAILPOINT `temp-regular`: the temp pathname is swapped for a DIFFERENT
# regular inode carrying foreign content.  Same inode check must refuse the
# rename; the foreign inode must not be cleaned up by the failing publisher.
reset_case
HOOK_FAILPOINT='temp-regular'
HOOK_TEST_MODE=1
run_hook pre suspend
assert_absent "temp-regular: no handoff published" "$SUSPEND_FILE"
assert_no_handoff_publish "temp-regular: no OK record"
assert_log_matches "temp-regular: WARN names identity mismatch" "$HOOK_ERR" 'temp identity changed'
_temp_path="$(find "$HANDOFF_DIR" -maxdepth 1 -name '.c640-kbd-handoff.*' -print -quit 2> /dev/null || echo '')"
if [ -n "$_temp_path" ] && [ -f "$_temp_path" ] && [ ! -L "$_temp_path" ]; then
    ok "temp-regular: foreign regular temp left in place"
else
    bad "temp-regular: foreign temp missing or not regular ($_temp_path)"
fi
assert_file "temp-regular: foreign temp content untouched" "$_temp_path" "FOREIGN"
assert_file "temp-regular: root state still saved" "$STATE_DIR/state" "7"

# 9y. FAILPOINT `mode`: fchmod is injected to fail, so the helper must abort
# before rename.  The old code ignored a chmod failure and published anyway.
reset_case
HOOK_FAILPOINT=mode
HOOK_TEST_MODE=1
_handoff_before="$(snapshot_dir "$HANDOFF_DIR")"
run_hook pre suspend
assert_absent "mode fail: no suspend handoff" "$SUSPEND_FILE"
assert_no_handoff_publish "mode fail: no OK record"
assert_snapshot_same "mode fail: handoff dir unchanged" "$HANDOFF_DIR" "$_handoff_before"
assert_log_matches "mode fail: WARN names fchmod failure" "$HOOK_ERR" 'injected fchmod failure'
assert_file "mode fail: fchmod syscall reached" "$HOOK_MARKER_DIR/fchmod" "called"
assert_no_handoff_temp "mode fail: original temp cleaned up"
assert_file "mode fail: root state still saved" "$STATE_DIR/state" "7"

# 9z. Rename failure in POST with an already-published suspend handoff: the
# successful suspend file must remain byte/inode-identical while the resume
# publish fails closed (no mutation, no OK, no temp).
reset_case
run_hook pre suspend
_handoff_before="$(snapshot_dir "$HANDOFF_DIR")"
: > "$PUBLISH_OUT"
: > "$HOOK_ERR"
HOOK_FAILPOINT=rename
HOOK_TEST_MODE=1
run_hook post suspend
assert_snapshot_same "post rename fail: suspend handoff unchanged" "$HANDOFF_DIR" "$_handoff_before"
assert_absent "post rename fail: no resume handoff" "$RESUME_FILE"
assert_no_handoff_publish "post rename fail: no OK record"
assert_log_matches "post rename fail: WARN cannot publish" "$HOOK_ERR" 'cannot publish .*\.resume'
assert_log_matches "post rename fail: reason recorded" "$HOOK_ERR" 'injected rename failure'
assert_no_handoff_temp "post rename fail: temp cleaned up"

# 9aa. python3 unavailable: a new runtime dependency must FAIL CLOSED rather
# than silently falling back to the old pathname-based writer.
reset_case
STUB_PYTHON_FAIL=1
_handoff_before="$(snapshot_dir "$HANDOFF_DIR")"
run_hook pre suspend
assert_absent "python3 missing: no suspend handoff" "$SUSPEND_FILE"
assert_no_handoff_publish "python3 missing: no OK record"
assert_snapshot_same "python3 missing: handoff dir unchanged" "$HANDOFF_DIR" "$_handoff_before"
assert_log_matches "python3 missing: WARN names interpreter" "$HOOK_ERR" 'python3 unavailable'
assert_no_handoff_temp "python3 missing: no temp created"
assert_file "python3 missing: root state still saved" "$STATE_DIR/state" "7"
# Prime a committed cycle so post reaches its own publisher and fails there.
prime_cycle 7
: > "$HOOK_ERR"
run_hook post suspend
assert_absent "python3 missing: no resume handoff" "$RESUME_FILE"
assert_log_matches "python3 missing: post also warns" "$HOOK_ERR" 'python3 unavailable'

# 9ab. Explicit HANDOFF_DIR override deliberately skips uid/gid checks.  In the
# full hook the bounded pointer reader is the first guard against a symlinked
# handoff directory; the publisher's own dirfd guard is covered by 9ab-publish
# below.  Either guard must leave the symlink target untouched.
reset_case
_link_dir="$TMP_DIR/handoff-link"
_target_dir="$TMP_DIR/real-handoff"
mkdir -p "$_target_dir"
ln -s "$_target_dir" "$_link_dir"
HOOK_HANDOFF_DIR="$_link_dir"
_target_before="$(snapshot_dir "$_target_dir")"
run_hook pre suspend
assert_absent "dir symlink: no handoff at override path" "$_link_dir/c640-kbd-backlight.suspend"
assert_absent "dir symlink: no handoff in target dir" "$_target_dir/c640-kbd-backlight.suspend"
assert_no_handoff_publish "dir symlink: no OK record"
assert_snapshot_same "dir symlink: target dir unchanged" "$_target_dir" "$_target_before"
# The bounded pointer reader rejects the symlinked directory BEFORE the
# publisher runs, so this WARN must be the reader's fd-open failure, not the
# publisher's.  The publisher's own dirfd O_NOFOLLOW guard is exercised
# separately below (case 9ab-publish), where the reader cannot pre-empt it.
assert_log_matches "dir symlink: pointer reader fail-closed WARN" "$HOOK_ERR" \
    'generation pointer read failed \(fail-closed\): .*\(IO-'
assert_file "dir symlink: root state still saved" "$STATE_DIR/state" "7"
rm -rf "$_link_dir" "$_target_dir"

# 9ab-publish. Exercise the publisher's directory O_NOFOLLOW directly: the
# pointer reader is bypassed by calling _publish_handoff through the probe
# helper, so it cannot be the guard.  Removing O_NOFOLLOW at sleep.sh:640 makes
# the helper open the symlinked directory, publish into the target and emit an
# OK record, killing the assertions below.
reset_case
_pub_link="$TMP_DIR/publish-dir-link"
_pub_target="$TMP_DIR/publish-dir-target"
mkdir -p "$_pub_target"
ln -s "$_pub_target" "$_pub_link"
_pub_target_before="$(snapshot_dir "$_pub_target")"
: > "$HOOK_ERR"
if _publish_probe "$_pub_link" "$PUBLISH_OUT"; then
    bad "publisher dir symlink: probe must fail closed"
else
    ok "publisher dir symlink: probe failed closed"
fi
assert_absent "publisher dir symlink: no handoff written to target" \
    "$_pub_target/publish-probe.suspend"
assert_no_handoff_publish "publisher dir symlink: no OK record"
assert_snapshot_same "publisher dir symlink: target dir unchanged" \
    "$_pub_target" "$_pub_target_before"
# Only the publisher's pinned-dirfd open can emit this WARN for a symlinked
# directory; the reader's "generation pointer read failed" cannot appear here.
assert_log_matches "publisher dir symlink: WARN from publisher dirfd check" \
    "$HOOK_ERR" 'cannot publish .*\.suspend: publish failed: .*(Not a directory|Too many levels of symbolic links)'
rm -rf "$_pub_link" "$_pub_target"

# 9ac. FAILPOINT `post-swap`: the published entry is replaced immediately
# after rename.  The post-verify inode/owner/mode check must catch it and
# fail closed, instead of emitting an OK record for a file we did not write.
reset_case
HOOK_FAILPOINT=post-swap
HOOK_TEST_MODE=1
run_hook pre suspend
# Failpoint leaves FOREIGN at the unique suspend path; no pointer is published
# after the failed pair, so locate the entry by name instead of the fixed name.
_foreign_suspend="$(find "$HANDOFF_DIR" -maxdepth 1 -type f -name '*.suspend' -print -quit 2> /dev/null || echo '')"
[ -n "$_foreign_suspend" ] || _foreign_suspend="$SUSPEND_FILE"
assert_file "post-swap: foreign entry not treated as handoff" "$_foreign_suspend" "FOREIGN"
assert_no_handoff_publish "post-swap: no OK record"
assert_log_matches "post-swap: WARN names identity mismatch" "$HOOK_ERR" 'published identity mismatch'
assert_no_handoff_temp "post-swap: no temp left"
assert_file "post-swap: root state still saved" "$STATE_DIR/state" "7"

# 9ad. Root creator: the temp starts owned by uid 0, then must be fchowned to
# the resolved non-root uid.  Verification must use the POST-fchown stat; the
# stale pre-chown stat used to make this fail closed in real root operation.
reset_case
HOOK_HANDOFF_DIR=""
STUB_LOGINCTL_MODE=real
HOOK_FAILPOINT='root-creator'
HOOK_TEST_MODE=1
_user_dir="$RUN_USER_ROOT/$(id -u)"
run_hook pre suspend
assert_suspend_handoff "root-creator: handoff content" "7" "$(handoff_path "$_user_dir" suspend)"
assert_owner "root-creator: owner is resolved uid:gid" "$(id -u):$(id -g)" \
    "$(handoff_path "$_user_dir" suspend)"
assert_log_matches "root-creator: records OK dev:ino" "$PUBLISH_OUT" '^OK [0-9]+:[0-9]+$'
assert_publish_identity "root-creator: identity matches inode" \
    "$(handoff_path "$_user_dir" suspend)" 1
assert_no_handoff_temp "root-creator: no temp left" "$_user_dir"

# 9ae. FAILPOINT `post-mode`: published entry keeps its inode but its mode is
# changed after rename.  Post-verify must reject it AND clean the same inode.
reset_case
HOOK_FAILPOINT='post-mode'
HOOK_TEST_MODE=1
run_hook pre suspend
assert_absent "post-mode: handoff removed" "$SUSPEND_FILE"
assert_no_handoff_publish "post-mode: no OK record"
assert_log_matches "post-mode: WARN mode mismatch" "$HOOK_ERR" 'published mode/size mismatch'
assert_no_handoff_temp "post-mode: no temp left"
assert_file "post-mode: root state still saved" "$STATE_DIR/state" "7"

# 9af. FAILPOINT `post-owner`: same inode, wrong owner after rename.  An
# unprivileged test cannot really chown away, so the oracle fakes the stat.
reset_case
HOOK_HANDOFF_DIR=""
STUB_LOGINCTL_MODE=real
HOOK_FAILPOINT='post-owner'
HOOK_TEST_MODE=1
_user_dir="$RUN_USER_ROOT/$(id -u)"
run_hook pre suspend
assert_absent "post-owner: handoff removed" "$(handoff_path "$_user_dir" suspend)"
assert_no_handoff_publish "post-owner: no OK record"
assert_log_matches "post-owner: WARN owner mismatch" "$HOOK_ERR" 'published owner mismatch'
assert_no_handoff_temp "post-owner: no temp left" "$_user_dir"
assert_file "post-owner: root state still saved" "$STATE_DIR/state" "7"

# 9ag. FAILPOINT `post-dir-mode`: the pinned dir's mode changes after rename.
# The second dir-identity recheck must fail closed and remove the handoff.
reset_case
HOOK_FAILPOINT='post-dir-mode'
HOOK_TEST_MODE=1
run_hook pre suspend
assert_absent "post-dir-mode: handoff removed" "$SUSPEND_FILE"
assert_no_handoff_publish "post-dir-mode: no OK record"
assert_log_matches "post-dir-mode: WARN dir identity changed" "$HOOK_ERR" \
    'handoff dir identity changed after rename'
assert_no_handoff_temp "post-dir-mode: no temp left"
assert_file "post-dir-mode: root state still saved" "$STATE_DIR/state" "7"

# 10. No resolvable session user: handoff is skipped, root state still saved.
reset_case
HOOK_HANDOFF_DIR=""
find "$RUN_USER_ROOT" -mindepth 1 -maxdepth 1 -exec rm -rf -- {} +
run_hook pre suspend
assert_file "no user: root state still saved" "$STATE_DIR/state" "7"
assert_absent "no user: no suspend handoff" "$SUSPEND_FILE"
assert_absent "no user: no handoff in runtime root" "$(handoff_path "$RUN_USER_ROOT/$(id -u)" suspend)"
assert_log_matches "no user: fail-closed WARN" "$HOOK_ERR" 'session selection fail-closed: no active local graphical user session'
run_hook post suspend
assert_absent "no user: no resume handoff" "$RESUME_FILE"
assert_log_matches "no user: post fails closed without cycle uid" "$HOOK_ERR" 'no cycle uid file'
assert_empty_log "no user: no gdbus calls" "$GDBUS_LOG"
assert_empty_log "no user: no sudo calls" "$SUDO_LOG"

# 11. Running post twice overwrites (not appends) the flag; content is atomic
#     and complete, with no leftover temp files.
reset_case
run_hook pre suspend
run_hook post suspend
_h10_first_token="$(resume_token)"
run_hook post hibernate
lines="$(wc -l < "$RESUME_FILE" 2> /dev/null || echo 0)"
assert_eq "post twice: resume flag has exactly one line" "1" "$lines"
assert_resume_flag "post twice: last action wins" "hibernate"
assert_eq "H10: token unchanged across two posts" "$_h10_first_token" "$(resume_token)"
assert_eq "H10: resume token matches this cycle's suspend token" "$(suspend_token)" "$(resume_token)"
assert_mode "post twice: resume flag still 0600" "600" "$RESUME_FILE"
if [ -n "$(find "$HANDOFF_DIR" -maxdepth 1 -name '.c640-kbd-handoff.*' -print -quit 2> /dev/null)" ]; then
    bad "post left a temporary handoff file behind"
else
    ok "post left no temporary handoff files"
fi

# --- Phase C: per-cycle handoff identity (finding #2) ----------------------

# H1. A normal cycle binds suspend handoff, root commit marker and resume flag
#     to the same freshly minted token and the exact published suspend inode.
reset_case
run_hook pre suspend
H1_TOKEN="$(suspend_token)"
assert_suspend_handoff "H1: suspend carries the new wire format" "7"
assert_cycle_marker "H1: root marker binds token to suspend inode" "$H1_TOKEN"
assert_mode "H1: root marker is 0600" "600" "$CYCLE_FILE"
assert_publish_identity "H1: marker identity is the 2nd publish" "$CYCLE_FILE" 2
assert_eq "H1: pre emits two OK records" "2" "$(grep -c '^OK ' "$PUBLISH_OUT" || true)"
run_hook post suspend
assert_resume_flag "H1: post publishes resume flag" "suspend"
assert_eq "H1: resume token equals suspend token" "$H1_TOKEN" "$(resume_token)"
assert_publish_identity "H1: resume identity is the 3rd publish" "$RESUME_FILE" 3

# H2. Unreadable brightness: pre publishes nothing (so no commit marker) and
#     post therefore refuses to publish a flag.
reset_case
printf '' > "$FAKE_SYSFS"
run_hook pre suspend
assert_absent "H2: unreadable brightness has no suspend handoff" "$SUSPEND_FILE"
assert_absent "H2: unreadable brightness has no commit marker" "$CYCLE_FILE"
assert_log_matches "H2: unreadable brightness warned" "$HOOK_ERR" 'unreadable brightness'
: > "$HOOK_ERR"
run_hook post suspend
assert_absent "H2: post publishes no flag" "$RESUME_FILE"
assert_log_matches "H2: post fails closed without a marker" "$HOOK_ERR" 'cycle marker'

# H3. suspend publish failure: no handoff, no marker, no OK, root state kept.
reset_case
HOOK_FAILPOINT=rename
HOOK_TEST_MODE=1
run_hook pre suspend
assert_absent "H3: no suspend handoff after publish failure" "$SUSPEND_FILE"
assert_absent "H3: no commit marker after publish failure" "$CYCLE_FILE"
assert_no_handoff_publish "H3: no OK record"
assert_no_handoff_temp "H3: no temp left behind"
assert_file "H3: root state retained" "$STATE_DIR/state" "7"
assert_log_matches "H3: publish failure reason recorded" "$HOOK_ERR" 'injected rename failure'

# H4. A previous cycle's handoffs + marker are invalidated BEFORE a new token
#     is minted, including the handoffs in the pinned uid's runtime dir.
reset_case
# C-3: the pinned-uid runtime dir must be owned by that uid (and 0700) for
# invalidation; in an unprivileged test the uid is the test user itself.
_old_uid="$(id -u)"
mkdir -p "$RUN_USER_ROOT/$_old_uid"
chmod 700 "$RUN_USER_ROOT/$_old_uid"
printf '%s 7 published\n' "$C640_OLD_TOKEN" > "$RUN_USER_ROOT/$_old_uid/c640-kbd-backlight.suspend"
printf '%s suspend\n' "$C640_OLD_TOKEN" > "$RUN_USER_ROOT/$_old_uid/c640-kbd-backlight.resume"
printf '%s 1:1\n' "$C640_OLD_TOKEN" > "$CYCLE_FILE"
chmod 600 "$CYCLE_FILE"
printf '%s\n' "$_old_uid" > "$STATE_DIR/session-uid"
printf '%s 7 published\n' "$C640_OLD_TOKEN" > "$SUSPEND_FILE"
printf '%s suspend\n' "$C640_OLD_TOKEN" > "$RESUME_FILE"
run_hook pre suspend
H4_TOKEN="$(suspend_token)"
assert_absent "H4: old pinned-uid suspend removed" "$RUN_USER_ROOT/$_old_uid/c640-kbd-backlight.suspend"
assert_absent "H4: old pinned-uid resume removed" "$RUN_USER_ROOT/$_old_uid/c640-kbd-backlight.resume"
assert_absent "H4: old override-dir resume flag removed" "$RESUME_FILE"
if [ "$H4_TOKEN" != "$C640_OLD_TOKEN" ]; then
    ok "H4: new token differs from the old cycle's token"
else
    bad "H4: token was reused ($H4_TOKEN)"
fi
assert_suspend_handoff "H4: new cycle value" "7"
assert_eq "H4: marker uses the new token" "$H4_TOKEN" "$(cut -d' ' -f1 "$CYCLE_FILE")"
run_hook post suspend
assert_eq "H4: post uses the new token" "$H4_TOKEN" "$(resume_token)"

# H5. A tampered suspend token must stop post from publishing a flag.
reset_case
run_hook pre suspend
H5_TOKEN="$(suspend_token)"
printf '%s 7 published\n' "$C640_OLD_TOKEN" > "$SUSPEND_FILE"
: > "$HOOK_ERR"
run_hook post suspend
assert_absent "H5: token tamper publishes no flag" "$RESUME_FILE"
assert_log_matches "H5: token mismatch warned" "$HOOK_ERR" 'token mismatch'
assert_eq "H5: no additional publish record" "2" "$(grep -c '^OK ' "$PUBLISH_OUT" || true)"
assert_suspend_handoff "H5: tampered value still well formed" "7"
assert_eq "H5: marker still binds the original token" "$H5_TOKEN" "$(cut -d' ' -f1 "$CYCLE_FILE")"

# H6. Replacing the suspend file with a DIFFERENT inode carrying identical
#     bytes must be caught by the dev:ino binding in the root marker.  The
#     temp is created while the ORIGINAL entry is still alive, so its inode
#     cannot be the reused inode of a deleted pathname (the old flaky fixture).
reset_case
run_hook pre suspend
H6_TOKEN="$(suspend_token)"
H6_ORIG_IDENT="$(stat -c '%d:%i' "$SUSPEND_FILE")"
H6_TMP="$HANDOFF_DIR/.h6-swap.$$"
printf '%s 7 published\n' "$H6_TOKEN" > "$H6_TMP"
mv -T -f -- "$H6_TMP" "$SUSPEND_FILE"
H6_NEW_IDENT="$(stat -c '%d:%i' "$SUSPEND_FILE")"
if [ "$H6_ORIG_IDENT" != "$H6_NEW_IDENT" ]; then
    ok "H6: atomic replacement produced a different dev:ino"
else
    bad "H6: fixture reused the same dev:ino ($H6_NEW_IDENT)"
fi
: > "$HOOK_ERR"
run_hook post suspend
assert_absent "H6: inode swap publishes no flag" "$RESUME_FILE"
assert_log_matches "H6: inode mismatch warned" "$HOOK_ERR" 'suspend inode .* != cycle marker'
assert_eq "H6: no additional publish record" "2" "$(grep -c '^OK ' "$PUBLISH_OUT" || true)"
assert_suspend_handoff "H6: swapped handoff is well formed" "7"

# H6b. Same inode, same token, DIFFERENT value: the committed value in the
#      root marker must be bound to the suspend payload byte-for-byte.
reset_case
run_hook pre suspend
printf '%s 9 published\n' "$(suspend_token)" > "$SUSPEND_FILE"
: > "$HOOK_ERR"
run_hook post suspend
assert_absent "H6b: same-inode value rewrite publishes no flag" "$RESUME_FILE"
assert_log_matches "H6b: value mismatch warned" "$HOOK_ERR" 'value mismatch'
assert_eq "H6b: no additional publish record" "2" "$(grep -c '^OK ' "$PUBLISH_OUT" || true)"
assert_suspend_handoff "H6b: tampered value still well formed" "9"

# H6c. Force the identity gate to pass for a swapped, value-tampered entry:
#      only the committed-value binding can still refuse this case.
reset_case
run_hook pre suspend
H6C_TOKEN="$(suspend_token)"
H6C_TMP="$HANDOFF_DIR/.h6c-swap.$$"
printf '%s 9 published\n' "$H6C_TOKEN" > "$H6C_TMP"
mv -T -f -- "$H6C_TMP" "$SUSPEND_FILE"
HOOK_VERIFY_FAILPOINT=force-identity
HOOK_TEST_MODE=1
: > "$HOOK_ERR"
run_hook post suspend
assert_suspend_handoff "H6c: fixture swapped value is 9" "9"
assert_absent "H6c: forced-identity tamper publishes no flag" "$RESUME_FILE"
assert_log_matches "H6c: value mismatch warned" "$HOOK_ERR" 'value mismatch'
assert_eq "H6c: no additional publish record" "2" "$(grep -c '^OK ' "$PUBLISH_OUT" || true)"

# H6d. TOCTOU: the directory entry is swapped AFTER the verifier opened and
#      stat-ed the file.  Reading all bytes from that ONE fd still sees the
#      original committed value; a pathname re-read would see 9 and fail.
reset_case
run_hook pre suspend
HOOK_VERIFY_FAILPOINT=swap-after-fstat
HOOK_VERIFY_SWAP_VALUE=9
HOOK_TEST_MODE=1
: > "$HOOK_ERR"
run_hook post suspend
assert_suspend_handoff "H6d: directory entry really swapped to 9" "9"
assert_resume_flag "H6d: post publishes from the pinned fd" "suspend" "$RESUME_FILE" "7"
assert_eq "H6d: committed value comes from the opened fd" "7" "$(resume_committed)"
assert_eq "H6d: three OK records (pre x2, post x1)" "3" "$(grep -c '^OK ' "$PUBLISH_OUT" || true)"

# H6e. The verifier failpoint is inert without an explicit test mode: the
#      force-identity injection must NOT bypass the inode gate in production.
#      The inherited knob is only warned about, and the swapped entry is
#      rejected by the inode identity check.
reset_case
run_hook pre suspend
H6E_TMP="$HANDOFF_DIR/.h6e-swap.$$"
printf '%s 9 published\n' "$(suspend_token)" > "$H6E_TMP"
mv -T -f -- "$H6E_TMP" "$SUSPEND_FILE"
HOOK_VERIFY_FAILPOINT=force-identity
: > "$HOOK_ERR"
run_hook post suspend
assert_absent "H6e (no test mode): no flag" "$RESUME_FILE"
assert_log_matches "H6e (no test mode): failpoint warned" "$HOOK_ERR" 'verify test hooks ignored'
assert_log_matches "H6e (no test mode): inode gate still rejects" "$HOOK_ERR" 'suspend inode'
assert_eq "H6e (no test mode): no publish record" "2" "$(grep -c '^OK ' "$PUBLISH_OUT" || true)"

# H7. Root marker must be a regular 0600 file with strict (3-column) content.
reset_case
run_hook pre suspend
chmod 644 "$CYCLE_FILE"
: > "$HOOK_ERR"
run_hook post suspend
assert_absent "H7 (0644): no flag" "$RESUME_FILE"
assert_log_matches "H7 (0644): mode rejected" "$HOOK_ERR" "$CYCLE_FILE is not 0600"
assert_eq "H7 (0644): no publish record" "2" "$(grep -c '^OK ' "$PUBLISH_OUT" || true)"

reset_case
run_hook pre suspend
cp "$CYCLE_FILE" "$TMP_DIR/marker-copy"
rm -f "$CYCLE_FILE"
ln -s "$TMP_DIR/marker-copy" "$CYCLE_FILE"
: > "$HOOK_ERR"
run_hook post suspend
assert_absent "H7 (symlink): no flag" "$RESUME_FILE"
assert_log_matches "H7 (symlink): unsafe marker rejected" "$HOOK_ERR" 'missing/unsafe cycle marker'
assert_eq "H7 (symlink): no publish record" "2" "$(grep -c '^OK ' "$PUBLISH_OUT" || true)"

reset_case
run_hook pre suspend
printf 'garbage\n' > "$CYCLE_FILE"
: > "$HOOK_ERR"
run_hook post suspend
assert_absent "H7 (bad format): no flag" "$RESUME_FILE"
assert_log_matches "H7 (bad format): strict parser rejected" "$HOOK_ERR" 'invalid cycle marker'
assert_eq "H7 (bad format): no publish record" "2" "$(grep -c '^OK ' "$PUBLISH_OUT" || true)"

reset_case
run_hook pre suspend
# A legacy "<token> <dev:ino>" marker has NO committed value: fail closed.
printf '%s %s\n' "$(suspend_token)" "$(stat -c '%d:%i' "$SUSPEND_FILE")" > "$CYCLE_FILE"
: > "$HOOK_ERR"
run_hook post suspend
assert_absent "H7 (legacy 2 columns): no flag" "$RESUME_FILE"
assert_log_matches "H7 (legacy 2 columns): strict parser rejected" "$HOOK_ERR" 'invalid cycle marker'
assert_eq "H7 (legacy 2 columns): no publish record" "2" "$(grep -c '^OK ' "$PUBLISH_OUT" || true)"

reset_case
run_hook pre suspend
# A committed value outside the 1..10 digit bound must also fail closed.
printf '%s %s 18446744073709551616\n' "$(suspend_token)" "$(stat -c '%d:%i' "$SUSPEND_FILE")" > "$CYCLE_FILE"
: > "$HOOK_ERR"
run_hook post suspend
assert_absent "H7 (value overflow): no flag" "$RESUME_FILE"
assert_log_matches "H7 (value overflow): strict parser rejected" "$HOOK_ERR" 'invalid cycle marker'
assert_eq "H7 (value overflow): no publish record" "2" "$(grep -c '^OK ' "$PUBLISH_OUT" || true)"

reset_case
run_hook pre suspend
# A 4-column marker leaves an extra field unbound by the strict parser: fail
# closed instead of silently trusting the first three columns.
printf '%s %s 7 8\n' "$(suspend_token)" "$(stat -c '%d:%i' "$SUSPEND_FILE")" > "$CYCLE_FILE"
: > "$HOOK_ERR"
run_hook post suspend
assert_absent "H7 (extra column): no flag" "$RESUME_FILE"
assert_log_matches "H7 (extra column): strict parser rejected" "$HOOK_ERR" 'invalid cycle marker'
assert_eq "H7 (extra column): no publish record" "2" "$(grep -c '^OK ' "$PUBLISH_OUT" || true)"

# H8. Two cycles in the same second still get distinct tokens; each resume
#     flag matches its own suspend handoff, and the old flag is invalidated.
reset_case
run_hook pre suspend
H8_T1="$(suspend_token)"
run_hook post suspend
assert_eq "H8: first resume uses first token" "$H8_T1" "$(resume_token)"
run_hook pre suspend
H8_T2="$(suspend_token)"
if [ "$H8_T1" != "$H8_T2" ]; then
    ok "H8: token differs within the same second"
else
    bad "H8: token reused within the same second"
fi
assert_absent "H8: second pre removed the old resume flag" "$RESUME_FILE"
assert_cycle_marker "H8: second marker binds the new token" "$H8_T2"
run_hook post suspend
assert_eq "H8: second resume uses second token" "$H8_T2" "$(resume_token)"

# H9. commit marker publish failure rolls back the just-published suspend
#     handoff (state dir is not 0700 for the hook uid).  The suspend OK record
#     remains in PUBLISH_OUT; only the marker is missing.
reset_case
run_hook pre suspend
chmod 755 "$STATE_DIR"
rm -f "$CYCLE_FILE"
: > "$HOOK_ERR"
: > "$PUBLISH_OUT"
run_hook pre suspend
assert_absent "H9: suspend handoff rolled back" "$SUSPEND_FILE"
assert_absent "H9: no commit marker" "$CYCLE_FILE"
assert_eq "H9: suspend publish record retained" "1" "$(grep -c '^OK ' "$PUBLISH_OUT" || true)"
assert_log_matches "H9: rollback warned" "$HOOK_ERR" 'cycle commit marker publish failed'
assert_log_matches "H9: marker publish failure warned" "$HOOK_ERR" 'missing/insecure'

# --- finding #3: nonblocking bounded root verifier -------------------------
# All cases use scratch fixtures and an external wall-clock bound; none
# suspends real hardware.  Each failpoint is test-mode-only and lives at the
# syscall boundary so the fix (not just the assertion) is falsifiable.

# L1. A precheck-to-open FIFO swap must NOT block the root post hook.
#     O_NONBLOCK makes open return; fstat/S_ISREG rejects the FIFO.
reset_case
run_hook pre suspend
HOOK_VERIFY_FAILPOINT=preopen-swap-fifo
HOOK_TEST_MODE=1
HOOK_TIMEOUT_S=2
: > "$HOOK_ERR"
l1_start="${EPOCHREALTIME/./}"
run_hook post suspend
l1_end="${EPOCHREALTIME/./}"
l1_ms=$(((l1_end - l1_start) / 1000))
assert_absent "L1: FIFO swap publishes no flag" "$RESUME_FILE"
assert_log_matches "L1: FIFO rejected as non-regular" "$HOOK_ERR" 'not-regular'
assert_eq "L1: no additional publish record" "2" "$(grep -c '^OK ' "$PUBLISH_OUT" || true)"
if [ "$l1_ms" -lt 1500 ]; then
    ok "L1: post returned within wall-clock bound (${l1_ms}ms)"
else
    bad "L1: post blocked for ${l1_ms}ms"
fi

# L2. A symlink swap pointing at a HARDLINK of the very same inode must be
#     refused by O_NOFOLLOW: removing that flag would follow it and publish.
reset_case
run_hook pre suspend
L2_IDENT="$(cut -d' ' -f2 "$CYCLE_FILE")"
HOOK_VERIFY_FAILPOINT=preopen-swap-symlink
HOOK_TEST_MODE=1
HOOK_TIMEOUT_S=2
: > "$HOOK_ERR"
run_hook post suspend
assert_absent "L2: same-inode symlink swap publishes no flag" "$RESUME_FILE"
assert_log_matches "L2: symlink rejected by fd verifier" "$HOOK_ERR" 'FAIL IO'
assert_eq "L2: symlink target keeps the original inode" "$L2_IDENT" \
    "$(stat -Lc '%d:%i' "$SUSPEND_FILE" 2> /dev/null || echo '<missing>')"
assert_eq "L2: no additional publish record" "2" "$(grep -c '^OK ' "$PUBLISH_OUT" || true)"

# L3. A directory swap must be rejected explicitly as non-regular; dropping
#     S_ISREG would instead produce a different (inode) detail.
reset_case
run_hook pre suspend
HOOK_VERIFY_FAILPOINT=preopen-swap-dir
HOOK_TEST_MODE=1
HOOK_TIMEOUT_S=2
: > "$HOOK_ERR"
run_hook post suspend
assert_absent "L3: directory swap publishes no flag" "$RESUME_FILE"
assert_log_matches "L3: directory rejected as non-regular" "$HOOK_ERR" 'not-regular'
assert_eq "L3: no additional publish record" "2" "$(grep -c '^OK ' "$PUBLISH_OUT" || true)"

# L4. Same-inode oversize append: the cap is len(expected)+1, so a read-to-EOF
#     verifier would see bad-framing instead of oversize.
reset_case
run_hook pre suspend
printf '%s' 'AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA' >> "$SUSPEND_FILE"
: > "$HOOK_ERR"
HOOK_TIMEOUT_S=2
run_hook post suspend
assert_absent "L4: oversize append publishes no flag" "$RESUME_FILE"
assert_log_matches "L4: oversize rejected by size cap" "$HOOK_ERR" 'invalid suspend handoff \(oversize\)'
assert_eq "L4: no additional publish record" "2" "$(grep -c '^OK ' "$PUBLISH_OUT" || true)"

# L5. Appending a SECOND valid record must also be rejected at the cap, not
#     parsed as a well-formed single record after an unbounded read.
reset_case
run_hook pre suspend
L5_TOKEN="$(suspend_token)"
printf '%s 7 published\n' "$L5_TOKEN" >> "$SUSPEND_FILE"
: > "$HOOK_ERR"
HOOK_TIMEOUT_S=2
run_hook post suspend
assert_absent "L5: second valid record publishes no flag" "$RESUME_FILE"
assert_log_matches "L5: appended record rejected as oversize" "$HOOK_ERR" 'invalid suspend handoff \(oversize\)'
assert_eq "L5: no additional publish record" "2" "$(grep -c '^OK ' "$PUBLISH_OUT" || true)"

# L6. Infinite-read simulation with a byte counter: the reader never signals
#     EOF.  A bounded reader stops at cap == len(expected)+1; a read-to-EOF
#     mutation times out and/or drives the counter past the cap.
reset_case
run_hook pre suspend
L6_TOKEN="$(cut -d' ' -f1 "$CYCLE_FILE")"
L6_CAP=$(($(printf '%s 7 published\n' "$L6_TOKEN" | wc -c) + 1))
HOOK_VERIFY_FAILPOINT=infinite-read
HOOK_VERIFY_COUNT_FILE="$TMP_DIR/verify-read-count"
HOOK_TEST_MODE=1
HOOK_TIMEOUT_S=2
rm -f "$HOOK_VERIFY_COUNT_FILE"
: > "$HOOK_ERR"
l6_start="${EPOCHREALTIME/./}"
run_hook post suspend
l6_end="${EPOCHREALTIME/./}"
l6_ms=$(((l6_end - l6_start) / 1000))
assert_absent "L6: infinite reader publishes no flag" "$RESUME_FILE"
assert_log_matches "L6: infinite reader rejected as oversize" "$HOOK_ERR" 'invalid suspend handoff \(oversize\)'
assert_eq "L6: reader stopped at expected+1 bytes (cap $L6_CAP)" "$L6_CAP" \
    "$(cat "$HOOK_VERIFY_COUNT_FILE" 2> /dev/null || echo '<missing>')"
assert_eq "L6: no additional publish record" "2" "$(grep -c '^OK ' "$PUBLISH_OUT" || true)"
if [ "$l6_ms" -lt 1500 ]; then
    ok "L6: bounded read returned within wall clock (${l6_ms}ms)"
else
    bad "L6: read loop blocked for ${l6_ms}ms"
fi

# L7. Every new failpoint is inert without C640_KBD_TEST_MODE=1 (only the
#     existing ignored-hook WARN), and the test-mode CLOEXEC check proves both
#     pinned fds are non-inheritable.
reset_case
run_hook pre suspend
HOOK_VERIFY_FAILPOINT=preopen-swap-fifo
HOOK_VERIFY_COUNT_FILE="$TMP_DIR/inert-count"
HOOK_VERIFY_CLOEXEC_FILE="$TMP_DIR/inert-cloexec"
HOOK_TIMEOUT_S=2
rm -f "$TMP_DIR/inert-count" "$TMP_DIR/inert-cloexec"
: > "$HOOK_ERR"
run_hook post suspend
assert_resume_flag "L7: no test mode, failpoints inert and flag still published" "suspend" "$RESUME_FILE" "7"
assert_log_matches "L7: ignored hooks warned without test mode" "$HOOK_ERR" 'verify test hooks ignored'
assert_absent "L7: no-test-mode count file untouched" "$TMP_DIR/inert-count"
assert_absent "L7: no-test-mode cloexec marker untouched" "$TMP_DIR/inert-cloexec"
assert_eq "L7: no-test-mode emits three OK records" "3" "$(grep -c '^OK ' "$PUBLISH_OUT" || true)"

reset_case
run_hook pre suspend
HOOK_VERIFY_FAILPOINT=cloexec-check
HOOK_VERIFY_CLOEXEC_FILE="$TMP_DIR/cloexec-marker"
HOOK_TEST_MODE=1
HOOK_TIMEOUT_S=2
rm -f "$TMP_DIR/cloexec-marker"
: > "$HOOK_ERR"
run_hook post suspend
assert_file "L7: dfd and sfd are CLOEXEC" "$TMP_DIR/cloexec-marker" "cloexec-ok"
assert_resume_flag "L7: cloexec check keeps the normal verdict" "suspend" "$RESUME_FILE" "7"
assert_eq "L7: cloexec check emits three OK records" "3" "$(grep -c '^OK ' "$PUBLISH_OUT" || true)"

# --- Stage 6 (20th re-review #6): pointer barrier / unique pairs -----------
# Existing H8/H9 already cover same-second tokens and marker rollback, so the
# three new cases continue the numbering as H10-H12.

# H10. The pointer is the LAST publish of pre.  A test-only failpoint at that
#      exact step leaves the unique suspend pair AND the root marker complete
#      while the pointer still names the old/absent generation: a
#      pointer-aware consumer cannot see the pair.  Without test mode the
#      failpoint is inert and only warns, so production is unchanged.
reset_case
HOOK_POINTER_FAILPOINT='before-publish'
HOOK_TEST_MODE=1
run_hook pre suspend
assert_absent "H10: pointer not published yet" "$HANDOFF_POINTER_FILE"
assert_file "H10: root state still saved" "$STATE_DIR/state" "7"
H10_SUSPEND="$(find "$HANDOFF_DIR" -maxdepth 1 -name '*.suspend' -print -quit 2> /dev/null || echo '')"
[ -n "$H10_SUSPEND" ] || H10_SUSPEND="$SUSPEND_FILE"
assert_suspend_handoff "H10: unique suspend complete before pointer" "7" "$H10_SUSPEND"
if [ -f "$CYCLE_FILE" ]; then
    ok "H10: root commit marker complete before pointer"
else
    bad "H10: root commit marker complete before pointer"
fi
assert_log_matches "H10: failpoint WARN" "$HOOK_ERR" 'pointer publication interrupted by test failpoint'
assert_eq "H10: only two OK records before pointer" "2" "$(grep -c '^OK ' "$PUBLISH_OUT" || true)"

reset_case
HOOK_POINTER_FAILPOINT='before-publish'
HOOK_TEST_MODE=''
run_hook pre suspend
H10B_TOKEN="$(cat "$HANDOFF_POINTER_FILE" 2> /dev/null || echo '')"
if [[ "$H10B_TOKEN" =~ ^[0-9]{1,10}-[0-9]{1,10}-[0-9a-f]{6,12}$ ]]; then
    ok "H10b: production publishes the pointer despite the knob"
else
    bad "H10b: production publishes the pointer despite the knob"
fi
assert_suspend_handoff "H10b: unique pair visible through the pointer" "7" "$(handoff_path "$HANDOFF_DIR" suspend)"
assert_log_matches "H10b: ignored-hook warning" "$HOOK_ERR" 'pointer test hook ignored \(C640_KBD_TEST_MODE is not 1\)'

# H11. pre invalidates ONLY the old token's unique pair and keeps the pointer
#      until the new pair is complete.  The pointer then names a fresh token.
reset_case
H11_OLD="$C640_OLD_TOKEN"
printf '%s 7 published\n' "$H11_OLD" > "$HANDOFF_DIR/$H11_OLD.suspend"
printf '%s %s suspend 7\n' "$H11_OLD" "$(date +%s)" > "$HANDOFF_DIR/$H11_OLD.resume"
printf '%s\n' "$H11_OLD" > "$HANDOFF_POINTER_FILE"
printf '%s %s 7\n' "$H11_OLD" "$(stat -c '%d:%i' "$HANDOFF_DIR/$H11_OLD.suspend")" > "$CYCLE_FILE"
chmod 600 "$CYCLE_FILE"
run_hook pre suspend
H11_NEW="$(cat "$HANDOFF_POINTER_FILE" 2> /dev/null || echo '')"
if [[ "$H11_NEW" =~ ^[0-9]{1,10}-[0-9]{1,10}-[0-9a-f]{6,12}$ ]] && [ "$H11_NEW" != "$H11_OLD" ]; then
    ok "H11: pointer names a fresh token"
else
    bad "H11: pointer names a fresh token (got '$H11_NEW')"
fi
assert_absent "H11: old unique suspend removed" "$HANDOFF_DIR/$H11_OLD.suspend"
assert_absent "H11: old unique resume removed" "$HANDOFF_DIR/$H11_OLD.resume"
assert_present "H11: pointer itself never unlinked" "$HANDOFF_POINTER_FILE"
assert_suspend_handoff "H11: new unique suspend published" "7" "$(handoff_path "$HANDOFF_DIR" suspend)"
assert_cycle_marker "H11: root marker binds the new unique inode" "$H11_NEW" 7 "$CYCLE_FILE"
run_hook post suspend
assert_resume_flag "H11: new unique resume published" "suspend" "$(handoff_path "$HANDOFF_DIR" resume)" "7"

# H12. post writes the resume flag at the pointer's UNIQUE resume path, with
#      the fixed-name legacy path untouched, 0600 and the resolved owner.
reset_case
run_hook pre suspend
H12_TOKEN="$(cat "$HANDOFF_POINTER_FILE" 2> /dev/null || echo '')"
run_hook post suspend
assert_resume_flag "H12: unique resume path" "suspend" "$HANDOFF_DIR/$H12_TOKEN.resume" "7"
assert_absent "H12: no fixed-name resume flag" "$HANDOFF_DIR/c640-kbd-backlight.resume"
assert_file "H12: pointer unchanged by post" "$HANDOFF_POINTER_FILE" "$H12_TOKEN"
assert_mode "H12: unique resume 0600" "600" "$HANDOFF_DIR/$H12_TOKEN.resume"
assert_owner "H12: unique resume owned by the session user" "$(id -u):$(id -g)" "$HANDOFF_DIR/$H12_TOKEN.resume"
assert_publish_identity "H12: unique resume identity is the 3rd publish" "$HANDOFF_DIR/$H12_TOKEN.resume" 3

# --- Stage 2 (23rd re-review R23-02): bounded pointer reader ----------------
# The pointer is user-writable root input.  Every fixture here is scratch data;
# no real suspend, no real /run/user and no huge allocation on the host beyond
# a single 10 KB scratch file.  The reader's knobs use the distinct
# C640_KBD_POINTER_READ_TEST_* prefix and are inert without test mode.
POINTER_FAIL_RE='generation pointer read failed \(fail-closed\)'
pointer_no_mutation() {
    local tag="$1"
    assert_no_handoff_publish "$tag: no publish record"
    assert_absent "$tag: no root commit marker" "$CYCLE_FILE"
    assert_eq "$tag: no handoff pair created" "" \
        "$(find "$HANDOFF_DIR" -maxdepth 1 \
            \( -name '*.suspend' -o -name '*.resume' \) -print -quit 2> /dev/null || echo '')"
}
pointer_no_fail_warn() {
    local tag="$1"
    if grep -Eq "$POINTER_FAIL_RE" "$HOOK_ERR" 2> /dev/null; then
        bad "$tag: unexpected pointer reader failure"
    else
        ok "$tag: no pointer reader failure"
    fi
}

# P0. ABSENT control: with no pointer the fixed legacy names are still the
# invalidation targets, and pre/post keep their normal two/one OK contract.
reset_case
printf '%s 7 published\n' "$C640_TEST_TOKEN" > "$SUSPEND_FILE"
printf '%s 0 suspend 7\n' "$C640_TEST_TOKEN" > "$RESUME_FILE"
run_hook pre suspend
assert_absent "P0: ABSENT pointer removes legacy suspend" \
    "$HANDOFF_DIR/c640-kbd-backlight.suspend"
assert_absent "P0: ABSENT pointer removes legacy resume" \
    "$HANDOFF_DIR/c640-kbd-backlight.resume"
P0_TOKEN="$(cat "$HANDOFF_POINTER_FILE" 2> /dev/null || echo '')"
if [[ "$P0_TOKEN" =~ ^[0-9]{1,10}-[0-9]{1,10}-[0-9a-f]{6,12}$ ]]; then
    ok "P0: fresh pointer published after legacy invalidation"
else
    bad "P0: fresh pointer published after legacy invalidation (got '$P0_TOKEN')"
fi
assert_suspend_handoff "P0: unique suspend published" "7" "$(handoff_path "$HANDOFF_DIR" suspend)"
assert_eq "P0: pre emits exactly two OK records" "2" "$(grep -c '^OK ' "$PUBLISH_OUT" || true)"
pointer_no_fail_warn "P0"
run_hook post suspend
assert_resume_flag "P0: post still publishes through the pointer" "suspend" \
    "$(handoff_path "$HANDOFF_DIR" resume)" "7"

# P1. Oversized pointer: a 10 KB epoch field still matches an UNBOUNDED regex,
# but must be rejected by the fixed 64-byte cap before any handoff mutation.
reset_case
printf '%010000d-1000-a1b2c3d4e5f6\n' 0 > "$HANDOFF_POINTER_FILE"
P1_SHA="$(sha256sum "$HANDOFF_POINTER_FILE" | cut -d' ' -f1)"
HOOK_TIMEOUT_S=2
: > "$HOOK_ERR"
p1_start="${EPOCHREALTIME/./}"
run_hook pre suspend
p1_end="${EPOCHREALTIME/./}"
p1_ms=$(((p1_end - p1_start) / 1000))
assert_log_matches "P1: oversize pointer fails closed" "$HOOK_ERR" "$POINTER_FAIL_RE"
assert_log_matches "P1: oversize reason recorded" "$HOOK_ERR" '\(oversize\)'
assert_eq "P1: pointer bytes untouched" "$P1_SHA" \
    "$(sha256sum "$HANDOFF_POINTER_FILE" | cut -d' ' -f1)"
pointer_no_mutation "P1"
if [ "$p1_ms" -lt 1500 ]; then
    ok "P1: oversize read returned within wall-clock bound (${p1_ms}ms)"
else
    bad "P1: oversize read blocked for ${p1_ms}ms"
fi

# P2. FIFO at the pointer path: O_NONBLOCK must let open return and fstat must
# reject the non-regular type.  Removing O_NONBLOCK makes this case time out.
reset_case
mkfifo -m 600 "$HANDOFF_POINTER_FILE"
HOOK_TIMEOUT_S=2
: > "$HOOK_ERR"
p2_start="${EPOCHREALTIME/./}"
run_hook pre suspend
p2_end="${EPOCHREALTIME/./}"
p2_ms=$(((p2_end - p2_start) / 1000))
assert_log_matches "P2: FIFO pointer fails closed" "$HOOK_ERR" "$POINTER_FAIL_RE"
assert_log_matches "P2: FIFO rejected as non-regular" "$HOOK_ERR" '\(not-regular\)'
pointer_no_mutation "P2"
if [ "$p2_ms" -lt 1500 ]; then
    ok "P2: FIFO open returned within wall-clock bound (${p2_ms}ms)"
else
    bad "P2: FIFO open blocked for ${p2_ms}ms"
fi

# P3. Directory at the pointer path: opening a directory succeeds on Linux, so
# only the fstat/S_ISREG gate can reject it without a pathname precheck.
reset_case
mkdir "$HANDOFF_POINTER_FILE"
HOOK_TIMEOUT_S=2
: > "$HOOK_ERR"
run_hook pre suspend
assert_log_matches "P3: directory pointer fails closed" "$HOOK_ERR" "$POINTER_FAIL_RE"
assert_log_matches "P3: directory rejected as non-regular" "$HOOK_ERR" '\(not-regular\)'
pointer_no_mutation "P3"

# P4. Precheck-to-open swaps at the exact old -f/-L boundary.  The valid token
# is present when the (removed) shell precheck would have passed; O_NOFOLLOW,
# O_NONBLOCK and fstat must still fail closed on the swapped entry.
for P4_KIND in fifo symlink dir; do
    reset_case
    printf '%s\n' "$C640_TEST_TOKEN" > "$HANDOFF_POINTER_FILE"
    HOOK_POINTER_READ_FAILPOINT="preopen-swap-$P4_KIND"
    HOOK_TEST_MODE=1
    HOOK_TIMEOUT_S=2
    : > "$HOOK_ERR"
    run_hook pre suspend
    assert_log_matches "P4-$P4_KIND: swapped pointer fails closed" "$HOOK_ERR" "$POINTER_FAIL_RE"
    pointer_no_mutation "P4-$P4_KIND"
    if [ "$P4_KIND" = symlink ]; then
        # C-4 / R24-04: the swap must actually complete (pointer is now a
        # symlink over a preserving hardlink) and rejection must be
        # symlink/ELOOP, not a generic ENOENT before O_NOFOLLOW is reached.
        if [ -L "$HANDOFF_POINTER_FILE" ]; then
            ok "P4-symlink: swap completed (pointer replaced by symlink)"
        else
            bad "P4-symlink: swap did not complete"
        fi
        if find "$HANDOFF_DIR" -maxdepth 1 -name '.c640-kbd-pointer-link.*' | grep -q .; then
            ok "P4-symlink: hardlink preserving inode created first"
        else
            bad "P4-symlink: no preserving hardlink created"
        fi
        if grep -Eqi 'ELOOP|Too[- ]many[- ]levels[- ]of[- ]symbolic[- ]links|symbolic[- ]link' "$HOOK_ERR"; then
            ok "P4-symlink: rejection reason is symlink/ELOOP"
        else
            bad "P4-symlink: rejection reason not symlink/ELOOP"
        fi
    fi
done

# P5. Valid-looking bytes but a forced non-regular fstat result: only the type
# gate may reject.  Removing S_ISREG lets the token parse and publish.
reset_case
printf '%s\n' "$C640_TEST_TOKEN" > "$HANDOFF_POINTER_FILE"
HOOK_POINTER_READ_FAILPOINT=forced-nonregular
HOOK_TEST_MODE=1
HOOK_TIMEOUT_S=2
: > "$HOOK_ERR"
run_hook pre suspend
assert_log_matches "P5: non-regular fstat fails closed" "$HOOK_ERR" "$POINTER_FAIL_RE"
assert_log_matches "P5: type gate reason recorded" "$HOOK_ERR" '\(not-regular\)'
pointer_no_mutation "P5"

# P6. Infinite-read simulation with a byte counter.  A read-to-EOF pointer
# reader would spin forever; the fixed 64-byte cap must stop at exactly 64.
reset_case
printf '%s\n' "$C640_TEST_TOKEN" > "$HANDOFF_POINTER_FILE"
HOOK_POINTER_READ_FAILPOINT=infinite-read
HOOK_POINTER_READ_COUNT_FILE="$TMP_DIR/pointer-read-count"
HOOK_TEST_MODE=1
HOOK_TIMEOUT_S=2
rm -f "$HOOK_POINTER_READ_COUNT_FILE"
: > "$HOOK_ERR"
p6_start="${EPOCHREALTIME/./}"
run_hook pre suspend
p6_end="${EPOCHREALTIME/./}"
p6_ms=$(((p6_end - p6_start) / 1000))
assert_eq "P6: reader stopped at the 64-byte cap" "64" \
    "$(cat "$HOOK_POINTER_READ_COUNT_FILE" 2> /dev/null || echo '<missing>')"
assert_log_matches "P6: infinite reader rejected as oversize" "$HOOK_ERR" '\(oversize\)'
assert_log_matches "P6: infinite reader fails closed" "$HOOK_ERR" "$POINTER_FAIL_RE"
pointer_no_mutation "P6"
if [ "$p6_ms" -lt 1500 ]; then
    ok "P6: bounded read returned within wall-clock bound (${p6_ms}ms)"
else
    bad "P6: read loop blocked for ${p6_ms}ms"
fi

# P7. Every reader failpoint is inert without C640_KBD_TEST_MODE=1: production
# still publishes, writes no marker, and only warns that the hook was ignored.
reset_case
printf '%s\n' "$C640_TEST_TOKEN" > "$HANDOFF_POINTER_FILE"
HOOK_POINTER_READ_FAILPOINT=infinite-read
HOOK_POINTER_READ_COUNT_FILE="$TMP_DIR/inert-pointer-count"
HOOK_TIMEOUT_S=2
rm -f "$HOOK_POINTER_READ_COUNT_FILE"
: > "$HOOK_ERR"
run_hook pre suspend
assert_log_matches "P7: ignored reader hooks warned" "$HOOK_ERR" \
    'pointer reader test hooks ignored \(C640_KBD_TEST_MODE is not 1\)'
assert_absent "P7: inert reader wrote no count file" "$TMP_DIR/inert-pointer-count"
assert_eq "P7: pre emits exactly two OK records" "2" "$(grep -c '^OK ' "$PUBLISH_OUT" || true)"
pointer_no_fail_warn "P7"
assert_suspend_handoff "P7: normal publication after inert knobs" "7" \
    "$(handoff_path "$HANDOFF_DIR" suspend)"

# P7b. The test-mode CLOEXEC check proves BOTH pinned fds carry O_CLOEXEC.
reset_case
printf '%s\n' "$C640_TEST_TOKEN" > "$HANDOFF_POINTER_FILE"
HOOK_POINTER_READ_FAILPOINT=cloexec-check
HOOK_POINTER_READ_CLOEXEC_FILE="$TMP_DIR/pointer-cloexec"
HOOK_TEST_MODE=1
HOOK_TIMEOUT_S=2
rm -f "$HOOK_POINTER_READ_CLOEXEC_FILE"
: > "$HOOK_ERR"
run_hook pre suspend
assert_file "P7b: pointer dir and entry fds are CLOEXEC" \
    "$HOOK_POINTER_READ_CLOEXEC_FILE" "cloexec-ok"
assert_eq "P7b: cloexec check keeps two OK records" "2" \
    "$(grep -c '^OK ' "$PUBLISH_OUT" || true)"

# P8. python3 unavailable is a FAIL, not a legacy downgrade.  Both pre and post
# stop before mutating the handoff set, and no fixed-name file appears.  Use a
# PATH with NO python3 at all: the failing stub alone is still discoverable by
# `command -v` and would exercise only the reader's python failure, not the
# explicit interpreter precheck whose removal must be detectable here.
reset_case
printf '%s\n' "$C640_TEST_TOKEN" > "$HANDOFF_POINTER_FILE"
P8_BEFORE="$(snapshot_dir "$HANDOFF_DIR")"
STUB_PYTHON_FAIL=1
HOOK_PATH_OVERRIDE="$NO_PY_BIN"
: > "$HOOK_ERR"
run_hook pre suspend
assert_log_matches "P8: pre reader fails closed without python3" "$HOOK_ERR" "$POINTER_FAIL_RE"
# The stub's own stderr also says "python3 unavailable", so a bare reason
# match would pass even if the hook's precheck were removed.  Require BOTH the
# pointer-read fail-closed marker and the reason on ONE product WARN line.
assert_log_matches "P8: product WARN records python3 reason" "$HOOK_ERR" \
    'generation pointer read failed \(fail-closed\): .*\(python3 unavailable\)'
assert_eq "P8: handoff dir unchanged" "$P8_BEFORE" "$(snapshot_dir "$HANDOFF_DIR")"
assert_no_handoff_publish "P8: pre emitted no publish record"
assert_absent "P8: no root marker" "$CYCLE_FILE"

reset_case
prime_cycle 7 "$C640_TEST_TOKEN" "$HANDOFF_DIR/$C640_TEST_TOKEN.suspend"
printf '%s\n' "$C640_TEST_TOKEN" > "$HANDOFF_POINTER_FILE"
P8_POST_BEFORE="$(snapshot_dir "$HANDOFF_DIR")"
STUB_PYTHON_FAIL=1
HOOK_PATH_OVERRIDE="$NO_PY_BIN"
: > "$HOOK_ERR"
run_hook post suspend
assert_log_matches "P8: post reader fails closed without python3" "$HOOK_ERR" "$POINTER_FAIL_RE"
assert_log_matches "P8: post product WARN records python3 reason" "$HOOK_ERR" \
    'generation pointer read failed \(fail-closed\): .*\(python3 unavailable\)'
assert_eq "P8: post handoff dir unchanged" "$P8_POST_BEFORE" "$(snapshot_dir "$HANDOFF_DIR")"
assert_no_handoff_publish "P8: post emitted no publish record"

# =========================================================================
# Phase C regressions (C-1..C-4 hardening)
# =========================================================================

# --- C-1 (R24-03 hook side): identical bounded token grammar everywhere ----
# The hook must accept ONLY `^[0-9]{1,10}-[0-9]{1,10}-[0-9a-f]{6,12}$`, exactly
# matching the daemon C640_CYCLE_TOKEN_RE, at EVERY token validation site:
# the pointer reader python TOKEN_RE, the shell re-validation, the cycle
# marker, and the suspend pair.  Any divergent (e.g. unbounded `[0-9]+`,
# uppercase hex, 5/13-digit hex, or 11-digit numeric field) must fail closed.

# C-1a. A freshly minted token matches the identical grammar.
reset_case
run_hook pre suspend
C1_TOKEN="$(suspend_token)"
if [[ "$C1_TOKEN" =~ ^[0-9]{1,10}-[0-9]{1,10}-[0-9a-f]{6,12}$ ]]; then
    ok "C-1a: minted token matches identical bounded grammar"
else
    bad "C-1a: minted token does not match grammar ($C1_TOKEN)"
fi
# hook's own canonical regex (sourced) matches the same token AND rejects bad forms
_c1_check() {
    (
        export C640_KBD_SLEEP_SOURCE_ONLY=1
        # shellcheck source=../systemd/c640-kbd-backlight-sleep.sh
        . "$HOOK"
        # shellcheck disable=SC2154 # _CYCLE_TOKEN_RE comes from the sourced hook
        printf '%s\n' "$1" | grep -Eq "$_CYCLE_TOKEN_RE"
    )
}
if _c1_check "$C1_TOKEN"; then ok "C-1a: hook _CYCLE_TOKEN_RE accepts valid token"; else bad "C-1a: hook rejects valid token"; fi
# grammar bound checks against the hook's canonical regex
# invalid forms: CR anywhere (trailing/leading/embedded) on an otherwise valid
# token, zero-length numeric field(s) (-1-1-aaaaaa / 1--aaaaaa), leading or
# trailing space variants (space/tab) on the token, empty string, and
# missing-field structure (1-1, missing hex field)
for _badtok in \
    "12345678901-1-aaaaaa" \
    "1-12345678901-aaaaaa" \
    "1-1-AAAAAA" \
    "1-1-aaaaa" \
    "1-1-aaaaaaaaaaaaa" \
    $'1-1-aaaaaa\r' \
    $'\r1-1-aaaaaa' \
    $'1\r-1-aaaaaa' \
    $'1-1\r-aaaaaa' \
    $'1-1-aaaaaa\rX' \
    "-1-1-aaaaaa" \
    "1--aaaaaa" \
    " 1-1-aaaaaa" \
    "1-1-aaaaaa " \
    $'\t1-1-aaaaaa' \
    $'1-1-aaaaaa\t' \
    "1-1" \
    "1-1-gggggg" \
    "1-1-aaaaaa-extra" \
    ""; do
    if _c1_check "$_badtok"; then
        bad "C-1a: hook accepted invalid token '$_badtok'"
    else
        ok "C-1a: hook rejected invalid token '$_badtok'"
    fi
done

# C-1b. Pointer reader rejects an 11-digit numeric field (bounded {1,10}).
reset_case
printf '%s\n' "12345678901-1-a1b2c3d4e5f6" > "$HANDOFF_POINTER_FILE"
: > "$HOOK_ERR"
run_hook pre suspend
assert_log_matches "C-1b: 11-digit epoch pointer rejected" "$HOOK_ERR" "$POINTER_FAIL_RE"
assert_log_matches "C-1b: rejected as bad-token (bounded grammar)" "$HOOK_ERR" '\(bad-token\)'
assert_no_handoff_publish "C-1b: no publish record"
assert_absent "C-1b: no commit marker" "$CYCLE_FILE"

# C-1c. Cycle marker rejects an 11-digit token field (bounded {1,10}).
reset_case
run_hook pre suspend
_C1C_SUSP="$(find "$HANDOFF_DIR" -maxdepth 1 -name '*.suspend' -print -quit)"
printf '12345678901-1000-a1b2c3d4e5f6 %s 7\n' "$(stat -c '%d:%i' "$_C1C_SUSP")" > "$CYCLE_FILE"
chmod 600 "$CYCLE_FILE"
# keep pointer consistent so we isolate marker token grammar
printf '12345678901-1000-a1b2c3d4e5f6\n' > "$HANDOFF_POINTER_FILE" 2> /dev/null || true
: > "$HOOK_ERR"
run_hook post suspend
assert_absent "C-1c: invalid-grammar marker token publishes no flag" "$(handoff_path "$HANDOFF_DIR" resume)"
assert_log_matches "C-1c: invalid cycle marker" "$HOOK_ERR" 'invalid cycle marker'

# C-1d. suspend pair token must equal the validated cycle token (no grammar escape)
reset_case
run_hook pre suspend
_C1D_TOK="$(suspend_token)"
_C1D_SUSP="$(handoff_path "$HANDOFF_DIR" suspend)"
printf '12345678901-1000-a1b2c3d4e5f6 7 published\n' > "$_C1D_SUSP"
: > "$HOOK_ERR"
run_hook post suspend
assert_absent "C-1d: out-of-grammar suspend token publishes no flag" "$(handoff_path "$HANDOFF_DIR" resume)"

# --- C-2 (KBD-EX1): privileged publish test failpoints gated on test mode ---
# The inline python reads C640_KBD_PUBLISH_TEST_FAILPOINT / _OUTSIDE /
# _MARKER_DIR.  Inherited WITHOUT C640_KBD_TEST_MODE=1 they are inert
# (ignore/WARN); with test mode they only take effect, and marker_dir is
# constrained to a test-controlled path.  (mirror P7/P8)
reset_case
HOOK_FAILPOINT=rename # inherited failpoint, no test mode
C2_MARKERS="$TMP_DIR/c2-markers"
mkdir -p "$C2_MARKERS"
HOOK_MARKER_DIR="$C2_MARKERS"
C2_VICTIM="$TMP_DIR/c2-outside-victim"
printf 'ORIGINAL\n' > "$C2_VICTIM"
HOOK_OUTSIDE="$C2_VICTIM"
: > "$HOOK_ERR"
run_hook pre suspend
assert_log_matches "C-2: inherited publish failpoint warned" "$HOOK_ERR" 'publish test hooks ignored \(C640_KBD_TEST_MODE is not 1\)'
# rename injection ignored => publication succeeds (failpoint inert)
assert_suspend_handoff "C-2: inert failpoint still publishes" "7" "$(handoff_path "$HANDOFF_DIR" suspend)"
assert_absent "C-2: no dir-swap artifact" "$HANDOFF_DIR.swapped"
assert_file "C-2: outside victim untouched" "$C2_VICTIM" "ORIGINAL"
assert_absent "C-2: no fchmod marker written without test mode" "$C2_MARKERS/fchmod"
assert_absent "C-2: no fchown marker written without test mode" "$C2_MARKERS/fchown"
assert_eq "C-2: pre emits exactly two OK records" "2" "$(grep -c '^OK ' "$PUBLISH_OUT" || true)"

# C-2b. marker_dir constrained to a test-controlled path even WITH test mode.
reset_case
HOOK_TEST_MODE=1
HOOK_FAILPOINT=mode
C2B_MARKERS="$TMP_DIR/c2b-markers"
mkdir -p "$C2B_MARKERS"
C2B_LINK="$TMP_DIR/c2b-marker-link"
ln -s "$C2B_MARKERS" "$C2B_LINK"
: > "$HOOK_ERR"
HOOK_MARKER_DIR="$C2B_LINK" # symlinked marker dir -> rejected
run_hook pre suspend
assert_absent "C-2b: symlinked marker_dir not used" "$C2B_MARKERS/fchmod"
assert_absent "C-2b: no marker written through symlink" "$C2B_LINK/fchmod"
# nonexistent marker dir -> rejected
: > "$HOOK_ERR"
HOOK_MARKER_DIR="$TMP_DIR/c2b-does-not-exist"
run_hook pre suspend
assert_absent "C-2b: nonexistent marker_dir not created/used" "$TMP_DIR/c2b-does-not-exist/fchmod"
# plain FILE as marker_dir -> rejected
C2B_FILE="$TMP_DIR/c2b-file"
printf 'x\n' > "$C2B_FILE"
: > "$HOOK_ERR"
HOOK_MARKER_DIR="$C2B_FILE"
run_hook pre suspend
assert_file "C-2b: marker_dir file not appended" "$C2B_FILE" "x"

# C-2c. With test mode the knobs DO work (control case).
reset_case
HOOK_TEST_MODE=1
HOOK_FAILPOINT=mode
C2C_MARKERS="$TMP_DIR/c2c-markers"
mkdir -p "$C2C_MARKERS"
HOOK_MARKER_DIR="$C2C_MARKERS"
: > "$HOOK_ERR"
run_hook pre suspend
assert_file "C-2c: test mode enables marker + failpoint" "$C2C_MARKERS/fchmod" "called"

# --- C-3 (XD-EX2): validate runtime dir before pointer read + delete -------
# _invalidate_previous_cycle must call _runtime_dir_ok (real dir, not symlink,
# mode 0700, owned by uid) BEFORE _read_pointer_token and before any rm, and
# the python pointer reader re-checks mode/owner.  A world-writable dir must
# not let a planted pointer name attacker-named files that root would unlink.
C3_TOKEN="1763800000-1000-a1b2c3d4e5f6"

# C-3a. world-writable OVERRIDE dir + planted pointer + named victim.
reset_case
C3_DIR="$TMP_DIR/c3-world-writable"
mkdir -p "$C3_DIR"
chmod 777 "$C3_DIR"
printf '%s\n' "$C3_TOKEN" > "$C3_DIR/c640-kbd-backlight.current"
printf 'VICTIM\n' > "$C3_DIR/$C3_TOKEN.suspend"
printf 'VICTIM\n' > "$C3_DIR/$C3_TOKEN.resume"
C3_BEFORE="$(snapshot_dir "$C3_DIR")"
HOOK_HANDOFF_DIR="$C3_DIR"
: > "$HOOK_ERR"
run_hook pre suspend
assert_eq "C-3a: world-writable override dir untouched" "$C3_BEFORE" "$(snapshot_dir "$C3_DIR")"
assert_file "C-3a: named victim suspend not unlinked" "$C3_DIR/$C3_TOKEN.suspend" "VICTIM"
assert_file "C-3a: named victim resume not unlinked" "$C3_DIR/$C3_TOKEN.resume" "VICTIM"
assert_log_matches "C-3a: fail-closed on insecure dir" "$HOOK_ERR" 'fail-closed'
assert_no_handoff_publish "C-3a: no publish record"

# C-3b. world-writable pinned-uid runtime dir + planted pointer + named victim.
reset_case
C3B_DIR="$RUN_USER_ROOT/$(id -u)"
printf '%s\n' "$C3_TOKEN" > "$C3B_DIR/c640-kbd-backlight.current"
printf 'VICTIM\n' > "$C3B_DIR/$C3_TOKEN.suspend"
printf 'VICTIM\n' > "$C3B_DIR/$C3_TOKEN.resume"
printf '%s\n' "$(id -u)" > "$STATE_DIR/session-uid"
chmod 600 "$STATE_DIR/session-uid"
chmod 777 "$C3B_DIR"
C3B_BEFORE="$(snapshot_dir "$C3B_DIR")"
: > "$HOOK_ERR"
run_hook pre suspend
assert_eq "C-3b: world-writable pinned dir untouched" "$C3B_BEFORE" "$(snapshot_dir "$C3B_DIR")"
assert_file "C-3b: named victim suspend not unlinked" "$C3B_DIR/$C3_TOKEN.suspend" "VICTIM"
assert_log_matches "C-3b: fail-closed on insecure pinned dir" "$HOOK_ERR" 'fail-closed'
assert_no_handoff_publish "C-3b: no publish record"
chmod 700 "$C3B_DIR"

# --- C-4 (R24-04): preopen-swap-symlink reaches O_NOFOLLOW -----------------
# create HARDLINK preserving inode first, THEN unlink pathname, THEN symlink.
# Assert the swap COMPLETED and rejection reason is symlink/ELOOP.
reset_case
C4_DIR="$TMP_DIR/c4"
mkdir -p "$C4_DIR"
chmod 700 "$C4_DIR"
printf '%s\n' "$C640_TEST_TOKEN" > "$C4_DIR/c640-kbd-backlight.current"
C4_ERR="$TMP_DIR/c4.err"
: > "$C4_ERR"
C4_OUT=""
if C4_OUT="$(
    export PATH="$STUB_DIR:$PATH" C640_KBD_SLEEP_SOURCE_ONLY=1
    export C640_KBD_TEST_MODE=1 C640_KBD_POINTER_READ_TEST_FAILPOINT=preopen-swap-symlink
    # shellcheck source=../systemd/c640-kbd-backlight-sleep.sh
    . "$HOOK"
    _read_pointer_token "$C4_DIR" c640-kbd-backlight.current "" 2> "$C4_ERR"
)"; then
    C4_RC=0
else
    C4_RC=1
fi
assert_eq "C-4: pointer reader fails closed" "1" "$C4_RC"
if [ -L "$C4_DIR/c640-kbd-backlight.current" ]; then
    ok "C-4: swap completed (pointer is now a symlink)"
else
    bad "C-4: swap did not complete (no symlink created)"
fi
# hardlink preserving the original inode was created before unlinking
if find "$C4_DIR" -maxdepth 1 -name '.c640-kbd-pointer-link.*' | grep -q .; then
    ok "C-4: hardlink preserving inode created first"
else
    bad "C-4: no preserving hardlink created"
fi
# _read_pointer_token emits FAIL on stdout; its WARN goes to stderr ($C4_ERR)
# python one_line() rewrites spaces to '-' in the emitted detail
if grep -Eqi 'ELOOP|Too[- ]many[- ]levels[- ]of[- ]symbolic[- ]links|symbolic[- ]link' "$C4_ERR"; then
    ok "C-4: rejection reason is symlink/ELOOP"
else
    bad "C-4: rejection reason not symlink/ELOOP (out='$C4_OUT' err='$(cat "$C4_ERR" 2> /dev/null)')"
fi

# C-4 mutation test: removing O_NOFOLLOW at the pointer os.open makes the
# preopen-swap-symlink case FAIL (it would follow the swapped symlink and
# read the preserved hardlink inode, emitting OK instead of rejecting).
reset_case
C4M_DIR="$TMP_DIR/c4-mut"
mkdir -p "$C4M_DIR"
chmod 700 "$C4M_DIR"
printf '%s\n' "$C640_TEST_TOKEN" > "$C4M_DIR/c640-kbd-backlight.current"
C4M_HOOK="$TMP_DIR/hook-no-nofollow.sh"
# strip O_NOFOLLOW from the pointer-reader os.open (and any other O_NOFOLLOW open)
sed 's/os\.O_RDONLY | os\.O_NOFOLLOW | os\.O_NONBLOCK | os\.O_CLOEXEC/os.O_RDONLY | os.O_NONBLOCK | os.O_CLOEXEC/g' \
    "$HOOK" > "$C4M_HOOK"
chmod +x "$C4M_HOOK"
# sanity: mutant really removed at least one O_NOFOLLOW on that open
if grep -q 'os.O_RDONLY | os.O_NONBLOCK | os.O_CLOEXEC' "$C4M_HOOK"; then
    ok "C-4-mut: mutant removed O_NOFOLLOW"
else
    bad "C-4-mut: failed to construct no-O_NOFOLLOW mutant"
fi
C4M_ERR="$TMP_DIR/c4-mut.err"
: > "$C4M_ERR"
if (
    export PATH="$STUB_DIR:$PATH" C640_KBD_SLEEP_SOURCE_ONLY=1
    export C640_KBD_TEST_MODE=1 C640_KBD_POINTER_READ_TEST_FAILPOINT=preopen-swap-symlink
    # shellcheck source=/dev/null
    . "$C4M_HOOK"
    _read_pointer_token "$C4M_DIR" c640-kbd-backlight.current "" > /dev/null 2> "$C4M_ERR"
); then
    C4M_RC=0
else
    C4M_RC=1
fi
# With O_NOFOLLOW removed, the swapped symlink is followed: no ELOOP and the
# token would parse -> reader does NOT reject.  The case therefore FAILS.
if [ "$C4M_RC" = 1 ] && grep -Eqi 'ELOOP|Too[- ]many[- ]levels[- ]of[- ]symbolic[- ]links|symbolic[- ]link' "$C4M_ERR"; then
    bad "C-4-mut: removing O_NOFOLLOW still rejected symlink (case would still pass)"
else
    ok "C-4-mut: removing O_NOFOLLOW makes the symlink case fail"
fi

printf '\n%d passed, %d failed\n' "$passed" "$failed"
if [ "$failed" -ne 0 ]; then
    exit 1
fi
