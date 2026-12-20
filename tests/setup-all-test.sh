#!/usr/bin/env bash
# SPDX-License-Identifier: MIT
# SPDX-FileCopyrightText: 2026 Samson <https://github.com/samson1357924>
# tests/setup-all-test.sh - `--all` aggregation tests for setup.sh
#
# Invocation (non-root, no hardware):
#   bash tests/setup-all-test.sh
#
# Hermetic: a sandbox copy of the real setup.sh plus the real libs it
# sources (logger/distro/backup/syscheck) is run against stub component
# installers. Separate dry previews run real audio, power and EC installers
# with sandbox records and stubbed privileged tools and daemon probes.
# The real repo setup.sh is never executed. LOG_FILE,
# TMPDIR and the manifest/backup dirs are all redirected into the
# sandbox (lib/logger.sh honours LOG_FILE; lib/backup.sh honours
# CROS_ENABLEMENT_MANIFEST_DIR / CROS_ENABLEMENT_BACKUP_DIR), so nothing
# writes into real repo/system paths — distro detection at source time
# is read-only, and backup.sh/logger.sh have no write side effects at
# source time beyond those env-directed paths.
#
# setup.sh --all must aggregate failures (like run_uninstall) instead
# of aborting at the first failing component under set -e: a failing
# component must not prevent the remaining independent components
# (and the final check) from running, and the overall exit code must
# be nonzero with a "WITH FAILURES" summary.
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

assert_file_exists() {
    # $1=path $2=message: must exist and be non-empty (a ran stub logs a line)
    if [ -s "$1" ]; then
        ok
    else
        fail "$2 (missing or empty: '$1')"
    fi
}

SANDBOX="$(mktemp -d "${TMPDIR:-/tmp}/setup-all-test-XXXXXX")"
cleanup_sandbox() {
    case "$SANDBOX" in
        "${TMPDIR:-/tmp}"/setup-all-test-* | /tmp/setup-all-test-*)
            rm -rf -- "$SANDBOX"
            ;;
    esac
}
trap cleanup_sandbox EXIT

REAL_BASH="$(command -v bash)"

# ---------------------------------------------------------------------------
# Sandbox tree: real setup.sh + real libs, stub components.
# ---------------------------------------------------------------------------
mkdir -p "$SANDBOX/lib" "$SANDBOX/keyboard" "$SANDBOX/fingerprint" \
    "$SANDBOX/audio" "$SANDBOX/power" "$SANDBOX/ec" "$SANDBOX/scripts" \
    "$SANDBOX/manifest" "$SANDBOX/backups" "$SANDBOX/tmp"

cp "$REPO_ROOT/setup.sh" "$SANDBOX/setup.sh"
cp "$REPO_ROOT/lib/logger.sh" "$REPO_ROOT/lib/distro.sh" \
    "$REPO_ROOT/lib/backup.sh" "$REPO_ROOT/lib/syscheck.sh" \
    "$SANDBOX/lib/"

make_stub() {
    # $1=stub path $2=stub name (log/fail-marker basename)
    local stub_path="$1" stub_name="$2"
    local tmp_stub="$stub_path.tmp"
    cat > "$tmp_stub" << 'EOF'
#!/usr/bin/env bash
printf '%s %s\n' "__NAME__" "$*" >> "${MARKER_DIR:?}/__NAME__.log"
printf '%s\n' "${DRY_RUN:-unset}" > "${MARKER_DIR:?}/__NAME__.dry-run"
if [ -f "${MARKER_DIR:?}/fail-__NAME__" ]; then printf '%s stub forced failure\n' "__NAME__" >&2; exit 1; fi
exit 0
EOF
    sed "s/__NAME__/$stub_name/g" "$tmp_stub" > "$stub_path"
    rm -f -- "$tmp_stub"
    chmod +x "$stub_path"
}

make_stub "$SANDBOX/keyboard/install-keyboard.sh" "keyboard"
make_stub "$SANDBOX/audio/install-audio.sh" "audio"
make_stub "$SANDBOX/fingerprint/install-fingerprint.sh" "fingerprint"
make_stub "$SANDBOX/power/install-power.sh" "power"
make_stub "$SANDBOX/ec/install-ec.sh" "ec"
make_stub "$SANDBOX/scripts/detect-hardware.sh" "check"
make_stub "$SANDBOX/scripts/sysreport.sh" "sysreport"

# ---------------------------------------------------------------------------
# Case runner
# ---------------------------------------------------------------------------
LAST_RC=0
LAST_OUT=""
CASE_DIR=""

