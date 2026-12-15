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

_install_power_body() {
    log_section "Installing Power & S0ix Optimizations for HP Pro c640 ($DISTRO_NAME)"

    # Preflight check
    check_dmi_board || true

    # 1. Install thermald & TLP if supported
    log_step 1 4 "Checking power management packages for $DISTRO_FAMILY..."
    case "$DISTRO_FAMILY" in
        debian)
            install_packages thermald tlp
            ;;
        fedora)
            install_packages thermald tlp
            ;;
        arch)
            install_packages thermald tlp
            ;;
        suse)
            install_packages thermald tlp
            ;;
        *)
            log_info "Please ensure thermald and tlp are installed."
            ;;
    esac

    # 2. Deploy TLP configuration
    log_step 2 4 "Deploying Comet Lake TLP profile..."
    local tlp_dst="/etc/tlp.d/99-hp-c640.conf"
    local tlp_src="$SCRIPT_DIR/tlp/99-hp-c640.conf"
    if [ -f "$tlp_src" ]; then
        backup_file_manifest_aware "$tlp_dst" "power"
        if [ "${DRY_RUN:-0}" = "1" ]; then
            log_dryrun "Install -D -m 0644 $tlp_src -> $tlp_dst"
        else
            sudo mkdir -p /etc/tlp.d
            sudo install -D -m 0644 "$tlp_src" "$tlp_dst"
            log_success "Deployed $tlp_dst"
        fi
    fi

    # 3. Deploy i915 / iwlwifi modprobe quirks (anti-blackscreen & ASPM)
    log_step 3 4 "Deploying GPU & Wi-Fi power quirks (anti-blackscreen & ASPM)..."
    local modprobe_dst="/etc/modprobe.d/99-hp-c640-power.conf"
    local modprobe_src="$SCRIPT_DIR/modprobe.d/99-hp-c640-power.conf"
    if [ -f "$modprobe_src" ]; then
        backup_file_manifest_aware "$modprobe_dst" "power"
        if [ "${DRY_RUN:-0}" = "1" ]; then
            log_dryrun "Install -D -m 0644 $modprobe_src -> $modprobe_dst"
        else
            # NOTE: the shipped config no longer contains the iwlwifi
            # "d0i3_disable" parameter (removed upstream in kernel 7.0), so
            # it is safe to deploy as-is on every kernel version.
            sudo install -D -m 0644 "$modprobe_src" "$modprobe_dst"
            log_success "Deployed $modprobe_dst"
        fi
    fi

    # Deploy logind lid switch rule
    local logind_dst="/etc/systemd/logind.conf.d/99-hp-c640-lid.conf"
    local logind_src="$SCRIPT_DIR/systemd/logind.conf.d/99-hp-c640-lid.conf"
    if [ -f "$logind_src" ]; then
        backup_file_manifest_aware "$logind_dst" "power"
        if [ "${DRY_RUN:-0}" = "1" ]; then
            log_dryrun "Install -D -m 0644 $logind_src -> $logind_dst"
        else
            sudo mkdir -p /etc/systemd/logind.conf.d
            sudo install -D -m 0644 "$logind_src" "$logind_dst"
            log_success "Deployed $logind_dst"
        fi
    fi

    # 4. Deploy WirePlumber anti-pop configuration
    log_step 4 4 "Deploying WirePlumber anti-pop rule..."
    local wp_dst="/etc/wireplumber/wireplumber.conf.d/50-disable-suspend.conf"
    local wp_src="$SCRIPT_DIR/wireplumber/50-disable-suspend.conf"
    if [ -f "$wp_src" ]; then
        backup_file_manifest_aware "$wp_dst" "power"
        if [ "${DRY_RUN:-0}" = "1" ]; then
            log_dryrun "Install -D -m 0644 $wp_src -> $wp_dst"
        else
            sudo mkdir -p /etc/wireplumber/wireplumber.conf.d
            sudo install -D -m 0644 "$wp_src" "$wp_dst"
            log_success "Deployed $wp_dst"
        fi
    fi

    if [ "${DRY_RUN:-0}" != "1" ]; then
        # Record pre-install service state so uninstall can restore it.
        # Refuse before any enable when a baseline cannot be minted
        # (mirrors the EC/keyboard call sites): under an
        # errexit-suppressed invocation a bare call would continue to
        # the enables below with no record for uninstall to restore.
        if ! manifest_add_service "thermald" "power" "system"; then
            log_error "Failed to record the thermald system-scope service state; refusing to enable thermald (uninstall would not restore service state)."
            return 1
        fi
        if ! manifest_add_service "tlp" "power" "system"; then
            log_error "Failed to record the tlp system-scope service state; refusing to enable tlp (uninstall would not restore service state)."
            return 1
        fi
        # Attempt BOTH enables (no fail-fast between them) and capture
        # each rc explicitly: this body can run under an
        # errexit-suppressed dispatch, where `set -e` alone would not
        # stop a failed enable. A failed enable (e.g. masked/absent
        # unit) must not be followed by the success banner below; the
        # pre-enable records above are retained for uninstall/retry
        # (first-wins on retry preserves the originals).
        local thermald_enable_rc=0 tlp_enable_rc=0
        sudo systemctl enable --now thermald || thermald_enable_rc=$?
        if [ "$thermald_enable_rc" -ne 0 ]; then
            log_error "Failed to enable thermald (rc=$thermald_enable_rc); the thermald original-state record is retained for uninstall/retry - unmask/fix thermald and retry the install."
        fi
        sudo systemctl enable --now tlp || tlp_enable_rc=$?
        if [ "$tlp_enable_rc" -ne 0 ]; then
            log_error "Failed to enable tlp (rc=$tlp_enable_rc); the tlp original-state record is retained for uninstall/retry - unmask/fix tlp and retry the install."
        fi
        if [ "$thermald_enable_rc" -ne 0 ] || [ "$tlp_enable_rc" -ne 0 ]; then
            return 1
        fi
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
