#!/usr/bin/env bash
# SPDX-License-Identifier: MIT
# SPDX-FileCopyrightText: 2026 Samson <https://github.com/samson1357924>
# tests/ec-control-test.sh - Honest-state tests for scripts/c640-ec-control.sh (#59)
#
# Invocation (no root, no hardware, no real ectool):
#   bash tests/ec-control-test.sh
#
# Every case runs the control script against a fake sysfs tree via the
# C640_BAT0_DIR + C640_EC_BAT0_DIR / C640_AC_DIR + C640_EC_AC_DIR /
# C640_KBD_BACKLIGHT_DIR + C640_EC_KBD_BACKLIGHT_DIR seams (both alias
# sets exported), with PATH and C640_ECTOOL stubs for
# ectool/sudo/tee/cat/logger. C640_ECTOOL always points at the
# per-case stub (or "none", which hard-disables every fallback), so
# the bundled repo ec/bin/ectool ELF is never executed by this suite.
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

SANDBOX="$(mktemp -d "${TMPDIR:-/tmp}/ec-control-test-XXXXXX")"
cleanup_sandbox() {
    case "$SANDBOX" in
        "${TMPDIR:-/tmp}"/ec-control-test-* | /tmp/ec-control-test-*)
            rm -rf -- "$SANDBOX"
            ;;
    esac
}
trap cleanup_sandbox EXIT

REAL_TEE="$(command -v tee || echo /usr/bin/tee)"
REAL_CAT="$(command -v cat || echo /usr/bin/cat)"
export REAL_TEE REAL_CAT

# ---------------------------------------------------------------------------
# Stub template: sudo/ectool/tee/cat/logger record into $STUB_CASE_DIR and
# fail on demand via marker files (tee.fail, catstub.* markers, *.rc).
# ---------------------------------------------------------------------------
TEMPLATE_STUB="$SANDBOX/template-stubbin"
mkdir -p "$TEMPLATE_STUB"

cat > "$TEMPLATE_STUB/sudo" << 'EOF'
#!/usr/bin/env bash
if [ -n "${STUB_CASE_DIR:-}" ]; then
    printf '%s\n' "$*" >> "$STUB_CASE_DIR/sudo.log"
    if [ -f "$STUB_CASE_DIR/sudo.rc" ]; then
        exit "$(cat "$STUB_CASE_DIR/sudo.rc")"
    fi
fi
if [ "${1:-}" = "-u" ]; then
    shift 2
fi
exec "$@"
EOF

cat > "$TEMPLATE_STUB/ectool" << 'EOF'
#!/usr/bin/env bash
if [ -n "${STUB_CASE_DIR:-}" ]; then
    printf '%s\n' "$*" >> "$STUB_CASE_DIR/ectool.log"
    printf '%s\n' "$*" > "$STUB_CASE_DIR/ectool.state"
    if [ -f "$STUB_CASE_DIR/ectool.rc" ]; then
        exit "$(cat "$STUB_CASE_DIR/ectool.rc")"
    fi
fi
exit 0
EOF

cat > "$TEMPLATE_STUB/tee" << 'EOF'
#!/usr/bin/env bash
if [ -n "${STUB_CASE_DIR:-}" ] && [ -f "$STUB_CASE_DIR/tee.fail" ]; then
    printf 'stub tee: forced failure\n' >&2
    exit 1
fi
exec "${REAL_TEE:-/usr/bin/tee}" "$@"
EOF

cat > "$TEMPLATE_STUB/cat" << 'EOF'
#!/usr/bin/env bash
# Read-back mismatch simulators: the marker decides what a read-back
# sees, even after a successful write, so verification must fail.
#   catstub.bracket      charge_behaviour always "[auto] inhibit-charge force-discharge"
#   catstub.charge-always charge_behaviour always the payload file
#                        catstub.charge-always.payload (strict-parser tests)
#   catstub.charge-after-ectool charge_behaviour reads the payload file
#                        catstub.charge-after-ectool.payload only once the
#                        ectool stub has been invoked (final-probe boundary)
#   catstub.mismatch     charge_behaviour always "auto"
#   catstub.after-ectool charge_behaviour reads "auto" only once the
#                        ectool stub has been invoked (final-probe trap:
#                        the earlier sysfs verify still passes)
#   catstub.kblight      brightness always "7" (vs. the requested value)
if [ -n "${STUB_CASE_DIR:-}" ]; then
    for arg in "$@"; do
        case "$arg" in
            *max_brightness) ;;
            *charge_behaviour)
                if [ -f "$STUB_CASE_DIR/catstub.charge-always" ]; then
                    exec "${REAL_CAT:-/usr/bin/cat}" "$STUB_CASE_DIR/catstub.charge-always.payload"
                fi
                if [ -f "$STUB_CASE_DIR/catstub.charge-after-ectool" ] && [ -s "$STUB_CASE_DIR/ectool.log" ]; then
                    exec "${REAL_CAT:-/usr/bin/cat}" "$STUB_CASE_DIR/catstub.charge-after-ectool.payload"
                fi
                if [ -f "$STUB_CASE_DIR/catstub.bracket" ]; then
                    printf '[auto] inhibit-charge force-discharge\n'
                    exit 0
                fi
                if [ -f "$STUB_CASE_DIR/catstub.mismatch" ]; then
                    printf 'auto\n'
                    exit 0
                fi
                if [ -f "$STUB_CASE_DIR/catstub.after-ectool" ] && [ -s "$STUB_CASE_DIR/ectool.log" ]; then
                    printf 'auto\n'
                    exit 0
                fi
                ;;
            */brightness)
                if [ -f "$STUB_CASE_DIR/catstub.kblight-zeros" ]; then
                    printf '050\n'
                    exit 0
                fi
                if [ -f "$STUB_CASE_DIR/catstub.kblight" ]; then
                    printf '7\n'
                    exit 0
                fi
                ;;
        esac
    done
fi
exec "${REAL_CAT:-/usr/bin/cat}" "$@"
EOF

cat > "$TEMPLATE_STUB/logger" << 'EOF'
#!/usr/bin/env bash
if [ -n "${STUB_CASE_DIR:-}" ]; then
    printf '%s\n' "$*" >> "$STUB_CASE_DIR/logger.log"
