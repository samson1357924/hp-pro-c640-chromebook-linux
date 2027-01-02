#!/usr/bin/env bash
# SPDX-License-Identifier: MIT
# SPDX-FileCopyrightText: 2026 Samson <https://github.com/samson1357924>
set -euo pipefail
root="$(cd "$(dirname "$0")/../.." && pwd)"
tmp="$(mktemp -d)"
trap 'rm -rf "${tmp}"' EXIT
export XDG_RUNTIME_DIR="${tmp}"
# shellcheck source=/dev/null
source "${root}/keyboard/c640-kbd-backlight-sync"
export HANDOFF_SUSPEND_FILE="${tmp}/suspend"
HANDOFF_RESUME_FILE="${tmp}/resume"
HANDOFF_POINTER_FILE="${tmp}/pointer"
ADOPTED_CYCLE_FILE="${tmp}/adopted"
STATE_FILE="${tmp}/state"
export STATE_LOCK="${tmp}/lock"
CYCLE_BEGIN_FILE="${tmp}/begin"
export RESTORE_PENDING_FILE="${tmp}/pending"
token=1763800000-123-abcdef
check() {
    local expected="${1}"
    adopt_suspend_handoff 2> "${tmp}/log"
    if [[ "${expected}" = quiet ]]; then
        if grep -q 'missing; nothing to adopt' "${tmp}/log"; then return 1; fi
    else
        grep -q 'missing; nothing to adopt' "${tmp}/log"
    fi
}
check warn
printf '%s\n' "${token}" > "${ADOPTED_CYCLE_FILE}"
printf '%s 1763800000 suspend 50\n' "${token}" > "${HANDOFF_RESUME_FILE}"
check quiet
printf '%s\n' "${token}" > "${HANDOFF_POINTER_FILE}"
printf '%s 1763800000 suspend 50\n' "${token}" > "${tmp}/${token}.resume"
HANDOFF_MODE="" HANDOFF_TOKEN=""
_resolve_handoff_paths
[[ "${HANDOFF_MODE}" = pointer && "${HANDOFF_TOKEN}" = "${token}" ]]
check quiet
printf '1763800000-124-abcdef\n' > "${ADOPTED_CYCLE_FILE}"
check warn
printf '%s\n' "${token}" > "${ADOPTED_CYCLE_FILE}"
printf '%s invalid suspend 50\n' "${token}" > "${tmp}/${token}.resume"
check warn
printf '%s 1763800000 suspend 50\nextra\n' "${token}" > "${tmp}/${token}.resume"
check warn
# A symlink or FIFO is not a missing regular handoff and must warn.
printf '%s 1763800000 suspend 50\n' "${token}" > "${tmp}/${token}.resume"
ln -s nowhere "${tmp}/${token}.suspend"
check warn
rm "${tmp}/${token}.suspend"
mkfifo "${tmp}/${token}.resume.fifo"
rm "${tmp}/${token}.resume"
mv "${tmp}/${token}.resume.fifo" "${tmp}/${token}.resume"
check warn
rm "${tmp}/${token}.resume"
# A different valid token in the pointer-selected resume file cannot silence it.
printf '1763800000-124-abcdef\n' > "${ADOPTED_CYCLE_FILE}"
printf '1763800000-124-abcdef 1763800000 suspend 50\n' > "${tmp}/${token}.resume"
check warn
rm -f "${ADOPTED_CYCLE_FILE}"
# Exercise the actual adoption logic with hook-format payloads. All hardware
# queries and generation changes are stubbed; state and marker writes are real.
ensure_backends() { export HAVE_GSD_KBD=1; }
gsd_get_pct() { printf '0\n'; }
read_last_user_brightness() { :; }
last_user_cache_source() { :; }
last_user_cache_age() { :; }
bump_restore_gen() { return 0; }
printf '50\n' > "${STATE_FILE}"
printf '1763800000 %s\n' "${token}" > "${CYCLE_BEGIN_FILE}"
printf '%s 0 published\n' "${token}" > "${tmp}/${token}.suspend"
printf '%s 1763800000 suspend 0\n' "${token}" > "${tmp}/${token}.resume"
adopt_suspend_handoff 2> "${tmp}/log"
grep -q 'ignoring blank-side suspend handoff 0' "${tmp}/log"
state_value="$(cat "${STATE_FILE}")"
adopted_value="$(cat "${ADOPTED_CYCLE_FILE}")"
[[ "${state_value}" = 50 && "${adopted_value}" = "${token}" ]]
[[ ! -e "${tmp}/${token}.suspend" ]]
check quiet
printf 'handoff missing tests passed\n'
