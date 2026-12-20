#!/usr/bin/env bash
# SPDX-License-Identifier: MIT
# HP Pro c640 Chromebook (Google Dratini) Linux Master Setup Script
set -e

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
ROOT_DIR="$SCRIPT_DIR"

# shellcheck source=lib/logger.sh
source "$SCRIPT_DIR/lib/logger.sh"
# shellcheck source=lib/distro.sh
source "$SCRIPT_DIR/lib/distro.sh"
# shellcheck source=lib/backup.sh
source "$ROOT_DIR/lib/backup.sh"
# shellcheck source=lib/syscheck.sh
source "$SCRIPT_DIR/lib/syscheck.sh"

show_banner() {
    echo -e "${CLR_CYAN}${CLR_BOLD}"
    echo "==========================================================="
    echo "   HP Pro c640 Chromebook (Google Dratini) Linux Setup     "
    echo "   Complete Hardware Enablement & Out-of-the-Box Solution  "
    echo "==========================================================="
    echo -e "${CLR_RESET}"
}

show_menu() {
    show_banner
    echo "Detected Environment:"
    echo "  - OS:      $DISTRO_NAME ($DISTRO_FAMILY)"
    echo "  - Kernel:  $(uname -r)"
    echo "  - User:    $(get_real_user)"
    echo ""
    echo "Select action to perform:"
    echo "  [1] Complete Setup (Keyboard + Audio + Fingerprint + Power S0ix)"
    echo "  [2] Audio UCM Profiles Only (sofrt5682 + PipeWire)"
    echo "  [3] Fingerprint Driver Only (crfpmoc + fprintd + PAM)"
    echo "  [4] Keyboard Top-Row Mapping + Backlight Sync (systemd-hwdb + ScreenBlank)"
    echo "  [5] Power Management & S0ix Modern Standby Tuning"
    echo "  [6] ChromeOS EC Control (Battery 90% limit & Fan tuning)"
    echo "  [7] Full Hardware & Diagnostics Check"
    echo "  [8] Generate Diagnostic Bundle (c640-diagnostic-*.tar.gz)"
    echo "  [9] Uninstall / Rollback All Components"
    echo "  [0] Exit"
    echo ""
}

show_help() {
    show_banner
    echo "Usage: $0 [OPTIONS]"
    echo ""
    echo "Options:"
    echo "  --all, -a            Run complete setup (Keyboard + Audio + Fingerprint + Power + Check); continues through components and exits nonzero if any failed"
    echo "  --audio, -u          Install ALSA UCM2 audio profiles"
    echo "  --fingerprint, -f    Install crfpmoc libfprint driver (Hybrid: prebuilt package with source fallback only when a prebuilt package is safely unavailable)"
    echo "  --source, --build    Force building fingerprint driver from source (Plan A)"
    echo "  --clean-local-libfprint  With --fingerprint/--all/--source: back up and remove conflicting /usr/local libfprint artifacts before a source fingerprint install (explicit opt-in, #56)"
    echo "  --keyboard, -k       Install Chromebook top-row mapping + kbd backlight sync (ScreenBlank)"
    echo "  --with-keyd          With --keyboard/--all, also install keyd dual-role (Search tap=CapsLock hold=Super)"
    echo "  --backspace-delete=<search|alt>  With --keyboard/--all --with-keyd, Backspace-as-Delete chord (default: search)"
    echo "                                   search = Search+Backspace -> Delete; alt = LeftAlt+Backspace -> Delete (replaces LeftAlt+Backspace word-delete; RightAlt/AltGr unchanged)"
    echo "  --power, -p          Install power management & S0ix modern standby tuning"
    echo "  --ec                 Install ChromeOS EC control utility (c640-ec-control)"
    echo "  --check, -c          Run full hardware diagnostic check"
    echo "  --sysreport          Generate best-effort pattern-redacted diagnostic archive (not guaranteed anonymization; fail-closed: non-zero exit, no archive on definite failure, unverifiable post-rename outcome reported as unverified and may leave archive; review before sharing)"
    echo "  --uninstall          Uninstall all installed components and restore configs"
    echo "  --dry-run, -n        Preview actions without changing managed files. The run log is still written."
    echo "  --help, -h           Show this help message"
    echo ""
}

