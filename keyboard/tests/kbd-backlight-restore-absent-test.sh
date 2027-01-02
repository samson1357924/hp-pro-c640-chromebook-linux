#!/usr/bin/env bash
# SPDX-License-Identifier: MIT
# SPDX-FileCopyrightText: 2026 Samson <https://github.com/samson1357924>
# shellcheck disable=SC2154 # State paths and return codes come from the daemon.
# Duplicate unblank after a completed restore must not report corrupt state.
set -euo pipefail

tmp="$(mktemp -d)"
trap 'rm -rf "$tmp"' EXIT
export XDG_RUNTIME_DIR="${tmp}"
# shellcheck source=/dev/null
source "$(dirname "${BASH_SOURCE[0]}")/../c640-kbd-backlight-sync"
_session_foreground() { return 0; }
bump_restore_gen() { restore_gen=$((restore_gen + 1)); }
set_brightness() { exit 1; }

[[ "${STATE_FILE}" == "${tmp}/"* && "${RESTORE_PENDING_FILE}" == "${tmp}/"* && "${STATE_LOCK}" == "${tmp}/"* ]]
printf '50\n' > "${RESTORE_PENDING_FILE}"
rc=0
restore_state 2> "${tmp}/log" || rc=$?
[[ "${rc}" == "${RC_DEFER}" && "${restore_gen}" == 0 && "$(< "${RESTORE_PENDING_FILE}")" == 50 ]]

rm "${RESTORE_PENDING_FILE}"
restore_state 2> "${tmp}/log"
[[ "${restore_gen}" == 1 && ! -e "${STATE_FILE}" ]]
if grep -Fq 'discarding invalid saved brightness' "${tmp}/log"; then
    cat "${tmp}/log" >&2
    exit 1
fi

for value in '' invalid; do
    printf '%s' "${value}" > "${STATE_FILE}"
    restore_state 2> "${tmp}/log"
    grep -Fq "discarding invalid saved brightness '${value}'" "${tmp}/log"
    [[ ! -e "${STATE_FILE}" ]]
done
echo "PASS: staged, absent and malformed restore state"
