#!/usr/bin/env bash
# SPDX-License-Identifier: MIT
# scripts/c640-ec-control.sh - ChromeOS EC Control Utility for HP Pro c640 (Dratini)
set -e

# Reset-command result contract (battery-full/battery-idle/fan-auto and,
# symmetrically, fan-silent/fan-speed/kblight):
#   rc 0 DONE        provably reached: every applicable interface succeeded
#                    (sysfs charge_behaviour read-back == want, incl. the
#                    already-set case; ectool rc 0 when ectool is present.
#                    Fan has no EC read-back, so rc 0 means ectool accepted.
#                    Kblight: sysfs write succeeded, or ectool rc 0 when
#                    no sysfs node exists.)
#   rc 1 FAIL        an applicable interface existed but failed; a
#                    "RESULT: failed action=<name> detail=..." line is
#                    printed to stderr and no success line is printed.
#                    (Usage errors also exit 1 — documented overlap.)
#   rc 2 UNSUPPORTED no applicable interface (battery: no sysfs
#                    charge_behaviour and no ectool; fan: no ectool;
#                    kblight: no sysfs node and no ectool); a
#                    "RESULT: unsupported action=<name> ..." line is
#                    printed to stderr and no success line is printed.
# Test seams (production defaults unchanged): C640_EC_BAT0_DIR overrides
# the BAT0 sysfs dir; C640_EC_KBD_BACKLIGHT_DIR overrides the keyboard
# backlight sysfs dir; C640_EC_ECTOOL_LOCAL_BIN overrides the absolute
# /usr/local/bin/ectool fallback path consulted by check_ectool.
BAT0_DIR="${C640_EC_BAT0_DIR:-/sys/class/power_supply/BAT0}"
KBD_BACKLIGHT_DIR="${C640_EC_KBD_BACKLIGHT_DIR:-/sys/class/leds/chromeos::kbd_backlight}"
ECTOOL_LOCAL_BIN="${C640_EC_ECTOOL_LOCAL_BIN:-/usr/local/bin/ectool}"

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
    echo "  battery-limit [PCT]  Set and evaluate battery charge limit (default: 90, range: 20-95)"
    echo "  battery-eval [PCT]   One-shot evaluation of charge limit (used by sleep hooks)"
    echo "  battery-daemon [PCT] Run charge limit protection daemon loop (used by systemd)"
    echo "  battery-full         Restore 100% full charging mode"
    echo "  battery-idle         Bypass battery and run strictly on AC power"
    echo "  fan-silent           Set fan to zero-RPM silent mode for quiet typing"
    echo "  fan-auto             Restore automatic EC thermal fan control"
    echo "  fan-speed [RPM]      Set target fan speed in RPM (e.g. 3000)"
    echo "  kblight [PCT]        Set keyboard backlight brightness percentage (0-100)"
    echo "  help                 Show this help message"
}

check_ectool() {
    if ! command -v ectool > /dev/null 2>&1; then
        if [ -x "$ECTOOL_LOCAL_BIN" ]; then
            ECTOOL_BIN="$ECTOOL_LOCAL_BIN"
        elif [ "$LIB_DIR" = "$ROOT_DIR/lib" ] && [ -x "$ROOT_DIR/ec/bin/ectool" ]; then
            ECTOOL_BIN="$ROOT_DIR/ec/bin/ectool"
        else
            log_warn "ectool binary not found in PATH."
            log_info "Basic sysfs readings will be used. To enable direct EC controls, run: ./ec/install-ec.sh"
            ECTOOL_BIN=""
            return 1
        fi
    else
        ECTOOL_BIN="ectool"
    fi
    return 0
}

# Run ectool without sudo if /dev/cros_ec is writable via uaccess/plugdev
run_ec() {
    if [ -w "/dev/cros_ec" ]; then
        "$ECTOOL_BIN" "$@"
    else
        sudo "$ECTOOL_BIN" "$@"
    fi
}

