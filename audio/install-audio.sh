#!/usr/bin/env bash
# SPDX-License-Identifier: MIT
# audio/install-audio.sh - Modular Audio UCM2 Installer & Manager for HP Pro c640 (Dratini)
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

UCM_FILES=(
    "conf.d/sof-rt5682/sof-rt5682.conf"
    "conf.d/sof-rt5682/HiFi.conf"
    "conf.d/sof-rt5682/rt5682-headset.conf"
    "conf.d/sof-rt5682/rt5682-init.conf"
    "platforms/intel-sof/platform.conf"
    "platforms/intel-sof/codecs.conf"
    "codecs/max98357a/speaker.conf"
    "codecs/hda/hdmi234.conf"
)
UCM_SRC="$SCRIPT_DIR/ucm/ucm2"
UCM_DST="${CROS_ENABLEMENT_UCM_DST:-/usr/share/alsa/ucm2}"
# User-session runtime dir; production default /run/user (env seam for tests).
RUN_USER_DIR="${CROS_ENABLEMENT_RUN_USER_DIR:-/run/user}"

show_help() {
    echo "Usage: $0 [OPTIONS]"
    echo ""
    echo "Options:"
    echo "  --install, -i      Install ALSA UCM2 audio profiles (default)"
    echo "  --check, -c        Check audio driver and hardware status"
    echo "  --uninstall, -u    Uninstall installed UCM2 audio profiles"
    echo "  --dry-run, -n      Preview changes without modifying the system"
    echo "  --help, -h         Show this help message"
}

check_audio_status() {
    log_section "HP Pro c640 Audio Hardware & Driver Status"
    check_dmi_board || true
    check_sof_audio_modules || true
    check_sof_firmware_files || true

    log_info "ALSA Sound Cards:"
    if command -v aplay > /dev/null 2>&1; then
        LC_ALL=C aplay -l 2> /dev/null | grep -E "^card [0-9]+:" || log_warn "No sound cards detected."
    fi

    log_info "Installed UCM2 Profiles in $UCM_DST:"
    local missing=0
    for rel in "${UCM_FILES[@]}"; do
        if [ -f "$UCM_DST/$rel" ]; then
            log_success "  Found: $rel"
        else
            log_warn "  Missing: $rel"
            missing=1
        fi
    done

    if command -v wpctl > /dev/null 2>&1; then
        log_info "PipeWire Audio Sinks & Sources:"
        if wpctl status 2> /dev/null | grep -q "Speaker"; then
            log_success "  PipeWire Speaker sink is active!"
        else
            log_warn "  Speaker sink not found in wpctl status."
        fi
        if wpctl status 2> /dev/null | grep -q "Mic"; then
            log_success "  PipeWire Microphone source is active!"
        fi
    fi

    return "$missing"
}

_uninstall_audio_body() {
    log_section "Uninstalling ALSA UCM2 Profiles"
    # Ownership gate (#55): a corrupt manifest fails closed before the
    # rmdir cleanup below, and a manifest with no audio records (or none
    # at all) is a clean no-op instead of a misleading rollback warn.
    local probe_rc=0
    manifest_component_state "audio" || probe_rc=$?
    case "$probe_rc" in
        0) ;;
        1)
            log_info "Audio component was not installed by this project; nothing to do (no audio records in the manifest)."
            return 0
            ;;
        *)
            log_error "Manifest at $MANIFEST_FILE is corrupt/invalid; refusing to uninstall audio profiles (no side effects performed)."
            return 1
            ;;
    esac
    # rollback_component now returns non-zero when a service/file could not be
    # restored. With `set -e` an unguarded call would abort here. Capture
    # the rc and propagate it at the very end of the function. The
    # empty-dir cleanup below runs ONLY after a successful rollback
    # (#55): on failure the directory may still hold restored files, and
    # the retained records let a retry finish the job.
    local rollback_rc=0
    rollback_component "audio" || rollback_rc=$?

    if [ "${DRY_RUN:-0}" != "1" ] && [ "$rollback_rc" -eq 0 ]; then
        # Clean up empty dirs
        sudo rmdir "$UCM_DST/conf.d/sof-rt5682" 2> /dev/null || true
    elif [ "${DRY_RUN:-0}" != "1" ]; then
        log_warn "Skipping empty-directory cleanup because audio rollback failed; it will run after a successful retry."
    fi
    # Only report success when rollback fully succeeded. A failed rollback
    # retains state for a later retry, so a SUCCESS line here
    # would mislead both users and log parsers (see docs/UNINSTALL.md).
    if [ "$rollback_rc" -eq 0 ]; then
        log_success "Audio UCM profiles removed successfully."
    else
        log_error "Uninstall incomplete; retained state will be retried (see FAIL/WARN lines above)."
    fi
    # Propagate a rollback failure only after ALL cleanup above has run.
    return "$rollback_rc"
}

