#!/usr/bin/env bash
# SPDX-License-Identifier: MIT
# tests/sysreport-test.sh - Fail-closed redaction tests for scripts/sysreport.sh (#61)
#
# Invocation (non-root, no hardware):
#   bash tests/sysreport-test.sh
#
# Hermetic: every collector command the script calls (hostname, uname,
# lspci, lsusb, dmesg, aplay, wpctl, ls, cat) plus sed/find are PATH
# stubs. cat intercepts the absolute sysfs/proc/etc paths and emits
# synthetic fixtures; sed/find delegate to the real tools unless a
# per-case marker forces the redaction/listing failure being tested.
# TMPDIR and the archive output dir are per-case sandboxes.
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
    # $1=expected $2=actual $3=message
    if [ "$1" = "$2" ]; then
        ok
    else
        fail "$3 (expected: '$1', got: '$2')"
    fi
}

assert_contains() {
    # $1=needle $2=haystack $3=message
    if printf '%s' "$2" | grep -qF -- "$1"; then
        ok
    else
        fail "$3 (missing: '$1')"
    fi
}

assert_not_contains() {
    # $1=needle $2=haystack $3=message
    if printf '%s' "$2" | grep -qF -- "$1"; then
        fail "$3 (unexpected: '$1')"
    else
        ok
    fi
}

SECRET_MAC="00:1a:2b:3c:4d:5e"
SECRET_IP="203.0.113.77"
SECRET_EMAIL="alice.secret@example.com"
SECRET_HOME="/home/alice.secret"
SECRET_HOSTNAME="c640secret-host"
SECRET_SERIAL="SECRET12345"
export SECRET_MAC SECRET_IP SECRET_EMAIL SECRET_HOME SECRET_HOSTNAME SECRET_SERIAL

SANDBOX="$(mktemp -d "${TMPDIR:-/tmp}/sysreport-test-XXXXXX")"
cleanup_sandbox() {
    case "$SANDBOX" in
        "${TMPDIR:-/tmp}"/sysreport-test-* | /tmp/sysreport-test-*)
            rm -rf -- "$SANDBOX"
            ;;
    esac
}
trap cleanup_sandbox EXIT

REAL_CAT="$(command -v cat)"
REAL_SED="$(command -v sed)"
REAL_FIND="$(command -v find)"
export REAL_CAT REAL_SED REAL_FIND

# ---------------------------------------------------------------------------
# Stub template. Marker files in $STUB_CASE_DIR force failures:
#   sed.fail   -> sed exits 1 only for redaction invocations (args with <MAC>)
#   find.fail  -> find exits 1
#   uname.fail -> uname exits 1 (empty collected file via redirection)
# ---------------------------------------------------------------------------
TEMPLATE_STUB="$SANDBOX/template-stubbin"
mkdir -p "$TEMPLATE_STUB"

cat > "$TEMPLATE_STUB/hostname" << 'EOF'
#!/usr/bin/env bash
printf '%s\n' "${SECRET_HOSTNAME:-c640secret-host}"
EOF

cat > "$TEMPLATE_STUB/uname" << 'EOF'
#!/usr/bin/env bash
if [ -n "${STUB_CASE_DIR:-}" ] && [ -f "$STUB_CASE_DIR/uname.fail" ]; then
    exit 1
fi
printf 'Linux %s 6.0.0-test %s %s %s\n' "${SECRET_HOSTNAME:-c640secret-host}" "${SECRET_MAC:-00:1a:2b:3c:4d:5e}" "${SECRET_IP:-203.0.113.77}" "${SECRET_EMAIL:-alice.secret@example.com}"
EOF

cat > "$TEMPLATE_STUB/lspci" << 'EOF'
#!/usr/bin/env bash
printf 'Ethernet %s addr %s mail %s home %s host=%s Serial Number: %s\n' "${SECRET_MAC:-00:1a:2b:3c:4d:5e}" "${SECRET_IP:-203.0.113.77}" "${SECRET_EMAIL:-alice.secret@example.com}" "${SECRET_HOME:-/home/alice.secret}" "${SECRET_HOSTNAME:-c640secret-host}" "${SECRET_SERIAL:-SECRET12345}"
EOF