new_case() {
    # $1=case name $2=optional component name to force-fail (creates
    # fail-<name> marker in the case dir). Runs the sandbox setup.sh --all
    # and captures LAST_RC / LAST_OUT (combined stdout+stderr).
    local case_name="$1" fail_name="${2:-}"
    CASE_DIR="$SANDBOX/$case_name"
    mkdir -p "$CASE_DIR"
    if [ -n "$fail_name" ]; then
        : > "$CASE_DIR/fail-$fail_name"
    fi
    LAST_RC=0
    MARKER_DIR="$CASE_DIR" \
        LOG_FILE="$CASE_DIR/setup.log" \
        TMPDIR="$SANDBOX/tmp" \
        CROS_ENABLEMENT_MANIFEST_DIR="$SANDBOX/manifest" \
        CROS_ENABLEMENT_BACKUP_DIR="$SANDBOX/backups" \
        "$REAL_BASH" "$SANDBOX/setup.sh" --all > "$CASE_DIR/out.txt" 2>&1 || LAST_RC=$?
    LAST_OUT="$(cat "$CASE_DIR/out.txt" 2> /dev/null || true)"
}

SUCCESS_BANNER="All setup commands completed."

test_uninstall_prep_failure_continues() {
    CASE_DIR="$SANDBOX/uninstall-prep-failure"
    mkdir -p "$CASE_DIR"
    rm -f "$SANDBOX/audio/install-audio.sh"
    LAST_RC=0
    MARKER_DIR="$CASE_DIR" \
        LOG_FILE="$CASE_DIR/setup.log" \
        TMPDIR="$SANDBOX/tmp" \
        CROS_ENABLEMENT_MANIFEST_DIR="$SANDBOX/manifest" \
        CROS_ENABLEMENT_BACKUP_DIR="$SANDBOX/backups" \
        "$REAL_BASH" "$SANDBOX/setup.sh" --uninstall > "$CASE_DIR/out.txt" 2>&1 || LAST_RC=$?
    LAST_OUT="$(cat "$CASE_DIR/out.txt" 2> /dev/null || true)"
    assert_rc_nonzero "$LAST_RC" "uninstall prep failure: rc nonzero"
    assert_file_exists "$CASE_DIR/keyboard.log" "uninstall prep failure: keyboard rollback ran"
    assert_file_exists "$CASE_DIR/fingerprint.log" "uninstall prep failure: fingerprint rollback ran"
    assert_file_exists "$CASE_DIR/power.log" "uninstall prep failure: power rollback ran"
    assert_file_exists "$CASE_DIR/ec.log" "uninstall prep failure: ec rollback ran"
    assert_contains "--uninstall" "$(cat "$CASE_DIR/keyboard.log")" "uninstall prep failure: keyboard called with uninstall"
    assert_contains "Failed to prepare audio uninstall script" "$LAST_OUT" "uninstall prep failure: preparation error reported"
    make_stub "$SANDBOX/audio/install-audio.sh" "audio"
}

run_action_case() {
    CASE_DIR="$SANDBOX/$1"
    shift
    mkdir -p "$CASE_DIR"
    LAST_RC=0
    MARKER_DIR="$CASE_DIR" LOG_FILE="$CASE_DIR/setup.log" TMPDIR="$SANDBOX/tmp" \
        CROS_ENABLEMENT_MANIFEST_DIR="$SANDBOX/manifest" CROS_ENABLEMENT_BACKUP_DIR="$SANDBOX/backups" \
        "$REAL_BASH" "$SANDBOX/setup.sh" "$@" > "$CASE_DIR/out.txt" 2>&1 || LAST_RC=$?
    LAST_OUT="$(cat "$CASE_DIR/out.txt")"
}

