#!/usr/bin/env bash
# SPDX-License-Identifier: MIT
# SPDX-FileCopyrightText: 2026 Samson <https://github.com/samson1357924>
# shellcheck disable=SC2154,SC2034 # Daemon variables shared through source.
# shellcheck disable=SC2310,SC2312,SC2329 # Save and override functions called by the sourced daemon.
set -euo pipefail
tmp="$(mktemp -d)"
trap 'rm -rf "$tmp"' EXIT
export XDG_RUNTIME_DIR="${tmp}" C640_KBD_RESUME_PROBE_MAX=0 C640_KBD_ENABLE_IDLE_DIM=0
# shellcheck source=/dev/null
source "$(dirname "${BASH_SOURCE[0]}")/../c640-kbd-backlight-sync"
[[ "${STATE_FILE}" == "${tmp}/"* && "${HANDOFF_POINTER_FILE}" == "${tmp}/"* ]]
_session_foreground() { return 0; }
ensure_backends() { HAVE_GSD_KBD=1 HAVE_UPOWER_KBD=1; }
schedule_restore_retries() { :; }
screensaver_tristate() { echo "${answer}"; }
_locked_display_mode() { echo "${power}"; }
get_max() { echo 100; }
get_brightness() { cat "${XDG_RUNTIME_DIR}/led"; }
_dim_physical_brightness() { get_brightness; }
verify_brightness() { [[ "$(< "${XDG_RUNTIME_DIR}/led")" == "$1" ]]; }
seed_led() { echo "$1" > "${XDG_RUNTIME_DIR}/led"; }
gsd_get_pct() {
    if [[ -f "${HANDOFF_POINTER_FILE}.probe" ]]; then
        mv "${HANDOFF_POINTER_FILE}.probe" "${HANDOFF_POINTER_FILE}"
    fi
    get_brightness
}
gsd_set_pct() {
    echo "gsd:$1" >> "${XDG_RUNTIME_DIR}/writes"
    if [[ -f "${HANDOFF_POINTER_FILE}.fallback" ]]; then
        mv "${HANDOFF_POINTER_FILE}.fallback" "${HANDOFF_POINTER_FILE}"
        return 0 # Fake success. Readback mismatch would trigger UPower.
    fi
    seed_led "$1"
}
upower_set_raw() { echo "upower:$1" >> "${XDG_RUNTIME_DIR}/writes"; }
legacy_set_brightness() { echo "legacy:$1" >> "${XDG_RUNTIME_DIR}/writes"; }
_ensure_retry_epoch

cycle=0
handoff() {
    cycle=$((cycle + 1))
    printf -v token '1763800000-1000-%012x' "${cycle}"
    printf '1763800000 %s\n' "${token}" > "${CYCLE_BEGIN_FILE}"
    printf '%s %s published\n' "${token}" "$1" > "${tmp}/${token}.suspend"
    printf '%s 1763800001 suspend %s\n' "${token}" "$1" > "${tmp}/${token}.resume"
    echo "${token}" > "${HANDOFF_POINTER_FILE}"
}
resume() {
    local rc=0
    handle_resume || rc=$?
    [[ "${rc}" == "$1" ]]
}
# The inter-tick sampler and the full tick with a busy resume owner
# must leave gsd's manual-off evidence unchanged until adoption.
for path in intertick busy pending legacy; do
    answer=active power=on
    _C640_DISPLAY_RETRY=0
    echo 50 > "${STATE_FILE}"
    _mark_locked_snapshot
    level=0
    if [[ "${path}" == pending ]]; then level=80; fi
    seed_led "${level}"
    write_last_user 0 manual0
    handoff "${level}"
    : > "${XDG_RUNTIME_DIR}/writes"
    case "${path}" in
        intertick) _locked_display_reconcile ;;
        busy)
            exec 211> "${RESUME_LOCK}"
            flock -n 211
            sample_brightness_once
            exec 211>&-
            ;;
        pending | legacy)
            # Fixed paths and a three-column flag from the older hook.
            rm "${HANDOFF_POINTER_FILE}"
            mv "${tmp}/${token}.suspend" "${HANDOFF_SUSPEND_FILE}"
            printf '%s 1763800001 suspend\n' "${token}" > "${HANDOFF_RESUME_FILE}"
            if [[ "${path}" == pending ]]; then
                echo 30 > "${RESTORE_PENDING_FILE}"
                sample_brightness_once
                rm "${RESTORE_PENDING_FILE}"
            else
                _locked_display_reconcile
            fi
            ;;
        *) exit 1 ;;
    esac
    [[ "$(< "${STATE_FILE}")" == 50 ]]
    resume "${RC_DEFER}"
    [[ ! -s "${XDG_RUNTIME_DIR}/writes" && "$(< "${STATE_FILE}")" == "${level}" ]]
    [[ "$(< "${ADOPTED_CYCLE_FILE}")" == "${token}" ]]
    if [[ "${path}" == pending ]]; then
        seed_led 0
        _locked_display_reconcile
        [[ "$(< "${XDG_RUNTIME_DIR}/writes")" == gsd:80 && -f "${HANDOFF_RESUME_FILE}" ]]
    fi
    answer=inactive
    resume "${RC_DONE}"
    [[ "$(< "${tmp}/led")" == "${level}" && ! -e "${STATE_FILE}" ]]
