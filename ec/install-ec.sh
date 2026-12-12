#!/usr/bin/env bash
# SPDX-License-Identifier: MIT
# ec/install-ec.sh - ChromeOS EC Tool & Battery Protection Installer for HP Pro c640
set -e

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
ROOT_DIR="$(cd "$SCRIPT_DIR/.." && pwd)"

# shellcheck source=lib/logger.sh
source "$ROOT_DIR/lib/logger.sh"
# shellcheck source=lib/distro.sh
source "$ROOT_DIR/lib/distro.sh"
# shellcheck source=lib/backup.sh
source "$ROOT_DIR/lib/backup.sh"
# shellcheck source=lib/syscheck.sh
source "$ROOT_DIR/lib/syscheck.sh"

show_help() {
    echo "Usage: $0 [OPTIONS]"
    echo ""
    echo "Options:"
    echo "  --install, -i           Install c640-ec-control utility (default)"
    echo "  --enable-battery-limit  Enable automatic 90% battery protection service and sleep hook"
    echo "  --uninstall, -u         Uninstall EC tools and services"
    echo "  --dry-run, -n           Preview steps without execution"
    echo "  --help, -h              Show this help message"
}

_install_ec_tools_body() {
    log_section "Installing ChromeOS EC Utilities for HP Pro c640 ($DISTRO_NAME)"
    check_dmi_board || true

    local bin_dst="/usr/local/bin/c640-ec-control"
    local bin_src="$ROOT_DIR/scripts/c640-ec-control.sh"

    log_step 1 3 "Installing c640-ec-control to $bin_dst..."
    backup_file_manifest_aware "$bin_dst" "ec"
    if [ "${DRY_RUN:-0}" = "1" ]; then
        log_dryrun "Install -D -m 0755 $bin_src -> $bin_dst"
    else
        sudo install -D -m 0755 "$bin_src" "$bin_dst"
        log_success "Installed $bin_dst"
    fi

    # Install runtime libraries required by c640-ec-control (logger + syscheck).
    # Without these the installed binary fails on every boot (missing libs).
    local lib_dst_dir="/usr/local/lib/c640-ec"
    log_step 2 3 "Installing runtime libraries to $lib_dst_dir..."
    local lib_files=("logger.sh" "syscheck.sh")
    for lib in "${lib_files[@]}"; do
        local lib_dst="$lib_dst_dir/$lib"
        backup_file_manifest_aware "$lib_dst" "ec"
        if [ "${DRY_RUN:-0}" = "1" ]; then
            log_dryrun "Install -D -m 0644 $ROOT_DIR/lib/$lib -> $lib_dst"
        else
            sudo install -D -m 0644 "$ROOT_DIR/lib/$lib" "$lib_dst"
            log_success "Installed $lib_dst"
        fi
    done

    # Deploy bundled ectool if the user placed one in ec/bin/ (optional)
    if [ -f "$ROOT_DIR/ec/bin/ectool" ]; then
        local ectool_dst="/usr/local/bin/ectool"
        backup_file_manifest_aware "$ectool_dst" "ec"
        if [ "${DRY_RUN:-0}" = "1" ]; then
            log_dryrun "Install -D -m 0755 $ROOT_DIR/ec/bin/ectool -> $ectool_dst"
        else
            sudo install -D -m 0755 "$ROOT_DIR/ec/bin/ectool" "$ectool_dst"
            log_success "Installed $ectool_dst"
        fi
    fi

    # Install udev rule for /dev/cros_ec if not present
    local udev_dst="/etc/udev/rules.d/60-cros-ec.rules"
    backup_file_manifest_aware "$udev_dst" "ec"
    log_step 3 3 "Installing udev rule for /dev/cros_ec..."
    if [ "${DRY_RUN:-0}" = "1" ]; then
        log_dryrun "Install 60-cros-ec.rules"
    else
        sudo mkdir -p "$(dirname "$udev_dst")"
        echo 'KERNEL=="cros_ec", SUBSYSTEM=="misc", GROUP="plugdev", MODE="0660", TAG+="uaccess"' | sudo tee "$udev_dst" > /dev/null

        # Ensure plugdev group exists and add user
        if ! getent group plugdev > /dev/null 2>&1; then
            sudo groupadd plugdev 2> /dev/null || true
        fi
        local real_user
        real_user="$(get_real_user)"
        if [ -n "$real_user" ] && [ "$real_user" != "root" ]; then
            if id -u "$real_user" > /dev/null 2>&1; then
                # Record the original membership before changing /etc/group;
                # the helper rolls its own record back if usermod fails. Check
                # rc explicitly so a harness using `||` cannot swallow it.
                if ! ensure_group_membership "plugdev" "$real_user" "ec"; then
                    log_error "plugdev membership setup failed for '$real_user'; refusing to continue"
                    return 1
                fi
            else
                log_warn "User '$real_user' does not exist; skipping plugdev membership."
            fi
        fi

        sudo udevadm control --reload-rules 2> /dev/null || true
        sudo udevadm trigger --subsystem-match=misc 2> /dev/null || true
        [ -e /dev/cros_ec ] && sudo chmod 0660 /dev/cros_ec 2> /dev/null || true
        log_success "Configured udev access for /dev/cros_ec."
    fi

    log_section "c640-ec-control installed successfully! 🔋"
    echo "You can now run:"
    echo "    c640-ec-control status"
    echo "    c640-ec-control battery-limit 90"
}

