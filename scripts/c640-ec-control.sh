#!/usr/bin/env bash
# SPDX-License-Identifier: MIT
# scripts/c640-ec-control.sh - ChromeOS EC Control Utility for HP Pro c640 (Dratini)
set -e

# Reset-command result contract (battery-full/battery-idle/fan-auto and,
# symmetrically, fan-silent/fan-speed/kblight):
#   rc 0 DONE        success criteria met: at least one applicable
#                    interface succeeded and no applicable interface
#                    failed. When sysfs charge_behaviour is applicable,
#                    rc 0 additionally requires a final READ-ONLY
#                    read-back == want after any ectool call. When only
#                    ectool is applicable, rc 0 means ectool accepted
#                    the command and the hardware state is unverified
#                    (no read-back is claimed). Fan has no EC read-back,
#                    so rc 0 means ectool accepted. Kblight: sysfs
#                    write + read-back == requested when the sysfs node
#                    exists; otherwise ectool accepted (unverified).
#   rc 1 FAIL        an applicable interface existed but failed, a
#                    final read-back mismatched, or an argument was
#                    invalid; a "RESULT: failed action=<name>
#                    detail=..." line is printed to stderr and no
#                    success line is printed. (Usage errors also exit
#                    1 — documented overlap.)
#   rc 2 UNSUPPORTED no applicable interface or sensor reading
#                    (battery: no sysfs charge_behaviour and no
#                    ectool, or an unknown AC/capacity sensor needed
#                    for the decision; fan: no ectool; kblight: no
#                    sysfs node and no ectool); a "RESULT:
#                    unsupported action=<name> ..." line is printed
#                    to stderr and no success line is printed.
# Test seams (production defaults unchanged; HEAD-style name wins):
#   C640_BAT0_DIR / legacy C640_EC_BAT0_DIR: BAT0 sysfs dir.
#   C640_AC_DIR / legacy C640_EC_AC_DIR: AC sysfs dir holding
#     "online"; when either is set, ONLY that dir is consulted.
#     When neither is set, the production candidates
#     /sys/class/power_supply/AC, .../ADP1 and .../ACAD are probed
#     in that order (first existing "online" file wins).
#   C640_KBD_BACKLIGHT_DIR / legacy C640_EC_KBD_BACKLIGHT_DIR:
#     keyboard backlight sysfs dir.
#   C640_ECTOOL: ectool path/name, or "none"/"" to hard-disable
#     every fallback (PATH, legacy local bin and the repo ELF are
#     never consulted). When unset, the legacy chain applies:
#     PATH ectool, then C640_EC_ECTOOL_LOCAL_BIN (default
#     /usr/local/bin/ectool), then the repo ec/bin/ectool in the
#     repo/dev layout only.
#   C640_BATTERY_DAEMON_INTERVAL / legacy
#     C640_EC_BATTERY_DAEMON_INTERVAL: daemon poll seconds
#     (default 30, test seam; bounded 1-86400 after a length check).
#   C640_EC_EVAL_QUIET=1 suppresses eval_battery_limit's per-poll
#     RESULT/WARN lines (the daemon sets it around its eval call;
#     its transition logging is then the sole output). One-shot
#     commands leave it empty (verbose).
BAT0_DIR="${C640_BAT0_DIR:-${C640_EC_BAT0_DIR:-/sys/class/power_supply/BAT0}}"
KBD_BACKLIGHT_DIR="${C640_KBD_BACKLIGHT_DIR:-${C640_EC_KBD_BACKLIGHT_DIR:-/sys/class/leds/chromeos::kbd_backlight}}"
AC_DIR_SEAM="${C640_AC_DIR:-${C640_EC_AC_DIR:-}}"
ECTOOL_LOCAL_BIN="${C640_EC_ECTOOL_LOCAL_BIN:-/usr/local/bin/ectool}"
C640_EC_EVAL_QUIET="${C640_EC_EVAL_QUIET:-}"
_APPLY_FINAL_VERIFIED=0

# Resolve symlinks in the invocation path before deriving SCRIPT_DIR: a
# symlink in e.g. ~/bin/c640-ec-control must not manufacture ~/ as a fake
# installed root (*/bin -> ~/lib/c640-ec, missing) when the real script
# lives in the installed layout (/usr/local/bin ->
# /usr/local/lib/c640-ec, still resolved via the */bin candidate below).
# Fall back to the raw invocation path when readlink is unavailable or
# fails; the repo/dev layout (real path under scripts/) is unchanged.
SOURCE_PATH="${BASH_SOURCE[0]}"
if command -v readlink > /dev/null 2>&1; then
    _resolved="$(readlink -f "${BASH_SOURCE[0]}" 2> /dev/null || echo "")"
    if [ -n "$_resolved" ]; then
        SOURCE_PATH="$_resolved"
    fi
    unset _resolved
fi
SCRIPT_DIR="$(cd "$(dirname "$SOURCE_PATH")" && pwd)"
ROOT_DIR="$(cd "$SCRIPT_DIR/.." && pwd)"

# Resolve lib dir for both layouts (R73-04):
#   installed:  <bin>/../lib/c640-ec ONLY (real layout:
#               /usr/local/bin/../lib/c640-ec = /usr/local/lib/c640-ec,
#               deployed and byte-verified by ec/install-ec.sh). An
#               installed copy (SCRIPT_DIR ends in /bin) must NEVER
#               fall back to $ROOT_DIR/lib (/usr/local/lib): same-named
#               unverified files there would otherwise be sourced
#               before the verified runtime libs. No env override.
#   repo/dev:   <repo>/lib, then /usr/local/lib/c640-ec (unchanged).
LIB_DIR=""
_lib_cands=()
case "$SCRIPT_DIR" in
    */bin)
        _lib_cands=("$ROOT_DIR/lib/c640-ec")
        ;;
    *)
        _lib_cands=("$ROOT_DIR/lib" "/usr/local/lib/c640-ec")
        ;;
esac
for cand in "${_lib_cands[@]}"; do
    if [ -f "$cand/logger.sh" ] && [ -f "$cand/syscheck.sh" ]; then
        LIB_DIR="$cand"
        break
    fi