done

# Pre publishes the suspend side first. A failed post can leave this
# file in place. A confirmed awake probe permits local fallback while
# a later flag still requires adoption.
dbus-monitor() { echo '   boolean false'; }
if declare -F _local_cycle_awake > /dev/null; then
    eval "$(declare -f _local_cycle_awake | sed '1s/_local_cycle_awake/_cycle_real_awake/')"
fi
_local_cycle_awake() { return 0; }
for layout in pointer legacy; do
    answer=active power=on
    _C640_DISPLAY_RETRY=0
    echo 50 > "${STATE_FILE}"
    seed_led 0
    handoff 80
    if [[ "${layout}" == legacy ]]; then
        rm "${HANDOFF_POINTER_FILE}"
        mv "${tmp}/${token}.suspend" "${HANDOFF_SUSPEND_FILE}"
    fi
    rm "${tmp}/${token}.resume"
    _resolve_handoff_paths
    : > "${tmp}/writes"
    _locked_display_reconcile
    [[ ! -s "${tmp}/writes" && -f "${HANDOFF_SUSPEND_PATH}" ]]
    monitor_login1
    _locked_display_reconcile
    [[ "$(< "${tmp}/writes")" == gsd:50 && -f "${HANDOFF_SUSPEND_PATH}" ]]
    [[ "$(< "${ADOPTED_CYCLE_FILE}")" != "${token}" ]]
    printf '%s 1763800001 suspend 80\n' "${token}" > "${HANDOFF_RESUME_PATH}"
    power=off
    _locked_display_reconcile
    [[ "$(< "${tmp}/writes")" == gsd:50 ]]
    answer=inactive
    resume "${RC_DONE}"
    [[ "$(< "${tmp}/led")" == 80 ]]
done

# A failed post leaves the suspend payload indefinitely. Its zero must
# protect the thaw snapshot, but cannot veto a later independent lock.
for layout in pointer legacy; do
    for initial in active inactive; do
        answer="${initial}" power=on
        _C640_DISPLAY_RETRY=0
        echo 50 > "${STATE_FILE}"
        seed_led 0
        handoff 0
        rm "${tmp}/${token}.resume"
        if [[ "${layout}" == legacy ]]; then
            rm "${HANDOFF_POINTER_FILE}"
            mv "${tmp}/${token}.suspend" "${HANDOFF_SUSPEND_FILE}"
        fi
        _resolve_handoff_paths
        : > "${tmp}/writes"
        monitor_login1
        if [[ "${initial}" == active ]]; then
            _locked_display_reconcile
            [[ ! -s "${tmp}/writes" && -f "${STATE_FILE}" ]]
            answer=inactive
            restore_from_local_state
        fi
        [[ ! -e "${STATE_FILE}" && -f "${HANDOFF_SUSPEND_PATH}" ]]
        answer=active
        seed_led 70
        handle_blank
        [[ "$(< "${STATE_FILE}")" == 70 ]]
        seed_led 0
        : > "${tmp}/writes"
        _locked_display_reconcile
        [[ "$(< "${tmp}/writes")" == gsd:70 && -f "${HANDOFF_SUSPEND_PATH}" ]]
        rm "${HANDOFF_SUSPEND_PATH}"
        answer=inactive
        restore_from_local_state
    done
done

# Even after login1(false), a late post can still confirm manual
# off. The local fallback may blank but must not relight over that zero.
answer=active power=on
_C640_DISPLAY_RETRY=0
echo 50 > "${STATE_FILE}"
seed_led 0
write_last_user 0 manual0
handoff 0
mv "${tmp}/${token}.resume" "${tmp}/late"
: > "${tmp}/writes"
monitor_login1
_locked_display_reconcile
mv "${tmp}/late" "${tmp}/${token}.resume"
_locked_display_reconcile
resume "${RC_DEFER}"
[[ ! -s "${tmp}/writes" && "$(< "${STATE_FILE}")" == 0 ]]
answer=inactive
resume "${RC_DONE}"
[[ "$(< "${tmp}/led")" == 0 ]]

