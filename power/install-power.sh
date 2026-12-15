#!/usr/bin/env bash
# SPDX-License-Identifier: MIT
# power/install-power.sh - Power Management & Modern Standby (S0ix) Optimizer for HP Pro c640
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
    echo "  --install, -i      Install power optimization profiles & quirks (default)"
    echo "  --check, -c        Check power management status, mem_sleep & ASPM"
    echo "  --uninstall, -u    Uninstall power management profiles & restore defaults"
    echo "  --dry-run, -n      Preview changes without modifying the system"
    echo "  --help, -h         Show this help message"
}

check_power_status() {
    log_section "HP Pro c640 Power Management & Modern Standby Status"
    check_dmi_board || true

    local mem_sleep
    mem_sleep=$(cat /sys/power/mem_sleep 2> /dev/null || echo "unknown")
    log_info "Supported mem_sleep modes: $mem_sleep"
    local mem_sleep_default="${mem_sleep##*[}"
    mem_sleep_default="${mem_sleep_default%]*}"
    if [[ "$mem_sleep" == *"s2idle"* ]]; then
        log_success "  S0ix Modern Standby (s2idle) is available (default: $mem_sleep_default)."
    else
        log_warn "  S0ix (s2idle) is not advertised by /sys/power/mem_sleep; check firmware settings."
    fi

    log_info "PCIe ASPM Policy:"
    local aspm_policy
    aspm_policy=$(cat /sys/module/pcie_aspm/parameters/policy 2> /dev/null || echo "unknown")
    log_info "  Current ASPM Policy: $aspm_policy"

    log_info "Active Power Management Daemons:"
    if systemctl is-active --quiet thermald 2> /dev/null; then
        log_success "  thermald is active (Intel Thermal Management)."
    else
        log_warn "  thermald is not running. Consider installing thermald."
    fi

    if systemctl is-active --quiet tlp 2> /dev/null; then
        log_success "  tlp is active."
    fi
}

_uninstall_power_body() {
    log_section "Uninstalling Power Optimization Profiles"
    # Ownership gate (#55): a corrupt manifest fails closed, and a
    # manifest with no power records (or none at all) is a clean no-op
    # instead of a misleading rollback warn.
    local probe_rc=0
    manifest_component_state "power" || probe_rc=$?
    case "$probe_rc" in
        0) ;;
        1)
            log_info "Power component was not installed by this project; nothing to do (no power records in the manifest)."
            return 0
            ;;
        *)
            log_error "Manifest at $MANIFEST_FILE is corrupt/invalid; refusing to uninstall power profiles (no side effects performed)."
            return 1
            ;;
    esac
    # rollback_component now returns non-zero when a service/file could not be
    # restored. With `set -e` an unguarded call would abort here and SKIP the
    # remaining uninstall steps. Capture the rc, finish the cleanup below, and
    # propagate it at the very end of the function.
    local rollback_rc=0
    rollback_component "power" || rollback_rc=$?

    # NOTE: do NOT restart systemd-logind here — with an active desktop session
    # it logs everyone out (session leader is lost on deserialization), which
    # appears as a system crash. The lid drop-in removal only takes effect at
    # the next boot/login anyway.
    if [ "${DRY_RUN:-0}" != "1" ]; then
        log_info "Reboot (or log out and back in) for the lid-switch change to take effect."
    fi
    # Only report success when rollback fully succeeded. A failed rollback
    # retains state for a later retry, so a SUCCESS line here
    # would mislead both users and log parsers (see docs/UNINSTALL.md).
    if [ "$rollback_rc" -eq 0 ]; then
        log_success "Power optimization profiles removed."
    else
        log_error "Uninstall incomplete; retained state will be retried (see FAIL/WARN lines above)."
    fi
    # Propagate a rollback failure only after ALL cleanup above has run.
    return "$rollback_rc"
}

# shellcheck disable=SC2120 # thin wrapper forwards caller args
uninstall_power() {
    run_manifest_operation _uninstall_power_body "$@"
}