# Warn and reset --backspace-delete when it cannot apply to the resolved
# mode. Follows the --with-keyd precedent below: setup.sh never forwards a
# flag the keyboard installer would reject (it fails closed without
# --with-keyd), so inapplicable explicit values are dropped here with a warn.
validate_backspace_delete_applicability() {
    if [ "${BACKSPACE_DELETE_EXPLICIT:-0}" != "1" ]; then
        return 0
    fi
    if [ -n "${MODE:-}" ] && [ "$MODE" != "keyboard" ] && [ "$MODE" != "all" ]; then
        log_warn "--backspace-delete only applies with --keyboard or --all; ignoring for mode '$MODE'"
        BACKSPACE_DELETE_EXPLICIT=0
    elif [ "${WITH_KEYD:-0}" != "1" ] && { [ "${MODE:-}" = "keyboard" ] || [ "${MODE:-}" = "all" ]; }; then
        log_warn "--backspace-delete=$BACKSPACE_DELETE_MODE is ignored without --with-keyd (requires --keyboard/--all --with-keyd)"
        BACKSPACE_DELETE_EXPLICIT=0
    fi
}

# Warn and reset --clean-local-libfprint when fingerprint install does not
# run in the resolved mode (same precedent as --with-keyd below).
validate_clean_local_libfprint_applicability() {
    if [ "${CLEAN_LOCAL_LIBFPRINT:-0}" != "1" ]; then
        return 0
    fi
    if [ -n "${MODE:-}" ] && [ "$MODE" != "fingerprint" ] && [ "$MODE" != "all" ]; then
        log_warn "--clean-local-libfprint only applies with --fingerprint, --all, or --source; ignoring for mode '$MODE'"
        CLEAN_LOCAL_LIBFPRINT=0
        export CLEAN_LOCAL_LIBFPRINT
    fi
}

make_executable() {
    if [ "${DRY_RUN:-0}" = "1" ]; then
        log_dryrun "chmod +x $*"
        return 0
    fi
    chmod +x "$@"
}

run_keyboard() {
    make_executable "$SCRIPT_DIR/keyboard/install-keyboard.sh" || return $?
    if [ "${WITH_KEYD:-0}" = "1" ]; then
        # Forward --backspace-delete only when explicitly given, so the
        # default command line stays byte-identical to earlier releases.
        if [ "${BACKSPACE_DELETE_EXPLICIT:-0}" = "1" ]; then
            "$SCRIPT_DIR/keyboard/install-keyboard.sh" --install --with-keyd --backspace-delete="$BACKSPACE_DELETE_MODE"
        else
            "$SCRIPT_DIR/keyboard/install-keyboard.sh" --install --with-keyd
        fi
    else
        "$SCRIPT_DIR/keyboard/install-keyboard.sh" --install
    fi
}

run_fingerprint() {
    make_executable "$SCRIPT_DIR/fingerprint/install-fingerprint.sh" || return $?
    local -a fp_args=()
    if [ "${FP_FORCE_SOURCE:-0}" = "1" ]; then
        fp_args+=(--source)
    else
        fp_args+=(--install)
    fi
    # Forward the #56 opt-in only when explicitly given, mirroring the
    # --backspace-delete forwarding in run_keyboard().
    if [ "${CLEAN_LOCAL_LIBFPRINT:-0}" = "1" ]; then
        fp_args+=(--clean-local-libfprint)
    fi
    "$SCRIPT_DIR/fingerprint/install-fingerprint.sh" "${fp_args[@]}"
}

run_audio() {
    make_executable "$SCRIPT_DIR/audio/install-audio.sh" || return $?
    "$SCRIPT_DIR/audio/install-audio.sh" --install
}

run_power() {
    make_executable "$SCRIPT_DIR/power/install-power.sh" || return $?
    "$SCRIPT_DIR/power/install-power.sh" --install
}