# Publish a same-token post during the final generation/pointer check of
# the backend authorization. The earlier pre-only witness must not survive
# the transition to a committed but unadopted flag, including legacy paths.
# The counter lives on disk because witness checks run in command substitutions.
eval "$(declare -f _generation_still_current | sed '1s/_generation_still_current/_cycle_original_generation_still_current/')"
_generation_still_current() {
    local count=0
    [[ ! -f "${tmp}/generation-count" ]] || read -r count < "${tmp}/generation-count"
    count=$((count + 1))
    echo "${count}" > "${tmp}/generation-count"
    if [[ "${inject_late:-0}" == 1 && "${count}" == 3 ]]; then
        printf '%s 1763800001 suspend %s\n' "${token}" "${late_level}" > "${late_flag}"
    fi
    _cycle_original_generation_still_current "$@"
}
for layout in pointer legacy; do
    for late_level in 80 0; do
        answer=active power=on
        _C640_DISPLAY_RETRY=0
        echo 50 > "${STATE_FILE}"
        handoff "${late_level}"
        rm "${tmp}/${token}.resume"
        if [[ "${layout}" == legacy ]]; then
            rm "${HANDOFF_POINTER_FILE}"
            mv "${tmp}/${token}.suspend" "${HANDOFF_SUSPEND_FILE}"
        fi
        _resolve_handoff_paths
        late_flag="${HANDOFF_RESUME_PATH}"
        monitor_login1
        if [[ "${late_level}" == 0 ]]; then
            power=off
            seed_led 50
        else
            seed_led 0
        fi
        : > "${tmp}/writes"
        rm -f "${tmp}/generation-count"
        inject_late=1
        _locked_display_reconcile
        inject_late=0
        [[ "$(< "${tmp}/generation-count")" -ge 3 && -f "${late_flag}" ]]
        [[ ! -s "${tmp}/writes" ]]
        [[ "$(< "${STATE_FILE}")" == 50 ]]
        rm -f "${late_flag}" "${HANDOFF_SUSPEND_PATH}"
    done
done

# Post can commit manual-off even when the pre payload was nonzero.
# Publish at the backend gate and then perform the real adoption, proving
# that the rejected stale Set preserved the evidence needed by resume.
answer=active power=on
_C640_DISPLAY_RETRY=0
echo 50 > "${STATE_FILE}"
seed_led 0
write_last_user 0 manual0
handoff 80
rm "${tmp}/${token}.resume"
monitor_login1
late_flag="${tmp}/${token}.resume" late_level=0
: > "${tmp}/writes"
rm -f "${tmp}/generation-count"
inject_late=1
_locked_display_reconcile
inject_late=0
[[ "$(< "${tmp}/generation-count")" -ge 3 && -f "${late_flag}" && ! -s "${tmp}/writes" ]]
unset -f _generation_still_current
eval "$(declare -f _cycle_original_generation_still_current | sed '1s/_cycle_original_generation_still_current/_generation_still_current/')"
unset -f _cycle_original_generation_still_current
_resolve_handoff_paths
_pair_validity_class
[[ "${_PAIR_CLASS}" == flag-disagree ]]
resume "${RC_DEFER}"
[[ "$(< "${STATE_FILE}")" == 0 && "$(< "${tmp}/led")" == 0 && ! -s "${tmp}/writes" ]]
answer=inactive
resume "${RC_DONE}"
[[ "$(< "${tmp}/led")" == 0 ]]