_power_promote_service_if_changed() {
    # $1=unit — reconcile one unit's LIVE state against its recorded
    # pre-install baseline (lib/backup.sh _manifest_service_record_state
    # vs _manifest_service_state, both strict). Any live-vs-baseline
    # difference (absent -> present, or an enabled/active flip, e.g. a
    # package postinst) promotes the record via
    # manifest_mark_service_mutated; equality leaves it unpromoted.
    # rc0 = state known (promoted when changed, no-op when equal);
    # rc1 = unknown current/baseline state or the promotion write
    # failed (nothing was promoted by this call). In DRY_RUN this is a
    # no-op success like the other manifest writers: there is no
    # minted record to read and no probe may run.
    local unit="$1" pre_state="" current_state="" probe_rc=0
    if [ "${DRY_RUN:-0}" = "1" ]; then
        log_dryrun "Would reconcile $unit service state against its pre-install baseline and mark it project-mutated if changed"
        return 0
    fi
    pre_state="$(_manifest_service_record_state "$unit" "power" "system")" || probe_rc=$?
    if [ "$probe_rc" -ne 0 ] || [ -z "$pre_state" ]; then
        log_error "Failed to read the recorded pre-install state for $unit; not promoting its service record (retry the install to reconcile)"
        return 1
    fi
    probe_rc=0
    current_state="$(_manifest_service_state "system" "$unit")" || probe_rc=$?
    if [ "$probe_rc" -ne 0 ] || [ -z "$current_state" ]; then
        log_error "Failed to query the current state of $unit after package installation; not promoting its service record (retry the install to reconcile)"
        return 1
    fi
    if [ "$current_state" != "$pre_state" ]; then
        if ! manifest_mark_service_mutated "$unit" "power" "system"; then
            log_error "Failed to mark the $unit service record as project-mutated after detecting a state change from its pre-install baseline ($pre_state -> $current_state)"
            return 1
        fi
        log_info "Detected a $unit state change from its pre-install baseline ($pre_state -> $current_state); marked its service record project-mutated"
    fi
    return 0
}

_power_verify_service_enabled_active() {
    # $1=unit — strict post-enable verification: rc0 only when the
    # live state is exactly present:1:1 (unit present, enabled and
    # active). Any other known state or an unknown query is rc1 with
    # a log_error naming the observed state.
    local unit="$1" state="" probe_rc=0
    state="$(_manifest_service_state "system" "$unit")" || probe_rc=$?
    if [ "$probe_rc" -ne 0 ] || [ -z "$state" ]; then
        log_error "Failed to verify $unit after enable (live state query failed); $unit is not confirmed enabled+active"
        return 1
    fi
    if [ "$state" != "present:1:1" ]; then
        log_error "Failed to verify $unit after enable (state=$state, expected present:1:1); $unit is not confirmed enabled+active"
        return 1
    fi
    return 0
}

