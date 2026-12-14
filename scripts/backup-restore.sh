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
    echo "  --list, -l          List all manifest records and backups (default)"
    echo "  --rollback [COMP]   Rollback a specific component (audio, ec, fingerprint, keyboard, all)"
    echo "  --help, -h          Show this help message"
    echo ""
    echo "Notes:"
    echo "  The ec component is routed through the staged uninstall flow in ec/install-ec.sh (--uninstall), never the generic rollback; 'all' runs that flow first and aborts without any generic rollback if it fails."
}

list_backups() {
    log_section "HP Pro c640 Linux Enablement Manifest & Backup Records"

    if [ -f "$MANIFEST_FILE" ]; then
        log_info "Manifest file: $MANIFEST_FILE"
        if command -v python3 > /dev/null 2>&1; then
            python3 -c '
import json, sys
manifest_path = sys.argv[1]
with open(manifest_path, "r") as f:
    data = json.load(f)
records = data.get("records", [])
print("Total installed entries: %d" % len(records))
for i, rec in enumerate(records, 1):
    print("  [%d] Component: %s | Target: %s | Installed: %s" % (i, rec.get("component"), rec.get("target"), rec.get("installed_at")))
' "$MANIFEST_FILE"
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
        list_backups
        ;;
    --rollback | -r | rollback)
        shift
        comp="${1:-all}"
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
        rollback_component "$comp"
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