fi
exit 0
EOF
chmod +x "$TEMPLATE_STUB"/*

CASE_DIR=""
LAST_RC=0
LAST_OUT=""

new_case() {
    # $1=case name (unique). Defaults: capacity 95 (above a 90 limit),
    # charge_behaviour auto, AC online, ectool stub available and succeeding.
    CASE_DIR="$SANDBOX/$1"
    mkdir -p "$CASE_DIR/bat0" "$CASE_DIR/ac" "$CASE_DIR/kbd" "$CASE_DIR/stubbin"
    cp "$TEMPLATE_STUB"/* "$CASE_DIR/stubbin/"
    printf '95\n' > "$CASE_DIR/bat0/capacity"
    printf 'auto\n' > "$CASE_DIR/bat0/charge_behaviour"
    printf '1\n' > "$CASE_DIR/ac/online"
    printf '0\n' > "$CASE_DIR/kbd/brightness"
    printf '100\n' > "$CASE_DIR/kbd/max_brightness"
    printf 'stub\n' > "$CASE_DIR/ectool.mode"
    : > "$CASE_DIR/ectool.log"
    : > "$CASE_DIR/sudo.log"
    : > "$CASE_DIR/logger.log"
    : > "$CASE_DIR/control.log"
}

invoke_control() {
    # $1=case dir $2=script path, rest = control args. Sets LAST_RC/LAST_OUT.
    local case_dir="$1" script="$2"
    shift 2
    local ectool_bin="$case_dir/stubbin/ectool"
    if [ -f "$case_dir/ectool.mode" ] && [ "$(cat "$case_dir/ectool.mode")" = "none" ]; then
        ectool_bin="none"
    fi
    LAST_RC=0
    PATH="$case_dir/stubbin:$PATH" STUB_CASE_DIR="$case_dir" \
        LOG_FILE="$case_dir/control.log" \
        C640_BAT0_DIR="$case_dir/bat0" C640_EC_BAT0_DIR="$case_dir/bat0" \
        C640_AC_DIR="$case_dir/ac" C640_EC_AC_DIR="$case_dir/ac" \
        C640_KBD_BACKLIGHT_DIR="$case_dir/kbd" C640_EC_KBD_BACKLIGHT_DIR="$case_dir/kbd" \
        C640_ECTOOL="$ectool_bin" C640_EC_ECTOOL_LOCAL_BIN="$case_dir/no-such-ectool" \
        C640_EC_EVAL_QUIET="" \
        REAL_TEE="$REAL_TEE" REAL_CAT="$REAL_CAT" \
        bash "$script" "$@" > "$case_dir/out.txt" 2> "$case_dir/err.txt" || LAST_RC=$?
    LAST_OUT="$(cat "$case_dir/out.txt" "$case_dir/err.txt" 2> /dev/null || true)"
}

run_control() {
    local case_dir="$1"
    shift
    invoke_control "$case_dir" "$REPO_ROOT/scripts/c640-ec-control.sh" "$@"
}

invoke_sleep_hook() {
    # $1=case dir $2=control bin override (or "" for the real script).
    # Sets LAST_RC/LAST_OUT from the hook's own stdout/stderr.
    local case_dir="$1" control_bin="${2:-}"
    local ectool_bin="$case_dir/stubbin/ectool"
    if [ -f "$case_dir/ectool.mode" ] && [ "$(cat "$case_dir/ectool.mode")" = "none" ]; then
        ectool_bin="none"
    fi
    if [ -z "$control_bin" ]; then
        control_bin="$REPO_ROOT/scripts/c640-ec-control.sh"
    fi
    LAST_RC=0
    PATH="$case_dir/stubbin:$PATH" STUB_CASE_DIR="$case_dir" \
        LOG_FILE="$case_dir/control.log" \
        C640_BAT0_DIR="$case_dir/bat0" C640_EC_BAT0_DIR="$case_dir/bat0" \
        C640_AC_DIR="$case_dir/ac" C640_EC_AC_DIR="$case_dir/ac" \
        C640_KBD_BACKLIGHT_DIR="$case_dir/kbd" C640_EC_KBD_BACKLIGHT_DIR="$case_dir/kbd" \
        C640_ECTOOL="$ectool_bin" C640_EC_ECTOOL_LOCAL_BIN="$case_dir/no-such-ectool" \
        C640_EC_EVAL_QUIET="" \
        C640_CONTROL_BIN="$control_bin" C640_EC_CONTROL_BIN="$control_bin" \
        REAL_TEE="$REAL_TEE" REAL_CAT="$REAL_CAT" \
        "$REPO_ROOT/ec/systemd/c640-ec-sleep.sh" post \
        > "$case_dir/hook-out.txt" 2> "$case_dir/hook-err.txt" || LAST_RC=$?
    LAST_OUT="$(cat "$case_dir/hook-out.txt" "$case_dir/hook-err.txt" 2> /dev/null || true)"
}

file_content() {
    # $1=path -> content or MISSING
    if [ -f "$1" ]; then
        cat "$1"
    else
        echo "MISSING"
    fi
}

# (a) No channel at all -> unsupported (2), RESULT line, no success text.
test_no_channel_unavailable() {
    new_case no-channel
    rm -f "$CASE_DIR/bat0/charge_behaviour"
    printf 'none\n' > "$CASE_DIR/ectool.mode"

    run_control "$CASE_DIR" battery-limit 90
    assert_eq "2" "$LAST_RC" "no-channel battery-limit: rc 2 unsupported"
    assert_contains "RESULT: unsupported action=battery-limit" "$LAST_OUT" "no-channel battery-limit: RESULT line"
    assert_not_contains "One-shot evaluation at" "$LAST_OUT" "no-channel battery-limit: no success line"

    run_control "$CASE_DIR" battery-eval 90
    assert_eq "2" "$LAST_RC" "no-channel battery-eval: rc 2 unsupported"
    assert_contains "RESULT: unsupported action=battery-eval" "$LAST_OUT" "no-channel battery-eval: RESULT line"

    run_control "$CASE_DIR" battery-full
    assert_eq "2" "$LAST_RC" "no-channel battery-full: rc 2 unsupported"
    assert_contains "RESULT: unsupported action=battery-full" "$LAST_OUT" "no-channel battery-full: RESULT line"
    assert_not_contains "restored to 100% standard mode" "$LAST_OUT" "no-channel battery-full: no success line"

    run_control "$CASE_DIR" battery-idle
    assert_eq "2" "$LAST_RC" "no-channel battery-idle: rc 2 unsupported"
    assert_not_contains "Battery charging paused" "$LAST_OUT" "no-channel battery-idle: no success line"
}

# (b) sysfs write fails AND ectool fails -> failed (1); both attempted.
#     sysfs verified but ectool fails -> also 1, even though the final
#     sysfs probe matches (every attempted channel must succeed).
test_write_failures_are_failed() {
    new_case write-fail
    : > "$CASE_DIR/tee.fail"
    printf '1\n' > "$CASE_DIR/ectool.rc"

    run_control "$CASE_DIR" battery-limit 90
    assert_eq "1" "$LAST_RC" "write-fail+ectool-fail: rc 1 failed"
    assert_contains "RESULT: failed action=battery-limit" "$LAST_OUT" "write-fail+ectool-fail: RESULT line"
    assert_not_contains "One-shot evaluation at" "$LAST_OUT" "write-fail+ectool-fail: no success line"
    assert_eq "auto" "$(file_content "$CASE_DIR/bat0/charge_behaviour")" "write-fail: sysfs unchanged"
    assert_contains "chargecontrol idle" "$(file_content "$CASE_DIR/ectool.log")" "write-fail: ectool channel still attempted"

    new_case ectool-fail-only
    printf '1\n' > "$CASE_DIR/ectool.rc"

    run_control "$CASE_DIR" battery-limit 90
    assert_eq "1" "$LAST_RC" "sysfs-ok+ectool-fail: rc 1 (all attempted channels must verify)"
    assert_contains "detail=ectool-failed" "$LAST_OUT" "sysfs-ok+ectool-fail: RESULT detail"
    assert_not_contains "final-readback-mismatch" "$LAST_OUT" "sysfs-ok+ectool-fail: final sysfs probe itself matched"
    assert_not_contains "One-shot evaluation at" "$LAST_OUT" "sysfs-ok+ectool-fail: no success line"
    assert_eq "inhibit-charge" "$(file_content "$CASE_DIR/bat0/charge_behaviour")" "sysfs-ok+ectool-fail: sysfs write did land"
}

# (c) Write succeeds but read-back does not match -> failed (1).
test_readback_mismatch() {
    new_case readback
    printf 'none\n' > "$CASE_DIR/ectool.mode"
    : > "$CASE_DIR/catstub.mismatch"

    run_control "$CASE_DIR" battery-limit 90
    assert_eq "1" "$LAST_RC" "readback mismatch: rc 1 failed"
    assert_contains "detail=sysfs-failed" "$LAST_OUT" "readback mismatch: RESULT detail"
    assert_not_contains "One-shot evaluation at" "$LAST_OUT" "readback mismatch: no success line"
    assert_eq "inhibit-charge" "$(file_content "$CASE_DIR/bat0/charge_behaviour")" "readback mismatch: the write itself landed (verification, not the write, failed)"
}

# (c2) Final read-back trap: the sysfs write verifies BEFORE the ectool
#      call, but reads back mismatched AFTER it. The shared apply path
#      must catch this with its read-only final probe (and must not
#      rewrite sysfs afterwards — the file keeps the written value).
test_final_readback_mismatch() {
    new_case final-readback
    : > "$CASE_DIR/catstub.after-ectool"

    run_control "$CASE_DIR" battery-limit 90
    assert_eq "1" "$LAST_RC" "final-readback mismatch: rc 1 failed"
    assert_contains "detail=final-readback-mismatch" "$LAST_OUT" "final-readback mismatch: RESULT detail names final read-back"
    assert_not_contains "One-shot evaluation at" "$LAST_OUT" "final-readback mismatch: no success line"
    assert_contains "chargecontrol idle" "$(file_content "$CASE_DIR/ectool.log")" "final-readback mismatch: ectool was attempted"
    assert_eq "inhibit-charge" "$(file_content "$CASE_DIR/bat0/charge_behaviour")" "final-readback mismatch: sysfs not rewritten after ectool"
}

# Bracketed real-sysfs format fidelity: "[auto] inhibit-charge
# force-discharge" must parse the bracketed active token in both directions.
test_bracketed_charge_behaviour() {
    # (a) Already in the desired bracketed mode (below limit -> auto):
    # verified with NO write at all, file byte-unchanged.
    new_case bracket-already-auto
    printf '[auto] inhibit-charge force-discharge\n' > "$CASE_DIR/bat0/charge_behaviour"
    cp "$CASE_DIR/bat0/charge_behaviour" "$CASE_DIR/bat0/charge_behaviour.expected"
    printf '10\n' > "$CASE_DIR/bat0/capacity"
    printf 'none\n' > "$CASE_DIR/ectool.mode"

    run_control "$CASE_DIR" battery-limit 90
    assert_eq "0" "$LAST_RC" "bracket already-auto: rc 0 verified without writing"
    assert_contains "One-shot evaluation at 90% completed" "$LAST_OUT" "bracket already-auto: success line"
    if cmp -s "$CASE_DIR/bat0/charge_behaviour.expected" "$CASE_DIR/bat0/charge_behaviour"; then
        ok
    else
        fail "bracket already-auto: charge_behaviour byte-unchanged"
    fi

    # (b) Read-back returns bracketed auto after we wrote inhibit-charge:
    # mismatch -> rc 1, no success (the write landed, verification failed).
    new_case bracket-readback
    printf '[auto] inhibit-charge force-discharge\n' > "$CASE_DIR/bat0/charge_behaviour"
    printf 'none\n' > "$CASE_DIR/ectool.mode"
    : > "$CASE_DIR/catstub.bracket"

    run_control "$CASE_DIR" battery-limit 90
    assert_eq "1" "$LAST_RC" "bracket readback mismatch: rc 1 failed"
    assert_not_contains "One-shot evaluation at" "$LAST_OUT" "bracket readback mismatch: no success line"
    assert_eq "inhibit-charge" "$(file_content "$CASE_DIR/bat0/charge_behaviour")" "bracket readback mismatch: write landed, verification failed"
}

# Unbracketed multi-token charge_behaviour ("auto junk") must never
# verify as-is via a first-field fallback: the wanted mode is
# written and only the read-back of the written (single-token)
# value may verify. The file changing is the proof a write happened.
test_charge_behaviour_multitoken() {
    new_case multitoken-full
    printf 'auto junk\n' > "$CASE_DIR/bat0/charge_behaviour"
    printf 'none\n' > "$CASE_DIR/ectool.mode"

    run_control "$CASE_DIR" battery-full
    assert_eq "0" "$LAST_RC" "charge_behaviour 'auto junk' battery-full: rc 0 after write+readback"
    assert_eq "auto" "$(file_content "$CASE_DIR/bat0/charge_behaviour")" "charge_behaviour 'auto junk' battery-full: write happened (file changed to plain auto)"
    assert_contains "restored to 100% standard mode" "$LAST_OUT" "charge_behaviour 'auto junk' battery-full: verified success after write"

    new_case multitoken-idle
    printf 'inhibit-charge junk\n' > "$CASE_DIR/bat0/charge_behaviour"
    printf 'none\n' > "$CASE_DIR/ectool.mode"

    run_control "$CASE_DIR" battery-idle
    assert_eq "0" "$LAST_RC" "charge_behaviour 'inhibit-charge junk' battery-idle: rc 0 after write+readback"
    assert_eq "inhibit-charge" "$(file_content "$CASE_DIR/bat0/charge_behaviour")" "charge_behaviour 'inhibit-charge junk' battery-idle: write happened (file changed to plain inhibit-charge)"
    assert_contains "Battery charging paused" "$LAST_OUT" "charge_behaviour 'inhibit-charge junk' battery-idle: verified success after write"

    new_case multitoken-eval
    printf 'inhibit-charge junk\n' > "$CASE_DIR/bat0/charge_behaviour"
    printf 'none\n' > "$CASE_DIR/ectool.mode"

    run_control "$CASE_DIR" battery-limit 90
    assert_eq "0" "$LAST_RC" "charge_behaviour 'inhibit-charge junk' battery-limit (cap>=90): rc 0 after write+readback"
    assert_eq "inhibit-charge" "$(file_content "$CASE_DIR/bat0/charge_behaviour")" "charge_behaviour multitoken eval: write happened (file changed to plain inhibit-charge)"
}

# NUL byte in charge_behaviour must never verify: bash $(cat) would
# silently drop it, turning "inhibit<NUL>-charge" into a match.
test_charge_behaviour_nul() {
    local before_hex="" after_hex=""

    new_case charge-nul-idle
    printf 'inhibit\000-charge\n' > "$CASE_DIR/bat0/charge_behaviour"
    printf 'none\n' > "$CASE_DIR/ectool.mode"
    before_hex="$(od -An -tx1 "$CASE_DIR/bat0/charge_behaviour")"

    run_control "$CASE_DIR" battery-idle
    assert_eq "1" "$LAST_RC" "charge_behaviour inhibit<NUL>-charge battery-idle: rc 1 not verified"
    assert_contains "RESULT: failed action=battery-idle" "$LAST_OUT" "charge_behaviour NUL battery-idle: RESULT line"
    assert_contains "final-readback-mismatch" "$LAST_OUT" "charge_behaviour NUL battery-idle: RESULT detail"
    assert_not_contains "Battery charging paused" "$LAST_OUT" "charge_behaviour NUL battery-idle: no success line"
    assert_not_contains "null byte" "$LAST_OUT" "charge_behaviour NUL battery-idle: no bash null-byte warning leaks"
    after_hex="$(od -An -tx1 "$CASE_DIR/bat0/charge_behaviour")"
    assert_eq "$before_hex" "$after_hex" "charge_behaviour NUL battery-idle: file untouched (no write on unreadable)"

    new_case charge-nul-full
    printf 'auto\000\n' > "$CASE_DIR/bat0/charge_behaviour"

    run_control "$CASE_DIR" battery-full
    assert_eq "1" "$LAST_RC" "charge_behaviour auto<NUL> battery-full: rc 1 even though ectool accepts"
    assert_contains "final-readback-mismatch" "$LAST_OUT" "charge_behaviour NUL battery-full: RESULT detail"
    assert_not_contains "restored to 100% standard mode" "$LAST_OUT" "charge_behaviour NUL battery-full: no verified success line"
    assert_not_contains "null byte" "$LAST_OUT" "charge_behaviour NUL battery-full: no bash null-byte warning leaks"
    assert_contains "chargecontrol normal" "$(file_content "$CASE_DIR/ectool.log")" "charge_behaviour NUL battery-full: ectool still attempted"

    new_case charge-nul-eval
    printf 'auto\000\n' > "$CASE_DIR/bat0/charge_behaviour"
    printf 'none\n' > "$CASE_DIR/ectool.mode"

    run_control "$CASE_DIR" battery-eval 90
    assert_eq "1" "$LAST_RC" "charge_behaviour NUL battery-eval: rc 1 failed"
    assert_contains "RESULT: failed action=battery-eval" "$LAST_OUT" "charge_behaviour NUL battery-eval: RESULT line"
    assert_not_contains "null byte" "$LAST_OUT" "charge_behaviour NUL battery-eval: no bash null-byte warning leaks"
}

# Strict charge_behaviour grammar (R74-09): only the canonical
# bracketed enumeration (exactly one bracketed token, no duplicates,
# only auto/inhibit-charge/force-discharge) or a single bare token
# may verify. Junk-glued, multiline, duplicate, unknown-token and
# otherwise malformed read-backs must fail at every boundary.
test_charge_behaviour_strict() {
    local i=0 payload=""
    local -a payloads=(
        'junk [auto] inhibit-charge force-discharge'
        $'extra-line\n[auto] inhibit-charge force-discharge'
        $'[auto] inhibit-charge force-discharge\nextra-line'
        '[inhibit-charge] [auto]'
        '[auto] [auto]'
        '[auto] inhibit-charge force-discharge EXTRA'
        '[[auto] inhibit-charge'
        'x[auto]y inhibit-charge force-discharge'
        '[auto]inhibit-charge force-discharge'
        '[ auto ] inhibit-charge'
        '[] inhibit-charge'
        '[auto inhibit-charge'
        'auto [inhibit-charge] bogus'
        '[bogus] auto inhibit-charge'
        'auto [auto] inhibit-charge'
        $'[auto\ninhibit-charge] force-discharge'
        '[AUTO] inhibit-charge'
    )
    # Final-probe boundary (after-ectool payload): the fake file starts
    # as bare "auto", so the sysfs phase verifies with no write, ectool
    # runs, and the read-only final probe then sees only the malformed
    # payload. The old greedy parser verified several of these as auto.
    for payload in "${payloads[@]}"; do
        i=$((i + 1))
        new_case "strict-neg-after-$i"
        printf '%s\n' "$payload" > "$CASE_DIR/catstub.charge-after-ectool.payload"
        : > "$CASE_DIR/catstub.charge-after-ectool"
        run_control "$CASE_DIR" battery-full
        assert_eq "1" "$LAST_RC" "strict parser final-probe payload $i: rc 1 failed"
        assert_contains "RESULT: failed action=battery-full" "$LAST_OUT" "strict parser final-probe payload $i: RESULT line"
        assert_contains "detail=final-readback-mismatch" "$LAST_OUT" "strict parser final-probe payload $i: final-probe mismatch detail"
        assert_not_contains "restored to 100% standard mode" "$LAST_OUT" "strict parser final-probe payload $i: no success line"
        assert_contains "chargecontrol normal" "$(file_content "$CASE_DIR/ectool.log")" "strict parser final-probe payload $i: ectool attempted"
    done

    # Oversized final-probe payload (5000 leading spaces + canonical):
    # exceeds the 4096-char trim bound, so it must fail closed as a
    # final-readback mismatch instead of slowly trimming to a match.
    new_case strict-neg-oversized-final
    {
        head -c 5000 /dev/zero | tr '\0' ' '
        printf '[auto] inhibit-charge force-discharge\n'
    } > "$CASE_DIR/catstub.charge-after-ectool.payload"
    : > "$CASE_DIR/catstub.charge-after-ectool"
    run_control "$CASE_DIR" battery-full
    assert_eq "1" "$LAST_RC" "strict parser oversized final-probe: rc 1 failed"
    assert_contains "detail=final-readback-mismatch" "$LAST_OUT" "strict parser oversized final-probe: final-probe mismatch detail"

    # Persistent always-payload boundary, mirrored to want=inhibit-charge
    # (battery-idle): the malformed payload is seen at the initial parse,
    # the set-final read-back and the final probe, so the write lands
    # (file == inhibit-charge) but verification must fail.
    local -a idle_payloads=(
        'junk [inhibit-charge] auto force-discharge'
        '[auto] [inhibit-charge]'
        $'[inhibit-charge\nauto] force-discharge'
        'auto [inhibit-charge] bogus'
        '[auto] [auto]'
    )
    i=0
    for payload in "${idle_payloads[@]}"; do
        i=$((i + 1))
        new_case "strict-neg-always-$i"
        printf '%s\n' "$payload" > "$CASE_DIR/catstub.charge-always.payload"
        : > "$CASE_DIR/catstub.charge-always"
        run_control "$CASE_DIR" battery-idle
        assert_eq "1" "$LAST_RC" "strict parser always-payload idle $i: rc 1 failed"
        assert_contains "RESULT: failed action=battery-idle" "$LAST_OUT" "strict parser always-payload idle $i: RESULT line"
        assert_contains "final-readback-mismatch" "$LAST_OUT" "strict parser always-payload idle $i: final-readback-mismatch detail"
        assert_not_contains "Battery charging paused" "$LAST_OUT" "strict parser always-payload idle $i: no success line"
        assert_contains "chargecontrol idle" "$(file_content "$CASE_DIR/ectool.log")" "strict parser always-payload idle $i: ectool attempted"
        assert_eq "inhibit-charge" "$(file_content "$CASE_DIR/bat0/charge_behaviour")" "strict parser always-payload idle $i: write landed, verification failed"
    done

    # Initial-boundary subset via the fake file itself: a malformed
    # initial value must fall through to a write (file changes to the
    # bare want) and only that clean read-back may verify rc 0.
    local -a initial_payloads=(
        'junk [auto] inhibit-charge force-discharge'
        '[inhibit-charge] [auto]'
        $'[auto] inhibit-charge force-discharge\nextra-line'
    )
    i=0
    for payload in "${initial_payloads[@]}"; do
        i=$((i + 1))
        new_case "strict-neg-initial-$i"
        printf '%s\n' "$payload" > "$CASE_DIR/bat0/charge_behaviour"
        printf 'none\n' > "$CASE_DIR/ectool.mode"
        run_control "$CASE_DIR" battery-full
        assert_eq "0" "$LAST_RC" "strict parser initial payload $i: rc 0 only after write+clean read-back"
        assert_eq "auto" "$(file_content "$CASE_DIR/bat0/charge_behaviour")" "strict parser initial payload $i: write happened (file changed to bare auto)"
        assert_contains "restored to 100% standard mode" "$LAST_OUT" "strict parser initial payload $i: verified success after write"
    done

    # Canonical valid forms still verify with NO write (byte-unchanged):
    # mirrored bracketed inhibit-charge via battery-idle.
    new_case strict-pos-idle
    printf 'auto [inhibit-charge] force-discharge\n' > "$CASE_DIR/bat0/charge_behaviour"
    cp "$CASE_DIR/bat0/charge_behaviour" "$CASE_DIR/bat0/charge_behaviour.expected"
    printf 'none\n' > "$CASE_DIR/ectool.mode"
    run_control "$CASE_DIR" battery-idle
    assert_eq "0" "$LAST_RC" "strict parser mirror idle canonical: rc 0 verified without writing"
    assert_contains "Battery charging paused" "$LAST_OUT" "strict parser mirror idle canonical: success line"
    if cmp -s "$CASE_DIR/bat0/charge_behaviour.expected" "$CASE_DIR/bat0/charge_behaviour"; then
        ok
    else
        fail "strict parser mirror idle canonical: charge_behaviour byte-unchanged"
    fi

    # Tab-separated canonical enumeration.
    new_case strict-pos-tab
    printf '[auto]\tinhibit-charge\tforce-discharge\n' > "$CASE_DIR/bat0/charge_behaviour"
    cp "$CASE_DIR/bat0/charge_behaviour" "$CASE_DIR/bat0/charge_behaviour.expected"
    printf 'none\n' > "$CASE_DIR/ectool.mode"
    run_control "$CASE_DIR" battery-full
    assert_eq "0" "$LAST_RC" "strict parser tab-separated canonical: rc 0 verified without writing"
    if cmp -s "$CASE_DIR/bat0/charge_behaviour.expected" "$CASE_DIR/bat0/charge_behaviour"; then
        ok
    else
        fail "strict parser tab-separated canonical: charge_behaviour byte-unchanged"
    fi

    # CRLF canonical enumeration.
    new_case strict-pos-crlf
    printf '[auto] inhibit-charge force-discharge\r\n' > "$CASE_DIR/bat0/charge_behaviour"
    cp "$CASE_DIR/bat0/charge_behaviour" "$CASE_DIR/bat0/charge_behaviour.expected"
    printf 'none\n' > "$CASE_DIR/ectool.mode"
    run_control "$CASE_DIR" battery-full
    assert_eq "0" "$LAST_RC" "strict parser CRLF canonical: rc 0 verified without writing"
    if cmp -s "$CASE_DIR/bat0/charge_behaviour.expected" "$CASE_DIR/bat0/charge_behaviour"; then
        ok
    else
        fail "strict parser CRLF canonical: charge_behaviour byte-unchanged"
    fi

    # Bare legacy single tokens (the fake-file write echo form).
    new_case strict-pos-bare-auto
    printf 'auto\n' > "$CASE_DIR/bat0/charge_behaviour"
    cp "$CASE_DIR/bat0/charge_behaviour" "$CASE_DIR/bat0/charge_behaviour.expected"
    printf 'none\n' > "$CASE_DIR/ectool.mode"
    run_control "$CASE_DIR" battery-full
    assert_eq "0" "$LAST_RC" "strict parser bare auto: rc 0 verified without writing"
    if cmp -s "$CASE_DIR/bat0/charge_behaviour.expected" "$CASE_DIR/bat0/charge_behaviour"; then
        ok
    else
        fail "strict parser bare auto: charge_behaviour byte-unchanged"
    fi

    new_case strict-pos-bare-inhibit
    printf 'inhibit-charge\n' > "$CASE_DIR/bat0/charge_behaviour"
    cp "$CASE_DIR/bat0/charge_behaviour" "$CASE_DIR/bat0/charge_behaviour.expected"
    printf 'none\n' > "$CASE_DIR/ectool.mode"
    run_control "$CASE_DIR" battery-idle
    assert_eq "0" "$LAST_RC" "strict parser bare inhibit-charge: rc 0 verified without writing"
    assert_contains "Battery charging paused" "$LAST_OUT" "strict parser bare inhibit-charge: success line"
    if cmp -s "$CASE_DIR/bat0/charge_behaviour.expected" "$CASE_DIR/bat0/charge_behaviour"; then
        ok
    else
        fail "strict parser bare inhibit-charge: charge_behaviour byte-unchanged"
    fi

    # Single bracketed token.
    new_case strict-pos-single-bracket
    printf '[auto]\n' > "$CASE_DIR/bat0/charge_behaviour"
    cp "$CASE_DIR/bat0/charge_behaviour" "$CASE_DIR/bat0/charge_behaviour.expected"
    printf 'none\n' > "$CASE_DIR/ectool.mode"
    run_control "$CASE_DIR" battery-full
    assert_eq "0" "$LAST_RC" "strict parser single [auto]: rc 0 verified without writing"
    if cmp -s "$CASE_DIR/bat0/charge_behaviour.expected" "$CASE_DIR/bat0/charge_behaviour"; then
        ok
    else
        fail "strict parser single [auto]: charge_behaviour byte-unchanged"
    fi
}

# Unknown-command RESULT injection (F1): the dispatch must pass the
# raw command through _result_disp before log_error (echo -e), so a
# crafted command can neither forge a RESULT line via a real newline
# nor via a literal backslash-n escape. Unknown commands emit no
# RESULT line at all.
test_unknown_command_no_injection() {
    new_case unknown-newline
    local evil=$'bogus\nRESULT: failed action=fake detail=injected'
    run_control "$CASE_DIR" "$evil"
    assert_eq "1" "$LAST_RC" "unknown command newline arg: rc 1"
    assert_contains "Unknown command: bogus_RESULT:" "$LAST_OUT" "unknown command newline arg: display flattened (LF -> _)"
    assert_eq "0" "$(grep -c '^RESULT:' "$CASE_DIR/err.txt" 2> /dev/null || true)" "unknown command newline arg: no forged RESULT line on stderr"

    new_case unknown-backslash
    local lit='bogus\nRESULT: forged'
    run_control "$CASE_DIR" "$lit"
    assert_eq "1" "$LAST_RC" "unknown command backslash arg: rc 1"
    assert_contains "Unknown command: bogus_nRESULT:" "$LAST_OUT" "unknown command backslash arg: display flattened (backslash -> _)"
    assert_eq "0" "$(grep -c '^RESULT:' "$CASE_DIR/err.txt" 2> /dev/null || true)" "unknown command backslash arg: no forged RESULT line on stderr"

    new_case unknown-plain
    run_control "$CASE_DIR" frobnicate
    assert_eq "1" "$LAST_RC" "unknown command plain: rc 1"
    assert_contains "Unknown command: frobnicate" "$LAST_OUT" "unknown command plain: command shown unchanged"
}

# Status display hardening (F2, display-only): valid sysfs values
# display exactly as before; NUL/multiline/junk/missing numeric
# fields display "Unknown" (charge_behaviour "N/A") with no invented
# defaults (no fake 100 max, no fabricated health) and no crash.
test_status_display_hardening() {
    new_case status-valid
    printf 'Charging\n' > "$CASE_DIR/bat0/status"
    printf '95\n' > "$CASE_DIR/bat0/capacity"
    printf '4500000\n' > "$CASE_DIR/bat0/energy_full"
    printf '5000000\n' > "$CASE_DIR/bat0/energy_full_design"
    printf '[auto] inhibit-charge force-discharge\n' > "$CASE_DIR/bat0/charge_behaviour"
    printf '25\n' > "$CASE_DIR/kbd/brightness"
    printf 'none\n' > "$CASE_DIR/ectool.mode"
    run_control "$CASE_DIR" status
    assert_eq "0" "$LAST_RC" "status valid: rc 0"
    assert_contains "Charge Status: Charging (95%)" "$LAST_OUT" "status valid: charge status/capacity line unchanged"
    assert_contains "Charge Behaviour: [auto] inhibit-charge force-discharge" "$LAST_OUT" "status valid: charge behaviour line unchanged"
    assert_contains "Battery Health: 90% (4500 mWh / 5000 mWh design)" "$LAST_OUT" "status valid: health line unchanged"
    assert_contains "Keyboard Backlight: 25 / 100" "$LAST_OUT" "status valid: kbd line unchanged"

    new_case status-invalid-a
    printf 'Charging\n' > "$CASE_DIR/bat0/status"
    printf '9\0005\n' > "$CASE_DIR/bat0/capacity"
    printf '4500000\n123\n' > "$CASE_DIR/bat0/energy_full"
    printf '5000000\n' > "$CASE_DIR/bat0/energy_full_design"
    printf '[auto]\ninhibit-charge force-discharge\n' > "$CASE_DIR/bat0/charge_behaviour"
    printf '25\n' > "$CASE_DIR/kbd/brightness"
    rm -f "$CASE_DIR/kbd/max_brightness"
    printf 'none\n' > "$CASE_DIR/ectool.mode"
    run_control "$CASE_DIR" status
    assert_eq "0" "$LAST_RC" "status invalid A: rc 0 (display only, no crash)"
    assert_contains "Charge Status: Charging (Unknown%)" "$LAST_OUT" "status NUL capacity: Unknown%"
    assert_contains "Charge Behaviour: N/A" "$LAST_OUT" "status multiline charge_behaviour: N/A"
    assert_not_contains "Battery Health:" "$LAST_OUT" "status multiline energy_full: no fabricated health line"
    assert_contains "Keyboard Backlight: 25 / Unknown" "$LAST_OUT" "status missing kbd max: Unknown (no invented 100)"
    assert_not_contains "null byte" "$LAST_OUT" "status invalid A: no bash null-byte warning leaks"

    new_case status-invalid-b
    printf 'Charg\000ing\n' > "$CASE_DIR/bat0/status"
    printf '95junk\n' > "$CASE_DIR/bat0/capacity"
    printf '4500000\n' > "$CASE_DIR/bat0/energy_full"
    rm -f "$CASE_DIR/bat0/energy_full_design"
    printf '[auto]\000 inhibit-charge force-discharge\n' > "$CASE_DIR/bat0/charge_behaviour"
    printf '2\0005\n' > "$CASE_DIR/kbd/brightness"
    printf 'junk\n' > "$CASE_DIR/kbd/max_brightness"
    printf 'none\n' > "$CASE_DIR/ectool.mode"
    run_control "$CASE_DIR" status
    assert_eq "0" "$LAST_RC" "status invalid B: rc 0 (display only, no crash)"
    assert_contains "Charge Status: Unknown (Unknown%)" "$LAST_OUT" "status NUL status + junk capacity: Unknown (Unknown%)"
    assert_contains "Charge Behaviour: N/A" "$LAST_OUT" "status NUL charge_behaviour: N/A"
    assert_not_contains "Battery Health:" "$LAST_OUT" "status missing energy design: no fabricated health line"
    assert_contains "Keyboard Backlight: Unknown / Unknown" "$LAST_OUT" "status NUL kbd brightness + junk max: Unknown / Unknown"
    assert_not_contains "null byte" "$LAST_OUT" "status invalid B: no bash null-byte warning leaks"
}

# Strict capacity parser (R74-05): only a single trimmed 0-100 integer
# is a real capacity; anything else is unsupported (2) with NO write
# on either channel. Valid trimmed forms (" 95 ", tab/CR) still work.
test_capacity_strict() {
    local i=0 content
    for content in "101" "999" "95junk" "95 junk" "unknown" "9999999999999999999999999"; do
        i=$((i + 1))
        new_case "cap-bad-$i"
        printf '%s\n' "$content" > "$CASE_DIR/bat0/capacity"
        run_control "$CASE_DIR" battery-limit 90
        assert_eq "2" "$LAST_RC" "capacity '$content': rc 2 unsupported"
        assert_contains "detail=capacity-unknown" "$LAST_OUT" "capacity '$content': RESULT detail"
        assert_not_contains "One-shot evaluation at" "$LAST_OUT" "capacity '$content': no success line"
        assert_eq "auto" "$(file_content "$CASE_DIR/bat0/charge_behaviour")" "capacity '$content': sysfs untouched"
        assert_eq "" "$(file_content "$CASE_DIR/ectool.log")" "capacity '$content': ectool never invoked"
    done

    new_case cap-multiline
    printf '95\n50\n' > "$CASE_DIR/bat0/capacity"
    run_control "$CASE_DIR" battery-limit 90
    assert_eq "2" "$LAST_RC" "capacity multi-line: rc 2 unsupported"
    assert_eq "auto" "$(file_content "$CASE_DIR/bat0/charge_behaviour")" "capacity multi-line: sysfs untouched"
    assert_eq "" "$(file_content "$CASE_DIR/ectool.log")" "capacity multi-line: ectool never invoked"

    new_case cap-missing
    rm -f "$CASE_DIR/bat0/capacity"
    run_control "$CASE_DIR" battery-limit 90
    assert_eq "2" "$LAST_RC" "capacity missing (online=1): rc 2 unsupported"
    assert_eq "auto" "$(file_content "$CASE_DIR/bat0/charge_behaviour")" "capacity missing: sysfs untouched"
    assert_eq "" "$(file_content "$CASE_DIR/ectool.log")" "capacity missing: ectool never invoked"

    new_case cap-100
    printf '100\n' > "$CASE_DIR/bat0/capacity"
    run_control "$CASE_DIR" battery-limit 90
    assert_eq "0" "$LAST_RC" "capacity 100: rc 0"
    assert_eq "inhibit-charge" "$(file_content "$CASE_DIR/bat0/charge_behaviour")" "capacity 100: inhibit-charge at/above limit"

    new_case cap-trimmed
    printf ' 95 \n' > "$CASE_DIR/bat0/capacity"
    run_control "$CASE_DIR" battery-limit 90
    assert_eq "0" "$LAST_RC" "capacity ' 95 ': rc 0 (ends trimmed)"
    assert_eq "inhibit-charge" "$(file_content "$CASE_DIR/bat0/charge_behaviour")" "capacity ' 95 ': inhibit-charge"

    new_case cap-tab-cr
    printf '\t95\r\n' > "$CASE_DIR/bat0/capacity"
    run_control "$CASE_DIR" battery-limit 90
    assert_eq "0" "$LAST_RC" "capacity TAB+95+CR: rc 0 (ends trimmed)"
    assert_eq "inhibit-charge" "$(file_content "$CASE_DIR/bat0/charge_behaviour")" "capacity TAB+95+CR: inhibit-charge"

    # NUL byte must be rejected at byte level: bash $(cat) would
    # silently drop it and parse 9<NUL>5 as 95.
    new_case cap-nul
    printf '9\0005\n' > "$CASE_DIR/bat0/capacity"
    run_control "$CASE_DIR" battery-limit 90
    assert_eq "2" "$LAST_RC" "capacity 9<NUL>5: rc 2 unsupported (NUL rejected, not dropped)"
    assert_contains "detail=capacity-unknown" "$LAST_OUT" "capacity 9<NUL>5: RESULT detail"
    assert_not_contains "null byte" "$LAST_OUT" "capacity 9<NUL>5: no bash null-byte warning leaks"
    assert_eq "auto" "$(file_content "$CASE_DIR/bat0/charge_behaviour")" "capacity 9<NUL>5: sysfs untouched"
    assert_eq "" "$(file_content "$CASE_DIR/ectool.log")" "capacity 9<NUL>5: ectool never invoked"

    # NUL sitting on od's 16-byte line boundary (offset 15) must not
    # hide behind the newline in the hex dump.
    new_case cap-nul-boundary
    printf '959595959595959\0009\n' > "$CASE_DIR/bat0/capacity"
    run_control "$CASE_DIR" battery-limit 90
    assert_eq "2" "$LAST_RC" "capacity <15 digits><NUL>9: rc 2 unsupported (boundary NUL rejected)"
    assert_eq "auto" "$(file_content "$CASE_DIR/bat0/charge_behaviour")" "capacity boundary NUL: sysfs untouched"
    assert_eq "" "$(file_content "$CASE_DIR/ectool.log")" "capacity boundary NUL: ectool never invoked"

    # Oversized capacity (5000 leading spaces + 95): exceeds the
    # 4096-char trim bound in _trimmed_file_value, so it is unreadable
    # (rc 2, no write) instead of slowly trimming to 95.
    new_case cap-oversized
    {
        head -c 5000 /dev/zero | tr '\0' ' '
        printf '95\n'
    } > "$CASE_DIR/bat0/capacity"
    run_control "$CASE_DIR" battery-limit 90
    assert_eq "2" "$LAST_RC" "capacity oversized: rc 2 unsupported"
    assert_eq "auto" "$(file_content "$CASE_DIR/bat0/charge_behaviour")" "capacity oversized: sysfs untouched"
    assert_eq "" "$(file_content "$CASE_DIR/ectool.log")" "capacity oversized: ectool never invoked"
}

# Strict AC parser (R74-05): trimmed exactly "0" or "1" only, else
# unsupported (2) with no write. The intentional exact-0 path still
# resets to auto even with a missing/junk capacity file.
test_ac_strict() {
    local i=0 content
    for content in "1 junk" "0 junk" "01" "2" "true"; do
        i=$((i + 1))
        new_case "ac-bad-$i"
        printf '%s\n' "$content" > "$CASE_DIR/ac/online"
        run_control "$CASE_DIR" battery-limit 90
        assert_eq "2" "$LAST_RC" "AC online '$content': rc 2 unsupported"
        assert_contains "detail=ac-online-unknown" "$LAST_OUT" "AC online '$content': RESULT detail"
        assert_eq "auto" "$(file_content "$CASE_DIR/bat0/charge_behaviour")" "AC online '$content': sysfs untouched"
        assert_eq "" "$(file_content "$CASE_DIR/ectool.log")" "AC online '$content': ectool never invoked"
    done

    new_case ac-empty
    : > "$CASE_DIR/ac/online"
    run_control "$CASE_DIR" battery-limit 90
    assert_eq "2" "$LAST_RC" "AC online empty: rc 2 unsupported"
    assert_eq "" "$(file_content "$CASE_DIR/ectool.log")" "AC online empty: ectool never invoked"

    new_case ac-missing
    rm -f "$CASE_DIR/ac/online"
    run_control "$CASE_DIR" battery-limit 90
    assert_eq "2" "$LAST_RC" "AC online missing: rc 2 unsupported"
    assert_contains "RESULT: unsupported action=battery-limit" "$LAST_OUT" "AC online missing: RESULT line"
    assert_eq "auto" "$(file_content "$CASE_DIR/bat0/charge_behaviour")" "AC online missing: sysfs untouched"
    assert_eq "" "$(file_content "$CASE_DIR/ectool.log")" "AC online missing: ectool never invoked"

    # NUL byte must be rejected at byte level: bash $(cat) would
    # silently drop it and parse 1<NUL> as exact "1".
    new_case ac-nul
    printf '1\000\n' > "$CASE_DIR/ac/online"
    run_control "$CASE_DIR" battery-limit 90
    assert_eq "2" "$LAST_RC" "AC online 1<NUL>: rc 2 unsupported (NUL rejected, not dropped)"
    assert_contains "detail=ac-online-unknown" "$LAST_OUT" "AC online 1<NUL>: RESULT detail"
    assert_not_contains "null byte" "$LAST_OUT" "AC online 1<NUL>: no bash null-byte warning leaks"
    assert_eq "auto" "$(file_content "$CASE_DIR/bat0/charge_behaviour")" "AC online 1<NUL>: sysfs untouched"
    assert_eq "" "$(file_content "$CASE_DIR/ectool.log")" "AC online 1<NUL>: ectool never invoked"

    new_case ac-trimmed
    printf ' 1 \n' > "$CASE_DIR/ac/online"
    run_control "$CASE_DIR" battery-limit 90
    assert_eq "0" "$LAST_RC" "AC online ' 1 ': rc 0 (ends trimmed)"
    assert_eq "inhibit-charge" "$(file_content "$CASE_DIR/bat0/charge_behaviour")" "AC online ' 1 ': inhibit-charge"

    # Exact 0 + junk capacity: the intentional unplugged path needs no
    # capacity, so it still resets to auto on both channels.
    new_case ac0-junk-cap
    printf 'junk\n' > "$CASE_DIR/bat0/capacity"
    printf '0\n' > "$CASE_DIR/ac/online"
    printf 'inhibit-charge\n' > "$CASE_DIR/bat0/charge_behaviour"
    run_control "$CASE_DIR" battery-limit 90
    assert_eq "0" "$LAST_RC" "AC exact 0 + junk capacity: rc 0 reset-to-auto proceeds"
    assert_eq "auto" "$(file_content "$CASE_DIR/bat0/charge_behaviour")" "AC exact 0 + junk capacity: reset to auto"
    assert_contains "chargecontrol normal" "$(file_content "$CASE_DIR/ectool.log")" "AC exact 0 + junk capacity: ectool normal attempted"
    assert_not_contains "strictly on AC" "$LAST_OUT" "AC exact 0: output never claims strictly-on-AC"

    new_case ac0-missing-cap
    rm -f "$CASE_DIR/bat0/capacity"
    printf '0\n' > "$CASE_DIR/ac/online"
    printf 'inhibit-charge\n' > "$CASE_DIR/bat0/charge_behaviour"
    run_control "$CASE_DIR" battery-eval 90
    assert_eq "0" "$LAST_RC" "AC exact 0 + missing capacity (battery-eval): rc 0"
    assert_eq "auto" "$(file_content "$CASE_DIR/bat0/charge_behaviour")" "AC exact 0 + missing capacity: reset to auto"
}

# WARN-line injection: a multiline sensor value must be displayed
# sanitized in the WARN "got: '…'" field — it must never forge a
# second RESULT line. And _result_disp must fail soft (print "?",
# return 0) when tr is unavailable, so set -e cannot kill the
# process (rc 127) before its RESULT line.
test_warn_no_result_injection() {
    new_case warn-ac-injection
    printf '1\nRESULT: failed action=fake detail=injected\n' > "$CASE_DIR/ac/online"

    run_control "$CASE_DIR" battery-limit 90
    assert_eq "2" "$LAST_RC" "WARN injection AC multiline: rc 2"
    assert_contains "detail=ac-online-unknown" "$LAST_OUT" "WARN injection AC multiline: real RESULT detail"
    assert_contains "1_RESULT:" "$LAST_OUT" "WARN injection AC multiline: got-value sanitized (LF -> _)"
    assert_eq "1" "$(grep -c '^RESULT:' "$CASE_DIR/err.txt" 2> /dev/null || true)" "WARN injection AC multiline: exactly one RESULT line"

    new_case warn-cap-injection
    printf '95\nRESULT: failed action=fake detail=injected\n' > "$CASE_DIR/bat0/capacity"

    run_control "$CASE_DIR" battery-limit 90
    assert_eq "2" "$LAST_RC" "WARN injection capacity multiline: rc 2"
    assert_contains "detail=capacity-unknown" "$LAST_OUT" "WARN injection capacity multiline: real RESULT detail"
    assert_contains "95_RESULT:" "$LAST_OUT" "WARN injection capacity multiline: got-value sanitized (LF -> _)"
    assert_eq "1" "$(grep -c '^RESULT:' "$CASE_DIR/err.txt" 2> /dev/null || true)" "WARN injection capacity multiline: exactly one RESULT line"

    new_case disp-no-tr
    printf '#!/usr/bin/env bash\nexit 127\n' > "$CASE_DIR/stubbin/tr"
    chmod +x "$CASE_DIR/stubbin/tr"
    local evil=$'90\nFAKE'

    run_control "$CASE_DIR" battery-limit "$evil"
    assert_eq "1" "$LAST_RC" "disp without tr: rc 1 (not 127 abort)"
    assert_contains "pct=?" "$LAST_OUT" "disp without tr: RESULT shows ? placeholder"
    assert_eq "1" "$(grep -c '^RESULT:' "$CASE_DIR/err.txt" 2> /dev/null || true)" "disp without tr: exactly one RESULT line still emitted"

    # Literal backslash: logger.sh renders via `echo -e`, so an
    # unsanitized "\n" in an argument/sensor value would become a
    # real newline and forge a second RESULT line. The display form
    # must replace the backslash itself with "_".
    new_case warn-backslash-arg
    local lit='90\nRESULT: forged'

    run_control "$CASE_DIR" battery-limit "$lit"
    assert_eq "1" "$LAST_RC" "backslash injection battery-limit arg: rc 1"
    assert_contains "pct=90_nRESULT:" "$LAST_OUT" "backslash injection battery-limit arg: display sanitized (backslash -> _)"
    assert_eq "1" "$(grep -c '^RESULT:' "$CASE_DIR/err.txt" 2> /dev/null || true)" "backslash injection battery-limit arg: exactly one RESULT line"

    new_case warn-backslash-ac
    printf '%s\n' '1\nRESULT: forged-in-warn' > "$CASE_DIR/ac/online"

    run_control "$CASE_DIR" battery-limit 90
    assert_eq "2" "$LAST_RC" "backslash injection AC literal: rc 2"
    assert_contains "1_nRESULT:" "$LAST_OUT" "backslash injection AC literal: WARN got-value sanitized (backslash -> _)"
    assert_eq "1" "$(grep -c '^RESULT:' "$CASE_DIR/err.txt" 2> /dev/null || true)" "backslash injection AC literal: exactly one RESULT line"

    new_case warn-backslash-cap
    printf '%s\n' '95\nRESULT: forged-in-warn' > "$CASE_DIR/bat0/capacity"

    run_control "$CASE_DIR" battery-limit 90
    assert_eq "2" "$LAST_RC" "backslash injection capacity literal: rc 2"
    assert_contains "95_nRESULT:" "$LAST_OUT" "backslash injection capacity literal: WARN got-value sanitized (backslash -> _)"
    assert_eq "1" "$(grep -c '^RESULT:' "$CASE_DIR/err.txt" 2> /dev/null || true)" "backslash injection capacity literal: exactly one RESULT line"
}

# Decimal normalization: leading-zero values are decimal, never
# bash-octal — and never abort an integer test ("08" is 8, not an error).
test_decimal_normalization() {
    # pct "050" must behave as 50: capacity 45 is below it -> auto
    # (an octal parse would read 40 and wrongly inhibit at 45 >= 40).
    new_case decimal-pct-below
    printf '45\n' > "$CASE_DIR/bat0/capacity"
    printf 'inhibit-charge\n' > "$CASE_DIR/bat0/charge_behaviour"

    run_control "$CASE_DIR" battery-limit 050
    assert_eq "0" "$LAST_RC" "decimal pct 050 cap45: rc 0"
    assert_eq "auto" "$(file_content "$CASE_DIR/bat0/charge_behaviour")" "decimal pct 050 cap45: auto (50, not octal 40)"

    # Capacity 55 >= decimal 50 -> inhibit-charge.
    new_case decimal-pct-above
    printf '55\n' > "$CASE_DIR/bat0/capacity"

    run_control "$CASE_DIR" battery-limit 050
    assert_eq "0" "$LAST_RC" "decimal pct 050 cap55: rc 0"
    assert_eq "inhibit-charge" "$(file_content "$CASE_DIR/bat0/charge_behaviour")" "decimal pct 050 cap55: inhibit-charge"

    # Capacity file "050" is treated as decimal 50 (>= limit 50).
    new_case decimal-capacity
    printf '050\n' > "$CASE_DIR/bat0/capacity"

    run_control "$CASE_DIR" battery-limit 50
    assert_eq "0" "$LAST_RC" "decimal capacity 050: rc 0"
    assert_eq "inhibit-charge" "$(file_content "$CASE_DIR/bat0/charge_behaviour")" "decimal capacity 050: treated as 50, inhibit-charge"

    # Capacity "08" is decimal 8 (< limit 20) -> auto, no octal abort.
    new_case decimal-capacity-08
    printf '08\n' > "$CASE_DIR/bat0/capacity"
    printf 'inhibit-charge\n' > "$CASE_DIR/bat0/charge_behaviour"

    run_control "$CASE_DIR" battery-limit 20
    assert_eq "0" "$LAST_RC" "decimal capacity 08: rc 0 (no octal abort)"
    assert_eq "auto" "$(file_content "$CASE_DIR/bat0/charge_behaviour")" "decimal capacity 08: treated as 8, auto"

    # Percent argument "08" is decimal 8 -> out of range rc 1, no abort
    # into a bogus success and no write on either channel.
    new_case decimal-pct-08
    run_control "$CASE_DIR" battery-limit 08
    assert_eq "1" "$LAST_RC" "decimal pct 08: rc 1 invalid (8 < 20), no octal abort"
    assert_eq "auto" "$(file_content "$CASE_DIR/bat0/charge_behaviour")" "decimal pct 08: sysfs untouched"
    assert_eq "" "$(file_content "$CASE_DIR/ectool.log")" "decimal pct 08: ectool never invoked"
}

# Dual seam aliases: the HEAD-style name wins when both are set to
# different dirs (legacy dir must stay untouched), for BAT0, AC and
# the keyboard-backlight dir alike.
test_alias_precedence() {
    new_case alias-precedence
    mkdir -p "$CASE_DIR/bat0-legacy" "$CASE_DIR/ac-legacy" "$CASE_DIR/kbd-legacy"
    printf '95\n' > "$CASE_DIR/bat0-legacy/capacity"
    printf 'auto\n' > "$CASE_DIR/bat0-legacy/charge_behaviour"
    printf '0\n' > "$CASE_DIR/ac-legacy/online"
    printf '0\n' > "$CASE_DIR/kbd-legacy/brightness"
    printf '10\n' > "$CASE_DIR/kbd-legacy/max_brightness"

    # New-style AC (online=1) + cap 95 -> inhibit on the NEW bat dir.
    # Had either legacy alias won, the decision/file would differ:
    # legacy AC online=0 would pick auto, legacy BAT0 would be written.
    LAST_RC=0
    PATH="$CASE_DIR/stubbin:$PATH" STUB_CASE_DIR="$CASE_DIR" \
        LOG_FILE="$CASE_DIR/control.log" \
        C640_BAT0_DIR="$CASE_DIR/bat0" C640_EC_BAT0_DIR="$CASE_DIR/bat0-legacy" \
        C640_AC_DIR="$CASE_DIR/ac" C640_EC_AC_DIR="$CASE_DIR/ac-legacy" \
        C640_KBD_BACKLIGHT_DIR="$CASE_DIR/kbd" C640_EC_KBD_BACKLIGHT_DIR="$CASE_DIR/kbd-legacy" \
        C640_ECTOOL="$CASE_DIR/stubbin/ectool" C640_EC_ECTOOL_LOCAL_BIN="$CASE_DIR/no-such-ectool" \
        C640_EC_EVAL_QUIET="" \
        REAL_TEE="$REAL_TEE" REAL_CAT="$REAL_CAT" \
        bash "$REPO_ROOT/scripts/c640-ec-control.sh" battery-limit 90 \
        > "$CASE_DIR/out.txt" 2> "$CASE_DIR/err.txt" || LAST_RC=$?
    LAST_OUT="$(cat "$CASE_DIR/out.txt" "$CASE_DIR/err.txt" 2> /dev/null || true)"
    assert_eq "0" "$LAST_RC" "alias precedence battery-limit: rc 0"
    assert_eq "inhibit-charge" "$(file_content "$CASE_DIR/bat0/charge_behaviour")" "alias precedence: new BAT0 dir written (new AC online=1 won)"
    assert_eq "auto" "$(file_content "$CASE_DIR/bat0-legacy/charge_behaviour")" "alias precedence: legacy BAT0 dir untouched"

    # New-style kbd dir (max=100) wins over legacy (max=10): 50% -> 50.
    LAST_RC=0
    PATH="$CASE_DIR/stubbin:$PATH" STUB_CASE_DIR="$CASE_DIR" \
        LOG_FILE="$CASE_DIR/control.log" \
        C640_BAT0_DIR="$CASE_DIR/bat0" C640_EC_BAT0_DIR="$CASE_DIR/bat0-legacy" \
        C640_AC_DIR="$CASE_DIR/ac" C640_EC_AC_DIR="$CASE_DIR/ac-legacy" \
        C640_KBD_BACKLIGHT_DIR="$CASE_DIR/kbd" C640_EC_KBD_BACKLIGHT_DIR="$CASE_DIR/kbd-legacy" \
        C640_ECTOOL="none" C640_EC_ECTOOL_LOCAL_BIN="$CASE_DIR/no-such-ectool" \
        C640_EC_EVAL_QUIET="" \
        REAL_TEE="$REAL_TEE" REAL_CAT="$REAL_CAT" \
        bash "$REPO_ROOT/scripts/c640-ec-control.sh" kblight 50 \
        > "$CASE_DIR/out.txt" 2> "$CASE_DIR/err.txt" || LAST_RC=$?
    LAST_OUT="$(cat "$CASE_DIR/out.txt" "$CASE_DIR/err.txt" 2> /dev/null || true)"
    assert_eq "0" "$LAST_RC" "alias precedence kblight: rc 0"
    assert_eq "50" "$(file_content "$CASE_DIR/kbd/brightness")" "alias precedence: new kbd dir used (max=100 -> 50)"
    assert_eq "0" "$(file_content "$CASE_DIR/kbd-legacy/brightness")" "alias precedence: legacy kbd dir untouched"
}

# Fail, then recover: success only after recovery.
test_fail_then_recover() {
    new_case recover
    : > "$CASE_DIR/tee.fail"
    printf '1\n' > "$CASE_DIR/ectool.rc"

    run_control "$CASE_DIR" battery-limit 90
    assert_eq "1" "$LAST_RC" "recover phase 1: rc 1 while both channels fail"
    assert_not_contains "One-shot evaluation at" "$LAST_OUT" "recover phase 1: no success line"

    rm -f "$CASE_DIR/tee.fail" "$CASE_DIR/ectool.rc"
    run_control "$CASE_DIR" battery-limit 90
    assert_eq "0" "$LAST_RC" "recover phase 2: rc 0 after recovery"
    assert_contains "One-shot evaluation at 90% completed" "$LAST_OUT" "recover phase 2: verified success line"
    assert_eq "inhibit-charge" "$(file_content "$CASE_DIR/bat0/charge_behaviour")" "recover phase 2: sysfs inhibit-charge"
    assert_contains "chargecontrol idle" "$(file_content "$CASE_DIR/ectool.log")" "recover phase 2: ectool idle"
}

# Single-channel successes pin the ">=1 available, all attempted
# verified" semantics, and the honest wording split: only a final
# sysfs read-back may be reported as verified/restored.
test_single_channel_successes() {
    new_case sysfs-only
    printf 'none\n' > "$CASE_DIR/ectool.mode"

    run_control "$CASE_DIR" battery-limit 90
    assert_eq "0" "$LAST_RC" "sysfs-only: rc 0"
    assert_contains "One-shot evaluation at 90% completed" "$LAST_OUT" "sysfs-only: success line"
    assert_eq "inhibit-charge" "$(file_content "$CASE_DIR/bat0/charge_behaviour")" "sysfs-only: inhibit-charge written"

    new_case ectool-only-limit
    rm -f "$CASE_DIR/bat0/charge_behaviour"
    printf '10\n' > "$CASE_DIR/bat0/capacity"

    run_control "$CASE_DIR" battery-limit 90
    assert_eq "0" "$LAST_RC" "ectool-only below limit: rc 0"
    assert_contains "chargecontrol normal" "$(file_content "$CASE_DIR/ectool.log")" "ectool-only limit: chargecontrol normal"
    assert_contains "ectool accepted (hardware state unverified)" "$LAST_OUT" "ectool-only limit: unverified wording"
    assert_not_contains "current charge mode verified" "$LAST_OUT" "ectool-only limit: no unqualified bypass claim"
}

# Ectool-only successes must say "accepted" — never an unqualified
# "restored" — while sysfs-verified successes keep the base wording.
test_ectool_only_wording() {
    new_case ectool-only-full
    rm -f "$CASE_DIR/bat0/charge_behaviour"

    run_control "$CASE_DIR" battery-full
    assert_eq "0" "$LAST_RC" "ectool-only battery-full: rc 0"
    assert_contains "ectool accepted (hardware state unverified)" "$LAST_OUT" "ectool-only battery-full: accepted wording"
    assert_not_contains "restored to 100% standard mode" "$LAST_OUT" "ectool-only battery-full: no unqualified restored claim"
    assert_contains "chargecontrol normal" "$(file_content "$CASE_DIR/ectool.log")" "ectool-only battery-full: chargecontrol normal"

    new_case ectool-only-idle
    rm -f "$CASE_DIR/bat0/charge_behaviour"

    run_control "$CASE_DIR" battery-idle
    assert_eq "0" "$LAST_RC" "ectool-only battery-idle: rc 0"
    assert_contains "ectool accepted (hardware state unverified)" "$LAST_OUT" "ectool-only battery-idle: accepted wording"
    assert_contains "running on AC only if AC is present" "$LAST_OUT" "ectool-only battery-idle: AC-presence qualifier"
    assert_not_contains "strictly on AC" "$LAST_OUT" "ectool-only battery-idle: no strictly-on-AC claim"

    new_case sysfs-verified-idle
    printf 'none\n' > "$CASE_DIR/ectool.mode"

    run_control "$CASE_DIR" battery-idle
    assert_eq "0" "$LAST_RC" "sysfs-verified battery-idle: rc 0"
    assert_contains "Battery charging paused" "$LAST_OUT" "sysfs-verified battery-idle: base success wording kept"
    assert_contains "Battery charging inhibited; running on AC only if AC is present" "$LAST_OUT" "sysfs-verified battery-idle: honest AC wording"
    assert_not_contains "strictly on AC" "$LAST_OUT" "sysfs-verified battery-idle: no strictly-on-AC claim"
}

# battery-idle with AC known absent (online=0): the output must not
# claim the machine is running strictly on AC, and neither may help.
test_battery_idle_online0_wording() {
    new_case idle-online0
    printf '0\n' > "$CASE_DIR/ac/online"
    printf 'junk\n' > "$CASE_DIR/bat0/capacity"

    run_control "$CASE_DIR" battery-idle
    assert_eq "0" "$LAST_RC" "battery-idle (online=0 env): rc 0"
    assert_not_contains "strictly on AC" "$LAST_OUT" "battery-idle (online=0 env): no strictly-on-AC claim"
    assert_contains "running on AC only if AC is present" "$LAST_OUT" "battery-idle (online=0 env): AC-presence qualifier"

    run_control "$CASE_DIR" help
    assert_eq "0" "$LAST_RC" "help: rc 0"
    assert_not_contains "strictly" "$LAST_OUT" "help: no strictly-on-AC wording anywhere"
}

# Invalid/huge arguments are rc 1 with a RESULT line, never a success,
# and never reach a write or an ectool invocation. Length bounds are
# applied before any arithmetic (no wrap, no octal trap).
test_invalid_arguments() {
    new_case invalid-limit-low
    run_control "$CASE_DIR" battery-limit 10
    assert_eq "1" "$LAST_RC" "battery-limit 10: rc 1"
    assert_contains "RESULT: failed action=battery-limit" "$LAST_OUT" "battery-limit 10: RESULT line"
    assert_not_contains "One-shot evaluation at" "$LAST_OUT" "battery-limit 10: no success line"

    new_case invalid-limit-huge
    run_control "$CASE_DIR" battery-limit 9999999999999999999999999
    assert_eq "1" "$LAST_RC" "battery-limit huge (25 digits): rc 1"
    assert_eq "auto" "$(file_content "$CASE_DIR/bat0/charge_behaviour")" "battery-limit huge: sysfs untouched"
    assert_eq "" "$(file_content "$CASE_DIR/ectool.log")" "battery-limit huge: ectool never invoked"

    # RESULT newline injection: a crafted argument containing LF must
    # be displayed sanitized, keeping RESULT on exactly one line.
    new_case invalid-newline-injection
    local evil=$'90\nFAKE-RESULT'
    run_control "$CASE_DIR" battery-limit "$evil"
    assert_eq "1" "$LAST_RC" "battery-limit newline arg: rc 1"
    assert_contains "pct=90_FAKE-RESULT" "$LAST_OUT" "battery-limit newline arg: RESULT shows sanitized arg"
    assert_eq "1" "$(grep -c '^RESULT:' "$CASE_DIR/err.txt" 2> /dev/null || true)" "battery-limit newline arg: exactly one RESULT line (no injection)"
    assert_eq "auto" "$(file_content "$CASE_DIR/bat0/charge_behaviour")" "battery-limit newline arg: sysfs untouched"
    assert_eq "" "$(file_content "$CASE_DIR/ectool.log")" "battery-limit newline arg: ectool never invoked"

    new_case invalid-kblight-range
    run_control "$CASE_DIR" kblight 101
    assert_eq "1" "$LAST_RC" "kblight 101: rc 1"
    assert_eq "0" "$(file_content "$CASE_DIR/kbd/brightness")" "kblight 101: brightness untouched"

    new_case invalid-kblight-huge
    rm -f "$CASE_DIR/kbd/brightness"
    run_control "$CASE_DIR" kblight 9999999999999999999999999
    assert_eq "1" "$LAST_RC" "kblight huge (25 digits): rc 1"
    assert_eq "" "$(file_content "$CASE_DIR/ectool.log")" "kblight huge: ectool never invoked"

    new_case invalid-fan-huge
    run_control "$CASE_DIR" fan-speed 9999999999999999999999999
    assert_eq "1" "$LAST_RC" "fan-speed huge (25 digits): rc 1"
    assert_contains "RESULT: failed action=fan-speed" "$LAST_OUT" "fan-speed huge: RESULT line"
    assert_eq "" "$(file_content "$CASE_DIR/ectool.log")" "fan-speed huge: ectool never invoked"

    new_case invalid-fan-zero
    run_control "$CASE_DIR" fan-speed 0
    assert_eq "1" "$LAST_RC" "fan-speed 0: rc 1"
    assert_eq "" "$(file_content "$CASE_DIR/ectool.log")" "fan-speed 0: ectool never invoked"

    # Daemon interval seam is length+range bound before arithmetic:
    # huge/zero intervals exit rc 1 promptly instead of hanging in a
    # poll loop on a wrapped sleep value.
    new_case invalid-daemon-interval-huge
    printf 'none\n' > "$CASE_DIR/ectool.mode"
    start_daemon "$CASE_DIR" 9999999999999999999999999
    local drc=0 dtries=0
    while kill -0 "$DAEMON_PID" 2> /dev/null && [ "$dtries" -lt 30 ]; do
        sleep 0.1
        dtries=$((dtries + 1))
    done
    if kill -0 "$DAEMON_PID" 2> /dev/null; then
        fail "daemon interval huge: did not exit promptly"
        kill -9 "$DAEMON_PID" 2> /dev/null || true
    fi
    wait "$DAEMON_PID" 2> /dev/null || drc=$?
    assert_eq "1" "$drc" "daemon interval huge (25 digits): rc 1"
    assert_contains "detail=invalid-interval" "$(file_content "$CASE_DIR/daemon-err.txt")" "daemon interval huge: RESULT detail"

    new_case invalid-daemon-interval-zero
    printf 'none\n' > "$CASE_DIR/ectool.mode"
    start_daemon "$CASE_DIR" 0
    drc=0
    dtries=0
    while kill -0 "$DAEMON_PID" 2> /dev/null && [ "$dtries" -lt 30 ]; do
        sleep 0.1
        dtries=$((dtries + 1))
    done
    if kill -0 "$DAEMON_PID" 2> /dev/null; then
        fail "daemon interval 0: did not exit promptly"
        kill -9 "$DAEMON_PID" 2> /dev/null || true
    fi
    wait "$DAEMON_PID" 2> /dev/null || drc=$?
    assert_eq "1" "$drc" "daemon interval 0: rc 1"
}

# Adjuncts: fan/kblight must not fall off the end with an implicit rc 0.
test_fan_and_kblight_unavailable() {
    new_case fan-none
    printf 'none\n' > "$CASE_DIR/ectool.mode"

    run_control "$CASE_DIR" fan-silent
    assert_eq "2" "$LAST_RC" "fan-silent without ectool: rc 2 unsupported"
    assert_contains "RESULT: unsupported action=fan-silent detail=no-ectool" "$LAST_OUT" "fan-silent without ectool: RESULT line"
    assert_not_contains "Fan set to 0% duty" "$LAST_OUT" "fan-silent without ectool: no success line"

    run_control "$CASE_DIR" fan-auto
    assert_eq "2" "$LAST_RC" "fan-auto without ectool: rc 2 unsupported"
    assert_not_contains "Automatic EC fan control restored" "$LAST_OUT" "fan-auto without ectool: no success line"

    run_control "$CASE_DIR" fan-speed 3000
    assert_eq "2" "$LAST_RC" "fan-speed without ectool: rc 2 unsupported"

    new_case fan-ok
    run_control "$CASE_DIR" fan-silent
    assert_eq "0" "$LAST_RC" "fan-silent with ectool stub: rc 0"
    assert_contains "Fan set to 0% duty (Silent Mode, ectool accepted fanduty 0)" "$LAST_OUT" "fan-silent with ectool stub: base accepted wording kept"

    new_case kblight-none
    rm -f "$CASE_DIR/kbd/brightness"
    printf 'none\n' > "$CASE_DIR/ectool.mode"

    run_control "$CASE_DIR" kblight 50
    assert_eq "2" "$LAST_RC" "kblight without LED sysfs and without ectool: rc 2 unsupported"
    assert_contains "RESULT: unsupported action=kblight detail=no-sysfs-no-ectool pct=50" "$LAST_OUT" "kblight unavailable: RESULT line"
    assert_not_contains "Keyboard backlight set to" "$LAST_OUT" "kblight unavailable: no success line"

    new_case kblight-ectool-only
    rm -f "$CASE_DIR/kbd/brightness"

    run_control "$CASE_DIR" kblight 50
    assert_eq "0" "$LAST_RC" "kblight ectool-only: rc 0"
    assert_contains "via ectool accepted (hardware state unverified)" "$LAST_OUT" "kblight ectool-only: unverified wording"
    assert_contains "pwmsetkblight 50" "$(file_content "$CASE_DIR/ectool.log")" "kblight ectool-only: ectool called"
}

test_kblight_sysfs() {
    new_case kblight-ok
    printf 'none\n' > "$CASE_DIR/ectool.mode"

    run_control "$CASE_DIR" kblight 50
    assert_eq "0" "$LAST_RC" "kblight via fake sysfs LED: rc 0"
    assert_eq "50" "$(file_content "$CASE_DIR/kbd/brightness")" "kblight via fake sysfs LED: brightness=50 (max=100), read back"
    assert_contains "Keyboard backlight set to 50% (50/100)." "$LAST_OUT" "kblight via fake sysfs LED: success line"

    # Read-back mismatch: the stub cat answers "7" for brightness while
    # 50 was requested/written -> rc 1 sysfs-readback-mismatch.
    new_case kblight-readback
    printf 'none\n' > "$CASE_DIR/ectool.mode"
    : > "$CASE_DIR/catstub.kblight"

    run_control "$CASE_DIR" kblight 50
    assert_eq "1" "$LAST_RC" "kblight readback mismatch (stub 7 vs 50): rc 1"
    assert_contains "detail=sysfs-readback-mismatch" "$LAST_OUT" "kblight readback mismatch: RESULT detail"
    assert_not_contains "Keyboard backlight set to" "$LAST_OUT" "kblight readback mismatch: no success line"
    assert_eq "50" "$(file_content "$CASE_DIR/kbd/brightness")" "kblight readback mismatch: write landed, verification failed"

    # Read-back with leading zeros ("050") normalizes to the
    # requested 50 and verifies (decimal, not octal/string equality).
    new_case kblight-readback-zeros
    printf 'none\n' > "$CASE_DIR/ectool.mode"
    : > "$CASE_DIR/catstub.kblight-zeros"

    run_control "$CASE_DIR" kblight 50
    assert_eq "0" "$LAST_RC" "kblight readback 050 vs requested 50: rc 0 (10# normalized)"
    assert_contains "Keyboard backlight set to 50% (50/100)." "$LAST_OUT" "kblight readback 050: success line"

    # Strict max_brightness: missing/junk/zero is rc 1 with NO write —
    # never invent a scale of 100.
    new_case kblight-max-missing
    printf 'none\n' > "$CASE_DIR/ectool.mode"
    rm -f "$CASE_DIR/kbd/max_brightness"

    run_control "$CASE_DIR" kblight 50
    assert_eq "1" "$LAST_RC" "kblight max_brightness missing: rc 1"
    assert_contains "detail=max-brightness-unknown" "$LAST_OUT" "kblight max_brightness missing: RESULT detail"
    assert_eq "0" "$(file_content "$CASE_DIR/kbd/brightness")" "kblight max_brightness missing: no write"

    new_case kblight-max-junk
    printf 'none\n' > "$CASE_DIR/ectool.mode"
    printf 'junk\n' > "$CASE_DIR/kbd/max_brightness"

    run_control "$CASE_DIR" kblight 50
    assert_eq "1" "$LAST_RC" "kblight max_brightness junk: rc 1"
    assert_eq "0" "$(file_content "$CASE_DIR/kbd/brightness")" "kblight max_brightness junk: no write"

    new_case kblight-max-zero
    printf 'none\n' > "$CASE_DIR/ectool.mode"
    printf '0\n' > "$CASE_DIR/kbd/max_brightness"

    run_control "$CASE_DIR" kblight 50
    assert_eq "1" "$LAST_RC" "kblight max_brightness 0: rc 1"
    assert_eq "0" "$(file_content "$CASE_DIR/kbd/brightness")" "kblight max_brightness 0: no write"

    # Decimal normalization: 08 -> 8 and 050 -> 50, no octal trap.
    new_case kblight-08
    printf 'none\n' > "$CASE_DIR/ectool.mode"

    run_control "$CASE_DIR" kblight 08
    assert_eq "0" "$LAST_RC" "kblight 08: rc 0 (decimal 8, no octal abort)"
    assert_eq "8" "$(file_content "$CASE_DIR/kbd/brightness")" "kblight 08: brightness=8"

    new_case kblight-050
    printf 'none\n' > "$CASE_DIR/ectool.mode"

    run_control "$CASE_DIR" kblight 050
    assert_eq "0" "$LAST_RC" "kblight 050: rc 0"
    assert_eq "50" "$(file_content "$CASE_DIR/kbd/brightness")" "kblight 050: brightness=50 (decimal, not octal 40)"
}

# Installed-prefix layout: <prefix>/bin/c640-ec-control sourcing
# <prefix>/lib/c640-ec/*.sh must honour the same env seams.
test_installed_layout_honors_seams() {
    new_case installed-layout
    mkdir -p "$CASE_DIR/prefix/bin" "$CASE_DIR/prefix/lib/c640-ec"
    cp "$REPO_ROOT/scripts/c640-ec-control.sh" "$CASE_DIR/prefix/bin/c640-ec-control"
    chmod +x "$CASE_DIR/prefix/bin/c640-ec-control"
    cp "$REPO_ROOT/lib/logger.sh" "$REPO_ROOT/lib/syscheck.sh" "$CASE_DIR/prefix/lib/c640-ec/"
    printf 'none\n' > "$CASE_DIR/ectool.mode"

    invoke_control "$CASE_DIR" "$CASE_DIR/prefix/bin/c640-ec-control" battery-limit 90
    assert_eq "0" "$LAST_RC" "installed layout: rc 0 via sysfs seam"
    assert_eq "inhibit-charge" "$(file_content "$CASE_DIR/bat0/charge_behaviour")" "installed layout: seam sysfs written"
}

DAEMON_PID=0

start_daemon() {
    # $1=case dir $2=interval seconds. Sets DAEMON_PID.
    local case_dir="$1" interval="$2"
    PATH="$case_dir/stubbin:$PATH" STUB_CASE_DIR="$case_dir" \
        LOG_FILE="$case_dir/control.log" \
        C640_BAT0_DIR="$case_dir/bat0" C640_EC_BAT0_DIR="$case_dir/bat0" \
        C640_AC_DIR="$case_dir/ac" C640_EC_AC_DIR="$case_dir/ac" \
        C640_KBD_BACKLIGHT_DIR="$case_dir/kbd" C640_EC_KBD_BACKLIGHT_DIR="$case_dir/kbd" \
        C640_ECTOOL="none" C640_EC_ECTOOL_LOCAL_BIN="$case_dir/no-such-ectool" \
        C640_EC_EVAL_QUIET="" \
        C640_BATTERY_DAEMON_INTERVAL="$interval" C640_EC_BATTERY_DAEMON_INTERVAL="$interval" \
        REAL_TEE="$REAL_TEE" REAL_CAT="$REAL_CAT" \
        bash "$REPO_ROOT/scripts/c640-ec-control.sh" battery-daemon 90 \
        > "$case_dir/daemon-out.txt" 2> "$case_dir/daemon-err.txt" &
    DAEMON_PID=$!
}

start_daemon_sigint_ready() {
    # $1=case dir $2=interval seconds. Like start_daemon, but resets the
    # SIGINT disposition to default before exec: a non-interactive
    # shell launches background jobs with SIGINT IGNORED, and a signal
    # ignored on entry cannot be trapped, so the daemon's SIGINT trap
    # could never fire from a plain `&` launch. systemd does not ignore
    # SIGINT for the service, so resetting it here models the real
    # launch. Sets DAEMON_PID.
    local case_dir="$1" interval="$2"
    local launcher=()
    if env --default-signal=INT true 2> /dev/null; then
        launcher=(env --default-signal=INT bash "$REPO_ROOT/scripts/c640-ec-control.sh")
    else
        launcher=(python3 -c 'import os, signal, sys; signal.signal(signal.SIGINT, signal.SIG_DFL); os.execvpe("bash", ["bash"] + sys.argv[1:], os.environ)' "$REPO_ROOT/scripts/c640-ec-control.sh")
    fi
    PATH="$case_dir/stubbin:$PATH" STUB_CASE_DIR="$case_dir" \
        LOG_FILE="$case_dir/control.log" \
        C640_BAT0_DIR="$case_dir/bat0" C640_EC_BAT0_DIR="$case_dir/bat0" \
        C640_AC_DIR="$case_dir/ac" C640_EC_AC_DIR="$case_dir/ac" \
        C640_KBD_BACKLIGHT_DIR="$case_dir/kbd" C640_EC_KBD_BACKLIGHT_DIR="$case_dir/kbd" \
        C640_ECTOOL="none" C640_EC_ECTOOL_LOCAL_BIN="$case_dir/no-such-ectool" \
        C640_EC_EVAL_QUIET="" \
        C640_BATTERY_DAEMON_INTERVAL="$interval" C640_EC_BATTERY_DAEMON_INTERVAL="$interval" \
        REAL_TEE="$REAL_TEE" REAL_CAT="$REAL_CAT" \
        "${launcher[@]}" battery-daemon 90 \
        > "$case_dir/daemon-out.txt" 2> "$case_dir/daemon-err.txt" &
    DAEMON_PID=$!
}

wait_for_count() {
    # $1=file $2=needle $3=wanted count $4=max tries (0.1s each).
    # Returns 0 when the count is reached, 1 on timeout/death.
    local file="$1" needle="$2" wanted="$3" tries_left="$4" count=0
    while [ "$tries_left" -gt 0 ]; do
        count="$(grep -c -- "$needle" "$file" 2> /dev/null || true)"
        if [ "$count" -ge "$wanted" ]; then
            return 0
        fi
        if ! kill -0 "$DAEMON_PID" 2> /dev/null; then
            return 1
        fi
        sleep 0.1
        tries_left=$((tries_left - 1))
    done
    return 1
}

count_needle() {
    # $1=file $2=needle -> count (0 when absent)
    grep -c -- "$2" "$1" 2> /dev/null || true
}

dump_daemon_log() {
    # $1=case dir — stdout diagnostic dump for a failed wait (not an assert).
    local case_dir="$1"
    echo "--- daemon-out.txt ($case_dir) ---"
    cat "$case_dir/daemon-out.txt" 2> /dev/null || true
    echo "--- daemon-err.txt ($case_dir) ---"
    cat "$case_dir/daemon-err.txt" 2> /dev/null || true
}

wait_for_line() {
    # $1=file $2=needle $3=max tries (0.1s each). Returns 0 when the needle
    # appears, 1 on timeout/daemon death. No assert: callers fail + dump.
    local file="$1" needle="$2" tries_left="$3"
    while [ "$tries_left" -gt 0 ]; do
        if grep -qF -- "$needle" "$file" 2> /dev/null; then
            return 0
        fi
        if ! kill -0 "$DAEMON_PID" 2> /dev/null; then
            return 1
        fi
        sleep 0.1
        tries_left=$((tries_left - 1))
    done
    return 1
}

wait_for_daemon_startup() {
    # $1=case dir $2=max tries (0.1s each). The daemon installs its
    # SIGTERM/SIGINT trap immediately BEFORE printing the startup line
    # (trap cleanup_daemon ... followed by log_info "Starting ..."), so
    # this line proves the trap is installed before any test signal.
    wait_for_line "$1/daemon-err.txt" \
        'Starting c640 battery protection daemon' "$2"
}

_daemon_sleep_child_pids() {
    # $1=daemon pid — print the pids of its live `sleep` children
    # (the daemon parks in `sleep & wait` between polls). rc 1 if
    # /proc is unavailable.
    local pid="$1" children_file="" child_pid="" comm="" children=""
    local -a child_pids=()
    [ -d "/proc/$pid/task" ] || return 1
    for children_file in /proc/$pid/task/*/children; do
        [ -r "$children_file" ] || continue
        children="$(cat "$children_file" 2> /dev/null || true)"
        [ -n "$children" ] || continue
        read -r -a child_pids <<< "$children"
        for child_pid in "${child_pids[@]}"; do
            comm="$(cat "/proc/$child_pid/comm" 2> /dev/null || true)"
            if [ "$comm" = "sleep" ]; then
                printf '%s\n' "$child_pid"
            fi
        done
    done
    return 0
}