show_status() {
    log_section "HP Pro c640 ChromeOS EC Health Dashboard"
    check_dmi_board || true

    log_info "=== Battery Status (/sys/class/power_supply/BAT0) ==="
    if [ -d "/sys/class/power_supply/BAT0" ]; then
        local status capacity health energy_full energy_design behaviour
        status=$(cat /sys/class/power_supply/BAT0/status 2> /dev/null || echo "Unknown")
        capacity=$(cat /sys/class/power_supply/BAT0/capacity 2> /dev/null || echo "Unknown")
        energy_full=$(cat /sys/class/power_supply/BAT0/energy_full 2> /dev/null || echo "0")
        energy_design=$(cat /sys/class/power_supply/BAT0/energy_full_design 2> /dev/null || echo "0")
        behaviour=$(cat /sys/class/power_supply/BAT0/charge_behaviour 2> /dev/null || echo "N/A")

        echo "  - Charge Status: $status ($capacity%)"
        echo "  - Charge Behaviour: $behaviour"
        [[ "$energy_design" =~ ^[0-9]+$ ]] || energy_design=0
        [[ "$energy_full" =~ ^[0-9]+$ ]] || energy_full=0
        if [ "$energy_design" -gt 0 ]; then
            health=$((energy_full * 100 / energy_design))
            echo "  - Battery Health: $health% ($((energy_full / 1000)) mWh / $((energy_design / 1000)) mWh design)"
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
        kbd_curr=$(cat "$KBD_BACKLIGHT_DIR/brightness" 2> /dev/null || echo "0")
        kbd_max=$(cat "$KBD_BACKLIGHT_DIR/max_brightness" 2> /dev/null || echo "100")
        echo "  - Keyboard Backlight: $kbd_curr / $kbd_max"
    fi
}

# Print the active (bracketed, else first-field) charge_behaviour token
# from a raw charge_behaviour value; empty when unparseable.
_charge_behaviour_active() {
    local cur="$1" active
    active=$(printf '%s\n' "$cur" | sed -n 's/.*\[\(.*\)\].*/\1/p')
    if [ -z "$active" ]; then
        active=$(printf '%s\n' "$cur" | awk '{print $1}')
    fi
    printf '%s' "$active"
}

# Drive sysfs charge_behaviour to "$1" and PROVE it by read-back.
# rc 0 = verified (already set, or written and re-read == want);
# rc 1 = applicable but failed (write error or read-back mismatch);
# rc 2 = unsupported (no charge_behaviour file under BAT0_DIR).
set_sysfs_charge_behaviour() {
    local want="$1"
    local bat="$BAT0_DIR"
    if [ ! -f "$bat/charge_behaviour" ]; then
        return 2
    fi
    local cur active
    cur=$(cat "$bat/charge_behaviour" 2> /dev/null || echo "")
    active="$(_charge_behaviour_active "$cur")"
    if [ "$active" = "$want" ]; then
        return 0
    fi
    local write_ok=1
    if [ -w "$bat/charge_behaviour" ]; then
        echo "$want" > "$bat/charge_behaviour" 2> /dev/null || write_ok=0
    else
        echo "$want" | sudo tee "$bat/charge_behaviour" > /dev/null 2>&1 || write_ok=0
    fi
    if [ "$write_ok" -eq 0 ]; then
        return 1
    fi
    cur=$(cat "$bat/charge_behaviour" 2> /dev/null || echo "")
    active="$(_charge_behaviour_active "$cur")"
    if [ "$active" = "$want" ]; then
        return 0
    fi
    return 1
}

# Aggregate one battery mode across both interfaces (sysfs + ectool) for
# action "$3": DONE (rc 0) iff at least one interface is applicable and
# none failed; any applicable failure is FAIL (rc 1, conservative
# dual-track: sysfs-ok + ectool-fail still fails); no applicable
# interface is UNSUPPORTED (rc 2). Prints the RESULT line on rc 1/2.
_apply_battery_mode() {
    local want="$1" ec_arg="$2" action="$3"
    local applicable=0 failed=0 sysfs_rc=0 ectool_rc=0 detail=""
    set_sysfs_charge_behaviour "$want" || sysfs_rc=$?
    case "$sysfs_rc" in
        0) applicable=1 ;;
        2) ;;
        *)
            applicable=1
            failed=1
            detail="sysfs-failed"
            ;;
    esac
    if check_ectool 2> /dev/null; then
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
    if [ "$failed" -eq 1 ]; then
        echo "RESULT: failed action=${action} detail=${detail} (want=${want} ectool=${ec_arg})" >&2
        return 1
    fi
    if [ "$applicable" -eq 0 ]; then
        echo "RESULT: unsupported action=${action} detail=no-sysfs-no-ectool (want=${want} ectool=${ec_arg})" >&2
        return 2
    fi
    return 0
}

