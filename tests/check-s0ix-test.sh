#!/usr/bin/env bash
# SPDX-License-Identifier: MIT
# tests/check-s0ix-test.sh - Exit-status tests for scripts/check-s0ix.sh (#66)
#
# Invocation (non-root, no hardware, no real suspend):
#   bash tests/check-s0ix-test.sh
#
# Hermetic: a fake PMC dir is injected via C640_PMC_DIR and a fake
# mem_sleep file via C640_MEM_SLEEP_FILE; sleep durations are set to 0
# via the C640_S0IX_*_SECONDS seams. PATH stubs provide sudo (executes
# the stubbed command), rtcwake (stateful: flips the PMC counter to the
# per-case AFTER value in after.txt, or exits with rtcwake.rc),
# mount (no-op) and lspci (fixed ASPM line). No real rtcwake/suspend
# is ever executed: sudo rtcwake resolves to the stub first in PATH.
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

SANDBOX="$(mktemp -d "${TMPDIR:-/tmp}/check-s0ix-test-XXXXXX")"
cleanup_sandbox() {
    case "$SANDBOX" in
        "${TMPDIR:-/tmp}"/check-s0ix-test-* | /tmp/check-s0ix-test-*)
            rm -rf -- "$SANDBOX"
            ;;
    esac
}
trap cleanup_sandbox EXIT

REAL_CAT="$(command -v cat)"
export REAL_CAT

# ---------------------------------------------------------------------------
# Stub template. rtcwake is stateful via $STUB_CASE_DIR:
#   after.txt    -> value written into the PMC counter on successful rtcwake
#   rtcwake.rc   -> exit code for rtcwake (no counter flip when non-zero file present)
# ---------------------------------------------------------------------------
TEMPLATE_STUB="$SANDBOX/template-stubbin"
mkdir -p "$TEMPLATE_STUB"

cat > "$TEMPLATE_STUB/sudo" << 'EOF'
#!/usr/bin/env bash
if [ -n "${STUB_CASE_DIR:-}" ]; then
    printf '%s\n' "$*" >> "$STUB_CASE_DIR/sudo.log"
fi
if [ "${1:-}" = "-u" ]; then
    shift 2
fi
exec "$@"
EOF

cat > "$TEMPLATE_STUB/rtcwake" << 'EOF'
#!/usr/bin/env bash
if [ -n "${STUB_CASE_DIR:-}" ]; then
    printf '%s\n' "$*" >> "$STUB_CASE_DIR/rtcwake.log"
    if [ -f "$STUB_CASE_DIR/rtcwake.rc" ]; then
        exit "$(cat "$STUB_CASE_DIR/rtcwake.rc")"
    fi
    if [ -f "$STUB_CASE_DIR/after.txt" ] && [ -n "${C640_PMC_DIR:-}" ]; then
        cat "$STUB_CASE_DIR/after.txt" > "$C640_PMC_DIR/slp_s0_residency_usec"
    fi
fi
exit 0
EOF

cat > "$TEMPLATE_STUB/mount" << 'EOF'
#!/usr/bin/env bash
exit 0
EOF