run_ec() {
    make_executable "$SCRIPT_DIR/ec/install-ec.sh" || return $?
    "$SCRIPT_DIR/ec/install-ec.sh" --install
}

run_check() {
    make_executable "$SCRIPT_DIR/scripts/detect-hardware.sh" || return $?
    "$SCRIPT_DIR/scripts/detect-hardware.sh"
}

run_sysreport() {
    if [ "${DRY_RUN:-0}" = "1" ]; then
        if [ ! -f "$SCRIPT_DIR/scripts/sysreport.sh" ] || [ ! -r "$SCRIPT_DIR/scripts/sysreport.sh" ]; then
            log_error "Cannot preview diagnostic archive: scripts/sysreport.sh is missing or unreadable."
            return 1
        fi
        log_dryrun "Would generate a diagnostic archive; no report was created."
        return 0
    fi
    make_executable "$SCRIPT_DIR/scripts/sysreport.sh" || return $?
    "$SCRIPT_DIR/scripts/sysreport.sh"
}

run_uninstall() {
    if [ "${DRY_RUN:-0}" = "1" ]; then
        log_section "Previewing Uninstall of All HP Pro c640 Linux Enablement Components"
    else
        log_section "Uninstalling All HP Pro c640 Linux Enablement Components"
    fi
    local failed=0
    local component script
    for component in keyboard audio fingerprint power ec; do
        script="$SCRIPT_DIR/$component/install-$component.sh"
        if [ "${DRY_RUN:-0}" = "1" ]; then
            # All component installers use Bash. Preview without changing mode.
            bash "$script" --uninstall || failed=1
            continue
        fi
        if ! make_executable "$script"; then
            log_error "Failed to prepare $component uninstall script; skipping it."
            failed=1
            continue
        fi
        "$script" --uninstall || failed=1
    done

    if [ "$failed" -ne 0 ]; then
        if [ "${DRY_RUN:-0}" = "1" ]; then
            log_error "One or more uninstall previews failed; no uninstall was attempted."
        else
            log_error "One or more components failed to uninstall; check the log above."
        fi
        return 1
    fi
    if [ "${DRY_RUN:-0}" = "1" ]; then
        log_dryrun "Uninstall preview complete; no components were uninstalled."
    else
        log_success "All components uninstalled."
    fi
}

# Parse CLI flags
MODE=""
WITH_KEYD=0
CLEAN_LOCAL_LIBFPRINT=0
FP_FORCE_SOURCE=0
BACKSPACE_DELETE_MODE="search"
BACKSPACE_DELETE_EXPLICIT=0
while [ $# -gt 0 ]; do
    case "$1" in
        --all | -a | 1)
            MODE="all"
            shift
            ;;
        --audio | --audio-install | -u | 2)
            MODE="audio"
            shift
            ;;
        --fingerprint | -f | --fp | 3)
            MODE="fingerprint"
            shift
            ;;
        --source | --build | --build-from-source)
            MODE="fingerprint"
            export FP_FORCE_SOURCE=1
            shift
            ;;
        --clean-local-libfprint)
            CLEAN_LOCAL_LIBFPRINT=1
            export CLEAN_LOCAL_LIBFPRINT
            shift
            ;;
        --keyboard | -k | --kbd | 4)
            MODE="keyboard"
            shift
            ;;
        --with-keyd | --keyd | --enable-keyd)
            WITH_KEYD=1
            export WITH_KEYD
            shift
            ;;
        --backspace-delete)
            log_error "--backspace-delete requires a value: --backspace-delete=<search|alt>"
            show_help
            exit 1
            ;;
        --backspace-delete=*)
            new_backspace_delete_mode="${1#--backspace-delete=}"
            case "$new_backspace_delete_mode" in
                search | alt) ;;
                *)
                    log_error "Invalid --backspace-delete value '$new_backspace_delete_mode' (expected search or alt)"
                    show_help
                    exit 1
                    ;;
            esac
            if [ "${BACKSPACE_DELETE_EXPLICIT:-0}" = "1" ] && [ "$new_backspace_delete_mode" != "$BACKSPACE_DELETE_MODE" ]; then
                log_error "conflicting --backspace-delete values ($BACKSPACE_DELETE_MODE then $new_backspace_delete_mode); refusing to guess which variant to deploy"
                show_help
                exit 1
            fi
            BACKSPACE_DELETE_MODE="$new_backspace_delete_mode"
            BACKSPACE_DELETE_EXPLICIT=1
            shift
            ;;
        --power | -p | 5)
            MODE="power"
            shift
            ;;
        --ec | 6)
            MODE="ec"
            shift
            ;;
        --check | -c | --status | 7)
            MODE="check"
            shift
            ;;
        --sysreport | 8)
            MODE="sysreport"
            shift
            ;;
        --uninstall | --rollback | 9)
            MODE="uninstall"
            shift
            ;;
        --dry-run | -n)
            export DRY_RUN=1
            shift
            ;;
        --help | -h)
            show_help
            exit 0
            ;;
        *)
            log_error "Unknown option: $1"
            show_help
            exit 1
            ;;
    esac
