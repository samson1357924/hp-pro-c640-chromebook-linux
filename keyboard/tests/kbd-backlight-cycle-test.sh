#!/usr/bin/env bash
# SPDX-License-Identifier: MIT
# SPDX-FileCopyrightText: 2026 Samson <https://github.com/samson1357924>
# shellcheck disable=SC2154,SC2034 # Daemon variables shared through source.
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
# file in place. Only login1(false) can distinguish local fallback from
# the live pre/post window, and a later flag still requires adoption.
dbus-monitor() { echo '   boolean false'; }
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
        echo 70 > "${STATE_FILE}"
        _mark_locked_snapshot
        answer=active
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
echo 'PASS: locked snapshot across consecutive suspend cycles'