# shellcheck disable=SC2120 # thin wrapper forwards caller args
install_ec_tools() {
    run_manifest_operation _install_ec_tools_body "$@"
}

_enable_battery_service_body() {
    log_section "Enabling 90% Battery Protection Service & Sleep Hook"
    local srv_dst="/etc/systemd/system/c640-battery-limit.service"
    local srv_src="$SCRIPT_DIR/systemd/c640-battery-limit.service"
    local sleep_dst="/usr/lib/systemd/system-sleep/c640-ec-sleep.sh"
    local sleep_src="$SCRIPT_DIR/systemd/c640-ec-sleep.sh"

    # Deploy system-sleep hook for instant resume protection
    if [ -f "$sleep_src" ]; then
        backup_file_manifest_aware "$sleep_dst" "ec"
        if [ "${DRY_RUN:-0}" = "1" ]; then
            log_dryrun "Install -D -m 0755 $sleep_src -> $sleep_dst"
        else
            sudo install -D -m 0755 "$sleep_src" "$sleep_dst"
            log_success "Installed $sleep_dst (resume hook)"
        fi
    fi

    if [ -f "$srv_src" ]; then
        backup_file_manifest_aware "$srv_dst" "ec"
        if [ "${DRY_RUN:-0}" = "1" ]; then
            log_dryrun "Deploy and enable $srv_dst"
        else
            sudo install -D -m 0644 "$srv_src" "$srv_dst"
            manifest_add_service "c640-battery-limit.service" "ec"
            sudo systemctl daemon-reload
            sudo systemctl enable --now c640-battery-limit.service
            log_success "90% Battery protection service and resume hook enabled!"
        fi
    fi
}

# shellcheck disable=SC2120 # thin wrapper forwards caller args
enable_battery_service() {
    run_manifest_operation _enable_battery_service_body "$@"
}