cat > "$TEMPLATE_STUB/lsusb" << 'EOF'
#!/usr/bin/env bash
printf 'Bus 001 Device 002: ID 1234:5678 %s %s SN: %s\n' "${SECRET_MAC:-00:1a:2b:3c:4d:5e}" "${SECRET_EMAIL:-alice.secret@example.com}" "${SECRET_SERIAL:-SECRET12345}"
EOF

cat > "$TEMPLATE_STUB/dmesg" << 'EOF'
#!/usr/bin/env bash
printf 'kernel: device %s ip %s mail %s path %s host=%s Serial Number: %s\n' "${SECRET_MAC:-00:1a:2b:3c:4d:5e}" "${SECRET_IP:-203.0.113.77}" "${SECRET_EMAIL:-alice.secret@example.com}" "${SECRET_HOME:-/home/alice.secret}" "${SECRET_HOSTNAME:-c640secret-host}" "${SECRET_SERIAL:-SECRET12345}"
EOF

cat > "$TEMPLATE_STUB/aplay" << 'EOF'
#!/usr/bin/env bash
printf 'card 0: %s %s %s\n' "${SECRET_EMAIL:-alice.secret@example.com}" "${SECRET_IP:-203.0.113.77}" "${SECRET_HOME:-/home/alice.secret}"
EOF

cat > "$TEMPLATE_STUB/wpctl" << 'EOF'
#!/usr/bin/env bash
printf 'PipeWire %s %s\n' "${SECRET_HOSTNAME:-c640secret-host}" "${SECRET_MAC:-00:1a:2b:3c:4d:5e}"
EOF

cat > "$TEMPLATE_STUB/ls" << 'EOF'
#!/usr/bin/env bash
printf 'crwxrwx--- 1 root root 10, 200 /dev/cros_fp %s\n' "${SECRET_EMAIL:-alice.secret@example.com}"
EOF

cat > "$TEMPLATE_STUB/cat" << 'EOF'
#!/usr/bin/env bash
for arg in "$@"; do
    case "$arg" in
        *"/dmi/id/product_name")
            printf 'HP Pro c640 host=%s mac %s\n' "${SECRET_HOSTNAME:-c640secret-host}" "${SECRET_MAC:-00:1a:2b:3c:4d:5e}"
            exit 0
            ;;
        *"/dmi/id/product_family")
            printf 'Hatch family %s\n' "${SECRET_IP:-203.0.113.77}"
            exit 0
            ;;
        *"/dmi/id/bios_version")
            printf 'bios Serial Number: %s mail %s\n' "${SECRET_SERIAL:-SECRET12345}" "${SECRET_EMAIL:-alice.secret@example.com}"
            exit 0
            ;;
        "/proc/cmdline")
            printf 'BOOT_IMAGE=/vmlinuz root=UUID=x host=%s %s %s %s %s\n' "${SECRET_HOSTNAME:-c640secret-host}" "${SECRET_MAC:-00:1a:2b:3c:4d:5e}" "${SECRET_IP:-203.0.113.77}" "${SECRET_EMAIL:-alice.secret@example.com}" "${SECRET_HOME:-/home/alice.secret}"
            exit 0
            ;;
        "/etc/os-release")
            printf 'PRETTY_NAME="HP Pro c640 %s"\nID=ubuntu\n' "${SECRET_HOSTNAME:-c640secret-host}"
            exit 0
            ;;
        "/sys/power/mem_sleep")
            printf '[s2idle] deep\n'
            exit 0
            ;;
        *"/power_supply/BAT0/uevent")
            printf 'POWER_SUPPLY_NAME=BAT0 mail %s\n' "${SECRET_EMAIL:-alice.secret@example.com}"
            exit 0
            ;;
    esac
done
exec "${REAL_CAT:-/usr/bin/cat}" "$@"
EOF

cat > "$TEMPLATE_STUB/sed" << 'EOF'
#!/usr/bin/env bash
if [ -n "${STUB_CASE_DIR:-}" ] && [ -f "$STUB_CASE_DIR/sed.fail" ]; then
    for arg in "$@"; do
        case "$arg" in
            *"<MAC>"*)
                printf 'stub sed: forced redaction failure\n' >&2
                exit 1
                ;;
        esac
    done