_install_power_body() {
    log_section "Installing Power & S0ix Optimizations for HP Pro c640 ($DISTRO_NAME)"

    # Validate the distro family FIRST (#64), before any capture,
    # probe, package call or manifest write. Supported = exactly the
    # families lib/distro.sh install_packages can imperatively
    # install on (debian/fedora/arch/suse). NixOS is deliberately
    # treated like an unknown family here: install_packages only
    # WARNS there (declarative configuration.nix cannot be mutated by
    # this installer), so no honest pre-install baseline + package +
    # enable flow exists to run. Refusal is honest: it does not claim
    # a manual install + re-run will fix an unsupported family.
    case "$DISTRO_FAMILY" in
        debian | fedora | arch | suse) ;;
        *)
            log_error "Unsupported distribution family: ${DISTRO_FAMILY:-unknown}. Power install requires a debian, fedora, arch or suse family (imperative package installation); refusing to proceed (no baseline captured, no packages installed)."
            return 1
            ;;
    esac

    # Preflight check
    check_dmi_board || true

    # Capture the PRE-install service baseline for BOTH units BEFORE
    # any package-manager mutation (#64 core): a package postinst may
    # enable/start thermald/tlp, and a snapshot taken afterwards
    # would record that post-project state as the "original" one.
    # Power is the $4=1 opt-in caller: a confirmed-absent unit mints
    # {was_present:false, project_mutated:false} and a present unit
    # mints its enabled/active state unpromoted. Both captures are
    # attempted even if the first fails (partial minting is safe
    # precisely because unpromoted records run no rollback verbs);
    # any failure aborts BEFORE packages. In DRY_RUN
    # manifest_add_service validates and logs without probing,
    # locking or writing.
    local capture_rc=0 unit_capture_rc=0 unit
    for unit in thermald tlp; do
        unit_capture_rc=0
        manifest_add_service "$unit" "power" "system" 1 || unit_capture_rc=$?
        if [ "$unit_capture_rc" -ne 0 ]; then
            log_error "Failed to record the $unit system-scope service state; refusing to enable $unit (uninstall would not restore service state)."
            capture_rc=1
        fi
    done
    if [ "$capture_rc" -ne 0 ]; then
        log_error "Refusing to install power packages: a pre-install service baseline could not be captured (see FAIL lines above)."
        return 1
    fi

    # 1. Install thermald & TLP. The rc is captured explicitly (this
    # body can run under an errexit-suppressed dispatch, where a bare
    # call would fall through to configs/enables on package failure).
    # Both units are then reconciled against the baseline EVEN on
    # package failure, because a partial postinst may already have
    # flipped a unit; only then does a package failure abort, before
    # any config deployment. Captured records are retained either way.
    log_step 1 4 "Checking power management packages for $DISTRO_FAMILY..."
    local pkg_rc=0
    install_packages thermald tlp || pkg_rc=$?
    local reconcile_rc=0 unit_reconcile_rc=0
    for unit in thermald tlp; do
        unit_reconcile_rc=0
        _power_promote_service_if_changed "$unit" || unit_reconcile_rc=$?
        if [ "$unit_reconcile_rc" -ne 0 ]; then
            reconcile_rc=1
        fi
    done
    if [ "$pkg_rc" -ne 0 ]; then
        log_error "Failed to install thermald/tlp packages (rc=$pkg_rc); refusing to deploy power configs or enable services. Captured service records are retained and reflect any partial package mutation reconciled above."
        return 1
    fi

    # 2. Deploy TLP configuration. Every backup/deploy call below is
    # rc-captured into cfg_rc: under an errexit-suppressed dispatch a
    # bare call would fall through to the next step (and the success
    # banner) on failure. A config failure aborts before the enables
    # (after the package reconcile above, which has already promoted
    # any partial package-time unit mutation — correct, because the
    # project did mutate the unit through its packages).
    local cfg_rc=0
    log_step 2 4 "Deploying Comet Lake TLP profile..."
    local tlp_dst="/etc/tlp.d/99-hp-c640.conf"
    local tlp_src="$SCRIPT_DIR/tlp/99-hp-c640.conf"
    if [ -f "$tlp_src" ]; then
        local backup_rc=0
        backup_file_manifest_aware "$tlp_dst" "power" || backup_rc=$?
        if [ "$backup_rc" -ne 0 ]; then
            log_error "Failed to back up $tlp_dst for power rollback; power configuration deployment is incomplete."
            cfg_rc=1
        elif [ "${DRY_RUN:-0}" = "1" ]; then
            log_dryrun "Install -D -m 0644 $tlp_src -> $tlp_dst"
        else
            local deploy_rc=0
            sudo mkdir -p /etc/tlp.d || deploy_rc=$?
            if [ "$deploy_rc" -eq 0 ]; then
                sudo install -D -m 0644 "$tlp_src" "$tlp_dst" || deploy_rc=$?
            fi
            if [ "$deploy_rc" -ne 0 ]; then
                log_error "Failed to deploy $tlp_dst (rc=$deploy_rc); power configuration deployment is incomplete."
                cfg_rc=1
            else
                log_success "Deployed $tlp_dst"
            fi
        fi
    fi

    # 3. Deploy i915 / iwlwifi modprobe quirks (anti-blackscreen & ASPM)
    log_step 3 4 "Deploying GPU & Wi-Fi power quirks (anti-blackscreen & ASPM)..."
    local modprobe_dst="/etc/modprobe.d/99-hp-c640-power.conf"
    local modprobe_src="$SCRIPT_DIR/modprobe.d/99-hp-c640-power.conf"
    if [ -f "$modprobe_src" ]; then
        local backup_rc=0
        backup_file_manifest_aware "$modprobe_dst" "power" || backup_rc=$?
        if [ "$backup_rc" -ne 0 ]; then
            log_error "Failed to back up $modprobe_dst for power rollback; power configuration deployment is incomplete."
            cfg_rc=1
        elif [ "${DRY_RUN:-0}" = "1" ]; then
            log_dryrun "Install -D -m 0644 $modprobe_src -> $modprobe_dst"
        else
            # NOTE: the shipped config no longer contains the iwlwifi
            # "d0i3_disable" parameter (removed upstream in kernel 7.0), so
            # it is safe to deploy as-is on every kernel version.
            local deploy_rc=0
            sudo install -D -m 0644 "$modprobe_src" "$modprobe_dst" || deploy_rc=$?
            if [ "$deploy_rc" -ne 0 ]; then
                log_error "Failed to deploy $modprobe_dst (rc=$deploy_rc); power configuration deployment is incomplete."
                cfg_rc=1
            else
                log_success "Deployed $modprobe_dst"
            fi
        fi
    fi

    # Deploy logind lid switch rule
    local logind_dst="/etc/systemd/logind.conf.d/99-hp-c640-lid.conf"
    local logind_src="$SCRIPT_DIR/systemd/logind.conf.d/99-hp-c640-lid.conf"
    if [ -f "$logind_src" ]; then
        local backup_rc=0
        backup_file_manifest_aware "$logind_dst" "power" || backup_rc=$?
        if [ "$backup_rc" -ne 0 ]; then
            log_error "Failed to back up $logind_dst for power rollback; power configuration deployment is incomplete."
            cfg_rc=1
        elif [ "${DRY_RUN:-0}" = "1" ]; then
            log_dryrun "Install -D -m 0644 $logind_src -> $logind_dst"
        else
            local deploy_rc=0
            sudo mkdir -p /etc/systemd/logind.conf.d || deploy_rc=$?
            if [ "$deploy_rc" -eq 0 ]; then
                sudo install -D -m 0644 "$logind_src" "$logind_dst" || deploy_rc=$?
            fi
            if [ "$deploy_rc" -ne 0 ]; then
                log_error "Failed to deploy $logind_dst (rc=$deploy_rc); power configuration deployment is incomplete."
                cfg_rc=1
            else
                log_success "Deployed $logind_dst"
            fi
        fi
    fi

    # 4. Deploy WirePlumber anti-pop configuration
    log_step 4 4 "Deploying WirePlumber anti-pop rule..."
    local wp_dst="/etc/wireplumber/wireplumber.conf.d/50-disable-suspend.conf"
    local wp_src="$SCRIPT_DIR/wireplumber/50-disable-suspend.conf"
    if [ -f "$wp_src" ]; then
        local backup_rc=0
        backup_file_manifest_aware "$wp_dst" "power" || backup_rc=$?
        if [ "$backup_rc" -ne 0 ]; then
            log_error "Failed to back up $wp_dst for power rollback; power configuration deployment is incomplete."
            cfg_rc=1
        elif [ "${DRY_RUN:-0}" = "1" ]; then
            log_dryrun "Install -D -m 0644 $wp_src -> $wp_dst"
        else
            local deploy_rc=0
            sudo mkdir -p /etc/wireplumber/wireplumber.conf.d || deploy_rc=$?
            if [ "$deploy_rc" -eq 0 ]; then
                sudo install -D -m 0644 "$wp_src" "$wp_dst" || deploy_rc=$?
            fi
            if [ "$deploy_rc" -ne 0 ]; then
                log_error "Failed to deploy $wp_dst (rc=$deploy_rc); power configuration deployment is incomplete."
                cfg_rc=1
            else
                log_success "Deployed $wp_dst"
            fi
        fi
    fi

    # Config failure aborts before any enable (the package reconcile
    # above has already promoted any partial package-time mutation,
    # which stays correct: the project mutated the unit via packages).
    if [ "$cfg_rc" -ne 0 ]; then
        log_error "Power configuration deployment failed; refusing to enable thermald/tlp (captured service records retained for uninstall/retry)."
        return 1
    fi

    # Enable BOTH units, then verify + promote per unit. Each enable
    # rc is captured explicitly with stderr visible (no 2>/dev/null):
    # this body can run under an errexit-suppressed dispatch, where
    # `set -e` alone would not stop a failed enable, and a failed
    # enable must not be followed by the success banner. The
    # pre-package records are retained for uninstall/retry
    # (first-wins on retry preserves the originals). Promotion: a
    # verified enabled+active unit is promoted unconditionally; a
    # unit that fails verification is promoted only when its current
    # state differs from the baseline (partial mutation, e.g. enabled
    # but not started, or a postinst flip followed by a masked enable
    # failure) via the same reconcile helper — an unknown state never
    # promotes. In DRY_RUN enables/probes are skipped entirely, as
    # before. Accepted residual (#64): the first-wins baseline cannot
    # tell a postinst flip during THIS install from an admin install
    # between a failed attempt and its retry; diff-promotion is
    # required for the partial-postinst heal path, so a retry may
    # treat that unit as project-owned on uninstall.
    local enable_rc=0
    if [ "${DRY_RUN:-0}" != "1" ]; then
        local thermald_enable_rc=0 tlp_enable_rc=0
        sudo systemctl enable --now thermald || thermald_enable_rc=$?
        if [ "$thermald_enable_rc" -ne 0 ]; then
            log_error "Failed to enable thermald (rc=$thermald_enable_rc); the thermald original-state record is retained for uninstall/retry - unmask/fix thermald and retry the install."
            enable_rc=1
        fi
        sudo systemctl enable --now tlp || tlp_enable_rc=$?
        if [ "$tlp_enable_rc" -ne 0 ]; then
            log_error "Failed to enable tlp (rc=$tlp_enable_rc); the tlp original-state record is retained for uninstall/retry - unmask/fix tlp and retry the install."
            enable_rc=1
        fi
        local unit_verify_rc=0 unit_promote_rc=0
        for unit in thermald tlp; do
            unit_verify_rc=0
            _power_verify_service_enabled_active "$unit" || unit_verify_rc=$?
            if [ "$unit_verify_rc" -eq 0 ]; then
                if ! manifest_mark_service_mutated "$unit" "power" "system"; then
                    log_error "Failed to mark the $unit service record as project-mutated after its verified enable; the record is retained unpromoted for retry"
                    enable_rc=1
                fi
            else
                enable_rc=1
                unit_promote_rc=0
                _power_promote_service_if_changed "$unit" || unit_promote_rc=$?
                if [ "$unit_promote_rc" -ne 0 ]; then
                    log_error "Could not reconcile the $unit service record after its failed post-enable verification; it remains unpromoted by this attempt (retry the install)"
                fi
            fi
        done
    fi
    if [ "$enable_rc" -ne 0 ] || [ "$reconcile_rc" -ne 0 ]; then
        log_error "Power optimization install incomplete (see FAIL lines above); no success is claimed and captured service records are retained for uninstall/retry."
        return 1
    fi

    log_section "Power optimizations installed successfully! ⚡"
    echo "To test your S0ix Modern Standby health, run:"
    echo "    ./scripts/check-s0ix.sh"
}

# shellcheck disable=SC2120 # thin wrapper forwards caller args
install_power() {
    run_manifest_operation _install_power_body "$@"
}

ACTION="install"
while [ $# -gt 0 ]; do
    case "$1" in
        --install | -i)
            ACTION="install"
            shift
            ;;
        --check | -c)
            ACTION="check"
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
        install_power
        ;;
    check)
        check_power_status
        ;;
    uninstall)
        uninstall_power
        ;;
esac