done

if [ "${WITH_KEYD:-0}" = "1" ] && [ -n "$MODE" ] && [ "$MODE" != "keyboard" ] && [ "$MODE" != "all" ]; then
    log_warn "--with-keyd only applies with --keyboard or --all; ignoring for mode '$MODE'"
    WITH_KEYD=0
    export WITH_KEYD
fi
validate_backspace_delete_applicability
validate_clean_local_libfprint_applicability

if [ -z "$MODE" ]; then
    show_menu
    read -rp "Enter choice [0-9] (default: 1): " choice
    choice="${choice:-1}"
    case "$choice" in
        1) MODE="all" ;;
        2) MODE="audio" ;;
        3) MODE="fingerprint" ;;
        4) MODE="keyboard" ;;
        5) MODE="power" ;;
        6) MODE="ec" ;;
        7) MODE="check" ;;
        8) MODE="sysreport" ;;
        9) MODE="uninstall" ;;
        0)
            echo "Exiting."
            exit 0
            ;;
        *)
            log_error "Invalid choice: $choice"
            exit 1
            ;;
    esac
    if [ "${WITH_KEYD:-0}" = "1" ] && [ "$MODE" != "keyboard" ] && [ "$MODE" != "all" ]; then
        log_warn "--with-keyd only applies with --keyboard or --all; ignoring for mode '$MODE'"
        WITH_KEYD=0
        export WITH_KEYD
    fi
    validate_backspace_delete_applicability
    validate_clean_local_libfprint_applicability
fi

case "$MODE" in
    all)
        log_section "Starting Complete HP Pro c640 Linux Enablement"
        # Aggregate failures like run_uninstall instead of aborting at the
        # first failure under set -e: the components are independent, and
        # audio now has honest rc1 paths (restart/verify/probe) that must
        # not abort fingerprint/power/diagnostics. Note: the `||` context
        # suppresses errexit inside the run_* wrappers (e.g. make_executable
        # chmod), but the component installers are child processes with
        # their own set -e, so rc capture remains correct (same pattern as
        # run_uninstall).
        failed=0
        run_keyboard || failed=1
        run_audio || failed=1
        run_fingerprint || failed=1
        run_power || failed=1
        run_check || failed=1
        if [ "$failed" -ne 0 ]; then
            log_error "Complete setup finished WITH FAILURES (see FAIL lines above); re-run the failed components individually, e.g.: ./setup.sh --keyboard / --audio / --fingerprint / --power"
            exit 1
        fi
        if [ "${DRY_RUN:-0}" = "1" ]; then
            log_dryrun "Dry-run preview complete; no setup was performed"
        else
            log_success "All setup commands completed. Check any fingerprint activation warnings before enrolling."
        fi
        ;;
    keyboard)
        run_keyboard
        ;;
    audio)
        run_audio
        ;;
    fingerprint)
        run_fingerprint
        ;;
    power)
        run_power
        ;;
    ec)
        run_ec
        ;;
    check)
        run_check
        ;;
    sysreport)
        run_sysreport
        ;;
    uninstall)
        run_uninstall
        ;;
esac