done
unset _lib_cands cand
if [ -z "$LIB_DIR" ]; then
    echo "c640-ec-control: required libraries (lib/logger.sh, lib/syscheck.sh) not found; re-run ./ec/install-ec.sh" >&2
    exit 1
fi

# shellcheck source=lib/logger.sh
source "$LIB_DIR/logger.sh"
# shellcheck source=lib/syscheck.sh
source "$LIB_DIR/syscheck.sh"

show_help() {
    echo "HP Pro c640 ChromeOS Embedded Controller (EC) Control Utility"
    echo ""
    echo "Usage: $0 [COMMAND] [ARGS...]"
    echo ""
    echo "Commands:"
    echo "  status               Show comprehensive EC dashboard (Battery, Fan, Thermal, Backlight)"
    echo "  battery-limit [PCT]  One-shot charge evaluation (default: 90, range: 20-95)"
    echo "  battery-eval [PCT]   One-shot evaluation of charge limit (used by sleep hooks)"
    echo "  battery-daemon [PCT] Run charge limit protection daemon loop (used by systemd)"
    echo "  battery-full         Restore 100% full charging mode"
    echo "  battery-idle         Inhibit battery charging (on AC only if AC is present)"
    echo "  fan-silent           Set fan to zero-RPM silent mode for quiet typing"
    echo "  fan-auto             Restore automatic EC thermal fan control"
    echo "  fan-speed [RPM]      Set target fan speed in RPM (e.g. 3000)"
    echo "  kblight [PCT]        Set keyboard backlight brightness percentage (0-100)"
    echo "  help                 Show this help message"
    echo ""
    echo "Write-command exit codes (battery-*, fan-*, kblight):"
    echo "  0  DONE (final sysfs read-back verified when sysfs is applicable;"
    echo "     ectool-only success means ectool accepted, hardware state unverified)"
    echo "  1  failed (applicable interface or argument failed; RESULT line on stderr)"
    echo "  2  unsupported (no applicable interface/sensor; RESULT line on stderr)"
}

# Resolve ECTOOL_BIN silently. An explicit C640_ECTOOL seam wins over
# PATH and over every fallback (including the repo ec/bin/ectool ELF):
# "none"/"" hard-disables ectool, and tests must never accidentally
# execute the real bundled binary. When C640_ECTOOL is unset, keep the
# base legacy chain: PATH, then $ECTOOL_LOCAL_BIN, then the repo ELF
# in the repo/dev layout only.
_resolve_ectool() {
    ECTOOL_BIN=""
    if [ -n "${C640_ECTOOL+x}" ]; then
        if [ -z "$C640_ECTOOL" ] || [ "$C640_ECTOOL" = "none" ]; then
            return 1
        fi
        if [ -x "$C640_ECTOOL" ]; then
            ECTOOL_BIN="$C640_ECTOOL"
            return 0
        fi
        if command -v "$C640_ECTOOL" > /dev/null 2>&1; then
            ECTOOL_BIN="$C640_ECTOOL"
            return 0
        fi
        return 1
    fi
    if command -v ectool > /dev/null 2>&1; then
        ECTOOL_BIN="ectool"
        return 0
    fi
    if [ -x "$ECTOOL_LOCAL_BIN" ]; then
        ECTOOL_BIN="$ECTOOL_LOCAL_BIN"
        return 0
    fi
    if [ "$LIB_DIR" = "$ROOT_DIR/lib" ] && [ -x "$ROOT_DIR/ec/bin/ectool" ]; then
        ECTOOL_BIN="$ROOT_DIR/ec/bin/ectool"
        return 0
    fi
    return 1
}

check_ectool() {
    if _resolve_ectool; then
        return 0
    fi
    log_warn "ectool binary not found in PATH."
    log_info "Basic sysfs readings will be used. To enable direct EC controls, run: ./ec/install-ec.sh"
    ECTOOL_BIN=""
    return 1
}

# Run ectool without sudo if /dev/cros_ec is writable via uaccess/plugdev
_ec_deadline=()
run_ec() {
    if [ -w "/dev/cros_ec" ]; then
        "${_ec_deadline[@]}" "$ECTOOL_BIN" "$@"
    else
        "${_ec_deadline[@]}" sudo "$ECTOOL_BIN" "$@"
    fi
}