# Local service-record probe (lib/backup.sh has manifest_has_package but
# no manifest_has_service reader): 0 = the manifest holds a services[]
# entry for c640-battery-limit.service owned by "ec" (the record
# _enable_battery_service_body writes via manifest_add_service), 1 = no
# such entry (a standard install without --enable-battery-limit), 2 =
# manifest corrupt (fail closed). Mirrors manifest_has_package's
# tristate through the validator-backed manifest_load.
_ec_manifest_has_battery_service() {
    if ! manifest_load; then
        return 2
    fi
    # shellcheck disable=SC2154 # MANIFEST_CREATED is set by manifest_load in lib/backup.sh
    if [ "$MANIFEST_CREATED" = "1" ]; then
        return 1
    fi
    local rc=0
    # shellcheck disable=SC2154 # MANIFEST_JSON is set by manifest_load in lib/backup.sh
    printf '%s' "$MANIFEST_JSON" | python3 -c '
import json, sys
data = json.load(sys.stdin)
if any(isinstance(s, dict) and s.get("name") == "c640-battery-limit.service"
       and s.get("component") == "ec"
       for s in data.get("services", []) or []):
    sys.exit(0)
sys.exit(1)
' 2> /dev/null || rc=$?
    [ "$rc" -le 1 ] || rc=2
    return "$rc"
}

