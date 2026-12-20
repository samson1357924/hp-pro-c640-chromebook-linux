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

# R73-03C install pending gate: while an EC uninstall is in flight
# (any uninstall-stage marker present), installing/enabling must be
# refused before anything changes — redeploying mid-uninstall would
# resurrect the daemon/files while the retained stage markers still
# claim quiesce/reset/files are done, and the next uninstall would
# skip those stages against the newly deployed artifacts. Only the
# five uninstall-stage markers gate (including the terminal
# uninstall-service-restored stage, which is un-drained until the
# final cleanup consumes it); the install-time auth markers
# (battery-full / battery-full-pending) deliberately do NOT, so a
# crashed-install retry stays intact. Read-only manifest probes
# only; the bodies that call this run under run_manifest_operation
# in production, and direct body callers (tests) are covered because
# the gate is the first statement of each body. DRY_RUN refuses too,
# mirroring the corrupt-probe refusals in the uninstall body.
_ec_uninstall_pending_gate() {
    local marker="" probe_rc=0 pending="" corrupt=0
    for marker in uninstall-quiesced uninstall-reset-done uninstall-daemon-reload uninstall-files-rolled-back uninstall-service-restored; do
        probe_rc=0
        manifest_has_action "ec" "$marker" || probe_rc=$?
        if [ "$probe_rc" -gt 1 ]; then
            corrupt=1
        elif [ "$probe_rc" -eq 0 ]; then
            if [ -n "$pending" ]; then
                pending="$pending $marker"
            else
                pending="$marker"
            fi
        fi
    done
    if [ "$corrupt" -eq 1 ]; then
        log_error "Manifest at $MANIFEST_FILE is corrupt/invalid; refusing to install or enable EC utilities (no changes made)."
        return 1
    fi
    if [ -n "$pending" ]; then
        log_error "Refusing to install or enable EC utilities: an EC uninstall is still pending (markers: $pending); finish EC uninstall first: ./ec/install-ec.sh --uninstall; nothing was changed."
        return 1
    fi
    return 0
}

_ec_no_dropins() {
    local paths rc=0
    paths="$(LC_ALL=C systemctl show --property=DropInPaths --value c640-battery-limit.service 2>&1)" || rc=$?
    # The caller separately requires strict cat absence without a local fragment.
    if [ "$rc" -ne 0 ] && [ ! -e "$1" ] && [ "$paths" = "Unit c640-battery-limit.service could not be found." ]; then
        return 0
    fi
    if [ "$rc" -ne 0 ] || [ -n "$paths" ]; then
        log_error "Cannot confirm absence of battery service drop-ins. Check systemctl cat c640-battery-limit.service before retrying."
        return 1
    fi
}

_ec_invocation() {
    local id
    id="$(systemctl show --property=InvocationID --value c640-battery-limit.service)" || return 1
    [[ "$id" =~ ^[a-fA-F0-9]{32}$ && "$id" != 00000000000000000000000000000000 ]] || return 1
    printf '%s' "$id"
}

# A reload can change the effective command without replacing the running
# process. Accept only a simple, unambiguous original ExecStart and its
# exact live argv (including the common shell-script interpreter form).
_ec_restored_process_matches() {
    local pid rc=0 script=/usr/local/bin/c640-ec-control
    pid="$(systemctl show --property=MainPID --value c640-battery-limit.service)" || return 1
    [[ "$pid" =~ ^[1-9][0-9]*$ ]] || return 1
    python3 - "$1" "$pid" "$script" << 'PYTHON' || rc=$?
import pathlib, re, shlex, sys
unit = pathlib.Path(sys.argv[1]).read_text()
commands = re.findall(r"(?m)^[ \t]*ExecStart[ \t]*=(.*)$", unit)
if len(commands) != 1:
    sys.exit(1)
expected = shlex.split(commands[0])
actual = pathlib.Path("/proc", sys.argv[2], "cmdline").read_bytes().decode().rstrip("\0").split("\0")
if actual[0] in ("bash", "/bin/bash", "/usr/bin/bash", "/bin/sh", "/usr/bin/sh") and actual != expected:
    actual = actual[1:]
if not expected or actual != expected:
    sys.exit(1)
sys.exit(10 if expected[0] == sys.argv[3] else 0)
PYTHON
    if [ "$rc" != 10 ]; then
        # A foreign active original may have arbitrary stop semantics.
        # Only recognize it during restoration, never take it over.
        if [ "${2:-}" = before-restart ]; then return 1; fi
        return "$rc"
    fi
    # Installation may have just replaced this file while the old daemon
    # was running. That path explicitly restarts and checks InvocationID.
    if [ "${2:-}" = before-restart ]; then return 0; fi
    # After rollback a stale project daemon can have exactly the original
    # argv. Bash keeps its open script on fd 255 even across replacement.
    # Native originals expose their actual executable through /proc/exe.
    local ref
    for ref in "/proc/$pid/fd/255" "/proc/$pid/exe"; do
        if [ "$ref" -ef "$script" ]; then return 0; fi
        if [ "$EUID" -ne 0 ] && [ "${DRY_RUN:-0}" != 1 ] && sudo test "$ref" -ef "$script"; then return 0; fi
    done
    return 1
}

_ec_battery_install_preflight() {
    _ec_no_dropins "$1" || return 1
    # Do not replace an administrator mask or a link whose original
    # referent the rollback identity check cannot safely inspect.
    local unit="$1"
    _ec_battery_enabled_state
    if [ "$_EC_BATTERY_ENABLED_STATE" = masked ] || [ "$_EC_BATTERY_ENABLED_STATE" = masked-runtime ] || { [ -L "$unit" ] && [ "$unit" -ef /dev/null ]; }; then
        log_error "Refusing to enable c640-battery-limit.service because it is masked. The existing mask was left in place."
        return 1
    fi
    if { [ -L "$unit" ] || [ -e "$unit" ]; } && [ ! -f "$unit" ]; then
        log_error "Refusing to replace $unit because it does not resolve to a regular unit file."
        return 1
    fi
    # Deployment can turn a static, linked or alias unit into a disabled
    # one. Check the original before that happens. Only a confirmed
    # absence can substitute for a restorable enabled/disabled state.
    if [ -f "$unit" ]; then
        _ec_battery_daemon_state
        if [ "$_EC_BATTERY_DAEMON_STATE" = active ]; then
            if ! _ec_restored_process_matches "$unit" before-restart || ! _ec_invocation > /dev/null; then
                log_error "Cannot identify the active original battery service. Verify its MainPID and ExecStart, or stop it before retrying."
                return 1
            fi
        elif [ "$_EC_BATTERY_DAEMON_STATE" != inactive ]; then
            log_error "Cannot determine whether the original battery service is running."
            return 1
        fi
        case "$_EC_BATTERY_ENABLED_STATE" in enabled | disabled) return 0 ;; esac
    else
        # Without a local fragment there is nothing we can back up and
        # identify at restore. A vendor unit can be disabled and still
        # reappear after removing our override. Only accept strict absence.
        local cat_rc=0
        _manifest_probe_service_cat system c640-battery-limit.service || cat_rc=$?
        if [ "$cat_rc" -eq 10 ] && [ "$_EC_BATTERY_ENABLED_STATE" != enabled ]; then return 0; fi
        if [ "$cat_rc" -eq 1 ]; then
            log_error "Cannot verify absence of the original unit; refusing to enable c640-battery-limit.service."
            return 1
        fi
    fi
    log_error "Refusing to enable c640-battery-limit.service because its original state cannot be safely restored. A unit outside $unit is unsupported. No files were deployed by this step."
    return 1
}

# Replacing an owned inode would strand its dispatch lock or
# discard the boot evidence for a disabled legacy hook.
_ec_owned_hook_identity() {
    local -a runner=()
    if [ "${DRY_RUN:-0}" != 1 ]; then runner=(sudo); fi
    "${runner[@]}" python3 - "$1" "$2" << 'PYIDENTITY'
import os, stat, sys
fd = os.open(sys.argv[1], os.O_RDONLY | os.O_NONBLOCK | os.O_NOFOLLOW)
st = os.fstat(fd)
if not stat.S_ISREG(st.st_mode) or st.st_nlink != 1 or not st.st_mode & stat.S_IXUSR:
    sys.exit(1)
with os.fdopen(fd, "rb") as hook, open(sys.argv[2], "rb") as source:
    expected = source.read()
    if hook.read(len(expected) + 1) != expected:
        sys.exit(1)
print(f"{st.st_dev}:{st.st_ino}")
PYIDENTITY
}

_ec_hook_install_preflight() {
    local sleep_dst="/usr/lib/systemd/system-sleep/c640-ec-sleep.sh"
    local sleep_src="$SCRIPT_DIR/systemd/c640-ec-sleep.sh"
    # Older installs could publish the resume hook before ever recording
    # a service or intent. Its presence (even a retained backup record)
    # means charging may already have changed. Preserve legacy handling.
    local hook_rc=0
    manifest_has_target "$sleep_dst" ec || hook_rc=$?
    if [ "$hook_rc" -gt 1 ]; then
        log_error "Cannot verify the previous EC resume hook record. No files were deployed by this step."
        return 1
    fi
    _EC_HOOK_IDENTITY=""
    if [ "$hook_rc" = 0 ]; then
        if ! _EC_HOOK_IDENTITY="$(_ec_owned_hook_identity "$sleep_dst" "$sleep_src")" || [ -z "$_EC_HOOK_IDENTITY" ]; then
            log_error "Cannot reuse the recorded EC resume hook at $sleep_dst. Run ./ec/install-ec.sh --uninstall first, reboot and retry uninstall if prompted, then reinstall and enable battery protection."
            return 1
        fi
    fi
}

_install_ec_tools_body() {
    _ec_uninstall_pending_gate || return 1
    if [ "${ENABLE_BATTERY:-0}" = 1 ]; then
        _ec_hook_install_preflight || return 1
        _ec_battery_install_preflight "/etc/systemd/system/c640-battery-limit.service" || return 1
    fi
    log_section "Installing ChromeOS EC Utilities for HP Pro c640 ($DISTRO_NAME)"
    check_dmi_board || true

    local bin_dst="/usr/local/bin/c640-ec-control"
    local bin_src="$ROOT_DIR/scripts/c640-ec-control.sh"
    # P1b udev honesty: set in step 3 when any best-effort udev
    # activation warns, so the final banner below can qualify itself
    # instead of claiming plain success. Declared here (function
    # scope) for the banner check.
    local udev_warned=0

    log_step 1 3 "Installing c640-ec-control to $bin_dst..."
    backup_file_manifest_aware "$bin_dst" "ec" || return 1
    if [ "${DRY_RUN:-0}" = "1" ]; then
        log_dryrun "Install -D -m 0755 $bin_src -> $bin_dst"
    else
        sudo install -D -C -m 0755 "$bin_src" "$bin_dst" || return 1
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
    if [ -L "${udev_dst%/*}" ] || [ -L "$udev_dst" ] \
        || { [ -e "$udev_dst" ] && { [ ! -f "$udev_dst" ] || [ "$(stat -c %h -- "$udev_dst")" != 1 ]; }; }; then
        log_error "Refusing to overwrite a linked or non-regular udev rule at $udev_dst."
        return 1
    fi
    backup_file_manifest_aware "$udev_dst" "ec" || return 1
    log_step 3 3 "Installing udev rule for /dev/cros_ec..."
    if [ "${DRY_RUN:-0}" = "1" ]; then
        log_dryrun "Install 60-cros-ec.rules"
    else
        sudo mkdir -p "$(dirname "$udev_dst")" || return 1
        echo 'KERNEL=="cros_ec", SUBSYSTEM=="misc", GROUP="plugdev", MODE="0660", TAG+="uaccess"' | sudo tee "$udev_dst" > /dev/null || return 1

        # Ensure plugdev group exists and add user
        if ! getent group plugdev > /dev/null 2>&1; then
            local groupadd_rc=0
            sudo groupadd plugdev 2> /dev/null || groupadd_rc=$?
            if [ "$groupadd_rc" -ne 0 ]; then
                log_warn "groupadd plugdev failed (rc=$groupadd_rc); plugdev group may still be absent, so the udev rule GROUP=\"plugdev\" may not apply."
            fi
            if ! getent group plugdev > /dev/null 2>&1; then
                log_warn "plugdev group is still absent after the groupadd attempt; the installed udev rule GROUP=\"plugdev\" may not apply until the group exists."
                udev_warned=1
            fi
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
                udev_warned=1
            fi
        fi

        # Best-effort activation: the deployed udev rule is the
        # durable change and applies on boot/trigger, so a reload or
        # trigger failure warns but does NOT fail the whole install
        # (rc stays 0 when the tools deployed, matching the old PR74
        # head semantics). The warning (not a masked `|| true` plus
        # an unconditional success line) is what keeps this honest
        # when activation did not actually happen yet.
        local udev_step_rc=0
        sudo udevadm control --reload-rules 2> /dev/null || udev_step_rc=$?
        if [ "$udev_step_rc" -ne 0 ]; then
            log_warn "udevadm control --reload-rules failed (rc=$udev_step_rc); the udev rule is installed but may not apply until the next boot."
            udev_warned=1
        fi
        udev_step_rc=0
        sudo udevadm trigger --subsystem-match=misc 2> /dev/null || udev_step_rc=$?
        if [ "$udev_step_rc" -ne 0 ]; then
            log_warn "udevadm trigger --subsystem-match=misc failed (rc=$udev_step_rc); /dev/cros_ec permissions may not apply until the next boot."
            udev_warned=1
        fi
        if [ -c /dev/cros_ec ] && [ ! -L /dev/cros_ec ]; then
            udev_step_rc=0
            sudo chmod 0660 /dev/cros_ec 2> /dev/null || udev_step_rc=$?
            if [ "$udev_step_rc" -ne 0 ]; then
                log_warn "chmod 0660 /dev/cros_ec failed (rc=$udev_step_rc); ectool may need sudo until permissions are fixed."
                udev_warned=1
            fi
        else
            log_warn "/dev/cros_ec not present yet; the installed udev rule will apply when the device appears (module load or reboot)."
            udev_warned=1
        fi
        if [ "$udev_warned" -eq 0 ]; then
            log_success "Configured udev access for /dev/cros_ec."
        else
            log_warn "udev rule installed; see warnings above for activation steps that did not complete."
        fi
    fi

    if [ "${DRY_RUN:-0}" = "1" ]; then
        log_dryrun "Would install c640-ec-control (dry run; nothing was installed)"
    elif [ "$udev_warned" -eq 1 ]; then
        log_section "c640-ec-control installed successfully (udev rules may apply on next boot)! 🔋"
    else
        log_section "c640-ec-control installed successfully! 🔋"
    fi
    if [ "${DRY_RUN:-0}" != "1" ]; then
        echo "You can now run:"
        echo "    c640-ec-control status"
        echo "    c640-ec-control battery-limit 90"
    fi
}

# shellcheck disable=SC2120 # thin wrapper forwards caller args
install_ec_tools() {
    run_manifest_operation _install_ec_tools_body "$@"
}

