#!/usr/bin/env bash
# SPDX-License-Identifier: MIT
# tests/audio-install-test.sh - Honest restart/verify tests for
# audio/install-audio.sh (#67)
#
# Invocation (non-root, no hardware, no real systemctl/sudo):
#   bash tests/audio-install-test.sh
#
# Hermetic: the installer copy is the real script with only the CLI
# dispatcher stripped (fingerprint-harness pattern); SCRIPT_DIR/ROOT_DIR
# are rewritten to the repo, and every host destination is redirected by
# the script's env seams (CROS_ENABLEMENT_UCM_DST /
# CROS_ENABLEMENT_RUN_USER_DIR / manifest+backup dirs in lib/backup.sh).
# PATH is stubbin:farm where farm is a symlink farm of real coreutils, so
# no host systemctl/wpctl/aplay/alsactl/sudo is ever reachable. sudo is a
# passthrough stub (strips -u, rejects ALL bare VAR=val assignments for
# lack of the sudoers SETENV tag -- production routes them through env(1);
# exports the secure PATH securebin:farm before exec; escapes to host
# paths exit 99). manifest_lock/manifest_unlock are depth-counter no-ops in the
# runner (non-root CI cannot satisfy lib/backup.sh's root-owned lock);
# all manifest WRITES still run for real against the sandbox manifest.
set -u

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "$SCRIPT_DIR/.." && pwd)"

PASS=0
FAIL=0

ok() {
    PASS=$((PASS + 1))
}

fail() {
    echo "FAIL: $1"
    FAIL=$((FAIL + 1))
}

assert_eq() {
    if [ "$1" = "$2" ]; then
        ok
    else
        fail "$3 (expected: '$1', got: '$2')"
    fi
}

assert_contains() {
    if printf '%s' "$2" | grep -qF -- "$1"; then
        ok
    else
        fail "$3 (missing: '$1')"
    fi
}

assert_not_contains() {
    if printf '%s' "$2" | grep -qF -- "$1"; then
        fail "$3 (unexpected: '$1')"
    else
        ok
    fi
}

assert_rc_nonzero() {
    # $1=rc $2=message
    if [ "$1" != "0" ]; then
        ok
    else
        fail "$2 (rc is 0)"
    fi
}

assert_no_restart_attempted() {
    # $1=case dir $2=message prefix: the user-manager probe ran and
    # no restart was attempted in either context.
    assert_contains "show-environment" "$(cat "$1/systemctl.log")" "$2: user-manager probe attempted"
    assert_not_contains "restart" "$(cat "$1/systemctl.log")" "$2: no restart attempted"
}

assert_probe_before_restart() {
    # $1=case dir $2=message prefix: systemctl.log contains the
    # show-environment probe and its first line precedes the first
    # restart line (the probe classifies before any restart job).
    local probe_line="" restart_line=""
    probe_line="$(grep -n 'show-environment' "$1/systemctl.log" 2> /dev/null | head -n 1 | cut -d: -f1)"
    restart_line="$(grep -n 'restart' "$1/systemctl.log" 2> /dev/null | head -n 1 | cut -d: -f1)"
    assert_contains "show-environment" "$(cat "$1/systemctl.log")" "$2: show-environment probe attempted"
    if [ -n "$probe_line" ] && [ -n "$restart_line" ] && [ "$probe_line" -lt "$restart_line" ]; then
        ok
    else
        fail "$2: probe before restart (probe='$probe_line' restart='$restart_line')"
    fi
}

SANDBOX="$(mktemp -d "${TMPDIR:-/tmp}/audio-install-test-XXXXXX")"
cleanup_sandbox() {
    case "$SANDBOX" in
        "${TMPDIR:-/tmp}"/audio-install-test-* | /tmp/audio-install-test-*)
            rm -rf -- "$SANDBOX"
            ;;
    esac
}
trap cleanup_sandbox EXIT

REAL_CP="$(command -v cp)"
REAL_BASH="$(command -v bash)"
export REAL_CP

# ---------------------------------------------------------------------------
# Real-coreutils farm (symlinks; alsactl/wpctl/aplay/systemctl deliberately
# absent so the stubs are the only resolution -- and the alsactl-missing
# case is deterministic on any host).
# ---------------------------------------------------------------------------
FARM="$SANDBOX/realbin"
mkdir -p "$FARM"
for _t in bash env sh cat date dirname basename grep head tail ls mkdir rmdir \
    mktemp python3 realpath readlink rm stat tee install chmod chown sleep \
    sort uniq tr wc sed awk id getent ps flock touch ln seq uname; do
    _p="$(command -v "$_t" 2> /dev/null || true)"
    if [ -n "$_p" ]; then
        ln -s "$_p" "$FARM/$_t"
    fi
done