_uninstall_ec_tools_body() {
    log_section "Uninstalling ChromeOS EC Utilities"
    # Ownership gate (#55) BEFORE executing anything: the installed
    # c640-ec-control binary is only executed when the manifest holds a
    # record for that binary path, and the battery service is only
    # disabled with its own ec service record (per-target, below) —
    # mere -x existence, or any ec record, could be a foreign binary or
    # a never-deployed opt-in unit. A corrupt manifest fails closed
    # with zero side effects; an absent component is a no-op.
    local probe_rc=0
    manifest_component_state "ec" || probe_rc=$?
    case "$probe_rc" in
        0) ;;
        1)
            log_info "EC component was not installed by this project; nothing to do (no ec records in the manifest)."
            return 0
            ;;
        *)
            log_error "Manifest at $MANIFEST_FILE is corrupt/invalid; refusing to uninstall EC utilities (no side effects performed)."
            return 1
            ;;
    esac
    # Hardware resets + service disable for the tracked component. Every
    # rc is captured and folded into the final result below (no more
    # `|| true` false success); both resets run even if the first fails.
    # Authorization is per-target: the resets run only with a manifest
    # record for the ec-control binary itself, and the service disable
    # only with the ec service record for that unit.
    local ec_rc=0 reset_rc=0
    local ec_binary_rc=0 svc_probe_rc=0
    if [ "${DRY_RUN:-0}" != "1" ]; then
        if [ -x "/usr/local/bin/c640-ec-control" ]; then
            manifest_has_target "/usr/local/bin/c640-ec-control" || ec_binary_rc=$?
            case "$ec_binary_rc" in
                0)
                    /usr/local/bin/c640-ec-control battery-full 2> /dev/null || reset_rc=$?
                    if [ "$reset_rc" -ne 0 ]; then
                        log_error "c640-ec-control battery-full failed (rc=$reset_rc); EC battery state may not have been reset."
                        ec_rc="$reset_rc"
                    fi
                    reset_rc=0
                    /usr/local/bin/c640-ec-control fan-auto 2> /dev/null || reset_rc=$?
                    if [ "$reset_rc" -ne 0 ]; then
                        log_error "c640-ec-control fan-auto failed (rc=$reset_rc); EC fan state may not have been reset."
                        ec_rc="$reset_rc"
                    fi
                    ;;
                1)
                    log_info "Skipping EC hardware resets: /usr/local/bin/c640-ec-control is not owned by this project (no manifest record for that binary)."
                    ;;
                *)
                    log_error "Manifest at $MANIFEST_FILE is corrupt/invalid; refusing to execute /usr/local/bin/c640-ec-control."
                    ec_rc=1
                    ;;
            esac
        fi
        _ec_manifest_has_battery_service || svc_probe_rc=$?
        case "$svc_probe_rc" in
            0)
                reset_rc=0
                local disable_err=""
                disable_err="$(sudo systemctl disable --now c640-battery-limit.service 2>&1 > /dev/null)" || reset_rc=$?
                if [ "$reset_rc" -ne 0 ]; then
                    # rc 1 + the service-specific "does not exist" wording
                    # from systemctl means THIS pre-disable found no unit
                    # file, so this step does not fold. Scoped to this
                    # step only: rollback's own service restore below may
                    # still fail on the same missing unit
                    # (SERVICE_RESTORE_FAILED, record retained, rc 1) —
                    # fixing that lib-side symmetry is a separate
                    # follow-up. Any other failure folds here.
                    if [ "$reset_rc" -eq 1 ] && LC_ALL=C grep -qF "c640-battery-limit.service does not exist" <<< "$disable_err"; then
                        log_info "c640-battery-limit.service pre-disable: unit file does not exist; nothing for this step to disable (rollback service restore may still report the missing unit)."
                    else
                        log_error "Failed to disable c640-battery-limit.service (rc=$reset_rc)."
                        ec_rc="$reset_rc"
                    fi
                fi
                ;;
            1)
                log_info "c640-battery-limit.service was never deployed by this project (battery-limit opt-in not enabled); skipping service disable."
                ;;
            *)
                log_error "Manifest at $MANIFEST_FILE is corrupt/invalid; refusing to disable c640-battery-limit.service."
                ec_rc=1
                ;;
        esac
    fi

    # rollback_component now returns non-zero when a service/file could not be
    # restored. With `set -e` an unguarded call would abort here and SKIP the
    # group removal and the daemon-reload below. Capture the rc, finish every
    # cleanup step, and propagate it at the very end of the function.
    local rollback_rc=0
    rollback_component "ec" || rollback_rc=$?
    # gpasswd -d failure is reported by the helper as rc 1; capture it here so
    # `set -e` does not skip the daemon-reload below, then fold it in.
    local group_rc=0
    remove_group_membership "plugdev" "$(get_real_user)" "ec" || group_rc=$?
    [ "$group_rc" -eq 0 ] || rollback_rc="$group_rc"

    local reload_rc=0
    if [ "${DRY_RUN:-0}" != "1" ]; then
        # Capture daemon-reload like every other step: bare under set -e
        # a failure would abort here and skip the folding/report below.
        # Fold it (not warn-only) because a stale unit cache means the
        # service state rollback just restored may not be in effect.
        sudo systemctl daemon-reload || reload_rc=$?
        if [ "$reload_rc" -ne 0 ]; then
            log_error "systemctl daemon-reload failed (rc=$reload_rc)."
        fi
    fi
    # Fold the hardware-reset/service-disable failures captured above.
    [ "$ec_rc" -eq 0 ] || rollback_rc="$ec_rc"
    [ "$reload_rc" -eq 0 ] || rollback_rc="$reload_rc"
    # Only report success when rollback fully succeeded. A failed rollback
    # retains state for a later retry, so a SUCCESS line here
    # would mislead both users and log parsers (see docs/UNINSTALL.md).
    if [ "$rollback_rc" -eq 0 ]; then
        log_success "EC utilities removed."
    else
        log_error "Uninstall incomplete; retained state will be retried (see FAIL/WARN lines above)."
    fi
    # Propagate a rollback failure only after ALL cleanup above has run.
    return "$rollback_rc"
}

# shellcheck disable=SC2120 # thin wrapper forwards caller args
uninstall_ec_tools() {
    run_manifest_operation _uninstall_ec_tools_body "$@"
}

ACTION="install"
ENABLE_BATTERY=0

while [ $# -gt 0 ]; do
    case "$1" in
        --install | -i)
            ACTION="install"
            shift
            ;;
        --enable-battery-limit)
            ENABLE_BATTERY=1
            shift
            ;;
        --uninstall | -u)
            ACTION="uninstall"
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

case "$ACTION" in
    install)
        install_ec_tools
        if [ "$ENABLE_BATTERY" = "1" ]; then
            enable_battery_service
        fi
        ;;
    uninstall)
        uninstall_ec_tools
        ;;
esac