# Post can also arrive during the backend gate's local generation read,
# after the first handoff check. A stale relight would defeat manual0
# confirmation when the committed level disagrees with the pre copy.
eval "$(declare -f current_restore_gen | sed '1s/current_restore_gen/_cycle_original_restore_gen/')"
current_restore_gen() {
    if [[ "${display_write_kind:-}" == reconcile && "${FUNCNAME[1]}" == _display_commit_valid && ! -e "${late_flag}" ]]; then
        printf '%s 1763800001 suspend %s\n' "${token}" "${late_level}" > "${late_flag}"
    fi
    _cycle_original_restore_gen
}
for layout in pointer legacy; do
    for late_level in 80 0; do
        answer=active power=on
        _C640_DISPLAY_RETRY=0
        echo 50 > "${STATE_FILE}"
        seed_led 0
        write_last_user 0 manual0
        handoff 80
        rm "${tmp}/${token}.resume"
        if [[ "${layout}" == legacy ]]; then
            rm "${HANDOFF_POINTER_FILE}"
            mv "${tmp}/${token}.suspend" "${HANDOFF_SUSPEND_FILE}"
        fi
        _resolve_handoff_paths
        late_flag="${HANDOFF_RESUME_PATH}"
        monitor_login1
        : > "${tmp}/writes"
        _locked_display_reconcile
        [[ -f "${late_flag}" && ! -s "${tmp}/writes" ]]
        [[ "$(< "${STATE_FILE}")" == 50 && "$(< "${tmp}/led")" == 0 ]]
        if [[ "${late_level}" == 0 ]]; then
            resume "${RC_DEFER}"
            [[ "$(< "${STATE_FILE}")" == 0 && "$(< "${tmp}/led")" == 0 && ! -s "${tmp}/writes" ]]
            answer=inactive
            resume "${RC_DONE}"
            [[ "$(< "${tmp}/led")" == 0 ]]
        fi
        rm -f "${late_flag}" "${HANDOFF_SUSPEND_PATH}"
    done
done
unset -f current_restore_gen
eval "$(declare -f _cycle_original_restore_gen | sed '1s/_cycle_original_restore_gen/current_restore_gen/')"
unset -f _cycle_original_restore_gen

# Switch A to B immediately before the second phase reads local-cycle
# at the backend gate. Both payloads exist and B has the same value.
answer=active power=on
_C640_DISPLAY_RETRY=0
echo 50 > "${STATE_FILE}"
seed_led 0
handoff 80
rm "${tmp}/${token}.resume"
monitor_login1
old_token="${token}"
printf -v next_token '1763800000-1000-%012x' "$((cycle + 1))"
printf '%s 80 published\n' "${next_token}" > "${tmp}/${next_token}.suspend"
: > "${tmp}/writes"
rm -f "${tmp}/phase-count"
eval "$(declare -f _pre_only_handoff | sed '1s/_pre_only_handoff/_cycle_original_pre_only_handoff/')"
_pre_only_handoff() {
    _cycle_original_pre_only_handoff || return 1
    local count=0
    [[ ! -f "${tmp}/phase-count" ]] || read -r count < "${tmp}/phase-count"
    count=$((count + 1))
    echo "${count}" > "${tmp}/phase-count"
    if [[ "${count}" == 6 ]]; then
        echo "${next_token}" > "${HANDOFF_POINTER_FILE}"
    fi
}
_locked_display_reconcile
[[ "$(< "${tmp}/phase-count")" -ge 6 && "$(< "${HANDOFF_POINTER_FILE}")" == "${next_token}" ]]
[[ ! -s "${tmp}/writes" && "$(< "${tmp}/led")" == 0 ]]
unset -f _pre_only_handoff
eval "$(declare -f _cycle_original_pre_only_handoff | sed '1s/_cycle_original_pre_only_handoff/_pre_only_handoff/')"
unset -f _cycle_original_pre_only_handoff
rm -f "${tmp}/${old_token}.suspend" "${tmp}/${next_token}.suspend" "${HANDOFF_POINTER_FILE}"

# A torn flag, a FIFO or a redirected adoption marker cannot authorise
# a Set. Restore all files and show the retained flag permits relighting.
answer=active power=on
_C640_DISPLAY_RETRY=0
seed_led 0
handoff 50
resume "${RC_DEFER}"
: > "${tmp}/writes"
flag="${tmp}/${token}.resume"
mv "${flag}" "${flag}.ok"
echo malformed > "${flag}"
_locked_display_reconcile
rm "${flag}"
mkfifo "${flag}"
_locked_display_reconcile
mv -f "${flag}.ok" "${flag}"
mv "${ADOPTED_CYCLE_FILE}" "${ADOPTED_CYCLE_FILE}.ok"
ln -s "${ADOPTED_CYCLE_FILE}.ok" "${ADOPTED_CYCLE_FILE}"
_locked_display_reconcile
[[ ! -s "${tmp}/writes" ]]
mv -f "${ADOPTED_CYCLE_FILE}.ok" "${ADOPTED_CYCLE_FILE}"
_locked_display_reconcile
[[ "$(< "${tmp}/writes")" == gsd:50 && -f "${flag}" ]]
answer=inactive
resume "${RC_DONE}"