test_dry_previews() {
    run_action_case "preview-help" --help
    assert_contains "without changing managed files. The run log is still written." "$LAST_OUT" "dry-run help explains logging"
    local script mode actual_mode report="$SANDBOX/scripts/sysreport.sh" audio="$SANDBOX/audio/install-audio.sh"
    for mode in executable readable; do
        if [ "$mode" = readable ]; then chmod -x "$report"; fi
        run_action_case "report-$mode" --sysreport --dry-run
        assert_eq 0 "$LAST_RC" "dry report ($mode): success"
        assert_contains "no report was created" "$LAST_OUT" "dry report: preview"
        if [ -e "$CASE_DIR/sysreport.log" ]; then fail "dry report: script invoked"; else ok; fi
        if [ -x "$report" ]; then actual_mode=executable; else actual_mode=readable; fi
        assert_eq "$mode" "$actual_mode" "dry report: mode preserved"
    done
    mv "$report" "$report.saved"
    run_action_case missing-report --dry-run --sysreport
    assert_eq 1 "$LAST_RC" "dry report: missing script fails"
    assert_contains "missing or unreadable" "$LAST_OUT" "dry report: diagnostic"
    mv "$report.saved" "$report"
    run_action_case real-report --sysreport
    assert_eq 0 "$LAST_RC" "real report: success"
    assert_file_exists "$CASE_DIR/sysreport.log" "real report: script invoked"
    if [ -x "$report" ]; then ok; else fail "real report: executable not restored"; fi
    mkdir "$SANDBOX/failed-report"
    touch "$SANDBOX/failed-report/fail-sysreport"
    run_action_case failed-report --sysreport
    assert_eq 1 "$LAST_RC" "real report: failure propagated"

    chmod -x "$audio"
    mkdir "$SANDBOX/failed-uninstall"
    touch "$SANDBOX/failed-uninstall/fail-fingerprint"
    for mode in dry failed; do
        run_action_case "$mode-uninstall" --uninstall --dry-run
        for script in keyboard audio fingerprint power ec; do
            assert_eq "$script --uninstall" "$(cat "$CASE_DIR/$script.log")" "$mode: $script arguments"
            assert_eq 1 "$(cat "$CASE_DIR/$script.dry-run")" "$mode: $script inherits DRY_RUN"
        done
        assert_not_contains "All components uninstalled." "$LAST_OUT" "$mode: no success claim"
        if [ "$mode" = dry ]; then
            assert_eq 0 "$LAST_RC" "dry uninstall: success"
            assert_contains "Uninstall preview complete" "$LAST_OUT" "dry uninstall: preview"
        else
            assert_eq 1 "$LAST_RC" "dry uninstall: failure aggregated"
            assert_contains "uninstall previews failed" "$LAST_OUT" "dry uninstall: failure summary"
            assert_not_contains "Uninstall preview complete" "$LAST_OUT" "dry uninstall: no completion"
        fi
    done
    if [ -x "$audio" ]; then fail "dry uninstall: mode changed"; else ok; fi
    run_action_case real-uninstall --uninstall
    assert_eq 0 "$LAST_RC" "real uninstall: success"
    assert_contains "All components uninstalled." "$LAST_OUT" "real uninstall: success summary"
}