wait_for_daemon_sleeping() {
    # $1=max tries (0.1s each). Returns 0 once the daemon has a live
    # sleep child (first poll complete, parked in its poll-interval
    # wait), 1 on timeout/daemon death.
    local tries_left="$1" sleep_pids=""
    while [ "$tries_left" -gt 0 ]; do
        sleep_pids="$(_daemon_sleep_child_pids "$DAEMON_PID" 2> /dev/null || true)"
        if [ -n "$sleep_pids" ]; then
            return 0
        fi
        if ! kill -0 "$DAEMON_PID" 2> /dev/null; then
            return 1
        fi
        sleep 0.1
        tries_left=$((tries_left - 1))
    done
    return 1
}

wait_for_daemon_extra_polls() {
    # $1=extra polls to prove $2=max tries (0.1s each). Quiet polls emit
    # no log line, so polls are proven by observing DISTINCT sleep-child
    # pids: the sleep spawned after the poll that logged the transition
    # line, plus one successor sleep per further completed poll
    # ($1 + 1 distinct sleeps in total). Returns 1 on timeout/death.
    local wanted=$(($1 + 1)) tries_left="$2" sleep_pids="" pid="" existing=""
    local -a seen_pids=() current_pids=()
    while [ "$tries_left" -gt 0 ]; do
        sleep_pids="$(_daemon_sleep_child_pids "$DAEMON_PID" 2> /dev/null || true)"
        current_pids=()
        if [ -n "$sleep_pids" ]; then
            mapfile -t current_pids <<< "$sleep_pids"
        fi
        for pid in "${current_pids[@]}"; do
            [ -n "$pid" ] || continue
            for existing in "${seen_pids[@]}"; do
                if [ "$existing" = "$pid" ]; then
                    pid=""
                    break
                fi
            done
            if [ -n "$pid" ]; then
                seen_pids+=("$pid")
            fi
        done
        if [ "${#seen_pids[@]}" -ge "$wanted" ]; then
            return 0
        fi
        if ! kill -0 "$DAEMON_PID" 2> /dev/null; then
            return 1
        fi
        sleep 0.1
        tries_left=$((tries_left - 1))
    done
    return 1
}