# ---------------------------------------------------------------------------
# Stub templates. Per-case env knobs:
#   STUB_SYSTEMCTL_RC    legacy systemctl restart exit code (default 0;
#                        STUB_RESTART_RC overrides when set)
#   STUB_MANAGER_RC      show-environment probe exit code (default 0)
#   STUB_MANAGER_ERR     show-environment probe stderr on failure
#                        (default: connection-failure/absent message)
#   STUB_RESTART_RC      restart exit code (default: STUB_SYSTEMCTL_RC)
#   STUB_RESTART_ERR     restart stderr (default "")
#   STUB_ALSACTL_RC      alsactl exit code (default 0)
#   STUB_APLAY_SOFR      1 -> aplay -l lists sofrt5682 (default 1)
#   STUB_WPCTL_SPEAKER   1 -> wpctl status lists Speaker (default 1)
#   STUB_SUDO_PROBE      ok | auth-fail | sh-missing (default ok)
# stubbin is the caller PATH; securebin is sudo's secure_path (alsactl
# lives only there, so the probe/init decision uses sudo's PATH only).
# ---------------------------------------------------------------------------
TEMPLATE_STUB="$SANDBOX/template-stubbin"
TEMPLATE_SECUREBIN="$SANDBOX/template-securebin"
mkdir -p "$TEMPLATE_STUB" "$TEMPLATE_SECUREBIN"