test_owned_previews() {
    local component manifest="$SANDBOX/manifest/install-manifest.json" rc
    local preview_bin="$SANDBOX/preview-bin" scenario tool log
    local preview_root="$SANDBOX/previews" installer hook="$SANDBOX/previews/resume-hook"
    mkdir -p "$preview_bin" "$preview_root/ec" || exit 1
    cp -R "$REPO_ROOT/lib" "$preview_root/" || exit 1
    # Keep the real hook checks, but point the test copy at a private destination.
    sed 's|/usr/lib/systemd/system-sleep/c640-ec-sleep.sh|$ROOT_DIR/resume-hook|g' \
        "$REPO_ROOT/ec/install-ec.sh" > "$preview_root/ec/install-ec.sh" || exit 1
    grep -Fq 'local sleep_dst="$ROOT_DIR/resume-hook"' "$preview_root/ec/install-ec.sh" || exit 1
    cat > "$preview_bin/systemctl" << 'EOF_PROBE'
#!/usr/bin/env bash
printf '%s\n' "${0##*/} $*" >> "$PREVIEW_CALLS"
[[ ${0##*/} == systemctl && $# == 2 && $1 == is-active && $2 == c640-battery-limit.service ]] || exit 99
case "$PREVIEW_CASE" in
    ec-inactive) echo inactive; exit 3 ;;
    ec-active) echo active; exit 0 ;;
    *) echo "Cannot connect to bus" >&2; exit 1 ;;
esac
EOF_PROBE
    chmod +x "$preview_bin/systemctl" || exit 1
    for tool in sudo service modprobe udevadm alsactl ectool c640-ec; do
        ln -s systemctl "$preview_bin/$tool" || exit 1
    done
    for scenario in audio power ec-inactive ec-active ec-unknown ec-hook; do
        component="${scenario%%-*}"
        installer="$REPO_ROOT/$component/install-$component.sh"
        if [ "$component" = ec ]; then
            installer="$preview_root/ec/install-ec.sh"
            if [ "$scenario" = ec-hook ]; then
                printf 'unowned\n' > "$hook"
                chmod +x "$hook" || exit 1
            else
                [[ ! -e "$hook" && ! -L "$hook" ]] || exit 1
            fi
        fi
        log="$SANDBOX/$scenario.preview"
        : > "$SANDBOX/calls"
        printf 'managed\n' > "$SANDBOX/managed"
        printf 'backup\n' > "$SANDBOX/backups/original"
        cat > "$manifest" << EOF_MANIFEST
{"version":"2.0","records":[{"target":"$SANDBOX/managed","component":"$component","was_existing":true,"backup":"$SANDBOX/backups/original","installed_at":"2026-01-01 00:00:00"}],"services":[],"groups":[]}
EOF_MANIFEST
        cp "$manifest" "$manifest.before"
        rc=0
        PATH="$preview_bin:$PATH" PREVIEW_CALLS="$SANDBOX/calls" PREVIEW_CASE="$scenario" TMPDIR="$SANDBOX" \
            LOG_FILE="$log" CROS_ENABLEMENT_MANIFEST_DIR="$SANDBOX/manifest" \
            CROS_ENABLEMENT_BACKUP_DIR="$SANDBOX/backups" CROS_ENABLEMENT_ALLOWED_PREFIXES="$SANDBOX/" \
            "$REAL_BASH" "$installer" --uninstall --dry-run > "$SANDBOX/out" 2>&1 || rc=$?
        assert_eq 0 "$rc" "$scenario: preview succeeds"
        if [ "$scenario" = ec-hook ]; then
            assert_eq "" "$(cat "$SANDBOX/calls")" "ec-hook: refused before daemon probe"
            assert_contains "Would REFUSE uninstall. Cannot establish ownership of the executable EC resume hook" "$(cat "$log")" "ec-hook: refusal logged"
            assert_not_contains "Would record the staged ec uninstall markers" "$(cat "$log")" "ec-hook: no staged preview"
            assert_eq unowned "$(cat "$hook")" "ec-hook: contents unchanged"
            if [ -x "$hook" ]; then ok; else fail "ec-hook: executable bit removed"; fi
        elif [ "$component" = ec ]; then
            assert_eq "systemctl is-active c640-battery-limit.service" "$(cat "$SANDBOX/calls")" "$scenario: only daemon probe"
            if [ "$scenario" = ec-inactive ]; then
                assert_contains "Would record the staged ec uninstall markers" "$(cat "$log")" "$scenario: staged preview logged"
            else
                assert_contains "Would REFUSE to continue the EC uninstall" "$(cat "$log")" "$scenario: refusal logged"
                assert_not_contains "Would record the staged ec uninstall markers" "$(cat "$log")" "$scenario: no staged preview"
            fi
            assert_not_contains "EC utilities removed" "$(cat "$SANDBOX/out")" "ec: no removal claim"
        else
            assert_eq "" "$(cat "$SANDBOX/calls")" "$scenario: no host commands"
            assert_contains "[DRY-RUN] Uninstall preview complete" "$(cat "$log")" "$scenario: preview logged"
        fi
        assert_not_contains "[SUCCESS]" "$(cat "$log")" "$scenario: no removal success"
        if cmp -s "$manifest" "$manifest.before"; then ok; else fail "$scenario: manifest changed"; fi
        assert_eq managed "$(cat "$SANDBOX/managed")" "$scenario: target unchanged"
        assert_eq backup "$(cat "$SANDBOX/backups/original")" "$scenario: backup unchanged"
    done
}

test_all_pass() {
    new_case "all-pass"
    assert_eq "0" "$LAST_RC" "all-pass: rc 0 when every component succeeds"
    assert_file_exists "$CASE_DIR/keyboard.log" "all-pass: keyboard ran"
    assert_contains "keyboard --install" "$(cat "$CASE_DIR/keyboard.log")" "all-pass: keyboard invoked with --install only (no flag forwarding in plain --all)"
    assert_file_exists "$CASE_DIR/audio.log" "all-pass: audio ran"
    assert_file_exists "$CASE_DIR/fingerprint.log" "all-pass: fingerprint ran"
    assert_file_exists "$CASE_DIR/power.log" "all-pass: power ran"
    assert_file_exists "$CASE_DIR/check.log" "all-pass: check ran"
    assert_contains "$SUCCESS_BANNER" "$LAST_OUT" "all-pass: success banner printed"
    assert_contains "Check any fingerprint activation warnings before enrolling" "$LAST_OUT" "all-pass: summary qualifies fingerprint activation"
    assert_not_contains "WITH FAILURES" "$LAST_OUT" "all-pass: no WITH FAILURES summary"
}