fi
exec "${REAL_SED:-/usr/bin/sed}" "$@"
EOF

cat > "$TEMPLATE_STUB/find" << 'EOF'
#!/usr/bin/env bash
if [ -n "${STUB_CASE_DIR:-}" ] && [ -f "$STUB_CASE_DIR/find.fail" ]; then
    printf 'stub find: forced failure\n' >&2
    exit 1
fi
exec "${REAL_FIND:-/usr/bin/find}" "$@"
EOF
chmod +x "$TEMPLATE_STUB"/*

CASE_DIR=""
LAST_RC=0
LAST_OUT=""

new_case() {
    # $1=case name (unique)
    CASE_DIR="$SANDBOX/$1"
    mkdir -p "$CASE_DIR/stubbin" "$CASE_DIR/tmp" "$CASE_DIR/out"
    cp "$TEMPLATE_STUB"/* "$CASE_DIR/stubbin/"
    : > "$CASE_DIR/sysreport.log"
}

invoke_sysreport() {
    local case_dir="$1"
    LAST_RC=0
    PATH="$case_dir/stubbin:$PATH" TMPDIR="$case_dir/tmp" \
        LOG_FILE="$case_dir/sysreport.log" STUB_CASE_DIR="$case_dir" \
        C640_SYSREPORT_OUTPUT_DIR="$case_dir/out" \
        REAL_CAT="$REAL_CAT" REAL_SED="$REAL_SED" REAL_FIND="$REAL_FIND" \
        bash "$REPO_ROOT/scripts/sysreport.sh" > "$case_dir/out.txt" 2> "$case_dir/err.txt" || LAST_RC=$?
    LAST_OUT="$(cat "$case_dir/out.txt" "$case_dir/err.txt" 2> /dev/null || true)"
}

find_archives() {
    # $1=dir -> archive/temp-archive paths under it (may be empty).
    # Temp archives are mktemp-created as .c640-diagnostic-XXXXXX (#61 F1).
    find "$1" -name 'c640-diagnostic-*.tar.gz' -o -name '.c640-diagnostic-*' 2> /dev/null || true
}

SNAP_REPO_BEFORE=""
SNAP_CWD_BEFORE=""

take_archive_snapshots() {
    # Snapshot repo-root and cwd archive lists before a run, so abort-case
    # assertions can require "no NEW archive" without false-failing on a
    # pre-existing archive from a manual local sysreport run.
    SNAP_REPO_BEFORE="$(find "$REPO_ROOT" -maxdepth 1 -name 'c640-diagnostic-*.tar.gz' 2> /dev/null | sort || true)"
    SNAP_CWD_BEFORE="$(find "$PWD" -maxdepth 1 -name 'c640-diagnostic-*.tar.gz' 2> /dev/null | sort || true)"
}

assert_no_archive_anywhere() {
    # $1=case dir $2=message prefix. Case dir must be absolutely empty of
    # archives; repo root/cwd must show no NEW archive vs the snapshot
    # taken before the run (call take_archive_snapshots first).
    local found=""
    found="$(find_archives "$1")"
    assert_eq "" "$found" "$2: no archive in case dir"
    found="$(find "$REPO_ROOT" -maxdepth 1 -name 'c640-diagnostic-*.tar.gz' 2> /dev/null | sort || true)"
    assert_eq "$SNAP_REPO_BEFORE" "$found" "$2: no new archive in repo root dest dir"
    found="$(find "$PWD" -maxdepth 1 -name 'c640-diagnostic-*.tar.gz' 2> /dev/null | sort || true)"
    assert_eq "$SNAP_CWD_BEFORE" "$found" "$2: no new archive in cwd"
}

assert_no_staging_left() {
    # $1=case dir $2=message prefix
    local found=""
    found="$(find "$1/tmp" -maxdepth 1 -name 'c640-sysreport-*' 2> /dev/null || true)"
    assert_eq "" "$found" "$2: REPORT_DIR/file-list staging cleaned from TMPDIR sandbox"
}

# (a) Redaction (sed) failure -> rc!=0, no archive, staging cleaned.
test_redaction_failure_aborts() {
    new_case redact-fail
    : > "$CASE_DIR/sed.fail"

    take_archive_snapshots
    invoke_sysreport "$CASE_DIR"
    assert_eq "1" "$LAST_RC" "redact-fail: rc 1 on sed failure during redaction"
    assert_contains "Redaction failure" "$LAST_OUT" "redact-fail: stderr mentions redaction failure"
    assert_not_contains "bundle is redacted" "$LAST_OUT" "redact-fail: never claims bundle is redacted"
    assert_not_contains "generated successfully" "$LAST_OUT" "redact-fail: no success line"
    assert_no_archive_anywhere "$CASE_DIR" "redact-fail"
    assert_no_staging_left "$CASE_DIR" "redact-fail"
}

# (b) Success: archive mode 0600, no synthetic secret leaks, replacements present.
test_success_redacts() {
    new_case success

    invoke_sysreport "$CASE_DIR"
    assert_eq "0" "$LAST_RC" "success: rc 0"
    assert_contains "generated successfully" "$LAST_OUT" "success: success line"
    assert_contains "bundle is redacted" "$LAST_OUT" "success: redacted note only on full success"

    local archive_path=""
    archive_path="$(find "$CASE_DIR/out" -maxdepth 1 -name 'c640-diagnostic-*.tar.gz' 2> /dev/null || true)"
    if [ -z "$archive_path" ]; then
        fail "success: archive exists in output dir"
        return
    fi
    ok
    assert_eq "600" "$(stat -c %a "$archive_path")" "success: archive mode 0600"

    local extract_dir="$CASE_DIR/extract"
    mkdir -p "$extract_dir"
    if ! tar -xzf "$archive_path" -C "$extract_dir" 2> /dev/null; then
        fail "success: archive extracts"
        return
    fi
    ok

    local secret=""
    for secret in "$SECRET_MAC" "$SECRET_IP" "$SECRET_EMAIL" "$SECRET_HOME" "$SECRET_HOSTNAME" "$SECRET_SERIAL"; do
        if grep -R -qF -- "$secret" "$extract_dir" 2> /dev/null; then
            fail "success: secret leaked into bundle: $secret"
        else
            ok
        fi
    done

    local replacement=""
    for replacement in "<MAC>" "<IP>" "<EMAIL>" "<HOSTNAME>" "<SERIAL>" "<USER>"; do
        if grep -R -qF -- "$replacement" "$extract_dir" 2> /dev/null; then
            ok
        else
            fail "success: redaction replacement present: $replacement"
        fi
    done

    assert_no_staging_left "$CASE_DIR" "success"
}

# (c) find/list failure -> rc!=0, no archive.
test_find_failure_aborts() {
    new_case find-fail
    : > "$CASE_DIR/find.fail"

    take_archive_snapshots
    invoke_sysreport "$CASE_DIR"
    assert_eq "1" "$LAST_RC" "find-fail: rc 1 on find failure"
    assert_contains "Redaction failure" "$LAST_OUT" "find-fail: stderr mentions redaction/listing failure"
    assert_contains "failed to list" "$LAST_OUT" "find-fail: stderr names listing failure"
    assert_not_contains "bundle is redacted" "$LAST_OUT" "find-fail: never claims bundle is redacted"
    assert_no_archive_anywhere "$CASE_DIR" "find-fail"
    assert_no_staging_left "$CASE_DIR" "find-fail"
}

# (d) Collector failure -> rc0, visible per-section warning + summary, archive exists.
test_collector_failure_warns() {
    new_case collector-fail
    : > "$CASE_DIR/uname.fail"

    invoke_sysreport "$CASE_DIR"
    assert_eq "0" "$LAST_RC" "collector-fail: rc 0 despite missing optional collector"
    assert_contains "missing or empty: system/uname.txt" "$LAST_OUT" "collector-fail: warning names missing section"
    assert_contains "Missing or empty diagnostic sections" "$LAST_OUT" "collector-fail: final summary lists missing sections"
    assert_contains "bundle is redacted" "$LAST_OUT" "collector-fail: redacted note on fully redacted (warned) bundle"
    local found=""
    found="$(find_archives "$CASE_DIR/out")"
    if [ -n "$found" ]; then
        ok
    else
        fail "collector-fail: archive exists despite collector warning"
    fi
    assert_no_staging_left "$CASE_DIR" "collector-fail"
}

# (e) Pre-planted symlink at the literal mktemp template name in the
# output dir must be ignored: the mktemp-created archive is an
# unpredictable O_EXCL regular file, so the symlink target (victim)
# stays byte-unchanged and the published archive is a regular 0600 file.
test_preplanted_symlink_ignored() {
    new_case symlink-plant
    printf 'victim-bytes-do-not-touch\n' > "$CASE_DIR/victim.txt"
    ln -s "$CASE_DIR/victim.txt" "$CASE_DIR/out/.c640-diagnostic-XXXXXX"

    invoke_sysreport "$CASE_DIR"
    assert_eq "0" "$LAST_RC" "symlink-plant: rc 0 on success run"
    assert_eq "victim-bytes-do-not-touch" "$(cat "$CASE_DIR/victim.txt")" "symlink-plant: victim bytes unchanged"
    if [ -L "$CASE_DIR/out/.c640-diagnostic-XXXXXX" ]; then
        ok
    else
        fail "symlink-plant: planted symlink itself untouched"
    fi

    local archive_path=""
    archive_path="$(find "$CASE_DIR/out" -maxdepth 1 -type f -name 'c640-diagnostic-*.tar.gz' 2> /dev/null || true)"
    if [ -z "$archive_path" ]; then
        fail "symlink-plant: published archive exists"
        return
    fi
    ok
    if [ -f "$archive_path" ] && [ ! -L "$archive_path" ]; then
        ok
    else
        fail "symlink-plant: published archive is a regular file, not a symlink"
    fi
    assert_eq "600" "$(stat -c %a "$archive_path")" "symlink-plant: archive mode 0600"
    assert_no_staging_left "$CASE_DIR" "symlink-plant"
}

# (f) Final archive path pre-created as a directory -> guard aborts
# nonzero, nothing published, temp archive cleaned by the trap.
# Approach: the script derives the final name from a timestamp at
# startup, so pre-create directories for that name across a -1s..+15s
# window around now (the run starts immediately after, so its computed
# timestamp lands inside the window).
test_final_archive_is_directory() {
    new_case final-is-dir
    local offset=0 ts=""
    for offset in -1 0 1 2 3 4 5 6 7 8 9 10 11 12 13 14 15; do
        ts="$(date -d "$offset seconds" '+%Y%m%d_%H%M%S' 2> /dev/null || true)"
        if [ -n "$ts" ]; then
            mkdir -p "$CASE_DIR/out/c640-diagnostic-$ts.tar.gz"
        fi
    done

    invoke_sysreport "$CASE_DIR"
    assert_eq "1" "$LAST_RC" "final-is-dir: rc 1 when final archive path is a directory"
    assert_contains "is a directory" "$LAST_OUT" "final-is-dir: guard message printed"
    assert_not_contains "generated successfully" "$LAST_OUT" "final-is-dir: no success line"
    assert_not_contains "bundle is redacted" "$LAST_OUT" "final-is-dir: never claims bundle is redacted"

    local published=""
    published="$(find "$CASE_DIR/out" -maxdepth 1 -type f -name 'c640-diagnostic-*.tar.gz' 2> /dev/null || true)"
    assert_eq "" "$published" "final-is-dir: no regular archive published at final path"
    published="$(find "$CASE_DIR/out" -maxdepth 1 -name '.c640-diagnostic-*' 2> /dev/null || true)"
    assert_eq "" "$published" "final-is-dir: temp archive cleaned by trap"
    published="$(find "$CASE_DIR/out" -maxdepth 1 -type d -name 'c640-diagnostic-*.tar.gz' 2> /dev/null || true)"
    if [ -n "$published" ]; then
        ok
    else
        fail "final-is-dir: pre-created directory fixture survived (guard did not delete it)"
    fi
    assert_no_staging_left "$CASE_DIR" "final-is-dir"
}

test_redaction_failure_aborts
test_success_redacts
test_find_failure_aborts
test_collector_failure_warns
test_preplanted_symlink_ignored
test_final_archive_is_directory

echo "sysreport-test: PASS=$PASS FAIL=$FAIL"
if [ "$FAIL" -ne 0 ]; then
    exit 1
fi