# Daemon: degraded logged once per transition (stderr + logger(1)),
# silent on repeated same-rc polls (quiet eval: no RESULT/WARN spam),
# one recovery line on rc0; the SIGTERM trap logs a failed restore at
# error level and deliberately exits 0 (documented stop semantics).
test_daemon_degraded_and_trap() {
    new_case daemon
    rm -f "$CASE_DIR/bat0/charge_behaviour"
    printf 'none\n' > "$CASE_DIR/ectool.mode"

    start_daemon "$CASE_DIR" 1

    # Log once per transition. Wait for the first degraded line, let
    # at least two more same-rc polls run, and require still exactly one.
    if ! wait_for_count "$CASE_DIR/daemon-err.txt" 'Battery protection degraded' 1 150; then
        fail "daemon: first degraded line never appeared"
        dump_daemon_log "$CASE_DIR"
    fi
    # Prove at least two more same-rc polls ran (distinct sleep-child
    # pids) instead of a fixed dwell.
    if ! wait_for_daemon_extra_polls 2 150; then
        fail "daemon: two further same-rc polls never completed"
        dump_daemon_log "$CASE_DIR"
    fi
    assert_eq "1" "$(count_needle "$CASE_DIR/daemon-err.txt" 'Battery protection degraded')" \
        "daemon: repeated same-rc failures log degraded only once (polling continues)"
    assert_eq "0" "$(count_needle "$CASE_DIR/daemon-err.txt" 'RESULT:')" \
        "daemon quiet: eval per-poll RESULT suppressed across repeated failing polls"
    assert_contains "Battery protection degraded" "$(file_content "$CASE_DIR/logger.log")" "daemon: degraded also sent via logger(1)"

    # Recovery: flip the fake hardware to a verifiable state mid-run
    # (sysfs channel appears, capacity below limit -> auto already
    # active). The transition to rc 0 logs recovery exactly once.
    printf 'auto\n' > "$CASE_DIR/bat0/charge_behaviour"
    printf '10\n' > "$CASE_DIR/bat0/capacity"
    if ! wait_for_count "$CASE_DIR/daemon-err.txt" 'Battery protection recovered' 1 150; then
        fail "daemon: recovery line never appeared"
        dump_daemon_log "$CASE_DIR"
    fi
    if ! wait_for_daemon_extra_polls 2 150; then
        fail "daemon: two further recovered polls never completed"
        dump_daemon_log "$CASE_DIR"
    fi
    assert_eq "1" "$(count_needle "$CASE_DIR/daemon-err.txt" 'Battery protection recovered')" \
        "daemon: recovery to rc0 logs exactly once"
    assert_eq "1" "$(count_needle "$CASE_DIR/daemon-err.txt" 'Battery protection degraded')" \
        "daemon: no further degraded lines while recovered"

    # Remove the channel again so the SIGTERM trap's battery-full fails.
    rm -f "$CASE_DIR/bat0/charge_behaviour"

    local rc=0 tries=0
    kill -TERM "$DAEMON_PID" 2> /dev/null || true
    while kill -0 "$DAEMON_PID" 2> /dev/null && [ "$tries" -lt 50 ]; do
        sleep 0.1
        tries=$((tries + 1))
    done
    if kill -0 "$DAEMON_PID" 2> /dev/null; then
        fail "daemon: did not exit within 5s of SIGTERM"
        kill -9 "$DAEMON_PID" 2> /dev/null || true
    fi
    wait "$DAEMON_PID" 2> /dev/null || rc=$?
    assert_eq "0" "$rc" "daemon: SIGTERM trap exits 0 deliberately (stop semantics, failure is logged)"
    local daemon_out
    daemon_out="$(cat "$CASE_DIR/daemon-out.txt" "$CASE_DIR/daemon-err.txt" 2> /dev/null || true)"
    assert_contains "restoring full charging FAILED" "$daemon_out" "daemon: trap logs failed battery-full restore at error level"
    assert_contains "RESULT: unsupported action=battery-full" "$daemon_out" "daemon: trap restore RESULT line stays visible (not quiet)"
}