show_status() {
    log_section "HP Pro c640 ChromeOS EC Health Dashboard"
    check_dmi_board || true

    log_info "=== Battery Status ($BAT0_DIR) ==="
    if [ -d "$BAT0_DIR" ]; then
        local status capacity health energy_full energy_design behaviour
        local status_rc=0 capacity_rc=0 energy_full_rc=0 energy_design_rc=0 behaviour_rc=0
        # Display-only hardening: _trimmed_file_value (which checks
        # _file_has_nul first) rejects NUL/unreadable files instead of
        # letting $(cat) drop NUL bytes or inventing defaults. Valid
        # single-token sysfs values display exactly as before.
        status="$(_trimmed_file_value "$BAT0_DIR/status")" || status_rc=$?
        if [ "$status_rc" -ne 0 ] || [ -z "$status" ]; then
            status="Unknown"
        else
            case "$status" in
                *$'\n'* | *$'\r'*) status="Unknown" ;;
            esac
        fi
        capacity="$(_trimmed_file_value "$BAT0_DIR/capacity")" || capacity_rc=$?
        if [ "$capacity_rc" -ne 0 ] || ! [[ "$capacity" =~ ^[0-9]+$ ]]; then
            capacity="Unknown"
        fi
        energy_full="$(_trimmed_file_value "$BAT0_DIR/energy_full")" || energy_full_rc=$?
        energy_design="$(_trimmed_file_value "$BAT0_DIR/energy_full_design")" || energy_design_rc=$?
        behaviour="$(_trimmed_file_value "$BAT0_DIR/charge_behaviour")" || behaviour_rc=$?
        if [ "$behaviour_rc" -ne 0 ] || [ -z "$behaviour" ]; then
            behaviour="N/A"
        else
            case "$behaviour" in
                *$'\n'* | *$'\r'*) behaviour="N/A" ;;
            esac
        fi
        # Display-only flatten: non-printable bytes (incl. ESC) in
        # the displayed status/behaviour become "_"; valid kernel
        # strings are printable and display exactly as before.
        status="$(printf '%s' "$status" | LC_ALL=C tr -c '[:print:]' '_' 2> /dev/null || true)"
        behaviour="$(printf '%s' "$behaviour" | LC_ALL=C tr -c '[:print:]' '_' 2> /dev/null || true)"

        echo "  - Charge Status: $status ($capacity%)"
        echo "  - Charge Behaviour: $behaviour"
        # Health only when BOTH energies are valid bounded numbers
        # (today's 1-15 digit guard, kept so the arithmetic below can
        # never overflow); junk/missing/NUL on either side skips the
        # line instead of fabricating a 0/health value.
        if [ "$energy_full_rc" -eq 0 ] && [ "$energy_design_rc" -eq 0 ] \
            && [[ "$energy_full" =~ ^[0-9]{1,15}$ ]] \
            && [[ "$energy_design" =~ ^[0-9]{1,15}$ ]]; then
            # Decimal-normalize before arithmetic (10# defeats the bash
            # octal trap for leading-zero values like "08"/"050").
            energy_design=$((10#$energy_design))
            energy_full=$((10#$energy_full))
            if [ "$energy_design" -gt 0 ]; then
                health=$((energy_full * 100 / energy_design))
                echo "  - Battery Health: $health% ($((energy_full / 1000)) mWh / $((energy_design / 1000)) mWh design)"
            fi
        fi
    fi

    log_info "=== Thermal & Fan Status ==="
    if check_ectool; then
        local fan_rpm
        fan_rpm=$(run_ec pwmgetfanrpm 2> /dev/null || echo "N/A")
        echo "  - Fan Speed: $fan_rpm"
        echo "  - Thermal Sensors:"
        run_ec temps all 2> /dev/null | sed 's/^/    /' || true
    else
        echo "  - Direct EC Fan and thermal monitoring requires ectool."
    fi

    log_info "=== Keyboard Backlight Status ==="
    if [ -f "$KBD_BACKLIGHT_DIR/brightness" ]; then
        local kbd_curr kbd_max
        local kbd_curr_rc=0 kbd_max_rc=0
        kbd_curr="$(_trimmed_file_value "$KBD_BACKLIGHT_DIR/brightness")" || kbd_curr_rc=$?
        if [ "$kbd_curr_rc" -ne 0 ] || ! [[ "$kbd_curr" =~ ^[0-9]+$ ]]; then
            kbd_curr="Unknown"
        fi
        kbd_max="$(_trimmed_file_value "$KBD_BACKLIGHT_DIR/max_brightness")" || kbd_max_rc=$?
        if [ "$kbd_max_rc" -ne 0 ] || ! [[ "$kbd_max" =~ ^[0-9]+$ ]]; then
            kbd_max="Unknown"
        fi
        echo "  - Keyboard Backlight: $kbd_curr / $kbd_max"
    fi
}

# Print the active charge_behaviour token from a raw value; empty
# (rc 0) when unparseable. Strict grammar (R74-09): after trimming
# leading/trailing space/tab/CR/LF, the value is either a bracketed
# kernel enumeration ("[auto] inhibit-charge force-discharge":
# >=1 tokens separated by blank runs, each bare or [bracketed], with
# EXACTLY ONE bracketed token and no duplicate token names) or a
# single bare legacy token ("auto", the fake-file write echo
# read-back form). Only auto / inhibit-charge / force-discharge are
# recognised, case-sensitively; anything else (junk around the
# enumeration, extra lines, glued/duplicate/unknown tokens, spaces
# inside brackets, unbalanced brackets) is unparseable here, so it
# can never verify without a clean write + read-back.
_charge_behaviour_active() {
    local cur="$1" trimmed="" rest="" tok="" name="" prefix=""
    local seen=" " active="" bare_active="" bracketed_count=0 token_count=0 consumed=0
    # Bound the char-by-char trim cost before trimming: >4096 chars is
    # unparseable here (the kernel enumeration is << 256 chars anyway;
    # the existing post-trim 256 check below is unchanged).
    if [ "${#cur}" -gt 4096 ]; then
        printf '%s' ""
        return 0
    fi
    trimmed="$cur"
    while [ -n "$trimmed" ]; do
        case "$trimmed" in
            ' '*) trimmed="${trimmed#?}" ;;
            $'\t'*) trimmed="${trimmed#?}" ;;
            $'\r'*) trimmed="${trimmed#?}" ;;
            $'\n'*) trimmed="${trimmed#?}" ;;
            *) break ;;
        esac
    done
    while [ -n "$trimmed" ]; do
        case "$trimmed" in
            *' ') trimmed="${trimmed%?}" ;;
            *$'\t') trimmed="${trimmed%?}" ;;
            *$'\r') trimmed="${trimmed%?}" ;;
            *$'\n') trimmed="${trimmed%?}" ;;
            *) break ;;
        esac
    done
    if [ -z "$trimmed" ] || [ "${#trimmed}" -gt 256 ]; then
        printf '%s' ""
        return 0
    fi
    case "$trimmed" in
        *$'\n'* | *$'\r'*)
            printf '%s' ""
            return 0
            ;;
    esac
    local tok_re='auto|inhibit-charge|force-discharge'
    if ! [[ "$trimmed" =~ ^(\[(${tok_re})\]|(${tok_re}))([[:blank:]]+(\[(${tok_re})\]|(${tok_re})))*$ ]]; then
        printf '%s' ""
        return 0
    fi
    rest="$trimmed"
    while [ -n "$rest" ]; do
        name=""
        consumed=0
        # Match a token by substring length so '[' and ']' are never
        # treated as glob pattern metacharacters; the regex gate above
        # has already bounded the token to a blank or the end.
        for tok in auto inhibit-charge force-discharge; do
            prefix="[$tok]"
            if [ "${rest:0:${#prefix}}" = "$prefix" ]; then
                name="$tok"
                consumed=${#prefix}
                bracketed_count=$((bracketed_count + 1))
                active="$tok"
                break
            fi
            if [ "${rest:0:${#tok}}" = "$tok" ]; then
                name="$tok"
                consumed=${#tok}
                bare_active="$tok"
                break
            fi
        done
        if [ -z "$name" ]; then
            printf '%s' ""
            return 0
        fi
        case "$seen" in
            *" $name "*)
                printf '%s' ""
                return 0
                ;;
        esac
        seen="${seen}${name} "
        token_count=$((token_count + 1))
        rest="${rest:$consumed}"
        # Strip the [[:blank:]]+ separator char-wise.
        while [ -n "$rest" ]; do
            case "$rest" in
                ' '*) rest="${rest#?}" ;;
                $'\t'*) rest="${rest#?}" ;;
                *) break ;;
            esac
        done
    done
    if [ "$bracketed_count" -eq 1 ]; then
        printf '%s' "$active"
    elif [ "$bracketed_count" -eq 0 ] && [ "$token_count" -eq 1 ]; then
        printf '%s' "$bare_active"
    else
        printf '%s' ""
    fi
    return 0
}