cat > "$TEMPLATE_STUB/sudo" << 'EOF'
#!/usr/bin/env bash
printf 'sudo %s\n' "$*" >> "${STUB_CASE_DIR:?}/sudo.log"
for _a in "$@"; do
    _check="$_a"
    case "$_check" in *=*) _check="${_check#*=}" ;; esac
    case "$_check" in
        /usr/share/alsa | /usr/share/alsa/* | /var/lib/cros-enablement | /var/lib/cros-enablement/* | /var/backups/cros-enablement | /var/backups/cros-enablement/* | /usr/local | /usr/local/* | /etc | /etc/* | /run/user | /run/user/*)
            printf 'STUB ESCAPE: sudo asked to touch host path: %s\n' "$_a" >&2
            exit 99
            ;;
    esac
done
if [ "${1:-}" = "-u" ]; then
    shift 2
fi
while case "${1:-}" in *=*) true ;; *) false ;; esac; do
    printf 'sudo: %s: command not permitted (stubbed sudoers SETENV policy)\n' "${1%%=*}" >&2
    exit 1
done
if [ "${1:-}" = "command" ]; then
    printf "sudo: 'command': command not found\n" >&2
    exit 1
fi
if [ "${1:-}" = "sh" ] && [ "${STUB_SUDO_PROBE:-ok}" != "ok" ]; then
    case "${STUB_SUDO_PROBE:-ok}" in
        auth-fail)
            printf 'sudo: a password is required\n' >&2
            ;;
        sh-missing)
            printf "sudo: 'sh': command not found\n" >&2
            ;;
        *)
            printf 'sudo: a password is required\n' >&2
            ;;
    esac
    exit 1
fi
export PATH="$STUB_CASE_DIR/securebin:${STUB_FARM_DIR:?}"
export STUB_VIA_SUDO=1
exec "$@"
EOF

cat > "$TEMPLATE_STUB/systemctl" << 'EOF'
#!/usr/bin/env bash
printf 'systemctl %s\n' "$*" >> "${STUB_CASE_DIR:?}/systemctl.log"
if [ "${STUB_VIA_SUDO:-0}" = "1" ] && [ -s "${STUB_CASE_DIR}/expected-xdg" ]; then
    if [ "${XDG_RUNTIME_DIR:-}" != "$(cat "${STUB_CASE_DIR}/expected-xdg")" ]; then
        printf 'stub systemctl: XDG_RUNTIME_DIR mismatch\n' >&2
        exit 99
    fi
fi
for _a in "$@"; do
    case "$_a" in
        show-environment)
            if [ "${STUB_MANAGER_RC:-0}" != "0" ]; then
                printf '%s\n' "${STUB_MANAGER_ERR:-Failed to connect to user scope bus via local transport: No such file or directory}" >&2
                exit "${STUB_MANAGER_RC:-0}"
            fi
            printf 'PATH=/usr/bin\n'
            exit 0
            ;;
        restart)
            if [ -n "${STUB_RESTART_ERR:-}" ]; then
                printf '%s\n' "$STUB_RESTART_ERR" >&2
            fi
            exit "${STUB_RESTART_RC:-${STUB_SYSTEMCTL_RC:-0}}"
            ;;
    esac
done
exit 0
EOF

cat > "$TEMPLATE_SECUREBIN/alsactl" << 'EOF'
#!/usr/bin/env bash
printf 'alsactl %s\n' "$*" >> "${STUB_CASE_DIR:?}/alsactl.log"
exit "${STUB_ALSACTL_RC:-0}"
EOF

cat > "$TEMPLATE_STUB/aplay" << 'EOF'
#!/usr/bin/env bash
printf 'aplay %s\n' "$*" >> "${STUB_CASE_DIR:?}/aplay.log"
if [ "${STUB_APLAY_SOFR:-1}" = "1" ]; then
    printf 'card 0: sofrt5682 [HP Pro c640], device 0: sof-rt5682\n'
else
    printf 'card 0: PCH [HDA Intel PCH], device 0: ALC256 Analog\n'
fi
exit 0
EOF

cat > "$TEMPLATE_STUB/wpctl" << 'EOF'
#!/usr/bin/env bash
printf 'wpctl %s\n' "$*" >> "${STUB_CASE_DIR:?}/wpctl.log"
if [ "${STUB_WPCTL_SPEAKER:-1}" = "1" ]; then
    printf ' Audio\n  Sinks:\n   * 50. Speaker [vol: 0.50]\n  Sources:\n   * 51. Mic [vol: 1.00]\n'
else
    printf ' PipeWire\n  Sinks:\n  Sources:\n'
fi
exit 0
EOF

cat > "$TEMPLATE_STUB/cp" << 'EOF'
#!/usr/bin/env bash
printf 'cp %s\n' "$*" >> "${STUB_CASE_DIR:?}/cp.log"
exec "${REAL_CP:?REAL_CP unset}" "$@"
EOF

cat > "$TEMPLATE_STUB/lsmod" << 'EOF'
#!/usr/bin/env bash
exit 0
EOF
cp "$TEMPLATE_STUB/systemctl" "$TEMPLATE_SECUREBIN/systemctl"
cp "$TEMPLATE_STUB/aplay" "$TEMPLATE_SECUREBIN/aplay"
cp "$TEMPLATE_STUB/wpctl" "$TEMPLATE_SECUREBIN/wpctl"
chmod +x "$TEMPLATE_STUB"/* "$TEMPLATE_SECUREBIN"/*

# Installer copy: real script, dispatcher stripped, dirs pinned to repo.
INSTALL_COPY="$SANDBOX/install-audio-sandbox.sh"
sed \
    -e "s|^SCRIPT_DIR=.*|SCRIPT_DIR=\"$REPO_ROOT/audio\"|" \
    -e "s|^ROOT_DIR=.*|ROOT_DIR=\"$REPO_ROOT\"|" \
    -e '/^ACTION=/,$d' \
    "$REPO_ROOT/audio/install-audio.sh" > "$INSTALL_COPY"

# Runner: source the copy, replace real-user probes and the (root-only)
# manifest lock with deterministic test doubles, then call install_audio
# as a bare final command so set -e propagation stays intact.
RUNNER="$SANDBOX/runner.sh"
cat > "$RUNNER" << 'EOF'
#!/usr/bin/env bash
# shellcheck disable=SC1090
source "${AUDIO_INSTALL_COPY:?}"
get_real_user() { printf '%s\n' "${STUB_REAL_USER:-testuser}"; }
get_real_user_uid() { printf '%s\n' "${STUB_REAL_UID:-1000}"; }
manifest_lock() {
    MANIFEST_LOCK_DEPTH=$((MANIFEST_LOCK_DEPTH + 1))
    return 0
}
manifest_unlock() {
    if [ "$MANIFEST_LOCK_DEPTH" -gt 0 ]; then
        MANIFEST_LOCK_DEPTH=$((MANIFEST_LOCK_DEPTH - 1))
    fi
    return 0
}
install_audio
EOF

CASE_DIR=""
LAST_RC=0
LAST_OUT=""

new_case() {
    # $1=case name (unique)
    CASE_DIR="$SANDBOX/$1"
    mkdir -p "$CASE_DIR/stubbin" "$CASE_DIR/securebin" "$CASE_DIR/tmp" "$CASE_DIR/manifest" \
        "$CASE_DIR/backups" "$CASE_DIR/run-user" "$CASE_DIR/ucm-dst"
    cp "$TEMPLATE_STUB"/* "$CASE_DIR/stubbin/"
    cp "$TEMPLATE_SECUREBIN"/* "$CASE_DIR/securebin/"
    : > "$CASE_DIR/sudo.log"
    : > "$CASE_DIR/systemctl.log"
    : > "$CASE_DIR/alsactl.log"
    : > "$CASE_DIR/aplay.log"
    : > "$CASE_DIR/wpctl.log"
    : > "$CASE_DIR/cp.log"
}

invoke_audio() {
    # $1=case dir. Knobs come from the caller's environment:
    # STUB_SYSTEMCTL_RC STUB_MANAGER_RC STUB_MANAGER_ERR STUB_RESTART_RC
    # STUB_RESTART_ERR STUB_ALSACTL_RC STUB_APLAY_SOFR STUB_WPCTL_SPEAKER
    # STUB_SUDO_PROBE
    # CASE_DRY_RUN (1 -> DRY_RUN=1) CASE_SESSION (1 -> run-user/1000 exists)
    # CASE_STUBBIN (stubbin dir; default $1/stubbin)
    local case_dir="$1"
    if [ "${CASE_SESSION:-0}" = "1" ]; then
        mkdir -p "$case_dir/run-user/1000"
        printf '%s' "$case_dir/run-user/1000" > "$case_dir/expected-xdg"
    else
        : > "$case_dir/expected-xdg"
    fi
    # Legacy derivation: STUB_SYSTEMCTL_RC drives the restart rc unless
    # STUB_RESTART_RC is explicitly nonzero. reset_knobs sets
    # STUB_RESTART_RC=0, so a bare 0 must not shadow a legacy nonzero
    # STUB_SYSTEMCTL_RC (see test_restart_failure).
    local stub_restart_rc="${STUB_RESTART_RC:-${STUB_SYSTEMCTL_RC:-0}}"
    if [ "$stub_restart_rc" = "0" ] && [ "${STUB_SYSTEMCTL_RC:-0}" != "0" ]; then
        stub_restart_rc="${STUB_SYSTEMCTL_RC:-0}"
    fi
    LAST_RC=0
    PATH="${CASE_STUBBIN:-$case_dir/stubbin}:$FARM" \
        STUB_CASE_DIR="$case_dir" \
        AUDIO_INSTALL_COPY="$INSTALL_COPY" \
        LOG_FILE="$case_dir/install.log" \
        TMPDIR="$case_dir/tmp" \
        CROS_ENABLEMENT_MANIFEST_DIR="$case_dir/manifest" \
        CROS_ENABLEMENT_BACKUP_DIR="$case_dir/backups" \
        CROS_ENABLEMENT_UCM_DST="$case_dir/ucm-dst" \
        CROS_ENABLEMENT_RUN_USER_DIR="$case_dir/run-user" \
        DRY_RUN="${CASE_DRY_RUN:-0}" \
        STUB_SYSTEMCTL_RC="${STUB_SYSTEMCTL_RC:-0}" \
        STUB_MANAGER_RC="${STUB_MANAGER_RC:-0}" \
        STUB_MANAGER_ERR="${STUB_MANAGER_ERR:-}" \
        STUB_RESTART_RC="$stub_restart_rc" \
        STUB_RESTART_ERR="${STUB_RESTART_ERR:-}" \
        STUB_ALSACTL_RC="${STUB_ALSACTL_RC:-0}" \
        STUB_APLAY_SOFR="${STUB_APLAY_SOFR:-1}" \
        STUB_WPCTL_SPEAKER="${STUB_WPCTL_SPEAKER:-1}" \
        STUB_SUDO_PROBE="${STUB_SUDO_PROBE:-ok}" \
        STUB_FARM_DIR="$FARM" \
        REAL_CP="$REAL_CP" \
        "$REAL_BASH" "$RUNNER" > "$case_dir/out.txt" 2> "$case_dir/err.txt" || LAST_RC=$?
    LAST_OUT="$(cat "$case_dir/out.txt" "$case_dir/err.txt" 2> /dev/null || true)"
}

reset_knobs() {
    STUB_SYSTEMCTL_RC=0
    STUB_MANAGER_RC=0
    STUB_MANAGER_ERR=""
    STUB_RESTART_RC=0
    STUB_RESTART_ERR=""
    STUB_ALSACTL_RC=0
    STUB_APLAY_SOFR=1
    STUB_WPCTL_SPEAKER=1
    STUB_SUDO_PROBE=ok
    CASE_DRY_RUN=0
    CASE_SESSION=0
    CASE_STUBBIN=""
}

installed_count() {
    # $1=case dir -> number of UCM files deployed into the sandbox dst
    find "$1/ucm-dst" -type f 2> /dev/null | wc -l | tr -d ' '
}

# (a) Session present, manager reachable, restart rc1 (legacy
# STUB_SYSTEMCTL_RC knob) -> rc!=0, no restarted/final success, error
# names NOT restarted + remediation; files WERE installed. The probe
# precedes the restart in systemctl.log.
test_restart_failure() {
    reset_knobs
    new_case restart-fail
    export STUB_SYSTEMCTL_RC=1 CASE_SESSION=1
    invoke_audio "$CASE_DIR"
    assert_rc_nonzero "$LAST_RC" "restart-fail: rc nonzero on systemctl restart failure"
    assert_contains "installed but PipeWire/WirePlumber NOT restarted" "$LAST_OUT" "restart-fail: error says installed but NOT restarted"
    assert_contains "systemctl --user restart pipewire wireplumber" "$LAST_OUT" "restart-fail: remediation command named"
    assert_not_contains "PipeWire & WirePlumber restarted for session user" "$LAST_OUT" "restart-fail: no restarted success line"
    assert_not_contains "completed successfully" "$LAST_OUT" "restart-fail: no final success banner"
    assert_contains "Audio UCM configuration FAILED" "$LAST_OUT" "restart-fail: FAIL banner printed"
    assert_contains "restart pipewire wireplumber" "$(cat "$CASE_DIR/sudo.log")" "restart-fail: sudo restart was attempted"
    assert_probe_before_restart "$CASE_DIR" "restart-fail"
    assert_eq "8" "$(installed_count "$CASE_DIR")" "restart-fail: all 8 UCM files installed into sandbox dst"
}

# (b) No session (no run-user/<uid>) and caller user manager absent
# (probe connection failure) -> deferred wording, qualified banner,
# rc0, and no restart attempted in either context.
test_no_session_deferred() {
    reset_knobs
    new_case no-session
    export STUB_MANAGER_RC=1 CASE_SESSION=0
    invoke_audio "$CASE_DIR"
    assert_eq "0" "$LAST_RC" "no-session: rc 0 (deferred is not a failure)"
    assert_contains "No active user audio session found for caller '" "$LAST_OUT" "no-session: deferred message names caller context"
    assert_contains "will take effect after next login or reboot" "$LAST_OUT" "no-session: deferred message says will take effect after next login"
    assert_contains "(deferred activation)" "$LAST_OUT" "no-session: qualified banner"
    assert_contains "will activate on next login or reboot" "$LAST_OUT" "no-session: banner says will activate on next login"
    assert_not_contains "installed and restarted; routing verified" "$LAST_OUT" "no-session: no unqualified restarted banner"
    assert_not_contains "Audio UCM configuration FAILED" "$LAST_OUT" "no-session: no FAIL banner"
    assert_not_contains "restart pipewire wireplumber" "$(cat "$CASE_DIR/sudo.log")" "no-session: primary sudo restart not attempted"
    assert_no_restart_attempted "$CASE_DIR" "no-session"
}

# (c) Session present, restart rc0, verification passes -> restarted +
# final success, rc0.
test_restart_success() {
    reset_knobs
    new_case restart-ok
    export CASE_SESSION=1
    invoke_audio "$CASE_DIR"
    assert_eq "0" "$LAST_RC" "restart-ok: rc 0"
    assert_contains "PipeWire & WirePlumber restarted for session user 'testuser'." "$LAST_OUT" "restart-ok: restarted success line"
    assert_contains "Audio UCM configuration completed successfully!" "$LAST_OUT" "restart-ok: final success banner"
    assert_contains "installed and restarted; routing verified" "$LAST_OUT" "restart-ok: banner distinguishes restarted"
    assert_contains "PipeWire Speaker sink verified!" "$LAST_OUT" "restart-ok: wpctl verification positive"
    assert_contains "ALSA card 'sofrt5682' is active." "$LAST_OUT" "restart-ok: aplay verification positive"
    assert_contains "-u testuser env XDG_RUNTIME_DIR=" "$(cat "$CASE_DIR/sudo.log")" "restart-ok: restart ran as session user with XDG_RUNTIME_DIR via env(1)"
    assert_contains "env XDG_RUNTIME_DIR=" "$(cat "$CASE_DIR/sudo.log")" "restart-ok: XDG_RUNTIME_DIR routed through env(1) (bare sudo VAR= needs SETENV)"
    assert_contains "LC_ALL=C wpctl status" "$(cat "$CASE_DIR/sudo.log")" "restart-ok: wpctl via sudo session, LC_ALL behind env(1)"
    assert_eq "8" "$(installed_count "$CASE_DIR")" "restart-ok: all 8 UCM files installed"
}

# (d) Restart rc0 but verification fails -> rc!=0, no final success.
test_verify_wpctl_failure() {
    reset_knobs
    new_case verify-wpctl-fail
    export CASE_SESSION=1 STUB_WPCTL_SPEAKER=0
    invoke_audio "$CASE_DIR"
    assert_rc_nonzero "$LAST_RC" "verify-wpctl-fail: rc nonzero when Speaker sink missing"
    assert_contains "PipeWire & WirePlumber restarted for session user" "$LAST_OUT" "verify-wpctl-fail: restart itself reported"
    assert_contains "Verification failed: PipeWire Speaker sink" "$LAST_OUT" "verify-wpctl-fail: verification error printed"
    assert_not_contains "completed successfully" "$LAST_OUT" "verify-wpctl-fail: no final success banner"
}

test_verify_aplay_failure() {
    reset_knobs
    new_case verify-aplay-fail
    export CASE_SESSION=1 STUB_APLAY_SOFR=0
    invoke_audio "$CASE_DIR"
    assert_rc_nonzero "$LAST_RC" "verify-aplay-fail: rc nonzero when sofrt5682 card missing"
    assert_contains "Verification failed: ALSA card 'sofrt5682'" "$LAST_OUT" "verify-aplay-fail: verification error printed"
    assert_not_contains "completed successfully" "$LAST_OUT" "verify-aplay-fail: no final success banner"
}

# (e1) alsactl present but rc1 -> log_error, install fails even though
# restart+verification pass.
test_alsactl_failure() {
    reset_knobs
    new_case alsactl-fail
    export CASE_SESSION=1 STUB_ALSACTL_RC=1
    invoke_audio "$CASE_DIR"
    assert_rc_nonzero "$LAST_RC" "alsactl-fail: rc nonzero on alsactl init failure"
    assert_contains "alsactl init failed (rc=1)" "$LAST_OUT" "alsactl-fail: visible alsactl error"
    assert_contains "PipeWire & WirePlumber restarted for session user" "$LAST_OUT" "alsactl-fail: restart still attempted and reported"
    assert_not_contains "completed successfully" "$LAST_OUT" "alsactl-fail: no final success banner"
}

# (e2) alsactl missing from PATH -> visible warn, NOT fatal.
test_alsactl_missing() {
    reset_knobs
    new_case alsactl-missing
    rm -f "$CASE_DIR/securebin/alsactl"
    export CASE_SESSION=1
    invoke_audio "$CASE_DIR"
    assert_eq "0" "$LAST_RC" "alsactl-missing: rc 0 (missing binary is warn-only)"
    assert_contains "alsactl not found; skipping ALSA control initialization" "$LAST_OUT" "alsactl-missing: visible warn"
    assert_contains "installed and restarted; routing verified" "$LAST_OUT" "alsactl-missing: final success banner still printed"
    assert_eq "" "$(cat "$CASE_DIR/alsactl.log")" "alsactl-missing: alsactl stub never invoked"
}

# (f) Dry-run -> rc0, dry-run lines only, zero stub mutations recorded
# (manager/restart knobs are failing traps: the probe must never run).
test_dry_run() {
    reset_knobs
    new_case dry-run
    export CASE_SESSION=1 CASE_DRY_RUN=1 STUB_MANAGER_RC=1 STUB_RESTART_RC=1
    invoke_audio "$CASE_DIR"
    assert_eq "0" "$LAST_RC" "dry-run: rc 0"
    assert_contains "DRY-RUN" "$LAST_OUT" "dry-run: dry-run lines present"
    assert_contains "Dry-run complete: no system changes were made." "$LAST_OUT" "dry-run: dry-run completion line"
    assert_not_contains "Installed conf.d" "$LAST_OUT" "dry-run: no Installed success lines"
    assert_not_contains "completed successfully" "$LAST_OUT" "dry-run: no final success banner"
    assert_not_contains "restarted for session user" "$LAST_OUT" "dry-run: no restarted success line"
    assert_eq "" "$(cat "$CASE_DIR/sudo.log")" "dry-run: sudo never invoked"
    assert_eq "" "$(cat "$CASE_DIR/systemctl.log")" "dry-run: systemctl never invoked"
    assert_eq "" "$(cat "$CASE_DIR/alsactl.log")" "dry-run: alsactl never invoked"
    assert_eq "" "$(cat "$CASE_DIR/cp.log")" "dry-run: cp never invoked"
    assert_eq "0" "$(installed_count "$CASE_DIR")" "dry-run: nothing installed into dst"
}

# (g) No session dir, caller manager reachable, fallback own-session
# WirePlumber restart succeeds -> treated as restarted (wireplumber-only
# scope), verification gates, rc0. The probe precedes the restart.
test_fallback_restart_success() {
    reset_knobs
    new_case fallback-ok
    export CASE_SESSION=0 STUB_MANAGER_RC=0 STUB_RESTART_RC=0
    invoke_audio "$CASE_DIR"
    assert_eq "0" "$LAST_RC" "fallback-ok: rc 0"
    assert_contains "WirePlumber restarted in the caller's user session" "$LAST_OUT" "fallback-ok: fallback restarted line names caller session"
    assert_contains "restart wireplumber" "$(cat "$CASE_DIR/systemctl.log")" "fallback-ok: fallback systemctl attempted"
    assert_probe_before_restart "$CASE_DIR" "fallback-ok"
    assert_contains "WirePlumber restarted (caller session)" "$LAST_OUT" "fallback-ok: final banner names caller-session scope"
}

# (i) Deferred + BOTH verification misses -> rc0, warn-only wording,
# deferred banner, no FAIL. Mutation-sensitive: making verification
# unconditional-fatal (dropping the restart_state guard) fails here.
test_deferred_verify_failure() {
    reset_knobs
    new_case deferred-verify-fail
    export CASE_SESSION=0 STUB_MANAGER_RC=1 STUB_WPCTL_SPEAKER=0 STUB_APLAY_SOFR=0
    invoke_audio "$CASE_DIR"
    assert_eq "0" "$LAST_RC" "deferred-verify-fail: rc 0 (verify misses not separately fatal when deferred)"
    assert_contains "(not separately fatal: no restarted session to verify against)" "$LAST_OUT" "deferred-verify-fail: warn-only wording present"
    assert_contains "(deferred activation)" "$LAST_OUT" "deferred-verify-fail: deferred banner present"
    assert_not_contains "Verification failed:" "$LAST_OUT" "deferred-verify-fail: no verification error lines"
    assert_not_contains "Audio UCM configuration FAILED" "$LAST_OUT" "deferred-verify-fail: no FAIL banner"
    assert_no_restart_attempted "$CASE_DIR" "deferred-verify-fail"
}

# (ii) Deferred + alsactl present-but-failing -> rc0 deferred banner:
# alsactl init failure is warn-only (not separately fatal) with no
# restarted session to verify against. Verify misses stay warn-only too.
# (Distinct from a probe failure, which is always fatal; see below.)
test_deferred_alsactl_failure() {
    reset_knobs
    new_case deferred-alsactl-fail
    export CASE_SESSION=0 STUB_MANAGER_RC=1 STUB_ALSACTL_RC=1 STUB_WPCTL_SPEAKER=0 STUB_APLAY_SOFR=0
    invoke_audio "$CASE_DIR"
    assert_eq "0" "$LAST_RC" "deferred-alsactl-fail: rc 0 (alsactl init failure warn-only when deferred)"
    assert_contains "alsactl init failed (rc=1)" "$LAST_OUT" "deferred-alsactl-fail: alsactl error printed"
    assert_contains "alsactl init failure is not separately fatal" "$LAST_OUT" "deferred-alsactl-fail: alsactl deferred warn-only wording"
    assert_contains "(not separately fatal: no restarted session to verify against)" "$LAST_OUT" "deferred-alsactl-fail: verify misses warn-only"
    assert_not_contains "Verification failed:" "$LAST_OUT" "deferred-alsactl-fail: no verification error lines"
    assert_not_contains "Audio UCM configuration FAILED" "$LAST_OUT" "deferred-alsactl-fail: no FAIL banner"
    assert_contains "(deferred activation)" "$LAST_OUT" "deferred-alsactl-fail: deferred success banner present"
    assert_no_restart_attempted "$CASE_DIR" "deferred-alsactl-fail"
}

# (iii) Fallback restart rc0 (restarted via fallback) + verify fail ->
# rc1 fatal: the verify guard applies to fallback-restarted state too.
test_fallback_verify_failure() {
    reset_knobs
    new_case fallback-verify-fail
    export CASE_SESSION=0 STUB_MANAGER_RC=0 STUB_RESTART_RC=0 STUB_WPCTL_SPEAKER=0
    invoke_audio "$CASE_DIR"
    assert_rc_nonzero "$LAST_RC" "fallback-verify-fail: rc nonzero (fallback-restarted verify failure is fatal)"
    assert_contains "WirePlumber restarted in the caller's user session" "$LAST_OUT" "fallback-verify-fail: fallback restarted line"
    assert_contains "Verification failed: PipeWire Speaker sink" "$LAST_OUT" "fallback-verify-fail: verification error printed"
    assert_contains "verify manually: wpctl status; aplay -l" "$LAST_OUT" "fallback-verify-fail: manual-verify hint printed"
    assert_not_contains "completed successfully" "$LAST_OUT" "fallback-verify-fail: no final success banner"
}

# (iv) sudo probe auth failure -> always fatal rc1 even though the
# session restart+verify succeed: could-not-probe is not alsactl-missing.
test_probe_auth_failure() {
    reset_knobs
    new_case probe-auth-fail
    export CASE_SESSION=1 STUB_SUDO_PROBE=auth-fail
    invoke_audio "$CASE_DIR"
    assert_rc_nonzero "$LAST_RC" "probe-auth-fail: rc nonzero on sudo probe auth failure"
    assert_contains "Could not probe alsactl via sudo" "$LAST_OUT" "probe-auth-fail: probe error printed"
    assert_contains "a password is required" "$LAST_OUT" "probe-auth-fail: sudo stderr surfaced"
    assert_not_contains "alsactl not found" "$LAST_OUT" "probe-auth-fail: not misreported as missing alsactl"
    assert_contains "Audio UCM configuration FAILED" "$LAST_OUT" "probe-auth-fail: FAIL banner printed"
    assert_eq "" "$(cat "$CASE_DIR/alsactl.log")" "probe-auth-fail: alsactl init never attempted"
    assert_eq "0" "$(find "$CASE_DIR/tmp" -type f 2> /dev/null | wc -l | tr -d ' ')" "probe-auth-fail: no leftover probe temp files"
}

# (v) sudo probe sh-missing -> always fatal rc1, probe error printed.
test_probe_sh_missing() {
    reset_knobs
    new_case probe-sh-missing
    export CASE_SESSION=1 STUB_SUDO_PROBE=sh-missing
    invoke_audio "$CASE_DIR"
    assert_rc_nonzero "$LAST_RC" "probe-sh-missing: rc nonzero on sudo probe sh failure"
    assert_contains "Could not probe alsactl via sudo" "$LAST_OUT" "probe-sh-missing: probe error printed"
    assert_contains "'sh': command not found" "$LAST_OUT" "probe-sh-missing: sudo stderr surfaced"
    assert_not_contains "alsactl not found" "$LAST_OUT" "probe-sh-missing: not misreported as missing alsactl"
    assert_contains "Audio UCM configuration FAILED" "$LAST_OUT" "probe-sh-missing: FAIL banner printed"
    assert_eq "" "$(cat "$CASE_DIR/alsactl.log")" "probe-sh-missing: alsactl init never attempted"
    assert_eq "0" "$(find "$CASE_DIR/tmp" -type f 2> /dev/null | wc -l | tr -d ' ')" "probe-sh-missing: no leftover probe temp files"
}

# (v-bis) Deferred + probe failure -> always fatal rc1: probe failure is
# NOT routed through alsactl_failed (warn-only when deferred). Kills the
# mutant setting alsactl_failed=1 instead of result_rc=1 in the probe
# branch: that mutant would report deferred success rc0 here while still
# passing the restarted probe tests above (alsactl_failed is fatal there).
test_deferred_probe_failure() {
    reset_knobs
    new_case deferred-probe-fail
    export CASE_SESSION=0 STUB_MANAGER_RC=1 STUB_SUDO_PROBE=auth-fail
    invoke_audio "$CASE_DIR"
    assert_rc_nonzero "$LAST_RC" "deferred-probe-fail: rc nonzero on probe failure even when deferred"
    assert_contains "Could not probe alsactl via sudo" "$LAST_OUT" "deferred-probe-fail: probe error printed"
    assert_contains "Audio UCM configuration FAILED" "$LAST_OUT" "deferred-probe-fail: FAIL banner printed"
    assert_not_contains "(deferred activation)" "$LAST_OUT" "deferred-probe-fail: no deferred success banner"
    assert_eq "" "$(cat "$CASE_DIR/alsactl.log")" "deferred-probe-fail: alsactl init never attempted"
    assert_eq "0" "$(find "$CASE_DIR/tmp" -type f 2> /dev/null | wc -l | tr -d ' ')" "deferred-probe-fail: no leftover probe temp files"
    assert_no_restart_attempted "$CASE_DIR" "deferred-probe-fail"
}

# (vi) alsactl only on caller PATH (stubbin), absent from sudo's secure
# PATH (securebin) -> probe MISSING, init never attempted, rc0.
# Kills the caller-PATH probe mutant.
test_alsactl_caller_only() {
    reset_knobs
    new_case alsactl-caller-only
    cp "$CASE_DIR/securebin/alsactl" "$CASE_DIR/stubbin/alsactl"
    rm -f "$CASE_DIR/securebin/alsactl"
    export CASE_SESSION=1
    invoke_audio "$CASE_DIR"
    assert_eq "0" "$LAST_RC" "alsactl-caller-only: rc 0 (caller-PATH alsactl ignored under sudo)"
    assert_contains "alsactl not found; skipping" "$LAST_OUT" "alsactl-caller-only: probe reports missing in secure PATH"
    assert_eq "" "$(cat "$CASE_DIR/alsactl.log")" "alsactl-caller-only: alsactl stub never invoked"
}

# (vii) Primary session dir exists but its user manager is absent
# (probe connection failure) -> deferred rc0, unreachable wording,
# no restart attempted, no unqualified restarted banner.
test_primary_stale_dir() {
    reset_knobs
    new_case primary-stale-dir
    export CASE_SESSION=1 STUB_MANAGER_RC=1
    invoke_audio "$CASE_DIR"
    assert_eq "0" "$LAST_RC" "primary-stale-dir: rc 0 (deferred is not a failure)"
    assert_contains "(deferred activation)" "$LAST_OUT" "primary-stale-dir: deferred banner"
    assert_contains "unreachable" "$LAST_OUT" "primary-stale-dir: unreachable wording"
    assert_no_restart_attempted "$CASE_DIR" "primary-stale-dir"
    assert_not_contains "Audio UCM configuration FAILED" "$LAST_OUT" "primary-stale-dir: no FAIL banner"
    assert_not_contains "installed and restarted" "$LAST_OUT" "primary-stale-dir: no unqualified restarted banner"
}

# (viii) Primary probe indeterminate (sudo denial text) -> rc!=0,
# FAIL banner, probe error surfaced, no restart attempted.
test_primary_probe_indeterminate() {
    reset_knobs
    new_case primary-probe-indeterminate
    export CASE_SESSION=1 STUB_MANAGER_RC=1 STUB_MANAGER_ERR="sudo: a password is required"
    invoke_audio "$CASE_DIR"
    assert_rc_nonzero "$LAST_RC" "primary-probe-indeterminate: rc nonzero on indeterminate probe"
    assert_contains "Audio UCM configuration FAILED" "$LAST_OUT" "primary-probe-indeterminate: FAIL banner printed"
    assert_contains "a password is required" "$LAST_OUT" "primary-probe-indeterminate: probe error surfaced"
    assert_not_contains "(deferred activation)" "$LAST_OUT" "primary-probe-indeterminate: no deferred banner"
    assert_no_restart_attempted "$CASE_DIR" "primary-probe-indeterminate"
}

# (ix) Caller manager reachable but WirePlumber restart rc1 -> rc!=0,
# NOT-restarted error with wireplumber-only remediation.
test_fallback_restart_failure() {
    reset_knobs
    new_case fallback-restart-fail
    export CASE_SESSION=0 STUB_MANAGER_RC=0 STUB_RESTART_RC=1
    invoke_audio "$CASE_DIR"
    assert_rc_nonzero "$LAST_RC" "fallback-restart-fail: rc nonzero on caller restart failure"
    assert_contains "WirePlumber NOT restarted" "$LAST_OUT" "fallback-restart-fail: NOT restarted error"
    assert_contains "systemctl --user restart wireplumber" "$LAST_OUT" "fallback-restart-fail: remediation names wireplumber only"
    assert_not_contains "No active user audio session" "$LAST_OUT" "fallback-restart-fail: not misreported as no session"
    assert_contains "Audio UCM configuration FAILED" "$LAST_OUT" "fallback-restart-fail: FAIL banner printed"
}

# (x) Caller WirePlumber unit missing (restart rc5) -> rc!=0, unit
# error visible, FAIL banner.
test_fallback_unit_missing() {
    reset_knobs
    new_case fallback-unit-missing
    export CASE_SESSION=0 STUB_MANAGER_RC=0 STUB_RESTART_RC=5 STUB_RESTART_ERR="Failed to restart wireplumber.service: Unit wireplumber.service not found."
    invoke_audio "$CASE_DIR"
    assert_rc_nonzero "$LAST_RC" "fallback-unit-missing: rc nonzero on missing unit"
    assert_contains "Unit wireplumber.service not found" "$LAST_OUT" "fallback-unit-missing: unit error visible"
    assert_contains "Audio UCM configuration FAILED" "$LAST_OUT" "fallback-unit-missing: FAIL banner printed"
}

# (xi) Caller probe indeterminate (rc127, binary missing text) ->
# rc!=0, FAIL banner, no deferred wording, no restart attempted.
test_fallback_probe_indeterminate() {
    reset_knobs
    new_case fallback-probe-indeterminate
    export CASE_SESSION=0 STUB_MANAGER_RC=127 STUB_MANAGER_ERR="env: systemctl: No such file or directory"
    invoke_audio "$CASE_DIR"
    assert_rc_nonzero "$LAST_RC" "fallback-probe-indeterminate: rc nonzero on indeterminate probe"
    assert_contains "Audio UCM configuration FAILED" "$LAST_OUT" "fallback-probe-indeterminate: FAIL banner printed"
    assert_not_contains "(deferred activation)" "$LAST_OUT" "fallback-probe-indeterminate: no deferred banner"
    assert_no_restart_attempted "$CASE_DIR" "fallback-probe-indeterminate"
}

test_restart_failure
test_primary_stale_dir
test_primary_probe_indeterminate
test_no_session_deferred
test_restart_success
test_verify_wpctl_failure
test_verify_aplay_failure
test_alsactl_failure
test_alsactl_missing
test_dry_run
test_fallback_restart_success
test_fallback_restart_failure
test_fallback_unit_missing
test_fallback_probe_indeterminate
test_deferred_verify_failure
test_deferred_alsactl_failure
test_fallback_verify_failure
test_probe_auth_failure
test_probe_sh_missing
test_deferred_probe_failure
test_alsactl_caller_only

echo "audio-install-test: PASS=$PASS FAIL=$FAIL"
if [ "$FAIL" -ne 0 ]; then
    exit 1
fi
