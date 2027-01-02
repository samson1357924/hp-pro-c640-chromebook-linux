#!/usr/bin/env bash
# SPDX-License-Identifier: MIT
# SPDX-FileCopyrightText: 2026 Samson <https://github.com/samson1357924>
# kbd-backlight-daemon-test.sh - unit tests for c640-kbd-backlight-sync.
# The daemon is loaded without starting it; sysfs, state files and all D-Bus
# tools are redirected into a temp dir. No root and no real brightness write.
set -euo pipefail

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "$HERE/../.." && pwd)"
DAEMON="$REPO_ROOT/keyboard/c640-kbd-backlight-sync"

TMP_DIR="$(mktemp -d)"
trap 'rm -rf "$TMP_DIR"' EXIT
STUB_DIR="$TMP_DIR/stubs"
D_STATE_DIR="$TMP_DIR/state"
FAKE_SYSFS="$TMP_DIR/brightness"
FAKE_MAX="$TMP_DIR/max_brightness"
GDBUS_LOG="$TMP_DIR/gdbus.log"
GSETTINGS_LOG="$TMP_DIR/gsettings.log"
SET_LOG="$TMP_DIR/dbus-set.log"
RAW_FILE="$TMP_DIR/upower-raw"
PCT_FILE="$TMP_DIR/gsd-pct"
DAEMON_ERR="$TMP_DIR/daemon.err"
FLOCK_DIR="$TMP_DIR/flock"
FLOCK_LOG="$TMP_DIR/flock.log"
RECOVER_LOG="$TMP_DIR/recover.log"
# Finding #4: dedicated write lock, guard marker and the reserved Tier-2
# sentinel.  The daemon derives these from STATE_DIR at source time.
WRITE_LOCK_FILE="$D_STATE_DIR/c640-kbd-backlight.write.lock"
GUARD_WRITTEN_GEN_FILE="$D_STATE_DIR/c640-kbd-backlight.guard-written-gen"
SELF_WRITE_SENTINEL_FILE="$D_STATE_DIR/c640-kbd-backlight.self-write"
# Stage 1 idle-dim observer file (single-line pre-dim brightness).
IDLE_DIM_FILE="$D_STATE_DIR/c640-kbd-backlight.idle-dim"
GUARD_ERR="$TMP_DIR/guard.err"
# G3 (16th re-review finding #3): atomic-publish fault injection.  All stubs
# pass through to absolute paths; a fault only fires for a narrowly scoped
# template/destination so unrelated test traffic is unaffected.
GEN_FAULT_LOG="$TMP_DIR/gen-fault.log"
ORIG_TMPDIR="${TMPDIR:-/tmp}"
RESTORE_RETRY_EPOCH_FILE="$D_STATE_DIR/c640-kbd-backlight.retry-epoch"
# Persistent fail-closed marker derived from the same epoch path as the daemon.
UNHEALTHY_MARKER="$RESTORE_RETRY_EPOCH_FILE.unhealthy"
# One-shot "slow evidence query" marker: the gdbus stub ages the fake clock
# when the first GetActive happens, i.e. AFTER the guard's witness stamp.
STUB_SLOW_ACTIVE="$TMP_DIR/slow-active-clock"
FAKE_UPTIME="$TMP_DIR/fake-uptime"
export C640_KBD_RESTORE_GEN_FILE="$D_STATE_DIR/c640-kbd-backlight.restore-gen"
export C640_KBD_RESTORE_RETRY_EPOCH="$RESTORE_RETRY_EPOCH_FILE"
export C640_KBD_RETRY_EPOCH_UNHEALTHY="$UNHEALTHY_MARKER"
export STUB_SLOW_ACTIVE
# Phase D: coordination health hook and monotonic clock source.  Exported
# before sourcing so the daemon's source-time globals mirror these values.
export C640_KBD_FORCE_COORD_UNHEALTHY=0
export C640_KBD_MONOTONIC_SOURCE=uptime C640_KBD_MONOTONIC_FILE=/proc/uptime
# These three are derived by the daemon at SOURCE time from STATE_DIR, which
# the test only overrides after sourcing.  Pass them in as env overrides so
# the daemon never touches the real /run/user/<uid> runtime dir.
export C640_KBD_WRITE_LOCK="$WRITE_LOCK_FILE"
export C640_KBD_GUARD_WRITTEN_GEN="$GUARD_WRITTEN_GEN_FILE"
export C640_KBD_SELF_WRITE_SENTINEL="$SELF_WRITE_SENTINEL_FILE"
export C640_KBD_IDLE_DIM_FILE="$IDLE_DIM_FILE"
# Controllable sleep gate: fast (default) keeps every existing case instant;
# gate blocks only the guard delays until STUB_SLEEP_RELEASE is created.
STUB_SLEEP_STARTED="$TMP_DIR/sleep-started"
STUB_SLEEP_RELEASE="$TMP_DIR/sleep-release"
# Minimum number of distinct gated delays start_gated_guard waits for.  G3-26
# arms two guard families (four subshells), so it overrides this to 4.
GUARD_GATE_MIN=2
STUB_BUMP_FLAG="$TMP_DIR/bump-on-get"
# Retry/interleaving gates.  The retry gate is deliberately SEPARATE from the
# guard gate so a retry can be held in its sleep without wedging guard tests.
STUB_RETRY_GATE="$TMP_DIR/retry-gate"
STUB_RETRY_RELEASE="$TMP_DIR/retry-release"
STUB_RETRY_STARTED="$TMP_DIR/retry-started"
STUB_WLOCK_HELD="$TMP_DIR/write-lock-held"
STUB_WLOCK_RELEASE="$TMP_DIR/write-lock-release"
# B-3: holder for RESUME_LOCK (fd 206), used to prove that a pointer-mode
# unblank routes through handle_resume() instead of an unserialised write.
STUB_RESUME_HELD="$TMP_DIR/resume-lock-held"
STUB_RESUME_RELEASE="$TMP_DIR/resume-lock-release"
# Torn-meta injection: a stub cat alternates between an OLD and a NEW meta
# snapshot for the last-user file only.  Old code (two cats) sees old value +
# new generation; the fixed single-read code always sees one coherent record.
STUB_TORN_META="$TMP_DIR/torn-meta"
STUB_TORN_OLD="$TMP_DIR/torn-meta-old"
STUB_TORN_NEW="$TMP_DIR/torn-meta-new"
STUB_TORN_COUNTER="$TMP_DIR/torn-meta-counter"
# P6-7/P6-8: records STATE_FILE's content at the moment set_brightness 0 runs,
# proving the save happened before the LED was switched off.
ORDER_FILE="$TMP_DIR/blank-order"
# One-shot gate for ordered ScreenSaver answers (N2).  A file is required:
# screensaver_tristate() is called from command substitutions, so an in-process
# counter would be lost in each subshell.
STUB_ACTIVE_SEQ_FILE="$TMP_DIR/active-seq"
# Phase D (19th re-review #4): gated dbus-monitor stubs.  The harness starts
# monitor_login1 with the signal blocked, publishes the hook's pre/post commit
# files, then releases true (and optionally false) so the interleaving is
# deterministic instead of depending on scheduler timing.
STUB_DBUS_STARTED="$TMP_DIR/dbus-monitor-started"
STUB_DBUS_RELEASE="$TMP_DIR/dbus-monitor-release"
STUB_DBUS_RELEASE_FALSE="$TMP_DIR/dbus-monitor-release-false"
export STUB_DBUS_STARTED STUB_DBUS_RELEASE STUB_DBUS_RELEASE_FALSE
HANDOFF_DIR="$TMP_DIR/handoff"
HANDOFF_SUSPEND_FILE="$HANDOFF_DIR/c640-kbd-backlight.suspend"
HANDOFF_RESUME_FILE="$HANDOFF_DIR/c640-kbd-backlight.resume"
# Stage 6: pointer mode's unique pairs and the cleanup barrier.  Passed as env
# overrides BEFORE sourcing the daemon so production defaults stay untouched.
HANDOFF_POINTER_FILE="$HANDOFF_DIR/c640-kbd-backlight.current"
CLEANUP_BARRIER_FILE="$HANDOFF_DIR/c640-kbd-backlight.cleanup-barrier"
export C640_KBD_HANDOFF_POINTER="$HANDOFF_POINTER_FILE"
export C640_KBD_CLEANUP_BARRIER="$CLEANUP_BARRIER_FILE"
export C640_KBD_TEST_MODE=0
# Phase C per-cycle identity files (user-side, distinct from the root hook's
# private commit marker).  Must be exported BEFORE sourcing the daemon.
ADOPTED_CYCLE_FILE="$HANDOFF_DIR/c640-kbd-backlight.adopted-cycle"
CYCLE_BEGIN_FILE="$HANDOFF_DIR/c640-kbd-backlight.cycle-begin"
export C640_KBD_ADOPTED_CYCLE="$ADOPTED_CYCLE_FILE"
export C640_KBD_CYCLE_BEGIN="$CYCLE_BEGIN_FILE"
export C640_KBD_CYCLE_BEGIN_SKEW=5
# Fixed token for all legacy handoff cases: many existing cases only care
# about the value, so they keep working with the strict new wire format.
C640_TEST_TOKEN="1763800000-1000-a1b2c3d4e5f6"
C640_OLD_TOKEN="1763700000-1000-001122334455"
C640_FOREIGN_TOKEN="1763800000-1000-ffeeddccbbaa"
# B-1: tokens the root hook's bounded grammar rejects (11-digit PID / epoch)
# but the old unbounded daemon regex accepted as "foreign owners".
C640_BAD_PID_TOKEN="1763800000-12345678901-a1b2c3d4e5f6"
C640_BAD_EPOCH_TOKEN="12345678901-1000-a1b2c3d4e5f6"
# An EXPLICIT C640_KBD_HANDOFF_DIR override is the only hook-side directory
# the daemon diagnoses: a handoff there that differs from the daemon's own
# path is a test/configuration error worth a user-visible WARN.  By default
# it is an empty sandbox dir; the mismatch test is the only case that puts a
# handoff there while the daemon's own path stays empty.
HOOK_HANDOFF_DIR="$TMP_DIR/hook-handoff"
HOOK_SUSPEND_FILE="$HOOK_HANDOFF_DIR/c640-kbd-backlight.suspend"
# Sandboxed /run/user root.  The daemon must NOT scan it: another user's 0700
# runtime dir is unreadable, so a "read-only cross-uid scan" cannot diagnose
# anything.  The directory is kept only as a decoy for the no-warn regression.
HOOK_RUN_USER_ROOT="$TMP_DIR/hook-run-user"
LEGACY_LOG="$TMP_DIR/legacy.log"
mkdir -p "$STUB_DIR" "$D_STATE_DIR" "$FLOCK_DIR" "$HANDOFF_DIR" "$HOOK_HANDOFF_DIR" "$HOOK_RUN_USER_ROOT"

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
    local label="$1" file="$2" expected="$3"
    # Use /bin/cat, not the PATH `cat` stub (which fault-injection cases may
    # point at the generation file) — an oracle must not share the tested seam.
    assert_eq "$label" "$expected" "$(/bin/cat "$file" 2> /dev/null || echo '<missing>')"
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
assert_log_matches() {
    local label="$1" file="$2" pattern="$3" actual
    actual="$(/bin/cat "$file" 2> /dev/null || echo '')"
    if printf '%s\n' "$actual" | grep -Eq -- "$pattern"; then
        ok "$label"
    else
        bad "$label (no match for '$pattern' in: $actual)"
    fi
}

# --- stubs -----------------------------------------------------------------
# Stateful gdbus: introspection advertises both keyboard backends, a gsd
# Properties.Set updates the simulated UPower raw value (that is what the
# real gsd-power does), and UPower Get/SetBrightness round-trip that value.
cat > "$STUB_DIR/gdbus" << 'STUB'
#!/bin/sh
printf '%s\n' "$*" >> "$STUB_GDBUS_LOG"

# Epoch fault injection for the barrier tests.  Rotating the epoch (not the
# generation) models a bump whose generation publish FAILED: only the epoch
# witness changes, exactly like _rotate_retry_epoch() on the failure path.
_rotate_test_epoch() {
    _ep="${C640_KBD_RESTORE_RETRY_EPOCH:-/nonexistent}"
    _e="$(command cat "$_ep" 2> /dev/null || printf '0')"
    case "$_e" in '' | *[!0-9]*) _e=0 ;; esac
    printf '%s\n' "$((_e + 1))" > "$_ep" 2> /dev/null || true
}
# On the Nth GetActive (probe) in a guard/retry: rotate after the earlier gate.
_epoch_on_nth_active() {
    [ "${STUB_EPOCH_ON_NTH_ACTIVE:-0}" -gt 0 ] 2> /dev/null || return 0
    _f="${STUB_EPOCH_ACTIVE_COUNT_FILE:-/nonexistent}"
    _n="$(command cat "$_f" 2> /dev/null || printf '0')"
    case "$_n" in '' | *[!0-9]*) _n=0 ;; esac
    _n=$((_n + 1))
    printf '%s\n' "$_n" > "$_f" 2> /dev/null || true
    [ "$_n" -eq "$STUB_EPOCH_ON_NTH_ACTIVE" ] && _rotate_test_epoch
    return 0
}
# Phase D P2-2: model a SLOW evidence query.  The first GetActive that finds
# the marker advances the fake monotonic clock; the claim is one-shot so a
# re-probe after stale detection does not age it a second time.
_slow_active_clock() {
    [ -n "${STUB_SLOW_ACTIVE:-}" ] || return 0
    [ -e "${STUB_SLOW_ACTIVE:-/nonexistent}" ] || return 0
    _claim="${STUB_SLOW_ACTIVE}.claimed.$$"
    if mv -- "$STUB_SLOW_ACTIVE" "$_claim" 2> /dev/null; then
        command rm -f -- "$_claim" 2> /dev/null || true
        printf '%s\n' "${STUB_SLOW_ACTIVE_UPTIME:-107.00}" \
            > "${C640_KBD_MONOTONIC_FILE:-/nonexistent}" 2> /dev/null || true
    fi
    return 0
}

case "$*" in
    *introspect*)
        case "$*" in
            *SettingsDaemon.Power*)
                if [ "${STUB_GSD_FAIL:-0}" = "1" ]; then
                    exit 1
                fi
                printf 'interface org.gnome.SettingsDaemon.Power.Keyboard { readwrite i Brightness = 0; };\n'
                ;;
            *org.freedesktop.UPower*)
                if [ "${STUB_UPOWER_FAIL:-0}" = "1" ]; then
                    exit 1
                fi
                printf 'interface org.freedesktop.UPower.KbdBacklight { method SetBrightness; };\n'
                ;;
            *)
                printf '<node/>\n'
                ;;
        esac
        exit 0
        ;;
esac

case "$*" in
    *GetActive*)
        # Age the clock only AFTER the caller's witness stamp, inside the
        # evidence query itself (a slow D-Bus answer).
        _slow_active_clock
        # One-shot / Nth-probe epoch rotation: fires between a caller's
        # after-sleep gate and its after-probe gate. The one-shot flag is
        # claimed with a single rename: two concurrent gated guards could both
        # pass an [ -e ] check and rotate the epoch twice (G3-23 parallel
        # flake). Only the process that wins the mv rotates; the claim is
        # per-PID so a loser can never remove a winner's marker.
        if [ -n "${STUB_EPOCH_ON_ACTIVE:-}" ]; then
            _claim="${STUB_EPOCH_ON_ACTIVE}.claimed.$$"
            if mv -- "$STUB_EPOCH_ON_ACTIVE" "$_claim" 2> /dev/null; then
                _rotate_test_epoch
                rm -f -- "$_claim"
            fi
        fi
        _epoch_on_nth_active
        case "$*" in
            *org.gnome.ScreenSaver*) _ans="${STUB_GNOME_ACTIVE:-false}" ;;
            *) _ans="${STUB_FDO_ACTIVE:-false}" ;;
        esac
        # true/false are explicit answers; fail (timeout/service missing) and
        # anything unrecognisable must drive screensaver_tristate() to unknown.
        case "$_ans" in
            true) printf '(true,)\n' ;;
            false) printf '(false,)\n' ;;
            fail) exit 1 ;;
            *) printf '(garbled,)\n' ;;
        esac
        exit 0
        ;;
esac

case "$*" in
    *Properties.Set*)
        printf 'Properties.Set %s\n' "$*" >> "$STUB_SET_LOG"
        if [ "${STUB_GSD_FAIL:-0}" = "1" ]; then
            exit 1
        fi
        pct="$(printf '%s\n' "$*" | sed -n 's/.*int32 \([0-9][0-9]*\).*/\1/p' | head -n1 || true)"
        if [ -n "$pct" ]; then
            printf '%s\n' "$pct" > "$STUB_PCT_FILE"
            # gsd-power drives UPower; max is 100 in this test so pct == raw.
            # STUB_GSD_NOOP models the short-circuit: the cache is updated but
            # the hardware is NOT written because pct did not change.
            # STUB_UPOWER_NOOP=1 likewise stops the sysfs leg (the modelled
            # chain is gsd -> UPower -> LED), while the RAW (UPower cache)
            # update still happens in that case.
            if [ "${STUB_GSD_NOOP:-0}" != "1" ]; then
                printf '%s\n' "$pct" > "$STUB_RAW_FILE"
                if [ "${STUB_UPOWER_NOOP:-0}" != "1" ] \
                    && [ -n "${STUB_SYSFS_FILE:-}" ] && [ -f "$STUB_SYSFS_FILE" ]; then
                    printf '%s\n' "$pct" > "$STUB_SYSFS_FILE"
                fi
            fi
        fi
        exit 0
        ;;
esac

case "$*" in
    *"--dest org.gnome.SessionManager --object-path /org/gnome/SessionManager --method org.freedesktop.DBus.Properties.Get org.gnome.SessionManager SessionIsActive"*)
        # Idle-dim guards, anchored on the full dest/path/method argument
        # string so a look-alike call cannot be silently misrouted here.
        # STUB_SESSION_ACTIVE: true/false explicit, "fail" exits 1 (query
        # failure -> daemon-side unknown), anything else echoes garbled.
        case "${STUB_SESSION_ACTIVE:-true}" in
            true) printf '(<true>,)\n' ;;
            false) printf '(<false>,)\n' ;;
            fail) exit 1 ;;
            *) printf '(garbled,)\n' ;;
        esac
        exit 0
        ;;
    *"--dest org.gnome.SessionManager --object-path /org/gnome/SessionManager --method org.freedesktop.DBus.Properties.Get org.gnome.SessionManager InhibitedActions"*)
        if [ "${STUB_INHIBITED_ACTIONS:-0}" = "fail" ]; then
            exit 1
        fi
        printf '(<uint32 %s>,)\n' "${STUB_INHIBITED_ACTIONS:-0}"
        exit 0
        ;;
    *org.gnome.SessionManager*)
        # Any other SessionManager call shape fails closed.
        exit 1
        ;;
esac

case "$*" in
    *Properties.Get*)
        # Independent switch: introspection still advertises gsd-power, but
        # the pct query times out/fails.  This is the real "empty pct" path;
        # STUB_GSD_FAIL=1 instead removes the backend entirely.
        if [ "${STUB_GSD_GET_FAIL:-0}" = "1" ]; then
            exit 1
        fi
        if [ "${STUB_GSD_FAIL:-0}" = "1" ]; then
            exit 1
        fi
        pct="$(cat "$STUB_PCT_FILE" 2> /dev/null || true)"
        printf '(<int32 %s>,)\n' "${pct:-0}"
        exit 0
        ;;
esac

case "$*" in
    *SetBrightness*)
        printf 'UPower.SetBrightness %s\n' "$*" >> "$STUB_SET_LOG"
        if [ "${STUB_UPOWER_FAIL:-0}" = "1" ]; then
            exit 1
        fi
        val="$(printf '%s\n' "$*" | grep -o '[0-9][0-9]*' | tail -n1 || true)"
        if [ -n "$val" ]; then
            printf '%s\n' "$val" > "$STUB_RAW_FILE"
            # Model the real UPower->LED chain unless STUB_UPOWER_NOOP=1
            # (cache-only write used to prove verify falls through to legacy).
            if [ "${STUB_UPOWER_NOOP:-0}" != "1" ] \
                && [ -n "${STUB_SYSFS_FILE:-}" ] && [ -f "$STUB_SYSFS_FILE" ]; then
                printf '%s\n' "$val" > "$STUB_SYSFS_FILE"
            fi
        fi
        exit 0
        ;;
esac

case "$*" in
    *GetBrightness*)
        # Finding #4 "last check" injection: bump the generation on the FIRST
        # brightness read after STUB_BUMP_FLAG is armed.  A guard that decides
        # to write must notice this inside its WRITE_LOCK critical section.
        # The one-shot flag is claimed by a single rename: two concurrent
        # gated guards could both pass an [ -f ] check and bump twice (the
        # same race fixed for STUB_EPOCH_ON_ACTIVE).  Only the process that
        # wins the mv injects; the claim is per-PID so a loser can never
        # remove a winner's marker.
        if [ -n "${STUB_BUMP_FLAG:-}" ]; then
            _claim="${STUB_BUMP_FLAG}.claimed.$$"
            if mv -- "$STUB_BUMP_FLAG" "$_claim" 2> /dev/null; then
                g="$(cat "${RESTORE_GEN_FILE:-/nonexistent}" 2> /dev/null || echo 0)"
                case "$g" in
                    '' | *[!0-9]*) g=0 ;;
                esac
                printf '%s\n' "$((g + 1))" > "${RESTORE_GEN_FILE:-/nonexistent}" 2> /dev/null || true
                printf 'BUMP-ON-GET %s\n' "$*" >> "$STUB_GDBUS_LOG"
                rm -f -- "$_claim"
            fi
        fi
        # Rotate the epoch on the first LED read after the probe: the guard's
        # inside-WRITE_LOCK epoch gate is then the only witness left.  Same
        # atomic claim as above, so parallel guards cannot rotate twice.
        if [ -n "${STUB_EPOCH_ON_GET:-}" ]; then
            _claim="${STUB_EPOCH_ON_GET}.claimed.$$"
            if mv -- "$STUB_EPOCH_ON_GET" "$_claim" 2> /dev/null; then
                _rotate_test_epoch
                rm -f -- "$_claim"
            fi
        fi
        printf '(%s,)\n' "$(cat "$STUB_RAW_FILE" 2> /dev/null || printf '%s' "${STUB_KBD_RAW:-42}")"
        exit 0
        ;;
esac

case "$*" in
    *"--dest org.gnome.Mutter.IdleMonitor --object-path /org/gnome/Mutter/IdleMonitor/Core --method org.gnome.Mutter.IdleMonitor.GetIdletime"*)
        # Anchored on the full dest/path/method string (both _dim_evaluate
        # and idle_poll_loop use exactly this shape).
        # STUB_IDLETIME_MS empty (or "fail") models a failed/unparsable query:
        # exit 1 so the daemon-side tristate must read "unknown".  Any other
        # value is echoed verbatim as the millisecond count.
        # Stage 3 gated-timing override: when STUB_IDLETIME_FILE names an
        # existing file, its content replaces STUB_IDLETIME_MS.  The path env
        # is inherited by already-forked gated workers, but the file content
        # is re-read on every call, so a test can flip nodim->dim while the
        # worker is held in its sleep gate (an env change in the parent
        # would NOT reach the forked worker).
        if [ -n "${STUB_IDLETIME_FILE:-}" ] && [ -f "$STUB_IDLETIME_FILE" ]; then
            _it_file_val="$(command cat "$STUB_IDLETIME_FILE" 2> /dev/null || printf 'fail')"
            case "$_it_file_val" in
                '' | fail) exit 1 ;;
                garbled) printf '(garbled,)\n' ;;
                *) printf '(%s,)\n' "$_it_file_val" ;;
            esac
            exit 0
        fi
        case "${STUB_IDLETIME_MS:-}" in
            '' | fail) exit 1 ;;
            garbled) printf '(garbled,)\n' ;;
            *) printf '(%s,)\n' "$STUB_IDLETIME_MS" ;;
        esac
        exit 0
        ;;
esac

exit 0
STUB

# gsettings stub for the idle-dim observer: `get ... idle-dim` echoes
# STUB_IDLE_DIM verbatim ("fail" exits 1), `idle-delay` echoes
# "uint32 STUB_IDLE_DELAY" ("fail" exits 1, empty passes through unparsable),
# and `idle-brightness` (Stage 2 corrective target) echoes
# STUB_IDLE_BRIGHTNESS verbatim ("fail" exits 1), e.g. "30" or "int32 30".
# Every call is logged so the disabled case can prove zero queries happened.
cat > "$STUB_DIR/gsettings" << 'STUB'
#!/bin/sh
printf '%s\n' "$*" >> "${STUB_GSETTINGS_LOG:-/dev/null}" 2> /dev/null || true
case "$*" in
    # Anchored on the full schema+key argument string; every daemon caller
    # (observer and idle_poll_loop alike) uses exactly this shape.
    *"get org.gnome.settings-daemon.plugins.power idle-dim"*)
        if [ "${STUB_IDLE_DIM:-true}" = "fail" ]; then
            exit 1
        fi
        printf '%s\n' "${STUB_IDLE_DIM:-true}"
        ;;
    *"get org.gnome.desktop.session idle-delay"*)
        if [ "${STUB_IDLE_DELAY:-300}" = "fail" ]; then
            exit 1
        fi
        # "-" (not ":-") so an explicit empty STUB_IDLE_DELAY echoes
        # "uint32 " unparsable instead of silently becoming the 300 default.
        printf 'uint32 %s\n' "${STUB_IDLE_DELAY-300}"
        ;;
    *"get org.gnome.settings-daemon.plugins.power idle-brightness"*)
        if [ "${STUB_IDLE_BRIGHTNESS-30}" = "fail" ]; then
            exit 1
        fi
        # "-" (not ":-") so an explicit empty STUB_IDLE_BRIGHTNESS echoes an
        # empty line (unparsable) instead of silently becoming the 30 default,
        # matching the idle-delay stub above.
        printf '%s\n' "${STUB_IDLE_BRIGHTNESS-30}"
        ;;
    *) exit 1 ;;
esac
exit 0
STUB

cat > "$STUB_DIR/sudo" << 'STUB'
#!/bin/sh
while [ "${1:-}" = "-n" ] || [ "${1:-}" = "-u" ]; do
    if [ "$1" = "-u" ]; then
        shift 2
    else
        shift
    fi
done
exec "$@"
STUB

cat > "$STUB_DIR/ectool" << 'STUB'
#!/bin/sh
printf 'ectool %s\n' "$*" >> "$STUB_ECTOOL_LOG"
if [ "${1:-}" = "pwmgetkblight" ]; then
    # STUB_ECTOOL_FAIL only models the SET leg failing; this separate flag
    # models a failed GET leg (no output, rc 1) for read-failure cases.
    if [ "${STUB_ECTOOL_GET_FAIL:-0}" = "1" ]; then
        exit 1
    fi
    printf '100\n'
fi
if [ "${1:-}" = "pwmsetkblight" ] && [ "${STUB_ECTOOL_FAIL:-0}" = "1" ]; then
    exit 1
fi
exit 0
STUB

# Minimal real-ish flock: lock identity is the file opened on the fd (read
# from /proc/self/fd), so fd 200/201/202 all contend on the same state lock.
# The recorded PID lets a dead subshell's stale lock be reclaimed, so a no-op
# `sleep` cannot wedge later cases.  `-w N` really polls the lockfile with
# /bin/sleep 0.02 (the no-op stub in STUB_DIR must NOT be used here) and exits
# 1 on timeout, so save_state's bounded wait is exercised end to end.
cat > "$STUB_DIR/flock" << 'STUB'
#!/bin/sh
lock_dir="${STUB_FLOCK_DIR:-/tmp}"
fd=""
op=""
wait_secs=0
while [ "$#" -gt 0 ]; do
    arg="$1"
    shift
    case "$arg" in
        -n) op=n ;;
        -u) op=u ;;
        -w)
            op=w
            if [ "$#" -gt 0 ]; then
                wait_secs="$1"
                shift
            fi
            ;;
        -w*) op=w; wait_secs="${arg#-w}" ;;
        -x | -s) ;;
        [0-9]*) fd="$arg" ;;
    esac
done
case "$wait_secs" in
    '' | *[!0-9]*) wait_secs=0 ;;
esac
# Epoch fault injection at the retry's STATE_LOCK acquisition (fd 202, -n):
# after the after-sleep and after-probe gates, before the inside-lock gate.
# Atomic rename claim: a parallel retry must not rotate the epoch twice.
if [ "$op" = "n" ] && [ "$fd" = "${STUB_EPOCH_ON_LOCK_FD:-none}" ] \
    && [ -n "${STUB_EPOCH_ON_LOCK_FLAG:-}" ]; then
    _claim="${STUB_EPOCH_ON_LOCK_FLAG}.claimed.$$"
    if mv -- "$STUB_EPOCH_ON_LOCK_FLAG" "$_claim" 2> /dev/null; then
        _ep="${C640_KBD_RESTORE_RETRY_EPOCH:-/nonexistent}"
        _e="$(cat "$_ep" 2> /dev/null || echo 0)"
        case "$_e" in '' | *[!0-9]*) _e=0 ;; esac
        printf '%s\n' "$((_e + 1))" > "$_ep" 2> /dev/null || true
        rm -f -- "$_claim"
    fi
fi
# 50 polls per second (0.02s each).
polls=$((wait_secs * 50))
[ -n "$fd" ] || exit 0
# Fault injection: fail the first N flock calls for one fd, modelling a
# transient flock error even in blocking mode.  The counter lives next to the
# lock files so reset_case's `rm -f "$FLOCK_DIR"/flock.*` clears it.  It stays
# BEFORE the lockfile check, so an injected failure never waits.
fail_fd="${STUB_FLOCK_FAIL_FD:-}"
fail_n="${STUB_FLOCK_FAIL_COUNT:-0}"
if [ -n "$fail_fd" ] && [ "$fd" = "$fail_fd" ] && [ "$fail_n" -gt 0 ]; then
    counter="$lock_dir/flock.fail.$fail_fd"
    used="$(cat "$counter" 2> /dev/null || echo 0)"
    case "$used" in
        '' | *[!0-9]*) used=0 ;;
    esac
    if [ "$used" -lt "$fail_n" ]; then
        printf '%s\n' "$((used + 1))" > "$counter" 2> /dev/null || true
        exit 1
    fi
fi
target="$(readlink "/proc/self/fd/$fd" 2> /dev/null || true)"
[ -n "$target" ] || target="fd$fd"
# Optional audit trail (off by default): lets a test assert that a specific
# critical section really took STATE_LOCK (e.g. fd 207 in the resume unknown
# convergence path, or fd 200 with op=w in save_state's bounded wait).
printf 'flock fd=%s target=%s op=%s\n' "$fd" "$target" "$op" >> "${STUB_FLOCK_LOG:-/dev/null}" 2> /dev/null || true
key="$(printf '%s\n' "$target" | cksum | cut -d' ' -f1)"
lockfile="$lock_dir/flock.$key"
case "$op" in
    u)
        rm -f "$lockfile" 2> /dev/null || true
        exit 0
        ;;
    n)
        if [ -f "$lockfile" ]; then
            old="$(cat "$lockfile" 2> /dev/null || echo "")"
            if [ -n "$old" ] && kill -0 "$old" 2> /dev/null; then
                exit 1
            fi
        fi
        printf '%s\n' "$PPID" > "$lockfile" 2> /dev/null || true
        exit 0
        ;;
    w)
        tries=0
        while [ -f "$lockfile" ]; do
            old="$(cat "$lockfile" 2> /dev/null || echo "")"
            if [ -z "$old" ] || ! kill -0 "$old" 2> /dev/null; then
                break
            fi
            if [ "$tries" -ge "$polls" ]; then
                exit 1
            fi
            /bin/sleep 0.02
            tries=$((tries + 1))
        done
        printf '%s\n' "$PPID" > "$lockfile" 2> /dev/null || true
        exit 0
        ;;
    *)
        printf '%s\n' "$PPID" > "$lockfile" 2> /dev/null || true
        exit 0
        ;;
esac
STUB
# sleep is a no-op by default so retry/guard subshells finish at once.  In
# "gate" mode only the four guard delays (0.25/0.3/0.9/1.0s) block until
# $STUB_SLEEP_RELEASE exists, recording each start in $STUB_SLEEP_STARTED.
# That is what makes the stale-guard-vs-new-restore interleaving testable.
cat > "$STUB_DIR/sleep" << 'STUB'
#!/bin/sh
case "${STUB_SLEEP_MODE:-fast}" in
    gate)
        d="${1:-0}"
        # P1 interleaving gate: retries (0.5/1.5/3s) can be held independently
        # of the guard delays, recorded in STUB_RETRY_STARTED so it cannot
        # inflate the guard-gate count used by start_gated_guard().
        if [ -e "${STUB_RETRY_GATE:-/nonexistent}" ]; then
            case "$d" in
                0.5 | 1.5 | 3)
                    printf '%s\n' "$d" >> "${STUB_RETRY_STARTED:-/dev/null}"
                    n=0
                    while [ ! -e "${STUB_RETRY_RELEASE:-/nonexistent}" ]; do
                        /bin/sleep 0.02
                        n=$((n + 1))
                        [ "$n" -gt 2000 ] && exit 0
                    done
                    exit 0
                    ;;
            esac
        fi
        case "$d" in
            0.25 | 0.3 | 0.9 | 1.0)
                printf '%s\n' "$d" >> "${STUB_SLEEP_STARTED:-/dev/null}"
                # Per-delay release files allow deterministic ordering of the
                # two guards; the common release file still releases both.
                # Re-evaluate on every poll: a per-delay file may be created
                # after this subshell entered the gate.
                n=0
                while :; do
                    release="${STUB_SLEEP_RELEASE}.${d}"
                    [ -e "$release" ] || release="${STUB_SLEEP_RELEASE:-/nonexistent}"
                    [ -e "$release" ] && break
                    /bin/sleep 0.02
                    n=$((n + 1))
                    [ "$n" -gt 2000 ] && exit 0
                done
                exit 0
                ;;
        esac
        exit 0
        ;;
    *) exit 0 ;;
esac
STUB
# P2-3: torn last-user meta read.  Only the exact LAST_USER_META_FILE path is
# intercepted, and only while STUB_TORN_META_ON=1.  Even calls get the OLD
# snapshot, odd calls the NEW one, so a guard that cats the meta twice sees
# "old value + new generation" on BOTH of its two delays.
cat > "$STUB_DIR/cat" << 'STUB'
#!/bin/sh
if [ "${STUB_TORN_META_ON:-0}" = "1" ] && [ "$#" -eq 1 ] &&
   [ "$1" = "${LAST_USER_META_FILE:-/nonexistent}" ]; then
    counter="${STUB_TORN_COUNTER:-/nonexistent}"
    n="$(/bin/cat "$counter" 2> /dev/null || echo 0)"
    case "$n" in '' | *[!0-9]*) n=0 ;; esac
    printf '%s\n' "$((n + 1))" > "$counter" 2> /dev/null || true
    if [ $((n % 2)) -eq 0 ]; then
        exec /bin/cat "${STUB_TORN_OLD:-/nonexistent}"
    fi
    exec /bin/cat "${STUB_TORN_NEW:-/nonexistent}"
fi
exec /bin/cat "$@"
STUB
chmod +x "$STUB_DIR/gdbus" "$STUB_DIR/gsettings" "$STUB_DIR/sudo" "$STUB_DIR/ectool" "$STUB_DIR/flock" "$STUB_DIR/sleep" "$STUB_DIR/cat"

# Mutter display power state is isolated from the host session bus. `on` is
# PowerSaveMode 0; the three nonzero modes all mean the screen is off.
cat > "$STUB_DIR/busctl" << 'STUB'
#!/usr/bin/env bash
case "$*" in
    *org.gnome.Mutter.DisplayConfig*PowerSaveMode*)
        mode="$(command cat "${STUB_DISPLAY_POWER_FILE:-/nonexistent}" 2>/dev/null || printf '%s' "${STUB_DISPLAY_POWER:-unknown}")"
        case "$mode" in
            on) printf 'i 0\n' ;;
            off) printf 'i 1\n' ;;
            off2) printf 'i 2\n' ;;
            off3) printf 'i 3\n' ;;
            fail) exit 1 ;;
            *) printf 'garbled\n' ;;
        esac
        ;;
    *) exit 1 ;;
esac
STUB
chmod +x "$STUB_DIR/busctl"

# The stub directory MUST win before any daemon function runs: otherwise the
# real session/system bus would be queried (and the real LED could be written).
export PATH="$STUB_DIR:$PATH"

# Phase 4b: the daemon resolves handoff paths at source time, so these must be
# exported BEFORE sourcing it.  Probe cap 0 makes an unknown ScreenSaver answer
# converge immediately (no real sleeping in unit tests).
export C640_KBD_HANDOFF_SUSPEND="$HANDOFF_SUSPEND_FILE"
export C640_KBD_HANDOFF_RESUME="$HANDOFF_RESUME_FILE"
export C640_KBD_HANDOFF_DIR="$HOOK_HANDOFF_DIR"
# Decoy for P3-1: keep the OLD hook-side runtime-root knob exported so that a
# reintroduced cross-uid scan would actually find the other uid's handoff
# below and produce a false WARN.  The current daemon deliberately ignores it.
export C640_KBD_RUN_USER_ROOT="$HOOK_RUN_USER_ROOT"
export C640_KBD_RESUME_PROBE_MAX=0
export C640_KBD_RESUME_ALLOW_UNKNOWN=0

# --- load the daemon --------------------------------------------------------
if [ ! -f "$DAEMON" ]; then
    printf 'FAIL: daemon not found at %s\n' "$DAEMON" >&2
    exit 1
fi

if grep -q 'BASH_SOURCE\|FUNCNAME\|C640_KBD_TEST_SOURCE' "$DAEMON"; then
    # Partner design: a source guard keeps main() from running when sourced.
    # shellcheck disable=SC1090
    source "$DAEMON"
else
    # Pre-partner daemon: load only function definitions, stopping before the
    # CLI/main dispatch so sourcing can never start the real daemon.
    # shellcheck disable=SC1090
    source <(awk '/^# Handle CLI/{exit} {print}' "$DAEMON")
fi

# Redirect every global the daemon may use for sysfs/state into the sandbox.
# Overriding AFTER sourcing works regardless of which env var name the daemon
# used to initialise those globals.
export SYSFS_BRIGHTNESS="$FAKE_SYSFS"
export SYSFS_MAX="$FAKE_MAX"
export SYSFS="$FAKE_SYSFS"
export STATE_DIR="$D_STATE_DIR"
export STATE_FILE="$D_STATE_DIR/c640-kbd-backlight.state"
export STATE_LOCK="$D_STATE_DIR/c640-kbd-backlight.state.lock"
export LOCK_FILE="$D_STATE_DIR/c640-kbd-backlight.lock"
export LAST_USER_FILE="$D_STATE_DIR/c640-kbd-backlight.last-user"
export LAST_USER_META_FILE="$D_STATE_DIR/c640-kbd-backlight.last-user.meta"
export IDLE_DIM_FILE="$IDLE_DIM_FILE"
export RESTORE_GEN_FILE="$D_STATE_DIR/c640-kbd-backlight.restore-gen"
export RESTORE_RETRY_EPOCH_FILE="$RESTORE_RETRY_EPOCH_FILE"
export RESTORE_PENDING_FILE="$D_STATE_DIR/c640-kbd-backlight.restore-pending"
export HANDOFF_SUSPEND_FILE="$HANDOFF_SUSPEND_FILE"
export HANDOFF_RESUME_FILE="$HANDOFF_RESUME_FILE"
export RESUME_LOCK="$D_STATE_DIR/c640-kbd-backlight.resume.lock"
# Belt-and-braces: override the derived globals too (the env overrides above
# normally make this a no-op, but a future refactor must not write outside the
# sandbox).
export WRITE_LOCK="$WRITE_LOCK_FILE"
export GUARD_WRITTEN_GEN_FILE="$GUARD_WRITTEN_GEN_FILE"
export SELF_WRITE_SENTINEL="$SELF_WRITE_SENTINEL_FILE"
export HAVE_GSD_KBD=""
export HAVE_UPOWER_KBD=""

export STUB_GDBUS_LOG="$GDBUS_LOG"
export STUB_GSETTINGS_LOG="$GSETTINGS_LOG"
export STUB_SET_LOG="$SET_LOG"
export STUB_ECTOOL_LOG="$TMP_DIR/ectool.log"
export STUB_FLOCK_DIR="$FLOCK_DIR"
export STUB_FLOCK_LOG=/dev/null
export STUB_RAW_FILE="$RAW_FILE"
export STUB_PCT_FILE="$PCT_FILE"
export STUB_KBD_RAW="42"
export STUB_GSD_FAIL="0"
export STUB_GSD_GET_FAIL="0"
export STUB_UPOWER_FAIL="0"
export STUB_GNOME_ACTIVE="false"
export STUB_FDO_ACTIVE="false"
# Idle-dim observer stubs (Stage 1): defaults are a satisfied dim premise
# except idletime 0, so an enabled-but-unarmed case reads nodim.
export C640_KBD_ENABLE_IDLE_DIM="0"
export STUB_IDLE_DIM="true"
export STUB_IDLE_DELAY="300"
export STUB_IDLE_BRIGHTNESS="30"
export STUB_IDLETIME_MS="0"
export STUB_SESSION_ACTIVE="true"
export STUB_DISPLAY_POWER_FILE="$TMP_DIR/display-power-state"
printf 'unknown\n' > "$STUB_DISPLAY_POWER_FILE"
export STUB_INHIBITED_ACTIONS="0"
export STUB_GSD_NOOP="0"
export STUB_UPOWER_NOOP="0"
export STUB_SYSFS_FILE="$FAKE_SYSFS"
export STUB_ECTOOL_FAIL="0"
export STUB_ECTOOL_GET_FAIL="0"
# Guard interleaving controls (fast by default: all legacy cases stay instant).
export STUB_SLEEP_MODE=fast
export STUB_SLEEP_STARTED="$STUB_SLEEP_STARTED"
export STUB_SLEEP_RELEASE="$STUB_SLEEP_RELEASE"
export STUB_BUMP_FLAG="$STUB_BUMP_FLAG"
# Epoch barrier fault injection (one-shot files / Nth probe).  Each hook
# rotates ONLY the epoch, modelling a generation publish that FAILED.
STUB_EPOCH_ON_ACTIVE="$TMP_DIR/epoch-on-active"
STUB_EPOCH_ON_GET="$TMP_DIR/epoch-on-get"
STUB_EPOCH_ON_LOCK_FLAG="$TMP_DIR/epoch-on-lock"
STUB_EPOCH_ACTIVE_COUNT_FILE="$TMP_DIR/epoch-active-count"
export STUB_EPOCH_ON_ACTIVE STUB_EPOCH_ON_GET STUB_EPOCH_ON_LOCK_FLAG
export STUB_EPOCH_ON_NTH_ACTIVE=0
export STUB_EPOCH_ACTIVE_COUNT_FILE STUB_EPOCH_ON_LOCK_FD=202
export STUB_RETRY_GATE="$STUB_RETRY_GATE"
export STUB_RETRY_RELEASE="$STUB_RETRY_RELEASE"
export STUB_RETRY_STARTED="$STUB_RETRY_STARTED"
export STUB_TORN_META="$STUB_TORN_META"
export STUB_TORN_OLD="$STUB_TORN_OLD"
export STUB_TORN_NEW="$STUB_TORN_NEW"
export STUB_TORN_COUNTER="$STUB_TORN_COUNTER"
export STUB_TORN_META_ON=0

reset_case() {
    # Disarm the rm fault first: reset_case itself must always be able to
    # clean the state directory.
    export STUB_GEN_RM_FAIL=0
    # F4 (optional): never leak a previous case's flock audit log; tests that
    # need it set STUB_FLOCK_LOG explicitly AFTER reset_case.
    export STUB_FLOCK_LOG=/dev/null
    # Keep display-power state deterministic for every case, including
    # background guard subshells that read it after the parent changes mode.
    printf 'unknown\n' > "$STUB_DISPLAY_POWER_FILE"
    export STUB_DISPLAY_POWER=unknown
    _C640_DISPLAY_RETRY=0
    _C640_DISPLAY_RETRY_MODE=""
    # Open every gate BEFORE retiring retry/guard subshells from the previous
    # case, otherwise a still-gated child would keep `wait` blocked.
    : > "$STUB_SLEEP_RELEASE"
    : > "${STUB_SLEEP_RELEASE}.0.25" "${STUB_SLEEP_RELEASE}.0.3" \
        "${STUB_SLEEP_RELEASE}.0.9" "${STUB_SLEEP_RELEASE}.1.0"
    : > "$STUB_RETRY_RELEASE"
    wait 2> /dev/null || true
    _init_mutter_witness
    : > "$GDBUS_LOG"
    : > "$GSETTINGS_LOG"
    : > "$SET_LOG"
    : > "$DAEMON_ERR"
    : > "$GUARD_ERR"
    : > "$RECOVER_LOG"
    : > "$STUB_ACTIVE_SEQ_FILE"
    : > "$TMP_DIR/ectool.log"
    : > "$LEGACY_LOG"
    rm -f "$STATE_FILE" "$STATE_FILE.locked" "$STATE_FILE.mutter-supported" "$STATE_LOCK" "$LOCK_FILE" "$LAST_USER_FILE" "$LAST_USER_META_FILE" \
        "$IDLE_DIM_FILE" \
        "$RESTORE_GEN_FILE" "$RESTORE_PENDING_FILE" "$D_STATE_DIR"/*.restore-pending \
        "$D_STATE_DIR"/*.meta "$FAKE_SYSFS" "$FAKE_MAX" "$RAW_FILE" "$PCT_FILE" \
        "$HANDOFF_SUSPEND_FILE" "$HANDOFF_RESUME_FILE" "$HOOK_SUSPEND_FILE" \
        "$ADOPTED_CYCLE_FILE" "$CYCLE_BEGIN_FILE" \
        "$HANDOFF_POINTER_FILE" "$CLEANUP_BARRIER_FILE" \
        "$HANDOFF_DIR"/[0-9]*-[0-9]*-*.suspend "$HANDOFF_DIR"/[0-9]*-[0-9]*-*.resume \
        "$HOOK_HANDOFF_DIR"/c640-kbd-backlight.resume "$D_STATE_DIR"/*.resume.lock
    # Finding #4 state: write lock, guard marker, Tier-2 sentinel and the
    # controllable sleep gate.  Without this cleanup a gated guard from a
    # previous case can wedge every later case.
    # One-shot injection flags and the per-PID claim markers left by their
    # atomic mv renames (a winner killed mid-injection leaves one behind).
    # $TMP_DIR is test-private, so the catch-all glob is safe and also covers
    # the date-stale flag whose path varies from case to case.
    rm -f "$WRITE_LOCK_FILE" "$GUARD_WRITTEN_GEN_FILE" "$SELF_WRITE_SENTINEL_FILE" \
        "$STUB_SLEEP_STARTED" "$STUB_SLEEP_RELEASE" "$STUB_SLEEP_RELEASE".* \
        "$STUB_BUMP_FLAG" "$STUB_BUMP_FLAG".claimed.* \
        "$STUB_EPOCH_ON_ACTIVE" "$STUB_EPOCH_ON_ACTIVE".claimed.* \
        "$STUB_EPOCH_ON_GET" "$STUB_EPOCH_ON_GET".claimed.* \
        "$STUB_EPOCH_ON_LOCK_FLAG" "$STUB_EPOCH_ON_LOCK_FLAG".claimed.* \
        "$TMP_DIR"/*.claimed.* \
        "$STUB_EPOCH_ACTIVE_COUNT_FILE" \
        "$STUB_RETRY_GATE" "$STUB_RETRY_RELEASE" "$STUB_RETRY_STARTED" \
        "$STUB_WLOCK_HELD" "$STUB_WLOCK_RELEASE" \
        "$STUB_RESUME_HELD" "$STUB_RESUME_RELEASE" \
        "$STUB_DBUS_STARTED" "$STUB_DBUS_RELEASE" "$STUB_DBUS_RELEASE_FALSE" \
        "$STUB_DBUS_RELEASE_FALSE.armed" "$STUB_DIR/dbus-monitor" \
        "$STUB_TORN_META" "$STUB_TORN_OLD" "$STUB_TORN_NEW" "$STUB_TORN_COUNTER" \
        "$UNHEALTHY_MARKER" "$STUB_SLOW_ACTIVE" "$STUB_SLOW_ACTIVE".claimed.*
    export STUB_TORN_META_ON=0
    export STUB_SLEEP_MODE=fast
    GUARD_GATE_MIN=2
    export C640_KBD_DEBUG=0
    export STUB_EPOCH_ON_NTH_ACTIVE=0
    rm -f "$HOOK_RUN_USER_ROOT"/[0-9]*/c640-kbd-backlight.* 2> /dev/null || true
    rm -f "$FLOCK_DIR"/flock.* 2> /dev/null || true
    # G3 publish faults are per-case; disarm them before any harness output.
    : > "$GEN_FAULT_LOG"
    export STUB_GEN_MKTEMP_FAIL=0 STUB_GEN_PRINTF_FAIL=0 STUB_GEN_PRINTF_FAIL_VALUE=''
    export STUB_GEN_CHMOD_FAIL=0 STUB_GEN_MV_FAIL=0 STUB_GEN_MV_FAIL_DEST=''
    export STUB_GEN_MV_NOOP=0 STUB_GEN_MV_NOOP_DEST=''
    export STUB_GEN_CAT_LIE=0 STUB_GEN_CAT_LIE_VALUE=''
    export STUB_GEN_RM_FAIL=0
    export STUB_GEN_DATE_STALE='' STUB_GEN_DATE_STALE_SECS=10
    export STUB_DATE_FAIL=0
    # Stage 6 failpoints are test-mode only; reset so no case inherits a gate.
    export C640_KBD_TEST_MODE=0 C640_KBD_CLEANUP_TEST_GATE='' \
        C640_KBD_CLEANUP_TEST_STARTED='' \
        C640_KBD_CLEANUP_TEST_GATE_POST='' C640_KBD_CLEANUP_TEST_STARTED_POST='' \
        C640_KBD_CLEANUP_TEST_GATE_FENCE='' C640_KBD_CLEANUP_TEST_STARTED_FENCE='' \
        C640_KBD_CLEANUP_TEST_GATE_LATE='' C640_KBD_CLEANUP_TEST_STARTED_LATE='' \
        C640_KBD_CLEANUP_TEST_GATE_ANCHOR='' C640_KBD_CLEANUP_TEST_STARTED_ANCHOR=''
    export TMPDIR="$ORIG_TMPDIR"
    # Phase D: G3-27 leaves a DIRECTORY at the epoch path, so rm -rf (not just
    # rm -f) is required before seeding a valid numeric token.  Forgetting the
    # seed would silently suppress every existing arming case.
    rm -rf "$RESTORE_RETRY_EPOCH_FILE" 2> /dev/null || true
    # Persistent fail-closed marker: an earlier case may have revoked the
    # channel (G3-27/G3-33); a fresh case must start healthy.
    rm -f "$UNHEALTHY_MARKER" 2> /dev/null || true
    export STUB_SLOW_ACTIVE_UPTIME=''
    rm -f "$D_STATE_DIR"/.c640-kbd-gen-* \
        "$HANDOFF_DIR"/.c640-kbd-gen-* "$ORIG_TMPDIR"/.c640-kbd-gen-* 2> /dev/null || true
    printf '1\n' > "$RESTORE_RETRY_EPOCH_FILE"
    retry_epoch_seq=0
    COORDINATION_UNHEALTHY=0
    export C640_KBD_FORCE_COORD_UNHEALTHY=0
    export C640_KBD_MONOTONIC_SOURCE=uptime C640_KBD_MONOTONIC_FILE=/proc/uptime
    export C640_KBD_GUARD_EVIDENCE_TTL=6
    rm -f "$FAKE_UPTIME" 2> /dev/null || true
    export STUB_FLOCK_FAIL_FD='' STUB_FLOCK_FAIL_COUNT=0
    printf '99\n' > "$FAKE_SYSFS"
    printf '100\n' > "$FAKE_MAX"
    printf '%s\n' "$STUB_KBD_RAW" > "$RAW_FILE"
    : > "$PCT_FILE"
    export HAVE_GSD_KBD=""
    export HAVE_UPOWER_KBD=""
    _BACKENDS_LOGGED=0
    export STUB_KBD_RAW="42"
    export STUB_GSD_FAIL="0"
    export STUB_GSD_GET_FAIL="0"
    export STUB_UPOWER_FAIL="0"
    export STUB_GNOME_ACTIVE="false"
    export STUB_FDO_ACTIVE="false"
    # Idle-dim stubs must never leak between cases (Stage 1).
    export C640_KBD_ENABLE_IDLE_DIM="0"
    export STUB_IDLE_DIM="true"
    export STUB_IDLE_DELAY="300"
    # Stage 2: reset returns the idle-brightness stub to its 30 default so
    # a garbled/failed value from one case cannot leak into the next.
    export STUB_IDLE_BRIGHTNESS="30"
    export STUB_IDLETIME_MS="0"
    # Stage 3 unknown TTL + the gated-timing idletime override file must
    # never leak between cases.
    export C640_KBD_IDLE_DIM_UNKNOWN_TTL_TICKS=120
    export STUB_IDLETIME_FILE=""
    rm -f "$TMP_DIR/idletime-override" 2> /dev/null || true
    export STUB_SESSION_ACTIVE="true"
    export STUB_INHIBITED_ACTIONS="0"
    export C640_KBD_FORCE_LEGACY=0
    export STUB_GSD_NOOP=0
    export STUB_UPOWER_NOOP=0
    export STUB_SYSFS_FILE="$FAKE_SYSFS"
    export STUB_ECTOOL_FAIL=0
    export STUB_ECTOOL_GET_FAIL=0
    export C640_KBD_RESUME_PROBE_MAX=0
    export C640_KBD_RESUME_ALLOW_UNKNOWN=0
    # log_warn_once now uses markers in the state dir so it also rate-limits
    # warnings emitted from subshells; clear them for a clean test case.
    rm -f "$D_STATE_DIR"/.warned.* 2> /dev/null || true
    _C640_ZERO_STREAK=0
    _C640_BLANK_COOLDOWN=0
    rm -f "$IDLE_DIM_FILE".{deferred,deferred-gen,previous,rollback,session,uncertain}
    rmdir "$IDLE_DIM_FILE".transfer.* 2> /dev/null || true
    _C640_IDLE_DIM_UNKNOWN_TICKS=0
    last_user_brightness=""
    _C640_IDLE_DIM_STATE=""
    _C640_IDLE_DIM_THRESHOLD_S=""
    _C640_IDLE_DIM_IDLETIME_MS=""
}

write_state() {
    mkdir -p "$D_STATE_DIR"
    printf '%s\n' "$1" > "$STATE_FILE"
}

# Phase 4b helpers: the hook writes these with a trailing newline and never
# deletes them; only a successful daemon adoption/restore consumes them.
# Phase C: the suspend handoff is "<token> <value> published", the resume flag
# is "<token> <epoch> <action> [<committed_value>]", and a fresh cycle-begin
# makes the fixed token's epoch current.  The 4th column is optional (legacy
# 3-column flags stay valid); when present it is the authoritative restore
# value.  A fixed token keeps the pre-existing value-focused cases unchanged
# while still exercising the strict parser / gates.
write_handoff_suspend() {
    mkdir -p "$HANDOFF_DIR"
    printf '%s %s published\n' "$C640_TEST_TOKEN" "$1" > "$HANDOFF_SUSPEND_FILE"
    printf '1763800000\n' > "$CYCLE_BEGIN_FILE"
    rm -f "$ADOPTED_CYCLE_FILE"
}

write_handoff_suspend_token() {
    mkdir -p "$HANDOFF_DIR"
    printf '%s %s published\n' "$1" "$2" > "$HANDOFF_SUSPEND_FILE"
    printf '1763800000\n' > "$CYCLE_BEGIN_FILE"
    rm -f "$ADOPTED_CYCLE_FILE"
}

# Legacy single-integer wire format: must be REJECTED by the strict parser.
# Keep a VALID cycle-begin so the only possible rejection is the parser: if the
# begin file were missing, a parser mutation accepting legacy would still fail
# on the freshness gate and the state assertions would be vacuous.
write_handoff_suspend_legacy() {
    mkdir -p "$HANDOFF_DIR"
    printf '%s\n' "$1" > "$HANDOFF_SUSPEND_FILE"
    printf '1763800000\n' > "$CYCLE_BEGIN_FILE"
    rm -f "$ADOPTED_CYCLE_FILE"
}

write_handoff_resume() {
    mkdir -p "$HANDOFF_DIR"
    printf '%s %s %s\n' "$C640_TEST_TOKEN" "$(date +%s)" "${1:-suspend}" > "$HANDOFF_RESUME_FILE"
}

# The post hook's 4-column flag.  Args: committed value, token, action.
write_handoff_resume_committed() {
    mkdir -p "$HANDOFF_DIR"
    printf '%s %s %s %s\n' "${2:-$C640_TEST_TOKEN}" "$(date +%s)" \
        "${3:-suspend}" "${1:-7}" > "$HANDOFF_RESUME_FILE"
}

write_resume_token() {
    printf '%s %s %s\n' "$1" "$(date +%s)" "${2:-suspend}" > "$HANDOFF_RESUME_FILE"
}

# Stage 6: move the just-written legacy fixtures to a token's unique paths and
# flip the pointer LAST.  This is the shape the root hook publishes in pointer
# mode; legacy cases deliberately do NOT call it.
arm_pointer() {
    local token="$1"
    mkdir -p "$HANDOFF_DIR"
    if [ -f "$HANDOFF_SUSPEND_FILE" ]; then
        command mv -f "$HANDOFF_SUSPEND_FILE" "$HANDOFF_DIR/$token.suspend"
    fi
    if [ -f "$HANDOFF_RESUME_FILE" ]; then
        command mv -f "$HANDOFF_RESUME_FILE" "$HANDOFF_DIR/$token.resume"
    fi
    printf '%s\n' "$token" > "$HANDOFF_POINTER_FILE"
}

run_fn() {
    # Function call with stderr captured; never let an internal `return 1`
    # abort the test harness.
    "$@" 2> "$DAEMON_ERR" || true
}

run_fn_rc() {
    # Same as run_fn but prints the function's rc on stdout, so failure paths
    # can be asserted without tripping `set -e` in the harness.
    local rc=0
    "$@" 2> "$DAEMON_ERR" || rc=$?
    printf '%s' "$rc"
}

set_display_power() {
    printf '%s\n' "$1" > "$STUB_DISPLAY_POWER_FILE"
    export STUB_DISPLAY_POWER="$1"
}

# --- G3: atomic-publish fault stubs -----------------------------------------
# Every stub passes through to the real binary (`command`/`builtin` bypass the
# function).  Faults are narrowly scoped to the generation temp template or
# destination, so they cannot perturb unrelated test traffic.
mktemp() {
    local tpl="${1:-}"
    case "$tpl" in
        "$D_STATE_DIR"/.c640-kbd-gen-*)
            if [ "${STUB_GEN_MKTEMP_FAIL:-0}" = "1" ]; then
                builtin printf 'mktemp-fail %s\n' "$tpl" >> "$GEN_FAULT_LOG"
                return 1
            fi
            ;;
    esac
    command mktemp "$@"
}

printf() {
    if [ "${STUB_GEN_PRINTF_FAIL:-0}" = "1" ] && [ "${1:-}" = '%s\n' ] \
        && [ "${2:-}" = "${STUB_GEN_PRINTF_FAIL_VALUE:-}" ]; then
        builtin printf 'printf-fail %s\n' "${2:-}" >> "$GEN_FAULT_LOG"
        return 1
    fi
    builtin printf "$@"
}

chmod() {
    if [ "${STUB_GEN_CHMOD_FAIL:-0}" = "1" ] && [ "${1:-}" = "600" ]; then
        builtin printf 'chmod-fail %s\n' "${2:-}" >> "$GEN_FAULT_LOG"
        return 1
    fi
    command chmod "$@"
}

mv() {
    local dest="${!#}"
    builtin printf 'mv %s\n' "$*" >> "$GEN_FAULT_LOG"
    if [ "${STUB_GEN_MV_FAIL:-0}" = "1" ] \
        && [ "$dest" = "${STUB_GEN_MV_FAIL_DEST:-$RESTORE_GEN_FILE}" ]; then
        builtin printf 'mv-fail %s\n' "$dest" >> "$GEN_FAULT_LOG"
        return 1
    fi
    # Pretend the rename succeeded without moving anything: only a real
    # readback can detect this.
    if [ "${STUB_GEN_MV_NOOP:-0}" = "1" ] \
        && [ "$dest" = "${STUB_GEN_MV_NOOP_DEST:-$RESTORE_GEN_FILE}" ]; then
        return 0
    fi
    if [ "${STUB_ROLLBACK_FAIL:-0}" = 1 ] && [ "${3:-}" = "$IDLE_DIM_FILE.previous" ]; then
        return 1
    fi
    command mv "$@" || return 1
    if [ "${STUB_DIM_CORRUPT:-0}" = 1 ] && [ "$dest" = "$IDLE_DIM_FILE" ]; then
        STUB_DIM_CORRUPT=0
        printf 'broken\n' > "$dest"
    fi
}

cp() {
    builtin printf 'cp %s\n' "$*" >> "$GEN_FAULT_LOG"
    command cp "$@"
}

rm() {
    if [ "${STUB_GEN_RM_FAIL:-0}" = "1" ]; then
        local arg
        for arg in "$@"; do
            case "$arg" in
                "$GUARD_WRITTEN_GEN_FILE" | "$SELF_WRITE_SENTINEL_FILE")
                    builtin printf 'rm-fail %s\n' "$arg" >> "$GEN_FAULT_LOG"
                    return 1
                    ;;
            esac
        done
    fi
    command rm "$@"
}

cat() {
    if [ "${STUB_GEN_CAT_LIE:-0}" = "1" ] && [ "$#" -eq 1 ] \
        && [ "$1" = "$RESTORE_GEN_FILE" ]; then
        builtin printf '%s\n' "${STUB_GEN_CAT_LIE_VALUE:-5}"
        return 0
    fi
    command cat "$@"
}

date() {
    # Whole-clock failure for the PrepareForSleep(true) fence fallback case.
    # Only +%s is failed; the command `date` used by the fixtures is untouched.
    if [ "${STUB_DATE_FAIL:-0}" = "1" ] && [ "${1:-}" = "+%s" ]; then
        builtin printf 'date: cannot obtain time\n' >&2
        return 1
    fi
    # One-shot "time jumped" injection for the guard evidence TTL: the first
    # +%s query with the marker present returns a time far in the future.
    # Claim it by an atomic rename (command mv bypasses the G3 mv fault stub):
    # two gated guards must not both pass an [ -e ] check and inject twice.
    if [ "${1:-}" = "+%s" ] && [ -n "${STUB_GEN_DATE_STALE:-}" ]; then
        _claim="${STUB_GEN_DATE_STALE}.claimed.$$"
        if command mv -- "$STUB_GEN_DATE_STALE" "$_claim" 2> /dev/null; then
            command rm -f -- "$_claim"
            builtin printf '%s\n' "$(($(command date +%s) + ${STUB_GEN_DATE_STALE_SECS:-10}))"
            return 0
        fi
    fi
    command date "$@"
}

# Finding #4 helpers.  start_gated_guard forks a guard with the controllable
# sleep stub and waits until BOTH of its subshells have entered the gate, so a
# second restore can complete while the first generation's guards are pending.
# Both delays are recorded in $GUARD_STARTED for an assertion that the gate
# really armed.  Do NOT call this in a command substitution: the background
# job must be a child of the main test shell so release_guards' `wait` sees it.
start_gated_guard() {
    local fn="$1" n=0
    shift
    : > "$STUB_SLEEP_STARTED"
    rm -f "$STUB_SLEEP_RELEASE"
    export STUB_SLEEP_MODE=gate
    # The wrapper's own `wait` makes it exit only after BOTH guard subshells
    # finish, so release_guards' `wait` cannot return before their logs land.
    (
        "$fn" "$@" 2> "$GUARD_ERR"
        wait
    ) &
    while [ "$(sort -u "$STUB_SLEEP_STARTED" 2> /dev/null | wc -l)" -lt "$GUARD_GATE_MIN" ] && [ "$n" -lt 400 ]; do
        # /bin/sleep, NOT the stub: the stub is deliberately blocked here.
        /bin/sleep 0.02
        n=$((n + 1))
    done
    GUARD_STARTED="$(sort -u "$STUB_SLEEP_STARTED" 2> /dev/null | tr '\n' ',' || true)"
}

release_guards() {
    : > "$STUB_SLEEP_RELEASE"
    # Let both guards finish their lock/verify/probe work before asserting.
    /bin/sleep 0.4
    wait 2> /dev/null || true
    export STUB_SLEEP_MODE=fast
}

wait_for_file() {
    local target="$1" n=0
    while [ ! -e "$target" ] && [ "$n" -lt 300 ]; do
        /bin/sleep 0.02
        n=$((n + 1))
    done
    [ -e "$target" ]
}

wait_for_line() {
    local target="$1" line="$2" n=0
    while ! grep -Fqx "$line" "$target" 2> /dev/null && [ "$n" -lt 300 ]; do
        /bin/sleep 0.02
        n=$((n + 1))
    done
    grep -Fqx "$line" "$target" 2> /dev/null
}

wait_for_absent() {
    local target="$1" n=0
    while [ -e "$target" ] && [ "$n" -lt 300 ]; do
        /bin/sleep 0.02
        n=$((n + 1))
    done
    [ ! -e "$target" ]
}

wait_for_file_content() {
    local target="$1" expected="$2" n=0 actual
    while [ "$n" -lt 300 ]; do
        actual="$(/bin/cat "$target" 2> /dev/null || echo '')"
        [ "$actual" = "$expected" ] && return 0
        /bin/sleep 0.02
        n=$((n + 1))
    done
    return 1
}

# Start monitor_login1 with a dbus-monitor stub that HOLDS the signal.  The
# harness can then publish the hook's pre/post commit files before releasing
# true; with `armed` set it also emits false after a second gate.  Sets
# $LOGIN1_PID for the caller to `wait` after releasing both gates.
start_gated_login1() {
    local with_false="${1:-0}"
    rm -f "$STUB_DBUS_STARTED" "$STUB_DBUS_RELEASE" "$STUB_DBUS_RELEASE_FALSE"
    if [ "$with_false" = "1" ]; then
        : > "$STUB_DBUS_RELEASE_FALSE.armed"
    else
        rm -f "$STUB_DBUS_RELEASE_FALSE.armed"
    fi
    cat > "$STUB_DIR/dbus-monitor" << 'STUB'
#!/bin/sh
: > "${STUB_DBUS_STARTED:-/nonexistent}"
printf 'signal 6 sender=:1.0 -> destination=:1.1 path=/org/freedesktop/login1\n'
while [ ! -e "${STUB_DBUS_RELEASE:-/nonexistent}" ]; do
    /bin/sleep 0.02
done
printf '   boolean true\n'
if [ -e "${STUB_DBUS_RELEASE_FALSE:-/nonexistent}.armed" ]; then
    while [ ! -e "${STUB_DBUS_RELEASE_FALSE:-/nonexistent}" ]; do
        /bin/sleep 0.02
    done
    printf 'signal 6 sender=:1.0 -> destination=:1.1 path=/org/freedesktop/login1\n'
    printf '   boolean false\n'
fi
STUB
    chmod +x "$STUB_DIR/dbus-monitor"
    : > "$DAEMON_ERR"
    : > "$SET_LOG"
    run_fn monitor_login1 &
    LOGIN1_PID=$!
    if ! wait_for_file "$STUB_DBUS_STARTED"; then
        bad "test harness: gated dbus-monitor did not start"
    fi
}

# Same stub but emits only PrepareForSleep(false), gated.  Used by the local
# state fallback cases where no true/commit ever happened.
start_gated_login1_false() {
    rm -f "$STUB_DBUS_STARTED" "$STUB_DBUS_RELEASE"
    cat > "$STUB_DIR/dbus-monitor" << 'STUB'
#!/bin/sh
: > "${STUB_DBUS_STARTED:-/nonexistent}"
printf 'signal 6 sender=:1.0 -> destination=:1.1 path=/org/freedesktop/login1\n'
while [ ! -e "${STUB_DBUS_RELEASE:-/nonexistent}" ]; do
    /bin/sleep 0.02
done
printf '   boolean false\n'
STUB
    chmod +x "$STUB_DIR/dbus-monitor"
    : > "$DAEMON_ERR"
    : > "$SET_LOG"
    run_fn monitor_login1 &
    LOGIN1_PID=$!
    if ! wait_for_file "$STUB_DBUS_STARTED"; then
        bad "test harness: gated dbus-monitor (false) did not start"
    fi
}

finish_gated_login1() {
    : > "$STUB_DBUS_RELEASE"
    if [ -e "$STUB_DBUS_RELEASE_FALSE.armed" ]; then
        : > "$STUB_DBUS_RELEASE_FALSE"
    fi
    wait "$LOGIN1_PID" 2> /dev/null || true
}

# One-shot non-gated false signal for cases that do not need an interleaving.
run_false_signal() {
    cat > "$STUB_DIR/dbus-monitor" << 'STUB'
#!/bin/sh
printf 'signal 6 sender=:1.0 -> destination=:1.1 path=/org/freedesktop/login1\n'
printf '   boolean false\n'
STUB
    chmod +x "$STUB_DIR/dbus-monitor"
    : > "$DAEMON_ERR"
    : > "$SET_LOG"
    run_fn monitor_login1
}

# Hold the daemon's WRITE_LOCK (fd 209) from a separate process.  Used to park
# a retry between staging PENDING and acquiring the write lock: the exact
# window in which a newer generation can appear.
hold_write_lock() {
    rm -f "$STUB_WLOCK_HELD" "$STUB_WLOCK_RELEASE"
    (
        exec 209> "$WRITE_LOCK_FILE"
        flock -n 209 || exit 1
        : > "$STUB_WLOCK_HELD"
        while [ ! -e "$STUB_WLOCK_RELEASE" ]; do
            /bin/sleep 0.02
        done
        flock -u 209 2> /dev/null || true
        exec 209>&-
    ) &
    if ! wait_for_file "$STUB_WLOCK_HELD"; then
        bad "test harness: WRITE_LOCK holder failed to start"
    fi
}

release_write_lock_holder() {
    : > "$STUB_WLOCK_RELEASE"
    # Also retires the retry subshell that was blocked on fd 209.
    wait 2> /dev/null || true
}

# Hold RESUME_LOCK (fd 206) from another process.  handle_resume() must then
# defer with zero writes; an unblank that bypasses it writes anyway.
hold_resume_lock() {
    rm -f "$STUB_RESUME_HELD" "$STUB_RESUME_RELEASE"
    (
        exec 206> "$RESUME_LOCK"
        flock -n 206 || exit 1
        : > "$STUB_RESUME_HELD"
        while [ ! -e "$STUB_RESUME_RELEASE" ]; do
            /bin/sleep 0.02
        done
        flock -u 206 2> /dev/null || true
        exec 206>&-
    ) &
    if ! wait_for_file "$STUB_RESUME_HELD"; then
        bad "test harness: RESUME_LOCK holder failed to start"
    fi
}

release_resume_lock_holder() {
    : > "$STUB_RESUME_RELEASE"
    wait 2> /dev/null || true
}

# --- tests -----------------------------------------------------------------

# 1. get_brightness reads UPower over gdbus when sysfs is absent.
reset_case
rm -f "$FAKE_SYSFS"
val="$(get_brightness 2> "$DAEMON_ERR" || true)"
assert_eq "get_brightness reads the UPower raw value" "42" "$val"
if grep -q 'GetBrightness' "$GDBUS_LOG"; then
    ok "get_brightness queried UPower GetBrightness over gdbus"
else
    bad "get_brightness did not query UPower (gdbus log: $(cat "$GDBUS_LOG"))"
fi

# 2. set_brightness performs exactly one gsd-power Properties.Set (single writer).
reset_case
run_fn set_brightness 30
set_count="$(grep -c 'Properties.Set' "$SET_LOG" || true)"
assert_eq "set_brightness writes exactly one Properties.Set" "1" "$set_count"
if grep -q 'org.gnome.SettingsDaemon.Power' "$SET_LOG"; then
    ok "the single Properties.Set targets gsd-power"
else
    bad "Properties.Set did not target gsd-power: $(cat "$SET_LOG")"
fi
assert_file "gsd-power property write reaches the UPower raw value" "$RAW_FILE" "30"

# 3. gsd-power unavailable -> UPower fallback plus a WARN on stderr.
reset_case
export STUB_GSD_FAIL=1
run_fn set_brightness 31
export STUB_GSD_FAIL=0
if grep -q 'UPower.SetBrightness' "$SET_LOG"; then
    ok "fallback writes the UPower property directly"
else
    bad "no UPower SetBrightness after gsd-power failed: $(cat "$SET_LOG")"
fi
if grep -qiE 'warn|fallback|degrad' "$DAEMON_ERR"; then
    ok "fallback emits a WARN on stderr"
else
    bad "fallback did not log a WARN (stderr: $(cat "$DAEMON_ERR"))"
fi

# 4. C640_KBD_FORCE_LEGACY=1 bypasses D-Bus and writes sysfs directly.
reset_case
export C640_KBD_FORCE_LEGACY=1
run_fn set_brightness 33
export C640_KBD_FORCE_LEGACY=0
set_count="$(grep -c . "$SET_LOG" || true)"
assert_eq "forced legacy mode makes no D-Bus write" "0" "$set_count"
if grep -q 'introspect' "$GDBUS_LOG"; then
    bad "forced legacy mode must not probe D-Bus: $(cat "$GDBUS_LOG")"
else
    ok "forced legacy mode performs no D-Bus introspection (early return preserved)"
fi
assert_file "forced legacy mode writes sysfs" "$FAKE_SYSFS" "33"

# 5. save_state stores 0 as a valid value (not "no saved state").
export STUB_KBD_RAW=0
reset_case
printf '0\n' > "$FAKE_SYSFS"
run_fn save_state
assert_file "save_state stores 0" "$STATE_FILE" "0"

# 6. restore_state overrides a non-zero current value when state exists.
reset_case
write_state 7
printf '9\n' > "$FAKE_SYSFS"
run_fn restore_state
assert_file "restore overrides non-zero current with saved value" "$RAW_FILE" "7"
if [ -f "$STATE_FILE" ]; then
    bad "restore did not consume the state file"
else
    ok "restore consumed the state file"
fi

# 7. ScreenSaver still active -> defer and keep state; inactive -> restore.
reset_case
write_state 7
export STUB_GNOME_ACTIVE=true
run_fn restore_state
export STUB_GNOME_ACTIVE=false
assert_file "ScreenSaver active: raw brightness stays unchanged" "$RAW_FILE" "42"
assert_file "ScreenSaver active: state retained" "$STATE_FILE" "7"
run_fn restore_state
assert_file "ScreenSaver inactive: restore proceeds" "$RAW_FILE" "7"
if [ -f "$STATE_FILE" ]; then
    bad "ScreenSaver inactive: state file was not consumed"
else
    ok "ScreenSaver inactive: state file consumed"
fi

# 8. log() output must reach stderr (not swallowed by `2> /dev/null`).
reset_case
printf '5\n' > "$FAKE_SYSFS"
run_fn save_state
if grep -q 'saved brightness' "$DAEMON_ERR"; then
    ok "save_state log line is visible on stderr"
else
    bad "save_state log was swallowed (stderr: $(cat "$DAEMON_ERR"))"
fi

# 9. Two consecutive on-screen zeros (with gsd pct also 0) mean the user
#    deliberately switched the light off; a single zero is only a transient.
reset_case
export STUB_KBD_RAW=0
reset_case
printf '0\n' > "$FAKE_SYSFS"
printf '0\n' > "$PCT_FILE"
sample_brightness_once
assert_absent "single on-screen 0 is not recorded as user intent" "$LAST_USER_FILE"
sample_brightness_once
assert_file "two consecutive on-screen zeros record 0 in last-user" "$LAST_USER_FILE" "0"
assert_eq "in-process last_user_brightness is 0 after manual off" "0" "$last_user_brightness"
run_fn save_state
assert_file "save_state keeps the manual 0" "$STATE_FILE" "0"
run_fn restore_state
assert_file "unblank after manual 0 leaves the light off" "$RAW_FILE" "0"
assert_absent "manual 0: restore consumes state after writing 0" "$STATE_FILE"

# 10. A zero while gsd still reports a non-zero percentage is a transient,
#     not user intent, even if seen twice.
reset_case
export STUB_KBD_RAW=0
reset_case
printf '0\n' > "$FAKE_SYSFS"
printf '60\n' > "$PCT_FILE"
sample_brightness_once
sample_brightness_once
assert_absent "zeros with non-zero gsd pct are transient" "$LAST_USER_FILE"
export STUB_KBD_RAW=42

# 11. gsd-power short-circuit: the cache is already at target, so only the
#     hardware (UPower) needs forcing; the property is not pointlessly reset.
reset_case
printf '30\n' > "$PCT_FILE"
printf '42\n' > "$RAW_FILE"
export STUB_GSD_NOOP=1
run_fn set_brightness 30
export STUB_GSD_NOOP=0
set_count="$(grep -c 'Properties.Set' "$SET_LOG" || true)"
assert_eq "short-circuit makes exactly one Properties.Set" "1" "$set_count"
assert_file "short-circuit forces hardware via UPower" "$RAW_FILE" "30"
if grep -q 'gsd cache already at pct' "$DAEMON_ERR"; then
    ok "short-circuit warning states the cache is already at target"
else
    bad "short-circuit warning missing/inaccurate: $(cat "$DAEMON_ERR")"
fi

# 12. restore_state releases the state lock before the D-Bus write, so a
#     blank arriving mid-restore can still save_state() its new value.
reset_case
write_state 7
_orig_set_brightness="$(declare -f set_brightness)"
declare -f set_brightness | sed '1s/^set_brightness ()/real_set_brightness ()/' > "$TMP_DIR/real_set_brightness.def"
# shellcheck disable=SC1090
source "$TMP_DIR/real_set_brightness.def"
set_brightness() {
    # Simulate a blank during the (slow) restore write: a new user value must
    # be captured by save_state even though restore started first.
    printf '5\n' > "$LAST_USER_FILE"
    save_state
    real_set_brightness "$@"
}
run_fn restore_state
eval "$_orig_set_brightness"
assert_file "blank during restore still saves the new state" "$STATE_FILE" "5"
assert_file "restore still wrote the saved brightness" "$RAW_FILE" "7"

# 13. A stale LAST_USER_FILE from a previous daemon run is re-seeded from the
#     brightness the user currently sees.
reset_case
printf '55\n' > "$RAW_FILE"
printf '55\n' > "$FAKE_SYSFS"
printf '3\n' > "$LAST_USER_FILE"
run_fn seed_last_user_from_current
assert_file "startup re-seeds last-user from current brightness" "$LAST_USER_FILE" "55"

# 14. Backend recovery in the SAME process: a gsd-power name that was absent
#     at startup must be re-probed on a later call, not cached as dead forever.
#     Phase 1: gsd unavailable -> UPower direct writer.
reset_case
export STUB_GSD_FAIL=1
run_fn set_brightness 30
export STUB_GSD_FAIL=0
set_count="$(grep -c 'Properties.Set' "$SET_LOG" || true)"
assert_eq "gsd-absent phase makes no Properties.Set" "0" "$set_count"
if grep -q 'UPower.SetBrightness' "$SET_LOG"; then
    ok "gsd-absent phase falls back to a direct UPower write"
else
    bad "gsd-absent phase did not write UPower directly: $(cat "$SET_LOG")"
fi
assert_eq "gsd-absent phase caches HAVE_GSD_KBD=0" "0" "$HAVE_GSD_KBD"
if grep -qiE 'warn|fallback|degrad' "$DAEMON_ERR"; then
    ok "gsd-absent phase emits a WARN on stderr"
else
    bad "gsd-absent phase did not log a WARN (stderr: $(cat "$DAEMON_ERR"))"
fi

# Phase 2: same process, HAVE_* deliberately NOT cleared, gsd back on D-Bus.
: > "$SET_LOG"
run_fn set_brightness 40
set_count="$(grep -c 'Properties.Set' "$SET_LOG" || true)"
assert_eq "recovered phase writes exactly one Properties.Set" "1" "$set_count"
direct_count="$(grep -c 'UPower.SetBrightness' "$SET_LOG" || true)"
assert_eq "recovered phase makes no direct UPower write" "0" "$direct_count"
assert_file "recovered phase reaches the LED via gsd-power" "$RAW_FILE" "40"
assert_eq "recovered phase caches HAVE_GSD_KBD=1" "1" "$HAVE_GSD_KBD"
probes="$(grep -c 'introspect.*SettingsDaemon.Power' "$GDBUS_LOG" || true)"
assert_eq "gsd was introspected once per set_brightness call" "2" "$probes"
if grep -q 'RECOVERED' "$DAEMON_ERR"; then
    ok "recovery is logged as a transition to single writer"
else
    bad "recovery transition not logged (stderr: $(cat "$DAEMON_ERR"))"
fi

# 15. A backend that was available, failed at runtime, then comes back must
#     return to the single-writer path within one long-lived process.
reset_case
run_fn set_brightness 20
assert_eq "backend starts available" "1" "$HAVE_GSD_KBD"
assert_file "initial write uses gsd-power" "$RAW_FILE" "20"

export STUB_GSD_FAIL=1
run_fn set_brightness 21
export STUB_GSD_FAIL=0
assert_eq "runtime gsd failure invalidates the cached 1" "0" "$HAVE_GSD_KBD"
assert_file "runtime failure falls back to direct UPower" "$RAW_FILE" "21"
if grep -q 'UPower.SetBrightness' "$SET_LOG"; then
    ok "runtime failure writes UPower directly"
else
    bad "runtime failure did not write UPower directly: $(cat "$SET_LOG")"
fi

: > "$SET_LOG"
run_fn set_brightness 22
set_count="$(grep -c 'Properties.Set' "$SET_LOG" || true)"
assert_eq "runtime recovery restores exactly one Properties.Set" "1" "$set_count"
assert_eq "runtime recovery re-caches HAVE_GSD_KBD=1" "1" "$HAVE_GSD_KBD"
assert_file "runtime recovery reaches the LED via gsd-power" "$RAW_FILE" "22"

# set_brightness rc contract: a non-numeric input is a failure, and a write
# with no readback path at all is reported as "no verifier" (rc 2) so callers
# can accept it as authoritative.
reset_case
rc="$(run_fn_rc set_brightness not-a-number)"
assert_eq "set_brightness rejects non-numeric input with rc 1" "1" "$rc"
reset_case
rm -f "$FAKE_SYSFS"
export C640_KBD_FORCE_LEGACY=1
rc="$(run_fn_rc verify_brightness 7)"
assert_eq "verify_brightness reports no readback path as rc 2" "2" "$rc"

# V1. verify_brightness: sysfs (physical LED) is authoritative over the
# UPower cache.  A UPower hit must not mask a differing sysfs value.
reset_case
printf '0\n' > "$RAW_FILE"
printf '50\n' > "$FAKE_SYSFS"
rc="$(run_fn_rc verify_brightness 0)"
assert_eq "V1: UPower==want but sysfs!=want gives rc 1" "1" "$rc"
assert_log_matches "V1: source disagreement emits verify mismatch WARN" "$DAEMON_ERR" 'mismatch: sysfs=50 upower=0 want=0'
reset_case
printf '0\n' > "$PCT_FILE"
printf '0\n' > "$RAW_FILE"
printf '0\n' > "$FAKE_SYSFS"
rc="$(run_fn_rc verify_brightness 0)"
assert_eq "V1: all sources at want gives rc 0" "0" "$rc"
reset_case
printf '99\n' > "$RAW_FILE"
printf '0\n' > "$FAKE_SYSFS"
rc="$(run_fn_rc verify_brightness 0)"
assert_eq "V1: sysfs==want but UPower!=want gives rc 1" "1" "$rc"
assert_log_matches "V1: sysfs/UPower disagreement emits verify mismatch WARN" "$DAEMON_ERR" 'mismatch: sysfs=0 upower=99 want=0'
reset_case
rm -f "$FAKE_SYSFS"
printf '0\n' > "$RAW_FILE"
rc="$(run_fn_rc verify_brightness 0)"
assert_eq "V1: no sysfs, UPower==want gives rc 0 (degraded path)" "0" "$rc"
printf '42\n' > "$RAW_FILE"
rc="$(run_fn_rc verify_brightness 0)"
assert_eq "V1: no sysfs, UPower!=want gives rc 1 (degraded path)" "1" "$rc"
reset_case
rm -f "$FAKE_SYSFS"
: > "$RAW_FILE"
rc="$(run_fn_rc verify_brightness 0)"
assert_eq "V1: no sysfs and empty UPower read gives rc 2" "2" "$rc"
reset_case
printf '7\n' > "$FAKE_SYSFS"
: > "$RAW_FILE"
rc="$(run_fn_rc verify_brightness 7)"
assert_eq "V1: sysfs==want with empty UPower read gives rc 0" "0" "$rc"
printf '8\n' > "$FAKE_SYSFS"
rc="$(run_fn_rc verify_brightness 7)"
assert_eq "V1: sysfs!=want with empty UPower read gives rc 1" "1" "$rc"
reset_case
printf '50\n' > "$RAW_FILE"
printf '50\n' > "$FAKE_SYSFS"
rc="$(run_fn_rc verify_brightness 0)"
assert_eq "V1: unanimous sysfs/UPower != want gives rc 1" "1" "$rc"
if grep -q 'verify_brightness mismatch' "$DAEMON_ERR"; then
    bad "V1: unanimous != want emits no verify-mismatch WARN (stderr: $(cat "$DAEMON_ERR"))"
else
    ok "V1: unanimous != want emits no verify-mismatch WARN"
fi
reset_case
export C640_KBD_FORCE_LEGACY=1
printf '99\n' > "$RAW_FILE"
printf '7\n' > "$FAKE_SYSFS"
rc="$(run_fn_rc verify_brightness 7)"
assert_eq "V1: FORCE_LEGACY sysfs==want gives rc 0 (UPower not consulted)" "0" "$rc"

# V2. Integration: gsd and UPower caches already at target 0 while the
# physical LED (sysfs=50) is not.  The old any-hit verify accepted the gsd
# short-circuit silently; the new verify must force the repair write, and
# the stub chain (gsd->UPower->LED sync, except the NOOP short-circuit)
# must land sysfs at 0 with exactly one UPower repair.
reset_case
printf '0\n' > "$PCT_FILE"
printf '0\n' > "$RAW_FILE"
printf '50\n' > "$FAKE_SYSFS"
export STUB_GSD_NOOP=1
rc="$(run_fn_rc set_brightness 0)"
export STUB_GSD_NOOP=0
assert_eq "V2: gsd cache-at-target with sysfs stale still succeeds via repair" "0" "$rc"
assert_file "V2: fake sysfs really written to target" "$FAKE_SYSFS" "0"
assert_eq "V2: exactly one Properties.Set" "1" "$(grep -c 'Properties.Set' "$SET_LOG" || true)"
assert_eq "V2: exactly one UPower.SetBrightness (the repair)" "1" "$(grep -c 'UPower.SetBrightness' "$SET_LOG" || true)"
assert_log_matches "V2: verify mismatch WARN carries sysfs/upower/want" "$DAEMON_ERR" 'mismatch: sysfs=50 upower=0 want=0'
assert_log_matches "V2: caller readback-mismatch WARN is logged" "$DAEMON_ERR" 'brightness readback mismatch'

# V2 variant: UPower repair reports success but only updates its cache
# (STUB_UPOWER_NOOP=1).  Verify must reject the repair too, use the direct
# UPower writer once more, and finally land sysfs via the legacy path.
reset_case
printf '0\n' > "$PCT_FILE"
printf '0\n' > "$RAW_FILE"
printf '50\n' > "$FAKE_SYSFS"
export STUB_GSD_NOOP=1 STUB_UPOWER_NOOP=1
rc="$(run_fn_rc set_brightness 0)"
export STUB_GSD_NOOP=0 STUB_UPOWER_NOOP=0
assert_eq "V2 variant: cache-only UPower writes still succeed via legacy" "0" "$rc"
assert_file "V2 variant: legacy fallback wrote sysfs to target" "$FAKE_SYSFS" "0"
assert_eq "V2 variant: exactly one Properties.Set" "1" "$(grep -c 'Properties.Set' "$SET_LOG" || true)"
assert_eq "V2 variant: UPower.SetBrightness twice (repair + direct)" "2" "$(grep -c 'UPower.SetBrightness' "$SET_LOG" || true)"
assert_log_matches "V2 variant: direct-write readback mismatch falls through to legacy" "$DAEMON_ERR" 'readback mismatch; trying legacy fallback'

# V3. Dual-source disagreement (sysfs vs UPower); gsd pct does not
# participate in the verify assertion.  Verify (sysfs + UPower) must fail
# and warn about the mismatch.  The PCT_FILE value below is only a
# contrast value: verify_brightness does not read gsd pct.
reset_case
printf '20\n' > "$PCT_FILE"
printf '30\n' > "$RAW_FILE"
printf '50\n' > "$FAKE_SYSFS"
rc="$(run_fn_rc verify_brightness 0)"
assert_eq "V3: sysfs/UPower disagreeing with each other and want gives rc 1" "1" "$rc"
assert_log_matches "V3: sysfs/UPower disagreement emits verify mismatch WARN" "$DAEMON_ERR" 'mismatch: sysfs=50 upower=30 want=0'

# (a) A saved 0 is a real value: the restore must write it instead of
#     discarding it, otherwise a non-zero residual brightness survives.
reset_case
write_state 0
printf '30\n' > "$RAW_FILE"
printf '30\n' > "$PCT_FILE"
rc="$(run_fn_rc restore_state)"
assert_eq "saved 0: restore returns 0" "0" "$rc"
assert_file "saved 0: LED is written off" "$RAW_FILE" "0"
assert_absent "saved 0: state consumed after verified write" "$STATE_FILE"
assert_absent "saved 0: pending consumed after verified write" "$RESTORE_PENDING_FILE"
if grep -q 'Properties.Set' "$SET_LOG"; then
    ok "saved 0: restore performs a real writer call"
else
    bad "saved 0: no writer call in SET_LOG: $(cat "$SET_LOG")"
fi

# (a2) The same valid 0 is deferred while the screen is still active.
reset_case
write_state 0
printf '30\n' > "$RAW_FILE"
export STUB_GNOME_ACTIVE=true
rc="$(run_fn_rc restore_state)"
export STUB_GNOME_ACTIVE=false
assert_eq "deferred saved 0: initial restore returns 2 (DEFER)" "2" "$rc"
assert_file "deferred saved 0: LED stays at 30 while ScreenSaver active" "$RAW_FILE" "30"
assert_file "deferred saved 0: state retained while deferred" "$STATE_FILE" "0"
rc="$(run_fn_rc restore_state)"
assert_eq "deferred saved 0: later restore returns 0" "0" "$rc"
assert_file "deferred saved 0: LED written off after unlock" "$RAW_FILE" "0"
assert_absent "deferred saved 0: state consumed after unlock" "$STATE_FILE"
assert_absent "deferred saved 0: pending consumed after unlock" "$RESTORE_PENDING_FILE"

# (c) Every writer fails: the restore must report failure and keep the state.
reset_case
write_state 7
export STUB_GSD_FAIL=1 STUB_UPOWER_FAIL=1 STUB_ECTOOL_FAIL=1
rm -f "$FAKE_SYSFS"
rc="$(run_fn_rc restore_state)"
if [ "$rc" -ne 0 ]; then
    ok "all writers fail: restore returns non-zero (rc=$rc)"
else
    bad "all writers fail: restore incorrectly returned 0"
fi
assert_file "all writers fail: state value preserved" "$STATE_FILE" "7"
assert_absent "all writers fail: pending rolled back" "$RESTORE_PENDING_FILE"
if grep -q 'restore failed' "$DAEMON_ERR"; then
    ok "all writers fail: logs 'restore failed'"
else
    bad "all writers fail: no 'restore failed' log (stderr: $(cat "$DAEMON_ERR"))"
fi

# (c2) gsd-power reports success but never touches the hardware ("fake
#      success"); a readback mismatch must NOT consume the saved state.
reset_case
write_state 7
export STUB_GSD_NOOP=1 STUB_UPOWER_FAIL=1 STUB_ECTOOL_FAIL=1
rm -f "$FAKE_SYSFS"
rc="$(run_fn_rc restore_state)"
if grep -q 'Properties.Set' "$SET_LOG"; then
    ok "gsd fake success: Properties.Set was accepted"
else
    bad "gsd fake success: no Properties.Set in SET_LOG: $(cat "$SET_LOG")"
fi
assert_file "gsd fake success: UPower raw stayed stale" "$RAW_FILE" "42"
if [ "$rc" -ne 0 ]; then
    ok "gsd fake success: restore returns non-zero (rc=$rc)"
else
    bad "gsd fake success: gsd's Set rc=0 was mistaken for a completed restore"
fi
assert_file "gsd fake success: state value preserved" "$STATE_FILE" "7"
assert_absent "gsd fake success: pending rolled back" "$RESTORE_PENDING_FILE"

# (d) A verified write consumes both the staged and the live state file.
reset_case
write_state 7
printf '9\n' > "$FAKE_SYSFS"
rc="$(run_fn_rc restore_state)"
assert_eq "write success: restore returns 0" "0" "$rc"
assert_file "write success: UPower raw reaches the saved value" "$RAW_FILE" "7"
assert_absent "write success: state consumed" "$STATE_FILE"
assert_absent "write success: pending consumed" "$RESTORE_PENDING_FILE"

# (f) A failed restore leaves the state for a later, successful retry.
reset_case
write_state 7
export STUB_GSD_FAIL=1 STUB_UPOWER_FAIL=1 STUB_ECTOOL_FAIL=1
rm -f "$FAKE_SYSFS"
rc="$(run_fn_rc restore_state)"
if [ "$rc" -ne 0 ]; then
    ok "retry scenario: first attempt fails (rc=$rc)"
else
    bad "retry scenario: first attempt unexpectedly succeeded"
fi
assert_file "retry scenario: state kept after failure" "$STATE_FILE" "7"
export STUB_GSD_FAIL=0 STUB_UPOWER_FAIL=0 STUB_ECTOOL_FAIL=0
printf '99\n' > "$FAKE_SYSFS"
rc="$(run_fn_rc restore_state)"
assert_eq "retry scenario: second attempt returns 0" "0" "$rc"
assert_file "retry scenario: second attempt reaches the LED" "$RAW_FILE" "7"
assert_absent "retry scenario: state consumed after success" "$STATE_FILE"
assert_absent "retry scenario: pending consumed after success" "$RESTORE_PENDING_FILE"

# (g) The CLI --test-unblank entry point must propagate the restore failure
#     (run in a child process so `exit 1` cannot kill the test harness).
reset_case
write_state 7
cli_rc=0
# Pin idle-dim off explicitly: the stage-5b default is on (1), so this
# child must never depend on the daemon default (or the inherited export).
cli_out="$(
    XDG_RUNTIME_DIR="$D_STATE_DIR" \
        C640_KBD_SYSFS_BRIGHTNESS="$TMP_DIR/no-sysfs-brightness" \
        C640_KBD_SYSFS_MAX="$FAKE_MAX" \
        C640_KBD_FORCE_LEGACY=0 \
        C640_KBD_ENABLE_IDLE_DIM=0 \
        STUB_GSD_FAIL=1 STUB_UPOWER_FAIL=1 STUB_ECTOOL_FAIL=1 STUB_GSD_NOOP=0 \
        STUB_GDBUS_LOG="$GDBUS_LOG" STUB_SET_LOG="$SET_LOG" \
        STUB_ECTOOL_LOG="$TMP_DIR/ectool.log" STUB_FLOCK_DIR="$FLOCK_DIR" \
        STUB_RAW_FILE="$RAW_FILE" STUB_PCT_FILE="$PCT_FILE" \
        STUB_SYSFS_FILE='' \
        STUB_KBD_RAW=42 STUB_GNOME_ACTIVE=false STUB_FDO_ACTIVE=false \
        "$DAEMON" --test-unblank 2> "$DAEMON_ERR"
)" || cli_rc=$?
if [ "$cli_rc" -ne 0 ]; then
    ok "CLI --test-unblank propagates restore failure (rc=$cli_rc)"
else
    bad "CLI --test-unblank returned 0 despite a failed restore: $cli_out"
fi
assert_file "CLI --test-unblank failure: state preserved" "$STATE_FILE" "7"
assert_absent "CLI --test-unblank failure: pending rolled back" "$RESTORE_PENDING_FILE"
if grep -q 'restore failed' "$DAEMON_ERR"; then
    ok "CLI --test-unblank failure: logs 'restore failed'"
else
    bad "CLI --test-unblank failure: no 'restore failed' log (stderr: $(cat "$DAEMON_ERR"))"
fi

# 16. recover_pending_state may only run at daemon startup, never from
#     restore_state (it would mv a value another restore is mid-write on).
reset_case
write_state 7
_orig_recover="$(declare -f recover_pending_state)"
recover_pending_state() {
    printf 'called\n' >> "$RECOVER_LOG"
}
run_fn restore_state
eval "$_orig_recover"
assert_eq "restore_state never calls recover_pending_state" "0" "$(grep -c . "$RECOVER_LOG" || true)"
assert_file "restore_state (no recover) still wrote the saved value" "$RAW_FILE" "7"
assert_absent "restore_state (no recover) still consumed the state" "$STATE_FILE"

# 17. A second restore_state entering during A's slow write must not steal or
#     delete A's staged PENDING value.  This is the concrete race that used to
#     lose state permanently; the nested call is a real restore_state(), not a
#     text/source comparison.
reset_case
write_state 7
_orig_set_brightness_17="$(declare -f set_brightness)"
declare -f set_brightness | sed '1s/^set_brightness ()/real_set_brightness_17 ()/' > "$TMP_DIR/real_set_brightness_17.def"
# shellcheck disable=SC1090
source "$TMP_DIR/real_set_brightness_17.def"
nested_done_17=0
staged_stolen_17=0
set_brightness() {
    if [ "$nested_done_17" -eq 0 ]; then
        nested_done_17=1
        # A has staged PENDING and released STATE_LOCK for the write.
        local staged_before state_before staged_after state_after
        staged_before="$(cat "$RESTORE_PENDING_FILE" 2> /dev/null || echo '<missing>')"
        state_before="$(cat "$STATE_FILE" 2> /dev/null || echo '<missing>')"
        run_fn restore_state
        staged_after="$(cat "$RESTORE_PENDING_FILE" 2> /dev/null || echo '<missing>')"
        state_after="$(cat "$STATE_FILE" 2> /dev/null || echo '<missing>')"
        if [ "$staged_after" != "$staged_before" ] || [ "$state_after" != "$state_before" ]; then
            staged_stolen_17=1
        fi
    fi
    real_set_brightness_17 "$@"
}
run_fn restore_state
eval "$_orig_set_brightness_17"
assert_eq "concurrent restore leaves the staged PENDING untouched" "0" "$staged_stolen_17"
assert_file "concurrent restore writes the saved brightness" "$RAW_FILE" "7"
assert_absent "concurrent restore consumes state" "$STATE_FILE"
assert_absent "concurrent restore consumes pending" "$RESTORE_PENDING_FILE"

# 18. A transient state-lock failure in finalize_restore must NOT orphan
#     PENDING.  The old `flock -n 203` returned 1 on contention while PENDING
#     held the only copy of the saved value (STATE_FILE was already staged
#     away); the "another restore is in progress" guard then blocked every
#     later restore_state/cleanup until a daemon restart.
reset_case
write_state 7
printf '9\n' > "$RAW_FILE"
export STUB_FLOCK_FAIL_FD=203 STUB_FLOCK_FAIL_COUNT=1
rc="$(run_fn_rc restore_state)"
unset STUB_FLOCK_FAIL_FD STUB_FLOCK_FAIL_COUNT
assert_eq "finalize flock failure: restore still returns 0" "0" "$rc"
assert_file "finalize flock failure: brightness still written" "$RAW_FILE" "7"
assert_absent "finalize flock failure: PENDING consumed" "$RESTORE_PENDING_FILE"
assert_absent "finalize flock failure: STATE consumed" "$STATE_FILE"
if grep -q 'resolving PENDING without the lock' "$DAEMON_ERR"; then
    ok "finalize flock failure: degraded path logged"
else
    bad "finalize flock failure: no degraded-path log (stderr: $(cat "$DAEMON_ERR"))"
fi
# A later unblank with a fresh state must still be able to restore, i.e. must
# not be skipped by the stale-PENDING guard.
write_state 8
rc="$(run_fn_rc restore_state)"
assert_eq "finalize flock failure: later restore returns 0" "0" "$rc"
assert_file "finalize flock failure: later restore writes its value" "$RAW_FILE" "8"
assert_absent "finalize flock failure: later restore consumes PENDING" "$RESTORE_PENDING_FILE"
if grep -q 'another restore is in progress' "$DAEMON_ERR"; then
    bad "finalize flock failure: stale-PENDING guard blocked the later restore"
else
    ok "finalize flock failure: stale-PENDING guard not tripped"
fi

# 19. Same transient finalize failure on a FAILED write: PENDING must be
#     rolled back to STATE_FILE instead of being orphaned, so a later
#     unblank can still retry the write.
reset_case
write_state 7
export STUB_GSD_FAIL=1 STUB_UPOWER_FAIL=1 STUB_ECTOOL_FAIL=1
rm -f "$FAKE_SYSFS"
export STUB_FLOCK_FAIL_FD=203 STUB_FLOCK_FAIL_COUNT=1
rc="$(run_fn_rc restore_state)"
unset STUB_FLOCK_FAIL_FD STUB_FLOCK_FAIL_COUNT
wait 2> /dev/null || true
if [ "$rc" -ne 0 ]; then
    ok "finalize flock failure (failed write): restore reports failure"
else
    bad "finalize flock failure (failed write): restore wrongly returned 0"
fi
assert_file "finalize flock failure (failed write): PENDING rolled back to STATE" "$STATE_FILE" "7"
assert_absent "finalize flock failure (failed write): PENDING not orphaned" "$RESTORE_PENDING_FILE"
export STUB_GSD_FAIL=0 STUB_UPOWER_FAIL=0 STUB_ECTOOL_FAIL=0
printf '99\n' > "$FAKE_SYSFS"
rc="$(run_fn_rc restore_state)"
assert_eq "finalize flock failure (failed write): retry returns 0" "0" "$rc"
assert_file "finalize flock failure (failed write): retry reaches LED" "$RAW_FILE" "7"
assert_absent "finalize flock failure (failed write): retry consumes PENDING" "$RESTORE_PENDING_FILE"

# (b) A user brightness change made after the last sampler tick must not be
#     lost to the 5s-old cache: a valid non-zero live reading wins.
reset_case
write_last_user 8 nonzero
printf '30\n' > "$RAW_FILE"
printf '30\n' > "$FAKE_SYSFS"
printf '30\n' > "$PCT_FILE"
run_fn save_state
assert_file "live non-zero wins over a stale sampler cache" "$STATE_FILE" "30"

# (b2) TTL expiry: a manual0 cache suppresses a non-zero live reading only
#      while it is fresh.  The age comes from the sidecar's ts=, NOT the file
#      mtime, so the meta content must be rewritten to really cross the TTL.
reset_case
write_last_user 0 manual0
printf 'source=manual0\nts=%s\n' "$(($(date +%s) - 60))" > "$LAST_USER_META_FILE"
printf '30\n' > "$RAW_FILE"
printf '30\n' > "$FAKE_SYSFS"
printf '0\n' > "$PCT_FILE"
run_fn save_state
assert_file "expired manual0 cache no longer suppresses a live reading" "$STATE_FILE" "30"

# (b3) Stage 3 preserved: an explicit manual off (two on-screen zeros) is
#      still saved while gsd-power reports off, even though live is non-zero.
reset_case
write_last_user 0 manual0
printf '30\n' > "$RAW_FILE"
printf '30\n' > "$FAKE_SYSFS"
printf '0\n' > "$PCT_FILE"
run_fn save_state
assert_file "fresh manual off beats a non-zero firmware residue" "$STATE_FILE" "0"

# (b4) Once gsd-power reports non-zero the user brightened again, so the
#      manual-off cache must not suppress the live reading.
reset_case
write_last_user 0 manual0
printf '30\n' > "$RAW_FILE"
printf '30\n' > "$FAKE_SYSFS"
printf '30\n' > "$PCT_FILE"
run_fn save_state
assert_file "manual off is overridden when gsd reports non-zero" "$STATE_FILE" "30"

# (b5) Blank-side zero: firmware already switched the LED off, so the cached
#      user brightness is saved regardless of the cache's age/source.
reset_case
write_last_user 8 nonzero
printf '0\n' > "$RAW_FILE"
printf '0\n' > "$FAKE_SYSFS"
printf '0\n' > "$PCT_FILE"
run_fn save_state
assert_file "blank-side zero falls back to the cached brightness" "$STATE_FILE" "8"

# (b6) A failing gsd pct query is treated as "empty", not as 0: with a
#      non-zero sampler cache the live reading still wins.
reset_case
write_last_user 8 nonzero
printf '30\n' > "$RAW_FILE"
printf '30\n' > "$FAKE_SYSFS"
printf '30\n' > "$PCT_FILE"
export STUB_GSD_FAIL=1
run_fn save_state
export STUB_GSD_FAIL=0
assert_file "failed gsd pct query does not suppress the live reading" "$STATE_FILE" "30"

# (b6b) A manual0 cache with a FAILING gsd PROPERTIES.GET: the backend is
#       still present (introspect succeeds), so compute_save_brightness really
#       calls gsd_get_pct and gets "empty" => "cannot confirm", NOT 0.  With
#       `|| echo 0` mutation in the daemon this case must FAIL (state 0).
reset_case
write_last_user 0 manual0
printf '30\n' > "$RAW_FILE"
printf '30\n' > "$FAKE_SYSFS"
export STUB_GSD_GET_FAIL=1
run_fn save_state
export STUB_GSD_GET_FAIL=0
assert_file "empty gsd pct does not confirm a manual off" "$STATE_FILE" "30"
if grep -q 'Properties.Get .*Brightness' "$GDBUS_LOG"; then
    ok "b6b: gsd pct query was actually attempted (backend present)"
else
    bad "b6b: no Properties.Get; empty-pct path not covered (log: $(cat "$GDBUS_LOG"))"
fi
# Backend absent: gsd is never queried and the live value still wins.
reset_case
write_last_user 0 manual0
printf '30\n' > "$RAW_FILE"
printf '30\n' > "$FAKE_SYSFS"
export STUB_GSD_FAIL=1
run_fn save_state
export STUB_GSD_FAIL=0
assert_file "absent gsd backend does not confirm a manual off" "$STATE_FILE" "30"
if grep -q 'Properties.Get .*Brightness' "$GDBUS_LOG"; then
    bad "backend-absent case must not query gsd pct (log: $(cat "$GDBUS_LOG"))"
else
    ok "backend-absent case performs no gsd pct query"
fi
# Explicit pct 0 still confirms it (the b3/p6-18 behaviour must stay intact).
reset_case
write_last_user 0 manual0
printf '30\n' > "$RAW_FILE"
printf '30\n' > "$FAKE_SYSFS"
printf '0\n' > "$PCT_FILE"
run_fn save_state
assert_file "explicit gsd pct 0 still confirms a manual off" "$STATE_FILE" "0"

# (b7) Regression: a restart seed from an already-off light must record an
#      explicit off (manual0), not a plain non-zero source.  Otherwise a later
#      blank with a non-zero firmware residue loses the user's "off" intent.
reset_case
printf '0\n' > "$RAW_FILE"
printf '0\n' > "$FAKE_SYSFS"
run_fn seed_last_user_from_current
assert_file "restart seed at 0 writes the cached value 0" "$LAST_USER_FILE" "0"
assert_eq "restart seed at 0 writes manual0 source" "manual0" "$(last_user_cache_source)"
# Blank arrives before the sampler can record a fresh manual off: live shows a
# non-zero firmware residue while gsd still reports off.
printf '30\n' > "$RAW_FILE"
printf '0\n' > "$PCT_FILE"
run_fn save_state
assert_file "restart-seeded off survives a non-zero firmware residue" "$STATE_FILE" "0"

# ==========================================================================
# Phase 4b: tristate ScreenSaver + handoff-driven, daemon-owned restore
# ==========================================================================

# P4b-1. Tristate probe: only explicit answers are trusted; everything else is
#        "unknown" (never "false"), including a missing gdbus/busctl tool.
reset_case
export STUB_GNOME_ACTIVE=true
assert_eq "tristate: explicit true -> active" "active" "$(screensaver_tristate)"
export STUB_GNOME_ACTIVE=false
assert_eq "tristate: explicit false -> inactive" "inactive" "$(screensaver_tristate)"
export STUB_GNOME_ACTIVE=fail STUB_FDO_ACTIVE=fail
assert_eq "tristate: GetActive failures -> unknown" "unknown" "$(screensaver_tristate)"
assert_eq "tristate wrapper keeps unknown->false for sampler" "false" "$(screensaver_is_active)"
export STUB_GNOME_ACTIVE=garbled STUB_FDO_ACTIVE=garbled
assert_eq "tristate: unrecognisable replies -> unknown" "unknown" "$(screensaver_tristate)"
export STUB_GNOME_ACTIVE=false STUB_FDO_ACTIVE=false
assert_eq "tristate: no gdbus/busctl tool -> unknown" "unknown" "$(
    command() {
        if [ "$1" = "-v" ] && { [ "${2:-}" = "gdbus" ] || [ "${2:-}" = "busctl" ]; }; then
            return 1
        fi
        builtin command "$@"
    }
    screensaver_tristate
)"

# P4b-2. adopt_suspend_handoff: trailing newline is trimmed, the handoff wins
#        over a differing daemon state, and it is consumed only on success.
reset_case
write_state 9
write_handoff_suspend 7
run_fn adopt_suspend_handoff
assert_file "adopt: handoff overrides differing daemon state" "$STATE_FILE" "7"
assert_absent "adopt: handoff consumed after successful adoption" "$HANDOFF_SUSPEND_FILE"
if grep -q 'overrides differing daemon state' "$DAEMON_ERR"; then
    ok "adopt: difference from daemon state is logged"
else
    bad "adopt: difference not logged (stderr: $(cat "$DAEMON_ERR"))"
fi
# A staged restore owns STATE_FILE: adoption must skip, not overwrite it.
reset_case
write_state 9
printf '7\n' > "$RESTORE_PENDING_FILE"
write_handoff_suspend 7
run_fn adopt_suspend_handoff
assert_file "adopt(pending): staged value untouched" "$RESTORE_PENDING_FILE" "7"
assert_file "adopt(pending): daemon state untouched" "$STATE_FILE" "9"
assert_present "adopt(pending): handoff retained" "$HANDOFF_SUSPEND_FILE"
# Invalid content: warn, do not write state, do not consume the handoff.
reset_case
write_handoff_suspend "not-a-number"
run_fn adopt_suspend_handoff
assert_absent "adopt(invalid): no state written" "$STATE_FILE"
assert_present "adopt(invalid): handoff not consumed" "$HANDOFF_SUSPEND_FILE"
if grep -q 'suspend handoff invalid' "$DAEMON_ERR"; then
    ok "adopt(invalid): warns about invalid handoff"
else
    bad "adopt(invalid): no warning (stderr: $(cat "$DAEMON_ERR"))"
fi

# P3. An EXPLICIT C640_KBD_HANDOFF_DIR override that disagrees with the
# daemon's own handoff path is a test/configuration error: warn instead of
# silently losing the handoff.  Never cross-adopt the override's file.
reset_case
printf '7\n' > "$HOOK_SUSPEND_FILE"
printf '%s suspend\n' "$(date +%s)" > "$HOOK_HANDOFF_DIR/c640-kbd-backlight.resume"
run_fn adopt_suspend_handoff
assert_absent "handoff mismatch: daemon state not cross-adopted" "$STATE_FILE"
assert_present "handoff mismatch: hook copy left untouched" "$HOOK_SUSPEND_FILE"
if grep -q 'handoff directory mismatch' "$DAEMON_ERR"; then
    ok "handoff mismatch: adoption warns about the directory split"
else
    bad "handoff mismatch: no warning (stderr: $(cat "$DAEMON_ERR"))"
fi
write_state 7
run_fn handle_resume
if grep -q 'handoff directory mismatch.*c640-kbd-backlight.resume' "$DAEMON_ERR"; then
    ok "handoff mismatch: resume flag path warns too"
else
    bad "handoff mismatch: no resume-flag warning (stderr: $(cat "$DAEMON_ERR"))"
fi

# P3-1. A handoff in ANOTHER uid's runtime dir must produce NO mismatch WARN
# and must never be cross-adopted.  A real 0700 (here simulated with 000)
# runtime dir cannot be traversed by this daemon, so the old read-only scan
# silently saw nothing and its promised diagnosis was unreliable.  The hook
# now logs uid/session/path/fail-closed to the ROOT journal instead; the
# authoritative diagnostic no longer depends on cross-uid readability.
reset_case
mkdir -p "$HOOK_RUN_USER_ROOT/1001"
printf '7\n' > "$HOOK_RUN_USER_ROOT/1001/c640-kbd-backlight.suspend"
printf '%s suspend\n' "$(date +%s)" > "$HOOK_RUN_USER_ROOT/1001/c640-kbd-backlight.resume"
chmod 000 "$HOOK_RUN_USER_ROOT/1001"
run_fn adopt_suspend_handoff
assert_absent "cross-uid: no cross-adopt into daemon state" "$STATE_FILE"
if grep -q 'handoff directory mismatch' "$DAEMON_ERR"; then
    bad "cross-uid: false mismatch WARN from unreadable dir (stderr: $(cat "$DAEMON_ERR"))"
else
    ok "cross-uid: unreadable other uid's dir produces no mismatch WARN"
fi
chmod 700 "$HOOK_RUN_USER_ROOT/1001"
assert_present "cross-uid: other uid's handoff untouched" "$HOOK_RUN_USER_ROOT/1001/c640-kbd-backlight.suspend"
# Same decoy, now readable: the OLD numeric /run/user/[0-9]*/ scan (with the
# knob exported above) would warn here, so this is a live regression check,
# not just a tautological "no warn" on an unreachable path.
: > "$DAEMON_ERR"
run_fn adopt_suspend_handoff
assert_absent "cross-uid (readable decoy): no cross-adopt into daemon state" "$STATE_FILE"
if grep -q 'handoff directory mismatch' "$DAEMON_ERR"; then
    bad "cross-uid (readable decoy): false mismatch WARN (stderr: $(cat "$DAEMON_ERR"))"
else
    ok "cross-uid (readable decoy): no mismatch WARN"
fi
write_state 7
run_fn handle_resume
if grep -q 'handoff directory mismatch.*/1001' "$DAEMON_ERR"; then
    bad "cross-uid: resume produced a false mismatch WARN (stderr: $(cat "$DAEMON_ERR"))"
else
    ok "cross-uid: resume flag produces no mismatch WARN"
fi

# P3-1 (static guard): the diagnosis function itself must not contain a
# numeric runtime-dir scan or the removed C640_KBD_RUN_USER_ROOT knob.  This
# catches a reintroduced scan even when a decoy happens to be unreadable.
_warn_body="$(awk '/^_warn_hook_side_handoff\(\)/ { in_fn=1 } in_fn { print } in_fn && /^}/ { exit }' "$DAEMON")"
if [ -z "$_warn_body" ]; then
    bad "static guard: cannot locate _warn_hook_side_handoff body"
else
    ok "static guard: located _warn_hook_side_handoff body"
    if printf '%s\n' "$_warn_body" | grep -Eq 'C640_KBD_RUN_USER_ROOT|HOOK_RUN_USER_ROOT|\[0-9\]'; then
        bad "static guard: cross-uid numeric scan reintroduced in _warn_hook_side_handoff"
    else
        ok "static guard: no cross-uid numeric scan in _warn_hook_side_handoff"
    fi
fi

# P4b-3. resume + active: adopt 7, defer, keep state + flag; no LED write.
reset_case
write_handoff_suspend 7
write_handoff_resume
export STUB_GNOME_ACTIVE=true
run_fn handle_resume
wait 2> /dev/null || true
export STUB_GNOME_ACTIVE=false
assert_file "resume(active): handoff adopted into STATE_FILE" "$STATE_FILE" "7"
assert_file "resume(active): RAW_FILE unchanged" "$RAW_FILE" "42"
assert_eq "resume(active): no gsd Properties.Set" "0" "$(grep -c 'Properties.Set' "$SET_LOG" || true)"
assert_absent "resume(active): handoff.suspend consumed by adoption" "$HANDOFF_SUSPEND_FILE"
assert_present "resume(active): resume flag retained" "$HANDOFF_RESUME_FILE"
if grep -q 'resume deferred: ScreenSaver still active' "$DAEMON_ERR"; then
    ok "resume(active): logs 'resume deferred'"
else
    bad "resume(active): missing 'resume deferred' log (stderr: $(cat "$DAEMON_ERR"))"
fi

# P4b-4. resume + inactive: exactly one gsd write; all three handoff files
#        consumed; no UPower/legacy/sysfs fallback write.  Note: this case
#        itself proves the no-UPower-direct and no-ectool parts (writer
#        counts below); the legacy_set_brightness-never-called proof is
#        carried by sister case P4b-9's wrapper count.
reset_case
write_handoff_suspend 7
write_handoff_resume
run_fn handle_resume
assert_eq "resume(inactive): exactly one gsd Properties.Set" "1" "$(grep -c 'Properties.Set' "$SET_LOG" || true)"
assert_file "resume(inactive): RAW_FILE reaches saved value" "$RAW_FILE" "7"
# Stub now models gsd->UPower->LED, so fake sysfs moves 99->7 via the chain;
# "no daemon-direct sysfs write" is proven by the writer counts below.
assert_file "resume(inactive): sysfs reaches saved value via gsd chain" "$FAKE_SYSFS" "7"
assert_absent "resume(inactive): daemon state consumed" "$STATE_FILE"
assert_absent "resume(inactive): handoff.suspend consumed" "$HANDOFF_SUSPEND_FILE"
assert_absent "resume(inactive): handoff.resume consumed" "$HANDOFF_RESUME_FILE"
assert_eq "resume(inactive): no UPower direct write" "0" "$(grep -c 'UPower.SetBrightness' "$SET_LOG" || true)"
assert_eq "resume(inactive): no ectool write" "0" "$(grep -c 'pwmsetkblight' "$TMP_DIR/ectool.log" || true)"

# P4b-5. resume + unknown, saved != current: no write, state + flag kept, WARN.
reset_case
write_handoff_suspend 7
write_handoff_resume
export STUB_GNOME_ACTIVE=fail STUB_FDO_ACTIVE=fail
run_fn handle_resume
export STUB_GNOME_ACTIVE=false STUB_FDO_ACTIVE=false
assert_eq "resume(unknown): no Properties.Set" "0" "$(grep -c 'Properties.Set' "$SET_LOG" || true)"
assert_file "resume(unknown): state retained" "$STATE_FILE" "7"
assert_file "resume(unknown): RAW_FILE unchanged" "$RAW_FILE" "42"
assert_absent "resume(unknown): handoff.suspend consumed by adoption" "$HANDOFF_SUSPEND_FILE"
assert_present "resume(unknown): resume flag retained" "$HANDOFF_RESUME_FILE"
if grep -q '\[WARN\]' "$DAEMON_ERR"; then
    ok "resume(unknown): emits a WARN"
else
    bad "resume(unknown): no WARN (stderr: $(cat "$DAEMON_ERR"))"
fi

# P4b-6. resume + unknown, saved == current: converge WITHOUT any write.
reset_case
write_handoff_suspend 7
write_handoff_resume
printf '7\n' > "$RAW_FILE"
printf '7\n' > "$FAKE_SYSFS"
export STUB_GNOME_ACTIVE=fail STUB_FDO_ACTIVE=fail
run_fn handle_resume
export STUB_GNOME_ACTIVE=false STUB_FDO_ACTIVE=false
assert_eq "resume(unknown,same): SET_LOG empty" "0" "$(grep -c . "$SET_LOG" || true)"
assert_file "resume(unknown,same): RAW_FILE unchanged" "$RAW_FILE" "7"
assert_file "resume(unknown,same): FAKE_SYSFS unchanged" "$FAKE_SYSFS" "7"
assert_absent "resume(unknown,same): state consumed without writing" "$STATE_FILE"
assert_absent "resume(unknown,same): resume flag consumed" "$HANDOFF_RESUME_FILE"

# P4b-7. Explicit opt-in restores even when ScreenSaver is unknown.
reset_case
write_handoff_suspend 7
write_handoff_resume
export C640_KBD_RESUME_ALLOW_UNKNOWN=1
export STUB_GNOME_ACTIVE=fail STUB_FDO_ACTIVE=fail
run_fn handle_resume
export STUB_GNOME_ACTIVE=false STUB_FDO_ACTIVE=false
export C640_KBD_RESUME_ALLOW_UNKNOWN=0
assert_eq "resume(allow-unknown): one gsd Properties.Set" "1" "$(grep -c 'Properties.Set' "$SET_LOG" || true)"
assert_file "resume(allow-unknown): RAW_FILE reaches saved value" "$RAW_FILE" "7"
assert_absent "resume(allow-unknown): state consumed" "$STATE_FILE"
assert_absent "resume(allow-unknown): resume flag consumed" "$HANDOFF_RESUME_FILE"
if grep -q 'C640_KBD_RESUME_ALLOW_UNKNOWN=1' "$DAEMON_ERR"; then
    ok "resume(allow-unknown): opt-in is logged"
else
    bad "resume(allow-unknown): opt-in not logged (stderr: $(cat "$DAEMON_ERR"))"
fi
if grep -q '\[WARN\]' "$DAEMON_ERR"; then
    ok "resume(allow-unknown): emits a WARN"
else
    bad "resume(allow-unknown): no WARN (stderr: $(cat "$DAEMON_ERR"))"
fi

# P2-a. Wall-clock probe deadline.  The old loop counted only sleep delays and
# ignored the time spent in gdbus, so slow queries could hold RESUME_LOCK for
# ~40s.  Simulate a slow/frozen D-Bus by making `date +%s` advance 3s per call;
# with probe_max=2 the daemon must stop after the first tristate probe.
reset_case
write_handoff_suspend 7
write_handoff_resume
export STUB_GNOME_ACTIVE=fail STUB_FDO_ACTIVE=fail
export C640_KBD_RESUME_PROBE_MAX=2
cat > "$STUB_DIR/date" << 'STUB'
#!/bin/sh
clock="${STUB_CLOCK_FILE:-/dev/null}"
n=0
if [ -f "$clock" ]; then n="$(cat "$clock" 2> /dev/null || echo 0)"; fi
case "$n" in '' | *[!0-9]*) n=0 ;; esac
n=$((n + 3))
printf '%s\n' "$n" > "$clock"
echo $((${STUB_CLOCK_BASE:-0} + n))
STUB
chmod +x "$STUB_DIR/date"
export STUB_CLOCK_FILE="$TMP_DIR/slow-clock"
export STUB_CLOCK_BASE=1000
rm -f "$STUB_CLOCK_FILE"
run_fn handle_resume
rm -f "$STUB_DIR/date"
unset STUB_CLOCK_FILE STUB_CLOCK_BASE
export C640_KBD_RESUME_PROBE_MAX=0
export STUB_GNOME_ACTIVE=false STUB_FDO_ACTIVE=false
assert_eq "resume deadline: only one tristate probe (2 GetActive calls)" "2" "$(grep -c 'GetActive' "$GDBUS_LOG" || true)"
assert_file "resume deadline: state retained" "$STATE_FILE" "7"
assert_file "resume deadline: LED untouched" "$RAW_FILE" "42"
assert_absent "resume deadline: handoff.suspend not consumed" "$HANDOFF_SUSPEND_FILE"
assert_present "resume deadline: resume flag retained" "$HANDOFF_RESUME_FILE"
assert_eq "resume deadline: no gsd write" "0" "$(grep -c 'Properties.Set' "$SET_LOG" || true)"
if grep -q 'probe deadline' "$DAEMON_ERR"; then
    ok "resume deadline: convergence via deadline is logged"
else
    bad "resume deadline: no deadline log (stderr: $(cat "$DAEMON_ERR"))"
fi

# P2-a (b). The deadline is checked AFTER a probe, not as a hard interrupt.
# With a 3s-per-call clock and probe_max=7, two probes run (wall 3 then 6) and
# the second one's post-check trips at wall=9.  This documents the honest
# worst case: ~probe_max + one tristate query (<=6s with two backends).
reset_case
write_handoff_suspend 7
write_handoff_resume
export STUB_GNOME_ACTIVE=fail STUB_FDO_ACTIVE=fail
export C640_KBD_RESUME_PROBE_MAX=7
cat > "$STUB_DIR/date" << 'STUB'
#!/bin/sh
clock="${STUB_CLOCK_FILE:-/dev/null}"
n=0
if [ -f "$clock" ]; then n="$(cat "$clock" 2> /dev/null || echo 0)"; fi
case "$n" in '' | *[!0-9]*) n=0 ;; esac
n=$((n + 3))
printf '%s\n' "$n" > "$clock"
echo $((${STUB_CLOCK_BASE:-0} + n))
STUB
chmod +x "$STUB_DIR/date"
export STUB_CLOCK_FILE="$TMP_DIR/slow-clock-2"
export STUB_CLOCK_BASE=1000
rm -f "$STUB_CLOCK_FILE"
run_fn handle_resume
rm -f "$STUB_DIR/date"
unset STUB_CLOCK_FILE STUB_CLOCK_BASE
export C640_KBD_RESUME_PROBE_MAX=0
export STUB_GNOME_ACTIVE=false STUB_FDO_ACTIVE=false
assert_eq "resume deadline(b): two probes before the post-probe deadline" "4" "$(grep -c 'GetActive' "$GDBUS_LOG" || true)"
assert_file "resume deadline(b): state retained" "$STATE_FILE" "7"
if grep -q 'probe deadline.*after slow query' "$DAEMON_ERR"; then
    ok "resume deadline(b): post-probe expiry is logged"
else
    bad "resume deadline(b): no post-probe deadline log (stderr: $(cat "$DAEMON_ERR"))"
fi

# P4b-8. A handoff value of 0 is real state, not "no state": it is adopted and
#        written through gsd, and consumed like any other value.
reset_case
write_handoff_suspend 0
write_handoff_resume
printf '30\n' > "$RAW_FILE"
printf '30\n' > "$PCT_FILE"
run_fn handle_resume
assert_file "handoff 0: LED written off" "$RAW_FILE" "0"
assert_absent "handoff 0: state consumed" "$STATE_FILE"
assert_absent "handoff 0: handoff.suspend consumed" "$HANDOFF_SUSPEND_FILE"
assert_absent "handoff 0: resume flag consumed" "$HANDOFF_RESUME_FILE"
if grep -q 'Properties.Set' "$SET_LOG"; then
    ok "handoff 0: performed a real writer call"
else
    bad "handoff 0: no writer call (SET_LOG: $(cat "$SET_LOG"))"
fi
# With an active screen the adopted 0 must be visible in STATE_FILE.
reset_case
write_handoff_suspend 0
write_handoff_resume
export STUB_GNOME_ACTIVE=true
run_fn handle_resume
wait 2> /dev/null || true
export STUB_GNOME_ACTIVE=false
assert_file "handoff 0 active: adopted state is 0" "$STATE_FILE" "0"
assert_file "handoff 0 active: LED untouched" "$RAW_FILE" "42"

# P4b-8a (real S3 Branch A).  The screen was already blank at suspend time, so
# the hook's 0 is the blanked LED hardware value, not the user's intent.  The
# daemon's saved 30 must survive, the stale handoff must still be consumed,
# and the active screen must defer any brightness write.
reset_case
write_state 30
write_handoff_suspend 0
write_handoff_resume
export STUB_GNOME_ACTIVE=true
run_fn handle_resume
wait 2> /dev/null || true
export STUB_GNOME_ACTIVE=false
assert_file "blank-side handoff 0: saved user brightness 30 retained" "$STATE_FILE" "30"
assert_absent "blank-side handoff 0: stale handoff consumed" "$HANDOFF_SUSPEND_FILE"
assert_present "blank-side handoff 0: resume flag retained while deferred" "$HANDOFF_RESUME_FILE"
assert_file "blank-side handoff 0: LED untouched" "$RAW_FILE" "42"
assert_eq "blank-side handoff 0: no gsd write" "0" "$(grep -c 'Properties.Set' "$SET_LOG" || true)"
if grep -q 'ignoring blank-side suspend handoff 0; keeping saved user brightness 30' "$DAEMON_ERR"; then
    ok "blank-side handoff 0: override is logged and explained"
else
    bad "blank-side handoff 0: no ignore log (stderr: $(cat "$DAEMON_ERR"))"
fi
if grep -q 'resume deferred: ScreenSaver still active (saved=30)' "$DAEMON_ERR"; then
    ok "blank-side handoff 0: resume defers with the saved value 30"
else
    bad "blank-side handoff 0: no deferred-resume log (stderr: $(cat "$DAEMON_ERR"))"
fi

# P4b-8b.  A handoff 0 with a valid saved 0 (or with no usable saved state) is
# still a real "user switched it off" and must be adopted as before.
reset_case
write_state 0
write_handoff_suspend 0
run_fn adopt_suspend_handoff
assert_file "handoff 0 + saved 0: adopted 0 is retained" "$STATE_FILE" "0"
assert_absent "handoff 0 + saved 0: handoff consumed" "$HANDOFF_SUSPEND_FILE"
if grep -q 'ignoring blank-side' "$DAEMON_ERR"; then
    bad "handoff 0 + saved 0: incorrectly treated as blank-side (stderr: $(cat "$DAEMON_ERR"))"
else
    ok "handoff 0 + saved 0: not treated as a blank-side handoff"
fi
reset_case
printf 'garbage\n' > "$STATE_FILE"
write_handoff_suspend 0
run_fn adopt_suspend_handoff
assert_file "handoff 0 + invalid saved state: adopted 0" "$STATE_FILE" "0"
assert_absent "handoff 0 + invalid saved state: handoff consumed" "$HANDOFF_SUSPEND_FILE"

# P4b-8c.  A non-zero handoff keeps unconditional priority over daemon state.
reset_case
write_state 8
write_handoff_suspend 30
run_fn adopt_suspend_handoff
assert_file "handoff 30: overrides daemon state 8" "$STATE_FILE" "30"
assert_absent "handoff 30: handoff consumed" "$HANDOFF_SUSPEND_FILE"
if grep -q 'suspend handoff 30 overrides differing daemon state 8' "$DAEMON_ERR"; then
    ok "handoff 30: override is logged"
else
    bad "handoff 30: override not logged (stderr: $(cat "$DAEMON_ERR"))"
fi

# P2-b. STATE_FILE holds 30 (a DEFER left it there), but the user then switched
# the light off: the cache is 0/source=manual0 and fresh.  The hook's handoff 0
# is genuine user intent now, so it must be adopted instead of re-lighting 30.
reset_case
write_state 30
write_last_user 0 manual0
write_handoff_suspend 0
write_handoff_resume
printf '30\n' > "$RAW_FILE"
# P2-3: the adopt path now demands an EXPLICIT gsd 0 as confirmation too.
printf '0\n' > "$PCT_FILE"
run_fn handle_resume
assert_file "P2-b: fresh manual0 adopts handoff 0 over saved 30" "$RAW_FILE" "0"
assert_absent "P2-b: saved state consumed after adopting 0" "$STATE_FILE"
assert_absent "P2-b: handoff 0 consumed" "$HANDOFF_SUSPEND_FILE"
assert_absent "P2-b: resume flag consumed" "$HANDOFF_RESUME_FILE"
if grep -q 'fresh manual off' "$DAEMON_ERR"; then
    ok "P2-b: manual0 adoption is explained in the log"
else
    bad "P2-b: no manual0 adoption log (stderr: $(cat "$DAEMON_ERR"))"
fi

# P2-b (negative).  An EXPIRED manual0 cache is no evidence of current intent,
# so the blank-side 0 must still be ignored (the original Branch A behaviour).
reset_case
write_state 30
write_last_user 0 manual0
printf 'source=manual0\nts=%s\n' "$(($(date +%s) - 60))" > "$LAST_USER_META_FILE"
printf '0\n' > "$PCT_FILE"
write_handoff_suspend 0
write_handoff_resume
export STUB_GNOME_ACTIVE=true
run_fn handle_resume
wait 2> /dev/null || true
export STUB_GNOME_ACTIVE=false
assert_file "P2-b: stale manual0 still ignores blank-side handoff 0" "$STATE_FILE" "30"
assert_file "P2-b: stale case leaves LED untouched" "$RAW_FILE" "42"
if grep -q 'ignoring blank-side suspend handoff 0' "$DAEMON_ERR"; then
    ok "P2-b: stale manual0 case logs the blank-side override"
else
    bad "P2-b: no blank-side override log (stderr: $(cat "$DAEMON_ERR"))"
fi

# P2-b (negative).  A cache that records a non-zero user brightness is also
# blank-side evidence, not a fresh manual off.
reset_case
write_state 30
write_last_user 30 nonzero
printf '0\n' > "$PCT_FILE"
write_handoff_suspend 0
run_fn adopt_suspend_handoff
assert_file "P2-b: nonzero cache keeps saved 30 against handoff 0" "$STATE_FILE" "30"
assert_absent "P2-b: nonzero cache case consumes the stale handoff" "$HANDOFF_SUSPEND_FILE"

# Reviewer B P3. The `lu = 0` condition must be isolated: a FRESH manual0
# source with LU=30 is not an explicit off even when gsd reports 0.  Removing
# `[ "$lu" = "0" ]` from the daemon makes this case adopt 0 and fail.
reset_case
write_state 30
write_last_user 30 manual0
printf '0\n' > "$PCT_FILE"
write_handoff_suspend 0
run_fn adopt_suspend_handoff
assert_file "P2-b: manual0 source with lu=30 still keeps saved 30" "$STATE_FILE" "30"
assert_absent "P2-b: lu=30 case consumes the stale handoff" "$HANDOFF_SUSPEND_FILE"

# P2-3. gsd query failure (backend PRESENT, Properties.Get fails) yields empty,
# which is "cannot confirm" -- a fresh manual0 cache must NOT turn the hook's
# blank-side 0 into user intent.  Saved 30 must survive.
reset_case
write_state 30
write_last_user 0 manual0
printf '30\n' > "$RAW_FILE"
export STUB_GSD_GET_FAIL=1
write_handoff_suspend 0
# Adoption only: a full handle_resume() with an inactive screen would restore
# the saved value and consume STATE_FILE, obscuring the adopt decision.
run_fn adopt_suspend_handoff
export STUB_GSD_GET_FAIL=0
assert_file "P2-3: empty gsd pct keeps saved 30 against handoff 0" "$STATE_FILE" "30"
assert_file "P2-3: LED untouched" "$RAW_FILE" "30"
assert_absent "P2-3: unconfirmed handoff 0 consumed without adopting" "$HANDOFF_SUSPEND_FILE"
if grep -q 'manual off not confirmed by gsd pct' "$DAEMON_ERR"; then
    ok "P2-3: unconfirmed manual-off adoption is explained"
else
    bad "P2-3: no unconfirmed log (stderr: $(cat "$DAEMON_ERR"))"
fi

# P2-3 (sampler). Two on-screen zeros with a FAILING gsd pct query must not be
# promoted to manual0; only an explicit pct 0 may do that.
reset_case
printf '0\n' > "$RAW_FILE"
printf '0\n' > "$FAKE_SYSFS"
export STUB_GSD_GET_FAIL=1
run_fn sample_brightness_once
run_fn sample_brightness_once
export STUB_GSD_GET_FAIL=0
assert_absent "P2-3: no manual0 cache from unconfirmed zeros" "$LAST_USER_FILE"
if [ -f "$LAST_USER_META_FILE" ] && grep -q 'source=manual0' "$LAST_USER_META_FILE"; then
    bad "P2-3: unconfirmed zeros were recorded as manual0"
else
    ok "P2-3: unconfirmed zeros are not recorded as manual0"
fi
reset_case
printf '0\n' > "$RAW_FILE"
printf '0\n' > "$FAKE_SYSFS"
printf '0\n' > "$PCT_FILE"
run_fn sample_brightness_once
run_fn sample_brightness_once
assert_file "P2-3: explicit pct 0 still records manual0" "$LAST_USER_FILE" "0"
assert_eq "P2-3: explicit pct 0 records source manual0" "manual0" "$(last_user_cache_source)"

# P4b-9. Legacy/sysfs/ectool writers must never be called by the resume path.
reset_case
write_handoff_suspend 7
write_handoff_resume
_orig_legacy="$(declare -f legacy_set_brightness)"
legacy_set_brightness() {
    printf 'legacy %s\n' "$*" >> "$LEGACY_LOG"
    return 0
}
run_fn handle_resume
eval "$_orig_legacy"
assert_eq "resume: legacy_set_brightness never called" "0" "$(grep -c . "$LEGACY_LOG" || true)"
assert_file "resume: gsd wrote the saved value" "$RAW_FILE" "7"
# As in P4b-4: fake sysfs moves via the modelled gsd chain, while the zero
# legacy-wrapper count above proves the daemon made no direct sysfs write.
assert_file "resume: sysfs reaches saved value via gsd chain" "$FAKE_SYSFS" "7"

# P4b-10. Retry path is fail-closed too: valid generation + active/unknown ->
#         no write; inactive -> one gsd write (state consumed after staging).
reset_case
write_state 7
bump_restore_gen
export STUB_GNOME_ACTIVE=true
# shellcheck disable=SC2154  # restore_gen is a global set by bump_restore_gen
schedule_restore_retries "$restore_gen" 0.5 1.5 3
wait 2> /dev/null || true
export STUB_GNOME_ACTIVE=false
assert_eq "retry(active): no Properties.Set" "0" "$(grep -c 'Properties.Set' "$SET_LOG" || true)"
assert_file "retry(active): state retained" "$STATE_FILE" "7"
assert_file "retry(active): RAW_FILE unchanged" "$RAW_FILE" "42"
reset_case
write_state 7
bump_restore_gen
export STUB_GNOME_ACTIVE=fail STUB_FDO_ACTIVE=fail
# shellcheck disable=SC2154  # restore_gen is a global set by bump_restore_gen
schedule_restore_retries "$restore_gen" 0.5 1.5 3
wait 2> /dev/null || true
export STUB_GNOME_ACTIVE=false STUB_FDO_ACTIVE=false
assert_eq "retry(unknown): no Properties.Set" "0" "$(grep -c 'Properties.Set' "$SET_LOG" || true)"
assert_file "retry(unknown): state retained" "$STATE_FILE" "7"
assert_file "retry(unknown): RAW_FILE unchanged" "$RAW_FILE" "42"
reset_case
write_state 7
bump_restore_gen
# shellcheck disable=SC2154  # restore_gen is a global set by bump_restore_gen
schedule_restore_retries "$restore_gen" 0.5 1.5 3
wait 2> /dev/null || true
assert_eq "retry(inactive): exactly one gsd Properties.Set" "1" "$(grep -c 'Properties.Set' "$SET_LOG" || true)"
assert_file "retry(inactive): RAW_FILE reaches saved value" "$RAW_FILE" "7"
assert_absent "retry(inactive): state consumed" "$STATE_FILE"

# P4b-11. Startup recovery catches a resume flag left behind by a daemon
#         restart / dead dbus-monitor; without a flag it is a no-op.
reset_case
write_handoff_suspend 7
write_handoff_resume
run_fn startup_resume_handoff
assert_eq "startup handoff: one gsd Properties.Set" "1" "$(grep -c 'Properties.Set' "$SET_LOG" || true)"
assert_file "startup handoff: RAW_FILE reaches saved value" "$RAW_FILE" "7"
assert_absent "startup handoff: handoff.suspend consumed" "$HANDOFF_SUSPEND_FILE"
assert_absent "startup handoff: resume flag consumed" "$HANDOFF_RESUME_FILE"
assert_absent "startup handoff: state consumed" "$STATE_FILE"
reset_case
write_state 7
run_fn startup_resume_handoff
assert_eq "startup without flag: no restore write" "0" "$(grep -c 'Properties.Set' "$SET_LOG" || true)"
assert_file "startup without flag: state untouched" "$STATE_FILE" "7"

# P4b-12. gsd Set failure in the resume scenario: state + flag kept, WARN.
reset_case
write_handoff_suspend 7
write_handoff_resume
export STUB_GSD_FAIL=1 STUB_UPOWER_FAIL=1 STUB_ECTOOL_FAIL=1
rm -f "$FAKE_SYSFS"
run_fn handle_resume
wait 2> /dev/null || true
export STUB_GSD_FAIL=0 STUB_UPOWER_FAIL=0 STUB_ECTOOL_FAIL=0
assert_file "resume(gsd fail): state preserved" "$STATE_FILE" "7"
assert_present "resume(gsd fail): resume flag retained" "$HANDOFF_RESUME_FILE"
assert_file "resume(gsd fail): RAW_FILE unchanged" "$RAW_FILE" "42"
if grep -q 'restore failed' "$DAEMON_ERR"; then
    ok "resume(gsd fail): logs 'restore failed'"
else
    bad "resume(gsd fail): no 'restore failed' log (stderr: $(cat "$DAEMON_ERR"))"
fi
if grep -q '\[WARN\]' "$DAEMON_ERR"; then
    ok "resume(gsd fail): emits a WARN"
else
    bad "resume(gsd fail): no WARN (stderr: $(cat "$DAEMON_ERR"))"
fi

# P4b-13. No state and no handoff: clear the flag, write nothing.
reset_case
write_handoff_resume
run_fn handle_resume
assert_absent "resume(no state): resume flag cleared" "$HANDOFF_RESUME_FILE"
assert_eq "resume(no state): no gsd write" "0" "$(grep -c 'Properties.Set' "$SET_LOG" || true)"
assert_file "resume(no state): RAW_FILE unchanged" "$RAW_FILE" "42"

# P4b-14 (P1 reentry).  An unblank that arrives before login1's resume signal
# must not race handle_resume: with a resume flag present it is routed through
# handle_resume (RESUME_LOCK), which writes once and consumes the handoff.  A
# later handle_resume (login1 false) then sees no state/flag and is a no-op.
reset_case
write_state 7
write_handoff_suspend 7
write_handoff_resume
run_fn handle_unblank
assert_eq "P1 reentry: handle_unblank issues exactly one gsd Set" "1" "$(grep -c 'Properties.Set' "$SET_LOG" || true)"
assert_file "P1 reentry: handoff value written once" "$RAW_FILE" "7"
assert_absent "P1 reentry: state consumed" "$STATE_FILE"
assert_absent "P1 reentry: handoff.suspend consumed" "$HANDOFF_SUSPEND_FILE"
assert_absent "P1 reentry: resume flag consumed" "$HANDOFF_RESUME_FILE"
if grep -q 'routing through handle_resume' "$DAEMON_ERR"; then
    ok "P1 reentry: unblank logged the resume routing"
else
    bad "P1 reentry: unblank did not log resume routing (stderr: $(cat "$DAEMON_ERR"))"
fi
: > "$SET_LOG"
run_fn handle_resume
assert_eq "P1 reentry: late handle_resume issues no gsd Set" "0" "$(grep -c 'Properties.Set' "$SET_LOG" || true)"
assert_file "P1 reentry: late handle_resume leaves brightness alone" "$RAW_FILE" "7"

# P4b-15 (P1 stale handoff).  If the user changes the brightness to 9 between
# the unblank and the late handle_resume, the stale handoff 7 must not be
# adopted/written a second time.
reset_case
write_state 7
write_handoff_suspend 7
write_handoff_resume
run_fn handle_unblank
assert_eq "P1 stale: routed unblank issued exactly one gsd Set" "1" "$(grep -c 'Properties.Set' "$SET_LOG" || true)"
printf '9\n' > "$RAW_FILE"
: > "$SET_LOG"
run_fn handle_resume
assert_eq "P1 stale: late handle_resume issues no gsd Set" "0" "$(grep -c 'Properties.Set' "$SET_LOG" || true)"
assert_file "P1 stale: user brightness 9 not overwritten by old handoff 7" "$RAW_FILE" "9"
assert_absent "P1 stale: state consumed" "$STATE_FILE"
assert_absent "P1 stale: handoff.suspend consumed" "$HANDOFF_SUSPEND_FILE"
assert_absent "P1 stale: resume flag consumed" "$HANDOFF_RESUME_FILE"

# P4b-16 (P2-1 deferred handoff).  While a staged restore owns STATE_FILE the
# adoption must defer loudly: flag + handoff + staged value all stay, no write.
# Once PENDING disappears the next handle_resume adopts and restores normally.
reset_case
# STATE_FILE was staged into PENDING by an in-flight restore: only PENDING
# holds the staged value.  A naive handle_resume would see "no saved state"
# and clear the flag while the restore is still flying (P2-1).
printf '9\n' > "$RESTORE_PENDING_FILE"
write_handoff_suspend 7
write_handoff_resume
run_fn handle_resume
assert_present "P2-1: resume flag retained while PENDING exists" "$HANDOFF_RESUME_FILE"
assert_present "P2-1: handoff.suspend retained while PENDING exists" "$HANDOFF_SUSPEND_FILE"
assert_file "P2-1: staged value untouched" "$RESTORE_PENDING_FILE" "9"
assert_absent "P2-1: no daemon state written while staged" "$STATE_FILE"
assert_eq "P2-1: no gsd Set while deferred" "0" "$(grep -c 'Properties.Set' "$SET_LOG" || true)"
if grep -q 'handoff adoption deferred' "$DAEMON_ERR"; then
    ok "P2-1: deferral is logged"
else
    bad "P2-1: deferral not logged (stderr: $(cat "$DAEMON_ERR"))"
fi
rm -f "$RESTORE_PENDING_FILE"
: > "$SET_LOG"
run_fn handle_resume
assert_eq "P2-1: retry after PENDING vanished issues one gsd Set" "1" "$(grep -c 'Properties.Set' "$SET_LOG" || true)"
assert_file "P2-1: retry writes adopted handoff 7" "$RAW_FILE" "7"
assert_absent "P2-1: retry consumes state" "$STATE_FILE"
assert_absent "P2-1: retry consumes handoff.suspend" "$HANDOFF_SUSPEND_FILE"
assert_absent "P2-1: retry consumes resume flag" "$HANDOFF_RESUME_FILE"

# P4b-17 (P2-2 locked convergence).  Simulate a blank arriving while the
# unknown-brightness probe is in flight: it writes a NEW state (9) to
# STATE_FILE.  The daemon must re-read under STATE_LOCK and keep that value
# instead of deleting it.  The flock stub audit also proves the critical
# section really acquired STATE_LOCK (fd 207).
reset_case
write_state 7
write_handoff_suspend 7
write_handoff_resume
printf '7\n' > "$RAW_FILE"
export STUB_GNOME_ACTIVE=fail STUB_FDO_ACTIVE=fail
export STUB_FLOCK_LOG="$FLOCK_LOG"
: > "$FLOCK_LOG"
_orig_get_brightness="$(declare -f get_brightness)"
get_brightness() {
    printf '9\n' > "$STATE_FILE" # a concurrent blank saves a newer value
    printf '7\n'                 # hardware still shows the saved 7
}
run_fn handle_resume
eval "$_orig_get_brightness"
export STUB_GNOME_ACTIVE=false STUB_FDO_ACTIVE=false
export STUB_FLOCK_LOG=/dev/null
assert_eq "P2-2: no gsd Set on unknown convergence" "0" "$(grep -c 'Properties.Set' "$SET_LOG" || true)"
assert_file "P2-2: concurrent blank state 9 survives" "$STATE_FILE" "9"
assert_file "P2-2: raw unchanged" "$RAW_FILE" "7"
assert_present "P2-2: resume flag retained (no convergence)" "$HANDOFF_RESUME_FILE"
if grep -q 'state changed to 9 during probe' "$DAEMON_ERR"; then
    ok "P2-2: changed state is detected and logged"
else
    bad "P2-2: changed state not logged (stderr: $(cat "$DAEMON_ERR"))"
fi
if grep -q 'flock fd=207 .* op=n' "$FLOCK_LOG"; then
    ok "P2-2: STATE_LOCK acquired around the convergence critical section"
else
    bad "P2-2: STATE_LOCK not acquired (flock log: $(cat "$FLOCK_LOG"))"
fi

# ==========================================================================
# Phase 1 (sixth re-review, P1): result-code contract
# RC_DONE=0 is the ONLY code that may delete the resume flag / saved state.
# RC_DEFER=2 (retryable) and RC_FAIL=1 (invalid/I/O) must keep it.
# ==========================================================================

# Retry subshells scheduled by earlier cases can outlive their parent
# handle_resume() subshell (reset_case's `wait` only reaps this shell's jobs).
# Push the generation far ahead of every earlier case so any stale retry sees
# a generation mismatch and exits before touching this case's state.
isolate_retry_generation() {
    local n=20
    while [ "$n" -gt 0 ]; do
        bump_restore_gen
        n=$((n - 1))
    done
}

# N1. adopt_suspend_handoff() lock contention must DEFER rather than silently
# succeed (the old `exit 0` made handle_resume delete the flag forever).
reset_case
isolate_retry_generation
write_state 30
write_handoff_suspend 30
write_handoff_resume
export STUB_FLOCK_FAIL_FD=205 STUB_FLOCK_FAIL_COUNT=1
rc="$(run_fn_rc handle_resume)"
unset STUB_FLOCK_FAIL_FD STUB_FLOCK_FAIL_COUNT
wait 2> /dev/null || true
assert_eq "N1: adopt lock contention returns DEFER (2)" "2" "$rc"
assert_present "N1: resume flag retained" "$HANDOFF_RESUME_FILE"
assert_present "N1: suspend handoff retained" "$HANDOFF_SUSPEND_FILE"
assert_file "N1: saved state retained" "$STATE_FILE" "30"
assert_file "N1: LED untouched while deferred" "$RAW_FILE" "42"
assert_eq "N1: no gsd write while deferred" "0" "$(grep -c 'Properties.Set' "$SET_LOG" || true)"
if grep -q 'handoff adoption deferred: state lock busy' "$DAEMON_ERR"; then
    ok "N1: lock contention is logged as a deferral"
else
    bad "N1: no deferral log (stderr: $(cat "$DAEMON_ERR"))"
fi
: > "$SET_LOG"
run_fn sample_brightness_once
assert_eq "N1: sampler retry issues exactly one gsd Set" "1" "$(grep -c 'Properties.Set' "$SET_LOG" || true)"
assert_file "N1: sampler retry writes adopted 30" "$RAW_FILE" "30"
assert_absent "N1: state consumed after retry" "$STATE_FILE"
assert_absent "N1: suspend handoff consumed after retry" "$HANDOFF_SUSPEND_FILE"
assert_absent "N1: resume flag consumed after retry" "$HANDOFF_RESUME_FILE"

# N1-pointer. Same lock-contention DEFER as N1, but in pointer mode: the
# handoffs live at $HANDOFF_DIR/<token>.{suspend,resume}. The sampler retry
# must resolve that pointer path (not the legacy fixed path), issue exactly
# one verified write, and consume state + both token files.
reset_case
isolate_retry_generation
write_state 30
printf '42\n' > "$RAW_FILE"
write_handoff_suspend_token "$C640_TEST_TOKEN" 30
write_handoff_resume_committed 30 "$C640_TEST_TOKEN" suspend
arm_pointer "$C640_TEST_TOKEN"
export STUB_FLOCK_FAIL_FD=205 STUB_FLOCK_FAIL_COUNT=1
rc="$(run_fn_rc handle_resume)"
unset STUB_FLOCK_FAIL_FD STUB_FLOCK_FAIL_COUNT
wait 2> /dev/null || true
assert_eq "N1-pointer: adopt lock contention returns DEFER (2)" "2" "$rc"
assert_present "N1-pointer: token resume flag retained" "$HANDOFF_DIR/$C640_TEST_TOKEN.resume"
assert_present "N1-pointer: token suspend handoff retained" "$HANDOFF_DIR/$C640_TEST_TOKEN.suspend"
assert_present "N1-pointer: pointer retained" "$HANDOFF_POINTER_FILE"
assert_file "N1-pointer: saved state retained" "$STATE_FILE" "30"
assert_file "N1-pointer: LED untouched while deferred" "$RAW_FILE" "42"
assert_eq "N1-pointer: no gsd write while deferred" "0" "$(grep -c 'Properties.Set' "$SET_LOG" || true)"
if grep -q 'handoff adoption deferred: state lock busy' "$DAEMON_ERR"; then
    ok "N1-pointer: lock contention is logged as a deferral"
else
    bad "N1-pointer: no deferral log (stderr: $(cat "$DAEMON_ERR"))"
fi
: > "$SET_LOG"
run_fn sample_brightness_once
assert_eq "N1-pointer: sampler retry issues exactly one gsd Set" "1" "$(grep -c 'Properties.Set' "$SET_LOG" || true)"
assert_file "N1-pointer: sampler retry writes adopted 30" "$RAW_FILE" "30"
assert_absent "N1-pointer: state consumed after retry" "$STATE_FILE"
assert_absent "N1-pointer: token suspend consumed after retry" "$HANDOFF_DIR/$C640_TEST_TOKEN.suspend"
assert_absent "N1-pointer: token flag consumed after retry" "$HANDOFF_DIR/$C640_TEST_TOKEN.resume"

# N2. Deferred restore: outer ScreenSaver probe sees inactive, but the
# fail-closed probe inside restore_state() sees active.  Nothing is written and
# the flag must survive; clearing the gate lets the next attempt converge.
reset_case
isolate_retry_generation
write_state 7
write_handoff_suspend 7
write_handoff_resume
_orig_tristate_n2="$(declare -f screensaver_tristate)"
declare -f screensaver_tristate | sed '1s/^screensaver_tristate ()/real_screensaver_tristate_n2 ()/' > "$TMP_DIR/real_tristate_n2.def"
# shellcheck disable=SC1090
source "$TMP_DIR/real_tristate_n2.def"
_n2_gate=1
screensaver_tristate() {
    if [ "$_n2_gate" -eq 1 ]; then
        local n
        n="$(cat "$STUB_ACTIVE_SEQ_FILE" 2> /dev/null || echo 0)"
        case "$n" in
            '' | *[!0-9]*) n=0 ;;
        esac
        n=$((n + 1))
        printf '%s\n' "$n" > "$STUB_ACTIVE_SEQ_FILE"
        if [ "$n" -ge 2 ]; then
            echo "active"
            return 0
        fi
    fi
    real_screensaver_tristate_n2
}
# The deferral normally schedules retries; suppressing them here keeps the
# assertions below a pure observation of the first attempt.  Retry behaviour
# is exercised by the explicit second handle_resume() call.
_orig_schedule_n2="$(declare -f schedule_restore_retries)"
schedule_restore_retries() { :; }
rc="$(run_fn_rc handle_resume)"
eval "$_orig_schedule_n2"
eval "$_orig_tristate_n2"
wait 2> /dev/null || true
assert_eq "N2: inner active restore returns DEFER (2)" "2" "$rc"
assert_present "N2: resume flag retained" "$HANDOFF_RESUME_FILE"
assert_file "N2: state retained" "$STATE_FILE" "7"
assert_file "N2: LED untouched" "$RAW_FILE" "42"
assert_eq "N2: no gsd write while inner screen active" "0" "$(grep -c 'Properties.Set' "$SET_LOG" || true)"
if grep -q 'resume: restore deferred (rc=2)' "$DAEMON_ERR"; then
    ok "N2: deferral is logged by the resume handler"
else
    bad "N2: no resume deferral log (stderr: $(cat "$DAEMON_ERR"))"
fi
: > "$SET_LOG"
rc="$(run_fn_rc handle_resume)"
assert_eq "N2: retry after the gate cleared returns DONE" "0" "$rc"
assert_eq "N2: retry issues one gsd Set" "1" "$(grep -c 'Properties.Set' "$SET_LOG" || true)"
assert_file "N2: retry writes 7" "$RAW_FILE" "7"
assert_absent "N2: state consumed after retry" "$STATE_FILE"
assert_absent "N2: resume flag consumed after retry" "$HANDOFF_RESUME_FILE"

# N3. An invalid suspend handoff is a FAILURE (1), not a success: the resume
# flag and the handoff are kept so a corrected handoff can be adopted later.
reset_case
isolate_retry_generation
write_handoff_suspend "not-a-number"
write_handoff_resume
rc="$(run_fn_rc handle_resume)"
assert_eq "N3: invalid handoff returns FAIL (1)" "1" "$rc"
assert_present "N3: resume flag retained" "$HANDOFF_RESUME_FILE"
assert_present "N3: invalid handoff retained" "$HANDOFF_SUSPEND_FILE"
assert_absent "N3: no state written" "$STATE_FILE"
assert_eq "N3: no gsd write" "0" "$(grep -c 'Properties.Set' "$SET_LOG" || true)"
if grep -q 'suspend handoff invalid' "$DAEMON_ERR"; then
    ok "N3: invalid handoff warns"
else
    bad "N3: no invalid-handoff warning (stderr: $(cat "$DAEMON_ERR"))"
fi
write_handoff_suspend 7
rc="$(run_fn_rc handle_resume)"
assert_eq "N3: retry with a corrected handoff returns DONE" "0" "$rc"
assert_eq "N3: retry issues one gsd Set" "1" "$(grep -c 'Properties.Set' "$SET_LOG" || true)"
assert_file "N3: retry writes 7" "$RAW_FILE" "7"
assert_absent "N3: handoff consumed after retry" "$HANDOFF_SUSPEND_FILE"
assert_absent "N3: resume flag consumed after retry" "$HANDOFF_RESUME_FILE"

# N4. restore_state()'s own lock contention must DEFER, never return success.
reset_case
isolate_retry_generation
write_state 7
write_handoff_suspend 7
write_handoff_resume
export STUB_FLOCK_FAIL_FD=201 STUB_FLOCK_FAIL_COUNT=1
rc="$(run_fn_rc handle_resume)"
unset STUB_FLOCK_FAIL_FD STUB_FLOCK_FAIL_COUNT
wait 2> /dev/null || true
assert_eq "N4: restore lock contention returns DEFER (2)" "2" "$rc"
assert_present "N4: resume flag retained" "$HANDOFF_RESUME_FILE"
assert_file "N4: state retained" "$STATE_FILE" "7"
assert_file "N4: LED untouched" "$RAW_FILE" "42"
assert_eq "N4: no gsd write while locked out" "0" "$(grep -c 'Properties.Set' "$SET_LOG" || true)"
if grep -q 'restore deferred: state lock busy' "$DAEMON_ERR"; then
    ok "N4: restore lock contention is logged as deferred"
else
    bad "N4: no restore deferral log (stderr: $(cat "$DAEMON_ERR"))"
fi
: > "$SET_LOG"
rc="$(run_fn_rc handle_resume)"
assert_eq "N4: retry once the lock is free returns DONE" "0" "$rc"
assert_eq "N4: retry issues one gsd Set" "1" "$(grep -c 'Properties.Set' "$SET_LOG" || true)"
assert_file "N4: retry writes 7" "$RAW_FILE" "7"
assert_absent "N4: state consumed after retry" "$STATE_FILE"
assert_absent "N4: resume flag consumed after retry" "$HANDOFF_RESUME_FILE"

# N5. A zero write/finalize rc is not proof of completion.  Simulate a blank
# writing a NEW state right after finalize: verify must detect STATE_FILE and
# return DEFER instead of letting handle_resume consume the flag.
reset_case
isolate_retry_generation
write_state 7
write_handoff_suspend 7
write_handoff_resume
_orig_finalize_n5="$(declare -f finalize_restore)"
declare -f finalize_restore | sed '1s/^finalize_restore ()/real_finalize_n5 ()/' > "$TMP_DIR/real_finalize_n5.def"
# shellcheck disable=SC1090
source "$TMP_DIR/real_finalize_n5.def"
_orig_schedule_n5="$(declare -f schedule_restore_retries)"
# Keep the injected state in place for the assertions; retry scheduling itself
# is covered by the other cases.
schedule_restore_retries() { :; }
finalize_restore() {
    real_finalize_n5 "$@"
    local frc=$?
    printf '9\n' > "$STATE_FILE" # a blank saves a newer value after finalize
    return "$frc"
}
rc="$(run_fn_rc handle_resume)"
eval "$_orig_finalize_n5"
eval "$_orig_schedule_n5"
assert_eq "N5: lingering STATE after a zero-rc write returns DEFER (2)" "2" "$rc"
assert_file "N5: newer state 9 is not consumed" "$STATE_FILE" "9"
assert_present "N5: resume flag retained" "$HANDOFF_RESUME_FILE"
assert_eq "N5: gsd did write the saved 7" "1" "$(grep -c 'Properties.Set' "$SET_LOG" || true)"
if grep -q 'STATE/PENDING still exists; not completed' "$DAEMON_ERR"; then
    ok "N5: incomplete restore is logged"
else
    bad "N5: no 'not completed' log (stderr: $(cat "$DAEMON_ERR"))"
fi

# N6. A zero write rc with a mismatching readback is a FAILURE, not success;
# Verify the staged value before finalization can consume it.
reset_case
isolate_retry_generation
write_handoff_suspend 7
write_handoff_resume
_orig_set_brightness_n6="$(declare -f set_brightness)"
declare -f set_brightness | sed '1s/^set_brightness ()/real_set_brightness_n6 ()/' > "$TMP_DIR/real_set_brightness_n6.def"
# shellcheck disable=SC1090
source "$TMP_DIR/real_set_brightness_n6.def"
set_brightness() {
    real_set_brightness_n6 "$@"
    local brc=$?
    printf '42\n' > "$FAKE_SYSFS" # physical LED changed, UPower still shows 7
    return "$brc"
}
rc="$(run_fn_rc handle_resume)"
eval "$_orig_set_brightness_n6"
wait 2> /dev/null || true
assert_eq "N6: readback mismatch returns FAIL (1)" "1" "$rc"
assert_present "N6: resume flag retained" "$HANDOFF_RESUME_FILE"
assert_file "N6: mismatch rolls PENDING back to STATE" "$STATE_FILE" 7
assert_absent "N6: pending absent" "$RESTORE_PENDING_FILE"
if grep -q 'brightness readback changed before finalize' "$DAEMON_ERR"; then
    ok "N6: readback mismatch warns"
else
    bad "N6: no readback warning (stderr: $(cat "$DAEMON_ERR"))"
fi

# N7. handle_unblank() routes through handle_resume(), normalises DEFER to 0
# (so dbus-monitor's `|| log_warn` does not print a false failure), and the
# login1 monitor applies the same normalisation.
reset_case
isolate_retry_generation
write_state 30
write_handoff_suspend 30
write_handoff_resume
export STUB_FLOCK_FAIL_FD=205 STUB_FLOCK_FAIL_COUNT=3
rc="$(run_fn_rc handle_unblank)"
assert_eq "N7: handle_unblank normalises DEFER to 0" "0" "$rc"
assert_present "N7: resume flag retained on deferral" "$HANDOFF_RESUME_FILE"
assert_eq "N7: no gsd write while adoption is deferred" "0" "$(grep -c 'Properties.Set' "$SET_LOG" || true)"
if grep -q 'routing through handle_resume' "$DAEMON_ERR"; then
    ok "N7: unblank routed through handle_resume"
else
    bad "N7: unblank did not route through handle_resume"
fi
: > "$DAEMON_ERR"
if handle_unblank 2> /dev/null; then
    ok "N7: \`handle_unblank || log_warn\` sees no false failure on DEFER"
else
    bad "N7: handle_unblank still reports a false failure on DEFER"
fi
# Same rc=2 path through monitor_login1's PrepareForSleep(false) branch.
cat > "$STUB_DIR/dbus-monitor" << 'STUB'
#!/bin/sh
printf 'signal 6 sender=:1.0 -> destination=:1.1 path=/org/freedesktop/login1\n'
printf '   boolean false\n'
STUB
chmod +x "$STUB_DIR/dbus-monitor"
: > "$DAEMON_ERR"
run_fn monitor_login1
if grep -q 'login1: resume handler failed' "$DAEMON_ERR"; then
    bad "N7: login1 monitor logged a false resume failure on DEFER"
else
    ok "N7: login1 monitor does not log DEFER as a failure"
fi
rm -f "$STUB_DIR/dbus-monitor"
unset STUB_FLOCK_FAIL_FD STUB_FLOCK_FAIL_COUNT
wait 2> /dev/null || true
: > "$SET_LOG"
rc="$(run_fn_rc handle_unblank)"
assert_eq "N7: retry once the lock is free returns DONE" "0" "$rc"
assert_eq "N7: retry issues one gsd Set" "1" "$(grep -c 'Properties.Set' "$SET_LOG" || true)"
assert_file "N7: retry writes 30" "$RAW_FILE" "30"
assert_absent "N7: resume flag consumed after retry" "$HANDOFF_RESUME_FILE"

# N8. CLI and cleanup compatibility: a deferral is reported, keeps state,
# keeps the CLI's non-zero exit contract, and cleanup still exits 0.
reset_case
isolate_retry_generation
write_state 7
cli_rc=0
# Pin idle-dim off explicitly (stage-5b default is on; see the first CLI case).
cli_out="$(
    XDG_RUNTIME_DIR="$D_STATE_DIR" \
        C640_KBD_SYSFS_BRIGHTNESS="$TMP_DIR/no-sysfs-brightness" \
        C640_KBD_SYSFS_MAX="$FAKE_MAX" \
        C640_KBD_FORCE_LEGACY=0 \
        C640_KBD_ENABLE_IDLE_DIM=0 \
        STUB_FLOCK_FAIL_FD=201 STUB_FLOCK_FAIL_COUNT=1 \
        STUB_GDBUS_LOG="$GDBUS_LOG" STUB_SET_LOG="$SET_LOG" \
        STUB_ECTOOL_LOG="$TMP_DIR/ectool.log" STUB_FLOCK_DIR="$FLOCK_DIR" \
        STUB_RAW_FILE="$RAW_FILE" STUB_PCT_FILE="$PCT_FILE" \
        STUB_SYSFS_FILE='' \
        STUB_KBD_RAW=42 STUB_GNOME_ACTIVE=false STUB_FDO_ACTIVE=false \
        "$DAEMON" --test-unblank 2> "$DAEMON_ERR"
)" || cli_rc=$?
assert_eq "N8: CLI --test-unblank keeps a non-zero exit on DEFER" "1" "$cli_rc"
if grep -q 'simulated unblank: restore deferred (rc=2); state kept for retry' "$DAEMON_ERR"; then
    ok "N8: CLI prints the deferred message"
else
    bad "N8: CLI did not print a deferred message (stderr: $(cat "$DAEMON_ERR"))"
fi
assert_file "N8: CLI deferral preserves state" "$STATE_FILE" "7"
assert_file "N8: CLI deferral writes nothing" "$RAW_FILE" "42"

reset_case
isolate_retry_generation
write_state 7
export STUB_FLOCK_FAIL_FD=201 STUB_FLOCK_FAIL_COUNT=1
cleanup_rc=0
(cleanup) 2> "$DAEMON_ERR" || cleanup_rc=$?
unset STUB_FLOCK_FAIL_FD STUB_FLOCK_FAIL_COUNT
wait 2> /dev/null || true
assert_eq "N8: cleanup still exits 0 on DEFER" "0" "$cleanup_rc"
if grep -q 'cleanup restore not completed (rc=2); state kept for retry' "$DAEMON_ERR"; then
    ok "N8: cleanup logs 'not completed' for a deferral"
else
    bad "N8: cleanup did not log 'not completed' (stderr: $(cat "$DAEMON_ERR"))"
fi
assert_file "N8: cleanup deferral preserves state" "$STATE_FILE" "7"

# N9 (P2). handle_unblank()'s no-flag path must treat restore_state()'s
# RC_DEFER as a retryable outcome: log "restore deferred" (INFO), never
# "restore failed".  An active ScreenSaver is a normal source of DEFER.
reset_case
isolate_retry_generation
write_state 7
export STUB_GNOME_ACTIVE=true
# Suppress scheduled retries so this case observes only the first attempt.
_orig_schedule_n9="$(declare -f schedule_restore_retries)"
schedule_restore_retries() { :; }
run_fn handle_unblank
eval "$_orig_schedule_n9"
export STUB_GNOME_ACTIVE=false
wait 2> /dev/null || true
assert_file "N9: no-flag DEFER keeps state for retry" "$STATE_FILE" "7"
assert_eq "N9: no-flag DEFER writes nothing" "0" "$(grep -c 'Properties.Set' "$SET_LOG" || true)"
if grep -q 'unblank: restore failed' "$DAEMON_ERR"; then
    bad "N9: no-flag DEFER logged a false 'restore failed'"
else
    ok "N9: no-flag DEFER does not log 'restore failed'"
fi
if grep -q 'unblank: restore deferred (rc=2); state kept for retry' "$DAEMON_ERR"; then
    ok "N9: no-flag DEFER logs 'restore deferred'"
else
    bad "N9: no-flag DEFER missing 'restore deferred' log (stderr: $(cat "$DAEMON_ERR"))"
fi

# N10 (P3.1). log_warn_once must work from subshells: the sampler re-enters
# handle_resume every 5s, so a stale invalid handoff must warn once, not on
# every poll.  An in-process array cannot do this (subshell changes are lost).
reset_case
isolate_retry_generation
write_handoff_suspend "not-a-number"
write_handoff_resume
rc1="$(run_fn_rc handle_resume)"
cp "$DAEMON_ERR" "$TMP_DIR/n10-first.err"
rc2="$(run_fn_rc handle_resume)"
assert_eq "N10: first invalid-handoff poll returns FAIL" "1" "$rc1"
assert_eq "N10: second invalid-handoff poll returns FAIL" "1" "$rc2"
assert_eq "N10: invalid-handoff warning emitted exactly once across subshells" "1" "$(grep -c 'suspend handoff invalid' "$TMP_DIR/n10-first.err" || true)"
assert_eq "N10: no repeat warning on the next poll" "0" "$(grep -c 'suspend handoff invalid' "$DAEMON_ERR" || true)"

# ==========================================================================
# Phase 3 (6th re-review #3).  save_state now has an explicit rc and a bounded
# lock wait; handle_blank must not switch the LED off unless a copy of the new
# brightness was persisted.  These cases exercise both the rc contract and the
# two-process contention that used to be silently skipped.
# ==========================================================================

# P6-1. Successful save: rc=0 and the value is on disk.
reset_case
printf '30\n' > "$RAW_FILE"
printf '30\n' > "$FAKE_SYSFS"
rc="$(run_fn_rc save_state)"
assert_eq "P6-1: save_state success rc=0" "0" "$rc"
assert_file "P6-1: saved value is 30" "$STATE_FILE" "30"

# P6-2. flock failure: rc=1 (NOT a silent success) and no state is written.
reset_case
printf '30\n' > "$RAW_FILE"
printf '30\n' > "$FAKE_SYSFS"
export STUB_FLOCK_FAIL_FD=200 STUB_FLOCK_FAIL_COUNT=1
rc="$(run_fn_rc save_state)"
unset STUB_FLOCK_FAIL_FD STUB_FLOCK_FAIL_COUNT
assert_eq "P6-2: lock failure rc=1" "1" "$rc"
assert_absent "P6-2: no state written on lock failure" "$STATE_FILE"

# P6-3. Value selection failure: rc=2 (distinct from lock failure).
reset_case
_orig_get_brightness_p63="$(declare -f get_brightness)"
get_brightness() { printf 'garbage\n'; }
rc="$(run_fn_rc save_state)"
eval "$_orig_get_brightness_p63"
assert_eq "P6-3: selection failure rc=2" "2" "$rc"
assert_absent "P6-3: no state written on selection failure" "$STATE_FILE"

# P6-4. Bounded wait really waits: a background holder owns STATE_LOCK for
# 0.3s; save_state must use flock -w on fd 200 and succeed after it leaves.
reset_case
printf '30\n' > "$RAW_FILE"
printf '30\n' > "$FAKE_SYSFS"
export STUB_FLOCK_LOG="$FLOCK_LOG"
: > "$FLOCK_LOG"
P64_HOLDER_MARKER="$TMP_DIR/p64-holder"
rm -f "$P64_HOLDER_MARKER"
(
    exec 200> "$STATE_LOCK" || exit 1
    flock -n 200 || exit 1
    : > "$P64_HOLDER_MARKER"
    /bin/sleep 0.3
) &
holder=$!
for ((i = 0; i < 100; i++)); do
    [ -f "$P64_HOLDER_MARKER" ] && break
    /bin/sleep 0.01
done
assert_present "P6-4: background holder owns the lock" "$P64_HOLDER_MARKER"
rc="$(run_fn_rc save_state)"
wait "$holder" 2> /dev/null || true
assert_eq "P6-4: save_state waited and succeeded" "0" "$rc"
assert_file "P6-4: value saved after wait" "$STATE_FILE" "30"
if grep -q 'flock fd=200 .* op=w' "$FLOCK_LOG"; then
    ok "P6-4: save_state used flock -w on fd 200"
else
    bad "P6-4: no bounded-wait flock record: $(cat "$FLOCK_LOG")"
fi
export STUB_FLOCK_LOG=/dev/null

# P6-5. Bounded wait timeout: lock stays busy past the limit -> rc=1, no write.
reset_case
printf '30\n' > "$RAW_FILE"
printf '30\n' > "$FAKE_SYSFS"
export C640_KBD_SAVE_LOCK_WAIT=1
P65_HOLDER_MARKER="$TMP_DIR/p65-holder"
rm -f "$P65_HOLDER_MARKER"
(
    exec 200> "$STATE_LOCK" || exit 1
    flock -n 200 || exit 1
    : > "$P65_HOLDER_MARKER"
    /bin/sleep 3
) &
holder=$!
for ((i = 0; i < 100; i++)); do
    [ -f "$P65_HOLDER_MARKER" ] && break
    /bin/sleep 0.01
done
assert_present "P6-5: background holder owns the lock" "$P65_HOLDER_MARKER"
rc="$(run_fn_rc save_state)"
export C640_KBD_SAVE_LOCK_WAIT=2
wait "$holder" 2> /dev/null || true
assert_eq "P6-5: lock timeout rc=1" "1" "$rc"
assert_absent "P6-5: no state written on timeout" "$STATE_FILE"

# P6-6. The core regression: when EVERY save attempt fails, handle_blank must
# leave the LED on (RAW unchanged), write no state, emit no gsd Set 0, and WARN.
reset_case
printf '30\n' > "$RAW_FILE"
printf '30\n' > "$FAKE_SYSFS"
: > "$SET_LOG"
export STUB_FLOCK_FAIL_FD=200 STUB_FLOCK_FAIL_COUNT=9
rc="$(STUB_GNOME_ACTIVE=true run_fn_rc handle_blank)"
unset STUB_FLOCK_FAIL_FD STUB_FLOCK_FAIL_COUNT
assert_eq "P6-6: handle_blank propagates save failure" "1" "$rc"
assert_file "P6-6: LED left ON (raw still 30)" "$RAW_FILE" "30"
assert_absent "P6-6: no state file" "$STATE_FILE"
assert_eq "P6-6: no gsd Set 0" "0" "$(grep -c 'Properties.Set' "$SET_LOG" || true)"
if grep -q 'brightness NOT saved' "$DAEMON_ERR"; then
    ok "P6-6: WARN explains why the LED stayed on"
else
    bad "P6-6: missing NOT-saved WARN (stderr: $(cat "$DAEMON_ERR"))"
fi
assert_file "P6-6: captured value kept in last-user cache" "$LAST_USER_FILE" "30"
printf '30\n' > "$FAKE_SYSFS"
export STUB_GNOME_ACTIVE=true STUB_FDO_ACTIVE=true
run_fn sample_brightness_once
wait 2> /dev/null || true
assert_file "P6-6: later blank tick preserves LED without saved state" "$FAKE_SYSFS" "30"
assert_eq "P6-6: later blank tick does not write" "0" "$(grep -c . "$SET_LOG" || true)"
export STUB_GNOME_ACTIVE=false STUB_FDO_ACTIVE=false

# P6-7. Positive timing proof: the first save fails, the retry with the
# pre-blank snapshot succeeds, and only then is set_brightness 0 called.
reset_case
printf '30\n' > "$RAW_FILE"
printf '30\n' > "$FAKE_SYSFS"
: > "$ORDER_FILE"
export STUB_FLOCK_FAIL_FD=200 STUB_FLOCK_FAIL_COUNT=1
_orig_set_p67="$(declare -f set_brightness)"
declare -f set_brightness | sed '1s/^set_brightness ()/real_set_brightness_p67 ()/' > "$TMP_DIR/real_set_brightness_p67.def"
# shellcheck disable=SC1090
source "$TMP_DIR/real_set_brightness_p67.def"
set_brightness() {
    if [ "${1:-}" = "0" ]; then
        cat "$STATE_FILE" > "$ORDER_FILE" 2> /dev/null || true
    fi
    real_set_brightness_p67 "$@"
}
STUB_GNOME_ACTIVE=true run_fn handle_blank
eval "$_orig_set_p67"
unset STUB_FLOCK_FAIL_FD STUB_FLOCK_FAIL_COUNT
assert_file "P6-7: state held 30 when LED went off" "$ORDER_FILE" "30"
assert_file "P6-7: saved value is 30" "$STATE_FILE" "30"
assert_file "P6-7: LED finally off" "$RAW_FILE" "0"

# P6-8. Two processes: a restore holds STATE_LOCK while probing ScreenSaver;
# a blank arrives and must wait for the lock, save its new value, and only
# then switch the LED off.  PENDING must be consumed by the restore's finalize.
reset_case
write_state 7
printf '30\n' > "$RAW_FILE"
printf '30\n' > "$FAKE_SYSFS"
: > "$ORDER_FILE"
: > "$SET_LOG"
isolate_retry_generation
P68_PROBE_MARKER="$TMP_DIR/p68-in-probe"
P68_RESTORE_WRITTEN_MARKER="$TMP_DIR/p68-restore-written"
rm -f "$P68_PROBE_MARKER" "$P68_RESTORE_WRITTEN_MARKER"
_orig_sched_p68="$(declare -f schedule_restore_retries)"
schedule_restore_retries() { :; }
_orig_tristate_p68="$(declare -f screensaver_tristate)"
screensaver_tristate() {
    : > "$P68_PROBE_MARKER"
    /bin/sleep 0.3
    printf 'inactive\n'
}
_orig_set_p68="$(declare -f set_brightness)"
declare -f set_brightness | sed '1s/^set_brightness ()/real_set_brightness_p68 ()/' > "$TMP_DIR/real_set_brightness_p68.def"
# shellcheck disable=SC1090
source "$TMP_DIR/real_set_brightness_p68.def"
set_brightness() {
    if [ "${1:-}" = "0" ]; then
        # Deterministic gate: the blank's off must be the last writer, as in a
        # real re-blank race.  Wait for the in-flight restore's write of 7 to
        # actually land instead of a fixed sleep that a loaded CI can outrun.
        local waited=0
        while [ ! -e "$P68_RESTORE_WRITTEN_MARKER" ]; do
            if [ "$waited" -ge 100 ]; then
                bad "P6-8: restore write of 7 never landed within 1s; blank off would race"
                break
            fi
            /bin/sleep 0.01
            waited=$((waited + 1))
        done
        cat "$STATE_FILE" > "$ORDER_FILE" 2> /dev/null || true
    fi
    real_set_brightness_p68 "$@"
    if [ "${1:-}" = "7" ]; then
        # The restore's write completed; release the blank's gate only after
        # the real writer has returned (not merely after it was called).
        : > "$P68_RESTORE_WRITTEN_MARKER"
    fi
}
(
    restore_state
) 2> "$TMP_DIR/p68-restore.err" &
restore_pid=$!
for ((i = 0; i < 100; i++)); do
    [ -f "$P68_PROBE_MARKER" ] && break
    /bin/sleep 0.01
done
assert_present "P6-8: restore entered its slow ScreenSaver probe" "$P68_PROBE_MARKER"
# The restore child still sees inactive. The new blank now sees the re-lock.
screensaver_tristate() { echo active; }
rc="$(run_fn_rc handle_blank)"
wait "$restore_pid" 2> /dev/null || true
eval "$_orig_set_p68"
eval "$_orig_tristate_p68"
eval "$_orig_sched_p68"
assert_eq "P6-8: blank's save succeeded" "0" "$rc"
assert_file "P6-8: new value 30 persisted" "$STATE_FILE" "30"
assert_absent "P6-8: PENDING consumed by restore finalize" "$RESTORE_PENDING_FILE"
assert_file "P6-8: LED finally off (raw 0)" "$RAW_FILE" "0"
assert_file "P6-8: save happened before off" "$ORDER_FILE" "30"
if grep -q 'keeping newer blank-time state 30' "$TMP_DIR/p68-restore.err"; then
    ok "P6-8: restore kept the newer blank-time state"
else
    bad "P6-8: restore did not report keeping newer state ($(cat "$TMP_DIR/p68-restore.err"))"
fi

# P6-9. Pure contention variant: the lock is held on fd 201 (restore's fd),
# and save_state's fd 200 must still wait for it and persist the value.
reset_case
printf '22\n' > "$RAW_FILE"
printf '22\n' > "$FAKE_SYSFS"
export STUB_FLOCK_LOG="$FLOCK_LOG"
: > "$FLOCK_LOG"
P69_HOLDER_MARKER="$TMP_DIR/p69-holder"
rm -f "$P69_HOLDER_MARKER"
(
    exec 201> "$STATE_LOCK" || exit 1
    flock -n 201 || exit 1
    : > "$P69_HOLDER_MARKER"
    /bin/sleep 0.25
) &
holder=$!
for ((i = 0; i < 100; i++)); do
    [ -f "$P69_HOLDER_MARKER" ] && break
    /bin/sleep 0.01
done
assert_present "P6-9: background holder owns the lock" "$P69_HOLDER_MARKER"
rc="$(run_fn_rc save_state)"
wait "$holder" 2> /dev/null || true
assert_eq "P6-9: save under fd201 contention rc=0" "0" "$rc"
assert_file "P6-9: value saved after waiting" "$STATE_FILE" "22"
if grep -q 'flock fd=200 .* op=w' "$FLOCK_LOG"; then
    ok "P6-9: contending save used bounded wait on fd 200"
else
    bad "P6-9: no fd200 bounded-wait record: $(cat "$FLOCK_LOG")"
fi
export STUB_FLOCK_LOG=/dev/null

# P6-10. All retries failed, but the last-user cache (with metadata) keeps the
# captured value usable: a later blank with the lock free saves it correctly.
reset_case
write_last_user 0 manual0
printf '30\n' > "$RAW_FILE"
printf '30\n' > "$FAKE_SYSFS"
printf '0\n' > "$PCT_FILE"
export STUB_FLOCK_FAIL_FD=200 STUB_FLOCK_FAIL_COUNT=9
rc="$(STUB_GNOME_ACTIVE=true run_fn_rc handle_blank)"
unset STUB_FLOCK_FAIL_FD STUB_FLOCK_FAIL_COUNT
assert_eq "P6-10: first blank cannot save" "1" "$rc"
assert_file "P6-10: LED left on after failed save" "$RAW_FILE" "30"
assert_absent "P6-10: no state after failed save" "$STATE_FILE"
assert_file "P6-10: captured 0 kept in cache" "$LAST_USER_FILE" "0"
if grep -q 'source=manual0' "$LAST_USER_META_FILE"; then
    ok "P6-10: cache metadata records manual0"
else
    bad "P6-10: cache metadata lost source: $(cat "$LAST_USER_META_FILE")"
fi
rc="$(STUB_GNOME_ACTIVE=true run_fn_rc handle_blank)"
assert_eq "P6-10: later blank saves from cache" "0" "$rc"
assert_file "P6-10: rescued value 0 persisted" "$STATE_FILE" "0"
assert_file "P6-10: LED finally off" "$RAW_FILE" "0"

# P6-11. The CLI --test-blank entry point must propagate a save failure.
reset_case
printf '30\n' > "$RAW_FILE"
printf '30\n' > "$FAKE_SYSFS"
cli_rc=0
# Pin idle-dim off explicitly (stage-5b default is on; see the first CLI case).
cli_out="$(
    XDG_RUNTIME_DIR="$D_STATE_DIR" \
        C640_KBD_SYSFS_BRIGHTNESS="$FAKE_SYSFS" \
        C640_KBD_SYSFS_MAX="$FAKE_MAX" \
        C640_KBD_ENABLE_IDLE_DIM=0 \
        STUB_FLOCK_DIR="$FLOCK_DIR" STUB_FLOCK_FAIL_FD=200 STUB_FLOCK_FAIL_COUNT=1 \
        STUB_FLOCK_LOG=/dev/null \
        STUB_GDBUS_LOG="$GDBUS_LOG" STUB_SET_LOG="$SET_LOG" \
        STUB_ECTOOL_LOG="$TMP_DIR/ectool.log" \
        STUB_RAW_FILE="$RAW_FILE" STUB_PCT_FILE="$PCT_FILE" \
        STUB_SYSFS_FILE='' \
        STUB_KBD_RAW=42 STUB_GNOME_ACTIVE=false STUB_FDO_ACTIVE=false \
        "$DAEMON" --test-blank 2> "$DAEMON_ERR"
)" || cli_rc=$?
assert_eq "P6-11: CLI --test-blank propagates save failure" "1" "$cli_rc"
assert_file "P6-11: LED unchanged on CLI failure" "$RAW_FILE" "30"
assert_absent "P6-11: no state on CLI failure" "$STATE_FILE"
if grep -q 'simulated blank: save failed' "$DAEMON_ERR"; then
    ok "P6-11: CLI reports the save failure"
else
    bad "P6-11: CLI error message missing: $(cat "$DAEMON_ERR")"
fi

# P6-12. Regression: the existing mid-restore blank (test #12) and the
# PENDING guard still behave identically with the rc-bearing save_state.
reset_case
write_state 7
isolate_retry_generation
_orig_set_p612="$(declare -f set_brightness)"
declare -f set_brightness | sed '1s/^set_brightness ()/real_set_brightness_p612 ()/' > "$TMP_DIR/real_set_brightness_p612.def"
# shellcheck disable=SC1090
source "$TMP_DIR/real_set_brightness_p612.def"
set_brightness() {
    printf '5\n' > "$LAST_USER_FILE"
    save_state
    real_set_brightness_p612 "$@"
}
run_fn restore_state
eval "$_orig_set_p612"
assert_file "P6-12: mid-restore blank still saved 5" "$STATE_FILE" "5"
assert_file "P6-12: restore still wrote 7" "$RAW_FILE" "7"

reset_case
write_state 7
printf '9\n' > "$RESTORE_PENDING_FILE"
rc="$(run_fn_rc restore_state)"
assert_eq "P6-12: PENDING guard still defers restore" "2" "$rc"
assert_file "P6-12: staged PENDING value preserved" "$RESTORE_PENDING_FILE" "9"
assert_file "P6-12: guarded restore writes nothing" "$RAW_FILE" "42"

# P7-1. Finding #1 regression: handle_blank must save the PRE-BLANK snapshot on
# its FIRST attempt.  GNOME/firmware may drop the LED to 0 between the first
# sample and a second, un-parameterised save_state(): that second sample would
# see a blank-side 0 and fall back to the stale cache (8), losing the freshly
# set 30.  A file-backed counter is mandatory because compute_save_brightness
# calls get_brightness inside command substitutions (a shell variable would be
# lost in each subshell).
reset_case
printf '30\n' > "$RAW_FILE"
printf '30\n' > "$PCT_FILE"
write_last_user 8 nonzero
: > "$SET_LOG"
: > "$ORDER_FILE"
P7_GET_LOG="$TMP_DIR/p7-get-log"
: > "$P7_GET_LOG"
_orig_get_p71="$(declare -f get_brightness)"
get_brightness() {
    local n
    # The active lock also arms guards. Their post-write LED checks are
    # independent of the pre-blank sample counted here.
    if [ -s "$ORDER_FILE" ]; then
        printf '0\n'
        return
    fi
    n="$(grep -c . "$P7_GET_LOG" 2> /dev/null || true)"
    n="${n:-0}"
    n=$((n + 1))
    printf '%s\n' "$n" >> "$P7_GET_LOG"
    if [ "$n" -eq 1 ]; then
        printf '30\n'
    else
        printf '0\n'
    fi
}
_orig_set_p71="$(declare -f set_brightness)"
declare -f set_brightness | sed '1s/^set_brightness ()/real_set_brightness_p71 ()/' > "$TMP_DIR/real_set_brightness_p71.def"
# shellcheck disable=SC1090
source "$TMP_DIR/real_set_brightness_p71.def"
set_brightness() {
    if [ "${1:-}" = "0" ]; then
        cat "$STATE_FILE" > "$ORDER_FILE" 2> /dev/null || true
    fi
    real_set_brightness_p71 "$@"
}
rc="$(STUB_GNOME_ACTIVE=true run_fn_rc handle_blank)"
eval "$_orig_set_p71"
eval "$_orig_get_p71"
wait 2> /dev/null || true
assert_eq "P7-1: handle_blank rc=0" "0" "$rc"
assert_file "P7-1: pre-blank 30 saved, not stale cache 8" "$STATE_FILE" "30"
assert_file "P7-1: state held 30 when LED went off" "$ORDER_FILE" "30"
assert_file "P7-1: LED finally off" "$RAW_FILE" "0"
assert_eq "P7-1: exactly one gsd Properties.Set" "1" "$(grep -c 'Properties.Set' "$SET_LOG" || true)"
if grep -q 'int32 0' "$SET_LOG"; then
    ok "P7-1: the single gsd write is int32 0"
else
    bad "P7-1: gsd write is not int32 0: $(cat "$SET_LOG")"
fi
assert_eq "P7-1: no UPower direct write (single writer)" "0" "$(grep -c 'UPower.SetBrightness' "$SET_LOG" || true)"
assert_eq "P7-1: brightness sampled exactly once" "1" "$(grep -c . "$P7_GET_LOG" || true)"

# P6-13. Finding #2: an EMPTY STATE_FILE is not a valid copy.  save_state must
# self-heal it before handle_blank switches the LED off.
reset_case
printf '30\n' > "$RAW_FILE"
printf '30\n' > "$FAKE_SYSFS"
: > "$STATE_FILE"
: > "$SET_LOG"
rc="$(STUB_GNOME_ACTIVE=true run_fn_rc handle_blank)"
wait 2> /dev/null || true
assert_eq "P6-13: empty state self-healed, rc=0" "0" "$rc"
assert_file "P6-13: saved brightness 30" "$STATE_FILE" "30"
assert_file "P6-13: LED off" "$RAW_FILE" "0"

# P6-14. Non-numeric state is likewise invalid and gets atomically replaced.
reset_case
printf '30\n' > "$RAW_FILE"
printf '30\n' > "$FAKE_SYSFS"
write_state not-an-integer
: > "$SET_LOG"
rc="$(STUB_GNOME_ACTIVE=true run_fn_rc handle_blank)"
wait 2> /dev/null || true
assert_eq "P6-14: non-numeric state self-healed, rc=0" "0" "$rc"
assert_file "P6-14: saved brightness 30" "$STATE_FILE" "30"
assert_file "P6-14: LED off" "$RAW_FILE" "0"
if grep -q 'replacing invalid saved brightness' "$DAEMON_ERR"; then
    ok "P6-14: WARN explains the replacement"
else
    bad "P6-14: missing replacement WARN: $(cat "$DAEMON_ERR")"
fi

# P6-15. Multi-line JSON is not a brightness value.
reset_case
printf '30\n' > "$RAW_FILE"
printf '30\n' > "$FAKE_SYSFS"
printf '{"brightness":30}\n{"brightness":8}\n' > "$STATE_FILE"
rc="$(STUB_GNOME_ACTIVE=true run_fn_rc handle_blank)"
wait 2> /dev/null || true
assert_eq "P6-15: multi-line state self-healed, rc=0" "0" "$rc"
assert_file "P6-15: saved brightness 30" "$STATE_FILE" "30"

# P6-15b. Binary bytes after a valid prefix must not be accepted either.
reset_case
printf '30\n' > "$RAW_FILE"
printf '30\n' > "$FAKE_SYSFS"
printf '30\377\376\n' > "$STATE_FILE"
rc="$(STUB_GNOME_ACTIVE=true run_fn_rc handle_blank)"
wait 2> /dev/null || true
assert_eq "P6-15b: binary state self-healed, rc=0" "0" "$rc"
assert_file "P6-15b: saved brightness 30" "$STATE_FILE" "30"

# P6-16. First-wins still protects a VALID existing copy (8), both for a direct
# save and for the blank path.
reset_case
printf '30\n' > "$RAW_FILE"
printf '30\n' > "$FAKE_SYSFS"
write_state 8
rc="$(run_fn_rc save_state)"
assert_eq "P6-16: first-wins save rc=0" "0" "$rc"
assert_file "P6-16: valid state 8 not overwritten" "$STATE_FILE" "8"
rc="$(STUB_GNOME_ACTIVE=true run_fn_rc handle_blank)"
wait 2> /dev/null || true
assert_eq "P6-16: handle_blank rc=0 with valid state" "0" "$rc"
assert_file "P6-16: state still 8 after blank" "$STATE_FILE" "8"
assert_file "P6-16: LED off" "$RAW_FILE" "0"

# P6-17. A genuine write failure (mktemp fails) must NOT be mistaken for a
# valid copy: save_state returns 2 through all retries, so handle_blank keeps
# the LED on and leaves the corrupt state untouched.
reset_case
printf '30\n' > "$RAW_FILE"
printf '30\n' > "$FAKE_SYSFS"
write_state not-an-integer
printf '#!/bin/sh\nexit 1\n' > "$STUB_DIR/mktemp"
chmod +x "$STUB_DIR/mktemp"
rc="$(STUB_GNOME_ACTIVE=true run_fn_rc handle_blank)"
rm -f "$STUB_DIR/mktemp"
wait 2> /dev/null || true
assert_eq "P6-17: write failure propagates rc=2" "2" "$rc"
assert_file "P6-17: invalid state left untouched" "$STATE_FILE" "not-an-integer"
assert_file "P6-17: LED left ON (raw still 30)" "$RAW_FILE" "30"

# P6-18. captured=0 is a real value, not an empty sampling failure: self-heal
# must publish exactly "0" (the manual0 cache plus gsd pct 0 makes live 30 a
# transient blank-side residue).
reset_case
printf '30\n' > "$RAW_FILE"
printf '30\n' > "$FAKE_SYSFS"
printf '0\n' > "$PCT_FILE"
write_state garbage
write_last_user 0 manual0
rc="$(STUB_GNOME_ACTIVE=true run_fn_rc handle_blank)"
wait 2> /dev/null || true
assert_eq "P6-18: captured 0 saved, rc=0" "0" "$rc"
assert_file "P6-18: state exactly 0" "$STATE_FILE" "0"
assert_file "P6-18: LED off" "$RAW_FILE" "0"

# P6-19. Backstop: restore_state still discards an externally corrupted value
# (the self-healing writer never produces one, but recovery must stay safe).
reset_case
write_state garbage
rc="$(run_fn_rc restore_state)"
assert_eq "P6-19: restore of invalid state is a safe no-op" "0" "$rc"
assert_absent "P6-19: invalid state removed" "$STATE_FILE"

# P2-c. The unblank guard is a THIRD writer outside RESUME_LOCK/STATE_LOCK.
# It must not re-apply the restored value after a POST-restore user change.
# Set up a real successful restore first so the last-user record can carry the
# matching restore generation (that stamp is what makes it post-restore).
reset_case
write_state 30
printf '30\n' > "$RAW_FILE"
run_fn restore_state
write_last_user 50 nonzero
printf '50\n' > "$RAW_FILE"
printf '50\n' > "$FAKE_SYSFS"
printf '50\n' > "$PCT_FILE"
: > "$SET_LOG" # discard the setup restore's write
run_fn guard_unblank 30
wait 2> /dev/null || true
assert_file "P2-c: guard keeps the user's post-restore brightness 50" "$RAW_FILE" "50"
assert_eq "P2-c: guard issued no gsd write" "0" "$(grep -c 'Properties.Set' "$SET_LOG" || true)"
if grep -q 'post-restore cache agree' "$DAEMON_ERR"; then
    ok "P2-c: guard logs that it deferred to user intent"
else
    bad "P2-c: no user-choice log (stderr: $(cat "$DAEMON_ERR"))"
fi

# P2-c (b). A stamped last-user record is sufficient even when the LED currently
# disagrees with gsd (backend glitch); no write may follow.
reset_case
write_state 30
printf '30\n' > "$RAW_FILE"
run_fn restore_state
write_last_user 50 nonzero
printf '42\n' > "$RAW_FILE"
printf '42\n' > "$FAKE_SYSFS"
printf '50\n' > "$PCT_FILE"
: > "$SET_LOG"
run_fn guard_unblank 30
wait 2> /dev/null || true
assert_file "P2-c: post-restore cache alone blocks a re-set" "$RAW_FILE" "42"
assert_eq "P2-c: no write from the stamped-cache case" "0" "$(grep -c 'Properties.Set' "$SET_LOG" || true)"
if grep -q 'recorded after restore' "$DAEMON_ERR"; then
    ok "P2-c: stamped cache is logged as user intent"
else
    bad "P2-c: no stamped-cache log (stderr: $(cat "$DAEMON_ERR"))"
fi

# P2-c (c) -- EXPECTATION REVERSED BY FINDING #4.  gsd/LED moved to 50 while
# the last-user cache (stamped with THIS restore's generation) still holds 30.
# Inside the 5s sampler window that is genuinely AMBIGUOUS: it may be a user
# change whose cache record has not landed yet.  Re-applying 30 would override
# user intent, so the guard must leave the LED alone and only log.
reset_case
write_state 30
printf '30\n' > "$RAW_FILE"
run_fn restore_state
write_last_user 30 nonzero
printf '50\n' > "$RAW_FILE"
printf '50\n' > "$FAKE_SYSFS"
printf '50\n' > "$PCT_FILE"
: > "$SET_LOG"
run_fn guard_unblank 30
wait 2> /dev/null || true
assert_file "P2-c: ambiguous change keeps the user's brightness 50" "$RAW_FILE" "50"
assert_eq "P2-c: ambiguous change issues no gsd write" "0" "$(grep -c 'Properties.Set' "$SET_LOG" || true)"
if grep -q 'ambiguous' "$DAEMON_ERR" && grep -q 'no write' "$DAEMON_ERR"; then
    ok "P2-c: ambiguous change is logged as no-write"
else
    bad "P2-c: no ambiguous/no-write log (stderr: $(cat "$DAEMON_ERR"))"
fi

# P2-c (c2). Same 5s ambiguity with NO last-user record at all: with no gsd
# positive evidence (gsd moved to 50), the guard must fail closed as well.
reset_case
write_state 30
printf '30\n' > "$RAW_FILE"
run_fn restore_state
printf '50\n' > "$RAW_FILE"
printf '50\n' > "$FAKE_SYSFS"
printf '50\n' > "$PCT_FILE"
: > "$SET_LOG"
run_fn guard_unblank 30
wait 2> /dev/null || true
assert_file "P2-c: no-cache ambiguous change keeps brightness 50" "$RAW_FILE" "50"
assert_eq "P2-c: no-cache ambiguous change issues no write" "0" "$(grep -c 'Properties.Set' "$SET_LOG" || true)"

# P2-1 (reviewer A). A 6->8 change made <5s before blank leaves the sampler
# cache at 6 while STATE_FILE holds 8.  That stale cache must NOT be mistaken
# for a new post-restore user choice: a lost restore is still repaired.
reset_case
write_last_user 6 nonzero
write_state 8
printf '8\n' > "$RAW_FILE"
run_fn restore_state
printf '6\n' > "$RAW_FILE"
printf '6\n' > "$FAKE_SYSFS"
printf '8\n' > "$PCT_FILE"
run_fn guard_unblank 8
wait 2> /dev/null || true
assert_file "P2-1: stale 6 cache cannot block repair of lost restore 8" "$RAW_FILE" "8"
if grep -q 're-setting' "$DAEMON_ERR"; then
    ok "P2-1: stale-cache case re-sets the restored value"
else
    bad "P2-1: no re-set log (stderr: $(cat "$DAEMON_ERR"))"
fi

# P2-c (d). A genuine lost restore (cache still 30, gsd still wants 30, but
# the LED is 10) is still repaired by the guard.
reset_case
write_last_user 30 nonzero
printf '30\n' > "$PCT_FILE"
printf '10\n' > "$RAW_FILE"
printf '10\n' > "$FAKE_SYSFS"
run_fn guard_unblank 30
wait 2> /dev/null || true
assert_file "P2-c: guard still repairs a genuinely lost restore" "$RAW_FILE" "30"
if grep -q 'Properties.Set' "$SET_LOG"; then
    ok "P2-c: genuine mismatch still triggers a guard write"
else
    bad "P2-c: guard no longer repairs a lost restore (SET_LOG: $(cat "$SET_LOG"))"
fi

# --- Finding #4: generation is a real writer gate ---------------------------

# F4-1. G1 unblank guard is pending in the controllable sleep gate; a second
# blank/unblank cycle completes a G2 restore of 70.  When G1 wakes it must do
# ZERO writes and leave the newer restore intact.
reset_case
write_state 30
printf '30\n' > "$RAW_FILE"
run_fn restore_state
g1="$(cat "$RESTORE_GEN_FILE" 2> /dev/null || echo '')"
assert_eq "F4-1: first restore established G1" "1" "$g1"
start_gated_guard guard_unblank 30
assert_eq "F4-1: both unblank guard delays gated" "0.3,0.9," "$GUARD_STARTED"
write_state 70
printf '70\n' > "$RAW_FILE"
run_fn restore_state
g2="$(cat "$RESTORE_GEN_FILE" 2> /dev/null || echo '')"
assert_eq "F4-1: second restore advanced G1 to G2" "2" "$g2"
: > "$SET_LOG"
release_guards
assert_file "F4-1: G2 value survives stale G1 guard" "$RAW_FILE" "70"
assert_eq "F4-1: stale G1 guard issued zero writes" "0" "$(grep -c 'Properties.Set' "$SET_LOG" || true)"
if grep -q 'generation superseded' "$GUARD_ERR"; then
    ok "F4-1: superseded generation is logged"
else
    bad "F4-1: no generation-superseded log (stderr: $(cat "$GUARD_ERR"))"
fi

# F4-2. Same interleaving, but the 5s sampler has already recorded the G2
# value with a G2 stamp.  The G1 guard must not overwrite either the G2 cache
# or the G2 restore, even though lu != saved would normally look like intent.
reset_case
write_state 30
printf '30\n' > "$RAW_FILE"
run_fn restore_state
g1="$(cat "$RESTORE_GEN_FILE" 2> /dev/null || echo '')"
assert_eq "F4-2: first restore established G1" "1" "$g1"
start_gated_guard guard_unblank 30
assert_eq "F4-2: both unblank guard delays gated" "0.3,0.9," "$GUARD_STARTED"
write_state 70
printf '70\n' > "$RAW_FILE"
run_fn restore_state
write_last_user 70 nonzero
g2="$(cat "$RESTORE_GEN_FILE" 2> /dev/null || echo '')"
assert_eq "F4-2: sampler cache stamped with G2" "2" "$(last_user_restore_gen)"
: > "$SET_LOG"
release_guards
assert_file "F4-2: G2 cache value survives stale G1 guard" "$RAW_FILE" "70"
assert_eq "F4-2: stale G1 guard issued zero writes" "0" "$(grep -c 'Properties.Set' "$SET_LOG" || true)"
assert_eq "F4-2: G1 guard did not touch the G2 cache" "70" "$(read_last_user_brightness)"
if grep -q 'generation superseded' "$GUARD_ERR"; then
    ok "F4-2: superseded generation is logged"
else
    bad "F4-2: no generation-superseded log (stderr: $(cat "$GUARD_ERR"))"
fi

# F4-3. Final in-lock check: arm the gdbus stub so the FIRST brightness read
# after the guard wakes bumps the generation (before it reaches WRITE_LOCK).
# The guard's last check inside the lock must still cancel the write.
reset_case
write_state 30
printf '30\n' > "$RAW_FILE"
run_fn restore_state
printf '10\n' > "$RAW_FILE"
rm -f "$FAKE_SYSFS" # inject via UPower GetBrightness
printf '30\n' > "$PCT_FILE"
: > "$SET_LOG"
: > "$STUB_BUMP_FLAG"
start_gated_guard guard_unblank 30
assert_eq "F4-3: both unblank guard delays gated" "0.3,0.9," "$GUARD_STARTED"
release_guards
assert_file "F4-3: in-lock generation bump blocks the write" "$RAW_FILE" "10"
assert_eq "F4-3: no write after in-lock bump" "0" "$(grep -c 'Properties.Set' "$SET_LOG" || true)"
assert_eq "F4-3: generation actually advanced" "2" "$(cat "$RESTORE_GEN_FILE" 2> /dev/null || echo '')"
if grep -q 'superseded inside WRITE_LOCK' "$GUARD_ERR"; then
    ok "F4-3: in-lock cancellation is logged"
else
    bad "F4-3: no in-lock cancellation log (stderr: $(cat "$GUARD_ERR"))"
fi

# F4-4. G1 BLANK guard pending; a G2 restore completes while the screen is
# still reported active (explicit RESUME_ALLOW_UNKNOWN opt-in).  The stale
# blank guard must not force 0 over the newly restored 70.
reset_case
write_state 30
printf '30\n' > "$RAW_FILE"
run_fn restore_state
g1="$(cat "$RESTORE_GEN_FILE" 2> /dev/null || echo '')"
assert_eq "F4-4: first restore established G1" "1" "$g1"
export STUB_GNOME_ACTIVE=true STUB_FDO_ACTIVE=true
export C640_KBD_RESUME_ALLOW_UNKNOWN=1
start_gated_guard guard_blank
assert_eq "F4-4: both blank guard delays gated" "0.25,1.0," "$GUARD_STARTED"
write_state 70
printf '70\n' > "$RAW_FILE"
run_fn restore_state 1
: > "$SET_LOG"
release_guards
export STUB_GNOME_ACTIVE=false STUB_FDO_ACTIVE=false
export C640_KBD_RESUME_ALLOW_UNKNOWN=0
assert_file "F4-4: G2 restore survives stale G1 blank guard" "$RAW_FILE" "70"
assert_eq "F4-4: stale blank guard issued zero writes" "0" "$(grep -c 'Properties.Set' "$SET_LOG" || true)"
# Exact post-sleep string: a generic 'generation superseded' would also match
# the in-WRITE_LOCK log and could not detect removal of the post-sleep recheck.
if grep -Fq 'blank guard +0.25s: generation superseded (1 -> 2); guard cancelled' "$GUARD_ERR"; then
    ok "F4-4: stale blank guard cancellation is logged after sleep"
else
    bad "F4-4: no post-sleep blank-guard cancellation log (stderr: $(cat "$GUARD_ERR"))"
fi

# F4-5. bump_restore_gen() atomically publishes the generation and clears the
# guard's "already wrote" marker so the NEW generation's guards can write.
reset_case
printf '1\n' > "$GUARD_WRITTEN_GEN_FILE"
printf 'sentinel\n' > "$SELF_WRITE_SENTINEL_FILE"
bump_restore_gen
assert_file "F4-5: generation published atomically" "$RESTORE_GEN_FILE" "1"
assert_absent "F4-5: bump clears the guard-written marker" "$GUARD_WRITTEN_GEN_FILE"
assert_absent "F4-5: bump clears the Tier-2 sentinel" "$SELF_WRITE_SENTINEL_FILE"
if _acquire_write_lock; then
    _release_write_lock
    ok "F4-5: WRITE_LOCK re-acquirable after bump (no stale lock)"
else
    bad "F4-5: WRITE_LOCK left stale after bump"
fi

# F4-6. A guard marker for the CURRENT generation suppresses a duplicate write
# even when the LED still disagrees (the second 0.9s guard / a second event).
reset_case
write_state 30
printf '30\n' > "$RAW_FILE"
run_fn restore_state
printf '1\n' > "$GUARD_WRITTEN_GEN_FILE"
printf '10\n' > "$RAW_FILE"
printf '10\n' > "$FAKE_SYSFS"
printf '30\n' > "$PCT_FILE"
: > "$SET_LOG"
run_fn guard_unblank 30
wait 2> /dev/null || true
assert_file "F4-6: marker suppresses the duplicate re-set" "$RAW_FILE" "10"
assert_eq "F4-6: marker case issued zero writes" "0" "$(grep -c 'Properties.Set' "$SET_LOG" || true)"
if grep -q 'already re-set' "$DAEMON_ERR"; then
    ok "F4-6: duplicate suppression is logged"
else
    bad "F4-6: no duplicate-suppression log (stderr: $(cat "$DAEMON_ERR"))"
fi

# --- Phase D re-review fixes: generation gate, lock failures, torn cache ----

# F4-X (P1). A G1 retry wakes, stages PENDING, then waits for WRITE_LOCK while
# another cycle advances the generation to G2 (DONE with no write).  Acquiring
# the lock must re-check the gate and roll PENDING back instead of writing the
# stale G1 value over the user's current LED (10).
reset_case
printf '1\n' > "$RESTORE_GEN_FILE"
write_state 30
printf '10\n' > "$RAW_FILE"
: > "$STUB_RETRY_STARTED"
: > "$STUB_RETRY_GATE"
: > "$SET_LOG"
export STUB_SLEEP_MODE=gate
hold_write_lock
run_fn schedule_restore_retries 1 0.5
if wait_for_line "$STUB_RETRY_STARTED" "0.5"; then
    ok "F4-X: retry +0.5s reached the controllable sleep gate"
else
    bad "F4-X: retry never reached the sleep gate"
fi
: > "$STUB_RETRY_RELEASE"
if wait_for_file "$RESTORE_PENDING_FILE"; then
    ok "F4-X: retry staged PENDING before waiting for WRITE_LOCK"
else
    bad "F4-X: retry did not stage PENDING"
fi
# The other resume publishes G2 while the retry is blocked on fd 209.
printf '2\n' > "$RESTORE_GEN_FILE"
: > "$SET_LOG"
release_write_lock_holder
assert_file "F4-X: expired retry left the LED at 10" "$RAW_FILE" "10"
assert_eq "F4-X: expired retry issued zero writes" "0" "$(grep -c 'Properties.Set' "$SET_LOG" || true)"
assert_file "F4-X: staged value rolled back to STATE_FILE" "$STATE_FILE" "30"
assert_absent "F4-X: no PENDING orphan after rollback" "$RESTORE_PENDING_FILE"
if grep -Fq 'restore retry +0.5s (gen=1): generation superseded inside WRITE_LOCK (2); rolling staged value back' "$DAEMON_ERR"; then
    ok "F4-X: in-lock generation recheck is logged"
else
    bad "F4-X: no in-lock generation recheck log (stderr: $(cat "$DAEMON_ERR"))"
fi

# F4-7 (P3-1). Functional counterpart of F4-4 for the unblank guard: when the
# stale G1 guard wakes, gsd still asks for the G1 value (positive evidence).
# The post-sleep generation gate must cancel it before that evidence is used.
reset_case
write_state 30
printf '30\n' > "$RAW_FILE"
run_fn restore_state
assert_eq "F4-7: first restore established G1" "1" "$(cat "$RESTORE_GEN_FILE" 2> /dev/null || echo '')"
start_gated_guard guard_unblank 30
assert_eq "F4-7: both unblank guard delays gated" "0.3,0.9," "$GUARD_STARTED"
write_state 70
printf '70\n' > "$RAW_FILE"
run_fn restore_state
assert_eq "F4-7: second restore established G2" "2" "$(cat "$RESTORE_GEN_FILE" 2> /dev/null || echo '')"
printf '30\n' > "$PCT_FILE"
: > "$SET_LOG"
release_guards
assert_file "F4-7: G2 value survives with gsd still wanting G1" "$RAW_FILE" "70"
assert_eq "F4-7: stale G1 guard issued zero writes" "0" "$(grep -c 'Properties.Set' "$SET_LOG" || true)"
if grep -Fq 'unblank guard +0.3s: generation superseded (1 -> 2); guard cancelled' "$GUARD_ERR"; then
    ok "F4-7: stale unblank guard cancellation is logged after sleep"
else
    bad "F4-7: no post-sleep unblank cancellation log (stderr: $(cat "$GUARD_ERR"))"
fi

# F4-8 (P2-1). A bump waiting on WRITE_LOCK must read the generation AFTER it
# acquires the lock.  G1 is published while the waiting bump is parked; the
# bump must then publish G3, not re-stamp G2 from a pre-lock read.
reset_case
printf '1\n' > "$RESTORE_GEN_FILE"
printf '9\n' > "$GUARD_WRITTEN_GEN_FILE"
: > "$TMP_DIR/bump-start"
hold_write_lock
(
    : > "$TMP_DIR/bump-start"
    bump_restore_gen
) 2> "$TMP_DIR/bump.err" &
if wait_for_file "$TMP_DIR/bump-start"; then
    ok "F4-8: bump is waiting for WRITE_LOCK"
else
    bad "F4-8: bump did not start"
fi
/bin/sleep 0.2
# Another cycle publishes G2 while the bump is blocked (the test-side holder
# stands in for that writer, which publishes under the same lock).
printf '2\n' > "$RESTORE_GEN_FILE"
release_write_lock_holder
assert_file "F4-8: generation read inside the lock is 3" "$RESTORE_GEN_FILE" "3"
assert_absent "F4-8: guard marker cleared by the bump" "$GUARD_WRITTEN_GEN_FILE"

# P2-1 (fail-closed). A WRITE_LOCK failure must not publish the generation or
# clear the guard markers outside the lock.
reset_case
printf '5\n' > "$RESTORE_GEN_FILE"
printf '9\n' > "$GUARD_WRITTEN_GEN_FILE"
export STUB_FLOCK_FAIL_FD=209 STUB_FLOCK_FAIL_COUNT=1
bump_rc="$(run_fn_rc bump_restore_gen)"
unset STUB_FLOCK_FAIL_FD STUB_FLOCK_FAIL_COUNT
assert_eq "P2-1: bump refuses to publish without WRITE_LOCK" "1" "$bump_rc"
assert_file "P2-1: generation unchanged after lock failure" "$RESTORE_GEN_FILE" "5"
assert_file "P2-1: guard marker kept after lock failure" "$GUARD_WRITTEN_GEN_FILE" "9"
if grep -q 'not publishing' "$DAEMON_ERR"; then
    ok "P2-1: degraded publishing is not used"
else
    bad "P2-1: no fail-closed bump log (stderr: $(cat "$DAEMON_ERR"))"
fi

# P2-1 (callers). restore_state and handle_unblank must turn a bump failure
# into DEFER with no write and no spawned guard, keeping state for later.
reset_case
write_state 30
printf '10\n' > "$RAW_FILE"
: > "$SET_LOG"
export STUB_FLOCK_FAIL_FD=209 STUB_FLOCK_FAIL_COUNT=1
restore_rc="$(run_fn_rc restore_state)"
unset STUB_FLOCK_FAIL_FD STUB_FLOCK_FAIL_COUNT
assert_eq "P2-1: restore defers on generation-lock failure" "2" "$restore_rc"
assert_file "P2-1: restore wrote nothing" "$RAW_FILE" "10"
assert_file "P2-1: state kept for retry" "$STATE_FILE" "30"
assert_absent "P2-1: no generation published on failure" "$RESTORE_GEN_FILE"
assert_absent "P2-1: no PENDING staged on failure" "$RESTORE_PENDING_FILE"
assert_eq "P2-1: no D-Bus write on generation-lock failure" "0" "$(grep -c 'Properties.Set' "$SET_LOG" || true)"

reset_case
write_state 30
printf '10\n' > "$RAW_FILE"
: > "$SET_LOG"
export STUB_FLOCK_FAIL_FD=209 STUB_FLOCK_FAIL_COUNT=1
run_fn handle_unblank
unset STUB_FLOCK_FAIL_FD STUB_FLOCK_FAIL_COUNT
wait 2> /dev/null || true
assert_file "P2-1: handle_unblank left LED alone" "$RAW_FILE" "10"
assert_file "P2-1: handle_unblank kept state" "$STATE_FILE" "30"
assert_eq "P2-1: handle_unblank spawned no guard write" "0" "$(grep -c 'Properties.Set' "$SET_LOG" || true)"
if grep -q 'unblank guard' "$DAEMON_ERR"; then
    bad "P2-1: a guard was armed despite the failed generation bump"
else
    ok "P2-1: no guard armed after failed generation bump"
fi

# P3-3. WRITE_LOCK failure paths of the remaining call sites: handle_blank
# keeps the LED on, and the CLI --test-blank reports failure (state is saved).
reset_case
printf '30\n' > "$RAW_FILE"
: > "$SET_LOG"
# Keep the lock unavailable for both delayed guards as well.
export STUB_FLOCK_FAIL_FD=209 STUB_FLOCK_FAIL_COUNT=3
STUB_GNOME_ACTIVE=true run_fn handle_blank
unset STUB_FLOCK_FAIL_FD STUB_FLOCK_FAIL_COUNT
wait 2> /dev/null || true
assert_file "P3-3: handle_blank left LED on" "$RAW_FILE" "30"
assert_eq "P3-3: handle_blank issued no write" "0" "$(grep -c 'Properties.Set' "$SET_LOG" || true)"
if grep -q 'blank: WRITE_LOCK unavailable; leaving LED on' "$DAEMON_ERR"; then
    ok "P3-3: blank lock failure is logged"
else
    bad "P3-3: blank lock failure not logged (stderr: $(cat "$DAEMON_ERR"))"
fi

reset_case
printf '30\n' > "$RAW_FILE"
printf '30\n' > "$FAKE_SYSFS"
cli_rc=0
# Pin idle-dim off explicitly (stage-5b default is on; see the first CLI case).
cli_out="$(
    XDG_RUNTIME_DIR="$D_STATE_DIR" \
        C640_KBD_SYSFS_BRIGHTNESS="$FAKE_SYSFS" \
        C640_KBD_SYSFS_MAX="$FAKE_MAX" \
        C640_KBD_ENABLE_IDLE_DIM=0 \
        STUB_FLOCK_DIR="$FLOCK_DIR" STUB_FLOCK_FAIL_FD=209 STUB_FLOCK_FAIL_COUNT=1 \
        STUB_FLOCK_LOG=/dev/null \
        STUB_GDBUS_LOG="$GDBUS_LOG" STUB_SET_LOG="$SET_LOG" \
        STUB_ECTOOL_LOG="$TMP_DIR/ectool.log" \
        STUB_RAW_FILE="$RAW_FILE" STUB_PCT_FILE="$PCT_FILE" \
        STUB_SYSFS_FILE='' \
        STUB_KBD_RAW=42 STUB_GNOME_ACTIVE=false STUB_FDO_ACTIVE=false \
        "$DAEMON" --test-blank 2> "$DAEMON_ERR"
)" || cli_rc=$?
assert_eq "P3-3: CLI --test-blank reports WRITE_LOCK failure" "1" "$cli_rc"
assert_file "P3-3: CLI left LED on" "$RAW_FILE" "30"
assert_file "P3-3: CLI still saved brightness first" "$STATE_FILE" "30"
if grep -q 'simulated blank: failed to set 0' "$DAEMON_ERR"; then
    ok "P3-3: CLI error message names the write failure"
else
    bad "P3-3: CLI error message missing: $(cat "$DAEMON_ERR"))"
fi

# P2-3 (torn read). The meta file is replaced between two cats: an old value
# (30) stamped G1 followed by a new value (70) stamped G2.  A single-read
# guard sees one coherent snapshot and repairs the lost G2 restore; a guard
# that cats twice would mistake "30@G2" for post-restore user intent.
reset_case
write_state 30
printf '30\n' > "$RAW_FILE"
run_fn restore_state
write_state 70
printf '70\n' > "$RAW_FILE"
run_fn restore_state
assert_eq "P2-3: G2 established" "2" "$(cat "$RESTORE_GEN_FILE" 2> /dev/null || echo '')"
printf 'value=30\nsource=nonzero\nts=1\nrestore=1\n' > "$STUB_TORN_OLD"
printf 'value=70\nsource=nonzero\nts=2\nrestore=2\n' > "$STUB_TORN_NEW"
: > "$STUB_TORN_COUNTER"
export STUB_TORN_META_ON=1
printf '70\n' > "$PCT_FILE"
printf '10\n' > "$RAW_FILE"
printf '10\n' > "$FAKE_SYSFS"
: > "$SET_LOG"
# Release the guards one at a time so the marker is published before the
# second guard checks it (the flock stub is not an atomic kernel lock).
start_gated_guard guard_unblank 70
assert_eq "P2-3: both unblank guard delays gated" "0.3,0.9," "$GUARD_STARTED"
: > "${STUB_SLEEP_RELEASE}.0.3"
if wait_for_file "$GUARD_WRITTEN_GEN_FILE"; then
    ok "P2-3: first guard published its written-generation marker"
else
    bad "P2-3: no guard marker after first guard"
fi
: > "${STUB_SLEEP_RELEASE}.0.9"
wait 2> /dev/null || true
export STUB_TORN_META_ON=0
export STUB_SLEEP_MODE=fast
assert_file "P2-3: coherent meta read repairs G2" "$RAW_FILE" "70"
assert_eq "P2-3: exactly one re-set (second guard suppressed)" "1" "$(grep -c 'Properties.Set' "$SET_LOG" || true)"

# ==========================================================================
# G3 (16th re-review finding #3): the generation bump must publish atomically
# and fail closed.  The old code swallowed every write error, could publish an
# EMPTY generation file, and cleared the guard markers anyway.
# ==========================================================================

g3_setup() {
    reset_case
    printf '5\n' > "$RESTORE_GEN_FILE"
    printf '9\n' > "$GUARD_WRITTEN_GEN_FILE"
    printf 'sentinel\n' > "$SELF_WRITE_SENTINEL_FILE"
    # shellcheck disable=SC2154  # global owned by the daemon
    restore_gen=0
    : > "$GEN_FAULT_LOG"
    : > "$GUARD_ERR"
}

g3_bump_rc() {
    # Call in the CURRENT shell (no command substitution) so the in-memory
    # mirror can be asserted afterwards; publish the rc via a global.
    G3_RC=0
    bump_restore_gen 2> "$DAEMON_ERR" || G3_RC=$?
}

# Rotate ONLY the epoch, i.e. simulate the failure path of bump_restore_gen():
# the generation publish failed but armed retries/guards must be revoked.
_bump_test_epoch() {
    local e=""
    IFS= read -r e 2> /dev/null < "$RESTORE_RETRY_EPOCH_FILE" || e=""
    [[ "$e" =~ ^[0-9]+$ ]] || e=0
    printf '%s\n' "$((10#$e + 1))" > "$RESTORE_RETRY_EPOCH_FILE"
}

# Park one retry in the controllable sleep gate.  Caller releases it after
# injecting the epoch change; guards use their separate sleep gate.
arm_gated_retry() {
    local label="$1" gen="$2"
    : > "$STUB_RETRY_STARTED"
    : > "$STUB_RETRY_GATE"
    rm -f "$STUB_RETRY_RELEASE"
    # Retry epoch cancellations are DEBUG-level logs; enable them so each
    # gate's exact log can be asserted (reset_case turns DEBUG off again).
    export STUB_SLEEP_MODE=gate C640_KBD_DEBUG=1
    schedule_restore_retries "$gen" 0.5 2> "$DAEMON_ERR"
    if wait_for_line "$STUB_RETRY_STARTED" "0.5"; then
        ok "$label: retry reached the controllable sleep gate"
    else
        bad "$label: retry never reached the sleep gate"
    fi
}

# Fail the generation publish but still rotate the epoch (production failure
# path).  A separate stderr file keeps the retry/guard log intact.
failed_bump_rotates_epoch() {
    export STUB_GEN_MV_FAIL=1 STUB_GEN_MV_FAIL_DEST="$RESTORE_GEN_FILE"
    bump_restore_gen 2> "$TMP_DIR/epoch-bump.err" || true
    export STUB_GEN_MV_FAIL=0 STUB_GEN_MV_FAIL_DEST=''
}

# Common-mode cancellation oracle: a cancelled worker must leave ALL physical
# and staged traces untouched, not merely return a benign rc.
assert_zero_writes() {
    local label="$1" raw="$2" pct="$3" state="$4"
    assert_file "$label: RAW unchanged" "$RAW_FILE" "$raw"
    assert_file "$label: PCT unchanged" "$PCT_FILE" "$pct"
    assert_eq "$label: no D-Bus write" "0" "$(grep -c 'Properties.Set' "$SET_LOG" || true)"
    assert_file "$label: STATE_FILE intact" "$STATE_FILE" "$state"
    assert_absent "$label: nothing staged in PENDING" "$RESTORE_PENDING_FILE"
}

# Arm both guard families under ONE gated wrapper so all four workers share a
# single stderr file and their cancellation logs cannot overwrite each other.
g3_arm_unblank_and_blank() {
    guard_unblank "$1"
    guard_blank
}

# G3-01. Control: the verified publish advances the file and the in-memory
# mirror, then clears both markers.
g3_setup
g3_bump_rc
g3_rc="$G3_RC"
assert_eq "G3-01: control bump succeeds" "0" "$g3_rc"
assert_file "G3-01: generation advanced to 6" "$RESTORE_GEN_FILE" "6"
# shellcheck disable=SC2154  # restore_gen is the daemon global
assert_eq "G3-01: in-memory mirror advanced" "6" "$restore_gen"
assert_absent "G3-01: guard marker cleared" "$GUARD_WRITTEN_GEN_FILE"
assert_absent "G3-01: sentinel cleared" "$SELF_WRITE_SENTINEL_FILE"
assert_absent "G3-01: no temp left behind" "$D_STATE_DIR/.c640-kbd-gen-XXXXXX"

# G3-02. Same-dir mktemp fails: no publish, no marker cleanup, no in-memory
# advance.  rc=1 is what makes callers defer.
g3_setup
export STUB_GEN_MKTEMP_FAIL=1
g3_bump_rc
g3_rc="$G3_RC"
export STUB_GEN_MKTEMP_FAIL=0
assert_eq "G3-02: mktemp failure returns 1" "1" "$g3_rc"
assert_file "G3-02: generation unchanged" "$RESTORE_GEN_FILE" "5"
# shellcheck disable=SC2154
assert_eq "G3-02: in-memory mirror unchanged" "0" "$restore_gen"
assert_file "G3-02: guard marker kept" "$GUARD_WRITTEN_GEN_FILE" "9"
assert_present "G3-02: sentinel kept" "$SELF_WRITE_SENTINEL_FILE"
if grep -q 'cannot create same-dir temp' "$DAEMON_ERR"; then
    ok "G3-02: mktemp failure is logged"
else
    bad "G3-02: no mktemp warning (stderr: $(cat "$DAEMON_ERR"))"
fi

# G3-03. Temp write fails.  The old `|| true` published an EMPTY generation
# file (a reader then numbered generations from 0 again).
g3_setup
export STUB_GEN_PRINTF_FAIL=1 STUB_GEN_PRINTF_FAIL_VALUE=6
g3_bump_rc
g3_rc="$G3_RC"
export STUB_GEN_PRINTF_FAIL=0 STUB_GEN_PRINTF_FAIL_VALUE=''
assert_eq "G3-03: temp write failure returns 1" "1" "$g3_rc"
assert_file "G3-03: published generation is still 5 (not empty)" "$RESTORE_GEN_FILE" "5"
assert_file "G3-03: guard marker kept" "$GUARD_WRITTEN_GEN_FILE" "9"
assert_present "G3-03: sentinel kept" "$SELF_WRITE_SENTINEL_FILE"
if [ -n "$(find "$D_STATE_DIR" -maxdepth 1 -name '.c640-kbd-gen-*' -print -quit 2> /dev/null)" ]; then
    bad "G3-03: a failed temp survived"
else
    ok "G3-03: failed temp removed"
fi

# G3-04. chmod failure is no longer swallowed.
g3_setup
export STUB_GEN_CHMOD_FAIL=1
g3_bump_rc
g3_rc="$G3_RC"
export STUB_GEN_CHMOD_FAIL=0
assert_eq "G3-04: chmod failure returns 1" "1" "$g3_rc"
assert_file "G3-04: generation unchanged" "$RESTORE_GEN_FILE" "5"
assert_file "G3-04: guard marker kept" "$GUARD_WRITTEN_GEN_FILE" "9"

# G3-05. mv failure returns 1 and there is NO cp fallback at all.
g3_setup
export STUB_GEN_MV_FAIL=1
g3_bump_rc
g3_rc="$G3_RC"
export STUB_GEN_MV_FAIL=0
assert_eq "G3-05: rename failure returns 1" "1" "$g3_rc"
assert_file "G3-05: generation unchanged" "$RESTORE_GEN_FILE" "5"
assert_eq "G3-05: cp fallback never invoked" "0" "$(grep -c '^cp ' "$GEN_FAULT_LOG" || true)"

# G3-06. Rename reports success but changes nothing; a lying `cat` stub must
# not matter because the readback uses the bash builtin.
g3_setup
export STUB_GEN_MV_NOOP=1 STUB_GEN_CAT_LIE=1 STUB_GEN_CAT_LIE_VALUE=6
g3_bump_rc
g3_rc="$G3_RC"
export STUB_GEN_MV_NOOP=0 STUB_GEN_CAT_LIE=0 STUB_GEN_CAT_LIE_VALUE=''
assert_eq "G3-06: fake rename is detected" "1" "$g3_rc"
assert_absent "G3-06: untrustworthy destination removed" "$RESTORE_GEN_FILE"
assert_file "G3-06: guard marker kept" "$GUARD_WRITTEN_GEN_FILE" "9"
if grep -q 'readback mismatch' "$DAEMON_ERR"; then
    ok "G3-06: builtin readback caught the mismatch"
else
    bad "G3-06: no readback-mismatch warning (stderr: $(cat "$DAEMON_ERR"))"
fi

# G3-07. A symlink or directory destination must be rejected before mv can
# replace the link or write into the directory.
g3_setup
rm -f "$RESTORE_GEN_FILE"
printf 'outside\n' > "$TMP_DIR/gen-outside"
ln -s "$TMP_DIR/gen-outside" "$RESTORE_GEN_FILE"
g3_bump_rc
g3_rc="$G3_RC"
assert_eq "G3-07: symlink destination rejected" "1" "$g3_rc"
assert_file "G3-07: external target untouched" "$TMP_DIR/gen-outside" "outside"
rm -f "$RESTORE_GEN_FILE"
mkdir "$RESTORE_GEN_FILE"
g3_bump_rc
g3_rc="$G3_RC"
assert_eq "G3-07: directory destination rejected" "1" "$g3_rc"
if [ -d "$RESTORE_GEN_FILE" ]; then
    ok "G3-07: directory destination left alone"
else
    bad "G3-07: directory destination was replaced"
fi
assert_eq "G3-07: no temp staged inside the directory" "0" \
    "$(find "$RESTORE_GEN_FILE" -maxdepth 1 -type f -print 2> /dev/null | wc -l)"
rmdir "$RESTORE_GEN_FILE"

# G3-08. Removing the TMPDIR fallback: a same-dir mktemp failure must NOT
# create a temp under TMPDIR.
g3_setup
FAKE_TMPDIR="$TMP_DIR/fake-tmp"
mkdir -p "$FAKE_TMPDIR"
export TMPDIR="$FAKE_TMPDIR"
export STUB_GEN_MKTEMP_FAIL=1
g3_bump_rc
g3_rc="$G3_RC"
export STUB_GEN_MKTEMP_FAIL=0 TMPDIR="$ORIG_TMPDIR"
assert_eq "G3-08: no cross-device fallback publish" "1" "$g3_rc"
assert_file "G3-08: generation unchanged" "$RESTORE_GEN_FILE" "5"
assert_eq "G3-08: TMPDIR has no temp files" "0" "$(find "$FAKE_TMPDIR" -maxdepth 1 -type f -print | wc -l)"

# G3-09. The removed destination makes every gate fail closed: a retry stamped
# with the old generation 5 must not write over the current brightness.
g3_setup
export STUB_GEN_MV_NOOP=1
g3_bump_rc
g3_rc="$G3_RC"
export STUB_GEN_MV_NOOP=0
assert_eq "G3-09: mismatch returns 1" "1" "$g3_rc"
assert_absent "G3-09: destination invalidated" "$RESTORE_GEN_FILE"
write_state 30
printf '10\n' > "$RAW_FILE"
printf '30\n' > "$PCT_FILE"
: > "$SET_LOG"
schedule_restore_retries 5 0.5
wait 2> /dev/null || true
assert_file "G3-09: stale retry wrote nothing" "$RAW_FILE" "10"
assert_eq "G3-09: stale retry issued no D-Bus write" "0" "$(grep -c 'Properties.Set' "$SET_LOG" || true)"

# G3-10. Caller matrix under a publish fault.
g3_setup
write_state 30
printf '10\n' > "$RAW_FILE"
: > "$SET_LOG"
export STUB_GEN_MV_FAIL=1
restore_rc="$(run_fn_rc restore_state)"
export STUB_GEN_MV_FAIL=0
assert_eq "G3-10: restore_state defers" "2" "$restore_rc"
assert_file "G3-10: state retained" "$STATE_FILE" "30"
assert_absent "G3-10: no PENDING staged" "$RESTORE_PENDING_FILE"
assert_file "G3-10: LED untouched" "$RAW_FILE" "10"
assert_eq "G3-10: no D-Bus write" "0" "$(grep -c 'Properties.Set' "$SET_LOG" || true)"

g3_setup
write_state 30
printf '10\n' > "$RAW_FILE"
: > "$SET_LOG"
export STUB_GEN_MV_FAIL=1
run_fn handle_unblank
export STUB_GEN_MV_FAIL=0
wait 2> /dev/null || true
assert_file "G3-10: handle_unblank kept state" "$STATE_FILE" "30"
assert_file "G3-10: handle_unblank left LED" "$RAW_FILE" "10"
assert_eq "G3-10: handle_unblank armed no guard write" "0" "$(grep -c 'Properties.Set' "$SET_LOG" || true)"
if grep -q 'unblank guard' "$DAEMON_ERR"; then
    bad "G3-10: a guard was armed despite the failed bump"
else
    ok "G3-10: no guard armed after failed bump"
fi

g3_setup
write_handoff_resume
: > "$SET_LOG"
export STUB_GEN_MV_FAIL=1
resume_rc="$(run_fn_rc handle_resume)"
export STUB_GEN_MV_FAIL=0
wait 2> /dev/null || true
assert_eq "G3-10: resume(no state) defers" "2" "$resume_rc"
assert_present "G3-10: resume(no state) kept flag" "$HANDOFF_RESUME_FILE"
assert_eq "G3-10: resume(no state) wrote nothing" "0" "$(grep -c 'Properties.Set' "$SET_LOG" || true)"

g3_setup
write_state 30
write_handoff_suspend 30
write_handoff_resume
printf '30\n' > "$RAW_FILE"
: > "$SET_LOG"
export STUB_GNOME_ACTIVE=true STUB_FDO_ACTIVE=true
export STUB_GEN_MV_FAIL=1
resume_rc="$(run_fn_rc handle_resume)"
export STUB_GEN_MV_FAIL=0
export STUB_GNOME_ACTIVE=false STUB_FDO_ACTIVE=false
wait 2> /dev/null || true
assert_eq "G3-10: resume(active) defers" "2" "$resume_rc"
assert_file "G3-10: resume(active) kept state" "$STATE_FILE" "30"
assert_present "G3-10: resume(active) kept flag" "$HANDOFF_RESUME_FILE"
assert_eq "G3-10: resume(active) wrote nothing" "0" "$(grep -c 'Properties.Set' "$SET_LOG" || true)"

g3_setup
write_state 30
write_handoff_suspend 30
write_handoff_resume
printf '30\n' > "$RAW_FILE"
: > "$SET_LOG"
export STUB_GNOME_ACTIVE=fail STUB_FDO_ACTIVE=fail
export STUB_GEN_MV_FAIL=1
resume_rc="$(run_fn_rc handle_resume)"
export STUB_GEN_MV_FAIL=0
export STUB_GNOME_ACTIVE=false STUB_FDO_ACTIVE=false
wait 2> /dev/null || true
assert_eq "G3-10: resume(unknown convergence) defers" "2" "$resume_rc"
assert_file "G3-10: resume(unknown) kept state" "$STATE_FILE" "30"
assert_present "G3-10: resume(unknown) kept flag" "$HANDOFF_RESUME_FILE"
assert_eq "G3-10: resume(unknown) wrote nothing" "0" "$(grep -c 'Properties.Set' "$SET_LOG" || true)"

# G3-11. Epoch barrier: a publish failure rotates the epoch, so a guard armed
# before the failed bump is revoked even though the generation did not advance.
g3_setup
write_state 30
printf '30\n' > "$RAW_FILE"
run_fn restore_state
assert_file "G3-11: first restore established G6" "$RESTORE_GEN_FILE" "6"
start_gated_guard guard_unblank 30
assert_eq "G3-11: both unblank guards gated" "0.3,0.9," "$GUARD_STARTED"
export STUB_GEN_MV_FAIL=1 STUB_GEN_MV_FAIL_DEST="$RESTORE_GEN_FILE"
g3_bump_rc
g3_rc="$G3_RC"
export STUB_GEN_MV_FAIL=0 STUB_GEN_MV_FAIL_DEST=''
assert_eq "G3-11: failed bump returns 1" "1" "$g3_rc"
assert_file "G3-11: generation stayed at 6" "$RESTORE_GEN_FILE" "6"
printf '30\n' > "$PCT_FILE"
printf '10\n' > "$RAW_FILE"
: > "$SET_LOG"
release_guards
assert_file "G3-11: revoked guard wrote nothing" "$RAW_FILE" "10"
assert_eq "G3-11: revoked guard issued no D-Bus write" "0" "$(grep -c 'Properties.Set' "$SET_LOG" || true)"
if grep -q 'retry epoch superseded' "$GUARD_ERR"; then
    ok "G3-11: epoch revocation is logged"
else
    bad "G3-11: no epoch revocation log (stderr: $(cat "$GUARD_ERR"))"
fi

# G3-12. Evidence TTL: the LED/gsd witnesses age while the guard sleeps and
# waits for WRITE_LOCK.  Inside the lock the guard must notice the age, release
# the lock, re-probe and only then write.  The one-shot date fault fires on the
# second get_brightness() (the last-chance re-read), i.e. after ev_at was taken.
g3_setup
write_state 30
printf '30\n' > "$RAW_FILE"
printf '30\n' > "$PCT_FILE"
export C640_KBD_GUARD_EVIDENCE_TTL=6
# The legacy one-shot `date +%s` jump is only visible in the explicit degraded
# clock mode; the default /proc/uptime source must not be perturbed by it.
export C640_KBD_MONOTONIC_SOURCE=date
: > "$TMP_DIR/g3-g312-count"
rm -f "$TMP_DIR/g3-date-stale"
export STUB_GEN_DATE_STALE="$TMP_DIR/g3-date-stale" STUB_GEN_DATE_STALE_SECS=10
declare -f get_brightness | sed '1s/^get_brightness ()/real_get_brightness_g312 ()/' > "$TMP_DIR/g312-getbrightness.def"
# shellcheck disable=SC1090
source "$TMP_DIR/g312-getbrightness.def"
_orig_get_brightness_g312="$(declare -f get_brightness)"
# shellcheck disable=SC2120  # forwarding wrapper intentionally passes caller args through
get_brightness() {
    local n
    n="$(cat "$TMP_DIR/g3-g312-count" 2> /dev/null || echo 0)"
    n=$((n + 1))
    printf '%s\n' "$n" > "$TMP_DIR/g3-g312-count"
    if [ "$n" -eq 2 ]; then
        : > "$TMP_DIR/g3-date-stale"
    fi
    real_get_brightness_g312 "$@"
}
start_gated_guard guard_unblank 30
assert_eq "G3-12: both unblank guards gated" "0.3,0.9," "$GUARD_STARTED"
printf '10\n' > "$RAW_FILE"
printf '10\n' > "$FAKE_SYSFS"
: > "$SET_LOG"
# Release one guard at a time so the one-shot time fault belongs to the first
# guard's last-chance LED re-read, not to a concurrent second guard.
: > "${STUB_SLEEP_RELEASE}.0.3"
g3_wait_n=0
while [ "$(grep -c 'Properties.Set' "$SET_LOG" 2> /dev/null || true)" -eq 0 ] && [ "$g3_wait_n" -lt 300 ]; do
    /bin/sleep 0.02
    g3_wait_n=$((g3_wait_n + 1))
done
if grep -q 'Properties.Set' "$SET_LOG"; then
    ok "G3-12: first guard reached a D-Bus write"
else
    bad "G3-12: first guard never wrote"
fi
: > "${STUB_SLEEP_RELEASE}.0.9"
wait 2> /dev/null || true
export STUB_SLEEP_MODE=fast
eval "$_orig_get_brightness_g312"
export STUB_GEN_DATE_STALE=''
assert_file "G3-12: guard wrote after re-probe" "$RAW_FILE" "30"
assert_eq "G3-12: exactly one re-set" "1" "$(grep -c 'Properties.Set' "$SET_LOG" || true)"
assert_absent "G3-12: one-shot time fault consumed" "$TMP_DIR/g3-date-stale"
if grep -q 'evidence aged' "$GUARD_ERR"; then
    ok "G3-12: stale evidence triggered a re-probe"
else
    bad "G3-12: no evidence-age log (stderr: $(cat "$GUARD_ERR"))"
fi

# G3-13. The guard's "already wrote" marker is published with the same atomic
# helper: a rename failure must WARN instead of the old silent `|| true` chain
# (which could leave no marker and let a second guard write twice).
g3_setup
rm -f "$GUARD_WRITTEN_GEN_FILE" "$SELF_WRITE_SENTINEL_FILE"
write_state 30
printf '10\n' > "$RAW_FILE"
printf '30\n' > "$PCT_FILE"
: > "$SET_LOG"
export STUB_GEN_MV_FAIL=1 STUB_GEN_MV_FAIL_DEST="$GUARD_WRITTEN_GEN_FILE"
run_fn guard_unblank 30
wait 2> /dev/null || true
export STUB_GEN_MV_FAIL=0 STUB_GEN_MV_FAIL_DEST=''
assert_file "G3-13: physical re-set still happened" "$RAW_FILE" "30"
assert_absent "G3-13: no unverified guard marker" "$GUARD_WRITTEN_GEN_FILE"
if grep -q 'cannot publish generation marker' "$DAEMON_ERR"; then
    ok "G3-13: marker publish failure is logged"
else
    bad "G3-13: no marker-publish warning (stderr: $(cat "$DAEMON_ERR"))"
fi

# G3-14. Marker cleanup failure must not be swallowed: the cycle is not
# settled, rc=1, the markers stay and the in-memory mirror does not advance.
g3_setup
export STUB_GEN_RM_FAIL=1
g3_bump_rc
g3_rc="$G3_RC"
export STUB_GEN_RM_FAIL=0
assert_eq "G3-14: cleanup failure returns 1" "1" "$g3_rc"
assert_file "G3-14: generation publish itself succeeded" "$RESTORE_GEN_FILE" "6"
assert_file "G3-14: guard marker kept" "$GUARD_WRITTEN_GEN_FILE" "9"
assert_present "G3-14: sentinel kept" "$SELF_WRITE_SENTINEL_FILE"
# shellcheck disable=SC2154
assert_eq "G3-14: in-memory mirror not advanced" "0" "$restore_gen"

# --- Phase C fixer: epoch barrier coverage --------------------------------
# A failed generation publish leaves the generation file unchanged, so ONLY
# the rotated epoch can revoke work armed in the previous cycle.  Each case
# below makes one epoch gate the FIRST witness and asserts its exact log, so
# removing that gate (even when a later gate still prevents the write) fails.

# G3-15. Retry, gate after sleep (1316): epoch rotates while the retry is
# parked; generation stays 5.  No staging, no write, state retained.
g3_setup
printf '5\n' > "$RESTORE_GEN_FILE"
printf '1\n' > "$RESTORE_RETRY_EPOCH_FILE"
write_state 30
printf '10\n' > "$RAW_FILE"
printf '30\n' > "$PCT_FILE"
: > "$SET_LOG"
arm_gated_retry "G3-15" 5
failed_bump_rotates_epoch
assert_file "G3-15: failed publish pinned the generation" "$RESTORE_GEN_FILE" "5"
assert_file "G3-15: failed publish rotated the epoch" "$RESTORE_RETRY_EPOCH_FILE" "2"
: > "$STUB_RETRY_RELEASE"
wait 2> /dev/null || true
export STUB_SLEEP_MODE=fast
assert_file "G3-15: stale retry wrote nothing" "$RAW_FILE" "10"
assert_eq "G3-15: stale retry issued no D-Bus write" "0" "$(grep -c 'Properties.Set' "$SET_LOG" || true)"
assert_file "G3-15: state kept for a later cycle" "$STATE_FILE" "30"
assert_absent "G3-15: nothing staged into PENDING" "$RESTORE_PENDING_FILE"
if grep -Fq 'restore retry +0.5s (gen=5): epoch superseded after sleep; retry cancelled' "$DAEMON_ERR"; then
    ok "G3-15: after-sleep epoch gate is the witness"
else
    bad "G3-15: no after-sleep epoch log (stderr: $(cat "$DAEMON_ERR"))"
fi

# G3-16. Retry, gate after probe (1332): the epoch rotates at GetActive,
# between the after-sleep gate and the after-probe gate.
g3_setup
printf '5\n' > "$RESTORE_GEN_FILE"
printf '1\n' > "$RESTORE_RETRY_EPOCH_FILE"
write_state 30
printf '10\n' > "$RAW_FILE"
printf '30\n' > "$PCT_FILE"
: > "$SET_LOG"
arm_gated_retry "G3-16" 5
: > "$STUB_EPOCH_ON_ACTIVE"
: > "$STUB_RETRY_RELEASE"
wait 2> /dev/null || true
export STUB_SLEEP_MODE=fast
assert_file "G3-16: epoch rotated at the probe" "$RESTORE_RETRY_EPOCH_FILE" "2"
assert_file "G3-16: stale retry wrote nothing" "$RAW_FILE" "10"
assert_eq "G3-16: stale retry issued no D-Bus write" "0" "$(grep -c 'Properties.Set' "$SET_LOG" || true)"
assert_file "G3-16: state kept" "$STATE_FILE" "30"
assert_absent "G3-16: nothing staged into PENDING" "$RESTORE_PENDING_FILE"
if grep -Fq 'restore retry +0.5s (gen=5): epoch superseded after probe; retry cancelled' "$DAEMON_ERR"; then
    ok "G3-16: after-probe epoch gate is the witness"
else
    bad "G3-16: no after-probe epoch log (stderr: $(cat "$DAEMON_ERR"))"
fi

# G3-17. Retry, gate inside STATE_LOCK (1346): the epoch rotates when the
# retry acquires the state lock, after the probe gate but before staging.
g3_setup
printf '5\n' > "$RESTORE_GEN_FILE"
printf '1\n' > "$RESTORE_RETRY_EPOCH_FILE"
write_state 30
printf '10\n' > "$RAW_FILE"
printf '30\n' > "$PCT_FILE"
: > "$SET_LOG"
arm_gated_retry "G3-17" 5
: > "$STUB_EPOCH_ON_LOCK_FLAG"
: > "$STUB_RETRY_RELEASE"
wait 2> /dev/null || true
export STUB_SLEEP_MODE=fast
assert_file "G3-17: epoch rotated at STATE_LOCK" "$RESTORE_RETRY_EPOCH_FILE" "2"
assert_file "G3-17: stale retry wrote nothing" "$RAW_FILE" "10"
assert_eq "G3-17: stale retry issued no D-Bus write" "0" "$(grep -c 'Properties.Set' "$SET_LOG" || true)"
assert_file "G3-17: state kept" "$STATE_FILE" "30"
assert_absent "G3-17: nothing staged into PENDING" "$RESTORE_PENDING_FILE"
if grep -Fq 'restore retry +0.5s (gen=5): restoring brightness' "$DAEMON_ERR"; then
    bad "G3-17: retry passed the inside-STATE_LOCK gate"
else
    ok "G3-17: inside-STATE_LOCK epoch gate cancelled before staging"
fi

# G3-18. Retry, gate inside WRITE_LOCK (1383): epoch rotates after PENDING
# is staged and the retry is blocked on the write lock.  Must roll back.
g3_setup
printf '5\n' > "$RESTORE_GEN_FILE"
printf '1\n' > "$RESTORE_RETRY_EPOCH_FILE"
write_state 30
printf '10\n' > "$RAW_FILE"
printf '30\n' > "$PCT_FILE"
: > "$SET_LOG"
: > "$STUB_RETRY_STARTED"
: > "$STUB_RETRY_GATE"
rm -f "$STUB_RETRY_RELEASE"
export STUB_SLEEP_MODE=gate C640_KBD_DEBUG=1
hold_write_lock
schedule_restore_retries 5 0.5 2> "$DAEMON_ERR"
if wait_for_line "$STUB_RETRY_STARTED" "0.5"; then
    ok "G3-18: retry reached the sleep gate"
else
    bad "G3-18: retry never reached the sleep gate"
fi
: > "$STUB_RETRY_RELEASE"
if wait_for_file "$RESTORE_PENDING_FILE"; then
    ok "G3-18: retry staged PENDING before WRITE_LOCK"
else
    bad "G3-18: retry did not stage PENDING"
fi
_bump_test_epoch
: > "$SET_LOG"
release_write_lock_holder
export STUB_SLEEP_MODE=fast
assert_file "G3-18: epoch rotated while WRITE_LOCK was held" "$RESTORE_RETRY_EPOCH_FILE" "2"
assert_file "G3-18: stale retry wrote nothing" "$RAW_FILE" "10"
assert_eq "G3-18: stale retry issued no D-Bus write" "0" "$(grep -c 'Properties.Set' "$SET_LOG" || true)"
assert_file "G3-18: staged value rolled back to STATE_FILE" "$STATE_FILE" "30"
assert_absent "G3-18: no PENDING orphan" "$RESTORE_PENDING_FILE"
if grep -Fq 'restore retry +0.5s (gen=5): epoch superseded inside WRITE_LOCK; rolling staged value back' "$DAEMON_ERR"; then
    ok "G3-18: inside-WRITE_LOCK epoch gate rolled PENDING back"
else
    bad "G3-18: no in-lock epoch log (stderr: $(cat "$DAEMON_ERR"))"
fi

# G3-19. Blank guard, gate after sleep (1938): a failed bump revokes a
# pending G5 blank guard; the LED must stay at 30 (no forced 0).
g3_setup
export STUB_GNOME_ACTIVE=true STUB_FDO_ACTIVE=true
printf '5\n' > "$RESTORE_GEN_FILE"
printf '1\n' > "$RESTORE_RETRY_EPOCH_FILE"
printf '30\n' > "$RAW_FILE"
printf '30\n' > "$PCT_FILE"
: > "$SET_LOG"
start_gated_guard guard_blank
assert_eq "G3-19: both blank guards gated" "0.25,1.0," "$GUARD_STARTED"
failed_bump_rotates_epoch
assert_file "G3-19: generation pinned by failed publish" "$RESTORE_GEN_FILE" "5"
assert_file "G3-19: epoch rotated by failed publish" "$RESTORE_RETRY_EPOCH_FILE" "2"
release_guards
export STUB_GNOME_ACTIVE=false STUB_FDO_ACTIVE=false
assert_file "G3-19: revoked blank guard forced no 0" "$RAW_FILE" "30"
assert_eq "G3-19: revoked blank guard issued no write" "0" "$(grep -c 'Properties.Set' "$SET_LOG" || true)"
if grep -Fq 'blank guard +0.25s: retry epoch superseded after sleep; guard cancelled' "$GUARD_ERR"; then
    ok "G3-19: after-sleep epoch gate is the witness"
else
    bad "G3-19: no after-sleep epoch log (stderr: $(cat "$GUARD_ERR"))"
fi

# G3-20. Blank guard, gate after probe (1949): epoch rotates at GetActive.
g3_setup
export STUB_GNOME_ACTIVE=true STUB_FDO_ACTIVE=true
printf '5\n' > "$RESTORE_GEN_FILE"
printf '1\n' > "$RESTORE_RETRY_EPOCH_FILE"
printf '30\n' > "$RAW_FILE"
printf '30\n' > "$PCT_FILE"
: > "$SET_LOG"
start_gated_guard guard_blank
assert_eq "G3-20: both blank guards gated" "0.25,1.0," "$GUARD_STARTED"
: > "$STUB_EPOCH_ON_ACTIVE"
release_guards
export STUB_GNOME_ACTIVE=false STUB_FDO_ACTIVE=false
assert_file "G3-20: epoch rotated at the probe" "$RESTORE_RETRY_EPOCH_FILE" "2"
assert_file "G3-20: revoked blank guard forced no 0" "$RAW_FILE" "30"
assert_eq "G3-20: revoked blank guard issued no write" "0" "$(grep -c 'Properties.Set' "$SET_LOG" || true)"
# Either gated delay can reach the probe gate first; the witness is the
# after-probe gate itself, not a specific delay.
if grep -Eq 'blank guard (\+0\.25|\+1\.0)s: retry epoch superseded after probe; guard cancelled' "$GUARD_ERR"; then
    ok "G3-20: after-probe epoch gate is the witness"
else
    bad "G3-20: no after-probe epoch log (stderr: $(cat "$GUARD_ERR"))"
fi

# G3-21. Blank guard, gate inside WRITE_LOCK (1970): epoch rotates at the
# LED read after the probe, before the guard takes the write lock.
# The guard now reads the LED sysfs-first, so the sysfs fixture is made
# absent here: the read then falls back to the UPower
# GetBrightness chain, which is where the epoch-on-get injection seam
# lives.  The witness under test (the inside-WRITE_LOCK epoch gate) is
# unchanged.
g3_setup
export STUB_GNOME_ACTIVE=true STUB_FDO_ACTIVE=true
printf '5\n' > "$RESTORE_GEN_FILE"
printf '1\n' > "$RESTORE_RETRY_EPOCH_FILE"
printf '30\n' > "$RAW_FILE"
printf '30\n' > "$PCT_FILE"
rm -f "$FAKE_SYSFS"
: > "$SET_LOG"
start_gated_guard guard_blank
assert_eq "G3-21: both blank guards gated" "0.25,1.0," "$GUARD_STARTED"
: > "$STUB_EPOCH_ON_GET"
release_guards
export STUB_GNOME_ACTIVE=false STUB_FDO_ACTIVE=false
assert_file "G3-21: epoch rotated between probe and WRITE_LOCK" "$RESTORE_RETRY_EPOCH_FILE" "2"
assert_file "G3-21: revoked blank guard forced no 0" "$RAW_FILE" "30"
assert_eq "G3-21: revoked blank guard issued no write" "0" "$(grep -c 'Properties.Set' "$SET_LOG" || true)"
if grep -Fq 'blank guard +0.25s: retry epoch superseded inside WRITE_LOCK; guard cancelled' "$GUARD_ERR"; then
    ok "G3-21: inside-WRITE_LOCK epoch gate is the witness"
else
    bad "G3-21: no in-lock epoch log (stderr: $(cat "$GUARD_ERR"))"
fi

# G3-22. Unblank guard, gate after sleep (2018): exact log (G3-11 only used
# a generic grep, which a later gate could also satisfy).
g3_setup
write_state 30
printf '30\n' > "$RAW_FILE"
printf '30\n' > "$PCT_FILE"
run_fn restore_state
assert_file "G3-22: initial restore established G6" "$RESTORE_GEN_FILE" "6"
# isolate the rotation caused by the failed bump from restore_state's own bump
printf '1\n' > "$RESTORE_RETRY_EPOCH_FILE"
start_gated_guard guard_unblank 30
assert_eq "G3-22: both unblank guards gated" "0.3,0.9," "$GUARD_STARTED"
failed_bump_rotates_epoch
assert_file "G3-22: generation pinned by failed publish" "$RESTORE_GEN_FILE" "6"
assert_file "G3-22: epoch rotated by failed publish" "$RESTORE_RETRY_EPOCH_FILE" "2"
printf '10\n' > "$RAW_FILE"
: > "$SET_LOG"
release_guards
assert_file "G3-22: revoked guard wrote nothing" "$RAW_FILE" "10"
assert_eq "G3-22: revoked guard issued no D-Bus write" "0" "$(grep -c 'Properties.Set' "$SET_LOG" || true)"
if grep -Fq 'unblank guard +0.3s: retry epoch superseded after sleep; guard cancelled' "$GUARD_ERR"; then
    ok "G3-22: after-sleep epoch gate is the witness"
else
    bad "G3-22: no after-sleep epoch log (stderr: $(cat "$GUARD_ERR"))"
fi

# G3-23. Unblank guard, gate after probe (2027): epoch rotates at GetActive.
g3_setup
write_state 30
printf '30\n' > "$RAW_FILE"
printf '30\n' > "$PCT_FILE"
run_fn restore_state
# see G3-22: rewind the witness before arming so 1 -> 2 is the injected rotation
printf '1\n' > "$RESTORE_RETRY_EPOCH_FILE"
start_gated_guard guard_unblank 30
assert_eq "G3-23: both unblank guards gated" "0.3,0.9," "$GUARD_STARTED"
: > "$STUB_EPOCH_ON_ACTIVE"
printf '10\n' > "$RAW_FILE"
: > "$SET_LOG"
release_guards
assert_file "G3-23: epoch rotated at the probe" "$RESTORE_RETRY_EPOCH_FILE" "2"
assert_file "G3-23: revoked guard wrote nothing" "$RAW_FILE" "10"
assert_eq "G3-23: revoked guard issued no D-Bus write" "0" "$(grep -c 'Properties.Set' "$SET_LOG" || true)"
# Either gated delay can reach the probe gate first; the witness is the
# after-probe gate itself, not a specific delay.
if grep -Eq 'unblank guard (\+0\.3|\+0\.9)s: retry epoch superseded after probe; guard cancelled' "$GUARD_ERR"; then
    ok "G3-23: after-probe epoch gate is the witness"
else
    bad "G3-23: no after-probe epoch log (stderr: $(cat "$GUARD_ERR"))"
fi

# G3-24. Unblank guard, gate during evidence re-probe (2121): the TTL path
# releases WRITE_LOCK, re-probes ScreenSaver and MUST re-check the epoch
# before using the refreshed gsd/LED evidence.
g3_setup
write_state 30
printf '30\n' > "$RAW_FILE"
printf '30\n' > "$PCT_FILE"
export C640_KBD_GUARD_EVIDENCE_TTL=6
# G3-24 uses the same one-shot `date +%s` jump as G3-12; select it explicitly.
export C640_KBD_MONOTONIC_SOURCE=date
run_fn restore_state
# see G3-22: rewind the witness before arming so 1 -> 2 is the injected rotation
printf '1\n' > "$RESTORE_RETRY_EPOCH_FILE"
printf '10\n' > "$RAW_FILE"
printf '10\n' > "$FAKE_SYSFS"
: > "$SET_LOG"
: > "$TMP_DIR/g3-g324-count"
rm -f "$TMP_DIR/g3-date-stale-324"
export STUB_GEN_DATE_STALE="$TMP_DIR/g3-date-stale-324" STUB_GEN_DATE_STALE_SECS=10
declare -f get_brightness | sed '1s/^get_brightness ()/real_get_brightness_g324 ()/' > "$TMP_DIR/g324-getbrightness.def"
# shellcheck disable=SC1090
source "$TMP_DIR/g324-getbrightness.def"
_orig_get_brightness_g324="$(declare -f get_brightness)"
# shellcheck disable=SC2120  # forwarding wrapper intentionally passes caller args through
get_brightness() {
    local n
    n="$(cat "$TMP_DIR/g3-g324-count" 2> /dev/null || echo 0)"
    n=$((n + 1))
    printf '%s\n' "$n" > "$TMP_DIR/g3-g324-count"
    if [ "$n" -eq 2 ]; then
        : > "$TMP_DIR/g3-date-stale-324"
    fi
    real_get_brightness_g324 "$@"
}
# Arm BEFORE forking: the guard subshell inherits the export, and the counter
# file is reset after restore_state's own probe.
: > "$STUB_EPOCH_ACTIVE_COUNT_FILE"
export STUB_EPOCH_ON_NTH_ACTIVE=2
start_gated_guard guard_unblank 30
assert_eq "G3-24: both unblank guards gated" "0.3,0.9," "$GUARD_STARTED"
: > "${STUB_SLEEP_RELEASE}.0.3"
g3_wait_n=0
while ! grep -Fq 'retry epoch superseded during evidence re-probe' "$GUARD_ERR" 2> /dev/null \
    && [ "$g3_wait_n" -lt 300 ]; do
    /bin/sleep 0.02
    g3_wait_n=$((g3_wait_n + 1))
done
: > "${STUB_SLEEP_RELEASE}.0.9"
wait 2> /dev/null || true
export STUB_SLEEP_MODE=fast STUB_EPOCH_ON_NTH_ACTIVE=0 STUB_GEN_DATE_STALE=''
eval "$_orig_get_brightness_g324"
assert_file "G3-24: epoch rotated during the re-probe" "$RESTORE_RETRY_EPOCH_FILE" "2"
assert_file "G3-24: stale evidence wrote nothing" "$RAW_FILE" "10"
assert_eq "G3-24: re-probe guard issued no D-Bus write" "0" "$(grep -c 'Properties.Set' "$SET_LOG" || true)"
if grep -Fq 'evidence aged' "$GUARD_ERR"; then
    ok "G3-24: evidence TTL triggered the re-probe"
else
    bad "G3-24: no evidence-age log (stderr: $(cat "$GUARD_ERR"))"
fi
if grep -Fq 'unblank guard +0.3s: retry epoch superseded during evidence re-probe; guard cancelled' "$GUARD_ERR"; then
    ok "G3-24: re-probe epoch gate is the witness"
else
    bad "G3-24: no re-probe epoch log (stderr: $(cat "$GUARD_ERR"))"
fi

# G3-25. Unblank guard, gate inside WRITE_LOCK (2152): epoch rotates at the
# first LED read after the probe, while gsd still asks for the saved value.
g3_setup
write_state 30
printf '30\n' > "$RAW_FILE"
printf '30\n' > "$PCT_FILE"
run_fn restore_state
# see G3-22: rewind the witness before arming so 1 -> 2 is the injected rotation
printf '1\n' > "$RESTORE_RETRY_EPOCH_FILE"
printf '10\n' > "$RAW_FILE"
rm -f "$FAKE_SYSFS" # inject via UPower GetBrightness
: > "$SET_LOG"
start_gated_guard guard_unblank 30
assert_eq "G3-25: both unblank guards gated" "0.3,0.9," "$GUARD_STARTED"
: > "$STUB_EPOCH_ON_GET"
release_guards
assert_file "G3-25: epoch rotated between probe and WRITE_LOCK" "$RESTORE_RETRY_EPOCH_FILE" "2"
assert_file "G3-25: guard wrote nothing" "$RAW_FILE" "10"
assert_eq "G3-25: guard issued no D-Bus write" "0" "$(grep -c 'Properties.Set' "$SET_LOG" || true)"
if grep -Fq 'unblank guard +0.3s: retry epoch superseded inside WRITE_LOCK; guard cancelled' "$GUARD_ERR"; then
    ok "G3-25: inside-WRITE_LOCK epoch gate is the witness"
else
    bad "G3-25: no in-lock epoch log (stderr: $(cat "$GUARD_ERR"))"
fi

# --- Phase D (17th re-review finding #3): common-mode revocation + TTL -----
# The generation publish and the epoch rotation share _atomic_publish_text().
# When that channel fails as a whole, the epoch must be revoked IN PLACE
# (`: >` / `rm -f`); if even that fails, every writer must fail closed.

# G3-26. Both publishes fail together.  Retry + both guard families were armed
# with epoch=1; after the in-place revocation all four workers must cancel and
# leave RAW/PCT/STATE_FILE/PENDING untouched.
g3_setup
printf '5\n' > "$RESTORE_GEN_FILE"
printf '1\n' > "$RESTORE_RETRY_EPOCH_FILE"
write_state 30
printf '10\n' > "$RAW_FILE"
printf '30\n' > "$PCT_FILE"
: > "$SET_LOG"
arm_gated_retry "G3-26" 5
export STUB_GNOME_ACTIVE=true STUB_FDO_ACTIVE=true
GUARD_GATE_MIN=4
start_gated_guard g3_arm_unblank_and_blank 30
assert_eq "G3-26: all four guards gated" "0.25,0.3,0.9,1.0," "$GUARD_STARTED"
export STUB_GEN_MKTEMP_FAIL=1
g3_bump_rc
export STUB_GEN_MKTEMP_FAIL=0
assert_eq "G3-26: common-mode bump failed" "1" "$G3_RC"
assert_file "G3-26: generation stayed at 5" "$RESTORE_GEN_FILE" "5"
assert_eq "G3-26: epoch revoked in place (0 bytes)" "0" \
    "$(wc -c < "$RESTORE_RETRY_EPOCH_FILE" | tr -d '[:space:]')"
assert_eq "G3-26: revoked epoch reads INVALID" "INVALID" "$(_read_retry_epoch)"
: > "$STUB_RETRY_RELEASE"
release_guards
export STUB_GNOME_ACTIVE=false STUB_FDO_ACTIVE=false
export STUB_SLEEP_MODE=fast
assert_zero_writes "G3-26" 10 30 30
if grep -Fq 'restore retry +0.5s (gen=5): epoch superseded after sleep; retry cancelled' "$DAEMON_ERR"; then
    ok "G3-26: retry cancellation witness"
else
    bad "G3-26: no retry cancellation log (stderr: $(cat "$DAEMON_ERR"))"
fi
if grep -Fq 'unblank guard +0.3s: retry epoch superseded after sleep; guard cancelled' "$GUARD_ERR"; then
    ok "G3-26: unblank guard cancellation witness"
else
    bad "G3-26: no unblank cancellation log (stderr: $(cat "$GUARD_ERR"))"
fi
if grep -Fq 'blank guard +0.25s: retry epoch superseded after sleep; guard cancelled' "$GUARD_ERR"; then
    ok "G3-26: blank guard cancellation witness"
else
    bad "G3-26: no blank cancellation log (stderr: $(cat "$GUARD_ERR"))"
fi

# G3-27. Revocation itself fails (the epoch path is a directory, so both
# `: >` and `rm -f` fail).  The leftover directory reads as INVALID but must
# NOT be accepted: COORDINATION_UNHEALTHY makes all gates and arming fail.
g3_setup
printf '5\n' > "$RESTORE_GEN_FILE"
rm -f "$RESTORE_RETRY_EPOCH_FILE"
mkdir "$RESTORE_RETRY_EPOCH_FILE"
assert_eq "G3-27: baseline gate rejects the directory" "1" "$(run_fn_rc _epoch_is_current 1)"
export STUB_GEN_MKTEMP_FAIL=1
g3_bump_rc
export STUB_GEN_MKTEMP_FAIL=0
assert_eq "G3-27: bump failed" "1" "$G3_RC"
assert_eq "G3-27: coordination marked unhealthy" "1" "$COORDINATION_UNHEALTHY"
assert_present "G3-27: fail-closed marker persisted for forked workers" "$UNHEALTHY_MARKER"
assert_log_matches "G3-27: fail-closed warning" "$DAEMON_ERR" 'all brightness writers fail closed'
assert_eq "G3-27: gate fails closed after failed revocation" "1" "$(run_fn_rc _epoch_is_current 1)"
run_fn schedule_restore_retries 5 0.5
run_fn guard_unblank 30
run_fn guard_blank
assert_absent "G3-27: no retry armed" "$STUB_RETRY_STARTED"
assert_absent "G3-27: no guard armed" "$STUB_SLEEP_STARTED"
rm -rf "$RESTORE_RETRY_EPOCH_FILE"

# G3-28. INVALID == INVALID is never current, and a healthy-looking numeric
# token is rejected when the channel cannot prove writability (force hook).
g3_setup
printf 'INVALID\n' > "$RESTORE_RETRY_EPOCH_FILE"
assert_eq "G3-28: INVALID == INVALID rejected" "1" "$(run_fn_rc _epoch_is_current INVALID)"
printf '1\n' > "$RESTORE_RETRY_EPOCH_FILE"
export C640_KBD_FORCE_COORD_UNHEALTHY=1
assert_eq "G3-28: unwritable channel rejected" "1" "$(run_fn_rc _epoch_is_current 1)"
run_fn schedule_restore_retries 5 0.5
run_fn guard_unblank 30
run_fn guard_blank
assert_absent "G3-28: no retry armed on unhealthy channel" "$STUB_RETRY_STARTED"
assert_absent "G3-28: no guard armed on unhealthy channel" "$STUB_SLEEP_STARTED"
export C640_KBD_FORCE_COORD_UNHEALTHY=0

# G3-28b. The SAME rejection with a WRITABLE channel but an INVALID epoch.
# The three arming gates themselves must refuse to fork; testing only
# _epoch_is_current lets a mutant that drops a gate survive.  Gate-mode sleeps
# plus STUB_RETRY_GATE make a would-be fork observable.  stderr is APPENDED to
# one dedicated file because run_fn()/2> would overwrite earlier logs.
printf 'INVALID\n' > "$RESTORE_RETRY_EPOCH_FILE"
G3_28B_ERR="$TMP_DIR/g3-28b-arm.err"
: > "$G3_28B_ERR"
rm -f "$STUB_RETRY_STARTED" "$STUB_SLEEP_STARTED" "$STUB_RETRY_RELEASE"
: > "$STUB_RETRY_GATE"
export STUB_SLEEP_MODE=gate C640_KBD_DEBUG=1
schedule_restore_retries 5 0.5 2>> "$G3_28B_ERR" || true
guard_unblank 30 2>> "$G3_28B_ERR" || true
guard_blank 2>> "$G3_28B_ERR" || true
# A forked worker records its gated sleep almost immediately; give it a short
# bounded window before declaring that nothing was armed.
g3_28b_n=0
while [ "$g3_28b_n" -lt 25 ] && [ ! -e "$STUB_RETRY_STARTED" ] && [ ! -e "$STUB_SLEEP_STARTED" ]; do
    /bin/sleep 0.02
    g3_28b_n=$((g3_28b_n + 1))
done
assert_absent "G3-28b: no retry armed with INVALID epoch" "$STUB_RETRY_STARTED"
assert_absent "G3-28b: no guard armed with INVALID epoch" "$STUB_SLEEP_STARTED"
assert_log_matches "G3-28b: retry arming gate logged" "$G3_28B_ERR" 'restore retries: retry epoch invalid/unwritable; not arming'
assert_log_matches "G3-28b: unblank arming gate logged" "$G3_28B_ERR" 'unblank guard: retry epoch invalid/unwritable; not arming'
assert_log_matches "G3-28b: blank arming gate logged" "$G3_28B_ERR" 'blank guard: retry epoch invalid/unwritable; not arming'
# Release every gate in case a mutant forked a worker before we asserted.
: > "$STUB_RETRY_RELEASE"
: > "$STUB_SLEEP_RELEASE"
wait 2> /dev/null || true
export STUB_SLEEP_MODE=fast C640_KBD_DEBUG=0
rm -f "$STUB_RETRY_GATE"

# G3-29. A WRITE_LOCK acquisition failure also revokes the epoch: without the
# lock there is no atomic bump, so every worker armed in the old cycle must be
# cancelled (reviewer #3's residual path).
g3_setup
printf '5\n' > "$RESTORE_GEN_FILE"
printf '1\n' > "$RESTORE_RETRY_EPOCH_FILE"
write_state 30
printf '10\n' > "$RAW_FILE"
printf '30\n' > "$PCT_FILE"
: > "$SET_LOG"
arm_gated_retry "G3-29" 5
export STUB_FLOCK_FAIL_FD=209 STUB_FLOCK_FAIL_COUNT=1
g3_bump_rc
export STUB_FLOCK_FAIL_FD='' STUB_FLOCK_FAIL_COUNT=0
assert_eq "G3-29: lock failure returns 1" "1" "$G3_RC"
assert_eq "G3-29: epoch revoked after lock failure" "INVALID" "$(_read_retry_epoch)"
: > "$STUB_RETRY_RELEASE"
wait 2> /dev/null || true
export STUB_SLEEP_MODE=fast
assert_zero_writes "G3-29" 10 30 30
assert_log_matches "G3-29: lock-failure revocation logged" "$DAEMON_ERR" 'invalidating retry epoch'

# G3-30. Recovery after INVALID must not resurrect a worker that captured 1:
# the epoch becomes a fresh nonce, and later initializations advance the seq.
g3_setup
printf '5\n' > "$RESTORE_GEN_FILE"
printf '1\n' > "$RESTORE_RETRY_EPOCH_FILE"
write_state 30
printf '10\n' > "$RAW_FILE"
printf '30\n' > "$PCT_FILE"
: > "$SET_LOG"
arm_gated_retry "G3-30" 5
export STUB_GEN_MKTEMP_FAIL=1
g3_bump_rc
export STUB_GEN_MKTEMP_FAIL=0
assert_eq "G3-30: common-mode bump failed" "1" "$G3_RC"
assert_eq "G3-30: epoch INVALID before recovery" "INVALID" "$(_read_retry_epoch)"
g3_bump_rc
assert_eq "G3-30: recovery bump succeeds" "0" "$G3_RC"
assert_file "G3-30: generation advanced to 6" "$RESTORE_GEN_FILE" "6"
ep1="$(_read_retry_epoch)"
if [[ "$ep1" =~ ^R1-[0-9]+-[0-9]+$ ]]; then
    ok "G3-30: INVALID recovery mints a pid-qualified nonce"
else
    bad "G3-30: recovery did not mint an R1-<pid>-<rand> nonce (got '$ep1')"
fi
rm -f "$RESTORE_RETRY_EPOCH_FILE"
run_fn _ensure_retry_epoch
ep2="$(_read_retry_epoch)"
if [[ "$ep2" =~ ^R2-[0-9]+-[0-9]+$ ]]; then
    ok "G3-30: absent initialization mints a fresh pid-qualified nonce"
else
    bad "G3-30: absent initialization did not mint an R2-<pid>-<rand> nonce (got '$ep2')"
fi
printf 'INVALID\n' > "$RESTORE_RETRY_EPOCH_FILE"
run_fn _ensure_retry_epoch
ep3="$(_read_retry_epoch)"
if [[ "$ep3" =~ ^R3-[0-9]+-[0-9]+$ ]]; then
    ok "G3-30: INVALID initialization mints a fresh pid-qualified nonce"
else
    bad "G3-30: INVALID initialization did not mint an R3-<pid>-<rand> nonce (got '$ep3')"
fi
assert_eq "G3-30: nonce sequence advanced three times" "3" "$retry_epoch_seq"
: > "$STUB_RETRY_RELEASE"
wait 2> /dev/null || true
export STUB_SLEEP_MODE=fast
assert_zero_writes "G3-30" 10 30 30

# G3-31. The TTL stamp is taken AFTER backend setup and the gated sleep but
# BEFORE the first evidence query.  A slow GetActive that advances the fake
# clock by 7s must therefore force a re-probe and only then a write.  A mutant
# that moves the stamp back after the probe (M5) sees age 0 and never re-probes.
g3_setup
printf '100.00\n' > "$FAKE_UPTIME"
export C640_KBD_MONOTONIC_SOURCE=uptime C640_KBD_MONOTONIC_FILE="$FAKE_UPTIME"
export C640_KBD_GUARD_EVIDENCE_TTL=6
write_state 30
printf '30\n' > "$RAW_FILE"
printf '30\n' > "$PCT_FILE"
: > "$SET_LOG"
run_fn restore_state
start_gated_guard guard_unblank 30
assert_eq "G3-31: both unblank guards gated" "0.3,0.9," "$GUARD_STARTED"
# Create a write intent only AFTER the guards are parked.  The clock must age
# DURING the evidence query (not during the gated sleep): the gdbus stub
# consumes this one-shot marker on the first GetActive after the stamp.
printf '10\n' > "$RAW_FILE"
printf '10\n' > "$FAKE_SYSFS"
# The initial restore's own write is not part of this assertion.
: > "$SET_LOG"
: > "$GDBUS_LOG"
export STUB_SLOW_ACTIVE_UPTIME=107.00
: > "$STUB_SLOW_ACTIVE"
# Release one delay at a time: the test flock stub is not atomic between two
# simultaneous acquirers, so both guards waking together could both pass the
# marker check and write twice (a harness race, not a daemon race).
: > "${STUB_SLEEP_RELEASE}.0.3"
g3_wait_n=0
while [ "$(grep -c 'Properties.Set' "$SET_LOG" 2> /dev/null || true)" -eq 0 ] && [ "$g3_wait_n" -lt 300 ]; do
    /bin/sleep 0.02
    g3_wait_n=$((g3_wait_n + 1))
done
: > "${STUB_SLEEP_RELEASE}.0.9"
wait 2> /dev/null || true
export STUB_SLEEP_MODE=fast
assert_file "G3-31: guard re-set after re-probe" "$RAW_FILE" "30"
assert_eq "G3-31: exactly one re-set" "1" "$(grep -c 'Properties.Set' "$SET_LOG" || true)"
assert_log_matches "G3-31: TTL re-probe triggered" "$GUARD_ERR" 'evidence aged'
probe_n="$(grep -c -F 'Properties.Get org.gnome.SettingsDaemon.Power.Keyboard Brightness' "$GDBUS_LOG" || true)"
if [ "$probe_n" -ge 2 ]; then
    ok "G3-31: gsd witness was actually re-probed ($probe_n reads)"
else
    bad "G3-31: gsd witness was not re-probed ($probe_n reads)"
fi

# G3-32. A monotonic clock that moves BACKWARDS must be treated as expired,
# never as a negative age that passes the TTL check.  A deterministic
# decreasing clock makes both inside-lock checks stale until the bounded
# re-probe limit cancels the guard.
g3_setup
write_state 30
printf '30\n' > "$PCT_FILE"
printf '10\n' > "$RAW_FILE"
: > "$SET_LOG"
: > "$TMP_DIR/g3-g332-count"
_orig_monotonic_ms_g332="$(declare -f _monotonic_ms)"
_monotonic_ms() {
    local n
    n="$(/bin/cat "$TMP_DIR/g3-g332-count" 2> /dev/null || echo 0)"
    n=$((n + 1))
    printf '%s\n' "$n" > "$TMP_DIR/g3-g332-count"
    printf '%s' "$((200000 - n * 10000))"
}
run_fn guard_unblank 30
wait 2> /dev/null || true
eval "$_orig_monotonic_ms_g332"
assert_file "G3-32: backward clock caused no write" "$RAW_FILE" "10"
assert_eq "G3-32: no D-Bus write" "0" "$(grep -c 'Properties.Set' "$SET_LOG" || true)"
assert_log_matches "G3-32: backward clock logged" "$DAEMON_ERR" 'moved backwards'

# G3-33. COORDINATION_UNHEALTHY is process-local, so a worker forked BEFORE a
# failed revocation would still write.  The decision is mirrored to a marker
# file that every gate reads at check time.  This is the observable model of
# an append-only epoch inode (`: >` / `rm -f` fail but `: >>` succeeds).
g3_setup
printf '5\n' > "$RESTORE_GEN_FILE"
printf '1\n' > "$RESTORE_RETRY_EPOCH_FILE"
write_state 30
printf '10\n' > "$RAW_FILE"
printf '30\n' > "$PCT_FILE"
: > "$SET_LOG"
arm_gated_retry "G3-33" 5
start_gated_guard guard_unblank 30
start_gated_guard guard_blank
assert_absent "G3-33: no marker before the failure" "$UNHEALTHY_MARKER"
# Materialize the fail-closed decision AFTER the workers were forked: only
# the marker (not the in-memory flag) can reach those children.
: > "$UNHEALTHY_MARKER"
G3_33_ERR="$TMP_DIR/g3-33-arm.err"
: > "$G3_33_ERR"
rm -f "$STUB_RETRY_STARTED" "$STUB_SLEEP_STARTED"
: > "$STUB_RETRY_GATE"
export STUB_SLEEP_MODE=gate
schedule_restore_retries 5 0.5 2>> "$G3_33_ERR" || true
guard_unblank 30 2>> "$G3_33_ERR" || true
guard_blank 2>> "$G3_33_ERR" || true
g3_33_n=0
while [ "$g3_33_n" -lt 25 ] && [ ! -e "$STUB_RETRY_STARTED" ] && [ ! -e "$STUB_SLEEP_STARTED" ]; do
    /bin/sleep 0.02
    g3_33_n=$((g3_33_n + 1))
done
assert_absent "G3-33: no retry armed with persistent marker" "$STUB_RETRY_STARTED"
assert_absent "G3-33: no guard armed with persistent marker" "$STUB_SLEEP_STARTED"
assert_log_matches "G3-33: retry arming refused" "$G3_33_ERR" 'restore retries: retry epoch invalid/unwritable; not arming'
assert_log_matches "G3-33: unblank arming refused" "$G3_33_ERR" 'unblank guard: retry epoch invalid/unwritable; not arming'
assert_log_matches "G3-33: blank arming refused" "$G3_33_ERR" 'blank guard: retry epoch invalid/unwritable; not arming'
# Open every gate so old and (under mutation) newly forked workers all exit.
: > "$STUB_RETRY_RELEASE"
: > "$STUB_SLEEP_RELEASE"
: > "${STUB_SLEEP_RELEASE}.0.25" "${STUB_SLEEP_RELEASE}.0.3" \
    "${STUB_SLEEP_RELEASE}.0.9" "${STUB_SLEEP_RELEASE}.1.0"
wait 2> /dev/null || true
export STUB_SLEEP_MODE=fast
rm -f "$STUB_RETRY_GATE"
assert_zero_writes "G3-33" 10 30 30
# A verified initialization retires the marker so a later cycle can arm.
run_fn _ensure_retry_epoch
assert_absent "G3-33: _ensure_retry_epoch cleared the marker" "$UNHEALTHY_MARKER"

# G3-34. A FIFO at the epoch path must be unlinked, not opened for truncation:
# `: > fifo` blocks forever when no writer is attached, so revocation would
# hang instead of cancelling armed workers.
g3_setup
rm -f "$RESTORE_RETRY_EPOCH_FILE"
mkfifo "$RESTORE_RETRY_EPOCH_FILE"
G3_34_DONE="$TMP_DIR/g3-34-done"
rm -f "$G3_34_DONE"
(_invalidate_retry_epoch > /dev/null 2>> "$DAEMON_ERR" && : > "$G3_34_DONE") &
g3_34_pid=$!
if wait_for_file "$G3_34_DONE"; then
    ok "G3-34: FIFO invalidation returned without blocking"
else
    bad "G3-34: FIFO invalidation blocked on open-for-truncate"
fi
kill "$g3_34_pid" 2> /dev/null || true
wait "$g3_34_pid" 2> /dev/null || true
assert_absent "G3-34: FIFO unlinked" "$RESTORE_RETRY_EPOCH_FILE"
assert_eq "G3-34: absent epoch reads INVALID" "INVALID" "$(_read_retry_epoch)"

# G3-35. An unavailable evidence clock must be reported as such; printing
# "aged 0ms > TTL" for a missing/backward clock would mislead the journal.
g3_setup
printf '30\n' > "$PCT_FILE"
printf '10\n' > "$RAW_FILE"
: > "$SET_LOG"
_orig_monotonic_ms_g335="$(declare -f _monotonic_ms)"
_monotonic_ms() { return 1; }
run_fn guard_unblank 30
wait 2> /dev/null || true
eval "$_orig_monotonic_ms_g335"
assert_file "G3-35: unavailable clock caused no write" "$RAW_FILE" "10"
assert_eq "G3-35: no D-Bus write" "0" "$(grep -c 'Properties.Set' "$SET_LOG" || true)"
assert_log_matches "G3-35: unavailable clock logged" "$DAEMON_ERR" 'evidence clock unavailable'
if grep -q 'evidence aged' "$DAEMON_ERR"; then
    bad "G3-35: misleading 'evidence aged' log for an unavailable clock"
else
    ok "G3-35: no misleading 'evidence aged' log"
fi

# G3-36. A VERIFIED rotate retires the persistent fail-closed marker left by an
# earlier cycle: otherwise workers forked before that failure stay fail-closed
# forever, and no later cycle can arm a retry or a guard.
g3_setup
printf '9\n' > "$RESTORE_RETRY_EPOCH_FILE"
: > "$UNHEALTHY_MARKER"
write_state 30
printf '10\n' > "$RAW_FILE"
printf '30\n' > "$PCT_FILE"
: > "$SET_LOG"
g3_bump_rc
assert_eq "G3-36: bump succeeds with a stale marker" "0" "$G3_RC"
assert_absent "G3-36: verified rotate cleared the marker" "$UNHEALTHY_MARKER"
assert_file "G3-36: epoch is a normal numeric value" "$RESTORE_RETRY_EPOCH_FILE" "10"
assert_eq "G3-36: coordination flag stays healthy" "0" "$COORDINATION_UNHEALTHY"
if grep -q 'fail closed' "$DAEMON_ERR"; then
    bad "G3-36: unexpected fail-closed log"
else
    ok "G3-36: no fail-closed log"
fi
# A stale retry (old gen 5) must still be armable after the rotate, proving the
# marker no longer blocks gates; it cancels without writing once released.
arm_gated_retry "G3-36" 5
: > "$STUB_RETRY_RELEASE"
wait 2> /dev/null || true
export STUB_SLEEP_MODE=fast
assert_zero_writes "G3-36" 10 30 30

# G3-37. A restart must not merely retire a persistent unhealthy marker: the
# earlier process could have forked a worker that still holds the OLD numeric
# epoch (revocation failed in place, e.g. an append-only inode).  Initialization
# must mint a fresh nonce BEFORE clearing the marker, so that survivor fails
# every epoch gate instead of writing after the restart.
g3_setup
printf '5\n' > "$RESTORE_GEN_FILE"
printf '1\n' > "$RESTORE_RETRY_EPOCH_FILE"
write_state 30
printf '10\n' > "$RAW_FILE"
printf '30\n' > "$PCT_FILE"
: > "$SET_LOG"
arm_gated_retry "G3-37" 5
# The marker is materialized after the worker captured epoch "1": this is the
# persistent decision a fresh process inherits at startup.
: > "$UNHEALTHY_MARKER"
run_fn _ensure_retry_epoch
assert_absent "G3-37: marker retired only after a verified rotation" "$UNHEALTHY_MARKER"
if grep -Eq '^R[0-9]+-[0-9]+-[0-9]+$' "$RESTORE_RETRY_EPOCH_FILE"; then
    ok "G3-37: restart minted a fresh nonce"
else
    bad "G3-37: epoch did not become a nonce: $(cat "$RESTORE_RETRY_EPOCH_FILE")"
fi
: > "$STUB_RETRY_RELEASE"
wait 2> /dev/null || true
export STUB_SLEEP_MODE=fast
assert_zero_writes "G3-37" 10 30 30

# --- Phase C: per-cycle handoff identity (finding #2) ----------------------

# D1. Strict token handoff is adopted; the legacy single-integer format is
#     rejected without touching daemon state or consuming the handoff.
reset_case
write_state 9
write_handoff_suspend 7
rc="$(run_fn_rc adopt_suspend_handoff)"
assert_eq "D1: token handoff adopted" "0" "$rc"
assert_file "D1: STATE_FILE updated" "$STATE_FILE" "7"
assert_absent "D1: handoff consumed" "$HANDOFF_SUSPEND_FILE"
assert_file "D1: adopted-cycle records the token" "$ADOPTED_CYCLE_FILE" "$C640_TEST_TOKEN"

reset_case
write_state 9
write_handoff_suspend_legacy 7
rc="$(run_fn_rc adopt_suspend_handoff)"
assert_eq "D1 (legacy): rejected with FAIL" "1" "$rc"
assert_file "D1 (legacy): STATE_FILE unchanged" "$STATE_FILE" "9"
assert_present "D1 (legacy): handoff retained" "$HANDOFF_SUSPEND_FILE"
assert_absent "D1 (legacy): no adopted-cycle recorded" "$ADOPTED_CYCLE_FILE"
assert_log_matches "D1 (legacy): invalid handoff warned" "$DAEMON_ERR" 'suspend handoff invalid'

# D2. A resume flag from a different token must not be adopted with this
#     suspend handoff: zero state overwrite, zero brightness writes.
reset_case
write_state 9
write_handoff_suspend 7
write_resume_token "$C640_FOREIGN_TOKEN" suspend
: > "$SET_LOG"
rc="$(run_fn_rc handle_resume)"
assert_eq "D2: token mismatch returns FAIL" "1" "$rc"
assert_file "D2: STATE_FILE unchanged" "$STATE_FILE" "9"
assert_present "D2: suspend handoff retained" "$HANDOFF_SUSPEND_FILE"
assert_present "D2: resume flag retained" "$HANDOFF_RESUME_FILE"
assert_eq "D2: zero Properties.Set" "0" "$(grep -c 'Properties.Set' "$SET_LOG" || true)"
assert_log_matches "D2: token mismatch logged" "$DAEMON_ERR" 'token mismatch'

# D3. Strict parser: missing 'published', extra column, uppercase hex and a
#     trailing CR are all refused.
reset_case
write_state 9
printf '%s 7\n' "$C640_TEST_TOKEN" > "$HANDOFF_SUSPEND_FILE"
printf '1763800000\n' > "$CYCLE_BEGIN_FILE"
rc="$(run_fn_rc adopt_suspend_handoff)"
assert_eq "D3 (no published): rejected" "1" "$rc"
assert_file "D3 (no published): STATE_FILE unchanged" "$STATE_FILE" "9"
assert_present "D3 (no published): handoff retained" "$HANDOFF_SUSPEND_FILE"

reset_case
write_state 9
printf '%s 7 published extra\n' "$C640_TEST_TOKEN" > "$HANDOFF_SUSPEND_FILE"
printf '1763800000\n' > "$CYCLE_BEGIN_FILE"
rc="$(run_fn_rc adopt_suspend_handoff)"
assert_eq "D3 (extra column): rejected" "1" "$rc"
assert_file "D3 (extra column): STATE_FILE unchanged" "$STATE_FILE" "9"
assert_present "D3 (extra column): handoff retained" "$HANDOFF_SUSPEND_FILE"

reset_case
write_state 9
printf '%s 7 published\n' "${C640_TEST_TOKEN^^}" > "$HANDOFF_SUSPEND_FILE"
printf '1763800000\n' > "$CYCLE_BEGIN_FILE"
rc="$(run_fn_rc adopt_suspend_handoff)"
assert_eq "D3 (uppercase hex): rejected" "1" "$rc"
assert_file "D3 (uppercase hex): STATE_FILE unchanged" "$STATE_FILE" "9"
assert_present "D3 (uppercase hex): handoff retained" "$HANDOFF_SUSPEND_FILE"

reset_case
write_state 9
printf '%s 7 published\r\n' "$C640_TEST_TOKEN" > "$HANDOFF_SUSPEND_FILE"
printf '1763800000\n' > "$CYCLE_BEGIN_FILE"
rc="$(run_fn_rc adopt_suspend_handoff)"
assert_eq "D3 (trailing CR): rejected" "1" "$rc"
assert_file "D3 (trailing CR): STATE_FILE unchanged" "$STATE_FILE" "9"
assert_present "D3 (trailing CR): handoff retained" "$HANDOFF_SUSPEND_FILE"
assert_log_matches "D3: strict parser warned" "$DAEMON_ERR" 'suspend handoff invalid'

# D3 (CR separator).  [[:space:]] in bash matches CR too, so "token 7\rpublished"
# used to satisfy the strict parser and overwrite STATE_FILE.  Separators must
# be literal spaces only; the handoff must be refused and kept intact.
reset_case
write_state 9
printf '%s 7\rpublished\n' "$C640_TEST_TOKEN" > "$HANDOFF_SUSPEND_FILE"
printf '1763800000\n' > "$CYCLE_BEGIN_FILE"
rc="$(run_fn_rc adopt_suspend_handoff)"
assert_eq "D3 (CR separator): rejected" "1" "$rc"
assert_file "D3 (CR separator): STATE_FILE unchanged" "$STATE_FILE" "9"
assert_present "D3 (CR separator): handoff retained" "$HANDOFF_SUSPEND_FILE"
assert_absent "D3 (CR separator): no adopted-cycle recorded" "$ADOPTED_CYCLE_FILE"
assert_log_matches "D3 (CR separator): invalid handoff warned" "$DAEMON_ERR" 'suspend handoff invalid'

# D4. A token older than cycle-begin minus skew is a previous cycle.
reset_case
write_state 9
write_handoff_suspend_token "$C640_OLD_TOKEN" 7
rc="$(run_fn_rc adopt_suspend_handoff)"
assert_eq "D4: stale token epoch rejected" "1" "$rc"
assert_file "D4: STATE_FILE unchanged" "$STATE_FILE" "9"
assert_present "D4: stale handoff retained" "$HANDOFF_SUSPEND_FILE"
assert_log_matches "D4: staleness logged" "$DAEMON_ERR" 'is stale'

# D4 (integer overflow).  10#$begin_raw wraps at 2^64: an oversized begin
# (2^64 -> 0) would make even the OLD token look fresh and be adopted.  The
# 1-10 digit bound must reject it and leave all state untouched.
reset_case
write_state 9
write_handoff_suspend_token "$C640_OLD_TOKEN" 7
printf '18446744073709551616\n' > "$CYCLE_BEGIN_FILE"
rc="$(run_fn_rc adopt_suspend_handoff)"
assert_eq "D4 (huge begin): rejected" "1" "$rc"
assert_file "D4 (huge begin): STATE_FILE unchanged" "$STATE_FILE" "9"
assert_present "D4 (huge begin): handoff retained" "$HANDOFF_SUSPEND_FILE"
assert_absent "D4 (huge begin): no adopted-cycle recorded" "$ADOPTED_CYCLE_FILE"
assert_log_matches "D4 (huge begin): invalid begin logged" "$DAEMON_ERR" 'cycle-begin file .* invalid'

# D4 (token epoch overflow).  2^64 + the current epoch wraps back to a fresh
# epoch in 10#$tok_epoch; without the digit bound a stale cycle is adopted.
reset_case
write_state 9
printf '18446744075473351616-1000-a1b2c3d4e5f6 7 published\n' > "$HANDOFF_SUSPEND_FILE"
printf '1763800000\n' > "$CYCLE_BEGIN_FILE"
rc="$(run_fn_rc adopt_suspend_handoff)"
assert_eq "D4 (huge token epoch): rejected" "1" "$rc"
assert_file "D4 (huge token epoch): STATE_FILE unchanged" "$STATE_FILE" "9"
assert_present "D4 (huge token epoch): handoff retained" "$HANDOFF_SUSPEND_FILE"
assert_absent "D4 (huge token epoch): no adopted-cycle recorded" "$ADOPTED_CYCLE_FILE"
# B-1: the canonical token grammar rejects an oversized epoch at the strict
# parser, so the reason is now "suspend handoff invalid" (still fail closed).
assert_log_matches "D4 (huge token epoch): invalid handoff logged" "$DAEMON_ERR" 'suspend handoff invalid'

# D5. Missing cycle-begin fails closed (pre vs. PrepareForSleep not tracked).
reset_case
write_state 9
write_handoff_suspend 7
rm -f "$CYCLE_BEGIN_FILE"
rc="$(run_fn_rc adopt_suspend_handoff)"
assert_eq "D5: missing cycle-begin rejected" "1" "$rc"
assert_file "D5: STATE_FILE unchanged" "$STATE_FILE" "9"
assert_present "D5: handoff retained" "$HANDOFF_SUSPEND_FILE"
assert_log_matches "D5: missing begin logged" "$DAEMON_ERR" 'cycle-begin file .* missing'

# D6a. THE finding #2 regression: an old non-zero handoff must NEVER overwrite
#      a newer daemon state.  Through login1(false) with NO resume flag (pre
#      did not commit) the daemon now restores its OWN saved value via the
#      local fallback and leaves the handoff untouched; directly through
#      handle_resume with a stale pre epoch it fails closed with zero writes.
reset_case
write_state 9
write_handoff_suspend 7
cat > "$STUB_DIR/dbus-monitor" << 'STUB'
#!/bin/sh
printf 'signal 6 sender=:1.0 -> destination=:1.1 path=/org/freedesktop/login1\n'
printf '   boolean false\n'
STUB
chmod +x "$STUB_DIR/dbus-monitor"
: > "$DAEMON_ERR"
: > "$SET_LOG"
run_fn monitor_login1
assert_file "D6a (login1): local fallback restores the saved value, not the handoff" "$RAW_FILE" "9"
assert_absent "D6a (login1): saved state consumed by the verified local restore" "$STATE_FILE"
assert_eq "D6a (login1): exactly one Properties.Set for the local value" "1" "$(grep -c 'Properties.Set' "$SET_LOG" || true)"
assert_present "D6a (login1): suspend handoff retained (not adopted)" "$HANDOFF_SUSPEND_FILE"
assert_absent "D6a (login1): no cycle adopted" "$ADOPTED_CYCLE_FILE"
assert_log_matches "D6a (login1): no-flag fallback logged" "$DAEMON_ERR" 'no resume flag'
rm -f "$STUB_DIR/dbus-monitor"

reset_case
write_state 9
write_handoff_suspend_token "$C640_OLD_TOKEN" 7
: > "$DAEMON_ERR"
: > "$SET_LOG"
rc="$(run_fn_rc handle_resume)"
assert_eq "D6a (stale): returns FAIL" "1" "$rc"
assert_file "D6a (stale): STATE_FILE unchanged" "$STATE_FILE" "9"
assert_eq "D6a (stale): zero Properties.Set" "0" "$(grep -c 'Properties.Set' "$SET_LOG" || true)"
assert_present "D6a (stale): suspend handoff retained" "$HANDOFF_SUSPEND_FILE"
assert_log_matches "D6a (stale): staleness logged" "$DAEMON_ERR" 'is stale'

# D6b. Same, but someone forged a flag carrying the OLD token: the resume /
#      suspend cross-check must still block the overwrite.
reset_case
write_state 9
write_handoff_suspend_token "$C640_OLD_TOKEN" 7
write_resume_token "$C640_TEST_TOKEN" suspend
: > "$DAEMON_ERR"
: > "$SET_LOG"
rc="$(run_fn_rc handle_resume)"
assert_eq "D6b: forged flag returns FAIL" "1" "$rc"
assert_file "D6b: STATE_FILE unchanged" "$STATE_FILE" "9"
assert_eq "D6b: zero Properties.Set" "0" "$(grep -c 'Properties.Set' "$SET_LOG" || true)"
assert_present "D6b: suspend handoff retained" "$HANDOFF_SUSPEND_FILE"
assert_log_matches "D6b: token mismatch logged" "$DAEMON_ERR" 'token mismatch'

# D7. A reappearing copy of an already-adopted token must not overwrite a
#     newer STATE_FILE (replay barrier).
reset_case
write_state 9
write_handoff_suspend 7
run_fn adopt_suspend_handoff
write_state 100
printf '%s 7 published\n' "$C640_TEST_TOKEN" > "$HANDOFF_SUSPEND_FILE"
: > "$DAEMON_ERR"
rc="$(run_fn_rc adopt_suspend_handoff)"
assert_eq "D7: replay returns DONE without work" "0" "$rc"
assert_file "D7: newer STATE_FILE not overwritten" "$STATE_FILE" "100"
assert_present "D7: replay handoff retained" "$HANDOFF_SUSPEND_FILE"
assert_log_matches "D7: replay logged" "$DAEMON_ERR" 'already adopted'

# D8. A staged restore defers adoption WITHOUT writing adopted-cycle; the same
#     token can then be adopted once PENDING disappears.
reset_case
write_state 9
printf '7\n' > "$RESTORE_PENDING_FILE"
write_handoff_suspend 7
write_handoff_resume
rc="$(run_fn_rc adopt_suspend_handoff)"
assert_eq "D8: PENDING defers (rc 2)" "2" "$rc"
assert_absent "D8: adopted-cycle not written while deferred" "$ADOPTED_CYCLE_FILE"
assert_present "D8: handoff retained while deferred" "$HANDOFF_SUSPEND_FILE"
rm -f "$RESTORE_PENDING_FILE"
rc="$(run_fn_rc adopt_suspend_handoff)"
assert_eq "D8: retry after PENDING succeeds" "0" "$rc"
assert_file "D8: adopted-cycle written on success" "$ADOPTED_CYCLE_FILE" "$C640_TEST_TOKEN"

# D9. PrepareForSleep(true) clears stale handoffs and refreshes cycle-begin;
#     (false) only adopts when post actually published a flag.
reset_case
# Genuinely stale pair: the OLD token epoch precedes cycle-begin - skew, so
# PrepareForSleep(true) may clear both and refresh the wall-clock fence.
write_handoff_suspend_token "$C640_OLD_TOKEN" 7
write_handoff_resume
# Stage 6: stale cleanup is only allowed on a pointer-owned generation.
arm_pointer "$C640_OLD_TOKEN"
cat > "$STUB_DIR/dbus-monitor" << 'STUB'
#!/bin/sh
printf 'signal 6 sender=:1.0 -> destination=:1.1 path=/org/freedesktop/login1\n'
printf '   boolean true\n'
STUB
chmod +x "$STUB_DIR/dbus-monitor"
: > "$DAEMON_ERR"
run_fn monitor_login1
assert_absent "D9 (true): stale suspend handoff cleared" "$HANDOFF_DIR/$C640_OLD_TOKEN.suspend"
assert_absent "D9 (true): stale resume flag cleared" "$HANDOFF_DIR/$C640_OLD_TOKEN.resume"
_begin="$(cat "$CYCLE_BEGIN_FILE" 2> /dev/null || echo '')"
# R23-06: a generation-owned fence is "<epoch> <owner>"; compare the epoch.
_begin="${_begin%%[[:space:]]*}"
if [[ "$_begin" =~ ^[0-9]+$ ]] && [ "$_begin" -gt 1763800000 ]; then
    ok "D9 (true): cycle-begin refreshed to the new sleep epoch"
else
    bad "D9 (true): cycle-begin not refreshed ('$_begin')"
fi
assert_log_matches "D9 (true): saving logged" "$DAEMON_ERR" 'PrepareForSleep true'
rm -f "$STUB_DIR/dbus-monitor"

reset_case
write_state 30
write_handoff_suspend 30
write_handoff_resume
cat > "$STUB_DIR/dbus-monitor" << 'STUB'
#!/bin/sh
printf 'signal 6 sender=:1.0 -> destination=:1.1 path=/org/freedesktop/login1\n'
printf '   boolean false\n'
STUB
chmod +x "$STUB_DIR/dbus-monitor"
: > "$DAEMON_ERR"
: > "$SET_LOG"
run_fn monitor_login1
assert_file "D9 (false, flag present): adopted brightness restored" "$RAW_FILE" "30"
assert_absent "D9 (false, flag present): resume flag consumed" "$HANDOFF_RESUME_FILE"
rm -f "$STUB_DIR/dbus-monitor"
wait 2> /dev/null || true

# D10. adopted-cycle publish failure defers: handoff and flag are kept and no
#      brightness is written.  The value has already been published to
#      STATE_FILE at that point; the retry re-publishes it and then records
#      the token, so no brightness write happens twice.
reset_case
write_state 9
write_handoff_suspend 7
write_handoff_resume
export STUB_GEN_MV_FAIL=1 STUB_GEN_MV_FAIL_DEST="$ADOPTED_CYCLE_FILE"
: > "$DAEMON_ERR"
: > "$SET_LOG"
rc="$(run_fn_rc handle_resume)"
export STUB_GEN_MV_FAIL=0 STUB_GEN_MV_FAIL_DEST=''
assert_eq "D10: DEFER on adopted-cycle publish failure" "2" "$rc"
assert_file "D10: adopted value in STATE_FILE" "$STATE_FILE" "7"
assert_present "D10: suspend handoff retained" "$HANDOFF_SUSPEND_FILE"
assert_present "D10: resume flag retained" "$HANDOFF_RESUME_FILE"
assert_eq "D10: zero Properties.Set" "0" "$(grep -c 'Properties.Set' "$SET_LOG" || true)"
assert_log_matches "D10: publish failure logged" "$DAEMON_ERR" 'cannot publish adopted-cycle'

# D10a. A 4-column resume flag carries the value post verified against the
#       root marker.  It is authoritative even when the suspend copy now says
#       something else, and the divergence is journaled.
reset_case
write_state 9
write_handoff_suspend 7
write_handoff_resume_committed 9
rc="$(run_fn_rc adopt_suspend_handoff)"
assert_eq "D10a: committed value adopted" "0" "$rc"
assert_file "D10a: committed 9 overrides suspend 7" "$STATE_FILE" "9"
assert_absent "D10a: handoff consumed" "$HANDOFF_SUSPEND_FILE"
assert_file "D10a: adopted-cycle records the token" "$ADOPTED_CYCLE_FILE" "$C640_TEST_TOKEN"
assert_log_matches "D10a: committed divergence warned" "$DAEMON_ERR" 'using committed value 9'

# D10b. Legacy 3-column flags remain valid and adopt the suspend value.
reset_case
write_state 9
write_handoff_suspend 7
write_handoff_resume
rc="$(run_fn_rc adopt_suspend_handoff)"
assert_eq "D10b: legacy 3-column flag accepted" "0" "$rc"
assert_file "D10b: suspend value adopted" "$STATE_FILE" "7"
assert_absent "D10b: handoff consumed" "$HANDOFF_SUSPEND_FILE"
if grep -q 'committed value mismatch' "$DAEMON_ERR"; then
    bad "D10b: legacy flag must not log a committed mismatch"
else
    ok "D10b: legacy flag logs no committed mismatch"
fi

# D10c. 10#$committed wraps at 2^64: an oversized 4th column must fail closed
#       and leave the suspend value/state/handoff untouched.
reset_case
write_state 9
write_handoff_suspend 7
write_handoff_resume_committed 18446744073709551616
rc="$(run_fn_rc adopt_suspend_handoff)"
assert_eq "D10c: overflowing committed value rejected" "1" "$rc"
assert_file "D10c: STATE_FILE unchanged" "$STATE_FILE" "9"
assert_present "D10c: handoff retained" "$HANDOFF_SUSPEND_FILE"
assert_absent "D10c: no adopted-cycle recorded" "$ADOPTED_CYCLE_FILE"
assert_log_matches "D10c: out of range logged" "$DAEMON_ERR" 'committed value .* out of range'

# D10d. The committed value does NOT bypass the token cross-check: a
#       foreign-token flag with a valid 4th column still fails closed.
reset_case
write_state 9
write_handoff_suspend 7
write_handoff_resume_committed 9 "$C640_FOREIGN_TOKEN"
: > "$SET_LOG"
rc="$(run_fn_rc handle_resume)"
assert_eq "D10d: foreign token with committed value rejected" "1" "$rc"
assert_file "D10d: STATE_FILE unchanged" "$STATE_FILE" "9"
assert_present "D10d: suspend handoff retained" "$HANDOFF_SUSPEND_FILE"
assert_present "D10d: resume flag retained" "$HANDOFF_RESUME_FILE"
assert_eq "D10d: zero Properties.Set" "0" "$(grep -c 'Properties.Set' "$SET_LOG" || true)"
assert_log_matches "D10d: token mismatch logged" "$DAEMON_ERR" 'token mismatch'

# D10e. A legacy 3-column flag adopts the suspend value; a 20-digit suspend
#       value wraps in 10#$val_raw (2^64+7 -> 7) unless it is bounded just like
#       the committed value.  Fail closed: no adoption, no flag consumption,
#       zero Properties.Set.
reset_case
write_state 9
write_handoff_suspend_token "$C640_TEST_TOKEN" 18446744073709551623
write_handoff_resume
: > "$SET_LOG"
rc="$(run_fn_rc handle_resume)"
assert_eq "D10e: overflowing suspend value rejected" "1" "$rc"
assert_file "D10e: STATE_FILE unchanged" "$STATE_FILE" "9"
assert_present "D10e: suspend handoff retained" "$HANDOFF_SUSPEND_FILE"
assert_present "D10e: resume flag retained" "$HANDOFF_RESUME_FILE"
assert_absent "D10e: no adopted-cycle recorded" "$ADOPTED_CYCLE_FILE"
assert_eq "D10e: zero Properties.Set" "0" "$(grep -c 'Properties.Set' "$SET_LOG" || true)"
# B-1: the canonical token grammar bounds the suspend value too, so an
# oversized value is rejected by the strict parser with this reason.
assert_log_matches "D10e: invalid handoff logged" "$DAEMON_ERR" 'suspend handoff invalid'

# --- Phase D (19th re-review #4): delayed PrepareForSleep(true) -------------

# D11. pre/post commit is already published when a queued true finally runs.
#      The committed cycle handoff must survive, cycle-begin must be fenced at
#      the token epoch (never pushed to wall clock), and the following false
#      must adopt exactly once with exactly one D-Bus write.
reset_case
write_state 9
printf '1\n' > "$CYCLE_BEGIN_FILE"
start_gated_login1 1
# Publish BOTH commit files while true is still held in the stub.
printf '%s 7 published\n' "$C640_TEST_TOKEN" > "$HANDOFF_SUSPEND_FILE"
write_handoff_resume_committed 7
: > "$STUB_DBUS_RELEASE"
if ! wait_for_file_content "$CYCLE_BEGIN_FILE" '1763800000'; then
    bad "D11 (true): cycle-begin was not anchored to the token epoch"
fi
assert_present "D11 (true): committed suspend handoff retained" "$HANDOFF_SUSPEND_FILE"
assert_present "D11 (true): committed resume flag retained" "$HANDOFF_RESUME_FILE"
# The monitor logs from a pipeline subshell: wait for the line instead of
# sampling the log immediately after cycle-begin changed (micro-race).
if wait_for_line "$DAEMON_ERR" '[c640-kbd-backlight-sync] keeping committed cycle handoff'; then
    ok "D11 (true): keeping committed cycle handoff logged"
else
    bad "D11 (true): keeping committed cycle handoff logged"
fi
# The fence is causal: 1763800000 is far behind `date +%s`, so a date fence
# would push cycle-begin past the token and strand this committed cycle.
_now_epoch="$(date +%s)"
if [ "$(cat "$CYCLE_BEGIN_FILE" 2> /dev/null || echo 0)" -lt "$((_now_epoch - 1000))" ]; then
    ok "D11 (true): cycle-begin not pushed to wall clock"
else
    bad "D11 (true): cycle-begin was pushed to wall clock"
fi
: > "$STUB_DBUS_RELEASE_FALSE"
wait "$LOGIN1_PID" 2> /dev/null || true
assert_file "D11 (false): committed value 7 restored" "$RAW_FILE" "7"
assert_eq "D11 (false): exactly one Properties.Set" "1" "$(grep -c 'Properties.Set' "$SET_LOG" || true)"
assert_absent "D11 (false): suspend handoff consumed once" "$HANDOFF_SUSPEND_FILE"
assert_absent "D11 (false): resume flag consumed once" "$HANDOFF_RESUME_FILE"
assert_file "D11 (false): adopted-cycle records the token once" "$ADOPTED_CYCLE_FILE" "$C640_TEST_TOKEN"
if grep -q 'login1: resume handler failed' "$DAEMON_ERR"; then
    bad "D11 (false): login1 reported a false resume failure"
else
    ok "D11 (false): login1 reported no resume failure"
fi

# D12. A suspend/flag token mismatch is NOT a reason for PrepareForSleep(true)
#      to delete files: keep both for the adopt cross-check.  The subsequent
#      false must fail closed with unchanged state and zero D-Bus writes.
reset_case
write_state 9
printf '9\n' > "$RAW_FILE"
printf '1\n' > "$CYCLE_BEGIN_FILE"
start_gated_login1 1
printf '%s 7 published\n' "$C640_TEST_TOKEN" > "$HANDOFF_SUSPEND_FILE"
# 4-column flag (Phase B committed value) with a FOREIGN token: parsing must
# accept the shape while the cross-check still rejects the cycle.
write_handoff_resume_committed 9 "$C640_FOREIGN_TOKEN"
: > "$STUB_DBUS_RELEASE"
if ! wait_for_file_content "$CYCLE_BEGIN_FILE" '1763800000'; then
    bad "D12 (true): mismatched cycle was not fenced at the token epoch"
fi
assert_present "D12 (true): mismatched suspend handoff retained" "$HANDOFF_SUSPEND_FILE"
assert_present "D12 (true): mismatched resume flag retained" "$HANDOFF_RESUME_FILE"
if wait_for_line "$DAEMON_ERR" '[c640-kbd-backlight-sync] keeping committed cycle handoff'; then
    ok "D12 (true): keeping committed cycle handoff logged"
else
    bad "D12 (true): keeping committed cycle handoff logged"
fi
: > "$STUB_DBUS_RELEASE_FALSE"
wait "$LOGIN1_PID" 2> /dev/null || true
assert_file "D12 (false): STATE_FILE unchanged" "$STATE_FILE" "9"
assert_file "D12 (false): brightness unchanged" "$RAW_FILE" "9"
assert_eq "D12 (false): zero Properties.Set" "0" "$(grep -c 'Properties.Set' "$SET_LOG" || true)"
assert_present "D12 (false): suspend handoff still present" "$HANDOFF_SUSPEND_FILE"
assert_present "D12 (false): resume flag still present" "$HANDOFF_RESUME_FILE"
assert_absent "D12 (false): no adopted-cycle written" "$ADOPTED_CYCLE_FILE"
assert_log_matches "D12 (false): token cross-check logged" "$DAEMON_ERR" 'token mismatch'
assert_log_matches "D12 (false): rc=FAIL reported" "$DAEMON_ERR" 'login1: resume handler failed \(rc=1\)'

# D13. A genuinely stale token (epoch < cycle-begin - skew) is still cleared,
#      and cycle-begin is refreshed to the new sleep epoch.
reset_case
write_state 5
start_gated_login1 0
# write_handoff_suspend_token sets cycle-begin=1763800000; OLD token epoch
# 1763700000 is provably older than begin - skew (1763799995).
write_handoff_suspend_token "$C640_OLD_TOKEN" 7
write_handoff_resume
arm_pointer "$C640_OLD_TOKEN"
finish_gated_login1
wait_for_absent "$HANDOFF_DIR/$C640_OLD_TOKEN.suspend" || bad "D13: stale suspend handoff not cleared"
wait_for_absent "$HANDOFF_DIR/$C640_OLD_TOKEN.resume" || bad "D13: stale resume flag not cleared"
ok "D13: provably stale handoffs cleared"
_begin="$(cat "$CYCLE_BEGIN_FILE" 2> /dev/null || echo '')"
# R23-06: a generation-owned fence is "<epoch> <owner>"; compare the epoch.
_begin="${_begin%%[[:space:]]*}"
if [[ "$_begin" =~ ^[0-9]+$ ]] && [ "$_begin" -gt 1763800000 ]; then
    ok "D13: cycle-begin refreshed to the new sleep epoch"
else
    bad "D13: cycle-begin not refreshed ('$_begin')"
fi
assert_absent "D13: no adopted-cycle written" "$ADOPTED_CYCLE_FILE"
assert_eq "D13: no brightness write from cleanup" "0" "$(grep -c 'Properties.Set' "$SET_LOG" || true)"
if grep -q 'keeping committed cycle handoff' "$DAEMON_ERR"; then
    bad "D13: stale cycle wrongly reported as committed"
else
    ok "D13: stale cycle not reported as committed"
fi

# D14. No committed resume flag: restore from the daemon's OWN state instead
#      of skipping the restore, while NEVER adopting/deleting a handoff.
# D14a. Valid local state -> one verified restore, no adopt.
reset_case
write_state 9
start_gated_login1_false
finish_gated_login1
assert_file "D14a: local state 9 restored" "$RAW_FILE" "9"
assert_eq "D14a: exactly one Properties.Set" "1" "$(grep -c 'Properties.Set' "$SET_LOG" || true)"
assert_absent "D14a: state consumed after verified local restore" "$STATE_FILE"
assert_absent "D14a: no adopted-cycle written" "$ADOPTED_CYCLE_FILE"
assert_log_matches "D14a: local fallback logged" "$DAEMON_ERR" 'falling back to local daemon state'

# D14b. Invalid local state -> fail closed, no write, no adopt.
reset_case
printf 'garbage\n' > "$STATE_FILE"
start_gated_login1_false
finish_gated_login1
assert_file "D14b: brightness unchanged with invalid state" "$RAW_FILE" "42"
assert_file "D14b: invalid state left in place" "$STATE_FILE" "garbage"
assert_eq "D14b: zero Properties.Set" "0" "$(grep -c 'Properties.Set' "$SET_LOG" || true)"
assert_absent "D14b: no adopted-cycle written" "$ADOPTED_CYCLE_FILE"

# D14c. Active screen -> DEFER, keep state, no write, no adopt.
reset_case
write_state 9
export STUB_GNOME_ACTIVE=true STUB_FDO_ACTIVE=true
start_gated_login1_false
finish_gated_login1
assert_file "D14c: brightness unchanged while active" "$RAW_FILE" "42"
assert_file "D14c: state retained while deferred" "$STATE_FILE" "9"
assert_eq "D14c: zero Properties.Set" "0" "$(grep -c 'Properties.Set' "$SET_LOG" || true)"
assert_absent "D14c: no adopted-cycle written" "$ADOPTED_CYCLE_FILE"
export STUB_GNOME_ACTIVE=false STUB_FDO_ACTIVE=false

# D14d. A STALE handoff must be ignored: restore local state, leave the
#       handoff (and its value) untouched, and never write adopted-cycle.
reset_case
write_state 9
start_gated_login1_false
write_handoff_suspend_token "$C640_OLD_TOKEN" 7
finish_gated_login1
assert_file "D14d: local state restored, stale handoff value ignored" "$RAW_FILE" "9"
assert_eq "D14d: exactly one Properties.Set" "1" "$(grep -c 'Properties.Set' "$SET_LOG" || true)"
assert_present "D14d: stale suspend handoff untouched" "$HANDOFF_SUSPEND_FILE"
assert_absent "D14d: no adopted-cycle written" "$ADOPTED_CYCLE_FILE"

# D14e. A FRESH handoff without a resume flag is uncommitted: the local path
#       must not adopt it.  This is the mutation detector for "local-only +
#       adopt" (which would write 7 instead of the saved 9).
reset_case
write_state 9
start_gated_login1_false
write_handoff_suspend 7
finish_gated_login1
assert_file "D14e: uncommitted handoff value not adopted" "$RAW_FILE" "9"
assert_eq "D14e: exactly one Properties.Set" "1" "$(grep -c 'Properties.Set' "$SET_LOG" || true)"
assert_present "D14e: uncommitted suspend handoff untouched" "$HANDOFF_SUSPEND_FILE"
assert_absent "D14e: no adopted-cycle written" "$ADOPTED_CYCLE_FILE"

# D15. P2 regression: a poisoned FUTURE cycle-begin (or a clock rollback)
#      makes `token epoch < begin - skew`, which used to delete BOTH files
#      including the commit proof.  The following false then fell back to the
#      stale local 9 and wrote the WRONG brightness instead of the committed 7.
#      A matching 4-column flag must win over the wall-clock fence: keep both
#      files, re-anchor cycle-begin to the token epoch, then adopt exactly 7.
#      Mutation detector: removing the commit-proof branch deletes both files
#      here, so this case fails with RAW=9 / missing handoffs.
reset_case
write_state 9
printf '1900000000\n' > "$CYCLE_BEGIN_FILE"
start_gated_login1 1
printf '%s 7 published\n' "$C640_TEST_TOKEN" > "$HANDOFF_SUSPEND_FILE"
write_handoff_resume_committed 7
: > "$STUB_DBUS_RELEASE"
if ! wait_for_file_content "$CYCLE_BEGIN_FILE" '1763800000'; then
    bad "D15 (true): cycle-begin not re-anchored to the token epoch"
fi
assert_present "D15 (true): committed suspend handoff retained" "$HANDOFF_SUSPEND_FILE"
assert_present "D15 (true): committed resume flag retained" "$HANDOFF_RESUME_FILE"
if wait_for_line "$DAEMON_ERR" '[c640-kbd-backlight-sync] keeping committed cycle handoff'; then
    ok "D15 (true): keeping committed cycle handoff logged"
else
    bad "D15 (true): keeping committed cycle handoff logged"
fi
: > "$STUB_DBUS_RELEASE_FALSE"
wait "$LOGIN1_PID" 2> /dev/null || true
assert_file "D15 (false): committed value 7 restored" "$RAW_FILE" "7"
assert_eq "D15 (false): exactly one Properties.Set" "1" "$(grep -c 'Properties.Set' "$SET_LOG" || true)"
if grep -Eq 'int32 9([^0-9]|$)' "$SET_LOG"; then
    bad "D15 (false): stale local value 9 was written (SET_LOG: $(cat "$SET_LOG"))"
else
    ok "D15 (false): stale local value 9 never written"
fi
assert_absent "D15 (false): suspend handoff consumed once" "$HANDOFF_SUSPEND_FILE"
assert_absent "D15 (false): resume flag consumed once" "$HANDOFF_RESUME_FILE"
assert_file "D15 (false): adopted-cycle records the token once" "$ADOPTED_CYCLE_FILE" "$C640_TEST_TOKEN"
if grep -q 'login1: resume handler failed' "$DAEMON_ERR"; then
    bad "D15 (false): login1 reported a false resume failure"
else
    ok "D15 (false): login1 reported no resume failure"
fi

# D16. Phase D P3-1: the upgrade window (old hook + new daemon) leaves a
#      legacy 3-column resume flag.  Its token matching the live published
#      suspend handoff is the same proof adopt_suspend_handoff() accepts, so a
#      delayed true with a poisoned FUTURE begin must keep BOTH files and
#      re-anchor cycle-begin; the following false must adopt the suspend value.
#      Mutation detector: restricting the proof parser to 4 columns deletes
#      both files here, so false restores the stale local 9 instead of 7.
reset_case
write_state 9
printf '1900000000\n' > "$CYCLE_BEGIN_FILE"
start_gated_login1 1
printf '%s 7 published\n' "$C640_TEST_TOKEN" > "$HANDOFF_SUSPEND_FILE"
write_resume_token "$C640_TEST_TOKEN" suspend
: > "$STUB_DBUS_RELEASE"
if ! wait_for_file_content "$CYCLE_BEGIN_FILE" '1763800000'; then
    bad "D16 (true): legacy 3-column cycle not fenced at the token epoch"
fi
assert_present "D16 (true): suspend handoff retained" "$HANDOFF_SUSPEND_FILE"
assert_present "D16 (true): legacy 3-column resume flag retained" "$HANDOFF_RESUME_FILE"
if wait_for_line "$DAEMON_ERR" '[c640-kbd-backlight-sync] keeping committed cycle handoff'; then
    ok "D16 (true): legacy 3-column proof logged"
else
    bad "D16 (true): legacy 3-column proof logged"
fi
: > "$STUB_DBUS_RELEASE_FALSE"
wait "$LOGIN1_PID" 2> /dev/null || true
assert_file "D16 (false): legacy commit adopted suspend value 7" "$RAW_FILE" "7"
assert_eq "D16 (false): exactly one Properties.Set" "1" "$(grep -c 'Properties.Set' "$SET_LOG" || true)"
if grep -Eq 'int32 9([^0-9]|$)' "$SET_LOG"; then
    bad "D16 (false): stale local value 9 was written (SET_LOG: $(cat "$SET_LOG"))"
else
    ok "D16 (false): stale local value 9 never written"
fi
assert_absent "D16 (false): suspend handoff consumed once" "$HANDOFF_SUSPEND_FILE"
assert_absent "D16 (false): resume flag consumed once" "$HANDOFF_RESUME_FILE"
assert_file "D16 (false): adopted-cycle records the token once" "$ADOPTED_CYCLE_FILE" "$C640_TEST_TOKEN"
if grep -q 'login1: resume handler failed' "$DAEMON_ERR"; then
    bad "D16 (false): login1 reported a false resume failure"
else
    ok "D16 (false): login1 reported no resume failure"
fi

# D17. Phase D P3-2: a failed `date +%s` must never publish an empty
#      cycle-begin.  A stale pair forces the fence-refresh path; with the
#      clock broken, the existing begin is the only trustworthy epoch and is
#      re-published verbatim (the mv log proves a publish really happened, not
#      merely an untouched file).  Removing the || printf fallback FAILS here.
reset_case
write_state 9
printf '1763800123\n' > "$CYCLE_BEGIN_FILE"
printf '%s 7 published\n' "$C640_OLD_TOKEN" > "$HANDOFF_SUSPEND_FILE"
write_resume_token "$C640_FOREIGN_TOKEN" suspend
arm_pointer "$C640_OLD_TOKEN"
export STUB_DATE_FAIL=1
run_fn _prepare_for_sleep_true_cleanup
export STUB_DATE_FAIL=0
# R23-06: the fallback epoch is kept, now bound to the old generation owner.
_fence="$(/bin/cat "$CYCLE_BEGIN_FILE" 2> /dev/null || echo '')"
assert_eq "D17: existing cycle-begin epoch kept on date failure" "1763800123" "${_fence%%[[:space:]]*}"
assert_eq "D17: fallback fence bound to the old generation" "$C640_OLD_TOKEN" "${_fence#* }"
assert_absent "D17: stale suspend handoff cleared" "$HANDOFF_DIR/$C640_OLD_TOKEN.suspend"
assert_absent "D17: stale resume flag cleared" "$HANDOFF_DIR/$C640_OLD_TOKEN.resume"
if grep -Fq -- "$CYCLE_BEGIN_FILE" "$GEN_FAULT_LOG"; then
    ok "D17: cycle-begin published from the fallback epoch"
else
    bad "D17: no cycle-begin publish from the fallback (GEN_FAULT_LOG: $(cat "$GEN_FAULT_LOG"))"
fi
assert_eq "D17: no brightness write from cleanup" "0" "$(grep -c 'Properties.Set' "$SET_LOG" || true)"

# --- Stage 6 (20th re-review #6): generation ownership ---------------------

C640_NEW_TOKEN="1763800200-2000-abcdefabcdef"

# D18. The residual race: cleanup decides kept=0, publishes its barrier, then
#      the ROOT publishes a COMPLETE new pair (unique + pointer) before the
#      rm.  Re-validation must abort: no rm, no fence, new pair intact, and
#      the following false adopts exactly once with the new committed value.
#      Mutation detectors: fixed-path rm deletes the fixed new-pair mirror;
#      removing the barrier means the gate is never observed and this case
#      fails the wait for $CLEANUP_BARRIER_FILE.
reset_case
write_state 5
printf '1763800100\n' > "$CYCLE_BEGIN_FILE"
printf '%s 7 published\n' "$C640_TEST_TOKEN" > "$HANDOFF_SUSPEND_FILE"
write_resume_token "$C640_FOREIGN_TOKEN" suspend
arm_pointer "$C640_TEST_TOKEN"
D18_STARTED="$TMP_DIR/d18-cleanup-started"
D18_RELEASE="$TMP_DIR/d18-cleanup-release"
rm -f "$D18_STARTED" "$D18_RELEASE"
export C640_KBD_TEST_MODE=1 C640_KBD_CLEANUP_TEST_STARTED="$D18_STARTED" \
    C640_KBD_CLEANUP_TEST_GATE="$D18_RELEASE"
_prepare_for_sleep_true_cleanup 2> "$DAEMON_ERR" &
D18_PID=$!
if ! wait_for_file "$D18_STARTED"; then
    bad "D18: cleanup gate was not reached"
fi
if ! wait_for_file "$CLEANUP_BARRIER_FILE"; then
    bad "D18: cleanup barrier was not published before the rm window"
fi
# Root publication of cycle T_new.  The producer invalidates the OLD token's
# unique files FIRST and flips the pointer LAST; a fixed-name mirror is seeded
# too, so a regression to fixed-path rm becomes observable.
printf '%s 6 published\n' "$C640_NEW_TOKEN" > "$HANDOFF_DIR/$C640_NEW_TOKEN.suspend"
printf '%s %s suspend 6\n' "$C640_NEW_TOKEN" "$(date +%s)" > "$HANDOFF_DIR/$C640_NEW_TOKEN.resume"
printf '%s 6 published\n' "$C640_NEW_TOKEN" > "$HANDOFF_SUSPEND_FILE"
printf '%s %s suspend 6\n' "$C640_NEW_TOKEN" "$(date +%s)" > "$HANDOFF_RESUME_FILE"
command rm -f "$HANDOFF_DIR/$C640_TEST_TOKEN.suspend" "$HANDOFF_DIR/$C640_TEST_TOKEN.resume"
printf '%s\n' "$C640_NEW_TOKEN" > "$HANDOFF_POINTER_FILE"
: > "$D18_RELEASE"
wait "$D18_PID" 2> /dev/null || true
assert_absent "D18: old unique suspend removed by the new producer" "$HANDOFF_DIR/$C640_TEST_TOKEN.suspend"
assert_file "D18: new unique suspend intact" "$HANDOFF_DIR/$C640_NEW_TOKEN.suspend" "$C640_NEW_TOKEN 6 published"
assert_present "D18: new unique resume intact" "$HANDOFF_DIR/$C640_NEW_TOKEN.resume"
assert_file "D18: pointer names the new token" "$HANDOFF_POINTER_FILE" "$C640_NEW_TOKEN"
assert_file "D18: fixed-name new pair not deleted" "$HANDOFF_SUSPEND_FILE" "$C640_NEW_TOKEN 6 published"
assert_file "D18: no cycle-begin fence after aborted cleanup" "$CYCLE_BEGIN_FILE" "1763800100"
assert_log_matches "D18: barrier invalidation logged" "$DAEMON_ERR" 'cleanup barrier invalidated'
run_false_signal
assert_file "D18 (false): new committed value 6 restored" "$RAW_FILE" "6"
assert_eq "D18 (false): exactly one Properties.Set" "1" "$(grep -c 'Properties.Set' "$SET_LOG" || true)"
assert_file "D18 (false): adopted-cycle records the new token" "$ADOPTED_CYCLE_FILE" "$C640_NEW_TOKEN"
assert_absent "D18 (false): new unique suspend consumed once" "$HANDOFF_DIR/$C640_NEW_TOKEN.suspend"

# D18b. Positive control for unique-path rm: if another token's files appear
#       DURING the barrier window while the pointer still names the old token,
#       only the old token's unique files may be deleted.  A regression to
#       fixed-path rm destroys the new pair's fixed mirror here.
reset_case
write_state 5
printf '1763800100\n' > "$CYCLE_BEGIN_FILE"
printf '%s 7 published\n' "$C640_TEST_TOKEN" > "$HANDOFF_SUSPEND_FILE"
write_resume_token "$C640_FOREIGN_TOKEN" suspend
arm_pointer "$C640_TEST_TOKEN"
D18B_STARTED="$TMP_DIR/d18b-cleanup-started"
D18B_RELEASE="$TMP_DIR/d18b-cleanup-release"
rm -f "$D18B_STARTED" "$D18B_RELEASE"
export C640_KBD_TEST_MODE=1 C640_KBD_CLEANUP_TEST_STARTED="$D18B_STARTED" \
    C640_KBD_CLEANUP_TEST_GATE="$D18B_RELEASE"
_prepare_for_sleep_true_cleanup 2> "$DAEMON_ERR" &
D18B_PID=$!
if wait_for_file "$D18B_STARTED"; then
    ok "D18b: barrier gate reached"
else
    bad "D18b: barrier gate reached"
fi
printf '%s 6 published\n' "$C640_NEW_TOKEN" > "$HANDOFF_DIR/$C640_NEW_TOKEN.suspend"
printf '%s %s suspend 6\n' "$C640_NEW_TOKEN" "$(date +%s)" > "$HANDOFF_DIR/$C640_NEW_TOKEN.resume"
printf '%s 6 published\n' "$C640_NEW_TOKEN" > "$HANDOFF_SUSPEND_FILE"
printf '%s %s suspend 6\n' "$C640_NEW_TOKEN" "$(date +%s)" > "$HANDOFF_RESUME_FILE"
: > "$D18B_RELEASE"
wait "$D18B_PID" 2> /dev/null || true
assert_absent "D18b: old token's unique files removed" "$HANDOFF_DIR/$C640_TEST_TOKEN.suspend"
assert_file "D18b: other token's unique pair untouched" "$HANDOFF_DIR/$C640_NEW_TOKEN.suspend" "$C640_NEW_TOKEN 6 published"
assert_file "D18b: fixed-name other pair untouched" "$HANDOFF_SUSPEND_FILE" "$C640_NEW_TOKEN 6 published"

# D19. Unified validity contract: the committed field is authoritative even
#      when it disagrees with the suspend copy.  The delayed true must KEEP
#      the pair (despite a poisoned future begin), and false restores 9.
#      Mutation: re-adding "committed must equal suspend" deletes both files,
#      so false would restore the stale local 5 instead.
reset_case
write_state 5
printf '1900000000\n' > "$CYCLE_BEGIN_FILE"
printf '%s 7 published\n' "$C640_TEST_TOKEN" > "$HANDOFF_SUSPEND_FILE"
write_handoff_resume_committed 9
arm_pointer "$C640_TEST_TOKEN"
run_fn _prepare_for_sleep_true_cleanup
assert_present "D19 (true): disagreeing pair suspend retained" "$HANDOFF_DIR/$C640_TEST_TOKEN.suspend"
assert_present "D19 (true): disagreeing pair flag retained" "$HANDOFF_DIR/$C640_TEST_TOKEN.resume"
assert_file "D19 (true): fence anchored to the token epoch" "$CYCLE_BEGIN_FILE" "1763800000"
if wait_for_line "$DAEMON_ERR" '[c640-kbd-backlight-sync] keeping committed cycle handoff'; then
    ok "D19 (true): committed cycle kept"
else
    bad "D19 (true): committed cycle kept"
fi
run_false_signal
assert_file "D19 (false): authoritative committed value 9 restored" "$RAW_FILE" "9"
assert_eq "D19 (false): exactly one Properties.Set" "1" "$(grep -c 'Properties.Set' "$SET_LOG" || true)"
assert_log_matches "D19 (false): disagreement only warned" "$DAEMON_ERR" 'using committed value 9'
assert_file "D19 (false): adopted-cycle records the token" "$ADOPTED_CYCLE_FILE" "$C640_TEST_TOKEN"

# D20. Unconsumed previous pair (resume flag still present) plus a pointer
#      flip in the barrier window: the cleanup must not touch the new pair,
#      and must not write adopted-cycle for a cycle it never adopted.
reset_case
write_state 5
printf '1763800100\n' > "$CYCLE_BEGIN_FILE"
printf '%s 7 published\n' "$C640_TEST_TOKEN" > "$HANDOFF_SUSPEND_FILE"
printf '%s %s suspend 7\n' "$C640_FOREIGN_TOKEN" "$(date +%s)" > "$HANDOFF_RESUME_FILE"
arm_pointer "$C640_TEST_TOKEN"
D20_STARTED="$TMP_DIR/d20-cleanup-started"
D20_RELEASE="$TMP_DIR/d20-cleanup-release"
rm -f "$D20_STARTED" "$D20_RELEASE"
export C640_KBD_TEST_MODE=1 C640_KBD_CLEANUP_TEST_STARTED="$D20_STARTED" \
    C640_KBD_CLEANUP_TEST_GATE="$D20_RELEASE"
_prepare_for_sleep_true_cleanup 2> "$DAEMON_ERR" &
D20_PID=$!
if wait_for_file "$D20_STARTED"; then
    ok "D20: cleanup gate reached with an unconsumed pair"
else
    bad "D20: cleanup gate reached with an unconsumed pair"
fi
# New hook pre only publishes its suspend side so far; pointer still flips LAST.
printf '%s 6 published\n' "$C640_NEW_TOKEN" > "$HANDOFF_DIR/$C640_NEW_TOKEN.suspend"
command rm -f "$HANDOFF_DIR/$C640_TEST_TOKEN.suspend" "$HANDOFF_DIR/$C640_TEST_TOKEN.resume"
printf '%s\n' "$C640_NEW_TOKEN" > "$HANDOFF_POINTER_FILE"
: > "$D20_RELEASE"
wait "$D20_PID" 2> /dev/null || true
assert_absent "D20: old token's unique pair gone" "$HANDOFF_DIR/$C640_TEST_TOKEN.suspend"
assert_absent "D20: old token's unique flag gone" "$HANDOFF_DIR/$C640_TEST_TOKEN.resume"
assert_file "D20: new token's pair untouched" "$HANDOFF_DIR/$C640_NEW_TOKEN.suspend" "$C640_NEW_TOKEN 6 published"
assert_file "D20: no fence published after pointer flip" "$CYCLE_BEGIN_FILE" "1763800100"
assert_absent "D20: no adopted-cycle from cleanup" "$ADOPTED_CYCLE_FILE"

# D21. An already consumed cycle: adopted-cycle is part of the barrier
#      snapshot and must never be cleared by residual cleanup.  D21a lets the
#      cleanup finish; D21b changes adopted-cycle inside the barrier window
#      and requires a total abort (no rm, no fence).
reset_case
write_state 5
printf '1763800100\n' > "$CYCLE_BEGIN_FILE"
printf '%s 7 published\n' "$C640_TEST_TOKEN" > "$HANDOFF_SUSPEND_FILE"
printf '%s %s suspend 7\n' "$C640_FOREIGN_TOKEN" "$(date +%s)" > "$HANDOFF_RESUME_FILE"
arm_pointer "$C640_TEST_TOKEN"
printf '%s\n' "$C640_TEST_TOKEN" > "$ADOPTED_CYCLE_FILE"
run_fn _prepare_for_sleep_true_cleanup
assert_file "D21a: adopted-cycle retained after cleanup" "$ADOPTED_CYCLE_FILE" "$C640_TEST_TOKEN"
assert_absent "D21a: old suspend removed" "$HANDOFF_DIR/$C640_TEST_TOKEN.suspend"
fence="$(/bin/cat "$CYCLE_BEGIN_FILE" 2> /dev/null || echo '<missing>')"
if [ "$fence" = "1763800100" ]; then
    bad "D21a: fence refreshed (still the poisoned pre-cleanup value)"
else
    ok "D21a: fence refreshed"
fi

reset_case
write_state 5
printf '1763800100\n' > "$CYCLE_BEGIN_FILE"
printf '%s 7 published\n' "$C640_TEST_TOKEN" > "$HANDOFF_SUSPEND_FILE"
printf '%s %s suspend 7\n' "$C640_FOREIGN_TOKEN" "$(date +%s)" > "$HANDOFF_RESUME_FILE"
arm_pointer "$C640_TEST_TOKEN"
printf '%s\n' "$C640_TEST_TOKEN" > "$ADOPTED_CYCLE_FILE"
D21_STARTED="$TMP_DIR/d21-cleanup-started"
D21_RELEASE="$TMP_DIR/d21-cleanup-release"
rm -f "$D21_STARTED" "$D21_RELEASE"
export C640_KBD_TEST_MODE=1 C640_KBD_CLEANUP_TEST_STARTED="$D21_STARTED" \
    C640_KBD_CLEANUP_TEST_GATE="$D21_RELEASE"
_prepare_for_sleep_true_cleanup 2> "$DAEMON_ERR" &
D21_PID=$!
if wait_for_file "$D21_STARTED"; then
    ok "D21b: barrier gate reached"
else
    bad "D21b: barrier gate reached"
fi
printf '%s\n' "$C640_FOREIGN_TOKEN" > "$ADOPTED_CYCLE_FILE"
: > "$D21_RELEASE"
wait "$D21_PID" 2> /dev/null || true
assert_file "D21b: adopted-cycle change detected" "$ADOPTED_CYCLE_FILE" "$C640_FOREIGN_TOKEN"
assert_present "D21b: suspend retained after adopted-cycle drift" "$HANDOFF_DIR/$C640_TEST_TOKEN.suspend"
assert_present "D21b: flag retained after adopted-cycle drift" "$HANDOFF_DIR/$C640_TEST_TOKEN.resume"
assert_file "D21b: no fence after adopted-cycle drift" "$CYCLE_BEGIN_FILE" "1763800100"
assert_log_matches "D21b: barrier invalidation logged" "$DAEMON_ERR" 'cleanup barrier invalidated'

# D22. PrepareForSleep(false) in pointer mode with NO flag: local restore
#      only.  No adopt, no handoff deletion and no adopted-cycle write.
reset_case
write_state 9
printf '1\n' > "$CYCLE_BEGIN_FILE"
printf '%s 7 published\n' "$C640_TEST_TOKEN" > "$HANDOFF_SUSPEND_FILE"
arm_pointer "$C640_TEST_TOKEN"
start_gated_login1_false
finish_gated_login1
assert_file "D22: local state 9 restored" "$RAW_FILE" "9"
assert_eq "D22: exactly one Properties.Set" "1" "$(grep -c 'Properties.Set' "$SET_LOG" || true)"
assert_file "D22: uncommitted unique suspend untouched" "$HANDOFF_DIR/$C640_TEST_TOKEN.suspend" "$C640_TEST_TOKEN 7 published"
assert_absent "D22: no adopted-cycle written" "$ADOPTED_CYCLE_FILE"
assert_log_matches "D22: local fallback logged" "$DAEMON_ERR" 'falling back to local daemon state'

# D23. Legacy fixed names with NO pointer: there is no generation owner, so
#      residual cleanup must leave the pair alone for the next hook pre.
reset_case
write_state 5
printf '1900000000\n' > "$CYCLE_BEGIN_FILE"
printf '%s 7 published\n' "$C640_OLD_TOKEN" > "$HANDOFF_SUSPEND_FILE"
write_resume_token "$C640_FOREIGN_TOKEN" suspend
run_fn _prepare_for_sleep_true_cleanup
assert_present "D23: legacy suspend retained" "$HANDOFF_SUSPEND_FILE"
assert_present "D23: legacy flag retained" "$HANDOFF_RESUME_FILE"
assert_absent "D23: no cleanup barrier in legacy mode" "$CLEANUP_BARRIER_FILE"
assert_log_matches "D23: no-owner decision logged" "$DAEMON_ERR" 'no generation owner'
assert_eq "D23: no brightness write from cleanup" "0" "$(grep -c 'Properties.Set' "$SET_LOG" || true)"

# D23b. The new gate knob is inert outside test mode and says so; production
#       behaviour (here: legacy no-owner cleanup) is unchanged.
reset_case
printf '1900000000\n' > "$CYCLE_BEGIN_FILE"
printf '%s 7 published\n' "$C640_OLD_TOKEN" > "$HANDOFF_SUSPEND_FILE"
export C640_KBD_TEST_MODE=0 C640_KBD_CLEANUP_TEST_GATE="$TMP_DIR/d23b-never" \
    C640_KBD_CLEANUP_TEST_STARTED="$TMP_DIR/d23b-started"
run_fn _prepare_for_sleep_true_cleanup
assert_absent "D23b: gated wait never started" "$TMP_DIR/d23b-started"
assert_log_matches "D23b: test hook ignored warning" "$DAEMON_ERR" 'cleanup test hooks ignored \(C640_KBD_TEST_MODE is not 1\)'
assert_present "D23b: legacy handoff still present" "$HANDOFF_SUSPEND_FILE"

# --- Stage 6 (23rd re-review R23-06): generation-bound cycle fence ----------

# Root publication of a COMPLETE new cycle: unique suspend (fixed pre epoch
# 1763800200), a 4-column flag whose authoritative committed value is 6, and
# the pointer flipped LAST.  Fixed-name mirrors are seeded so a regression to
# fixed-path rm/fence becomes observable.
publish_new_cycle_pair() {
    printf '%s 7 published\n' "$C640_NEW_TOKEN" > "$HANDOFF_DIR/$C640_NEW_TOKEN.suspend"
    printf '%s %s suspend 6\n' "$C640_NEW_TOKEN" "$(date +%s)" > "$HANDOFF_DIR/$C640_NEW_TOKEN.resume"
    printf '%s 7 published\n' "$C640_NEW_TOKEN" > "$HANDOFF_SUSPEND_FILE"
    printf '%s %s suspend 6\n' "$C640_NEW_TOKEN" "$(date +%s)" > "$HANDOFF_RESUME_FILE"
    printf '%s\n' "$C640_NEW_TOKEN" > "$HANDOFF_POINTER_FILE"
}

seed_old_cycle_for_race() {
    reset_case
    write_state 5
    printf '1763800100\n' > "$CYCLE_BEGIN_FILE"
    printf '%s 7 published\n' "$C640_TEST_TOKEN" > "$HANDOFF_SUSPEND_FILE"
    write_resume_token "$C640_FOREIGN_TOKEN" suspend
    arm_pointer "$C640_TEST_TOKEN"
}

# D24 phase 1. The new pair appears AFTER the final barrier validation and
# AFTER rm, but BEFORE the generation guard.  The guard must refuse to write
# the wall-clock fence; the new generation must survive and false adopts 6.
# Mutation detectors: removing the guard or making it always true publishes a
# wall-clock fence here (fence/log assertions fail).
seed_old_cycle_for_race
D24_STARTED="$TMP_DIR/d24-started"
D24_RELEASE="$TMP_DIR/d24-release"
rm -f "$D24_STARTED" "$D24_RELEASE"
export C640_KBD_TEST_MODE=1 C640_KBD_CLEANUP_TEST_STARTED_POST="$D24_STARTED" \
    C640_KBD_CLEANUP_TEST_GATE_POST="$D24_RELEASE"
_prepare_for_sleep_true_cleanup 2> "$DAEMON_ERR" &
D24_PID=$!
if ! wait_for_file "$D24_STARTED"; then
    bad "D24 (post-validation gate): cleanup gate was not reached"
fi
publish_new_cycle_pair
: > "$D24_RELEASE"
wait "$D24_PID" 2> /dev/null || true
assert_file "D24 (guard): fence not advanced by the old generation" "$CYCLE_BEGIN_FILE" "1763800100"
assert_log_matches "D24 (guard): generation advance logged" "$DAEMON_ERR" 'generation advanced before cycle-begin fence'
assert_absent "D24 (guard): old unique suspend removed" "$HANDOFF_DIR/$C640_TEST_TOKEN.suspend"
assert_file "D24 (guard): new unique suspend intact" "$HANDOFF_DIR/$C640_NEW_TOKEN.suspend" "$C640_NEW_TOKEN 7 published"
assert_present "D24 (guard): new unique flag intact" "$HANDOFF_DIR/$C640_NEW_TOKEN.resume"
assert_file "D24 (guard): pointer names the new token" "$HANDOFF_POINTER_FILE" "$C640_NEW_TOKEN"
assert_file "D24 (guard): fixed-name new pair intact" "$HANDOFF_SUSPEND_FILE" "$C640_NEW_TOKEN 7 published"
run_false_signal
assert_file "D24 (guard, false): committed value 6 restored" "$RAW_FILE" "6"
assert_eq "D24 (guard, false): exactly one Properties.Set" "1" "$(grep -c 'Properties.Set' "$SET_LOG" || true)"
assert_file "D24 (guard, false): adopted-cycle records the new token" "$ADOPTED_CYCLE_FILE" "$C640_NEW_TOKEN"
assert_absent "D24 (guard, false): new unique suspend consumed once" "$HANDOFF_DIR/$C640_NEW_TOKEN.suspend"
assert_log_matches "D24 (guard, false): committed field authoritative" "$DAEMON_ERR" 'using committed value 6'

# D24 phase 2. The new pair appears AFTER the generation guard but BEFORE the
# late thaw epoch is read and the fence publish.  The old cleanup writes
# "<late epoch> <OLD token>"; because the fence owner differs from the new
# token, the wall-clock skew gate must be skipped and false must adopt 6 even
# though 1763800200 is far older than the late epoch minus skew=5.
# Mutation detectors: ignoring the owner binding, or writing the wall-clock
# epoch with the NEW owner, re-enables the skew gate and restores stale 5/42.
seed_old_cycle_for_race
D24_FENCE_STARTED="$TMP_DIR/d24-fence-started"
D24_FENCE_RELEASE="$TMP_DIR/d24-fence-release"
rm -f "$D24_FENCE_STARTED" "$D24_FENCE_RELEASE"
export C640_KBD_TEST_MODE=1 C640_KBD_CLEANUP_TEST_STARTED_FENCE="$D24_FENCE_STARTED" \
    C640_KBD_CLEANUP_TEST_GATE_FENCE="$D24_FENCE_RELEASE"
_prepare_for_sleep_true_cleanup 2> "$DAEMON_ERR" &
D24_FENCE_PID=$!
if ! wait_for_file "$D24_FENCE_STARTED"; then
    bad "D24 (fence gate): cleanup gate was not reached"
fi
publish_new_cycle_pair
: > "$D24_FENCE_RELEASE"
wait "$D24_FENCE_PID" 2> /dev/null || true
D24_FENCE="$(/bin/cat "$CYCLE_BEGIN_FILE" 2> /dev/null || echo '')"
D24_EPOCH="${D24_FENCE%%[[:space:]]*}"
D24_OWNER="${D24_FENCE#* }"
assert_eq "D24 (fence): owner is the OLD generation" "$C640_TEST_TOKEN" "$D24_OWNER"
if [[ "$D24_EPOCH" =~ ^[0-9]+$ ]] && [ "$D24_EPOCH" -gt "$((1763800200 + C640_KBD_CYCLE_BEGIN_SKEW))" ]; then
    ok "D24 (fence): late thaw epoch exceeds the skew window"
else
    bad "D24 (fence): late thaw epoch exceeds the skew window ('$D24_EPOCH')"
fi
assert_absent "D24 (fence): old unique suspend removed" "$HANDOFF_DIR/$C640_TEST_TOKEN.suspend"
assert_file "D24 (fence): new unique suspend intact" "$HANDOFF_DIR/$C640_NEW_TOKEN.suspend" "$C640_NEW_TOKEN 7 published"
assert_present "D24 (fence): new unique flag intact" "$HANDOFF_DIR/$C640_NEW_TOKEN.resume"
assert_file "D24 (fence): pointer names the new token" "$HANDOFF_POINTER_FILE" "$C640_NEW_TOKEN"
assert_file "D24 (fence): fixed-name new pair intact" "$HANDOFF_SUSPEND_FILE" "$C640_NEW_TOKEN 7 published"
run_false_signal
assert_log_matches "D24 (fence, false): foreign-owner skew gate skipped" "$DAEMON_ERR" 'owner .* belongs to another generation'
assert_file "D24 (fence, false): committed value 6 restored" "$RAW_FILE" "6"
assert_eq "D24 (fence, false): exactly one Properties.Set" "1" "$(grep -c 'Properties.Set' "$SET_LOG" || true)"
assert_file "D24 (fence, false): adopted-cycle records the new token" "$ADOPTED_CYCLE_FILE" "$C640_NEW_TOKEN"
assert_absent "D24 (fence, false): new unique suspend consumed once" "$HANDOFF_DIR/$C640_NEW_TOKEN.suspend"
assert_log_matches "D24 (fence, false): committed field authoritative" "$DAEMON_ERR" 'using committed value 6'

# D24d (R23-06 P2). Legacy mode has NO generation owner: the first guard only
# proves that no pointer existed yet.  This gate sits AFTER that guard and the
# late wall-clock read, but BEFORE the legacy fence is published.  A complete
# new pair published at the gate must suppress the bare late epoch entirely;
# otherwise the new token is rejected by the legacy skew gate and false
# restores the stale local value instead of the new committed 6.
# Mutation detector: removing the post-clock legacy guard publishes the late
# bare fence, so the fence/log assertions and the false restore all fail.
reset_case
write_state 5
printf '1763800100\n' > "$CYCLE_BEGIN_FILE"
printf '%s 7 published\n' "$C640_OLD_TOKEN" > "$HANDOFF_SUSPEND_FILE"
write_resume_token "$C640_FOREIGN_TOKEN" suspend
D24D_STARTED="$TMP_DIR/d24d-started"
D24D_RELEASE="$TMP_DIR/d24d-release"
rm -f "$D24D_STARTED" "$D24D_RELEASE"
export C640_KBD_TEST_MODE=1 C640_KBD_CLEANUP_TEST_STARTED_LATE="$D24D_STARTED" \
    C640_KBD_CLEANUP_TEST_GATE_LATE="$D24D_RELEASE"
_prepare_for_sleep_true_cleanup 2> "$DAEMON_ERR" &
D24D_PID=$!
if ! wait_for_file "$D24D_STARTED"; then
    bad "D24d (late gate): legacy cleanup gate was not reached"
fi
publish_new_cycle_pair
: > "$D24D_RELEASE"
wait "$D24D_PID" 2> /dev/null || true
assert_file "D24d (legacy): no bare late fence published" "$CYCLE_BEGIN_FILE" "1763800100"
assert_log_matches "D24d (legacy): generation advance logged" "$DAEMON_ERR" 'generation advanced before legacy cycle-begin fence'
assert_file "D24d (legacy): new unique suspend intact" "$HANDOFF_DIR/$C640_NEW_TOKEN.suspend" "$C640_NEW_TOKEN 7 published"
assert_present "D24d (legacy): new unique flag intact" "$HANDOFF_DIR/$C640_NEW_TOKEN.resume"
assert_file "D24d (legacy): pointer names the new token" "$HANDOFF_POINTER_FILE" "$C640_NEW_TOKEN"
assert_file "D24d (legacy): fixed-name new pair intact" "$HANDOFF_SUSPEND_FILE" "$C640_NEW_TOKEN 7 published"
run_false_signal
assert_file "D24d (legacy, false): committed value 6 restored" "$RAW_FILE" "6"
assert_eq "D24d (legacy, false): exactly one Properties.Set" "1" "$(grep -c 'Properties.Set' "$SET_LOG" || true)"
assert_file "D24d (legacy, false): adopted-cycle records the new token" "$ADOPTED_CYCLE_FILE" "$C640_NEW_TOKEN"
assert_absent "D24d (legacy, false): new unique suspend consumed once" "$HANDOFF_DIR/$C640_NEW_TOKEN.suspend"
assert_log_matches "D24d (legacy, false): committed field authoritative" "$DAEMON_ERR" 'using committed value 6'

# D24e (R23-06 P3). kept=1 path: the commit proof is causal, but the anchor
# write is not atomic with its generation guard.  A complete new pair is
# published AFTER that guard and BEFORE the fence write.  The post-gate guard
# must refuse to negate the new generation; the anchor stays a bare epoch so
# D19's same-token skew behaviour is unchanged (no owner binding here).
# Mutation detector: disabling the post-gate guard writes the old token epoch
# over the fence and suppresses the warning; both assertions fail.
reset_case
write_state 5
printf '1763800100\n' > "$CYCLE_BEGIN_FILE"
printf '%s 7 published\n' "$C640_OLD_TOKEN" > "$HANDOFF_SUSPEND_FILE"
write_handoff_resume_committed 9 "$C640_OLD_TOKEN" suspend
D24E_STARTED="$TMP_DIR/d24e-started"
D24E_RELEASE="$TMP_DIR/d24e-release"
rm -f "$D24E_STARTED" "$D24E_RELEASE"
export C640_KBD_TEST_MODE=1 C640_KBD_CLEANUP_TEST_STARTED_ANCHOR="$D24E_STARTED" \
    C640_KBD_CLEANUP_TEST_GATE_ANCHOR="$D24E_RELEASE"
_prepare_for_sleep_true_cleanup 2> "$DAEMON_ERR" &
D24E_PID=$!
if ! wait_for_file "$D24E_STARTED"; then
    bad "D24e (anchor gate): kept=1 cleanup gate was not reached"
fi
publish_new_cycle_pair
: > "$D24E_RELEASE"
wait "$D24E_PID" 2> /dev/null || true
assert_file "D24e (anchor): old token epoch not negating the new generation" "$CYCLE_BEGIN_FILE" "1763800100"
assert_log_matches "D24e (anchor): generation advance logged" "$DAEMON_ERR" 'generation advanced before cycle-begin anchor'
assert_file "D24e (anchor): new unique suspend intact" "$HANDOFF_DIR/$C640_NEW_TOKEN.suspend" "$C640_NEW_TOKEN 7 published"
assert_present "D24e (anchor): new unique flag intact" "$HANDOFF_DIR/$C640_NEW_TOKEN.resume"
assert_file "D24e (anchor): pointer names the new token" "$HANDOFF_POINTER_FILE" "$C640_NEW_TOKEN"
run_false_signal
assert_file "D24e (anchor, false): committed value 6 restored" "$RAW_FILE" "6"
assert_eq "D24e (anchor, false): exactly one Properties.Set" "1" "$(grep -c 'Properties.Set' "$SET_LOG" || true)"
assert_file "D24e (anchor, false): adopted-cycle records the new token" "$ADOPTED_CYCLE_FILE" "$C640_NEW_TOKEN"
assert_absent "D24e (anchor, false): new unique suspend consumed once" "$HANDOFF_DIR/$C640_NEW_TOKEN.suspend"

# D24b. Legacy control: a BARE wall-clock epoch fence still applies the skew
# rejection to the fixed-pre token.  Without the owner field there is no
# generation to exempt, so the handoff must be rejected and never adopted.
reset_case
write_state 5
printf '9\n' > "$RAW_FILE"
D24B_NOW="$(date +%s)"
printf '%s\n' "$D24B_NOW" > "$CYCLE_BEGIN_FILE"
printf '%s 6 published\n' "$C640_NEW_TOKEN" > "$HANDOFF_SUSPEND_FILE"
printf '%s %s suspend 6\n' "$C640_NEW_TOKEN" "$D24B_NOW" > "$HANDOFF_RESUME_FILE"
run_false_signal
assert_file "D24b (legacy fence): brightness unchanged" "$RAW_FILE" "9"
assert_eq "D24b (legacy fence): zero Properties.Set" "0" "$(grep -c 'Properties.Set' "$SET_LOG" || true)"
assert_present "D24b (legacy fence): handoff retained" "$HANDOFF_SUSPEND_FILE"
assert_present "D24b (legacy fence): flag retained" "$HANDOFF_RESUME_FILE"
assert_absent "D24b (legacy fence): no adopted-cycle written" "$ADOPTED_CYCLE_FILE"
assert_log_matches "D24b (legacy fence): stale token rejected" "$DAEMON_ERR" 'is stale'

# D24c. Same-owner control: a fence bound to the HANDOFF's own token must
# still apply the wall-clock skew rejection.  Without this branch a stale
# same-generation token could be adopted after a clock jump.
reset_case
write_state 5
printf '9\n' > "$RAW_FILE"
D24C_NOW="$(date +%s)"
printf '%s %s\n' "$D24C_NOW" "$C640_NEW_TOKEN" > "$CYCLE_BEGIN_FILE"
printf '%s 6 published\n' "$C640_NEW_TOKEN" > "$HANDOFF_SUSPEND_FILE"
printf '%s %s suspend 6\n' "$C640_NEW_TOKEN" "$D24C_NOW" > "$HANDOFF_RESUME_FILE"
run_false_signal
assert_file "D24c (same-owner fence): brightness unchanged" "$RAW_FILE" "9"
assert_eq "D24c (same-owner fence): zero Properties.Set" "0" "$(grep -c 'Properties.Set' "$SET_LOG" || true)"
assert_present "D24c (same-owner fence): handoff retained" "$HANDOFF_SUSPEND_FILE"
assert_absent "D24c (same-owner fence): no adopted-cycle written" "$ADOPTED_CYCLE_FILE"
assert_log_matches "D24c (same-owner fence): stale token rejected" "$DAEMON_ERR" 'is stale'

# --- Phase B hardening (PR #39): B-1 .. B-4 --------------------------------
# HANDOFF_* / _PAIR_* globals are set by the sourced daemon (SC2154 disabled
# locally at the few assertions that reference them directly).

# B-1 (R24-03, daemon half).  An 11-digit PID owner is malformed for the root
# hook, so it must never be classified as a "foreign owner" and used to skip
# the wall-clock skew gate.  The suspend payload is a VALID but stale token,
# so under mutation the stale handoff is actually adopted.
reset_case
write_state 9
printf '%s 7 published\n' "$C640_OLD_TOKEN" > "$HANDOFF_SUSPEND_FILE"
printf '1763800000 %s\n' "$C640_BAD_PID_TOKEN" > "$CYCLE_BEGIN_FILE"
: > "$SET_LOG"
rc="$(run_fn_rc adopt_suspend_handoff)"
assert_eq "B-1 (stale + malformed owner): RC_FAIL" "1" "$rc"
assert_file "B-1 (stale + malformed owner): STATE_FILE untouched" "$STATE_FILE" "9"
assert_present "B-1 (stale + malformed owner): handoff not consumed" "$HANDOFF_SUSPEND_FILE"
assert_absent "B-1 (stale + malformed owner): no adopted-cycle" "$ADOPTED_CYCLE_FILE"
assert_eq "B-1 (stale + malformed owner): zero gsd writes" "0" "$(grep -c 'Properties.Set' "$SET_LOG" || true)"
assert_log_matches "B-1 (stale + malformed owner): explicit invalid-owner reason" "$DAEMON_ERR" 'invalid cycle-begin owner'

# A VALID foreign owner must still skip the skew gate (the D24 fence relies on
# it); validation must reject malformed owners, not every foreign generation.
reset_case
write_state 9
printf '%s 7 published\n' "$C640_OLD_TOKEN" > "$HANDOFF_SUSPEND_FILE"
printf '1763800000 %s\n' "$C640_TEST_TOKEN" > "$CYCLE_BEGIN_FILE"
rc="$(run_fn_rc adopt_suspend_handoff)"
assert_eq "B-1 (valid foreign owner): adopted" "0" "$rc"
assert_file "B-1 (valid foreign owner): STATE_FILE updated" "$STATE_FILE" "7"
assert_log_matches "B-1 (valid foreign owner): skew gate skipped" "$DAEMON_ERR" 'belongs to another generation'

# Malformed owner fails closed even when the handoff token is fresh: this
# isolates owner validation from the staleness decision.
reset_case
write_state 9
printf '%s 7 published\n' "$C640_TEST_TOKEN" > "$HANDOFF_SUSPEND_FILE"
printf '1763800000 %s\n' "$C640_BAD_EPOCH_TOKEN" > "$CYCLE_BEGIN_FILE"
rc="$(run_fn_rc adopt_suspend_handoff)"
assert_eq "B-1 (fresh + malformed owner): RC_FAIL" "1" "$rc"
assert_file "B-1 (fresh + malformed owner): STATE_FILE untouched" "$STATE_FILE" "9"
assert_present "B-1 (fresh + malformed owner): handoff not consumed" "$HANDOFF_SUSPEND_FILE"
assert_log_matches "B-1 (fresh + malformed owner): explicit invalid-owner reason" "$DAEMON_ERR" 'invalid cycle-begin owner'

# Pointer path: a malformed token (11-digit PID / epoch) must not be bound.
reset_case
printf '%s\n' "$C640_BAD_PID_TOKEN" > "$HANDOFF_POINTER_FILE"
_resolve_handoff_paths
# shellcheck disable=SC2154
assert_eq "B-1 (pointer, 11-digit PID): mode stays legacy" "legacy" "$HANDOFF_MODE"
# shellcheck disable=SC2154
assert_eq "B-1 (pointer, 11-digit PID): no token bound" "" "$HANDOFF_TOKEN"
# shellcheck disable=SC2154
assert_eq "B-1 (pointer, 11-digit PID): legacy suspend path" "$HANDOFF_SUSPEND_FILE" "$HANDOFF_SUSPEND_PATH"
# shellcheck disable=SC2154
assert_eq "B-1 (pointer, 11-digit PID): legacy resume path" "$HANDOFF_RESUME_FILE" "$HANDOFF_RESUME_PATH"

reset_case
printf '%s\n' "$C640_BAD_EPOCH_TOKEN" > "$HANDOFF_POINTER_FILE"
_resolve_handoff_paths
assert_eq "B-1 (pointer, 11-digit epoch): mode stays legacy" "legacy" "$HANDOFF_MODE"
assert_eq "B-1 (pointer, 11-digit epoch): no token bound" "" "$HANDOFF_TOKEN"

# Pair classifier and adopt path: the suspend payload must use the same
# bounded grammar as the hook.
reset_case
pair_rc=0
printf '%s 7 published\n' "$C640_BAD_PID_TOKEN" > "$HANDOFF_SUSPEND_FILE"
# resolve explicitly: reset_case does not reset the derived path globals
_resolve_handoff_paths
_pair_validity_class 2> "$DAEMON_ERR" || pair_rc=$?
assert_eq "B-1 (pair payload): malformed PID rejected" "1" "$pair_rc"
# shellcheck disable=SC2154
assert_eq "B-1 (pair payload): class invalid" "invalid" "$_PAIR_CLASS"

reset_case
write_state 9
printf '%s 7 published\n' "$C640_BAD_PID_TOKEN" > "$HANDOFF_SUSPEND_FILE"
printf '1763800000\n' > "$CYCLE_BEGIN_FILE"
rc="$(run_fn_rc adopt_suspend_handoff)"
assert_eq "B-1 (adopt): malformed PID payload rejected" "1" "$rc"
assert_file "B-1 (adopt): STATE_FILE untouched" "$STATE_FILE" "9"
assert_present "B-1 (adopt): handoff retained" "$HANDOFF_SUSPEND_FILE"
assert_absent "B-1 (adopt): no adopted-cycle" "$ADOPTED_CYCLE_FILE"
assert_log_matches "B-1 (adopt): strict parser warned" "$DAEMON_ERR" 'suspend handoff invalid'

# Token-epoch helper: a malformed token yields no epoch at all.
reset_case
printf '%s 7 published\n' "$C640_BAD_EPOCH_TOKEN" > "$HANDOFF_SUSPEND_FILE"
token_epoch_out="$(_suspend_handoff_token_epoch 2> "$DAEMON_ERR" || true)"
assert_eq "B-1 (token-epoch helper): no epoch for malformed token" "" "$token_epoch_out"

# F1 (optional): an 11-digit PID variant for the token-epoch helper site --
# this distinguishes the canonical bounded token grammar, not just a baseline
# bound; an oversized PID is malformed and yields no epoch.
reset_case
printf '%s 7 published\n' "$C640_BAD_PID_TOKEN" > "$HANDOFF_SUSPEND_FILE"
token_epoch_out="$(_suspend_handoff_token_epoch 2> "$DAEMON_ERR" || true)"
assert_eq "B-1 (token-epoch helper, 11-digit PID): no epoch" "" "$token_epoch_out"

# Publisher: a malformed owner is never written as a cycle fence; a valid
# owner still is.
reset_case
rm -f "$CYCLE_BEGIN_FILE"
if _publish_cycle_begin 1763800000 "$C640_BAD_PID_TOKEN" 2> "$DAEMON_ERR"; then
    bad "B-1 (publisher): malformed owner accepted"
else
    ok "B-1 (publisher): malformed owner rejected"
fi
assert_absent "B-1 (publisher): no fence written for malformed owner" "$CYCLE_BEGIN_FILE"

reset_case
rm -f "$CYCLE_BEGIN_FILE"
if _publish_cycle_begin 1763800000 "$C640_TEST_TOKEN" 2> "$DAEMON_ERR"; then
    ok "B-1 (publisher): valid owner accepted"
else
    bad "B-1 (publisher): valid owner rejected"
fi
assert_file "B-1 (publisher): valid fence written" "$CYCLE_BEGIN_FILE" "1763800000 $C640_TEST_TOKEN"

# B-2 (KBD-EX3).  A 20-digit generation would wrap to an attacker-chosen small
# value in 10#$g, resetting the guard/retry ordering invariant.  Fail closed:
# no publish, no guarded write, revoked epoch and persistent unhealthy marker.
reset_case
write_state 30
printf '10\n' > "$RAW_FILE"
printf '18446744073709551616\n' > "$RESTORE_GEN_FILE"
printf '7\n' > "$GUARD_WRITTEN_GEN_FILE"
: > "$SET_LOG"
# Direct call (not command substitution): the in-process unhealthy flag must
# remain visible to this shell for the assertion below.
b2_rc=0
bump_restore_gen 2> "$DAEMON_ERR" || b2_rc=$?
assert_eq "B-2 (20-digit generation): bump rejected" "1" "$b2_rc"
assert_file "B-2 (20-digit generation): no generation publish" "$RESTORE_GEN_FILE" "18446744073709551616"
assert_file "B-2 (20-digit generation): guard marker kept" "$GUARD_WRITTEN_GEN_FILE" "7"
assert_present "B-2 (20-digit generation): persistent unhealthy marker" "$UNHEALTHY_MARKER"
assert_eq "B-2 (20-digit generation): in-process unhealthy flag" "1" "$COORDINATION_UNHEALTHY"
assert_eq "B-2 (20-digit generation): retry epoch revoked" "INVALID" "$(_read_retry_epoch)"
assert_log_matches "B-2 (20-digit generation): invalid generation logged" "$DAEMON_ERR" 'restore generation file invalid'
: > "$SET_LOG"
run_fn handle_unblank
wait 2> /dev/null || true
assert_eq "B-2 (20-digit generation): no guarded gsd write" "0" "$(grep -c 'Properties.Set' "$SET_LOG" || true)"
assert_file "B-2 (20-digit generation): LED untouched" "$RAW_FILE" "10"
assert_file "B-2 (20-digit generation): state kept" "$STATE_FILE" "30"
if grep -q 'unblank guard' "$DAEMON_ERR"; then
    bad "B-2 (20-digit generation): a guard was armed despite the failed bump"
else
    ok "B-2 (20-digit generation): no guard armed after failed bump"
fi

# B-2 regression (P1 review fix): `read` returns NONZERO at EOF-without-
# newline BUT STILL ASSIGNS the value.  The old `|| g=""` cleared g, so a
# present non-conforming file WITHOUT a trailing newline was treated as
# absent (g=0 -> publish gen=1, clear guards, no unhealthy, rc=0).  Fail
# closed: rc=1, no generation publish, no guard clear, unhealthy + revoked
# epoch.  Mutation check: revert `|| true` back to `|| g=""` -> this fails.
reset_case
write_state 30
printf '10\n' > "$RAW_FILE"
printf '18446744073709551616' > "$RESTORE_GEN_FILE" # 20-digit, NO trailing newline
printf '7\n' > "$GUARD_WRITTEN_GEN_FILE"
: > "$SET_LOG"
b2nl_rc=0
bump_restore_gen 2> "$DAEMON_ERR" || b2nl_rc=$?
assert_eq "B-2 (20-digit no-newline): bump rejected" "1" "$b2nl_rc"
assert_file "B-2 (20-digit no-newline): no generation publish" "$RESTORE_GEN_FILE" "18446744073709551616"
assert_file "B-2 (20-digit no-newline): guard marker kept" "$GUARD_WRITTEN_GEN_FILE" "7"
assert_present "B-2 (20-digit no-newline): persistent unhealthy marker" "$UNHEALTHY_MARKER"
assert_eq "B-2 (20-digit no-newline): in-process unhealthy flag" "1" "$COORDINATION_UNHEALTHY"
assert_eq "B-2 (20-digit no-newline): retry epoch revoked" "INVALID" "$(_read_retry_epoch)"
assert_log_matches "B-2 (20-digit no-newline): invalid generation logged" "$DAEMON_ERR" 'restore generation file invalid'
assert_eq "B-2 (20-digit no-newline): no guarded gsd write" "0" "$(grep -c 'Properties.Set' "$SET_LOG" || true)"

# Same regression, second 20-digit shape with NO trailing newline.
reset_case
printf '99999999999999999999' > "$RESTORE_GEN_FILE" # 20 digits, no newline
printf '3\n' > "$GUARD_WRITTEN_GEN_FILE"
b2nl2_rc=0
bump_restore_gen 2> "$DAEMON_ERR" || b2nl2_rc=$?
assert_eq "B-2 (20-digit no-newline, second shape): bump rejected" "1" "$b2nl2_rc"
assert_file "B-2 (20-digit no-newline, second shape): no generation publish" "$RESTORE_GEN_FILE" "99999999999999999999"
assert_file "B-2 (20-digit no-newline, second shape): guard marker kept" "$GUARD_WRITTEN_GEN_FILE" "3"
assert_present "B-2 (20-digit no-newline, second shape): persistent unhealthy marker" "$UNHEALTHY_MARKER"
assert_eq "B-2 (20-digit no-newline, second shape): retry epoch revoked" "INVALID" "$(_read_retry_epoch)"

# B-2 (embedded NUL): `read` strips NUL bytes, so without the explicit
# NUL-count pre-check the remaining digits ("56") would look conforming and
# publish gen=57. Fail closed: rc=1, no publish (byte-exact), guard kept,
# unhealthy + revoked epoch. Mutation check: bypass the NUL pipeline ->
# this fails.
reset_case
printf '5\0006\n' > "$RESTORE_GEN_FILE"
printf '7\n' > "$GUARD_WRITTEN_GEN_FILE"
: > "$SET_LOG"
b2nul_rc=0
bump_restore_gen 2> "$DAEMON_ERR" || b2nul_rc=$?
assert_eq "B-2 (embedded NUL): bump rejected" "1" "$b2nul_rc"
if printf '5\0006\n' | cmp -s - "$RESTORE_GEN_FILE"; then
    ok "B-2 (embedded NUL): no generation publish (byte-exact)"
else
    bad "B-2 (embedded NUL): generation file was modified"
fi
assert_file "B-2 (embedded NUL): guard marker kept" "$GUARD_WRITTEN_GEN_FILE" "7"
assert_present "B-2 (embedded NUL): persistent unhealthy marker" "$UNHEALTHY_MARKER"
assert_eq "B-2 (embedded NUL): in-process unhealthy flag" "1" "$COORDINATION_UNHEALTHY"
assert_eq "B-2 (embedded NUL): retry epoch revoked" "INVALID" "$(_read_retry_epoch)"
assert_log_matches "B-2 (embedded NUL): invalid generation logged" "$DAEMON_ERR" 'restore generation file invalid'
assert_eq "B-2 (embedded NUL): no guarded gsd write" "0" "$(grep -c 'Properties.Set' "$SET_LOG" || true)"

# B-2 (trailing NUL): same fail-closed contract for a trailing NUL byte.
reset_case
printf '5\n\000' > "$RESTORE_GEN_FILE"
printf '7\n' > "$GUARD_WRITTEN_GEN_FILE"
: > "$SET_LOG"
b2tnul_rc=0
bump_restore_gen 2> "$DAEMON_ERR" || b2tnul_rc=$?
assert_eq "B-2 (trailing NUL): bump rejected" "1" "$b2tnul_rc"
if printf '5\n\000' | cmp -s - "$RESTORE_GEN_FILE"; then
    ok "B-2 (trailing NUL): no generation publish (byte-exact)"
else
    bad "B-2 (trailing NUL): generation file was modified"
fi
assert_file "B-2 (trailing NUL): guard marker kept" "$GUARD_WRITTEN_GEN_FILE" "7"
assert_present "B-2 (trailing NUL): persistent unhealthy marker" "$UNHEALTHY_MARKER"
assert_eq "B-2 (trailing NUL): retry epoch revoked" "INVALID" "$(_read_retry_epoch)"
assert_eq "B-2 (trailing NUL): no guarded gsd write" "0" "$(grep -c 'Properties.Set' "$SET_LOG" || true)"

# B-2 (NUL-only): a file holding only a NUL byte must fail closed, NOT be
# treated as absent/empty (empty publishes gen=1 with rc=0).
reset_case
printf '\000' > "$RESTORE_GEN_FILE"
printf '7\n' > "$GUARD_WRITTEN_GEN_FILE"
b2nulonly_rc=0
bump_restore_gen 2> "$DAEMON_ERR" || b2nulonly_rc=$?
assert_eq "B-2 (NUL-only): bump rejected" "1" "$b2nulonly_rc"
if printf '\000' | cmp -s - "$RESTORE_GEN_FILE"; then
    ok "B-2 (NUL-only): no generation publish (byte-exact)"
else
    bad "B-2 (NUL-only): generation file was modified"
fi
assert_file "B-2 (NUL-only): guard marker kept" "$GUARD_WRITTEN_GEN_FILE" "7"
assert_present "B-2 (NUL-only): persistent unhealthy marker" "$UNHEALTHY_MARKER"
assert_eq "B-2 (NUL-only): retry epoch revoked" "INVALID" "$(_read_retry_epoch)"

# B-2 (generation at maximum): 9999999999 is grammatical but its successor
# would be 11 digits and unusable. Fail closed instead of publishing it.
reset_case
printf '9999999999\n' > "$RESTORE_GEN_FILE"
printf '7\n' > "$GUARD_WRITTEN_GEN_FILE"
: > "$SET_LOG"
b2max_rc=0
bump_restore_gen 2> "$DAEMON_ERR" || b2max_rc=$?
assert_eq "B-2 (generation at maximum): bump rejected" "1" "$b2max_rc"
assert_file "B-2 (generation at maximum): no generation publish" "$RESTORE_GEN_FILE" "9999999999"
assert_file "B-2 (generation at maximum): guard marker kept" "$GUARD_WRITTEN_GEN_FILE" "7"
assert_present "B-2 (generation at maximum): persistent unhealthy marker" "$UNHEALTHY_MARKER"
assert_eq "B-2 (generation at maximum): retry epoch revoked" "INVALID" "$(_read_retry_epoch)"
assert_log_matches "B-2 (generation at maximum): invalid generation logged" "$DAEMON_ERR" 'generation at maximum'
assert_eq "B-2 (generation at maximum): no guarded gsd write" "0" "$(grep -c 'Properties.Set' "$SET_LOG" || true)"

# Control: max-1 succeeds and publishes the maximum (rc=0, gen=9999999999,
# guards cleared, no unhealthy). Pairs with the valid-5 control below.
reset_case
printf '9999999998\n' > "$RESTORE_GEN_FILE"
printf '9\n' > "$GUARD_WRITTEN_GEN_FILE"
b2max1_rc=0
bump_restore_gen 2> "$DAEMON_ERR" || b2max1_rc=$?
assert_eq "B-2 (max-1): bump accepted" "0" "$b2max1_rc"
assert_file "B-2 (max-1): gen=9999999999 published" "$RESTORE_GEN_FILE" "9999999999"
assert_absent "B-2 (max-1): guard marker cleared" "$GUARD_WRITTEN_GEN_FILE"
assert_absent "B-2 (max-1): no unhealthy marker" "$UNHEALTHY_MARKER"
assert_eq "B-2 (max-1): no in-process unhealthy" "0" "$COORDINATION_UNHEALTHY"

# B-2 (NUL-count pipeline fault): if `tr -cd '\000' | wc -c` itself fails,
# the product must fail closed (treat as trailing content), never as "no
# NUL". Shadow only `tr` on a prepended dir; restore PATH immediately after.
reset_case
printf '5\n' > "$RESTORE_GEN_FILE"
printf '7\n' > "$GUARD_WRITTEN_GEN_FILE"
: > "$SET_LOG"
_b2_tr_fault_dir="$(mktemp -d)"
printf '#!/bin/sh\nexit 1\n' > "$_b2_tr_fault_dir/tr"
chmod +x "$_b2_tr_fault_dir/tr"
_b2_old_path="$PATH"
PATH="$_b2_tr_fault_dir:$PATH"
b2pipe_rc=0
bump_restore_gen 2> "$DAEMON_ERR" || b2pipe_rc=$?
PATH="$_b2_old_path"
rm -rf "$_b2_tr_fault_dir"
assert_eq "B-2 (NUL-count pipeline fault): bump rejected" "1" "$b2pipe_rc"
assert_file "B-2 (NUL-count pipeline fault): no generation publish" "$RESTORE_GEN_FILE" "5"
assert_file "B-2 (NUL-count pipeline fault): guard marker kept" "$GUARD_WRITTEN_GEN_FILE" "7"
assert_present "B-2 (NUL-count pipeline fault): persistent unhealthy marker" "$UNHEALTHY_MARKER"
assert_eq "B-2 (NUL-count pipeline fault): retry epoch revoked" "INVALID" "$(_read_retry_epoch)"
assert_log_matches "B-2 (NUL-count pipeline fault): invalid generation logged" "$DAEMON_ERR" 'restore generation file invalid'
assert_eq "B-2 (NUL-count pipeline fault): no guarded gsd write" "0" "$(grep -c 'Properties.Set' "$SET_LOG" || true)"

# Control: a VALID generation with NO trailing newline is NOT cleared; a
# no-newline-valid file is accepted (read returns nonzero but assigns).
# rc=0, gen=6, guards cleared, no unhealthy.  (We choose to ACCEPT
# no-newline-valid, matching `read`'s EOF-without-newline assignment.)
reset_case
printf '5' > "$RESTORE_GEN_FILE" # valid 5, NO trailing newline
printf '9\n' > "$GUARD_WRITTEN_GEN_FILE"
b2ctl_rc=0
bump_restore_gen 2> "$DAEMON_ERR" || b2ctl_rc=$?
assert_eq "B-2 (valid 5 no-newline): bump accepted" "0" "$b2ctl_rc"
assert_file "B-2 (valid 5 no-newline): gen=6 published" "$RESTORE_GEN_FILE" "6"
assert_absent "B-2 (valid 5 no-newline): guard marker cleared" "$GUARD_WRITTEN_GEN_FILE"
assert_absent "B-2 (valid 5 no-newline): no unhealthy marker" "$UNHEALTHY_MARKER"
assert_eq "B-2 (valid 5 no-newline): no in-process unhealthy" "0" "$COORDINATION_UNHEALTHY"

# Whole single-line file: trailing extra content after the first line is
# non-conforming even when the first line itself is a valid generation.
reset_case
printf '5\nextra\n' > "$RESTORE_GEN_FILE"
printf '4\n' > "$GUARD_WRITTEN_GEN_FILE"
b2extra_rc=0
bump_restore_gen 2> "$DAEMON_ERR" || b2extra_rc=$?
assert_eq "B-2 (trailing extra line): bump rejected" "1" "$b2extra_rc"
assert_file "B-2 (trailing extra line): no generation publish" "$RESTORE_GEN_FILE" "5
extra"
assert_file "B-2 (trailing extra line): guard marker kept" "$GUARD_WRITTEN_GEN_FILE" "4"
assert_present "B-2 (trailing extra line): persistent unhealthy marker" "$UNHEALTHY_MARKER"
assert_eq "B-2 (trailing extra line): retry epoch revoked" "INVALID" "$(_read_retry_epoch)"

reset_case
printf '5\nextra' > "$RESTORE_GEN_FILE" # extra partial last line, no newline
b2extra2_rc=0
bump_restore_gen 2> "$DAEMON_ERR" || b2extra2_rc=$?
assert_eq "B-2 (trailing partial line no-newline): bump rejected" "1" "$b2extra2_rc"
assert_present "B-2 (trailing partial line no-newline): persistent unhealthy marker" "$UNHEALTHY_MARKER"

# Present-but-unreadable / non-regular is NOT treated as absent (g=0).
reset_case
mkdir "$RESTORE_GEN_FILE" # present directory, not a regular file
printf '2\n' > "$GUARD_WRITTEN_GEN_FILE"
b2dir_rc=0
bump_restore_gen 2> "$DAEMON_ERR" || b2dir_rc=$?
assert_eq "B-2 (directory in place of file): bump rejected" "1" "$b2dir_rc"
assert_file "B-2 (directory in place of file): guard marker kept" "$GUARD_WRITTEN_GEN_FILE" "2"
assert_present "B-2 (directory in place of file): persistent unhealthy marker" "$UNHEALTHY_MARKER"
assert_eq "B-2 (directory in place of file): retry epoch revoked" "INVALID" "$(_read_retry_epoch)"
assert_eq "B-2 (directory in place of file): no guarded gsd write" "0" "$(grep -c 'Properties.Set' "$SET_LOG" || true)"
# reset_case uses `rm -f`, which cannot remove a directory; remove it here.
rmdir "$RESTORE_GEN_FILE"

# A genuinely ABSENT file is still a fresh channel (g=0 -> gen=1), and an
# EMPTY present file is treated as empty (g=0 -> gen=1).
reset_case
rm -f "$RESTORE_GEN_FILE"
b2abs_rc=0
bump_restore_gen 2> "$DAEMON_ERR" || b2abs_rc=$?
assert_eq "B-2 (absent file): fresh channel gen=1" "0" "$b2abs_rc"
assert_file "B-2 (absent file): gen=1 published" "$RESTORE_GEN_FILE" "1"

reset_case
: > "$RESTORE_GEN_FILE" # present but empty
b2empty_rc=0
bump_restore_gen 2> "$DAEMON_ERR" || b2empty_rc=$?
assert_eq "B-2 (empty file): fresh channel gen=1" "0" "$b2empty_rc"
assert_file "B-2 (empty file): gen=1 published" "$RESTORE_GEN_FILE" "1"

# F3 (reviewer suggestion): exercise handle_resume in POINTER mode via the
# resolved <token>.resume flag with an invalid restore generation.  Fail closed
# on the restore step: no brightness write, no generation publish, no guard
# clear, no restore staging.  Note ordering (reviewer N1): handle_resume first
# consumes <token>.suspend, records adopted-cycle and applies the suspend value
# to STATE_FILE BEFORE restore_state()->bump_restore_gen() fails; therefore only
# <token>.resume is retained for retry, <token>.suspend is consumed, no
# RESTORE_PENDING_FILE is left, and STATE_FILE is not restored (not staged).
reset_case
write_state 7
printf '42\n' > "$RAW_FILE"
write_handoff_suspend_token "$C640_TEST_TOKEN" 6
write_handoff_resume_committed 6 "$C640_TEST_TOKEN" suspend
arm_pointer "$C640_TEST_TOKEN"
printf '18446744073709551616' > "$RESTORE_GEN_FILE" # 20-digit, no newline
printf '7\n' > "$GUARD_WRITTEN_GEN_FILE"
: > "$SET_LOG"
b2res_rc="$(run_fn_rc handle_resume)" || true
# handle_resume maps a failed bump to DEFER (rc=2); nothing is consumed.
assert_eq "B-2/F3 (handle_resume pointer): deferred, not settled" "2" "$b2res_rc"
assert_eq "B-2/F3 (handle_resume pointer): zero gsd writes" "0" "$(grep -c 'Properties.Set' "$SET_LOG" || true)"
assert_file "B-2/F3 (handle_resume pointer): LED untouched" "$RAW_FILE" "42"
assert_file "B-2/F3 (handle_resume pointer): no generation publish" "$RESTORE_GEN_FILE" "18446744073709551616"
assert_file "B-2/F3 (handle_resume pointer): guard marker kept" "$GUARD_WRITTEN_GEN_FILE" "7"
assert_present "B-2/F3 (handle_resume pointer): persistent unhealthy marker" "$UNHEALTHY_MARKER"
assert_present "B-2/F3 (handle_resume pointer): <token>.resume retained" "$HANDOFF_DIR/$C640_TEST_TOKEN.resume"
assert_absent "B-2/F3 (handle_resume pointer): <token>.suspend consumed before failed restore" "$HANDOFF_DIR/$C640_TEST_TOKEN.suspend"
assert_absent "B-2/F3 (handle_resume pointer): no restore staging left" "$RESTORE_PENDING_FILE"
assert_eq "B-2/F3 (handle_resume pointer): retry epoch revoked" "INVALID" "$(_read_retry_epoch)"
assert_log_matches "B-2/F3 (handle_resume pointer): invalid generation logged" "$DAEMON_ERR" 'restore generation file invalid'

# B-3 (XD-EX1).  In pointer mode the hook publishes <token>.resume.  An
# unblank must resolve that path and route through handle_resume() (which owns
# RESUME_LOCK) instead of restore_state(), writing exactly once.
reset_case
write_state 7
write_handoff_suspend_token "$C640_TEST_TOKEN" 6
write_handoff_resume_committed 6 "$C640_TEST_TOKEN" suspend
arm_pointer "$C640_TEST_TOKEN"
: > "$SET_LOG"
export STUB_FLOCK_LOG="$FLOCK_LOG"
: > "$FLOCK_LOG"
run_fn handle_unblank
assert_log_matches "B-3 (pointer unblank): routed through handle_resume" "$DAEMON_ERR" 'routing through handle_resume'
assert_eq "B-3 (pointer unblank): exactly one gsd Set" "1" "$(grep -c 'Properties.Set' "$SET_LOG" || true)"
assert_file "B-3 (pointer unblank): committed value written" "$RAW_FILE" "6"
assert_file "B-3 (pointer unblank): adopted-cycle recorded" "$ADOPTED_CYCLE_FILE" "$C640_TEST_TOKEN"
assert_absent "B-3 (pointer unblank): token suspend consumed" "$HANDOFF_DIR/$C640_TEST_TOKEN.suspend"
assert_absent "B-3 (pointer unblank): token flag consumed" "$HANDOFF_DIR/$C640_TEST_TOKEN.resume"
if grep -q 'flock fd=206 .* op=n' "$FLOCK_LOG"; then
    ok "B-3 (pointer unblank): RESUME_LOCK acquired on fd 206"
else
    bad "B-3 (pointer unblank): no RESUME_LOCK acquisition (flock log: $(/bin/cat "$FLOCK_LOG"))"
fi

# Same case with RESUME_LOCK held: the routed handler must defer with zero
# writes.  The buggy fixed-path probe bypasses the lock and writes anyway.
reset_case
write_state 7
write_handoff_suspend_token "$C640_TEST_TOKEN" 6
write_handoff_resume_committed 6 "$C640_TEST_TOKEN" suspend
arm_pointer "$C640_TEST_TOKEN"
: > "$SET_LOG"
hold_resume_lock
run_fn handle_unblank
release_resume_lock_holder
assert_eq "B-3 (pointer unblank, lock held): zero gsd writes" "0" "$(grep -c 'Properties.Set' "$SET_LOG" || true)"
assert_file "B-3 (pointer unblank, lock held): LED untouched" "$RAW_FILE" "42"
assert_file "B-3 (pointer unblank, lock held): state kept" "$STATE_FILE" "7"
assert_present "B-3 (pointer unblank, lock held): token suspend retained" "$HANDOFF_DIR/$C640_TEST_TOKEN.suspend"
assert_present "B-3 (pointer unblank, lock held): token flag retained" "$HANDOFF_DIR/$C640_TEST_TOKEN.resume"
assert_absent "B-3 (pointer unblank, lock held): no adopted-cycle" "$ADOPTED_CYCLE_FILE"

# B-4 (KBD-EX3).  The no-flag diagnostic in resume must use the resolved
# pointer path/filename.  A decoy legacy flag in C640_KBD_HANDOFF_DIR must not
# produce a spurious "handoff directory mismatch" warning in pointer mode.
reset_case
write_state 7
write_handoff_suspend_token "$C640_TEST_TOKEN" 6
printf '1763800000 suspend\n' > "$HOOK_HANDOFF_DIR/c640-kbd-backlight.resume"
arm_pointer "$C640_TEST_TOKEN"
: > "$SET_LOG"
run_fn handle_resume
assert_eq "B-4 (pointer no-flag): exactly one gsd Set" "1" "$(grep -c 'Properties.Set' "$SET_LOG" || true)"
assert_file "B-4 (pointer no-flag): committed value written" "$RAW_FILE" "6"
assert_absent "B-4 (pointer no-flag): token suspend consumed" "$HANDOFF_DIR/$C640_TEST_TOKEN.suspend"
if grep -q 'handoff directory mismatch' "$DAEMON_ERR"; then
    bad "B-4 (pointer no-flag): spurious fixed-path mismatch warning (stderr: $(/bin/cat "$DAEMON_ERR"))"
else
    ok "B-4 (pointer no-flag): no spurious fixed-path mismatch warning"
fi

# --- Stage 1: idle-dim observer ---------------------------------------------
# Premise used by arm_idle_dim: idle-delay 300 -> threshold 150s, idletime
# 151s, screensaver inactive, session active, no IDLE inhibitor.
arm_idle_dim() {
    export C640_KBD_ENABLE_IDLE_DIM=1
    export STUB_IDLE_DIM=true
    export STUB_IDLE_DELAY=300
    # Real gsettings prints the int32-prefixed form; the bare form is
    # covered by the reset default exercised in IDIM-9c.
    export STUB_IDLE_BRIGHTNESS="int32 30"
    export STUB_IDLETIME_MS=151000
    export STUB_SESSION_ACTIVE=true
    export STUB_INHIBITED_ACTIONS=0
    export STUB_GNOME_ACTIVE=false
    export STUB_FDO_ACTIVE=false
}

# IDIM-1. Opt-out: tristate answers without ANY query and the
# sampler behaves exactly as before (live value recorded, no dim state).
reset_case
arm_idle_dim
export C640_KBD_ENABLE_IDLE_DIM=0
printf '50\n' > "$RAW_FILE"
printf '50\n' > "$FAKE_SYSFS"
: > "$GDBUS_LOG"
: > "$GSETTINGS_LOG"
assert_eq "IDIM-1: disabled tristate" "disabled" "$(_dim_tristate)"
assert_eq "IDIM-1: disabled makes no gsettings query" "0" "$(grep -c . "$GSETTINGS_LOG" || true)"
assert_eq "IDIM-1: disabled makes no gdbus query" "0" "$(grep -c . "$GDBUS_LOG" || true)"
run_fn sample_brightness_once
assert_absent "IDIM-1: disabled creates no dim state file" "$IDLE_DIM_FILE"
assert_file "IDIM-1: disabled sampler records live value as before" "$LAST_USER_FILE" "50"
# The session check and blank enforcement stay active after opt-out.
assert_eq "IDIM-1: disabled sampler tick makes no dim gdbus query" "0" "$(grep -Ec 'InhibitedActions|GetIdletime|idle-dim|idle-delay' "$GDBUS_LOG" || true)"
assert_eq "IDIM-1: disabled sampler tick makes no dim gsettings query" "0" "$(grep -Ec 'idle-dim|idle-delay|idle-brightness' "$GSETTINGS_LOG" || true)"

# IDIM-2. Entry + freeze (rewritten for Stage 2 semantics): the entry tick
# only creates the state file and never writes the LED; afterwards a
# gsd-dimmed live value already at target (30) is likewise not rewritten,
# and a dimmed value (30, then a pct-side 0) never reaches last-user and
# never builds a zero-streak.  A gsd FAILED dim (live stays 50) is the
# distinct Stage 2 corrective case IDIM-9a, which DOES write exactly once.
reset_case
arm_idle_dim
printf '50\n' > "$RAW_FILE"
printf '50\n' > "$FAKE_SYSFS"
_set_before="$(grep -c . "$SET_LOG" || true)"
run_fn sample_brightness_once
assert_eq "IDIM-2 (stage2): entry tick writes no LED" "$_set_before" "$(grep -c . "$SET_LOG" || true)"
assert_file "IDIM-2 (stage2): dim entry saves '50 dim'" "$IDLE_DIM_FILE" "50 dim"
assert_log_matches "IDIM-2: dim entry log carries threshold/idletime/pre_dim" "$DAEMON_ERR" 'idle-dim entered: threshold=150s idletime=151000ms pre_dim=50'
assert_absent "IDIM-2: entry tick stays frozen (no last-user update)" "$LAST_USER_FILE"
assert_eq "IDIM-2: entry tick leaves in-process last-user untouched" "" "$last_user_brightness"
# GetIdletime must be the entry tick's last dim-related query (freshest witness).
_last_dim_q="$(grep -E 'InhibitedActions|GetIdletime' "$GDBUS_LOG" | tail -n 1)"
case "$_last_dim_q" in
    *GetIdletime*) ok "IDIM-2: GetIdletime is the last dim query of the entry tick" ;;
    *) bad "IDIM-2: GetIdletime is the last dim query of the entry tick (last dim query: $_last_dim_q)" ;;
esac
printf '30\n' > "$RAW_FILE"
printf '30\n' > "$FAKE_SYSFS"
_set_before="$(grep -c . "$SET_LOG" || true)"
run_fn sample_brightness_once
assert_eq "IDIM-2 (stage2): gsd-success dim tick at target writes no LED" "$_set_before" "$(grep -c . "$SET_LOG" || true)"
assert_absent "IDIM-2: dimmed 30 is not recorded as last-user" "$LAST_USER_FILE"
assert_file "IDIM-2 (stage2): pre_dim/phase preserved during dim" "$IDLE_DIM_FILE" "50 dim"
printf '0\n' > "$RAW_FILE"
printf '0\n' > "$PCT_FILE"
_C640_ZERO_STREAK=1
_set_before="$(grep -c . "$SET_LOG" || true)"
run_fn sample_brightness_once
assert_eq "IDIM-2 (stage2): dimmed-zero tick at target writes no LED" "$_set_before" "$(grep -c . "$SET_LOG" || true)"
assert_eq "IDIM-2: dim freeze does not accumulate zero-streak" "0" "$_C640_ZERO_STREAK"
assert_absent "IDIM-2: dimmed zero is not recorded as manual off" "$LAST_USER_FILE"

# IDIM-R1..R8. Entry race: gsd-power dims at idle-delay/2 on the same
# timeline the 5s sampler polls, so the entry tick can capture the
# ALREADY-dimmed value.  When (and only when) that capture equals the
# idle target (idle-brightness% of max), entry falls back to the
# sampler's last recorded undimmed value (last-user) as pre_dim.
# reset_case removes last-user and its meta, so each case seeds the
# value and metadata together. The arm_idle_dim helper gives
# idle-brightness 30 with reset max=100, i.e. idle_abs=30, unless a
# case overrides one of them.  Live values are set on all three read
# sources (UPower raw, fake sysfs, gsd pct -- pct equals raw at
# max=100, and is on the pct scale in R7 per IDIM-9o).
# IDIM-R1. gsd dims first: entry capture is already the 30 target on
# every source, last-user is the user's 50 -> pre_dim is corrected to
# 50, and a save at the still-dimmed live 30 returns 50.
reset_case
arm_idle_dim
printf '30\n' > "$RAW_FILE"
printf '30\n' > "$FAKE_SYSFS"
printf '30\n' > "$PCT_FILE"
write_last_user 50 nonzero
run_fn sample_brightness_once
assert_file "IDIM-R1: gsd-first entry records last-user as pre_dim" "$IDLE_DIM_FILE" "50 dim"
assert_log_matches "IDIM-R1: entered log carries corrected pre_dim=50" "$DAEMON_ERR" 'idle-dim entered: threshold=150s idletime=151000ms pre_dim=50'
assert_log_matches "IDIM-R1: correction log explains the fallback" "$DAEMON_ERR" 'idle-dim entry: captured dimmed value 30, using last-user pre_dim 50'
assert_eq "IDIM-R1: compute_save at live 30 returns corrected pre_dim" "50" "$(compute_save_brightness 2> "$DAEMON_ERR" || true)"

# IDIM-R2. User was already at the target: last-user == idle_abs, so
# the capture stands (30) and no correction is logged.
reset_case
arm_idle_dim
printf '30\n' > "$RAW_FILE"
printf '30\n' > "$FAKE_SYSFS"
printf '30\n' > "$PCT_FILE"
write_last_user 30 nonzero
run_fn sample_brightness_once
assert_file "IDIM-R2: user already at target keeps capture as pre_dim" "$IDLE_DIM_FILE" "30 dim"
if grep -q 'idle-dim entry: captured dimmed value' "$DAEMON_ERR"; then
    bad "IDIM-R2: no correction logged when last-user equals the target"
else
    ok "IDIM-R2: no correction logged when last-user equals the target"
fi

# IDIM-R3. gsd has not dimmed yet: capture (50) != target, so the
# capture is the true pre-dim and a stale last-user (99) never wins.
reset_case
arm_idle_dim
printf '50\n' > "$RAW_FILE"
printf '50\n' > "$FAKE_SYSFS"
printf '50\n' > "$PCT_FILE"
write_last_user 99 nonzero
run_fn sample_brightness_once
assert_file "IDIM-R3: pre-dim capture wins over stale last-user" "$IDLE_DIM_FILE" "50 dim"

# IDIM-R4. Capture below the target (20 < 30): the capture stands;
# entry never raises pre_dim to last-user from below the target.
reset_case
arm_idle_dim
printf '20\n' > "$RAW_FILE"
printf '20\n' > "$FAKE_SYSFS"
printf '20\n' > "$PCT_FILE"
write_last_user 50 nonzero
run_fn sample_brightness_once
assert_file "IDIM-R4: below-target capture stands as pre_dim" "$IDLE_DIM_FILE" "20 dim"

# IDIM-R5. An unknown target cannot establish a safe pre_dim.
reset_case
arm_idle_dim
export STUB_IDLE_BRIGHTNESS="garbled"
printf '30\n' > "$RAW_FILE"
printf '30\n' > "$FAKE_SYSFS"
printf '30\n' > "$PCT_FILE"
write_last_user 50 nonzero
run_fn sample_brightness_once
assert_absent "IDIM-R5: unreadable target defers capture" "$IDLE_DIM_FILE"
assert_file "IDIM-R5: last-user retained" "$LAST_USER_FILE" 50
export STUB_IDLE_BRIGHTNESS=30
run_fn sample_brightness_once
assert_file "IDIM-R5: next tick recovers 50" "$IDLE_DIM_FILE" "50 dim"

# IDIM-R6. last-user missing, then garbage: neither can correct the
# capture (30) at the target.
reset_case
arm_idle_dim
printf '30\n' > "$RAW_FILE"
printf '30\n' > "$FAKE_SYSFS"
printf '30\n' > "$PCT_FILE"
run_fn sample_brightness_once
assert_file "IDIM-R6: missing last-user keeps the capture as pre_dim" "$IDLE_DIM_FILE" "30 dim"
reset_case
arm_idle_dim
printf '30\n' > "$RAW_FILE"
printf '30\n' > "$FAKE_SYSFS"
printf '30\n' > "$PCT_FILE"
printf 'garbage\n' > "$LAST_USER_FILE"
run_fn sample_brightness_once
assert_file "IDIM-R6: garbage last-user keeps the capture as pre_dim" "$IDLE_DIM_FILE" "30 dim"

# IDIM-R7. max != 100: idle_abs scales with max (30% of 24000 = 7200),
# the capture at 7200 is corrected to last-user 12000.
reset_case
arm_idle_dim
printf '24000\n' > "$FAKE_MAX"
printf '7200\n' > "$RAW_FILE"
printf '7200\n' > "$FAKE_SYSFS"
printf '30\n' > "$PCT_FILE"
write_last_user 12000 nonzero
run_fn sample_brightness_once
assert_file "IDIM-R7: scaled target entry records last-user as pre_dim" "$IDLE_DIM_FILE" "12000 dim"
assert_log_matches "IDIM-R7: correction log carries the scaled target" "$DAEMON_ERR" 'idle-dim entry: captured dimmed value 7200, using last-user pre_dim 12000'

# IDIM-R8. Entry capture is sysfs-first (_dim_physical_brightness): a
# stale UPower cache must neither poison pre_dim nor hide a sysfs dim.
# (i) UPower raw=0, sysfs=50, last-user=50: the sysfs-first capture is
# 50 (!= idle_abs 30), so pre_dim is the capture read from the physical
# LED and no correction is logged.  (A UPower-first capture would read
# the stale 0 and record '0 dim'.)
reset_case
arm_idle_dim
printf '0\n' > "$RAW_FILE"
printf '50\n' > "$FAKE_SYSFS"
printf '50\n' > "$PCT_FILE"
write_last_user 50 nonzero
run_fn sample_brightness_once
assert_file "IDIM-R8(i): sysfs-first capture 50 (UPower stale 0) records pre_dim=50" "$IDLE_DIM_FILE" "50 dim"
if grep -q 'idle-dim entry: captured dimmed value' "$DAEMON_ERR"; then
    bad "IDIM-R8(i): no correction logged when sysfs capture 50 != target"
else
    ok "IDIM-R8(i): no correction logged when sysfs capture 50 != target"
fi

# (ii) UPower raw=50, sysfs=30, last-user=50: the sysfs capture is the
# already-dimmed 30 == idle_abs, so entry corrects to last-user 50 and
# logs the correction.  (A UPower-first capture would read 50 != target
# and log nothing.)
reset_case
arm_idle_dim
printf '50\n' > "$RAW_FILE"
printf '30\n' > "$FAKE_SYSFS"
printf '30\n' > "$PCT_FILE"
write_last_user 50 nonzero
run_fn sample_brightness_once
assert_file "IDIM-R8(ii): sysfs dimmed capture 30 (UPower 50) corrected to last-user pre_dim=50" "$IDLE_DIM_FILE" "50 dim"
assert_log_matches "IDIM-R8(ii): correction log explains the sysfs-first fallback" "$DAEMON_ERR" 'idle-dim entry: captured dimmed value 30, using last-user pre_dim 50'

# IDIM-3. Save during dim: compute_save_brightness and save_state persist the
# pre-dim value while live is already dimmed to 30.  Opting out afterwards
# makes the same live value win again (stale file gated by the switch).
reset_case
arm_idle_dim
printf '50\n' > "$RAW_FILE"
printf '50\n' > "$FAKE_SYSFS"
run_fn sample_brightness_once
printf '30\n' > "$RAW_FILE"
printf '30\n' > "$FAKE_SYSFS"
assert_eq "IDIM-3: compute_save_brightness prefers pre_dim during dim" "50" "$(compute_save_brightness 2> "$DAEMON_ERR" || true)"
run_fn save_state
assert_file "IDIM-3: save_state persists pre_dim during dim" "$STATE_FILE" "50"
export C640_KBD_ENABLE_IDLE_DIM=0
rm -f "$STATE_FILE"
assert_eq "IDIM-3: disabled compute ignores a stale dim file" "30" "$(compute_save_brightness 2> "$DAEMON_ERR" || true)"

# IDIM-3 (cache precedence): a last-user cache recorded while disabled (77)
# must lose to the pre_dim captured at dim entry (50), which must in turn
# beat the dimmed live value (30).
reset_case
arm_idle_dim
export C640_KBD_ENABLE_IDLE_DIM=0
printf '77\n' > "$RAW_FILE"
printf '77\n' > "$FAKE_SYSFS"
run_fn sample_brightness_once
assert_file "IDIM-3: disabled sampler records cache=77" "$LAST_USER_FILE" "77"
export C640_KBD_ENABLE_IDLE_DIM=1
printf '50\n' > "$RAW_FILE"
printf '50\n' > "$FAKE_SYSFS"
run_fn sample_brightness_once
printf '30\n' > "$RAW_FILE"
printf '30\n' > "$FAKE_SYSFS"
assert_eq "IDIM-3: pre_dim=50 beats cache 77 and live 30" "50" "$(compute_save_brightness 2> "$DAEMON_ERR" || true)"

# IDIM-4. Undim under Stage 2 pending-exit semantics (changed from Stage 1,
# which deleted the file and sampled on the same nodim tick): the first
# nodim tick only flips phase dim->exit and stays frozen; the NEXT nodim
# tick verifies the LED (here gsd already restored it to 50, so no write),
# deletes the file and only then resumes sampling on that tick.
reset_case
arm_idle_dim
printf '50\n' > "$RAW_FILE"
printf '50\n' > "$FAKE_SYSFS"
_set_before="$(grep -c . "$SET_LOG" || true)"
run_fn sample_brightness_once
assert_eq "IDIM-4 (stage2): entry tick writes no LED" "$_set_before" "$(grep -c . "$SET_LOG" || true)"
printf '30\n' > "$RAW_FILE"
printf '30\n' > "$FAKE_SYSFS"
_set_before="$(grep -c . "$SET_LOG" || true)"
run_fn sample_brightness_once
assert_eq "IDIM-4 (stage2): gsd-success dim tick writes no LED" "$_set_before" "$(grep -c . "$SET_LOG" || true)"
export STUB_IDLETIME_MS=1000
printf '50\n' > "$RAW_FILE"
printf '50\n' > "$FAKE_SYSFS"
_set_before="$(grep -c . "$SET_LOG" || true)"
run_fn sample_brightness_once
assert_eq "IDIM-4 (stage2): undim-edge tick writes no LED" "$_set_before" "$(grep -c . "$SET_LOG" || true)"
assert_file "IDIM-4 (stage2): undim edge flips phase to exit" "$IDLE_DIM_FILE" "50 exit"
assert_log_matches "IDIM-4 (stage2): undim-edge log pins threshold/idletime/pre_dim" "$DAEMON_ERR" 'idle-dim exiting: threshold=150s idletime=1000ms pre_dim=50'
assert_absent "IDIM-4 (stage2): undim-edge tick stays frozen (no last-user)" "$LAST_USER_FILE"
_set_before="$(grep -c . "$SET_LOG" || true)"
run_fn sample_brightness_once
assert_eq "IDIM-4 (stage2): exit-completion tick writes no LED when already restored" "$_set_before" "$(grep -c . "$SET_LOG" || true)"
assert_absent "IDIM-4 (stage2): exit completion clears the dim state file" "$IDLE_DIM_FILE"
assert_log_matches "IDIM-4 (stage2): exit log pins threshold/idletime/pre_dim" "$DAEMON_ERR" 'idle-dim exited: threshold=150s idletime=1000ms pre_dim=50'
assert_file "IDIM-4 (stage2): sampler resumes recording on the exit-completion tick" "$LAST_USER_FILE" "50"
printf '33\n' > "$RAW_FILE"
printf '33\n' > "$FAKE_SYSFS"
run_fn sample_brightness_once
assert_file "IDIM-4: sampler keeps recording after undim" "$LAST_USER_FILE" "33"

# IDIM-5a. Guard: screensaver active -> blank, never enters dim.
reset_case
arm_idle_dim
export STUB_GNOME_ACTIVE=true
assert_eq "IDIM-5a: screensaver active is blank" "blank" "$(_dim_tristate)"
printf '50\n' > "$RAW_FILE"
printf '50\n' > "$FAKE_SYSFS"
run_fn sample_brightness_once
assert_absent "IDIM-5a: screensaver active creates no dim state" "$IDLE_DIM_FILE"
assert_absent "IDIM-5a: screensaver active records no last-user" "$LAST_USER_FILE"

# IDIM-5b. Guard: idle-dim=false -> nodim; sampler records live normally.
reset_case
arm_idle_dim
export STUB_IDLE_DIM=false
assert_eq "IDIM-5b: idle-dim=false is nodim" "nodim" "$(_dim_tristate)"
printf '50\n' > "$RAW_FILE"
printf '50\n' > "$FAKE_SYSFS"
run_fn sample_brightness_once
assert_absent "IDIM-5b: idle-dim=false creates no dim state" "$IDLE_DIM_FILE"
assert_file "IDIM-5b: idle-dim=false sampler records live value" "$LAST_USER_FILE" "50"

# NOTE (Stage 2 format change): from here on, dim-state content asserts
# expect "<pre_dim> dim" instead of the Stage 1 bare number, because the
# file now carries the phase.  The asserted pre_dim values are unchanged.

# IDIM-5c. Guard: idle-delay=0 -> 60s threshold (61s enters, 59s does not).
reset_case
arm_idle_dim
export STUB_IDLE_DELAY=0
export STUB_IDLETIME_MS=61000
printf '50\n' > "$RAW_FILE"
printf '50\n' > "$FAKE_SYSFS"
run_fn sample_brightness_once
assert_file "IDIM-5c: idle-delay=0 at 61s enters dim (60s threshold)" "$IDLE_DIM_FILE" "50 dim"
reset_case
arm_idle_dim
export STUB_IDLE_DELAY=0
export STUB_IDLETIME_MS=59000
assert_eq "IDIM-5c: idle-delay=0 at 59s is nodim" "nodim" "$(_dim_tristate)"
printf '50\n' > "$RAW_FILE"
printf '50\n' > "$FAKE_SYSFS"
run_fn sample_brightness_once
assert_absent "IDIM-5c: idle-delay=0 at 59s creates no dim state" "$IDLE_DIM_FILE"
assert_file "IDIM-5c: idle-delay=0 at 59s sampler records live value" "$LAST_USER_FILE" "50"

# IDIM-5d. Guard: idle-delay=10 -> threshold 5s < 10s, dim never enables.
reset_case
arm_idle_dim
export STUB_IDLE_DELAY=10
assert_eq "IDIM-5d: idle-delay=10 (threshold 5s) is nodim" "nodim" "$(_dim_tristate)"
printf '50\n' > "$RAW_FILE"
printf '50\n' > "$FAKE_SYSFS"
run_fn sample_brightness_once
assert_absent "IDIM-5d: idle-delay=10 creates no dim state" "$IDLE_DIM_FILE"
assert_file "IDIM-5d: idle-delay=10 sampler records live value" "$LAST_USER_FILE" "50"

# IDIM-5e. Guard: InhibitedActions IDLE bit (8) held -> nodim.
reset_case
arm_idle_dim
export STUB_INHIBITED_ACTIONS=8
assert_eq "IDIM-5e: inhibitor bit 8 is nodim" "nodim" "$(_dim_tristate)"
printf '50\n' > "$RAW_FILE"
printf '50\n' > "$FAKE_SYSFS"
run_fn sample_brightness_once
assert_absent "IDIM-5e: inhibitor bit 8 creates no dim state" "$IDLE_DIM_FILE"
assert_file "IDIM-5e: inhibitor bit 8 sampler records live value" "$LAST_USER_FILE" "50"
# Only bit 3 (value 8) inhibits idle-dim: bit0 alone must still dim, and
# 9 (bits 8+1) must not -- kills both "any nonzero" and "==8" mutants.
reset_case
arm_idle_dim
export STUB_INHIBITED_ACTIONS=1
assert_eq "IDIM-5e: inhibitor bit0 only (1) is dim" "dim" "$(_dim_tristate)"
reset_case
arm_idle_dim
export STUB_INHIBITED_ACTIONS=9
assert_eq "IDIM-5e: inhibitor bits 8+1 (9) is nodim" "nodim" "$(_dim_tristate)"

# IDIM-5f. Guard: GetIdletime query failure -> unknown.  Without dim state it
# enters nothing and sampling proceeds; with dim state it retains pre_dim.
reset_case
arm_idle_dim
export STUB_IDLETIME_MS=""
assert_eq "IDIM-5f: failed GetIdletime is unknown" "unknown" "$(_dim_tristate)"
printf '50\n' > "$RAW_FILE"
printf '50\n' > "$FAKE_SYSFS"
run_fn sample_brightness_once
assert_absent "IDIM-5f: unknown without dim state creates no state file" "$IDLE_DIM_FILE"
assert_file "IDIM-5f: unknown without dim state sampler records live value" "$LAST_USER_FILE" "50"
reset_case
arm_idle_dim
printf '50\n' > "$RAW_FILE"
printf '50\n' > "$FAKE_SYSFS"
run_fn sample_brightness_once
assert_file "IDIM-5f: dim entered before idletime failure" "$IDLE_DIM_FILE" "50 dim"
export STUB_IDLETIME_MS=""
printf '30\n' > "$RAW_FILE"
_C640_ZERO_STREAK=1
run_fn sample_brightness_once
assert_file "IDIM-5f: unknown during dim retains pre_dim file" "$IDLE_DIM_FILE" "50 dim"
assert_absent "IDIM-5f: unknown during dim records no last-user" "$LAST_USER_FILE"
assert_eq "IDIM-5f: unknown during dim freezes zero-streak" "0" "$_C640_ZERO_STREAK"

# IDIM-5g. Remaining tristate verdicts: session false/fail, gsettings
# failures, inhibitor query failure, and the exact threshold boundary.
reset_case
arm_idle_dim
export STUB_SESSION_ACTIVE=false
assert_eq "IDIM-5g: SessionIsActive=false is background" "background" "$(_dim_tristate)"
reset_case
arm_idle_dim
export STUB_SESSION_ACTIVE=fail
assert_eq "IDIM-5g: SessionManager query failure is unknown" "unknown" "$(_dim_tristate)"
reset_case
arm_idle_dim
export STUB_IDLE_DIM=fail
assert_eq "IDIM-5g: idle-dim query failure is unknown" "unknown" "$(_dim_tristate)"
reset_case
arm_idle_dim
export STUB_IDLE_DELAY=fail
assert_eq "IDIM-5g: idle-delay query failure is unknown" "unknown" "$(_dim_tristate)"
reset_case
arm_idle_dim
export STUB_INHIBITED_ACTIONS=fail
assert_eq "IDIM-5g: InhibitedActions query failure is unknown" "unknown" "$(_dim_tristate)"
reset_case
arm_idle_dim
export STUB_IDLETIME_MS=150000
assert_eq "IDIM-5g: idletime exactly at threshold is dim" "dim" "$(_dim_tristate)"
reset_case
arm_idle_dim
export STUB_IDLETIME_MS=149999
assert_eq "IDIM-5g: idletime 1ms below threshold is nodim" "nodim" "$(_dim_tristate)"

# IDIM-5g (garbled matrix): every unparsable reply is tristate-only "unknown"
# -- never coerced into dim or nodim by a loose parse.
for _garble in idle-dim-garbled idle-delay-empty session-garbled inhibited-garbled idletime-garbled screensaver-fail; do
    reset_case
    arm_idle_dim
    case "$_garble" in
        idle-dim-garbled) export STUB_IDLE_DIM=garbled ;;
        idle-delay-empty) export STUB_IDLE_DELAY="" ;;
        session-garbled) export STUB_SESSION_ACTIVE=garbled ;;
        inhibited-garbled) export STUB_INHIBITED_ACTIONS=garbled ;;
        idletime-garbled) export STUB_IDLETIME_MS=garbled ;;
        screensaver-fail)
            export STUB_GNOME_ACTIVE=fail
            export STUB_FDO_ACTIVE=fail
            ;;
    esac
    assert_eq "IDIM-5g: garbled $_garble is unknown" "unknown" "$(_dim_tristate)"
done
unset _garble

# IDIM-5h. Threshold boundaries and guard precedence (tristate-only).
reset_case
arm_idle_dim
export STUB_IDLE_DELAY=20 STUB_IDLETIME_MS=10000
assert_eq "IDIM-5h: delay=20 (threshold 10s) at exactly 10000ms is dim" "dim" "$(_dim_tristate)"
reset_case
arm_idle_dim
export STUB_IDLE_DELAY=20 STUB_IDLETIME_MS=9999
assert_eq "IDIM-5h: delay=20 (threshold 10s) at 9999ms is nodim" "nodim" "$(_dim_tristate)"
reset_case
arm_idle_dim
export STUB_IDLE_DELAY=0 STUB_IDLETIME_MS=60000
assert_eq "IDIM-5h: delay=0 at exactly 60000ms is dim" "dim" "$(_dim_tristate)"
reset_case
arm_idle_dim
export STUB_IDLE_DELAY=301 STUB_IDLETIME_MS=150000
assert_eq "IDIM-5h: delay=301 (threshold 150s) at 150000ms is dim" "dim" "$(_dim_tristate)"
reset_case
arm_idle_dim
export STUB_IDLE_DIM=false STUB_GNOME_ACTIVE=true
assert_eq "IDIM-5h: blank overrides idle-dim=false" "blank" "$(_dim_tristate)"
reset_case
arm_idle_dim
export STUB_IDLE_DELAY=10 STUB_GNOME_ACTIVE=true
assert_eq "IDIM-5h: blank overrides short threshold" "blank" "$(_dim_tristate)"

# IDIM-6. Seed during dim is skipped (previous last-user stays authoritative);
# the same seed under nodim records the live value as a control.
reset_case
arm_idle_dim
printf '50\n' > "$RAW_FILE"
printf '50\n' > "$FAKE_SYSFS"
printf '3\n' > "$LAST_USER_FILE"
run_fn seed_last_user_from_current
assert_file "IDIM-6: seed during dim leaves last-user untouched" "$LAST_USER_FILE" "3"
assert_absent "IDIM-6: seed during dim writes no last-user meta" "$LAST_USER_META_FILE"
export STUB_IDLETIME_MS=1000
run_fn seed_last_user_from_current
assert_file "IDIM-6: seed under nodim records live value (control)" "$LAST_USER_FILE" "50"

# IDIM-6 (unknown+file): enter dim through the sampler for real, then make
# GetIdletime fail: the unknown verdict with a dim file present must skip
# the seed entirely (last-user untouched, no meta written).
reset_case
arm_idle_dim
printf '50\n' > "$RAW_FILE"
printf '50\n' > "$FAKE_SYSFS"
run_fn sample_brightness_once
assert_file "IDIM-6: sampler really entered dim" "$IDLE_DIM_FILE" "50 dim"
printf '3\n' > "$LAST_USER_FILE"
export STUB_IDLETIME_MS=fail
run_fn seed_last_user_from_current
assert_file "IDIM-6: seed under unknown+file leaves last-user untouched" "$LAST_USER_FILE" "3"
assert_absent "IDIM-6: seed under unknown+file writes no last-user meta" "$LAST_USER_META_FILE"
# A current on-screen, undimmed value supersedes a previous run.
export STUB_IDLETIME_MS=1000
run_fn seed_last_user_from_current
assert_absent "IDIM-6: seed discards completed dim" "$IDLE_DIM_FILE"
assert_file "IDIM-6: seed records current 50" "$LAST_USER_FILE" "50"
printf 'garbage\n' > "$IDLE_DIM_FILE"
run_fn seed_last_user_from_current
assert_absent "IDIM-6: seed under nodim removes a record-less dim file" "$IDLE_DIM_FILE"
assert_file "IDIM-6: seed under nodim then records live value" "$LAST_USER_FILE" "50"

# IDIM-7. Publish failure at entry freezes THIS tick (fail-closed, no
# fall-through sample): last-user stays at its original value and keeps no
# dim state, but warns.  The next tick retries the entry and publishes the
# then-live value; last-user is STILL untouched (proving freeze, not re-record).
reset_case
arm_idle_dim
printf '50\n' > "$RAW_FILE"
printf '50\n' > "$FAKE_SYSFS"
printf '9\n' > "$LAST_USER_FILE"
_C640_ZERO_STREAK=1
export STUB_GEN_MV_FAIL=1 STUB_GEN_MV_FAIL_DEST="$IDLE_DIM_FILE"
run_fn sample_brightness_once
export STUB_GEN_MV_FAIL=0 STUB_GEN_MV_FAIL_DEST=""
assert_absent "IDIM-7: failed pre_dim publish leaves no dim state" "$IDLE_DIM_FILE"
assert_file "IDIM-7: failed publish freezes tick (last-user unchanged)" "$LAST_USER_FILE" "9"
assert_eq "IDIM-7: failed publish resets zero-streak (frozen tick)" "0" "$_C640_ZERO_STREAK"
assert_log_matches "IDIM-7: failed publish is logged" "$DAEMON_ERR" 'idle-dim entered but pre_dim capture/publish failed'
printf '51\n' > "$RAW_FILE"
printf '51\n' > "$FAKE_SYSFS"
run_fn sample_brightness_once
assert_file "IDIM-7: retry tick publishes then-live pre_dim=51" "$IDLE_DIM_FILE" "51 dim"
assert_file "IDIM-7: retry tick stays frozen (last-user still original)" "$LAST_USER_FILE" "9"

# IDIM-8. --check status line mirrors the IdleMonitor line (enabled case).
# Stage 2 adds phase= to the line, so the enabled/disabled patterns below
# pin the new trailing field instead of the Stage 1 end-of-line pre_dim.
# Stage 4 appends ttl_ticks=<sanitized> (shown even when disabled, pinned
# to the sanitized default 120 by the disabled patterns below).
reset_case
arm_idle_dim
printf '50\n' > "$RAW_FILE"
printf '50\n' > "$FAKE_SYSFS"
run_fn sample_brightness_once
printf '30\n' > "$RAW_FILE"
check_out="$(check_status 2> /dev/null || true)"
printf '%s\n' "$check_out" > "$TMP_DIR/check.out"
assert_log_matches "IDIM-8 (stage2): check line shows active dim with pre_dim and phase" "$TMP_DIR/check.out" 'Idle dim enabled: 1 state=dim threshold=150 idletime=151000 active=yes pre_dim=50 phase=dim ttl_ticks=120$'
reset_case
printf '50\n' > "$IDLE_DIM_FILE"
check_out="$(check_status 2> /dev/null || true)"
printf '%s\n' "$check_out" > "$TMP_DIR/check.out"
assert_log_matches "IDIM-8: check line shows disabled dim by default" "$TMP_DIR/check.out" 'Idle dim enabled: 0 state=disabled .*active=no'
assert_log_matches "IDIM-8 (stage2): disabled check hides a stale dim file" "$TMP_DIR/check.out" 'active=no pre_dim= phase= ttl_ticks=120$'
reset_case
arm_idle_dim
printf '50 exit\n' > "$IDLE_DIM_FILE"
check_out="$(check_status 2> /dev/null || true)"
printf '%s\n' "$check_out" > "$TMP_DIR/check.out"
assert_log_matches "IDIM-8 (stage2): check line shows pending exit phase" "$TMP_DIR/check.out" 'active=yes pre_dim=50 phase=exit ttl_ticks=120$'

# --- Stage 2: idle-dim corrective writer (IDIM-9) ---------------------------
# arm_idle_dim gives idle-delay 300 (threshold 150s), idletime 151s and
# STUB_IDLE_BRIGHTNESS="int32 30" with max=100, so the corrective target
# for pre_dim=50 is 30.  Corrective cases seed RESTORE_GEN_FILE=5 (the
# existing restore-gen stub convention) so the sentinel is "<value>:5".

# IDIM-9a. gsd FAILED to dim: entry tick writes nothing and creates
# "50 dim"; the next tick still sees the LED at 50, so exactly one
# corrective Properties.Set lands it at 30 with sentinel "30:5", while
# last-user stays unpolluted.
reset_case
arm_idle_dim
printf '5\n' > "$RESTORE_GEN_FILE"
printf '50\n' > "$RAW_FILE"
printf '50\n' > "$FAKE_SYSFS"
printf '50\n' > "$PCT_FILE"
run_fn sample_brightness_once
assert_eq "IDIM-9a: entry tick writes no LED" "0" "$(grep -c . "$SET_LOG" || true)"
assert_file "IDIM-9a: entry saves '50 dim'" "$IDLE_DIM_FILE" "50 dim"
run_fn sample_brightness_once
assert_eq "IDIM-9a: failed gsd dim corrected with exactly one Properties.Set" "1" "$(grep -c 'Properties.Set' "$SET_LOG" || true)"
assert_eq "IDIM-9a: failed gsd dim corrected with exactly one total write" "1" "$(grep -c . "$SET_LOG" || true)"
assert_file "IDIM-9a: fake sysfs corrected to 30" "$FAKE_SYSFS" "30"
assert_file "IDIM-9a: UPower raw corrected to 30" "$RAW_FILE" "30"
assert_file "IDIM-9a: sentinel is '30:5'" "$SELF_WRITE_SENTINEL_FILE" "30:5"
assert_log_matches "IDIM-9a: corrective log line" "$DAEMON_ERR" 'idle-dim corrective: sysfs=50 target=30 pre_dim=50'
assert_absent "IDIM-9a: last-user not polluted by correction" "$LAST_USER_FILE"
assert_file "IDIM-9a: dim state retained" "$IDLE_DIM_FILE" "50 dim"

# IDIM-9b. gsd SUCCEEDED to dim: live is already at target 30 on the next
# tick, so there is no corrective write at all (and no sentinel).
reset_case
arm_idle_dim
printf '5\n' > "$RESTORE_GEN_FILE"
printf '50\n' > "$RAW_FILE"
printf '50\n' > "$FAKE_SYSFS"
printf '50\n' > "$PCT_FILE"
run_fn sample_brightness_once
printf '30\n' > "$RAW_FILE"
printf '30\n' > "$FAKE_SYSFS"
printf '30\n' > "$PCT_FILE"
_set_before="$(grep -c . "$SET_LOG" || true)"
run_fn sample_brightness_once
assert_eq "IDIM-9b: gsd-success dim tick makes no write" "$_set_before" "$(grep -c . "$SET_LOG" || true)"
assert_absent "IDIM-9b: no sentinel without a corrective write" "$SELF_WRITE_SENTINEL_FILE"
assert_absent "IDIM-9b: sampler stays frozen" "$LAST_USER_FILE"
assert_file "IDIM-9b: dim state retained" "$IDLE_DIM_FILE" "50 dim"

# IDIM-9c. pre_dim below idle-brightness: bare "30" stub form (no int32
# prefix -- proves the bare integration path through the whole tick, not
# just the parser), pre_dim=20, target=min(20,30)=20.  The LED sits at 25
# (neither pre_dim nor the idle value), so exactly one corrective write
# lands it on the min side, 20, with sentinel "20:5".
reset_case
arm_idle_dim
export STUB_IDLE_BRIGHTNESS="30"
printf '5\n' > "$RESTORE_GEN_FILE"
printf '20\n' > "$RAW_FILE"
printf '20\n' > "$FAKE_SYSFS"
printf '20\n' > "$PCT_FILE"
run_fn sample_brightness_once
assert_file "IDIM-9c: entry saves '20 dim'" "$IDLE_DIM_FILE" "20 dim"
printf '25\n' > "$RAW_FILE"
printf '25\n' > "$FAKE_SYSFS"
printf '25\n' > "$PCT_FILE"
_set_before="$(grep -c . "$SET_LOG" || true)"
run_fn sample_brightness_once
assert_eq "IDIM-9c: bare idle-brightness integration writes exactly once" "$((_set_before + 1))" "$(grep -c . "$SET_LOG" || true)"
assert_eq "IDIM-9c: exactly one Properties.Set" "1" "$(grep -c 'Properties.Set' "$SET_LOG" || true)"
assert_file "IDIM-9c: fake sysfs corrected to min side 20" "$FAKE_SYSFS" "20"
assert_file "IDIM-9c: sentinel is '20:5'" "$SELF_WRITE_SENTINEL_FILE" "20:5"
assert_file "IDIM-9c: dim state retained" "$IDLE_DIM_FILE" "20 dim"

# IDIM-9d. Undim corrective: the edge tick only flips to exit (frozen, no
# write, no sample); the next tick finds the LED still at 30 < 50 with
# ScreenSaver inactive, writes 50 back with sentinel "50:5", deletes the
# state file and falls through to sampling the restored 50.
reset_case
arm_idle_dim
printf '5\n' > "$RESTORE_GEN_FILE"
printf '50\n' > "$RAW_FILE"
printf '50\n' > "$FAKE_SYSFS"
printf '50\n' > "$PCT_FILE"
run_fn sample_brightness_once
printf '30\n' > "$RAW_FILE"
printf '30\n' > "$FAKE_SYSFS"
printf '30\n' > "$PCT_FILE"
run_fn sample_brightness_once
export STUB_IDLETIME_MS=1000
_set_before="$(grep -c . "$SET_LOG" || true)"
run_fn sample_brightness_once
assert_eq "IDIM-9d: undim-edge tick writes no LED" "$_set_before" "$(grep -c . "$SET_LOG" || true)"
assert_file "IDIM-9d: undim edge flips phase to exit" "$IDLE_DIM_FILE" "50 exit"
assert_absent "IDIM-9d: undim-edge tick records no last-user" "$LAST_USER_FILE"
run_fn sample_brightness_once
assert_eq "IDIM-9d: restore corrective makes exactly one Properties.Set" "1" "$(grep -c 'Properties.Set' "$SET_LOG" || true)"
assert_file "IDIM-9d: fake sysfs restored to 50" "$FAKE_SYSFS" "50"
assert_file "IDIM-9d: sentinel is '50:5'" "$SELF_WRITE_SENTINEL_FILE" "50:5"
assert_log_matches "IDIM-9d: restore corrective log line" "$DAEMON_ERR" 'idle-dim restore corrective: sysfs=30 pre_dim=50'
assert_absent "IDIM-9d: dim file deleted after restore" "$IDLE_DIM_FILE"
assert_file "IDIM-9d: fall-through sampling records restored 50" "$LAST_USER_FILE" "50"

# IDIM-9e. Undim where gsd already restored: the exit tick finds the LED
# at 50 >= pre_dim, so it deletes the file and samples without writing.
reset_case
arm_idle_dim
printf '5\n' > "$RESTORE_GEN_FILE"
printf '50\n' > "$RAW_FILE"
printf '50\n' > "$FAKE_SYSFS"
printf '50\n' > "$PCT_FILE"
run_fn sample_brightness_once
printf '30\n' > "$RAW_FILE"
printf '30\n' > "$FAKE_SYSFS"
printf '30\n' > "$PCT_FILE"
run_fn sample_brightness_once
export STUB_IDLETIME_MS=1000
printf '50\n' > "$RAW_FILE"
printf '50\n' > "$FAKE_SYSFS"
printf '50\n' > "$PCT_FILE"
run_fn sample_brightness_once
assert_file "IDIM-9e: undim edge flips phase to exit" "$IDLE_DIM_FILE" "50 exit"
_set_before="$(grep -c . "$SET_LOG" || true)"
run_fn sample_brightness_once
assert_eq "IDIM-9e: already-restored exit tick writes nothing" "$_set_before" "$(grep -c . "$SET_LOG" || true)"
assert_absent "IDIM-9e: no sentinel without a restore write" "$SELF_WRITE_SENTINEL_FILE"
assert_absent "IDIM-9e: dim file deleted" "$IDLE_DIM_FILE"
assert_file "IDIM-9e: sampling records restored 50" "$LAST_USER_FILE" "50"

# IDIM-9f. Keep the recovery copy through blank, even with valid STATE.
reset_case
arm_idle_dim
printf '5\n' > "$RESTORE_GEN_FILE"
printf '50\n' > "$RAW_FILE"
printf '50\n' > "$FAKE_SYSFS"
printf '50\n' > "$PCT_FILE"
run_fn sample_brightness_once
printf '30\n' > "$RAW_FILE"
printf '30\n' > "$FAKE_SYSFS"
printf '30\n' > "$PCT_FILE"
run_fn sample_brightness_once
export STUB_IDLETIME_MS=1000
run_fn sample_brightness_once
assert_file "IDIM-9f: exit pending before blank" "$IDLE_DIM_FILE" "50 exit"
write_state 50
export STUB_IDLE_DIM=false
export STUB_GNOME_ACTIVE=true
_set_before="$(grep -c . "$SET_LOG" || true)"
rm -f "${STUB_SLEEP_RELEASE}.0.25" "${STUB_SLEEP_RELEASE}.1.0"
export STUB_SLEEP_MODE=gate
run_fn sample_brightness_once
: > "${STUB_SLEEP_RELEASE}.0.25"
: > "${STUB_SLEEP_RELEASE}.1.0"
wait 2> /dev/null || true
export STUB_SLEEP_MODE=fast
if [ "$(grep -c . "$SET_LOG" || true)" -gt "$_set_before" ]; then
    ok "IDIM-9f: blank enforcer guard wrote on the takeover tick"
else
    bad "IDIM-9f: blank enforcer guard wrote nothing on the takeover tick"
fi
assert_file "IDIM-9f: blank keeps recovery record" "$IDLE_DIM_FILE" "50 exit"
assert_absent "IDIM-9f: blank-takeover records no last-user" "$LAST_USER_FILE"
assert_file "IDIM-9f: blank enforcer forced LED from 30 to 0" "$FAKE_SYSFS" "0"
assert_absent "IDIM-9f: no sentinel (guard write is no dim corrective)" "$SELF_WRITE_SENTINEL_FILE"

# IDIM-9f. An unequal STATE cannot substitute for pre_dim.
reset_case
arm_idle_dim
printf '5\n' > "$RESTORE_GEN_FILE"
printf '50\n' > "$RAW_FILE"
printf '50\n' > "$FAKE_SYSFS"
printf '50\n' > "$PCT_FILE"
run_fn sample_brightness_once
printf '30\n' > "$RAW_FILE"
printf '30\n' > "$FAKE_SYSFS"
printf '30\n' > "$PCT_FILE"
run_fn sample_brightness_once
export STUB_IDLETIME_MS=1000
run_fn sample_brightness_once
assert_file "IDIM-9f-unequal: exit pending before blank" "$IDLE_DIM_FILE" "50 exit"
write_state 30
export STUB_IDLE_DIM=false
export STUB_GNOME_ACTIVE=true
_set_before="$(grep -c . "$SET_LOG" || true)"
rm -f "${STUB_SLEEP_RELEASE}.0.25" "${STUB_SLEEP_RELEASE}.1.0"
export STUB_SLEEP_MODE=gate
run_fn sample_brightness_once
: > "${STUB_SLEEP_RELEASE}.0.25"
: > "${STUB_SLEEP_RELEASE}.1.0"
wait 2> /dev/null || true
export STUB_SLEEP_MODE=fast
if [ "$(grep -c . "$SET_LOG" || true)" -gt "$_set_before" ]; then
    ok "IDIM-9f-unequal: blank enforcer guard wrote on the takeover tick"
else
    bad "IDIM-9f-unequal: blank enforcer guard wrote nothing"
fi
assert_file "IDIM-9f-unequal: STATE 30 cannot replace pre_dim 50" "$IDLE_DIM_FILE" "50 exit"
assert_file "IDIM-9f-unequal: STATE left at unequal 30" "$STATE_FILE" "30"
assert_file "IDIM-9f-unequal: blank enforcer forced LED to 0" "$FAKE_SYSFS" "0"

# IDIM-9f (no valid saved state).  Same blank takeover, but STATE_FILE is
# missing/invalid: the exit-pending record must be RETAINED frozen (the
# blank may never have saved, so pre_dim has no other copy).  Once a valid
# STATE_FILE appears, guard writes resume without deleting recovery.
reset_case
arm_idle_dim
printf '5\n' > "$RESTORE_GEN_FILE"
printf '50\n' > "$RAW_FILE"
printf '50\n' > "$FAKE_SYSFS"
printf '50\n' > "$PCT_FILE"
run_fn sample_brightness_once
printf '30\n' > "$RAW_FILE"
printf '30\n' > "$FAKE_SYSFS"
printf '30\n' > "$PCT_FILE"
run_fn sample_brightness_once
export STUB_IDLETIME_MS=1000
run_fn sample_brightness_once
assert_file "IDIM-9f-no-state: exit pending before blank" "$IDLE_DIM_FILE" "50 exit"
export STUB_IDLE_DIM=false
export STUB_GNOME_ACTIVE=true
_set_before="$(grep -c . "$SET_LOG" || true)"
run_fn sample_brightness_once
wait 2> /dev/null || true
assert_eq "IDIM-9f-no-state: no guard write without saved state" "$_set_before" "$(grep -c . "$SET_LOG" || true)"
assert_file "IDIM-9f-no-state: LED preserved without saved state" "$FAKE_SYSFS" "30"
assert_file "IDIM-9f-no-state: exit pending retained frozen without saved state" "$IDLE_DIM_FILE" "50 exit"
assert_absent "IDIM-9f-no-state: retained tick records no last-user" "$LAST_USER_FILE"
_set_before="$(grep -c . "$SET_LOG" || true)"
printf 'garbage\n' > "$STATE_FILE"
run_fn sample_brightness_once
wait 2> /dev/null || true
assert_eq "IDIM-9f-no-state: invalid state prevents enforcer writes" "$_set_before" "$(grep -c . "$SET_LOG" || true)"
assert_file "IDIM-9f-no-state: exit pending retained with garbage STATE_FILE" "$IDLE_DIM_FILE" "50 exit"
write_state 50
rm -f "${STUB_SLEEP_RELEASE}.0.25" "${STUB_SLEEP_RELEASE}.1.0"
export STUB_SLEEP_MODE=gate
run_fn sample_brightness_once
: > "${STUB_SLEEP_RELEASE}.0.25"
: > "${STUB_SLEEP_RELEASE}.1.0"
wait 2> /dev/null || true
export STUB_SLEEP_MODE=fast
assert_file "IDIM-9f-no-state: valid state permits blank enforcement" "$FAKE_SYSFS" "0"
assert_file "IDIM-9f-no-state: valid STATE_FILE retains the recovery copy" "$IDLE_DIM_FILE" "50 exit"

# IDIM-9g. Restore generation PRESENT but invalid (garbage content here):
# the corrective write is skipped (no SET_LOG traffic, no sentinel), a
# warn-once is emitted and the dim state is retained for a later tick.
# (A genuinely ABSENT gen file is the fresh-login channel and must NOT
# skip -- see the fresh case below.)
reset_case
arm_idle_dim
printf '5\n' > "$RESTORE_GEN_FILE"
printf '50\n' > "$RAW_FILE"
printf '50\n' > "$FAKE_SYSFS"
printf '50\n' > "$PCT_FILE"
run_fn sample_brightness_once
printf 'garbage\n' > "$RESTORE_GEN_FILE"
_set_before="$(grep -c . "$SET_LOG" || true)"
run_fn sample_brightness_once
assert_eq "IDIM-9g: garbage gen skips the write" "$_set_before" "$(grep -c . "$SET_LOG" || true)"
assert_absent "IDIM-9g: no sentinel with a garbage gen" "$SELF_WRITE_SENTINEL_FILE"
assert_log_matches "IDIM-9g: garbage gen warns" "$DAEMON_ERR" 'restore generation unreadable'
assert_file "IDIM-9g: dim state retained" "$IDLE_DIM_FILE" "50 dim"
assert_absent "IDIM-9g: sampler stays frozen" "$LAST_USER_FILE"

# IDIM-9g (garbled variants): multi-line content, a directory and a
# DANGLING symlink at the gen path are all present-but-invalid and skip
# the write exactly like garbage.
for _genbad in multi dir dangling-symlink; do
    reset_case
    arm_idle_dim
    printf '5\n' > "$RESTORE_GEN_FILE"
    printf '50\n' > "$RAW_FILE"
    printf '50\n' > "$FAKE_SYSFS"
    printf '50\n' > "$PCT_FILE"
    run_fn sample_brightness_once
    rm -f "$RESTORE_GEN_FILE"
    case "$_genbad" in
        multi) printf '5\n6\n' > "$RESTORE_GEN_FILE" ;;
        dir) mkdir "$RESTORE_GEN_FILE" ;;
        dangling-symlink) ln -s "$TMP_DIR/no-such-gen-target" "$RESTORE_GEN_FILE" ;;
    esac
    _set_before="$(grep -c . "$SET_LOG" || true)"
    run_fn sample_brightness_once
    assert_eq "IDIM-9g: $_genbad gen skips the write" "$_set_before" "$(grep -c . "$SET_LOG" || true)"
    assert_absent "IDIM-9g: no sentinel with a $_genbad gen" "$SELF_WRITE_SENTINEL_FILE"
    assert_log_matches "IDIM-9g: $_genbad gen warns" "$DAEMON_ERR" 'restore generation unreadable'
    assert_file "IDIM-9g: dim state retained with $_genbad gen" "$IDLE_DIM_FILE" "50 dim"
    rm -rf "$RESTORE_GEN_FILE"
done
unset _genbad

# IDIM-9g (fresh login: gen file ABSENT).  reset_case removed the gen
# file and this case never plants one: dim correction succeeds with
# sentinel "30:0", and the undim exit also completes under the absent
# gen (no freeze) with sentinel "50:0".
reset_case
arm_idle_dim
assert_absent "IDIM-9g-fresh: gen file starts absent" "$RESTORE_GEN_FILE"
printf '50\n' > "$RAW_FILE"
printf '50\n' > "$FAKE_SYSFS"
printf '50\n' > "$PCT_FILE"
run_fn sample_brightness_once
assert_file "IDIM-9g-fresh: entry saves '50 dim'" "$IDLE_DIM_FILE" "50 dim"
run_fn sample_brightness_once
assert_eq "IDIM-9g-fresh: absent gen still corrects exactly once" "1" "$(grep -c 'Properties.Set' "$SET_LOG" || true)"
assert_file "IDIM-9g-fresh: fake sysfs corrected to 30" "$FAKE_SYSFS" "30"
assert_file "IDIM-9g-fresh: sentinel is '30:0'" "$SELF_WRITE_SENTINEL_FILE" "30:0"
assert_file "IDIM-9g-fresh: dim state retained" "$IDLE_DIM_FILE" "50 dim"
export STUB_IDLETIME_MS=1000
run_fn sample_brightness_once
assert_file "IDIM-9g-fresh: undim edge flips phase to exit" "$IDLE_DIM_FILE" "50 exit"
run_fn sample_brightness_once
assert_eq "IDIM-9g-fresh: absent-gen exit restores exactly once more" "2" "$(grep -c 'Properties.Set' "$SET_LOG" || true)"
assert_file "IDIM-9g-fresh: sentinel is '50:0'" "$SELF_WRITE_SENTINEL_FILE" "50:0"
assert_file "IDIM-9g-fresh: fake sysfs restored to 50" "$FAKE_SYSFS" "50"
assert_absent "IDIM-9g-fresh: absent-gen exit deletes the dim file (not frozen)" "$IDLE_DIM_FILE"
assert_file "IDIM-9g-fresh: sampling resumes after absent-gen exit" "$LAST_USER_FILE" "50"

# IDIM-9h. Garbled idle-brightness: correction is skipped with a
# warn-once, but the Stage 1 observer freeze is unaffected.
reset_case
arm_idle_dim
printf '5\n' > "$RESTORE_GEN_FILE"
printf '50\n' > "$RAW_FILE"
printf '50\n' > "$FAKE_SYSFS"
printf '50\n' > "$PCT_FILE"
run_fn sample_brightness_once
export STUB_IDLE_BRIGHTNESS="garbled"
_C640_ZERO_STREAK=1
_set_before="$(grep -c . "$SET_LOG" || true)"
run_fn sample_brightness_once
assert_eq "IDIM-9h: garbled idle-brightness skips the write" "$_set_before" "$(grep -c . "$SET_LOG" || true)"
assert_absent "IDIM-9h: no sentinel" "$SELF_WRITE_SENTINEL_FILE"
assert_log_matches "IDIM-9h: garbled idle-brightness warns" "$DAEMON_ERR" 'idle-brightness unreadable or out of range'
assert_file "IDIM-9h: dim state retained" "$IDLE_DIM_FILE" "50 dim"
assert_absent "IDIM-9h: observer still frozen (no last-user)" "$LAST_USER_FILE"
assert_eq "IDIM-9h: zero-streak stays reset while frozen" "0" "$_C640_ZERO_STREAK"

# IDIM-9i. Physical value unreadable (sysfs removed + get_brightness
# failing via FORCE_LEGACY + the ectool GET-fail stub, on top of the
# gsd/UPower failure flags): correction is skipped and the state
# retained; once the read path is back, the next tick corrects.
reset_case
arm_idle_dim
printf '5\n' > "$RESTORE_GEN_FILE"
printf '50\n' > "$RAW_FILE"
printf '50\n' > "$FAKE_SYSFS"
printf '50\n' > "$PCT_FILE"
run_fn sample_brightness_once
rm -f "$FAKE_SYSFS"
export C640_KBD_FORCE_LEGACY=1
export STUB_ECTOOL_GET_FAIL=1 STUB_GSD_FAIL=1 STUB_UPOWER_FAIL=1 STUB_ECTOOL_FAIL=1
_set_before="$(grep -c . "$SET_LOG" || true)"
run_fn sample_brightness_once
assert_eq "IDIM-9i: unreadable physical value skips the write" "$_set_before" "$(grep -c . "$SET_LOG" || true)"
assert_absent "IDIM-9i: no sentinel" "$SELF_WRITE_SENTINEL_FILE"
assert_log_matches "IDIM-9i: unreadable physical value warns" "$DAEMON_ERR" 'physical brightness unreadable'
assert_file "IDIM-9i: dim state retained" "$IDLE_DIM_FILE" "50 dim"
assert_absent "IDIM-9i: sampler stays frozen" "$LAST_USER_FILE"
printf '50\n' > "$FAKE_SYSFS"
printf '50\n' > "$RAW_FILE"
printf '50\n' > "$PCT_FILE"
export C640_KBD_FORCE_LEGACY=0
export STUB_ECTOOL_GET_FAIL=0 STUB_GSD_FAIL=0 STUB_UPOWER_FAIL=0 STUB_ECTOOL_FAIL=0
run_fn sample_brightness_once
assert_eq "IDIM-9i: next readable tick corrects exactly once" "1" "$(grep -c 'Properties.Set' "$SET_LOG" || true)"
assert_file "IDIM-9i: fake sysfs corrected to 30" "$FAKE_SYSFS" "30"
assert_file "IDIM-9i: sentinel is '30:5'" "$SELF_WRITE_SENTINEL_FILE" "30:5"
assert_file "IDIM-9i: dim state still retained" "$IDLE_DIM_FILE" "50 dim"

# IDIM-9j. Re-dim during pending exit: verdict returns to dim while
# phase=exit, so the phase flips back to dim on the ORIGINAL pre_dim
# and the normal in-dim correction applies on that same tick.  The live
# value is moved to 45 at the re-dim tick so the state-file assertion
# discriminates directly: a (wrong) re-capture would store "45 dim",
# the flip must keep "50 dim".  (Artificial idletime jump -- see the
# reachability note at the exit->dim flip in the daemon.)
reset_case
arm_idle_dim
printf '5\n' > "$RESTORE_GEN_FILE"
printf '50\n' > "$RAW_FILE"
printf '50\n' > "$FAKE_SYSFS"
printf '50\n' > "$PCT_FILE"
run_fn sample_brightness_once
printf '30\n' > "$RAW_FILE"
printf '30\n' > "$FAKE_SYSFS"
printf '30\n' > "$PCT_FILE"
run_fn sample_brightness_once
export STUB_IDLETIME_MS=1000
run_fn sample_brightness_once
assert_file "IDIM-9j: exit pending before re-dim" "$IDLE_DIM_FILE" "50 exit"
export STUB_IDLETIME_MS=151000
printf '45\n' > "$RAW_FILE"
printf '45\n' > "$FAKE_SYSFS"
printf '45\n' > "$PCT_FILE"
run_fn sample_brightness_once
assert_file "IDIM-9j: re-dim flips phase back to dim, pre_dim kept (not recaptured 45)" "$IDLE_DIM_FILE" "50 dim"
assert_log_matches "IDIM-9j: re-dim log line" "$DAEMON_ERR" 'idle-dim re-entered during exit pending:.*pre_dim=50.*phase=exit->dim'
assert_log_matches "IDIM-9j: same-tick correction targets 30 from live 45" "$DAEMON_ERR" 'idle-dim corrective: sysfs=45 target=30 pre_dim=50'
assert_eq "IDIM-9j: re-dim tick corrects the failed dim exactly once" "1" "$(grep -c 'Properties.Set' "$SET_LOG" || true)"
assert_file "IDIM-9j: sentinel is '30:5'" "$SELF_WRITE_SENTINEL_FILE" "30:5"
assert_absent "IDIM-9j: sampler stays frozen" "$LAST_USER_FILE"

# IDIM-9k. A ScreenSaver outage freezes the pending exit even when the
# idle-dim preference is false. Restoration resumes once evidence returns.
reset_case
arm_idle_dim
printf '5\n' > "$RESTORE_GEN_FILE"
printf '50\n' > "$RAW_FILE"
printf '50\n' > "$FAKE_SYSFS"
printf '50\n' > "$PCT_FILE"
run_fn sample_brightness_once
printf '30\n' > "$RAW_FILE"
printf '30\n' > "$FAKE_SYSFS"
printf '30\n' > "$PCT_FILE"
run_fn sample_brightness_once
export STUB_IDLETIME_MS=1000
run_fn sample_brightness_once
assert_file "IDIM-9k-internal-unknown: exit pending before unknown evidence" "$IDLE_DIM_FILE" "50 exit"
export STUB_IDLE_DIM=false
export STUB_GNOME_ACTIVE=fail
export STUB_FDO_ACTIVE=fail
_set_before="$(grep -c . "$SET_LOG" || true)"
run_fn sample_brightness_once
assert_eq "IDIM-9k-internal-unknown: unknown tick writes nothing" "$_set_before" "$(grep -c . "$SET_LOG" || true)"
assert_file "IDIM-9k-internal-unknown: exit pending retained under internal unknown" "$IDLE_DIM_FILE" "50 exit"
assert_absent "IDIM-9k-internal-unknown: unknown tick records no last-user" "$LAST_USER_FILE"
export STUB_GNOME_ACTIVE=false
export STUB_FDO_ACTIVE=false
run_fn sample_brightness_once
assert_eq "IDIM-9k-internal-unknown: resumed exit tick restores exactly once" "1" "$(grep -c 'Properties.Set' "$SET_LOG" || true)"
assert_file "IDIM-9k-internal-unknown: sentinel is '50:5'" "$SELF_WRITE_SENTINEL_FILE" "50:5"
assert_absent "IDIM-9k-internal-unknown: dim file deleted after restore" "$IDLE_DIM_FILE"
assert_file "IDIM-9k-internal-unknown: sampling records restored 50" "$LAST_USER_FILE" "50"

# IDIM-9l. Legacy Stage 1 bare-number state file: it reads as phase=dim,
# so a continuing-dim tick corrects against pre_dim=50 and
# compute_save_brightness still returns 50.
reset_case
arm_idle_dim
printf '5\n' > "$RESTORE_GEN_FILE"
printf '50\n' > "$IDLE_DIM_FILE"
printf '50\n' > "$RAW_FILE"
printf '50\n' > "$FAKE_SYSFS"
printf '50\n' > "$PCT_FILE"
run_fn sample_brightness_once
assert_eq "IDIM-9l: legacy bare file corrects like phase=dim" "1" "$(grep -c 'Properties.Set' "$SET_LOG" || true)"
assert_file "IDIM-9l: sentinel is '30:5'" "$SELF_WRITE_SENTINEL_FILE" "30:5"
assert_eq "IDIM-9l: compute_save_brightness reads legacy pre_dim" "50" "$(compute_save_brightness 2> /dev/null || true)"
assert_absent "IDIM-9l: sampler stays frozen" "$LAST_USER_FILE"

# IDIM-9m. Anchored parsers: idle-brightness accepts only a bare decimal
# or the int32-prefixed form within 0..100, and the dim record reader
# reports both fields (bare legacy file = phase dim).
reset_case
export STUB_IDLE_BRIGHTNESS="30"
assert_eq "IDIM-9m: bare idle-brightness parses" "30" "$(_idle_brightness_pct 2> /dev/null || true)"
export STUB_IDLE_BRIGHTNESS="int32 30"
assert_eq "IDIM-9m: int32 idle-brightness parses" "30" "$(_idle_brightness_pct 2> /dev/null || true)"
export STUB_IDLE_BRIGHTNESS="0"
assert_eq "IDIM-9m: idle-brightness 0 parses" "0" "$(_idle_brightness_pct 2> /dev/null || true)"
export STUB_IDLE_BRIGHTNESS="100"
assert_eq "IDIM-9m: idle-brightness 100 parses" "100" "$(_idle_brightness_pct 2> /dev/null || true)"
export STUB_IDLE_BRIGHTNESS="101"
assert_eq "IDIM-9m: idle-brightness 101 is rejected" "" "$(_idle_brightness_pct 2> /dev/null || true)"
export STUB_IDLE_BRIGHTNESS="garbled"
assert_eq "IDIM-9m: garbled idle-brightness is rejected" "" "$(_idle_brightness_pct 2> /dev/null || true)"
export STUB_IDLE_BRIGHTNESS="fail"
assert_eq "IDIM-9m: failed idle-brightness query is rejected" "" "$(_idle_brightness_pct 2> /dev/null || true)"
# Anchored-parser negatives: junk suffix, trailing junk after the int32
# form, the wrong type prefix (uint32), int32 out of range, an 11-digit
# value, and the empty reply (the stub passes an explicit empty value
# through since the ${...-30} change, so this is a real empty-reply test).
export STUB_IDLE_BRIGHTNESS="30junk"
assert_eq "IDIM-9m: idle-brightness 30junk is rejected" "" "$(_idle_brightness_pct 2> /dev/null || true)"
export STUB_IDLE_BRIGHTNESS="int32 30 x"
assert_eq "IDIM-9m: idle-brightness 'int32 30 x' is rejected" "" "$(_idle_brightness_pct 2> /dev/null || true)"
export STUB_IDLE_BRIGHTNESS="uint32 30"
assert_eq "IDIM-9m: idle-brightness 'uint32 30' is rejected" "" "$(_idle_brightness_pct 2> /dev/null || true)"
export STUB_IDLE_BRIGHTNESS="int32 101"
assert_eq "IDIM-9m: idle-brightness 'int32 101' is rejected" "" "$(_idle_brightness_pct 2> /dev/null || true)"
export STUB_IDLE_BRIGHTNESS="12345678901"
assert_eq "IDIM-9m: 11-digit idle-brightness is rejected" "" "$(_idle_brightness_pct 2> /dev/null || true)"
export STUB_IDLE_BRIGHTNESS=""
assert_eq "IDIM-9m: empty idle-brightness reply is rejected" "" "$(_idle_brightness_pct 2> /dev/null || true)"
export STUB_IDLE_BRIGHTNESS="30"
printf '50\n' > "$IDLE_DIM_FILE"
assert_eq "IDIM-9m: legacy file pre_dim reads 50" "50" "$(_read_idle_dim_pre_dim)"
assert_eq "IDIM-9m: legacy file phase reads dim" "dim" "$(_read_idle_dim_phase)"
printf '50 exit\n' > "$IDLE_DIM_FILE"
assert_eq "IDIM-9m: exit file phase reads exit" "exit" "$(_read_idle_dim_phase)"
assert_eq "IDIM-9m: exit file pre_dim still reads 50" "50" "$(_read_idle_dim_pre_dim)"
# Record-reader negatives: BOTH readers (_read_idle_dim_pre_dim and
# _read_idle_dim_phase) must return empty for every malformed file --
# unknown phase, extra field, double space, empty file, garbled pre_dim,
# a two-line file, and an over-long (11-digit) pre_dim even in an
# otherwise well-formed record.
printf '50 bogus\n' > "$IDLE_DIM_FILE"
assert_eq "IDIM-9m: '50 bogus' pre_dim reads empty" "" "$(_read_idle_dim_pre_dim)"
assert_eq "IDIM-9m: '50 bogus' phase reads empty" "" "$(_read_idle_dim_phase)"
printf '50 dim x\n' > "$IDLE_DIM_FILE"
assert_eq "IDIM-9m: '50 dim x' pre_dim reads empty" "" "$(_read_idle_dim_pre_dim)"
assert_eq "IDIM-9m: '50 dim x' phase reads empty" "" "$(_read_idle_dim_phase)"
printf '50  dim\n' > "$IDLE_DIM_FILE"
assert_eq "IDIM-9m: double-space record pre_dim reads empty" "" "$(_read_idle_dim_pre_dim)"
assert_eq "IDIM-9m: double-space record phase reads empty" "" "$(_read_idle_dim_phase)"
: > "$IDLE_DIM_FILE"
assert_eq "IDIM-9m: empty file pre_dim reads empty" "" "$(_read_idle_dim_pre_dim)"
assert_eq "IDIM-9m: empty file phase reads empty" "" "$(_read_idle_dim_phase)"
printf 'junk dim\n' > "$IDLE_DIM_FILE"
assert_eq "IDIM-9m: garbled pre_dim reads empty (pre_dim)" "" "$(_read_idle_dim_pre_dim)"
assert_eq "IDIM-9m: garbled pre_dim reads empty (phase)" "" "$(_read_idle_dim_phase)"
printf '50 dim\n50 dim\n' > "$IDLE_DIM_FILE"
assert_eq "IDIM-9m: two-line file pre_dim reads empty" "" "$(_read_idle_dim_pre_dim)"
assert_eq "IDIM-9m: two-line file phase reads empty" "" "$(_read_idle_dim_phase)"
printf '12345678901 dim\n' > "$IDLE_DIM_FILE"
assert_eq "IDIM-9m: 11-digit pre_dim record reads empty (pre_dim)" "" "$(_read_idle_dim_pre_dim)"
assert_eq "IDIM-9m: 11-digit pre_dim record reads empty (phase)" "" "$(_read_idle_dim_phase)"
printf '12345678901\n' > "$IDLE_DIM_FILE"
assert_eq "IDIM-9m: 11-digit bare pre_dim reads empty (pre_dim)" "" "$(_read_idle_dim_pre_dim)"
assert_eq "IDIM-9m: 11-digit bare pre_dim reads empty (phase)" "" "$(_read_idle_dim_phase)"

# IDIM-9n. Flip publish failure (dim->exit): an mv-noop injects a
# readback mismatch on the idle-dim destination.  The old record must
# SURVIVE (the gen-gate style invalidation would delete pre_dim), the
# tick stays frozen, and the next tick flips successfully.
reset_case
arm_idle_dim
printf '5\n' > "$RESTORE_GEN_FILE"
printf '50\n' > "$RAW_FILE"
printf '50\n' > "$FAKE_SYSFS"
printf '50\n' > "$PCT_FILE"
run_fn sample_brightness_once
printf '30\n' > "$RAW_FILE"
printf '30\n' > "$FAKE_SYSFS"
printf '30\n' > "$PCT_FILE"
run_fn sample_brightness_once
export STUB_IDLETIME_MS=1000
export STUB_GEN_MV_NOOP=1 STUB_GEN_MV_NOOP_DEST="$IDLE_DIM_FILE"
_set_before="$(grep -c . "$SET_LOG" || true)"
run_fn sample_brightness_once
assert_file "IDIM-9n: failed flip keeps the old '50 dim' record" "$IDLE_DIM_FILE" "50 dim"
assert_eq "IDIM-9n: failed flip tick writes no LED" "$_set_before" "$(grep -c . "$SET_LOG" || true)"
assert_absent "IDIM-9n: failed flip tick stays frozen (no last-user)" "$LAST_USER_FILE"
assert_log_matches "IDIM-9n: failed flip logs keep-on-mismatch readback" "$DAEMON_ERR" 'leaving rollback to caller'
assert_log_matches "IDIM-9n: failed flip logs exit-publish failure" "$DAEMON_ERR" 'phase=exit publish failed'
export STUB_GEN_MV_NOOP=0 STUB_GEN_MV_NOOP_DEST=""
run_fn sample_brightness_once
assert_file "IDIM-9n: next tick flips phase to exit" "$IDLE_DIM_FILE" "50 exit"
assert_absent "IDIM-9n: flip tick stays frozen (no last-user)" "$LAST_USER_FILE"

# IDIM-9n2. Flip publish failure (exit->dim, the symmetric direction):
# same mv-noop injection keeps the "50 exit" record, and the retry tick
# both flips and applies the in-dim correction on that tick.
reset_case
arm_idle_dim
printf '5\n' > "$RESTORE_GEN_FILE"
printf '50\n' > "$RAW_FILE"
printf '50\n' > "$FAKE_SYSFS"
printf '50\n' > "$PCT_FILE"
run_fn sample_brightness_once
printf '30\n' > "$RAW_FILE"
printf '30\n' > "$FAKE_SYSFS"
printf '30\n' > "$PCT_FILE"
run_fn sample_brightness_once
export STUB_IDLETIME_MS=1000
run_fn sample_brightness_once
assert_file "IDIM-9n2: exit pending before re-dim" "$IDLE_DIM_FILE" "50 exit"
export STUB_IDLETIME_MS=151000
printf '45\n' > "$RAW_FILE"
printf '45\n' > "$FAKE_SYSFS"
printf '45\n' > "$PCT_FILE"
export STUB_GEN_MV_NOOP=1 STUB_GEN_MV_NOOP_DEST="$IDLE_DIM_FILE"
_set_before="$(grep -c . "$SET_LOG" || true)"
run_fn sample_brightness_once
assert_file "IDIM-9n2: failed re-dim flip keeps the old '50 exit' record" "$IDLE_DIM_FILE" "50 exit"
assert_eq "IDIM-9n2: failed re-dim tick writes no LED" "$_set_before" "$(grep -c . "$SET_LOG" || true)"
assert_absent "IDIM-9n2: failed re-dim tick stays frozen (no last-user)" "$LAST_USER_FILE"
assert_log_matches "IDIM-9n2: failed re-dim flip logs keep-on-mismatch readback" "$DAEMON_ERR" 'leaving rollback to caller'
assert_log_matches "IDIM-9n2: failed re-dim flip logs re-entry publish failure" "$DAEMON_ERR" 'phase=dim publish failed'
export STUB_GEN_MV_NOOP=0 STUB_GEN_MV_NOOP_DEST=""
run_fn sample_brightness_once
assert_file "IDIM-9n2: retry flips back to dim on the original pre_dim" "$IDLE_DIM_FILE" "50 dim"
assert_eq "IDIM-9n2: retry tick corrects exactly once" "1" "$(grep -c 'Properties.Set' "$SET_LOG" || true)"
assert_file "IDIM-9n2: sentinel is '30:5'" "$SELF_WRITE_SENTINEL_FILE" "30:5"
assert_absent "IDIM-9n2: retry tick stays frozen (no last-user)" "$LAST_USER_FILE"

# IDIM-9o. Corrective target formula with max != 100.  The direct
# _idle_dim_target asserts pin the arithmetic; the full-chain assert
# then proves the value lands in fake sysfs.  Stub conversion limit:
# the gdbus stub models gsd-power as pct == raw (true only at max=100),
# so model a no-op gsd cache hit. This leaves the snapshot unchanged
# and permits the direct UPower repair to send raw 7200. An intervening
# physical change must now cancel the repair.
reset_case
arm_idle_dim
printf '5\n' > "$RESTORE_GEN_FILE"
assert_eq "IDIM-9o: target helper min(12000, 30% of 24000)" "7200" "$(_idle_dim_target 12000 30 24000)"
assert_eq "IDIM-9o: target helper min side pre_dim wins" "5000" "$(_idle_dim_target 5000 30 24000)"
assert_eq "IDIM-9o: target helper at max=100" "30" "$(_idle_dim_target 50 30 100)"
printf '12345678901\n' > "$FAKE_MAX"
assert_eq "IDIM-9o: get_max falls back to 100 for 11-digit max" "100" "$(get_max)"
printf 'junk\n' > "$FAKE_MAX"
assert_eq "IDIM-9o: get_max falls back to 100 for garbage max" "100" "$(get_max)"
printf '24000\n' > "$FAKE_MAX"
assert_eq "IDIM-9o: get_max passes a 5-digit max through" "24000" "$(get_max)"
printf '12000\n' > "$RAW_FILE"
printf '12000\n' > "$FAKE_SYSFS"
printf '50\n' > "$PCT_FILE"
run_fn sample_brightness_once
assert_file "IDIM-9o: entry saves '12000 dim'" "$IDLE_DIM_FILE" "12000 dim"
export STUB_GSD_NOOP=1
run_fn sample_brightness_once
assert_eq "IDIM-9o: exactly one Properties.Set" "1" "$(grep -c 'Properties.Set' "$SET_LOG" || true)"
assert_file "IDIM-9o: fake sysfs lands at target 7200" "$FAKE_SYSFS" "7200"
assert_file "IDIM-9o: UPower raw lands at 7200 via repair" "$RAW_FILE" "7200"
assert_log_matches "IDIM-9o: repair path logs forcing hardware via UPower" "$DAEMON_ERR" 'forcing hardware via UPower'
assert_file "IDIM-9o: sentinel is '7200:5'" "$SELF_WRITE_SENTINEL_FILE" "7200:5"
assert_file "IDIM-9o: dim state retained at original pre_dim" "$IDLE_DIM_FILE" "12000 dim"

# IDIM-9p. Seed with a pending exit: seed_last_user_from_current under
# nodim with a valid exit record skips the seed and keeps the file; the
# sampler then completes the exit normally.
reset_case
arm_idle_dim
printf '5\n' > "$RESTORE_GEN_FILE"
printf '50\n' > "$RAW_FILE"
printf '50\n' > "$FAKE_SYSFS"
printf '50\n' > "$PCT_FILE"
run_fn sample_brightness_once
printf '30\n' > "$RAW_FILE"
printf '30\n' > "$FAKE_SYSFS"
printf '30\n' > "$PCT_FILE"
run_fn sample_brightness_once
export STUB_IDLETIME_MS=1000
run_fn sample_brightness_once
assert_file "IDIM-9p: exit pending before seed" "$IDLE_DIM_FILE" "50 exit"
printf '3\n' > "$LAST_USER_FILE"
run_fn seed_last_user_from_current
assert_file "IDIM-9p: seed keeps the exit-pending record" "$IDLE_DIM_FILE" "50 exit"
assert_file "IDIM-9p: seed leaves last-user unchanged" "$LAST_USER_FILE" "3"
assert_absent "IDIM-9p: seed writes no last-user meta" "$LAST_USER_META_FILE"
run_fn sample_brightness_once
assert_eq "IDIM-9p: sampler completes the exit with one restore write" "1" "$(grep -c 'Properties.Set' "$SET_LOG" || true)"
assert_absent "IDIM-9p: sampler deletes the dim file after exit" "$IDLE_DIM_FILE"
assert_file "IDIM-9p: sampler records restored 50 after seed-skip" "$LAST_USER_FILE" "50"

# IDIM-9q. Preserve manual changes during pending exit.
reset_case
arm_idle_dim
printf '5\n' > "$RESTORE_GEN_FILE"
printf '50\n' > "$RAW_FILE"
printf '50\n' > "$FAKE_SYSFS"
printf '50\n' > "$PCT_FILE"
run_fn sample_brightness_once
printf '30\n' > "$RAW_FILE"
printf '30\n' > "$FAKE_SYSFS"
printf '30\n' > "$PCT_FILE"
run_fn sample_brightness_once
export STUB_IDLETIME_MS=1000
run_fn sample_brightness_once
assert_file "IDIM-9q: exit pending before manual-value tick" "$IDLE_DIM_FILE" "50 exit"
printf '80\n' > "$RAW_FILE"
printf '80\n' > "$FAKE_SYSFS"
printf '80\n' > "$PCT_FILE"
_set_before="$(grep -c . "$SET_LOG" || true)"
run_fn sample_brightness_once
assert_eq "IDIM-9q: phys=80 >= pre_dim writes nothing" "$_set_before" "$(grep -c . "$SET_LOG" || true)"
assert_absent "IDIM-9q: no sentinel for the kept manual value" "$SELF_WRITE_SENTINEL_FILE"
assert_absent "IDIM-9q: dim file deleted after kept manual value" "$IDLE_DIM_FILE"
assert_file "IDIM-9q: manual value 80 is sampled as-is" "$LAST_USER_FILE" "80"

reset_case
arm_idle_dim
printf '5\n' > "$RESTORE_GEN_FILE"
printf '50\n' > "$RAW_FILE"
printf '50\n' > "$FAKE_SYSFS"
printf '50\n' > "$PCT_FILE"
run_fn sample_brightness_once
printf '30\n' > "$RAW_FILE"
printf '30\n' > "$FAKE_SYSFS"
printf '30\n' > "$PCT_FILE"
run_fn sample_brightness_once
export STUB_IDLETIME_MS=1000
run_fn sample_brightness_once
assert_file "IDIM-9q-lowering: exit pending before manual lowering" "$IDLE_DIM_FILE" "50 exit"
printf '40\n' > "$RAW_FILE"
printf '40\n' > "$FAKE_SYSFS"
printf '40\n' > "$PCT_FILE"
run_fn sample_brightness_once
assert_eq "IDIM-9q-lowering: no corrective write" "0" "$(grep -c . "$SET_LOG" || true)"
assert_absent "IDIM-9q-lowering: no sentinel" "$SELF_WRITE_SENTINEL_FILE"
assert_file "IDIM-9q-lowering: manual reduction preserved" "$FAKE_SYSFS" "40"
assert_absent "IDIM-9q-lowering: dim file retired" "$IDLE_DIM_FILE"
assert_file "IDIM-9q-lowering: sampling records 40" "$LAST_USER_FILE" "40"

# Direct helper cases capture the same witnesses as a sampler tick.
corrective_probe() {
    _capture_dim_evidence
    _dim_corrective_write 30 50 dim 50
}

# IDIM-9r. Lock-held re-verification: the corrective helper receives the
# decision snapshot (50); the fake sysfs then changes to 44 before the
# call, so the under-WRITE_LOCK sysfs re-read mismatches the snapshot
# and the write is abandoned -- no LED write, no sentinel.  A matching
# snapshot control then writes normally, proving the recheck is a
# comparison and not a blanket block.
reset_case
arm_idle_dim
printf '5\n' > "$RESTORE_GEN_FILE"
printf '50\n' > "$RAW_FILE"
printf '50\n' > "$FAKE_SYSFS"
printf '50\n' > "$PCT_FILE"
printf '44\n' > "$FAKE_SYSFS"
rc="$(run_fn_rc corrective_probe)"
assert_eq "IDIM-9r: snapshot mismatch abandons the write (rc=1)" "1" "$rc"
assert_eq "IDIM-9r: snapshot mismatch makes no SET_LOG traffic" "0" "$(grep -c . "$SET_LOG" || true)"
assert_absent "IDIM-9r: snapshot mismatch publishes no sentinel" "$SELF_WRITE_SENTINEL_FILE"
assert_file "IDIM-9r: fake sysfs untouched by abandoned write" "$FAKE_SYSFS" "44"
assert_log_matches "IDIM-9r: snapshot mismatch warns" "$DAEMON_ERR" 'changed under WRITE_LOCK'
printf '50\n' > "$FAKE_SYSFS"
rc="$(run_fn_rc corrective_probe)"
assert_eq "IDIM-9r: matching snapshot writes (rc=0, control)" "0" "$rc"
assert_file "IDIM-9r: control write lands fake sysfs at 30" "$FAKE_SYSFS" "30"
assert_file "IDIM-9r: control sentinel is '30:5'" "$SELF_WRITE_SENTINEL_FILE" "30:5"

# Stale UPower values cannot poison sampler or restart seed.
reset_case
printf '50\n' > "$FAKE_SYSFS"
printf '30\n' > "$RAW_FILE"
printf '30\n' > "$PCT_FILE"
run_fn sample_brightness_once
assert_file "IDIM-physical-sampler: records sysfs over stale UPower" "$LAST_USER_FILE" "50"
rm -f "$LAST_USER_FILE"
run_fn seed_last_user_from_current
assert_file "IDIM-physical-seed: records sysfs over stale UPower" "$LAST_USER_FILE" "50"

# A late blank or unhealthy coordination cancels a corrective write.
reset_case
arm_idle_dim
printf '5\n' > "$RESTORE_GEN_FILE"
printf '50\n' > "$FAKE_SYSFS"
export STUB_GNOME_ACTIVE=true STUB_FDO_ACTIVE=true
rc="$(run_fn_rc corrective_probe)"
assert_eq "IDIM-late-blank: corrective skipped" "1" "$rc"
assert_file "IDIM-late-blank: LED preserved" "$FAKE_SYSFS" "50"
export STUB_GNOME_ACTIVE=false STUB_FDO_ACTIVE=false
: > "$UNHEALTHY_MARKER"
rc="$(run_fn_rc corrective_probe)"
assert_eq "IDIM-unhealthy: corrective skipped" "1" "$rc"
assert_file "IDIM-unhealthy: LED preserved" "$FAKE_SYSFS" "50"
rm -f "$UNHEALTHY_MARKER"
printf '5\n\n' > "$RESTORE_GEN_FILE"
rc="$(run_fn_rc corrective_probe)"
assert_eq "IDIM-gen-trailing: corrective skipped" "1" "$rc"
assert_file "IDIM-gen-trailing: LED preserved" "$FAKE_SYSFS" "50"
printf '5\0\n' > "$RESTORE_GEN_FILE"
rc="$(run_fn_rc corrective_probe)"
assert_eq "IDIM-gen-nul: corrective skipped" "1" "$rc"
assert_eq "IDIM-revalidation: no writes" "0" "$(grep -c . "$SET_LOG" || true)"

# IDIM-9s. Exit corrective write failure retains the pending record:
# the failing tick (nocache gsd/UPower legs + read-only fake sysfs +
# failing ectool, so every set_brightness leg fails) keeps "50 exit"
# frozen, and the recovery tick completes with exactly one write.
reset_case
arm_idle_dim
printf '5\n' > "$RESTORE_GEN_FILE"
printf '50\n' > "$RAW_FILE"
printf '50\n' > "$FAKE_SYSFS"
printf '50\n' > "$PCT_FILE"
run_fn sample_brightness_once
printf '30\n' > "$RAW_FILE"
printf '30\n' > "$FAKE_SYSFS"
printf '30\n' > "$PCT_FILE"
run_fn sample_brightness_once
export STUB_IDLETIME_MS=1000
run_fn sample_brightness_once
assert_file "IDIM-9s: exit pending before failing tick" "$IDLE_DIM_FILE" "50 exit"
chmod 444 "$FAKE_SYSFS"
export STUB_GSD_NOOP=1 STUB_UPOWER_NOOP=1 STUB_ECTOOL_FAIL=1
run_fn sample_brightness_once
assert_file "IDIM-9s: failed corrective retains '50 exit'" "$IDLE_DIM_FILE" "50 exit"
assert_absent "IDIM-9s: failed corrective tick records no last-user" "$LAST_USER_FILE"
assert_file "IDIM-9s: fake sysfs still at dimmed 30 after failure" "$FAKE_SYSFS" "30"
assert_log_matches "IDIM-9s: failed corrective write warns" "$DAEMON_ERR" 'idle-dim corrective write of 50 failed'
chmod 644 "$FAKE_SYSFS"
export STUB_GSD_NOOP=0 STUB_UPOWER_NOOP=0 STUB_ECTOOL_FAIL=0
_set_before="$(grep -c 'Properties.Set' "$SET_LOG" || true)"
run_fn sample_brightness_once
assert_eq "IDIM-9s: recovery tick makes exactly one Properties.Set" "$((_set_before + 1))" "$(grep -c 'Properties.Set' "$SET_LOG" || true)"
assert_file "IDIM-9s: sentinel is '50:5'" "$SELF_WRITE_SENTINEL_FILE" "50:5"
assert_file "IDIM-9s: fake sysfs restored to 50" "$FAKE_SYSFS" "50"
assert_absent "IDIM-9s: dim file deleted after recovery" "$IDLE_DIM_FILE"
assert_file "IDIM-9s: sampling records restored 50" "$LAST_USER_FILE" "50"

# IDIM-DEFAULT (stage 5b). The daemon default for C640_KBD_ENABLE_IDLE_DIM is
# now 1: a child process started with the variable unset must report
# "Idle dim enabled: 1" from --check. env -u keeps the harness's explicit
# C640_KBD_ENABLE_IDLE_DIM=0 export (setup/reset_case) from leaking in.
reset_case
cli_rc=0
cli_out="$(
    env -u C640_KBD_ENABLE_IDLE_DIM \
        XDG_RUNTIME_DIR="$D_STATE_DIR" \
        C640_KBD_SYSFS_BRIGHTNESS="$FAKE_SYSFS" \
        C640_KBD_SYSFS_MAX="$FAKE_MAX" \
        C640_KBD_FORCE_LEGACY=0 \
        STUB_GDBUS_LOG="$GDBUS_LOG" STUB_SET_LOG="$SET_LOG" \
        STUB_ECTOOL_LOG="$TMP_DIR/ectool.log" STUB_FLOCK_DIR="$FLOCK_DIR" \
        STUB_RAW_FILE="$RAW_FILE" STUB_PCT_FILE="$PCT_FILE" \
        STUB_SYSFS_FILE='' \
        STUB_KBD_RAW=42 STUB_GNOME_ACTIVE=false STUB_FDO_ACTIVE=false \
        "$DAEMON" --check 2> "$DAEMON_ERR"
)" || cli_rc=$?
assert_eq "IDIM-DEFAULT (stage 5b): --check exits 0 with the variable unset" "0" "$cli_rc"
case "$cli_out" in
    *"Idle dim enabled: 1 "*)
        ok "IDIM-DEFAULT (stage 5b): idle-dim defaults on when C640_KBD_ENABLE_IDLE_DIM is unset"
        ;;
    *)
        bad "IDIM-DEFAULT (stage 5b): --check did not report 'Idle dim enabled: 1' (stdout: $cli_out; stderr: $(cat "$DAEMON_ERR"))"
        ;;
esac

# --- Stage 3: handoff convergence, unknown TTL, restore-side dim predicate --
# Adopt-side helpers (pointer mode, as the root hook publishes it).
s3_setup_pointer_handoff() {
    write_handoff_suspend "$1"
    write_handoff_resume_committed "$1"
    arm_pointer "$C640_TEST_TOKEN"
}

# S3-A1. Adopt convergence: idle-dim enabled, dim record "50 dim", a
# committed handoff of 30 must converge to pre_dim 50 at adopt time.  The
# suspend file is consumed, the adopted marker keeps the ORIGINAL token,
# the dim file is deliberately left for the sampler's exit-pending flow,
# and the following handle_resume writes the converged 50.
reset_case
export C640_KBD_ENABLE_IDLE_DIM=1
printf '50 dim\n' > "$IDLE_DIM_FILE"
write_state 50
s3_setup_pointer_handoff 30
rc="$(run_fn_rc adopt_suspend_handoff)"
assert_eq "S3-A1: adopt rc done" "0" "$rc"
assert_file "S3-A1: STATE converged to idle-dim pre_dim 50" "$STATE_FILE" "50"
assert_absent "S3-A1: token suspend consumed" "$HANDOFF_DIR/$C640_TEST_TOKEN.suspend"
assert_file "S3-A1: adopted marker keeps original token" "$ADOPTED_CYCLE_FILE" "$C640_TEST_TOKEN"
assert_file "S3-A1: dim file not deleted by adopt" "$IDLE_DIM_FILE" "50 dim"
assert_log_matches "S3-A1: adjustment is logged" "$DAEMON_ERR" 'suspend handoff 30 adjusted to idle-dim pre_dim 50'
run_fn handle_resume
assert_file "S3-A1: handle_resume writes converged RAW 50" "$RAW_FILE" "50"

# S3-A1 (STATE missing subcase): the same convergence creates STATE 50.
reset_case
export C640_KBD_ENABLE_IDLE_DIM=1
printf '50 dim\n' > "$IDLE_DIM_FILE"
s3_setup_pointer_handoff 30
run_fn adopt_suspend_handoff
assert_file "S3-A1-missing-state: STATE created at pre_dim 50" "$STATE_FILE" "50"
assert_absent "S3-A1-missing-state: token suspend consumed" "$HANDOFF_DIR/$C640_TEST_TOKEN.suspend"
assert_file "S3-A1-missing-state: adopted marker keeps original token" "$ADOPTED_CYCLE_FILE" "$C640_TEST_TOKEN"

# S3-A2. Same dim record and handoff with idle-dim DISABLED: no convergence,
# the handoff value 30 wins over the pre-existing STATE 50.
reset_case
printf '50 dim\n' > "$IDLE_DIM_FILE"
write_state 50
s3_setup_pointer_handoff 30
run_fn adopt_suspend_handoff
assert_file "S3-A2: disabled flag keeps handoff STATE 30" "$STATE_FILE" "30"
if grep -q 'adjusted to idle-dim pre_dim' "$DAEMON_ERR"; then
    bad "S3-A2: disabled flag must not log an adjustment (stderr: $(/bin/cat "$DAEMON_ERR"))"
else
    ok "S3-A2: disabled flag logs no adjustment"
fi

# S3-A3. A corrupt dim record (multi-line / 11-digit pre_dim / symlink) reads
# as NO record through the strict reader, so the handoff 30 is adopted as-is.
for _s3_bad in multi long symlink; do
    reset_case
    export C640_KBD_ENABLE_IDLE_DIM=1
    case "$_s3_bad" in
        multi) printf '50 dim\n50 dim\n' > "$IDLE_DIM_FILE" ;;
        long) printf '12345678901 dim\n' > "$IDLE_DIM_FILE" ;;
        symlink)
            printf '50 dim\n' > "$TMP_DIR/idle-dim-target"
            ln -s "$TMP_DIR/idle-dim-target" "$IDLE_DIM_FILE"
            ;;
    esac
    write_state 50
    s3_setup_pointer_handoff 30
    run_fn adopt_suspend_handoff
    assert_file "S3-A3-$_s3_bad: corrupt dim record keeps handoff STATE 30" "$STATE_FILE" "30"
    assert_absent "S3-A3-$_s3_bad: token suspend consumed" "$HANDOFF_DIR/$C640_TEST_TOKEN.suspend"
done
unset _s3_bad

# S3-A4. A handoff ABOVE pre_dim is treated as a manual brighten and kept.
reset_case
export C640_KBD_ENABLE_IDLE_DIM=1
printf '50 dim\n' > "$IDLE_DIM_FILE"
write_state 50
s3_setup_pointer_handoff 80
run_fn adopt_suspend_handoff
assert_file "S3-A4: handoff 80 above pre_dim 50 is kept" "$STATE_FILE" "80"
if grep -q 'adjusted to idle-dim pre_dim' "$DAEMON_ERR"; then
    bad "S3-A4: above-pre_dim handoff must not be adjusted (stderr: $(/bin/cat "$DAEMON_ERR"))"
else
    ok "S3-A4: above-pre_dim handoff logs no adjustment"
fi

# S3-A5. An EQUAL handoff does not trigger convergence (STATE is still
# adopted, but no adjustment is logged).
reset_case
export C640_KBD_ENABLE_IDLE_DIM=1
printf '50 dim\n' > "$IDLE_DIM_FILE"
s3_setup_pointer_handoff 50
run_fn adopt_suspend_handoff
assert_file "S3-A5: equal handoff adopts STATE 50" "$STATE_FILE" "50"
if grep -q 'adjusted to idle-dim pre_dim' "$DAEMON_ERR"; then
    bad "S3-A5: equal handoff must not log an adjustment (stderr: $(/bin/cat "$DAEMON_ERR"))"
else
    ok "S3-A5: equal handoff logs no adjustment"
fi

# S3-A5 (phase=exit and legacy bare record): both accepted record forms
# converge to pre_dim 50.
reset_case
export C640_KBD_ENABLE_IDLE_DIM=1
printf '50 exit\n' > "$IDLE_DIM_FILE"
write_state 8
s3_setup_pointer_handoff 30
run_fn adopt_suspend_handoff
assert_file "S3-A5-exit: exit-phase record converges STATE to 50" "$STATE_FILE" "50"
assert_log_matches "S3-A5-exit: adjustment is logged" "$DAEMON_ERR" 'suspend handoff 30 adjusted to idle-dim pre_dim 50'
reset_case
export C640_KBD_ENABLE_IDLE_DIM=1
printf '50\n' > "$IDLE_DIM_FILE"
write_state 8
s3_setup_pointer_handoff 30
run_fn adopt_suspend_handoff
assert_file "S3-A5-legacy: bare legacy record converges STATE to 50" "$STATE_FILE" "50"
assert_log_matches "S3-A5-legacy: adjustment is logged" "$DAEMON_ERR" 'suspend handoff 30 adjusted to idle-dim pre_dim 50'

# S3-A6. PENDING present: adoption defers (rc=2) before any convergence;
# STATE, the handoff and the (absent) adopted marker are all untouched.
reset_case
export C640_KBD_ENABLE_IDLE_DIM=1
printf '50 dim\n' > "$IDLE_DIM_FILE"
write_state 50
s3_setup_pointer_handoff 30
printf '99\n' > "$RESTORE_PENDING_FILE"
rc="$(run_fn_rc adopt_suspend_handoff)"
assert_eq "S3-A6: PENDING defers adoption (rc=RC_DEFER)" "2" "$rc"
assert_file "S3-A6: STATE unchanged while PENDING" "$STATE_FILE" "50"
assert_present "S3-A6: token suspend retained while PENDING" "$HANDOFF_DIR/$C640_TEST_TOKEN.suspend"
assert_absent "S3-A6: no adopted marker while PENDING" "$ADOPTED_CYCLE_FILE"

# S3-A7 (integration). Adopt + resume writes 50 once; the sampler then
# drives the still-present dim record through nodim: tick 1 flips
# dim->exit with no write, tick 2 finds phys == pre_dim, writes nothing
# more, deletes the dim file and records last-user 50.
reset_case
arm_idle_dim
printf '50 dim\n' > "$IDLE_DIM_FILE"
write_state 50
s3_setup_pointer_handoff 30
run_fn adopt_suspend_handoff
run_fn handle_resume
assert_file "S3-A7: resume wrote RAW 50" "$RAW_FILE" "50"
export STUB_IDLETIME_MS=1000
_set_before="$(grep -c 'Properties.Set' "$SET_LOG" || true)"
run_fn sample_brightness_once
assert_file "S3-A7: first nodim tick flips phase to exit" "$IDLE_DIM_FILE" "50 exit"
assert_eq "S3-A7: flip tick makes no second write" "$_set_before" "$(grep -c 'Properties.Set' "$SET_LOG" || true)"
assert_absent "S3-A7: flip tick stays frozen (no last-user)" "$LAST_USER_FILE"
run_fn sample_brightness_once
assert_eq "S3-A7: phys==pre_dim tick makes no second write" "$_set_before" "$(grep -c 'Properties.Set' "$SET_LOG" || true)"
assert_absent "S3-A7: exit completion deletes the dim file" "$IDLE_DIM_FILE"
assert_file "S3-A7: sampling records restored 50" "$LAST_USER_FILE" "50"

# S3-TTL helpers: enter a real dim round at pre_dim 50 (caller arms first).
s3_enter_dim_50() {
    printf '50\n' > "$RAW_FILE"
    printf '50\n' > "$FAKE_SYSFS"
    printf '50\n' > "$PCT_FILE"
    run_fn sample_brightness_once
}

# S3-TTL (a-c). TTL=3 with GetIdletime failing (unknown verdict): ticks 1-2
# stay frozen with the file retained, tick 3 deletes the file + logs and
# still freezes that tick, and the NEXT unknown tick (no file) falls
# through to sampling -- after which compute_save no longer returns the
# stale pre_dim.
reset_case
arm_idle_dim
export C640_KBD_IDLE_DIM_UNKNOWN_TTL_TICKS=3
s3_enter_dim_50
assert_file "S3-TTL: dim entered at 50" "$IDLE_DIM_FILE" "50 dim"
assert_eq "S3-TTL: unknown counter starts at 0" "0" "$_C640_IDLE_DIM_UNKNOWN_TICKS"
export STUB_IDLETIME_MS=fail
printf '30\n' > "$RAW_FILE"
printf '30\n' > "$FAKE_SYSFS"
printf '30\n' > "$PCT_FILE"
run_fn sample_brightness_once
assert_eq "S3-TTL-a: unknown tick 1 counts 1" "1" "$_C640_IDLE_DIM_UNKNOWN_TICKS"
assert_file "S3-TTL-a: unknown tick 1 retains dim file" "$IDLE_DIM_FILE" "50 dim"
assert_absent "S3-TTL-a: unknown tick 1 records no last-user" "$LAST_USER_FILE"
run_fn sample_brightness_once
assert_eq "S3-TTL-a: unknown tick 2 counts 2" "2" "$_C640_IDLE_DIM_UNKNOWN_TICKS"
assert_file "S3-TTL-a: unknown tick 2 retains dim file" "$IDLE_DIM_FILE" "50 dim"
assert_absent "S3-TTL-a: unknown tick 2 records no last-user" "$LAST_USER_FILE"
run_fn sample_brightness_once
assert_eq "S3-TTL-b: unknown tick 3 (TTL) resets the counter" "0" "$_C640_IDLE_DIM_UNKNOWN_TICKS"
assert_absent "S3-TTL-b: unknown tick 3 deletes the dim file" "$IDLE_DIM_FILE"
assert_log_matches "S3-TTL-b: tick 3 logs TTL expiry with ticks/pre_dim/phase" "$DAEMON_ERR" 'idle-dim unknown TTL exhausted: ticks=3 ttl=3 pre_dim=50 phase=dim'
assert_absent "S3-TTL-b: expiry tick itself still records no last-user" "$LAST_USER_FILE"
printf '33\n' > "$RAW_FILE"
printf '33\n' > "$FAKE_SYSFS"
printf '33\n' > "$PCT_FILE"
run_fn sample_brightness_once
assert_eq "S3-TTL-c: post-expiry unknown tick keeps counter at 0" "0" "$_C640_IDLE_DIM_UNKNOWN_TICKS"
assert_file "S3-TTL-c: post-expiry unknown tick resumes sampling live 33" "$LAST_USER_FILE" "33"
assert_eq "S3-TTL-c: compute_save no longer returns stale pre_dim" "33" "$(compute_save_brightness 2> /dev/null || true)"

# S3-TTL (d). A dim verdict before the deadline resets the streak: after
# returning to unknown, a FULL new streak of 3 ticks is required to expire.
reset_case
arm_idle_dim
export C640_KBD_IDLE_DIM_UNKNOWN_TTL_TICKS=3
s3_enter_dim_50
export STUB_IDLETIME_MS=fail
printf '30\n' > "$RAW_FILE"
printf '30\n' > "$FAKE_SYSFS"
printf '30\n' > "$PCT_FILE"
run_fn sample_brightness_once
run_fn sample_brightness_once
assert_eq "S3-TTL-d: two unknown ticks count 2 before the reset" "2" "$_C640_IDLE_DIM_UNKNOWN_TICKS"
export STUB_IDLETIME_MS=151000
run_fn sample_brightness_once
assert_eq "S3-TTL-d: a dim verdict resets the unknown counter" "0" "$_C640_IDLE_DIM_UNKNOWN_TICKS"
assert_file "S3-TTL-d: dim verdict retains the dim file" "$IDLE_DIM_FILE" "50 dim"
export STUB_IDLETIME_MS=fail
run_fn sample_brightness_once
assert_eq "S3-TTL-d: renewed unknown tick 1 counts 1" "1" "$_C640_IDLE_DIM_UNKNOWN_TICKS"
run_fn sample_brightness_once
assert_eq "S3-TTL-d: renewed unknown tick 2 counts 2" "2" "$_C640_IDLE_DIM_UNKNOWN_TICKS"
assert_file "S3-TTL-d: renewed tick 2 still retains dim file (full streak required)" "$IDLE_DIM_FILE" "50 dim"
run_fn sample_brightness_once
assert_absent "S3-TTL-d: renewed tick 3 expires and deletes the dim file" "$IDLE_DIM_FILE"

# S3-TTL (e). An exit-phase record expires under unknown the same way.
reset_case
arm_idle_dim
export C640_KBD_IDLE_DIM_UNKNOWN_TTL_TICKS=3
s3_enter_dim_50
printf '30\n' > "$RAW_FILE"
printf '30\n' > "$FAKE_SYSFS"
printf '30\n' > "$PCT_FILE"
run_fn sample_brightness_once
export STUB_IDLETIME_MS=1000
run_fn sample_brightness_once
assert_file "S3-TTL-e: exit pending before unknown streak" "$IDLE_DIM_FILE" "50 exit"
export STUB_IDLETIME_MS=fail
run_fn sample_brightness_once
run_fn sample_brightness_once
assert_eq "S3-TTL-e: exit-phase unknown tick 2 counts 2" "2" "$_C640_IDLE_DIM_UNKNOWN_TICKS"
assert_file "S3-TTL-e: exit-phase record retained at tick 2" "$IDLE_DIM_FILE" "50 exit"
run_fn sample_brightness_once
assert_absent "S3-TTL-e: exit-phase record deleted at tick 3" "$IDLE_DIM_FILE"
assert_log_matches "S3-TTL-e: expiry log carries phase=exit" "$DAEMON_ERR" 'pre_dim=50 phase=exit'
assert_absent "S3-TTL-e: expiry ticks record no last-user" "$LAST_USER_FILE"

# S3-TTL (f). Opting out clears stale recovery independently of TTL.
reset_case
arm_idle_dim
export C640_KBD_ENABLE_IDLE_DIM=0
export C640_KBD_IDLE_DIM_UNKNOWN_TTL_TICKS=3
printf '50 dim\n' > "$IDLE_DIM_FILE"
export STUB_IDLETIME_MS=fail
printf '50\n' > "$RAW_FILE"
printf '50\n' > "$FAKE_SYSFS"
printf '50\n' > "$PCT_FILE"
run_fn sample_brightness_once
run_fn sample_brightness_once
run_fn sample_brightness_once
run_fn sample_brightness_once
assert_eq "S3-TTL-f: disabled ticks never count" "0" "$_C640_IDLE_DIM_UNKNOWN_TICKS"
assert_absent "S3-TTL-f: opt-out removes stale dim file" "$IDLE_DIM_FILE"

# S3-TTL (g). Negative control: age alone never expires the freeze -- an
# ancient mtime plus a single unknown tick still retains the record
# (the TTL counts consecutive ticks, not wall-clock age).
reset_case
arm_idle_dim
export C640_KBD_IDLE_DIM_UNKNOWN_TTL_TICKS=3
s3_enter_dim_50
touch -t 200001010000 "$IDLE_DIM_FILE"
export STUB_IDLETIME_MS=fail
printf '30\n' > "$RAW_FILE"
printf '30\n' > "$FAKE_SYSFS"
printf '30\n' > "$PCT_FILE"
run_fn sample_brightness_once
assert_eq "S3-TTL-g: one unknown tick counts 1 despite ancient mtime" "1" "$_C640_IDLE_DIM_UNKNOWN_TICKS"
assert_file "S3-TTL-g: ancient mtime alone retains the dim file" "$IDLE_DIM_FILE" "50 dim"
assert_absent "S3-TTL-g: that tick records no last-user" "$LAST_USER_FILE"

# S3-TTL (sanitize). Garbage / <1 / >10-digit TTL values fall back to 120 at
# use time, so they neither crash the tick nor expire it immediately.
reset_case
arm_idle_dim
export C640_KBD_IDLE_DIM_UNKNOWN_TTL_TICKS=3
s3_enter_dim_50
export STUB_IDLETIME_MS=fail
printf '30\n' > "$RAW_FILE"
printf '30\n' > "$FAKE_SYSFS"
printf '30\n' > "$PCT_FILE"
export C640_KBD_IDLE_DIM_UNKNOWN_TTL_TICKS=garbage
run_fn sample_brightness_once
assert_file "S3-TTL-sanitize: garbage TTL does not expire tick 1" "$IDLE_DIM_FILE" "50 dim"
export C640_KBD_IDLE_DIM_UNKNOWN_TTL_TICKS=0
run_fn sample_brightness_once
assert_file "S3-TTL-sanitize: TTL 0 falls back instead of expiring tick 2" "$IDLE_DIM_FILE" "50 dim"
assert_eq "S3-TTL-sanitize: ticks keep counting under sanitized TTLs" "2" "$_C640_IDLE_DIM_UNKNOWN_TICKS"

# Wrap-alias subcase (fresh round, so tick 1 is the discriminating tick):
# 2^64+1 is >10 digits; without the length guard bash arithmetic wraps it to
# 1 and the very first tick would expire. A merely large 11-digit TTL cannot
# distinguish that -- it would not expire on tick 1 either way. Retention
# after tick 1 (counter=1, no expiry log) is therefore the evidence that the
# >10-digit fallback to 120 was taken, not a direct observation of the value.
reset_case
arm_idle_dim
export C640_KBD_IDLE_DIM_UNKNOWN_TTL_TICKS=3
s3_enter_dim_50
export STUB_IDLETIME_MS=fail
printf '30\n' > "$RAW_FILE"
printf '30\n' > "$FAKE_SYSFS"
printf '30\n' > "$PCT_FILE"
export C640_KBD_IDLE_DIM_UNKNOWN_TTL_TICKS=18446744073709551617
run_fn sample_brightness_once
assert_eq "S3-TTL-sanitize: wrap-alias TTL does not expire tick 1 (counter=1)" "1" "$_C640_IDLE_DIM_UNKNOWN_TICKS"
assert_file "S3-TTL-sanitize: wrap-alias TTL retains dim file on tick 1" "$IDLE_DIM_FILE" "50 dim"
assert_eq "S3-TTL-sanitize: wrap-alias TTL emits no expiry log on tick 1" "0" "$(grep -c 'idle-dim unknown TTL exhausted' "$DAEMON_ERR" || true)"

# S3-TTL (rm failure). A directory at the dim path makes `rm -f` fail: the
# counter stays >= TTL (never reset), every tick stays frozen, and the
# removal is retried on the next tick. The expiry log_warn fires only on a
# successful removal, so failure ticks emit no "TTL exhausted" line; the
# rm-failure warn is warn-once, so tick 4 must not repeat tick 3's line
# (run_fn truncates DAEMON_ERR each tick, so each tick's count is asserted
# on its own log).
reset_case
arm_idle_dim
export C640_KBD_IDLE_DIM_UNKNOWN_TTL_TICKS=3
mkdir "$IDLE_DIM_FILE"
export STUB_IDLETIME_MS=fail
printf '30\n' > "$RAW_FILE"
printf '30\n' > "$FAKE_SYSFS"
printf '30\n' > "$PCT_FILE"
run_fn sample_brightness_once
run_fn sample_brightness_once
run_fn sample_brightness_once
assert_eq "S3-TTL-rmfail: failed removal keeps counter at TTL (not reset)" "3" "$_C640_IDLE_DIM_UNKNOWN_TICKS"
assert_present "S3-TTL-rmfail: dim path still present after failed removal" "$IDLE_DIM_FILE"
assert_eq "S3-TTL-rmfail: failed expiry tick warns once about the failed removal" "1" "$(grep -c 'idle-dim unknown TTL reached but' "$DAEMON_ERR" || true)"
assert_eq "S3-TTL-rmfail: failed expiry tick emits no TTL-exhausted log" "0" "$(grep -c 'idle-dim unknown TTL exhausted' "$DAEMON_ERR" || true)"
run_fn sample_brightness_once
assert_eq "S3-TTL-rmfail: next tick retries with counter above TTL" "4" "$_C640_IDLE_DIM_UNKNOWN_TICKS"
assert_eq "S3-TTL-rmfail: next failure tick does not repeat the rm-failure warn" "0" "$(grep -c 'idle-dim unknown TTL reached but' "$DAEMON_ERR" || true)"
assert_eq "S3-TTL-rmfail: next failure tick still emits no TTL-exhausted log" "0" "$(grep -c 'idle-dim unknown TTL exhausted' "$DAEMON_ERR" || true)"
assert_absent "S3-TTL-rmfail: failed-removal ticks record no last-user" "$LAST_USER_FILE"
rmdir "$IDLE_DIM_FILE"

# S3-RG helpers: retry premise (gen 5, STATE 50, LED desynced at 10) and the
# guard premise (a real restore establishes gen 1, then the LED desyncs
# while gsd still wants 50 -- a premise that WOULD re-set without the
# dim predicate).
s3_arm_retry() {
    arm_idle_dim
    printf '50 dim\n' > "$IDLE_DIM_FILE"
    printf '5\n' > "$RESTORE_GEN_FILE"
    write_state 50
    printf '10\n' > "$RAW_FILE"
    printf '10\n' > "$FAKE_SYSFS"
    printf '30\n' > "$PCT_FILE"
    : > "$SET_LOG"
}
s3_arm_guard() {
    arm_idle_dim
    printf '50 dim\n' > "$IDLE_DIM_FILE"
    write_state 50
    printf '50\n' > "$RAW_FILE"
    printf '50\n' > "$FAKE_SYSFS"
    printf '50\n' > "$PCT_FILE"
    run_fn restore_state
    printf '10\n' > "$RAW_FILE"
    printf '10\n' > "$FAKE_SYSFS"
    printf '50\n' > "$PCT_FILE"
    : > "$SET_LOG"
}

# S3-RG1. Retry under a dim verdict: zero writes, STATE kept, nothing staged.
reset_case
s3_arm_retry
run_fn schedule_restore_retries 5 0.5
wait 2> /dev/null || true
assert_eq "S3-RG1: dim retry makes zero writes" "0" "$(grep -c . "$SET_LOG" || true)"
assert_file "S3-RG1: dim retry keeps STATE 50" "$STATE_FILE" "50"
assert_absent "S3-RG1: dim retry stages no PENDING" "$RESTORE_PENDING_FILE"
assert_file "S3-RG1: dim retry leaves LED at 10" "$RAW_FILE" "10"
assert_log_matches "S3-RG1: dim retry block is logged" "$DAEMON_ERR" 'idle-dim dim; retry blocked before staging'

export STUB_IDLETIME_MS=0
run_fn sample_brightness_once
run_fn sample_brightness_once
assert_file "S3-RG1: exit restored pre_dim" "$FAKE_SYSFS" 50
assert_absent "S3-RG1: exit consumed deferred STATE" "$STATE_FILE"
assert_absent "S3-RG1: no pending after exit" "$RESTORE_PENDING_FILE"
printf '80\n' > "$FAKE_SYSFS"
printf '80\n' > "$PCT_FILE"
STUB_GNOME_ACTIVE=true run_fn handle_blank
wait 2> /dev/null || true
assert_file "S3-RG1: new blank saves 80" "$STATE_FILE" 80
run_fn handle_unblank
wait 2> /dev/null || true
assert_file "S3-RG1: next unblank restores 80" "$FAKE_SYSFS" 80
assert_absent "S3-RG1: next cycle consumed STATE" "$STATE_FILE"

reset_case
s3_arm_retry
run_fn schedule_restore_retries 5 0.5
wait 2> /dev/null || true
rm -f "$STATE_FILE"
write_state 50
export STUB_IDLETIME_MS=0
run_fn sample_brightness_once
run_fn sample_brightness_once
assert_file "S3-RG1: identical new STATE survives takeover" "$STATE_FILE" 50

# S3-RG1 (nodim control): exactly one retry write, STATE consumed.
reset_case
s3_arm_retry
export STUB_IDLETIME_MS=1000
run_fn schedule_restore_retries 5 0.5
wait 2> /dev/null || true
assert_eq "S3-RG1-nodim: nodim retry writes exactly once" "1" "$(grep -c 'Properties.Set' "$SET_LOG" || true)"
assert_file "S3-RG1-nodim: nodim retry restores RAW 50" "$RAW_FILE" "50"
assert_absent "S3-RG1-nodim: nodim retry consumes STATE" "$STATE_FILE"
assert_absent "S3-RG1-nodim: nodim retry leaves no PENDING" "$RESTORE_PENDING_FILE"

# S3-RG1 (unknown control): unknown passes the predicate, exactly one write.
reset_case
s3_arm_retry
export STUB_IDLETIME_MS=fail
run_fn schedule_restore_retries 5 0.5
wait 2> /dev/null || true
assert_eq "S3-RG1-unknown: unknown retry writes exactly once" "1" "$(grep -c 'Properties.Set' "$SET_LOG" || true)"
assert_file "S3-RG1-unknown: unknown retry restores RAW 50" "$RAW_FILE" "50"
assert_absent "S3-RG1-unknown: unknown retry consumes STATE" "$STATE_FILE"

# S3-RG1 (disabled control). Check session ownership but skip idle probes.
reset_case
s3_arm_retry
export C640_KBD_ENABLE_IDLE_DIM=0
_gdbus_before="$(grep -Ec 'InhibitedActions|GetIdletime' "$GDBUS_LOG" || true)"
run_fn schedule_restore_retries 5 0.5
wait 2> /dev/null || true
assert_eq "S3-RG1-disabled: disabled retry writes exactly once" "1" "$(grep -c 'Properties.Set' "$SET_LOG" || true)"
assert_eq "S3-RG1-disabled: no InhibitedActions/GetIdletime query increment" "$_gdbus_before" "$(grep -Ec 'InhibitedActions|GetIdletime' "$GDBUS_LOG" || true)"

# S3-RG2. Guard under a dim verdict: the desync premise would normally
# re-set, but the guard is cancelled with zero writes.
reset_case
s3_arm_guard
run_fn guard_unblank 50
wait 2> /dev/null || true
assert_eq "S3-RG2: dim guard makes zero writes" "0" "$(grep -c 'Properties.Set' "$SET_LOG" || true)"
assert_file "S3-RG2: dim guard leaves LED at 10" "$RAW_FILE" "10"
assert_log_matches "S3-RG2: dim guard block is logged" "$DAEMON_ERR" 'idle-dim dim; guard cancelled before evidence'

# S3-RG2 (takeover). After the blocked guard, switching to nodim lets the
# sampler take over: tick 1 flips dim->exit (no write), tick 2 corrective-
# writes pre_dim exactly once, deletes the dim file, records last-user 50,
# and no second write follows.
export STUB_IDLETIME_MS=1000
run_fn sample_brightness_once
assert_file "S3-RG2-takeover: first nodim tick flips to exit" "$IDLE_DIM_FILE" "50 exit"
assert_eq "S3-RG2-takeover: flip tick writes nothing" "0" "$(grep -c 'Properties.Set' "$SET_LOG" || true)"
run_fn sample_brightness_once
assert_eq "S3-RG2-takeover: exit tick corrective-writes exactly once" "1" "$(grep -c 'Properties.Set' "$SET_LOG" || true)"
assert_file "S3-RG2-takeover: LED restored to pre_dim 50" "$FAKE_SYSFS" "50"
assert_absent "S3-RG2-takeover: dim file deleted after takeover" "$IDLE_DIM_FILE"
assert_file "S3-RG2-takeover: last-user records the restored value" "$LAST_USER_FILE" "50"
run_fn sample_brightness_once
assert_eq "S3-RG2-takeover: no second write on the following tick" "1" "$(grep -c 'Properties.Set' "$SET_LOG" || true)"

# The fast sleep stub releases both workers together. The PID-file
# flock stub cannot atomically arbitrate simultaneous acquisitions.
# Exercise the kernel lock on the test-private file for both controls.
s3_run_guard_control() (
    flock() { command -p flock "$@"; }
    run_fn guard_unblank 50
    wait 2> /dev/null || true
)

# S3-RG2 (nodim control): exactly one guard re-set.
reset_case
s3_arm_guard
export STUB_IDLETIME_MS=1000
s3_run_guard_control
assert_eq "S3-RG2-nodim: nodim guard re-sets exactly once" "1" "$(grep -c 'Properties.Set' "$SET_LOG" || true)"
assert_file "S3-RG2-nodim: nodim guard restores RAW 50" "$RAW_FILE" "50"

# S3-RG2 (unknown control): unknown passes the predicate, exactly one re-set.
reset_case
s3_arm_guard
export STUB_IDLETIME_MS=fail
s3_run_guard_control
assert_eq "S3-RG2-unknown: unknown guard re-sets exactly once" "1" "$(grep -c 'Properties.Set' "$SET_LOG" || true)"
assert_file "S3-RG2-unknown: unknown guard restores RAW 50" "$RAW_FILE" "50"

# S3-RG3 (fire-time evaluation). The guard workers are held in the sleep
# gate while the idletime stub flips nodim -> dim (via the file override
# the already-forked workers re-read at fire time): the predicate must be
# evaluated when the worker fires, not when it was armed, so the guard is
# still blocked.
reset_case
s3_arm_guard
export STUB_IDLETIME_FILE="$TMP_DIR/idletime-override"
printf '1000\n' > "$STUB_IDLETIME_FILE"
export STUB_IDLETIME_MS=1000
assert_eq "S3-RG3: premise is nodim at arm time" "nodim" "$(_dim_tristate)"
start_gated_guard guard_unblank 50
assert_eq "S3-RG3: both guard delays gated" "0.3,0.9," "$GUARD_STARTED"
printf '151000\n' > "$STUB_IDLETIME_FILE"
release_guards
assert_eq "S3-RG3: fire-time dim verdict blocks the guard (zero writes)" "0" "$(grep -c 'Properties.Set' "$SET_LOG" || true)"
assert_file "S3-RG3: LED left at desynced 10" "$RAW_FILE" "10"
assert_log_matches "S3-RG3: fire-time dim block is logged" "$GUARD_ERR" 'idle-dim dim; guard cancelled before evidence'

# S3-RG4 (re-probe dim predicate). The second dim predicate inside the stale
# evidence loop must be the ONE that blocks: deleting it must turn this case
# red even though the first predicate (S3-RG2/RG3) still passes. G3-24's
# skeleton manufactures stale evidence with a one-shot `date +%s` jump armed
# on the 2nd get_brightness(). Flipping STUB_IDLETIME_FILE during the sleep
# gate (RG3 style) cannot isolate the second predicate -- the first predicate
# after the sleep would already see dim and block "before evidence". So the
# flip is armed in the same get_brightness wrapper at n=2: that call is the
# guard's in-loop LED re-read, which happens AFTER the first predicate read
# a nodim verdict and BEFORE the stale path re-evaluates. The gdbus stub
# re-reads STUB_IDLETIME_FILE on every GetIdletime call, so the forked worker
# sees the flip at re-probe time. The 'evidence aged' log proves the re-probe
# branch was entered; the '+0.3s' re-probe dim log proves which predicate
# blocked; the absence of the '+0.3s' before-evidence log proves the first
# predicate passed.
reset_case
s3_arm_guard
export STUB_IDLETIME_FILE="$TMP_DIR/idletime-override"
printf '1000\n' > "$STUB_IDLETIME_FILE"
export STUB_IDLETIME_MS=1000
assert_eq "S3-RG4: premise is nodim at arm time" "nodim" "$(_dim_tristate)"
export C640_KBD_GUARD_EVIDENCE_TTL=6
export C640_KBD_MONOTONIC_SOURCE=date
: > "$TMP_DIR/g3-rg4-count"
rm -f "$TMP_DIR/g3-date-stale-rg4"
export STUB_GEN_DATE_STALE="$TMP_DIR/g3-date-stale-rg4" STUB_GEN_DATE_STALE_SECS=10
declare -f get_brightness | sed '1s/^get_brightness ()/real_get_brightness_rg4 ()/' > "$TMP_DIR/rg4-getbrightness.def"
# shellcheck disable=SC1090
source "$TMP_DIR/rg4-getbrightness.def"
_orig_get_brightness_rg4="$(declare -f get_brightness)"
# shellcheck disable=SC2120  # forwarding wrapper intentionally passes caller args through
get_brightness() {
    local n
    n="$(cat "$TMP_DIR/g3-rg4-count" 2> /dev/null || echo 0)"
    n=$((n + 1))
    printf '%s\n' "$n" > "$TMP_DIR/g3-rg4-count"
    if [ "$n" -eq 2 ]; then
        : > "$TMP_DIR/g3-date-stale-rg4"
        printf '151000\n' > "$STUB_IDLETIME_FILE"
    fi
    real_get_brightness_rg4 "$@"
}
start_gated_guard guard_unblank 50
assert_eq "S3-RG4: both guard delays gated" "0.3,0.9," "$GUARD_STARTED"
: > "${STUB_SLEEP_RELEASE}.0.3"
g3_wait_n=0
while ! grep -Fq 'idle-dim dim during evidence re-probe' "$GUARD_ERR" 2> /dev/null \
    && [ "$g3_wait_n" -lt 300 ]; do
    /bin/sleep 0.02
    g3_wait_n=$((g3_wait_n + 1))
done
: > "${STUB_SLEEP_RELEASE}.0.9"
wait 2> /dev/null || true
export STUB_SLEEP_MODE=fast STUB_GEN_DATE_STALE=''
eval "$_orig_get_brightness_rg4"
assert_eq "S3-RG4: re-probe dim verdict blocks the guard (zero writes)" "0" "$(grep -c 'Properties.Set' "$SET_LOG" || true)"
assert_file "S3-RG4: re-probe dim verdict leaves LED at 10" "$RAW_FILE" "10"
assert_file "S3-RG4: idletime stub flipped to dim during the re-probe window" "$STUB_IDLETIME_FILE" "151000"
if grep -Fq 'evidence aged' "$GUARD_ERR"; then
    ok "S3-RG4: stale evidence triggered the re-probe"
else
    bad "S3-RG4: no evidence-age log (stderr: $(cat "$GUARD_ERR"))"
fi
if grep -Fq 'unblank guard +0.3s: idle-dim dim during evidence re-probe; guard cancelled' "$GUARD_ERR"; then
    ok "S3-RG4: re-probe dim predicate is the witness"
else
    bad "S3-RG4: no re-probe dim log (stderr: $(cat "$GUARD_ERR"))"
fi
if grep -Fq 'unblank guard +0.3s: idle-dim dim; guard cancelled before evidence' "$GUARD_ERR"; then
    bad "S3-RG4: +0.3s guard blocked by the FIRST predicate, not the re-probe one"
else
    ok "S3-RG4: first predicate passed nodim for +0.3s (no before-evidence block)"
fi

# S3-RG4 (nodim control). Identical stale-evidence setup, but the idletime
# verdict stays nodim at the re-probe: exactly one write proves the premise
# above was writable and only the dim flip blocked it.
reset_case
s3_arm_guard
export STUB_IDLETIME_FILE="$TMP_DIR/idletime-override"
printf '1000\n' > "$STUB_IDLETIME_FILE"
export STUB_IDLETIME_MS=1000
export C640_KBD_GUARD_EVIDENCE_TTL=6
export C640_KBD_MONOTONIC_SOURCE=date
: > "$TMP_DIR/g3-rg4-count"
rm -f "$TMP_DIR/g3-date-stale-rg4"
export STUB_GEN_DATE_STALE="$TMP_DIR/g3-date-stale-rg4" STUB_GEN_DATE_STALE_SECS=10
declare -f get_brightness | sed '1s/^get_brightness ()/real_get_brightness_rg4 ()/' > "$TMP_DIR/rg4-getbrightness.def"
# shellcheck disable=SC1090
source "$TMP_DIR/rg4-getbrightness.def"
_orig_get_brightness_rg4="$(declare -f get_brightness)"
# shellcheck disable=SC2120  # forwarding wrapper intentionally passes caller args through
get_brightness() {
    local n
    n="$(cat "$TMP_DIR/g3-rg4-count" 2> /dev/null || echo 0)"
    n=$((n + 1))
    printf '%s\n' "$n" > "$TMP_DIR/g3-rg4-count"
    if [ "$n" -eq 2 ]; then
        : > "$TMP_DIR/g3-date-stale-rg4"
    fi
    real_get_brightness_rg4 "$@"
}
start_gated_guard guard_unblank 50
assert_eq "S3-RG4-nodim: both guard delays gated" "0.3,0.9," "$GUARD_STARTED"
: > "${STUB_SLEEP_RELEASE}.0.3"
g3_wait_n=0
while [ "$(grep -c 'Properties.Set' "$SET_LOG" 2> /dev/null || true)" -eq 0 ] && [ "$g3_wait_n" -lt 300 ]; do
    /bin/sleep 0.02
    g3_wait_n=$((g3_wait_n + 1))
done
: > "${STUB_SLEEP_RELEASE}.0.9"
wait 2> /dev/null || true
export STUB_SLEEP_MODE=fast STUB_GEN_DATE_STALE=''
eval "$_orig_get_brightness_rg4"
assert_eq "S3-RG4-nodim: nodim re-probe guard re-sets exactly once" "1" "$(grep -c 'Properties.Set' "$SET_LOG" || true)"
assert_file "S3-RG4-nodim: nodim re-probe guard restores RAW 50" "$RAW_FILE" "50"
if grep -Fq 'evidence aged' "$GUARD_ERR"; then
    ok "S3-RG4-nodim: stale evidence triggered the re-probe"
else
    bad "S3-RG4-nodim: no evidence-age log (stderr: $(cat "$GUARD_ERR"))"
fi
if grep -Fq 'idle-dim dim during evidence re-probe' "$GUARD_ERR"; then
    bad "S3-RG4-nodim: unexpected re-probe dim block (stderr: $(cat "$GUARD_ERR"))"
else
    ok "S3-RG4-nodim: no re-probe dim block logged"
fi

# --- Blank-period enforcer (BE): sampler re-arms guard_blank while blank --
# Release the gated blank guards one delay at a time: the +0.25s worker's
# write must land (sysfs==0) before +1.0s is released, so the second
# worker observes sysfs==0 and writes nothing.  A common release would
# race the two workers and make the total write count nondeterministic.
release_blank_guards_in_order() {
    : > "${STUB_SLEEP_RELEASE}.0.25"
    if wait_for_file_content "$FAKE_SYSFS" "0"; then
        ok "blank enforcer harness: +0.25s guard landed sysfs=0"
    else
        bad "blank enforcer harness: +0.25s guard never landed sysfs=0"
    fi
    : > "${STUB_SLEEP_RELEASE}.1.0"
    wait 2> /dev/null || true
    export STUB_SLEEP_MODE=fast
}

# Startup during blank without a saved restore value must leave the LED on.
reset_case
export STUB_GNOME_ACTIVE=true STUB_FDO_ACTIVE=true
printf '50\n' > "$FAKE_SYSFS"
run_fn sample_brightness_once
wait 2> /dev/null || true
assert_file "BE-startup: LED preserved without state" "$FAKE_SYSFS" "50"
assert_eq "BE-startup: no blank write" "0" "$(grep -c . "$SET_LOG" || true)"
export STUB_GNOME_ACTIVE=false STUB_FDO_ACTIVE=false

# BE-1. Sampler enforcer under a UPower desync: ss explicitly active,
# sysfs=50 while the UPower cache still reads 0.  One tick must notice
# the lit LED via the sysfs-first read, arm guard_blank and land the
# fake LED at 0 with exactly one write, while the blank tick still
# records no last-user (freeze preserved).
reset_case
write_state 50
export STUB_GNOME_ACTIVE=true STUB_FDO_ACTIVE=true
printf '50\n' > "$FAKE_SYSFS"
printf '0\n' > "$RAW_FILE"
printf '0\n' > "$PCT_FILE"
start_gated_guard sample_brightness_once
assert_eq "BE-1: both blank guard delays gated" "0.25,1.0," "$GUARD_STARTED"
if grep -Fq 'blank enforcer: ss active but LED=50; arming guard' "$GUARD_ERR"; then
    ok "BE-1: enforcer log records the lit LED and the arming"
else
    bad "BE-1: no enforcer log (stderr: $(cat "$GUARD_ERR"))"
fi
release_blank_guards_in_order
assert_file "BE-1: sysfs forced to 0 despite UPower cache 0" "$FAKE_SYSFS" "0"
assert_eq "BE-1: exactly one Properties.Set" "1" "$(grep -c 'Properties.Set' "$SET_LOG" || true)"
assert_eq "BE-1: exactly one total LED write" "1" "$(grep -c . "$SET_LOG" || true)"
assert_absent "BE-1: blank tick still records no last-user" "$LAST_USER_FILE"
export STUB_GNOME_ACTIVE=false STUB_FDO_ACTIVE=false

# State can disappear after arming; neither delayed guard may write.
reset_case
write_state 50
export STUB_GNOME_ACTIVE=true STUB_FDO_ACTIVE=true
printf '50\n' > "$FAKE_SYSFS"
start_gated_guard sample_brightness_once
rm -f "$STATE_FILE"
: > "${STUB_SLEEP_RELEASE}.0.25"
: > "${STUB_SLEEP_RELEASE}.1.0"
wait 2> /dev/null || true
export STUB_SLEEP_MODE=fast
assert_file "BE-race: LED preserved after state removal" "$FAKE_SYSFS" "50"
assert_eq "BE-race: no write after state removal" "0" "$(grep -c . "$SET_LOG" || true)"
export STUB_GNOME_ACTIVE=false STUB_FDO_ACTIVE=false

# BE-2. ss active but the LED is already off (sysfs=0): the tick must
# issue no write at all and keep the existing freeze behaviour.
reset_case
export STUB_GNOME_ACTIVE=true STUB_FDO_ACTIVE=true
printf '0\n' > "$FAKE_SYSFS"
printf '0\n' > "$RAW_FILE"
printf '0\n' > "$PCT_FILE"
_set_before="$(grep -c . "$SET_LOG" || true)"
run_fn sample_brightness_once
wait 2> /dev/null || true
assert_eq "BE-2: active tick with sysfs=0 writes nothing" "$_set_before" "$(grep -c . "$SET_LOG" || true)"
assert_file "BE-2: sysfs stays 0" "$FAKE_SYSFS" "0"
assert_absent "BE-2: blank tick records no last-user" "$LAST_USER_FILE"
if grep -Fq 'blank enforcer' "$DAEMON_ERR"; then
    bad "BE-2: enforcer armed on an already-off LED (stderr: $(cat "$DAEMON_ERR"))"
else
    ok "BE-2: no enforcer log when the LED is already off"
fi
export STUB_GNOME_ACTIVE=false STUB_FDO_ACTIVE=false

# BE-3. Relight during a long blank: tick 1 sees ss active with
# sysfs=0 (no write); an external writer then relights sysfs to 50
# (UPower cache left at 0); tick 2's enforcer must turn it back off.
reset_case
write_state 50
export STUB_GNOME_ACTIVE=true STUB_FDO_ACTIVE=true
printf '0\n' > "$FAKE_SYSFS"
printf '0\n' > "$RAW_FILE"
printf '0\n' > "$PCT_FILE"
run_fn sample_brightness_once
wait 2> /dev/null || true
assert_eq "BE-3: first tick with sysfs=0 writes nothing" "0" "$(grep -c . "$SET_LOG" || true)"
assert_file "BE-3: sysfs still 0 after first tick" "$FAKE_SYSFS" "0"
printf '50\n' > "$FAKE_SYSFS"
start_gated_guard sample_brightness_once
assert_eq "BE-3: relight tick arms both blank guard delays" "0.25,1.0," "$GUARD_STARTED"
release_blank_guards_in_order
assert_file "BE-3: relit sysfs forced back to 0 on the next tick" "$FAKE_SYSFS" "0"
assert_eq "BE-3: exactly one Properties.Set for the relight" "1" "$(grep -c 'Properties.Set' "$SET_LOG" || true)"
if grep -Fq 'blank enforcer: ss active but LED=50; arming guard' "$GUARD_ERR"; then
    ok "BE-3: enforcer log records the relit LED"
else
    bad "BE-3: no enforcer log on the relight tick (stderr: $(cat "$GUARD_ERR"))"
fi
assert_absent "BE-3: blank ticks record no last-user" "$LAST_USER_FILE"
export STUB_GNOME_ACTIVE=false STUB_FDO_ACTIVE=false

# BE-4. ss unknown (both ScreenSaver interfaces fail): the enforcer
# must not act even with sysfs=50, and the tick keeps its existing
# frozen behaviour (unknown verdict with a dim file present: sample
# skipped, dim record retained, zero LED writes).
reset_case
arm_idle_dim
export STUB_GNOME_ACTIVE=fail STUB_FDO_ACTIVE=fail
printf '50 dim\n' > "$IDLE_DIM_FILE"
printf '50\n' > "$FAKE_SYSFS"
printf '50\n' > "$RAW_FILE"
printf '50\n' > "$PCT_FILE"
run_fn sample_brightness_once
wait 2> /dev/null || true
assert_eq "BE-4: unknown ss tick issues zero LED writes" "0" "$(grep -c . "$SET_LOG" || true)"
assert_file "BE-4: sysfs left at 50 under unknown ss" "$FAKE_SYSFS" "50"
assert_file "BE-4: dim record retained frozen under unknown" "$IDLE_DIM_FILE" "50 dim"
assert_absent "BE-4: unknown tick records no last-user (sampling skipped)" "$LAST_USER_FILE"
if grep -Fq 'blank enforcer' "$DAEMON_ERR"; then
    bad "BE-4: enforcer armed on an unknown ss answer (stderr: $(cat "$DAEMON_ERR"))"
else
    ok "BE-4: no enforcer log on an unknown ss answer"
fi

# BE-5. ss inactive: the enforcer never intervenes; the tick samples
# and records the live value exactly as before, with no LED write.
reset_case
export STUB_GNOME_ACTIVE=false STUB_FDO_ACTIVE=false
printf '50\n' > "$FAKE_SYSFS"
printf '50\n' > "$RAW_FILE"
printf '50\n' > "$PCT_FILE"
run_fn sample_brightness_once
wait 2> /dev/null || true
assert_file "BE-5: inactive tick records live value as before" "$LAST_USER_FILE" "50"
assert_eq "BE-5: inactive tick issues no LED write" "0" "$(grep -c . "$SET_LOG" || true)"
assert_file "BE-5: sysfs left at 50 while inactive" "$FAKE_SYSFS" "50"
if grep -Fq 'blank enforcer' "$DAEMON_ERR"; then
    bad "BE-5: enforcer armed while ss inactive (stderr: $(cat "$DAEMON_ERR"))"
else
    ok "BE-5: no enforcer log while ss inactive"
fi

# BE-6. guard_blank directly, UPower cache stale at 0 with sysfs=50
# and ss active: the sysfs-first read must still catch the lit LED
# (the old UPower-first read saw 0 and wrote nothing) and force 0.
reset_case
export STUB_GNOME_ACTIVE=true STUB_FDO_ACTIVE=true
printf '5\n' > "$RESTORE_GEN_FILE"
printf '50\n' > "$FAKE_SYSFS"
printf '0\n' > "$RAW_FILE"
printf '0\n' > "$PCT_FILE"
start_gated_guard guard_blank
assert_eq "BE-6: both blank guard delays gated" "0.25,1.0," "$GUARD_STARTED"
release_blank_guards_in_order
assert_file "BE-6: sysfs forced to 0 despite UPower cache 0" "$FAKE_SYSFS" "0"
assert_eq "BE-6: exactly one Properties.Set" "1" "$(grep -c 'Properties.Set' "$SET_LOG" || true)"
if grep -Fq 'blank guard +0.25s: brightness=50 while ScreenSaver active; forcing 0' "$GUARD_ERR"; then
    ok "BE-6: guard logged the sysfs brightness=50 it forced off"
else
    bad "BE-6: no sysfs-first forcing log (stderr: $(cat "$GUARD_ERR"))"
fi
export STUB_GNOME_ACTIVE=false STUB_FDO_ACTIVE=false

# PR #79 regressions.
# An inherited blank zero stops being evidence once the LED lights.
# Exercise a daemon correction, a GNOME write and a wake-edge observation.
for _source in corrective observed wake; do
    reset_case
    s3_arm_retry
    rm -f "$IDLE_DIM_FILE"
    for _probe in "$FAKE_SYSFS" "$RAW_FILE" "$PCT_FILE"; do printf '0\n' > "$_probe"; done
    run_fn schedule_restore_retries 5 0.5
    wait 2> /dev/null || true
    run_fn sample_brightness_once
    if [ "$_source" != corrective ]; then
        for _probe in "$FAKE_SYSFS" "$RAW_FILE" "$PCT_FILE"; do printf '30\n' > "$_probe"; done
    fi
    if [ "$_source" != wake ]; then run_fn sample_brightness_once; fi
    assert_file "deferred $_source: LED lit at target" "$FAKE_SYSFS" 30
    export STUB_IDLETIME_MS=0
    run_fn sample_brightness_once
    for _probe in "$FAKE_SYSFS" "$RAW_FILE" "$PCT_FILE"; do printf '0\n' > "$_probe"; done
    : > "$SET_LOG"
    run_fn sample_brightness_once
    run_fn sample_brightness_once
    assert_eq "deferred $_source: no write after manual off" 0 "$(grep -c . "$SET_LOG" || true)"
    assert_file "deferred $_source: manual off retained" "$FAKE_SYSFS" 0
    assert_file "deferred $_source: manual off sampled" "$LAST_USER_FILE" 0
    assert_absent "deferred $_source: old STATE retired" "$STATE_FILE"
done

# The retry can inherit a blank-side zero in every backend. This is not
# a new manual-off event if the LED has stayed off since deferral.
reset_case
s3_arm_retry
rm -f "$IDLE_DIM_FILE"
for _probe in "$FAKE_SYSFS" "$RAW_FILE" "$PCT_FILE"; do printf '0\n' > "$_probe"; done
run_fn schedule_restore_retries 5 0.5
wait 2> /dev/null || true
run_fn sample_brightness_once
export STUB_IDLETIME_MS=0
for _tick in 1 2 3; do run_fn sample_brightness_once; done
assert_file "all-zero retry: original value restored" "$FAKE_SYSFS" 50
assert_file "all-zero retry: no phantom manual off" "$LAST_USER_FILE" 50
assert_absent "all-zero retry: state retired after restore" "$STATE_FILE"

# A blank can arrive in another worker before the idle probe recovers.
reset_case
arm_idle_dim
export STUB_IDLETIME_MS=0
s3_enter_dim_50
for _probe in "$FAKE_SYSFS" "$RAW_FILE" "$PCT_FILE"; do printf '30\n' > "$_probe"; done
export STUB_IDLETIME_MS=fail
(run_fn sample_brightness_once)
export STUB_GNOME_ACTIVE=true
run_fn handle_blank
wait 2> /dev/null || true
assert_file "unknown entry: immediate blank saved user level" "$STATE_FILE" 50
export STUB_GNOME_ACTIVE=false STUB_IDLETIME_MS=0
run_fn handle_unblank
wait 2> /dev/null || true
assert_file "unknown entry: immediate unblank restored user level" "$FAKE_SYSFS" 50

# After locked suspend the live gsd percentage may no longer describe
# the choice which both the pre-sleep STATE and hook observed.
reset_case
arm_idle_dim
printf '50 exit\n' > "$IDLE_DIM_FILE"
for _probe in "$FAKE_SYSFS" "$RAW_FILE" "$PCT_FILE"; do printf '40\n' > "$_probe"; done
run_fn save_state
assert_file "locked exit: pre-sleep choice recorded" "$STATE_FILE" 40
s3_setup_pointer_handoff 40
export STUB_GNOME_ACTIVE=true
for _probe in "$FAKE_SYSFS" "$RAW_FILE" "$PCT_FILE"; do printf '0\n' > "$_probe"; done
run_fn handle_resume
wait 2> /dev/null || true
assert_file "locked exit: handoff corroborates saved 40" "$STATE_FILE" 40
export STUB_GNOME_ACTIVE=false STUB_IDLETIME_MS=0
run_fn handle_resume
assert_file "locked exit: unlock restored 40" "$FAKE_SYSFS" 40

# A new manual level during exit may replace the old deferred copy only.
for _level in 40 0 replacement; do
    reset_case
    s3_arm_retry
    run_fn schedule_restore_retries 5 0.5
    wait 2> /dev/null || true
    export STUB_IDLETIME_MS=0
    run_fn sample_brightness_once
    _expect="$_level"
    if [ "$_level" = replacement ]; then
        rm -f "$STATE_FILE"
        write_state 70
        _expect=70
        _level=40
    fi
    for _probe in "$FAKE_SYSFS" "$RAW_FILE" "$PCT_FILE"; do printf '%s\n' "$_level" > "$_probe"; done
    export STUB_GNOME_ACTIVE=true
    run_fn handle_blank
    wait 2> /dev/null || true
    assert_file "deferred exit: blank retains $_expect" "$STATE_FILE" "$_expect"
    export STUB_GNOME_ACTIVE=false
    run_fn handle_unblank
    wait 2> /dev/null || true
    assert_file "deferred exit: unblank restores $_expect" "$FAKE_SYSFS" "$_expect"
done

for _reason in background disagreement stale_cache; do
    reset_case
    arm_idle_dim
    s3_setup_pointer_handoff 50
    printf '50\n' > "$FAKE_SYSFS"
    printf '50\n' > "$RAW_FILE"
    export STUB_GNOME_ACTIVE=fail STUB_FDO_ACTIVE=fail
    case "$_reason" in
        background) export STUB_SESSION_ACTIVE=false ;;
        disagreement) printf '30\n' > "$RAW_FILE" ;;
        stale_cache) printf '0\n' > "$FAKE_SYSFS" ;;
    esac
    assert_eq "unknown resume: $_reason defers" 2 "$(run_fn_rc handle_resume)"
    assert_eq "unknown resume: $_reason no write" 0 "$(grep -c . "$SET_LOG" || true)"
    assert_file "unknown resume: $_reason keeps STATE" "$STATE_FILE" 50
    assert_present "unknown resume: $_reason keeps flag" "$HANDOFF_DIR/$C640_TEST_TOKEN.resume"
done

# login1 may call the local fallback even for a user the root hook
# did not select. An unlocked ScreenSaver alone cannot authorize a write.
reset_case
arm_idle_dim
export STUB_SESSION_ACTIVE=false STUB_IDLETIME_MS=0
write_state 50
printf '0\n' > "$FAKE_SYSFS"
printf '0\n' > "$RAW_FILE"
assert_absent "local background resume: no root flag" "$HANDOFF_RESUME_FILE"
assert_eq "local background resume: defer" 2 "$(run_fn_rc restore_from_local_state)"
assert_eq "local background resume: no write" 0 "$(grep -c . "$SET_LOG" || true)"
assert_file "local background resume: LED unchanged" "$FAKE_SYSFS" 0
assert_file "local background resume: keeps STATE" "$STATE_FILE" 50

_orig_worker="$(declare -f _restore_worker_allowed)"
for _reason in manual malformed expired; do
    reset_case
    s3_arm_guard
    export STUB_IDLETIME_MS=0 C640_KBD_MONOTONIC_FILE="$FAKE_UPTIME"
    printf '10.0 0\n' > "$FAKE_UPTIME"
    _restore_worker_allowed() {
        case "$_reason" in
            manual)
                printf '40\n' > "$FAKE_SYSFS"
                printf '40\n' > "$PCT_FILE"
                ;;
            malformed) printf 'oops\n' > "$FAKE_SYSFS" ;;
            expired)
                # Only this worker's evidence ages. The second guard must
                # start from its own fresh witness regardless of scheduling.
                C640_KBD_MONOTONIC_FILE="$FAKE_UPTIME.$BASHPID"
                printf '99.0 0\n' > "$C640_KBD_MONOTONIC_FILE"
                ;;
        esac
    }
    run_fn guard_unblank 50
    wait 2> /dev/null || true
    assert_eq "late guard change: $_reason prevents a write" 0 "$(grep -c . "$SET_LOG" || true)"
done
eval "$_orig_worker"

reset_case
s3_arm_retry
rm -f "$IDLE_DIM_FILE"
printf '0\n' > "$FAKE_SYSFS"
printf '0\n' > "$RAW_FILE"
run_fn schedule_restore_retries 5 0.5
wait 2> /dev/null || true
run_fn sample_brightness_once
assert_file "deferred: pinned STATE outranks failed LED 0 on entry" "$IDLE_DIM_FILE" "50 dim"
export STUB_IDLETIME_MS=0
run_fn sample_brightness_once
run_fn sample_brightness_once
assert_file "deferred: pre_dim restored" "$FAKE_SYSFS" 50
assert_absent "deferred: STATE consumed" "$STATE_FILE"
assert_absent "deferred: no stuck exit phase" "$IDLE_DIM_FILE"

for _level in 40 0; do
    reset_case
    arm_idle_dim
    printf '50 exit\n' > "$IDLE_DIM_FILE"
    printf '%s\n' "$_level" > "$FAKE_SYSFS"
    printf '%s\n' "$_level" > "$PCT_FILE"
    assert_eq "exit: blank preserves manual $_level" "$_level" "$(compute_save_brightness)"
    s3_setup_pointer_handoff "$_level"
    run_fn adopt_suspend_handoff
    assert_file "exit: suspend preserves manual $_level" "$STATE_FILE" "$_level"
done

reset_case
arm_idle_dim
export STUB_IDLETIME_MS=0
printf '50 exit\n' > "$IDLE_DIM_FILE"
printf '50\n' > "$FAKE_SYSFS"
printf '30\n' > "$RAW_FILE"
run_fn sample_brightness_once
assert_file "exit: stale UPower defers retirement" "$IDLE_DIM_FILE" "50 exit"
printf '50\n' > "$RAW_FILE"
run_fn sample_brightness_once
assert_absent "exit: verified convergence retires record" "$IDLE_DIM_FILE"

# Simulate a VT switch during the physical read in entry and restart.
_orig_physical="$(declare -f _dim_physical_brightness)"
_dim_physical_brightness() {
    : > "$TMP_DIR/switched"
    printf '40'
}
_orig_session="$(declare -f _session_status)"
_session_status() {
    if [ -f "$TMP_DIR/switched" ]; then echo inactive; else echo active; fi
}
reset_case
arm_idle_dim
run_fn sample_brightness_once
assert_absent "late session switch: no dim capture" "$IDLE_DIM_FILE"
rm -f "$TMP_DIR/switched"
export STUB_IDLETIME_MS=0
run_fn seed_last_user_from_current
assert_absent "late session switch: no startup seed" "$LAST_USER_FILE"
eval "$_orig_session"
eval "$_orig_physical"

# Session probes. The session and the physical LED are independent.
for _session in false fail; do
    reset_case
    s3_arm_retry
    export STUB_SESSION_ACTIVE="$_session" STUB_IDLETIME_MS=0
    run_fn sample_brightness_once
    run_fn sample_brightness_once
    run_fn schedule_restore_retries 5 0.5
    run_fn guard_unblank 50
    wait 2> /dev/null || true
    assert_file "session $_session: retained dim state" "$IDLE_DIM_FILE" "50 dim"
    assert_absent "session $_session: no user observation" "$LAST_USER_FILE"
    export STUB_GNOME_ACTIVE=true C640_KBD_ENABLE_IDLE_DIM=0
    run_fn sample_brightness_once
    run_fn guard_blank require-state
    wait 2> /dev/null || true
    assert_eq "session $_session: no guard or retry write" 0 "$(grep -c . "$SET_LOG" || true)"
    assert_file "session $_session: saved state retained" "$STATE_FILE" 50
done

# Inject changes at the return from flock, after the decision probes.
_orig_lock="$(declare -f _acquire_write_lock)"
declare -f _acquire_write_lock | sed '1s/^_acquire_write_lock ()/real_lock_79 ()/' > "$TMP_DIR/lock79.def"
# shellcheck disable=SC1090
source "$TMP_DIR/lock79.def"
_acquire_write_lock() {
    real_lock_79 || return 1
    case "$_change" in
        session) export STUB_SESSION_ACTIVE=false ;;
        idle) export STUB_IDLETIME_MS=0 ;;
        redim) export STUB_IDLETIME_MS=151000 ;;
        inhibit) export STUB_INHIBITED_ACTIONS=8 ;;
        setting) export STUB_IDLE_BRIGHTNESS=20 ;;
        blank) export STUB_GNOME_ACTIVE=true ;;
        gen) printf '6\n' > "$RESTORE_GEN_FILE" ;;
        epoch) printf '2\n' > "$RESTORE_RETRY_EPOCH_FILE" ;;
        missing) rm -f "$FAKE_SYSFS" ;;
        expired) printf '999.0 0\n' > "$FAKE_UPTIME" ;;
    esac
}
for _change in session idle redim inhibit setting blank gen epoch missing expired; do
    reset_case
    arm_idle_dim
    export C640_KBD_MONOTONIC_FILE="$FAKE_UPTIME"
    printf '1.0 0\n' > "$FAKE_UPTIME"
    printf '5\n' > "$RESTORE_GEN_FILE"
    s3_enter_dim_50
    if [ "$_change" = redim ]; then
        export STUB_IDLETIME_MS=1000
        printf '30\n' > "$FAKE_SYSFS"
        run_fn sample_brightness_once
    fi
    run_fn sample_brightness_once
    assert_eq "lock race $_change: zero writes" 0 "$(grep -c . "$SET_LOG" || true)"
    assert_absent "lock race $_change: no sentinel" "$SELF_WRITE_SENTINEL_FILE"
    assert_eq "lock race $_change: recovery retained" 50 "$(_read_idle_dim_pre_dim)"
done
eval "$_orig_lock"

reset_case
arm_idle_dim
s3_enter_dim_50
export STUB_IDLETIME_MS=0
run_fn sample_brightness_once
printf '0\n' > "$FAKE_SYSFS"
printf '0\n' > "$PCT_FILE"
run_fn sample_brightness_once
run_fn sample_brightness_once
assert_eq "manual off: no recovery write" 0 "$(grep -c . "$SET_LOG" || true)"
assert_file "manual off: sampler records off" "$LAST_USER_FILE" 0

# GNOME dims first and the first probe times out. A long blank must not
# age out the only copy of the original user brightness.
reset_case
arm_idle_dim
export STUB_IDLETIME_MS=1000 C640_KBD_IDLE_DIM_UNKNOWN_TTL_TICKS=2
s3_enter_dim_50
printf '30\n' > "$FAKE_SYSFS"
printf '30\n' > "$RAW_FILE"
printf '30\n' > "$PCT_FILE"
export STUB_IDLETIME_MS=fail
run_fn sample_brightness_once
assert_file "entry timeout: last-user retained" "$LAST_USER_FILE" 50
export STUB_IDLETIME_MS=151000
run_fn sample_brightness_once
assert_file "entry timeout: recovered pre_dim" "$IDLE_DIM_FILE" "50 dim"
export STUB_GNOME_ACTIVE=true
for _tick in 1 2 3; do run_fn sample_brightness_once; done
assert_file "long blank: missing STATE preserves recovery" "$IDLE_DIM_FILE" "50 dim"
write_state 30
for _tick in 1 2 3; do run_fn sample_brightness_once; done
wait 2> /dev/null || true
assert_file "long blank: unequal STATE preserves recovery" "$IDLE_DIM_FILE" "50 dim"
rm -f "$STATE_FILE"
run_fn handle_blank
wait 2> /dev/null || true
assert_file "entry timeout: blank saves 50" "$STATE_FILE" 50
export STUB_GNOME_ACTIVE=false STUB_IDLETIME_MS=0
run_fn handle_unblank
wait 2> /dev/null || true
assert_file "entry timeout: wake restores 50" "$FAKE_SYSFS" 50

for _bad in age generation source; do
    reset_case
    arm_idle_dim
    write_last_user 50 nonzero
    case "$_bad" in
        age) sed -i 's/^ts=.*/ts=1/' "$LAST_USER_META_FILE" ;;
        generation) printf '5\n' > "$RESTORE_GEN_FILE" ;;
        source) sed -i 's/^source=.*/source=invalid/' "$LAST_USER_META_FILE" ;;
    esac
    printf '30\n' > "$FAKE_SYSFS"
    run_fn sample_brightness_once
    assert_file "bad $_bad: reject unverified intent" "$IDLE_DIM_FILE" "30 dim"
done

# Even when the hook captured 0 and no blank STATE survived, a verified
# zero target can be restored after locked resume. Explicit manual off wins.
for _off in no yes; do
    reset_case
    arm_idle_dim
    export STUB_IDLE_BRIGHTNESS=0 STUB_GNOME_ACTIVE=true
    printf '50 dim\n' > "$IDLE_DIM_FILE"
    printf '0\n' > "$PCT_FILE"
    printf '0\n' > "$FAKE_SYSFS"
    _want=50
    if [ "$_off" = yes ]; then
        write_last_user 0 manual0
        _want=0
    fi
    s3_setup_pointer_handoff 0
    run_fn handle_resume
    wait 2> /dev/null || true
    assert_file "zero dim target: locked STATE (manual off=$_off)" "$STATE_FILE" "$_want"
    export STUB_GNOME_ACTIVE=false STUB_IDLETIME_MS=0
    run_fn handle_resume
    assert_file "zero dim target: unlock (manual off=$_off)" "$FAKE_SYSFS" "$_want"
done

for _mode in disabled restart; do
    reset_case
    arm_idle_dim
    s3_enter_dim_50
    if [ "$_mode" = disabled ]; then
        export C640_KBD_ENABLE_IDLE_DIM=0
        run_fn sample_brightness_once
    fi
    printf '40\n' > "$FAKE_SYSFS"
    export STUB_IDLETIME_MS=0 C640_KBD_ENABLE_IDLE_DIM=1
    run_fn seed_last_user_from_current
    assert_absent "$_mode: stale record retired" "$IDLE_DIM_FILE"
    assert_eq "$_mode: save retains new brightness" 40 "$(compute_save_brightness 2> /dev/null)"
done

reset_case
arm_idle_dim
s3_enter_dim_50
export STUB_IDLETIME_MS=0
STUB_DIM_CORRUPT=1
run_fn sample_brightness_once
assert_eq "rename: corruption took place after rename" 0 "$STUB_DIM_CORRUPT"
assert_file "rename: verified inode restored" "$IDLE_DIM_FILE" "50 dim"
run_fn sample_brightness_once
assert_file "rename: retry succeeds" "$IDLE_DIM_FILE" "50 exit"

for _bad in 18446744073709551616 101 junk; do
    printf '%s\n' "$_bad" > "$FAKE_SYSFS"
    run_fn sample_brightness_once
    assert_file "invalid physical $_bad: keep exit" "$IDLE_DIM_FILE" "50 exit"
done
reset_case
printf '50\n' > "$FAKE_SYSFS"
printf '30\n' > "$RAW_FILE"
assert_eq "save: stale nonzero cache cannot hide physical LED" 50 "$(compute_save_brightness 2> /dev/null)"
export C640_KBD_FORCE_LEGACY=1
chmod 444 "$FAKE_SYSFS"
assert_eq "ectool: no hardware change fails" 1 "$(run_fn_rc set_brightness 30)"
assert_log_matches "ectool: rescue actually attempted" "$STUB_ECTOOL_LOG" 'pwmsetkblight 30'
chmod 644 "$FAKE_SYSFS"
export C640_KBD_FORCE_LEGACY=0
_orig_ensure="$(declare -f ensure_backends)"
ensure_backends() {
    HAVE_GSD_KBD=0
    HAVE_UPOWER_KBD=0
}
assert_eq "legacy: stale UPower fails verification" 1 "$(run_fn_rc set_brightness 40)"
assert_file "legacy: physical LED did reach target" "$FAKE_SYSFS" 40
eval "$_orig_ensure"

reset_case
write_state 50
run_fn restore_state
printf '10\n' > "$FAKE_SYSFS"
run_fn guard_unblank 50
wait 2> /dev/null || true
assert_file "guard: physical mismatch repaired despite UPower=50" "$FAKE_SYSFS" 50

reset_case
write_state 50
export STUB_GNOME_ACTIVE=true
_orig_blank_guard="$(declare -f guard_blank)"
guard_blank() { printf 'arm\n' >> "$SET_LOG"; }
for _tick in 1 2 3 4 5 6; do run_fn sample_brightness_once; done
assert_eq "persistent relight: guard cooldown" 1 "$(grep -c arm "$SET_LOG")"
run_fn sample_brightness_once
assert_eq "persistent relight: eventual retry" 2 "$(grep -c arm "$SET_LOG")"
eval "$_orig_blank_guard"

# Concurrent sessions receive the same pre-sleep signal. No capture or
# cleanup in the background, including if the VT changes mid-capture.
reset_case
arm_idle_dim
export STUB_SESSION_ACTIVE=false STUB_IDLETIME_MS=0
for _probe in "$FAKE_SYSFS" "$RAW_FILE" "$PCT_FILE"; do printf '80\n' > "$_probe"; done
run_fn _prepare_local_sleep
assert_absent "background pre: no foreign STATE" "$STATE_FILE"
assert_absent "background pre: no cleanup fence" "$CYCLE_BEGIN_FILE"
run_fn restore_from_local_state
assert_eq "background resume: no writes" 0 "$(grep -c . "$SET_LOG" || true)"
export STUB_SESSION_ACTIVE=true STUB_GNOME_ACTIVE=true
for _probe in "$FAKE_SYSFS" "$RAW_FILE" "$PCT_FILE"; do printf '20\n' > "$_probe"; done
run_fn handle_blank
wait 2> /dev/null || true
assert_file "foreground blank: saves own 20" "$STATE_FILE" 20
export STUB_GNOME_ACTIVE=false
run_fn handle_unblank
wait 2> /dev/null || true
assert_file "foreground unblank: restores own 20" "$FAKE_SYSFS" 20
reset_case
arm_idle_dim
export STUB_SESSION_ACTIVE=false
write_state 25
run_fn _prepare_local_sleep
assert_file "background pre: keeps own recovery" "$STATE_FILE" 25
assert_eq "background resume: existing recovery defers" 2 "$(run_fn_rc restore_from_local_state)"
reset_case
arm_idle_dim
_orig_status="$(declare -f _session_status)"
_orig_compute="$(declare -f compute_save_brightness)"
rm -f "$TMP_DIR/switched"
_session_status() {
    if [ -f "$TMP_DIR/switched" ]; then echo inactive; else echo active; fi
}
compute_save_brightness() {
    touch "$TMP_DIR/switched"
    echo 80
}
run_fn _prepare_local_sleep
assert_absent "VT change during pre: no capture" "$STATE_FILE"
assert_absent "VT change during pre: no fence" "$CYCLE_BEGIN_FILE"
eval "$_orig_compute"
eval "$_orig_status"

# User activity and a brightness change before the first wake tick.
for _action in blank suspend; do
    for _level in 40 0; do
        reset_case
        arm_idle_dim
        s3_enter_dim_50
        export STUB_IDLETIME_MS=0
        for _probe in "$FAKE_SYSFS" "$RAW_FILE" "$PCT_FILE"; do printf '%s\n' "$_level" > "$_probe"; done
        if [ "$_action" = blank ]; then
            export STUB_GNOME_ACTIVE=true
            run_fn handle_blank
        else
            run_fn save_state
            s3_setup_pointer_handoff "$_level"
            export STUB_GNOME_ACTIVE=true
            for _probe in "$FAKE_SYSFS" "$RAW_FILE" "$PCT_FILE"; do printf '0\n' > "$_probe"; done
            run_fn handle_resume
        fi
        wait 2> /dev/null || true
        assert_file "wake before sampler: $_action saved $_level" "$STATE_FILE" "$_level"
        export STUB_GNOME_ACTIVE=false
        run_fn handle_unblank
        wait 2> /dev/null || true
        assert_file "wake before sampler: $_action restored $_level" "$FAKE_SYSFS" "$_level"
    done
done

_orig_date="$(declare -f date)"
date() {
    if [ "$1" = +%s ]; then echo "$_clock"; else command date "$@"; fi
}
for _outcome in dim blank changed epoch expired; do
    reset_case
    arm_idle_dim
    _clock=1000
    export STUB_IDLETIME_MS=0
    s3_enter_dim_50
    _clock=1005
    export STUB_IDLETIME_MS=fail
    for _probe in "$FAKE_SYSFS" "$RAW_FILE" "$PCT_FILE"; do printf '30\n' > "$_probe"; done
    run_fn sample_brightness_once
    assert_present "frozen cache: proof established ($_outcome)" "$IDLE_DIM_FILE.uncertain"
    _clock=1020
    case "$_outcome" in
        dim)
            export STUB_IDLETIME_MS=151000
            run_fn sample_brightness_once
            assert_file "frozen cache: recovered after 20s" "$IDLE_DIM_FILE" "50 dim"
            ;;
        blank)
            export STUB_GNOME_ACTIVE=true
            run_fn save_state
            assert_file "frozen cache: saved during outage" "$STATE_FILE" 50
            ;;
        *)
            case "$_outcome" in
                expired) _clock=1601 ;;
                epoch) printf '2\n' > "$RESTORE_RETRY_EPOCH_FILE" ;;
                changed) export STUB_IDLE_BRIGHTNESS=20 ;;
            esac
            assert_eq "frozen cache: reject $_outcome" 30 "$(compute_save_brightness 2> /dev/null)"
            ;;
    esac
done
eval "$_orig_date"

# All retries lose their transaction before they can establish a pin.
for _fault in lock link publish replacement; do
    reset_case
    s3_arm_retry
    case "$_fault" in
        lock) export STUB_FLOCK_FAIL_FD=202 STUB_FLOCK_FAIL_COUNT=50 ;;
        link | replacement) ln() { return 1; } ;;
        publish) export STUB_GEN_MV_FAIL=1 STUB_GEN_MV_FAIL_DEST="$IDLE_DIM_FILE.deferred-gen" ;;
    esac
    run_fn schedule_restore_retries 5 0.5 1.5 3
    wait 2> /dev/null || true
    assert_absent "deferred $_fault: no completed pin" "$IDLE_DIM_FILE.deferred-gen"
    assert_log_matches "deferred $_fault: logged" "$DAEMON_ERR" 'transfer incomplete'
    export STUB_FLOCK_FAIL_COUNT=0 STUB_GEN_MV_FAIL=0 STUB_IDLETIME_MS=0
    unset -f ln || true
    if [ "$_fault" = replacement ]; then
        mv "$STATE_FILE" "$TMP_DIR/old-state"
        write_state 50
    fi
    run_fn sample_brightness_once
    run_fn sample_brightness_once
    if [ "$_fault" = replacement ]; then
        assert_file "deferred replacement: preserved new inode" "$STATE_FILE" 50
        continue
    fi
    assert_absent "deferred $_fault: original consumed" "$STATE_FILE"
    assert_file "deferred $_fault: restored" "$FAKE_SYSFS" 50
    for _probe in "$FAKE_SYSFS" "$RAW_FILE" "$PCT_FILE"; do printf '80\n' > "$_probe"; done
    export STUB_GNOME_ACTIVE=true
    run_fn handle_blank
    wait 2> /dev/null || true
    assert_file "deferred $_fault: next blank saved 80" "$STATE_FILE" 80
    export STUB_GNOME_ACTIVE=false
    run_fn handle_unblank
    wait 2> /dev/null || true
    assert_file "deferred $_fault: next wake restored 80" "$FAKE_SYSFS" 80
done

# Retry the decision at the actual writer, after slow Get and failed Set.
_orig_get="$(declare -f gsd_get_pct)"
_orig_verify="$(declare -f verify_brightness)"
for _event in activity expired fallback; do
    reset_case
    arm_idle_dim
    s3_enter_dim_50
    export STUB_IDLETIME_FILE="$TMP_DIR/idle-change" C640_KBD_MONOTONIC_FILE="$FAKE_UPTIME"
    printf '151000\n' > "$STUB_IDLETIME_FILE"
    printf '1.0 0\n' > "$FAKE_UPTIME"
    if [ "$_event" = fallback ]; then
        export STUB_GSD_NOOP=1
        verify_brightness() {
            printf '0\n' > "$STUB_IDLETIME_FILE"
            return 1
        }
    else
        gsd_get_pct() {
            if [ "$_event" = activity ]; then
                printf '0\n' > "$STUB_IDLETIME_FILE"
            else
                printf '10.0 0\n' > "$FAKE_UPTIME"
            fi
            echo 50
        }
    fi
    run_fn sample_brightness_once
    assert_file "backend $_event: no stale correction" "$FAKE_SYSFS" 50
    assert_eq "backend $_event: no fallback" 0 "$(grep -c UPower "$SET_LOG" || true)"
    if [ "$_event" = fallback ]; then
        assert_eq "backend fallback: first write attempted" 1 "$(grep -c Properties.Set "$SET_LOG" || true)"
    else
        assert_eq "backend $_event: no initial write" 0 "$(grep -c Properties.Set "$SET_LOG" || true)"
        assert_absent "backend $_event: no sentinel" "$SELF_WRITE_SENTINEL_FILE"
    fi
    eval "$_orig_get"
    eval "$_orig_verify"
    unset STUB_IDLETIME_FILE
done

reset_case
write_state 50
_orig_lock="$(declare -f _acquire_write_lock)"
declare -f _acquire_write_lock | sed '1s/^_acquire_write_lock ()/real_lock_resume ()/' > "$TMP_DIR/resume-lock.def"
# shellcheck disable=SC1090
source "$TMP_DIR/resume-lock.def"
_acquire_write_lock() {
    real_lock_resume || return 1
    if [ -f "$RESTORE_PENDING_FILE" ]; then export STUB_GNOME_ACTIVE=true; fi
}
assert_eq "restore reblank at lock: defer" 2 "$(run_fn_rc restore_state)"
assert_file "restore reblank at lock: saved value recovered" "$STATE_FILE" 50
assert_absent "restore reblank at lock: no PENDING" "$RESTORE_PENDING_FILE"
assert_eq "restore reblank at lock: no write" 0 "$(grep -c . "$SET_LOG" || true)"
eval "$_orig_lock"

# Drop foreground between sysfs failure and ectool, and between ectool
# and its elevated retry.
for _step in sysfs ectool; do
    reset_case
    export C640_KBD_FORCE_LEGACY=1
    if [ "$_step" = sysfs ]; then chmod 444 "$FAKE_SYSFS"; else rm -f "$FAKE_SYSFS"; fi
    sudo() {
        if [ "$2" = tee ]; then
            touch "$TMP_DIR/switched-legacy"
        else
            echo elevated >> "$SET_LOG"
        fi
        return 1
    }
    ectool() {
        echo direct >> "$SET_LOG"
        touch "$TMP_DIR/switched-legacy"
        return 1
    }
    _session_status() {
        if [ -e "$TMP_DIR/switched-legacy" ]; then echo inactive; else echo active; fi
    }
    run_fn set_brightness 30
    assert_present "legacy $_step: switch occurred" "$TMP_DIR/switched-legacy"
    assert_eq "legacy $_step: no elevated retry" 0 "$(grep -c elevated "$SET_LOG" || true)"
    if [ "$_step" = sysfs ]; then
        assert_eq "legacy sysfs: no ectool retry" 0 "$(grep -c direct "$SET_LOG" || true)"
        chmod 644 "$FAKE_SYSFS"
    fi
    rm -f "$TMP_DIR/switched-legacy"
    unset -f sudo ectool
    eval "$_orig_status"
done

# A wake at exactly a zero target does not prove a missed restore OR a
# manual off. Wait for positive evidence and retain the only recovery copy.
reset_case
arm_idle_dim
export STUB_IDLE_BRIGHTNESS=0
s3_enter_dim_50
run_fn sample_brightness_once
assert_file "zero target: dimmed" "$FAKE_SYSFS" 0
export STUB_IDLETIME_MS=0
run_fn sample_brightness_once
run_fn sample_brightness_once
assert_log_matches "zero target: ambiguity visible" "$DAEMON_ERR" 'ambiguous zero'
run_fn sample_brightness_once
assert_file "zero target: remains off" "$FAKE_SYSFS" 0
assert_file "zero target: only recovery copy retained" "$IDLE_DIM_FILE" '50 exit'
assert_absent "zero target: no false manual off" "$LAST_USER_FILE"
assert_eq "zero target: blank respects off" 0 "$(compute_save_brightness 2> /dev/null)"
printf '50\n' > "$PCT_FILE"
run_fn sample_brightness_once
assert_file "zero target: positive restore repaired" "$FAKE_SYSFS" 50
assert_absent "zero target: verified restore retired" "$IDLE_DIM_FILE"

# An old entry mtime does not mean the user stopped idling long ago.
reset_case
arm_idle_dim
s3_enter_dim_50
run_fn sample_brightness_once
touch -d '1 hour ago' "$IDLE_DIM_FILE"
export STUB_IDLETIME_MS=0
run_fn seed_last_user_from_current
assert_file "restart: exact idle target retains old entry" "$IDLE_DIM_FILE" "50 dim"
run_fn sample_brightness_once
run_fn sample_brightness_once
assert_file "restart: matched target repaired" "$FAKE_SYSFS" 50

reset_case
s3_arm_retry
run_fn schedule_restore_retries 5 0.5
wait 2> /dev/null || true
assert_present "opt-out: deferred pin established" "$IDLE_DIM_FILE.deferred"
touch "$IDLE_DIM_FILE.uncertain" "$IDLE_DIM_FILE.previous"
export C640_KBD_ENABLE_IDLE_DIM=0 STUB_SESSION_ACTIVE=false
run_fn sample_brightness_once
for _part in deferred deferred-gen uncertain previous; do
    assert_absent "opt-out: retired $_part" "$IDLE_DIM_FILE.$_part"
done
assert_file "opt-out: preserves ordinary STATE" "$STATE_FILE" 50
export C640_KBD_ENABLE_IDLE_DIM=1 STUB_SESSION_ACTIVE=true STUB_IDLETIME_MS=0
run_fn sample_brightness_once
wait 2> /dev/null || true
assert_eq "opt-out: no resurrected retry on re-enable" 0 "$(grep -c . "$SET_LOG" || true)"
run_fn handle_unblank
wait 2> /dev/null || true
assert_file "opt-out: ordinary recovery still works" "$FAKE_SYSFS" 50

# Failed rollback and interrupted publication both recover a verified
# inode. A stale, unpaired .previous is never valid recovery.
for _recovery in retry restart; do
    reset_case
    arm_idle_dim
    s3_enter_dim_50
    run_fn sample_brightness_once
    export STUB_IDLETIME_MS=0
    if [ "$_recovery" = retry ]; then
        STUB_DIM_CORRUPT=1
        STUB_ROLLBACK_FAIL=1
        run_fn sample_brightness_once
        STUB_ROLLBACK_FAIL=0
    else
        _write_pending_dim_backup
        printf 'broken\n' > "$TMP_DIR/broken"
        mv -Tf "$TMP_DIR/broken" "$IDLE_DIM_FILE"
    fi
    assert_file "interrupted $_recovery: primary invalid" "$IDLE_DIM_FILE" broken
    assert_eq "interrupted $_recovery: reader sees 50" 50 "$(_read_idle_dim_pre_dim)"
    if [ "$_recovery" = restart ]; then run_fn seed_last_user_from_current; fi
    run_fn sample_brightness_once
    assert_file "interrupted $_recovery: valid exit" "$IDLE_DIM_FILE" '50 exit'
    assert_absent "interrupted $_recovery: rollback completed" "$IDLE_DIM_FILE.rollback"
    run_fn sample_brightness_once
    assert_file "interrupted $_recovery: LED restored" "$FAKE_SYSFS" 50
done
reset_case
arm_idle_dim
printf '70 dim\n' > "$IDLE_DIM_FILE.previous"
export STUB_GEN_MV_FAIL=1 STUB_GEN_MV_FAIL_DEST="$IDLE_DIM_FILE"
s3_enter_dim_50
assert_absent "unpaired stale backup cannot revive" "$IDLE_DIM_FILE"

# Recovery can run before the next sampler tick. Do not lose a newer
# corroborated user choice to an unfinished or newly pinned transfer.
for _event in blank restart short zero; do
    reset_case
    s3_arm_retry
    if [ "$_event" = short ]; then rm -f "$IDLE_DIM_FILE"; fi
    if [ "$_event" = blank ]; then ln() { return 1; }; fi
    if [ "$_event" = zero ]; then export STUB_IDLE_BRIGHTNESS=0; fi
    run_fn schedule_restore_retries 5 0.5
    wait 2> /dev/null || true
    unset -f ln || true
    _want=40
    if [ "$_event" = zero ]; then
        run_fn sample_brightness_once
        _want=0
    fi
    export STUB_IDLETIME_MS=0
    for _probe in "$FAKE_SYSFS" "$RAW_FILE" "$PCT_FILE"; do printf '%s\n' "$_want" > "$_probe"; done
    case "$_event" in
        restart | short)
            run_fn seed_last_user_from_current
            run_fn sample_brightness_once
            wait 2> /dev/null || true
            assert_file "$_event with pin: no stale retry" "$FAKE_SYSFS" 40
            run_fn sample_brightness_once
            assert_absent "$_event with pin: retired after verification" "$STATE_FILE"
            ;;
        zero)
            run_fn sample_brightness_once
            run_fn sample_brightness_once
            ;;
    esac
    export STUB_GNOME_ACTIVE=true
    run_fn handle_blank
    wait 2> /dev/null || true
    assert_file "pending transfer $_event: saved choice" "$STATE_FILE" "$_want"
    export STUB_GNOME_ACTIVE=false
    run_fn handle_unblank
    wait 2> /dev/null || true
    assert_file "pending transfer $_event: restored choice" "$FAKE_SYSFS" "$_want"
done

reset_case
arm_idle_dim
s3_enter_dim_50
run_fn sample_brightness_once
_write_pending_dim_backup
printf '50 exit\n' > "$TMP_DIR/new-phase"
mv -Tf "$TMP_DIR/new-phase" "$IDLE_DIM_FILE"
_orig_backup="$(declare -f _dim_backup_valid)"
declare -f _dim_backup_valid | sed '1s/^_dim_backup_valid ()/real_backup_79 ()/' > "$TMP_DIR/backup.def"
# shellcheck disable=SC1090
source "$TMP_DIR/backup.def"
_dim_backup_valid() {
    real_backup_79 "$@" || return 1
    rm -f "$IDLE_DIM_FILE.rollback" "$IDLE_DIM_FILE.previous"
}
assert_eq "phase read: concurrent commit retains pre-dim" 50 "$(compute_save_brightness)"
eval "$_orig_backup"

# A user manager may have neither XDG variable. Never use the host logind
# in these fixtures.
cat > "$STUB_DIR/loginctl" << 'EOF_LOGIND'
#!/usr/bin/env bash
case "$1" in
    show-seat)
        [ "$2" = seat0 ] || exit 1
        if [ "$SESSION_CASE" = ambiguous ]; then echo '1 2'; else echo 23; fi
        ;;
    show-session)
        [ "$2" = 23 ] || exit 1
        user="$UID" active=yes seat=seat0 remote=no type=wayland desktop=KDE
        case "$SESSION_CASE" in
            foreign) user=$((UID + 1)) ;;
            remote) remote=yes ;;
            inactive) active=no ;;
            tty) type=tty ;;
            other) seat=seat1 ;;
            gnome) desktop=GNOME ;;
        esac
        printf 'User=%s\nActive=%s\nSeat=%s\nRemote=%s\nType=%s\nDesktop=%s\nClass=user\n' "$user" "$active" "$seat" "$remote" "$type" "$desktop"
        ;;
    *) exit 1 ;;
esac
EOF_LOGIND
chmod +x "$STUB_DIR/loginctl"
for SESSION_CASE in active stale foreign remote inactive tty other gnome ambiguous; do
    reset_case
    unset XDG_SESSION_ID XDG_CURRENT_DESKTOP
    export SESSION_CASE STUB_SESSION_ACTIVE=fail C640_KBD_ENABLE_IDLE_DIM=0
    if [ "$SESSION_CASE" = stale ]; then export XDG_SESSION_ID=17; fi
    for _probe in "$FAKE_SYSFS" "$RAW_FILE" "$PCT_FILE"; do printf '40\n' > "$_probe"; done
    run_fn sample_brightness_once
    export STUB_GNOME_ACTIVE=fail STUB_FDO_ACTIVE=true
    run_fn handle_blank
    wait 2> /dev/null || true
    if [ "$SESSION_CASE" = active ]; then
        assert_file "legacy local: sampled" "$LAST_USER_FILE" 40
        assert_file "legacy local: blanked" "$FAKE_SYSFS" 0
        export STUB_FDO_ACTIVE=false
        run_fn handle_unblank
        wait 2> /dev/null || true
        assert_file "legacy local: unblanked" "$FAKE_SYSFS" 40
    else
        assert_absent "legacy $SESSION_CASE: no sample" "$LAST_USER_FILE"
        assert_absent "legacy $SESSION_CASE: no state" "$STATE_FILE"
        assert_eq "legacy $SESSION_CASE: no write" 0 "$(grep -c . "$SET_LOG" || true)"
    fi
done

# Ignore queued ActiveChanged(true) signals that arrive after unlock.
# Neither an off display nor a missing Mutter provider can authorize it.
for _mode in on off unknown; do
    reset_case
    set_display_power "$_mode"
    for _probe in "$FAKE_SYSFS" "$RAW_FILE" "$PCT_FILE"; do printf '40\n' > "$_probe"; done
    assert_eq "late blank $_mode: ignored" 0 "$(run_fn_rc handle_blank)"
    assert_absent "late blank $_mode: no snapshot" "$STATE_FILE"
    assert_absent "late blank $_mode: no lock witness" "$STATE_FILE.locked"
    assert_file "late blank $_mode: remains lit" "$FAKE_SYSFS" 40
    assert_eq "late blank $_mode: no backend writes" 0 "$(grep -c . "$SET_LOG" || true)"
done

# One transient timeout gets one new transaction without another signal.
for _stage in entry save write backend; do
    for _answer in active inactive unknown; do
        reset_case
        set_display_power off
        for _probe in "$FAKE_SYSFS" "$RAW_FILE" "$PCT_FILE"; do printf '40\n' > "$_probe"; done
        (
            guard_blank() { :; }
            sleep() {
                [ "$1" = 0.2 ] || return 0
                (flock -n 201 && flock -n 202 && flock -u 202 && flock -u 201) 201> "$STATE_LOCK" 202> "$WRITE_LOCK" || exit 1
                echo retry >> "$TMP_DIR/retries-$_stage-$_answer"
                if [ ! -f "$STATE_FILE" ]; then
                    for _probe in "$FAKE_SYSFS" "$RAW_FILE" "$PCT_FILE"; do printf '50\n' > "$_probe"; done
                fi
            }
            screensaver_tristate() {
                if [ -s "$STUB_ACTIVE_SEQ_FILE" ]; then
                    echo "$_answer"
                elif [ "$_stage" = entry ] \
                    || { [ "$_stage" = save ] && [ "${kbd_probe_timeout:-}" = 0.15 ]; } \
                    || { [ "$_stage" = write ] && [ -f "$STATE_FILE.locked" ]; } \
                    || { [ "$_stage" = backend ] && [ "${display_write_kind:-}" = blank ]; }; then
                    echo timeout > "$STUB_ACTIVE_SEQ_FILE"
                    echo unknown
                else
                    echo active
                fi
            }
            handle_blank
        ) 2> "$DAEMON_ERR" || bad "$_stage $_answer: retry failed or lock held"
        assert_file "$_stage $_answer: exactly one retry" "$TMP_DIR/retries-$_stage-$_answer" retry
        if [ "$_stage" = write ] || [ "$_stage" = backend ]; then
            assert_log_matches "$_stage $_answer: post-save diagnosis" "$DAEMON_ERR" 'ScreenSaver unknown after save'
            assert_file "$_stage $_answer: first-wins snapshot retained" "$STATE_FILE" 40
        elif [ "$_answer" = active ]; then
            assert_file "$_stage: fresh sample" "$STATE_FILE" 50
        else
            assert_absent "$_stage $_answer: no snapshot" "$STATE_FILE"
        fi
        if [ "$_answer" = active ]; then
            assert_file "$_stage: recovered without signal" "$FAKE_SYSFS" 0
        else
            assert_eq "$_stage $_answer: no writes" 0 "$(grep -c . "$SET_LOG" || true)"
        fi
    done
done

reset_case
set_display_power off
export STUB_GNOME_ACTIVE=true
for _probe in "$FAKE_SYSFS" "$RAW_FILE" "$PCT_FILE"; do printf '40\n' > "$_probe"; done
mkdir "$STATE_FILE.locked"
(
    handle_blank || :
    handle_blank || :
) 2> "$DAEMON_ERR"
rmdir "$STATE_FILE.locked"
assert_file "link failure: saved" "$STATE_FILE" 40
assert_file "link failure: still lit" "$FAKE_SYSFS" 40
assert_eq "link failure: warn once" 1 "$(grep -c 'cannot link .locked witness' "$DAEMON_ERR" || true)"
assert_eq "link failure: truthful warning" 0 "$(grep -c 'brightness NOT saved' "$DAEMON_ERR" || true)"

# A separate idle worker can try unblank while the ScreenSaver monitor
# publishes STATE. The monitor processes its inactive edge after handle_blank.
# Keep the publish and ownership link together without a second D-Bus probe.
for _after_save in inactive unknown; do
    reset_case
    set_display_power off
    for _probe in "$FAKE_SYSFS" "$RAW_FILE" "$PCT_FILE"; do printf '40\n' > "$_probe"; done
    (
        dbus-monitor() {
            echo 'boolean true'
            if [ "$_after_save" = inactive ]; then echo 'boolean false'; fi
        }
        mv() {
            command mv "$@" || return 1
            if [ "${!#}" = "$STATE_FILE" ] && [ ! -s "$STUB_ACTIVE_SEQ_FILE" ]; then
                echo "$_after_save" > "$STUB_ACTIVE_SEQ_FILE"
                (handle_unblank) 2> "$TMP_DIR/idle-unblank-$_after_save"
            fi
        }
        screensaver_tristate() {
            if [ ! -s "$STUB_ACTIVE_SEQ_FILE" ]; then
                echo active
                return
            fi
            if [ -f "$STATE_FILE" ] && [ ! "$STATE_FILE" -ef "$STATE_FILE.locked" ]; then
                : > "$TMP_DIR/unclaimed-$_after_save"
            fi
            echo "$_after_save"
        }
        monitor_screensaver_dbus_monitor
    ) 2> "$DAEMON_ERR" || bad "publish $_after_save: monitor failed"
    assert_log_matches "publish $_after_save: reason" "$DAEMON_ERR" "ScreenSaver $_after_save after save"
    assert_log_matches "publish $_after_save: competing activity deferred" "$TMP_DIR/idle-unblank-$_after_save" 'state lock busy'
    assert_absent "publish $_after_save: no probe before ownership" "$TMP_DIR/unclaimed-$_after_save"
    assert_eq "publish $_after_save: no late blank" 0 "$(grep -c 'int32 0' "$SET_LOG" || true)"
    assert_file "publish $_after_save: LED remains lit" "$FAKE_SYSFS" 40
    if [ "$_after_save" = inactive ]; then
        assert_absent "publish inactive: queued unlock consumed snapshot" "$STATE_FILE"
        assert_absent "publish inactive: restore finalized" "$RESTORE_PENDING_FILE"
    else
        assert_file "publish unknown: snapshot retained" "$STATE_FILE" 40
        if [ "$STATE_FILE" -ef "$STATE_FILE.locked" ]; then
            ok "publish unknown: ownership retained"
        else
            bad "publish unknown: missing ownership"
        fi
    fi
done

# Revoke an initially valid edge during lock acquisition, backend preparation
# or a failed readback. Only calls preceding the unlock may reach a writer.
for _race in save takeover write gsd mode unlock-mode snapshot repair direct sysfs ectool sudo; do
    reset_case
    set_display_power off
    export STUB_GSD_NOOP=1 STUB_UPOWER_NOOP=1 STUB_ECTOOL_FAIL=1
    for _probe in "$FAKE_SYSFS" "$RAW_FILE" "$PCT_FILE"; do printf '40\n' > "$_probe"; done
    if [ "$_race" = takeover ]; then write_state 0; fi
    (
        screensaver_tristate() {
            # A slow GetActive may still report active after a new save.
            if [ "$_race" = mode ] && [ "${display_write_kind:-}" = blank ]; then
                set_display_power on
                echo mode > "$STUB_ACTIVE_SEQ_FILE"
                echo active
            elif [ "$_race" = snapshot ] && [ "${display_write_kind:-}" = blank ]; then
                write_state 50
                echo snapshot > "$STUB_ACTIVE_SEQ_FILE"
                echo active
            elif [ -s "$STUB_ACTIVE_SEQ_FILE" ]; then
                echo inactive
            else
                echo active
            fi
        }
        if [ "$_race" = unlock-mode ]; then
            _locked_display_mode() {
                if [ "${display_write_kind:-}" = blank ]; then
                    echo unlock-mode > "$STUB_ACTIVE_SEQ_FILE"
                fi
                echo off
            }
        fi
        unlock_at() {
            if [ "$1" = "$_race" ]; then echo "$1" > "$STUB_ACTIVE_SEQ_FILE"; fi
        }
        flock() {
            command flock "$@" || return 1
            case "${!#}" in
                200)
                    unlock_at save
                    unlock_at takeover
                    ;;
                209) unlock_at write ;;
            esac
        }
        gsd_get_pct() {
            if [ "${display_write_kind:-}" = blank ]; then unlock_at gsd; fi
            echo 40
        }
        verify_brightness() {
            case "$(grep -c UPower.SetBrightness "$SET_LOG" || true)" in
                0) unlock_at repair ;;
                1) unlock_at direct ;;
                2)
                    unlock_at sysfs
                    if [ "$_race" = ectool ] || [ "$_race" = sudo ]; then
                        SYSFS_BRIGHTNESS="$TMP_DIR/missing-sysfs"
                        unlock_at ectool
                    fi
                    ;;
            esac
            return 1
        }
        ectool() {
            unlock_at sudo
            command ectool "$@"
        }
        handle_blank || exit 1
        wait
    ) 2> "$DAEMON_ERR" || bad "unlock before $_race: unexpected failure"
    assert_file "unlock before $_race: race reached" "$STUB_ACTIVE_SEQ_FILE" "$_race"
    case "$_race" in
        save | takeover)
            assert_absent "unlock before $_race: no lock witness" "$STATE_FILE.locked"
            assert_absent "unlock before $_race: no cache update" "$LAST_USER_FILE"
            if [ "$_race" = save ]; then
                assert_absent "unlock before save: no snapshot" "$STATE_FILE"
            else
                assert_file "unlock before takeover: preserve idle zero" "$STATE_FILE" 0
            fi
            ;;
        snapshot) assert_file "final ScreenSaver probe: keep replacement" "$STATE_FILE" 50 ;;
        *) assert_file "unlock before $_race: retain snapshot for unblank" "$STATE_FILE" 40 ;;
    esac
    case "$_race" in
        save | takeover | write | gsd | mode | unlock-mode | snapshot) _expect=0 ;;
        repair) _expect=1 ;;
        direct) _expect=2 ;;
        *) _expect=3 ;;
    esac
    assert_eq "unlock before $_race: authorized D-Bus calls" "$_expect" "$(grep -c . "$SET_LOG" || true)"
    if [ "$_race" = sudo ]; then _expect=1; else _expect=0; fi
    assert_eq "unlock before $_race: authorized ectool calls" "$_expect" "$(grep -c pwmsetkblight "$STUB_ECTOOL_LOG" || true)"
    assert_file "unlock before $_race: LED remains lit" "$FAKE_SYSFS" 40
done

# Locked-screen display power transitions (Issue #69 stage 1).  These cases
# use the busctl stub above, fake sysfs, and the existing ScreenSaver/session
# stubs; no host D-Bus or physical keyboard backlight is touched.
reset_case
set_display_power on
export STUB_GNOME_ACTIVE=true STUB_FDO_ACTIVE=false
export STUB_SESSION_ACTIVE=true C640_KBD_ENABLE_IDLE_DIM=0
printf '40\n' > "$STATE_FILE"
for _probe in "$FAKE_SYSFS" "$RAW_FILE" "$PCT_FILE"; do printf '0\n' > "$_probe"; done
run_fn sample_brightness_once
assert_file "locked display on: saved light restored for password entry" "$FAKE_SYSFS" 40
assert_file "locked display on: restore state remains available" "$STATE_FILE" 40

# handle_blank must save the user choice but keep it lit when GNOME is locked
# and Mutter reports that the display is on (the lock screen needs the light).
reset_case
set_display_power on
export STUB_GNOME_ACTIVE=true STUB_FDO_ACTIVE=false STUB_SESSION_ACTIVE=true
assert_absent "locked blank starts without a restore state" "$STATE_FILE"
for _probe in "$FAKE_SYSFS" "$RAW_FILE" "$PCT_FILE"; do printf '40\n' > "$_probe"; done
run_fn handle_blank
wait 2> /dev/null || true
assert_file "locked display on: blank event preserves the lit keyboard" "$FAKE_SYSFS" 40
assert_file "locked display on: blank event saved the choice" "$STATE_FILE" 40

# A later display-off transition must shut the keyboard light again while
# keeping the original saved brightness for the next wake.
set_display_power off
run_fn sample_brightness_once
assert_file "locked display off: keyboard light is shut" "$FAKE_SYSFS" 0
assert_file "locked display off: saved choice survives" "$STATE_FILE" 40
set_display_power on
run_fn sample_brightness_once
assert_file "locked display on again: saved light returns" "$FAKE_SYSFS" 40
assert_file "locked display on again: state still survives" "$STATE_FILE" 40
set_display_power off
run_fn sample_brightness_once
assert_file "repeated locked display toggle: light shuts again" "$FAKE_SYSFS" 0
set_display_power on
run_fn sample_brightness_once
assert_file "repeated locked display toggle: final wake relights keyboard" "$FAKE_SYSFS" 40

# The periodic blank path must not launch a redundant force-off guard while
# the display is awake, even if ScreenSaver remains active.
set_display_power on
for _probe in "$FAKE_SYSFS" "$RAW_FILE" "$PCT_FILE"; do printf '40\n' > "$_probe"; done
: > "$SET_LOG"
_C640_BLANK_COOLDOWN=3
run_fn _blank_periodic_enforce
assert_file "periodic locked awake: physical brightness is untouched" "$FAKE_SYSFS" 40
assert_eq "periodic locked awake: no write/guard was armed" 0 "$(grep -c . "$SET_LOG" || true)"
assert_eq "periodic locked awake: cooldown is reset" 0 "$_C640_BLANK_COOLDOWN"

export STUB_GNOME_ACTIVE=false
run_fn handle_unblank
assert_file "explicit unlock: saved choice remains restored" "$FAKE_SYSFS" 40
assert_absent "explicit unlock: state is consumed" "$STATE_FILE"

# A delayed guard armed while the display is off must re-check Mutter after
# sleeping; waking the lock screen cancels the zero write.
reset_case
set_display_power off
export STUB_GNOME_ACTIVE=true STUB_SESSION_ACTIVE=true
printf '40\n' > "$STATE_FILE"
for _probe in "$FAKE_SYSFS" "$RAW_FILE" "$PCT_FILE"; do printf '40\n' > "$_probe"; done
start_gated_guard guard_blank
assert_eq "locked display delayed guard: both delays armed" "0.25,1.0," "$GUARD_STARTED"
set_display_power on
: > "${STUB_SLEEP_RELEASE}.0.25"
: > "${STUB_SLEEP_RELEASE}.1.0"
wait 2> /dev/null || true
export STUB_SLEEP_MODE=fast
assert_file "locked display delayed guard: awake screen cancels zero" "$FAKE_SYSFS" 40
assert_file "locked display delayed guard: saved state remains" "$STATE_FILE" 40

# A saved manual-off value is valid.  Waking the display must keep it off and
# must not consume the state record.
reset_case
set_display_power on
export STUB_GNOME_ACTIVE=true STUB_SESSION_ACTIVE=true
printf '0\n' > "$STATE_FILE"
for _probe in "$FAKE_SYSFS" "$RAW_FILE" "$PCT_FILE"; do printf '40\n' > "$_probe"; done
run_fn sample_brightness_once
assert_file "locked display on: saved manual zero is restored" "$FAKE_SYSFS" 0
assert_file "locked display on: saved manual zero remains" "$STATE_FILE" 0
set_display_power off
for _probe in "$FAKE_SYSFS" "$RAW_FILE" "$PCT_FILE"; do printf '40\n' > "$_probe"; done
run_fn sample_brightness_once
assert_file "locked display off: saved manual zero stays off" "$FAKE_SYSFS" 0
assert_file "locked display off: zero state remains" "$STATE_FILE" 0

# Unknown Mutter replies do not authorize the new reconcile write.  Existing
# handle_blank policy still saves and blanks, so unavailable Mutter is safe.
reset_case
set_display_power unknown
export STUB_GNOME_ACTIVE=true STUB_SESSION_ACTIVE=true
printf '40\n' > "$STATE_FILE"
for _probe in "$FAKE_SYSFS" "$RAW_FILE" "$PCT_FILE"; do printf '0\n' > "$_probe"; done
run_fn _locked_display_reconcile
assert_file "unknown display state: reconcile leaves LED alone" "$FAKE_SYSFS" 0
for _probe in "$FAKE_SYSFS" "$RAW_FILE" "$PCT_FILE"; do printf '40\n' > "$_probe"; done
run_fn handle_blank
wait 2> /dev/null || true
assert_file "unknown display state: legacy blank shuts light" "$FAKE_SYSFS" 0
assert_file "unknown display state: legacy blank preserves saved choice" "$STATE_FILE" 40

# Background sessions cannot invoke the locked-display restore.
reset_case
set_display_power on
export STUB_GNOME_ACTIVE=true STUB_SESSION_ACTIVE=false
printf '40\n' > "$STATE_FILE"
for _probe in "$FAKE_SYSFS" "$RAW_FILE" "$PCT_FILE"; do printf '0\n' > "$_probe"; done
run_fn sample_brightness_once
assert_file "background session: locked display does not restore" "$FAKE_SYSFS" 0
assert_file "background session: saved choice is retained" "$STATE_FILE" 40

# The locked-display path must leave the independent resume handoff and idle
# dim snapshot intact for their existing owners.
reset_case
set_display_power on
export STUB_GNOME_ACTIVE=true STUB_SESSION_ACTIVE=true
printf '40\n' > "$STATE_FILE"
printf '50 exit\n' > "$IDLE_DIM_FILE"
printf 'resume-token\n' > "$HANDOFF_RESUME_FILE"
for _probe in "$FAKE_SYSFS" "$RAW_FILE" "$PCT_FILE"; do printf '0\n' > "$_probe"; done
run_fn _locked_display_reconcile
assert_file "resume snapshot: locked reconcile restores brightness" "$FAKE_SYSFS" 40
assert_file "resume snapshot: handoff remains for resume owner" "$HANDOFF_RESUME_FILE" resume-token
assert_file "dim snapshot: locked reconcile preserves idle record" "$IDLE_DIM_FILE" "50 exit"
assert_file "resume/dim snapshot: ordinary state remains" "$STATE_FILE" 40

# Exercise every Mutter mode and a failed D-Bus query.  Modes 1/2/3 all mean
# display off; command failure and malformed values remain unknown.
set_display_power off
assert_eq "PowerSaveMode 1 maps to off" off "$(_display_power_state)"
set_display_power off2
assert_eq "PowerSaveMode 2 maps to off" off "$(_display_power_state)"
set_display_power off3
assert_eq "PowerSaveMode 3 maps to off" off "$(_display_power_state)"
set_display_power fail
assert_eq "failed display-power query maps to unknown" unknown "$(_display_power_state)"

# Exercise the polling loop with the actual typed gdbus representation and
# typed gsettings delay. Sleep advances the fake idle clock and terminates
# the isolated loop after its idle and active edges.
reset_case
export STUB_IDLE_DELAY=300 STUB_IDLETIME_FILE="$TMP_DIR/poll-idletime"
printf 'uint64 350000\n' > "$STUB_IDLETIME_FILE"
(
    timeout() {
        if [ "$2" = gdbus ] && [ "$3" = introspect ]; then
            printf 'GetIdletime\n'
        else
            command timeout "$@"
        fi
    }
    handle_blank() { printf 'blank\n' >> "$TMP_DIR/poll-edges"; }
    handle_unblank() { printf 'unblank\n' >> "$TMP_DIR/poll-edges"; }
    sleep() {
        [ "$1" = 5 ] || return 0
        if [ -f "$TMP_DIR/poll-advanced" ]; then exit 0; fi
        : > "$TMP_DIR/poll-advanced"
        printf 'uint64 1000\n' > "$STUB_IDLETIME_FILE"
    }
    idle_poll_loop
) 2> "$DAEMON_ERR"
assert_eq "typed idle polling: threshold crossing and activity" "$(printf 'blank\nunblank')" "$(cat "$TMP_DIR/poll-edges" 2> /dev/null || true)"
unset STUB_IDLETIME_FILE

# Simulate a session query which needs more than 0.3 seconds without
# introducing wall-clock sleeps. A short display budget must not shorten the
# existing GNOME or logind foreground authorization budget.
for _slow in gnome legacy; do
    reset_case
    set_display_power off
    export STUB_GNOME_ACTIVE=true STUB_SESSION_ACTIVE=true
    if [ "$_slow" = legacy ]; then
        unset XDG_SESSION_ID XDG_CURRENT_DESKTOP
        export SESSION_CASE=active STUB_SESSION_ACTIVE=fail STUB_GNOME_ACTIVE=fail STUB_FDO_ACTIVE=true
    fi
    timeout() {
        case "$*" in
            *SessionIsActive* | *loginctl*) [ "$1" != 0.3 ] || return 124 ;;
        esac
        command timeout "$@"
    }
    run_fn handle_blank
    wait 2> /dev/null || true
    assert_file "slow $_slow foreground: blank succeeds" "$FAKE_SYSFS" 0
    assert_present "slow $_slow foreground: snapshot retained" "$STATE_FILE"
    unset -f timeout
done

# IdleMonitor's caller must preserve ordinary idle blanking when no lock is
# active, while an active lock with a lit display stays lit.
for _ss in active inactive unknown; do
    reset_case
    set_display_power on
    export STUB_SESSION_ACTIVE=true
    case "$_ss" in
        active) export STUB_GNOME_ACTIVE=true STUB_FDO_ACTIVE=false ;;
        inactive) export STUB_GNOME_ACTIVE=false STUB_FDO_ACTIVE=false ;;
        unknown) export STUB_GNOME_ACTIVE=fail STUB_FDO_ACTIVE=fail ;;
    esac
    for _probe in "$FAKE_SYSFS" "$RAW_FILE" "$PCT_FILE"; do printf '40\n' > "$_probe"; done
    STUB_IDLETIME_MS="uint64 305000" threshold=305000 run_fn handle_blank idle
    wait 2> /dev/null || true
    if [ "$_ss" = active ]; then _expect=40; else _expect=0; fi
    assert_file "idle blank $_ss: expected brightness" "$FAKE_SYSFS" "$_expect"
    assert_file "idle blank $_ss: snapshot retained" "$STATE_FILE" 40
done

# Exercise actual save, blank and restore across the poll-loop subprocess.
# An absent service, a timeout and an owned but silent service differ.
for _owner in absent timeout owned replaced locked locked-next resume off recovered finalize reidle returned \
    vanished vanished-timeout vanished-existing vanished-pending vanished-locked; do
    reset_case
    export STUB_SESSION_ACTIVE=true STUB_GNOME_ACTIVE=fail STUB_FDO_ACTIVE=fail
    # A service may disappear between a confirmed inactive blank and
    # activity. An existing snapshot is never the polling worker's own.
    if [[ "$_owner" = vanished* ]]; then
        export STUB_GNOME_ACTIVE=false
        if [ "$_owner" = vanished-existing ]; then write_state 40; fi
    fi
    export STUB_IDLE_DELAY=300 STUB_IDLETIME_FILE="$TMP_DIR/idle-loop-time"
    export C640_KBD_ENABLE_IDLE_DIM=0
    printf 'uint64 350000\n' > "$STUB_IDLETIME_FILE"
    set_display_power on
    for _probe in "$FAKE_SYSFS" "$RAW_FILE" "$PCT_FILE"; do printf '40\n' > "$_probe"; done
    (
        timeout() {
            case "$*" in
                *"gdbus introspect"*IdleMonitor*) echo GetIdletime ;;
                *NameHasOwner*)
                    case "$_owner" in
                        finalize | reidle | returned)
                            if [ "$_owner" = returned ] && [ "$tick" -ge 2 ]; then
                                echo 'b true'
                                return 0
                            fi
                            # Fail only after the restore Set has reached the LED.
                            if [ "$tick" = 1 ] && [ "$(cat "$FAKE_SYSFS")" = 40 ]; then
                                : > "$TMP_DIR/finalize-timeout-$_owner"
                                return 124
                            fi
                            echo 'b false'
                            ;;
                        recovered)
                            echo "$tick" >> "$TMP_DIR/recovery-probes"
                            [ "$tick" -ge 4 ] || return 124
                            echo 'b false'
                            ;;
                        vanished-timeout)
                            # Only the second provider query times out.
                            if [[ "$*" = *org.freedesktop.ScreenSaver ]]; then return 124; fi
                            echo 'b false'
                            ;;
                        timeout) return 124 ;;
                        owned) echo 'b true' ;;
                        *) echo 'b false' ;;
                    esac
                    ;;
                *) command timeout "$@" ;;
            esac
        }
        guard_blank() { :; }
        guard_unblank() { :; }
        tick=0
        sleep() {
            [ "$1" = 5 ] || return 0
            tick=$((tick + 1))
            if [ "$tick" = 1 ]; then
                cp "$FAKE_SYSFS" "$TMP_DIR/idle-dark-$_owner"
                printf 'uint64 1000\n' > "$STUB_IDLETIME_FILE"
                export STUB_GNOME_ACTIVE=fail
                case "$_owner" in
                    vanished-locked) ln -fT "$STATE_FILE" "$STATE_FILE.locked" ;;
                    vanished-pending) cp "$STATE_FILE" "$RESTORE_PENDING_FILE" ;;
                    replaced)
                        printf '40\n' > "$STATE_FILE.new"
                        mv "$STATE_FILE.new" "$STATE_FILE"
                        ;;
                    locked | locked-next) ln -fT "$STATE_FILE" "$STATE_FILE.$_owner" ;;
                    resume)
                        write_handoff_suspend 40
                        write_handoff_resume
                        ;;
                    off) set_display_power off ;;
                esac
            elif [ "$tick" = 2 ] && { [ "$_owner" = finalize ] || [ "$_owner" = reidle ] || [ "$_owner" = returned ]; }; then
                for _probe in "$FAKE_SYSFS" "$RAW_FILE" "$PCT_FILE"; do echo 70 > "$_probe"; done
                if [ "$_owner" != finalize ]; then echo 'uint64 305000' > "$STUB_IDLETIME_FILE"; fi
            elif [ "$_owner" = returned ]; then
                # A new owner is first silent, then active. Only an explicit
                # inactive response permits retirement and the next idle edge.
                case "$tick" in
                    3)
                        cp "$STATE_FILE" "$TMP_DIR/idle-returned-unknown"
                        export STUB_GNOME_ACTIVE=true
                        ;;
                    4)
                        cp "$STATE_FILE" "$TMP_DIR/idle-returned-active"
                        export STUB_GNOME_ACTIVE=false
                        ;;
                    5)
                        cp "$FAKE_SYSFS" "$TMP_DIR/idle-returned-dark"
                        echo 'uint64 1000' > "$STUB_IDLETIME_FILE"
                        ;;
                    6) exit 0 ;;
                esac
            elif [ "$tick" = 3 ] && [ "$_owner" = reidle ]; then
                cp "$FAKE_SYSFS" "$TMP_DIR/reidle-dark"
                echo 'uint64 1000' > "$STUB_IDLETIME_FILE"
            elif [ "$tick" -ge 10 ]; then
                exit 0
            fi
        }
        idle_poll_loop
    ) 2> "$DAEMON_ERR"
    if [ "$_owner" = vanished-existing ]; then
        # An inactive provider can disappear. Without an owned pin we
        # cannot recover, so leave the LED and unrelated snapshot alone.
        assert_file "idle $_owner: stays lit" "$TMP_DIR/idle-dark-$_owner" 40
        assert_file "idle $_owner: no unauthorized relight" "$FAKE_SYSFS" 40
        assert_file "idle $_owner: unrelated snapshot preserved" "$STATE_FILE" 40
        assert_eq "idle $_owner: no writes" 0 "$(grep -c . "$SET_LOG" || true)"
        continue
    fi
    assert_file "idle $_owner: turned off" "$TMP_DIR/idle-dark-$_owner" 0
    if [ "$_owner" = returned ]; then
        assert_present "idle new owner: timeout after restore" "$TMP_DIR/finalize-timeout-$_owner"
        assert_file "idle new owner: unknown retains snapshot" "$TMP_DIR/idle-returned-unknown" 40
        assert_file "idle new owner: active retains snapshot" "$TMP_DIR/idle-returned-active" 40
        assert_file "idle new owner: inactive permits second blank" "$TMP_DIR/idle-returned-dark" 0
        assert_file "idle new owner: restored new user choice" "$FAKE_SYSFS" 70
        assert_absent "idle new owner: consumed new snapshot" "$STATE_FILE"
    elif [ "$_owner" = reidle ]; then
        assert_present "idle reentry: timeout after restore" "$TMP_DIR/finalize-timeout-$_owner"
        assert_file "idle reentry: second blank" "$TMP_DIR/reidle-dark" 0
        assert_file "idle reentry: restored new user choice" "$FAKE_SYSFS" 70
        assert_absent "idle reentry: consumed new snapshot" "$STATE_FILE"
    elif [ "$_owner" = finalize ]; then
        assert_present "idle finalize: timeout after restore" "$TMP_DIR/finalize-timeout-$_owner"
        assert_file "idle finalize retry: preserves user change" "$FAKE_SYSFS" 70
        assert_eq "idle finalize retry: one blank and one restore" 2 "$(grep -c Properties.Set "$SET_LOG" || true)"
        assert_absent "idle finalize retry: consumes owned snapshot" "$STATE_FILE"
    elif [ "$_owner" = absent ] || [ "$_owner" = recovered ] || [ "$_owner" = vanished ]; then
        assert_file "idle $_owner: restored on activity" "$FAKE_SYSFS" 40
        assert_absent "idle $_owner: consumed owned snapshot" "$STATE_FILE"
        if [ "$_owner" = recovered ]; then
            assert_eq "idle outage: backoff preserves ownership" "1 2 3 9" "$(uniq "$TMP_DIR/recovery-probes" | paste -sd ' ')"
        fi
    else
        assert_file "idle $_owner: no unauthorized relight" "$FAKE_SYSFS" 0
        assert_file "idle $_owner: snapshot preserved" "$STATE_FILE" 40
    fi
done

# Idle blank failures slow down after three attempts. Activity at tick 9
# ends the cooldown. A deferral is still eligible on every idle sample.
for _fault in save write defer discard; do
    reset_case
    (
        tick=0
        timeout() {
            case "$*" in
                *"gdbus introspect"*IdleMonitor*) echo GetIdletime ;;
                *"gsettings get"*) echo 'uint32 300' ;;
                *) command timeout "$@" ;;
            esac
        }
        _idle_time_ms() { if [ "$tick" = 9 ]; then echo 1000; else echo 305000; fi; }
        sleep() {
            [ "$1" = 5 ] || return 0
            tick=$((tick + 1))
            if [ "$tick" = 13 ]; then exit 0; fi
        }
        compute_save_brightness() {
            echo "$tick" >> "$TMP_DIR/idle-attempts-$_fault"
            echo 40
        }
        guard_blank() { :; }
        case "$_fault" in
            save) save_state() { return 2; } ;;
            write) set_brightness() { return 1; } ;;
            defer | discard) _idle_blank_authorized() { return 1; } ;;
        esac
        if [ "$_fault" = discard ]; then
            flock() {
                if [ "$*" = "-n 200" ] && [ "$tick" -lt 9 ]; then return 1; fi
                command flock "$@"
            }
        fi
        idle_poll_loop
    ) 2> "$DAEMON_ERR"
    case "$_fault" in
        defer) _expect='0 1 2 3 4 5 6 7 8 10 11 12' ;;
        discard)
            _expect='0 10 11 12'
            assert_eq "idle discard: one warning during prolonged contention" 1 "$(grep -c 'idle: snapshot cleanup' "$DAEMON_ERR" || true)"
            ;;
        *) _expect='0 1 2 8 10 11 12' ;;
    esac
    assert_eq "idle $_fault: retry ticks across activity" "$_expect" "$(paste -sd ' ' "$TMP_DIR/idle-attempts-$_fault")"
done

# R85-04: let a real ScreenSaver blank save while the providerless Set
# has reached the LED but still owns WRITE_LOCK. Keep the idle worker's
# owner probes stale to require the atomic ownership transfer itself.
reset_case
set_display_power on
export STUB_GNOME_ACTIVE=fail STUB_FDO_ACTIVE=fail STUB_IDLETIME_MS="uint64 305000"
for _probe in "$FAKE_SYSFS" "$RAW_FILE" "$PCT_FILE"; do printf '40\n' > "$_probe"; done
(
    guard_blank() { :; }
    timeout() {
        case "$*" in
            *"gdbus introspect"*IdleMonitor*) echo GetIdletime ;;
            *NameHasOwner*) echo 'b false' ;;
            *Properties.Set*"<int32 40>"*)
                command timeout "$@" || return 1
                : > "$STUB_WLOCK_HELD"
                wait_for_file "$STUB_WLOCK_RELEASE"
                ;;
            *) command timeout "$@" ;;
        esac
    }
    sleep() {
        [ "$1" = 5 ] || return 0
        if [ "$STUB_IDLETIME_MS" = "uint64 1000" ]; then exit 0; fi
        export STUB_IDLETIME_MS="uint64 1000"
    }
    idle_poll_loop
) 2> "$DAEMON_ERR" &
_idle_pid=$!
wait_for_file "$STUB_WLOCK_HELD" || bad "idle handoff: activity Set did not start"
assert_file "idle handoff: backend reached LED" "$FAKE_SYSFS" 40
ln "$STATE_FILE" "$TMP_DIR/original-idle-state"
export STUB_GNOME_ACTIVE=true STUB_FDO_ACTIVE=false
(
    guard_blank() { :; }
    flock() {
        if [ "${!#}" = 209 ]; then : > "$TMP_DIR/blank-waiting"; fi
        command flock "$@"
    }
    handle_blank
) 2>> "$DAEMON_ERR" &
_blank_pid=$!
wait_for_file "$TMP_DIR/blank-waiting" || bad "idle handoff: blank did not reach WRITE_LOCK"
if [ "$TMP_DIR/original-idle-state" -ef "$STATE_FILE.locked" ]; then
    ok "idle handoff: first-wins claimed original inode before WRITE_LOCK"
else
    bad "idle handoff: missing atomic first-wins claim"
fi
: > "$STUB_WLOCK_RELEASE"
wait "$_idle_pid" || bad "idle handoff: activity worker failed"
wait "$_blank_pid" || bad "idle handoff: blank worker failed"
assert_file "idle handoff: finalize retained state" "$STATE_FILE" 40
set_display_power off
run_fn _locked_display_reconcile
assert_file "idle handoff: subsequent off" "$FAKE_SYSFS" 0
set_display_power on
run_fn _locked_display_reconcile
assert_file "idle handoff: subsequent on" "$FAKE_SYSFS" 40
assert_file "idle handoff: on retains state" "$STATE_FILE" 40
export STUB_GNOME_ACTIVE=false
run_fn handle_unblank
wait 2> /dev/null || true
assert_absent "idle handoff: unlock consumes snapshot" "$STATE_FILE"
assert_absent "idle handoff: unlock retires marker" "$STATE_FILE.locked"

# R85-06: change the typed tuple in the final backend Get or after a
# successful Set whose readback failed. An inconclusive probe must allow
# a fresh idle attempt, and activity must still recover a partial write.
for _race in activity malformed timeout busy fallback repin partial no-link open; do
    reset_case
    set_display_power on
    export STUB_GNOME_ACTIVE=fail STUB_FDO_ACTIVE=fail
    export STUB_IDLETIME_FILE="$TMP_DIR/idle-race-time"
    printf 'uint64 305000\n' > "$STUB_IDLETIME_FILE"
    for _probe in "$FAKE_SYSFS" "$RAW_FILE" "$PCT_FILE"; do printf '40\n' > "$_probe"; done
    (
        tick=0
        guard_blank() { :; }
        flock() {
            if [ "$_race" = busy ] && [ "$*" = "-n 200" ] && [ ! -e "$TMP_DIR/discard-busy" ]; then
                : > "$TMP_DIR/discard-busy"
                return 1
            fi
            command flock "$@"
        }
        timeout() {
            case "$*" in
                *"gdbus introspect"*IdleMonitor*) echo GetIdletime ;;
                *NameHasOwner*) echo 'b false' ;;
                *Properties.Get*Keyboard*Brightness*)
                    if [ "$tick" = 0 ] && [ "${display_write_mode:-}" = idle ]; then
                        case "$_race" in
                            activity | busy) echo 'uint64 1000' > "$STUB_IDLETIME_FILE" ;;
                            malformed) echo garbled > "$STUB_IDLETIME_FILE" ;;
                            timeout) echo fail > "$STUB_IDLETIME_FILE" ;;
                        esac
                    fi
                    command timeout "$@"
                    ;;
                *) command timeout "$@" ;;
            esac
        }
        if [ "$_race" = no-link ]; then
            # Direct fd capture must work even without hardlink support.
            ln() { return 1; }
        elif [ "$_race" = open ]; then
            eval "$(declare -f _pin_blank_snapshot | sed '1s/_pin_blank_snapshot/real_pin/')"
            _pin_blank_snapshot() {
                if [ "$tick" = 0 ]; then
                    # shellcheck disable=SC2034  # handle_blank owns this descriptor
                    exec {blank_fd}< "$TMP_DIR/missing-pin"
                    return
                fi
                real_pin
            }
        fi
        if [[ "$_race" = fallback || "$_race" = repin || "$_race" = partial ]]; then
            verify_brightness() {
                if [ "$tick" = 0 ]; then
                    echo 'uint64 1000' > "$STUB_IDLETIME_FILE"
                    return 1
                fi
                [ "$(cat "$FAKE_SYSFS")" = "$1" ]
            }
        fi
        sleep() {
            [ "$1" = 5 ] || return 0
            tick=$((tick + 1))
            case "$_race:$tick" in
                *:1)
                    cp "$FAKE_SYSFS" "$TMP_DIR/idle-first-$_race"
                    if [ "$_race" = repin ]; then
                        # Another worker consumes the first snapshot before
                        # the retry. The next idle edge saves a new choice.
                        rm -f "$STATE_FILE"
                        for _probe in "$FAKE_SYSFS" "$RAW_FILE" "$PCT_FILE"; do echo 60 > "$_probe"; done
                    fi
                    case "$_race" in
                        partial)
                            # The first Set landed but failed verification.
                            # Retain the same inode and retry after a relight.
                            ln "$STATE_FILE" "$TMP_DIR/partial-original"
                            for _probe in "$FAKE_SYSFS" "$RAW_FILE" "$PCT_FILE"; do echo 40 > "$_probe"; done
                            echo 'uint64 305000' > "$STUB_IDLETIME_FILE"
                            ;;
                        open) [ ! -e "$STATE_FILE" ] || exit 1 ;;
                        malformed | timeout | repin) echo 'uint64 305000' > "$STUB_IDLETIME_FILE" ;;
                    esac
                    ;;
                busy:2)
                    cp "$STATE_FILE" "$TMP_DIR/idle-pending-discard"
                    echo 'uint64 305000' > "$STUB_IDLETIME_FILE"
                    ;;
                *:2 | busy:3)
                    if [ "$_race" = partial ] && [ "$STATE_FILE" -ef "$TMP_DIR/partial-original" ]; then
                        : > "$TMP_DIR/partial-retained"
                    fi
                    cp "$FAKE_SYSFS" "$TMP_DIR/idle-second-$_race"
                    echo 'uint64 1000' > "$STUB_IDLETIME_FILE"
                    ;;
                *) exit 0 ;;
            esac
        }
        idle_poll_loop
    ) 2> "$DAEMON_ERR"
    _expect=40
    if [ "$_race" = repin ]; then
        _expect=60
        assert_file "idle repin: first Set reached LED" "$TMP_DIR/idle-first-$_race" 0
        assert_file "idle repin: retry blanked new value" "$TMP_DIR/idle-second-$_race" 0
    elif [ "$_race" = partial ]; then
        assert_present "idle partial: same snapshot retained" "$TMP_DIR/partial-retained"
        assert_file "idle partial: first Set reached LED" "$TMP_DIR/idle-first-$_race" 0
        assert_file "idle partial: same pin authorizes retry" "$TMP_DIR/idle-second-$_race" 0
    elif [ "$_race" = no-link ]; then
        assert_file "idle no-link: direct pin permits blank" "$TMP_DIR/idle-first-$_race" 0
    elif [ "$_race" = fallback ]; then
        assert_file "idle fallback: first Set reached LED" "$TMP_DIR/idle-first-$_race" 0
        assert_eq "idle fallback: activity revoked UPower" 0 "$(grep -c UPower.SetBrightness "$SET_LOG" || true)"
    else
        assert_file "idle $_race: no stale blank" "$TMP_DIR/idle-first-$_race" 40
        if [ "$_race" = busy ]; then
            assert_present "idle cancel: STATE_LOCK contention injected" "$TMP_DIR/discard-busy"
            assert_file "idle cancel: snapshot retained while busy" "$TMP_DIR/idle-pending-discard" 40
        fi
        if [ "$_race" = activity ]; then
            assert_eq "idle activity: no blank or spurious restore" 0 "$(grep -c . "$SET_LOG" || true)"
        else
            assert_file "idle $_race: retry after fresh idle sample" "$TMP_DIR/idle-second-$_race" 0
        fi
    fi
    assert_file "idle $_race: activity leaves LED lit" "$FAKE_SYSFS" "$_expect"
    assert_absent "idle $_race: no stale idle snapshot" "$STATE_FILE"
done

# R85-03 / R85-06: an unlocked reread after save cannot distinguish
# a consumed snapshot, a fresh inode of equal value or a newer generation.
for _fault in consumed equal generation epoch open-unlink fallback-replace; do
    reset_case
    export STUB_GNOME_ACTIVE=false STUB_FDO_ACTIVE=false STUB_IDLETIME_MS='uint64 305000'
    for _probe in "$FAKE_SYSFS" "$RAW_FILE" "$PCT_FILE"; do echo 40 > "$_probe"; done
    rc=0
    (
        guard_blank() { :; }
        replace_snapshot() {
            cp "$STATE_FILE" "$STATE_FILE.new"
            mv "$STATE_FILE.new" "$STATE_FILE"
        }
        eval "$(declare -f save_state | sed '1s/save_state/real_save/')"
        # shellcheck disable=SC2120  # pass through handle_blank's captured brightness
        save_state() {
            real_save "$@" || return $?
            case "$_fault" in
                consumed)
                    rm -f "$STATE_FILE"
                    echo 7 > "$RESTORE_GEN_FILE"
                    ;;
                equal) replace_snapshot ;;
                generation) echo 7 > "$RESTORE_GEN_FILE" ;;
                epoch) echo 9 > "$RESTORE_RETRY_EPOCH_FILE" ;;
            esac
        }
        if [ "$_fault" = open-unlink ]; then
            eval "$(declare -f _pin_blank_snapshot | sed '1s/_pin_blank_snapshot/real_pin/')"
            _pin_blank_snapshot() {
                if [ ! -e "$TMP_DIR/pin-failed" ]; then
                    : > "$TMP_DIR/pin-failed"
                    return 1
                fi
                real_pin
            }
            rm() {
                if [ "${!#}" = "$STATE_FILE" ]; then return 1; fi
                command rm "$@"
            }
        elif [ "$_fault" = fallback-replace ]; then
            gsd_set_pct() {
                : > "$TMP_DIR/replaced-before-upower"
                replace_snapshot
                return 1
            }
        fi
        threshold=305000 handle_blank idle
    ) 2> "$DAEMON_ERR" || rc=$?
    assert_eq "idle $_fault: revoked permit" 2 "$rc"
    assert_eq "idle $_fault: no stale backend writes" 0 "$(grep -c . "$SET_LOG" || true)"
    assert_file "idle $_fault: remains lit" "$FAKE_SYSFS" 40
done
assert_present "idle: failed pin before failed cleanup" "$TMP_DIR/pin-failed"
assert_present "idle: inode replaced before UPower" "$TMP_DIR/replaced-before-upower"

# The enforcer's delayed guards must retain the snapshot from arming.
reset_case
write_state 0
set_display_power off
export STUB_GNOME_ACTIVE=true STUB_FDO_ACTIVE=true
printf '40\n' > "$FAKE_SYSFS"
start_gated_guard guard_blank require-state
assert_eq "guard: valid zero snapshot armed" "0.25,1.0," "$GUARD_STARTED"
cp "$STATE_FILE" "$STATE_FILE.new"
mv "$STATE_FILE.new" "$STATE_FILE"
: > "${STUB_SLEEP_RELEASE}.0.25"
: > "${STUB_SLEEP_RELEASE}.1.0"
wait 2> /dev/null || true
export STUB_SLEEP_MODE=fast
assert_file "guard: same-value replacement revokes both writes" "$FAKE_SYSFS" 40
assert_eq "guard: no stale write" 0 "$(grep -c . "$SET_LOG" || true)"

# A known-on provider's transient timeout defers; once it reports off the
# same snapshot is eligible for blanking again.
reset_case
set_display_power on
export STUB_GNOME_ACTIVE=true STUB_SESSION_ACTIVE=true
printf '40\n' > "$STATE_FILE"
for _probe in "$FAKE_SYSFS" "$RAW_FILE" "$PCT_FILE"; do printf '40\n' > "$_probe"; done
run_fn _locked_display_reconcile
set_display_power fail
run_fn _locked_display_reconcile
assert_file "display on timeout: remains lit" "$FAKE_SYSFS" 40
set_display_power off
run_fn _locked_display_reconcile
assert_file "display recovers off: blanks" "$FAKE_SYSFS" 0

# Snapshot and ScreenSaver changes after preparation revoke authorization.
_orig_get="$(declare -f gsd_get_pct)"
for _race in snapshot inactive; do
    reset_case
    set_display_power off
    export STUB_GNOME_ACTIVE=true STUB_SESSION_ACTIVE=true
    printf '40\n' > "$STATE_FILE"
    for _probe in "$FAKE_SYSFS" "$RAW_FILE" "$PCT_FILE"; do printf '40\n' > "$_probe"; done
    gsd_get_pct() {
        if [ "$_race" = snapshot ]; then printf '50\n' > "$STATE_FILE"; else printf 'false\n' > "$STUB_ACTIVE_SEQ_FILE"; fi
        echo 40
    }
    if [ "$_race" = inactive ]; then
        # Sequence file is not a persistent state source; use a file-backed
        # wrapper for the actual screen state probe.
        _orig_ss="$(declare -f screensaver_tristate)"
        screensaver_tristate() { if [ -s "$STUB_ACTIVE_SEQ_FILE" ]; then echo inactive; else echo active; fi; }
    fi
    run_fn _locked_display_reconcile
    assert_file "display race $_race: no stale blank" "$FAKE_SYSFS" 40
    assert_eq "display race $_race: no backend write" 0 "$(grep -c Properties.Set "$SET_LOG" || true)"
    eval "$_orig_get"
    if [ "$_race" = inactive ]; then eval "$_orig_ss"; fi
done

# A real resume handoff must not converge while a locked display writer has
# temporarily restored the saved brightness. Only explicit unlock consumes it.
reset_case
write_handoff_suspend 50
write_handoff_resume
export STUB_GNOME_ACTIVE=true STUB_FDO_ACTIVE=false STUB_SESSION_ACTIVE=true C640_KBD_ENABLE_IDLE_DIM=0
set_display_power on
for _probe in "$FAKE_SYSFS" "$RAW_FILE" "$PCT_FILE"; do printf '0\n' > "$_probe"; done
run_fn handle_resume
assert_file "S3 locked: handoff adopted" "$STATE_FILE" 50
assert_present "S3 locked: resume retained" "$HANDOFF_RESUME_FILE"
run_fn _locked_display_reconcile
assert_file "S3 locked: display on restores" "$FAKE_SYSFS" 50
export STUB_GNOME_ACTIVE=fail STUB_FDO_ACTIVE=fail
run_fn handle_resume
assert_file "S3 locked unknown equal: state retained" "$STATE_FILE" 50
assert_present "S3 locked unknown equal: resume retained" "$HANDOFF_RESUME_FILE"
export STUB_GNOME_ACTIVE=true STUB_FDO_ACTIVE=false
set_display_power off
run_fn _locked_display_reconcile
assert_file "S3 locked: display off blanks" "$FAKE_SYSFS" 0
assert_file "S3 locked: display off retains state" "$STATE_FILE" 50
assert_present "S3 locked: display off retains resume" "$HANDOFF_RESUME_FILE"
set_display_power on
run_fn _locked_display_reconcile
assert_file "S3 locked: display on again restores" "$FAKE_SYSFS" 50
assert_file "S3 locked: display on retains state" "$STATE_FILE" 50
assert_present "S3 locked: display on retains resume" "$HANDOFF_RESUME_FILE"
export STUB_GNOME_ACTIVE=false
run_fn handle_resume
assert_absent "S3 unlocked: state consumed" "$STATE_FILE"
assert_absent "S3 unlocked: resume consumed" "$HANDOFF_RESUME_FILE"

# Changing the display during backend preparation or after a failed first
# backend must prevent the stale write and any fallback.
_orig_get="$(declare -f gsd_get_pct)"
_orig_verify="$(declare -f verify_brightness)"
for _race in preparation fallback; do
    reset_case
    set_display_power off
    export STUB_GNOME_ACTIVE=true STUB_SESSION_ACTIVE=true
    printf '40\n' > "$STATE_FILE"
    for _probe in "$FAKE_SYSFS" "$RAW_FILE" "$PCT_FILE"; do printf '40\n' > "$_probe"; done
    if [ "$_race" = preparation ]; then
        gsd_get_pct() {
            set_display_power on
            echo 40
        }
    else
        export STUB_GSD_NOOP=1
        verify_brightness() {
            set_display_power on
            return 1
        }
    fi
    run_fn _locked_display_reconcile
    assert_file "display race $_race: stale blank avoided" "$FAKE_SYSFS" 40
    assert_eq "display race $_race: no fallback" 0 "$(grep -c UPower.SetBrightness "$SET_LOG" || true)"
    if [ "$_race" = preparation ]; then
        assert_eq "display race preparation: no first write" 0 "$(grep -c Properties.Set "$SET_LOG" || true)"
    fi
    eval "$_orig_get"
    eval "$_orig_verify"
done

# A once-supported display provider timing out must not authorize legacy
# blanking while the screen is visibly on.
reset_case
set_display_power on
export STUB_GNOME_ACTIVE=true STUB_SESSION_ACTIVE=true
printf '40\n' > "$STATE_FILE"
for _probe in "$FAKE_SYSFS" "$RAW_FILE" "$PCT_FILE"; do printf '40\n' > "$_probe"; done
run_fn _locked_display_reconcile
set_display_power fail
run_fn handle_blank
wait 2> /dev/null || true
assert_file "transient display failure: no legacy blank" "$FAKE_SYSFS" 40
assert_file "transient display failure: snapshot retained" "$STATE_FILE" 40

# An external actor undoing successful writes must not cause one write per tick.
reset_case
set_display_power on
export STUB_GNOME_ACTIVE=true STUB_SESSION_ACTIVE=true
printf '40\n' > "$STATE_FILE"
: > "$SET_LOG"
for _tick in 1 2 3 4; do
    for _probe in "$FAKE_SYSFS" "$RAW_FILE" "$PCT_FILE"; do printf '0\n' > "$_probe"; done
    run_fn _locked_display_reconcile
done
assert_eq "display correction cooldown: bounded successful rewrites" 1 "$(grep -c Properties.Set "$SET_LOG" || true)"

printf '\n%d passed, %d failed\n' "$passed" "$failed"
if [ "$failed" -ne 0 ]; then
    exit 1
fi