cat > "$TEMPLATE_STUB/lspci" << 'EOF'
#!/usr/bin/env bash
printf '%s\n' "00:1c.0 PCI bridge LnkCtl: ASPM L1 Enabled"
EOF
chmod +x "$TEMPLATE_STUB"/*

CASE_DIR=""
LAST_RC=0
LAST_OUT=""

new_case() {
    # $1=case name (unique)
    CASE_DIR="$SANDBOX/$1"
    mkdir -p "$CASE_DIR/stubbin" "$CASE_DIR/pmc"
    cp "$TEMPLATE_STUB"/* "$CASE_DIR/stubbin/"
    printf '[s2idle] deep\n' > "$CASE_DIR/mem_sleep"
    : > "$CASE_DIR/sudo.log"
    : > "$CASE_DIR/rtcwake.log"
}

invoke_s0ix() {
    # $1=case dir, rest = s0ix args. Sets LAST_RC/LAST_OUT.
    local case_dir="$1"
    shift
    LAST_RC=0
    PATH="$case_dir/stubbin:$PATH" STUB_CASE_DIR="$case_dir" \
        LOG_FILE="$case_dir/check-s0ix.log" \
        C640_PMC_DIR="$case_dir/pmc" C640_MEM_SLEEP_FILE="$case_dir/mem_sleep" \
        C640_S0IX_PRE_SLEEP_SECONDS=0 C640_S0IX_SUSPEND_SECONDS=10 \
        C640_S0IX_POST_SLEEP_SECONDS=0 REAL_CAT="$REAL_CAT" \
        bash "$REPO_ROOT/scripts/check-s0ix.sh" "$@" > "$case_dir/out.txt" 2> "$case_dir/err.txt" || LAST_RC=$?
    LAST_OUT="$(cat "$case_dir/out.txt" "$case_dir/err.txt" 2> /dev/null || true)"
}

set_counter() {
    # $1=case dir $2=before value $3=after value
    printf '%s\n' "$2" > "$1/pmc/slp_s0_residency_usec"
    printf '%s\n' "$3" > "$1/after.txt"
}

# Missing counter -> 3 (unavailable), before any suspend.
test_missing_counter() {
    new_case missing-counter
    invoke_s0ix "$CASE_DIR" --test-suspend
    assert_eq "3" "$LAST_RC" "missing counter: rc 3 unavailable"
    assert_contains "UNAVAILABLE" "$LAST_OUT" "missing counter: unavailable summary printed"
    assert_eq "" "$(cat "$CASE_DIR/rtcwake.log")" "missing counter: rtcwake never invoked"
}

# Unreadable counter (counter path is a directory; read fails non-root) -> 3.
test_unreadable_counter() {
    new_case unreadable-counter
    mkdir -p "$CASE_DIR/pmc/slp_s0_residency_usec"
    printf '9000000\n' > "$CASE_DIR/after.txt"
    invoke_s0ix "$CASE_DIR" --test-suspend
    assert_eq "3" "$LAST_RC" "unreadable counter (directory): rc 3 unavailable"
    assert_contains "UNAVAILABLE" "$LAST_OUT" "unreadable counter: unavailable summary printed"
}

# Non-numeric counter -> 3 (never treated as 0 / arithmetic input).
test_nonnumeric_counter() {
    new_case nonnumeric-counter
    set_counter "$CASE_DIR" "not-a-number" "9000000"
    invoke_s0ix "$CASE_DIR" --test-suspend
    assert_eq "3" "$LAST_RC" "non-numeric counter: rc 3 unavailable"
    assert_contains "UNAVAILABLE" "$LAST_OUT" "non-numeric counter: unavailable summary printed"
}

# Delta 0 -> 1 (fail).
test_delta_zero() {
    new_case delta-zero
    set_counter "$CASE_DIR" "1000000" "1000000"
    invoke_s0ix "$CASE_DIR" --test-suspend
    assert_eq "1" "$LAST_RC" "delta 0: rc 1 fail"
    assert_contains "FAILED" "$LAST_OUT" "delta 0: FAILED summary printed"
}

# Low delta (1s) -> 2 (partial).
test_delta_low() {
    new_case delta-low
    set_counter "$CASE_DIR" "1000000" "2000000"
    invoke_s0ix "$CASE_DIR" --test-suspend
    assert_eq "2" "$LAST_RC" "delta 1s (<7s): rc 2 partial"
    assert_contains "PARTIAL" "$LAST_OUT" "delta low: PARTIAL summary printed"
}

# High delta (8s >= 7s) -> 0 (pass).
test_delta_high() {
    new_case delta-high
    set_counter "$CASE_DIR" "1000000" "9000000"
    invoke_s0ix "$CASE_DIR" --test-suspend
    assert_eq "0" "$LAST_RC" "delta 8s (>=7s): rc 0 pass"
    assert_contains "PASSED" "$LAST_OUT" "delta high: PASSED summary printed"
}

# rtcwake exit non-zero -> 1 (fail), captured explicitly.
test_rtcwake_failure() {
    new_case rtcwake-fail
    set_counter "$CASE_DIR" "1000000" "9000000"
    printf '1\n' > "$CASE_DIR/rtcwake.rc"
    invoke_s0ix "$CASE_DIR" --test-suspend
    assert_eq "1" "$LAST_RC" "rtcwake rc1: rc 1 fail"
    assert_contains "FAILED" "$LAST_OUT" "rtcwake rc1: FAILED summary printed"
    assert_contains "rtcwake/resume failed" "$LAST_OUT" "rtcwake rc1: failure reason printed"
}

# AFTER read non-numeric -> 3 (validated at both reads).
test_after_nonnumeric() {
    new_case after-nonnumeric
    set_counter "$CASE_DIR" "1000000" "garbage"
    invoke_s0ix "$CASE_DIR" --test-suspend
    assert_eq "3" "$LAST_RC" "after non-numeric: rc 3 unavailable"
    assert_contains "UNAVAILABLE" "$LAST_OUT" "after non-numeric: unavailable summary printed"
}

# Non-test (info) mode, PMC missing -> 3, warnings kept.
test_info_missing_pmc() {
    new_case info-missing-pmc
    invoke_s0ix "$CASE_DIR"
    assert_eq "3" "$LAST_RC" "info missing PMC: rc 3 unavailable"
    assert_contains "not available or unreadable" "$LAST_OUT" "info missing PMC: warning kept"
    assert_contains "UNAVAILABLE" "$LAST_OUT" "info missing PMC: unavailable summary printed"
}

# Info mode, s2idle absent (PMC present) -> 3.
test_info_no_s2idle() {
    new_case info-no-s2idle
    printf 'deep [mem]\n' > "$CASE_DIR/mem_sleep"
    printf '12345\n' > "$CASE_DIR/pmc/slp_s0_residency_usec"
    invoke_s0ix "$CASE_DIR"
    assert_eq "3" "$LAST_RC" "info s2idle absent: rc 3 unavailable"
    assert_contains "not advertised" "$LAST_OUT" "info s2idle absent: warning kept"
}

# Info mode, s2idle + readable PMC -> 0 (assessable; no test run).
test_info_ok() {
    new_case info-ok
    printf '12345\n' > "$CASE_DIR/pmc/slp_s0_residency_usec"
    invoke_s0ix "$CASE_DIR"
    assert_eq "0" "$LAST_RC" "info assessable: rc 0"
    assert_contains "Found PMC Core" "$LAST_OUT" "info assessable: PMC value printed"
    assert_eq "" "$(cat "$CASE_DIR/rtcwake.log")" "info assessable: rtcwake never invoked"
}

test_missing_counter
test_unreadable_counter
test_nonnumeric_counter
test_delta_zero
test_delta_low
test_delta_high
test_rtcwake_failure
test_after_nonnumeric
test_info_missing_pmc
test_info_no_s2idle
test_info_ok

echo "check-s0ix-test: PASS=$PASS FAIL=$FAIL"
if [ "$FAIL" -ne 0 ]; then
    exit 1
fi
