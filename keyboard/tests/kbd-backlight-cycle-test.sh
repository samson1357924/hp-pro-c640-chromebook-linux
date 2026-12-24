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
ensure_backends() { HAVE_GSD_KBD=1; }
schedule_restore_retries() { :; }
screensaver_tristate() { echo "${answer}"; }
_locked_display_mode() { echo "${power}"; }
get_max() { echo 100; }
get_brightness() { cat "${tmp}/led"; }
_dim_physical_brightness() { get_brightness; }
verify_brightness() { [[ "$(< "${tmp}/led")" == "$1" ]]; }
set_brightness() { echo "$1" > "${tmp}/led"; }
_display_write() { set_brightness "$7"; }
_write_staged_restore() { set_brightness "$1"; }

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
for level in 50 0 80; do
    answer=active power=on
    first="${level}"
    if [[ "${level}" == 80 ]]; then first=50; fi
    set_brightness 0
    handoff "${first}"
    resume "${RC_DEFER}"
    _locked_display_reconcile
    [[ "$(< "${tmp}/led")" == "${first}" && "${STATE_FILE}" -ef "${STATE_FILE}.locked" ]]
    handoff "${level}"
    answer=unknown
    set_brightness "${level}"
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
set_brightness 60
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
set_brightness 50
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
gsd_get_pct() { echo 0; }
_blank_periodic_enforce() { :; }
for witness in locked locked-next; do
    _C640_DISPLAY_RETRY=0
    answer=active power=off
    set_brightness 50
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
