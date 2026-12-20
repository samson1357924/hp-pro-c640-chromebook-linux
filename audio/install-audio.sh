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
    local audio_deadline=$((SECONDS + 120))
    log_section "HP Pro c640 Audio Hardware & Driver Status"
    check_dmi_board || true
    check_sof_audio_modules || true
    check_sof_firmware_files || true

    log_info "ALSA Sound Cards:"
    local cards="" cards_rc=0 have_timeout=1
    if ! command -v timeout > /dev/null 2>&1; then
        have_timeout=0
        log_warn "GNU timeout unavailable. Skipping ALSA and PipeWire probes."
    elif ! command -v aplay > /dev/null 2>&1; then
        log_warn "aplay is not available."
    else
        cards="$(LC_ALL=C _audio_command aplay -l 2> /dev/null)" || cards_rc=$?
        case "$cards_rc" in
            0) grep -E "^card [0-9]+:" <<< "$cards" || log_warn "No sound cards detected." ;;
            124) log_warn "aplay timed out." ;;
            *) log_warn "aplay failed (rc=$cards_rc)." ;;
        esac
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

    [ "$have_timeout" = 1 ] || return "$missing"
    if command -v wpctl > /dev/null 2>&1; then
        log_info "PipeWire Audio Sinks & Sources:"
        local wpctl_rc=0 wpctl_out=""
        wpctl_out="$(LC_ALL=C _audio_command wpctl status 2> /dev/null)" || wpctl_rc=$?
        if [ "$wpctl_rc" = 124 ]; then
            log_warn "wpctl status timed out."
        elif [ "$wpctl_rc" -ne 0 ]; then
            log_warn "  wpctl status failed (rc=$wpctl_rc); cannot check PipeWire sinks."
        else
            _parse_wpctl_status "$wpctl_out"
            WPCTL_ERR_FILE=""
            WPCTL_CTX_MODE="caller"
            _identify_speakers
            if [ "$WPCTL_MATCH" = verified ]; then
                log_success "  PipeWire Speaker sink is active (default, identity verified via inspect)!"
            elif [ "$WPCTL_MATCH" = verified-nondefault ]; then
                log_warn "  PipeWire target Speaker sink detected (identity verified) but it is NOT the current default sink (routing unchanged)."
            elif [ "$WPCTL_MATCH" = tool-failed ]; then
                if [ "$WPCTL_RC" = 124 ]; then
                    log_warn "wpctl inspect timed out."
                else
                    log_warn "wpctl inspect failed (rc=$WPCTL_RC)."
                fi
            elif [ "$WPCTL_MATCH" != absent ]; then
                log_warn "  PipeWire Speaker sink candidate found but target identity not confirmed by inspect (heuristic)."
            else
                log_warn "  Speaker sink not found in wpctl status."
            fi
            if [ "$WPCTL_MIC_PRESENT" = "1" ]; then
                log_success "  PipeWire Microphone source is active!"
            fi
        fi
    else
        log_warn "  wpctl is not available; cannot check PipeWire sinks."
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
        if [ "${DRY_RUN:-0}" = "1" ]; then
            log_dryrun "Uninstall preview complete; no component changes were applied."
        else
            log_success "Audio UCM profiles removed successfully."
        fi
    elif [ "${DRY_RUN:-0}" = "1" ]; then
        log_error "Uninstall preview failed; no component changes were applied."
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
# Echoes reachable|absent|indeterminate. Only clearly "no session/no
# socket/unbooted" diagnostics (LC_ALL=C) establish absence; permission
# denied, timeouts, or other connection/transport errors are indeterminate
# and must fail honestly (no restart, no deferred rc0).
_manager_probe_state() {
    if [ "$1" -eq 0 ]; then
        printf 'reachable\n'
        return 0
    fi
    if [ "$1" -ne 1 ]; then
        printf 'indeterminate\n'
        return
    fi
    case "${2:-}" in
        "Failed to connect to "*bus*": No such file or directory" | "Failed to connect to "*bus*": Connection refused" | "Failed to connect to "*bus*": No medium found" | "Failed to connect to socket "*": No such file or directory" | "Failed to connect to socket "*": Connection refused" | "Failed to connect to "*bus*"DBUS_SESSION_BUS_ADDRESS"*not\ defined* | "Failed to connect to "*bus*"XDG_RUNTIME_DIR"*not\ defined* | "System has not been booted with systemd"*)
            printf 'absent\n'
            ;;
        *) printf 'indeterminate\n' ;;
    esac
}