eval_battery_limit() {
    local pct="${1:-90}"
    if ! [[ "$pct" =~ ^[0-9]+$ ]] || [ "$pct" -lt 20 ] || [ "$pct" -gt 95 ]; then
        log_error "Battery limit must be an integer between 20 and 95 (got: $pct)."
        exit 1
    fi

    local online="0"
    for ac_path in /sys/class/power_supply/AC /sys/class/power_supply/ADP1 /sys/class/power_supply/ACAD; do
        if [ -f "$ac_path/online" ]; then
            online=$(cat "$ac_path/online" 2> /dev/null || echo "0")
            break
        fi
    done

    local cap
    cap=$(cat "$BAT0_DIR/capacity" 2> /dev/null || echo "0")
    [[ "$cap" =~ ^[0-9]+$ ]] || cap=0
    [[ "$online" =~ ^[0-9]+$ ]] || online=0

    # Pick the mode, then apply it on both interfaces. Returns the
    # tristate (0 applied+verified / 1 an applicable interface failed /
    # 2 no applicable interface); tolerant callers (daemon loop, sleep
    # hook) wrap this with || true and ignore it, one-shot callers
    # (set_battery_limit) propagate it.
    local want ec_arg
    if [ "$online" = "1" ] && [ "$cap" -ge "$pct" ]; then
        # Target reached/exceeded: switch to AC bypass (stop charging)
        want="inhibit-charge"
        ec_arg="idle"
    else
        # Below target, or unplugged: charge normally / reset to auto.
        want="auto"
        ec_arg="normal"
    fi
    local applicable=0 failed=0 sysfs_rc=0 ectool_rc=0
    set_sysfs_charge_behaviour "$want" || sysfs_rc=$?
    case "$sysfs_rc" in
        0) applicable=1 ;;
        2) ;;
        *)
            applicable=1
            failed=1
            ;;
    esac
    if check_ectool 2> /dev/null; then
        applicable=1
        run_ec chargecontrol "$ec_arg" > /dev/null 2>&1 || ectool_rc=$?
        [ "$ectool_rc" -eq 0 ] || failed=1
    fi
    if [ "$failed" -eq 1 ]; then
        return 1
    fi
    if [ "$applicable" -eq 0 ]; then
        return 2
    fi
    return 0
}

daemon_battery_limit() {
    local pct="${1:-90}"
    if ! [[ "$pct" =~ ^[0-9]+$ ]] || [ "$pct" -lt 20 ] || [ "$pct" -gt 95 ]; then
        log_error "Battery limit must be an integer between 20 and 95 (got: $pct)."
        exit 1
    fi

    cleanup_daemon() {
        log_info "Stopping battery daemon; restoring normal charging..."
        # Best-effort on stop: a failed/unsupported reset is reported
        # (RESULT line from set_battery_full) but never changes the
        # daemon's own exit status.
        local stop_rc=0
        set_battery_full || stop_rc=$?
        if [ "$stop_rc" -ne 0 ]; then
            log_warn "battery-full during daemon stop returned rc=${stop_rc} (see RESULT line above); continuing daemon stop."
        fi
        exit 0
    }
    trap cleanup_daemon SIGTERM SIGINT

    log_info "Starting c640 battery protection daemon (Limit: $pct%)..."
    while true; do
        eval_battery_limit "$pct" || true
        sleep 30
    done
}