# SIGTERM during a LONG poll interval must still fire promptly: the
# daemon sleeps via `sleep & wait`, so the trap interrupts the wait
# instead of waiting out the interval. (Interval 30 here; the exit
# must land well inside a 3s budget.)
test_daemon_sigterm_during_poll() {
    new_case daemon-blocked
    printf 'inhibit-charge\n' > "$CASE_DIR/bat0/charge_behaviour"
    cat > "$CASE_DIR/stubbin/od" << 'EOF'
#!/bin/sh
[ ! -e "$STUB_CASE_DIR/blocked" ] || exec /usr/bin/od "$@"
touch "$STUB_CASE_DIR/blocked"
exec sleep 60
EOF
    chmod +x "$CASE_DIR/stubbin/od"
    start_daemon "$CASE_DIR" 30
    local i
    for ((i = 0; i < 100; i++)); do
        [ ! -e "$CASE_DIR/blocked" ] || break
        sleep 0.05
    done
    [ -e "$CASE_DIR/blocked" ] || fail "daemon did not enter blocked read"
    local rc=0 tries=0
    kill -TERM "$DAEMON_PID" 2> /dev/null || true
    while kill -0 "$DAEMON_PID" 2> /dev/null && [ "$tries" -lt 50 ]; do
        sleep 0.1
        tries=$((tries + 1))
    done
    if kill -0 "$DAEMON_PID" 2> /dev/null; then
        fail "daemon promptness: SIGTERM during blocked poll did not exit within 5s"
        kill -9 "$DAEMON_PID" 2> /dev/null || true
    else
        ok
    fi
    wait "$DAEMON_PID" 2> /dev/null || rc=$?
    assert_eq "0" "$rc" "daemon promptness: SIGTERM trap exits 0"
    assert_eq auto "$(file_content "$CASE_DIR/bat0/charge_behaviour")" "blocked poll shutdown restored charging"
    local daemon_out
    daemon_out="$(cat "$CASE_DIR/daemon-out.txt" "$CASE_DIR/daemon-err.txt" 2> /dev/null || true)"
    assert_not_contains "restoring full charging FAILED" "$daemon_out" "daemon promptness: restore succeeds via sysfs, no FAILED line"
}