# Overflow-safe battery-percent validation: a short digit string is
# length-bound BEFORE any arithmetic, so a huge digit string can never
# wrap bash's signed 64-bit arithmetic or trip the octal trap on a
# leading-zero value ("050" -> 50, "08" -> 8). Valid range: 20-95.
_valid_battery_pct() {
    [[ "${1:-}" =~ ^[0-9]{1,3}$ ]] || return 1
    local n
    n=$((10#$1))
    [ "$n" -ge 20 ] && [ "$n" -le 95 ]
}

# Byte-level NUL check for a file, BEFORE any $(cat) of it: bash
# command substitution silently drops NUL bytes (and warns on
# stderr), so "9<NUL>5" would otherwise parse as 95 and
# "inhibit<NUL>-charge" as inhibit-charge. od(1) (coreutils, essential
# on the supported distros) hex-dumps the raw bytes and a "00" token
# means a NUL is present; the dump is flattened first so a NUL at
# od's 16-byte line boundary cannot hide behind a newline.
# rc 0 = NUL present OR the check itself failed (fail closed: callers
#        must treat the file as unreadable/unverifiable);
# rc 1 = check ran and the file contains no NUL byte.
_file_has_nul() {
    local file="$1" hex=""
    hex="$("${_ec_deadline[@]}" od -An -tx1 "$file" 2> /dev/null)" || return 0
    hex=" $hex "
    hex="${hex//$'\n'/ }"
    case "$hex" in
        *" 00 "*) return 0 ;;
    esac
    return 1
}

# Read a sysfs attribute and print it with leading/trailing whitespace
# (space/tab/CR/LF) trimmed — and nothing else. Internal whitespace,
# multi-line content or multi-token junk survives the trim and is
# rejected by the caller's exact-match validation. Returns 1 (printing
# nothing) when the file is missing, unreadable, or contains a NUL
# byte. Never invents a 0.
_trimmed_file_value() {
    local file="$1" raw="" trimmed=""
    if [ ! -f "$file" ]; then
        return 1
    fi
    if _file_has_nul "$file"; then
        return 1
    fi
    raw="$("${_ec_deadline[@]}" cat "$file" 2> /dev/null)" || return 1
    # Bound the char-by-char trim cost before trimming: >4096 chars is
    # treated as unreadable (fail-closed; real sysfs values are short).
    if [ "${#raw}" -gt 4096 ]; then
        return 1
    fi
    trimmed="$raw"
    while [ -n "$trimmed" ]; do
        case "$trimmed" in
            ' '*) trimmed="${trimmed#?}" ;;
            $'\t'*) trimmed="${trimmed#?}" ;;
            $'\r'*) trimmed="${trimmed#?}" ;;
            $'\n'*) trimmed="${trimmed#?}" ;;
            *) break ;;
        esac
    done
    while [ -n "$trimmed" ]; do
        case "$trimmed" in
            *' ') trimmed="${trimmed%?}" ;;
            *$'\t') trimmed="${trimmed%?}" ;;
            *$'\r') trimmed="${trimmed%?}" ;;
            *$'\n') trimmed="${trimmed%?}" ;;
            *) break ;;
        esac
    done
    printf '%s' "$trimmed"
}

# Write one sysfs value and propagate the writer's rc (no `|| true`):
# direct tee when writable, sudo tee otherwise. The pipeline rc is tee's.
_write_sysfs_value() {
    local file="$1" value="$2"
    if [ -w "$file" ]; then
        printf '%s\n' "$value" | "${_ec_deadline[@]}" tee "$file" > /dev/null
    else
        printf '%s\n' "$value" | "${_ec_deadline[@]}" sudo tee "$file" > /dev/null
    fi
}

# Drive sysfs charge_behaviour to "$1" and PROVE it by read-back.
# rc 0 = verified (already set, or written and re-read == want);
# rc 1 = applicable but failed (write error or read-back mismatch);
# rc 2 = unsupported (no charge_behaviour file under BAT0_DIR).
set_sysfs_charge_behaviour() {
    local want="$1" file="$BAT0_DIR/charge_behaviour"
    local cur="" active="" read_rc=0 write_rc=0
    if [ ! -f "$file" ]; then
        return 2
    fi
    # NUL byte: treat as unreadable (rc 1, no write, never verified)
    # rather than letting $(cat) silently drop it into a match.
    if _file_has_nul "$file"; then
        return 1
    fi
    cur=$("${_ec_deadline[@]}" cat "$file" 2> /dev/null) || read_rc=$?
    if [ "$read_rc" -ne 0 ]; then
        return 1
    fi
    active="$(_charge_behaviour_active "$cur")"
    # Already-set only when the active token IS the wanted mode. An
    # empty active token (unparseable/multi-token unbracketed
    # content) or a different token falls through to the write +
    # read-back verification below — it must never verify as-is.
    if [ "$active" = "$want" ]; then
        return 0
    fi
    _write_sysfs_value "$file" "$want" || write_rc=$?
    if [ "$write_rc" -ne 0 ]; then
        return 1
    fi
    if _file_has_nul "$file"; then
        return 1
    fi
    read_rc=0
    cur=$("${_ec_deadline[@]}" cat "$file" 2> /dev/null) || read_rc=$?
    if [ "$read_rc" -ne 0 ]; then
        return 1
    fi
    active="$(_charge_behaviour_active "$cur")"
    if [ "$active" = "$want" ]; then
        return 0
    fi
    return 1
}