# Reserve one second for forced termination of a stuck process group.
_audio_command() {
    local remaining=$((audio_deadline - SECONDS - 1))
    if ((remaining <= 0)); then
        echo "Audio verification deadline exceeded" >&2
        return 124
    fi
    if ((remaining > 15)) && [ "$1" != sleep ]; then
        remaining=15
    fi
    local rc=0
    timeout -k 1 "$remaining" "$@" || rc=$?
    case "$rc" in
        124 | 137)
            echo "Audio command timed out: $1" >&2
            return 124
            ;;
    esac
    return "$rc"
}

# Collect all sinks in Audio/Sinks. Identity comes from inspect.
# Leading box-drawing glyphs are stripped byte/char-wise until the
# first [A-Za-z0-9*] character, so section lines become `Audio` /
# `Sinks:` etc. and entries become an optional `*` then digits.
_parse_wpctl_status() {
    local _line="" _rest="" _first="" _entry="" _after="" _desc="" _id=""
    local _in_audio=0 _in_sinks=0 _in_sources=0 _is_default=0
    WPCTL_IDS=()
    WPCTL_LINES=()
    WPCTL_DEFAULTS=()
    WPCTL_MIC_PRESENT=0
    while IFS= read -r _line; do
        _rest="$_line"
        while [ -n "$_rest" ]; do
            _first="${_rest:0:1}"
            case "$_first" in
                [A-Za-z0-9*]) break ;;
                *) _rest="${_rest#?}" ;;
            esac
        done
        if [ "$_rest" = "Audio" ]; then
            _in_audio=1
            _in_sinks=0
            _in_sources=0
            continue
        fi
        if [ "$_rest" = "Video" ]; then
            _in_audio=0
            _in_sinks=0
            _in_sources=0
            continue
        fi
        if [ "$_in_audio" -eq 0 ]; then
            continue
        fi
        case "$_rest" in
            Sinks:*)
                _in_sinks=1
                _in_sources=0
                continue
                ;;
            Sources:*)
                _in_sources=1
                _in_sinks=0
                continue
                ;;
            "Sink endpoints:"* | "Source endpoints:"* | Filters:* | Streams:* | Devices:*)
                _in_sinks=0
                _in_sources=0
                continue
                ;;
        esac
        if [ "$_in_sinks" -eq 0 ] && [ "$_in_sources" -eq 0 ]; then
            continue
        fi
        _entry="$_rest"
        _is_default=0
        case "$_entry" in
            \**)
                _is_default=1
                _entry="${_entry#?}"
                ;;
        esac
        while [ -n "$_entry" ]; do
            _first="${_entry:0:1}"
            case "$_first" in
                " " | $'\t') _entry="${_entry#?}" ;;
                *) break ;;
            esac
        done
        case "$_entry" in
            *". "*)
                _id="${_entry%%.*}"
                _after="${_entry#*. }"
                ;;
            *)
                continue
                ;;
        esac
        case "$_id" in
            *[!0-9]* | "")
                continue
                ;;
        esac
        case "$_after" in
            *" [vol:"*) _desc="${_after%%" [vol:"*}" ;;
            *) _desc="$_after" ;;
        esac
        while [ -n "$_desc" ]; do
            case "$_desc" in
                *" " | *$'\t') _desc="${_desc%?}" ;;
                *) break ;;
            esac
        done
        if [ "$_in_sources" -eq 1 ]; then
            case "$_desc" in
                *Mic*) WPCTL_MIC_PRESENT=1 ;;
            esac
            continue
        fi
        WPCTL_IDS+=("$_id")
        WPCTL_LINES+=("$_line")
        WPCTL_DEFAULTS+=("$_is_default")
    done <<< "${1:-}"
    return 0
}

# Run wpctl in the configured context. The caller sets WPCTL_CTX_MODE
# (session|caller), WPCTL_CTX_USER/WPCTL_CTX_UID (session mode), and
# WPCTL_ERR_FILE (may be ""). Sets WPCTL_RC, WPCTL_OUT, and
# WPCTL_ERR_TEXT; always returns 0. Assignments go through env(1)
# only (sudoers SETENV is not assumed).
_run_wpctl() {
    WPCTL_RC=0
    WPCTL_OUT=""
    WPCTL_ERR_TEXT=""
    local _err_target="/dev/null"
    if [ -n "${WPCTL_ERR_FILE:-}" ]; then
        _err_target="$WPCTL_ERR_FILE"
    fi
    if [ "${WPCTL_CTX_MODE:-caller}" = "session" ]; then
        WPCTL_OUT="$(_audio_command sudo -u "$WPCTL_CTX_USER" env XDG_RUNTIME_DIR="$RUN_USER_DIR/$WPCTL_CTX_UID" LC_ALL=C wpctl "$@" 2> "$_err_target")" || WPCTL_RC=$?
    else
        WPCTL_OUT="$(LC_ALL=C _audio_command wpctl "$@" 2> "$_err_target")" || WPCTL_RC=$?
    fi
    if [ -n "${WPCTL_ERR_FILE:-}" ] && [ -f "$WPCTL_ERR_FILE" ]; then
        WPCTL_ERR_TEXT="$(cat "$WPCTL_ERR_FILE" 2> /dev/null || true)"
        : > "$WPCTL_ERR_FILE" || true
    fi
    return 0
}

