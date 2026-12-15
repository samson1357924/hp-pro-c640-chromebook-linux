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

_power_live_service_state() {
    # $1=unit — print the LIVE state (absent | present:<e>:<a>) via the
    # strict lib/backup.sh probe; rc1 = unknown (the probe already
    # log_error-ed the refusal), never a guessed state.
    _manifest_service_state "system" "$1"
}

_power_service_attempt_info() {
    # $1=unit — print "<state> <baseline> <pending_pre>" for the unit's
    # power record (lib/backup.sh _manifest_service_attempt_state);
    # rc1 = record state unreadable/unknown.
    _manifest_service_attempt_state "$1" "power" "system"
}

_power_auto_resolve_pending_service() {
    # $1=unit $2=pending_pre — auto-resolve a PENDING attempt from an
    # earlier interrupted/unknown install attempt: probe the live
    # state and clear the journal ONLY when it still equals
    # pending_pre (for a HEAD-implied pending record pending_pre is
    # the recorded baseline). Net-zero is proven only by that
    # equality — a difference is NEVER diffed against the original
    # baseline to promote (that is R74-02: the difference may be an
    # independent admin change between attempts). rc1 (record stays
    # pending) on probe-unknown, on difference, or on clear-write
    # failure.
    local unit="$1" pending_pre="$2" live_state="" probe_rc=0
    live_state="$(_power_live_service_state "$unit")" || probe_rc=$?
    if [ "$probe_rc" -ne 0 ] || [ -z "$live_state" ]; then
        log_error "Failed to query the current state of $unit while resolving its pending service attempt (pre=$pending_pre); its service record remains pending (retry the install to reconcile)"
        return 1
    fi
    if [ "$live_state" != "$pending_pre" ]; then
        log_error "The $unit service record has an unresolved pending attempt (pre=$pending_pre, current=$live_state); refusing to treat the state difference as project-owned or as proven no-mutation — the record remains pending for operator review: if confirmed project-caused, run manifest_mark_service_mutated; if confirmed external/admin, run manifest_clear_service_attempt_pending and retry (the retry re-baselines from a fresh probe)"
        return 1
    fi
    if ! manifest_clear_service_attempt_pending "$unit" "power" "system"; then
        log_error "Failed to clear the $unit pending service attempt after proving no net change (pre=$pending_pre); its service record remains pending (retry the install to reconcile)"
        return 1
    fi
    log_info "Resolved the pending $unit service attempt as proven no-mutation (pre=$pending_pre)"
    return 0
}

_power_begin_service_attempt() {
    # $1=unit — begin one journaled mutation attempt BEFORE the
    # mutating operation (install_packages, or one enable --now):
    # a PENDING record is auto-resolved first (proven net-zero only),
    # a MUTATED/LEGACY record needs no journal, and a NEVER_MUTATED
    # record gets its was_* baseline refreshed from a FRESH live probe
    # plus attempt_pending=true/pending_pre_state=<that probe> in one
    # atomic write. rc1 = unknown pre-state, unresolved pending, or
    # the begin write failed — in every case the operation must not
    # start. In DRY_RUN this is a no-op success like the other
    # manifest writers: there is no minted record to read and no
    # probe may run.
    local unit="$1" info="" state="" baseline="" pending_pre="" live_state="" probe_rc=0
    if [ "${DRY_RUN:-0}" = "1" ]; then
        log_dryrun "Would begin a journaled service attempt for $unit (probe live state, refresh baseline, mark attempt pending)"
        return 0
    fi
    info="$(_power_service_attempt_info "$unit")" || probe_rc=$?
    if [ "$probe_rc" -ne 0 ] || [ -z "$info" ]; then
        log_error "Failed to read the recorded service attempt state for $unit; refusing to begin a $unit mutation attempt (retry the install to reconcile)"
        return 1
    fi
    read -r state baseline pending_pre <<< "$info"
    case "$state" in
        mutated | legacy) return 0 ;;
        pending)
            _power_auto_resolve_pending_service "$unit" "$pending_pre" || return 1
            ;;
        never) ;;
        *)
            log_error "The $unit service record has an unknown attempt state ('$state', baseline=$baseline); refusing to begin a $unit mutation attempt"
            return 1
            ;;
    esac
    probe_rc=0
    live_state="$(_power_live_service_state "$unit")" || probe_rc=$?
    if [ "$probe_rc" -ne 0 ] || [ -z "$live_state" ]; then
        log_error "Failed to query the current state of $unit before its mutation attempt; refusing to begin the attempt (retry the install to reconcile)"
        return 1
    fi
    if ! manifest_mark_service_attempt_pending "$unit" "power" "system" "$live_state"; then
        log_error "Failed to record the pending $unit service attempt (pre=$live_state); refusing to mutate $unit (no operation was started for this unit)"
        return 1
    fi
    return 0
}