# shellcheck disable=SC2120 # thin wrapper forwards caller args
uninstall_audio() {
    run_manifest_operation _uninstall_audio_body "$@"
}

# Classify a show-environment probe: $1=rc $2=captured stderr.
# Echoes reachable|absent|indeterminate. Only the connection-failure
# message (LC_ALL=C) establishes absence; any other error (incl. sudo
# denial, rc127) is indeterminate and must fail honestly.
_manager_probe_state() {
    if [ "$1" -eq 0 ]; then
        printf 'reachable\n'
        return 0
    fi
    case "${2:-}" in
        *"Failed to connect"*bus* | *DBUS_SESSION_BUS_ADDRESS*XDG_RUNTIME_DIR*not\ defined*)
            printf 'absent\n'
            ;;
        *) printf 'indeterminate\n' ;;
    esac
}

_install_audio_body() {
    log_section "Installing ALSA UCM2 Profiles for HP Pro c640 (Dratini)"

    # Pre-flight check
    check_dmi_board || true
    check_sof_audio_modules || true
    check_sof_firmware_files || true

    log_step 1 4 "Backing up existing configs and copying UCM profiles..."
    for rel in "${UCM_FILES[@]}"; do
        local src_file="$UCM_SRC/$rel"
        local dst_file="$UCM_DST/$rel"

        if [ ! -f "$src_file" ]; then
            log_error "Missing source UCM file: $src_file"
            # return (not exit): the operation wrapper must still unlock.
            return 1
        fi

        backup_file_manifest_aware "$dst_file" "audio"

        if [ "${DRY_RUN:-0}" = "1" ]; then
            log_dryrun "Install -D -m 0644 $src_file -> $dst_file"
        else
            sudo install -D -m 0644 "$src_file" "$dst_file"
            log_success "Installed $rel"
        fi
    done

    # Honest result tracking (#67), mirroring _uninstall_audio_body: capture
    # each rc, report success only on rc0, propagate at the end. Matrix:
    #   restarted + routing verified  -> success banner, rc0
    #   user manager absent (deferred) -> qualified success banner, rc0
    #     (probe state absent only; alsactl-init-fail deferred is warn-only
    #     rc0; see below)
    #   user-manager probe indeterminate -> FAIL banner, rc1, no restart
    #     attempted (any probe error other than the connection-failure
    #     message that establishes absence)
    #   restart / alsactl-init (restarted) / verify fail -> FAIL banner, rc1
    #   alsactl probe failure (could not probe via sudo) -> always rc1
    #   dry-run                        -> dry-run lines only, rc0
    local result_rc=0
    local alsactl_failed=0

    log_step 2 4 "Initializing ALSA controls..."
    if [ "${DRY_RUN:-0}" = "1" ]; then
        log_dryrun "sudo alsactl init"
    else
        # Probe alsactl in sudo's secure_path context (the caller's PATH can
        # differ from sudo's) via a sentinel protocol: sh always echoes
        # FOUND or MISSING and exits 0 iff sudo+sh ran, so stdout is a pure
        # sentinel and a bare nonzero rc never conflates sudo/sh failure
        # with a missing binary. Probe failure is unconditionally fatal
        # (result_rc=1) even when deferred: sudo already worked for the
        # step-1 installs seconds earlier, so a probe failure here is an
        # inconsistent environment, distinct from a present-but-failing
        # alsactl init (deferred policy applied after step 3 below).
        local alsactl_probe_err="" probe_out="" probe_rc=0
        alsactl_probe_err="$(mktemp "${TMPDIR:-/tmp}/c640-alsactl-probe.XXXXXX" 2> /dev/null)" || alsactl_probe_err=""
        if [ -n "$alsactl_probe_err" ]; then
            probe_out="$(sudo sh -c 'if command -v alsactl >/dev/null 2>&1; then echo FOUND; else echo MISSING; fi' 2> "$alsactl_probe_err")" || probe_rc=$?
        else
            # No err file (mktemp failed): sudo stderr inherits so probe diagnostics stay visible.
            probe_out="$(sudo sh -c 'if command -v alsactl >/dev/null 2>&1; then echo FOUND; else echo MISSING; fi')" || probe_rc=$?
        fi
        case "$probe_rc:$probe_out" in
            0:FOUND)
                # alsactl stderr stays visible; a present-but-failing alsactl
                # init means ALSA hardware controls were not initialized.
                # Fatality is deferred until restart_state is known (step 3).
                local alsactl_rc=0
                sudo alsactl init || alsactl_rc=$?
                if [ "$alsactl_rc" -ne 0 ]; then
                    log_error "alsactl init failed (rc=$alsactl_rc); ALSA hardware controls were NOT initialized (see alsactl output above)."
                    alsactl_failed=1
                else
                    log_success "ALSA controls initialized via alsactl init."
                fi
                ;;
            0:MISSING)
                # Missing alsa-utils is an environment gap, not an install
                # failure: the UCM profiles are deployed and PipeWire needs
                # no alsactl state.
                log_warn "alsactl not found; skipping ALSA control initialization (install alsa-utils to enable it)."
                ;;
            *)
                log_error "Could not probe alsactl via sudo (rc=$probe_rc); ALSA initialization NOT attempted."
                if [ -n "$probe_out" ]; then
                    log_error "sudo probe output: $probe_out"
                fi
                if [ -n "$alsactl_probe_err" ] && [ -s "$alsactl_probe_err" ]; then
                    local probe_err_text=""
                    probe_err_text="$(cat "$alsactl_probe_err" 2> /dev/null || true)"
                    if [ -n "$probe_err_text" ]; then
                        log_error "sudo probe output: $probe_err_text"
                    fi
                fi
                result_rc=1
                ;;
        esac
        if [ -n "$alsactl_probe_err" ]; then
            rm -f -- "$alsactl_probe_err" || true
        fi
    fi

    log_step 3 4 "Restarting PipeWire and WirePlumber user session..."
    local real_user real_uid
    real_user="$(get_real_user)"
    real_uid="$(get_real_user_uid)"

    # restart_state: restarted | deferred | failed | dry-run
    # restart_scope: pipewire+wireplumber (primary session-user restart) |
    #   wireplumber-only (caller fallback restart) | "" otherwise.
    # The user manager is classified independently of the restart job via
    # a `systemctl --user show-environment` probe (see _manager_probe_state)
    # in whichever context a restart would run: reachable -> restart is
    # attempted in that context; absent (connection-failure message only)
    # -> deferred, no restart attempted; any other probe error ->
    # indeterminate, failed/rc1, no restart attempted. rc alone never
    # classifies. The probe never runs in dry-run (branch checked first).
    local restart_state="deferred"
    local restart_scope=""
    # Set only when the primary user-session branch below is taken and its
    # manager proves reachable, so the wpctl verification can run in that
    # same session (F1).
    local session_user="" session_uid=""
    if [ "${DRY_RUN:-0}" = "1" ]; then
        restart_state="dry-run"
        log_dryrun "Would restart PipeWire & WirePlumber for user '$real_user' (or WirePlumber in the caller's session if no user runtime dir exists)"
    elif [ -n "$real_user" ] && [ -n "$real_uid" ] && [ -d "$RUN_USER_DIR/$real_uid" ]; then
        # Probe stderr only (stdout env dump discarded): 2>&1 before
        # >/dev/null inside $() captures stderr into probe_err.
        local probe_rc=0 probe_err=""
        probe_err="$(sudo -u "$real_user" env XDG_RUNTIME_DIR="$RUN_USER_DIR/$real_uid" LC_ALL=C systemctl --user show-environment 2>&1 > /dev/null)" || probe_rc=$?
        case "$(_manager_probe_state "$probe_rc" "$probe_err")" in
            reachable)
                session_user="$real_user"
                session_uid="$real_uid"
                restart_scope="pipewire+wireplumber"
                # systemctl stderr stays visible so a failed restart is diagnosable.
                local restart_rc=0
                sudo -u "$real_user" env XDG_RUNTIME_DIR="$RUN_USER_DIR/$real_uid" systemctl --user restart pipewire wireplumber || restart_rc=$?
                if [ "$restart_rc" -eq 0 ]; then
                    restart_state="restarted"
                    log_success "PipeWire & WirePlumber restarted for session user '$real_user'."
                else
                    restart_state="failed"
                    result_rc=1
                    log_error "Audio UCM profiles installed but PipeWire/WirePlumber NOT restarted for session user '$real_user' (systemctl rc=$restart_rc). Log out/reboot, or re-run: systemctl --user restart pipewire wireplumber"
                fi
                ;;
            absent)
                restart_state="deferred"
                log_warn "User runtime directory exists for '$real_user' but its user manager is unreachable (systemctl rc=$probe_rc: $probe_err); no restart attempted — changes will take effect after next login or reboot."
                ;;
            *)
                restart_state="failed"
                result_rc=1
                log_error "Could not probe user manager for session user '$real_user' (systemctl rc=$probe_rc: $probe_err); PipeWire/WirePlumber NOT restarted (restart not attempted). Log out/reboot, or re-run: systemctl --user restart pipewire wireplumber"
                ;;
        esac
    else
        local caller_user=""
        caller_user="$(id -un 2> /dev/null || true)"
        # Caller-context probe (stderr only; see primary branch above).
        local probe_rc=0 probe_err=""
        probe_err="$(env LC_ALL=C systemctl --user show-environment 2>&1 > /dev/null)" || probe_rc=$?
        case "$(_manager_probe_state "$probe_rc" "$probe_err")" in
            reachable)
                # systemctl stderr stays visible so a failed restart is diagnosable.
                local fallback_rc=0
                systemctl --user restart wireplumber || fallback_rc=$?
                if [ "$fallback_rc" -eq 0 ]; then
                    restart_state="restarted"
                    restart_scope="wireplumber-only"
                    log_success "WirePlumber restarted in the caller's user session (caller '$caller_user')."
                else
                    restart_state="failed"
                    result_rc=1
                    log_error "WirePlumber NOT restarted in the caller's user session (caller '$caller_user', systemctl rc=$fallback_rc). Log out/reboot, or re-run: systemctl --user restart wireplumber"
                fi
                ;;
            absent)
                restart_state="deferred"
                log_info "No active user audio session found for caller '$caller_user'; changes will take effect after next login or reboot."
                ;;
            *)
                restart_state="failed"
                result_rc=1
                log_error "Could not probe user manager for caller '$caller_user' (systemctl rc=$probe_rc: $probe_err); WirePlumber NOT restarted (restart not attempted). Log out/reboot, or re-run: systemctl --user restart wireplumber"
                ;;
        esac
    fi

    # Deferred alsactl-init policy: a present-but-failing alsactl init is
    # fatal only against a restarted session; with no restarted session
    # there is nothing to verify it against, so it stays warn-only rc0.
    # (An alsactl probe failure above is distinct and always fatal.)
    if [ "$alsactl_failed" -ne 0 ]; then
        if [ "$restart_state" = "restarted" ]; then
            result_rc=1
        else
            log_warn "alsactl init failure is not separately fatal here: no restarted session to verify against (ALSA controls may initialize after the next login/boot when the session actually starts)."
        fi
    fi

    log_step 4 4 "Verifying Audio Routing..."
    if [ "${DRY_RUN:-0}" = "1" ]; then
        log_dryrun "Verification skipped in dry-run."
        log_dryrun "Dry-run complete: no system changes were made."
        return 0
    fi

    # Both routing positives are required to call a restarted install
    # verified. When no session was (re)started (deferred, or restart
    # already failed) a missing card/sink is a warning only: there is no
    # restarted session to verify against, and deferred stays rc0 (unless
    # the alsactl probe itself failed above).
    local verify_failed=0
    if LC_ALL=C aplay -l 2> /dev/null | grep -q "sofrt5682"; then
        log_success "ALSA card 'sofrt5682' is active."
    else
        verify_failed=1
        if [ "$restart_state" = "restarted" ]; then
            log_error "Verification failed: ALSA card 'sofrt5682' not found in 'aplay -l' output; verify manually: wpctl status; aplay -l."
        else
            log_warn "ALSA card 'sofrt5682' not found in 'aplay -l' output (not separately fatal: no restarted session to verify against)."
        fi
    fi
    # wpctl talks to the user session's PipeWire: run it as the session user
    # (same -u/env shape as the restart) when the primary session branch was
    # taken; the fallback/deferred path keeps caller-context wpctl. Bare
    # VAR=val assignments under sudo require the SETENV tag (not implied by
    # env_check, which governs inherited environment), so both
    # XDG_RUNTIME_DIR and LC_ALL go through env(1) to avoid needing SETENV.
    local wpctl_status=""
    if [ -n "$session_user" ]; then
        wpctl_status="$(sudo -u "$session_user" env XDG_RUNTIME_DIR="$RUN_USER_DIR/$session_uid" LC_ALL=C wpctl status 2> /dev/null || true)"
    elif command -v wpctl > /dev/null 2>&1; then
        wpctl_status="$(LC_ALL=C wpctl status 2> /dev/null || true)"
    fi
    if printf '%s' "$wpctl_status" | grep -q "Speaker"; then
        log_success "PipeWire Speaker sink verified!"
    else
        verify_failed=1
        if [ "$restart_state" = "restarted" ]; then
            log_error "Verification failed: PipeWire Speaker sink not found in 'wpctl status' output; verify manually: wpctl status; aplay -l."
        else
            log_warn "PipeWire Speaker sink not found in 'wpctl status' output (not separately fatal: no restarted session to verify against)."
        fi
    fi
    if [ "$verify_failed" -ne 0 ] && [ "$restart_state" = "restarted" ]; then
        result_rc=1
    fi

    if [ "$result_rc" -ne 0 ]; then
        log_error "Audio UCM configuration FAILED; profiles may be installed but audio is NOT fully active (see FAIL lines above)."
        return 1
    fi
    if [ "$restart_state" = "deferred" ]; then
        log_success "Audio UCM configuration completed successfully (deferred activation): profiles installed; PipeWire/WirePlumber will activate on next login or reboot."
    elif [ "$restart_scope" = "wireplumber-only" ]; then
        log_success "Audio UCM configuration completed successfully! 🔊 Audio profiles installed and WirePlumber restarted (caller session); routing verified."
    else
        log_success "Audio UCM configuration completed successfully! 🔊 Audio profiles installed and restarted; routing verified."
    fi
    return 0
}

# All UCM backups/records + `sudo install -D` deployments are one transaction.
# shellcheck disable=SC2120 # thin wrapper forwards caller args
install_audio() {
    run_manifest_operation _install_audio_body "$@"
}

# CLI Argument Parsing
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
        install_audio
        ;;
    check)
        check_audio_status
        ;;
    uninstall)
        uninstall_audio
        ;;
esac