_run_wpctl_status() {
    _run_wpctl status
}

_run_wpctl_inspect() {
    _run_wpctl inspect "${1:-}"
}

# UCM endpoint properties survive display name changes. Only fall back
# to the status label when neither endpoint property is available.
_wpctl_inspect_confirms_sofrt5682() {
    [ "${1:-1}" -eq 0 ] || return 1
    local label=0
    [[ "$3" == *Speaker* ]] && label=1
    awk -F '"' -v label="$label" '
        { sub(/^[[:space:]*]+/, "") }
        /^alsa\.card_name[[:space:]]*=/ { card = ($2 == "sof-rt5682") }
        /^media\.class[[:space:]]*=/ && $2 != "Audio/Sink" { bad=1 }
        /^device\.profile\.name[[:space:]]*=/ {
            endpoint=1
            if ($2 !~ /: Speaker: sink$/) bad=1
        }
        /^node\.name[[:space:]]*=/ && $2 ~ /__.*__sink$/ {
            endpoint=1
            if ($2 !~ /__Speaker__sink$/) bad=1
        }
        END { exit !(card && !bad && (endpoint || label)) }
    ' <<< "$2"
}

# Prefer a confirmed default, then any confirmed nondefault.
_identify_speakers() {
    local pass i inspected=0 failed_rc=0 failed_err=""
    WPCTL_MATCH=absent
    WPCTL_SINK_LINE=""
    for pass in 1 0; do
        for i in "${!WPCTL_IDS[@]}"; do
            [ "${WPCTL_DEFAULTS[i]}" = "$pass" ] || continue
            if [ "$inspected" -ge 16 ]; then
                failed_rc=1
                failed_err="sink inspection limit reached"
                break 2
            fi
            inspected=$((inspected + 1))
            _run_wpctl_inspect "${WPCTL_IDS[i]}"
            if _wpctl_inspect_confirms_sofrt5682 "$WPCTL_RC" "$WPCTL_OUT" "${WPCTL_LINES[i]}"; then
                WPCTL_SINK_LINE="${WPCTL_LINES[i]}"
                WPCTL_MATCH=verified
                if [ "$pass" = 0 ]; then
                    WPCTL_MATCH=verified-nondefault
                fi
                return 0
            fi
            if [ "$WPCTL_RC" -ne 0 ]; then
                failed_rc="$WPCTL_RC"
                failed_err="${WPCTL_ERR_TEXT:-wpctl inspect failed (rc=$WPCTL_RC)}"
                case "$WPCTL_RC" in
                    124)
                        # An individual inspect may time out before the shared deadline.
                        if ((SECONDS + 1 >= audio_deadline)); then break 2; fi
                        ;;
                    127) break 2 ;;
                esac
            elif [[ "${WPCTL_LINES[i]}" != *Speaker* ]]; then
                continue
            elif [ "$pass" = 1 ]; then
                WPCTL_SINK_LINE="${WPCTL_LINES[i]}"
                WPCTL_MATCH=unassociated
            elif [ "$WPCTL_MATCH" = absent ]; then
                WPCTL_SINK_LINE="${WPCTL_LINES[i]}"
                WPCTL_MATCH=present-not-default
            fi
        done
    done
    if [ "$failed_rc" -ne 0 ]; then
        WPCTL_RC="$failed_rc"
        WPCTL_ERR_TEXT="$failed_err"
        WPCTL_MATCH=tool-failed
    fi
}

