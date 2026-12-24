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
