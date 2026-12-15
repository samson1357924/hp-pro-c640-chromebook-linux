#!/usr/bin/env bash
# SPDX-License-Identifier: MIT
# scripts/backup-restore.sh - Backup Inspector & Rollback Utility
set -e

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
ROOT_DIR="$(cd "$SCRIPT_DIR/.." && pwd)"

# shellcheck source=lib/logger.sh
source "$ROOT_DIR/lib/logger.sh"
# shellcheck source=lib/backup.sh
source "$ROOT_DIR/lib/backup.sh"

show_help() {
    echo "Usage: $0 [OPTIONS]"
    echo ""
    echo "Options:"
    echo "  --list, -l          List all manifest records and backups (default; takes no extra arguments)"
    echo "  --rollback [COMP] [--dry-run]   Rollback a specific component (audio, ec, fingerprint, keyboard, power, all)"
    echo "  --dry-run, -n       With --rollback: preview only, making no changes (equivalent to DRY_RUN=1 in the environment)"
    echo "  --help, -h          Show this help message"
    echo ""
    echo "Notes:"
    echo "  The ec and keyboard components are routed through the staged uninstall flows in ec/install-ec.sh (--uninstall) and keyboard/install-keyboard.sh (--uninstall), never the generic rollback; 'all' runs both staged flows first (in that order) and aborts without any generic rollback if either fails, then the generic pass excludes ec and keyboard records."
}

list_backups() {
    log_section "HP Pro c640 Linux Enablement Manifest & Backup Records"

    if [ -f "$MANIFEST_FILE" ]; then
        log_info "Manifest file: $MANIFEST_FILE"
        if command -v python3 > /dev/null 2>&1; then
            if ! python3 -c '
import json, sys
manifest_path = sys.argv[1]
try:
    with open(manifest_path, "r") as f:
        data = json.load(f)
    if not isinstance(data, dict):
        raise ValueError("top level is not an object")
    records = data.get("records", [])
    if not isinstance(records, list):
        raise ValueError("records is not a list")
    for rec in records:
        if not isinstance(rec, dict):
            raise ValueError("records entry is not an object")
except Exception as e:
    print("MANIFEST_INVALID: %s: %s" % (manifest_path, e), file=sys.stderr)
    sys.exit(2)
print("Total installed entries: %d" % len(records))
for i, rec in enumerate(records, 1):
    print("  [%d] Component: %s | Target: %s | Installed: %s" % (i, rec.get("component"), rec.get("target"), rec.get("installed_at")))
' "$MANIFEST_FILE"; then
                log_error "Manifest invalid; refusing to list partial records: $MANIFEST_FILE"
                return 1
            fi
        else
            cat "$MANIFEST_FILE"
        fi
    else
        log_info "No install manifest found at $MANIFEST_FILE."
    fi

    if [ -d "$BACKUP_BASE_DIR" ]; then
        log_info "Backup storage: $BACKUP_BASE_DIR"
        ls -la "$BACKUP_BASE_DIR"
    else
        log_info "No backup directory found at $BACKUP_BASE_DIR."
    fi
}