# READ-ONLY final probe of sysfs charge_behaviour (no write attempt):
# rc 0 = file present, readable and active token == want;
# rc 1 = unreadable, unparseable or mismatched;
# rc 2 = no charge_behaviour file at all.
_probe_sysfs_charge_behaviour() {
    local want="$1" file="$BAT0_DIR/charge_behaviour"
    local cur="" active="" read_rc=0
    if [ ! -f "$file" ]; then
        return 2
    fi
    if _file_has_nul "$file"; then
        return 1
    fi
    cur=$("${_ec_deadline[@]}" cat "$file" 2> /dev/null) || read_rc=$?
    if [ "$read_rc" -ne 0 ]; then
        return 1
    fi
    active="$(_charge_behaviour_active "$cur")"
    if [ -n "$active" ] && [ "$active" = "$want" ]; then
        return 0
    fi
    return 1
}

# Quiet mode: the daemon sets C640_EC_EVAL_QUIET=1 around each poll so
# per-poll RESULT/WARN lines are suppressed and only its
# transition-only degraded/recovery lines remain. One-shot callers
# (battery-limit, battery-eval, sleep hook) stay verbose.
_eval_quiet() {
    [ "${C640_EC_EVAL_QUIET:-}" = "1" ]
}

_eval_warn() {
    if _eval_quiet; then
        return 0
    fi
    log_warn "$@"
}

_emit_result() {
    # $1 = full RESULT line. Suppressed in quiet poll mode.
    if _eval_quiet; then
        return 0
    fi
    printf '%s\n' "$1" >&2
}

# Display form of an untrusted argument for a diagnostic line: every
# non-printable byte (CR/LF/TAB and other controls, C locale) and
# every literal backslash becomes "_", so a crafted argument can
# never inject a second RESULT/log line — neither via a real newline
# nor via a backslash escape sequence (logger.sh uses `echo -e`,
# which would turn a literal "\n" into a real newline). Other
# printable arguments are shown unchanged. Fail-soft: if tr is
# unavailable or fails, prints the single printable placeholder "?"
# and returns 0, so a bare `disp="$(_result_disp ...)"` assignment
# under set -e can never abort before its RESULT line is emitted.
_result_disp() {
    local out=""
    out="$(printf '%s' "${1:-}" | LC_ALL=C tr -c '[:print:]' '_' 2> /dev/null | LC_ALL=C tr '\\' '_' 2> /dev/null)" || out='?'
    printf '%s' "$out"
}

# Aggregate one battery mode across both interfaces (sysfs + ectool)
# for action "$3", in a fixed order: sysfs write+verify first, then
# the ectool call, then — when sysfs is applicable — a READ-ONLY
# final probe. Sysfs is never rewritten after the ectool call, so an
# ectool (or firmware) side effect that clobbers the sysfs mode is
# caught by the final probe instead of being reported as success.
# DONE (rc 0) iff at least one interface is applicable and none
# failed; any applicable failure is FAIL (rc 1, conservative
# dual-track: sysfs-ok + ectool-fail still fails, and an ectool
# failure still fails even when the final sysfs probe matches);
# no applicable interface is UNSUPPORTED (rc 2). Prints the RESULT
# line on rc 1/2 unless quiet. Sets _APPLY_FINAL_VERIFIED=1 iff the
# final sysfs probe matched, which is the only case in which a
# caller may claim the resulting state was read back.
_apply_battery_mode() {
    local want="$1" ec_arg="$2" action="$3"
    local applicable=0 failed=0 sysfs_rc=0 ectool_rc=0 detail=""
    local sysfs_applicable=0 probe_rc=0
    _APPLY_FINAL_VERIFIED=0
    set_sysfs_charge_behaviour "$want" || sysfs_rc=$?
    case "$sysfs_rc" in
        0)
            applicable=1
            sysfs_applicable=1
            ;;
        2) ;;
        *)
            applicable=1
            sysfs_applicable=1
            failed=1
            detail="sysfs-failed"
            ;;
    esac
    if _resolve_ectool; then
        applicable=1
        run_ec chargecontrol "$ec_arg" > /dev/null 2>&1 || ectool_rc=$?
        if [ "$ectool_rc" -ne 0 ]; then
            failed=1
            if [ -n "$detail" ]; then
                detail="${detail}+ectool-failed"
            else
                detail="ectool-failed"
            fi
        fi
    fi
    if [ "$sysfs_applicable" -eq 1 ]; then
        _probe_sysfs_charge_behaviour "$want" || probe_rc=$?
        if [ "$probe_rc" -eq 0 ]; then
            _APPLY_FINAL_VERIFIED=1
        else
            failed=1
            applicable=1
            if [ -n "$detail" ]; then
                detail="${detail}+final-readback-mismatch"
            else
                detail="final-readback-mismatch"
            fi
        fi
    fi
    if [ "$failed" -eq 1 ]; then
        _emit_result "RESULT: failed action=${action} detail=${detail} (want=${want} ectool=${ec_arg})"
        return 1
    fi
    if [ "$applicable" -eq 0 ]; then
        _emit_result "RESULT: unsupported action=${action} detail=no-sysfs-no-ectool (want=${want} ectool=${ec_arg})"
        return 2
    fi
    return 0
}