_enable_battery_service_body() {
    # R73-03C pending gate FIRST, before even the legacy scope
    # migration below: the migration rewrites the manifest, and an
    # install-while-uninstall-pending refusal must precede ANY
    # mutation, migration included.
    _ec_uninstall_pending_gate || return 1
    log_section "Enabling 90% Battery Protection Service & Sleep Hook"
    local srv_dst="/etc/systemd/system/c640-battery-limit.service"
    local srv_src="$SCRIPT_DIR/systemd/c640-battery-limit.service"
    local sleep_dst="/usr/lib/systemd/system-sleep/c640-ec-sleep.sh"
    local sleep_src="$SCRIPT_DIR/systemd/c640-ec-sleep.sh"

    # Both deploy sources must exist before ANY write (the legacy
    # migration below included): a missing unit source previously fell
    # through to rc 0 with nothing deployed, and a missing sleep-hook
    # source still claimed "service and resume hook enabled". Like the
    # pending gate above, this refuses rc 1 in DRY_RUN previews too.
    if [ ! -f "$srv_src" ] || [ ! -r "$srv_src" ]; then
        log_error "Refusing to enable c640-battery-limit.service: required source $srv_src is missing or unreadable (no changes made)."
        return 1
    fi
    if [ ! -f "$sleep_src" ] || [ ! -r "$sleep_src" ]; then
        log_error "Refusing to enable c640-battery-limit.service: required source $sleep_src is missing or unreadable (no changes made)."
        return 1
    fi

    _ec_battery_install_preflight "$srv_dst" || return 1

    _ec_hook_install_preflight || return 1
    local hook_identity="$_EC_HOOK_IDENTITY"
    local baseline=()
    if [ -z "$hook_identity" ] && [ ! -e "$sleep_dst" ] && [ ! -L "$sleep_dst" ]; then
        baseline=(ec-undispatched)
    fi

    # R73-03A legacy scope repair, BEFORE any write in this entry: a
    # pre-explicit-scope install may have recorded the battery service
    # in user scope. Migrate that single record to system scope so the
    # system-scoped add below dedups against it and uninstall's system
    # probe can own it. The migration preserves was_* verbatim but
    # flags the record scope_migrated_unverified=true (R73-03A1): those
    # values were captured from the USER manager and are NOT usable as
    # the pre-install SYSTEM state, so the unverified gate below
    # refuses to enable until an operator confirms them. A corrupt
    # manifest fails closed; an ambiguous migration (user+system both
    # present, or duplicates) refuses rc 1 before any write, with the
    # stale user-scope record left for manual removal.
    local user_svc_probe_rc=0 svc_migrated=0
    manifest_has_service "c640-battery-limit.service" "ec" "user" || user_svc_probe_rc=$?
    if [ "$user_svc_probe_rc" -gt 1 ]; then
        log_error "Manifest at $MANIFEST_FILE is corrupt/invalid; refusing to enable c640-battery-limit.service (no writes performed)."
        return 1
    fi
    if [ "$user_svc_probe_rc" -eq 0 ]; then
        local svc_migrate_rc=0
        manifest_migrate_service_scope "c640-battery-limit.service" "ec" "user" "system" || svc_migrate_rc=$?
        if [ "$svc_migrate_rc" -ne 0 ]; then
            log_error "Refusing to enable c640-battery-limit.service: the legacy user-scope service record cannot be migrated unambiguously (rc=$svc_migrate_rc). Recovery: manually remove the stale user-scope c640-battery-limit.service record from $MANIFEST_FILE and keep the system-scope record, then retry."
            return 1
        fi
        svc_migrated=1
        if [ "${DRY_RUN:-0}" != "1" ]; then
            log_info "Migrated legacy user-scope c640-battery-limit.service record to system scope in $MANIFEST_FILE (scope_migrated_unverified set; original enabled/active state unverified)."
        fi
    fi

    # R73-03A1 unverified gate, BEFORE any deploy (sleep hook, unit
    # file, battery-full-pending intent, daemon-reload, enable --now):
    # a scope-migrated record's was_* values cannot be trusted as the
    # pre-install SYSTEM-scope state, so enabling on top of them would
    # strand uninstall with no verified original state to restore.
    # Real runs probe the system-scope record (the migration above
    # just flipped and marked it; on a retry the record is already
    # system-scope and the marker is still caught). In DRY_RUN the
    # previewed migration does not mutate, so a would-flip record
    # (svc_migrated=1: user probe present + migration preview rc 0,
    # exactly the dry modelling the uninstall dry path used) counts
    # as unverified-present without needing the marker on disk yet;
    # otherwise the system scope is probed as usual. Present refuses
    # rc 1 in dry preview too, consistent with the migration-refusal
    # rc above; a corrupt probe (rc 2) fails closed the same way.
    local unverified_rc=0 unverified_present=0
    if [ "${DRY_RUN:-0}" = "1" ] && [ "$svc_migrated" -eq 1 ]; then
        unverified_present=1
    else
        manifest_service_state_unverified "c640-battery-limit.service" "ec" "system" || unverified_rc=$?
        if [ "$unverified_rc" -gt 1 ]; then
            log_error "Manifest at $MANIFEST_FILE is corrupt/invalid; refusing to enable c640-battery-limit.service (no writes performed)."
            return 1
        fi
        if [ "$unverified_rc" -eq 0 ]; then
            unverified_present=1
        fi
    fi
    if [ "$unverified_present" -eq 1 ]; then
        log_error "Refusing to enable c640-battery-limit.service: its service record is flagged scope_migrated_unverified (a legacy wrong-scope migration preserved was_enabled/was_active captured from the wrong manager, so the original pre-install SYSTEM-scope enabled/active state is unverified). Recovery: verify the record in $MANIFEST_FILE, set was_enabled/was_active to the verified pre-install SYSTEM-scope values, and remove scope_migrated_unverified from the record, then retry."
        return 1
    fi

    if [ -f "$srv_src" ]; then
        backup_file_manifest_aware "$srv_dst" "ec" || return 1
        if [ "${DRY_RUN:-0}" = "1" ]; then
            log_dryrun "Deploy and enable $srv_dst"
            if [ -n "$hook_identity" ]; then
                log_dryrun "Keep the existing resume hook at $sleep_dst"
            else
                log_dryrun "Install -D -m 0755 $sleep_src -> $sleep_dst"
            fi
        else
            sudo install -D -m 0644 "$srv_src" "$srv_dst" || return 1
            if ! manifest_add_service "c640-battery-limit.service" "ec" "system" "${baseline[@]}"; then
                log_error "Failed to record the c640-battery-limit.service system-scope service state; refusing to enable c640-battery-limit.service (charging state unchanged)."
                return 1
            fi
            # R73-03A2 expected-record gate: the writer legitimately
            # records NOTHING for a confirmed-absent unit (rc 0), yet
            # the unit file was just deployed above — enabling it
            # without a service snapshot would leave uninstall with
            # reset authorization but no record of the daemon's
            # original state to restore/quiesce. Require the expected
            # system-scope record BEFORE the battery-full-pending
            # intent, daemon-reload, or enable --now. The deployed
            # unit file and its backup record may stand (retryable);
            # no reset intent, enable, or charging change is allowed
            # without the snapshot.
            local svc_probe_rc=0
            manifest_has_service "c640-battery-limit.service" "ec" "system" || svc_probe_rc=$?
            if [ "$svc_probe_rc" -ne 0 ]; then
                log_error "Refusing to enable c640-battery-limit.service: no system-scope service record for ec after manifest_add_service (rc=$svc_probe_rc); the deployed unit file is left in place for a retry, but no battery-full-pending intent was written and charging state is unchanged."
                return 1
            fi
            local reload_rc=0 enable_rc=0
            sudo systemctl daemon-reload || reload_rc=$?
            if [ "$reload_rc" -ne 0 ]; then
                log_error "systemctl daemon-reload failed (rc=$reload_rc). No activation attempted by this run. Existing recovery records retained."
                return 1
            fi
            if ! _ec_effective_unit_trusted "$srv_dst" "/usr/local/bin/c640-ec-control battery-daemon 90" "/usr/local/bin/c640-ec-control battery-full"; then
                log_error "Cannot verify the effective project battery service after reload. No activation attempted."
                return 1
            fi
            local previous_id="" current_id="" main_pid=""
            _ec_battery_daemon_state
            case "$_EC_BATTERY_DAEMON_STATE" in
                active)
                    if ! _ec_restored_process_matches "$srv_dst"; then
                        previous_id="$(_ec_invocation)" || return 1
                    fi
                    ;;
                inactive) ;;
                *)
                    log_error "Cannot verify battery daemon state before activation."
                    return 1
                    ;;
            esac
            # Publish intent immediately before activation. The same
            # manifest transaction withdraws the fresh baseline exemption.
            # From here even an interrupted enable may have changed charging.
            local pending_rc=0
            manifest_add_action "ec" "battery-full-pending" || pending_rc=$?
            if [ "$pending_rc" -ne 0 ]; then
                log_error "Failed to record the battery-full-pending reset intent (rc=$pending_rc); refusing to enable c640-battery-limit.service. Existing recovery records retained."
                return 1
            fi
            # An enable failure leaves the pending intent durable on
            # purpose: the service may have partially started, so the
            # uninstall treats battery-full-pending exactly like
            # battery-full (conservative deliberate choice) until the
            # staged uninstall (Stage 6B) consumes it.
            sudo systemctl enable --now c640-battery-limit.service || enable_rc=$?
            if [ "$enable_rc" -ne 0 ]; then
                log_error "Failed to enable c640-battery-limit.service (rc=$enable_rc); the battery-full-pending intent is retained so an uninstall can still reset charging state."
                return 1
            fi
            if [ -n "$previous_id" ]; then
                sudo systemctl restart c640-battery-limit.service || return 1
            fi
            # Type=simple can acknowledge startup before Bash opens the script.
            # Allow a short startup window, but never follow a new invocation.
            local attempt ready=0
            current_id="$(_ec_invocation)" || current_id=""
            for ((attempt = 1; attempt <= 10; attempt++)); do
                [[ -n "$current_id" && "$current_id" != "$previous_id" ]] || break
                main_pid="$(systemctl show --property=MainPID --value c640-battery-limit.service)" || main_pid=""
                _ec_battery_daemon_state
                if [[ "$_EC_BATTERY_DAEMON_STATE" = active && "$main_pid" =~ ^[1-9][0-9]*$ ]] \
                    && _ec_restored_process_matches "$srv_dst"; then
                    ready=1
                fi
                if [ "$(_ec_invocation)" != "$current_id" ]; then
                    ready=0
                    break
                fi
                if [ "$ready" = 1 ] || [ "$attempt" = 10 ]; then break; fi
                sleep 0.1 || break
            done
            if [ "$ready" != 1 ]; then
                log_error "Cannot verify the active battery daemon invocation. Reset intent retained."
                return 1
            fi
            # The daemon may already have changed charging state. Retain
            # pending intent if recording the final authorization fails.
            local auth_rc=0
            manifest_add_action "ec" "battery-full" || auth_rc=$?
            if [ "$auth_rc" -ne 0 ]; then
                log_error "Failed to record the battery-full reset authorization (rc=$auth_rc); the battery-full-pending intent is retained so an uninstall can still reset charging state."
                return 1
            fi
            # Both markers authorize identically; consume the pending
            # intent now that battery-full is durable. Warn-only on
            # failure: the retained pending marker is harmless (a later
            # uninstall consumes it after a successful reset).
            local intent_consume_rc=0
            manifest_remove_action "ec" "battery-full-pending" || intent_consume_rc=$?
            if [ "$intent_consume_rc" -ne 0 ]; then
                log_warn "Failed to consume the battery-full-pending intent after recording battery-full (rc=$intent_consume_rc); both markers authorize the same reset and will be consumed by the uninstall."
            fi
            # The hook can enforce the limit independently on any resume.
            # Publish it only after successful activation and authorization.
            if [ -n "$hook_identity" ]; then
                local verified_hook=""
                if ! verified_hook="$(_ec_owned_hook_identity "$sleep_dst" "$sleep_src")" || [ "$verified_hook" != "$hook_identity" ]; then
                    log_error "Resume hook changed during activation. Reset authorization retained for uninstall."
                    return 1
                fi
                log_success "Retained $sleep_dst (resume hook)"
            elif ! backup_file_manifest_aware "$sleep_dst" "ec" || ! sudo install -D -m 0755 "$sleep_src" "$sleep_dst"; then
                log_error "Battery service enabled but resume hook deployment failed. Reset authorization retained for uninstall."
                return 1
            else
                log_success "Installed $sleep_dst (resume hook)"
            fi
            log_success "90% Battery protection service and resume hook enabled!"
        fi
    else
        log_error "Refusing to enable c640-battery-limit.service: required source $srv_src is missing or unreadable at deploy time (charging state unchanged)."
        return 1
    fi
}

# shellcheck disable=SC2120 # thin wrapper forwards caller args
enable_battery_service() {
    run_manifest_operation _enable_battery_service_body "$@"
}

# _EC_EFFECTIVE_UNIT_DETAIL: machine-readable reason token set by
# _ec_effective_unit_trusted on failure (dropin|fragment|execstart|
# execstop|show-failed|unparseable); empty when trusted/absent.
_EC_EFFECTIVE_UNIT_DETAIL=""

_ec_effective_unit_trusted() {
    # $1=expected FragmentPath ($ec_unit_dst) $2=expected effective
    # ExecStart argv string $3=expected effective ExecStop argv string.
    # Verify the unit systemd would ACTUALLY run (R73-04): the on-disk
    # fragment byte-compare alone missed drop-ins and a cached/different
    # ExecStop. Runs UNPRIVILEGED `systemctl show` (read-only, so it is
    # safe in DRY_RUN; never sudo). The python3 stdin probe mirrors the
    # manifest_has_action sentinel pattern (lib/backup.sh): exit 0 =
    # trusted, 10 = untrusted, 20 = effective-absent; python also prints
    # a one-word detail token on stdout for the caller's recovery text.
    # Returns: 0 trusted, 1 effective-absent, 2 untrusted/parse failure.
    # Effective-absent has two forms: rc!=0 with the exact line
    # "Unit c640-battery-limit.service could not be found." (older
    # systemd), or rc 0 with FragmentPath present-and-empty and
    # DropInPaths/ExecStart/ExecStop each missing-or-empty (systemd
    # 259, which prints only FragmentPath=/DropInPaths= for an absent
    # unit; a present unit cannot have an empty FragmentPath). Any other
    # rc!=0 (or unparseable output) fails closed as untrusted.
    local expected_fragment="${1:-}" expected_start="${2:-}" expected_stop="${3:-}"
    local show_out="" show_rc=0 probe_out="" probe_rc=0
    _EC_EFFECTIVE_UNIT_DETAIL=""
    show_out="$(LC_ALL=C systemctl show --property=FragmentPath,DropInPaths,ExecStart,ExecStop c640-battery-limit.service 2>&1)" || show_rc=$?
    probe_out="$(printf '%s\n' "$show_out" | python3 -c '
import re, sys
show_rc = int(sys.argv[1])
expected_fragment, expected_start, expected_stop = sys.argv[2:5]
text = sys.stdin.read()
if show_rc != 0:
    if text.strip() == "Unit c640-battery-limit.service could not be found.":
        print("absent")
        sys.exit(20)
    print("show-failed")
    sys.exit(10)
props = {}
cur = None
bad = False
for line in text.splitlines():
    m = re.match(r"^([A-Za-z]+)=", line)
    if m:
        cur = m.group(1)
        props[cur] = line[m.end():]
    elif cur is not None:
        props[cur] += "\n" + line
    else:
        bad = True
        break
if bad:
    print("unparseable")
    sys.exit(10)
if "FragmentPath" in props and not props["FragmentPath"].strip() and not props.get("DropInPaths", "").strip() and not props.get("ExecStart", "").strip() and not props.get("ExecStop", "").strip():
    print("absent")
    sys.exit(20)
if not all(k in props for k in ("FragmentPath", "DropInPaths", "ExecStart", "ExecStop")):
    print("unparseable")
    sys.exit(10)
if props["FragmentPath"].strip() != expected_fragment:
    print("fragment")
    sys.exit(10)
if props["DropInPaths"].strip():
    print("dropin")
    sys.exit(10)
def argvs(value):
    return [a.strip() for a in re.findall(r"argv\[\]=([^;]*);", value)]
if argvs(props["ExecStart"]) != [expected_start]:
    print("execstart")
    sys.exit(10)
if argvs(props["ExecStop"]) != [expected_stop]:
    print("execstop")
    sys.exit(10)
print("ok")
sys.exit(0)
' "$show_rc" "$expected_fragment" "$expected_start" "$expected_stop" 2> /dev/null)" || probe_rc=$?
    case "$probe_rc" in
        0)
            return 0
            ;;
        20)
            _EC_EFFECTIVE_UNIT_DETAIL=""
            return 1
            ;;
        *)
            case "$probe_out" in
                dropin | fragment | execstart | execstop | show-failed | unparseable)
                    _EC_EFFECTIVE_UNIT_DETAIL="$probe_out"
                    ;;
                *)
                    _EC_EFFECTIVE_UNIT_DETAIL="unparseable"
                    ;;
            esac
            return 2
            ;;
    esac
}

# _EC_BATTERY_DAEMON_STATE: set by _ec_battery_daemon_state on every
# call (active|inactive|unknown); mirrors _EC_EFFECTIVE_UNIT_DETAIL.
_EC_BATTERY_DAEMON_STATE=""