test_install_prep_failure_continues() {
    # Leave the installer executable. Ignoring the preparation error would
    # otherwise run it successfully and hide the failure.
    mkdir -p "$SANDBOX/fail-chmod"
    cat > "$SANDBOX/fail-chmod/chmod" << 'STUB'
#!/usr/bin/env bash
case "$2" in
    */audio/install-audio.sh) exit 7 ;;
esac
exec "$REAL_CHMOD" "$@"
STUB
    chmod +x "$SANDBOX/fail-chmod/chmod"
    REAL_CHMOD="$(command -v chmod)" PATH="$SANDBOX/fail-chmod:$PATH" new_case install-prep-failure
    assert_rc_nonzero "$LAST_RC" "audio preparation failure propagates"
    if [ -e "$CASE_DIR/audio.log" ]; then fail "audio ran after chmod failed"; fi
    assert_file_exists "$CASE_DIR/fingerprint.log" "fingerprint ran after audio preparation failure"
    assert_file_exists "$CASE_DIR/check.log" "check ran after audio preparation failure"
    assert_contains "WITH FAILURES" "$LAST_OUT" "audio preparation failure reported"
    assert_not_contains "$SUCCESS_BANNER" "$LAST_OUT" "no success banner after preparation failure"
}

test_audio_failure_continues() {
    new_case "audio-failure" "audio"
    assert_rc_nonzero "$LAST_RC" "audio-failure: rc nonzero when audio fails"
    assert_file_exists "$CASE_DIR/audio.log" "audio-failure: audio ran"
    assert_file_exists "$CASE_DIR/fingerprint.log" "audio-failure: fingerprint ran after audio failure"
    assert_file_exists "$CASE_DIR/power.log" "audio-failure: power ran after audio failure"
    assert_file_exists "$CASE_DIR/check.log" "audio-failure: check ran after audio failure"
    assert_contains "WITH FAILURES" "$LAST_OUT" "audio-failure: WITH FAILURES summary printed"
    assert_not_contains "$SUCCESS_BANNER" "$LAST_OUT" "audio-failure: no success banner"
}

test_keyboard_failure_continues() {
    new_case "keyboard-failure" "keyboard"
    assert_rc_nonzero "$LAST_RC" "keyboard-failure: rc nonzero when keyboard fails"
    assert_file_exists "$CASE_DIR/keyboard.log" "keyboard-failure: keyboard ran"
    assert_file_exists "$CASE_DIR/audio.log" "keyboard-failure: audio ran after keyboard failure"
    assert_file_exists "$CASE_DIR/fingerprint.log" "keyboard-failure: fingerprint ran after keyboard failure"
    assert_file_exists "$CASE_DIR/power.log" "keyboard-failure: power ran after keyboard failure"
    assert_file_exists "$CASE_DIR/check.log" "keyboard-failure: check ran after keyboard failure"
    assert_contains "WITH FAILURES" "$LAST_OUT" "keyboard-failure: WITH FAILURES summary printed"
    assert_not_contains "$SUCCESS_BANNER" "$LAST_OUT" "keyboard-failure: no success banner"
}

test_check_failure_fails_all() {
    new_case "check-failure" "check"
    assert_rc_nonzero "$LAST_RC" "check-failure: rc nonzero when check fails"
    assert_file_exists "$CASE_DIR/keyboard.log" "check-failure: keyboard ran"
    assert_file_exists "$CASE_DIR/audio.log" "check-failure: audio ran"
    assert_file_exists "$CASE_DIR/fingerprint.log" "check-failure: fingerprint ran"
    assert_file_exists "$CASE_DIR/power.log" "check-failure: power ran"
    assert_file_exists "$CASE_DIR/check.log" "check-failure: check ran"
    assert_contains "WITH FAILURES" "$LAST_OUT" "check-failure: WITH FAILURES summary printed"
    assert_not_contains "$SUCCESS_BANNER" "$LAST_OUT" "check-failure: no success banner"
}

test_dry_previews
test_all_pass
test_audio_failure_continues
test_install_prep_failure_continues
test_keyboard_failure_continues
test_check_failure_fails_all
test_uninstall_prep_failure_continues
test_owned_previews

echo "setup-all-test: PASS=$PASS FAIL=$FAIL"
if [ "$FAIL" -ne 0 ]; then
    exit 1
fi