test_daemon_sigterm_prompt_during_sleep() {
    new_case daemon-prompt
    printf '10\n' > "$CASE_DIR/bat0/capacity"
    printf 'none\n' > "$CASE_DIR/ectool.mode"

    start_daemon "$CASE_DIR" 30
    # Signal only after the trap is proven installed (startup line) AND
    # the first poll has completed (daemon parked in its 30s sleep wait).
    if ! wait_for_daemon_startup "$CASE_DIR" 150; then
        fail "daemon promptness: startup line (printed after trap setup) never appeared"
        dump_daemon_log "$CASE_DIR"
    fi
    if ! wait_for_daemon_sleeping 150; then
        fail "daemon promptness: first poll never parked in the 30s wait"
        dump_daemon_log "$CASE_DIR"
    fi

    local rc=0 tries=0
    kill -TERM "$DAEMON_PID" 2> /dev/null || true
    while kill -0 "$DAEMON_PID" 2> /dev/null && [ "$tries" -lt 30 ]; do
        sleep 0.1
        tries=$((tries + 1))
    done
    if kill -0 "$DAEMON_PID" 2> /dev/null; then
        fail "daemon promptness: SIGTERM during 30s sleep did not exit within 3s"
        kill -9 "$DAEMON_PID" 2> /dev/null || true
    else
        ok
    fi
    wait "$DAEMON_PID" 2> /dev/null || rc=$?
    assert_eq "0" "$rc" "daemon promptness: SIGTERM trap exits 0"
    local daemon_out
    daemon_out="$(cat "$CASE_DIR/daemon-out.txt" "$CASE_DIR/daemon-err.txt" 2> /dev/null || true)"
    assert_not_contains "restoring full charging FAILED" "$daemon_out" "daemon promptness: restore succeeds via sysfs, no FAILED line"
}