_ec_battery_daemon_state() {
    # Live-quiescence probe (R73-03C): a retained uninstall-quiesced /
    # uninstall-reset-done / uninstall-files-rolled-back stage is only
    # proof the daemon STAYED quiesced when it was written, not that
    # it still is (reboot/restart/manual start). Runs UNPRIVILEGED
    # `systemctl is-active` (read-only, safe in DRY_RUN; never sudo)
    # and captures stdout+stderr trimmed. STRICT verdicts
    # (R73-03B): rc 0 with output exactly "active" => active;
    # rc 3 with output exactly "inactive" => inactive; rc 4 with
    # output exactly "inactive" => inactive (systemd 259 absent-unit
    # form); rc!=0 with trimmed output exactly
    # "Unit c640-battery-limit.service could not be found." =>
    # inactive (absent, older systemd); EVERYTHING else =>
    # unknown — including rc 3/rc 4 with transitional output
    # (activating/deactivating/failed), rc 0 with non-"active"
    # text, any other error text, and empty output. A transitional
    # or error probe is never proof of a stable state (fail closed
    # at the caller). Always returns 0: the state travels in the
    # _EC_BATTERY_DAEMON_STATE out-param, like the effective-unit
    # helper's detail global.
    local probe_out="" probe_rc=0
    _EC_BATTERY_DAEMON_STATE="unknown"
    probe_out="$(LC_ALL=C systemctl is-active c640-battery-limit.service 2>&1)" || probe_rc=$?
    probe_out="${probe_out#"${probe_out%%[![:space:]]*}"}"
    probe_out="${probe_out%"${probe_out##*[![:space:]]}"}"
    if [ "$probe_rc" -eq 0 ] && [ "$probe_out" = "active" ]; then
        _EC_BATTERY_DAEMON_STATE="active"
    elif [ "$probe_rc" -eq 3 ] && [ "$probe_out" = "inactive" ]; then
        _EC_BATTERY_DAEMON_STATE="inactive"
    elif [ "$probe_rc" -eq 4 ] && [ "$probe_out" = "inactive" ]; then
        _EC_BATTERY_DAEMON_STATE="inactive"
    elif [ "$probe_rc" -ne 0 ] && [ "$probe_out" = "Unit c640-battery-limit.service could not be found." ]; then
        _EC_BATTERY_DAEMON_STATE="inactive"
    else
        _EC_BATTERY_DAEMON_STATE="unknown"
    fi
    return 0
}

# _EC_BATTERY_ENABLED_STATE: set by _ec_battery_enabled_state on
# every call (enabled|disabled|masked|masked-runtime|unknown); mirrors
# _EC_BATTERY_DAEMON_STATE.
_EC_BATTERY_ENABLED_STATE=""

_ec_battery_enabled_state() {
    # STRICT enabled-state sibling of _ec_battery_daemon_state, used
    # by the crash-window exemption and restore checks. rc 0 with trimmed output
    # exactly "enabled" => enabled; rc 1 with trimmed output
    # exactly "disabled", "masked" or "masked-runtime" keeps that
    # distinct state. Everything else is unknown.
    # Runs UNPRIVILEGED `systemctl is-enabled` (read-only, safe in
    # DRY_RUN; never sudo). Always returns 0: the state travels in
    # the _EC_BATTERY_ENABLED_STATE out-param.
    local probe_out="" probe_rc=0
    _EC_BATTERY_ENABLED_STATE="unknown"
    probe_out="$(LC_ALL=C systemctl is-enabled c640-battery-limit.service 2>&1)" || probe_rc=$?
    probe_out="${probe_out#"${probe_out%%[![:space:]]*}"}"
    probe_out="${probe_out%"${probe_out##*[![:space:]]}"}"
    if [ "$probe_rc" -eq 0 ] && [ "$probe_out" = "enabled" ]; then
        _EC_BATTERY_ENABLED_STATE="enabled"
    elif [ "$probe_rc" -eq 1 ]; then
        case "$probe_out" in disabled | masked | masked-runtime) _EC_BATTERY_ENABLED_STATE="$probe_out" ;; esac
    else
        _EC_BATTERY_ENABLED_STATE="unknown"
    fi
    return 0
}

_ec_battery_off() {
    local cat_rc=0
    _ec_battery_daemon_state
    _ec_battery_enabled_state
    [ "$_EC_BATTERY_DAEMON_STATE" = inactive ] || return 1
    if [ "$_EC_BATTERY_ENABLED_STATE" = disabled ]; then return 0; fi
    [ "$_EC_BATTERY_ENABLED_STATE" = unknown ] || return 1
    _manifest_probe_service_cat system c640-battery-limit.service || cat_rc=$?
    [ "$cat_rc" -eq 10 ]
}

_ec_original_goal_matches() {
    local enabled=disabled active=inactive
    if [ "$1" = 1 ]; then enabled=enabled; fi
    if [ "$2" = 1 ]; then
        _ec_restored_process_matches "$ec_unit_dst" || return 1
        active=active
    fi
    if [[ "${3:-}" = v1:*:mask:* ]]; then
        [ "$1:$2" = 0:0 ] || return 1
        enabled=masked
    fi
    _ec_battery_daemon_state
    _ec_battery_enabled_state
    [ "$_EC_BATTERY_DAEMON_STATE" = "$active" ] && [ "$_EC_BATTERY_ENABLED_STATE" = "$enabled" ]
}

_ec_restored_activity_verified() {
    _ec_battery_daemon_state
    case "$_EC_BATTERY_DAEMON_STATE" in
        inactive) return 0 ;;
        active) _ec_restored_process_matches "$1" ;;
        *) return 1 ;;
    esac
}

_ec_unit_differs() {
    # Legacy markers have no file identity. Only a confirmed difference
    # is useful here. An I/O error, even after -r succeeds, proves nothing.
    local rc=0
    [ -f "$1" ] && [ -r "$1" ] && [ -f "$2" ] && [ -r "$2" ] || return 1
    cmp -s -- "$1" "$2" || rc=$?
    [ "$rc" -eq 1 ]
}

_ec_unit_proof_matches() {
    local identity
    identity="$(manifest_unit_identity "$1")" || return 1
    [ -n "$identity" ] && [ "$2" = "v1:$3:$4:$identity" ]
}

# _EC_TRUST_* globals set by _ec_trust_compute: _EC_TRUST_COMPUTED=1
# only after a completed computation (a corrupt-probe early return
# leaves it 0); _EC_TRUST_TRUSTED=1/0, _EC_TRUST_REASON (empty when
# trusted), _EC_TRUST_EFF_ABSENT, _EC_TRUST_EFF_DETAIL carry the
# result. Mirrors the _EC_EFFECTIVE_UNIT_DETAIL / _EC_BATTERY_DAEMON_STATE
# out-param style.
_EC_TRUST_COMPUTED=0
_EC_TRUST_TRUSTED=1
_EC_TRUST_REASON=""
_EC_TRUST_EFF_ABSENT=0
_EC_TRUST_EFF_DETAIL=""

_ec_trust_compute() {
    # $1=ec_binary $2=ec_src $3=ec_lib_dir $4=ec_unit_dst $5=ec_unit_src
    # $6=svc_owned (1/0). The FULL Stage-5 trust chain, extracted so
    # the R73-03C live-quiescence preflight and the main trust block
    # share exactly one computation (a binary-only subset preflight
    # would strand identically on an effective-unit failure): ec
    # manifest record for the binary, -x, regular non-symlink
    # binary/libs, byte-compare of binary and
    # runtime libs against this checkout, the EFFECTIVE unit via
    # _ec_effective_unit_trusted (svc_owned only; effective-absent
    # waives only the on-disk unit compare), and the on-disk unit
    # byte-compare (svc_owned, not effective-absent). Read-only
    # probes only (safe in DRY_RUN). Returns 0 when computed (result
    # in the _EC_TRUST_* globals), 2 on a corrupt manifest probe
    # (bin_rc>1) — callers refuse rc 1 retained, exactly like the
    # original inline block did.
    local ec_binary="$1" ec_src="$2" ec_lib_dir="$3" ec_unit_dst="$4" ec_unit_src="$5" svc_owned="$6"
    local bin_rc=0 eff_rc=0
    _EC_TRUST_COMPUTED=0
    _EC_TRUST_TRUSTED=1
    _EC_TRUST_REASON=""
    _EC_TRUST_EFF_ABSENT=0
    _EC_TRUST_EFF_DETAIL=""
    manifest_has_target "$ec_binary" "ec" || bin_rc=$?
    if [ "$bin_rc" -gt 1 ]; then
        return 2
    fi
    if [ "$bin_rc" -ne 0 ]; then
        _EC_TRUST_TRUSTED=0
        _EC_TRUST_REASON="no ec-component manifest record for the binary"
    fi
    if [ "$_EC_TRUST_TRUSTED" -eq 1 ] && [ ! -x "$ec_binary" ]; then
        _EC_TRUST_TRUSTED=0
        _EC_TRUST_REASON="$ec_binary is missing or not executable"
    fi
    # Symlink gate: cmp follows symlinks, so a byte-identical copy in
    # an attacker bin/ reached via a symlink at $ec_binary would pass
    # the compare while the executed script resolves its sibling
    # libraries from the ATTACKER dir (scripts/c640-ec-control.sh
    # lib resolution), bypassing the pinned-lib compares below. The
    # installed binary and pinned libs must be regular files.
    # Parent-directory symlink replacement is out of scope (needs write
    # to the root-owned installed dir; accepted residual, final-component
    # check only).
    if [ "$_EC_TRUST_TRUSTED" -eq 1 ] && [ -L "$ec_binary" ]; then
        _EC_TRUST_TRUSTED=0
        _EC_TRUST_REASON="$ec_binary is a symlink (must be a regular file; a symlink would resolve sibling libraries outside the pinned lib dir $ec_lib_dir)"
    fi
    if [ "$_EC_TRUST_TRUSTED" -eq 1 ] && [ ! -f "$ec_binary" ]; then
        _EC_TRUST_TRUSTED=0
        _EC_TRUST_REASON="$ec_binary is not a regular file"
    fi
    if [ "$_EC_TRUST_TRUSTED" -eq 1 ] && ! cmp -s "$ec_binary" "$ec_src"; then
        _EC_TRUST_TRUSTED=0
        _EC_TRUST_REASON="$ec_binary differs from the project artifact $ec_src"
    fi
    if [ "$_EC_TRUST_TRUSTED" -eq 1 ] && [ -L "$ec_lib_dir/logger.sh" ]; then
        _EC_TRUST_TRUSTED=0
        _EC_TRUST_REASON="installed runtime library logger.sh ($ec_lib_dir/logger.sh) is a symlink (must be a regular file)"
    fi
    if [ "$_EC_TRUST_TRUSTED" -eq 1 ] && [ ! -f "$ec_lib_dir/logger.sh" ]; then
        _EC_TRUST_TRUSTED=0
        _EC_TRUST_REASON="installed runtime library logger.sh ($ec_lib_dir/logger.sh) is not a regular file"
    fi
    if [ "$_EC_TRUST_TRUSTED" -eq 1 ] && ! cmp -s "$ec_lib_dir/logger.sh" "$ROOT_DIR/lib/logger.sh"; then
        _EC_TRUST_TRUSTED=0
        _EC_TRUST_REASON="installed runtime library logger.sh ($ec_lib_dir/logger.sh) differs from the project artifact"
    fi
    if [ "$_EC_TRUST_TRUSTED" -eq 1 ] && [ -L "$ec_lib_dir/syscheck.sh" ]; then
        _EC_TRUST_TRUSTED=0
        _EC_TRUST_REASON="installed runtime library syscheck.sh ($ec_lib_dir/syscheck.sh) is a symlink (must be a regular file)"
    fi
    if [ "$_EC_TRUST_TRUSTED" -eq 1 ] && [ ! -f "$ec_lib_dir/syscheck.sh" ]; then
        _EC_TRUST_TRUSTED=0
        _EC_TRUST_REASON="installed runtime library syscheck.sh ($ec_lib_dir/syscheck.sh) is not a regular file"
    fi
    if [ "$_EC_TRUST_TRUSTED" -eq 1 ] && ! cmp -s "$ec_lib_dir/syscheck.sh" "$ROOT_DIR/lib/syscheck.sh"; then
        _EC_TRUST_TRUSTED=0
        _EC_TRUST_REASON="installed runtime library syscheck.sh ($ec_lib_dir/syscheck.sh) differs from the project artifact"
    fi
    # Effective-unit check (svc_owned only; runs before the on-disk
    # compare so effective-absent can waive it). All earlier checks
    # in the chain still gate it (trusted==1).
    if [ "$_EC_TRUST_TRUSTED" -eq 1 ] && [ "$svc_owned" -eq 1 ]; then
        _EC_EFFECTIVE_UNIT_DETAIL=""
        _ec_effective_unit_trusted "$ec_unit_dst" "$ec_binary battery-daemon 90" "$ec_binary battery-full" || eff_rc=$?
        _EC_TRUST_EFF_DETAIL="$_EC_EFFECTIVE_UNIT_DETAIL"
        case "$eff_rc" in
            0) ;;
            1)
                _EC_TRUST_EFF_ABSENT=1
                ;;
            *)
                _EC_TRUST_TRUSTED=0
                case "$_EC_TRUST_EFF_DETAIL" in
                    dropin)
                        _EC_TRUST_REASON="systemd effective unit for c640-battery-limit.service has drop-in override(s) (DropInPaths is non-empty)"
                        ;;
                    fragment)
                        _EC_TRUST_REASON="systemd effective unit FragmentPath does not match the installed unit $ec_unit_dst"
                        ;;
                    execstart)
                        _EC_TRUST_REASON="systemd effective ExecStart does not match expected '$ec_binary battery-daemon 90'"
                        ;;
                    execstop)
                        _EC_TRUST_REASON="systemd effective ExecStop does not match expected '$ec_binary battery-full'"
                        ;;
                    *)
                        _EC_TRUST_REASON="could not verify the systemd effective unit for c640-battery-limit.service (systemctl show failed or output unparseable)"
                        ;;
                esac
                ;;
        esac
    fi
    if [ "$_EC_TRUST_TRUSTED" -eq 1 ] && [ "$svc_owned" -eq 1 ] && [ "$_EC_TRUST_EFF_ABSENT" -eq 0 ] && ! cmp -s "$ec_unit_dst" "$ec_unit_src"; then
        _EC_TRUST_TRUSTED=0
        _EC_TRUST_REASON="installed unit file $ec_unit_dst differs from the project artifact $ec_unit_src"
    fi
    _EC_TRUST_COMPUTED=1
    return 0
}