# Only the pointer changes during backend preparation / after a failed
# write. The older snapshot, generation and epoch still look current.
for edge in probe fallback adopted; do
    answer=active power=on
    _C640_DISPLAY_RETRY=0
    echo 50 > "${STATE_FILE}"
    seed_led 0
    level=80
    if [[ "${edge}" == adopted ]]; then
        # Even when the replacement already has an adoption marker
        # and the same saved level, the old decision must be retired.
        level=50
        handoff "${level}"
        resume "${RC_DEFER}"
        mv "${HANDOFF_POINTER_FILE}" "${HANDOFF_POINTER_FILE}.probe"
    else
        handoff "${level}"
        mv "${HANDOFF_POINTER_FILE}" "${HANDOFF_POINTER_FILE}.${edge}"
    fi
    : > "${tmp}/writes"
    _locked_display_reconcile
    [[ "$(< "${HANDOFF_POINTER_FILE}")" == "${token}" && "$(< "${tmp}/led")" == 0 ]]
    if [[ "${edge}" != fallback ]]; then
        [[ ! -s "${tmp}/writes" ]]
    else
        [[ "$(< "${tmp}/writes")" == gsd:50 ]]
    fi
    resume "${RC_DEFER}"
    _locked_display_reconcile
    [[ "$(< "${tmp}/led")" == "${level}" && -f "${tmp}/${token}.resume" ]]
    answer=inactive
    resume "${RC_DONE}"
done

for level in 50 0 80; do
    answer=active power=on
    first="${level}"
    if [[ "${level}" == 80 ]]; then first=50; fi
    seed_led 0
    handoff "${first}"
    resume "${RC_DEFER}"
    _locked_display_reconcile
    [[ "$(< "${tmp}/led")" == "${first}" && "${STATE_FILE}" -ef "${STATE_FILE}.locked" ]]
    handoff "${level}"
    answer=unknown
    seed_led "${level}"
    if [[ "${level}" == 80 ]]; then
        mkdir "${STATE_FILE}.adopting"
        resume "${RC_FAIL}"
        [[ "${STATE_FILE}" -ef "${STATE_FILE}.locked" && "$(< "${STATE_FILE}")" == 50 ]]
        [[ -f "${tmp}/${token}.suspend" && -f "${tmp}/${token}.resume" ]]
        rmdir "${STATE_FILE}.adopting"
    fi
    resume "${RC_DEFER}"
    [[ "${STATE_FILE}" -ef "${STATE_FILE}.locked" && "$(< "${STATE_FILE}")" == "${level}" ]]
    [[ "$(< "${ADOPTED_CYCLE_FILE}")" == "${token}" && ! -e "${tmp}/${token}.suspend" ]]
    answer=active power=off
    _locked_display_reconcile
    [[ "$(< "${tmp}/led")" == 0 && -f "${tmp}/${token}.resume" && -f "${STATE_FILE}" ]]
    power=on
    _locked_display_reconcile
    [[ "$(< "${tmp}/led")" == "${level}" && -f "${tmp}/${token}.resume" && -f "${STATE_FILE}" ]]
    answer=inactive
    resume "${RC_DONE}"
    [[ ! -e "${STATE_FILE}" && ! -e "${tmp}/${token}.resume" ]]
done
# Fail only the last rename. The next adoption must promote the witness
# before the sampler has a chance to pin the replacement.
answer=active power=on
handoff 50
resume "${RC_DEFER}"
answer=unknown
handoff 60
seed_led 60
# shellcheck disable=SC2329 # Fault injection called by the sourced daemon.
mv() {
    if [[ "${!#}" == "${STATE_FILE}.locked" ]]; then return 1; fi
    command mv "$@"
}
resume "${RC_FAIL}"
unset -f mv
[[ "${STATE_FILE}" -ef "${STATE_FILE}.locked-next" && ! "${STATE_FILE}" -ef "${STATE_FILE}.locked" ]]
[[ -f "${tmp}/${token}.suspend" && -f "${tmp}/${token}.resume" ]]
resume "${RC_DEFER}"
[[ "${STATE_FILE}" -ef "${STATE_FILE}.locked" && ! -e "${STATE_FILE}.locked-next" ]]
answer=inactive
resume "${RC_DONE}"

