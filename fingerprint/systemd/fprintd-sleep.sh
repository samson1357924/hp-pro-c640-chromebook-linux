#!/bin/sh
# SPDX-License-Identifier: MIT
# SPDX-FileCopyrightText: 2026 Samson <https://github.com/samson1357924>
# Stop fprintd before sleep so a later client can activate a fresh daemon.
# This does not guarantee that the first post-resume verification will start.
# systemd captures these messages in the journal with their timestamps.

case "${1-}" in
    pre)
        printf 'fprintd-sleep: pre %s: stopping fprintd.service\n' "${2-unknown}"
        if systemctl stop fprintd.service; then
            printf 'fprintd-sleep: pre %s: stop succeeded\n' "${2-unknown}"
        else
            rc=$?
            printf 'fprintd-sleep: pre %s: stop failed (status %s)\n' "${2-unknown}" "$rc" >&2
        fi
        ;;
    post)
        printf 'fprintd-sleep: post %s: resumed\n' "${2-unknown}"
        ;;
esac

# A stop failure must not block system sleep.
exit 0