_uninstall_ec_tools_body() {
    log_section "Uninstalling ChromeOS EC Utilities"
    # Ownership gate (#55) BEFORE executing anything. A corrupt manifest
    # fails closed with zero side effects; an absent component is a
    # no-op. R73-03 staged uninstall (Stage 6B): the stages below are
    # re-enterable, and every stage marker is consumed only by the
    # final cleanup stage, so a failure at any stage retains exactly
    # the evidence the retry needs:
    #   * "battery-full" / "battery-full-pending" (install-time):
    #     reset authorization. A service record also authorizes reset
    #     unless proven undispatched — the daemon may have
    #     changed charging state, and its ExecStop cannot be relied on
    #     (the service may already be inactive, so ExecStop might
    #     never fire). A standard install (neither evidence) resets
    #     nothing; no install path ever changed fan state, so there
    #     is no fan reset at all.
    #   * "uninstall-quiesced": the battery daemon was stopped
    #     (disable --now) or confirmed inactive, so it cannot re-apply
    #     charge limits after the reset. Written only after that step
    #     succeeds or is exempt (unit already absent) AND, when the
    #     disable/exemption ran, a strict post-quiesce re-probe
    #     verifies inactive (active/transitional/unknown refuses rc 1
    #     with no marker, so the retry re-runs the disable). With no
    #     owned service record (svc_owned=0: auth-only retry or fresh
    #     tools-only) there is no disable, so Stage 2 instead
    #     strict-probes is-active immediately before writing the
    #     marker (TOCTOU/F6) -- except the evidence-based
    #     cleanup-retry exemption below (authonly_restored_exempt),
    #     where the Stage 7-verified restore plus the completed
    #     Stage 5 rollback already prove the original state.
    #   * "uninstall-reset-done": the explicit battery-full reset was
    #     verified (rc 0) after quiesce. From the next run on, no trust
    #     re-check, disable, or reset execution happens — the binary
    #     and unit may already be rolled back or replaced.
    #   * "uninstall-daemon-reload": written before the file rollback
    #     and consumed only by the final cleanup, so a daemon-reload
    #     failure is retryable after the records are gone.
    #   * "uninstall-files-rolled-back": rollback_component finished
    #     (with the battery service record deferred via its
    #     skip-service argument, so the generic rollback can never
    #     start the project unit mid-rollback). A retry at this stage
    #     re-runs only the reload and the original-service restore.
    #   * "uninstall-service-restored" (terminal stage, R73-03B):
    #     the post-restore verbs succeeded AND the live goal was
    #     re-verified (is-active matches was_active; the unit-absent
    #     0/0 branch re-probes inactive/absent). Written BEFORE the
    #     service record is consumed, so a consume failure or crash
    #     after a successful restore leaves durable proof that the
    #     goal was reached: the next entry recognises the active
    #     original service as restored (E) — or, in the crash window
    #     between the verbs and this marker, verifies the live
    #     enabled/active goal directly (E') — instead of refusing
    #     it as a reactivated project daemon. Consumed only by the
    #     final cleanup stage.
    # The original pre-install service state (was_enabled/was_active)
    # is restored LAST, after the rollback and daemon-reload, against
    # whatever unit file the rollback left (or restored): enable or
    # disable, then start or stop. Only then is the service record
    # consumed. A legacy scope-migrated record is flagged
    # scope_migrated_unverified (R73-03A1): its was_* values came from
    # the wrong manager, so the gate right after the migration below
    # refuses the uninstall (before any other mutation) until an
    # operator confirms them as the verified pre-install SYSTEM values
    # and removes the marker. Trust (Stage 5): whenever a later stage
    # would still execute the installed binary or its unit's ExecStop (pre-disable
    # or explicit reset), the record/-x/byte-compare/effective-unit
    # checks gate it BEFORE the disable; effective-absent waives only
    # the on-disk unit compare.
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
    # R73-03A legacy scope repair, BEFORE the probe block below (so a
    # migrated record is seen by the system-scope probe) and before
    # any other mutation: a pre-explicit-scope install may have
    # recorded the battery service in user scope. rc 2 (corrupt) is
    # folded into the existing >1 refusal below; rc 0 migrates
    # user->system (single record, was_* preserved verbatim but
    # flagged scope_migrated_unverified=true — R73-03A1: the values
    # were captured from the USER manager and are not usable as the
    # pre-install SYSTEM state). An ambiguous migration (user+system
    # both present, or duplicates) refuses rc 1 here with zero
    # mutations performed.
    local user_svc_probe_rc=0 dry_svc_migrated=0
    manifest_has_service "c640-battery-limit.service" "ec" "user" || user_svc_probe_rc=$?
    if [ "$user_svc_probe_rc" -eq 0 ]; then
        local svc_migrate_rc=0
        manifest_migrate_service_scope "c640-battery-limit.service" "ec" "user" "system" || svc_migrate_rc=$?
        if [ "$svc_migrate_rc" -ne 0 ]; then
            log_error "Refusing to uninstall EC utilities: the legacy user-scope c640-battery-limit.service record cannot be migrated unambiguously (rc=$svc_migrate_rc). Recovery: manually remove the stale user-scope c640-battery-limit.service record from $MANIFEST_FILE and keep the system-scope record, then retry the uninstall."
            log_error "Uninstall incomplete; retained state will be retried (see FAIL/WARN lines above)."
            return 1
        fi
        if [ "${DRY_RUN:-0}" = "1" ]; then
            # The dry migration previews the rewrite without mutating
            # the manifest, so the system-scope probes below cannot
            # see the would-be migrated record; remember the preview
            # for the unverified gate right below (the real flip
            # would set the marker, so the dry preview refuses on
            # the would-be-migrated record instead of modelling a
            # post-migration owned flow past the gate).
            dry_svc_migrated=1
        else
            log_info "Migrated legacy user-scope c640-battery-limit.service record to system scope in $MANIFEST_FILE (scope_migrated_unverified set; original enabled/active state unverified)."
        fi
    fi
    # R73-03A1 unverified gate, after the migration and BEFORE the
    # probe block: a scope-migrated record's was_* values cannot be
    # trusted as the pre-install SYSTEM-scope state, and this
    # uninstall would eventually restore them verbatim (Stage 7).
    # Real runs probe the system-scope record (the migration above
    # just flipped and marked it; on a retry the record is already
    # system-scope and the marker is still caught) and refuse rc 1
    # before any mutation beyond the migration itself. DRY_RUN
    # previews the same refusal (rc 0, no mutation): a would-flip
    # record (dry_svc_migrated=1) counts as unverified-present
    # because the real flip would mark it, and an already-migrated
    # system record is caught by the system probe. A corrupt probe
    # (rc 2) fails closed rc 1 like every other probe here (the
    # user-probe >1 fold below is unreachable past this gate when the
    # manifest itself is corrupt, since the marker probe loads it too).
    local unverified_rc=0 unverified_present=0
    if [ "${DRY_RUN:-0}" = "1" ] && [ "$dry_svc_migrated" -eq 1 ]; then
        unverified_present=1
    else
        manifest_service_state_unverified "c640-battery-limit.service" "ec" "system" || unverified_rc=$?
        if [ "$unverified_rc" -gt 1 ]; then
            log_error "Manifest at $MANIFEST_FILE is corrupt/invalid; refusing to uninstall EC utilities (no side effects performed)."
            return 1
        fi
        if [ "$unverified_rc" -eq 0 ]; then
            unverified_present=1
        fi
    fi
    if [ "$unverified_present" -eq 1 ]; then
        if [ "${DRY_RUN:-0}" = "1" ]; then
            log_dryrun "Would REFUSE to uninstall EC utilities: the c640-battery-limit.service record is flagged scope_migrated_unverified (a legacy wrong-scope migration preserved was_enabled/was_active captured from the wrong manager, so the original pre-install SYSTEM-scope enabled/active state is unverified); verify the record in $MANIFEST_FILE, set was_enabled/was_active to the verified pre-install SYSTEM-scope values and remove scope_migrated_unverified, then retry the uninstall"
            return 0
        fi
        log_error "Refusing to uninstall EC utilities: the c640-battery-limit.service record is flagged scope_migrated_unverified (a legacy wrong-scope migration preserved was_enabled/was_active captured from the wrong manager, so the original pre-install SYSTEM-scope enabled/active state is unverified). Recovery: verify the record in $MANIFEST_FILE, set was_enabled/was_active to the verified pre-install SYSTEM-scope values, and remove scope_migrated_unverified from the record, then retry the uninstall."
        log_error "Uninstall incomplete; retained state will be retried (see FAIL/WARN lines above)."
        return 1
    fi
    local ec_binary="/usr/local/bin/c640-ec-control"
    local reset_probe_rc=0 intent_probe_rc=0 svc_probe_rc=0 pending_probe_rc=0
    local quiesced_probe_rc=0 reset_done_probe_rc=0 files_done_probe_rc=0 restored_probe_rc=0
    manifest_has_action "ec" "battery-full" || reset_probe_rc=$?
    # Stage 6A: battery-full-pending is read with the same tristate
    # and folded into reset_auth below, so a pending-only install
    # (crash between enable and the battery-full write) authorizes
    # the reset exactly like battery-full; rc 2 (corrupt)
    # fails closed like every other probe here.
    manifest_has_action "ec" "battery-full-pending" || intent_probe_rc=$?
    manifest_has_service "c640-battery-limit.service" "ec" "system" || svc_probe_rc=$?
    manifest_has_action "ec" "uninstall-daemon-reload" || pending_probe_rc=$?
    manifest_has_action "ec" "uninstall-quiesced" || quiesced_probe_rc=$?
    manifest_has_action "ec" "uninstall-reset-done" || reset_done_probe_rc=$?
    manifest_has_action "ec" "uninstall-files-rolled-back" || files_done_probe_rc=$?
    manifest_has_action "ec" "uninstall-service-restored" || restored_probe_rc=$?
    if [ "$user_svc_probe_rc" -gt 1 ] || [ "$reset_probe_rc" -gt 1 ] || [ "$intent_probe_rc" -gt 1 ] || [ "$svc_probe_rc" -gt 1 ] || [ "$pending_probe_rc" -gt 1 ] || [ "$quiesced_probe_rc" -gt 1 ] || [ "$reset_done_probe_rc" -gt 1 ] || [ "$files_done_probe_rc" -gt 1 ] || [ "$restored_probe_rc" -gt 1 ]; then
        log_error "Manifest at $MANIFEST_FILE is corrupt/invalid; refusing to uninstall EC utilities (no side effects performed)."
        return 1
    fi
    local reset_auth=0 svc_owned=0 pending_retry=0
    local quiesced=0 reset_done=0 files_done=0 restored=0
    if [ "$reset_probe_rc" -eq 0 ] || [ "$intent_probe_rc" -eq 0 ]; then reset_auth=1; fi
    if [ "$svc_probe_rc" -eq 0 ]; then svc_owned=1; fi
    # (No dry modelled-owned special case here: a dry would-flip sets
    # dry_svc_migrated, which the unverified gate above already
    # would-refused and returned on, so past that gate svc_owned is
    # only ever read from the real system probe — in DRY_RUN too.)
    if [ "$pending_probe_rc" -eq 0 ]; then pending_retry=1; fi
    if [ "$quiesced_probe_rc" -eq 0 ]; then quiesced=1; fi
    if [ "$reset_done_probe_rc" -eq 0 ]; then reset_done=1; fi
    if [ "$files_done_probe_rc" -eq 0 ]; then files_done=1; fi
    if [ "$restored_probe_rc" -eq 0 ]; then restored=1; fi
    local ec_unit_dst="${CROS_ENABLEMENT_EC_UNIT_DST:-/etc/systemd/system/c640-battery-limit.service}"
    local ec_unit_src="${CROS_ENABLEMENT_EC_UNIT_SRC:-$SCRIPT_DIR/systemd/c640-battery-limit.service}"
    local ec_src="${CROS_ENABLEMENT_EC_CONTROL_SRC:-$ROOT_DIR/scripts/c640-ec-control.sh}"
    local ec_lib_dir="${CROS_ENABLEMENT_EC_LIB_DIR:-/usr/local/lib/c640-ec}"

    # Capture the original pre-install service state at entry (the
    # record is retained until the post-restore stage consumes it, so
    # retries re-read the same pair; the post-restore stage re-probes
    # authoritatively). A service record that manifest_has_service
    # just matched must yield exactly one state here — anything else
    # is inconsistent/corrupt and fails closed before side effects.
    # (No dry user-scope read here either: the dry would-flip case
    # returned at the unverified gate above, so the only record this
    # can ever read is the system-scope one, in DRY_RUN too.)
    local orig_enabled=0 orig_active=0 orig_state_rc=0 orig_state_out="" undispatched=0
    if [ "$svc_owned" -eq 1 ]; then
        orig_state_out="$(manifest_service_state "c640-battery-limit.service" "ec" "system" ec-activation)" || orig_state_rc=$?
        if [ "$orig_state_rc" -ne 0 ]; then
            log_error "Manifest service record for c640-battery-limit.service could not be read as exactly one original state (rc=$orig_state_rc); refusing to uninstall EC utilities (no side effects performed)."
            return 1
        fi
        read -r orig_enabled orig_active undispatched <<< "$orig_state_out"
    fi
    # Legacy and ambiguous deployments may have enforced a charge limit.
    # An explicit authorization always wins over a fresh baseline.
    local need_reset=0
    if [ "$reset_auth" = 1 ]; then undispatched=0; fi
    if [ "$reset_auth" = 1 ] || { [ "$svc_owned" = 1 ] && [ "$undispatched" != 1 ]; }; then need_reset=1; fi

    # Older installers could publish the resume hook before recording
    # the service or intent. Its record warns of a possible change but
    # does not authorize a reset. Rollback may consume it before a retry.
    local sleep_dst="/usr/lib/systemd/system-sleep/c640-ec-sleep.sh"
    local hook_rc=0 hook_warning=""
    manifest_has_target "$sleep_dst" ec || hook_rc=$?
    if [ "$hook_rc" -gt 1 ]; then
        log_error "Cannot verify the EC resume hook record. Refusing to continue the EC uninstall."
        return 1
    fi
    if [ "$hook_rc" = 0 ] && [ "$svc_owned" = 0 ] && [ "$reset_auth" = 0 ] && [ "$reset_done" = 0 ]; then
        hook_warning="A legacy EC resume hook may have changed charging state. The current state is unknown. After uninstall, check charging and, if full charging is desired, run scripts/c640-ec-control.sh battery-full from a trusted checkout."
    fi
    # An executable hook conflicts with an undispatched install or a
    # completed reset. Never silently reuse stale reset evidence.
    # systemd runs as root. A user-level -x probe misses root-only 0700
    # hooks. Only ENOENT establishes absence. Reject links and stat errors.
    # d7cfe3e shipped a bounded two-second evaluation without flock.
    local path_hook_sha=97905d7f3f202fbf165a9fec7135fde9e85f0dea1fd118ba44ccd6d8d71595bb
    local legacy_hook_sha=e41d8f5e3db6bdb8b411a9483ae7168c1860ef837744e2735da679e2ded36ced
    local hook_src="$SCRIPT_DIR/systemd/c640-ec-sleep.sh"
    local main_hook_sha=d94b82b4bc27c0a2d5acb0792c09802cc8943f3f151667cd573a34f2fc938735
    _ec_check_hook() {
        local -a runner=()
        if [ "${DRY_RUN:-0}" != 1 ]; then runner=(sudo); fi
        "${runner[@]}" python3 - "$sleep_dst" "$hook_src" "$legacy_hook_sha" "$path_hook_sha" "$main_hook_sha" "$need_reset" "$1" << 'PYHOOK'
import errno, fcntl, hashlib, os, stat, sys, uuid
apply = sys.argv[7] == "apply"
try:
    fd = os.open(sys.argv[1], os.O_RDONLY | os.O_NOFOLLOW | os.O_NONBLOCK)
except FileNotFoundError:
    sys.exit(0)
try:
    if apply:
        fcntl.flock(fd, fcntl.LOCK_EX | fcntl.LOCK_NB)
except BlockingIOError:
    sys.exit("EC resume hook is busy. Retry after resume completes.")
st = os.fstat(fd)
if not stat.S_ISREG(st.st_mode) or st.st_nlink != 1:
    sys.exit(1)
with os.fdopen(fd, "rb", closefd=False) as hook:
    content = hook.read()
legacy = hashlib.sha256(content).hexdigest() in sys.argv[3:6]
if st.st_mode & 0o111:
    if not legacy:
        with open(sys.argv[2], "rb") as source:
            if content != source.read():
                sys.exit(1)
    if apply:
        os.fchmod(fd, stat.S_IMODE(st.st_mode) & ~0o111)
elif not legacy:
    sys.exit(0)
if apply:
    os.fsync(fd)
if legacy and sys.argv[6] == "1":
    # Legacy implementations cannot exclude delayed dispatch. Record
    # the boot only after disabling execution and syncing the inode.
    with open("/proc/sys/kernel/random/boot_id") as f:
        boot = uuid.UUID(f.read().strip()).bytes
    key = "user.c640_ec_disabled_boot"
    try:
        previous = os.getxattr(fd, key)
    except OSError as exc:
        if exc.errno != errno.ENODATA:
            raise
        previous = b""
    if st.st_mode & 0o111 or len(previous) != len(boot):
        if not apply:
            print("reboot")
            sys.exit(0)
        os.setxattr(fd, key, boot)
        os.fsync(fd)
        previous = boot
    if previous == boot:
        if not apply:
            print("reboot")
            sys.exit(0)
        sys.exit("Legacy EC hook disabled. Charging reset unconfirmed. Reboot and retry uninstall.")
PYHOOK
    }
    _ec_hook_state() {
        python3 - "$1" << 'PYMODE'
import os, stat, sys
try:
    st = os.lstat(sys.argv[1])
    mode = st.st_mode
except FileNotFoundError:
    print("inactive")
else:
    if not stat.S_ISREG(mode) or st.st_nlink != 1:
        sys.exit(1)
    print("executable" if mode & 0o111 else "inactive")
PYMODE
    }
    local hook_problem="" hook_check=1 hook_state=""
    # Stage 8 can consume files-done before the terminal marker. A
    # restored backup is no longer ours to disable on cleanup retries.
    if [ "$files_done" = 1 ] || { [ "$restored" = 1 ] && [ "$hook_rc" = 1 ] && [ "$reset_auth" = 0 ]; }; then
        hook_check=0
    elif [ "$pending_retry" = 1 ] && [ "$reset_done" = 1 ] && [ "$reset_auth" = 0 ] && [ "$hook_rc" = 1 ]; then
        # Stage 5 consumed the target before a group or marker failure.
        # Reset already completed and the restored original is unowned.
        hook_check=0
    elif ! hook_state="$(_ec_hook_state "$sleep_dst")"; then
        hook_problem="Cannot inspect EC resume hook $sleep_dst. Verify its type and permissions before retrying."
    fi
    if [ "$hook_state" = executable ]; then
        if [ "$undispatched" = 1 ] || [ "$reset_done" = 1 ]; then
            hook_problem="The live EC resume hook conflicts with the recorded battery stage. Disable it and verify charging manually before retrying."
        elif [ "$hook_rc" != 0 ] || [ -L "$sleep_dst" ] || [ ! -f "$sleep_dst" ]; then
            hook_problem="Cannot establish ownership of the executable EC resume hook. Inspect and disable $sleep_dst manually before retrying."
        fi
    fi
    local hook_preview=""
    if [ "$hook_check" = 1 ] && [ "$hook_rc" = 0 ] && [ -z "$hook_problem" ] \
        && { [ "$hook_state" = executable ] || { [ "$need_reset" = 1 ] && [ "$reset_done" = 0 ]; }; }; then
        if ! hook_preview="$(_ec_check_hook preview)"; then
            hook_problem="Cannot verify EC resume hook content or reboot evidence. Inspect $sleep_dst before retrying."
        elif [ "${DRY_RUN:-0}" = 1 ] && [ "$hook_state" = executable ]; then
            log_dryrun "Would disable the EC resume hook before file rollback"
        fi
    fi
    if [ -n "$hook_problem" ]; then
        if [ "${DRY_RUN:-0}" = 1 ]; then
            log_dryrun "Would REFUSE uninstall. $hook_problem"
            return 0
        fi
        log_error "$hook_problem"
        return 1
    fi

    # Stage 5 stores the identity of the file actually restored from
    # backup on the reload marker. Stage 7 copies it and both goals to
    # the restored marker before consuming the service record. Stage 8
    # removes that marker last. Never downgrade stale or malformed proof
    # to the legacy comparison, even if the new unit differs from source.
    local reload_proof="" restored_proof="" unit_proof="" proof_failed=0
    if [ "$pending_retry" = 1 ]; then
        reload_proof="$(manifest_action_evidence ec uninstall-daemon-reload)" || proof_failed=1
    fi
    if [ "$restored" = 1 ]; then
        restored_proof="$(manifest_action_evidence ec uninstall-service-restored)" || proof_failed=1
    fi
    unit_proof="${restored_proof:-$reload_proof}"
    if [ -n "$unit_proof" ]; then
        if [ -n "$reload_proof" ] && [ "$reload_proof" != "$unit_proof" ]; then
            proof_failed=1
        fi
        if [ "$svc_owned" = 0 ]; then
            # No ownership remains to issue verbs. Require the same
            # original file and both live goals, including on retries
            # with only the terminal marker left.
            if [ "$reset_auth" = 0 ] && [[ "$restored_proof" =~ ^v1:([01]):([01]): ]]; then
                orig_enabled="${BASH_REMATCH[1]}"
                orig_active="${BASH_REMATCH[2]}"
                _ec_original_goal_matches "$orig_enabled" "$orig_active" "$unit_proof" || proof_failed=1
            else
                proof_failed=1
            fi
        fi
        _ec_unit_proof_matches "$ec_unit_dst" "$unit_proof" "$orig_enabled" "$orig_active" || proof_failed=1
    fi
    if [ "$proof_failed" = 1 ]; then
        if [ "${DRY_RUN:-0}" = 1 ]; then
            log_dryrun "Would REFUSE to continue the EC uninstall because the restored unit identity or service goal could not be verified"
            return 0
        fi
        log_error "Cannot verify the restored c640-battery-limit.service identity or original service goal. Check the restored unit and live state before retrying. All markers retained."
        log_error "Uninstall incomplete; retained state will be retried (see FAIL/WARN lines above)."
        return 1
    fi

    # R73-03C live-quiescence enforcement, BEFORE the trust block:
    # a retained quiesced/reset-done/files-done stage proves the
    # daemon was quiesced/reset when the marker was written, not
    # that it still is — a reboot/restart/manual start in between
    # reactivates charging control and would be silently waved
    # through by the staged skips below. The probe is read-only
    # (safe in DRY_RUN) and runs only when a retained stage actually
    # depends on quiescence (svc_owned + any of the three markers).
    # This insertion point is deliberate: need_trust derives from
    # the local reset_done BELOW, so invalidating reset_done here
    # (pre-files) re-enables the trust check for the re-disable /
    # re-reset fall-through, while need_reset (already derived from
    # svc_owned) stays 1 even though the install-time auths were
    # consumed by the first reset. The invalidation is
    # gated on a FULL-trust preflight (see the pre-files branch):
    # discarding reset-done/quiesced before knowing the fall-through
    # trust check can pass would destroy the very evidence a later
    # inactive retry needs to drain via the reset-done bypass.
    local daemon_state="" daemon_refuse=""
    local restored_exempt=0
    _EC_TRUST_COMPUTED=0
    if [ "$undispatched" = 1 ]; then
        # Do not stop a unit we never started. Even disable --now can
        # invoke ExecStop=battery-full. A conflicting observation requires
        # investigation, never an automatic reset or silent rollback.
        if ! _ec_battery_off; then
            if [ "${DRY_RUN:-0}" = 1 ]; then
                log_dryrun "Would REFUSE to roll back an undispatched battery service without verifying it is inactive and disabled or absent"
                return 0
            fi
            log_error "Cannot verify the undispatched battery service is inactive and disabled or absent. Check its live state before retrying. All records retained."
            return 1
        fi
    elif [ "$svc_owned" -eq 1 ] && { [ "$quiesced" -eq 1 ] || [ "$reset_done" -eq 1 ] || [ "$files_done" -eq 1 ]; }; then
        _EC_BATTERY_DAEMON_STATE=""
        _ec_battery_daemon_state
        daemon_state="$_EC_BATTERY_DAEMON_STATE"
        if [ "$daemon_state" = "active" ]; then
            if [ "$files_done" -eq 1 ]; then
                # Proof survives the crash window between start and
                # marker publication, even for byte-identical originals.
                # Stage 7 can safely retry a failed enablement check for
                # this exact file. Legacy entries still require either
                # the terminal marker or matching live enablement.
                if [ "$orig_active" = 1 ] && _ec_restored_process_matches "$ec_unit_dst"; then
                    if [ -n "$unit_proof" ]; then
                        restored_exempt=1
                    elif [ ! -e "$ec_unit_dst" ] || _ec_unit_differs "$ec_unit_dst" "$ec_unit_src"; then
                        if [ "$restored" = 1 ]; then
                            restored_exempt=1
                        else
                            _ec_battery_enabled_state
                            case "$orig_enabled:$_EC_BATTERY_ENABLED_STATE" in
                                1:enabled | 0:disabled) restored_exempt=1 ;;
                            esac
                        fi
                    fi
                fi
                if [ "$restored_exempt" -eq 1 ]; then
                    if [ "${DRY_RUN:-0}" != "1" ]; then
                        log_info "c640-battery-limit.service is active at a files-rolled-back entry, but the original pre-install service was active and the restored original service was identified; skipping the reactivation refusal and pre-files invalidation — Stage 7 will re-verify the live goal before consuming the service record."
                    fi
                else
                    # The trusted binary/unit are already rolled back, so
                    # this run can neither re-disable nor re-reset: refuse
                    # BEFORE any mutation (markers/records retained) and
                    # let the operator stop the service by hand. In
                    # DRY_RUN the dry block below previews the refusal.
                    daemon_refuse="files-active"
                    if [ "${DRY_RUN:-0}" != "1" ]; then
                        log_error "Refusing to continue the EC uninstall: c640-battery-limit.service is active again after the recorded reset and file rollback (uninstall-files-rolled-back retained), but the trusted battery binary/unit have already been rolled back, so the daemon cannot be trusted-quiesced or re-reset from here. Recovery: stop the service (sudo systemctl stop c640-battery-limit.service), then retry the EC uninstall. All stage markers and records are retained; nothing was changed by this run."
                        log_error "Uninstall incomplete; retained state will be retried (see FAIL/WARN lines above)."
                        return 1
                    fi
                fi
            else
                # Pre-files reactivation: discard the stale
                # quiesce/reset evidence and fall through only if the
                # FULL trust chain that the fall-through will run
                # (post-invalidation need_trust, which is 1 here
                # because svc_owned==1) passes RIGHT NOW. Preflight
                # BEFORE invalidating is load-bearing: a partial
                # files rollback may already have consumed the
                # binary record/file (the retained reset-done is
                # then the ONLY evidence a later inactive retry can
                # drain through), and discarding it first would
                # strand the retry forever at the trust re-check —
                # with the install pending-gate also blocking the
                # redeploy recovery. On preflight failure refuse
                # rc 1 with every marker retained, mirroring the
                # files_done+active branch: stop the daemon by hand,
                # then the retry drains via the retained reset-done
                # (trust skipped, no re-reset). The computed stash
                # is reused by the main trust block (no double
                # probe). Read-only probes, safe in DRY_RUN: there
                # the refusal previews in the dry block and no
                # invalidation locals are cleared.
                local preflight_rc=0
                _ec_trust_compute "$ec_binary" "$ec_src" "$ec_lib_dir" "$ec_unit_dst" "$ec_unit_src" "$svc_owned" || preflight_rc=$?
                if [ "$preflight_rc" -ne 0 ]; then
                    log_error "Manifest at $MANIFEST_FILE is corrupt/invalid; refusing to execute $ec_binary or disable c640-battery-limit.service (no side effects performed)."
                    return 1
                fi
                if [ "$_EC_TRUST_TRUSTED" -ne 1 ]; then
                    daemon_refuse="preflight-untrusted"
                    if [ "${DRY_RUN:-0}" != "1" ]; then
                        log_error "Refusing to continue the EC uninstall: c640-battery-limit.service is active again despite a retained staged uninstall, but the trusted artifacts required to re-disable and re-reset it can no longer be verified (${_EC_TRUST_REASON}), so discarding the retained uninstall-reset-done/uninstall-quiesced evidence would strand the retry. Recovery: stop the service (sudo systemctl stop c640-battery-limit.service), then retry the EC uninstall (the retained markers let it drain via the recorded-reset bypass without re-executing the binary). All stage markers and records are retained; nothing was invalidated or changed by this run."
                        log_error "Uninstall incomplete; retained state will be retried (see FAIL/WARN lines above)."
                        return 1
                    fi
                else
                    # Preflight passed: discard the stale evidence
                    # and fall through — the main trust block reuses
                    # the stash, then disable --now and the explicit
                    # reset run again. Invalidation order is
                    # reset-done first, then quiesced, each a
                    # required write: a failure retains state rc 1,
                    # and a partially invalidated pair converges on
                    # the next entry (the surviving marker
                    # re-triggers this same gate, preflight included).
                    if [ "$reset_done" -eq 1 ]; then
                        local inv_reset_rc=0
                        manifest_remove_action "ec" "uninstall-reset-done" || inv_reset_rc=$?
                        if [ "$inv_reset_rc" -ne 0 ]; then
                            log_error "Failed to invalidate the stale uninstall-reset-done marker after detecting c640-battery-limit.service active again (rc=$inv_reset_rc); records retained for retry."
                            log_error "Uninstall incomplete; retained state will be retried (see FAIL/WARN lines above)."
                            return 1
                        fi
                        reset_done=0
                        hook_check=1
                    fi
                    if [ "$quiesced" -eq 1 ]; then
                        local inv_quiesce_rc=0
                        manifest_remove_action "ec" "uninstall-quiesced" || inv_quiesce_rc=$?
                        if [ "$inv_quiesce_rc" -ne 0 ]; then
                            log_error "Failed to invalidate the stale uninstall-quiesced marker after detecting c640-battery-limit.service active again (rc=$inv_quiesce_rc); records retained for retry."
                            log_error "Uninstall incomplete; retained state will be retried (see FAIL/WARN lines above)."
                            return 1
                        fi
                        quiesced=0
                    fi
                    log_warn "c640-battery-limit.service is active again despite a retained staged EC uninstall; discarding the stale uninstall-reset-done/uninstall-quiesced evidence and re-running quiesce (disable --now) and the battery reset from the still-deployed trusted artifacts."
                fi
            fi
        elif [ "$daemon_state" != "inactive" ]; then
            # Unknown probe output must fail closed like a corrupt
            # probe: "was quiesced" is not proof when the live state
            # cannot even be read. (In DRY_RUN the dry block previews
            # the refusal instead, mirroring the dry trust shape.)
            daemon_refuse="unknown"
            if [ "${DRY_RUN:-0}" != "1" ]; then
                log_error "Could not verify that c640-battery-limit.service is still quiesced (systemctl is-active inconclusive); refusing to continue the staged EC uninstall on stale quiesce/reset evidence. Recovery: verify quiescence with systemctl status c640-battery-limit.service; if the service is active, stop it (sudo systemctl stop c640-battery-limit.service), then retry the EC uninstall. All stage markers and records are retained; nothing was changed by this run."
                log_error "Uninstall incomplete; retained state will be retried (see FAIL/WARN lines above)."
                return 1
            fi
        fi
    fi

    # P1b auth-only quiesce gate: need_reset/trust can be required
    # via reset_auth alone (battery-full/-pending) while svc_owned==0
    # (no battery service record). The trust chain's unit checks are
    # gated on svc_owned, and Stage 2 skips the disable when
    # svc_owned==0 yet still writes the uninstall-quiesced marker --
    # so an active (or unprobeable) concurrently-running daemon
    # would be staged as quiesced and could re-apply charge limits
    # right after the explicit reset. Require the existing STRICT
    # is-active probe (same _ec_battery_daemon_state helper) to
    # verdict inactive before any marker/reset; anything else
    # refuses rc 1 retained with manual-stop recovery, mirroring
    # the live-reactivation refusals above. svc_owned==1 is
    # unchanged (its disable + strict post-quiesce re-probe owns
    # quiescence). Read-only probe, safe in DRY_RUN (the dry block
    # previews the refusal via daemon_refuse).
    # P2-1 widening: the gate must also fire on RETAINED stage
    # evidence alone. Stage 3 consumes the battery-full/-pending
    # auths right after a successful reset and writes
    # uninstall-reset-done, so a later transient Stage 4/5 failure
    # retains uninstall-quiesced + uninstall-reset-done with
    # reset_auth==0 -- the pre-widening predicate then skipped this
    # gate, Stage 5 rolled the binary/unit back under a
    # re-started daemon, and the run reported success while the
    # daemon kept enforcing limits. The quiesced/reset_done locals
    # are the existing read-only probe computations above (no
    # re-derivation); tools-only manifests with neither auth nor
    # markers stay untouched (Stage 2 below re-probes those fresh
    # entries immediately before it writes any marker).
    # A service-record-free cleanup retry must also have consumed the
    # binary record and reset authorization. For pre-evidence manifests
    # retain the stricter readable, different-unit test.
    local authonly_restored_exempt=0
    if [ "$svc_owned" -eq 0 ] && [ "$restored" -eq 1 ] && [ "$reset_auth" -eq 0 ]; then
        local authonly_bin_rc=0
        manifest_has_target "$ec_binary" "ec" || authonly_bin_rc=$?
        if [ "$authonly_bin_rc" -eq 1 ] && { [ -n "$unit_proof" ] || _ec_unit_differs "$ec_unit_dst" "$ec_unit_src"; }; then
            if ! _ec_restored_activity_verified "$ec_unit_dst"; then
                local reason="Cannot verify the restored battery service is inactive or running the original process (activity: $_EC_BATTERY_DAEMON_STATE). Stop it before retrying."
                if [ "${DRY_RUN:-0}" = 1 ]; then
                    log_dryrun "Would REFUSE to continue the EC uninstall. $reason"
                    return 0
                fi
                log_error "$reason"
                return 1
            fi
            authonly_restored_exempt=1
            if [ "${DRY_RUN:-0}" != 1 ]; then
                log_info "The binary record is consumed and the restored original service was identified: the Stage 7-verified restore and the Stage 5 rollback already completed, so cleanup can continue without stopping or disabling the original."
            fi
        fi
    fi
    if [ "$svc_owned" -eq 0 ] && [ "$authonly_restored_exempt" -eq 0 ] && { [ "$reset_auth" -eq 1 ] || [ "$reset_done" -eq 1 ] || [ "$quiesced" -eq 1 ]; }; then
        _EC_BATTERY_DAEMON_STATE=""
        _ec_battery_daemon_state
        if [ "$_EC_BATTERY_DAEMON_STATE" != "inactive" ]; then
            daemon_refuse="auth-unowned-not-inactive"
            if [ "${DRY_RUN:-0}" != "1" ]; then
                log_error "Refusing to continue the EC uninstall: a battery-full reset authorization or a retained uninstall-quiesced/uninstall-reset-done stage exists but no c640-battery-limit.service service record owns the daemon, and c640-battery-limit.service is not verified inactive (systemctl is-active verdict: ${_EC_BATTERY_DAEMON_STATE:-unknown}); without a service record this uninstall cannot disable the daemon, so it could re-apply charge limits after the reset or keep enforcing them while the binary/unit are rolled back. Recovery: stop the service (sudo systemctl stop c640-battery-limit.service), then retry the EC uninstall. All stage markers and records are retained; nothing was changed by this run."
                log_error "Uninstall incomplete; retained state will be retried (see FAIL/WARN lines above)."
                return 1
            fi
        fi
    fi

    # Final-fix (Fix 1) + Stage 5 (R73-04): binary/unit trust is
    # computed BEFORE any execution path — in particular before the
    # pre-disable below, whose ExecStop runs the installed binary as
    # root. Trust is required whenever a later stage may still
    # execute the binary via ExecStop or explicit battery-full.
    # An undispatched deployment does neither. Once uninstall-reset-done is recorded the
    # reset outcome is already recorded, so NO trust re-check runs: the
    # binary/unit may legitimately be gone or replaced by then. The
    # installed unit file is byte-compared too when svc_owned, so a
    # tampered unit cannot smuggle a foreign ExecStop past the binary
    # check, and the EFFECTIVE unit (FragmentPath / DropInPaths /
    # ExecStart / ExecStop via unprivileged `systemctl show`, see
    # _ec_effective_unit_trusted) must also match. Effective-absent
    # (systemd reports the unit could not be found) waives ONLY the
    # on-disk unit compare: binary/lib trust still gates the reset,
    # and the pre-disable exemption below handles the missing unit.
    # Read-only probes (safe in DRY_RUN): manifest record + -x +
    # byte-compare of binary, runtime libs, and (svc_owned) the
    # installed unit against this checkout, plus the effective-unit
    # show.
    local need_trust=0 trusted=1 trust_reason=""
    local ec_eff_detail=""
    if [ "$reset_done" -eq 0 ] && [ "$need_reset" -eq 1 ]; then
        need_trust=1
    fi
    if [ "$need_trust" -eq 1 ]; then
        # The FULL trust chain lives in _ec_trust_compute (one
        # computation, shared with the live-quiescence preflight).
        # When the preflight above already computed it for this
        # exact post-invalidation state, reuse the stash instead of
        # probing twice; the stash flag is reset at the
        # live-quiescence section, so a previous direct body call
        # in this process can never leak a stale result in.
        if [ "$_EC_TRUST_COMPUTED" -ne 1 ]; then
            local trust_compute_rc=0
            _ec_trust_compute "$ec_binary" "$ec_src" "$ec_lib_dir" "$ec_unit_dst" "$ec_unit_src" "$svc_owned" || trust_compute_rc=$?
            if [ "$trust_compute_rc" -ne 0 ]; then
                log_error "Manifest at $MANIFEST_FILE is corrupt/invalid; refusing to execute $ec_binary or disable c640-battery-limit.service (no side effects performed)."
                return 1
            fi
        fi
        trusted="$_EC_TRUST_TRUSTED"
        trust_reason="$_EC_TRUST_REASON"
        ec_eff_detail="$_EC_TRUST_EFF_DETAIL"
    fi

    if [ "${DRY_RUN:-0}" = "1" ]; then
        # R73-03C live-quiescence dry previews (mirroring the dry
        # trust-refusal shape below: preview lines, rc 0). The
        # pre-files active case needs a refusal line only when its
        # trust preflight fails (below): when it passes, the
        # invalidation above is a dry no-op in the manifest but the
        # cleared locals make the previews below show the re-disable
        # and re-reset. The files-done and unknown cases can neither
        # re-disable nor proceed on stale evidence.
        if [ "$daemon_refuse" = "preflight-untrusted" ]; then
            log_dryrun "Would REFUSE to continue the EC uninstall: c640-battery-limit.service is active again but the trusted artifacts required to re-disable/re-reset it can no longer be verified (${_EC_TRUST_REASON}); the retained uninstall-reset-done/uninstall-quiesced evidence would NOT be discarded — stop the service first (sudo systemctl stop c640-battery-limit.service), then retry the EC uninstall"
            return 0
        fi
        if [ "$daemon_refuse" = "files-active" ]; then
            log_dryrun "Would REFUSE to continue the EC uninstall: c640-battery-limit.service is active again after the recorded reset and file rollback (uninstall-files-rolled-back recorded) and the trusted binary has already been rolled back; stop the service first (sudo systemctl stop c640-battery-limit.service), then retry the EC uninstall"
            return 0
        fi
        if [ "$daemon_refuse" = "unknown" ]; then
            log_dryrun "Would REFUSE to continue the EC uninstall: could not verify that c640-battery-limit.service is still quiesced (systemctl is-active inconclusive); verify quiescence with systemctl status c640-battery-limit.service, stop the service if it is active (sudo systemctl stop c640-battery-limit.service), then retry the EC uninstall"
            return 0
        fi
        if [ "$daemon_refuse" = "auth-unowned-not-inactive" ]; then
            log_dryrun "Would REFUSE to continue the EC uninstall: a battery-full reset authorization or a retained uninstall-quiesced/uninstall-reset-done stage exists but no c640-battery-limit.service service record owns the daemon and it is not verified inactive (systemctl is-active verdict: ${_EC_BATTERY_DAEMON_STATE:-unknown}); stop the service first (sudo systemctl stop c640-battery-limit.service), then retry the EC uninstall"
            return 0
        fi
        if [ "$hook_preview" = reboot ]; then
            log_dryrun "A legacy EC hook requires a reboot after disabling it. Would retain records and defer reset until a later boot is verified."
            return 0
        fi
        if [ "$restored_exempt" -eq 1 ]; then
            log_dryrun "Would skip the reactivation refusal for the active c640-battery-limit.service: it is the already-restored original service (was_enabled=$orig_enabled was_active=$orig_active); Stage 7 would re-verify the live goal and only then consume the service record, without stopping the original service"
        fi
        if [ "$svc_owned" -eq 0 ] && [ "$authonly_restored_exempt" -eq 1 ]; then
            log_dryrun "Would skip the auth-only not-inactive refusal: uninstall-service-restored is retained with no service record and no battery-full authorization, the binary record is consumed and the restored original is identified, proving the Stage 7-verified restore and the Stage 5 rollback already completed; the cleanup retry would drain without stopping or disabling the restored original service"
        fi
        if [ "$undispatched" = 1 ] && [ "$quiesced" = 0 ] && ! _ec_battery_off; then
            log_dryrun "Would REFUSE to continue: cannot verify the undispatched battery service is inactive and disabled or absent immediately before recording uninstall-quiesced"
            return 0
        fi
        # F2 Stage 2 dry parity: a fresh svc_owned==0 entry with no
        # retained quiesce evidence and no exemption never reaches
        # the entry gate above (no auth, no markers), yet the real
        # Stage 2 strict-probes is-active immediately before writing
        # the uninstall-quiesced marker and refuses a non-inactive
        # daemon. Preview that refusal here so a dry run cannot
        # promise a drain the real run would refuse. The probe is
        # the same read-only helper the entry gate uses (safe in
        # DRY_RUN: unprivileged is-active, no writes or locks).
        if [ "$svc_owned" -eq 0 ] && [ "$quiesced" -eq 0 ] && [ "$authonly_restored_exempt" -eq 0 ]; then
            _EC_BATTERY_DAEMON_STATE=""
            _ec_battery_daemon_state
            if [ "$_EC_BATTERY_DAEMON_STATE" != "inactive" ]; then
                log_dryrun "Would REFUSE to continue the EC uninstall: c640-battery-limit.service is not verified inactive immediately before recording the uninstall-quiesced marker (systemctl is-active verdict: ${_EC_BATTERY_DAEMON_STATE:-unknown}; expected strict inactive) and no service record owns the daemon, so this uninstall cannot disable it; stop the service first (sudo systemctl stop c640-battery-limit.service), then retry the EC uninstall"
                return 0
            fi
        fi
        if [ "$need_trust" -eq 1 ] && [ "$trusted" -eq 0 ]; then
            log_dryrun "Would REFUSE to disable c640-battery-limit.service or execute $ec_binary (untrusted artifacts: ${trust_reason}); nothing would execute"
            if [ "$ec_eff_detail" = "dropin" ]; then
                # Mirror the real-path recovery split below: with a
                # retained uninstall stage marker the install
                # pending-gate blocks ./ec/install-ec.sh redeploys, so
                # the artifacts must be restored manually instead.
                if [ "$quiesced" -eq 1 ] || [ "$pending_retry" -eq 1 ] || [ "$files_done" -eq 1 ]; then
                    log_dryrun "Would refuse because of systemd drop-in override(s): remove $(dirname "$ec_unit_dst")/c640-battery-limit.service.d/*, daemon-reload, manually restore the matching binary/unit files from this checkout, then retry the EC uninstall"
                else
                    log_dryrun "Would refuse because of systemd drop-in override(s): remove $(dirname "$ec_unit_dst")/c640-battery-limit.service.d/* and redeploy via ./ec/install-ec.sh, then retry"
                fi
            fi
            # Mirror the daemon-refusal dry previews above: the real
            # trust gate refuses here, so no later Would-restore /
            # Would-record steps would be reached.
            return 0
        elif [ "$reset_done" -eq 1 ] || [ "$files_done" -eq 1 ]; then
            log_dryrun "Would skip c640-battery-limit.service pre-disable (staged uninstall already past quiesce/reset; uninstall-reset-done recorded)"
        elif [ "$quiesced" -eq 1 ]; then
            log_dryrun "Would skip c640-battery-limit.service pre-disable (already quiesced by a previous uninstall attempt)"
        elif [ "$undispatched" = 1 ]; then
            log_dryrun "Would skip service commands because activation was never dispatched"
        elif [ "$svc_owned" -eq 1 ]; then
            log_dryrun "Would disable --now c640-battery-limit.service (project ec system-scope service record; verified binary/unit, ExecStop runs battery-full as first pass)"
        else
            log_dryrun "Would skip c640-battery-limit.service pre-disable (no project service record)"
        fi
        if [ "$reset_done" -eq 1 ]; then
            log_dryrun "Would skip EC hardware reset (reset outcome already recorded as uninstall-reset-done)"
        elif [ "$need_reset" -eq 1 ]; then
            if [ "$trusted" -eq 0 ]; then
                log_dryrun "Would refuse EC hardware reset (untrusted artifacts: ${trust_reason})"
            else
                log_dryrun "Would run: $ec_binary battery-full (verified project artifact: ec record + byte-compare with this checkout)"
            fi
        else
            log_dryrun "Would skip EC hardware reset (no battery-full/battery-full-pending authorization recorded)"
            if [ -n "$hook_warning" ]; then log_dryrun "$hook_warning"; fi
        fi
        if [ "$pending_retry" -eq 1 ]; then
            log_dryrun "Would retry the pending EC daemon-reload from a previous incomplete uninstall"
        fi
        if [ "$svc_owned" -eq 1 ]; then
            log_dryrun "Would restore the original c640-battery-limit.service state after the file rollback (was_enabled=$orig_enabled was_active=$orig_active), re-verify the live goal (is-enabled and is-active match the recorded goal, or an absent unit is strictly inactive for a disabled+inactive goal), record the uninstall-service-restored marker, and only then consume its service record"
        fi
        log_dryrun "Would record the staged ec uninstall markers (uninstall-quiesced, uninstall-reset-done, uninstall-daemon-reload, uninstall-files-rolled-back, uninstall-service-restored as applicable), roll back ec records with the battery service restore deferred, remove plugdev membership, run systemctl daemon-reload, restore the original battery service state, and consume the markers"
        return 0
    fi
    if [ "$pending_retry" -eq 1 ]; then
        log_info "Previous EC uninstall left a pending daemon-reload; retrying the staged steps not yet recorded (already-staged steps are not repeated)."
    fi
    if [ "$reset_done" -eq 1 ]; then
        log_info "Previous EC uninstall already recorded the battery reset outcome (uninstall-reset-done); skipping trust re-check, service disable and reset execution."
    fi

    # Stage 1 (trust gate): untrusted artifacts abort BEFORE any
    # disable/execute — the pre-disable's ExecStop would otherwise run
    # the untrusted binary (or a tampered unit's ExecStop) as root.
    # Nothing is consumed: the live-quiescence preflight guarantees
    # the active-retry path reaches here only with a passing trust
    # stash, so this abort never follows an invalidation. Skipped
    # entirely once uninstall-reset-done is recorded (need_trust==0
    # then): no later stage executes the binary, so a
    # missing/tampered binary or unit cannot strand the retry.
    if [ "$need_trust" -eq 1 ] && [ "$trusted" -eq 0 ]; then
        log_error "Refusing to disable c640-battery-limit.service or execute $ec_binary: not verified project artifacts (${trust_reason}). Nothing was executed; EC battery state may not have been reset."
        # The redeploy recovery is only reachable when no uninstall
        # stage marker is retained yet: with quiesced/daemon-reload/
        # files markers present, the install pending-gate refuses
        # ./ec/install-ec.sh until the uninstall finishes, so the
        # artifacts must be restored manually instead.
        if [ "$quiesced" -eq 1 ] || [ "$pending_retry" -eq 1 ] || [ "$files_done" -eq 1 ]; then
            log_error "Recovery: an EC uninstall is already pending (retained stage markers), so ./ec/install-ec.sh is gated until it finishes and cannot redeploy these artifacts; manually restore the matching binary and unit files from this checkout, then retry the uninstall. To reset charging state only, run scripts/c640-ec-control.sh battery-full directly from a trusted checkout."
        else
            log_error "Recovery: redeploy the matching binary and unit from this checkout via ./ec/install-ec.sh (with --enable-battery-limit for the unit), then retry the uninstall. To reset charging state only, run scripts/c640-ec-control.sh battery-full directly from a trusted checkout."
        fi
        if [ "$ec_eff_detail" = "dropin" ]; then
            if [ "$quiesced" -eq 1 ] || [ "$pending_retry" -eq 1 ] || [ "$files_done" -eq 1 ]; then
                log_error "Recovery: remove systemd drop-in override(s) under $(dirname "$ec_unit_dst")/c640-battery-limit.service.d/* (e.g. remove $(dirname "$ec_unit_dst")/c640-battery-limit.service.d/*), daemon-reload, manually restore the matching binary/unit files from this checkout, and retry the uninstall."
            else
                log_error "Recovery: remove systemd drop-in override(s) under $(dirname "$ec_unit_dst")/c640-battery-limit.service.d/* (e.g. remove $(dirname "$ec_unit_dst")/c640-battery-limit.service.d/*), daemon-reload, and redeploy via ./ec/install-ec.sh, then retry the uninstall."
            fi
        fi
        log_error "Uninstall incomplete; retained state will be retried (see FAIL/WARN lines above)."
        return 1
    fi

    # Preserve the target and backup record for Stage 5. The non-executable
    # mode persists across interruption, even before quiesced is recorded.
    if [ "$hook_check" = 1 ] && ! hook_state="$(_ec_hook_state "$sleep_dst")"; then
        log_error "Cannot verify the EC resume hook before quiescing."
        return 1
    fi
    # chmod alone cannot prove that a legacy evaluation has drained.
    # Recheck owned inert hooks on each retry that still needs a reset.
    if [ "$hook_state" = executable ] || { [ "$hook_check" = 1 ] && [ "$hook_rc" = 0 ] \
        && [ "$need_reset" = 1 ] && [ "$reset_done" = 0 ]; }; then
        if [ "$hook_rc" != 0 ] || [ "$undispatched" = 1 ] || [ "$reset_done" = 1 ] \
            || ! _ec_check_hook apply; then
            log_error "Cannot disable the EC resume hook or confirm it has stopped. Records retained for retry."
            return 1
        fi
        if ! hook_state="$(_ec_hook_state "$sleep_dst")" || [ "$hook_state" != inactive ]; then
            log_error "Cannot verify the EC resume hook is disabled. Refusing to reset charging."
            return 1
        fi
    fi

    # Stage 2 (quiesce): stop the battery daemon so its loop
    # cannot re-apply charge limits after the explicit reset below
    # (its ExecStop also runs battery-full as a first pass).
    # Reaching the disable with svc_owned==1 implies trust was proven
    # above, so the ExecStop binary/unit are verified project files.
    # An uninstall-reset-done (or finished file rollback) is
    # downstream of quiesce by construction: never disable again from
    # there — the binary may already be gone. The marker write is
    # REQUIRED: on failure nothing is consumed and the retry re-runs
    # the idempotent disable (the binary is still present because the
    # files have not been rolled back yet).
    if [ "$quiesced" -eq 0 ]; then
        local quiesce_probe_needed=0
        if [ "$undispatched" = 1 ]; then
            log_info "Skipping service pre-disable because activation was never dispatched."
            # An independent start or enable can invalidate the entry probe.
            if ! _ec_battery_off; then
                log_error "Cannot verify the undispatched battery service is inactive and disabled or absent immediately before recording uninstall-quiesced. Check its live state before retrying. All records retained."
                return 1
            fi
        elif [ "$svc_owned" -eq 1 ] && [ "$reset_done" -eq 0 ] && [ "$files_done" -eq 0 ]; then
            local disable_rc=0 disable_err="" disable_detail="" disable_detail_unavailable=0
            local disable_err_file=""
            quiesce_probe_needed=1
            # LC_ALL=C must reach systemctl itself: `sudo env LC_ALL=C …`
            # (a prefix on sudo would be stripped by env_reset). The
            # unit-absent exemption is the anchored full-line matcher from
            # lib/backup.sh, scoped to exactly this pre-disable step.
            # Capture stderr to a temp file (mktemp creates it 0600),
            # like Stage 3, instead of a variable: the rc is preserved
            # explicitly and only a bounded first-300-bytes read is ever
            # flattened/logged. Flattening mirrors _result_disp in
            # scripts/c640-ec-control.sh: every non-printable byte
            # (C0 controls incl. BEL/BS/VT/FF, DEL, CR/LF/TAB, ESC) and
            # every literal backslash becomes "_", so through
            # log_error's `echo -e` the detail stays exactly one inert
            # log line. The matcher read is likewise bounded (a legit
            # unit-absent line is far shorter than 300 bytes; NULs are
            # dropped before capture so they cannot upset it). If
            # mktemp fails, stderr is discarded, the failure path logs
            # one generic detail-unavailable line, and rc semantics
            # (disable rc, fail-closed) are unchanged.
            disable_err_file="$(mktemp 2> /dev/null)" || disable_err_file=""
            if [ -n "$disable_err_file" ]; then
                sudo env LC_ALL=C systemctl disable --now c640-battery-limit.service 2> "$disable_err_file" > /dev/null || disable_rc=$?
                if [ "$disable_rc" -ne 0 ]; then
                    disable_err="$(head -c 300 -- "$disable_err_file" 2> /dev/null | tr -d '\000' || true)"
                    disable_detail="$(head -c 300 -- "$disable_err_file" 2> /dev/null | LC_ALL=C tr -c '[:print:]' '_' 2> /dev/null | LC_ALL=C tr '\\' '_' 2> /dev/null || true)"
                fi
                rm -f -- "$disable_err_file" || true
            else
                disable_detail_unavailable=1
                sudo env LC_ALL=C systemctl disable --now c640-battery-limit.service 2> /dev/null > /dev/null || disable_rc=$?
            fi
            if [ "$disable_rc" -ne 0 ]; then
                if [ "$disable_rc" -eq 1 ] && systemctl_stderr_unit_absent "c640-battery-limit.service" "$disable_err" "disable"; then
                    log_info "c640-battery-limit.service pre-disable: unit file does not exist; nothing for this step to disable (the post-restore stage applies the same goal-achieved rule for a disabled+inactive original unit)."
                else
                    log_error "Failed to disable c640-battery-limit.service (rc=$disable_rc)."
                    if [ "$disable_detail_unavailable" -eq 1 ]; then
                        log_error "c640-battery-limit.service disable error output unavailable (temporary capture file could not be created)"
                    elif [ -n "$disable_detail" ]; then
                        log_error "c640-battery-limit.service disable error output: $disable_detail"
                    fi
                    log_error "Uninstall incomplete; retained state will be retried (see FAIL/WARN lines above)."
                    return 1
                fi
            fi
        elif [ "$svc_owned" -eq 0 ]; then
            log_info "c640-battery-limit.service has no service record owning it in this uninstall (no project service record; a record-consumed retry or a foreign/pre-existing unit is not owned here); skipping service disable."
            # Stage C TOCTOU/F6 re-probe: with no owned record there
            # is no disable to quiesce with, yet this branch still
            # writes the uninstall-quiesced marker below. The entry
            # auth-only gate probed is-active BEFORE the trust
            # compute, so a daemon (re)started in that window would
            # be staged as quiesced with no re-probe; and a fresh
            # tools-only entry (no auth, no markers) never probed at
            # all. Arm the SAME strict probe the owned path uses
            # (quiesce_probe_needed below): it runs immediately
            # before the marker write, with nothing between the
            # probe and the write except the write itself. The sole
            # exception is the evidence-based exemption above
            # (authonly_restored_exempt): there the quiesce
            # marker is only being re-recorded for the Stage 8
            # drain of an already-restored original, so probing
            # would re-brick the cleanup retry. (In the earliest
            # Stage 8 window quiesced is still retained and this
            # branch is not reached; in later windows Stage 8
            # has consumed it, so this branch IS reached and the
            # exemption is what disarms the probe.)
            if [ "$authonly_restored_exempt" -eq 0 ]; then
                quiesce_probe_needed=1
            fi
        else
            log_info "Skipping service pre-disable: staged uninstall is already past the quiesce stage."
        fi
        # R73-03B post-quiesce re-verify: only when the disable above
        # actually ran (rc 0) or its unit-absent exemption was claimed
        # (svc_owned=1 && reset_done=0 && files_done=0 — the same
        # branch that set quiesce_probe_needed), or when the
        # svc_owned=0 branch above armed it (Stage C TOCTOU/F6: no
        # disable ran there, so the probe is the only quiescence
        # evidence for the marker about to be written). Require the
        # STRICT inactive verdict before the quiesced marker is
        # written: a disable reported success (or exempted) while the
        # daemon is in fact active, transitional, or unprobeable must
        # not be staged as done — rc 1 with all records retained and
        # NO marker, so the retry re-runs the disable (owned) or
        # re-probes after the operator stops the daemon (unowned).
        # Read-only probe (unprivileged is-active, never sudo).
        if [ "$quiesce_probe_needed" -eq 1 ]; then
            _EC_BATTERY_DAEMON_STATE=""
            _ec_battery_daemon_state
            if [ "$_EC_BATTERY_DAEMON_STATE" != "inactive" ]; then
                if [ "$svc_owned" -eq 1 ]; then
                    log_error "c640-battery-limit.service is not verified quiesced after the pre-disable (systemctl is-active verdict: ${_EC_BATTERY_DAEMON_STATE:-unknown}; expected strict inactive); refusing to record the uninstall-quiesced marker. Records retained for retry (the retry re-runs the disable)."
                else
                    log_error "c640-battery-limit.service is not verified inactive immediately before recording the uninstall-quiesced marker (systemctl is-active verdict: ${_EC_BATTERY_DAEMON_STATE:-unknown}; expected strict inactive) and no service record owns the daemon, so this uninstall cannot disable it; refusing to stage the daemon as quiesced. Recovery: stop the service (sudo systemctl stop c640-battery-limit.service), then retry the EC uninstall. Records retained for retry; no marker was written. Warning: this uninstaller will not restart the service (no service record owns it); if it is a foreign/pre-existing service, restart it manually. Its enabled state is untouched, so a boot-enabled unit will return at boot where applicable."
                fi
                log_error "Uninstall incomplete; retained state will be retried (see FAIL/WARN lines above)."
                return 1
            fi
        fi
        local quiesce_marker_rc=0
        manifest_add_action "ec" "uninstall-quiesced" || quiesce_marker_rc=$?
        if [ "$quiesce_marker_rc" -ne 0 ]; then
            log_error "Failed to record the uninstall-quiesced marker (rc=$quiesce_marker_rc); records retained for retry."
            log_error "Uninstall incomplete; retained state will be retried (see FAIL/WARN lines above)."
            return 1
        fi
        quiesced=1
    else
        log_info "Skipping service pre-disable: battery service already quiesced by a previous uninstall attempt."
    fi

    # Stage 3 (reset): request the charging reset with the verified
    # project binary BEFORE any record is consumed (trust was proven
    # above, before the pre-disable). Only c640-ec-control's DONE rc
    # (0) counts — FAIL (1) and UNSUPPORTED (2) both abort with
    # everything retained for a retry; the retry re-enters at the
    # quiesced stage (trust required again, disable skipped) and
    # re-runs the reset. On rc 0 the uninstall-reset-done marker is
    # recorded FIRST (required), then the install-time authorizations
    # are consumed (required, before any file is touched): a consume
    # failure aborts with files untouched, and the retry enters at
    # the reset-done stage and re-attempts the consume before
    # anything else. A standard install (need_reset==0) records no
    # reset-done marker: there was no reset to record.
    if [ "$reset_done" -eq 1 ]; then
        if [ "$files_done" -eq 0 ]; then
            # Reset-done entry: consume any lingering install-time
            # authorizations first (required). Once the files are
            # rolled back the final cleanup consumes remnants instead.
            local auth_consume_rc=0 auth_pending_consume_rc=0
            manifest_remove_action "ec" "battery-full" || auth_consume_rc=$?
            if [ "$auth_consume_rc" -ne 0 ]; then
                log_error "Failed to consume the battery-full reset authorization after the recorded reset (rc=$auth_consume_rc); records retained for retry."
                log_error "Uninstall incomplete; retained state will be retried (see FAIL/WARN lines above)."
                return 1
            fi
            manifest_remove_action "ec" "battery-full-pending" || auth_pending_consume_rc=$?
            if [ "$auth_pending_consume_rc" -ne 0 ]; then
                log_error "Failed to consume the battery-full-pending reset intent after the recorded reset (rc=$auth_pending_consume_rc); records retained for retry."
                log_error "Uninstall incomplete; retained state will be retried (see FAIL/WARN lines above)."
                return 1
            fi
        fi
        local reset_evidence="" reset_evidence_rc=0
        reset_evidence="$(manifest_action_evidence ec uninstall-reset-done)" || reset_evidence_rc=$?
        if [ "$reset_evidence_rc" -ne 0 ]; then
            log_error "Cannot read the recorded reset outcome; records retained for retry."
            return 1
        fi
        case "$reset_evidence" in verified | accepted) ;; *) reset_evidence=unknown ;; esac
        log_info "Skipping EC hardware reset: uninstall-reset-done already recorded (outcome: $reset_evidence)."
    elif [ "$need_reset" -eq 1 ]; then
        local battery_rc=0
        local battery_err_file="" battery_detail="" battery_detail_unavailable=0 reset_outcome=unknown
        # Capture stderr to a file (not a command substitution) so
        # the binary rc is preserved exactly and NUL/newline bytes
        # in its output cannot mangle or inject into the log. Only
        # the failure path logs anything: bounded BEFORE flattening
        # to the first 300 bytes (lib/backup.sh head -c style),
        # then flattened exactly like _result_disp in
        # scripts/c640-ec-control.sh -- every non-printable byte
        # (C0 controls incl. BEL/BS/VT/FF, DEL, CR/LF/TAB, ESC) and
        # every literal backslash becomes "_" -- which carries the
        # RESULT detail line as one inert line (log_error's
        # `echo -e` can neither manufacture new lines from it nor
        # emit terminal escapes). On success an explicit outcome line
        # distinguishes sysfs verification from ectool acceptance. If
        # mktemp fails, fall back to discarding stderr exactly as
        # before and log one generic detail-unavailable line on
        # failure (mirroring Stage 2) -- rc semantics never change.
        battery_err_file="$(mktemp 2> /dev/null)" || battery_err_file=""
        if [ -n "$battery_err_file" ]; then
            C640_EC_REPORT_OUTCOME=1 "$ec_binary" battery-full 2> "$battery_err_file" || battery_rc=$?
            if [ "$battery_rc" -eq 0 ]; then
                if grep -Fxq "C640_RESET_OUTCOME=verified" "$battery_err_file"; then
                    reset_outcome=verified
                elif grep -Fxq "C640_RESET_OUTCOME=accepted" "$battery_err_file"; then reset_outcome=accepted; fi
            fi
            if [ "$battery_rc" -ne 0 ]; then
                battery_detail="$(head -c 300 -- "$battery_err_file" 2> /dev/null | LC_ALL=C tr -c '[:print:]' '_' 2> /dev/null | LC_ALL=C tr '\\' '_' 2> /dev/null || true)"
            fi
            # rc-guarded so a bare rm failure under the caller's
            # errexit cannot abort mid-Stage-3 here, skipping the
            # failure logging below / the reset-done marker.
            rm -f -- "$battery_err_file" || true
        else
            battery_detail_unavailable=1
            "$ec_binary" battery-full 2> /dev/null || battery_rc=$?
        fi
        if [ "$battery_rc" -ne 0 ]; then
            log_error "c640-ec-control battery-full failed (rc=$battery_rc); EC battery state may not have been reset. Records retained for retry."
            if [ "$battery_detail_unavailable" -eq 1 ]; then
                log_error "c640-ec-control battery-full output unavailable (temporary capture file could not be created)"
            elif [ -n "$battery_detail" ]; then
                log_error "c640-ec-control battery-full output: $battery_detail"
            fi
            log_error "Uninstall incomplete; retained state will be retried (see FAIL/WARN lines above)."
            return 1
        fi
        local reset_done_rc=0
        manifest_add_action "ec" "uninstall-reset-done" "$reset_outcome" || reset_done_rc=$?
        if [ "$reset_done_rc" -ne 0 ]; then
            log_error "Failed to record the uninstall-reset-done marker after a successful reset (rc=$reset_done_rc); records retained for retry."
            log_error "Uninstall incomplete; retained state will be retried (see FAIL/WARN lines above)."
            return 1
        fi
        reset_done=1
        log_info "Battery reset outcome: $reset_outcome (accepted-only and unknown outcomes are not read-back verified)."
        # Consume the install-time authorizations only now that the
        # reset succeeded AND reset-done is durable. Stage 6A:
        # consume battery-full-pending too (both markers authorize
        # identically; a remove of an absent marker is an idempotent
        # rc 0). A failed consume aborts BEFORE rollback with
        # everything retained — the next run re-enters at reset-done
        # and re-attempts the consume first.
        local consume_rc=0 intent_consume_rc=0
        manifest_remove_action "ec" "battery-full" || consume_rc=$?
        if [ "$consume_rc" -ne 0 ]; then
            log_error "Failed to consume the battery-full reset authorization after a successful reset (rc=$consume_rc); records retained for retry."
            log_error "Uninstall incomplete; retained state will be retried (see FAIL/WARN lines above)."
            return 1
        fi
        manifest_remove_action "ec" "battery-full-pending" || intent_consume_rc=$?
        if [ "$intent_consume_rc" -ne 0 ]; then
            log_error "Failed to consume the battery-full-pending reset intent after a successful reset (rc=$intent_consume_rc); records retained for retry."
            log_error "Uninstall incomplete; retained state will be retried (see FAIL/WARN lines above)."
            return 1
        fi
    elif [ "$undispatched" = 1 ]; then
        log_info "Skipping EC hardware reset because battery service activation was never dispatched."
    else
        log_info "Skipping EC hardware reset: no battery-full/battery-full-pending reset authorization pending and no battery service record."
        if [ -n "$hook_warning" ]; then log_warn "$hook_warning"; fi
    fi

    # Stage 4 (REQUIRED write): the daemon-reload retry marker,
    # durable BEFORE rollback_component consumes the records it
    # protects. Idempotent when a previous attempt already wrote it.
    if [ "$pending_retry" -eq 0 ]; then
        local marker_rc=0
        manifest_add_action "ec" "uninstall-daemon-reload" || marker_rc=$?
        if [ "$marker_rc" -ne 0 ]; then
            log_error "Failed to record the EC daemon-reload retry marker (rc=$marker_rc); refusing to consume EC records before the marker is durable."
            log_error "Uninstall incomplete; retained state will be retried (see FAIL/WARN lines above)."
            return 1
        fi
        pending_retry=1
    fi

    # Stage 5 (files): rollback_component with the battery service
    # DEFERRED (skip-service): the generic rollback restores files
    # only and must never run enable/disable/start/stop for the
    # battery unit — a `start` there would restart OUR unit (or the
    # restored original) before the post-restore stage owns it, and
    # consuming the service record there would strand the
    # post-restore stage. Group removal keeps its historical
    # position: immediately after the rollback attempt (its udev-rule
    # reference check is accurate only once the rules are gone) and
    # before the daemon-reload; a group failure folds exactly like a
    # rollback failure. On either failure the daemon-reload is still
    # attempted (best-effort refresh of the unit cache) and its rc is
    # folded into the log/result, but NO post-restore verb runs, no
    # stage marker is consumed, and the outcome is reported by the
    # guarded tail below with rollback_rc=1. On success the
    # files-rolled-back marker is REQUIRED before proceeding; a
    # failed write aborts retained, and the retry re-runs the
    # idempotent rollback (records already consumed => rc 0) and
    # records the marker then. With `set -e` an unguarded rollback
    # call would abort here and skip the group removal and reload;
    # capture the rc instead.
    local rollback_rc=0
    if [ "$files_done" -eq 0 ]; then
        local files_rc=0 group_rc=0
        local deferred_unit=""
        if [ "$svc_owned" = 1 ]; then deferred_unit="$ec_unit_dst"; fi
        rollback_component "ec" "c640-battery-limit.service@system" "" "$deferred_unit" || files_rc=$?
        # gpasswd -d failure is reported by the helper as rc 1; capture it
        # here so `set -e` does not skip the daemon-reload below, then fold.
        remove_group_membership "plugdev" "$(get_real_user)" "ec" || group_rc=$?
        if [ "$files_rc" -ne 0 ] || [ "$group_rc" -ne 0 ]; then
            if [ "$files_rc" -ne 0 ]; then
                log_error "EC file rollback failed (rc=$files_rc); retaining all stage markers and the battery service record for retry (original service state NOT restored)."
            fi
            if [ "$group_rc" -ne 0 ]; then
                log_error "EC group membership removal failed (rc=$group_rc); retaining all stage markers for retry."
            fi
            local files_reload_rc=0
            sudo systemctl daemon-reload || files_reload_rc=$?
            if [ "$files_reload_rc" -ne 0 ]; then
                log_error "systemctl daemon-reload failed (rc=$files_reload_rc); the EC uninstall retry marker is retained so a re-run retries the reload."
            fi
            rollback_rc=1
        else
            local files_marker_rc=0
            manifest_add_action "ec" "uninstall-files-rolled-back" || files_marker_rc=$?
            if [ "$files_marker_rc" -ne 0 ]; then
                log_error "Failed to record the uninstall-files-rolled-back marker (rc=$files_marker_rc); records retained for retry."
                log_error "Uninstall incomplete; retained state will be retried (see FAIL/WARN lines above)."
                return 1
            fi
            files_done=1
        fi
    fi

    if [ "$rollback_rc" -eq 0 ]; then
        # Stage 6 (reload, REQUIRED): a failure is rc 1 with every
        # marker retained, so a re-run retries exactly this reload at
        # the files-done entry (the rollback is NOT re-run). The
        # daemon-reload marker itself is consumed only by the final
        # cleanup stage, after the post-restore restore below.
        local reload_rc=0
        sudo systemctl daemon-reload || reload_rc=$?
        if [ "$reload_rc" -ne 0 ]; then
            log_error "systemctl daemon-reload failed (rc=$reload_rc); the EC uninstall retry marker is retained so a re-run retries the reload."
            log_error "Uninstall incomplete; retained state will be retried (see FAIL/WARN lines above)."
            return 1
        fi

        # Stage 7 (post-restore service): restore the ORIGINAL
        # pre-install enabled/active state against whatever unit file
        # the rollback left (or restored from backup), in
        # enable/disable-then-start/stop order, live-re-verify the
        # goal, record the durable uninstall-service-restored marker,
        # and only then consume the service record. This runs
        # strictly AFTER the files rollback and reload, so a `start`
        # can only ever act on the restored original unit — never on
        # the project unit mid-rollback. An absent record means a
        # previous attempt already consumed it (goal achieved); a
        # corrupt probe fails closed retained. With no unit file, a
        # disabled+inactive original goal is achieved once strict
        # probes verify inactive and disabled/absent (marker +
        # consume); an enabled/active original cannot be restored
        # from nothing — retain everything with explicit recovery
        # guidance and never write the marker there. The unit-absent
        # exemption applies per verb only when that verb's original
        # target is the off state (was_enabled==0 for disable,
        # was_active==0 for stop) and systemctl's exact unit-absent
        # wording matches. E/E' entries (restored_exempt, see the
        # live-quiescence gate) re-verify the full live goal
        # (active AND enabled per the original): if it still matches
        # the verbs are skipped entirely — the original service was
        # already restored and must not be stopped or re-reset; if it
        # no longer matches, the idempotent verb pair re-runs (for an
        # originally-active service that is enable/start, which never
        # stops the original) and the normal verify+marker+consume
        # tail applies.
        local svc_state_rc=0 svc_state_out=""
        svc_state_out="$(manifest_service_state "c640-battery-limit.service" "ec" "system")" || svc_state_rc=$?
        if [ "$svc_state_rc" -eq 1 ]; then
            # A cleanup retry can pass through another rollback and
            # reload. Check again immediately before draining proof.
            if [ "$svc_owned" = 1 ]; then
                log_error "Battery service record disappeared before restore. Cleanup markers retained."
                return 1
            fi
            if [ -n "$unit_proof" ]; then
                if ! _ec_unit_proof_matches "$ec_unit_dst" "$unit_proof" "$orig_enabled" "$orig_active" \
                    || ! _ec_original_goal_matches "$orig_enabled" "$orig_active" "$unit_proof"; then
                    log_error "Cannot verify the restored c640-battery-limit.service after reload. Cleanup markers retained for retry."
                    return 1
                fi
            elif [ "$authonly_restored_exempt" = 1 ]; then
                if ! _ec_unit_differs "$ec_unit_dst" "$ec_unit_src" || ! _ec_restored_activity_verified "$ec_unit_dst"; then
                    log_error "Cannot verify the legacy restored battery service after reload. Cleanup markers retained for retry."
                    return 1
                fi
            fi
            log_info "No battery service record remains to restore."
        elif [ "$svc_state_rc" -ne 0 ]; then
            log_error "Manifest service record for c640-battery-limit.service is corrupt/invalid (rc=$svc_state_rc); refusing to restore its original state. Records retained for retry."
            log_error "Uninstall incomplete; retained state will be retried (see FAIL/WARN lines above)."
            return 1
        else
            local post_enabled=0 post_active=0
            read -r post_enabled post_active <<< "$svc_state_out"
            # Re-read after the file transaction, before running any
            # restore verbs. Never adopt a replacement as the original.
            if ! reload_proof="$(manifest_action_evidence ec uninstall-daemon-reload)" \
                || { [ -n "$unit_proof" ] && [ "$unit_proof" != "$reload_proof" ]; } \
                || { [ -n "$reload_proof" ] && ! _ec_unit_proof_matches "$ec_unit_dst" "$reload_proof" "$post_enabled" "$post_active"; }; then
                log_error "Cannot verify the restored c640-battery-limit.service identity and goal before restore. Records retained for retry."
                return 1
            fi
            local post_goal_verified=0
            # Older interrupted rollbacks may have restored a mask
            # before the reload marker carried unit identity. Bind
            # only an exact /dev/null link, never a special referent.
            if [ -z "$reload_proof" ] && [ -L "$ec_unit_dst" ] && [ ! -f "$ec_unit_dst" ]; then
                local legacy_identity=""
                if ! legacy_identity="$(manifest_unit_identity "$ec_unit_dst")" || [[ "$legacy_identity" != mask:* ]]; then
                    log_error "Cannot verify the legacy c640-battery-limit.service symlink. Records retained for retry."
                    return 1
                fi
                reload_proof="v1:$post_enabled:$post_active:$legacy_identity"
                manifest_add_action ec uninstall-daemon-reload "$reload_proof" || return 1
            fi
            if [[ "$reload_proof" = v1:*:mask:* ]]; then
                # Never start, stop, disable or unmask a restored mask.
                if ! _ec_original_goal_matches "$post_enabled" "$post_active" "$reload_proof"; then
                    log_error "Cannot verify the original c640-battery-limit.service mask. Expected a disabled, inactive goal and live masked, inactive state. Records retained for retry."
                    return 1
                fi
                post_goal_verified=1
                log_info "Verified the original c640-battery-limit.service mask and inactive state. Skipping service commands."
            elif [ "$restored_exempt" -eq 1 ]; then
                # E/E' already-restored verification: probe BOTH live
                # dimensions against the recorded original goal. A
                # full match skips the verbs (already restored; MUST
                # NOT stop the original, and no reset runs from this
                # stage in any case); any mismatch falls through to
                # the idempotent verb pair below.
                if _ec_original_goal_matches "$post_enabled" "$post_active"; then
                    post_goal_verified=1
                    log_info "Original c640-battery-limit.service state is already restored and live-verified (is-active=$_EC_BATTERY_DAEMON_STATE, is-enabled=$_EC_BATTERY_ENABLED_STATE match was_enabled=$post_enabled was_active=$post_active); skipping the post-restore verbs so the restored original service is not stopped or disturbed."
                else
                    log_warn "The already-restored original c640-battery-limit.service goal no longer matches live state (is-active=${_EC_BATTERY_DAEMON_STATE:-unknown}, is-enabled=${_EC_BATTERY_ENABLED_STATE:-unknown} vs was_enabled=$post_enabled was_active=$post_active); re-running the idempotent post-restore verbs."
                fi
            fi
            if [ "$post_goal_verified" -eq 1 ]; then
                : # Verbs skipped (E/E' live-verified above); the
                # marker+consume tail below still runs.
            elif [ ! -e "$ec_unit_dst" ]; then
                if [ "$post_enabled" -eq 0 ] && [ "$post_active" -eq 0 ]; then
                    # No local fragment does not rule out a vendor
                    # unit. Require disabled or confirmed absent via
                    # the same strict cat classifier used at install.
                    # In either case the service must be inactive.
                    if ! _ec_battery_off; then
                        log_error "Could not verify the disabled+inactive original goal for the absent c640-battery-limit.service unit (systemctl is-active verdict: $_EC_BATTERY_DAEMON_STATE, is-enabled verdict: $_EC_BATTERY_ENABLED_STATE). Expected strict inactive and either disabled or confirmed absent. Records retained for retry."
                        log_error "Uninstall incomplete; retained state will be retried (see FAIL/WARN lines above)."
                        return 1
                    fi
                else
                    log_error "Original c640-battery-limit.service was enabled or active (was_enabled=$post_enabled was_active=$post_active) but its unit file $ec_unit_dst is absent after the EC file rollback; its original state cannot be restored. Recovery: redeploy the original unit file, then retry uninstall."
                    log_error "Uninstall incomplete; retained state will be retried (see FAIL/WARN lines above)."
                    return 1
                fi
            elif [ "$undispatched" = 1 ]; then
                # The original local fragment must be disabled and inactive
                # without issuing any verbs, even when its bytes match ours.
                if ! _ec_original_goal_matches "$post_enabled" "$post_active"; then
                    log_error "Cannot verify the original disabled and inactive battery service after rollback. Records retained for retry."
                    return 1
                fi
            else
                local restore_failed=0 restore_verb="" restore_verb_target=0
                local restore_verb_rc=0 restore_verb_err=""
                local ec_verb1="" ec_verb2=""
                if [ "$post_enabled" -eq 1 ]; then ec_verb1="enable"; else ec_verb1="disable"; fi
                if [ "$post_active" -eq 1 ]; then ec_verb2="start"; else ec_verb2="stop"; fi
                local ec_restore_verbs=("$ec_verb1" "$ec_verb2")
                for restore_verb in "${ec_restore_verbs[@]}"; do
                    if [ "$restore_verb" = "enable" ] || [ "$restore_verb" = "start" ]; then
                        restore_verb_target=1
                    else
                        restore_verb_target=0
                    fi
                    restore_verb_rc=0
                    restore_verb_err=""
                    # Same construction as the Stage 2 pre-disable:
                    # LC_ALL=C forced through `sudo env` so the exact
                    # unit-absent wording is locale-stable. Off-target
                    # exemption: rc 1, or rc 5 for stop only (systemd
                    # 259 absent-stop "not loaded" form; enable/start
                    # rc 5 is never exempted).
                    restore_verb_err="$(sudo env LC_ALL=C systemctl "$restore_verb" c640-battery-limit.service 2>&1 > /dev/null)" || restore_verb_rc=$?
                    if [ "$restore_verb_rc" -ne 0 ]; then
                        if [ "$restore_verb_target" -eq 0 ] && { [ "$restore_verb_rc" -eq 1 ] || { [ "$restore_verb" = "stop" ] && [ "$restore_verb_rc" -eq 5 ]; }; } && systemctl_stderr_unit_absent "c640-battery-limit.service" "$restore_verb_err" "$restore_verb"; then
                            log_info "c640-battery-limit.service post-restore $restore_verb: unit file does not exist; original $restore_verb state already achieved."
                        else
                            log_error "Failed to restore the original c640-battery-limit.service state: systemctl $restore_verb failed (rc=$restore_verb_rc). Records retained for retry."
                            restore_failed=1
                            break
                        fi
                    fi
                done
                if [ "$restore_failed" -ne 0 ]; then
                    log_error "Uninstall incomplete; retained state will be retried (see FAIL/WARN lines above)."
                    return 1
                fi
                if ! _ec_original_goal_matches "$post_enabled" "$post_active"; then
                    log_error "Restored c640-battery-limit.service state could not be verified live (systemctl is-active verdict: $_EC_BATTERY_DAEMON_STATE, is-enabled verdict: $_EC_BATTERY_ENABLED_STATE; expected was_active=$post_active was_enabled=$post_enabled); service record retained for retry and the uninstall-service-restored marker is NOT recorded."
                    log_error "Uninstall incomplete; retained state will be retried (see FAIL/WARN lines above)."
                    return 1
                fi
            fi
            # Durable terminal stage (common tail): record
            # uninstall-service-restored BEFORE consuming the service
            # record. A marker-write failure retains the service
            # record (retryable; the verbs are idempotent and the
            # live re-verify above runs again). A consume failure
            # retains BOTH the marker and the record: the retry
            # recognises the restored original via E (marker present)
            # instead of refusing its active state as a reactivation.
            # manifest_add_action is idempotent, so the E case (marker
            # already present) simply re-records it here.
            local restored_marker_rc=0
            if [ -n "$reload_proof" ]; then
                if ! _ec_unit_proof_matches "$ec_unit_dst" "$reload_proof" "$post_enabled" "$post_active"; then
                    log_error "Restored c640-battery-limit.service changed during verification. Records retained for retry."
                    return 1
                fi
                manifest_add_action ec uninstall-service-restored "$reload_proof" || restored_marker_rc=$?
            else
                manifest_add_action ec uninstall-service-restored || restored_marker_rc=$?
            fi
            if [ "$restored_marker_rc" -ne 0 ]; then
                log_error "Failed to record the uninstall-service-restored marker (rc=$restored_marker_rc); service record retained for retry."
                log_error "Uninstall incomplete; retained state will be retried (see FAIL/WARN lines above)."
                return 1
            fi
            local svc_consume_rc=0
            manifest_remove_service "c640-battery-limit.service" "ec" "system" || svc_consume_rc=$?
            if [ "$svc_consume_rc" -ne 0 ]; then
                log_error "Failed to consume the c640-battery-limit.service record after restoring its original state (rc=$svc_consume_rc); the uninstall-service-restored marker and the service record are retained for retry."
                log_error "Uninstall incomplete; retained state will be retried (see FAIL/WARN lines above)."
                return 1
            fi
        fi

        # Stage 8 (cleanup): consume every stage marker (and any
        # install-time authorization remnants) only now that the
        # reset, files, reload and original-service restore are all
        # proven. Any failure is rc 1 with the not-yet-consumed
        # markers retained. Retry re-entry depends on where the
        # loop stopped: cleanup consumes uninstall-files-rolled-back
        # and uninstall-reset-done FIRST, so a failure on the files
        # marker itself retains it and the retry enters at the
        # files-done stage (Stage 6 reload, Stage 7 absent-goal
        # service restore, cleanup retry — the rollback is not
        # re-run), while a failure on any later marker has already
        # consumed those two, so the retry re-enters at Stage 5: the
        # idempotent rollback+group removal re-runs (records already
        # consumed, rc 0; the files marker is re-recorded), then
        # reload and the Stage 7 absent-goal service restore (the
        # service record was already consumed), and cleanup retries
        # only the remaining markers. That Stage 5 re-entry
        # converges instead of stranding the retry.
        # uninstall-service-restored is consumed LAST, after the
        # battery-full/-pending remnants (F1/W6-W7): any Stage 8
        # consume failure then leaves the restored marker retained
        # for the retry, which is the evidence the entry exemption
        # above keys on (with the binary record consumed and the
        # restored unit identified) -- so a failure on a
        # battery remnant can no longer strand the retry with the
        # restored marker already gone. This ordering is a pure
        # consume-order change: every consume is still gated on
        # the same proven stages, absent markers are idempotent
        # rc 0, and the retry re-enters Stage 5 as described,
        # re-records the consumed stage markers, re-verifies
        # Stage 7's absent goal, and drains the remaining markers
        # in the same order. Residual (documented, not covered):
        # a manifest ALREADY in the post-drain remnant shape the
        # old order could leave behind (restored consumed, a
        # battery remnant still retained, no stage markers) has
        # no restored marker for the exemption to key on and the
        # retry refuses at the entry / Stage 1 trust / Stage 2
        # gates as applicable (an inactive remnant, binary record
        # absent => untrusted, fails the Stage 1 trust gate); organic runs
        # under this order can no longer create that shape
        # (Stage 3's required auth consume also normally empties
        # the battery remnants long before Stage 8).
        local cleanup_marker="" cleanup_rc=0
        for cleanup_marker in uninstall-files-rolled-back uninstall-reset-done uninstall-quiesced uninstall-daemon-reload battery-full battery-full-pending uninstall-service-restored; do
            cleanup_rc=0
            manifest_remove_action "ec" "$cleanup_marker" || cleanup_rc=$?
            if [ "$cleanup_rc" -ne 0 ]; then
                log_error "Failed to consume the ec $cleanup_marker marker (rc=$cleanup_rc); marker retained for retry."
                log_error "Uninstall incomplete; retained state will be retried (see FAIL/WARN lines above)."
                return 1
            fi
        done

        # R73-03A final assertion: no user-scope EC battery record may
        # remain (a wrong-scope record would be silently stranded
        # while the success tail below claims removal). rc 0 (still
        # present) or rc 2 (corrupt probe) fails closed; only an
        # absent user-scope record (rc 1) lets success be reported.
        local final_user_probe_rc=0
        manifest_has_service "c640-battery-limit.service" "ec" "user" || final_user_probe_rc=$?
        if [ "$final_user_probe_rc" -eq 0 ] || [ "$final_user_probe_rc" -gt 1 ]; then
            log_error "EC uninstall incomplete: a user-scope c640-battery-limit.service record remains in $MANIFEST_FILE after the staged rollback (probe rc=$final_user_probe_rc). Recovery: manually remove the stale user-scope c640-battery-limit.service record, then retry the uninstall."
            log_error "Uninstall incomplete; retained state will be retried (see FAIL/WARN lines above)."
            return 1
        fi
    fi
    # Only report success when every stage succeeded. A failed stage
    # retains state for a later retry, so a success line here would
    # mislead both users and log parsers (see docs/UNINSTALL.md).
    if [ "$rollback_rc" -eq 0 ]; then
        if [ "${DRY_RUN:-0}" = "1" ]; then
            log_dryrun "Uninstall preview complete; no component changes were applied."
        else
            log_success "EC utilities removed."
        fi
    elif [ "${DRY_RUN:-0}" = "1" ]; then
        log_error "Uninstall preview failed; no component changes were applied."
    else
        log_error "Uninstall incomplete; retained state will be retried (see FAIL/WARN lines above)."
    fi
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