_power_resolve_service_attempt() {
    # $1=unit $2=context (for log lines) — resolve the journal begun
    # by _power_begin_service_attempt after its operation ran: probe
    # the live state; equal to pending_pre => clear the journal
    # (proven no-mutation for this attempt); different => promote
    # (project_mutated=true, journal cleared atomically, was_*
    # stays at the attempt pre-state). MUTATED/LEGACY records need
    # no journal: a live probe only (rc1 when unknown). Promotion
    # happens ONLY here, by the resolve-vs-pre diff — never
    # unconditionally after an enable. rc1 leaves a begun attempt
    # PENDING (probe unknown or resolve write failed): callers must
    # stop further mutations. In DRY_RUN this is a no-op success.
    local unit="$1" context="${2:-operation}" info="" state="" baseline="" pending_pre="" live_state="" probe_rc=0
    if [ "${DRY_RUN:-0}" = "1" ]; then
        log_dryrun "Would resolve the $unit service attempt after $context (probe live state; clear the journal if unchanged, mark project-mutated if changed)"
        return 0
    fi
    info="$(_power_service_attempt_info "$unit")" || probe_rc=$?
    if [ "$probe_rc" -ne 0 ] || [ -z "$info" ]; then
        log_error "Failed to read the recorded service attempt state for $unit after $context; its service record is not resolved by this attempt (retry the install to reconcile)"
        return 1
    fi
    read -r state baseline pending_pre <<< "$info"
    probe_rc=0
    live_state="$(_power_live_service_state "$unit")" || probe_rc=$?
    if [ "$probe_rc" -ne 0 ] || [ -z "$live_state" ]; then
        if [ "$state" = "pending" ]; then
            log_error "Failed to query the current state of $unit after $context; its service record remains pending (retry the install to reconcile)"
        else
            log_error "Failed to query the current state of $unit after $context; its service outcome is not resolved by this attempt (retry the install to reconcile)"
        fi
        return 1
    fi
    case "$state" in
        pending)
            if [ "$live_state" = "$pending_pre" ]; then
                if ! manifest_clear_service_attempt_pending "$unit" "power" "system"; then
                    log_error "Failed to clear the $unit pending service attempt after $context even though the live state equals its pre-state ($pending_pre); its service record remains pending (retry the install to reconcile)"
                    return 1
                fi
            else
                if ! manifest_mark_service_mutated "$unit" "power" "system"; then
                    log_error "Failed to mark the $unit service record as project-mutated after detecting a state change from its pre-state ($pending_pre -> $live_state) after $context; its service record remains pending (retry the install to reconcile)"
                    return 1
                fi
                log_info "Detected a $unit state change from its pre-install baseline ($pending_pre -> $live_state); marked its service record project-mutated"
            fi
            return 0
            ;;
        mutated | legacy)
            return 0
            ;;
        *)
            log_error "The $unit service record has no pending attempt to resolve after $context (attempt state='$state', baseline=$baseline); refusing to treat its outcome as resolved"
            return 1
            ;;
    esac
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

    # Attempt journal (R74): resolve any PENDING attempt left by an
    # earlier interrupted/unknown attempt BEFORE any new mutation,
    # then begin this install's package attempts. Auto-resolve is
    # proven-net-zero only (live == pending_pre; HEAD-implied records
    # compare against their was_* baseline) — a difference stays
    # pending and aborts here, before install_packages, so an
    # independent admin change between attempts can never be
    # diff-promoted into project ownership. Both units are attempted
    # (a proven-net-zero clear for one unit is safe even when the
    # other stays pending). MUTATED/LEGACY records need no journal.
    # In DRY_RUN manifest_add_service already validated/logged and no
    # probe may run, so the journal steps are skipped entirely.
    if [ "${DRY_RUN:-0}" != "1" ]; then
        local attempt_info="" attempt_state="" attempt_baseline="" attempt_pre=""
        for unit in thermald tlp; do
            unit_capture_rc=0
            attempt_info="$(_power_service_attempt_info "$unit")" || unit_capture_rc=$?
            if [ "$unit_capture_rc" -ne 0 ] || [ -z "$attempt_info" ]; then
                log_error "Failed to read the $unit service attempt state; refusing to install power packages (retry the install to reconcile)."
                capture_rc=1
                continue
            fi
            read -r attempt_state attempt_baseline attempt_pre <<< "$attempt_info"
            case "$attempt_state" in
                pending)
                    _power_auto_resolve_pending_service "$unit" "$attempt_pre" || capture_rc=1
                    ;;
                never | mutated | legacy) ;;
                *)
                    log_error "The $unit service record has an unknown attempt state ('$attempt_state', baseline=$attempt_baseline); refusing to install power packages."
                    capture_rc=1
                    ;;
            esac
        done
        if [ "$capture_rc" -ne 0 ]; then
            log_error "Refusing to install power packages: a pending/unreadable service attempt could not be resolved (see FAIL lines above); no packages or enables were attempted."
            return 1
        fi
        # Begin the package attempts (fresh-probe baseline refresh +
        # pending journal, one atomic write per NEVER_MUTATED unit)
        # BEFORE install_packages runs any postinst.
        for unit in thermald tlp; do
            if ! _power_begin_service_attempt "$unit"; then
                capture_rc=1
                break
            fi
        done
        if [ "$capture_rc" -ne 0 ]; then
            log_error "Refusing to install power packages: a service attempt could not be begun (see FAIL lines above); install_packages was never called."
            return 1
        fi
    fi

    # 1. Install thermald & TLP. The rc is captured explicitly (this
    # body can run under an errexit-suppressed dispatch, where a bare
    # call would fall through to configs/enables on package failure).
    # Both journaled attempts are then resolved against their
    # pending_pre_state EVEN on package failure, because a partial
    # postinst may already have flipped a unit. An unresolved attempt
    # (probe unknown or resolve write failed) aborts BEFORE any
    # config deployment or enable (R74/A1): further mutations stop
    # while a unit's outcome is unknown. Captured records are
    # retained either way.
    log_step 1 4 "Checking power management packages for $DISTRO_FAMILY..."
    local pkg_rc=0
    install_packages thermald tlp || pkg_rc=$?
    local resolve_rc=0 unit_resolve_rc=0
    for unit in thermald tlp; do
        unit_resolve_rc=0
        _power_resolve_service_attempt "$unit" "package installation" || unit_resolve_rc=$?
        if [ "$unit_resolve_rc" -ne 0 ]; then
            resolve_rc=1
        fi
    done
    if [ "$resolve_rc" -ne 0 ]; then
        log_error "Failed to resolve the thermald/tlp service state after package installation (see FAIL lines above); refusing to deploy power configs or enable services. Unresolved service records remain pending for retry."
        return 1
    fi
    if [ "$pkg_rc" -ne 0 ]; then
        log_error "Failed to install thermald/tlp packages (rc=$pkg_rc); refusing to deploy power configs or enable services. Captured service records are retained and reflect any partial package mutation resolved above."
        return 1
    fi

    # 2. Deploy TLP configuration. Every backup/deploy call below is
    # rc-captured into cfg_rc: under an errexit-suppressed dispatch a
    # bare call would fall through to the next step (and the success
    # banner) on failure. A config failure aborts before the enables
    # (after the package resolve above, which has already promoted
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

    # Config failure aborts before any enable (the package resolve
    # above has already promoted any partial package-time mutation,
    # which stays correct: the project mutated the unit via packages).
    if [ "$cfg_rc" -ne 0 ]; then
        log_error "Power configuration deployment failed; refusing to enable thermald/tlp (captured service records retained for uninstall/retry)."
        return 1
    fi

    # Enable each unit as its own journaled attempt, strictly
    # per-unit: begin (fresh pre-probe + baseline refresh + pending
    # write) -> enable --now -> resolve (live vs that attempt's
    # pre-state) -> verify present:1:1. Promotion happens ONLY in
    # resolve, by the vs-pre diff: an enable that is a no-op because
    # the unit was already enabled+active (e.g. an admin enabled it
    # between attempts) resolves equal and stays unpromoted, and a
    # partial enable (enabled but not started) resolves different
    # and promotes. A failed enable whose resolve succeeds is a
    # RESOLVED failure: as before, the remaining unit is still
    # attempted (no fail-fast across units). An UNRESOLVED unit (begin
    # or resolve probe/write failure) stops the loop: no further
    # enables run while its outcome is unknown. Each enable rc is
    # captured explicitly with stderr visible (no 2>/dev/null): this
    # body can run under an errexit-suppressed dispatch, where
    # `set -e` alone would not stop a failed enable, and a failed
    # enable must not be followed by the success banner. The
    # pre-package records are retained for uninstall/retry. In
    # DRY_RUN enables/probes are skipped entirely, as before.
    local enable_rc=0
    if [ "${DRY_RUN:-0}" != "1" ]; then
        local unit_enable_rc=0 unit_begin_rc=0 unit_resolve_rc=0 unit_verify_rc=0
        for unit in thermald tlp; do
            unit_begin_rc=0
            _power_begin_service_attempt "$unit" || unit_begin_rc=$?
            if [ "$unit_begin_rc" -ne 0 ]; then
                log_error "Failed to begin the $unit service attempt; refusing to enable $unit or any further units (see FAIL lines above)."
                enable_rc=1
                break
            fi
            unit_enable_rc=0
            sudo systemctl enable --now "$unit" || unit_enable_rc=$?
            if [ "$unit_enable_rc" -ne 0 ]; then
                log_error "Failed to enable $unit (rc=$unit_enable_rc); the $unit original-state record is retained for uninstall/retry - unmask/fix $unit and retry the install."
                enable_rc=1
            fi
            unit_resolve_rc=0
            _power_resolve_service_attempt "$unit" "enable attempt" || unit_resolve_rc=$?
            if [ "$unit_resolve_rc" -ne 0 ]; then
                log_error "Failed to resolve the $unit service attempt; refusing to enable any further units (see FAIL lines above)."
                enable_rc=1
                break
            fi
            unit_verify_rc=0
            _power_verify_service_enabled_active "$unit" || unit_verify_rc=$?
            if [ "$unit_verify_rc" -ne 0 ]; then
                enable_rc=1
            fi
        done
    fi
    if [ "$enable_rc" -ne 0 ]; then
        log_error "Power optimization install incomplete (see FAIL lines above); no success is claimed and captured service records are retained for uninstall/retry."
        return 1
    fi
    if [ "${DRY_RUN:-0}" = "1" ]; then
        log_dryrun "Would enable thermald/tlp and finish the power optimization install (dry run; nothing was installed)"
        return 0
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