case "${1:-list}" in
    --list | -l | list)
        if [ "$#" -gt 1 ]; then
            log_error "Unknown extra argument for --list: $2 (the --list command takes no arguments)"
            exit 1
        fi
        list_backups
        ;;
    --rollback | -r | rollback)
        shift
        comp=""
        comp_seen=0
        while [ "$#" -gt 0 ]; do
            case "$1" in
                --dry-run | -n)
                    DRY_RUN=1
                    export DRY_RUN
                    ;;
                -*)
                    log_error "Unknown --rollback option: $1 (valid: [COMP] [--dry-run|-n], COMP one of: audio, ec, fingerprint, keyboard, power, all)"
                    exit 1
                    ;;
                *)
                    if [ -z "$1" ]; then
                        log_error "Empty component argument for --rollback (valid components: audio, ec, fingerprint, keyboard, power, all)"
                        exit 1
                    fi
                    if [ "$comp_seen" -eq 1 ]; then
                        log_error "Unexpected extra --rollback argument: $1 (component already given as $comp; valid: [COMP] [--dry-run|-n], COMP one of: audio, ec, fingerprint, keyboard, power, all)"
                        exit 1
                    fi
                    comp_seen=1
                    comp="$1"
                    ;;
            esac
            shift
        done
        comp="${comp:-all}"
        case "$comp" in
            audio | ec | fingerprint | keyboard | power | all) ;;
            *)
                log_error "Unknown component for --rollback: $comp (valid components: audio, ec, fingerprint, keyboard, power, all)"
                exit 1
                ;;
        esac
        # R73-03B: the generic rollback must never consume ec records
        # directly (it would stop/start the battery daemon around the
        # file rollback, skip the verified hardware reset, and destroy
        # the staged-uninstall retry evidence). Route ec (explicitly,
        # or as part of "all") through the staged uninstall FIRST: no
        # manifest lock is held at this point (rollback_component is
        # the only lock entry below and it has not run yet), so the
        # subprocess takes its own run_manifest_operation lock.
        if [ "$comp" = "ec" ] || [ "$comp" = "all" ]; then
            if [ ! -f "$ROOT_DIR/ec/install-ec.sh" ]; then
                log_error "EC staged uninstaller not found at $ROOT_DIR/ec/install-ec.sh; refusing generic rollback for ec records. Restore ec/install-ec.sh from this checkout, then retry: bash $ROOT_DIR/ec/install-ec.sh --uninstall"
                exit 1
            fi
            ec_rc=0
            if [ "${DRY_RUN:-0}" = "1" ]; then
                bash "$ROOT_DIR/ec/install-ec.sh" --uninstall --dry-run || ec_rc=$?
            else
                bash "$ROOT_DIR/ec/install-ec.sh" --uninstall || ec_rc=$?
            fi
            if [ "$ec_rc" -ne 0 ]; then
                log_error "EC staged uninstall failed (rc=$ec_rc); refusing generic rollback for ec records. Fix/retry: bash $ROOT_DIR/ec/install-ec.sh --uninstall"
                exit 1
            fi
            if [ "$comp" = "ec" ]; then
                exit 0
            fi
        fi
        # Same staged routing for keyboard (R73-04): the generic
        # rollback would consume the backlight file/service records
        # before the cleanup marker exists and restore services
        # before files, bypassing the staged cleanup/restore
        # lifecycle. Route keyboard (explicitly, or as part of
        # "all" after the EC flow) through the staged uninstall;
        # no manifest lock is held yet (rollback_component below is
        # the only lock entry), so the subprocess takes its own
        # run_manifest_operation lock. A keyboard subprocess with
        # no keyboard records is a stage-0 no-op rc 0.
        if [ "$comp" = "keyboard" ] || [ "$comp" = "all" ]; then
            if [ ! -f "$ROOT_DIR/keyboard/install-keyboard.sh" ]; then
                log_error "Keyboard staged uninstaller not found at $ROOT_DIR/keyboard/install-keyboard.sh; refusing generic rollback for keyboard records. Restore keyboard/install-keyboard.sh from this checkout, then retry: bash $ROOT_DIR/keyboard/install-keyboard.sh --uninstall"
                exit 1
            fi
            keyboard_rc=0
            if [ "${DRY_RUN:-0}" = "1" ]; then
                bash "$ROOT_DIR/keyboard/install-keyboard.sh" --uninstall --dry-run || keyboard_rc=$?
            else
                bash "$ROOT_DIR/keyboard/install-keyboard.sh" --uninstall || keyboard_rc=$?
            fi
            if [ "$keyboard_rc" -ne 0 ]; then
                log_error "Keyboard staged uninstall failed (rc=$keyboard_rc); refusing generic rollback for keyboard records. Fix/retry: bash $ROOT_DIR/keyboard/install-keyboard.sh --uninstall"
                exit 1
            fi
            if [ "$comp" = "keyboard" ]; then
                exit 0
            fi
        fi
        # Generic pass (only reached for non-staged components, or
        # for "all" after BOTH staged flows succeeded): exclude
        # ec+keyboard explicitly. The generic pass re-reads the
        # manifest under its own lock, so a cooperating install
        # between a staged subprocess and this pass cannot have a
        # new ec/keyboard lifecycle consumed here — those records
        # are retained verbatim by the skip-components channel. In
        # DRY_RUN this exclusion is a no-op in preview (the dry
        # return happens pre-lock); it is kept for symmetry.
        if [ "$comp" = "all" ]; then
            rollback_component "$comp" "" "ec,keyboard"
        else
            rollback_component "$comp"
        fi
        ;;
    --help | -h)
        show_help
        ;;
    *)
        log_error "Unknown option: $1"
        show_help
        exit 1
        ;;
esac