set_battery_limit() {
    local pct="${1:-90}"
    if ! [[ "$pct" =~ ^[0-9]+$ ]] || [ "$pct" -lt 20 ] || [ "$pct" -gt 95 ]; then
        log_error "Battery limit must be an integer between 20 and 95 (got: $pct)."
        exit 1
    fi

    log_info "Evaluating and applying battery limit ($pct%)..."
    # One-shot: propagate the eval tristate instead of claiming success.
    # (Captured explicitly; a bare call under set -e would also abort,
    # but the RESULT line + exact rc are clearer here.)
    local eval_rc=0
    eval_battery_limit "$pct" || eval_rc=$?
    if [ "$eval_rc" -eq 2 ]; then
        echo "RESULT: unsupported action=battery-limit detail=no-sysfs-no-ectool pct=${pct}" >&2
        return 2
    fi
    if [ "$eval_rc" -ne 0 ]; then
        echo "RESULT: failed action=battery-limit detail=eval-failed pct=${pct}" >&2
        return 1
    fi
    log_success "Battery limit set to $pct%. AC Bypass active when capacity >= $pct%."
    return 0
}

set_battery_full() {
    log_info "Restoring standard 100% full charging mode..."
    local rc=0
    _apply_battery_mode "auto" "normal" "battery-full" || rc=$?
    if [ "$rc" -ne 0 ]; then
        return "$rc"
    fi
    log_success "Battery charge control restored to 100% standard mode."
    return 0
}

set_battery_idle() {
    log_info "Switching to pure AC Bypass mode (battery idle)..."
    local rc=0
    _apply_battery_mode "inhibit-charge" "idle" "battery-idle" || rc=$?
    if [ "$rc" -ne 0 ]; then
        return "$rc"
    fi
    log_success "Battery charging paused; running strictly on AC power."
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
    _apply_fan_mode "fan-silent" \
        "Fan set to 0% duty (Silent Mode, ectool accepted fanduty 0). EC thermal safeguards remain active." \
        fanduty 0
}

set_fan_auto() {
    log_info "Restoring automatic EC thermal fan control..."
    _apply_fan_mode "fan-auto" \
        "Automatic EC fan control restored (ectool accepted autofanctrl)." \
        autofanctrl
}

set_fan_speed() {
    local rpm="${1:-3000}"
    if ! [[ "$rpm" =~ ^[1-9][0-9]*$ ]]; then
        log_error "Fan speed must be a positive integer (got: $rpm)."
        exit 1
    fi
    log_info "Setting fan target speed to $rpm RPM..."
    _apply_fan_mode "fan-speed" \
        "Fan target speed set to $rpm RPM (ectool accepted pwmsetfanrpm ${rpm})." \
        pwmsetfanrpm "$rpm"
}

set_kblight() {
    local pct="${1:-50}"
    if ! [[ "$pct" =~ ^[0-9]+$ ]] || [ "$pct" -lt 0 ] || [ "$pct" -gt 100 ]; then
        log_error "Keyboard backlight must be an integer between 0 and 100 (got: $pct)."
        exit 1
    fi
    if [ -f "$KBD_BACKLIGHT_DIR/brightness" ]; then
        local max
        max=$(cat "$KBD_BACKLIGHT_DIR/max_brightness" 2> /dev/null || echo "100")
        local val
        val=$((pct * max / 100))
        local write_ok=1
        if [ -w "$KBD_BACKLIGHT_DIR/brightness" ]; then
            echo "$val" 2> /dev/null > "$KBD_BACKLIGHT_DIR/brightness" || write_ok=0
        else
            echo "$val" | sudo tee "$KBD_BACKLIGHT_DIR/brightness" > /dev/null 2>&1 || write_ok=0
        fi
        if [ "$write_ok" -eq 0 ]; then
            echo "RESULT: failed action=kblight detail=sysfs-write-failed pct=${pct}" >&2
            return 1
        fi
        log_success "Keyboard backlight set to $pct% ($val/$max)."
        return 0
    fi
    if ! check_ectool 2> /dev/null; then
        echo "RESULT: unsupported action=kblight detail=no-sysfs-no-ectool pct=${pct}" >&2
        return 2
    fi
    local rc=0
    run_ec pwmsetkblight "$pct" > /dev/null 2>&1 || rc=$?
    if [ "$rc" -ne 0 ]; then
        echo "RESULT: failed action=kblight detail=ectool-failed rc=${rc} pct=${pct}" >&2
        return 1
    fi
    log_success "Keyboard backlight set to $pct% via ectool."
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
        log_error "Unknown command: $1"
        show_help
        exit 1
        ;;
esac