_install_audio_body() {
    if [ "${DRY_RUN:-0}" != 1 ] && ! command -v timeout > /dev/null; then
        log_error "Audio install requires timeout (coreutils)"
        return 1
    fi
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
    #     (probe state absent only; verification misses are warn-only when
    #     no restarted session exists)
    #   user-manager probe indeterminate -> FAIL banner, rc1, no restart
    #     attempted (absence only on explicit no-session/no-socket evidence)
    #   restart / verify fail (restarted) -> FAIL banner, rc1
    #   alsactl init failure (present-but-failing) -> FAIL banner, rc1
    #   alsactl probe failure (could not probe via sudo) -> always rc1
    #   dry-run                        -> dry-run lines only, rc0
    local audio_deadline=$((SECONDS + 120))
    local result_rc=0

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
            probe_out="$(_audio_command sudo sh -c 'if command -v alsactl >/dev/null 2>&1; then echo FOUND; else echo MISSING; fi' 2> "$alsactl_probe_err")" || probe_rc=$?
        else
            # No err file (mktemp failed): sudo stderr inherits so probe diagnostics stay visible.
            probe_out="$(_audio_command sudo sh -c 'if command -v alsactl >/dev/null 2>&1; then echo FOUND; else echo MISSING; fi')" || probe_rc=$?
        fi
        case "$probe_rc:$probe_out" in
            0:FOUND)
                # alsactl stderr stays visible; a present-but-failing alsactl
                # init means ALSA hardware controls were not initialized. This
                # is a real init failure (not a missing tool): fail the install
                # even if no user session was restarted (deferred/failed paths),
                # otherwise we would print a FAIL line above but still succeed.
                local alsactl_rc=0
                _audio_command sudo alsactl init || alsactl_rc=$?
                if [ "$alsactl_rc" -ne 0 ]; then
                    log_error "alsactl init failed (rc=$alsactl_rc); ALSA hardware controls were NOT initialized (see alsactl output above)."
                    result_rc=1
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
    real_user="${SUDO_USER:-}"
    if [ -z "$real_user" ] || [ "$real_user" = root ]; then
        real_user="${USER:-$EUID}"
    fi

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
    local wpctl_context_unavailable=0
    if [ "${DRY_RUN:-0}" = "1" ]; then
        restart_state="dry-run"
        log_dryrun "Would restart PipeWire & WirePlumber for user '$real_user' (or WirePlumber in the caller's session; deferred to next login if no user manager is reachable)"
    elif ! real_uid="$(_audio_command id -u -- "$real_user")" || [[ ! "$real_uid" =~ ^[0-9]+$ ]]; then
        log_error "Could not resolve UID for '$real_user'. No restart attempted."
        restart_state="failed"
        result_rc=1
        wpctl_context_unavailable=1
    elif [ -d "$RUN_USER_DIR/$real_uid" ]; then
        # Probe stderr only (stdout env dump discarded): 2>&1 before
        # >/dev/null inside $() captures stderr into probe_err.
        local probe_rc=0 probe_err=""
        probe_err="$(_audio_command sudo -u "$real_user" env XDG_RUNTIME_DIR="$RUN_USER_DIR/$real_uid" LC_ALL=C systemctl --user show-environment 2>&1 > /dev/null)" || probe_rc=$?
        case "$(_manager_probe_state "$probe_rc" "$probe_err")" in
            reachable)
                session_user="$real_user"
                session_uid="$real_uid"
                restart_scope="pipewire+wireplumber"
                # systemctl stderr stays visible so a failed restart is diagnosable.
                local restart_rc=0
                _audio_command sudo -u "$real_user" env XDG_RUNTIME_DIR="$RUN_USER_DIR/$real_uid" systemctl --user restart pipewire wireplumber || restart_rc=$?
                if [ "$restart_rc" -eq 0 ]; then
                    restart_state="restarted"
                    log_success "PipeWire & WirePlumber restarted for session user '$real_user'."
                else
                    restart_state="failed"
                    result_rc=1
                    if [ "$restart_rc" = 124 ]; then
                        log_error "systemctl restart timed out. The submitted job may still complete."
                    else
                        log_error "Audio UCM profiles installed but PipeWire/WirePlumber NOT restarted for session user '$real_user' (systemctl rc=$restart_rc). Log out/reboot, or re-run: systemctl --user restart pipewire wireplumber"
                    fi
                fi
                ;;
            absent)
                restart_state="deferred"
                wpctl_context_unavailable=1
                log_warn "User runtime directory exists for '$real_user' but its user manager is unreachable (systemctl rc=$probe_rc: $probe_err); no restart attempted — changes will take effect after next login or reboot."
                ;;
            *)
                restart_state="failed"
                result_rc=1
                wpctl_context_unavailable=1
                log_error "Could not probe user manager for session user '$real_user' (systemctl rc=$probe_rc: $probe_err); PipeWire/WirePlumber NOT restarted (restart not attempted). Log out/reboot, or re-run: systemctl --user restart pipewire wireplumber"
                ;;
        esac
    elif [ "$real_uid" != "$EUID" ]; then
        restart_state="deferred"
        wpctl_context_unavailable=1
        log_warn "No runtime directory for '$real_user' (UID $real_uid). Skipping unrelated caller session (UID $EUID). Changes will take effect after next login or reboot."
    else
        local caller_user=""
        caller_user="$EUID"
        # Caller-context probe (stderr only; see primary branch above).
        local probe_rc=0 probe_err=""
        probe_err="$(_audio_command env LC_ALL=C systemctl --user show-environment 2>&1 > /dev/null)" || probe_rc=$?
        case "$(_manager_probe_state "$probe_rc" "$probe_err")" in
            reachable)
                # systemctl stderr stays visible so a failed restart is diagnosable.
                local fallback_rc=0
                _audio_command systemctl --user restart wireplumber || fallback_rc=$?
                if [ "$fallback_rc" -eq 0 ]; then
                    restart_state="restarted"
                    restart_scope="wireplumber-only"
                    log_success "WirePlumber restarted in the caller's user session (caller '$caller_user')."
                else
                    restart_state="failed"
                    result_rc=1
                    if [ "$fallback_rc" = 124 ]; then
                        log_error "systemctl restart timed out. The submitted job may still complete."
                    else
                        log_error "WirePlumber NOT restarted in the caller's user session (caller '$caller_user', systemctl rc=$fallback_rc). Log out/reboot, or re-run: systemctl --user restart wireplumber"
                    fi
                fi
                ;;
            absent)
                restart_state="deferred"
                log_info "No active user audio session found for caller '$caller_user'; changes will take effect after next login or reboot."
                ;;
            *)
                restart_state="failed"
                result_rc=1
                local remediation=""
                case "$probe_err" in
                    *"No such file"* | *"command not found"*) remediation="" ;;
                    *) remediation=" Log out/reboot, or re-run: systemctl --user restart wireplumber" ;;
                esac
                log_error "Could not probe user manager for caller '$caller_user' (systemctl rc=$probe_rc: $probe_err); WirePlumber NOT restarted (restart not attempted).$remediation"
                ;;
        esac
    fi

    # (alsactl init failures are fatal regardless of restart_state; probe/absent cases handled above.)

    log_step 4 4 "Verifying Audio Routing..."
    if [ "${DRY_RUN:-0}" = "1" ]; then
        log_dryrun "Verification skipped in dry-run."
        log_dryrun "Dry-run complete: no system changes were made."
        return 0
    fi

    # Step 4 checks enumeration, not playback: aplay proves the kernel
    # card exists and wpctl status/inspect prove a PipeWire sink is
    # enumerated and associated with sofrt5682. Sink tiers (see
    # _parse_wpctl_status): verified-default (default + line-associated)
    # > present-not-default > default-unassociated > absent; a negative
    # `wpctl inspect` card_name downgrades a line-tier default.
    # Bounded polling runs only when a session was restarted (the sink
    # may still be enumerating); otherwise a single attempt is made.
    # Tool missing/failed is reported distinctly from a sink that is
    # genuinely absent. Both routing positives are required to call a
    # restarted install verified. When no session was (re)started
    # (deferred, or restart already failed) a missing card/sink is a
    # warning only: there is no restarted session to verify against,
    # and deferred stays rc0 (unless the alsactl probe failed above).
    local verify_failed=0
    local verify_err_file=""
    verify_err_file="$(mktemp "${TMPDIR:-/tmp}/c640-verify-err.XXXXXX" 2> /dev/null)" || verify_err_file=""
    local poll_attempts="${CROS_ENABLEMENT_WPCTL_VERIFY_ATTEMPTS:-10}"
    local poll_interval="${CROS_ENABLEMENT_WPCTL_VERIFY_INTERVAL:-1}"
    local poll_interval_int=""
    # Length-cap before any arithmetic: uncapped digit strings wrap
    # bash arithmetic ("integer expected" / negative values). The
    # regexes bound attempts to <=4 digits and the interval integer
    # part to <=4 digits, so the arithmetic below only ever sees
    # capped values (<=9999).
    if [[ ! $poll_attempts =~ ^[0-9]{1,4}$ ]]; then
        log_warn "Invalid CROS_ENABLEMENT_WPCTL_VERIFY_ATTEMPTS '$poll_attempts'; using default 10"
        poll_attempts=10
    elif [ "$((10#$poll_attempts))" -lt 1 ] || [ "$((10#$poll_attempts))" -gt 3600 ]; then
        log_warn "Invalid CROS_ENABLEMENT_WPCTL_VERIFY_ATTEMPTS '$poll_attempts'; using default 10"
        poll_attempts=10
    else
        poll_attempts=$((10#$poll_attempts))
    fi
    if [[ ! $poll_interval =~ ^[0-9]{1,4}([.][0-9]{1,3})?$ ]]; then
        log_warn "Invalid CROS_ENABLEMENT_WPCTL_VERIFY_INTERVAL '$poll_interval'; using default 1"
        poll_interval=1
    else
        poll_interval_int="${poll_interval%%.*}"
        if [ "$((10#$poll_interval_int))" -gt 3600 ]; then
            log_warn "Invalid CROS_ENABLEMENT_WPCTL_VERIFY_INTERVAL '$poll_interval'; using default 1"
            poll_interval=1
        fi
    fi
    poll_interval_int=$((10#${poll_interval%%.*}))
    poll_interval="${poll_interval_int}${poll_interval#${poll_interval%%.*}}"
    # Cap total verification wait to a practical bound (R77-09/R77-14): avoid
    # holding the manifest lock for excessively long stalled polls. Use a
    # ceiling for fractional intervals so 0.9s cannot bypass the cap.
    local _total_budget=0
    local _budget_interval_int="${poll_interval_int:-1}"
    case "$poll_interval" in
        *.*) _budget_interval_int=$((10#${poll_interval_int:-0} + 1)) ;;
    esac
    if [ "$_budget_interval_int" -lt 1 ]; then
        _budget_interval_int=1
    fi
    _total_budget=$((poll_attempts * _budget_interval_int))
    if [ "$_total_budget" -gt 120 ]; then
        log_warn "Verification total budget (${poll_attempts}x${poll_interval}s, budgeted ${_total_budget}s) exceeds 120s; capping to 10 attempts x 1s"
        poll_attempts=10
        poll_interval=1
        poll_interval_int=1
    fi

    # aplay: the kernel card is not asynchronous, so a single shot is
    # enough. Missing tool, failing tool, and absent card are distinct.
    local aplay_state="absent" aplay_rc=0 aplay_out="" aplay_err_text="" aplay_err_first=""
    if ! command -v aplay > /dev/null 2>&1; then
        aplay_state="missing"
    else
        if [ -n "$verify_err_file" ]; then
            aplay_out="$(LC_ALL=C _audio_command aplay -l 2> "$verify_err_file")" || aplay_rc=$?
            aplay_err_text="$(cat "$verify_err_file" 2> /dev/null || true)"
            : > "$verify_err_file" || true
        else
            aplay_out="$(LC_ALL=C _audio_command aplay -l 2> /dev/null)" || aplay_rc=$?
        fi
        if [ "$aplay_rc" -ne 0 ]; then
            aplay_state="failed"
            if [ "$aplay_rc" -eq 124 ]; then result_rc=1; fi
            aplay_err_first="$(printf '%s\n' "$aplay_err_text" | head -n 1)"
        elif printf '%s\n' "$aplay_out" | grep -Eq '^card [0-9]+: sofrt5682[[:space:]]'; then
            aplay_state="ok"
        else
            aplay_state="absent"
        fi
    fi
    case "$aplay_state" in
        ok)
            log_success "ALSA card 'sofrt5682' is active."
            ;;
        missing)
            verify_failed=1
            if [ "$restart_state" = "restarted" ]; then
                log_error "Verification failed: aplay is not available (install alsa-utils to enable verification); verify manually after installing it: aplay -l."
            else
                log_warn "aplay is not available (install alsa-utils to enable verification); verify manually after installing it: aplay -l (not separately fatal: no restarted session to verify against)."
            fi
            ;;
        failed)
            verify_failed=1
            if [ "$aplay_rc" -eq 124 ]; then
                log_error "Verification failed: aplay timed out (rc=124)."
            elif [ "$restart_state" = "restarted" ]; then
                log_error "Verification failed: 'aplay -l' failed (rc=$aplay_rc: $aplay_err_first); verify manually: wpctl status; aplay -l."
            else
                log_warn "'aplay -l' failed (rc=$aplay_rc: $aplay_err_first); verify manually: wpctl status; aplay -l (not separately fatal: no restarted session to verify against)."
            fi
            ;;
        *)
            verify_failed=1
            if [ "$restart_state" = "restarted" ]; then
                log_error "Verification failed: ALSA card 'sofrt5682' not found in 'aplay -l' output; verify manually: wpctl status; aplay -l."
            else
                log_warn "ALSA card 'sofrt5682' not found in 'aplay -l' output (not separately fatal: no restarted session to verify against)."
            fi
            ;;
    esac

    # wpctl talks to the user session's PipeWire: run it as the session
    # user (same -u/env shape as the restart) when the primary session
    # branch was taken; the fallback/deferred path keeps caller-context
    # wpctl. When the primary session's manager was unreachable
    # (wpctl_context_unavailable), caller-context wpctl would query
    # the wrong session, so verification is skipped instead. Bare
    # VAR=val assignments under sudo require the SETENV tag (not
    # implied by env_check, which governs inherited environment), so
    # XDG_RUNTIME_DIR and LC_ALL go through env(1) (see _run_wpctl).
    local wpctl_mode="" wpctl_outcome=""
    local wpctl_last_rc=0 wpctl_last_err="" wpctl_matched_line=""
    local wpctl_bound=1 wpctl_attempt=1 _has_rt=0 _has_card=0
    if [ "$restart_state" = "restarted" ]; then
        wpctl_bound="$poll_attempts"
    fi
    if [ "$wpctl_context_unavailable" -ne 0 ]; then
        wpctl_mode="none"
    elif [ -n "$session_user" ]; then
        wpctl_mode="session"
        WPCTL_CTX_MODE="session"
        WPCTL_CTX_USER="$session_user"
        WPCTL_CTX_UID="$session_uid"
    else
        wpctl_mode="caller"
        WPCTL_CTX_MODE="caller"
        WPCTL_CTX_USER=""
        WPCTL_CTX_UID=""
    fi
    WPCTL_ERR_FILE="$verify_err_file"
    if [ "$wpctl_mode" = "none" ]; then
        wpctl_outcome="skipped"
    elif [ "$wpctl_mode" = "caller" ] && ! command -v wpctl > /dev/null 2>&1; then
        wpctl_outcome="missing"
    else
        wpctl_attempt=1
        while [ "$wpctl_attempt" -le "$wpctl_bound" ]; do
            _run_wpctl_status
            wpctl_outcome="tool-failed"
            wpctl_matched_line=""
            if [ "$WPCTL_RC" -eq 0 ]; then
                _parse_wpctl_status "$WPCTL_OUT"
                _identify_speakers
                wpctl_outcome="$WPCTL_MATCH"
                wpctl_matched_line="$WPCTL_SINK_LINE"
            fi
            if [ "$wpctl_outcome" = verified ]; then
                break
            fi
            if [ "$wpctl_outcome" = tool-failed ]; then
                wpctl_last_rc="$WPCTL_RC"
                wpctl_last_err="$WPCTL_ERR_TEXT"
                case "$WPCTL_RC:$WPCTL_ERR_TEXT" in
                    124:*)
                        result_rc=1
                        break
                        ;;
                    127:* | *"command not found"*)
                        wpctl_outcome=missing
                        break
                        ;;
                esac
            fi
            if [ "$wpctl_attempt" -lt "$wpctl_bound" ]; then
                _audio_command sleep "$poll_interval" || {
                    wpctl_last_rc=$?
                    wpctl_outcome=wait-failed
                    result_rc=1
                    break
                }
            fi
            wpctl_attempt=$((wpctl_attempt + 1))
        done
    fi
    if [ -n "$verify_err_file" ]; then
        rm -f -- "$verify_err_file" || true
    fi
    case "$wpctl_outcome" in
        verified)
            log_success "PipeWire Speaker sink verified!"
            log_info "Verified sink: $WPCTL_SINK_LINE (identity confirmed via inspect)"
            ;;
        verified-nondefault)
            log_warn "PipeWire target Speaker sink (sof-rt5682) is present and identity-verified but is NOT the current default sink (matched: $wpctl_matched_line). Current default routing unchanged; set the Speaker as default in your audio settings if you want it used by default."
            ;;
        skipped)
            verify_failed=1
            log_warn "PipeWire verification skipped: the session user's manager was not reachable, so caller-context wpctl would query the wrong session (not separately fatal: no restarted session to verify against)."
            ;;
        missing)
            verify_failed=1
            if [ "$restart_state" = "restarted" ]; then
                log_error "Verification failed: PipeWire Speaker sink could not be verified: wpctl is not available in the $wpctl_mode context (wpctl ships with wireplumber; install it and re-run)."
            else
                log_warn "Could not verify PipeWire Speaker sink: wpctl is not available in the $wpctl_mode context (wpctl ships with wireplumber; install it and re-run) (not separately fatal: no restarted session to verify against)."
            fi
            ;;
        wait-failed)
            verify_failed=1
            if [ "$wpctl_last_rc" -eq 124 ]; then
                log_error "Verification failed: polling wait timed out after attempt $wpctl_attempt (rc=124)."
            else
                log_error "Verification failed: polling wait failed after attempt $wpctl_attempt (rc=$wpctl_last_rc)."
            fi
            ;;
        tool-failed)
            verify_failed=1
            if [ "$wpctl_last_rc" -eq 124 ]; then
                log_error "Verification failed: PipeWire probe timed out on attempt $wpctl_attempt (rc=124: $wpctl_last_err)."
            elif [ "$restart_state" = "restarted" ]; then
                log_error "Verification failed: PipeWire Speaker sink not ready after $wpctl_bound attempt(s) (last wpctl rc=$wpctl_last_rc: $wpctl_last_err); verify manually: wpctl status; aplay -l."
            else
                log_warn "Could not verify PipeWire Speaker sink: wpctl failed (rc=$wpctl_last_rc: $wpctl_last_err) (not separately fatal: no restarted session to verify against)."
            fi
            ;;
        present-not-default)
            verify_failed=1
            if [ "$restart_state" = "restarted" ]; then
                log_error "Verification failed: PipeWire Speaker sink present but not the default sink (matched: $wpctl_matched_line); verify manually: wpctl status; aplay -l."
            else
                log_warn "Could not verify PipeWire Speaker sink present but not the default sink (matched: $wpctl_matched_line) (not separately fatal: no restarted session to verify against)."
            fi
            ;;
        unassociated)
            verify_failed=1
            if [ "$restart_state" = "restarted" ]; then
                log_error "Verification failed: PipeWire Speaker sink present but not associated with sofrt5682 (matched: $wpctl_matched_line); verify manually: wpctl status; aplay -l."
            else
                log_warn "PipeWire Speaker sink present but not associated with sofrt5682 (matched: $wpctl_matched_line) (not separately fatal: no restarted session to verify against)."
            fi
            ;;
        absent)
            verify_failed=1
            if [ "$restart_state" = "restarted" ]; then
                log_error "Verification failed: PipeWire Speaker sink timed out after $wpctl_bound attempt(s): PipeWire Speaker sink (default sink associated with sofrt5682) not found in Audio Sinks of 'wpctl status'; verify manually: wpctl status; aplay -l."
            else
                log_warn "Could not verify PipeWire Speaker sink (default sink associated with sofrt5682) not found in Audio Sinks of 'wpctl status' (not separately fatal: no restarted session to verify against)."
            fi
            ;;
        *)
            verify_failed=1
            if [ "$restart_state" = "restarted" ]; then
                log_error "Verification failed: PipeWire Speaker sink (default sink associated with sofrt5682) not found in Audio Sinks of 'wpctl status'; verify manually: wpctl status; aplay -l."
            else
                log_warn "Could not verify PipeWire Speaker sink (default sink associated with sofrt5682) not found in Audio Sinks of 'wpctl status' (not separately fatal: no restarted session to verify against)."
            fi
            ;;
    esac
    if [ "$verify_failed" -ne 0 ] && [ "$restart_state" = "restarted" ]; then
        result_rc=1
    fi

    if [ "$result_rc" -ne 0 ]; then
        log_error "Audio UCM configuration FAILED; profiles may be installed but audio is NOT fully active (see FAIL lines above)."
        return 1
    fi
    if [ "$restart_state" = "deferred" ]; then
        log_success "Audio UCM configuration completed successfully (deferred activation): profiles installed; PipeWire/WirePlumber will activate on next login or reboot."
    elif [ "${wpctl_outcome:-}" = "verified-nondefault" ] && [ "$restart_scope" = "wireplumber-only" ]; then
        log_success "Audio UCM configuration completed successfully! 🔊 Audio profiles installed and WirePlumber restarted (caller session); target sof-rt5682 Speaker sink is present and identity-verified but NOT the default (routing unchanged)."
    elif [ "${wpctl_outcome:-}" = "verified-nondefault" ]; then
        log_success "Audio UCM configuration completed successfully! 🔊 Audio profiles installed and restarted; target sof-rt5682 Speaker sink is present and identity-verified but NOT the default (routing unchanged)."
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
