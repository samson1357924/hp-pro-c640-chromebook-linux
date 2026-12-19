#!/bin/bash
# SPDX-License-Identifier: MIT
# SPDX-FileCopyrightText: 2026 Samson <https://github.com/samson1357924>
# /usr/lib/systemd/system-sleep/c640-ec-sleep.sh
#
# HP Pro c640 (Google Dratini) — Instant battery charge control re-evaluation on resume.
#
# Why: During S3 deep sleep, userspace polling is frozen. While the ChromeOS EC keeps
# its hardware state across S3, re-evaluating immediately upon resume ensures zero-window
# protection if the AC state changed or if charge control requires re-assertion.
#
# Honest state (#59): a failing battery-eval is logged (stderr/journal)
# instead of being swallowed to /dev/null, but the hook still exits 0
# deliberately -- systemd-sleep hooks must not fail resume, and a failed
# resume hook must never block waking the machine. The battery daemon
# keeps polling and re-asserts the limit on its next interval; the
# degraded line here is what makes the gap visible. The control binary
# path may be overridden with C640_CONTROL_BIN or C640_EC_CONTROL_BIN
# (HEAD-style name wins; test seam only -- the systemd manager
# environment that could set it is trusted, so it is not validated;
# default is the installed location).
# The BAT0/AC/ectool seams understood by the control script are
# inherited from the environment unchanged.

control_bin="${C640_CONTROL_BIN:-${C640_EC_CONTROL_BIN:-/usr/local/bin/c640-ec-control}}"

case "$1" in
    post)
        if [ -x "$control_bin" ]; then
            rc=0
            # A separate session allows the deadline to kill the entire
            # process group, including children that ignore TERM. Do not
            # wait again after KILL: a kernel-blocked task may not exit yet.
            if command -v python3 > /dev/null 2>&1; then
                # Bash keeps its script on fd 255. Pin that inode even if
                # rollback has already restored another executable at $0.
                python3 -c '
import fcntl, os, signal, subprocess, sys
# Stage 2 takes the exclusive lock before removing execute permission.
# Recheck after locking in case this process started before uninstall.
path = sys.argv.pop(1)
hook = os.fdopen(8, "rb")
try:
    fcntl.flock(hook.fileno(), fcntl.LOCK_SH | fcntl.LOCK_NB)
except BlockingIOError:
    sys.exit(0)
st = os.fstat(hook.fileno())
if not st.st_mode & 0o111 or not os.path.samestat(st, os.lstat(path)):
    sys.exit(0)
# Keep the lock through control execution even if the supervisor dies.
p = subprocess.Popen(sys.argv[1:], start_new_session=True, pass_fds=(hook.fileno(),))
try:
    rc = p.wait(timeout=2)
except subprocess.TimeoutExpired:
    try:
        os.killpg(p.pid, signal.SIGKILL)
    except ProcessLookupError:
        pass
    sys.exit(124)
sys.exit(rc if rc >= 0 else 128 - rc)
' "$0" "$control_bin" battery-eval 90 8< "/proc/$$/fd/255" || rc=$?
            else
                rc=127
            fi
            if [ "$rc" -ne 0 ]; then
                echo "c640-ec-sleep: battery-eval degraded on resume (rc=$rc); charge limit outcome unverified, daemon is expected to retry" >&2
                if command -v logger > /dev/null 2>&1 && command -v timeout > /dev/null 2>&1; then
                    timeout -s KILL 1s logger -t c640-ec-sleep -p user.warning "battery-eval degraded on resume rc=$rc" 2> /dev/null || true
                fi
            fi
        else
            echo "c640-ec-sleep: $control_bin not executable; battery-eval skipped on resume (degraded)" >&2
            if command -v logger > /dev/null 2>&1 && command -v timeout > /dev/null 2>&1; then
                timeout -s KILL 1s logger -t c640-ec-sleep -p user.warning "c640-ec-control missing; battery-eval skipped rc=unavailable" 2> /dev/null || true
            fi
        fi
        ;;
esac

# Deliberate exit 0 (see header): never fail resume.
exit 0