# One-shot charge-limit evaluation. RETURNS the aggregated status
# (0 applied / 1 failed / 2 unavailable or unknown sensor); it never
# exits, so the daemon loop and one-shot callers can each handle
# failures honestly. $2 is the action name used in RESULT lines
# (default "battery-eval"; battery-limit passes its own name).
# Unknown sensors are unsupported, never a fabricated 0: no write is
# attempted on any channel unless the AC state is an exact "0"/"1"
# after trimming — and, when on AC (exact "1"), the capacity is a
# single 0-100 integer after trimming. Known online=0 (unplugged)
# may still reset-to-auto without a capacity reading, because the
# decision needs no capacity (intentional exact-0 path).
eval_battery_limit() {
    local pct_raw="${1:-90}" action="${2:-battery-eval}" pct="" disp=""
    if ! _valid_battery_pct "$pct_raw"; then
        if ! _eval_quiet; then
            disp="$(_result_disp "$pct_raw")"
            log_error "Battery limit must be an integer between 20 and 95 (got: $disp)."
            _emit_result "RESULT: failed action=${action} detail=invalid-pct pct=${disp}"
        fi
        return 1
    fi
    pct=$((10#$pct_raw))

    local online="" online_rc=0 ac_path=""
    if [ -n "$AC_DIR_SEAM" ]; then
        online="$(_trimmed_file_value "$AC_DIR_SEAM/online")" || online_rc=$?
    else
        for ac_path in /sys/class/power_supply/AC /sys/class/power_supply/ADP1 /sys/class/power_supply/ACAD; do
            if [ -f "$ac_path/online" ]; then
                online="$(_trimmed_file_value "$ac_path/online")" || online_rc=$?
                break
            fi
        done
    fi
    if [ "$online_rc" -ne 0 ] || { [ "$online" != "0" ] && [ "$online" != "1" ]; }; then
        _eval_warn "AC online state unknown/unreadable (got: '$(_result_disp "${online:-<missing>}")'); charge limit unavailable, no mode written."
        _emit_result "RESULT: unsupported action=${action} detail=ac-online-unknown pct=${pct}"
        return 2
    fi

    local want ec_arg
    if [ "$online" = "1" ]; then
        local cap="" cap_rc=0
        cap="$(_trimmed_file_value "$BAT0_DIR/capacity")" || cap_rc=$?
        if [ "$cap_rc" -ne 0 ] || ! [[ "$cap" =~ ^[0-9]{1,3}$ ]]; then
            _eval_warn "Battery capacity unknown/unreadable (got: '$(_result_disp "${cap:-<missing>}")'); charge limit unavailable, no mode written."
            _emit_result "RESULT: unsupported action=${action} detail=capacity-unknown pct=${pct}"
            return 2
        fi
        cap=$((10#$cap))
        if [ "$cap" -gt 100 ]; then
            _eval_warn "Battery capacity unknown/unreadable (got: '$cap'); charge limit unavailable, no mode written."
            _emit_result "RESULT: unsupported action=${action} detail=capacity-unknown pct=${pct}"
            return 2
        fi
        if [ "$cap" -ge "$pct" ]; then
            # Target reached/exceeded: switch to AC bypass (stop charging)
            want="inhibit-charge"
            ec_arg="idle"
        else
            # Below target: charge normally
            want="auto"
            ec_arg="normal"
        fi
    else
        # Known exact online=0 (unplugged): reset to auto/normal so it
        # is ready when AC is reconnected. Capacity is irrelevant to
        # this decision and is not consulted, so a missing/junk
        # capacity file cannot block the reset.
        want="auto"
        ec_arg="normal"
    fi

    local rc=0
    _apply_battery_mode "$want" "$ec_arg" "$action" || rc=$?
    return "$rc"
}

# Degraded-operation logging for the daemon: visible on stderr (journal
# under systemd) and best-effort via logger(1) to the system journal.
_daemon_log_degraded() {
    local msg="$1"
    log_warn "$msg"
    if command -v logger > /dev/null 2>&1; then
        "${_ec_deadline[@]}" logger -t c640-ec-control -p user.warning "$msg" > /dev/null 2>&1 || true
    fi
}

daemon_battery_limit() {
    local pct_raw="${1:-90}" pct="" disp=""
    if ! _valid_battery_pct "$pct_raw"; then
        disp="$(_result_disp "$pct_raw")"
        log_error "Battery limit must be an integer between 20 and 95 (got: $disp)."
        printf '%s\n' "RESULT: failed action=battery-daemon detail=invalid-pct pct=${disp}" >&2
        return 1
    fi
    pct=$((10#$pct_raw))

    # Interval seam (HEAD-style name wins over the legacy EC-prefixed
    # alias). Length-bound before any arithmetic, then range-checked
    # on the decimal-normalized value (1-86400 seconds).
    local interval_raw="${C640_BATTERY_DAEMON_INTERVAL:-${C640_EC_BATTERY_DAEMON_INTERVAL:-30}}"
    local interval=""
    if ! [[ "$interval_raw" =~ ^[0-9]{1,9}$ ]]; then
        disp="$(_result_disp "$interval_raw")"
        log_error "Battery daemon interval must be a positive integer (got: $disp)."
        printf '%s\n' "RESULT: failed action=battery-daemon detail=invalid-interval interval=${disp}" >&2
        return 1
    fi
    interval=$((10#$interval_raw))
    if [ "$interval" -lt 1 ] || [ "$interval" -gt 86400 ]; then
        disp="$(_result_disp "$interval_raw")"
        log_error "Battery daemon interval must be between 1 and 86400 seconds (got: $disp)."
        printf '%s\n' "RESULT: failed action=battery-daemon detail=invalid-interval interval=${disp}" >&2
        return 1
    fi

    # Bash defers traps while waiting on foreground helpers. Bound each
    # daemon I/O operation, including the shutdown restore, and kill the
    # helper process group even when a child ignores TERM.
    local -a _ec_deadline=(timeout -s KILL 2s)
    local daemon_sleep_pid=""
    local daemon_prev_quiet="${C640_EC_EVAL_QUIET:-}"
    cleanup_daemon() {
        trap - SIGTERM SIGINT
        if [ -n "$daemon_sleep_pid" ]; then
            kill "$daemon_sleep_pid" 2> /dev/null || true
            wait "$daemon_sleep_pid" 2> /dev/null || true
            daemon_sleep_pid=""
        fi
        # The restore attempt must stay verbose even when SIGTERM
        # arrived while a quiet poll was in flight.
        C640_EC_EVAL_QUIET=""
        log_info "Stopping battery daemon; restoring normal charging..."
        # Best-effort on stop: a failed/unsupported reset is reported
        # (RESULT line from set_battery_full) but never changes the
        # daemon's own exit status.
        local stop_rc=0
        set_battery_full || stop_rc=$?
        if [ "$stop_rc" -ne 0 ]; then
            log_error "Battery daemon shutdown: restoring full charging FAILED (rc=$stop_rc); battery may not have been restored to normal charging."
            _daemon_log_degraded "c640 battery daemon shutdown restore failed rc=$stop_rc"
        fi
        # Deliberate exit 0 on a handled SIGTERM/SIGINT: this runs
        # because the service is being stopped (systemctl stop /
        # shutdown), and the unit also runs `battery-full` as
        # ExecStop. A non-zero exit here would misreport a requested
        # stop as a crash; honesty is carried by the ERROR/degraded
        # log above, not the exit code.
        exit 0
    }
    trap cleanup_daemon SIGTERM SIGINT

    log_info "Starting c640 battery protection daemon (Limit: $pct%)..."
    # Log-once-per-transition: a repeated identical failure stays
    # silent (polling continues), a change into failure or between
    # distinct failure codes logs degraded once, and recovery to
    # rc 0 logs one info line. prev_rc=-1 means "no iteration yet".
    local prev_rc=-1 rc=0
    while true; do
        rc=0
        # Quiet eval: suppress eval's per-poll RESULT/WARN lines; the
        # transition degraded/recovery lines below are the sole output.
        C640_EC_EVAL_QUIET=1
        eval_battery_limit "$pct" "battery-daemon" || rc=$?
        C640_EC_EVAL_QUIET="$daemon_prev_quiet"
        if [ "$rc" -ne 0 ]; then
            if [ "$rc" != "$prev_rc" ]; then
                _daemon_log_degraded "Battery protection degraded: evaluation failed rc=$rc (limit $pct%); retrying next interval."
            fi
        elif [ "$prev_rc" != 0 ] && [ "$prev_rc" != -1 ]; then
            if [ "$_APPLY_FINAL_VERIFIED" -eq 1 ]; then
                log_info "Battery protection recovered: evaluation succeeded (rc=0); charge limit verified."
            else
                log_info "Battery protection recovered: evaluation succeeded (rc=0)."
            fi
        fi
        prev_rc="$rc"
        # Sleep in the background and `wait` for it so a trapped
        # SIGTERM/SIGINT interrupts the wait immediately (and the
        # trap fires promptly) instead of waiting out a long poll
        # interval in a foreground sleep.
        sleep "$interval" &
        daemon_sleep_pid=$!
        wait "$daemon_sleep_pid" 2> /dev/null || true
        daemon_sleep_pid=""
    done
}

set_battery_limit() {
    local pct_raw="${1:-90}" pct="" disp=""
    if ! _valid_battery_pct "$pct_raw"; then
        disp="$(_result_disp "$pct_raw")"
        log_error "Battery limit must be an integer between 20 and 95 (got: $disp)."
        printf '%s\n' "RESULT: failed action=battery-limit detail=invalid-pct pct=${disp}" >&2
        return 1
    fi
    pct=$((10#$pct_raw))

    log_info "Evaluating and applying battery limit ($pct%)..."
    # One-shot: propagate the eval tristate instead of claiming
    # success. Eval/_apply already printed the RESULT line on
    # failure; do not print a second one here.
    local rc=0
    eval_battery_limit "$pct" "battery-limit" || rc=$?
    if [ "$rc" -ne 0 ]; then
        log_error "Battery limit $pct% NOT applied/verified (rc=$rc); see RESULT/WARN above."
        return "$rc"
    fi
    if [ "$_APPLY_FINAL_VERIFIED" -eq 1 ]; then
        log_success "One-shot evaluation at $pct% completed; current charge mode verified. Run battery-daemon for ongoing enforcement."
    else
        log_success "One-shot evaluation at $pct%: ectool accepted (hardware state unverified). Run battery-daemon for ongoing enforcement."
    fi
    return 0
}

set_battery_full() {
    log_info "Restoring standard 100% full charging mode..."
    local rc=0
    _apply_battery_mode "auto" "normal" "battery-full" || rc=$?
    if [ "$rc" -ne 0 ]; then
        return "$rc"
    fi
    if [ "$_APPLY_FINAL_VERIFIED" -eq 1 ]; then
        [ "${C640_EC_REPORT_OUTCOME:-}" != 1 ] || printf '%s\n' 'C640_RESET_OUTCOME=verified' >&2
        log_success "Battery charge control restored to 100% standard mode."
    else
        [ "${C640_EC_REPORT_OUTCOME:-}" != 1 ] || printf '%s\n' 'C640_RESET_OUTCOME=accepted' >&2
        log_success "Battery charge control via ectool accepted (hardware state unverified) for 100% standard mode; not verified restored."
    fi
    return 0
}

set_battery_idle() {
    log_info "Switching to battery idle (charging inhibited)..."
    local rc=0
    _apply_battery_mode "inhibit-charge" "idle" "battery-idle" || rc=$?
    if [ "$rc" -ne 0 ]; then
        return "$rc"
    fi
    if [ "$_APPLY_FINAL_VERIFIED" -eq 1 ]; then
        log_success "Battery charging paused. Battery charging inhibited; running on AC only if AC is present (sysfs charge_behaviour verified)."
    else
        log_success "Battery charging inhibited; running on AC only if AC is present; ectool accepted (hardware state unverified)."
    fi
    return 0
}

# Fan commands have a single applicable interface (ectool; there is no
# EC read-back for fan mode, so rc 0 means ectool ACCEPTED the command).
# Shared tristate: missing ectool -> RESULT unsupported + rc 2 (never a
# silent rc 0 no-op); ectool rc != 0 -> RESULT failed + rc 1; ectool
# rc 0 -> success line + rc 0.
# _apply_fan_mode <action> <success-msg> <ectool args...>
_apply_fan_mode() {
    local action="$1"
    local success_msg="$2"
    shift 2
    if ! check_ectool 2> /dev/null; then
        echo "RESULT: unsupported action=${action} detail=no-ectool" >&2
        return 2
    fi
    local rc=0
    run_ec "$@" > /dev/null 2>&1 || rc=$?
    if [ "$rc" -ne 0 ]; then
        echo "RESULT: failed action=${action} detail=ectool-failed rc=${rc} args=$*" >&2
        return 1
    fi
    log_success "$success_msg"
    return 0
}

set_fan_silent() {
    log_info "Setting fan to zero-RPM silent mode..."
    local rc=0
    _apply_fan_mode "fan-silent" \
        "Fan set to 0% duty (Silent Mode, ectool accepted fanduty 0). EC thermal safeguards remain active." \
        fanduty 0 || rc=$?
    return "$rc"
}

set_fan_auto() {
    log_info "Restoring automatic EC thermal fan control..."
    local rc=0
    _apply_fan_mode "fan-auto" \
        "Automatic EC fan control restored (ectool accepted autofanctrl)." \
        autofanctrl || rc=$?
    return "$rc"
}

set_fan_speed() {
    local rpm="${1:-3000}"
    # Length-bounded before any use: a huge digit string is an invalid
    # argument (rc 1), never passed on to ectool. The leading [1-9]
    # also rejects "0" and leading-zero forms without any arithmetic.
    if ! [[ "$rpm" =~ ^[1-9][0-9]{0,8}$ ]]; then
        local disp=""
        disp="$(_result_disp "$rpm")"
        log_error "Fan speed must be a positive integer (got: $disp)."
        echo "RESULT: failed action=fan-speed detail=invalid-rpm rpm=${disp}" >&2
        return 1
    fi
    log_info "Setting fan target speed to $rpm RPM..."
    local rc=0
    _apply_fan_mode "fan-speed" \
        "Fan target speed set to $rpm RPM (ectool accepted pwmsetfanrpm ${rpm})." \
        pwmsetfanrpm "$rpm" || rc=$?
    return "$rc"
}

set_kblight() {
    local pct_raw="${1:-50}" pct="" disp=""
    if ! [[ "$pct_raw" =~ ^[0-9]{1,3}$ ]]; then
        disp="$(_result_disp "$pct_raw")"
        log_error "Keyboard backlight must be an integer between 0 and 100 (got: $disp)."
        echo "RESULT: failed action=kblight detail=invalid-pct pct=${disp}" >&2
        return 1
    fi
    pct=$((10#$pct_raw))
    if [ "$pct" -gt 100 ]; then
        disp="$(_result_disp "$pct_raw")"
        log_error "Keyboard backlight must be an integer between 0 and 100 (got: $disp)."
        echo "RESULT: failed action=kblight detail=invalid-pct pct=${disp}" >&2
        return 1
    fi
    if [ -f "$KBD_BACKLIGHT_DIR/brightness" ]; then
        # Strict max_brightness scaling: missing/junk/zero is a
        # failure (rc 1, no write) — never invent a scale of 100.
        local max="" max_rc=0 max_n=0
        max="$(_trimmed_file_value "$KBD_BACKLIGHT_DIR/max_brightness")" || max_rc=$?
        if [ "$max_rc" -eq 0 ] && [[ "$max" =~ ^[0-9]{1,9}$ ]]; then
            max_n=$((10#$max))
        fi
        if [ "$max_rc" -ne 0 ] || [ "$max_n" -eq 0 ]; then
            log_error "Keyboard backlight max_brightness unknown/unreadable; refusing to invent a scale."
            echo "RESULT: failed action=kblight detail=max-brightness-unknown pct=${pct}" >&2
            return 1
        fi
        local val
        val=$((pct * max_n / 100))
        local write_rc=0
        _write_sysfs_value "$KBD_BACKLIGHT_DIR/brightness" "$val" || write_rc=$?
        if [ "$write_rc" -ne 0 ]; then
            echo "RESULT: failed action=kblight detail=sysfs-write-failed pct=${pct}" >&2
            return 1
        fi
        # Read the resulting brightness back and require an exact
        # match with the requested value (decimal-normalized).
        local got="" got_rc=0 got_n=-1 got_display="<invalid>"
        got="$(_trimmed_file_value "$KBD_BACKLIGHT_DIR/brightness")" || got_rc=$?
        if [ "$got_rc" -eq 0 ] && [[ "$got" =~ ^[0-9]{1,15}$ ]]; then
            got_n=$((10#$got))
            got_display="$got"
        fi
        if [ "$got_n" -ne "$val" ]; then
            echo "RESULT: failed action=kblight detail=sysfs-readback-mismatch pct=${pct} val=${val} got=${got_display}" >&2
            return 1
        fi
        log_success "Keyboard backlight set to $pct% ($val/$max_n)."
        return 0
    fi
    if ! _resolve_ectool; then
        echo "RESULT: unsupported action=kblight detail=no-sysfs-no-ectool pct=${pct}" >&2
        return 2
    fi
    local rc=0
    run_ec pwmsetkblight "$pct" > /dev/null 2>&1 || rc=$?
    if [ "$rc" -ne 0 ]; then
        echo "RESULT: failed action=kblight detail=ectool-failed rc=${rc} pct=${pct}" >&2
        return 1
    fi
    log_success "Keyboard backlight set to $pct% via ectool accepted (hardware state unverified)."
    return 0
}

case "${1:-status}" in
    status)
        show_status
        ;;
    battery-limit)
        set_battery_limit "${2:-90}"
        ;;
    battery-eval)
        eval_battery_limit "${2:-90}"
        ;;
    battery-daemon)
        daemon_battery_limit "${2:-90}"
        ;;
    battery-full)
        set_battery_full
        ;;
    battery-idle)
        set_battery_idle
        ;;
    fan-silent)
        set_fan_silent
        ;;
    fan-auto)
        set_fan_auto
        ;;
    fan-speed)
        set_fan_speed "${2:-3000}"
        ;;
    kblight)
        set_kblight "${2:-50}"
        ;;
    help | --help | -h)
        show_help
        ;;
    *)
        log_error "Unknown command: $(_result_disp "$1")"
        show_help
        exit 1
        ;;
esac