# SIGINT during a LONG poll interval must fire the same trap promptly
# (exit 0, restore attempted via sysfs) as SIGTERM above. Launched via
# start_daemon_sigint_ready so SIGINT is trappable (see its comment).
test_daemon_sigint_prompt_during_sleep() {
    new_case daemon-sigint-prompt
    printf '10\n' > "$CASE_DIR/bat0/capacity"
    printf 'none\n' > "$CASE_DIR/ectool.mode"

    start_daemon_sigint_ready "$CASE_DIR" 30
    # Signal only after the trap is proven installed (startup line) AND
    # the first poll has completed (daemon parked in its 30s sleep wait).
    if ! wait_for_daemon_startup "$CASE_DIR" 150; then
        fail "daemon SIGINT promptness: startup line (printed after trap setup) never appeared"
        dump_daemon_log "$CASE_DIR"
    fi
    if ! wait_for_daemon_sleeping 150; then
        fail "daemon SIGINT promptness: first poll never parked in the 30s wait"
        dump_daemon_log "$CASE_DIR"
    fi

    local rc=0 tries=0
    kill -INT "$DAEMON_PID" 2> /dev/null || true
    while kill -0 "$DAEMON_PID" 2> /dev/null && [ "$tries" -lt 30 ]; do
        sleep 0.1
        tries=$((tries + 1))
    done
    if kill -0 "$DAEMON_PID" 2> /dev/null; then
        fail "daemon SIGINT promptness: SIGINT during 30s sleep did not exit within 3s"
        kill -9 "$DAEMON_PID" 2> /dev/null || true
    else
        ok
    fi
    wait "$DAEMON_PID" 2> /dev/null || rc=$?
    assert_eq "0" "$rc" "daemon SIGINT promptness: SIGINT trap exits 0 deliberately"
    local daemon_out
    daemon_out="$(cat "$CASE_DIR/daemon-out.txt" "$CASE_DIR/daemon-err.txt" 2> /dev/null || true)"
    assert_contains "Stopping battery daemon" "$daemon_out" "daemon SIGINT promptness: trap restore path attempted"
    assert_not_contains "restoring full charging FAILED" "$daemon_out" "daemon SIGINT promptness: restore succeeds via sysfs, no FAILED line"
}