# Simulate interruption after STATE rename, before witness promotion.
answer=unknown
seed_led 50
echo 50 > "${STATE_FILE}"
ln "${STATE_FILE}" "${STATE_FILE}.locked-next"
restore_from_local_state && exit 1
[[ -f "${STATE_FILE}" ]]
# Sampler pins the same inode before the next adoption.
_mark_locked_snapshot
handoff 50
resume "${RC_DEFER}"
[[ "${STATE_FILE}" -ef "${STATE_FILE}.locked" && ! -e "${STATE_FILE}.locked-next" ]]
ln "${STATE_FILE}" "${STATE_FILE}.locked-next"
answer=inactive
resume "${RC_DONE}"
[[ ! -e "${STATE_FILE}.locked-next" && ! -e "${STATE_FILE}.locked" ]]

# An unrelated replacement with identical content has no locked owner.
answer=unknown
echo 50 > "${STATE_FILE}.locked"
echo 50 > "${STATE_FILE}"
handoff 50
resume "${RC_DONE}"
[[ ! -e "${STATE_FILE}" && ! -e "${tmp}/${token}.resume" ]]
# The daemon itself turned the LED off. Two unknown ticks must not
# convert that zero into a fresh manual-off override at the next thaw.
_blank_periodic_enforce() { :; }
for witness in locked locked-next; do
    _C640_DISPLAY_RETRY=0
    answer=active power=off
    seed_led 50
    write_last_user 50 nonzero
    handoff 50
    resume "${RC_DEFER}"
    _locked_display_reconcile
    [[ "$(< "${tmp}/led")" == 0 ]]
    if [[ "${witness}" == locked-next ]]; then
        command mv "${STATE_FILE}.locked" "${STATE_FILE}.locked-next"
    fi
    answer=unknown
    _C640_ZERO_STREAK=0
    sample_brightness_once
    sample_brightness_once
    handoff 0
    resume "${RC_DEFER}"
    [[ "$(< "${STATE_FILE}")" == 50 && "${_C640_ZERO_STREAK}" == 0 ]]
    source_tag="$(last_user_cache_source)"
    [[ "${source_tag}" == nonzero ]]
    answer=inactive
    resume "${RC_DONE}"
    [[ "$(< "${tmp}/led")" == 50 ]]
