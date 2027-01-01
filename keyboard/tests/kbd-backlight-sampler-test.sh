#!/usr/bin/env bash
# SPDX-License-Identifier: MIT
# SPDX-FileCopyrightText: 2026 Samson <https://github.com/samson1357924>
# Exercise the real background sampler loop without hardware or services.
set -euo pipefail
root="$(cd "$(dirname "$0")/../.." && pwd)"
tmp="$(mktemp -d)"
trap 'rm -rf "${tmp}"' EXIT
export XDG_RUNTIME_DIR="${tmp}"
# shellcheck source=/dev/null
source "${root}/keyboard/c640-kbd-backlight-sync"
STATE_FILE="${tmp}/state"
_init_mutter_witness
printf '50\n' > "${STATE_FILE}"
_session_foreground() { return 0; }
screensaver_tristate() { printf 'active'; }
_mark_locked_snapshot() { return 0; }
_display_power_state() { cat "${tmp}/mode"; }
_atomic_publish_text() {
    if [[ ! -e "${tmp}/attempt" ]]; then
        : > "${tmp}/attempt"
        if [[ -e "${tmp}/switch-unknown" ]]; then printf unknown > "${tmp}/mode"; fi
        return 1
    fi
    printf '%s\n' "${1}" > "${2}"
    : > "${tmp}/published"
}
get_max() { printf '100'; }
_dim_physical_brightness() { cat "${tmp}/physical"; }
current_restore_gen() { printf '1'; }
_read_retry_epoch() { printf '1'; }
_epoch_is_current() { return 0; }
ensure_backends() { :; }
_acquire_write_lock() { return 0; }
_release_write_lock() { return 0; }
_display_write() {
    [[ -e "${tmp}/published" ]] || {
        : > "${tmp}/unauthorized"
        return 1
    }
    printf '%s\n' "${7}" > "${tmp}/write"
}
_clear_dim_recovery() { return 0; }
_dim_evaluate() { _C640_IDLE_DIM_STATE=disabled; }
screensaver_is_active() { printf 'true'; }
guard_blank() { : > "${tmp}/guard"; }
export C640_KBD_ENABLE_IDLE_DIM=0
printf 'off' > "${tmp}/mode"
printf '50' > "${tmp}/physical"
ticks=0
sleep() {
    if [[ -e "${tmp}/write" ]]; then exit 0; fi
    ticks=$((ticks + 1))
    if ((ticks >= 10)); then
        printf 'sampler did not recover within 10 ticks\n' >&2
        exit 1
    fi
}
brightness_sampler_loop > "${tmp}/stdout" 2> "${tmp}/stderr" &
worker=$!
wait "${worker}"
[[ -e "${tmp}/attempt" && -e "${tmp}/published" && ! -e "${tmp}/unauthorized" ]]
value="$(cat "${tmp}/write")"
[[ "${value}" = 0 ]]
grep -q 'cannot publish Mutter support marker; deferring' "${tmp}/stderr"
# First on probe fails publication; repeated unknown ticks must not arm a guard.
rm -f "${tmp}/attempt" "${tmp}/published" "${tmp}/write" "${tmp}/guard" "${STATE_FILE}.mutter-supported" "${STATE_FILE}.mutter-failed"
: > "${tmp}/switch-unknown"
printf 'on' > "${tmp}/mode"
printf '50' > "${tmp}/physical"
sample_brightness_once
[[ -f "${STATE_FILE}.mutter-failed" && ! -e "${tmp}/write" ]]
printf 'unknown' > "${tmp}/mode"
[[ "$(_locked_display_mode)" = defer ]]
sample_brightness_once
sample_brightness_once
[[ ! -e "${tmp}/guard" && ! -e "${tmp}/write" ]]
printf 'on' > "${tmp}/mode"
printf '0' > "${tmp}/physical"
sample_brightness_once
value="$(cat "${tmp}/write")"
[[ "${value}" = 50 ]]
printf 'sampler marker failure test passed\n'

# Separate workers retain support even when both marker publications fail.
rm -f "${STATE_FILE}.mutter-supported" "${STATE_FILE}.mutter-failed"
_init_mutter_witness
_atomic_publish_text() { return 1; }
printf on > "${tmp}/mode"
(_locked_display_mode > "${tmp}/worker-result") &
wait $!
[[ "$(cat "${tmp}/worker-result")" = defer ]]
printf unknown > "${tmp}/mode"
(_locked_display_mode > "${tmp}/worker-result") &
wait $!
[[ "$(cat "${tmp}/worker-result")" = defer ]]
printf off > "${tmp}/mode"
_atomic_publish_text() { printf '%s\n' "$1" > "$2"; }
[[ "$(_locked_display_mode)" = off ]]
# A fresh daemon with no valid Mutter reply retains legacy behavior.
rm -f "${STATE_FILE}.mutter-supported" "${STATE_FILE}.mutter-failed"
_init_mutter_witness
printf unknown > "${tmp}/mode"
[[ "$(_locked_display_mode)" = unknown ]]
# A failed initialization cannot establish that this is a legacy session.
exec {_MUTTER_WITNESS_FD}>&-
_MUTTER_WITNESS_FD=""
[[ "$(_locked_display_mode)" = defer ]]
printf on > "${tmp}/mode"
[[ "$(_locked_display_mode)" = on ]]
printf off > "${tmp}/mode"
[[ "$(_locked_display_mode)" = off ]]
printf 'cross-worker Mutter witness tests passed\n'

# Providerless restore must remember its successful Mutter probe too.
_init_mutter_witness
rm -f "${STATE_FILE}.mutter-supported" "${STATE_FILE}.mutter-failed"
_idle_providerless_foreground() { return 0; }
_idle_time_ms() { printf 0; }
_idle_snapshot_current() { return 0; }
printf on > "${tmp}/mode"
threshold=1 _idle_restore_authorized
printf unknown > "${tmp}/mode"
[[ "$(_locked_display_mode)" = defer ]]

# An unlocked session may blank without a lock snapshot. Keep the previous
# user choice through repeated off samples and a daemon restart.
STATE_FILE="${tmp}/unlocked-state"
screensaver_tristate() { printf inactive; }
_blank_periodic_enforce() { :; }
gsd_get_pct() { printf 0; }
write_last_user() { cached="$1 $2"; }
cached="50 nonzero"
last_user_brightness=50
_C640_ZERO_STREAK=0
printf 0 > "${tmp}/physical"
printf on > "${tmp}/mode"
sample_brightness_once
[[ "${_C640_ZERO_STREAK}" = 1 ]]
printf off > "${tmp}/mode"
sample_brightness_once
sample_brightness_once
seed_last_user_from_current
[[ "${cached}" = "50 nonzero" && "${last_user_brightness}" = 50 && "${_C640_ZERO_STREAK}" = 0 ]]
for mode in on unknown; do
    printf '%s' "${mode}" > "${tmp}/mode"
    sample_brightness_once
    [[ "${cached}" = "50 nonzero" ]]
    sample_brightness_once
    [[ "${cached}" = "0 manual0" ]]
    cached="50 nonzero"
    seed_last_user_from_current
    [[ "${cached}" = "0 manual0" ]]
    printf 50 > "${tmp}/physical"
    sample_brightness_once
    [[ "${cached}" = "50 nonzero" ]]
    printf 0 > "${tmp}/physical"
done
printf 'unlocked display-off zero tests passed\n'