# Sleep hook: a failing control is logged degraded on stderr (and via
# logger), the hook still exits 0 (resume must never fail). The real
# script is exercised against the fake sysfs for the unknown-AC and
# known-AC cases.
test_sleep_hook() {
    new_case sleep-hook-stub
    printf '#!/usr/bin/env bash\necho stub-control-failure >&2\nexit 2\n' > "$CASE_DIR/stub-control"
    chmod +x "$CASE_DIR/stub-control"

    invoke_sleep_hook "$CASE_DIR" "$CASE_DIR/stub-control"
    assert_eq "0" "$LAST_RC" "sleep hook failing control: rc 0 (deliberate, resume must not fail)"
    assert_contains "degraded" "$(file_content "$CASE_DIR/hook-err.txt")" "sleep hook failing control: degraded logged on stderr"
    assert_contains "rc=2" "$(file_content "$CASE_DIR/hook-err.txt")" "sleep hook failing control: rc visible on stderr"
    assert_contains "degraded" "$(file_content "$CASE_DIR/logger.log")" "sleep hook failing control: degraded also sent via logger(1)"

    printf '#!/usr/bin/env bash\nexit 0\n' > "$CASE_DIR/stub-control"
    chmod +x "$CASE_DIR/stub-control"
    invoke_sleep_hook "$CASE_DIR" "$CASE_DIR/stub-control"
    assert_eq "0" "$LAST_RC" "sleep hook succeeding control: rc 0"
    assert_not_contains "degraded" "$(file_content "$CASE_DIR/hook-err.txt")" "sleep hook succeeding control: no degraded line"

    # Delay the supervisor until rollback has replaced the hook with an
    # executable original. A pathname-only lock would invoke the control.
    cp "$REPO_ROOT/ec/systemd/c640-ec-sleep.sh" "$CASE_DIR/hook"
    cat > "$CASE_DIR/stubbin/python3" << 'EOF'
#!/bin/bash
chmod -x "$hook"
mv "$original" "$hook"
exec /usr/bin/python3 "$@"
EOF
    chmod +x "$CASE_DIR/stubbin/python3"
    cp "$CASE_DIR/stub-control" "$CASE_DIR/original"
    printf '#!/bin/bash\necho called > "$marker"\n' > "$CASE_DIR/stub-control"
    PATH="$CASE_DIR/stubbin:$PATH" hook="$CASE_DIR/hook" original="$CASE_DIR/original" \
        marker="$CASE_DIR/called" C640_CONTROL_BIN="$CASE_DIR/stub-control" "$CASE_DIR/hook" post
    if [ ! -e "$CASE_DIR/original" ] && [ -x "$CASE_DIR/hook" ] && [ ! -e "$CASE_DIR/called" ]; then
        ok
    else
        fail "delayed hook dispatched after restoration"
    fi

    # A TERM-resistant descendant must not survive the deadline and write later.
    new_case sleep-hook-hung
    cat > "$CASE_DIR/stub-control" << 'EOF'
#!/bin/sh
(
    trap '' TERM
    sleep 4
    echo late > "$STUB_CASE_DIR/late-write"
) &
wait
EOF
    chmod +x "$CASE_DIR/stub-control"
    local started=$SECONDS
    invoke_sleep_hook "$CASE_DIR" "$CASE_DIR/stub-control"
    assert_eq "0" "$LAST_RC" "sleep hook hung: deliberate rc 0"
    assert_contains "degraded" "$(file_content "$CASE_DIR/hook-err.txt")" "sleep hook hung: degraded logged"
    assert_contains "charge limit outcome unverified" "$(file_content "$CASE_DIR/hook-err.txt")" "sleep hook hung: timeout does not claim a negative hardware outcome"
    assert_contains "daemon is expected to retry" "$(file_content "$CASE_DIR/hook-err.txt")" "sleep hook hung: retry expectation is explicit"
    assert_not_contains "NOT re-asserted" "$(file_content "$CASE_DIR/hook-err.txt")" "sleep hook hung: no unsupported negative claim"
    if [ "$((SECONDS - started))" -le 5 ]; then ok; else fail "sleep hook hung: exceeded deadline"; fi
    sleep 2
    if [ ! -e "$CASE_DIR/late-write" ]; then ok; else fail "sleep hook hung: descendant wrote after timeout"; fi

    # REAL script, AC unknown (online missing): exit 0 + degraded, and
    # neither channel is written (ectool stub present but never called).
    new_case sleep-real-unknown
    rm -f "$CASE_DIR/ac/online"

    invoke_sleep_hook "$CASE_DIR" ""
    assert_eq "0" "$LAST_RC" "sleep hook real/AC-unknown: rc 0 deliberate"
    assert_contains "degraded" "$(file_content "$CASE_DIR/hook-err.txt")" "sleep hook real/AC-unknown: degraded logged"
    assert_eq "auto" "$(file_content "$CASE_DIR/bat0/charge_behaviour")" "sleep hook real/AC-unknown: sysfs untouched"
    assert_eq "" "$(file_content "$CASE_DIR/ectool.log")" "sleep hook real/AC-unknown: ectool never invoked"

    # REAL script, AC known and capacity >= 90: inhibit-charge written.
    new_case sleep-real-known

    invoke_sleep_hook "$CASE_DIR" ""
    assert_eq "0" "$LAST_RC" "sleep hook real/AC-known cap>=90: rc 0"
    assert_not_contains "degraded" "$(file_content "$CASE_DIR/hook-err.txt")" "sleep hook real/AC-known cap>=90: no degraded line"
    assert_eq "inhibit-charge" "$(file_content "$CASE_DIR/bat0/charge_behaviour")" "sleep hook real/AC-known cap>=90: inhibit-charge written"
    assert_contains "chargecontrol idle" "$(file_content "$CASE_DIR/ectool.log")" "sleep hook real/AC-known cap>=90: ectool idle"

    # Missing control binary: exit 0 + degraded, never a resume failure.
    new_case sleep-real-missing-bin

    invoke_sleep_hook "$CASE_DIR" "$CASE_DIR/no-such-control"
    assert_eq "0" "$LAST_RC" "sleep hook missing control bin: rc 0 deliberate"
    assert_contains "degraded" "$(file_content "$CASE_DIR/hook-err.txt")" "sleep hook missing control bin: degraded logged"
    assert_contains "c640-ec-control missing" "$(file_content "$CASE_DIR/logger.log")" "sleep hook missing control bin: missing-bin also sent via logger(1)"
    assert_eq "auto" "$(file_content "$CASE_DIR/bat0/charge_behaviour")" "sleep hook missing control bin: sysfs untouched"
}

test_no_channel_unavailable
test_write_failures_are_failed
test_readback_mismatch
test_final_readback_mismatch
test_bracketed_charge_behaviour
test_charge_behaviour_multitoken
test_charge_behaviour_nul
test_charge_behaviour_strict
test_unknown_command_no_injection
test_status_display_hardening
test_capacity_strict
test_ac_strict
test_warn_no_result_injection
test_decimal_normalization
test_alias_precedence
test_fail_then_recover
test_single_channel_successes
test_ectool_only_wording
test_battery_idle_online0_wording
test_invalid_arguments
test_fan_and_kblight_unavailable
test_kblight_sysfs
test_installed_layout_honors_seams
test_daemon_degraded_and_trap
test_daemon_sigterm_during_poll
test_daemon_sigterm_prompt_during_sleep
test_daemon_sigint_prompt_during_sleep
test_sleep_hook

echo "ec-control-test: PASS=$PASS FAIL=$FAIL"
if [ "$FAIL" -ne 0 ]; then
    exit 1
fi