done
# R85-10: the login1(false) signal can be missed or its local marker
# publication can fail. A fresh awake probe may recover only the same
# pre-only cycle, and a later independent lock must still blank and relight.
(
    rm -rf "${tmp:?}/"*
    _ensure_retry_epoch
    # Background guard behavior is covered separately by daemon-test.
    guard_blank() { :; }
    guard_unblank() { :; }
    _local_cycle_awake() { [[ "${awake}" == yes ]]; }
    for layout in pointer legacy; do
        for level in 80 0; do
            answer=active power=off awake=yes
            handoff "${level}"
            rm "${tmp}/${token}.resume"
            if [[ "${layout}" == legacy ]]; then
                rm "${HANDOFF_POINTER_FILE}"
                mv "${tmp}/${token}.suspend" "${HANDOFF_SUSPEND_FILE}"
            fi
            _resolve_handoff_paths
            seed_led 40
            : > "${tmp}/writes"
            handle_blank
            [[ "$(< "${tmp}/led")" == 0 && "$(< "${STATE_FILE}")" == 40 ]]
            answer=inactive
            handle_unblank
            [[ "$(< "${tmp}/led")" == 40 && ! -e "${STATE_FILE}" ]]
            answer=active power=off
            seed_led 60
            : > "${tmp}/writes"
            handle_blank
            [[ "$(< "${tmp}/led")" == 0 && "$(< "${STATE_FILE}")" == 60 ]]
            power=on
            _locked_display_reconcile
            [[ "$(< "${tmp}/led")" == 60 ]]
            rm -f "${HANDOFF_SUSPEND_PATH}" "${HANDOFF_POINTER_FILE}"
            answer=inactive
            handle_unblank
        done
    done
    # Unknown/asleep is fail-closed; once awake, the same event recovers.
    for awake in no unknown; do
        answer=active power=off
        handoff 80
        rm "${tmp}/${token}.resume"
        seed_led 40
        : > "${tmp}/writes"
        handle_blank
        [[ ! -s "${tmp}/writes" && "$(< "${tmp}/led")" == 40 ]]
        awake=yes
        handle_blank
        [[ "$(< "${tmp}/led")" == 0 ]]
        answer=inactive
        handle_unblank
        rm -f "${tmp}/${token}.suspend" "${HANDOFF_POINTER_FILE}"
    done
    # Failure of either lock or marker publication cannot authorize writes;
    # removing the fault allows the next event to recover the same cycle.
    for fault in busy marker; do
        answer=active power=off awake=yes
        handoff 80
        rm "${tmp}/${token}.resume" "${STATE_FILE}.local-cycle" 2> /dev/null || true
        seed_led 40
        : > "${tmp}/writes"
        if [[ "${fault}" == busy ]]; then
            exec 211> "${RESUME_LOCK}"
            flock -n 211
        else
            mkdir "${STATE_FILE}.local-cycle"
        fi
        handle_blank
        [[ ! -s "${tmp}/writes" && "$(< "${tmp}/led")" == 40 ]]
        if [[ "${fault}" == busy ]]; then exec 211>&-; else rmdir "${STATE_FILE}.local-cycle"; fi
        handle_blank
        [[ "$(< "${tmp}/led")" == 0 ]]
        answer=inactive
        handle_unblank
        rm -f "${tmp}/${token}.suspend" "${HANDOFF_POINTER_FILE}"
    done
    # A busy STATE_LOCK similarly prevents the marker, then recovers.
    answer=active power=on awake=yes
    handoff 0
    rm "${tmp}/${token}.resume" "${STATE_FILE}.local-cycle" 2> /dev/null || true
    echo 50 > "${STATE_FILE}"
    seed_led 0
    _resolve_handoff_paths
    exec 211> "${STATE_LOCK}"
    flock -n 211
    _recover_local_cycle
    [[ ! -e "${STATE_FILE}.local-cycle" ]]
    exec 211>&-
    startup_resume_handoff
    [[ "${STATE_FILE}" -ef "${STATE_FILE}.local-snapshot" ]]
    : > "${tmp}/writes"
    _locked_display_reconcile
    [[ ! -s "${tmp}/writes" && "$(< "${tmp}/led")" == 0 ]]
    rm -f "${tmp}/${token}.suspend" "${HANDOFF_POINTER_FILE}" "${STATE_FILE}" "${STATE_FILE}.local-cycle" "${STATE_FILE}.local-snapshot"
    # Exercise the real probe with command replies only; never invoke system
    # services. Both replies must be exact and successful.
    _local_cycle_awake() { _cycle_real_awake; }
    timeout() {
        case "$2" in
            busctl)
                printf '%s\n' "${bus_reply}"
                return "${bus_rc}"
                ;;
            systemctl)
                printf '%s\n' "${system_reply}"
                return "${system_rc}"
                ;;
            *) return 99 ;;
        esac
    }
    bus_rc=0 system_rc=0 bus_reply='b false' system_reply=inactive
    _local_cycle_awake
    for bus_reply in 'b true' 'b unknown' ''; do
        if _local_cycle_awake; then exit 1; fi
    done
    bus_reply='b false' bus_rc=1
    if _local_cycle_awake; then exit 1; fi
    bus_rc=0
    for system_reply in active activating unknown ''; do
        if _local_cycle_awake; then exit 1; fi
    done
    system_reply=inactive system_rc=1
    if _local_cycle_awake; then exit 1; fi
    unset -f timeout
    _local_cycle_awake() { [[ "${awake}" == yes ]]; }
    # A restart with no saved snapshot must not turn a stale cache into a
    # relight authorization for a pre-only manual-off handoff.
    answer=active power=off awake=yes
    rm -f "${STATE_FILE}" "${RESTORE_PENDING_FILE}" "${STATE_FILE}.local-cycle" "${STATE_FILE}.local-snapshot"
    seed_led 0
    write_last_user 50 nonzero
    handoff 0
    rm "${tmp}/${token}.resume"
    : > "${tmp}/writes"
    startup_resume_handoff
    handle_blank
    power=on
    _locked_display_reconcile
    [[ ! -s "${tmp}/writes" && "$(< "${tmp}/led")" == 0 ]]
    rm -f "${tmp}/${token}.suspend" "${HANDOFF_POINTER_FILE}" "${STATE_FILE}" "${STATE_FILE}.local-cycle" "${STATE_FILE}.local-snapshot"
    # Display power can turn off immediately after the first brightness read.
    # Both the normal and physical-dim reads use get_brightness.
    answer=active power=off awake=yes
    rm -f "${STATE_FILE}" "${RESTORE_PENDING_FILE}" "${STATE_FILE}.local-cycle" "${STATE_FILE}.local-snapshot"
    seed_led 40
    write_last_user 50 nonzero
    handoff 0
    rm "${tmp}/${token}.resume"
    get_brightness() {
        if [[ ! -e "${tmp}/first-read" ]]; then
            : > "${tmp}/first-read"
            seed_led 0
            echo 40
        else
            cat "${tmp}/led"
        fi
    }
    : > "${tmp}/writes"
    handle_blank
    power=on
    _locked_display_reconcile
    [[ "$(< "${tmp}/led")" == 40 && "$(< "${STATE_FILE}")" == 40 ]]
    [[ "$(< "${tmp}/writes")" == $'gsd:0\ngsd:40' ]]
    get_brightness() { cat "${XDG_RUNTIME_DIR}/led"; }
    rm -f "${tmp}/${token}.suspend" "${HANDOFF_POINTER_FILE}" "${STATE_FILE}" "${STATE_FILE}.local-cycle" "${STATE_FILE}.local-snapshot"
    # A committed late post never inherits the pre-only authorization.
    answer=active power=off awake=yes
    handoff 80
    rm "${tmp}/${token}.resume"
    seed_led 40
    handle_blank
    printf '%s 1763800001 suspend 80\n' "${token}" > "${tmp}/${token}.resume"
    : > "${tmp}/writes"
    power=on
    _locked_display_reconcile
    [[ ! -s "${tmp}/writes" && "$(< "${tmp}/led")" == 0 ]]
    # R85-11: stale cache must not authorize pre-only zero relight, while a
    # positive snapshot captured during a marker failure must remain usable.
    for scenario in stale invalid invalid-pending zero read-failure valid-thaw marker-failure idle-first; do
        rm -rf "${tmp:?}/"*
        _ensure_retry_epoch
        answer=active power=off awake=yes
        seed_led 0
        write_last_user 50 nonzero
        handoff 0
        rm "${tmp}/${token}.resume"
        : > "${tmp}/writes"
        case "${scenario}" in
            stale)
                # Revoke the first lock after its positive physical read.
                seed_led 40
                _dim_physical_brightness() {
                    : > "${tmp}/sampled"
                    get_brightness
                }
                screensaver_tristate() {
                    if [[ -e "${tmp}/sampled" && ! -e "${tmp}/second-lock" ]]; then
                        echo inactive
                    else
                        echo "${answer}"
                    fi
                }
                handle_blank
                : > "${tmp}/second-lock"
                seed_led 0
                _dim_physical_brightness() { get_brightness; }
                ;;
            invalid) echo garbage > "${STATE_FILE}" ;;
            invalid-pending) echo garbage > "${RESTORE_PENDING_FILE}" ;;
            read-failure) _dim_physical_brightness() { return 1; } ;;
            valid-thaw)
                echo 50 > "${STATE_FILE}"
                handle_blank
                [[ "$(< "${tmp}/led")" == 0 ]]
                : > "${tmp}/writes"
                power=on
                _locked_display_reconcile
                [[ ! -s "${tmp}/writes" && "$(< "${tmp}/led")" == 0 ]]
                answer=inactive
                handle_unblank
                [[ "$(< "${tmp}/led")" == 50 ]]
                continue
                ;;
            marker-failure)
                seed_led 40
                mkdir "${STATE_FILE}.local-cycle"
                handle_blank
                [[ ! -s "${tmp}/writes" && "$(< "${tmp}/led")" == 40 ]]
                rmdir "${STATE_FILE}.local-cycle"
                seed_led 0
                power=on
                sample_brightness_once
                _locked_display_reconcile
                [[ "$(< "${tmp}/led")" == 40 ]]
                answer=inactive
                handle_unblank
                [[ "$(< "${tmp}/led")" == 40 ]]
                continue
                ;;
            idle-first)
                answer=inactive
                seed_led 40
                threshold=1
                _idle_time_ms() { echo 100; }
                handle_blank idle
                [[ "$(< "${STATE_FILE}")" == 40 && "$(< "${tmp}/led")" == 0 ]]
                answer=active
                handle_blank
                power=on
                _locked_display_reconcile
                [[ "$(< "${tmp}/led")" == 40 ]]
                continue
                ;;
            zero) : ;;
            *) exit 1 ;;
        esac
        handle_blank
        power=on
        _locked_display_reconcile
        [[ ! -s "${tmp}/writes" && "$(< "${tmp}/led")" == 0 ]]
        answer=inactive
        handle_unblank
        [[ ! -s "${tmp}/writes" && "$(< "${tmp}/led")" == 0 ]]
        screensaver_tristate() { echo "${answer}"; }
        _dim_physical_brightness() { get_brightness; }
    done
)
echo 'PASS: locked snapshot across consecutive suspend cycles'
