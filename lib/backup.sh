#!/usr/bin/env bash
# SPDX-License-Identifier: MIT
# lib/backup.sh - File Backup, Manifest Tracking and Rollback/Uninstall for HP Pro c640 Linux Enablement

if [ -n "${_LIB_BACKUP_SH_LOADED:-}" ]; then
    return 0
fi
_LIB_BACKUP_SH_LOADED=1

SCRIPT_DIR_BACKUP="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=lib/logger.sh
source "$SCRIPT_DIR_BACKUP/logger.sh"

BACKUP_BASE_DIR="${CROS_ENABLEMENT_BACKUP_DIR:-/var/backups/cros-enablement}"
MANIFEST_DIR="${CROS_ENABLEMENT_MANIFEST_DIR:-/var/lib/cros-enablement}"
MANIFEST_FILE="$MANIFEST_DIR/install-manifest.json"

# Results of the most recent manifest_load(). Every reader and writer shares
# these so a corrupt manifest can never be mistaken for an empty one and
# silently overwritten (which would erase all earlier backup/service/group
# records and make a fresh V1 backup look like the ORIGINAL).
MANIFEST_JSON=""
# shellcheck disable=SC2034 # read by callers/tests after manifest_load()
MANIFEST_CREATED=0

# Exact backup path created by the most recent backup_file() call this
# lifecycle ("" when that call created no file: absent target, dry-run or
# failure). _backup_file_manifest_aware_body binds it into the manifest
# record so rollback never has to guess among historical backups (#58).
BACKUP_FILE_LAST_PATH=""

# Staged meson install plan (Phase 2 two-phase contract): the stage file path
# and component recorded by backup_meson_install_plan() between staging its
# backups and backup_meson_install_plan_commit() writing the manifest records
# after a successful privileged install ("" outside that window).
_MESON_PLAN_STAGE_FILE=""
_MESON_PLAN_STAGE_COMPONENT=""

# ---------------------------------------------------------------------------
# Cross-process transaction lock for the global install manifest.
#
# Every mutation is a read-modify-write over the WHOLE JSON document. Without
# a shared lock, two concurrent installers can both read the same snapshot,
# append their own record and os.replace() it: the last writer silently drops
# the other component's first-wins backup/service/group tracking data (review
# #9 finding #1). The lock is held from the fail-closed validation gate through
# the final atomic replace, and every writer re-reads the manifest *inside* the
# lock so it never mutates a stale snapshot.
#
# Design details (re-review #10 findings #2 and #3, fixed together):
#  - the lock file is root-owned 0600 next to the manifest (same filesystem).
#    An unprivileged account cannot even open it, so it cannot hold an
#    exclusive flock and starve every installer for the whole wait window;
#  - a non-root installer therefore cannot open the lock itself. Acquisition
#    is delegated to a short-lived ROOT holder started with `coproc`:
#    `sudo bash -c HELPER`. The helper owns fd 9, verifies fd<->path
#    inode/owner/type/mode INSIDE the process that actually holds fd 9 (real
#    sudo closes inherited fds, so a separate `sudo python3 fstat(9)` would be
#    both wrong on a real system and stub-green in tests), takes the bounded
#    `flock -x -w TIMEOUT`, prints READY, then blocks reading its stdin;
#  - the bash parent controls the helper's lifetime only via the coproc pipe:
#    closing the write fd makes the helper see EOF, exit and let the kernel
#    release the flock. There is deliberately NO EXIT/INT/TERM trap: a killed
#    installer closes its pipe too, so no stale lock can survive a crash;
#  - MANIFEST_LOCK_DEPTH makes nested public helpers (backup gate -> add_entry,
#    ensure_group_membership -> has_group/add_group/remove_group) re-entrant
#    without spawning a second holder (which would deadlock against ourselves);
#  - missing/broken flock, a symlink/non-regular lock, a swapped inode or a
#    bad parent directory all fail closed (mutation returns 1, bytes intact);
#    re-review #11 finding #3 tightens this further: only a root-controlled
#    parent (and root-controlled ancestors) may host the lock, because the
#    parent's owner can rename a live lock and let a second process lock a
#    brand-new inode. The holder pins the direct parent with fd 8 too.
#  - DRY_RUN callers return BEFORE this lock, so no lock file is created;
#  - manifest_load() itself stays lock-free (pure reader): the public entry
#    point owns the lock and calls manifest_load() again inside it.
# ---------------------------------------------------------------------------
MANIFEST_LOCK_FILE="$MANIFEST_DIR/.install-manifest.lock"
# shellcheck disable=SC2034 # fd number is used by the root holder below
MANIFEST_LOCK_FD=9
MANIFEST_LOCK_DEPTH=0
MANIFEST_LOCK_TIMEOUT="${CROS_ENABLEMENT_MANIFEST_LOCK_TIMEOUT:-10}"
MANIFEST_LOCK_HOLDER_PID=""
MANIFEST_LOCK_HOLDER_RFD=""
MANIFEST_LOCK_HOLDER_WFD=""
# Re-review #12 finding #1: canonical, symlink-free lock parent/lock resolved by
# the gate below. Empty when a test deliberately overrides _manifest_lock_dir_ok
# to exercise the root holder alone; the holder then falls back to the literal
# path and its own rechecks still fail closed.
MANIFEST_LOCK_CANON_DIR=""
MANIFEST_LOCK_CANON_FILE=""

# Pure-bash ancestor gate (no sudo, no python3). Anyone who can write a
# directory on the path can rename the lock pathname out from under a live
# holder, so every existing layer must be root-controlled. A ROOT-owned sticky
# world-writable layer (e.g. /tmp) is the one exception: there a non-owner
# cannot rename or unlink somebody else's entry, while the owner is root.
_manifest_lock_ancestors_ok() {
    local dir="$1" p pp meta uid mode
    p="${dir%/}"
    [ -n "$p" ] || p="/"
    while :; do
        if [ -L "$p" ]; then
            # A symlink is only trustworthy when only root can replace it (its
            # containing directory is root-owned and not group/other-writable).
            pp="${p%/*}"
            [ -n "$pp" ] || pp="/"
            meta="$(stat -c '%u|%a' -- "$pp" 2> /dev/null)" || {
                log_error "Cannot stat manifest lock ancestor parent $pp; refusing to lock"
                return 1
            }
            uid="${meta%%|*}"
            mode="${meta#*|}"
            if [ "$uid" != 0 ] || [ -z "$mode" ] \
                || [ $(((8#$mode & 022) != 0)) -eq 1 ] || [ ! -d "$p" ]; then
                log_error "Manifest lock ancestor $p is an untrusted symlink; refusing to lock"
                return 1
            fi
        elif [ -d "$p" ]; then
            # A missing layer is skipped (init creates it as root and re-checks
            # afterwards), but higher ancestors are still walked and checked.
            meta="$(stat -c '%u|%a' -- "$p" 2> /dev/null)" || {
                log_error "Cannot stat manifest lock ancestor $p; refusing to lock"
                return 1
            }
            uid="${meta%%|*}"
            mode="${meta#*|}"
            if [ -z "$mode" ]; then
                log_error "Manifest lock ancestor $p is not root-controlled (uid=$uid mode=$mode); refusing to lock"
                return 1
            fi
            if [ "$uid" != 0 ] \
                || { [ $(((8#$mode & 022) != 0)) -eq 1 ] && [ $(((8#$mode & 01000) == 0)) -eq 1 ]; }; then
                log_error "Manifest lock ancestor $p is not root-controlled (uid=$uid mode=$mode); refusing to lock"
                return 1
            fi
        fi
        [ "$p" = "/" ] && break
        case "$p" in
            */*)
                p="${p%/*}"
                [ -n "$p" ] || p="/"
                ;;
            *) p="/" ;;
        esac
    done
    return 0
}

# Re-review #12 finding #1: CROS_ENABLEMENT_MANIFEST_DIR may be RELATIVE, or
# may traverse a symlink whose real target lives in a user-owned directory. The
# old walker only inspected literal components, so it could accept a path while
# the directory that can actually rename the lock is user-controlled. Require
# an absolute path, reject literal symlinks, canonicalize the deepest EXISTING
# prefix (realpath -e; init creates missing layers and re-checks), then run the
# root-controlled ancestor gate on the REAL path.
_manifest_lock_literal_no_symlink() {
    local dir="$1" rest cur comp
    rest="${dir#/}"
    cur=""
    while [ -n "$rest" ]; do
        comp="${rest%%/*}"
        if [ -n "$comp" ]; then
            cur="$cur/$comp"
            if [ -L "$cur" ]; then
                log_error "Manifest lock directory $dir contains a symlink ($cur); untrusted symlink; refusing to lock"
                return 1
            fi
        fi
        case "$rest" in
            */*) rest="${rest#*/}" ;;
            *) rest="" ;;
        esac
    done
    return 0
}

# Echoes the canonical (symlink-free, absolute) lock parent, or fails closed.
_manifest_lock_canonical_dir() {
    local dir="$1" probe suffix="" canon
    case "$dir" in
        /*) ;;
        *)
            log_error "Manifest directory $dir must be an absolute path; refusing to lock"
            return 1
            ;;
    esac
    _manifest_lock_literal_no_symlink "$dir" || return 1
    probe="$dir"
    while [ ! -e "$probe" ] && [ "$probe" != "/" ]; do
        suffix="/${probe##*/}$suffix"
        probe="${probe%/*}"
        [ -n "$probe" ] || probe="/"
    done
    if ! canon="$(realpath -e -- "$probe" 2> /dev/null)"; then
        log_error "Cannot canonicalize manifest lock parent $dir; refusing to lock"
        return 1
    fi
    canon="${canon%/}"
    [ -n "$canon" ] || canon="/"
    canon="$canon$suffix"
    if ! _manifest_lock_ancestors_ok "$canon"; then
        log_error "Manifest lock canonical path $canon has an untrusted realpath ancestor; refusing to lock"
        return 1
    fi
    printf '%s\n' "$canon"
}

# Direct-parent type/owner/mode check, shared by the literal and canonical
# paths. The literal pass is first so the long-standing S6/S7/S10 diagnostics
# (group/other-writable, is a symlink or not a directory, must be root-owned)
# are preserved; the canonical pass is what actually enforces the trust
# boundary when a symlink hides the real target.
_manifest_lock_parent_perm_ok() {
    local dir="$1" meta uid mode
    if [ -L "$dir" ] || { [ -e "$dir" ] && [ ! -d "$dir" ]; }; then
        log_error "Manifest lock parent $dir is a symlink or not a directory; refusing to lock"
        return 1
    fi
    if [ -e "$dir" ]; then
        meta="$(stat -c '%u|%a' -- "$dir" 2> /dev/null)" || {
            log_error "Cannot stat manifest lock parent $dir; refusing to lock"
            return 1
        }
        uid="${meta%%|*}"
        mode="${meta#*|}"
        if [ "$uid" != 0 ]; then
            log_error "Manifest lock parent $dir is owned by uid $uid (must be root-owned); refusing to lock"
            return 1
        fi
        if [ -z "$mode" ] || [ $(((8#$mode & 022) != 0)) -eq 1 ]; then
            log_error "Manifest lock parent $dir is group/other-writable (mode $mode); refusing to lock"
            return 1
        fi
    fi
    return 0
}

# Keeps the original (dir) signature so test overrides still work; publishes
# the canonical parent/lock for init() and the root holder.
_manifest_lock_dir_ok() {
    local dir="$1" canon base
    _manifest_lock_parent_perm_ok "$dir" || return 1
    if ! canon="$(_manifest_lock_canonical_dir "$dir")"; then return 1; fi
    [ -n "$canon" ] || return 1
    _manifest_lock_parent_perm_ok "$canon" || return 1
    base="${MANIFEST_LOCK_FILE##*/}"
    [ -n "$base" ] || base=".install-manifest.lock"
    MANIFEST_LOCK_CANON_DIR="$canon"
    MANIFEST_LOCK_CANON_FILE="$canon/$base"
    return 0
}

manifest_lock_init() {
    local lock="$MANIFEST_LOCK_FILE" dir="$MANIFEST_DIR" meta owner mode
    MANIFEST_LOCK_CANON_DIR=""
    MANIFEST_LOCK_CANON_FILE=""
    _manifest_lock_dir_ok "$dir" || return 1
    # The canonical path is empty only when a test overrides the gate to
    # exercise the root holder alone (S10c); keep the literal path in that case.
    dir="${MANIFEST_LOCK_CANON_DIR:-$dir}"
    lock="${MANIFEST_LOCK_CANON_FILE:-$lock}"

    # Reject symlinks and EVERY non-regular type before any open or chmod:
    # `exec 9< directory` succeeds on Linux and a FIFO would block forever.
    if [ -L "$lock" ]; then
        log_error "Manifest lock path $lock is a symlink; refusing to lock"
        return 1
    fi
    if [ -e "$lock" ] && [ ! -f "$lock" ]; then
        log_error "Manifest lock path $lock is not a regular file; refusing to lock"
        return 1
    fi
    if [ ! -e "$lock" ]; then
        sudo mkdir -p "$dir" || {
            log_error "Could not create manifest dir $dir"
            return 1
        }
        # Re-run the gate on the canonical directory after mkdir creates any
        # missing layers, so the final on-disk owner/mode are checked too.
        _manifest_lock_dir_ok "$dir" || return 1
        dir="${MANIFEST_LOCK_CANON_DIR:-$dir}"
        lock="${MANIFEST_LOCK_CANON_FILE:-$lock}"
        # NEVER use `install`: it replaces the destination inode on every call.
        # `set -C` is O_EXCL|O_NOFOLLOW (it rejects an existing symlink too),
        # and umask 077 makes the single creation root:0600 atomically.
        if ! { sudo sh -c 'umask 077; set -C; : > "$1"' _ "$lock"; } 2> /dev/null; then
            # Losing the creation race is fine only if the winner left a
            # regular file behind; anything else fails closed.
            if [ -L "$lock" ] || [ ! -f "$lock" ]; then
                log_error "Could not create manifest lock $lock"
                return 1
            fi
        fi
    fi

    # The parent directory is not group/other-writable, so hardening a path we
    # have just confirmed to be a regular non-symlink cannot be redirected by
    # an unprivileged account to somebody else's inode.
    meta="$(stat -c '%u|%a' -- "$lock" 2> /dev/null)" || {
        log_error "Cannot stat manifest lock $lock; refusing to lock"
        return 1
    }
    owner="${meta%%|*}"
    mode="${meta#*|}"
    if [ "$owner" != 0 ]; then
        # Self-owned leftovers (e.g. a stubbed sudo run as the current user)
        # are repairable; a third-party owner is a hard failure.
        if [ "$owner" = "${EUID:-$(id -u)}" ] || [ "$owner" = "${UID:-$(id -u)}" ]; then
            if ! sudo chown 0:0 "$lock" 2> /dev/null; then
                log_error "Could not set manifest lock owner to root; refusing to lock"
                return 1
            fi
        else
            log_error "Manifest lock $lock is owned by uid $owner (not root); refusing to lock"
            return 1
        fi
    fi
    # Existing 0644 locks left by older versions must be tightened.
    if [ "$(stat -c '%a' -- "$lock" 2> /dev/null)" != 600 ]; then
        if ! sudo chmod 0600 "$lock" 2> /dev/null; then
            log_error "Could not set manifest lock mode to 0600; refusing to lock"
            return 1
        fi
    fi
    # Re-check the FINAL on-disk state: a stubbed or broken sudo must never let
    # us proceed with a lock an unprivileged account can open.
    meta="$(stat -c '%u|%a' -- "$lock" 2> /dev/null)" || {
        log_error "Cannot stat manifest lock $lock; refusing to lock"
        return 1
    }
    owner="${meta%%|*}"
    mode="${meta#*|}"
    if [ -L "$lock" ] || [ ! -f "$lock" ] || [ "$owner" != 0 ] || [ "$mode" != 600 ]; then
        log_error "Manifest lock $lock is not a root-owned 0600 regular file (uid=$owner mode=$mode); refusing to lock"
        return 1
    fi
    return 0
}

# Runs as `sudo bash -c` inside the coproc, i.e. as root and with fd 9 owned by
# this very process. Everything security-relevant is checked HERE, after open,
# so it cannot be fooled by a path swap between init and acquisition. The
# trailing `read` is the lifetime leash: EOF on stdin means the parent is gone.
# shellcheck disable=SC2034 # assigned and consumed by the helper process
_MANIFEST_LOCK_HOLDER_SH='
lock=$1
timeout=$2
if [ -L "$lock" ]; then printf "FAILED:symlink\n"; exit 1; fi
# -f is locale-independent and true for both empty and non-empty regular
# files; it rejects directories and FIFOs BEFORE open (opening a FIFO blocks).
if [ ! -f "$lock" ]; then printf "FAILED:type\n"; exit 1; fi
if ! { exec 9< "$lock"; } 2>/dev/null; then printf "FAILED:open\n"; exit 1; fi
path_ino=$(stat -c %i -- "$lock" 2>/dev/null || echo "")
path_dev=$(stat -c %d -- "$lock" 2>/dev/null || echo "")
fd_ino=$(stat -Lc %i -- /proc/$$/fd/9 2>/dev/null || echo "")
fd_dev=$(stat -Lc %d -- /proc/$$/fd/9 2>/dev/null || echo "")
fd_uid=$(stat -Lc %u -- /proc/$$/fd/9 2>/dev/null || echo "")
fd_mode=$(stat -Lc %a -- /proc/$$/fd/9 2>/dev/null || echo "")
fd_ftype=$(stat -Lc %f -- /proc/$$/fd/9 2>/dev/null || echo "")
# Re-review #11 finding #3: pin the DIRECT parent with fd 8 INSIDE the process
# that holds fd 9. A stale parent-shell stat, or an ancestor the caller can
# rename, must never let us lock a path whose parent an attacker controls.
dir=${lock%/*}; [ -n "$dir" ] || dir=/
# Re-review #12: the parent hands us a canonical path; re-derive it HERE,
# inside the process that actually holds fd 9. A symlink swapped in after the
# parent-shell gate must be rejected before any flock is taken.
cdir=$(realpath -e -- "$dir" 2>/dev/null || echo "")
if [ -z "$cdir" ] || [ "$cdir" != "$dir" ]; then printf "FAILED:canonical\n"; exit 1; fi
if ! { exec 8< "$dir"; } 2>/dev/null; then printf "FAILED:parentdir\n"; exit 1; fi
dm="$(stat -Lc "%u|%a|%i|%d|%f" -- /proc/$$/fd/8 2>/dev/null || echo "")"
du=${dm%%|*}; r=${dm#*|}; dmode=${r%%|*}; r=${r#*|}; dino=${r%%|*}; r=${r#*|}; ddev=${r%%|*}; dtype=${r#*|}
pdi=$(stat -c %i -- "$dir" 2>/dev/null || echo "")
pdd=$(stat -c %d -- "$dir" 2>/dev/null || echo "")
if [ -z "$dm" ] || [ -z "$du" ] || [ -z "$dmode" ] || [ -z "$dino" ] || [ -z "$ddev" ] ||
   [ -z "$dtype" ] || [ -z "$pdi" ] || [ -z "$pdd" ] || [ "$du" != 0 ] ||
   [ $(((8#$dmode & 022) != 0)) -eq 1 ] ||
   [ $(((16#$dtype & 0170000) != 0040000)) -eq 1 ] ||
   [ "$pdi" != "$dino" ] || [ "$pdd" != "$ddev" ]; then
    printf "FAILED:parentdir\n"; exit 1
fi
# Re-review #12: every REAL ancestor (not just the direct parent) must be
# root-controlled, with the root-owned sticky (/tmp) exception preserved.
# This runs AFTER the fd-8 parent check so S10c keeps its FAILED:parentdir
# diagnostic when the direct parent itself is caller-owned.
p="$dir"
while :; do
    am="$(stat -Lc "%u|%a" -- "$p" 2>/dev/null || echo "")"
    [ -n "$am" ] || { printf "FAILED:ancestor\n"; exit 1; }
    au=${am%%|*}; amode=${am#*|}
    bad=0
    [ "$au" = 0 ] || bad=1
    if [ $(((8#$amode & 022) != 0)) -eq 1 ] && [ $(((8#$amode & 01000) == 0)) -eq 1 ]; then bad=1; fi
    [ "$bad" -eq 0 ] || { printf "FAILED:ancestor\n"; exit 1; }
    [ "$p" = "/" ] && break
    p="${p%/*}"; [ -n "$p" ] || p="/"
done
if [ -z "$path_ino" ] || [ -z "$path_dev" ] || [ -z "$fd_ino" ] || [ -z "$fd_dev" ] ||
   [ -z "$fd_uid" ] || [ -z "$fd_mode" ] || [ -z "$fd_ftype" ] ||
   [ "$path_ino" != "$fd_ino" ] || [ "$path_dev" != "$fd_dev" ] ||
   [ "$fd_uid" != 0 ] || [ "$fd_mode" != 600 ] ||
   [ $(( (16#$fd_ftype & 0170000) )) -ne $((0100000)) ]; then
    printf "FAILED:inode\n"; exit 1
fi
if ! flock -x -w "$timeout" 9; then printf "FAILED:flock\n"; exit 1; fi
printf "READY\n"
IFS= read -r _ || true
exit 0
'

_manifest_lock_release() {
    # Order matters: close the READ fd, then the WRITE fd (that EOF is what
    # makes the helper exit and drop the flock), and only then reap it.
    if [ -n "$MANIFEST_LOCK_HOLDER_RFD" ]; then
        # shellcheck disable=SC2294
        eval "exec ${MANIFEST_LOCK_HOLDER_RFD}<&-" 2> /dev/null || true
    fi
    if [ -n "$MANIFEST_LOCK_HOLDER_WFD" ]; then
        # shellcheck disable=SC2294
        eval "exec ${MANIFEST_LOCK_HOLDER_WFD}>&-" 2> /dev/null || true
    fi
    if [ -n "$MANIFEST_LOCK_HOLDER_PID" ]; then
        wait "$MANIFEST_LOCK_HOLDER_PID" 2> /dev/null || true
    fi
    MANIFEST_LOCK_HOLDER_PID=""
    MANIFEST_LOCK_HOLDER_RFD=""
    MANIFEST_LOCK_HOLDER_WFD=""
    MANIFEST_LOCK_DEPTH=0
}

manifest_lock() {
    if [ "$MANIFEST_LOCK_DEPTH" -gt 0 ]; then
        # Already held by this process: just track nesting. A second holder
        # would block on our own flock and deadlock.
        MANIFEST_LOCK_DEPTH=$((MANIFEST_LOCK_DEPTH + 1))
        return 0
    fi
    if ! command -v flock > /dev/null 2>&1; then
        log_error "flock not found; refusing manifest mutation (install util-linux)"
        return 1
    fi
    # A still-running holder means a previous acquisition was never released;
    # spawning a second coproc with the same name would be ambiguous.
    if [ -n "$MANIFEST_LOCK_HOLDER_PID" ] && kill -0 "$MANIFEST_LOCK_HOLDER_PID" 2> /dev/null; then
        log_error "Manifest lock holder pid $MANIFEST_LOCK_HOLDER_PID still alive; refusing to lock"
        return 1
    fi
    manifest_lock_init || return 1

    coproc MANIFEST_LOCK_HOLDER {
        sudo bash -c "$_MANIFEST_LOCK_HOLDER_SH" _ "${MANIFEST_LOCK_CANON_FILE:-$MANIFEST_LOCK_FILE}" "$MANIFEST_LOCK_TIMEOUT"
    }
    MANIFEST_LOCK_HOLDER_RFD="${MANIFEST_LOCK_HOLDER[0]}"
    MANIFEST_LOCK_HOLDER_WFD="${MANIFEST_LOCK_HOLDER[1]}"
    local line="" rc=0
    if ! IFS= read -r -t "$((MANIFEST_LOCK_TIMEOUT + 3))" -u "$MANIFEST_LOCK_HOLDER_RFD" line; then
        rc=1
    fi
    if [ "$line" != "READY" ]; then
        [ "$rc" -ne 0 ] || rc=1
        log_error "Manifest lock wait failed (rc=$rc after ${MANIFEST_LOCK_TIMEOUT}s) on $MANIFEST_LOCK_FILE (holder: ${line:-no response}); refusing to write"
        _manifest_lock_release
        return 1
    fi
    MANIFEST_LOCK_DEPTH=1
    return 0
}

manifest_unlock() {
    if [ "$MANIFEST_LOCK_DEPTH" -gt 0 ]; then
        MANIFEST_LOCK_DEPTH=$((MANIFEST_LOCK_DEPTH - 1))
    fi
    if [ "$MANIFEST_LOCK_DEPTH" -eq 0 ]; then
        # Always release: even when the python writer returned non-zero the
        # caller must not leak the flock to the next mutation.
        _manifest_lock_release
    fi
    return 0
}

# ---------------------------------------------------------------------------
# Operation-level transaction lock (re-review #10 finding #1).
#
# The metadata helpers above release the lock before returning, so an
# installer that does "backup_file_manifest_aware -> sudo install -D" still
# leaves a window where a concurrent uninstall can consume the just-written
# `was_existing=false` record while the target is absent. The deployed file
# then exists with NO manifest record, so no later uninstall can remove it.
# Installers therefore call THIS once around the whole component operation
# (backup/record -> deploy -> finish/rollback), using MANIFEST_LOCK_DEPTH for
# all the nested helpers (backup gate, group helpers, keyd normalization,
# rollback_component) so they never spawn a second holder.
#
# The body is invoked with a BARE call on purpose. `|| rc=$?` or
# `if "$fn"; then` makes bash ignore `set -e` inside the body, so an
# unguarded failed backup gate would silently fall through to `sudo install`
# (fail-open deployment). With a bare call, an errexit-aborted body kills the
# shell at that line; the root holder's coproc pipe sees EOF and the kernel
# releases the flock (crash-safe, SEC T12). Deliberately NO EXIT trap here:
# it would clobber the fingerprint installer's existing EXIT/INT/TERM trap.
# ---------------------------------------------------------------------------
run_manifest_operation() {
    local fn="${1:-}"
    if [ -z "$fn" ] || ! declare -F "$fn" > /dev/null 2>&1; then
        log_error "run_manifest_operation: invalid function '${fn:-<empty>}'"
        return 1
    fi
    shift
    if [ "${DRY_RUN:-0}" = "1" ]; then
        "$fn" "$@" # no lock / no lock file in dry-run (T6)
        return $?
    fi
    manifest_lock || return 1 # fail closed BEFORE any side effect
    "$fn" "$@"                # BARE call: preserve caller's errexit semantics
    local rc=$?
    manifest_unlock
    return "$rc"
}

# Shared BEST-EFFORT atomic writer injected into the non-transaction manifest
# WRITERs' `-c` scripts. Keeping one implementation here avoids six subtly
# different copies while leaving each writer's argv (and therefore the
# test-stub contract) unchanged. A UNIQUE same-directory temp replaces the old
# shared "$MANIFEST_FILE.tmp": concurrent writers can never overwrite each
# other's temp, and os.replace() stays atomic. The dir fsync here is
# deliberately best effort (historical non-transaction contract); every temp
# failure unlinks the temp. Transactional writers must use
# _MESON_TXN_DURABILITY_PY instead, which propagates fsync errors.
_MANIFEST_ATOMIC_WRITE_PY='
import tempfile

def atomic_write_json(mp, data):
    d = os.path.dirname(os.path.abspath(mp))
    fd, tmp = tempfile.mkstemp(prefix=".install-manifest.", suffix=".tmp", dir=d)
    try:
        with os.fdopen(fd, "w") as f:
            json.dump(data, f, indent=2)
            f.flush()
            os.fsync(f.fileno())
        os.chmod(tmp, 0o644)
        os.replace(tmp, mp)
        try:
            dfd = os.open(d, os.O_RDONLY)
            try:
                os.fsync(dfd)
            finally:
                os.close(dfd)
        except OSError:
            pass
    except BaseException:
        try:
            os.unlink(tmp)
        except OSError:
            pass
        raise
'

# Shared STRICT durability fragment for the transactional meson-journal
# writers, the terminal-replay barriers and the manifest batch. Unlike the
# best-effort writer above, every OSError propagates: callers must retain the
# journal/backups and refuse install/GC when file or directory durability is
# unconfirmed. A visible os.replace() whose post-rename directory-chain fsync
# then fails is DURABILITY UNKNOWN, not a lost write: strict_write_json never
# unlinks the destination in that case (only the still-unrenamed temp).
#   _fsync_dir(path): open O_RDONLY|O_DIRECTORY, fsync, close.
#   fsync_dir_chain(path): fsync the directory AND every ancestor up to "/"
#     (abspath loop), so newly created directory entries in their parents are
#     durable too. Any OSError propagates.
#   ensure_dir_durable(path): makedirs(exist_ok) + fsync_dir_chain.
#   fsync_file_and_dir_chain(path): lstat + O_NONBLOCK open + fstat-verify a
#     regular file, fsync it, then fsync_dir_chain(dirname).
#   strict_write_json(path, data, mode, prefix, newline): ensure the target
#     directory is durable, write a same-directory mkstemp temp, chmod it,
#     write+fsync its contents, os.replace, then fsync_dir_chain(dirname).
#     The chmod precedes the file fsync so the final mode is covered by it.
#     On any pre-rename failure the temp is unlinked and the exception
#     re-raised.
#   atomic_write_json(mp, data): manifest-batch wrapper (0600-style temp is
#     chmod 0644 before the file fsync/replace; no trailing newline).
_MESON_TXN_DURABILITY_PY='
import json, os, stat, tempfile

def _fsync_dir(path):
    fd = os.open(path, os.O_RDONLY | os.O_DIRECTORY)
    try:
        os.fsync(fd)
    finally:
        os.close(fd)

def fsync_dir_chain(path):
    # realpath first: a symlinked backup/manifest directory must confirm the
    # REAL parent entries that hold its link target, not the lexical aliases.
    d = os.path.realpath(os.path.abspath(path))
    while True:
        _fsync_dir(d)
        if d == "/":
            return
        parent = os.path.dirname(d)
        if parent == d:
            return
        d = parent

def ensure_dir_durable(path):
    if path:
        os.makedirs(path, exist_ok=True)
    fsync_dir_chain(path or "/")

def fsync_file_and_dir_chain(path):
    st = os.lstat(path)
    if not stat.S_ISREG(st.st_mode):
        raise OSError("not a regular file: %s" % path)
    fd = os.open(path, os.O_RDONLY | os.O_NONBLOCK)
    try:
        if not stat.S_ISREG(os.fstat(fd).st_mode):
            raise OSError("changed type during fsync: %s" % path)
        os.fsync(fd)
    finally:
        os.close(fd)
    fsync_dir_chain(os.path.dirname(os.path.abspath(path)))

def strict_write_json(path, data, mode, prefix, newline=True):
    d = os.path.dirname(os.path.abspath(path))
    ensure_dir_durable(d)
    fd, tmp = tempfile.mkstemp(prefix=prefix, suffix=".tmp", dir=d)
    renamed = False
    try:
        with os.fdopen(fd, "w") as f:
            # chmod BEFORE the content flush/fsync: the mode change is then
            # durable with the bytes (a post-fsync chmod could revert to
            # 0600 on crash). Inside the with so failures still close fd.
            os.chmod(tmp, mode)
            json.dump(data, f, indent=2)
            if newline:
                f.write("\n")
            f.flush()
            os.fsync(f.fileno())
        os.replace(tmp, path)
        renamed = True
        # The rename is VISIBLE from here on. A directory-chain fsync
        # failure means its durability is unknown; never unlink the
        # destination and never let the caller claim success.
        fsync_dir_chain(d)
    except BaseException:
        if not renamed:
            try:
                os.unlink(tmp)
            except OSError:
                pass
        raise

def atomic_write_json(mp, data):
    strict_write_json(mp, data, 0o644, ".install-manifest.", newline=False)
'

# Shared backup resolver injected into the rollback, reuse-gate and
# manifest_resolve_backup_path python scripts. Each consumer sets the
# global `backup_base` before calling, so this fragment needs no extra
# argv (the test-stub argc contract is kept).
#   scope_key(t): kernel-equal grouping key (normpath lex with parent
#     realpath + verbatim basename; realpath(lex) for a degenerate
#     basename; None for non-str/empty).
#   bound_backup_ok(bound, target): shape + parent containment + lexists
#     + supported type (regular file, symlink or directory; a special
#     file such as a FIFO/socket/device is never a usable backup).
#   find_backups(target): one-level literal lookup under backup_base.
#     Returns a sorted list of existing supported-type candidates
#     (regular file, symlink or directory only; a special-file candidate
#     is excluded and does not count toward ambiguity, and a candidate
#     whose lstat fails -- e.g. it vanished mid-scan -- is benignly
#     excluded), [] when there is none (including a missing
#     backup_base), or None as an ERROR sentinel when
#     os.scandir(backup_base) fails with any other OSError.
#   resolve_record_backup(rec): for a was_existing-is-True record returns
#     (outcome, path, count) with outcome in ok/missing/ambiguous/
#     bound_invalid/error. Bound records ("backup" in rec) use exactly the
#     bound path (count 1 when ok, else 0); legacy records use
#     find_backups: None -> error (count 0), [] -> missing (count 0),
#     exactly one -> ok (count 1), more than one -> ambiguous
#     (count = number of candidates). Path is None unless outcome is ok.
_BACKUP_RESOLVER_PY='
import os, stat

def scope_key(t):
    if not isinstance(t, str) or not t:
        return None
    lex = os.path.normpath(t)
    if os.path.basename(lex) in ("", "/"):
        return os.path.realpath(lex)
    return os.path.join(os.path.realpath(os.path.dirname(lex) or "/"),
                        os.path.basename(lex))

def bound_backup_ok(bound, target):
    # A bound record names the exact backup its lifecycle created (#58).
    # Accept it only when BOTH hold:
    #  (a) Shape: the normalized bound path is exactly
    #      normpath(backup_base) + "/" + <one timestamp component> + target
    #      (backup_file() always writes "$BACKUP_BASE_DIR/$timestamp$target",
    #      so legitimate records pass; a bound path for a DIFFERENT target
    #      is rejected even when it sits under backup_base).
    #  (b) Parent containment: realpath(dirname(bound)) is inside-or-equal
    #      realpath(backup_base), so an intermediate symlink escaping the
    #      backup base is rejected. The FINAL component may still be a
    #      symlink: restore_original recreates it as a link at the target
    #      and never follows it for content, so that case stays allowed.
    # Anything failing either check is a bound_invalid outcome, never a
    # fallback hint.
    if not isinstance(bound, str) or not bound or "\x00" in bound:
        return False
    if not isinstance(target, str) or not target or "\x00" in target:
        return False
    if not os.path.isabs(bound) or not os.path.isabs(target):
        return False
    base_norm = os.path.normpath(os.path.abspath(backup_base))
    bound_norm = os.path.normpath(os.path.abspath(bound))
    target_norm = os.path.normpath(os.path.abspath(target))
    prefix = base_norm + "/" if base_norm != "/" else "/"
    if not bound_norm.startswith(prefix):
        return False
    rel = bound_norm[len(prefix):]
    ts_component, sep, rest = rel.partition("/")
    if not sep or not ts_component:
        return False
    if rest != target_norm.lstrip("/"):
        return False
    base_real = os.path.realpath(backup_base)
    parent_real = os.path.realpath(os.path.dirname(bound_norm))
    try:
        if os.path.commonpath([base_real, parent_real]) != base_real:
            return False
    except ValueError:
        return False
    if not os.path.lexists(bound_norm):
        return False
    # Shared type policy: only a regular file, symlink or directory is a
    # restorable backup. A special file (FIFO, socket, device, unknown)
    # at the bound path is bound_invalid, never a restore attempt (a
    # blocking open/copy2 on a FIFO would hang or raise). An lstat
    # failure (e.g. the entry vanished in a race) is likewise invalid.
    try:
        bound_mode = os.lstat(bound_norm).st_mode
    except OSError:
        return False
    return (stat.S_ISREG(bound_mode) or stat.S_ISLNK(bound_mode)
            or stat.S_ISDIR(bound_mode))

def find_backups(target):
    # Mirror the "$BACKUP_BASE_DIR/$timestamp$target" layout of backup_file()
    # with one literal scandir level (no glob pattern characters are ever
    # interpreted). A candidate counts only when it lexists and its PARENT
    # realpath is inside-or-equal realpath(backup_base): an intermediate
    # (e.g. timestamp-component) symlink escaping the base disqualifies it,
    # while a final-component symlink stays allowed because rollback
    # recreates it as a link and never follows it for content.
    # Returns None as an ERROR sentinel on scandir failure (other than a
    # missing backup_base, which is simply "no backups"), else a sorted list.
    # Only an absolute target with a non-empty stripped form can name a
    # backup (backup_file only ever writes absolute targets); anything else
    # has no candidates. Dot-prefixed entries are skipped: writer
    # timestamps never start with ".", and the old glob layout never
    # matched dotfiles either.
    if (not isinstance(target, str) or not target or "\x00" in target
            or not os.path.isabs(target) or not target.strip("/")):
        return []
    try:
        entries = list(os.scandir(backup_base))
    except FileNotFoundError:
        return []
    except OSError:
        return None
    base_real = os.path.realpath(backup_base)
    rel_target = target.lstrip("/")
    matches = []
    for entry in entries:
        if entry.name.startswith("."):
            continue
        candidate = os.path.normpath(os.path.abspath(
            os.path.join(backup_base, entry.name, rel_target)))
        if not os.path.lexists(candidate):
            continue
        # Shared type policy: only a regular file, symlink or directory
        # counts as a backup candidate. A special file (FIFO, socket,
        # device, unknown) is excluded and does not count toward
        # ambiguity. An lstat failure (e.g. the entry vanished mid-scan)
        # is a benign exclusion of that candidate, not the ERROR
        # sentinel: the scandir itself succeeded.
        try:
            cand_mode = os.lstat(candidate).st_mode
        except OSError:
            continue
        if not (stat.S_ISREG(cand_mode) or stat.S_ISLNK(cand_mode)
                or stat.S_ISDIR(cand_mode)):
            continue
        parent_real = os.path.realpath(os.path.dirname(candidate))
        try:
            if os.path.commonpath([base_real, parent_real]) != base_real:
                continue
        except ValueError:
            continue
        matches.append(candidate)
    return sorted(matches)

def resolve_record_backup(rec):
    # Resolve the backup for a was_existing-is-True record (see the fragment
    # header for the outcome contract). Bound records never fall back to a
    # legacy glob/scandir match.
    target = rec.get("target", "") if isinstance(rec, dict) else ""
    if isinstance(rec, dict) and "backup" in rec:
        bound = rec.get("backup")
        if bound_backup_ok(bound, target):
            return ("ok", os.path.normpath(os.path.abspath(bound)), 1)
        return ("bound_invalid", None, 0)
    matches = find_backups(target)
    if matches is None:
        return ("error", None, 0)
    if len(matches) == 0:
        return ("missing", None, 0)
    if len(matches) == 1:
        return ("ok", matches[0], 1)
    return ("ambiguous", None, len(matches))
'

# Ownership of a (group,user) membership is decided by the EARLIEST observed
# state across ALL components, not by the component currently uninstalling.
# A full install records keyboard:was_member=false then
# fingerprint:was_member=true (same pair); each component's own record alone
# cannot answer "did we add this membership?", so uninstall must aggregate.
# rc 0 = at least one component recorded was_member=false, OR any record has
#        added_by_project=true (per-install evidence that we re-added the user
#        after an earlier true snapshot) => we added it
# rc 1 = NO record for this (group,user) => nothing to roll back
# rc 3 = every record was_member=true AND no added_by_project flag =>
#        pre-existing; metadata is stale once no component/udev rule needs the
#        group (consume it, NO gpasswd)
# rc 2 = unreadable / wrong safety-field type => caller fails closed
# argc = 6 (python3 -c SCRIPT mp group user): below every writer-stub threshold
# used by the test suite, and it does not contain any rollback-fault marker.
_GROUP_OWNERSHIP_PY='
import json, sys, os
mp, group, user = sys.argv[1:4]
if not os.path.exists(mp):
    sys.exit(2)
try:
    with open(mp) as f:
        data = json.load(f)
    matches = [g for g in data.get("groups", [])
               if isinstance(g, dict) and g.get("group") == group and g.get("user") == user]
    if not matches:
        sys.exit(1)
    for g in matches:
        w = g.get("was_member")
        if not isinstance(w, bool):
            sys.exit(2)          # defence in depth; the validator gate rejects this too
        if "added_by_project" in g and not isinstance(g["added_by_project"], bool):
            sys.exit(2)          # defence in depth; wrong type is never permission evidence
    for g in matches:
        if g["was_member"] is False or g.get("added_by_project") is True:
            sys.exit(0)          # explicit false OR a per-install added flag proves we added it
    sys.exit(3)                  # all true, no added flag: pre-existing, safe to drop stale metadata
except Exception:
    # Any non-SystemExit failure (bad shape, stub crash): rc 2, never the
    # rc 1 "no record" verdict the caller would treat as a safe no-op.
    sys.exit(2)
'

# Single validation source for all manifest readers/writers. Reads the path
# from argv[1]; malformed input exits 2 with a MANIFEST_INVALID diagnostic on
# stderr, valid input prints one canonical JSON document on stdout.
# Validate only (never repair/coerce): a field that is present with the wrong
# type is an invalid manifest, not a value to normalise.
# Safety-decision fields (records[*].was_existing, services[*].was_enabled /
# was_active, groups[*].was_member) are REQUIRED: every real writer, v1.0 and
# v2.0, has always emitted them (verified against git history). A missing one
# means "original state unknown", NEVER "false" — treating it as false would
# let rollback delete a user's file / disable a user's service / drop a group
# membership without evidence. Truly optional legacy fields (component, scope,
# installed_at, top-level services/groups arrays) stay optional and are
# normalised/defaulted. groups[*].added_by_project is OPTIONAL per-install
# evidence (missing = legacy false, meaning "no extra evidence"): a present
# field with the wrong type is still invalid and fails closed. Canonical output
# never injects it into existing records (first-wins byte semantics).
_MANIFEST_VALIDATE_PY='
import json, sys, os, stat

mp = sys.argv[1]

def invalid(reason):
    print("MANIFEST_INVALID: %s: %s" % (mp, reason), file=sys.stderr)
    sys.exit(2)

def check(obj, key, kind, where, required=False):
    if key not in obj:
        if required:
            invalid("%s is missing required field %s" % (where, key))
        return
    value = obj[key]
    if kind == "str":
        # Reject embedded NULs: every str-kind field is argv/log-bound
        # (service names, components, users, timestamps, ...) and
        # subprocess rejects NUL-bearing argv with ValueError. No
        # legitimate manifest str contains a NUL byte. The meson_txn
        # list-of-strings fields below are checked manually with the
        # same NUL rejection.
        ok = isinstance(value, str) and "\x00" not in value
    elif kind == "bool":
        ok = isinstance(value, bool)
    elif kind == "uid":
        # bool is a subclass of int: isinstance(True, int) is True, so
        # the bool trap needs the explicit isinstance(..., bool) exclusion
        # (a literal `not bool(value)` would reject every nonzero uid).
        ok = (isinstance(value, int) and not isinstance(value, bool)
              and value >= 0)
    elif kind == "abspath":
        # isinstance first: os.path.isabs(12) raises TypeError (traceback
        # instead of a MANIFEST_INVALID diagnostic). Reject embedded NULs
        # explicitly: os.path.isabs("/tmp/x\x00evil") is True, but
        # os.path.realpath() in rollback raises ValueError and crashes the
        # python after services have already been restored.
        ok = isinstance(value, str) and os.path.isabs(value) and "\x00" not in value
    else:
        ok = False
    if not ok:
        invalid("%s.%s must be %s (got %s)" %
                (where, key,
                 {"str": "a string", "bool": "a boolean",
                  "uid": "a non-negative integer uid",
                  "abspath": "an absolute path string"}[kind],
                 repr(value)[:80]))

def no_dupes(pairs):
    obj = {}
    for k, v in pairs:
        if k in obj:
            raise ValueError("duplicate key %r" % k)
        obj[k] = v
    return obj

# R73-09: open without following symlinks and without blocking. O_NOFOLLOW
# makes a dangling (or any) symlink fail ELOOP here instead of being silently
# followed; O_NONBLOCK + fstat makes a FIFO/device fail the S_ISREG check
# immediately instead of blocking forever on open/read (callers may hold the
# manifest lock). The fstat on the opened fd is authoritative against TOCTOU.
try:
    fd = os.open(mp, os.O_RDONLY | os.O_NOFOLLOW | os.O_NONBLOCK)
    if not stat.S_ISREG(os.fstat(fd).st_mode):
        os.close(fd)
        invalid("manifest is not a regular file")
    with os.fdopen(fd, "r") as f:
        data = json.load(f, object_pairs_hook=no_dupes)
except SystemExit:
    raise
except Exception as e:
    invalid("cannot parse manifest: %s" % e)

# Container checks (unchanged semantics).
if not isinstance(data, dict):
    invalid("top-level JSON value is not an object")
if not isinstance(data.get("records"), list):
    invalid("records is missing or not a list")
for key in ("services", "groups", "packages", "actions"):
    if key in data and not isinstance(data[key], list):
        invalid("%s is not a list" % key)
for key in ("records", "services", "groups", "packages", "actions"):
    for i, item in enumerate(data.get(key, [])):
        if not isinstance(item, dict):
            invalid("%s[%d] is not an object" % (key, i))

# Field-level type checks. Unknown keys are ignored (forward compatibility).
if "version" in data:
    check(data, "version", "str", "manifest")

# Downgrade note (A7): schema-wise, older readers preserve the unknown
# "backup" field (unknown keys are ignored), but an old rollback ignores
# the binding and picks the oldest glob match instead. Do not downgrade
# between install and uninstall of a bound lifecycle. The same applies to
# "added_by_project" (R73-02 seed provenance): a present non-bool is invalid
# here, but an old reader ignores it and would treat the record as legacy.
# The same applies to "scope_migrated_unverified" (R73-03A1): a present
# non-bool is invalid here, but an old reader ignores it and would treat
# the migrated was_* values as verified original state. The same applies
# to "was_present"/"project_mutated" (#64): a present non-bool is invalid
# here, but an old reader ignores both and would treat an unpromoted
# power record as legacy proven state. The same applies to
# "attempt_pending"/"pending_pre_state" (R74 attempt journal): a present
# non-bool / wrong-enum value is invalid here, but an old reader ignores
# both and would consume a PENDING record (a mutation whose outcome is
# unknown) verb-less as proven no-mutation. The same applies
# to the service owner binding "owner_uid"/"owner_user" (R73-04): a
# present wrong-typed value is invalid here, but an old reader ignores
# both keys and would treat the record as legacy/unbound (deriving the
# user from the CURRENT invoker instead of the captured owner). Do not
# downgrade between install and uninstall of a bound lifecycle.
for i, rec in enumerate(data["records"]):
    where = "records[%d]" % i
    check(rec, "target",       "abspath", where, required=True)
    check(rec, "component",    "str",     where)   # optional: legacy v1 backfill
    check(rec, "was_existing", "bool",    where, required=True)
    check(rec, "installed_at", "str",     where)   # optional: no safety impact
    check(rec, "backup",       "abspath", where)   # optional: bound backup (#58)
    check(rec, "added_by_project", "bool", where)  # optional: install-time provenance (R73-02)

# meson_txn (optional): written atomically with the meson commit batch;
# its id is the journal replay guard (post-batch crash recovery compares
# it before reprocessing anything).
if "meson_txn" in data:
    mtxn = data["meson_txn"]
    if not isinstance(mtxn, dict):
        invalid("meson_txn is not an object")
    check(mtxn, "id", "str", "meson_txn", required=True)
    if not mtxn.get("id"):
        invalid("meson_txn.id must be a non-empty string")
    for _tk in ("committed", "dropped", "gc_backups"):
        if _tk not in mtxn:
            invalid("meson_txn.%s is missing required field %s" % (_tk, _tk))
        if (not isinstance(mtxn[_tk], list)
                or not all(isinstance(_x, str) and "\x00" not in _x
                           for _x in mtxn[_tk])):
            invalid("meson_txn.%s must be a list of strings (got %s)" %
                    (_tk, repr(mtxn[_tk])[:80]))

for i, svc in enumerate(data.get("services", [])):
    where = "services[%d]" % i
    check(svc, "name",        "str",  where, required=True)
    check(svc, "component",   "str",  where, required=True)
    check(svc, "was_enabled", "bool", where, required=True)
    check(svc, "was_active",  "bool", where, required=True)
    # was_present/project_mutated (#64, power pre-install baseline):
    # optional provenance added by the service writer. Absent = legacy
    # record (was_present reads as present, project_mutated reads as
    # proven=true by rollback). Present non-bool = invalid manifest.
    check(svc, "was_present", "bool", where)
    check(svc, "activation_undispatched", "bool", where)
    if svc.get("activation_undispatched") and (
            svc["component"] != "ec" or svc["name"] != "c640-battery-limit.service"
            or svc.get("scope", "system") != "system"
            or svc["was_enabled"] or svc["was_active"]):
        invalid("%s.activation_undispatched requires an inactive, disabled EC battery service" % where)
    check(svc, "project_mutated", "bool", where)
    # attempt_pending/pending_pre_state (R74 attempt journal, opt-in
    # records only): attempt_pending is an optional bool; absent on a
    # project_mutated=false record reads as attempt_pending=true
    # (HEAD-implied pending — see _manifest_service_attempt_state and
    # the rollback journal gate). pending_pre_state is the live state
    # probed immediately before the pending operation; present values
    # must be exactly the live-probe enum. Absent = no pending attempt
    # (or a HEAD-implied one) and stays loadable for legacy records.
    check(svc, "attempt_pending", "bool", where)
    if "pending_pre_state" in svc and svc["pending_pre_state"] not in (
            "absent", "present:0:0", "present:0:1",
            "present:1:0", "present:1:1"):
        invalid("%s.pending_pre_state must be \"absent\" or "
                "\"present:<0|1>:<0|1>\" (got %s)" %
                (where, repr(svc["pending_pre_state"])[:80]))
    check(svc, "scope",       "str",  where)       # optional: user scope added later
    check(svc, "scope_migrated_unverified", "bool", where)  # optional: legacy scope migration (R73-03A1)
    # owner_uid/owner_user (optional, R73-04): the user captured at
    # service-state time for a user-scope record. Absent = legacy unbound
    # record (valid here; the owner probe answers rc 1). Present with the
    # wrong type = whole manifest invalid (fail closed). Each field is
    # checked independently, so a half-bound record (exactly one field)
    # loads fine here and is rejected as corrupt by the owner probe.
    check(svc, "owner_uid",   "uid",  where)       # optional: captured owner uid (non-negative int)
    check(svc, "owner_user",  "str",  where)       # optional: captured owner username
    # Targeted empty rejection for owner_user ONLY: the "str" kind accepts
    # "" (other legacy string fields tolerate empty at load and fail
    # closed per-field at their action sites), but an empty owner name is
    # a useless binding half — no writer emits it, and undefining it here
    # keeps the legacy tolerance of every other field untouched.
    if "owner_user" in svc and not svc["owner_user"]:
        invalid("%s.owner_user must be a non-empty string (got %s)" %
                (where, repr(svc["owner_user"])[:80]))
    # Scope enum: writers emit only "system"/"user" (_manifest_add_service_body
    # assigns exactly those two), so any other present value (including "")
    # is an invalid manifest. Other empty-string fields are tolerated at
    # load: action sites fail closed per-field, and rejecting them here
    # would brick rollback of legacy manifests over cosmetic fields.
    if "scope" in svc and svc["scope"] not in ("system", "user"):
        invalid("%s.scope must be \"system\" or \"user\" (got %s)" %
                (where, repr(svc["scope"])[:80]))

for i, grp in enumerate(data.get("groups", [])):
    where = "groups[%d]" % i
    check(grp, "group",             "str",  where, required=True)
    check(grp, "user",              "str",  where, required=True)
    check(grp, "component",         "str",  where, required=True)
    check(grp, "was_member",        "bool", where, required=True)
    check(grp, "added_by_project",  "bool", where)   # optional; wrong type -> invalid

# packages[] (#55): real package-manager ownership, replacing the discarded
# "package:<name>" pseudo-records. name+component are both required: a
# package entry without a component could never prove WHICH component
# installed it, so it must never authorize a package removal.
for i, pkg in enumerate(data.get("packages", [])):
    where = "packages[%d]" % i
    check(pkg, "name",      "str", where, required=True)
    check(pkg, "component", "str", where, required=True)
    check(pkg, "installed_at", "str", where)   # optional: no safety impact
    check(pkg, "evra",     "str", where)   # optional: R73-01 recorded identity (legacy entries omit)
    check(pkg, "arch",     "str", where)   # optional: R73-01 recorded identity
    if not pkg.get("name"):
        invalid("%s.name must be a non-empty string" % where)
    if not pkg.get("component"):
        invalid("%s.component must be a non-empty string" % where)

# actions[] (R73-03): explicit install-time action evidence, e.g. the
# ec battery-full reset authorization recorded only after the battery
# daemon was successfully enabled, and the ec uninstall daemon-reload
# retry marker. component+name are both required: an entry without a
# component could never prove WHICH component authorized the action, so
# it must never authorize a hardware reset or a retry step.
for i, act in enumerate(data.get("actions", [])):
    where = "actions[%d]" % i
    check(act, "name",      "str", where, required=True)
    check(act, "component", "str", where, required=True)
    check(act, "installed_at", "str", where)   # optional: no safety impact
    if not act.get("name"):
        invalid("%s.name must be a non-empty string" % where)
    if not act.get("component"):
        invalid("%s.component must be a non-empty string" % where)

# Canonical output (unchanged): defaults are only added at the top level;
# record-level fields are never injected/reordered, preserving first-wins.
data.setdefault("version", "2.0")
data.setdefault("services", [])
data.setdefault("groups", [])
data.setdefault("packages", [])
data.setdefault("actions", [])
print(json.dumps(data, sort_keys=True, separators=(",", ":")))
'

manifest_load() {
    # shellcheck disable=SC2034 # MANIFEST_CREATED is read by callers/tests
    MANIFEST_JSON=""
    MANIFEST_CREATED=0
    # -e/-L together: a dangling symlink is NOT "missing" and must never be
    # replaced with a fresh empty manifest.
    if [ ! -e "$MANIFEST_FILE" ] && [ ! -L "$MANIFEST_FILE" ]; then
        MANIFEST_JSON='{"records":[],"services":[],"version":"2.0","groups":[],"packages":[],"actions":[]}'
        MANIFEST_CREATED=1
        return 0
    fi
    local output
    if ! output="$(python3 -c "$_MANIFEST_VALIDATE_PY" "$MANIFEST_FILE" 2>&1)"; then
        log_error "MANIFEST_INVALID: $output (manifest at $MANIFEST_FILE is corrupt/invalid; original bytes left untouched)"
        MANIFEST_JSON=""
        MANIFEST_CREATED=0
        return 1
    fi
    MANIFEST_JSON="$output"
    # shellcheck disable=SC2034 # read by callers/tests
    MANIFEST_CREATED=0
    return 0
}

manifest_has_target() {
    # $1=target [$2=component]; 0=tracked (reinstall), 1=not tracked (safe
    # to back up), 2=manifest corrupt/unreadable (fail closed; never
    # conflated with 1). With $2 given (R73-04) the record must ALSO carry
    # that component: a same-path record owned by another component must
    # never authorize executing/replacing this component's artifact. The
    # 1-arg form keeps the legacy any-component presence semantics its
    # PAM callers rely on. Python argc is 4 (probe-class, below every
    # writer-stub threshold).
    if ! manifest_load; then
        return 2
    fi
    if [ "$MANIFEST_CREATED" = "1" ]; then
        # No manifest exists yet: there are no records to check, so the target is
        # untracked.  Avoid depending on python3 here (minimal/dry-run containers
        # may not have it); an existing manifest still goes through the validator.
        return 1
    fi
    local rc=0
    # R73-09 sentinel: python 0=found, 10=absent, 20=corrupt. Python's default
    # exception exit (1) must never read as "absent", so absent is 10 and the
    # shell maps every other non-zero rc (incl. 1 and 127) to corrupt (2).
    printf '%s' "$MANIFEST_JSON" | python3 -c '
# R73_PROBE_HAS_TARGET
import json, sys
try:
    data = json.load(sys.stdin)
    target, comp = sys.argv[1], sys.argv[2]
    if any(isinstance(r, dict) and r.get("target") == target
           and (not comp or r.get("component") == comp)
           for r in data.get("records", [])):
        sys.exit(0)
    sys.exit(10)
except Exception:
    sys.exit(20)
' "$1" "${2:-}" 2> /dev/null || rc=$?
    case "$rc" in
        0) return 0 ;;
        10) return 1 ;;
        *) return 2 ;;
    esac
}

manifest_record_provenance() {
    # $1=target; prints exactly one token and returns:
    #   untracked   rc 1 (no record for the target)
    #   created     rc 0 (was_existing=false + added_by_project=true:
    #               install-time evidence the project created the target)
    #   existing    rc 0 (was_existing=true: target pre-existed at install)
    #   legacy      rc 0 (record exists but carries no install-time
    #               provenance: was_existing=false without the flag —
    #               deletion evidence is absent, treat conservatively)
    #   duplicate   rc 3 (more than one record in the target's
    #               scope_key group — see below)
    #   corrupt     rc 2 (manifest_load failed, was_existing/added flag not
    #               a bool, or python3 unavailable/crashed)
    # Final-fix (Fix 3): records are grouped by scope_key(target)
    # equality (normpath lex with parent realpath resolved — the same
    # grouping manifest_target_state and rollback use), NOT exact
    # spelling: a single legacy record under an alias spelling (e.g.
    # through a parent symlink) reads legacy for the canonical seed
    # path instead of untracked, and canonical+alias records read
    # duplicate. Token semantics on a single-record group are
    # unchanged. (The fingerprint legacy-strip path removes by exact
    # target, so an alias legacy record strips zero rows and the
    # re-probe here keeps returning legacy — seed_rc1, rollback
    # skipped, seed kept: fail-closed as intended.)
    # Validator-backed via manifest_load exactly like manifest_has_target;
    # the python uses the R73-09 sentinel pattern (0=token, 10=untracked,
    # 20=corrupt) so an interpreter exception can never read as a token.
    # Read-only and lock-free; safe in DRY_RUN.
    local target="$1" state="" rc=0
    if ! manifest_load; then
        printf '%s\n' "corrupt"
        return 2
    fi
    if [ "$MANIFEST_CREATED" = "1" ]; then
        printf '%s\n' "untracked"
        return 1
    fi
    state="$(printf '%s' "$MANIFEST_JSON" | python3 -c "$_BACKUP_RESOLVER_PY"'
# R73_PROBE_PROVENANCE
import json, sys
try:
    data = json.load(sys.stdin)
    target = sys.argv[1]
    query_key = scope_key(target)
    if query_key is None:
        matches = [r for r in data.get("records", [])
                   if isinstance(r, dict) and r.get("target") == target]
    else:
        matches = [r for r in data.get("records", [])
                   if isinstance(r, dict) and scope_key(r.get("target")) == query_key]
    if not matches:
        print("untracked")
        sys.exit(10)
    if len(matches) > 1:
        print("duplicate")
        sys.exit(0)
    rec = matches[0]
    was_existing = rec.get("was_existing")
    if not isinstance(was_existing, bool):
        sys.exit(20)
    if "added_by_project" in rec and not isinstance(rec.get("added_by_project"), bool):
        sys.exit(20)
    if was_existing:
        print("existing")
    elif rec.get("added_by_project") is True:
        print("created")
    else:
        print("legacy")
    sys.exit(0)
except SystemExit:
    raise
except Exception:
    sys.exit(20)
' "$target" 2> /dev/null)" || rc=$?
    case "$rc" in
        0)
            case "$state" in
                created | existing | legacy)
                    printf '%s\n' "$state"
                    return 0
                    ;;
                duplicate)
                    printf '%s\n' "duplicate"
                    return 3
                    ;;
                *)
                    printf '%s\n' "corrupt"
                    return 2
                    ;;
            esac
            ;;
        10)
            if [ "$state" = "untracked" ]; then
                printf '%s\n' "untracked"
                return 1
            fi
            printf '%s\n' "corrupt"
            return 2
            ;;
        *)
            printf '%s\n' "corrupt"
            return 2
            ;;
    esac
}

manifest_target_state() {
    # $1=target; prints exactly one token on stdout and returns:
    #   untracked      rc 1 (no record; safe to back up)
    #   restorable     rc 0 (tracked and rollback can restore the original)
    #   duplicate      rc 3 (tracked, more than one record for the target)
    #   unrestorable   rc 3 (tracked but rollback cannot act: no usable
    #                       backup, or the recorded target fails the
    #                       canonical/protected/scope predicate)
    #   corrupt        rc 2 (manifest load failed, or was_existing not a bool)
    #   error          rc 2 (backup lookup failed, or python3 unavailable)
    # Cross-component first-wins ownership is preserved: records are grouped
    # by scope_key(target) equality with the queried target (normpath lex
    # with parent realpath resolved, skipping None keys), across ANY
    # component -- the same grouping rollback uses -- unlike
    # manifest_has_target which stays EXACT-match by design for its PAM
    # presence-semantics callers.
    # Root/sudo assumption: the supported invocation is the whole installer
    # process running as root via sudo, so this probe and the sudo rollback
    # python share one filesystem view of backup_base. A non-sudo probe run
    # by an unprivileged user may undercount candidates under unreadable
    # timestamp dirs; in that non-root edge undercounting can even flip
    # ambiguous -> restorable (a candidate the probe cannot see but sudo
    # rollback can). Root invocation is unaffected (same view).
    # The python argv is deliberately low (target + backup_base) like
    # manifest_has_target, below every writer-stub threshold in the suite.
    if ! manifest_load; then
        printf '%s\n' "corrupt"
        return 2
    fi
    if [ "$MANIFEST_CREATED" = "1" ] \
        && [ ! -e "$BACKUP_BASE_DIR/.meson-plan-journal.json" ] \
        && [ ! -L "$BACKUP_BASE_DIR/.meson-plan-journal.json" ]; then
        # No manifest and no pending journal: untracked, and no python3
        # dependency (mirrors manifest_has_target; covers DRY_RUN with no
        # manifest). A leftover journal falls through to python below so
        # an attempted entry still refuses rc3 instead of reading untracked.
        printf '%s\n' "untracked"
        return 1
    fi
    local allowed_prefixes
    allowed_prefixes="${CROS_ENABLEMENT_ALLOWED_PREFIXES:-/etc/ /usr/ /lib/ /lib64/ /opt/ /var/lib/fprint/}"
    local rc=0 state=""
    state="$(printf '%s' "$MANIFEST_JSON" | CROS_ENABLEMENT_ALLOWED_PREFIXES="$allowed_prefixes" python3 -c "$_BACKUP_RESOLVER_PY"'import fnmatch, json, os, stat, sys
backup_base = sys.argv[2]
target = sys.argv[1]
allowed_prefixes = tuple(os.environ.get(
    "CROS_ENABLEMENT_ALLOWED_PREFIXES",
    "/etc/ /usr/ /lib/ /lib64/ /opt/ /var/lib/fprint/").split())
data = json.load(sys.stdin)

# PROTECTED14 + boundary-aware prefix_match mirror the rollback scope
# predicate and the meson parser (keep the three copies in sync).
PROTECTED14 = {"/", "/etc", "/usr", "/var", "/bin", "/sbin", "/lib", "/lib64", "/home", "/root", "/usr/bin", "/usr/sbin", "/usr/lib", "/usr/lib64"}

def prefix_match(cand, patterns):
    for p in patterns:
        cp = os.path.realpath(p).rstrip("/") + "/"
        if cand == cp.rstrip("/") or cand.startswith(cp):
            return True
    for p in patterns:
        if "*" in p or "?" in p or "[" in p:
            if fnmatch.fnmatch(cand, p):
                return True
    return False

def in_scope_cand(cand):
    return prefix_match(cand, allowed_prefixes)

# Pending-journal gate: an ATTEMPTED or CLASSIFIED (uncommitted) journal
# entry for this target means a crashed/failed install may already have
# deployed over the staged original -- not safely trackable. Staged-state
# entries are ignored (install never attempted). A journal whose txn
# already landed in the manifest meson_txn is terminal spent and ignored
# (judge by the record). A corrupt journal fails closed as error/rc2.
journal_path = os.path.join(backup_base, ".meson-plan-journal.json")
if os.path.lexists(journal_path):
    try:
        # Type gate before open: our writer only ever creates a regular
        # file (lstat S_ISREG required; a symlink even to a regular file
        # is corrupt here), so a fifo/device/dir journal can never block.
        if not stat.S_ISREG(os.lstat(journal_path).st_mode):
            raise ValueError("journal is not a regular file")
        with open(journal_path, "r") as jf:
            journal = json.load(jf)
        if (not isinstance(journal, dict) or journal.get("version") != 2
                or journal.get("state") not in ("staged", "attempted", "classified")
                or not isinstance(journal.get("entries"), list)
                or (journal.get("txn") is not None
                    and not (isinstance(journal.get("txn"), str) and journal.get("txn")))):
            raise ValueError("journal shape invalid")
    except Exception:
        print("error")
        sys.exit(2)
    if journal["state"] in ("attempted", "classified"):
        # Terminal-pending-clear: manifest meson_txn already carries this
        # journal txn (batch landed, journal clear was lost) -- the
        # journal is spent; judge the target by its manifest record alone.
        _mtxn = data.get("meson_txn")
        _manifest_txn_id = _mtxn.get("id") if isinstance(_mtxn, dict) else None
        if not journal.get("txn") or _manifest_txn_id != journal.get("txn"):
            query_key = scope_key(target)
            if query_key is not None:
                for jentry in journal["entries"]:
                    if (isinstance(jentry, dict)
                            and scope_key(jentry.get("target")) == query_key):
                        print("unrestorable")
                        sys.exit(3)

query_key = scope_key(target)
matches = []
for r in data.get("records", []):
    if not isinstance(r, dict):
        continue
    k = scope_key(r.get("target"))
    if k is None or query_key is None:
        continue
    if k == query_key:
        matches.append(r)
if not matches:
    print("untracked")
    sys.exit(1)
if len(matches) > 1:
    print("duplicate")
    sys.exit(3)
rec = matches[0]
was_existing = rec.get("was_existing")
if not isinstance(was_existing, bool):
    print("corrupt")
    sys.exit(2)
# Rollback predicate on the RECORDED target, evaluated before the
# was_false shortcut: rollback refuses non-canonical, protected and
# out-of-scope records fail-closed (retained untouched), so the gate must
# not claim any of them restorable -- even was_false ones rollback would
# retain rather than delete through.
rec_target = rec["target"]
rec_lex = os.path.normpath(rec_target)
rec_cand = scope_key(rec_target)
if (rec_target != rec_lex or rec_target.startswith("//")
        or rec_lex in PROTECTED14 or rec_cand in PROTECTED14
        or rec_cand is None or not in_scope_cand(rec_cand)):
    print("unrestorable")
    sys.exit(3)
if was_existing is False:
    print("restorable")
    sys.exit(0)
outcome, _path, _count = resolve_record_backup(rec)
if outcome == "ok":
    print("restorable")
    sys.exit(0)
if outcome == "error":
    print("error")
    sys.exit(2)
print("unrestorable")
sys.exit(3)
' "$1" "$BACKUP_BASE_DIR" 2> /dev/null)" || rc=$?
    case "$rc" in
        0 | 1 | 2 | 3)
            if [ -n "$state" ]; then
                printf '%s\n' "$state"
                return "$rc"
            fi
            ;;
    esac
    # python3 missing/crashed, or an unexpected rc with no token: fail
    # closed as an error, never silently as untracked.
    printf '%s\n' "error"
    return 2
}

manifest_resolve_backup_path() {
    # $1=target $2=component ("" or "all" = any component); prints the exact
    # backup path rollback would use for this scoped record, or nothing:
    #   rc 0 = resolved (stdout is the non-empty backup path)
    #   rc 1 = no usable backup for this scoped record (untracked, duplicate
    #          records for the target in ANY component, no scoped record,
    #          was_existing=false meaning no backup is needed, or a scoped
    #          record failing the rollback scope predicate: non-canonical,
    #          protected, or out-of-scope target)
    #   rc 2 = corrupt manifest, was_existing not a bool, backup-lookup
    #          error, or python3 unavailable/crashed (fail closed; a
    #          MISSING manifest is rc 1 via the MANIFEST_CREATED shortcut
    #          below, reached before python3 is consulted at all)
    # Duplicate keying is precise, not a full copy of rollback grouping:
    # every record is grouped by scope_key(target) -- normpath lex with
    # the parent realpath resolved and the final component appended
    # verbatim (realpath(lex) when the basename is degenerate), falling
    # back to normpath(target) when scope_key is None -- and the group
    # for the queried target's scope_key refuses (rc 1) when it holds
    # more than one record in ANY component, so kernel-equal alias
    # spellings (e.g. parent-symlink twins) count as duplicates here
    # just as they group together under rollback's scope_cand keying.
    # A scoped record whose target is non-canonical (target !=
    # normpath(target), or a leading "//") also refuses rc 1: rollback
    # retains such records untouched, so the resolver must not hand out
    # a path for them.
    # Keyboard caller contract (_find_rollback_backup): prints the result
    # only on rc 0 and nothing otherwise, so any non-zero rc means "no
    # placeholder / no claim" and the caller still returns 0.
    # Root/sudo assumption (as manifest_target_state): the supported
    # invocation is the whole installer process running as root via sudo,
    # so this probe and the sudo rollback python share one filesystem view
    # of backup_base. A non-sudo probe may undercount candidates under
    # unreadable timestamp dirs; in that non-root edge undercounting can
    # flip an ambiguous legacy record (rc 1) to a resolved rc0 naming the
    # one visible candidate (mirroring manifest_target_state), so the
    # keyboard caller treats the result as best-effort placeholder
    # evidence only.
    # The python argv is deliberately low (target + backup_base +
    # component; sys.argv length 4), below every writer-stub threshold in
    # the suite, and the embedded python is Python <=3.11-safe (no
    # f-strings).
    local target="${1:-}" component="${2:-}"
    if ! manifest_load; then
        return 2
    fi
    if [ "$MANIFEST_CREATED" = "1" ]; then
        # No manifest exists yet: there is no record to resolve.
        return 1
    fi
    local allowed_prefixes
    allowed_prefixes="${CROS_ENABLEMENT_ALLOWED_PREFIXES:-/etc/ /usr/ /lib/ /lib64/ /opt/ /var/lib/fprint/}"
    local rc=0 out=""
    out="$(printf '%s' "$MANIFEST_JSON" | CROS_ENABLEMENT_ALLOWED_PREFIXES="$allowed_prefixes" python3 -c "$_BACKUP_RESOLVER_PY"'# R73_PROBE_RESOLVE_BACKUP (internal rc: 0=resolved, 10=no backup, 20=error)
import fnmatch, json, os, stat, sys
backup_base = sys.argv[2]
target = sys.argv[1]
component = sys.argv[3] if len(sys.argv) > 3 else ""
allowed_prefixes = tuple(os.environ.get(
    "CROS_ENABLEMENT_ALLOWED_PREFIXES",
    "/etc/ /usr/ /lib/ /lib64/ /opt/ /var/lib/fprint/").split())
data = json.load(sys.stdin)

# PROTECTED14 + boundary-aware prefix_match mirror the rollback scope
# predicate and the meson parser (keep the copies in sync).
PROTECTED14 = {"/", "/etc", "/usr", "/var", "/bin", "/sbin", "/lib", "/lib64", "/home", "/root", "/usr/bin", "/usr/sbin", "/usr/lib", "/usr/lib64"}

def prefix_match(cand, patterns):
    for p in patterns:
        cp = os.path.realpath(p).rstrip("/") + "/"
        if cand == cp.rstrip("/") or cand.startswith(cp):
            return True
    for p in patterns:
        if "*" in p or "?" in p or "[" in p:
            if fnmatch.fnmatch(cand, p):
                return True
    return False

def in_scope_cand(cand):
    return prefix_match(cand, allowed_prefixes)

# Pending-journal gate: an ATTEMPTED or CLASSIFIED (uncommitted) journal
# entry for this target means the install outcome is undecided/uncommitted
# (classified journals commit their recorded outcomes on recovery;
# attempted-without-outcome refuses until force-attested), so no backup
# path may be handed out
# yet. Staged-state entries are ignored, as is a terminal journal whose
# txn already landed in the manifest meson_txn. A corrupt journal fails
# closed rc2.
journal_path = os.path.join(backup_base, ".meson-plan-journal.json")
if os.path.lexists(journal_path):
    try:
        # Type gate before open: our writer only ever creates a regular
        # file (lstat S_ISREG required; a symlink even to a regular file
        # is corrupt here), so a fifo/device/dir journal can never block.
        if not stat.S_ISREG(os.lstat(journal_path).st_mode):
            raise ValueError("journal is not a regular file")
        with open(journal_path, "r") as jf:
            journal = json.load(jf)
        if (not isinstance(journal, dict) or journal.get("version") != 2
                or journal.get("state") not in ("staged", "attempted", "classified")
                or not isinstance(journal.get("entries"), list)
                or (journal.get("txn") is not None
                    and not (isinstance(journal.get("txn"), str) and journal.get("txn")))):
            raise ValueError("journal shape invalid")
    except Exception:
        sys.exit(20)
    if journal["state"] in ("attempted", "classified"):
        _mtxn = data.get("meson_txn")
        _manifest_txn_id = _mtxn.get("id") if isinstance(_mtxn, dict) else None
        if not journal.get("txn") or _manifest_txn_id != journal.get("txn"):
            query_key = scope_key(target)
            if query_key is not None:
                for jentry in journal["entries"]:
                    if (isinstance(jentry, dict)
                            and scope_key(jentry.get("target")) == query_key):
                        sys.exit(10)

def group_key(t):
    k = scope_key(t)
    if k is None:
        return os.path.normpath(t) if isinstance(t, str) else None
    return k

groups = {}
for rec in data.get("records", []):
    if not isinstance(rec, dict) or not isinstance(rec.get("target"), str):
        continue
    groups.setdefault(group_key(rec["target"]), []).append(rec)
all_matches = groups.get(group_key(target), [])
if len(all_matches) > 1:
    sys.exit(10)
scoped = [r for r in all_matches
          if component in ("", "all") or r.get("component") == component]
if not scoped:
    sys.exit(10)
was_existing = scoped[0].get("was_existing")
if not isinstance(was_existing, bool):
    sys.exit(20)
# Rollback predicate on the scoped record target, before the was_false
# shortcut (was_false exits 1 either way): rollback retains
# non-canonical, protected and out-of-scope records untouched, so the
# resolver must not hand out a backup path for them.
scoped_target = scoped[0].get("target")
if not isinstance(scoped_target, str):
    sys.exit(10)
scoped_lex = os.path.normpath(scoped_target)
scoped_cand = scope_key(scoped_target)
if (scoped_target != scoped_lex or scoped_target.startswith("//")
        or scoped_lex in PROTECTED14 or scoped_cand in PROTECTED14
        or scoped_cand is None or not in_scope_cand(scoped_cand)):
    sys.exit(10)
if was_existing is False:
    sys.exit(10)
outcome, path, _count = resolve_record_backup(scoped[0])
if outcome == "ok":
    print(path)
    sys.exit(0)
if outcome == "error":
    sys.exit(20)
sys.exit(10)
' "$target" "$BACKUP_BASE_DIR" "$component" 2> /dev/null)" || rc=$?
    case "$rc" in
        0)
            # A resolved path is only trustworthy with non-empty stdout.
            if [ -n "$out" ]; then
                printf '%s\n' "$out"
                return 0
            fi
            return 2
            ;;
        10)
            return 1
            ;;
        20)
            return 2
            ;;
        *)
            # R73-09: python3 missing/crashed (incl. traceback rc 1) or any
            # unexpected rc is corrupt/error (2), never "no backup" (1).
            return 2
            ;;
    esac
}

manifest_has_group() {
    # $1=group $2=user $3=component
    # 0 = a record already exists (first-wins: it must never be rolled back by
    #     a later failed attempt), 1 = no record, 2 = manifest corrupt/unreadable
    #     (fail closed; caller must not touch group membership).
    # Reuses the validator-backed manifest_load exactly like manifest_has_target
    # so a corrupt manifest can never be mistaken for "no record". The probe is
    # argc=5 (python3 -c SCRIPT group user component), below every writer stub
    # threshold used by the test suite.
    if ! manifest_load; then
        return 2
    fi
    if [ "$MANIFEST_CREATED" = "1" ]; then
        # No manifest file yet: there are no group records to find. Avoid
        # python3 here, mirroring manifest_has_target's no-python3 behaviour.
        return 1
    fi
    local rc=0
    # R73-09 sentinel (see manifest_has_target): 0=found, 10=absent, else corrupt.
    printf '%s' "$MANIFEST_JSON" | python3 -c '
# R73_PROBE_HAS_GROUP
import json, sys
try:
    group, user, comp = sys.argv[1:4]
    data = json.load(sys.stdin)
    if any(g.get("group") == group and g.get("user") == user and g.get("component") == comp
            for g in data.get("groups", [])):
        sys.exit(0)
    sys.exit(10)
except Exception:
    sys.exit(20)
' "$1" "$2" "$3" 2> /dev/null || rc=$?
    case "$rc" in
        0) return 0 ;;
        10) return 1 ;;
        *) return 2 ;;
    esac
}

_path_inside_backup_base() {
    # $1 = candidate path. rc 0 iff realpath(dirname($1) or "/") is
    # inside-or-equal realpath($BACKUP_BASE_DIR) (commonpath) AND
    # realpath($1) is not the backup base itself (a trailing-slash
    # spelling of the base would otherwise pass the parent check and
    # let a caller rm the whole base). realpath()
    # resolves ".." and symlinks in existing components and the missing
    # tail lexically, so a traversal spelling such as
    # "$BACKUP_BASE_DIR/<ts>/../../../etc/passwd" is judged by where it
    # would actually land. A python3 error exits 1; a missing python3
    # makes the shell return 127. Either way the result is nonzero:
    # fail closed, and callers log the refusal.
    python3 -c '
# R70_PHASE4_CONTAINMENT
import os, sys
path, base = sys.argv[1:3]
try:
    base_real = os.path.realpath(base)
    parent_real = os.path.realpath(os.path.dirname(path) or "/")
    inside = (os.path.commonpath([base_real, parent_real]) == base_real
              and os.path.realpath(path) != base_real)
except (OSError, ValueError):
    inside = False
sys.exit(0 if inside else 1)
' "$1" "$BACKUP_BASE_DIR" 2> /dev/null
}

# manifest_component_state <component> — shared uninstall ownership probe
# (#55). Prints nothing; the verdict is the return code:
#   0 = tracked: a valid manifest holds at least one entry for <component>
#       in records, services, groups, packages or actions (the last so a
#       manifest drained down to a retry marker alone still reads tracked)
#   1 = absent: a valid manifest (or NO manifest file at all) holds no entry
#       for <component> — the component was not installed by this project
#   2 = corrupt: the manifest exists but failed manifest_load() validation
# Reuses the validator-backed manifest_load() exactly like
# manifest_has_target()/manifest_has_group(), so a corrupt manifest can
# never be mistaken for "absent" and a bare unvalidated json.load() never
# decides ownership. Callers are expected to hold the manifest operation
# lock (run_manifest_operation) when they also mutate; this probe itself
# is read-only and lock-free. Capture with:
#   rc=0; manifest_component_state "$comp" || rc=$?
manifest_component_state() {
    local component="${1:-}"
    if [ -z "$component" ]; then
        log_error "manifest_component_state: empty component name"
        return 2
    fi
    if ! manifest_load; then
        return 2
    fi
    if [ "$MANIFEST_CREATED" = "1" ]; then
        # No manifest file yet: nothing was installed by this project.
        return 1
    fi
    local rc=0
    # R73-09 sentinel (see manifest_has_target): 0=tracked, 10=absent, else corrupt.
    printf '%s' "$MANIFEST_JSON" | python3 -c '
# R73_PROBE_COMPONENT_STATE
import json, sys
try:
    data = json.load(sys.stdin)
    comp = sys.argv[1]
    for key in ("records", "services", "groups", "packages", "actions"):
        for entry in data.get(key, []) or []:
            if isinstance(entry, dict) and entry.get("component") == comp:
                sys.exit(0)
    sys.exit(10)
except Exception:
    sys.exit(20)
' "$component" 2> /dev/null || rc=$?
    case "$rc" in
        0) return 0 ;;
        10) return 1 ;;
        *) return 2 ;;
    esac
}

_remove_created_backup_orphan() {
    # $1 = backup path created by THIS call, $2 = target (for the log).
    # Only ever removes paths contained in our own backup base (realpath
    # containment, not a lexical prefix); a no-op otherwise.
    local created_backup="$1" target="$2"
    # Defense in depth: never invoke python containment or sudo rm in a
    # dry run (unreachable today: dry-run callers pass an empty path).
    [ "${DRY_RUN:-0}" = "1" ] && return 0
    [ -n "$created_backup" ] || return 0
    if _path_inside_backup_base "$created_backup"; then
        if sudo rm -rf -- "$created_backup"; then
            log_warn "Removed orphaned backup $created_backup for $target"
        else
            log_warn "Could not remove orphaned backup $created_backup for $target"
        fi
    else
        log_warn "Not removing backup $created_backup for $target: path is outside the backup base"
    fi
    return 0
}

_backup_file_manifest_aware_body() {
    # Gate -> backup -> record as ONE transaction. Called with the manifest
    # lock already held (or in DRY_RUN, where every helper is a no-op logger).
    # $3 = optional added_by_project flag threaded to manifest_add_entry
    # (default "" omits it; the fingerprint seed Phase-1 intent omits it
    # deliberately since Stage 4 — Phase-2 completion upgrades the flag
    # via manifest_mark_record_added instead).
    local target="$1" component="$2" added_flag="${3:-}"
    # Reuse gate (R70-02): a tracked target is only "keep the original"
    # when its existing record is still restorable (was_existing=false, or
    # a usable bound/legacy backup exists). A tracked-but-unrestorable
    # record (bound backup gone/invalid, legacy backup missing or
    # ambiguous, duplicate records) or a lookup error refuses BEFORE
    # backup_file, so a fresh backup of the already-customized target can
    # never be mislabelled as the original. DRY_RUN still runs this probe:
    # it is read-only, and the MANIFEST_CREATED shortcut covers the
    # no-manifest case without python3.
    local probe_rc=0 probe_state=""
    probe_state="$(manifest_target_state "$target")" || probe_rc=$?
    case "$probe_rc" in
        0)
            log_info "Reinstall: keeping original backup for $target"
            return 0
            ;;
        1) ;; # untracked target: safe to back up
        2)
            # Fail closed BEFORE backup_file: a corrupt manifest must not be
            # treated as "untracked" and then have a fresh V1 backup written
            # over it (the new backup would be mislabelled as the ORIGINAL).
            # A backup-lookup error (token "error") is a distinct refusal:
            # the record may be fine but its restorability cannot be
            # verified, so the customized target must not be re-labelled.
            if [ "$probe_state" = "error" ]; then
                log_error "Backup lookup failed for $target; refusing to back up $target over an unverifiable record; its backup is NOT claimed in the manifest; refusing to continue"
            else
                log_error "Manifest at $MANIFEST_FILE is corrupt/invalid; refusing to back up $target"
            fi
            return 1
            ;;
        3)
            log_error "existing record for $target is not restorable (${probe_state:-unrestorable}); refusing to back up $target over an unrestorable record; its backup is NOT claimed in the manifest; refusing to continue"
            return 1
            ;;
        *)
            log_error "Manifest at $MANIFEST_FILE is corrupt/invalid; refusing to back up $target"
            return 1
            ;;
    esac
    local existed=0
    BACKUP_FILE_LAST_PATH=""
    if ! backup_file "$target"; then
        log_error "Backup of $target failed; NOT recording a manifest entry (rollback coverage must never be claimed without a real backup)"
        return 1
    fi
    # Bind the exact file backup_file() just created (#58). Empty when the
    # target did not exist (nothing to restore; rollback only deletes).
    local created_backup="$BACKUP_FILE_LAST_PATH"
    # Derive was_existing from the OUTCOME, not a pre-backup snapshot (A3):
    # a target created concurrently during backup_file() was captured by
    # that backup, so created non-empty means it existed; a target that
    # lexists afterwards with no captured backup was NOT captured, so
    # recording was_existing=false would delete a user's file on rollback.
    # DRY_RUN derives existed from lexists for log fidelity only (its
    # manifest_add_entry is a no-op logger) and never raises bind_error.
    # Fail closed before recording (#58 review): a non-absolute target must
    # never reach manifest_add_entry (which now refuses it with rc 1), and
    # an existing target whose backup produced
    # no absolute path must never be recorded unbound (rollback would have
    # no backup to restore). DRY_RUN is exempt: it creates no file and
    # every helper is a no-op logger there. (A NUL in either path cannot
    # be represented in a bash variable; the manifest writer's python
    # abspath/NUL check remains the authoritative guard for stored paths.)
    local bind_error=""
    if [ "${DRY_RUN:-0}" = "1" ]; then
        if [ -e "$target" ] || [ -L "$target" ]; then
            existed=1
        fi
    elif [ -n "$created_backup" ]; then
        existed=1
        if [[ "$created_backup" != /* ]]; then
            bind_error="backup_file succeeded for an existing target but produced no absolute backup path"
        fi
    elif [ -e "$target" ] || [ -L "$target" ]; then
        bind_error="backup_file succeeded for an existing target but produced no absolute backup path"
    else
        existed=0
    fi
    if [ -z "$target" ] || [[ "$target" != /* ]]; then
        bind_error="target is not an absolute path"
    fi
    if [ "${DRY_RUN:-0}" != "1" ] && [ -n "$bind_error" ]; then
        _remove_created_backup_orphan "$created_backup" "$target"
        log_error "Refusing to record $target in the manifest: $bind_error; its backup is NOT claimed in the manifest; refusing to continue"
        return 1
    fi
    if ! manifest_add_entry "$target" "$component" "$existed" "$created_backup" "$added_flag"; then
        # Orphan hygiene: this call created that backup file, so remove it
        # rather than leave an unclaimed file a later lifecycle could
        # mistake for the original. The first-wins gate above returns
        # before backup_file(), so a pre-existing backup is never deleted.
        _remove_created_backup_orphan "$created_backup" "$target"
        log_error "Manifest write failed for $target: its backup is NOT claimed in the manifest; refusing to continue"
        return 1
    fi
    return 0
}

backup_file_manifest_aware() {
    # $1=target $2=component [$3=added_by_project flag, default "" = omit]
    # On re-install of an already-tracked target, keep the ORIGINAL backup
    # (first backup) instead of overwriting it with our custom version, so
    # rollback can always restore the pre-customization file.
    #
    # The first-wins GATE and the record WRITE must be one transaction: holding
    # the lock across both means a concurrent installer cannot slip a record in
    # between "is this tracked?" and "append my record" (review #9 finding #1).
    local target="$1" component="$2" added_flag="${3:-}"
    if [ "${DRY_RUN:-0}" = "1" ]; then
        # No lock in dry-run: no lock file / sudo side effects. The body's
        # helpers each log their own dry-run message and return 0.
        _backup_file_manifest_aware_body "$target" "$component" "$added_flag" || return $?
        return 0
    fi
    manifest_lock || return 1
    local rc=0
    _backup_file_manifest_aware_body "$target" "$component" "$added_flag" || rc=$?
    manifest_unlock
    return "$rc"
}

_meson_plan_journal_path() {
    printf '%s\n' "$BACKUP_BASE_DIR/.meson-plan-journal.json"
}

_meson_plan_journal_info() {
    # $1 = journal path. Prints "<state>\t<component>"; rc1 on any parse
    # or shape failure (callers fail closed and retain the journal).
    python3 -c '
# R70_R2_JOURNAL_INFO
import json, os, stat, sys
try:
    if not stat.S_ISREG(os.lstat(sys.argv[1]).st_mode):
        raise ValueError("journal is not a regular file")
    with open(sys.argv[1], "r") as f:
        data = json.load(f)
except Exception as e:
    print("meson journal parse error: %s" % e, file=sys.stderr)
    sys.exit(1)
if (not isinstance(data, dict) or data.get("version") != 2
        or data.get("state") not in ("staged", "attempted", "classified")
        or not isinstance(data.get("entries"), list)
        or not isinstance(data.get("component"), str)
        or (data.get("txn") is not None
            and not (isinstance(data.get("txn"), str) and data.get("txn")))):
    print("meson journal shape invalid", file=sys.stderr)
    sys.exit(1)
print("%s\t%s" % (data["state"], data["component"]))
' "$1"
}

_meson_plan_journal_backups() {
    # $1 = journal path. Prints each entry backup path, one per line;
    # rc1 on any parse/shape failure (same validation as journal_info).
    python3 -c '
# R70_R2_JOURNAL_BACKUPS
import json, os, stat, sys
try:
    if not stat.S_ISREG(os.lstat(sys.argv[1]).st_mode):
        raise ValueError("journal is not a regular file")
    with open(sys.argv[1], "r") as f:
        data = json.load(f)
except Exception as e:
    print("meson journal parse error: %s" % e, file=sys.stderr)
    sys.exit(1)
if (not isinstance(data, dict) or data.get("version") != 2
        or data.get("state") not in ("staged", "attempted", "classified")
        or not isinstance(data.get("entries"), list)
        or (data.get("txn") is not None
            and not (isinstance(data.get("txn"), str) and data.get("txn")))):
    print("meson journal shape invalid", file=sys.stderr)
    sys.exit(1)
for entry in data["entries"]:
    if isinstance(entry, dict) and entry.get("backup"):
        print(entry["backup"])
' "$1"
}

_meson_plan_clear_journal() {
    # Removes the journal file and fsyncs its directory chain, returning
    # NONZERO on any rm/fsync failure (never swallowed). Callers must
    # distinguish:
    #  - SAFE-RETRYABLE terminal cleanup: the durable manifest batch already
    #    landed, so a leftover journal is replayed terminally later; only this
    #    case may still report success with a journal left behind;
    #  - a not-yet-durable transition: never treat the journal as cleared, and
    #    never proceed to install/destructive GC.
    # An rm that succeeded but whose directory fsync failed is reported as
    # failure too: the unlink may not survive a crash, so a later recovery may
    # legitimately see the journal again. Never deletes backups.
    # Dry-run guard: a dry abort/commit preview deletes nothing (the
    # orphan helper is likewise dry-guarded), so a staged journal from a
    # real run survives any dry-run invocation untouched.
    [ "${DRY_RUN:-0}" = "1" ] && return 0
    local journal_path=""
    journal_path="$(_meson_plan_journal_path)"
    if [ -e "$journal_path" ] || [ -L "$journal_path" ]; then
        if ! rm -f -- "$journal_path"; then
            log_warn "Could not remove meson plan journal $journal_path; journal retained for a later retry"
            return 1
        fi
        local journal_dir="" fsync_rc=0
        journal_dir="$(dirname "$journal_path")"
        python3 -c "$_MESON_TXN_DURABILITY_PY"'
import sys
fsync_dir_chain(sys.argv[1])
' "$journal_dir" || fsync_rc=$?
        if [ "$fsync_rc" -ne 0 ]; then
            log_warn "Removed meson plan journal $journal_path but could not fsync its directory $journal_dir; the unlink is not durable and may reappear after a crash"
            return 1
        fi
    fi
    return 0
}

_meson_plan_journal_write() {
    # $1 = stage file, $2 = component, $3 = optional origins file
    # (parser-recorded origin -> {"target", "kind"} dict; omitted/empty
    # synthesizes identity copy-kind origins for direct callers). Writes
    # the staged-state journal
    # through the STRICT transactional writer (same-dir mkstemp 0600 + file
    # fsync + replace + ancestor-directory fsync). Any file/dir fsync error
    # propagates rc1; if the rename became visible before the directory fsync
    # failed, the journal is durability-unknown and is deliberately left in
    # place (never unlinked), so the caller aborts the install and recovery
    # re-confirms it later. Entries carry the per-dest pre-install snapshot
    # computed at append time; a missing pre is snapshotted now (snapshot()
    # copies are mirrored in append/journal-write/classify-record; keep in
    # sync). Entry coherence (R72-17B; mirrored in append + validate-staged):
    # pre.exists must be the exact bool was_existing, false entries carry no
    # backup and the exact absent snapshot, true entries carry an absolute
    # backup and a file/link pre type. No backup-identity check here
    # (preseeded entries may carry dummy backup paths); violations rc1 before
    # anything is published.
    local journal_path=""
    journal_path="$(_meson_plan_journal_path)"
    python3 -c "$_MESON_TXN_DURABILITY_PY"'
# R70_R2_JOURNAL_WRITE
import hashlib, json, os, stat, sys, tempfile
stage_path, journal_path, comp = sys.argv[1:4]
origins_path = sys.argv[4] if len(sys.argv) > 4 else ""

# snapshot() mirror (keep copies in sync): dir snapshots capture entry
# names/types only (mode/owner not captured); file content is covered
# by sha256, so only a rewrite preserving ino+mtime_ns AND content,
# dir-content edits, and mode/owner-only changes escape
# -- production-unreachable-ish
# (the parser rejects dir dests and do_copyfile replaces the inode).
def snapshot(path):
    if not os.path.lexists(path):
        return {"exists": False}
    st = os.lstat(path)
    base = {"exists": True, "ino": st.st_ino, "dev": st.st_dev,
            "mtime_ns": st.st_mtime_ns}
    if stat.S_ISLNK(st.st_mode):
        base["type"] = "link"
        base["link"] = os.readlink(path)
        return base
    if stat.S_ISREG(st.st_mode):
        # O_NONBLOCK + fstat-verify: a path swapped to a FIFO (or other
        # special file) between lstat and open must never block the
        # snapshot; a type mismatch classifies as "other" (changed).
        try:
            fd = os.open(path, os.O_RDONLY | os.O_NONBLOCK)
        except OSError:
            base["type"] = "other"
            base["mode"] = oct(st.st_mode)
            return base
        try:
            fst = os.fstat(fd)
            if not stat.S_ISREG(fst.st_mode):
                base["type"] = "other"
                base["mode"] = oct(fst.st_mode)
                return base
            h = hashlib.sha256()
            while True:
                chunk = os.read(fd, 65536)
                if not chunk:
                    break
                h.update(chunk)
        except OSError:
            base["type"] = "other"
            base["mode"] = oct(st.st_mode)
            return base
        finally:
            os.close(fd)
        base["type"] = "file"
        base["sha256"] = h.hexdigest()
        base["size"] = st.st_size
        return base
    if stat.S_ISDIR(st.st_mode):
        names = []
        for name in sorted(os.listdir(path)):
            try:
                st2 = os.lstat(os.path.join(path, name))
            except OSError:
                names.append({"name": name, "type": "other"})
                continue
            if stat.S_ISLNK(st2.st_mode):
                kind = "link"
            elif stat.S_ISREG(st2.st_mode):
                kind = "file"
            elif stat.S_ISDIR(st2.st_mode):
                kind = "dir"
            else:
                kind = "other"
            names.append({"name": name, "type": kind})
        base["type"] = "dir"
        base["names"] = names
        return base
    base["type"] = "other"
    base["mode"] = oct(st.st_mode)
    return base

try:
    with open(stage_path, "r") as f:
        staged = json.load(f)
except Exception as e:
    print("meson journal write: cannot parse stage %s: %s" % (stage_path, e), file=sys.stderr)
    sys.exit(1)
if not isinstance(staged, list):
    print("meson journal write: stage %s is not a list" % stage_path, file=sys.stderr)
    sys.exit(1)
entries = []
for entry in staged:
    if not isinstance(entry, dict):
        print("meson journal write: stage entry is not an object: %r" % (entry,), file=sys.stderr)
        sys.exit(1)
    target = entry.get("target")
    was_existing = entry.get("was_existing")
    if not isinstance(target, str) or not target or not isinstance(was_existing, bool):
        print("meson journal write: stage entry malformed: %r" % (entry,), file=sys.stderr)
        sys.exit(1)
    pre = entry.get("pre")
    if not isinstance(pre, dict):
        pre = snapshot(target)
    assembled = {
        "target": target,
        "was_existing": was_existing,
        "backup": entry.get("backup"),
        "pre": pre,
        "outcome": None,
    }
    # R72-17B entry coherence (mirror: stage-append + validate-staged).
    if (not isinstance(pre, dict)
            or type(pre.get("exists")) is not bool
            or pre["exists"] is not was_existing):
        print("meson journal write: incoherent stage entry for %s: %r" % (target, assembled), file=sys.stderr)
        sys.exit(1)
    if was_existing:
        if (not isinstance(assembled["backup"], str) or not assembled["backup"]
                or not os.path.isabs(assembled["backup"])
                or pre.get("type") not in ("file", "link")):
            print("meson journal write: incoherent stage entry for %s: %r" % (target, assembled), file=sys.stderr)
            sys.exit(1)
    elif assembled["backup"] is not None or pre != {"exists": False}:
        print("meson journal write: incoherent stage entry for %s: %r" % (target, assembled), file=sys.stderr)
        sys.exit(1)
    entries.append(assembled)
# R72-17A origin alias binding + R72-18 entry kind: embed the
# parser-recorded origin -> {"target", "kind"} dict when an origins file
# is provided (corrupt provided -> rc1, nothing published, NO identity
# synthesis); only an omitted/empty $3 synthesizes identity origins for
# direct callers (entries already assembled above, incl. the R72-17B
# coherence check; synthesized kind is always "copy").
if origins_path:
    try:
        with open(origins_path, "r") as f:
            origins = json.load(f)
    except Exception as e:
        print("meson journal write: cannot parse origins %s: %s" % (origins_path, e), file=sys.stderr)
        sys.exit(1)
    if (not isinstance(origins, dict) or not origins
            or any(not isinstance(k, str) or not k or not os.path.isabs(k)
                   or not isinstance(v, dict) or set(v) != {"target", "kind"}
                   or not isinstance(v.get("target"), str) or not v.get("target")
                   or not os.path.isabs(v.get("target"))
                   or v.get("kind") not in ("copy", "symlink")
                   for k, v in origins.items())):
        print("meson journal write: origins %s is not a non-empty dict of absolute origins mapped to {target, kind} objects: %r" % (origins_path, origins), file=sys.stderr)
        sys.exit(1)
else:
    origins = {entry["target"]: {"target": entry["target"], "kind": "copy"} for entry in entries}
data = {"version": 2, "txn": None, "component": comp, "state": "staged", "entries": entries, "origins": origins}
strict_write_json(journal_path, data, 0o600, ".meson-plan-journal.", newline=True)
' "$1" "$journal_path" "$2" "${3:-}"
}

_meson_plan_stage_append() {
    # $1 = stage file, $2 = target, $3 = was_existing (0/1), $4 = backup or ""
    # Appends one staged record to the JSON stage file (load-or-empty), so
    # targets containing spaces survive staging intact.
    # R72-17B entry coherence (mirrored in journal-write + validate-staged):
    # the pre snapshot is hoisted and checked against was_existing/backup
    # BEFORE any stage write; incoherence exits 2 and leaves the stage file
    # untouched (the staging caller aborts on any nonzero append rc).
    # require_backup is derived here (wrapper signature stays 4 args): a
    # real staging run must carry a backup whose content identity matches
    # the pre snapshot; a dry run stages no backup, so it is not required.
    local require_backup=0
    [ "${DRY_RUN:-0}" = "1" ] || require_backup=1
    python3 -c '
# R70_PHASE2_STAGE_APPEND
import hashlib, json, os, stat, sys, tempfile
path, target, was_existing, backup, require_backup = sys.argv[1:6]

def snapshot(path):
    # Mirror of the other snapshot() copies (append/journal-write/classify-record;
    # keep in sync). Equality is
    # dict equality INCLUDING ino/mtime_ns: an identical-content rewrite
    # differs by mtime/ino and classifies as changed -> committed, which
    # is safe (was_true restores identical bytes; was_false existence
    # dominates). An external mtime-only touch likewise reads as changed
    # (conservative coverage). Caveats: dir snapshots capture entry
    # names/types only (mode/owner not captured); file content is
    # covered by sha256, so only a rewrite preserving ino+mtime_ns AND
    # content, dir-content edits, and mode/owner-only changes escape
    # -- production-unreachable-ish
    # (the parser rejects dir dests and do_copyfile replaces the inode).
    if not os.path.lexists(path):
        return {"exists": False}
    st = os.lstat(path)
    base = {"exists": True, "ino": st.st_ino, "dev": st.st_dev,
            "mtime_ns": st.st_mtime_ns}
    if stat.S_ISLNK(st.st_mode):
        base["type"] = "link"
        base["link"] = os.readlink(path)
        return base
    if stat.S_ISREG(st.st_mode):
        # O_NONBLOCK + fstat-verify: a path swapped to a FIFO (or other
        # special file) between lstat and open must never block the
        # snapshot; a type mismatch classifies as "other" (changed).
        try:
            fd = os.open(path, os.O_RDONLY | os.O_NONBLOCK)
        except OSError:
            base["type"] = "other"
            base["mode"] = oct(st.st_mode)
            return base
        try:
            fst = os.fstat(fd)
            if not stat.S_ISREG(fst.st_mode):
                base["type"] = "other"
                base["mode"] = oct(fst.st_mode)
                return base
            h = hashlib.sha256()
            while True:
                chunk = os.read(fd, 65536)
                if not chunk:
                    break
                h.update(chunk)
        except OSError:
            base["type"] = "other"
            base["mode"] = oct(st.st_mode)
            return base
        finally:
            os.close(fd)
        base["type"] = "file"
        base["sha256"] = h.hexdigest()
        base["size"] = st.st_size
        return base
    if stat.S_ISDIR(st.st_mode):
        names = []
        for name in sorted(os.listdir(path)):
            try:
                st2 = os.lstat(os.path.join(path, name))
            except OSError:
                names.append({"name": name, "type": "other"})
                continue
            if stat.S_ISLNK(st2.st_mode):
                kind = "link"
            elif stat.S_ISREG(st2.st_mode):
                kind = "file"
            elif stat.S_ISDIR(st2.st_mode):
                kind = "dir"
            else:
                kind = "other"
            names.append({"name": name, "type": kind})
        base["type"] = "dir"
        base["names"] = names
        return base
    base["type"] = "other"
    base["mode"] = oct(st.st_mode)
    return base

# R72-17B entry coherence (mirror: journal-write + validate-staged).
# Hoisted before any stage write: was_existing domain, the fresh pre
# snapshot exists must be the exact bool flag, false entries carry no
# backup, true entries are file/link with (unless dry-run) an absolute
# backup whose content identity matches the pre snapshot.
if was_existing not in ("0", "1"):
    print("meson stage append: was_existing domain invalid for %s: %r" % (target, was_existing), file=sys.stderr)
    sys.exit(2)
flag = was_existing == "1"
pre = snapshot(target)
if type(pre.get("exists")) is not bool or pre["exists"] is not flag:
    print("meson stage append: incoherent pre snapshot for %s: %r" % (target, pre), file=sys.stderr)
    sys.exit(2)
if not flag:
    if backup:
        print("meson stage append: absent target %s carries a backup: %r" % (target, backup), file=sys.stderr)
        sys.exit(2)
else:
    if pre.get("type") not in ("file", "link"):
        print("meson stage append: present target %s has incoherent pre type: %r" % (target, pre), file=sys.stderr)
        sys.exit(2)
    if require_backup == "1":
        if not backup or not os.path.isabs(backup):
            print("meson stage append: present target %s lacks an absolute backup: %r" % (target, backup), file=sys.stderr)
            sys.exit(2)
        try:
            backup_snap = snapshot(backup)
        except OSError as e:
            print("meson stage append: staged backup unreadable for %s: %s" % (target, e), file=sys.stderr)
            sys.exit(2)
        for field in ("type", "sha256", "link", "size"):
            if backup_snap.get(field) != pre.get(field):
                print("meson stage append: staged backup content differs for %s: %s" % (target, backup), file=sys.stderr)
                sys.exit(2)

data = []
if os.path.exists(path) and os.path.getsize(path) > 0:
    with open(path, "r") as f:
        data = json.load(f)
if not isinstance(data, list):
    sys.exit(1)
data.append({
    "target": target,
    "was_existing": flag,
    "backup": backup if backup else None,
    "pre": pre,
})
# Atomic same-directory replace (mirror of _MANIFEST_ATOMIC_WRITE_PY): a
# crash mid-append can never leave a torn stage file for the commit/abort
# readers to misparse.
d = os.path.dirname(os.path.abspath(path))
fd, tmp = tempfile.mkstemp(prefix=".meson-stage.", suffix=".tmp", dir=d)
try:
    with os.fdopen(fd, "w") as f:
        json.dump(data, f, indent=2)
        f.write("\n")
        f.flush()
        os.fsync(f.fileno())
    os.replace(tmp, path)
    try:
        dfd = os.open(d, os.O_RDONLY)
        try:
            os.fsync(dfd)
        finally:
            os.close(dfd)
    except OSError:
        pass
except BaseException:
    try:
        os.unlink(tmp)
    except OSError:
        pass
    raise
' "$1" "$2" "$3" "$4" "$require_backup"
}

_meson_plan_print_staged_backups() {
    # $1 = stage file; prints each staged backup path, one per line. A
    # corrupt/non-list stage file is a hard parse error here (nonzero rc
    # from the reader, warned about below): silently treating it as empty
    # would strand staged backups with no diagnostic. Callers still rc 0.
    [ -n "${1:-}" ] || return 0
    [ -f "$1" ] || return 0
    local list_rc=0
    local staged_list=""
    staged_list="$(python3 -c '
# R70_PHASE2_STAGE_LIST
import json, sys
try:
    with open(sys.argv[1], "r") as f:
        data = json.load(f)
except Exception as e:
    print("meson stage parse error: %s" % e, file=sys.stderr)
    sys.exit(1)
if not isinstance(data, list):
    print("meson stage is not a list", file=sys.stderr)
    sys.exit(1)
for rec in data:
    if isinstance(rec, dict) and rec.get("backup"):
        print(rec["backup"])
' "$1" 2> /dev/null)" || list_rc=$?
    if [ "$list_rc" -ne 0 ]; then
        log_warn "Could not parse staged meson plan file $1; staged backups may remain on disk"
        return 0
    fi
    printf '%s' "$staged_list"
    [ -z "$staged_list" ] || printf '\n'
}

_meson_plan_delete_staged_backups() {
    # Deletes every backup staged so far (orphan-guarded, one exact path each).
    local stage_backup=""
    local staged_backups=""
    [ -n "${_MESON_PLAN_STAGE_FILE:-}" ] || return 0
    staged_backups="$(_meson_plan_print_staged_backups "$_MESON_PLAN_STAGE_FILE")"
    [ -n "$staged_backups" ] || return 0
    printf '%s\n' "$staged_backups" | while IFS= read -r stage_backup || [ -n "$stage_backup" ]; do
        [ -n "$stage_backup" ] || continue
        _remove_created_backup_orphan "$stage_backup" "${_MESON_PLAN_STAGE_COMPONENT:-meson}"
    done
    return 0
}

_meson_plan_clear_stage() {
    # Removes the stage file (never the staged backups) and clears globals.
    # The rm is rc-guarded so a bare abort under set -e always survives.
    if [ -n "${_MESON_PLAN_STAGE_FILE:-}" ]; then
        rm -f -- "${_MESON_PLAN_STAGE_FILE}" \
            || log_warn "Could not remove staged meson plan file ${_MESON_PLAN_STAGE_FILE}"
    fi
    _MESON_PLAN_STAGE_FILE=""
    _MESON_PLAN_STAGE_COMPONENT=""
    return 0
}

backup_meson_install_plan() {
    # $1 = build dir, $2 = component
    # meson writes the full install plan (absolute destinations incl. soname
    # symlinks, .pc, .gir, .typelib, headers) into build/meson-info/
    # intro-installed.json. Back up every destination that ninja install will
    # write, so uninstall can restore or remove all of them.
    #
    # Journal lifecycle (Phase 2 contract, Phase 3 recovery): this function
    # validates the plan, STAGES backups with ZERO manifest writes, and on
    # success writes the on-disk journal ($BACKUP_BASE_DIR/.meson-plan-
    # journal.json, state=staged, per-entry pre-install snapshots).
    # The caller MUST validate_staged immediately before mark_attempted.
    # The caller MUST then mark_attempted before installing, run
    # classify_record immediately after the install attempt (any rc --
    # it persists per-dest deployed/undeployed outcomes + txn BEFORE
    # commit), then plain-commit after success or classify-commit after
    # failure (both consume the recorded outcomes; undeployed entries
    # skip and their backups are deleted). Abort is only for a
    # never-attempted stage. On any staging failure this function
    # aborts itself and returns 1. Crash windows by kill point: during
    # the staging loop before the journal write -> staged backups
    # orphaned (incl. a possible partial cp), destinations untouched,
    # no journal (a safe leak; any later legacy ambiguity fails
    # closed); during the journal's initial atomic write -> nothing or
    # the complete staged journal; during the mark write -> a complete
    # staged or attempted journal (install never ran; staged drops,
    # attempted refuses until force-attested); during ninja or
    # classify-record -> attempted retained (refuse/force) or
    # classified-complete; during ensure_txn -> txn-less or
    # txn-persisted journal, retry-safe either way (batch never ran);
    # during the commit batch -> landed (meson_txn terminal replay:
    # GC only, no reclassification) or retained; during post-batch
    # gc/journal-clear -> terminal replay finishes idempotently.
    # Durability contract: the journal writers (publish/mark/classify/
    # ensure-txn) and the manifest batch are STRICT -- every file fsync and
    # every ancestor-directory fsync succeeds before the transition counts,
    # and newly created backup/manifest directory entries are confirmed in
    # their parents. A rename that becomes visible but whose post-rename
    # directory fsync fails is durability-unknown: the caller must NOT start
    # (or continue to) the privileged install, must NOT GC, and must NOT clear
    # the journal; journal+backups are retained for recovery. Terminal replay
    # re-confirms the manifest file+dir barrier before clearing/GC. Journal
    # clear failures are surfaced: only safe-retryable TERMINAL cleanup (a
    # durable landed batch already in meson_txn) may leave a journal behind
    # and still report success; every not-yet-durable transition is never
    # treated as cleared. Only a filesystem lying about fsync defeats these.
    # Snapshot TOCTOU: each dest's pre snapshot is taken at
    # append time, immediately after its backup copy in the same staging
    # loop; an external writer mutating a dest between its backup and its
    # snapshot would snapshot the mutated state while the backup holds the
    # earlier bytes -- standalone callers holding the operation lock across
    # stage -> mark -> install -> commit close this window, callers that
    # violate the lock contract accept it. Lock contract (N5): the
    # staging loop itself takes no lock (stage-entry recovery above
    # does, nested-safe);
    # a standalone caller MUST hold run_manifest_operation/manifest_lock
    # across stage -> mark -> install -> commit (unlocked staging is
    # visible to a concurrent legacy rollback), and the commit takes
    # manifest_lock (nested-safe) for its own write.
    #
    # Fail closed (#57): a missing/empty/malformed/wrong-shaped plan, a
    # failed introspect, any non-string/non-canonical/non-absolute/
    # protected/directory/special-file/out-of-allowlist destination, or any backup
    # failure returns 1 BEFORE the caller runs a privileged install. The
    # only destinations not backed up are the intentional installed-tests
    # skips, already-tracked restorable destinations (tracked-skip), and
    # candidate duplicates -- all counted and logged. Every return code is checked
    # explicitly (temporary-file cleanup and best-effort logging excepted):
    # callers may invoke this in an `if !` context, where bash suppresses
    # errexit inside the function.
    local builddir="$1" component="$2"
    local plan="$builddir/meson-info/intro-installed.json"
    # Crash recovery first: a leftover journal from a dead process is
    # dropped (staged), classify-committed from its recorded outcomes
    # (classified), or refused retained (attempted without outcome)
    # before this plan stages anything. Recovery failure refuses the
    # stage. Recover is lock-acquiring/nested-safe (R70-08): it
    # re-reads the journal state under manifest_lock (depth++ when the
    # caller holds the operation lock this contract requires); it is
    # called unconditionally here (absent journal is an rc0 no-op).
    if [ "${DRY_RUN:-0}" != "1" ]; then
        local stage_recover_rc=0
        _meson_plan_journal_recover || stage_recover_rc=$?
        if [ "$stage_recover_rc" -ne 0 ]; then
            log_error "Pending meson plan journal recovery failed; refusing to stage $component"
            return 1
        fi
    fi
    # Re-stage guard: a prior unfinished stage is abandoned (its staged
    # backups deleted) before a new plan stages anything.
    if [ -n "${_MESON_PLAN_STAGE_FILE:-}" ]; then
        backup_meson_install_plan_abort
    fi
    # A symlinked plan path is never followed: the introspect write below
    # (and the parser's read) must not be redirected through a preplanted
    # link to a victim file.
    if [ -L "$plan" ]; then
        log_error "Meson install plan at $plan is a symlink; refusing to install $component without a validated install plan"
        return 1
    fi
    if [ ! -f "$plan" ]; then
        if ! command -v meson > /dev/null 2>&1; then
            log_error "No install plan for $builddir and meson is unavailable; refusing to install $component without rollback coverage"
            return 1
        fi
        local introspect_tmp=""
        introspect_tmp="$(mktemp)" || {
            log_error "Could not create a temporary file for meson introspect output; refusing to install $component"
            return 1
        }
        local introspect_err=""
        introspect_err="$(mktemp)" || {
            rm -f -- "$introspect_tmp"
            log_error "Could not create a temporary file for meson introspect errors; refusing to install $component"
            return 1
        }
        local intro_rc=0
        meson introspect --installed "$builddir" > "$introspect_tmp" 2> "$introspect_err" || intro_rc=$?
        if [ "$intro_rc" -ne 0 ]; then
            local intro_err_head=""
            intro_err_head="$(head -c 300 -- "$introspect_err" 2> /dev/null || true)"
            rm -f -- "$introspect_tmp" "$introspect_err"
            log_error "meson introspect failed for $builddir (rc=$intro_rc): $intro_err_head; refusing to install $component without a validated install plan"
            return 1
        fi
        if ! mkdir -p "$(dirname "$plan")"; then
            rm -f -- "$introspect_tmp" "$introspect_err"
            log_error "Could not store the meson install plan at $plan; refusing to install $component"
            return 1
        fi
        # Same-directory temp + rename: the plan path is published
        # atomically and never written through (cat > would follow a
        # swapped-in symlink; the -L check above covers the path as
        # found, and the rename replaces the entry itself).
        local plan_tmp=""
        plan_tmp="$(mktemp "$(dirname "$plan")/.meson-plan.XXXXXX")" || {
            rm -f -- "$introspect_tmp" "$introspect_err"
            log_error "Could not store the meson install plan at $plan; refusing to install $component"
            return 1
        }
        if ! cat "$introspect_tmp" > "$plan_tmp" || ! mv -- "$plan_tmp" "$plan"; then
            rm -f -- "$introspect_tmp" "$introspect_err" "$plan_tmp"
            log_error "Could not store the meson install plan at $plan; refusing to install $component"
            return 1
        fi
        rm -f -- "$introspect_tmp" "$introspect_err"
    fi
    if [ ! -s "$plan" ]; then
        log_error "Install plan for $builddir is missing or empty; refusing to install $component without rollback coverage"
        return 1
    fi
    local skip_prefixes
    skip_prefixes="${CROS_ENABLEMENT_INSTALLED_TESTS_PREFIXES:-/usr/libexec/installed-tests/ /usr/share/installed-tests/}"
    local allowed_prefixes
    allowed_prefixes="${CROS_ENABLEMENT_ALLOWED_PREFIXES:-/etc/ /usr/ /lib/ /lib64/ /opt/ /var/lib/fprint/}"
    local dest_tmp=""
    local summary_tmp=""
    local origins_tmp=""
    dest_tmp="$(mktemp)" || {
        log_error "Could not create a temporary file for the meson install plan; refusing to install $component"
        return 1
    }
    summary_tmp="$(mktemp)" || {
        rm -f -- "$dest_tmp"
        log_error "Could not create a temporary file for the meson install plan summary; refusing to install $component"
        return 1
    }
    origins_tmp="$(mktemp)" || {
        rm -f -- "$dest_tmp" "$summary_tmp"
        log_error "Could not create a temporary file for the meson install plan origins; refusing to install $component"
        return 1
    }
    local parse_rc=0
    python3 -c '
# R70_PHASE2_PARSER
import fnmatch, json, os, stat, sys
plan_path = sys.argv[1]
skip = tuple(sys.argv[2].split())
allowed = tuple(sys.argv[3].split())
summary_path = sys.argv[4]
origins_path = sys.argv[5]

def fail(reason):
    print("backup_meson_install_plan: invalid install plan %s: %s" % (plan_path, reason), file=sys.stderr)
    sys.exit(1)

# Mirror of rollback PROTECTED_DIRS in _rollback_component_body (same 14
# entries; keep the two sets in sync). A destination that is, or resolves
# through its parent to, one of these must never be tracked for deletion.
PROTECTED = {"/", "/etc", "/usr", "/var", "/bin", "/sbin", "/lib", "/lib64", "/home", "/root", "/usr/bin", "/usr/sbin", "/usr/lib", "/usr/lib64"}

def prefix_match(cand, patterns):
    # Boundary-aware match against one prefix list, judged on cand (the
    # parent-realpath candidate rollback will scope-check). EVERY pattern
    # first gets the literal canonical boundary check (realpath(p) + "/"),
    # so a literal directory whose name contains glob characters (e.g.
    # "lib[abc]") matches literally; only patterns still unmatched then
    # fall through to fnmatch when they contain * ? [. So neither
    # "/usr/lib" matching "/usr/libexec/..." nor a symlink hiding the real
    # prefix can be misclassified, while the test glob seam
    # ("/tmp/rollback-test-*") still fnmatch-matches.
    for p in patterns:
        cp = os.path.realpath(p).rstrip("/") + "/"
        if cand == cp.rstrip("/") or cand.startswith(cp):
            return True
    for p in patterns:
        if "*" in p or "?" in p or "[" in p:
            if fnmatch.fnmatch(cand, p):
                return True
    return False

try:
    with open(plan_path, "r") as f:
        plan = json.load(f)
except Exception as e:
    fail("cannot parse JSON: %s" % e)
if not isinstance(plan, dict):
    fail("top-level JSON value is not an object")
if not plan:
    fail("install plan is empty (no destinations)")
skipped = 0
emit = 0
dup = 0
seen = set()
origins = {}
for src, dest in plan.items():
    if not isinstance(dest, str):
        fail("destination for %s is not a string: %r" % (src, dest))
    if "\x00" in dest or "\n" in dest or "\r" in dest:
        fail("destination for %s contains a NUL, newline or carriage-return byte" % src)
    if not os.path.isabs(dest):
        fail("destination for %s is not an absolute path: %r" % (src, dest))
    # Lexically non-canonical spellings ("..", ".", "//", trailing slash)
    # are rejected outright, never normalized-and-classified: the kernel
    # resolves ".." against symlink targets while normpath collapses it
    # lexically, so classifying the normalized form of a raw dest could
    # judge one path while ninja install writes another (installed-tests
    # prefixes climbing out, or /usr/../home/... passing a naive allowlist).
    if dest != os.path.normpath(dest) or dest.startswith("//"):
        fail("destination for %s is not canonical: %r" % (src, dest))
    basename = os.path.basename(dest)
    if not basename:
        fail("destination for %s has an empty basename: %r" % (src, dest))
    # Shared type policy, judged BEFORE skip/allowlist classification:
    # an existing destination must be a regular file or a symlink.
    # An existing directory is rejected (unchanged), and anything else
    # (FIFO, socket, device, unknown) is a "special file destination"
    # rejected fail-closed. This also covers installed-tests skip
    # destinations: skip only skips TRACKING -- ninja still installs
    # (copies onto) those destinations, so a FIFO/socket there would
    # block or corrupt the ninja copy just as it would a tracked dest;
    # rejecting the whole plan before any install attempt is correct.
    # A nonexistent destination is fine (ninja will create it). A
    # vanished-between-lexists-and-lstat race is treated as nonexistent;
    # any other lstat failure fails closed.
    if os.path.lexists(dest):
        try:
            dest_mode = os.lstat(dest).st_mode
        except FileNotFoundError:
            dest_mode = None
        except OSError as e:
            fail("destination for %s cannot be stat-ed: %s (%s)" % (src, dest, e))
        if dest_mode is not None:
            if stat.S_ISDIR(dest_mode):
                fail("destination for %s is an existing directory: %s" % (src, dest))
            if not (stat.S_ISREG(dest_mode) or stat.S_ISLNK(dest_mode)):
                fail("destination for %s is a special file destination: %s" % (src, dest))
    # Dangling final-symlink destinations (R70-01): rollback cand
    # semantics (parent realpath + basename) are correct for unlinking
    # or replacing the link ENTRY, but meson *install* does not operate
    # on the entry for a regular copy. Upstream minstall do_copyfile
    # (verified in meson 1.0.1, 1.3.2, 1.5.2, 1.8.0 and local 1.10.1)
    # removes the destination only when os.path.exists(dest) is true;
    # for a dangling symlink exists() is False, so no removal happens
    # and shutil.copy2(src, dest) follows the link, creating/writing
    # the link TARGET -- which may be outside the allowlist and
    # untracked (rollback would only recreate the link). A regular
    # entry with a dangling destination is therefore rejected here,
    # BEFORE skip/allowlist classification: ninja would still
    # copy2-follow a skip-classified destination.
    # Entry type comes from the mintro flat-dict KEY FORM (verified
    # identical in meson 1.0.1-1.10.1): InstallSymlinkData entries are
    # keyed by the bare basename of the link name, while targets/data/
    # headers/man are keyed by an absolute (or slash-containing) source
    # path and installed via do_copyfile -- including an absolute
    # source that is itself a symlink, whose referent copy2 would
    # follow through a dangling destination. A bare-basename key is
    # therefore a symlink entry, installed by do_symlink, which never
    # follows the destination link: in <=1.8.0 it removes the dest
    # only when exists() and islink() hold, then a dangling dest makes
    # os.symlink() raise FileExistsError, caught with the link left
    # unchanged; 1.10.1 instead removes via lexists() and recreates
    # the link. Both are safe -- nothing outside is created or
    # written, and rollback restores the original link entry itself --
    # so symlink entries are allowed past this check.
    # Entry kind (R72-18): keyed by the mintro flat-dict KEY FORM above --
    # a bare basename is a symlink entry, anything else (incl. an absolute
    # source path) is a regular copy. Computed once per destination: the
    # dangling guard below consumes it now, and the origins record carries
    # it so validate-staged can re-check dangling copy destinations after
    # staging (a later cleanup may remove the referent a copy dest leaf
    # pointed at, turning a safe non-dangling staging into a copy2-follow
    # hazard that the link snapshot alone cannot see).
    entry_kind = ("symlink" if (isinstance(src, str) and src not in ("", ".", "..")
                                and os.path.basename(src) == src)
                  else "copy")
    if os.path.islink(dest) and not os.path.exists(dest) and entry_kind == "copy":
        fail("dangling symlink destination for %s: %s" % (src, dest))
    # scope_cand mirror (rollback): parent realpath + verbatim basename.
    # The root degenerate case (basename already rejected above) would
    # fall back to dest itself.
    cand = os.path.join(os.path.realpath(os.path.dirname(dest) or "/"), basename)
    if dest in PROTECTED or cand in PROTECTED:
        fail("destination for %s is a protected directory: %s" % (src, dest))
    # R72-17A: bind the plan spelling (origin) to its staging-time mapped
    # candidate before skip/allowlist/dedup classification, so validate
    # can detect a parent-alias retarget even for skipped/deduped dests.
    # R72-18: each origin also records its entry kind as
    # {"target": cand, "kind": entry_kind}; when the same dest spelling
    # repeats (copy + symlink entries for one dest), the copy kind wins
    # so the dangling revalidation cannot be exempted by a symlink-keyed
    # duplicate (target is the same cand for the same dest).
    prev_origin = origins.get(dest)
    if prev_origin is None or (prev_origin["kind"] == "symlink" and entry_kind == "copy"):
        origins[dest] = {"target": cand, "kind": entry_kind}
    if prefix_match(cand, skip):
        skipped += 1
        continue
    if not prefix_match(cand, allowed):
        fail("destination outside the rollback allowlist: %s" % cand)
    if cand in seen:
        dup += 1
        continue
    seen.add(cand)
    print(cand)
    emit += 1
if emit == 0:
    fail("no trackable destinations (all %d destination(s) were intentional skips)" % skipped)
with open(origins_path, "w") as f:
    json.dump(origins, f, sort_keys=True)
    f.write("\n")
with open(summary_path, "w") as f:
    f.write("%d %d %d %d\n" % (len(plan), skipped, emit, dup))
' "$plan" "$skip_prefixes" "$allowed_prefixes" "$summary_tmp" "$origins_tmp" > "$dest_tmp" || parse_rc=$?
    if [ "$parse_rc" -ne 0 ]; then
        rm -f -- "$dest_tmp" "$summary_tmp" "$origins_tmp"
        log_error "Meson install plan for $builddir is invalid; refusing to install $component without rollback coverage"
        return 1
    fi
    local total_count="" skipped_count="" emit_count="" dup_count=""
    if ! read -r total_count skipped_count emit_count dup_count < "$summary_tmp"; then
        rm -f -- "$dest_tmp" "$summary_tmp" "$origins_tmp"
        log_error "Could not read the meson install plan summary for $builddir; refusing to install $component"
        return 1
    fi
    local count_value=""
    for count_value in "$total_count" "$skipped_count" "$emit_count" "$dup_count"; do
        case "$count_value" in
            '' | *[!0-9]*)
                rm -f -- "$dest_tmp" "$summary_tmp" "$origins_tmp"
                log_error "Meson install plan summary for $builddir is malformed; refusing to install $component"
                return 1
                ;;
        esac
    done
    if [ $((emit_count + skipped_count + dup_count)) -ne "$total_count" ] || [ "$emit_count" -le 0 ]; then
        rm -f -- "$dest_tmp" "$summary_tmp" "$origins_tmp"
        log_error "Meson install plan summary for $builddir is inconsistent (total=$total_count skipped=$skipped_count emit=$emit_count dup=$dup_count); refusing to install $component"
        return 1
    fi
    # Zero manifest writes from here on: backups are staged into the stage
    # file and only committed by backup_meson_install_plan_commit() after a
    # successful privileged install.
    local stage_file=""
    stage_file="$(mktemp)" || {
        rm -f -- "$dest_tmp" "$summary_tmp" "$origins_tmp"
        log_error "Could not create a temporary stage file for the meson install plan; refusing to install $component"
        return 1
    }
    printf '[]\n' > "$stage_file" || {
        rm -f -- "$dest_tmp" "$summary_tmp" "$origins_tmp" "$stage_file"
        log_error "Could not initialize the stage file for the meson install plan; refusing to install $component"
        return 1
    }
    _MESON_PLAN_STAGE_FILE="$stage_file"
    _MESON_PLAN_STAGE_COMPONENT="$component"
    local dest=""
    local staged_count=0
    local tracked_skip=0
    while IFS= read -r dest || [ -n "$dest" ]; do
        [ -z "$dest" ] && continue
        local probe_rc=0 probe_state=""
        probe_state="$(manifest_target_state "$dest")" || probe_rc=$?
        case "$probe_rc" in
            0)
                # Already tracked and restorable: keep the original bound
                # backup; nothing to stage for this destination.
                tracked_skip=$((tracked_skip + 1))
                continue
                ;;
            1) ;; # untracked target: safe to back up and stage
            *)
                log_error "Meson destination $dest is not safely trackable (manifest_target_state rc=$probe_rc token=${probe_state:-unknown}); aborting staged meson install plan for $component"
                backup_meson_install_plan_abort
                rm -f -- "$dest_tmp" "$summary_tmp" "$origins_tmp"
                return 1
                ;;
        esac
        local existed=0 created_backup=""
        if [ "${DRY_RUN:-0}" = "1" ]; then
            if [ -e "$dest" ] || [ -L "$dest" ]; then
                existed=1
            fi
            created_backup=""
        else
            BACKUP_FILE_LAST_PATH=""
            local backup_rc=0
            backup_file "$dest" || backup_rc=$?
            if [ "$backup_rc" -ne 0 ]; then
                log_error "Backup of meson destination $dest failed; aborting staged meson install plan for $component"
                backup_meson_install_plan_abort
                rm -f -- "$dest_tmp" "$summary_tmp" "$origins_tmp"
                return 1
            fi
            created_backup="$BACKUP_FILE_LAST_PATH"
            if [ -n "$created_backup" ] && [[ "$created_backup" == /* ]]; then
                existed=1
            elif [ -n "$created_backup" ]; then
                # Non-absolute captured path: staging it would poison the
                # manifest validator (aligns with the aware bind guard).
                # The orphan helper's containment check refuses relative
                # paths, so nothing is deleted here; abort anyway.
                _remove_created_backup_orphan "$created_backup" "$dest"
                log_error "Meson destination $dest backup path $created_backup is not absolute; aborting staged meson install plan for $component"
                backup_meson_install_plan_abort
                rm -f -- "$dest_tmp" "$summary_tmp" "$origins_tmp"
                return 1
            elif [ -e "$dest" ] || [ -L "$dest" ]; then
                # Existing destination but backup_file captured nothing:
                # staging it as was_existing=false would delete a user's
                # file on rollback, so fail closed and abort the stage.
                log_error "Meson destination $dest exists but no backup was captured for it; aborting staged meson install plan for $component"
                backup_meson_install_plan_abort
                rm -f -- "$dest_tmp" "$summary_tmp" "$origins_tmp"
                return 1
            else
                existed=0
            fi
        fi
        local append_rc=0
        _meson_plan_stage_append "$_MESON_PLAN_STAGE_FILE" "$dest" "$existed" "$created_backup" || append_rc=$?
        if [ "$append_rc" -ne 0 ]; then
            _remove_created_backup_orphan "$created_backup" "$dest"
            log_error "Could not stage meson destination $dest; aborting staged meson install plan for $component"
            backup_meson_install_plan_abort
            rm -f -- "$dest_tmp" "$summary_tmp" "$origins_tmp"
            return 1
        fi
        staged_count=$((staged_count + 1))
    done < "$dest_tmp"
    # origins_tmp deliberately survives this cleanup: journal_write below
    # embeds it (dry-run leaves it unused; removed on every exit below).
    rm -f -- "$dest_tmp" "$summary_tmp"
    if [ $((staged_count + tracked_skip + skipped_count + dup_count)) -ne "$total_count" ] \
        || [ $((staged_count + tracked_skip)) -ne "$emit_count" ] \
        || [ "$emit_count" -le 0 ]; then
        log_error "Meson install plan staged $staged_count of $emit_count destination(s) for $component (tracked=$tracked_skip skipped=$skipped_count dup=$dup_count total=$total_count); aborting staged meson install plan"
        backup_meson_install_plan_abort
        rm -f -- "$origins_tmp"
        return 1
    fi
    # Journal the staged plan (skipped in dry-run: dry creates no journal):
    # from here on a process death is recoverable from disk instead of
    # losing the stage state.
    if [ "${DRY_RUN:-0}" != "1" ]; then
        local journal_write_rc=0
        _meson_plan_journal_write "$_MESON_PLAN_STAGE_FILE" "$component" "$origins_tmp" || journal_write_rc=$?
        if [ "$journal_write_rc" -ne 0 ]; then
            log_error "Could not write meson plan journal for $component; aborting staged meson install plan"
            backup_meson_install_plan_abort
            rm -f -- "$origins_tmp"
            return 1
        fi
    fi
    rm -f -- "$origins_tmp"
    log_info "Meson install plan for $component: $total_count destination(s), $skipped_count installed-tests destination(s) skipped, $staged_count staged, $tracked_skip already tracked, $dup_count duplicate destination(s)"
    return 0
}

backup_meson_install_plan_abort() {
    # Discards a staged meson install plan (see _meson_plan_abort_body).
    # Locking (R70-08): the staged/attempted decision is read UNDER
    # manifest_lock (nested-safe, depth++ when the caller already holds
    # run_manifest_operation), never from a stale pre-lock snapshot -- a
    # standalone abort racing mark_attempted must not read "staged",
    # wait for the lock, and then delete the backups of a journal that
    # has since flipped to attempted. Lock failure is rc1 and retains
    # the journal and every staged backup. Dry-run takes no lock (its
    # deletions are dry-guarded no-ops) and keeps the lock-free preview.
    if [ "${DRY_RUN:-0}" = "1" ]; then
        local dry_rc=0
        _meson_plan_abort_body || dry_rc=$?
        return "$dry_rc"
    fi
    manifest_lock || {
        log_error "Could not take the manifest lock to abort the staged meson install plan; journal and staged backups retained"
        return 1
    }
    local rc=0
    _meson_plan_abort_body || rc=$?
    manifest_unlock
    return "$rc"
}

_meson_plan_abort_body() {
    # Abort decision + deletions, run under manifest_lock by the wrapper
    # above (or lock-free in dry-run, where every deletion is a no-op).
    # Only for installs that were never attempted (see the staging
    # contract): an ATTEMPTED journal (re-read under the lock) refuses
    # rc1 and deletes nothing (partial files may exist; recovery
    # refuses attempted journals without recorded outcomes unless
    # force-attested). A NON-TERMINAL classified journal also refuses
    # abort; a classified journal whose txn already landed in the
    # manifest is terminal and is handled GC-only above, like recovery.
    # Idempotent (rc 0 with nothing staged) so
    # callers may invoke it unconditionally on such failure paths. A
    # corrupt stage/journal file makes the reader warn and may leak its
    # backups unclaimed rather than deleting blindly.
    # Durability barrier (real runs only): before the terminal check or any
    # deletion, the journal bytes + ancestor directory entries are fsynced.
    # Failure removes nothing and returns rc1. A visible journal whose last
    # transition was never confirmed durable may revert, so it must never be
    # aborted/GCed on sight. Dry-run skips the barrier (no mutation) and also
    # passes confirm=0 to terminal_gc's manifest barrier.
    local journal_path=""
    journal_path="$(_meson_plan_journal_path)"
    if [ -e "$journal_path" ] || [ -L "$journal_path" ]; then
        local journal_info="" journal_state=""
        if ! journal_info="$(_meson_plan_journal_info "$journal_path" 2> /dev/null)"; then
            log_error "Meson plan journal at $journal_path is corrupt; refusing to abort (backups and journal retained for recovery)"
            return 1
        fi
        journal_state="${journal_info%%$'\t'*}"
        local abort_barrier_rc=0
        if [ "${DRY_RUN:-0}" != "1" ]; then
            _meson_plan_journal_barrier "$journal_path" || abort_barrier_rc=$?
            if [ "$abort_barrier_rc" -ne 0 ]; then
                log_error "Could not confirm meson plan journal at $journal_path is durable; refusing to abort (journal and backups retained)"
                return 1
            fi
        fi
        # Terminal check first: a journal whose txn already landed in the
        # manifest is spent -- terminal_gc re-confirmed the manifest barrier.
        # Clear FIRST and refuse rc1 on failure (no GC) so an unclearable
        # journal is never treated as cleared; only then execute the recorded
        # gc deletions (entry backups stay: records bind them).
        local terminal_gc="" terminal_rc=0 confirm_durability=1
        [ "${DRY_RUN:-0}" = "1" ] && confirm_durability=0
        terminal_gc="$(_meson_plan_journal_terminal_gc "$journal_path" "$confirm_durability")" || terminal_rc=$?
        case "$terminal_rc" in
            0)
                if ! _meson_plan_clear_journal; then
                    log_error "Could not clear terminal meson plan journal at $journal_path; refusing GC (journal retained, entry backups untouched)"
                    return 1
                fi
                _meson_plan_clear_stage
                local terminal_gc_path=""
                if [ -n "$terminal_gc" ]; then
                    printf '%s\n' "$terminal_gc" | while IFS= read -r terminal_gc_path || [ -n "$terminal_gc_path" ]; do
                        [ -n "$terminal_gc_path" ] || continue
                        _remove_created_backup_orphan "$terminal_gc_path" "${_MESON_PLAN_STAGE_COMPONENT:-meson}"
                    done
                fi
                return 0
                ;;
            1) ;; # not terminal: fall through to state handling below
            *)
                log_error "Meson plan journal at $journal_path terminal check failed (malformed manifest/journal shape or unconfirmed manifest durability); refusing to abort (journal and backups retained)"
                return 1
                ;;
        esac
        if [ "$journal_state" = "attempted" ] || [ "$journal_state" = "classified" ]; then
            log_error "Meson plan journal at $journal_path is already $journal_state; refusing to abort (install may be partial; use commit --classify/recovery)"
            return 1
        fi
        if [ "$journal_state" != "staged" ]; then
            log_error "Meson plan journal at $journal_path has unknown state '$journal_state'; refusing to abort"
            return 1
        fi
        # Staged journal: drop its backups (from the journal when this
        # process holds no stage globals, e.g. cross-process abort), then
        # clear. A clear failure returns rc1 (backups are already dropped;
        # the journal is retained so a later retry can finish).
        if [ -n "${_MESON_PLAN_STAGE_FILE:-}" ] && [ -f "$_MESON_PLAN_STAGE_FILE" ]; then
            _meson_plan_delete_staged_backups
        else
            local journal_backup=""
            local journal_backups=""
            journal_backups="$(_meson_plan_journal_backups "$journal_path" 2> /dev/null || true)"
            if [ -n "$journal_backups" ]; then
                printf '%s\n' "$journal_backups" | while IFS= read -r journal_backup || [ -n "$journal_backup" ]; do
                    [ -n "$journal_backup" ] || continue
                    _remove_created_backup_orphan "$journal_backup" "${_MESON_PLAN_STAGE_COMPONENT:-meson}"
                done
            fi
        fi
        if ! _meson_plan_clear_journal; then
            log_error "Could not clear staged meson plan journal at $journal_path; abort failed (journal retained for a later retry)"
            return 1
        fi
        _meson_plan_clear_stage
        return 0
    fi
    _meson_plan_delete_staged_backups
    _meson_plan_clear_stage
    return 0
}

backup_meson_install_plan_validate_staged() {
    # Revalidates the staged journal's per-entry pre-state immediately
    # before mark_attempted (R72-17): classify_record compares post vs
    # pre snapshots, so any external change between staging and the
    # privileged install (a dest created, replaced, deleted, or
    # re-typed, or its staged backup altered) would otherwise be
    # misread as deployed/undeployed and could claim an independent
    # file for rollback. Refusing BEFORE attempted keeps the journal
    # staged, so the caller can abort the never-attempted stage.
    # R72-18 adds dangling-copy revalidation to that set: a copy-kind
    # origin whose mapped destination was a leaf symlink at staging
    # (non-dangling then, so the parser allowed it) whose referent is
    # removed before this check (e.g. by /usr/local conflict cleanup)
    # would snapshot-compare equal -- the leaf entry is unchanged --
    # yet meson's do_copyfile would follow the now-dangling link and
    # write the untracked target, so copy kinds refuse rc1 here.
    # Symlink-kind origins are exempt (do_symlink never follows).
    # The caller MUST call this immediately before mark_attempted.
    # rc contract: 0 = every staged entry still matches its pre
    # snapshot (and, for was_existing entries, its staged backup's
    # content identity); 1 = mismatch, incoherent entry (R72-17B:
    # pre.exists is not the exact bool was_existing, a false entry
    # carrying a backup or a non-absent pre, or a true entry lacking
    # an absolute backup or a file/link pre type; mirrored in
    # stage-append + journal-write), origin retarget (R72-17A:
    # resolve(origin) != mapped or mapped non-canonical), a dangling
    # copy-kind destination (R72-18), or no journal (caller must not
    # install); 2 = journal unreadable/malformed (could not
    # validate; R72-17A/R72-18 also missing/malformed origins:
    # missing/not-a-dict/empty origins, a non-string/non-absolute
    # origin, an origins value that is not exactly {"target", "kind"}
    # with a non-empty absolute target and kind in {copy, symlink}, or
    # an entry target absent from the origins targets; fail-closed,
    # no legacy accept). Empty entries -> rc0 only when origins are
    # present, well-formed, and still resolve as staged. Read-only:
    # never writes.
    # Multi-fault precedence (R72-18 two-pass restructure): pass 1
    # checks EVERY entry's shape (rc2) and coherence (rc1) before
    # check_origins runs once, and pass 2 (canonical / snapshot /
    # backup-identity) runs after it -- so a later entry's pass-1
    # shape/coherence fault precedes an origins rc2, and an origins
    # rc1 (retarget or dangling copy) precedes an earlier entry's
    # pass-2 snapshot rc1. The installer treats rc1/rc2 identically
    # (abort the staged plan), so this ordering is observable only
    # to direct validate callers.
    # Locking mirrors mark_attempted: a pre-lock lexists check is
    # fail-closed only; the authoritative read runs under
    # manifest_lock (nested-safe). Dry-run -> preview rc0.
    if [ "${DRY_RUN:-0}" = "1" ]; then
        log_dryrun "Would validate staged meson install plan destinations against staged pre-state"
        return 0
    fi
    local journal_path=""
    journal_path="$(_meson_plan_journal_path)"
    if [ ! -e "$journal_path" ] && [ ! -L "$journal_path" ]; then
        log_error "No meson plan journal at $journal_path; refusing to validate staged meson destinations (stage first)"
        return 1
    fi
    local lock_rc=0
    manifest_lock || lock_rc=$?
    if [ "$lock_rc" -ne 0 ]; then
        log_error "Could not take the manifest lock to validate staged meson plan journal at $journal_path"
        return 1
    fi
    local validate_rc=0
    python3 -c "$_MESON_TXN_DURABILITY_PY"'
# R72_17_JOURNAL_VALIDATE_STAGED
import hashlib, json, os, stat, sys
journal_path = sys.argv[1]

def snapshot(path):
    # Mirror of the other snapshot() copies (append/journal-write/
    # classify-record/validate-staged; keep in sync). Equality is
    # dict equality INCLUDING ino/mtime_ns: an identical-content
    # rewrite differs by mtime/ino and classifies as changed ->
    # committed, which is safe (was_true restores identical bytes;
    # was_false existence dominates). Caveats: dir snapshots capture
    # entry names/types only (mode/owner not captured); only a
    # rewrite preserving ino+mtime_ns AND content, dir-content edits,
    # and mode/owner-only changes escape -- production-unreachable-ish
    # (parser rejects dir dests, do_copyfile replaces the inode).
    if not os.path.lexists(path):
        return {"exists": False}
    st = os.lstat(path)
    base = {"exists": True, "ino": st.st_ino, "dev": st.st_dev,
            "mtime_ns": st.st_mtime_ns}
    if stat.S_ISLNK(st.st_mode):
        base["type"] = "link"
        base["link"] = os.readlink(path)
        return base
    if stat.S_ISREG(st.st_mode):
        # O_NONBLOCK + fstat-verify: a path swapped to a FIFO (or other
        # special file) between lstat and open must never block the
        # snapshot; a type mismatch classifies as "other" (changed).
        try:
            fd = os.open(path, os.O_RDONLY | os.O_NONBLOCK)
        except OSError:
            base["type"] = "other"
            base["mode"] = oct(st.st_mode)
            return base
        try:
            fst = os.fstat(fd)
            if not stat.S_ISREG(fst.st_mode):
                base["type"] = "other"
                base["mode"] = oct(fst.st_mode)
                return base
            h = hashlib.sha256()
            while True:
                chunk = os.read(fd, 65536)
                if not chunk:
                    break
                h.update(chunk)
        except OSError:
            base["type"] = "other"
            base["mode"] = oct(st.st_mode)
            return base
        finally:
            os.close(fd)
        base["type"] = "file"
        base["sha256"] = h.hexdigest()
        base["size"] = st.st_size
        return base
    if stat.S_ISDIR(st.st_mode):
        names = []
        for name in sorted(os.listdir(path)):
            try:
                st2 = os.lstat(os.path.join(path, name))
            except OSError:
                names.append({"name": name, "type": "other"})
                continue
            if stat.S_ISLNK(st2.st_mode):
                kind = "link"
            elif stat.S_ISREG(st2.st_mode):
                kind = "file"
            elif stat.S_ISDIR(st2.st_mode):
                kind = "dir"
            else:
                kind = "other"
            names.append({"name": name, "type": kind})
        base["type"] = "dir"
        base["names"] = names
        return base
    base["type"] = "other"
    base["mode"] = oct(st.st_mode)
    return base

try:
    if not stat.S_ISREG(os.lstat(journal_path).st_mode):
        raise ValueError("journal is not a regular file")
    with open(journal_path, "r") as f:
        data = json.load(f)
except Exception as e:
    print("meson journal validate-staged: cannot parse %s: %s" % (journal_path, e), file=sys.stderr)
    sys.exit(2)
if (not isinstance(data, dict) or data.get("version") != 2
        or data.get("state") != "staged"
        or not isinstance(data.get("entries"), list)):
    print("meson journal validate-staged: journal %s shape invalid (version/state/entries)" % journal_path, file=sys.stderr)
    sys.exit(2)

# R72-17A origin alias binding + R72-18 entry kind: the
# parser-recorded origin -> {"target", "kind"} dict must be present
# and well-formed (rc2), every entry target must be an origin target
# (rc2), and each origin must still resolve to its mapped candidate
# (rc1 on retarget; mapped itself must still be canonical). R72-18
# also re-checks dangling copy destinations here (rc1): a copy-kind
# mapped path that is now a dangling symlink would be followed by
# the do_copyfile install onto an untracked target, and the unchanged
# leaf snapshot cannot see it. Two-pass order below: pass 1 runs
# per-entry shape+coherence for ALL entries, check_origins runs
# ONCE here (the hoist also covers empty-entries journals, e.g.
# tracked-skip only, so the binding is still enforced), then pass 2
# runs the canonical/snapshot/backup-identity checks per entry.
def resolve_path(path):
    return os.path.join(os.path.realpath(os.path.dirname(path) or "/"), os.path.basename(path))

def check_origins():
    origins = data.get("origins")
    if not isinstance(origins, dict) or not origins:
        print("meson journal validate-staged: journal %s origins missing or malformed" % journal_path, file=sys.stderr)
        sys.exit(2)
    for origin, info in origins.items():
        if (not isinstance(origin, str) or not origin or not os.path.isabs(origin)
                or not isinstance(info, dict) or set(info) != {"target", "kind"}
                or not isinstance(info.get("target"), str) or not info.get("target")
                or not os.path.isabs(info.get("target"))
                or info.get("kind") not in ("copy", "symlink")):
            print("meson journal validate-staged: journal %s origins entry malformed: %r -> %r" % (journal_path, origin, info), file=sys.stderr)
            sys.exit(2)
    mapped_targets = {info["target"] for info in origins.values()}
    for journal_entry in data["entries"]:
        entry_target = journal_entry.get("target") if isinstance(journal_entry, dict) else None
        if entry_target not in mapped_targets:
            print("meson journal validate-staged: staged entry target %r not in journal origins targets" % (entry_target,), file=sys.stderr)
            sys.exit(2)
    checked_copy = set()
    for origin, info in origins.items():
        mapped = info["target"]
        if resolve_path(mapped) != mapped:
            print("meson journal validate-staged: staged origin changed since staging: origin %s mapped %s (non-canonical mapped target)" % (origin, mapped), file=sys.stderr)
            sys.exit(1)
        resolved_origin = resolve_path(origin)
        if resolved_origin != mapped:
            print("meson journal validate-staged: staged origin changed since staging: origin %s resolves to %s, expected mapped %s" % (origin, resolved_origin, mapped), file=sys.stderr)
            sys.exit(1)
        # R72-18 dangling-copy revalidation (once per mapped copy
        # target): a leaf symlink whose referent vanished since
        # staging is invisible to the snapshot compare, but a copy
        # install would follow it. Message parity with the parser
        # staged-time rejection.
        if info["kind"] == "copy" and mapped not in checked_copy:
            checked_copy.add(mapped)
            if os.path.islink(mapped) and not os.path.exists(mapped):
                print("meson journal validate-staged: dangling symlink destination for %s: %s" % (origin, mapped), file=sys.stderr)
                sys.exit(1)

# Pass 1 (R72-18): per-entry shape (rc2) + coherence (rc1) for ALL
# entries, before check_origins and the pass-2 checks below.
for entry in data["entries"]:
    if not isinstance(entry, dict):
        print("meson journal validate-staged: entry is not an object: %r" % (entry,), file=sys.stderr)
        sys.exit(2)
    target = entry.get("target")
    was_existing = entry.get("was_existing")
    pre = entry.get("pre")
    backup = entry.get("backup")
    if (not isinstance(target, str) or not target or not os.path.isabs(target)
            or not isinstance(was_existing, bool)
            or not isinstance(pre, dict)
            or type(pre.get("exists")) is not bool
            or not (backup is None
                    or (isinstance(backup, str) and backup
                        and os.path.isabs(backup)))):
        print("meson journal validate-staged: entry shape invalid for %r" % (target,), file=sys.stderr)
        sys.exit(2)
    # R72-17B entry coherence (mirror: stage-append + journal-write):
    # shape (above, rc2) precedes coherence (rc1) within pass 1; the
    # canonical/snapshot/backup-identity checks run in pass 2 below.
    if pre["exists"] is not was_existing:
        print("meson journal validate-staged: incoherent staged entry for %s (pre.exists is not was_existing)" % target, file=sys.stderr)
        sys.exit(1)
    if was_existing:
        if backup is None:
            print("meson journal validate-staged: incoherent staged entry for %s (was_existing without backup)" % target, file=sys.stderr)
            sys.exit(1)
        if pre.get("type") not in ("file", "link"):
            print("meson journal validate-staged: incoherent staged entry for %s (bad pre type)" % target, file=sys.stderr)
            sys.exit(1)
    else:
        if backup is not None:
            print("meson journal validate-staged: incoherent staged entry for %s (absent entry with backup)" % target, file=sys.stderr)
            sys.exit(1)
        if pre != {"exists": False}:
            print("meson journal validate-staged: incoherent staged entry for %s (absent pre is not the exact absent snapshot)" % target, file=sys.stderr)
            sys.exit(1)
check_origins()
# Pass 2 (R72-18): per-entry canonical / snapshot / backup-identity
# (rc1), after pass 1 and check_origins. Pass 1 already validated
# the shape of every entry, so the fields below are known well-formed.
for entry in data["entries"]:
    target = entry.get("target")
    was_existing = entry.get("was_existing")
    pre = entry.get("pre")
    backup = entry.get("backup")
    canonical = os.path.join(
        os.path.realpath(os.path.dirname(target) or "/"),
        os.path.basename(target))
    if canonical != target:
        print("meson journal validate-staged: staged destination changed since staging: %s (non-canonical target)" % target, file=sys.stderr)
        sys.exit(1)
    try:
        post = snapshot(target)
    except OSError as e:
        print("meson journal validate-staged: staged destination changed since staging: %s (%s)" % (target, e), file=sys.stderr)
        sys.exit(1)
    if post != pre:
        print("meson journal validate-staged: staged destination changed since staging: %s" % target, file=sys.stderr)
        sys.exit(1)
    if was_existing:
        if not backup:
            print("meson journal validate-staged: staged destination changed since staging: %s (staged backup missing)" % target, file=sys.stderr)
            sys.exit(1)
        try:
            backup_snap = snapshot(backup)
        except OSError as e:
            print("meson journal validate-staged: staged destination changed since staging: %s (staged backup unreadable: %s)" % (target, e), file=sys.stderr)
            sys.exit(1)
        if not backup_snap.get("exists"):
            print("meson journal validate-staged: staged destination changed since staging: %s (staged backup missing: %s)" % (target, backup), file=sys.stderr)
            sys.exit(1)
        for field in ("type", "sha256", "link", "size"):
            if backup_snap.get(field) != pre.get(field):
                print("meson journal validate-staged: staged destination changed since staging: %s (staged backup content differs: %s)" % (target, backup), file=sys.stderr)
                sys.exit(1)
sys.exit(0)
' "$journal_path" || validate_rc=$?
    manifest_unlock
    if [ "$validate_rc" -ne 0 ]; then
        # Payload rc1/rc2 pass through; any other status (e.g.
        # python3 absent) collapses to rc2 (could not validate).
        if [ "$validate_rc" -le 2 ]; then
            :
        else
            validate_rc=2
        fi
        if [ "$validate_rc" -eq 2 ]; then
            log_error "Could not validate staged meson destinations against staged pre-state at $journal_path (rc=2); journal retained staged"
        else
            log_error "Staged meson destinations changed since staging (journal at $journal_path, rc=1); refusing to mark attempted"
        fi
        return "$validate_rc"
    fi
    return 0
}

backup_meson_install_plan_mark_attempted() {
    # Marks the staged journal attempted, immediately before the caller
    # runs the privileged install. From here on, recovery classifies
    # deployed vs untouched destinations instead of dropping the stage.
    # No journal -> rc1 (caller must not install). Dry-run -> preview rc0.
    # The attempted-state rewrite is STRICT: a file/dir fsync error returns
    # rc1 (journal retained) so the caller NEVER installs on a state whose
    # durability is unknown. A visible rename with a failed post-rename dir
    # fsync is therefore durability-unknown, not an attempted-install claim.
    # Idempotent: an already-attempted/classified journal returns rc0 only
    # AFTER re-confirming the current journal bytes+entry are durable; a
    # still-faulting confirmation returns rc1 so no retry installs on an
    # unconfirmed state. Audit (R70-08):
    # the pre-lock lexists check above the lock is fail-closed only (no
    # journal at pre-check -> rc1 immediately, never reaches the lock;
    # a journal present at pre-check is re-read authoritatively);
    # the authoritative read + state flip is the python below, which
    # runs after manifest_lock is held and re-reads the journal inside.
    if [ "${DRY_RUN:-0}" = "1" ]; then
        log_dryrun "Would mark staged meson install plan as attempted"
        return 0
    fi
    local journal_path=""
    journal_path="$(_meson_plan_journal_path)"
    if [ ! -e "$journal_path" ] && [ ! -L "$journal_path" ]; then
        log_error "No meson plan journal at $journal_path; refusing to mark attempted (stage first)"
        return 1
    fi
    local lock_rc=0
    manifest_lock || lock_rc=$?
    if [ "$lock_rc" -ne 0 ]; then
        log_error "Could not take the manifest lock to mark the meson plan journal attempted at $journal_path"
        return 1
    fi
    local mark_rc=0
    python3 -c "$_MESON_TXN_DURABILITY_PY"'
# R70_R2_JOURNAL_MARK
import json, os, stat, sys, tempfile
journal_path = sys.argv[1]
try:
    if not stat.S_ISREG(os.lstat(journal_path).st_mode):
        raise ValueError("journal is not a regular file")
    with open(journal_path, "r") as f:
        data = json.load(f)
except Exception as e:
    print("meson journal mark: cannot parse %s: %s" % (journal_path, e), file=sys.stderr)
    sys.exit(1)
if (not isinstance(data, dict) or data.get("version") != 2
        or data.get("state") not in ("staged", "attempted", "classified")
        or not isinstance(data.get("entries"), list)
        or (data.get("txn") is not None
            and not (isinstance(data.get("txn"), str) and data.get("txn")))):
    print("meson journal mark: journal %s shape invalid" % journal_path, file=sys.stderr)
    sys.exit(1)
if data["state"] in ("attempted", "classified"):
    # rc0 asserts DURABILITY, not mere visibility: a prior mark/classify
    # rename whose post-rename dir fsync failed leaves this state visible but
    # possibly not durable. Confirm the current bytes + directory entry before
    # letting a retry proceed to the privileged install; still-faulting -> rc1.
    try:
        fsync_file_and_dir_chain(journal_path)
    except OSError as e:
        print("meson journal mark: existing journal durability unconfirmed: %s" % e, file=sys.stderr)
        sys.exit(1)
    sys.exit(0)
data["state"] = "attempted"
strict_write_json(journal_path, data, 0o600, ".meson-plan-journal.", newline=True)
' "$journal_path" || mark_rc=$?
    manifest_unlock
    if [ "$mark_rc" -ne 0 ]; then
        [ "$mark_rc" -le 1 ] || mark_rc=1
        log_error "Could not mark meson plan journal at $journal_path as attempted (rc=$mark_rc); journal retained"
        return "$mark_rc"
    fi
    return 0
}

backup_meson_install_plan_classify_record() {
    # Records per-entry deploy outcomes into the journal (state ->
    # classified, txn generated if absent) by snapshotting each dest NOW.
    # This is the privileged same-attempt operation: callers must only call
    # it immediately after their OWN install attempt (fingerprint does,
    # right after ninja). Recovery must NOT call it on an attempted journal
    # unless the operator sets CROS_ENABLEMENT_MESON_JOURNAL_FORCE_CLASSIFY=1
    # (see _meson_plan_journal_recover): a later live snapshot cannot
    # distinguish the crashed attempt's writes from external writes since.
    # Idempotent: an already-classified journal returns rc0 with no
    # re-snapshot or rewrite ONLY after re-confirming the current classified
    # bytes+dir entry are durable (a still-faulting retry is rc1). Staged
    # (never attempted) -> rc1. Any failure retains
    # the journal untouched. The classified-state rewrite is STRICT: a
    # file/dir fsync error returns rc1 (journal retained), so the caller must
    # not commit/clear on unconfirmed outcomes. A visible classified journal
    # whose dir fsync failed is durability-unknown and remains in place.
    if [ "${DRY_RUN:-0}" = "1" ]; then
        log_dryrun "Would classify staged meson install plan outcomes"
        return 0
    fi
    local journal_path=""
    journal_path="$(_meson_plan_journal_path)"
    if [ ! -e "$journal_path" ] && [ ! -L "$journal_path" ]; then
        log_error "No meson plan journal at $journal_path; refusing to classify-record (stage first)"
        return 1
    fi
    local lock_rc=0
    manifest_lock || lock_rc=$?
    if [ "$lock_rc" -ne 0 ]; then
        log_error "Could not take the manifest lock to classify-record meson plan journal at $journal_path"
        return 1
    fi
    local classify_rc=0
    python3 -c "$_MESON_TXN_DURABILITY_PY"'
# R70_R3_CLASSIFY_RECORD
import hashlib, json, os, secrets, stat, sys, tempfile
journal_path = sys.argv[1]
backup_base_arg = sys.argv[2]

def snapshot(path):
    # Mirror of the other snapshot() copies (append/journal-write/classify-record;
    # keep in sync). Equality is dict equality INCLUDING ino/mtime_ns: an
    # identical-content rewrite differs by mtime/ino and classifies as
    # changed -> committed, which is safe (was_true restores identical
    # bytes; was_false existence dominates). Caveats: dir snapshots
    # capture entry names/types only (mode/owner not captured); only a
    # rewrite preserving ino+mtime_ns AND content, dir-content edits,
    # and mode/owner-only changes escape -- production-unreachable-ish
    # (parser rejects dir dests, do_copyfile replaces the inode).
    if not os.path.lexists(path):
        return {"exists": False}
    st = os.lstat(path)
    base = {"exists": True, "ino": st.st_ino, "dev": st.st_dev,
            "mtime_ns": st.st_mtime_ns}
    if stat.S_ISLNK(st.st_mode):
        base["type"] = "link"
        base["link"] = os.readlink(path)
        return base
    if stat.S_ISREG(st.st_mode):
        try:
            fd = os.open(path, os.O_RDONLY | os.O_NONBLOCK)
        except OSError:
            base["type"] = "other"
            base["mode"] = oct(st.st_mode)
            return base
        try:
            fst = os.fstat(fd)
            if not stat.S_ISREG(fst.st_mode):
                base["type"] = "other"
                base["mode"] = oct(fst.st_mode)
                return base
            h = hashlib.sha256()
            while True:
                chunk = os.read(fd, 65536)
                if not chunk:
                    break
                h.update(chunk)
        except OSError:
            base["type"] = "other"
            base["mode"] = oct(st.st_mode)
            return base
        finally:
            os.close(fd)
        base["type"] = "file"
        base["sha256"] = h.hexdigest()
        base["size"] = st.st_size
        return base
    if stat.S_ISDIR(st.st_mode):
        names = []
        for name in sorted(os.listdir(path)):
            try:
                st2 = os.lstat(os.path.join(path, name))
            except OSError:
                names.append({"name": name, "type": "other"})
                continue
            if stat.S_ISLNK(st2.st_mode):
                kind = "link"
            elif stat.S_ISREG(st2.st_mode):
                kind = "file"
            elif stat.S_ISDIR(st2.st_mode):
                kind = "dir"
            else:
                kind = "other"
            names.append({"name": name, "type": kind})
        base["type"] = "dir"
        base["names"] = names
        return base
    base["type"] = "other"
    base["mode"] = oct(st.st_mode)
    return base

try:
    if not stat.S_ISREG(os.lstat(journal_path).st_mode):
        raise ValueError("journal is not a regular file")
    with open(journal_path, "r") as f:
        data = json.load(f)
except Exception as e:
    print("meson journal classify-record: cannot parse %s: %s" % (journal_path, e), file=sys.stderr)
    sys.exit(1)
if (not isinstance(data, dict) or data.get("version") != 2
        or data.get("state") not in ("staged", "attempted", "classified")
        or not isinstance(data.get("entries"), list)
        or (data.get("txn") is not None
            and not (isinstance(data.get("txn"), str) and data.get("txn")))):
    print("meson journal classify-record: journal %s shape invalid" % journal_path, file=sys.stderr)
    sys.exit(1)
if data["state"] == "classified":
    # rc0 asserts DURABILITY, not mere visibility: confirm the current
    # classified bytes + directory entry before consuming the outcomes; a
    # still-faulting retry returns rc1 and never commits/clears.
    try:
        fsync_file_and_dir_chain(journal_path)
    except OSError as e:
        print("meson journal classify-record: existing journal durability unconfirmed: %s" % e, file=sys.stderr)
        sys.exit(1)
    sys.exit(0)
if data["state"] == "staged":
    print("meson journal classify-record: install not attempted (journal staged); refusing to classify %s" % journal_path, file=sys.stderr)
    sys.exit(1)
for entry in data["entries"]:
    if not isinstance(entry, dict):
        print("meson journal classify-record: entry is not an object: %r" % (entry,), file=sys.stderr)
        sys.exit(1)
    target = entry.get("target")
    if not isinstance(target, str) or not target or not os.path.isabs(target):
        print("meson journal classify-record: entry target invalid: %r" % (target,), file=sys.stderr)
        sys.exit(1)
    if not isinstance(entry.get("pre"), dict):
        print("meson journal classify-record: entry pre snapshot missing for %s" % target, file=sys.stderr)
        sys.exit(1)
    post = snapshot(target)
    entry["outcome"] = {
        "result": "deployed" if post != entry["pre"] else "undeployed",
        "post": post,
    }
txn = data.get("txn") or secrets.token_hex(16)
data["txn"] = txn
data["state"] = "classified"
strict_write_json(journal_path, data, 0o600, ".meson-plan-journal.", newline=True)
' "$journal_path" "$BACKUP_BASE_DIR" || classify_rc=$?
    manifest_unlock
    if [ "$classify_rc" -ne 0 ]; then
        [ "$classify_rc" -le 1 ] || classify_rc=1
        log_error "Could not classify-record meson plan journal at $journal_path (rc=$classify_rc); journal retained"
        return "$classify_rc"
    fi
    return 0
}

_meson_plan_journal_ensure_txn() {
    # Persists a txn into the journal when absent (state unchanged, STRICT
    # atomic rewrite under the manifest lock); when present, re-confirms the
    # current journal bytes+dir entry are durable before returning rc0 (a
    # still-faulting confirmation is rc1 with the journal retained).
    # The txn is what makes a landed batch terminal-replayable: recovery
    # after a post-batch crash recognizes meson_txn.id in the manifest.
    # A file/dir fsync error returns rc1 with the journal retained: the commit
    # must not start its batch when the txn persistence is durability-unknown.
    local journal_path=""
    journal_path="$(_meson_plan_journal_path)"
    if [ ! -e "$journal_path" ] && [ ! -L "$journal_path" ]; then
        log_error "No meson plan journal at $journal_path; cannot ensure txn"
        return 1
    fi
    local lock_rc=0
    manifest_lock || lock_rc=$?
    if [ "$lock_rc" -ne 0 ]; then
        log_error "Could not take the manifest lock to ensure txn in meson plan journal at $journal_path"
        return 1
    fi
    local ensure_rc=0
    python3 -c "$_MESON_TXN_DURABILITY_PY"'
# R70_R3_JOURNAL_TXN
import json, os, secrets, stat, sys, tempfile
journal_path = sys.argv[1]
try:
    if not stat.S_ISREG(os.lstat(journal_path).st_mode):
        raise ValueError("journal is not a regular file")
    with open(journal_path, "r") as f:
        data = json.load(f)
except Exception as e:
    print("meson journal ensure-txn: cannot parse %s: %s" % (journal_path, e), file=sys.stderr)
    sys.exit(1)
if (not isinstance(data, dict) or data.get("version") != 2
        or data.get("state") not in ("staged", "attempted", "classified")
        or not isinstance(data.get("entries"), list)
        or (data.get("txn") is not None
            and not (isinstance(data.get("txn"), str) and data.get("txn")))):
    print("meson journal ensure-txn: journal %s shape invalid" % journal_path, file=sys.stderr)
    sys.exit(1)
if data.get("txn"):
    # rc0 asserts DURABILITY, not mere visibility: a txn visible from a prior
    # ensure-txn post-rename fsync failure must be re-confirmed before the
    # batch uses it; still-faulting -> rc1 (journal retained, no batch).
    try:
        fsync_file_and_dir_chain(journal_path)
    except OSError as e:
        print("meson journal ensure-txn: existing journal durability unconfirmed: %s" % e, file=sys.stderr)
        sys.exit(1)
    sys.exit(0)
data["txn"] = secrets.token_hex(16)
strict_write_json(journal_path, data, 0o600, ".meson-plan-journal.", newline=True)
' "$journal_path" || ensure_rc=$?
    manifest_unlock
    if [ "$ensure_rc" -ne 0 ]; then
        [ "$ensure_rc" -le 1 ] || ensure_rc=1
        return "$ensure_rc"
    fi
    return 0
}

_meson_plan_journal_barrier() {
    # $1 = journal path (default: the canonical journal path). Confirms the
    # CURRENT journal bytes AND every directory entry on their path are
    # durable before recovery/abort acts on them. A journal that is visible
    # but whose last rename/fsync was never confirmed may revert, so acting
    # destructively on it would be unsound; failure is rc1 and the caller
    # must retain journal+backups and do nothing irreversible.
    local journal_path="${1:-}"
    if [ -z "$journal_path" ]; then
        journal_path="$(_meson_plan_journal_path)"
    fi
    python3 -c "$_MESON_TXN_DURABILITY_PY"'
import sys
fsync_file_and_dir_chain(sys.argv[1])
' "$journal_path"
}

_meson_plan_journal_terminal_gc() {
    # $1 = journal path, $2 = confirm durability (default 1).
    # Terminal check: rc0 + gc_backups printed (one per line) iff the journal
    # txn matches the manifest meson_txn.id (the batch already landed; only
    # the journal clear/GC was lost). Before printing any gc path it
    # re-confirms the manifest file AND its directory chain are durable NOW:
    # a visible matching marker whose rename/fsync was never confirmed is not
    # terminal. Confirmation failure -> stderr + rc2 (retain everything).
    # $2=0 skips only that confirmation (dry-run abort preview; no GC ever
    # runs there).
    # rc1 = not terminal (no txn, mismatch, or no manifest yet). rc2 =
    # malformed manifest/journal shape or unconfirmed manifest durability
    # (retain everything, delete nothing).
    # Deletes nothing itself; callers delete the printed paths via the
    # containment-guarded orphan helper, then clear the journal.
    local confirm_durability="${2:-1}"
    python3 -c "$_MESON_TXN_DURABILITY_PY"'
# R70_R3_TXN_CHECK
import json, os, stat, sys
journal_path, manifest_path, confirm_durability = sys.argv[1:4]
try:
    if not stat.S_ISREG(os.lstat(journal_path).st_mode):
        raise ValueError("journal is not a regular file")
    with open(journal_path, "r") as f:
        journal = json.load(f)
except Exception as e:
    print("meson journal txn-check: cannot read journal %s: %s" % (journal_path, e), file=sys.stderr)
    sys.exit(2)
if (not isinstance(journal, dict) or journal.get("version") != 2
        or (journal.get("txn") is not None
            and not (isinstance(journal.get("txn"), str) and journal.get("txn")))):
    print("meson journal txn-check: journal %s shape invalid" % journal_path, file=sys.stderr)
    sys.exit(2)
txn = journal.get("txn")
if not txn:
    sys.exit(1)
try:
    if not stat.S_ISREG(os.lstat(manifest_path).st_mode):
        sys.exit(1)
    with open(manifest_path, "r") as f:
        manifest = json.load(f)
except SystemExit:
    raise
except FileNotFoundError:
    sys.exit(1)
except Exception as e:
    print("meson journal txn-check: cannot read manifest %s: %s" % (manifest_path, e), file=sys.stderr)
    sys.exit(2)
if not isinstance(manifest, dict):
    print("meson journal txn-check: manifest shape invalid", file=sys.stderr)
    sys.exit(2)
mtxn = manifest.get("meson_txn")
if mtxn is None:
    sys.exit(1)
if (not isinstance(mtxn, dict)
        or not isinstance(mtxn.get("id"), str) or not mtxn.get("id")
        or "\x00" in mtxn.get("id")
        or any(not isinstance(mtxn.get(k), list)
               or not all(isinstance(x, str) and "\x00" not in x
                          for x in mtxn.get(k, []))
               for k in ("committed", "dropped", "gc_backups"))):
    print("meson journal txn-check: manifest meson_txn shape invalid", file=sys.stderr)
    sys.exit(2)
if mtxn["id"] != txn:
    sys.exit(1)
if confirm_durability != "0":
    # Re-confirm the manifest bytes and its directory entry are durable
    # before this journal can be treated as terminal: a matching marker that
    # is merely VISIBLE (its post-rename dir fsync failed) must not license
    # destructive GC or a journal clear.
    try:
        fsync_file_and_dir_chain(manifest_path)
    except OSError as e:
        print("meson journal txn-check: manifest durability unconfirmed: %s" % e, file=sys.stderr)
        sys.exit(2)
for gc_path in mtxn["gc_backups"]:
    print(gc_path)
' "$1" "$MANIFEST_FILE" "$confirm_durability"
}

_meson_plan_journal_recover() {
    # Crash recovery for a leftover journal (see staging contract).
    # Locking (R70-08): this function is lock-acquiring and nested-safe.
    # It takes manifest_lock FIRST (depth++ when the caller already
    # holds run_manifest_operation/manifest_lock -- see manifest_lock's
    # depth counter, so no second holder is ever spawned) and (re)reads
    # ALL journal state under that lock; the under-lock read is the only
    # authoritative one. A pre-lock staged snapshot acted on after a
    # lock wait would drop the backups + journal of a journal that has
    # since flipped to attempted (the holder marks, installs, then the
    # stale staged-drop deletes the bound ORIGINAL backup), and a
    # pre-lock "absent" snapshot misses a journal created during the
    # wait entirely. Lock failure is rc1 and retains everything; every
    # path after a successful acquire unlocks exactly once. Dry-run is
    # the top guard exception: warn-only, no lock, no mutation.
    # No journal (under the lock) -> rc0. Staged -> drop its backups and
    # clear the journal. Classified -> delegate to the classify commit
    # (which consumes recorded outcomes, takes its own nested-safe lock
    # and works cross-process from the journal alone) while still holding
    # this function's lock depth. Attempted (no outcome recorded) ->
    # REFUSE rc1 retaining everything, unless the operator attests with
    # CROS_ENABLEMENT_MESON_JOURNAL_FORCE_CLASSIFY=1 (loud warn, then a
    # live classify-record + classify commit); automatic recovery never
    # live-classifies an attempted journal.
    # Primary parse failure retains the journal and returns rc1; the
    # staged-drop path's backup listing failure (`|| true`) instead
    # clears the journal rc0, leaking those backups as harmless orphans
    # (destinations untouched in staged state).
    # Durability barrier: after the under-lock parse and BEFORE the terminal
    # check or any state action, the current journal bytes + every ancestor
    # directory entry are fsynced. Failure retains journal+backups and returns
    # rc1: a journal that is visible but whose last transition was never
    # confirmed durable may revert, so it must never license install-drop/GC.
    # Terminal replay re-confirms the manifest barrier itself (terminal_gc);
    # a clear failure is NEVER treated as cleared, and GC only runs after a
    # successful clear. Only terminal cleanup whose landed batch is proven
    # durable may leave a journal behind and still report success (commit).
    local journal_path=""
    journal_path="$(_meson_plan_journal_path)"
    if [ "${DRY_RUN:-0}" = "1" ]; then
        if [ -e "$journal_path" ] || [ -L "$journal_path" ]; then
            log_warn "Pending meson plan journal at $journal_path would be recovered (dry-run: no changes made)"
        fi
        return 0
    fi
    local lock_rc=0
    manifest_lock || lock_rc=$?
    if [ "$lock_rc" -ne 0 ]; then
        log_error "Could not take the manifest lock to recover meson plan journal at $journal_path; journal and staged backups retained"
        return 1
    fi
    if [ ! -e "$journal_path" ] && [ ! -L "$journal_path" ]; then
        manifest_unlock
        return 0
    fi
    local journal_info="" journal_state=""
    if ! journal_info="$(_meson_plan_journal_info "$journal_path" 2> /dev/null)"; then
        log_error "Meson plan journal at $journal_path is corrupt; refusing recovery (journal retained)"
        manifest_unlock
        return 1
    fi
    journal_state="${journal_info%%$'\t'*}"
    # Durability barrier BEFORE any terminal/state action (see comment above).
    local journal_barrier_rc=0
    _meson_plan_journal_barrier "$journal_path" || journal_barrier_rc=$?
    if [ "$journal_barrier_rc" -ne 0 ]; then
        log_error "Could not confirm meson plan journal at $journal_path is durable; refusing recovery (journal and backups retained)"
        manifest_unlock
        return 1
    fi
    # Terminal check FIRST (every state): if this journal's txn already
    # landed in the manifest meson_txn, the batch is done -- execute only
    # the recorded gc deletions, clear journal+stage, delete NO entry
    # backups. Malformed manifest/journal shape retains everything rc1.
    # terminal_gc re-confirms the manifest file+directory barrier; GC runs
    # only AFTER the journal clear succeeded, so a not-yet-durable transition
    # is never treated as cleared.
    local terminal_gc="" terminal_rc=0
    terminal_gc="$(_meson_plan_journal_terminal_gc "$journal_path")" || terminal_rc=$?
    case "$terminal_rc" in
        0)
            if ! _meson_plan_clear_journal; then
                log_error "Could not clear terminal meson plan journal at $journal_path; refusing GC (journal retained, entry backups untouched)"
                manifest_unlock
                return 1
            fi
            _meson_plan_clear_stage
            manifest_unlock
            local terminal_gc_path=""
            if [ -n "$terminal_gc" ]; then
                printf '%s\n' "$terminal_gc" | while IFS= read -r terminal_gc_path || [ -n "$terminal_gc_path" ]; do
                    [ -n "$terminal_gc_path" ] || continue
                    _remove_created_backup_orphan "$terminal_gc_path" "meson-journal-recovery"
                done
            fi
            log_info "Terminal meson plan journal at $journal_path (batch already landed in manifest meson_txn); gc only, no entry backups deleted"
            return 0
            ;;
        1) ;; # not terminal: fall through to state handling below
        *)
            log_error "Meson plan journal at $journal_path terminal check failed (malformed manifest/journal shape or unconfirmed manifest durability); refusing recovery (journal and backups retained)"
            manifest_unlock
            return 1
            ;;
    esac
    if [ "$journal_state" = "attempted" ]; then
        if [ "${CROS_ENABLEMENT_MESON_JOURNAL_FORCE_CLASSIFY:-0}" != "1" ]; then
            log_error "Meson plan journal at $journal_path is attempted (crash before outcome recorded); refusing auto-recovery (journal and backups retained; inspect manually, or set CROS_ENABLEMENT_MESON_JOURNAL_FORCE_CLASSIFY=1 to attest a live classification)"
            manifest_unlock
            return 1
        fi
        log_warn "FORCE classify: operator-attested live classification of attempted meson plan journal at $journal_path (CROS_ENABLEMENT_MESON_JOURNAL_FORCE_CLASSIFY=1 set)"
        local force_classify_rc=0
        backup_meson_install_plan_classify_record || force_classify_rc=$?
        if [ "$force_classify_rc" -ne 0 ]; then
            log_error "Forced classify-record failed for journal at $journal_path; journal retained"
            manifest_unlock
            return 1
        fi
        # Fall through: journal is now classified, delegate below.
    fi
    if [ "$journal_state" = "attempted" ] || [ "$journal_state" = "classified" ]; then
        # Recovery success means the pending journal was FULLY processed, not
        # merely that the batch landed: --require-clear makes a failed
        # unlink/dir-fsync a hard rc1, matching the terminal-match branch.
        # The leftover terminal journal is still safe to replay later; direct
        # install callers keep their warn+success terminal-cleanup contract.
        local recover_commit_rc=0
        backup_meson_install_plan_commit --classify --require-clear || recover_commit_rc=$?
        if [ "$recover_commit_rc" -eq 0 ] \
            && { [ -e "$journal_path" ] || [ -L "$journal_path" ]; }; then
            log_error "Meson plan journal recovery committed the batch but journal $journal_path is still present (clear not confirmed); refusing recovery"
            recover_commit_rc=1
        fi
        manifest_unlock
        if [ "$recover_commit_rc" -ne 0 ]; then
            log_error "Meson plan journal recovery (classify commit + confirmed clear) failed for journal at $journal_path; journal retained"
            return 1
        fi
        return 0
    fi
    if [ "$journal_state" != "staged" ]; then
        log_error "Meson plan journal at $journal_path has unknown state '$journal_state'; refusing recovery"
        manifest_unlock
        return 1
    fi
    # Staged (re-read under the lock above): collect backups, clear the
    # journal + stage under the lock, then delete the backups after
    # unlocking (a caller-held operation lock, when present, still
    # covers the deletions via the remaining depth). A clear failure
    # retains the journal AND its backups and refuses rc1: never treat an
    # unconfirmed clear as dropped.
    local journal_backups=""
    journal_backups="$(_meson_plan_journal_backups "$journal_path" 2> /dev/null || true)"
    if ! _meson_plan_clear_journal; then
        log_error "Could not clear staged meson plan journal at $journal_path; refusing to delete its backups (journal and backups retained)"
        manifest_unlock
        return 1
    fi
    _meson_plan_clear_stage
    manifest_unlock
    local journal_backup=""
    if [ -n "$journal_backups" ]; then
        printf '%s\n' "$journal_backups" | while IFS= read -r journal_backup || [ -n "$journal_backup" ]; do
            [ -n "$journal_backup" ] || continue
            _remove_created_backup_orphan "$journal_backup" "meson-journal-recovery"
        done
    fi
    log_info "Dropped staged meson plan journal at $journal_path (install was never attempted)"
    return 0
}

backup_meson_install_plan_commit() {
    # Commits a staged meson install plan (see backup_meson_install_plan for
    # the journal lifecycle). Outcome consumption by journal state (both
    # modes): classified consumes the recorded classify-record outcomes
    # (deployed include, undeployed skip + backup GC; never a live
    # re-snapshot). Staged + plain commits all (direct-caller compat);
    # staged + --classify refuses rc1. Attempted + plain is the caller-
    # asserts-success path (fingerprint rc0): txn is persisted first
    # (ensure_txn), then all not-tracked entries commit. Attempted +
    # --classify refuses rc1 retain (no outcome recorded; recovery's force
    # path classify-records first, landing in the classified row). The
    # batch writes meson_txn atomically with the records, so a post-batch
    # crash replays terminally (COMMITTED 0 + gc list) instead of
    # reprocessing. Tracked-skip in every mode keeps a backup already
    # bound by an existing record.
    # Source: the journal when one exists (component taken from it when
    # this process has no stage globals, so recovery works cross-process),
    # else the in-memory stage file. Takes manifest_lock (nested-safe when
    # the caller already holds run_manifest_operation) and re-reads the
    # manifest inside it. Every transaction write here is STRICT: journal
    # txn persistence, the atomic manifest batch and the terminal replay
    # barrier propagate file/dir fsync errors; a visible rename whose
    # post-rename dir-chain fsync failed is durability-unknown, so the batch
    # is NOT reported committed, its GC list is NOT executed, and journal +
    # backups are retained for a later recovery that re-confirms durability.
    # On success the journal (strict rm + ancestor fsync), stage file and
    # globals are cleared. A clear failure after the DURABLE batch landed is
    # safe-retryable terminal cleanup for a DIRECT successful install: it
    # warns, keeps the journal for terminal replay, and still reports success.
    # Recovery callers pass --require-clear because a recovery that claims
    # success must have fully cleared the journal (unlink + dir fsync); with
    # that flag a clear failure is rc1 (journal retained, terminal replay
    # still safe on the next attempt). On a PRE-BATCH failure a journal-bearing
    # commit retains journal, stage file and globals for a same-process or
    # cross-process retry; a post-batch clear failure keeps the journal (the
    # retry source) and clears the in-memory stage. The dry-run early return validates
    # the stage JSON shape (must parse to a list), touches no journal, and
    # writes nothing. Skipped-target backup deletions run AFTER
    # manifest_unlock, so the production caller MUST hold
    # run_manifest_operation across the commit to exclude concurrent
    # rollback/install races on those paths.
    local commit_mode="all" component="" require_clear=0
    local commit_arg=""
    for commit_arg in "$@"; do
        case "$commit_arg" in
            --classify | classify) commit_mode="classify" ;;
            --all | all) commit_mode="all" ;;
            --require-clear | require-clear) require_clear=1 ;;
            *) component="$commit_arg" ;;
        esac
    done
    component="${component:-${_MESON_PLAN_STAGE_COMPONENT:-}}"
    local journal_path=""
    journal_path="$(_meson_plan_journal_path)"
    local journal_existed=0
    if [ -e "$journal_path" ] || [ -L "$journal_path" ]; then
        journal_existed=1
    fi
    if [ "${DRY_RUN:-0}" != "1" ] && [ "$journal_existed" = "0" ] \
        && { [ -z "${_MESON_PLAN_STAGE_FILE:-}" ] || [ ! -f "$_MESON_PLAN_STAGE_FILE" ]; }; then
        log_error "No staged meson install plan to commit for ${component:-<unknown>}; refusing to commit"
        return 1
    fi
    if [ "${DRY_RUN:-0}" = "1" ] \
        && { [ -z "${_MESON_PLAN_STAGE_FILE:-}" ] || [ ! -f "$_MESON_PLAN_STAGE_FILE" ]; }; then
        log_error "No staged meson install plan to commit for ${component:-<unknown>}; refusing to commit"
        return 1
    fi
    local entries_source=""
    if [ "$journal_existed" = "1" ]; then
        entries_source="$journal_path"
        if [ -z "$component" ]; then
            local journal_info=""
            if ! journal_info="$(_meson_plan_journal_info "$journal_path" 2> /dev/null)"; then
                log_error "Meson plan journal at $journal_path is corrupt; refusing to commit (journal retained)"
                return 1
            fi
            component="${journal_info##*$'\t'}"
        fi
    else
        entries_source="${_MESON_PLAN_STAGE_FILE:-}"
    fi
    if [ "${DRY_RUN:-0}" = "1" ]; then
        # Dry-run still validates the stage shape (JSON list) so a corrupt
        # stage is reported rc1 instead of a false preview success.
        local dry_stage_rc=0
        python3 -c '
# R70_FINAL_DRY_STAGE
import json, sys
try:
    with open(sys.argv[1], "r") as f:
        stage_data = json.load(f)
except Exception as e:
    print("meson stage commit (dry-run): invalid stage %s: %s" % (sys.argv[1], e), file=sys.stderr)
    sys.exit(1)
if not isinstance(stage_data, list):
    print("meson stage commit (dry-run): stage %s is not a list" % sys.argv[1], file=sys.stderr)
    sys.exit(1)
' "$_MESON_PLAN_STAGE_FILE" || dry_stage_rc=$?
        if [ "$dry_stage_rc" -ne 0 ]; then
            log_error "Staged meson install plan for $component is corrupt; refusing dry-run commit"
            _meson_plan_clear_stage
            return 1
        fi
        log_dryrun "Would commit staged meson install plan records for $component (no manifest writes in dry-run)"
        _meson_plan_clear_stage
        return 0
    fi
    # Persist the journal txn before the batch (state unchanged): the
    # batch writes it into meson_txn atomically with the records, which
    # is what makes a post-batch crash terminal-replayable.
    if [ "$journal_existed" = "1" ]; then
        local ensure_rc=0
        _meson_plan_journal_ensure_txn || ensure_rc=$?
        if [ "$ensure_rc" -ne 0 ]; then
            log_error "Could not persist txn into meson plan journal at $journal_path; refusing to commit (journal retained)"
            return 1
        fi
    fi
    local lock_rc=0
    manifest_lock || lock_rc=$?
    if [ "$lock_rc" -ne 0 ]; then
        if [ "$journal_existed" = "1" ]; then
            log_error "Could not take the manifest lock to commit the staged meson install plan for $component; journal retained at $journal_path for recovery (stage file and globals retained)"
        else
            log_error "Could not take the manifest lock to commit the staged meson install plan for $component; staged backups remain on disk unclaimed"
            _meson_plan_clear_stage
        fi
        return 1
    fi
    if ! manifest_load; then
        manifest_unlock
        if [ "$journal_existed" = "1" ]; then
            log_error "Manifest at $MANIFEST_FILE is corrupt/invalid; cannot commit the staged meson install plan for $component; journal retained at $journal_path for recovery (stage file and globals retained)"
        else
            log_error "Manifest at $MANIFEST_FILE is corrupt/invalid; cannot commit the staged meson install plan for $component; staged backups remain on disk unclaimed"
            _meson_plan_clear_stage
        fi
        return 1
    fi
    if ! sudo mkdir -p "$MANIFEST_DIR"; then
        manifest_unlock
        if [ "$journal_existed" = "1" ]; then
            log_error "Could not create the manifest directory to commit the staged meson install plan for $component; journal retained at $journal_path for recovery (stage file and globals retained)"
        else
            log_error "Could not create the manifest directory to commit the staged meson install plan for $component; staged backups remain on disk unclaimed"
            _meson_plan_clear_stage
        fi
        return 1
    fi
    local allowed_prefixes
    allowed_prefixes="${CROS_ENABLEMENT_ALLOWED_PREFIXES:-/etc/ /usr/ /lib/ /lib64/ /opt/ /var/lib/fprint/}"
    local write_rc=0 batch_output=""
    batch_output="$(sudo python3 -c "$_MESON_TXN_DURABILITY_PY""$_BACKUP_RESOLVER_PY"'# R70_PHASE2_BATCH
import datetime, fnmatch, hashlib, json, secrets, stat, sys, os
mp, stage_path, comp = sys.argv[1:4]
allowed_prefixes = tuple(sys.argv[4].split()) if len(sys.argv) > 4 else ()
commit_mode = sys.argv[5] if len(sys.argv) > 5 else "all"
backup_base = sys.argv[6] if len(sys.argv) > 6 else ""
if os.path.exists(mp):
    with open(mp, "r") as f:
        data = json.load(f)
else:
    data = {"version": "2.0", "records": [], "services": [], "groups": []}
data.setdefault("version", "2.0")
data.setdefault("records", [])
data.setdefault("services", [])
data.setdefault("groups", [])
def scope_key(t):
    if not isinstance(t, str) or not t:
        return None
    lex = os.path.normpath(t)
    if os.path.basename(lex) in ("", "/"):
        return os.path.realpath(lex)
    return os.path.join(os.path.realpath(os.path.dirname(lex) or "/"),
                        os.path.basename(lex))

def fail_stage(reason):
    print("meson stage commit: invalid stage %s: %s" % (stage_path, reason), file=sys.stderr)
    sys.exit(1)

# PROTECTED14 + boundary-aware prefix_match mirror the parser/rollback
# scope predicate (keep the copies in sync); the batch re-validates every
# staged entry against them before any write.
PROTECTED14 = {"/", "/etc", "/usr", "/var", "/bin", "/sbin", "/lib", "/lib64", "/home", "/root", "/usr/bin", "/usr/sbin", "/usr/lib", "/usr/lib64"}

def prefix_match(cand, patterns):
    for p in patterns:
        cp = os.path.realpath(p).rstrip("/") + "/"
        if cand == cp.rstrip("/") or cand.startswith(cp):
            return True
    for p in patterns:
        if "*" in p or "?" in p or "[" in p:
            if fnmatch.fnmatch(cand, p):
                return True
    return False

def in_scope(cand):
    return prefix_match(cand, allowed_prefixes)

if commit_mode not in ("all", "classify"):
    fail_stage("unknown commit mode: %r" % (commit_mode,))

# Fail closed on a corrupt stage: never swallow it to an empty list (that
# would silently commit zero records after a successful install) and never
# reach atomic_write_json with an unvalidated stage.
try:
    if not stat.S_ISREG(os.lstat(stage_path).st_mode):
        fail_stage("source is not a regular file")
    with open(stage_path, "r") as f:
        source_data = json.load(f)
except SystemExit:
    raise
except Exception as e:
    fail_stage("cannot parse JSON: %s" % e)
journal_state = None
journal_txn = None
if isinstance(source_data, dict):
    if (source_data.get("version") != 2
            or source_data.get("state") not in ("staged", "attempted", "classified")
            or not isinstance(source_data.get("entries"), list)
            or (source_data.get("txn") is not None
                and not (isinstance(source_data.get("txn"), str) and source_data.get("txn")))):
        fail_stage("journal shape invalid")
    staged = source_data["entries"]
    journal_state = source_data["state"]
    journal_txn = source_data.get("txn")
    if not comp and isinstance(source_data.get("component"), str):
        comp = source_data["component"]
elif isinstance(source_data, list):
    staged = source_data
else:
    fail_stage("top-level stage value is not a list or journal object")
if journal_state is None and commit_mode == "classify":
    fail_stage("stage-file-only source has no recorded outcome; classify_record requires a journal")
existing = set()
existing_backups = {}
for rec in data["records"]:
    if isinstance(rec, dict):
        k = scope_key(rec.get("target"))
        if k is not None:
            existing.add(k)
            rec_backup = rec.get("backup")
            if isinstance(rec_backup, str) and rec_backup:
                existing_backups.setdefault(k, set()).add(rec_backup)
# Manifest meson_txn shape (validator enforces at load; batch re-checks
# the raw file fail-closed): present-but-malformed is a hard stop, never
# silently treated as absent. A matching journal txn is TERMINAL REPLAY only
# after a strict manifest file+dir-chain durability re-confirmation: the
# batch already landed atomically with this txn, so print COMMITTED 0 plus
# the recorded gc_backups and exit without writing -- the shell deletes the
# gc list (containment-guarded) and clears the journal. A confirmation
# failure exits 1 so no GC/clear happens on a merely visible marker.
mtxn = data.get("meson_txn")
manifest_txn_id = None
if mtxn is not None:
    if (not isinstance(mtxn, dict)
            or not isinstance(mtxn.get("id"), str) or not mtxn.get("id")
            or "\x00" in mtxn.get("id")
            or any(not isinstance(mtxn.get(k), list)
                   or not all(isinstance(x, str) and "\x00" not in x
                              for x in mtxn.get(k, []))
                   for k in ("committed", "dropped", "gc_backups"))):
        fail_stage("manifest meson_txn shape invalid")
    manifest_txn_id = mtxn["id"]
if journal_txn and manifest_txn_id == journal_txn:
    # Terminal replay: the matching marker alone is NOT enough. The manifest
    # file bytes and its directory entry must be durable NOW; a visible but
    # unconfirmed rename (post-rename dir fsync previously failed) must not
    # license the caller GC + journal clear. Strict fsync error -> nothing
    # is printed on stdout, the batch exits 1, and journal/backups stay.
    try:
        fsync_file_and_dir_chain(mp)
    except OSError as e:
        print("meson stage commit: terminal manifest durability unconfirmed: %s" % e, file=sys.stderr)
        sys.exit(1)
    print("COMMITTED 0")
    for gc_path in mtxn.get("gc_backups", []):
        print(gc_path)
    sys.exit(0)
batch_txn = journal_txn or secrets.token_hex(16)
ts = datetime.datetime.now().strftime("%Y-%m-%d %H:%M:%S")
committed = 0
committed_targets = []
dropped_targets = []
skipped_backups = []
for entry in staged:
    if not isinstance(entry, dict):
        fail_stage("entry is not an object: %r" % (entry,))
    target = entry.get("target")
    if (not isinstance(target, str) or not target or "\x00" in target
            or not os.path.isabs(target)
            or target != os.path.normpath(target) or target.startswith("//")):
        fail_stage("entry target is not a canonical absolute path: %r" % (target,))
    was_existing = entry.get("was_existing")
    if not isinstance(was_existing, bool):
        fail_stage("entry was_existing is not a boolean for %s: %r" % (target, was_existing))
    if "backup" in entry:
        entry_backup = entry.get("backup")
        if entry_backup is not None and not (isinstance(entry_backup, str)
                and os.path.isabs(entry_backup) and "\x00" not in entry_backup):
            fail_stage("entry backup is not an absolute path or null for %s: %r" % (target, entry_backup))
    lex = os.path.normpath(target)
    key = scope_key(target)
    if lex in PROTECTED14 or key in PROTECTED14:
        fail_stage("entry target is protected: %s" % (target,))
    if key is None or not in_scope(key):
        fail_stage("entry target is outside the rollback allowlist: %s" % (target,))
    backup = entry.get("backup")
    has_backup = isinstance(backup, str) and bool(backup) and os.path.isabs(backup) and "\x00" not in backup
    if key in existing:
        # Tracked skip (ALL modes): a staged backup already bound by an
        # existing record is NEVER queued for deletion -- a plain-commit
        # retry after a landed batch (or classify recovery after a
        # post-batch crash) must keep the bound backup the record now
        # references. Any other staged backup is a duplicate and deleted.
        if has_backup and backup not in existing_backups.get(key, set()):
            skipped_backups.append(backup)
        dropped_targets.append(target)
        continue
    # Outcome consumption by journal state (both modes): classified uses
    # recorded outcomes and NEVER live re-snapshots; staged/attempted +
    # classify refuses (recovery classify-records first, possibly forced);
    # stage-file-only classify refuses upfront (no journal, no outcome).
    if journal_state == "classified":
        outcome = entry.get("outcome")
        if (not isinstance(outcome, dict)
                or outcome.get("result") not in ("deployed", "undeployed")
                or not isinstance(outcome.get("post"), dict)):
            fail_stage("entry outcome invalid for %s" % (target,))
        if outcome["result"] == "undeployed":
            if has_backup:
                skipped_backups.append(backup)
            dropped_targets.append(target)
            continue
    elif journal_state in ("staged", "attempted") and commit_mode == "classify":
        fail_stage("journal state %s has no recorded outcome for %s; classify_record first (recovery force path excepted)" % (journal_state, target))
    if has_backup and not bound_backup_ok(backup, target):
        fail_stage("entry backup is not bound-valid for %s: %s" % (target, backup))
    record = {
        "target": target,
        "component": comp,
        "was_existing": was_existing,
        "installed_at": ts,
    }
    if has_backup:
        record["backup"] = backup
    data["records"].append(record)
    committed += 1
    committed_targets.append(target)
    existing.add(key)
    if has_backup:
        existing_backups.setdefault(key, set()).add(backup)
data["meson_txn"] = {
    "id": batch_txn,
    "committed": committed_targets,
    "dropped": dropped_targets,
    "gc_backups": list(skipped_backups),
}
atomic_write_json(mp, data)
print("COMMITTED %d" % committed)
for path in skipped_backups:
    print(path)
' "$MANIFEST_FILE" "$entries_source" "$component" "$allowed_prefixes" "$commit_mode" "$BACKUP_BASE_DIR")" || write_rc=$?
    manifest_unlock
    # Batch stdout protocol: first line "COMMITTED <n>" (records appended),
    # remaining lines are skipped-backup paths to delete. A failed batch
    # prints nothing (its prints follow the atomic write), so the failure
    # handling below is unchanged.
    local committed_count=0 skipped_backups=""
    if [ -n "$batch_output" ]; then
        local committed_line=""
        IFS= read -r committed_line <<< "$batch_output" || true
        case "$committed_line" in
            "COMMITTED "*)
                committed_count="${committed_line#COMMITTED }"
                case "$committed_count" in
                    '' | *[!0-9]*) committed_count=0 ;;
                esac
                skipped_backups="${batch_output#*$'\n'}"
                if [ "$skipped_backups" = "$batch_output" ]; then
                    skipped_backups=""
                fi
                ;;
            *)
                skipped_backups="$batch_output"
                ;;
        esac
    fi
    local skipped_backup=""
    if [ -n "$skipped_backups" ]; then
        printf '%s\n' "$skipped_backups" | while IFS= read -r skipped_backup || [ -n "$skipped_backup" ]; do
            [ -n "$skipped_backup" ] || continue
            _remove_created_backup_orphan "$skipped_backup" "$component"
        done
    fi
    if [ "$write_rc" -ne 0 ]; then
        if [ "$journal_existed" = "1" ]; then
            log_error "Meson install plan commit failed for $component (rc=$write_rc): journal retained at $journal_path for recovery (stage file and globals retained for retry)"
        else
            log_error "Meson install plan commit failed for $component (rc=$write_rc): files installed but rollback records not committed; staged backups remain on disk unclaimed"
            _meson_plan_clear_stage
        fi
        return 1
    fi
    # SAFE-RETRYABLE terminal cleanup: the batch reported success only after
    # its strict manifest file+dir-chain fsync landed, so the transaction is
    # durably terminal in the manifest. A journal-clear failure here cannot
    # resurrect an untracked install: the leftover journal replays terminally
    # (GC only) on the next operation. A DIRECT successful install keeps the
    # historical warn+success contract; a RECOVERY caller passes
    # --require-clear and gets rc1 instead, because its contract is "the
    # pending journal was fully processed", not merely "the batch landed".
    local clear_rc=0
    _meson_plan_clear_journal || clear_rc=$?
    _meson_plan_clear_stage
    if [ "$clear_rc" -ne 0 ]; then
        if [ "$require_clear" = "1" ]; then
            log_error "Committed meson install plan for $component but could not durably clear journal $journal_path; recovery requires a confirmed clear (journal retained for terminal replay)"
            return 1
        fi
        log_warn "Committed meson install plan for $component but could not durably clear journal $journal_path; journal retained for terminal replay"
    fi
    log_info "Committed $committed_count meson install plan record(s) for $component"
    return 0
}

_get_real_user_backup() {
    # Helper to get real user without sourcing distro.sh (used for user services)
    if [ -n "${SUDO_USER:-}" ] && [ "$SUDO_USER" != "root" ]; then
        echo "$SUDO_USER"
    elif [ -n "${USER:-}" ] && [ "$USER" != "root" ]; then
        echo "$USER"
    else
        echo ""
    fi
}

_MANIFEST_SERVICE_PROBE_VALUE=""

_manifest_probe_service_is_enabled() {
    # $1=scope $2=unit $3=verb $4+=systemctl argv. Strict capture
    # mirroring the EC/keyboard probes: LC_ALL=C, output captured from
    # 2>&1, trimmed, and classified on the EXACT single token. Only
    # (0,enabled) => 1 and (1,disabled|masked|masked-runtime) => 0 are
    # recognized; EVERYTHING else (enabled-runtime, static,
    # alias, indirect, generated, linked*, transient, not-found rc 4,
    # empty, error text, any other rc) is a query failure: log_error
    # and return 1 so the caller refuses to mint an authoritative
    # baseline. The recognized 1/0 travels in
    # _MANIFEST_SERVICE_PROBE_VALUE.
    # Runtime-only enablement (enabled-runtime) is deliberately NOT
    # recognized: no restore path can reproduce it faithfully, because
    # a persistent `enable` on uninstall would outlive the
    # reboot-scoped runtime baseline it purports to restore. Recovery:
    # make the enablement persistent (`systemctl enable <unit>`) or
    # fully disable the unit, then retry. Masked units stay accepted
    # as 0: restoring them runs `disable`, which is a no-op that
    # ignores the mask, preserving both the mask and any wants
    # symlinks; there is no unmask restore path to fabricate.
    local scope="$1" unit="$2" verb="$3"
    shift 3
    local out="" rc=0
    _MANIFEST_SERVICE_PROBE_VALUE=""
    out="$(LC_ALL=C "$@" 2>&1)" || rc=$?
    out="${out#"${out%%[![:space:]]*}"}"
    out="${out%"${out##*[![:space:]]}"}"
    case "$rc:$out" in
        0:enabled)
            _MANIFEST_SERVICE_PROBE_VALUE=1
            return 0
            ;;
        1:disabled | 1:masked | 1:masked-runtime)
            _MANIFEST_SERVICE_PROBE_VALUE=0
            return 0
            ;;
        *)
            log_error "Failed to query $scope-scope unit $unit via systemctl $verb (rc=$rc); refusing to record its service state"
            return 1
            ;;
    esac
}

_manifest_probe_service_is_active() {
    # $1=scope $2=unit $3=verb $4+=systemctl argv. Strict sibling of
    # the is-enabled probe above: only (0,active) => 1 and
    # (3,inactive) => 0 are recognized. EVERYTHING else (failed,
    # activating/deactivating/reloading, rc 4, could-not-be-found
    # text, empty, errors) refuses rc 1: cat just proved the unit
    # exists, so an absent/unknown answer here is a race or query
    # failure, never proof of "inactive".
    local scope="$1" unit="$2" verb="$3"
    shift 3
    local out="" rc=0
    _MANIFEST_SERVICE_PROBE_VALUE=""
    out="$(LC_ALL=C "$@" 2>&1)" || rc=$?
    out="${out#"${out%%[![:space:]]*}"}"
    out="${out%"${out##*[![:space:]]}"}"
    case "$rc:$out" in
        0:active)
            _MANIFEST_SERVICE_PROBE_VALUE=1
            return 0
            ;;
        3:inactive)
            _MANIFEST_SERVICE_PROBE_VALUE=0
            return 0
            ;;
        *)
            log_error "Failed to query $scope-scope unit $unit via systemctl $verb (rc=$rc); refusing to record its service state"
            return 1
            ;;
    esac
}

_manifest_probe_service_cat() {
    # $1=scope $2=unit — strict existence classification shared by the
    # service writer (_manifest_add_service_body) and the live-state
    # probe (_manifest_service_state), so the cat dialect lives in
    # exactly one place. Return codes: 0 = present, 10 = CONFIRMED
    # absent (rc!=0 with exactly one of the exact single-line absent
    # messages, verbatim or ".service"-normalized), 1 = unknown
    # (any other rc/text, embedded newlines, or rc 0 with empty
    # output; log_error-ed like the writer's refusal). For user
    # scope a unit file in a standard user unit path proves presence
    # without a cat probe (the writer's long-standing rule); otherwise
    # --global cat is used. On unknown this logs the writer's exact
    # refusal line, which callers treat as a plain rc 1 failure.
    local scope="$1" unit="$2"
    local is_user=0
    if [ "$scope" = "user" ]; then
        is_user=1
        if [ -f "/etc/systemd/user/$unit" ] || [ -f "/usr/lib/systemd/user/$unit" ]; then
            return 0
        fi
    fi
    local cat_out="" cat_rc=0 unit_norm="$unit"
    case "$unit" in
        *.*) ;;
        *) unit_norm="$unit.service" ;;
    esac
    if [ "$is_user" = "1" ]; then
        cat_out="$(LC_ALL=C systemctl --global cat "$unit" 2>&1)" || cat_rc=$?
    else
        cat_out="$(LC_ALL=C systemctl cat "$unit" 2>&1)" || cat_rc=$?
    fi
    # Trim trailing whitespace/newlines only; an embedded newline
    # survives and so can never equal an absent message below.
    while [ -n "$cat_out" ]; do
        case "$cat_out" in
            *' ' | *$'\t' | *$'\r' | *$'\n') cat_out="${cat_out%?}" ;;
            *) break ;;
        esac
    done
    if [ "$cat_rc" -eq 0 ] && [ -n "$cat_out" ]; then
        return 0
    fi
    if [ "$cat_rc" -ne 0 ] && { [ "$cat_out" = "No files found for $unit." ] \
        || [ "$cat_out" = "Unit $unit could not be found." ] \
        || [ "$cat_out" = "No files found for $unit_norm." ] \
        || [ "$cat_out" = "Unit $unit_norm could not be found." ]; }; then
        return 10
    fi
    log_error "Failed to query $scope-scope unit $unit via systemctl cat (rc=$cat_rc); refusing to record its service state"
    return 1
}

_manifest_service_state() {
    # $1=scope $2=unit — LIVE service-state probe for install-time
    # reconcile/verify (power, #64). Prints exactly one of:
    #   absent                  (confirmed-absent cat forms only)
    #   present:<enabled>:<active>   (each 0/1, strict classifiers)
    # and returns 0. Any unknown answer returns 1 and prints nothing
    # (the strict underlying probes log the refusal), so callers must
    # treat rc!=0 as "state unknown", never as absent/inactive.
    # NOTE the argument order/scope difference from the RECORDED-state
    # reader manifest_service_state <name> <component> [scope] and
    # _manifest_service_record_state: this helper reads the live
    # manager, those read the manifest. Existence/enablement/activity
    # dialect is shared with the writer via _manifest_probe_service_cat
    # and _manifest_probe_service_is_enabled/_is_active.
    local scope="${1:-}" unit="${2:-}"
    case "$scope" in
        system | user) ;;
        *)
            log_error "_manifest_service_state requires an explicit scope of 'system' or 'user' (got '${scope}')"
            return 1
            ;;
    esac
    if [ -z "$unit" ]; then
        log_error "_manifest_service_state requires a non-empty unit name"
        return 1
    fi
    local cat_rc=0
    _manifest_probe_service_cat "$scope" "$unit" || cat_rc=$?
    case "$cat_rc" in
        10)
            printf 'absent\n'
            return 0
            ;;
        0) ;;
        *) return 1 ;;
    esac
    local enabled="" active=""
    if [ "$scope" = "user" ]; then
        _manifest_probe_service_is_enabled user "$unit" is-enabled systemctl --global is-enabled "$unit" || return 1
        enabled="$_MANIFEST_SERVICE_PROBE_VALUE"
        # Mirror the writer's no-bus rule: unresolved owner or a
        # proven uid with no /run/user/<uid> manager means the unit
        # cannot be active; a resolved owner whose uid cannot be
        # queried is unknown (rc 1), never a guessed inactive.
        local real_user="" uid="" uid_rc=0
        real_user="$(_get_real_user_backup)"
        if [ -n "$real_user" ] && [ "$real_user" != "root" ]; then
            uid="$(id -u "$real_user" 2> /dev/null)" || uid_rc=$?
            case "$uid_rc:$uid" in
                0:*[!0-9]* | 0: | [1-9]*)
                    log_error "Failed to query uid for user-scope unit $unit owner $real_user via id -u (rc=$uid_rc); refusing to report its service state"
                    return 1
                    ;;
            esac
            if [ -d "/run/user/$uid" ]; then
                _manifest_probe_service_is_active user "$unit" is-active sudo -u "$real_user" XDG_RUNTIME_DIR="/run/user/$uid" LC_ALL=C systemctl --user is-active "$unit" || return 1
                active="$_MANIFEST_SERVICE_PROBE_VALUE"
            else
                active=0
            fi
        else
            active=0
        fi
    else
        _manifest_probe_service_is_enabled system "$unit" is-enabled systemctl is-enabled "$unit" || return 1
        enabled="$_MANIFEST_SERVICE_PROBE_VALUE"
        _manifest_probe_service_is_active system "$unit" is-active systemctl is-active "$unit" || return 1
        active="$_MANIFEST_SERVICE_PROBE_VALUE"
    fi
    printf 'present:%s:%s\n' "$enabled" "$active"
    return 0
}

_manifest_add_service_body() {
    # Ratified inside the manifest lock: manifest_load() re-reads the latest
    # bytes so the first-wins check in python operates on a fresh snapshot.
    if ! manifest_load; then
        log_error "Manifest at $MANIFEST_FILE is corrupt/invalid; refusing to record service state for $1"
        return 1
    fi
    local is_user=0
    local scope="${3:-}"
    # $4 (record_absent, #64): optional, validated by the wrapper;
    # re-checked here so a direct body call cannot smuggle an invalid
    # value past the probes. `${4-0}` (not `${4:-0}`) distinguishes an
    # UNSET $4 (3-arg legacy callers default to 0; safe under set -u)
    # from an explicitly EMPTY $4, which must hit the rejection below.
    # The flag travels to the python writer via
    # env (below), never via a new argv entry. emit_project_mutated is
    # set for an explicit numeric $4. The EC-only ec-undispatched mode
    # uses a separate flag and keeps record_absent=0. Power always
    # passes 1 and is the only provenance-aware caller, so its records
    # (present or absent) carry project_mutated=false +
    # attempt_pending=false until a verified mutation promotes them.
    # Callers that pass no $4 (EC/keyboard)
    # mint legacy records with NO project_mutated field, preserving
    # their proven=true rollback semantics untouched.
    local record_absent="${4-0}" emit_project_mutated=0 ec_undispatched=0
    if [ "$1:$2:$scope:$record_absent" = c640-battery-limit.service:ec:system:ec-undispatched ]; then
        record_absent=0
        ec_undispatched=1
    elif [ "$#" -ge 4 ]; then
        emit_project_mutated=1
        case "$record_absent" in
            0 | 1) ;;
            *)
                log_error "manifest_add_service record_absent must be 0 or 1 for ${1:-} (got '${record_absent}')"
                return 1
                ;;
        esac
    fi
    # Dedup-first (R73-03): an already-valid record for this exact
    # name+component+scope triple wins WITHOUT re-probing cat or
    # is-enabled/is-active, so a reinstall can never re-capture (or
    # fail on) state the installer itself created — and a valid
    # first record (including a scope_migrated_unverified carrier,
    # which the EC gate handles) is preserved verbatim. rc 2 (probe
    # failure on a loadable manifest) refuses rather than falling
    # through to a re-probe; rc 1 (no record) proceeds to capture.
    # The python writer's dedup remains as a backstop. First-wins is
    # verbatim even for a $4-opt-in retry: a legacy record minted
    # without project_mutated stays legacy-proven (power's own records
    # carry the field from their first mint, so power retries are
    # unaffected).
    local dedup_rc=0
    manifest_has_service "$1" "$2" "$scope" || dedup_rc=$?
    case "$dedup_rc" in
        0) return 0 ;;
        1) ;;
        *)
            log_error "Manifest service probe for $scope-scope unit $1 failed (rc=$dedup_rc); refusing to record its service state"
            return 1
            ;;
    esac
    # R73-03A: the caller states the intended scope explicitly ($3,
    # validated by the wrapper) — never infer it. A same-name unit in
    # the OTHER scope must not capture this record. Existence is still
    # probed in the intended scope only: user -> user unit path or
    # --global cat; system -> plain cat.
    # R73-03A2: a failed probe is NOT the same as a confirmed-absent
    # unit. Only an exact single-line absent message ("No files found
    # for <unit>." / "Unit <unit> could not be found.") is confirmed
    # absent; any other probe failure — another rc/text, embedded
    # newlines, or rc 0 with empty output — is rc 1 with no record, so
    # a transient query error can never masquerade as "no original
    # service to restore". The classification itself lives in
    # _manifest_probe_service_cat (shared with _manifest_service_state):
    # 0=present, 10=confirmed absent, 1=unknown (already log_error-ed
    # with the writer's refusal line there).
    if [ "$scope" = "user" ]; then
        is_user=1
    fi
    local cat_rc=0
    _manifest_probe_service_cat "$scope" "$1" || cat_rc=$?
    local was_present=1 enabled=0 active=0 owner_uid="" owner_user=""
    case "$cat_rc" in
        0) ;;
        10)
            # Confirmed absent. Legacy callers (record_absent=0) keep
            # today's semantics exactly: rc 0, no record. Opt-in
            # callers (power, record_absent=1) mint the #64 baseline
            # record below: was_present=false with was_enabled/
            # was_active false and is-enabled/is-active NOT probed
            # (an absent unit has no such state to query).
            if [ "$record_absent" != "1" ]; then
                return 0
            fi
            was_present=0
            ;;
        *) return 1 ;;
    esac
    if [ "$was_present" = "0" ]; then
        :
    elif [ "$is_user" = "1" ]; then
        _manifest_probe_service_is_enabled user "$1" is-enabled systemctl --global is-enabled "$1" || return 1
        enabled="$_MANIFEST_SERVICE_PROBE_VALUE"
        local real_user
        real_user="$(_get_real_user_backup)"
        if [ -n "$real_user" ] && [ "$real_user" != "root" ]; then
            local uid="" uid_rc=0
            uid="$(id -u "$real_user" 2> /dev/null)" || uid_rc=$?
            # R73-03: a resolved user whose uid cannot be queried is
            # a QUERY FAILURE, not "inactive/unbound": refuse rc 1
            # before any record is written. (The unresolved-user
            # case below is the only no-binding path that proceeds.)
            case "$uid_rc:$uid" in
                0:*[!0-9]* | 0:)
                    log_error "Failed to query uid for user-scope unit $1 owner $real_user via id -u (rc=$uid_rc); refusing to record its service state"
                    return 1
                    ;;
                [1-9]*)
                    log_error "Failed to query uid for user-scope unit $1 owner $real_user via id -u (rc=$uid_rc); refusing to record its service state"
                    return 1
                    ;;
            esac
            # R73-04 owner binding: _get_real_user_backup yields only the
            # NAME, so resolve the uid with the same `id -u` probe the
            # is-active capture below uses. Bind owner_uid/owner_user
            # ONLY when both halves are usable (non-empty user + all-
            # digit uid); the refusal above guarantees that here.
            # System-scope records never reach this branch and never
            # carry owner fields.
            owner_uid="$uid"
            owner_user="$real_user"
            if [ -d "/run/user/$uid" ]; then
                _manifest_probe_service_is_active user "$1" is-active sudo -u "$real_user" XDG_RUNTIME_DIR="/run/user/$uid" LC_ALL=C systemctl --user is-active "$1" || return 1
                active="$_MANIFEST_SERVICE_PROBE_VALUE"
            else
                # No-bus path (kept, deliberate): the owner resolves
                # and its uid is proven, but /run/user/<uid> is
                # absent, so that user's manager is not running and
                # the unit cannot be active in it — was_active=0
                # needs no probe. Same accepted argument as the
                # keyboard probe's manager-not-running case. The
                # owner binding above still applies.
                active=0
            fi
        else
            # Unresolved real_user (empty/root-only env): keep
            # active=0 unbound. No owner can be identified, hence
            # no target user manager exists to probe; the record
            # is written without owner fields (legacy unbound
            # shape pinned by the owner-capture test).
            active=0
        fi
    else
        _manifest_probe_service_is_enabled system "$1" is-enabled systemctl is-enabled "$1" || return 1
        enabled="$_MANIFEST_SERVICE_PROBE_VALUE"
        _manifest_probe_service_is_active system "$1" is-active systemctl is-active "$1" || return 1
        active="$_MANIFEST_SERVICE_PROBE_VALUE"
    fi
    sudo mkdir -p "$MANIFEST_DIR"
    local write_rc=0
    # argv is UNCHANGED (argc=8): the helper is part of the -c script, not an
    # extra argument, so the existing python stubs keep matching. The
    # R73-04 owner pair likewise travels via `sudo env
    # CROS_ENABLEMENT_SERVICE_OWNER_UID=… CROS_ENABLEMENT_SERVICE_OWNER_USER=…`
    # (past sudo so it survives env_reset; the skip-services precedent),
    # NOT via a new argv entry. Both vars are always passed (empty when
    # unbound / system scope) so a stray inherited value can never bind.
    # The #64 provenance pair travels the same way (always passed, so a
    # stray inherited value can never bind): WAS_PRESENT is 0 only for
    # the confirmed-absent opt-in mint, and EMIT_PROJECT_MUTATED is 1
    # exactly when the caller explicitly passed numeric $4 (see above).
    # Opt-in ($4) mints use the STRICT durability fragment (fsync errors
    # propagate: a durability-unknown provenance write must fail the
    # capture, never silently mint); legacy no-$4 mints keep the exact
    # best-effort fragment and byte-identical shape above.
    local atomic_py="$_MANIFEST_ATOMIC_WRITE_PY"
    if [ "$emit_project_mutated" = "1" ] || [ "$ec_undispatched" = "1" ]; then
        atomic_py="$_MESON_TXN_DURABILITY_PY"
    fi
    printf '%s' "$MANIFEST_JSON" | sudo env CROS_ENABLEMENT_SERVICE_OWNER_UID="$owner_uid" CROS_ENABLEMENT_SERVICE_OWNER_USER="$owner_user" CROS_ENABLEMENT_SERVICE_WAS_PRESENT="$was_present" CROS_ENABLEMENT_SERVICE_EMIT_PROJECT_MUTATED="$emit_project_mutated" CROS_ENABLEMENT_EC_UNDISPATCHED="$ec_undispatched" python3 -c "$atomic_py"'import json, sys, os
mp, name, comp, enabled, active, scope = sys.argv[1:7]
data = json.load(sys.stdin)
data.setdefault("version", "2.0")
data.setdefault("records", [])
data.setdefault("services", [])
data.setdefault("groups", [])
if not any(s.get("name") == name and s.get("component") == comp
        and s.get("scope", "system") == scope for s in data["services"]):
    record = {
        "name": name, "component": comp,
        "was_present": os.environ.get("CROS_ENABLEMENT_SERVICE_WAS_PRESENT", "1") == "1",
        "was_enabled": enabled == "1", "was_active": active == "1",
        "scope": scope
    }
    # A new disabled, inactive baseline is proof of no attempted activation
    # only until the first pending intent. Never retrofit this onto legacy
    # records or downgrade a previous authorization on reinstall.
    if (os.environ["CROS_ENABLEMENT_EC_UNDISPATCHED"] == "1"
            and not record["was_enabled"] and not record["was_active"]
            and not any(a["component"] == "ec" and a["name"] in
                        ("battery-full", "battery-full-pending") for a in data.get("actions", []))):
        record["activation_undispatched"] = True
    # #64: only an explicitly $4-opt-in mint (power) carries the
    # unpromoted provenance fields; legacy callers mint no field at
    # all, so rollback keeps their proven=true verb semantics. The
    # attempt journal starts resolved: attempt_pending=false is the
    # NEVER_MUTATED state (no attempt has begun yet).
    if os.environ.get("CROS_ENABLEMENT_SERVICE_EMIT_PROJECT_MUTATED", "0") == "1":
        record["project_mutated"] = False
        record["attempt_pending"] = False
    # R73-04 owner binding: emit owner_uid/owner_user ONLY for a
    # user-scope record whose env pair is complete and well-formed
    # (non-empty user + all-digit uid). Anything else (system scope,
    # unresolved user, malformed pair) omits BOTH fields — a writer
    # never emits a half-bound record. First-wins dedup above is
    # unchanged, so a reinstall by another user never rebinds.
    _owner_uid = os.environ.get("CROS_ENABLEMENT_SERVICE_OWNER_UID", "")
    _owner_user = os.environ.get("CROS_ENABLEMENT_SERVICE_OWNER_USER", "")
    if (scope == "user" and _owner_user and _owner_uid
            and _owner_uid.isascii() and _owner_uid.isdigit()):
        record["owner_uid"] = int(_owner_uid)
        record["owner_user"] = _owner_user
    data["services"].append(record)
atomic_write_json(mp, data)
' "$MANIFEST_FILE" "$1" "$2" "$enabled" "$active" "$scope" || write_rc=$?
    [ "$write_rc" -le 1 ] || write_rc=1
    return "$write_rc"
}

manifest_add_service() {
    # $1=unit $2=component $3=scope [$4=record_absent] — record the
    # enable/active state of a systemd unit at install time so rollback
    # can restore it on uninstall. Scope is REQUIRED and explicit
    # (R73-03A): the caller states the intended scope ("system"/"user")
    # and the writer never infers it from same-name units in the other
    # scope. First record wins PER name+component+scope triple: a
    # reinstall must not overwrite the state captured at the original
    # install, or rollback would undo installer-created state, while
    # the same name in the other scope is a distinct record.
    # EC may pass $4=ec-undispatched for a fresh battery baseline before
    # deploying any hook or attempting to enable the service.
    # Otherwise $4=record_absent (#64) is OPTIONAL and ∈ {0,1} (default 0): with
    # 1, a CONFIRMED-absent unit mints {was_present:false,
    # was_enabled:false, was_active:false, project_mutated:false,
    # attempt_pending:false}
    # instead of rc0/no-record; explicitly passing numeric $4 (either
    # value, present or absent unit) opts the record into the
    # project_mutated/attempt_pending provenance fields. Omitting $4 keeps the exact
    # legacy shape (was_present:true is still emitted for present
    # units; no project_mutated field). See the body for details.
    # Scope (and $4) are validated BEFORE the DRY_RUN return so a dry
    # run cannot bless a call the real writer would refuse.
    # DRY_RUN returns BEFORE the lock so no lock file/sudo call is made.
    case "${3:-}" in
        system | user) ;;
        *)
            log_error "manifest_add_service requires an explicit scope of 'system' or 'user' for ${1:-} (got '${3:-}')"
            return 1
            ;;
    esac
    if [ "$#" -ge 4 ] && [ "$1:$2:$3:$4" != c640-battery-limit.service:ec:system:ec-undispatched ]; then
        case "${4:-}" in
            0 | 1) ;;
            *)
                log_error "manifest_add_service record_absent must be 0 or 1 for ${1:-} (got '${4:-}')"
                return 1
                ;;
        esac
    fi
    [ "${DRY_RUN:-0}" = "1" ] && {
        log_dryrun "Would record service state: $1 scope=$3"
        return 0
    }
    manifest_lock || return 1
    local rc=0
    _manifest_add_service_body "$@" || rc=$?
    manifest_unlock
    return "$rc"
}

_manifest_add_group_body() {
    if ! manifest_load; then
        log_error "Manifest at $MANIFEST_FILE is corrupt/invalid; refusing to record group $2@$1"
        return 1
    fi
    local was_member="${4:-0}"
    if [ "$was_member" != "0" ] && [ "$was_member" != "1" ]; then
        id -nG "$2" 2> /dev/null | tr ' ' '\n' | grep -qx "$1" && was_member=1 || was_member=0
    fi
    # $5=mark_added (0/1): per-install evidence that THIS attempt re-added the
    # user after an earlier true snapshot (admin removed membership while the
    # component was still installed). Anything else is treated as 0.
    local mark_added="${5:-0}"
    case "$mark_added" in
        0 | 1) ;;
        *) mark_added=0 ;;
    esac
    sudo mkdir -p "$MANIFEST_DIR"
    local write_rc=0
    # argc=8 (python3 -c SCRIPT mp group user comp member mark): still matches
    # block_group_manifest_write (argc>=7 + was_member marker) for T1/T6.
    printf '%s' "$MANIFEST_JSON" | sudo python3 -c "$_MANIFEST_ATOMIC_WRITE_PY"'import json, sys, os
mp, group, user, comp, member, mark = sys.argv[1:7]
data = json.load(sys.stdin)
data.setdefault("version", "2.0")
data.setdefault("records", [])
data.setdefault("services", [])
data.setdefault("groups", [])
existing = [g for g in data["groups"]
            if g.get("group") == group and g.get("user") == user and g.get("component") == comp]
if existing:
    # first-wins: was_member and any existing value are NEVER changed. Only ADD
    # the new evidence when the original snapshot was true and this attempt
    # really re-added the user; an original false is already proof by itself.
    if mark == "1" and all(g.get("was_member") is True for g in existing):
        for g in existing:
            g["added_by_project"] = True
else:
    data["groups"].append({
        "group": group, "user": user, "component": comp,
        "was_member": member == "1",
        "added_by_project": mark == "1",
    })
atomic_write_json(mp, data)
' "$MANIFEST_FILE" "$1" "$2" "$3" "$was_member" "$mark_added" || write_rc=$?
    [ "$write_rc" -le 1 ] || write_rc=1
    return "$write_rc"
}

manifest_add_group() {
    # $1=group $2=user $3=component [$4=was_member override: 0/1]
    # [$5=mark_added override: 0/1] — record whether the user was already a
    # member of the group BEFORE we added them (snapshot it before usermod), so
    # uninstall only removes memberships we created. First record wins: a
    # reinstall must not overwrite the membership state captured at the
    # original install. mark_added stores per-install evidence (only when the
    # original was_member is true); it is cleared by manifest_clear_group_added
    # if this attempt's usermod fails.
    [ -z "$2" ] || [ "$2" = "root" ] && return 0
    [ "${DRY_RUN:-0}" = "1" ] && {
        log_dryrun "Would record group: $2@$1"
        return 0
    }
    manifest_lock || return 1
    local rc=0
    _manifest_add_group_body "$@" || rc=$?
    manifest_unlock
    return "$rc"
}

# Re-review #13 (P2 CONDITIONAL PERMISSION LIFECYCLE): if usermod -aG fails
# AFTER we persisted an added_by_project flag, clear ONLY that flag. The
# original first-wins record (and its was_member) is never removed here (T6).
# The script carries the unique # GROUP_ADDED_FLAG_CLEAR marker for precise
# fault injection; argc=6 and neither was_member nor GROUP_CONSUME_ALL appears
# in the script, so no existing writer-fault stub intercepts it.
_clear_group_added_body() {
    if ! manifest_load; then
        log_error "Manifest at $MANIFEST_FILE is corrupt/invalid; refusing to clear group-added evidence for $2@$1"
        return 1
    fi
    printf '%s' "$MANIFEST_JSON" | sudo python3 -c "$_MANIFEST_ATOMIC_WRITE_PY"'# GROUP_ADDED_FLAG_CLEAR
import json, sys, os
mp, group, user, comp = sys.argv[1:5]
data = json.load(sys.stdin)
data.setdefault("groups", [])
changed = False
for g in data["groups"]:
    if (g.get("group") == group and g.get("user") == user and g.get("component") == comp
            and g.get("added_by_project") is True):
        g["added_by_project"] = False
        changed = True
if changed:
    atomic_write_json(mp, data)
' "$MANIFEST_FILE" "$1" "$2" "$3"
}

manifest_clear_group_added() {
    # $1=group $2=user $3=component — clear per-install added evidence only
    # after a FAILED usermod. DRY_RUN and a missing manifest are no-ops.
    [ "${DRY_RUN:-0}" = "1" ] && return 0
    [ -f "$MANIFEST_FILE" ] || return 0
    manifest_lock || return 1
    local rc=0
    _clear_group_added_body "$@" || rc=$?
    manifest_unlock
    return "$rc"
}

_manifest_remove_group_body() {
    # Held under the lock: python's own json.load() therefore sees the same
    # stable bytes that the manifest_load() gate validated.
    if ! manifest_load; then
        log_error "Manifest at $MANIFEST_FILE is corrupt/invalid; refusing to remove group record $2@$1"
        return 1
    fi
    sudo python3 -c "$_MANIFEST_ATOMIC_WRITE_PY"'import json, sys, os
mp, group, user, comp = sys.argv[1:5]
if not os.path.exists(mp):
    sys.exit(0)
d = json.load(open(mp))
d.setdefault("groups", [])
before = len(d["groups"])
d["groups"] = [g for g in d["groups"]
               if not (g.get("group") == group and g.get("user") == user
                       and g.get("component") == comp)]
if len(d["groups"]) == before:
    sys.exit(0)          # no matching record: do not rewrite the file at all
atomic_write_json(mp, d)
' "$MANIFEST_FILE" "$1" "$2" "$3"
}

manifest_remove_group() {
    # $1=group $2=user $3=component — remove EXACTLY one group record with a
    # precise list filter + atomic os.replace (never sed/text substitution), so
    # records of other users/components and all records/services stay intact.
    # Shared by the install rollback path (undo a record we just wrote when
    # usermod failed); the uninstall consumer uses manifest_remove_group_all().
    [ "${DRY_RUN:-0}" = "1" ] && return 0
    [ -f "$MANIFEST_FILE" ] || return 0
    manifest_lock || return 1
    local rc=0
    _manifest_remove_group_body "$@" || rc=$?
    manifest_unlock
    return "$rc"
}

_manifest_remove_group_all_body() {
    # Held under the reentrant manifest lock. Unlike manifest_remove_group()
    # this consumes EVERY component record for the same (group,user): once the
    # membership has actually been removed, a sibling's stale true/false record
    # must not survive to mislead a later uninstall pass.
    if ! manifest_load; then
        log_error "Manifest at $MANIFEST_FILE is corrupt/invalid; refusing to remove group records for $2@$1"
        return 1
    fi
    # argc=5 (python3 -c SCRIPT mp group user): same unique-temp + fsync +
    # os.replace path as every other manifest writer, argv below stub thresholds.
    sudo python3 -c "$_MANIFEST_ATOMIC_WRITE_PY"'# GROUP_CONSUME_ALL
import json, sys, os
mp, group, user = sys.argv[1:4]
if not os.path.exists(mp):
    sys.exit(0)
d = json.load(open(mp))
d.setdefault("groups", [])
before = len(d["groups"])
d["groups"] = [g for g in d["groups"]
               if not (g.get("group") == group and g.get("user") == user)]
if len(d["groups"]) == before:
    sys.exit(0)              # nothing matched: do not rewrite at all
atomic_write_json(mp, d)
' "$MANIFEST_FILE" "$1" "$2"
}

manifest_remove_group_all() {
    # $1=group $2=user — consume all component records for this pair, but ONLY
    # after a successful gpasswd -d. Same lock + unique-temp + os.replace path
    # as manifest_remove_group; no second lock primitive is introduced.
    [ "${DRY_RUN:-0}" = "1" ] && return 0
    [ -f "$MANIFEST_FILE" ] || return 0
    manifest_lock || return 1
    local rc=0
    _manifest_remove_group_all_body "$@" || rc=$?
    manifest_unlock
    return "$rc"
}

_ensure_group_membership_body() {
    # Held under the manifest lock for its ENTIRE duration: the membership
    # snapshot, the first-wins gate, the group record and the usermod (plus its
    # cleanup) form one transaction. Returning with the lock still held is the
    # caller wrapper's responsibility via a single manifest_unlock().
    local group="$1" user="$2" component="$3"

    # (1) Snapshot the PRE-install state before any side effect.
    local was_member=0
    id -nG "$user" 2> /dev/null | tr ' ' '\n' | grep -qx "$group" && was_member=1 || was_member=0

    # (2) Probe for an existing record BEFORE writing. first-wins: a record
    # created by an earlier install must never be removed by a later failure.
    local probe_rc=0 had_record=0
    manifest_has_group "$group" "$user" "$component" || probe_rc=$?
    case "$probe_rc" in
        0) had_record=1 ;;
        1) had_record=0 ;;
        *)
            # Fail closed before touching /etc/group, just like the manifest
            # gate in backup_file_manifest_aware() and remove_group_membership().
            log_error "Manifest at $MANIFEST_FILE is corrupt/invalid; refusing to change '$user' membership in '$group'"
            return 1
            ;;
    esac

    # (2b) Re-review #13 (P2): an existing record whose was_member=true, but
    # whose CURRENT membership is false, means THIS install is about to re-add
    # a membership an administrator removed while the component was installed.
    # First-wins keeps the old true snapshot, so persist per-install evidence.
    # The writer only sets the flag when every existing snapshot is true.
    local mark_added=0
    if [ "$was_member" = "0" ] && [ "$had_record" = "1" ]; then
        mark_added=1
    fi

    # (3) Persist the original state first. If the write fails we do not even
    # attempt usermod: an untracked privilege change is worse than no change.
    if ! manifest_add_group "$group" "$user" "$component" "$was_member" "$mark_added"; then
        log_error "Group manifest write failed for $user@$group; refusing to change membership (uninstall could not undo it)"
        return 1
    fi

    # (4) Only now perform the real group change, with an explicit rc check.
    # No `|| true`: a failed usermod must never be reported as "Added".
    if [ "$was_member" = "0" ]; then
        if ! sudo usermod -aG "$group" "$user"; then
            log_error "Failed to add '$user' to group '$group'"
            if [ "$mark_added" = "1" ]; then
                # We persisted added evidence before usermod; undo ONLY that
                # evidence so a later uninstall cannot gpasswd a user who is
                # not actually in the group. The original first-wins record
                # (and its was_member) is never removed here.
                if ! manifest_clear_group_added "$group" "$user" "$component"; then
                    log_error "Could not clear added-by-project evidence for $user@$group; kept for manual cleanup"
                fi
            fi
            if [ "$had_record" = "0" ]; then
                # We just wrote the record for THIS attempt; undo it so a
                # later uninstall cannot remove a membership the user
                # obtains on their own. A pre-existing record is left alone.
                if ! manifest_remove_group "$group" "$user" "$component"; then
                    log_error "Could not roll back group record for $user@$group; kept for manual cleanup"
                fi
            fi
            return 1
        fi
        log_info "Added '$user' to group '$group' (re-login required)"
    fi
    return 0
}

ensure_group_membership() {
    # $1=group $2=user $3=component
    # Invariant: if this function returns non-zero, the user's membership in
    # $1 has NOT been changed by us AND no "we added this membership" record
    # was left behind for a failed action. This is the group analogue of the
    # keyd install flow: persist original state FIRST, then mutate /etc/group.
    local group="$1" user="$2" component="$3"
    [ -z "$user" ] || [ "$user" = "root" ] && return 0
    if [ "${DRY_RUN:-0}" = "1" ]; then
        log_dryrun "Would ensure '$user' is a member of group '$group'"
        return 0
    fi
    manifest_lock || return 1
    local rc=0
    _ensure_group_membership_body "$group" "$user" "$component" || rc=$?
    manifest_unlock
    return "$rc"
}

# One authoritative predicate for "some component still needs $group".
# Kept byte-for-byte identical to the original production scan so the existing
# grep stub (STUB_UDEV_DIR) keeps intercepting it; every other grep falls through.
_group_udev_rule_references() {
    grep -rl "GROUP=\"$1\"" /etc/udev/rules.d/ 2> /dev/null | grep -q .
}

_remove_group_membership_body() {
    # Held under the manifest lock for its ENTIRE duration: the fail-closed
    # gate, the cross-component ownership probe, the udev reference check,
    # gpasswd and the final record consumption are one transaction. The nested
    # consumer only bumps MANIFEST_LOCK_DEPTH; the wrapper releases once at end.
    local group="$1" user="$2" component="$3"
    # Fail closed BEFORE gpasswd -d (a real side effect): a schema-invalid
    # group record (e.g. was_member="false", truthy in Python) must never be
    # accepted as evidence that we should delete a membership.
    if ! manifest_load; then
        log_error "Manifest at $MANIFEST_FILE is corrupt/invalid; refusing to remove group membership for $user@$group"
        return 1
    fi
    # Aggregate across ALL components for (group,user). A sibling component's
    # was_member=false is proof that WE added the membership, even when this
    # component's own record says true (keyboard-then-fingerprint full install).
    # An added_by_project=true flag is equivalent per-install proof even when
    # every was_member is true (admin removed + reinstall while still installed).
    local own_rc=0
    python3 -c "$_GROUP_OWNERSHIP_PY" "$MANIFEST_FILE" "$group" "$user" \
        > /dev/null 2>&1 || own_rc=$?
    case "$own_rc" in
        1)
            log_info "No group record for '$user'@'$group'; nothing to roll back. [$component]"
            return 0
            ;;
        3)
            # ALL records say was_member=true AND none carries an
            # added_by_project flag: we never added this membership, so NO
            # gpasswd is ever authorised here. Two sub-cases:
            #  (a) a udev rule still references the group => a component is
            #      still installed/managing it: keep the first-wins snapshot;
            #  (b) no rule => every module that could add the user is gone.
            #      Consume ALL stale records (no membership change) so the NEXT
            #      install re-snapshots the real, possibly admin-changed state.
            if _group_udev_rule_references "$group"; then
                log_info "udev rules still reference group '$group'; keeping '$user' in it (all records pre-existing). [$component]"
                return 0
            fi
            log_info "All records pre-existing and no udev rule needs '$group'; consuming stale records for '$user'@'$group' (membership unchanged). [$component]"
            if ! manifest_remove_group_all "$group" "$user"; then
                log_error "Could not consume stale group records for '$user'@'$group'; keeping them for retry."
                return 1
            fi
            return 0
            ;;
        0) ;;
        *)
            log_error "Cannot determine original membership of $user@$group; refusing to change it (manifest rc=$own_rc)"
            return 1
            ;;
    esac
    # rc 0: some component recorded was_member=false, or a record carries an
    # added_by_project=true flag => WE added the membership in this generation.
    # Keep it while ANY udev rule (ours from a sibling, or third-party) needs it.
    if _group_udev_rule_references "$group"; then
        log_info "udev rules still reference group '$group'; keeping '$user' in it."
        return 0
    fi
    if sudo gpasswd -d "$user" "$group" 2> /dev/null; then
        log_info "Removed '$user' from group '$group' (per the original-state manifest snapshot) [$component]."
    else
        # FAIL LOUD: the caller (and setup.sh via its rc fold) must know that
        # the membership was NOT restored. Records stay for a later retry.
        log_error "Could not remove '$user' from group '$group'; keeping manifest records for retry."
        return 1
    fi
    # Consume ALL component records for this pair only AFTER a successful
    # removal, so no stale false/true evidence survives for a later pass.
    if ! manifest_remove_group_all "$group" "$user"; then
        log_error "Could not consume group records for '$user'@'$group'; keeping them for retry."
        return 1
    fi
    return 0
}

remove_group_membership() {
    # $1=group $2=user $3=component — call AFTER rollback_component (so udev
    # rules are gone and the reference check is accurate).
    [ -z "$2" ] || [ "$2" = "root" ] && return 0
    if [ "${DRY_RUN:-0}" = "1" ]; then
        log_dryrun "Would evaluate group membership removal: $2@$1"
        return 0
    fi
    [ -f "$MANIFEST_FILE" ] || return 0
    manifest_lock || return 1
    local rc=0
    _remove_group_membership_body "$@" || rc=$?
    manifest_unlock
    return "$rc"
}

# backup_file contract: python3 is required (containment + fsync helpers
# run through it, fail-closed). The destination backup path is
# containment-checked BEFORE any mkdir/cp, and the finished copy is
# fsync-verified BEFORE BACKUP_FILE_LAST_PATH is published, so callers
# binding LAST_PATH can trust it names a complete captured copy.
backup_file() {
    local target="$1"
    BACKUP_FILE_LAST_PATH=""
    [ -z "$target" ] && return 0

    if [ "${DRY_RUN:-0}" = "1" ]; then
        log_dryrun "Would backup file: $target (if exists)"
        return 0
    fi

    # Shared type policy, judged early (after dry-run, before any
    # mkdir/cp): only a regular file, a symlink, or a directory is a
    # supported backup target. Anything else that lexists (FIFO,
    # socket, device, unknown) is rejected fail-closed here, before a
    # blocking/failed copy or a blocking fsync open can happen;
    # BACKUP_FILE_LAST_PATH stays "" (cleared above) and no backup
    # directory or copy is created. The -L test is checked first so a
    # symlink (even a dangling one, or one pointing at a special file)
    # is judged as a link -- cp -a copies the link itself and the fsync
    # skips it -- never as its referent. Directories remain supported.
    # Directory TREES are judged by their top entry only: a tree may
    # contain special files (e.g. a FIFO inside a backed-up directory);
    # cp -a copies them as such and the backup succeeds, but restore
    # then fails closed (copytree/copy2 raises SpecialFileError, an
    # OSError subclass) with the record retained as
    # RECORD_RESTORE_FAILED -- pinned by the R70-07 dir-with-FIFO test.
    # The top-level special refusal in this check is unchanged.
    if [ -e "$target" ] || [ -L "$target" ]; then
        if [ ! -L "$target" ] && [ ! -d "$target" ] && [ ! -f "$target" ]; then
            log_error "Refusing to back up special file $target: only regular files, symlinks and directories are supported backup targets; refusing to continue"
            return 1
        fi
    fi

    if [ -e "$target" ] || [ -L "$target" ]; then
        local timestamp
        timestamp="$(date '+%Y%m%d_%H%M%S%N')" || {
            log_error "Could not generate a timestamp to back up $target; refusing to continue"
            return 1
        }
        if [ -z "$timestamp" ]; then
            log_error "Generated an empty timestamp to back up $target; refusing to continue"
            return 1
        fi
        local backup_path="$BACKUP_BASE_DIR/$timestamp$target"
        # Containment BEFORE any mkdir/cp (N1): a target spelling with
        # ".." components (or a symlinked backup parent) must never let
        # the backup land outside our own backup base.
        if ! _path_inside_backup_base "$backup_path"; then
            log_error "Backup path $backup_path for $target escapes the backup base $BACKUP_BASE_DIR; refusing to continue"
            return 1
        fi
        if ! sudo mkdir -p "$(dirname "$backup_path")"; then
            log_error "Could not create backup directory for $target; refusing to continue"
            return 1
        fi
        if ! sudo cp -a "$target" "$backup_path"; then
            log_error "Could not back up $target -> $backup_path; refusing to continue"
            # Remove a possible partial copy so a failed backup is never
            # mistaken for a complete one by rollback. Keep the guard:
            # only ever delete paths contained in our own backup base
            # (realpath containment, not a lexical prefix).
            if _path_inside_backup_base "$backup_path"; then
                sudo rm -rf -- "$backup_path"
            fi
            return 1
        fi
        # Durability (N6): fsync the copied file (symlink backups skip the
        # file fsync) and every directory from its parent up to and
        # INCLUDING "/" (the backup base is no longer the stop point, so a
        # first-use newly created base/intermediate entry is durable in its
        # parent), BEFORE the path is published in
        # BACKUP_FILE_LAST_PATH. On failure the partial backup is removed
        # under the same containment guard and LAST_PATH stays empty.
        # Caveat: for a directory-tree backup only the top copied entry
        # and its directory chain are fsynced; the tree's contents are
        # not individually fsynced.
        if ! sudo python3 -c '
# R70_PHASE4_FSYNC
import os, stat, sys
p, base = sys.argv[1:3]
try:
    # Type-aware and never blocking: the lstat gate decides the type
    # BEFORE any open (special files are never opened at all), every
    # open carries O_NONBLOCK (so a type-swap race can never block),
    # and every fd is fstat-verified for the expected type before fsync
    # (a swap race fails closed with exit 1 instead of fsyncing the
    # wrong type). A symlink skips the file fsync (existing behavior).
    # A regular file is fstat-verified S_ISREG. A directory is
    # fstat-verified S_ISDIR and only the directory itself is fsynced
    # (contents caveat documented at the call site); the ancestor loop
    # below opens O_NONBLOCK and fstat-verifies S_ISDIR the same way
    # for each parent directory, continuing past the backup base all the
    # way to "/" so a newly created BACKUP_BASE_DIR entry (and any newly
    # created intermediate directory) is durable in its parent too.
    # Anything else (FIFO, socket, device,
    # unknown) exits 1 WITHOUT opening the path at all: a blocking
    # O_RDONLY open on a FIFO would hang here while the caller holds
    # its lock.
    mode = os.lstat(p).st_mode
    if stat.S_ISLNK(mode):
        pass
    elif stat.S_ISDIR(mode):
        fd = os.open(p, os.O_RDONLY | os.O_NONBLOCK)
        try:
            if not stat.S_ISDIR(os.fstat(fd).st_mode):
                raise OSError("backup path changed type during fsync")
            os.fsync(fd)
        finally:
            os.close(fd)
    elif stat.S_ISREG(mode):
        fd = os.open(p, os.O_RDONLY | os.O_NONBLOCK)
        try:
            if not stat.S_ISREG(os.fstat(fd).st_mode):
                raise OSError("backup path changed type during fsync")
            os.fsync(fd)
        finally:
            os.close(fd)
    else:
        sys.exit(1)
    d = os.path.realpath(os.path.dirname(p) or "/")
    while True:
        fd = os.open(d, os.O_RDONLY | os.O_NONBLOCK)
        try:
            if not stat.S_ISDIR(os.fstat(fd).st_mode):
                raise OSError("backup ancestor changed type during fsync")
            os.fsync(fd)
        finally:
            os.close(fd)
        if d == "/":
            break
        parent = os.path.dirname(d)
        if parent == d:
            break
        d = parent
except (OSError, ValueError):
    sys.exit(1)
# R70_PHASE4_FSYNC_END
' "$backup_path" "$BACKUP_BASE_DIR"; then
            log_error "Could not fsync backup $backup_path for $target; refusing to continue"
            if _path_inside_backup_base "$backup_path"; then
                sudo rm -rf -- "$backup_path"
            fi
            return 1
        fi
        BACKUP_FILE_LAST_PATH="$backup_path"
        log_info "Backed up existing file: $target -> $backup_path"
    fi
    return 0
}

_manifest_add_entry_body() {
    local target="$1"
    local component="$2"
    local was_existing="$3"    # 1 = yes, 0 = created new
    local backup_path="${4:-}" # optional: exact backup created by this call (#58)
    local added_flag="${5:-}"  # optional: "1" = record added_by_project=true (R73-02)

    # Re-read (and validate) INSIDE the lock, immediately before the write: a
    # corrupt manifest must never be replaced with an empty skeleton, and a
    # snapshot taken before another writer committed must never be mutated.
    if ! manifest_load; then
        log_error "Manifest at $MANIFEST_FILE is corrupt/invalid; refusing to record $target"
        return 1
    fi

    sudo mkdir -p "$MANIFEST_DIR"
    local timestamp
    timestamp="$(date '+%Y-%m-%d %H:%M:%S')"

    # Create empty json if not exists
    if [ ! -f "$MANIFEST_FILE" ]; then
        echo '{"version":"2.0","records":[],"services":[],"groups":[],"packages":[],"actions":[]}' | sudo tee "$MANIFEST_FILE" > /dev/null
    fi

    # Append entry using python with atomic file write
    if ! command -v python3 > /dev/null 2>&1; then
        log_warn "python3 not found; install manifest cannot be updated. Rollback for this file will be unavailable."
        return 1
    fi
    local write_rc=0
    printf '%s' "$MANIFEST_JSON" | sudo python3 -c "$_MANIFEST_ATOMIC_WRITE_PY"'import json, sys, os
manifest_path, target, comp, existing, ts, backup, added = sys.argv[1:8]
data = json.load(sys.stdin)

data.setdefault("version", "2.0")
data.setdefault("records", [])
data.setdefault("services", [])
data.setdefault("groups", [])
data.setdefault("packages", [])
# Flagged calls are first-wins (R73-02): an existing record for this target
# is the original install-time evidence and must NEVER be overwritten by a
# later flagged write (the unflagged path keeps its legacy replace
# semantics for its existing callers).
if added == "1" and any(isinstance(r, dict) and r.get("target") == target for r in data["records"]):
    sys.exit(0)
data["records"] = [r for r in data["records"] if r.get("target") != target]
record = {
    "target": target,
    "component": comp,
    "was_existing": existing == "1",
    "installed_at": ts
}
# Bind the exact backup this lifecycle created (#58). Only an absolute
# path may be stored: the validator requires it, and a relative backup
# base must never poison our own manifest on the next load.
if backup and os.path.isabs(backup) and "\x00" not in backup:
    record["backup"] = backup
if added == "1":
    record["added_by_project"] = True
data["records"].append(record)

atomic_write_json(manifest_path, data)
' "$MANIFEST_FILE" "$target" "$component" "$was_existing" "$timestamp" "$backup_path" "$added_flag" || write_rc=$?
    [ "$write_rc" -le 1 ] || write_rc=1
    return "$write_rc"
}

manifest_add_entry() {
    local target="$1"
    local component="$2"
    local was_existing="$3"    # 1 = yes, 0 = created new
    local backup_path="${4:-}" # optional: exact backup created by this call (#58)
    local added_flag="${5:-}"  # optional: "1" = added_by_project=true + first-wins (R73-02)

    if [ "${DRY_RUN:-0}" = "1" ]; then
        if [ "$added_flag" = "1" ]; then
            log_dryrun "Would record in manifest: [$component] $target (existing=$was_existing added_by_project)"
        else
            log_dryrun "Would record in manifest: [$component] $target (existing=$was_existing)"
        fi
        return 0
    fi

    # Non-absolute targets are not filesystem paths and the validator
    # requires every record target to be absolute. The fingerprint
    # "package:libfprint-crfpmoc" pseudo-records that used to be silently
    # discarded here are gone (#55): package ownership now lives in the
    # real packages[] section (manifest_add_package()). No production
    # caller passes a non-absolute target any more, so fail loud instead
    # of claiming a record was written when it was not.
    if [ -z "${target:-}" ] || [[ "$target" != /* ]]; then
        log_error "refusing manifest entry with non-absolute target: ${target:-<empty>} (use manifest_add_package for package ownership)"
        return 1
    fi

    manifest_lock || return 1
    local rc=0
    _manifest_add_entry_body "$target" "$component" "$was_existing" "$backup_path" "$added_flag" || rc=$?
    manifest_unlock
    return "$rc"
}

# --- packages[]: real package-manager ownership (#55) -----------------------
# manifest_add_package <name> <component> [evra [arch]] records that
# THIS project installed the named package for <component> (one entry
# per name+component, mirroring manifest_add_service; R73-01: a re-add
# carrying a verified evra refreshes evra/arch/installed_at on that
# single entry, a legacy no-identity re-add is first-wins). Only such
# an entry may authorise a
# package removal on uninstall; a package that merely exists on the system
# (pre-existing, or installed before this tracking existed) is never
# removed. manifest_has_package mirrors manifest_has_target's tristate
# (0=owned, 1=not owned, 2=corrupt); manifest_has_service is the same
# tristate over services[] (matched on name+component).
# manifest_remove_package consumes the entry and MUST only be called after
# the removal succeeded and the package-manager query confirms absence
# (#55); on failure the entry is retained for a later retry.
_manifest_add_package_body() {
    # $1=name $2=component $3=evra $4=arch (R73-01; empty $3 = legacy
    # record without identity) — called with the manifest lock held.
    if ! manifest_load; then
        log_error "Manifest at $MANIFEST_FILE is corrupt/invalid; refusing to record package $1"
        return 1
    fi
    sudo mkdir -p "$MANIFEST_DIR"
    if [ ! -f "$MANIFEST_FILE" ]; then
        echo '{"version":"2.0","records":[],"services":[],"groups":[],"packages":[],"actions":[]}' | sudo tee "$MANIFEST_FILE" > /dev/null
    fi
    local timestamp
    timestamp="$(date '+%Y-%m-%d %H:%M:%S')"
    local write_rc=0
    printf '%s' "$MANIFEST_JSON" | sudo python3 -c "$_MANIFEST_ATOMIC_WRITE_PY"'import json, sys, os
mp, name, comp, ts, evra, arch = sys.argv[1:7]
data = json.load(sys.stdin)
data.setdefault("version", "2.0")
data.setdefault("records", [])
data.setdefault("services", [])
data.setdefault("groups", [])
data.setdefault("packages", [])
matched = False
for p in data["packages"]:
    if p.get("name") == name and p.get("component") == comp:
        matched = True
        # R73-01: a re-add with a verified identity refreshes evra/arch
        # (+ installed_at) on the single existing entry; a legacy
        # no-identity re-add leaves the entry untouched (first-wins).
        if evra:
            p["evra"] = evra
            p["arch"] = arch
            p["installed_at"] = ts
        break
if not matched:
    entry = {"name": name, "component": comp, "installed_at": ts}
    if evra:
        entry["evra"] = evra
        entry["arch"] = arch
    data["packages"].append(entry)
atomic_write_json(mp, data)
' "$MANIFEST_FILE" "$1" "$2" "$timestamp" "${3:-}" "${4:-}" || write_rc=$?
    [ "$write_rc" -le 1 ] || write_rc=1
    return "$write_rc"
}

manifest_add_package() {
    # $1=name $2=component [$3=evra [$4=arch]] (R73-01: optional recorded
    # identity; legacy 2-arg callers write the pre-identity shape).
    local name="${1:-}" component="${2:-}" evra="${3:-}" arch="${4:-}"
    if [ -z "$name" ] || [ -z "$component" ]; then
        log_error "manifest_add_package requires a non-empty package name and component"
        return 1
    fi
    if [ "${DRY_RUN:-0}" = "1" ]; then
        log_dryrun "Would record package ownership in manifest: [$component] $name"
        return 0
    fi
    manifest_lock || return 1
    local rc=0
    _manifest_add_package_body "$name" "$component" "$evra" "$arch" || rc=$?
    manifest_unlock
    return "$rc"
}

manifest_has_package() {
    # $1=name $2=component; 0=owned, 1=not owned, 2=manifest corrupt.
    if ! manifest_load; then
        return 2
    fi
    if [ "$MANIFEST_CREATED" = "1" ]; then
        return 1
    fi
    local rc=0
    # R73-09 sentinel (see manifest_has_target): 0=owned, 10=absent, else corrupt.
    printf '%s' "$MANIFEST_JSON" | python3 -c '
# R73_PROBE_HAS_PACKAGE
import json, sys
try:
    data = json.load(sys.stdin)
    name, comp = sys.argv[1:3]
    if any(isinstance(p, dict) and p.get("name") == name and p.get("component") == comp
           for p in data.get("packages", []) or []):
        sys.exit(0)
    sys.exit(10)
except Exception:
    sys.exit(20)
' "$1" "$2" 2> /dev/null || rc=$?
    case "$rc" in
        0) return 0 ;;
        10) return 1 ;;
        *) return 2 ;;
    esac
}

# manifest_package_identity <name> <component> (R73-01): prints the
# recorded "evra<TAB>arch" identity for the packages[] entry (either
# field empty for legacy entries written before identity recording).
# Tristate like manifest_has_package: 0=owned (identity printed, possibly
# empty fields), 1=not owned, 2=manifest corrupt/unreadable. Callers
# fail closed on 2; a crash of the python probe reads as corrupt (2)
# via the R73-09 sentinel, never as absent.
manifest_package_identity() {
    # $1=name $2=component
    if ! manifest_load; then
        return 2
    fi
    if [ "$MANIFEST_CREATED" = "1" ]; then
        return 1
    fi
    local rc=0 out=""
    # R73-09 sentinel (see manifest_has_target): 0=owned, 10=absent, else corrupt.
    out="$(printf '%s' "$MANIFEST_JSON" | python3 -c '
# R73_PROBE_PACKAGE_IDENTITY
import json, sys
try:
    data = json.load(sys.stdin)
    name, comp = sys.argv[1:3]
    for p in data.get("packages", []) or []:
        if isinstance(p, dict) and p.get("name") == name and p.get("component") == comp:
            print("%s\t%s" % (p.get("evra") or "", p.get("arch") or ""))
            sys.exit(0)
    sys.exit(10)
except Exception:
    sys.exit(20)
' "$1" "$2" 2> /dev/null)" || rc=$?
    case "$rc" in
        0)
            printf '%s\n' "$out"
            return 0
            ;;
        10) return 1 ;;
        *) return 2 ;;
    esac
}

manifest_has_service() {
    # $1=name $2=component [$3=scope]; 0=owned, 1=not owned, 2=manifest
    # corrupt. With $3 given (R73-04) the record's EFFECTIVE scope must
    # equal it: a missing scope field reads as "system", exactly as the
    # rollback restore and _keyd_managed_by_us treat it. The match also
    # requires bool was_enabled/was_active (the validator already enforces
    # this at load; the predicate is belt-and-braces mirroring
    # _keyd_managed_by_us). The 2-arg form keeps legacy any-scope
    # semantics. Python argc is 5 (probe-class).
    if ! manifest_load; then
        return 2
    fi
    if [ "$MANIFEST_CREATED" = "1" ]; then
        return 1
    fi
    local rc=0
    # R73-09 sentinel (see manifest_has_target): 0=owned, 10=absent, else corrupt.
    printf '%s' "$MANIFEST_JSON" | python3 -c '
# R73_PROBE_HAS_SERVICE
import json, sys
try:
    data = json.load(sys.stdin)
    name, comp, scope = sys.argv[1:4]
    # Avoid minting a second record for a power unit already tracked
    # under another spelling. The journal writers use the exact name.
    if comp == "power" and scope:
        unit = name if "." in name else name + ".service"
        for s in data.get("services", []):
            if s.get("component") != comp or s.get("scope", "system") != scope:
                continue
            other = s["name"]
            if other != name and (other if "." in other else other + ".service") == unit:
                sys.exit(20)
    if any(isinstance(s, dict) and s.get("name") == name and s.get("component") == comp
           and isinstance(s.get("was_enabled"), bool)
           and isinstance(s.get("was_active"), bool)
           and (not scope or s.get("scope", "system") == scope)
           for s in data.get("services", []) or []):
        sys.exit(0)
    sys.exit(10)
except Exception:
    sys.exit(20)
' "$1" "$2" "${3:-}" 2> /dev/null || rc=$?
    case "$rc" in
        0) return 0 ;;
        10) return 1 ;;
        *) return 2 ;;
    esac
}

manifest_service_state() {
    # $1=name $2=component [$3=scope]; prints the recorded
    # "was_enabled was_active" pair as two space-separated 0/1 tokens
    # (e.g. "1 0"). Tristate like manifest_package_identity: 0=exactly
    # one matching service record (state printed), 1=no matching
    # name+component+scope record, 2=corrupt (missing/unreadable
    # manifest, duplicate matches, or a non-bool was_* field — the
    # validator already rejects the last at load; the predicate is
    # belt-and-braces mirroring manifest_has_service). Probe-class:
    # read-only, no lock, DRY_RUN-safe. With $3 given the record's
    # EFFECTIVE scope must equal it (a missing scope field reads as
    # "system", exactly as manifest_has_service/rollback treat it);
    # the 2-arg form keeps legacy any-scope semantics. Callers fail
    # closed on 2; a crash of the python probe reads as corrupt (2)
    # via the R73-09 sentinel, never as absent.
    if ! manifest_load; then
        return 2
    fi
    if [ "$MANIFEST_CREATED" = "1" ]; then
        return 1
    fi
    local rc=0 out=""
    # The EC uninstall requests its dispatch bit with $4=ec-activation.
    # Preserve the two-token output and argv of every other caller.
    local extra=()
    if [ "${4:-}" = ec-activation ]; then extra=("$4"); fi
    # R73-09 sentinel (see manifest_has_target): 0=one match, 10=absent, else corrupt.
    out="$(printf '%s' "$MANIFEST_JSON" | python3 -c '
# R73_PROBE_SERVICE_STATE
import json, sys
try:
    data = json.load(sys.stdin)
    name, comp, scope = sys.argv[1:4]
    matches = []
    for s in data.get("services", []) or []:
        if not isinstance(s, dict):
            continue
        if s.get("name") == name and s.get("component") == comp \
                and (not scope or s.get("scope", "system") == scope):
            if not isinstance(s.get("was_enabled"), bool) \
                    or not isinstance(s.get("was_active"), bool):
                sys.exit(20)
            matches.append(s)
    if len(matches) == 1:
        s = matches[0]
        state = "%d %d" % (s["was_enabled"], s["was_active"])
        if sys.argv[4:] == ["ec-activation"]:
            state += " %d" % (s.get("activation_undispatched") is True)
        print(state)
        sys.exit(0)
    if not matches:
        sys.exit(10)
    sys.exit(20)
except SystemExit:
    raise
except Exception:
    sys.exit(20)
' "$1" "$2" "${3:-}" "${extra[@]}" 2> /dev/null)" || rc=$?
    case "$rc" in
        0)
            printf '%s\n' "$out"
            return 0
            ;;
        10) return 1 ;;
        *) return 2 ;;
    esac
}

manifest_service_state_unverified() {
    # $1=name $2=component [$3=scope]; tristate probe for the
    # scope_migrated_unverified marker (R73-03A1): 0=exactly one
    # matching record carries the marker true, 1=no matching
    # record or the marker is absent/false on the single
    # match, 2=corrupt (missing/unreadable manifest, duplicate
    # matches, or a non-bool was_*/marker field — the validator
    # already rejects the last at load; the predicate is
    # belt-and-braces mirroring manifest_service_state). Same
    # sentinel discipline and effective-scope rule as
    # manifest_service_state (a missing scope field reads as
    # "system"; the empty $3 keeps any-scope semantics). This is a
    # SEPARATE probe on purpose: manifest_service_state's output is
    # parsed by keyboard callers as exactly two tokens and must
    # never grow a third. Probe-class: read-only, no lock,
    # DRY_RUN-safe. Callers fail closed on 2.
    if ! manifest_load; then
        return 2
    fi
    if [ "$MANIFEST_CREATED" = "1" ]; then
        return 1
    fi
    local rc=0
    # R73-09 sentinel (see manifest_has_target): 0=one marked match,
    # 10=absent/unmarked, else corrupt.
    printf '%s' "$MANIFEST_JSON" | python3 -c '
# R73_PROBE_SERVICE_STATE_UNVERIFIED
import json, sys
try:
    data = json.load(sys.stdin)
    name, comp, scope = sys.argv[1:4]
    matches = []
    for s in data.get("services", []) or []:
        if not isinstance(s, dict):
            continue
        if s.get("name") == name and s.get("component") == comp \
                and (not scope or s.get("scope", "system") == scope):
            if not isinstance(s.get("was_enabled"), bool) \
                    or not isinstance(s.get("was_active"), bool):
                sys.exit(20)
            if "scope_migrated_unverified" in s \
                    and not isinstance(s.get("scope_migrated_unverified"), bool):
                sys.exit(20)
            matches.append(s)
    if len(matches) == 1 and matches[0].get("scope_migrated_unverified") is True:
        sys.exit(0)
    if not matches:
        sys.exit(10)
    if len(matches) > 1:
        sys.exit(20)
    sys.exit(10)
except SystemExit:
    raise
except Exception:
    sys.exit(20)
' "$1" "$2" "${3:-}" 2> /dev/null || rc=$?
    case "$rc" in
        0) return 0 ;;
        10) return 1 ;;
        *) return 2 ;;
    esac
}

_manifest_service_record_state() {
    # $1=unit $2=component $3=scope — RECORDED pre-install state reader
    # for install-time reconcile (#64 power). Prints exactly one of:
    #   absent                       (record carries was_present=false)
    #   present:<enabled>:<active>   (each 0/1 from was_enabled/was_active;
    #                                 a legacy record with no was_present
    #                                 field reads as present)
    # rc 0 only on exactly one matching name+component+effective-scope
    # record with bool was_* (and bool was_present/project_mutated/
    # attempt_pending plus a valid pending_pre_state when present).
    # rc 1 = unknown: no match, duplicates, a non-bool field,
    # a scope_migrated_unverified=true record (rollback's exact
    # `is True` predicate; its was_* values are untrusted), an
    # inconsistent was_present=false with a true was_*, an invalid
    # scope argument, or a corrupt/unloadable manifest (manifest_load
    # already log_error-ed that case). Callers treat rc 1 as "baseline
    # unreadable" and must not guess. Read-only, no lock, DRY_RUN-safe
    # in the same sense as manifest_service_state (it only reads; a
    # dry caller simply has no minted record to read). This is a
    # SEPARATE probe from manifest_service_state on purpose: that
    # probe's two-token "was_enabled was_active" output is parsed by
    # keyboard callers and must never grow fields.
    local name="${1:-}" comp="${2:-}" scope="${3:-}"
    case "$scope" in
        system | user) ;;
        *)
            log_error "_manifest_service_record_state requires an explicit scope of 'system' or 'user' (got '${scope}')"
            return 1
            ;;
    esac
    if [ -z "$name" ] || [ -z "$comp" ]; then
        log_error "_manifest_service_record_state requires a non-empty unit and component"
        return 1
    fi
    if ! manifest_load; then
        return 1
    fi
    if [ "$MANIFEST_CREATED" = "1" ]; then
        return 1
    fi
    local rc=0 out=""
    # R73-09 sentinel (see manifest_has_target): 0=one match, 10=absent, else corrupt.
    out="$(printf '%s' "$MANIFEST_JSON" | python3 -c '
# R73_PROBE_SERVICE_RECORD_STATE
import json, sys
try:
    data = json.load(sys.stdin)
    name, comp, scope = sys.argv[1:4]
    matches = []
    for s in data.get("services", []) or []:
        if not isinstance(s, dict):
            continue
        if s.get("name") == name and s.get("component") == comp \
                and s.get("scope", "system") == scope:
            if not isinstance(s.get("was_enabled"), bool) \
                    or not isinstance(s.get("was_active"), bool):
                sys.exit(20)
            if "was_present" in s and not isinstance(s.get("was_present"), bool):
                sys.exit(20)
            if "project_mutated" in s and not isinstance(s.get("project_mutated"), bool):
                sys.exit(20)
            if "attempt_pending" in s and not isinstance(s.get("attempt_pending"), bool):
                sys.exit(20)
            if "pending_pre_state" in s and s.get("pending_pre_state") not in (
                    "absent", "present:0:0", "present:0:1",
                    "present:1:0", "present:1:1"):
                sys.exit(20)
            if s.get("scope_migrated_unverified") is True:
                sys.exit(20)
            matches.append(s)
    if len(matches) == 1:
        s = matches[0]
        if s.get("was_present") is False:
            if s["was_enabled"] or s["was_active"]:
                sys.exit(20)
            print("absent")
        else:
            print("present:%d:%d" % (1 if s["was_enabled"] else 0,
                                     1 if s["was_active"] else 0))
        sys.exit(0)
    if not matches:
        sys.exit(10)
    sys.exit(20)
except SystemExit:
    raise
except Exception:
    sys.exit(20)
' "$name" "$comp" "$scope" 2> /dev/null)" || rc=$?
    if [ "$rc" -ne 0 ]; then
        return 1
    fi
    printf '%s\n' "$out"
    return 0
}

_manifest_service_attempt_state() {
    # $1=unit $2=component $3=scope — RECORDED attempt-journal reader
    # (R74). Prints exactly three space-separated tokens:
    #   <state> <baseline> <pending_pre>
    # state ∈ legacy | never | pending | mutated:
    #   legacy   no project_mutated field (proven=true rollback paths)
    #   never    project_mutated=false + attempt_pending=false (explicit)
    #   pending  project_mutated=false + (attempt_pending=true, or a
    #            pending_pre_state with the bool absent, or NEITHER
    #            field — a HEAD-minted record, whose implied pre-state
    #            is its was_* baseline)
    #   mutated  project_mutated=true (a stray pending journal on such
    #            a record is reported in the third token but does not
    #            change the mutated classification)
    # baseline/pending_pre use the live-probe dialect (absent |
    # present:<enabled>:<active>); pending_pre is "none" when no
    # attempt is pending. rc 1 = unknown: no match, duplicates, a
    # non-bool/invalid journal field, attempt_pending=true without a
    # pending_pre_state, attempt_pending=false carrying a stray
    # pending_pre_state, an inconsistent was_present=false record, a
    # scope_migrated_unverified=true record, an invalid scope
    # argument, or a corrupt/unloadable manifest. Read-only, no
    # lock, DRY_RUN-safe (it only reads the manifest).
    local name="${1:-}" comp="${2:-}" scope="${3:-}"
    case "$scope" in
        system | user) ;;
        *)
            log_error "_manifest_service_attempt_state requires an explicit scope of 'system' or 'user' (got '${scope}')"
            return 1
            ;;
    esac
    if [ -z "$name" ] || [ -z "$comp" ]; then
        log_error "_manifest_service_attempt_state requires a non-empty unit and component"
        return 1
    fi
    if ! manifest_load; then
        return 1
    fi
    if [ "$MANIFEST_CREATED" = "1" ]; then
        return 1
    fi
    local rc=0 out=""
    # R73-09 sentinel (see manifest_has_target): 0=one match, 10=absent, else corrupt.
    out="$(printf '%s' "$MANIFEST_JSON" | python3 -c '
# R73_PROBE_SERVICE_ATTEMPT_STATE
import json, sys
try:
    data = json.load(sys.stdin)
    name, comp, scope = sys.argv[1:4]
    matches = []
    for s in data.get("services", []) or []:
        if not isinstance(s, dict):
            continue
        if s.get("name") == name and s.get("component") == comp \
                and s.get("scope", "system") == scope:
            if not isinstance(s.get("was_enabled"), bool) \
                    or not isinstance(s.get("was_active"), bool):
                sys.exit(20)
            if "was_present" in s and not isinstance(s.get("was_present"), bool):
                sys.exit(20)
            if "project_mutated" in s and not isinstance(s.get("project_mutated"), bool):
                sys.exit(20)
            if "attempt_pending" in s and not isinstance(s.get("attempt_pending"), bool):
                sys.exit(20)
            if "pending_pre_state" in s and s.get("pending_pre_state") not in (
                    "absent", "present:0:0", "present:0:1",
                    "present:1:0", "present:1:1"):
                sys.exit(20)
            if "scope_migrated_unverified" in s \
                    and not isinstance(s.get("scope_migrated_unverified"), bool):
                sys.exit(20)
            if s.get("scope_migrated_unverified") is True:
                sys.exit(20)
            matches.append(s)
    if len(matches) == 1:
        s = matches[0]
        if s.get("was_present") is False:
            if s["was_enabled"] or s["was_active"]:
                sys.exit(20)
            baseline = "absent"
        else:
            baseline = "present:%d:%d" % (1 if s["was_enabled"] else 0,
                                          1 if s["was_active"] else 0)
        pending_pre = s.get("pending_pre_state", "none")
        # Legacy masks stray journal fields: absent project_mutated is
        # proven legacy, so any attempt_pending/pending_pre_state is ignored.
        if "project_mutated" not in s:
            state = "legacy"
            pending_pre = "none"
        elif s.get("project_mutated") is True:
            state = "mutated"
            if s.get("attempt_pending") is False and "pending_pre_state" in s:
                sys.exit(20)
        elif s.get("attempt_pending") is False:
            if "pending_pre_state" in s:
                sys.exit(20)
            state = "never"
            pending_pre = "none"
        elif s.get("attempt_pending") is True:
            if "pending_pre_state" not in s:
                sys.exit(20)
            state = "pending"
        else:
            # HEAD-implied pending: project_mutated=false with no
            # attempt_pending field. With a pending_pre_state it is
            # explicit; without one the implied pre-state is the
            # recorded was_* baseline.
            state = "pending"
            if "pending_pre_state" not in s:
                pending_pre = baseline
        print("%s %s %s" % (state, baseline, pending_pre))
        sys.exit(0)
    if not matches:
        sys.exit(10)
    sys.exit(20)
except SystemExit:
    raise
except Exception:
    sys.exit(20)
' "$name" "$comp" "$scope" 2> /dev/null)" || rc=$?
    if [ "$rc" -ne 0 ]; then
        return 1
    fi
    printf '%s\n' "$out"
    return 0
}

manifest_service_owner() {
    # $1=name $2=component [$3=scope]; prints the recorded owner binding
    # as "<uid> <user>" (e.g. "1000 testuser"). Tristate like
    # manifest_service_state: 0=exactly one matching record carries BOTH
    # owner_uid and owner_user (binding printed), 1=no matching record
    # OR the single match is legacy-unbound (both owner fields absent),
    # 2=corrupt (missing/unreadable manifest, duplicate matches, a
    # wrong-typed/empty owner field — the validator already rejects the
    # last at load; the predicates are belt-and-braces). PARTIAL owner
    # evidence (exactly one of owner_uid/owner_user present) is ALSO
    # rc 2, deliberately: the validator tolerates each field
    # independently, but a half-bound record can only come from a
    # tampered or buggy writer, and reading it as rc 1 (unbound) would
    # invite a caller to rebind by assuming the current invoker — the
    # exact R73-04 failure this binding exists to prevent. Failing
    # closed (2) forces refusal instead. Same sentinel discipline and
    # effective-scope rule as manifest_service_state (a missing scope
    # field reads as "system"; the empty $3 keeps any-scope semantics).
    # Probe-class: read-only, no lock, DRY_RUN-safe. Callers fail
    # closed on 2; a crash of the python probe reads as corrupt (2)
    # via the R73-09 sentinel, never as absent.
    if ! manifest_load; then
        return 2
    fi
    if [ "$MANIFEST_CREATED" = "1" ]; then
        return 1
    fi
    local rc=0 out=""
    # R73-09 sentinel (see manifest_has_target): 0=bound, 10=absent/unbound, else corrupt.
    out="$(printf '%s' "$MANIFEST_JSON" | python3 -c '
# R73_PROBE_SERVICE_OWNER
import json, sys
try:
    data = json.load(sys.stdin)
    name, comp, scope = sys.argv[1:4]
    matches = []
    for s in data.get("services", []) or []:
        if not isinstance(s, dict):
            continue
        if s.get("name") == name and s.get("component") == comp \
                and (not scope or s.get("scope", "system") == scope):
            if not isinstance(s.get("was_enabled"), bool) \
                    or not isinstance(s.get("was_active"), bool):
                sys.exit(20)
            if "owner_uid" in s and (not isinstance(s["owner_uid"], int)
                    or isinstance(s["owner_uid"], bool)
                    or s["owner_uid"] < 0):
                sys.exit(20)
            if "owner_user" in s and (not isinstance(s["owner_user"], str)
                    or not s["owner_user"]):
                sys.exit(20)
            matches.append(s)
    if len(matches) == 1:
        s = matches[0]
        _has_uid = "owner_uid" in s
        _has_user = "owner_user" in s
        if _has_uid and _has_user:
            print("%d %s" % (s["owner_uid"], s["owner_user"]))
            sys.exit(0)
        if _has_uid or _has_user:
            sys.exit(20)
        sys.exit(10)
    if not matches:
        sys.exit(10)
    sys.exit(20)
except SystemExit:
    raise
except Exception:
    sys.exit(20)
' "$1" "$2" "${3:-}" 2> /dev/null)" || rc=$?
    case "$rc" in
        0)
            printf '%s\n' "$out"
            return 0
            ;;
        10) return 1 ;;
        *) return 2 ;;
    esac
}

# systemctl_stderr_unit_absent <unit> <stderr-text> [verb] — shell-side
# mirror of the rollback python's _systemctl_unit_absent (R73-11): rc 0
# iff <text> is EXACTLY ONE non-empty line fully matching one of the
# real systemctl unit-absent forms (fullmatch semantics, no substring
# grep): enable/disable "Failed to <verb> unit: Unit <cand> does not
# exist[.]" (rc 1; also the "Unit file /<path>/<cand>" variant) and
# start "Failed to <cand>: Unit <cand> not found[.]" (rc 5 on systemd
# 259); stop accepts BOTH that not-found form (older releases,
# tolerated) and "Failed to stop <cand>: Unit <cand> not loaded[.]"
# (rc 5 on 259) — start with the not-loaded wording NEVER matches.
# The captured unit must be exactly <unit> or its ".service"
# normalization (bare names only), and — when [verb] is given — the
# message verb equals it. Callers must run systemctl with
# LC_ALL=C (e.g. `sudo env LC_ALL=C systemctl …`; a prefix on sudo does
# not survive env_reset) so the English forms are stable. Implemented
# with literal string equality/prefix/suffix surgery, so no regex
# escaping of the unit name is involved and locale cannot affect the
# match beyond the caller's forced C locale.
systemctl_stderr_unit_absent() {
    local unit="${1:-}" text="${2:-}" verb="${3:-}"
    [ -n "$unit" ] && [ -n "$text" ] || return 1
    case "$text" in
        *$'\n'*) return 1 ;;
    esac
    text="${text%$'\r'}"
    [ -n "$text" ] || return 1
    local -a cands=("$unit")
    case "$unit" in
        *.*) ;;
        *) cands+=("${unit}.service") ;;
    esac
    local cand v literal prefix rest suffix before
    for cand in "${cands[@]}"; do
        case "$cand" in
            '' | */* | *' '*) continue ;;
        esac
        # enable/disable forms (fullmatch, optional trailing period):
        #   Failed to <verb> unit: Unit <cand> does not exist[.]
        #   Failed to <verb> unit: Unit file /<path>/<cand> does not exist[.]
        for v in enable disable; do
            if [ -n "$verb" ] && [ "$verb" != "$v" ]; then
                continue
            fi
            literal="Failed to ${v} unit: Unit ${cand} does not exist"
            if [ "$text" = "$literal" ] || [ "$text" = "${literal}." ]; then
                return 0
            fi
            prefix="Failed to ${v} unit: Unit file /"
            case "$text" in
                "$prefix"*)
                    rest="${text#"$prefix"}"
                    for suffix in "${cand} does not exist." "${cand} does not exist"; do
                        case "$rest" in
                            *"$suffix")
                                before="${rest%"$suffix"}"
                                case "$before" in
                                    '') return 0 ;;
                                    *' '* | *'//'* | /) ;;
                                    */) return 0 ;;
                                esac
                                ;;
                        esac
                    done
                    ;;
            esac
        done
        # start/stop not-found form: Failed to <verb> <cand>: Unit
        # <cand> not found[.] (systemd 259: start rc 5; stop tolerated
        # for cross-version compatibility).
        for v in start stop; do
            if [ -n "$verb" ] && [ "$verb" != "$v" ]; then
                continue
            fi
            literal="Failed to ${v} ${cand}: Unit ${cand} not found"
            if [ "$text" = "$literal" ] || [ "$text" = "${literal}." ]; then
                return 0
            fi
        done
        # stop not-loaded form (systemd 259 stop rc 5): Failed to stop
        # <cand>: Unit <cand> not loaded[.] — verb-exact stop only, so
        # a start command can never match this wording.
        if [ -z "$verb" ] || [ "$verb" = "stop" ]; then
            literal="Failed to stop ${cand}: Unit ${cand} not loaded"
            if [ "$text" = "$literal" ] || [ "$text" = "${literal}." ]; then
                return 0
            fi
        fi
    done
    return 1
}

# --- actions[]: explicit action evidence / retry markers (R73-03) -------
# manifest_add_action <component> <name> [evidence] records that THIS project
# performed (or, at uninstall time, still owes) the named action for
# <component> (first-wins per component+name, mirroring
# manifest_add_package). Only such an entry may authorize the matching
# destructive/retry step: the ec "battery-full" hardware reset is
# authorized solely by the entry recorded after the battery daemon was
# successfully enabled, and the ec "uninstall-daemon-reload" entry is
# the retry marker that survives record consumption until the reload
# succeeds. manifest_has_action is the same tristate (0=present,
# 1=absent, 2=corrupt) as manifest_has_package.
# manifest_remove_action consumes the entry and MUST only be called
# after the action it guards has been verified successful (reset rc 0,
# daemon-reload rc 0); on failure the entry is retained for retry.
# rollback_component retains actions, including on partial failure. EC
# can attach original-unit evidence to the daemon-reload action.
_manifest_add_action_body() {
    # $1=component $2=name — called with the manifest lock held.
    if ! manifest_load; then
        log_error "Manifest at $MANIFEST_FILE is corrupt/invalid; refusing to record action $2 for $1"
        return 1
    fi
    sudo mkdir -p "$MANIFEST_DIR"
    if [ ! -f "$MANIFEST_FILE" ]; then
        echo '{"version":"2.0","records":[],"services":[],"groups":[],"packages":[],"actions":[]}' | sudo tee "$MANIFEST_FILE" > /dev/null
    fi
    local timestamp
    timestamp="$(date '+%Y-%m-%d %H:%M:%S')"
    local write_rc=0
    # Preserve argc=6 for ordinary actions and keep any existing
    # evidence. Explicit evidence must be durable before consumption.
    local action_writer="$_MANIFEST_ATOMIC_WRITE_PY"
    local evidence_args=()
    if [ "$#" -ge 3 ]; then
        evidence_args=("$3")
        action_writer="$_MESON_TXN_DURABILITY_PY"
    elif [ "$1" = ec ] && { [ "$2" = battery-full-pending ] || [ "$2" = battery-full ]; }; then
        action_writer="$_MESON_TXN_DURABILITY_PY"
    fi
    printf '%s' "$MANIFEST_JSON" | sudo python3 -c "$action_writer"'import json, sys, os
mp, comp, name, ts = sys.argv[1:5]
data = json.load(sys.stdin)
data.setdefault("version", "2.0")
data.setdefault("records", [])
data.setdefault("services", [])
data.setdefault("groups", [])
data.setdefault("packages", [])
data.setdefault("actions", [])
matches = [a for a in data["actions"] if isinstance(a, dict) and a.get("component") == comp and a.get("name") == name]
if not matches:
    matches = [{"component": comp, "name": name, "installed_at": ts}]
    data["actions"].extend(matches)
# Publish intent and withdraw the no-dispatch proof in the same rename.
# A crash from this point forward must be treated as a possible activation.
if comp == "ec" and name in ("battery-full-pending", "battery-full"):
    for svc in data["services"]:
        if (svc["component"] == "ec" and svc["name"] == "c640-battery-limit.service"
                and svc.get("scope", "system") == "system"):
            svc.pop("activation_undispatched", None)
if sys.argv[5:]:
    for action in matches:
        action["evidence"] = sys.argv[5]
atomic_write_json(mp, data)
' "$MANIFEST_FILE" "$1" "$2" "$timestamp" "${evidence_args[@]}" || write_rc=$?
    if [ "$write_rc" -ne 0 ] && [ "$1:$2" = ec:battery-full-pending ]; then
        # The writer can fail after rename. No enable will be dispatched
        # on a returned error. Undo only this exact new transition, while
        # still holding the manifest lock. A crash leaves intent intact.
        if ! _manifest_undo_failed_ec_intent "$timestamp"; then
            log_warn "Could not verify cleanup of the failed battery activation intent. Check the manifest for retained reset authorization."
        fi
    fi
    [ "$write_rc" -le 1 ] || write_rc=1
    return "$write_rc"
}

_manifest_undo_failed_ec_intent() {
    # MANIFEST_JSON still holds the validated pre-write document. Never
    # erase an older authorization or other concurrent change.
    printf '%s' "$MANIFEST_JSON" | sudo python3 -c "$_MESON_TXN_DURABILITY_PY"'import copy, sys
mp, ts = sys.argv[1:3]
before = json.load(sys.stdin)
expected = copy.deepcopy(before)
for key, value in (("version", "2.0"), ("records", []), ("services", []), ("groups", []), ("packages", []), ("actions", [])):
    expected.setdefault(key, value)
battery = [s for s in expected["services"] if s["component"] == "ec"
           and s["name"] == "c640-battery-limit.service" and s.get("scope", "system") == "system"]
for svc in battery:
    svc.pop("activation_undispatched", None)
if not any(a.get("component") == "ec" and a.get("name") == "battery-full-pending" for a in expected["actions"]):
    expected["actions"].append({"component": "ec", "name": "battery-full-pending", "installed_at": ts})
with open(mp) as f:
    current = json.load(f)
if current == before:
    sys.exit(0)
if json.dumps(current, sort_keys=True) != json.dumps(expected, sort_keys=True):
    sys.exit(1)
atomic_write_json(mp, before)
' "$MANIFEST_FILE" "$1"
}

manifest_add_action() {
    # $1=component $2=name
    local component="${1:-}" name="${2:-}"
    if [ -z "$component" ] || [ -z "$name" ]; then
        log_error "manifest_add_action requires a non-empty component and action name"
        return 1
    fi
    if [ "${DRY_RUN:-0}" = "1" ]; then
        log_dryrun "Would record action in manifest: [$component] $name"
        return 0
    fi
    manifest_lock || return 1
    local rc=0
    _manifest_add_action_body "$@" || rc=$?
    manifest_unlock
    return "$rc"
}

manifest_action_evidence() {
    manifest_load || return 1
    [ "$MANIFEST_CREATED" != 1 ] || return 1
    printf '%s' "$MANIFEST_JSON" | python3 -c '
import json, sys
try:
    data = json.load(sys.stdin)
    matches = [a for a in data.get("actions", []) if isinstance(a, dict) and a.get("component") == sys.argv[1] and a.get("name") == sys.argv[2]]
    if len(matches) != 1 or not isinstance(matches[0].get("evidence", ""), str):
        sys.exit(1)
    evidence = matches[0].get("evidence", "")
    if ("evidence" in matches[0] and not evidence) or any(c in evidence for c in "\x00\r\n"):
        sys.exit(1)
    print(evidence, end="")
except Exception:
    sys.exit(1)
' "$1" "$2"
}

manifest_has_action() {
    # $1=component $2=name; 0=present, 1=absent, 2=manifest corrupt.
    # Python argc is 4 (probe-class; see manifest_has_target).
    if ! manifest_load; then
        return 2
    fi
    if [ "$MANIFEST_CREATED" = "1" ]; then
        return 1
    fi
    local rc=0
    # R73-09 sentinel (see manifest_has_target): 0=present, 10=absent, else corrupt.
    printf '%s' "$MANIFEST_JSON" | python3 -c '
# R73_PROBE_HAS_ACTION
import json, sys
try:
    data = json.load(sys.stdin)
    comp, name = sys.argv[1:3]
    if any(isinstance(a, dict) and a.get("component") == comp and a.get("name") == name
           for a in data.get("actions", []) or []):
        sys.exit(0)
    sys.exit(10)
except Exception:
    sys.exit(20)
' "$1" "$2" 2> /dev/null || rc=$?
    case "$rc" in
        0) return 0 ;;
        10) return 1 ;;
        *) return 2 ;;
    esac
}

_manifest_remove_action_body() {
    # $1=component $2=name — held under the reentrant manifest lock, with
    # manifest_load() as the fail-closed gate exactly like the package
    # consumer. The python re-reads the file under the lock (no rewrite
    # at all when nothing matches).
    if ! manifest_load; then
        log_error "Manifest at $MANIFEST_FILE is corrupt/invalid; refusing to consume action record $2"
        return 1
    fi
    sudo python3 -c "$_MANIFEST_ATOMIC_WRITE_PY"'# MANIFEST_REMOVE_ACTION
import json, sys, os
mp, comp, name = sys.argv[1:4]
if not os.path.exists(mp):
    sys.exit(0)
d = json.load(open(mp))
d.setdefault("actions", [])
before = len(d["actions"])
d["actions"] = [a for a in d["actions"]
                if not (isinstance(a, dict) and a.get("component") == comp and a.get("name") == name)]
if len(d["actions"]) == before:
    sys.exit(0)
atomic_write_json(mp, d)
' "$MANIFEST_FILE" "$1" "$2"
}

manifest_remove_action() {
    # $1=component $2=name — consume the action entry. Call ONLY after
    # the guarded action succeeded and was verified (reset/reload rc 0).
    local component="${1:-}" name="${2:-}"
    if [ -z "$component" ] || [ -z "$name" ]; then
        log_error "manifest_remove_action requires a non-empty component and action name"
        return 1
    fi
    if [ "${DRY_RUN:-0}" = "1" ]; then
        log_dryrun "Would consume action record: [$component] $name"
        return 0
    fi
    [ -f "$MANIFEST_FILE" ] || return 0
    manifest_lock || return 1
    local rc=0
    _manifest_remove_action_body "$component" "$name" || rc=$?
    manifest_unlock
    return "$rc"
}

_manifest_remove_package_body() {
    # $1=name $2=component — held under the reentrant manifest lock, with
    # manifest_load() as the fail-closed gate exactly like the group
    # consumers. The python re-reads the file under the lock (no rewrite
    # at all when nothing matches).
    if ! manifest_load; then
        log_error "Manifest at $MANIFEST_FILE is corrupt/invalid; refusing to consume package record $1"
        return 1
    fi
    sudo python3 -c "$_MANIFEST_ATOMIC_WRITE_PY"'import json, sys, os
mp, name, comp = sys.argv[1:4]
if not os.path.exists(mp):
    sys.exit(0)
d = json.load(open(mp))
d.setdefault("packages", [])
before = len(d["packages"])
d["packages"] = [p for p in d["packages"]
                 if not (p.get("name") == name and p.get("component") == comp)]
if len(d["packages"]) == before:
    sys.exit(0)
atomic_write_json(mp, d)
' "$MANIFEST_FILE" "$1" "$2"
}

manifest_remove_package() {
    # $1=name $2=component — consume the ownership entry. Call ONLY after
    # a successful removal whose absence a package-manager query verified
    # (or after verifying the package is already absent). Single
    # exception: the fingerprint prebuilt installer's
    # continuity-revoke-before-candidate — revoking a stale
    # libfprint-crfpmoc ownership record BEFORE the candidate
    # transaction when ownership continuity cannot be proven, so a
    # later candidate install can never make the stale identity
    # removable again (the candidate transaction is refused if this
    # revoke cannot be persisted).
    local name="${1:-}" component="${2:-}"
    if [ -z "$name" ] || [ -z "$component" ]; then
        log_error "manifest_remove_package requires a non-empty package name and component"
        return 1
    fi
    if [ "${DRY_RUN:-0}" = "1" ]; then
        log_dryrun "Would consume package ownership record: [$component] $name"
        return 0
    fi
    [ -f "$MANIFEST_FILE" ] || return 0
    manifest_lock || return 1
    local rc=0
    _manifest_remove_package_body "$name" "$component" || rc=$?
    manifest_unlock
    return "$rc"
}

_manifest_remove_service_body() {
    # $1=name $2=component $3=scope — held under the reentrant manifest
    # lock, with manifest_load() as the fail-closed gate exactly like
    # the package consumer. The python re-reads the file under the lock
    # (no rewrite at all when nothing matches). Removes ALL records
    # matching name+component+effective-scope, mirroring
    # manifest_remove_package's duplicate semantics (a record's missing
    # scope field reads as "system"; empty $3 matches any scope, the
    # legacy 2-arg form of manifest_has_service).
    if ! manifest_load; then
        log_error "Manifest at $MANIFEST_FILE is corrupt/invalid; refusing to consume service record $1"
        return 1
    fi
    sudo python3 -c "$_MANIFEST_ATOMIC_WRITE_PY"'# MANIFEST_REMOVE_SERVICE
import json, sys, os
mp, name, comp, scope = sys.argv[1:5]
if not os.path.exists(mp):
    sys.exit(0)
d = json.load(open(mp))
d.setdefault("services", [])
before = len(d["services"])
d["services"] = [s for s in d["services"]
                if not (isinstance(s, dict) and s.get("name") == name
                        and s.get("component") == comp
                        and (not scope or s.get("scope", "system") == scope))]
if len(d["services"]) == before:
    sys.exit(0)
atomic_write_json(mp, d)
' "$MANIFEST_FILE" "$1" "$2" "${3:-}"
}

manifest_remove_service() {
    # $1=name $2=component [$3=scope] — consume the service record(s).
    # Call ONLY after the recorded service state was restored (or
    # deliberately deferred past the restore, Stage 6B); on failure the
    # record is retained for a later retry. Idempotent rc 0 when no
    # record matches.
    local name="${1:-}" component="${2:-}" scope="${3:-}"
    if [ -z "$name" ] || [ -z "$component" ]; then
        log_error "manifest_remove_service requires a non-empty service name and component"
        return 1
    fi
    if [ "${DRY_RUN:-0}" = "1" ]; then
        log_dryrun "Would consume service record: [$component] $name${scope:+ scope=$scope}"
        return 0
    fi
    [ -f "$MANIFEST_FILE" ] || return 0
    manifest_lock || return 1
    local rc=0
    _manifest_remove_service_body "$name" "$component" "$scope" || rc=$?
    manifest_unlock
    return "$rc"
}

_manifest_migrate_service_scope_body() {
    # $1=name $2=component $3=from-scope $4=to-scope — held under the
    # reentrant manifest lock, with manifest_load() as the fail-closed
    # gate exactly like the service consumer. The python re-reads the
    # file under the lock and rewrites NOTHING unless the migration is
    # unambiguous: zero from-scope matches is an idempotent no-op (rc
    # 0); exactly one match and zero to-scope records rewrites that
    # record's scope and sets scope_migrated_unverified=true
    # (was_enabled/was_active verbatim — they were captured from the
    # WRONG manager, so they are flagged untrusted, never trusted as
    # the to-scope original state; R73-03A1); anything else
    # (duplicate from-scope records, or a to-scope record already
    # present) is rc 1 with no write.
    if ! manifest_load; then
        log_error "Manifest at $MANIFEST_FILE is corrupt/invalid; refusing to migrate service record $1 scope"
        return 1
    fi
    sudo python3 -c "$_MANIFEST_ATOMIC_WRITE_PY"'# MANIFEST_MIGRATE_SERVICE_SCOPE
import json, sys, os
mp, name, comp, from_scope, to_scope = sys.argv[1:6]
if not os.path.exists(mp):
    sys.exit(0)
d = json.load(open(mp))
d.setdefault("services", [])
matches = [s for s in d["services"]
           if isinstance(s, dict) and s.get("name") == name
           and s.get("component") == comp
           and s.get("scope", "system") == from_scope]
targets = [s for s in d["services"]
           if isinstance(s, dict) and s.get("name") == name
           and s.get("component") == comp
           and s.get("scope", "system") == to_scope]
if not matches:
    sys.exit(0)
if len(matches) == 1 and not targets:
    matches[0]["scope"] = to_scope
    matches[0]["scope_migrated_unverified"] = True
    atomic_write_json(mp, d)
    sys.exit(0)
sys.exit(1)
' "$MANIFEST_FILE" "$1" "$2" "$3" "$4"
}

manifest_migrate_service_scope() {
    # $1=name $2=component $3=from-scope $4=to-scope — rewrite the
    # single from-scope service record to the to-scope (R73-03A legacy
    # scope repair), flagging it scope_migrated_unverified=true: the
    # preserved was_* values came from the wrong manager and must not
    # be trusted as the to-scope original state (R73-03A1). Idempotent
    # rc 0 when no record matches or the
    # manifest is absent; rc 1 (no write) when the migration would be
    # ambiguous. Callers must treat rc 1 as a refusal, never as a
    # partial success. DRY_RUN evaluates the same predicate read-only
    # and previews exactly that verdict (rc 0 migrate/no-op preview,
    # rc 1 refusal preview), never mutating.
    local name="${1:-}" component="${2:-}" from_scope="${3:-}" to_scope="${4:-}"
    if [ -z "$name" ] || [ -z "$component" ]; then
        log_error "manifest_migrate_service_scope requires a non-empty service name and component"
        return 1
    fi
    case "$from_scope" in
        system | user) ;;
        *)
            log_error "manifest_migrate_service_scope requires a from-scope of 'system' or 'user' (got '${from_scope}')"
            return 1
            ;;
    esac
    case "$to_scope" in
        system | user) ;;
        *)
            log_error "manifest_migrate_service_scope requires a to-scope of 'system' or 'user' (got '${to_scope}')"
            return 1
            ;;
    esac
    if [ "${DRY_RUN:-0}" = "1" ]; then
        # Evaluate the migration read-only (probe-class: manifest_load
        # + a python count of the effective-scope from/to records,
        # the same matching predicate as the writer body) so the dry
        # preview cannot bless a call the real writer would refuse:
        # exactly one from-scope record and zero to-scope records
        # previews the migration (rc 0); zero from-scope matches is
        # an rc 0 no-op preview; duplicate from-scope records or an
        # existing to-scope record is a refusal preview (log_error,
        # rc 1), exactly like the real writer. No lock, no write.
        if ! manifest_load; then
            log_error "Would REFUSE to migrate service record scope: [$component] $name scope=$from_scope->$to_scope (manifest at $MANIFEST_FILE is corrupt/invalid)"
            return 1
        fi
        if [ "$MANIFEST_CREATED" = "1" ]; then
            log_dryrun "Would migrate service record scope: [$component] $name scope=$from_scope->$to_scope (no matching record; no-op)"
            return 0
        fi
        local dry_rc=0
        # R73-09 sentinel (see manifest_has_target): 0=would-migrate,
        # 10=no-match, 11=would-refuse, 20=corrupt (any other rc,
        # incl. a missing python3, also maps to the refusal below).
        printf '%s' "$MANIFEST_JSON" | python3 -c '
# R73_PROBE_MIGRATE_SERVICE_SCOPE_DRY
import json, sys
try:
    data = json.load(sys.stdin)
    name, comp, from_scope, to_scope = sys.argv[1:5]
    services = data.get("services", []) or []
    matches = sum(1 for s in services
                  if isinstance(s, dict) and s.get("name") == name
                  and s.get("component") == comp
                  and s.get("scope", "system") == from_scope)
    targets = sum(1 for s in services
                  if isinstance(s, dict) and s.get("name") == name
                  and s.get("component") == comp
                  and s.get("scope", "system") == to_scope)
    if not matches:
        sys.exit(10)
    if matches == 1 and not targets:
        sys.exit(0)
    sys.exit(11)
except Exception:
    sys.exit(20)
' "$name" "$component" "$from_scope" "$to_scope" 2> /dev/null || dry_rc=$?
        case "$dry_rc" in
            0)
                log_dryrun "Would migrate service record scope: [$component] $name scope=$from_scope->$to_scope; original enabled/active state unverified — operator confirmation required before restore"
                return 0
                ;;
            10)
                log_dryrun "Would migrate service record scope: [$component] $name scope=$from_scope->$to_scope (no matching record; no-op)"
                return 0
                ;;
            11)
                log_error "Would REFUSE to migrate service record scope: [$component] $name scope=$from_scope->$to_scope (ambiguous migration: duplicate from-scope records or a to-scope record already exists)"
                return 1
                ;;
            *)
                log_error "Would REFUSE to migrate service record scope: [$component] $name scope=$from_scope->$to_scope (could not evaluate the migration against the manifest)"
                return 1
                ;;
        esac
    fi
    [ -f "$MANIFEST_FILE" ] || return 0
    manifest_lock || return 1
    local rc=0
    _manifest_migrate_service_scope_body "$name" "$component" "$from_scope" "$to_scope" || rc=$?
    manifest_unlock
    return "$rc"
}

_manifest_remove_record_body() {
    # $1=target $2=component — held under the reentrant manifest lock, with
    # manifest_load() as the fail-closed gate exactly like the package
    # consumer. The python re-reads the file under the lock (no rewrite at
    # all when nothing matches). Consumes ONLY exact target+component
    # records; callers must have established provenance before stripping.
    if ! manifest_load; then
        log_error "Manifest at $MANIFEST_FILE is corrupt/invalid; refusing to consume record $1"
        return 1
    fi
    sudo python3 -c "$_MANIFEST_ATOMIC_WRITE_PY"'# MANIFEST_REMOVE_RECORD
import json, sys, os
mp, target, comp = sys.argv[1:4]
if not os.path.exists(mp):
    sys.exit(0)
d = json.load(open(mp))
d.setdefault("records", [])
before = len(d["records"])
d["records"] = [r for r in d["records"]
                if not (isinstance(r, dict) and r.get("target") == target and r.get("component") == comp)]
if len(d["records"]) == before:
    sys.exit(0)
atomic_write_json(mp, d)
' "$MANIFEST_FILE" "$1" "$2"
}

manifest_remove_record() {
    # $1=target $2=component — consume exact records[] entries for the
    # target. Used by the fingerprint seed gate (R73-02) to strip a legacy
    # no-evidence seed record BEFORE rollback so rollback cannot delete a
    # seed it has no install-time evidence for. Callers must check
    # manifest_record_provenance first and handle rc1 as "record retained".
    local target="${1:-}" component="${2:-}"
    if [ -z "$target" ] || [ -z "$component" ]; then
        log_error "manifest_remove_record requires a non-empty target and component"
        return 1
    fi
    if [ "${DRY_RUN:-0}" = "1" ]; then
        log_dryrun "Would consume record in manifest: [$component] $target"
        return 0
    fi
    [ -f "$MANIFEST_FILE" ] || return 0
    manifest_lock || return 1
    local rc=0
    _manifest_remove_record_body "$target" "$component" || rc=$?
    manifest_unlock
    return "$rc"
}

_manifest_mark_record_added_body() {
    # $1=target $2=component — held under the reentrant manifest lock, with
    # manifest_load() as the fail-closed gate exactly like the record
    # consumer above. The python re-reads the file under the lock and sets
    # added_by_project=true ONLY on the single exact target+component
    # record that carries the Stage-4 intent shape (was_existing is False
    # and the flag is not already True). already-True is an idempotent rc0
    # and was_existing=true is an rc0 no-op (pre-existing targets never
    # gain creation evidence); missing/duplicate/non-bool/corrupt matches
    # refuse rc1 with NO write at all. backup/installed_at are never
    # touched (the only mutation is the flag key itself).
    if ! manifest_load; then
        log_error "Manifest at $MANIFEST_FILE is corrupt/invalid; refusing to mark record $1 as added_by_project"
        return 1
    fi
    sudo python3 -c "$_MANIFEST_ATOMIC_WRITE_PY"'# MANIFEST_COMPLETE_SEED
import json, sys, os
mp, target, comp = sys.argv[1:4]
try:
    if not os.path.isfile(mp):
        sys.exit(1)
    d = json.load(open(mp))
    records = d.get("records", [])
    if not isinstance(records, list):
        sys.exit(1)
    matches = [r for r in records
               if isinstance(r, dict) and r.get("target") == target and r.get("component") == comp]
    if len(matches) != 1:
        sys.exit(1)
    rec = matches[0]
    was_existing = rec.get("was_existing")
    if not isinstance(was_existing, bool):
        sys.exit(1)
    if "added_by_project" in rec and not isinstance(rec.get("added_by_project"), bool):
        sys.exit(1)
    if was_existing is True:
        sys.exit(0)
    if rec.get("added_by_project") is True:
        sys.exit(0)
    rec["added_by_project"] = True
except SystemExit:
    raise
except Exception:
    sys.exit(1)
atomic_write_json(mp, d)
' "$MANIFEST_FILE" "$1" "$2"
}

manifest_mark_record_added() {
    # $1=target $2=component — Stage-4 seed completion upgrade (R73-02
    # two-phase): Phase 1 (install time, before first driver use) records
    # only an intent {was_existing:false} with NO added_by_project flag;
    # this writer promotes that exact intent to created evidence
    # (added_by_project=true) after the deployment actually completed.
    # Migration note: was_existing=false+added_by_project=true records
    # minted by the pre-Stage-4 PR code are grandfathered as created
    # (indistinguishable from a genuinely completed install; that minting
    # only exists on unmerged PR #73, so the population is PR testers).
    # Downgrade-safe: pre-flag readers treat an intent record as legacy
    # and keep the seed. Validator + provenance need ZERO changes: the
    # flag is already validated and already the created discriminator.
    local target="${1:-}" component="${2:-}"
    if [ -z "$target" ] || [ -z "$component" ]; then
        log_error "manifest_mark_record_added requires a non-empty target and component"
        return 1
    fi
    if [ "${DRY_RUN:-0}" = "1" ]; then
        log_dryrun "Would mark record in manifest as added_by_project: [$component] $target"
        return 0
    fi
    if [ ! -f "$MANIFEST_FILE" ]; then
        log_error "Manifest at $MANIFEST_FILE is missing; refusing to mark record $target as added_by_project (no record to upgrade)"
        return 1
    fi
    manifest_lock || return 1
    local rc=0
    _manifest_mark_record_added_body "$target" "$component" || rc=$?
    manifest_unlock
    return "$rc"
}

_manifest_mark_service_mutated_body() {
    # $1=unit $2=component $3=scope — held under the reentrant manifest
    # lock, with manifest_load() as the fail-closed gate exactly like
    # _manifest_mark_record_added_body. The python re-reads the file
    # under the lock and promotes ONLY the single exact
    # name+component+effective-scope record: project_mutated is set to
    # true when it is currently false OR absent (a legacy record gains
    # the field; promotion is monotonic and never demotes).
    # already-true is an idempotent rc0 with no write when no pending
    # journal remains; already-true + attempt_pending=true (or a stray
    # pending_pre_state) clears the journal in the same write instead.
    # Promotion sets attempt_pending=false and drops pending_pre_state
    # atomically with project_mutated=true. Missing/duplicate/
    # non-bool/corrupt matches refuse rc1 with NO write.
    # Fail-closed BEFORE the idempotent exit: a
    # scope_migrated_unverified=true record (rollback's exact
    # `is True` predicate; its was_* values are untrusted) or an
    # inconsistent was_present=false record (a true was_enabled/
    # was_active) refuses rc1 even when already-true.
    # was_present/was_enabled/was_active are never touched (the only
    # mutations are the provenance keys themselves). The write uses
    # the STRICT durability fragment (fsync errors propagate).
    if ! manifest_load; then
        log_error "Manifest at $MANIFEST_FILE is corrupt/invalid; refusing to mark service $1 as project_mutated"
        return 1
    fi
    sudo python3 -c "$_MESON_TXN_DURABILITY_PY"'# MANIFEST_SERVICE_MUTATED
import json, sys, os
mp, name, comp, scope = sys.argv[1:5]
try:
    if not os.path.isfile(mp):
        sys.exit(1)
    d = json.load(open(mp))
    services = d.get("services", [])
    if not isinstance(services, list):
        sys.exit(1)
    matches = [s for s in services
               if isinstance(s, dict) and s.get("name") == name and s.get("component") == comp
               and s.get("scope", "system") == scope]
    if len(matches) != 1:
        sys.exit(1)
    rec = matches[0]
    if not isinstance(rec.get("was_enabled"), bool) \
            or not isinstance(rec.get("was_active"), bool):
        sys.exit(1)
    if "was_present" in rec and not isinstance(rec.get("was_present"), bool):
        sys.exit(1)
    if "project_mutated" in rec and not isinstance(rec.get("project_mutated"), bool):
        sys.exit(1)
    if "attempt_pending" in rec and not isinstance(rec.get("attempt_pending"), bool):
        sys.exit(1)
    if "pending_pre_state" in rec and rec.get("pending_pre_state") not in (
            "absent", "present:0:0", "present:0:1",
            "present:1:0", "present:1:1"):
        sys.exit(1)
    if rec.get("scope_migrated_unverified") is True:
        sys.exit(1)
    if rec.get("was_present") is False and (rec.get("was_enabled") or rec.get("was_active")):
        sys.exit(1)
    if rec.get("project_mutated") is True:
        if rec.get("attempt_pending") is not True and "pending_pre_state" not in rec:
            sys.exit(0)
        # already promoted but carrying a pending journal (tamper or
        # an operator resolve): clear it in this write.
        rec["attempt_pending"] = False
        rec.pop("pending_pre_state", None)
    else:
        rec["project_mutated"] = True
        rec["attempt_pending"] = False
        rec.pop("pending_pre_state", None)
except SystemExit:
    raise
except Exception:
    sys.exit(1)
atomic_write_json(mp, d)
' "$MANIFEST_FILE" "$1" "$2" "$3"
}

manifest_mark_service_mutated() {
    # $1=unit $2=component $3=scope — promote the exact service record
    # to project_mutated=true (#64 two-phase power provenance): Phase 1
    # (pre-package capture) mints the record unpromoted
    # (project_mutated=false); this writer is called only after a
    # verified project mutation (an attempt resolved by a live-state
    # difference vs the journal pending_pre_state; never promoted
    # unconditionally — an enable that is a no-op against an already
    # enabled+active pre-state resolves equal and stays unpromoted).
    # Promoting atomically clears attempt_pending/pending_pre_state.
    # Rollback consumes an unpromoted, resolved (attempt_pending=false)
    # record with NO systemctl verbs, RETAINS an unpromoted pending
    # record (outcome unknown), and acts on a promoted/absent-field
    # record exactly as the legacy paths do. Downgrade-safe note:
    # pre-field readers ignore
    # the key and treat the record as legacy proven (see the validator
    # downgrade note); do not downgrade between install and uninstall.
    local unit="${1:-}" component="${2:-}" scope="${3:-}"
    if [ -z "$unit" ] || [ -z "$component" ]; then
        log_error "manifest_mark_service_mutated requires a non-empty unit and component"
        return 1
    fi
    case "$scope" in
        system | user) ;;
        *)
            log_error "manifest_mark_service_mutated requires an explicit scope of 'system' or 'user' for $unit (got '${scope}')"
            return 1
            ;;
    esac
    if [ "${DRY_RUN:-0}" = "1" ]; then
        log_dryrun "Would mark service in manifest as project_mutated: [$component] $unit scope=$scope"
        return 0
    fi
    if [ ! -f "$MANIFEST_FILE" ]; then
        log_error "Manifest at $MANIFEST_FILE is missing; refusing to mark service $unit as project_mutated (no record to promote)"
        return 1
    fi
    manifest_lock || return 1
    local rc=0
    _manifest_mark_service_mutated_body "$unit" "$component" "$scope" || rc=$?
    manifest_unlock
    return "$rc"
}

_manifest_mark_service_attempt_pending_body() {
    # $1=unit $2=component $3=scope $4=pre_state (also passed via env) —
    # held under the reentrant manifest lock, with manifest_load() as
    # the fail-closed gate exactly like the promoted writer above.
    # Begin-attempt journal write (R74): in ONE atomic write it
    # refreshes was_present/was_enabled/was_active from the freshly
    # probed live pre-state ($4) and sets attempt_pending=true +
    # pending_pre_state=$4. Refreshing on every attempt is what makes
    # a retry after a PROVEN no-change attempt re-baseline to the
    # current (possibly admin-changed) state BEFORE any new mutation,
    # so the resolve diff is always against this attempt's pre-state,
    # never against a stale first-wins capture. Only a NEVER_MUTATED
    # record (project_mutated=false + attempt_pending=false, no stray
    # pending_pre_state) may begin; anything else (pending, legacy,
    # mutated, unverified, inconsistent, duplicate, non-bool journal
    # fields) refuses rc1 with NO write. The pre-state travels via
    # `sudo env` (argv stays mp/name/comp/scope, argc=6 for the test
    # stubs) and is re-validated in python. STRICT durability write.
    if ! manifest_load; then
        log_error "Manifest at $MANIFEST_FILE is corrupt/invalid; refusing to mark service $1 attempt pending"
        return 1
    fi
    sudo env CROS_ENABLEMENT_SERVICE_ATTEMPT_PRE="${4:-}" python3 -c "$_MESON_TXN_DURABILITY_PY"'# MANIFEST_SERVICE_ATTEMPT_PENDING
import json, sys, os
mp, name, comp, scope = sys.argv[1:5]
try:
    pre = os.environ.get("CROS_ENABLEMENT_SERVICE_ATTEMPT_PRE", "")
    if pre not in ("absent", "present:0:0", "present:0:1",
                   "present:1:0", "present:1:1"):
        sys.exit(1)
    if not os.path.isfile(mp):
        sys.exit(1)
    d = json.load(open(mp))
    services = d.get("services", [])
    if not isinstance(services, list):
        sys.exit(1)
    matches = [s for s in services
               if isinstance(s, dict) and s.get("name") == name and s.get("component") == comp
               and s.get("scope", "system") == scope]
    if len(matches) != 1:
        sys.exit(1)
    rec = matches[0]
    if not isinstance(rec.get("was_enabled"), bool) \
            or not isinstance(rec.get("was_active"), bool):
        sys.exit(1)
    if "was_present" in rec and not isinstance(rec.get("was_present"), bool):
        sys.exit(1)
    if "project_mutated" in rec and not isinstance(rec.get("project_mutated"), bool):
        sys.exit(1)
    if "attempt_pending" in rec and not isinstance(rec.get("attempt_pending"), bool):
        sys.exit(1)
    if "pending_pre_state" in rec and rec.get("pending_pre_state") not in (
            "absent", "present:0:0", "present:0:1",
            "present:1:0", "present:1:1"):
        sys.exit(1)
    if rec.get("scope_migrated_unverified") is True:
        sys.exit(1)
    if rec.get("was_present") is False and (rec.get("was_enabled") or rec.get("was_active")):
        sys.exit(1)
    if rec.get("project_mutated") is not False:
        sys.exit(1)
    if rec.get("attempt_pending") is not False:
        sys.exit(1)
    if "pending_pre_state" in rec:
        sys.exit(1)
    if pre == "absent":
        rec["was_present"] = False
        rec["was_enabled"] = False
        rec["was_active"] = False
    else:
        _pre_enabled, _pre_active = pre.split(":")[1:3]
        rec["was_present"] = True
        rec["was_enabled"] = _pre_enabled == "1"
        rec["was_active"] = _pre_active == "1"
    rec["attempt_pending"] = True
    rec["pending_pre_state"] = pre
except SystemExit:
    raise
except Exception:
    sys.exit(1)
atomic_write_json(mp, d)
' "$MANIFEST_FILE" "$1" "$2" "$3" "$4"
}

manifest_mark_service_attempt_pending() {
    # $1=unit $2=component $3=scope $4=pre_state — begin one journaled
    # mutation attempt (R74): callers probe the live pre-state FIRST
    # (unknown => abort before the operation), then call this writer;
    # if the write fails the operation must never start. DRY_RUN is
    # log-only rc0 (no probe/write/lock), like the promoted writer;
    # argument validation still runs first so a dry run cannot bless
    # a call the real writer would refuse.
    local unit="${1:-}" component="${2:-}" scope="${3:-}" pre_state="${4:-}"
    if [ -z "$unit" ] || [ -z "$component" ]; then
        log_error "manifest_mark_service_attempt_pending requires a non-empty unit and component"
        return 1
    fi
    case "$scope" in
        system | user) ;;
        *)
            log_error "manifest_mark_service_attempt_pending requires an explicit scope of 'system' or 'user' for $unit (got '${scope}')"
            return 1
            ;;
    esac
    case "$pre_state" in
        absent | present:0:0 | present:0:1 | present:1:0 | present:1:1) ;;
        *)
            log_error "manifest_mark_service_attempt_pending requires a live pre-state of 'absent' or 'present:<0|1>:<0|1>' for $unit (got '${pre_state}')"
            return 1
            ;;
    esac
    if [ "${DRY_RUN:-0}" = "1" ]; then
        log_dryrun "Would mark service attempt pending in manifest: [$component] $unit scope=$scope pre=$pre_state"
        return 0
    fi
    if [ ! -f "$MANIFEST_FILE" ]; then
        log_error "Manifest at $MANIFEST_FILE is missing; refusing to mark service $unit attempt pending (no record to journal)"
        return 1
    fi
    manifest_lock || return 1
    local rc=0
    _manifest_mark_service_attempt_pending_body "$unit" "$component" "$scope" "$pre_state" || rc=$?
    manifest_unlock
    return "$rc"
}

_manifest_clear_service_attempt_pending_body() {
    # $1=unit $2=component $3=scope — held under the reentrant manifest
    # lock, with manifest_load() as the fail-closed gate. Resolve-equal
    # journal write (R74): sets attempt_pending=false and drops
    # pending_pre_state in ONE atomic write (STRICT durability), so a
    # pending record becomes NEVER_MUTATED (verb-less consume at
    # rollback is then justified by the proven net-zero). Only an
    # unpromoted (project_mutated=false) record may be cleared this
    # way — a promoted record clears its journal through the promote
    # writer above. Already-clear (attempt_pending=false and no
    # pending_pre_state) is an idempotent rc0 with no write; a
    # HEAD-implied pending record (attempt_pending absent) clears by
    # gaining the explicit false. was_* are never touched here.
    if ! manifest_load; then
        log_error "Manifest at $MANIFEST_FILE is corrupt/invalid; refusing to clear service $1 attempt pending"
        return 1
    fi
    sudo python3 -c "$_MESON_TXN_DURABILITY_PY"'# MANIFEST_SERVICE_ATTEMPT_CLEAR
import json, sys, os
mp, name, comp, scope = sys.argv[1:5]
try:
    if not os.path.isfile(mp):
        sys.exit(1)
    d = json.load(open(mp))
    services = d.get("services", [])
    if not isinstance(services, list):
        sys.exit(1)
    matches = [s for s in services
               if isinstance(s, dict) and s.get("name") == name and s.get("component") == comp
               and s.get("scope", "system") == scope]
    if len(matches) != 1:
        sys.exit(1)
    rec = matches[0]
    if not isinstance(rec.get("was_enabled"), bool) \
            or not isinstance(rec.get("was_active"), bool):
        sys.exit(1)
    if "was_present" in rec and not isinstance(rec.get("was_present"), bool):
        sys.exit(1)
    if "project_mutated" in rec and not isinstance(rec.get("project_mutated"), bool):
        sys.exit(1)
    if "attempt_pending" in rec and not isinstance(rec.get("attempt_pending"), bool):
        sys.exit(1)
    if "pending_pre_state" in rec and rec.get("pending_pre_state") not in (
            "absent", "present:0:0", "present:0:1",
            "present:1:0", "present:1:1"):
        sys.exit(1)
    if rec.get("scope_migrated_unverified") is True:
        sys.exit(1)
    if rec.get("was_present") is False and (rec.get("was_enabled") or rec.get("was_active")):
        sys.exit(1)
    if rec.get("project_mutated") is not False:
        sys.exit(1)
    if rec.get("attempt_pending") is False and "pending_pre_state" not in rec:
        sys.exit(0)
    rec["attempt_pending"] = False
    rec.pop("pending_pre_state", None)
except SystemExit:
    raise
except Exception:
    sys.exit(1)
atomic_write_json(mp, d)
' "$MANIFEST_FILE" "$1" "$2" "$3"
}

manifest_clear_service_attempt_pending() {
    # $1=unit $2=component $3=scope — resolve a pending attempt as
    # proven no-mutation. Automatic cleanup requires a live state equal
    # to pending_pre_state, or proof under the operation lock that this
    # invocation never dispatched the journaled operation. DRY_RUN
    # logs only (no probe/write/lock), like the promoted writer.
    local unit="${1:-}" component="${2:-}" scope="${3:-}"
    if [ -z "$unit" ] || [ -z "$component" ]; then
        log_error "manifest_clear_service_attempt_pending requires a non-empty unit and component"
        return 1
    fi
    case "$scope" in
        system | user) ;;
        *)
            log_error "manifest_clear_service_attempt_pending requires an explicit scope of 'system' or 'user' for $unit (got '${scope}')"
            return 1
            ;;
    esac
    if [ "${DRY_RUN:-0}" = "1" ]; then
        log_dryrun "Would clear service attempt pending in manifest: [$component] $unit scope=$scope"
        return 0
    fi
    if [ ! -f "$MANIFEST_FILE" ]; then
        log_error "Manifest at $MANIFEST_FILE is missing; refusing to clear service $unit attempt pending (no record to resolve)"
        return 1
    fi
    manifest_lock || return 1
    local rc=0
    _manifest_clear_service_attempt_pending_body "$unit" "$component" "$scope" || rc=$?
    manifest_unlock
    return "$rc"
}

# A byte comparison alone cannot distinguish a restored original from a
# later deployment of the same unit. Pin the opened file throughout the
# digest and verify that its path still names that exact file afterwards.
_MANIFEST_UNIT_IDENTITY_PY='
import hashlib, os, stat

def unit_identity(path):
    def key(st):
        return (st.st_dev, st.st_ino, st.st_ctime_ns)
    entry = os.lstat(path)
    link = ""
    if stat.S_ISLNK(entry.st_mode):
        literal = os.fsencode(os.readlink(path))
        link_key = key(entry) + (hashlib.sha256(literal).hexdigest(),)
        # A persistent systemd mask is the link itself. Never open a
        # device or treat any other special-file referent as a unit.
        if literal == b"/dev/null":
            if key(entry) != key(os.lstat(path)):
                raise OSError("mask changed during verification")
            return "mask:%d:%d:%d:%s" % link_key
        link = "link:%d:%d:%d:%s:" % link_key
    target = os.stat(path)
    if not stat.S_ISREG(target.st_mode):
        raise OSError("not a regular unit file")
    digest = hashlib.sha256()
    fd = os.open(os.path.realpath(path), os.O_RDONLY | os.O_NOFOLLOW | os.O_NONBLOCK)
    with os.fdopen(fd, "rb") as f:
        if key(target) != key(os.fstat(fd)):
            raise OSError("unit changed before verification")
        for chunk in iter(lambda: f.read(65536), b""):
            digest.update(chunk)
        if key(target) != key(os.stat(path)) or key(entry) != key(os.lstat(path)):
            raise OSError("unit changed during verification")
    return link + "%d:%d:%d:%s" % (key(target) + (digest.hexdigest(),))
'

manifest_unit_identity() {
    # Rollback preserves original permissions, including root-only
    # unit files. Dry runs never elevate to inspect those files.
    local reader=()
    if [ ! -r "$1" ] && [ "${DRY_RUN:-0}" != 1 ]; then reader=(sudo); fi
    "${reader[@]}" python3 -c "$_MANIFEST_UNIT_IDENTITY_PY"'
import sys
try:
    print(unit_identity(sys.argv[1]))
except (OSError, ValueError):
    sys.exit(1)
' "$1"
}

rollback_component() {
    # $1=component $2=optional comma-separated service names to SKIP in
    # this rollback (their records are retained untouched and no
    # systemctl verb runs for them; Stage 6B EC staged uninstall uses
    # this to defer the battery service restore behind its hardware
    # reset). $3=optional comma-separated components to SKIP entirely
    # (their service AND file records are retained verbatim, no
    # systemctl verb, no delete/restore, no problems[] entry for the
    # skip itself; the public dispatcher uses "ec,keyboard" for its
    # generic pass after the staged subprocesses). Both csvs travel
    # to the python body via env vars past `sudo env` so the python
    # argv stays argc=6 (see _rollback_component_body). Defaults (no
    # $2 / no $3) = empty skip sets = every record handled as before;
    # every existing direct caller (power/audio/fingerprint pass no
    # $2, keyboard/EC pass a $2 but no $3) is unchanged by the $3
    # default.
    local target_comp="${1:-all}"
    local skip_services="${2:-}"
    local skip_components="${3:-}"
    log_section "Rolling Back / Uninstalling [$target_comp]"

    # Pre-lock stage (R70-08): only the A4 regular-file check, the
    # fail-closed manifest_load below, and the dry-run return run before
    # the lock. A missing manifest is NOT an early return here any more:
    # "manifest absent + journal absent" observed pre-lock is exactly
    # the stale snapshot that missed a journal created by a concurrent
    # installer while this process waited. The authoritative absent /
    # present check is re-done under the lock further below.
    local journal_path=""
    journal_path="$(_meson_plan_journal_path)"
    if { [ -e "$MANIFEST_FILE" ] || [ -L "$MANIFEST_FILE" ]; } && [ ! -f "$MANIFEST_FILE" ]; then
        # A4: present but non-regular (directory, dangling symlink, FIFO, ...)
        # is NOT "missing": fail closed before any manifest_load/mutation,
        # leaving the path and every record untouched for manual repair.
        # Keeping this check pre-lock is safe: cooperating lock holders
        # never change the manifest's type (writers atomically replace a
        # regular file with a regular file), and the body's under-lock
        # load remains the authoritative fail-closed gate regardless.
        log_error "Manifest at $MANIFEST_FILE is not a regular file; refusing to roll back $target_comp"
        return 1
    fi

    # FAIL CLOSED before any mutation. This function used to read the manifest
    # itself (without the validator) and restored services BEFORE files, so a
    # schema-invalid record (e.g. target=12) would mutate services and then
    # throw TypeError at os.path.realpath() — a partial rollback. Validating
    # here, before DRY_RUN and before any service/file side effect, prevents
    # that. The body re-loads and validates again under the lock, and its
    # python consumes that exact under-lock MANIFEST_JSON.
    if ! manifest_load; then
        log_error "Manifest at $MANIFEST_FILE is corrupt/invalid; refusing to roll back $target_comp"
        return 1
    fi

    # Keyboard pending-evidence guard (R73-04): a staged keyboard
    # uninstall that is mid-lifecycle owns durable evidence beside
    # the manifest — the kbd-backlight-cleanup and/or
    # kbd-backlight-cleanup-done and/or
    # kbd-backlight-service-restore actions[] markers plus their
    # sidecars (kbd-backlight-cleanup-pending /
    # kbd-backlight-restore-pending, the exact filenames the
    # keyboard helpers _kbd_backlight_cleanup_file /
    # _kbd_backlight_restore_file derive from ${MANIFEST_FILE%/*}).
    # A raw rollback_component("keyboard"/"all") here would consume
    # the backlight file/service records before the cleanup gate or
    # restore the original service before files, stranding the
    # staged lifecycle. Refuse rc 1 while ANY pending evidence
    # exists: a cleanup/restore action present (manifest_has_action
    # rc 0) or corrupt (rc > 1), or either sidecar present beside
    # the manifest (including a dangling symlink). The guard sits
    # BEFORE the DRY_RUN return, so even a preview refuses. Two
    # exemptions, both guaranteeing the staged evidence cannot be
    # raw-consumed by this call: (a) the staged internal call, via
    # its non-empty $2 deferral csv (keyboard/install-keyboard.sh
    # passes the qualified backlight service names); (b) a $3
    # skip-components csv containing "keyboard" — the python body
    # then retains every keyboard record verbatim (no consume, no
    # verbs), which is exactly the dispatcher's generic "all" pass
    # after the staged subprocesses. Exemption (b) matters in
    # DRY_RUN: the staged subprocess preview consumes nothing, so
    # pending evidence is still present at the generic pass, and
    # refusing there would false-refuse a preview that already
    # succeeded. A fresh tracked keyboard WITHOUT pending evidence
    # is deliberately NOT blocked here (the public dispatcher closes
    # that path by routing through the staged uninstall; this guard
    # only stops a raw call from destroying in-flight staged
    # evidence).
    local _kbd_skip_components_exempt=0
    case ",$skip_components," in
        *",keyboard,"*) _kbd_skip_components_exempt=1 ;;
    esac
    if { [ "$target_comp" = "keyboard" ] || [ "$target_comp" = "all" ]; } && [ -z "$skip_services" ] && [ "$_kbd_skip_components_exempt" -eq 0 ]; then
        local _kbd_cleanup_rc=0 _kbd_restore_rc=0 _kbd_done_rc=0 _kbd_pending_dir="" _kbd_cleanup_sidecar="" _kbd_restore_sidecar=""
        manifest_has_action "keyboard" "kbd-backlight-cleanup" || _kbd_cleanup_rc=$?
        manifest_has_action "keyboard" "kbd-backlight-service-restore" || _kbd_restore_rc=$?
        manifest_has_action "keyboard" "kbd-backlight-cleanup-done" || _kbd_done_rc=$?
        _kbd_pending_dir="${MANIFEST_FILE%/*}"
        if [ "$_kbd_pending_dir" = "$MANIFEST_FILE" ]; then
            _kbd_pending_dir="${MANIFEST_DIR:-.}"
        fi
        _kbd_cleanup_sidecar="$_kbd_pending_dir/kbd-backlight-cleanup-pending"
        _kbd_restore_sidecar="$_kbd_pending_dir/kbd-backlight-restore-pending"
        if [ "$_kbd_cleanup_rc" -ne 1 ] || [ "$_kbd_restore_rc" -ne 1 ] || [ "$_kbd_done_rc" -ne 1 ] \
            || [ -e "$_kbd_cleanup_sidecar" ] || [ -L "$_kbd_cleanup_sidecar" ] \
            || [ -e "$_kbd_restore_sidecar" ] || [ -L "$_kbd_restore_sidecar" ]; then
            log_error "Refusing generic rollback for $target_comp: a keyboard backlight cleanup/service-restore uninstall is still pending (kbd-backlight-cleanup and/or kbd-backlight-cleanup-done and/or kbd-backlight-service-restore marker/sidecar present; records retained) — finish via the keyboard uninstall first: bash keyboard/install-keyboard.sh --uninstall"
            return 1
        fi
    fi

    # DRY_RUN MUST return before taking the lock: no lock file / sudo side
    # effect in a dry run. The fail-closed load above deliberately stays ahead
    # of this return (a missing python3 cannot be mistaken for a valid gate).
    # The pending-journal note is warn-only in dry-run (no recovery lock).
    if [ "${DRY_RUN:-0}" = "1" ]; then
        if [ -e "$journal_path" ] || [ -L "$journal_path" ]; then
            log_warn "Pending meson plan journal at $journal_path would be recovered before rollback (dry-run: no changes made)"
        fi
        log_dryrun "Rollback would process records in $MANIFEST_FILE for component: $target_comp"
        return 0
    fi

    # Lock-correct recovery + body (R70-08): take manifest_lock FIRST,
    # then recover inside it. _meson_plan_journal_recover re-reads all
    # journal state under its own nested lock acquisition (depth++ when
    # this wrapper -- or a caller's run_manifest_operation -- already
    # holds the lock), so a journal that appeared, or flipped
    # staged->attempted, while this process blocked on the lock is
    # classified from its current under-lock state: classified journals
    # commit their recorded outcomes first so deployed files gain
    # records the body below can then undo, staged is dropped, and
    # attempted-without-outcome refuses (force-attested only). Recovery
    # failure unlocks
    # and refuses the rollback with no body mutation.
    manifest_lock || return 1
    local recover_rc=0
    _meson_plan_journal_recover || recover_rc=$?
    if [ "$recover_rc" -ne 0 ]; then
        log_error "Meson plan journal recovery failed; refusing to roll back $target_comp (no rollback mutation performed)"
        manifest_unlock
        return 1
    fi
    # Still absent under the lock -> the usual rc0 no-op. (Attempted
    # recovery may have created the manifest via the batch skeleton;
    # a staged drop creates none, and no cooperating holder can create
    # one while this process holds the lock.)
    if [ ! -e "$MANIFEST_FILE" ] && [ ! -L "$MANIFEST_FILE" ]; then
        log_warn "No install manifest found at $MANIFEST_FILE. Nothing to rollback automatically."
        manifest_unlock
        return 0
    fi
    local rc=0
    # Optional $4 binds the staged EC unit to the daemon-reload
    # marker in the file-consumption transaction.
    _rollback_component_body "$target_comp" "$skip_services" "$skip_components" "${4:-}" || rc=$?
    manifest_unlock # even when python returns non-zero
    [ "$rc" -eq 0 ] && log_success "Rollback for component [$target_comp] finished!"
    return "$rc"
}

_rollback_component_body() {
    local target_comp="$1"
    local skip_services="${2:-}"
    local skip_components="${3:-}"
    local ec_unit="${4:-}"
    local rollback_writer="$_MANIFEST_ATOMIC_WRITE_PY"
    if [ -n "$ec_unit" ]; then
        rollback_writer="$_MESON_TXN_DURABILITY_PY"
    fi
    # Re-read INSIDE the lock: this is the authoritative snapshot the python
    # below consumes, so a concurrent install's record can never be dropped.
    if ! manifest_load; then
        log_error "Manifest at $MANIFEST_FILE is corrupt/invalid; refusing to roll back $target_comp"
        return 1
    fi
    if command -v python3 > /dev/null 2>&1; then
        local allowed_prefixes
        allowed_prefixes="${CROS_ENABLEMENT_ALLOWED_PREFIXES:-/etc/ /usr/ /lib/ /lib64/ /opt/ /var/lib/fprint/}"
        # Capture the python rc: a failed/unknown item must NOT be reported as
        # a successful rollback. Services are restored before files, so a
        # partial failure can leave state behind; the retained manifest
        # records (written back atomically before the python exits non-zero)
        # are what make a later retry possible.
        #
        # Three findings share one invariant here: a record is consumed ONLY
        # after its whole action has been confirmed successful. Every
        # failure/unknown goes into problems[], the whitelists
        # remaining_services / remaining_records keep everything else, and a
        # SINGLE atomic write-back happens BEFORE the single sys.exit(1).
        # argv is UNCHANGED (argc=6): the durability helper is part of the -c
        # script, not an extra argument, so the rollback stub keeps matching.
        # The skip-service csv (rollback_component $2) and the
        # skip-component csv (rollback_component $3) are threaded via
        # `sudo env CROS_ENABLEMENT_ROLLBACK_SKIP_SERVICES=…
        # CROS_ENABLEMENT_ROLLBACK_SKIP_COMPONENTS=…` (the env
        # assignments must sit past sudo to survive its env_reset), NOT
        # via a new argv entry.
        if ! printf '%s' "$MANIFEST_JSON" | sudo env CROS_ENABLEMENT_ROLLBACK_SKIP_SERVICES="$skip_services" CROS_ENABLEMENT_ROLLBACK_SKIP_COMPONENTS="$skip_components" CROS_ENABLEMENT_ROLLBACK_EC_UNIT="$ec_unit" python3 -c "$rollback_writer""$_MANIFEST_UNIT_IDENTITY_PY""$_BACKUP_RESOLVER_PY"'import json, os, re, stat, sys, shutil, glob, fnmatch, subprocess, secrets
from collections import Counter

manifest_path = sys.argv[1]
target_comp = sys.argv[2]
backup_base = sys.argv[3]
allowed_prefixes = tuple(sys.argv[4].split())

# Unknown original state is NOT false. A missing/wrong-typed was_* field must
# never authorize a destructive action (delete / disable / stop / gpasswd).
UNKNOWN = object()
problems = []   # single source of truth for the final rc

# Deferred services (rollback_component $2, threaded via env so argv
# stays argc=6): matches are retained untouched — no systemctl call,
# no problems[] entry (their restore is owned by a later stage,
# Stage 6B). Grammar (R73-03A): each csv token is "name@scope" (split
# on the LAST "@"; the suffix is a scope only when it is exactly
# "system"/"user") or a bare "name". A bare name defers every scope
# (legacy compat); "name@scope" defers only that effective scope.
# Empty/unset = empty set = legacy behavior.
SKIP_SERVICES = set()
for _skip_tok in os.environ.get(
        "CROS_ENABLEMENT_ROLLBACK_SKIP_SERVICES", "").split(","):
    if not _skip_tok:
        continue
    _skip_parts = _skip_tok.rsplit("@", 1)
    if len(_skip_parts) == 2 and _skip_parts[1] in ("system", "user"):
        SKIP_SERVICES.add((_skip_parts[0], _skip_parts[1]))
    else:
        SKIP_SERVICES.add((_skip_tok, None))

# Skipped components (rollback_component $3, same env threading):
# every service/record whose component is listed is retained
# verbatim — no systemctl verb, no delete/restore, no problems[]
# entry for the skip itself. actions[]/packages[] are untouched by
# this rollback either way (existing contract: this body rewrites
# only records/services). Empty/unset = empty set = legacy behavior.
SKIP_COMPONENTS = {
    _skip_comp for _skip_comp in os.environ.get(
        "CROS_ENABLEMENT_ROLLBACK_SKIP_COMPONENTS", "").split(",")
    if _skip_comp
}

def prefix_match(cand, patterns):
    # Boundary-aware mirror of the meson parser prefix_match: literal
    # canonical boundary check for EVERY pattern first (realpath(p)+"/"),
    # then fnmatch only for glob-char patterns (test seam). A slashless
    # literal "/usr/lib" therefore cannot smuggle in "/usr/libexec/...".
    for p in patterns:
        cp = os.path.realpath(p).rstrip("/") + "/"
        if cand == cp.rstrip("/") or cand.startswith(cp):
            return True
    for p in patterns:
        if "*" in p or "?" in p or "[" in p:
            if fnmatch.fnmatch(cand, p):
                return True
    return False

def in_scope(path):
    return prefix_match(path, allowed_prefixes)

def problem(kind, detail):
    problems.append("%s %s" % (kind, detail))
    print("  [WARN] %s %s" % (kind, detail), file=sys.stderr)

# R73-11: exact systemctl unit-absent recognition. systemctl is always run
# with LC_ALL=C (subprocess env below, plus LC_ALL=C in the --user sudo env
# argv, which sudo would otherwise strip), so the English forms are stable.
# The real forms must match the WHOLE single stderr line: enable/disable
# "Unit ... does not exist" (rc 1, short and Unit-file path spellings),
# start/stop "Unit <cand> not found" (rc 5 for start on systemd 259; the
# stop spelling is tolerated cross-version), and stop-only "Unit <cand>
# not loaded" (rc 5 for stop on 259 — start with that wording never
# matches). The captured unit must be exactly the record name (or its
# .service normalization: real systemctl normalizes bare "keyd" to
# "keyd.service" in its messages), and the message verb must be the verb
# actually attempted. Any extra diagnostic line, a similar-but-different
# unit, or a verb mismatch is NOT absent.
_SYSTEMCTL_ABSENT_RES = (
    re.compile(r"Failed to (?P<verb>enable|disable) unit: Unit file /(?:[^/\s]+/)*(?P<cand>[^\s/]+) does not exist\.?"),
    re.compile(r"Failed to (?P<verb>enable|disable) unit: Unit (?P<cand>[^\s]+) does not exist\.?"),
    re.compile(r"Failed to (?P<verb>start|stop) (?P<cand>[^\s:]+): Unit (?P=cand) not found\.?"),
    re.compile(r"Failed to (?P<verb>stop) (?P<cand>[^\s:]+): Unit (?P=cand) not loaded\.?"),
)

def _systemctl_unit_absent(stderr_text, name, verb):
    lines = [ln.rstrip("\r") for ln in (stderr_text or "").splitlines() if ln.strip()]
    if len(lines) != 1:
        return False
    cands = {name}
    if "." not in name:
        cands.add(name + ".service")
    for pat in _SYSTEMCTL_ABSENT_RES:
        m = pat.fullmatch(lines[0])
        if m and m.group("verb") == verb and m.group("cand") in cands:
            return True
    return False

def _cmd_verb(argv, action):
    for tok in reversed(argv):
        if tok in ("enable", "disable", "start", "stop"):
            return tok
    return action.rsplit(" ", 1)[-1]

def run_cmd(argv, name, action, absent_goal_ok=False):
    """True only when the command exits 0; spawn errors count as failures."""
    try:
        p = subprocess.run(argv, stdout=subprocess.DEVNULL,
                           stderr=subprocess.PIPE, text=True,
                           errors="replace", timeout=30,
                           env={**os.environ, "LC_ALL": "C"})
    except (OSError, subprocess.TimeoutExpired, ValueError) as e:
        # ValueError: embedded NUL in argv (defense in depth behind the
        # manifest validator, which now rejects NUL in every str field).
        problem("SERVICE_RESTORE_FAILED",
                "name=%s action=%s rc=spawn-error stderr=%s" %
                (name, action, repr(str(e))[:200]))
        return False
    if p.returncode != 0:
        # Per-call goal-achieved exemption: the recorded original state is
        # disabled+inactive (the only case callers set absent_goal_ok for)
        # and systemctl says the unit is gone, so the target state already
        # holds for THIS call. Not a problem, no problems[] entry; the
        # sibling verb is still attempted on its own. Absent wording comes
        # with rc 1 for enable/disable, but on systemd 259 a stop of an
        # absent unit exits 5 ("not loaded") — rc 5 is therefore exemptable
        # ONLY for the stop verb: enable/start rc 5 are never newly
        # exempted here (and with absent_goal_ok set, the verbs attempted
        # are only disable+stop anyway).
        if absent_goal_ok:
            _verb = _cmd_verb(argv, action)
            err = p.stderr or ""
            if (p.returncode == 1 or (p.returncode == 5 and _verb == "stop")) and \
                    _systemctl_unit_absent(err, name, _verb):
                print("  [UNIT ABSENT] name=%s action=%s rc=%d stderr=%r; "
                      "target disabled+inactive state already achieved" %
                      (name, action, p.returncode, err.strip()[:200]),
                      file=sys.stderr)
                return True
        problem("SERVICE_RESTORE_FAILED",
                "name=%s action=%s rc=%d stderr=%s" %
                (name, action, p.returncode,
                 repr((p.stderr or "").strip())[:200]))
        return False
    return True

def user_manager():
    """(user, uid, xdg); xdg == "" means no reachable per-user manager."""
    user = os.environ.get("SUDO_USER", "")
    if not user or user == "root":
        return user, "", ""
    try:
        import pwd
        uid = pwd.getpwnam(user).pw_uid
    except (KeyError, OSError):
        return user, "", ""
    # Test seam: redirect the /run/user lookup into a sandbox. Production
    # uses the real /run/user; tests never write to the host /run.
    xdg_root = os.environ.get("CROS_ENABLEMENT_TEST_XDG_ROOT", "/run/user")
    xdg = os.path.join(xdg_root, str(uid))
    return user, str(uid), xdg if os.path.isdir(xdg) else ""

# Consume the EXACT document that the fail-closed manifest_load gate above
# validated (no second, unvalidated parse; no TOCTOU window). manifest_path
# is still argv[1] for the final atomic write-back.
data = json.load(sys.stdin)

# Restore systemd service states BEFORE touching files, so units are still
# present when systemctl disable/start is called.
# Supports both system and user scopes (scope field added for kbd backlight user service).
data.setdefault("services", [])
data.setdefault("packages", [])   # preserved untouched (#55): package ownership is consumed only by a verified removal
services = data["services"]
remaining_services = []
consumed_service_ids = set()   # id(), not dict equality: duplicate records must not be co-consumed

# EC Stage 5 must retain proof even if another file fails, or the
# process exits before the separate files-rolled-back marker is written.
ec_unit = os.environ.get("CROS_ENABLEMENT_ROLLBACK_EC_UNIT", "")
if ec_unit:
    reload_actions = [a for a in data.get("actions", [])
                      if a.get("component") == "ec" and a.get("name") == "uninstall-daemon-reload"]
    battery = [s for s in services if s.get("name") == "c640-battery-limit.service"
               and s.get("component") == "ec" and s.get("scope", "system") == "system"]
    if target_comp != "ec" or len(reload_actions) != 1 or len(battery) != 1 or \
            ("c640-battery-limit.service", "system") not in SKIP_SERVICES:
        sys.exit("Cannot identify the deferred EC service and reload marker")
    goal = "v1:%d:%d:" % (battery[0]["was_enabled"], battery[0]["was_active"])

# Detect conflicts before the first verb, independent of record order.
# A pending sibling must not be bypassed by a promoted duplicate.
def service_target(s):
    unit = s.get("name", "")
    return (unit if "." in unit else unit + ".service", s.get("scope", "system"))

power_targets = Counter(service_target(s) for s in services if s.get("component") == "power")
keyd_target = ("keyd.service", "system")
# Component labels do not distinguish systemd units.
keyd_count = sum(service_target(s) == keyd_target for s in services)

for svc in services:
    if target_comp != "all" and svc.get("component") != target_comp:
        remaining_services.append(svc)
        continue
    # Skipped component (after the component filter, BEFORE any
    # name/unverified/bool handling): retain the record verbatim,
    # run no systemctl verb, record no problem. This is what closes
    # the dispatcher race where a cooperating install plants a NEW
    # ec/keyboard record between the staged subprocess and this
    # generic pass — the record this pass re-reads under its lock is
    # retained, never consumed.
    if svc.get("component") in SKIP_COMPONENTS:
        print("Skipping service restore (component skipped by caller): %s" % svc.get("name"))
        remaining_services.append(svc)
        continue
    name = svc.get("name")
    if not isinstance(name, str) or name == "":
        problem("SERVICE_NAME_INVALID",
                "name=%r component=%s; record kept" % (name, svc.get("component")))
        remaining_services.append(svc)
        continue

    # Deferred by the caller (after the component filter, before any
    # was_* handling): retain the record verbatim, run no systemctl
    # verb for it, and record no problem — the later stage that owns
    # this service restore consumes it then. Scope-specific tokens
    # match only the EFFECTIVE scope of this record (a missing scope field
    # reads as "system"); a bare-name token (scope None) matches any.
    scope = svc.get("scope", "system")
    if (name, scope) in SKIP_SERVICES or (name, None) in SKIP_SERVICES:
        print("Skipping service restore (deferred by caller): %s" % name)
        remaining_services.append(svc)
        continue

    # R73-03A1 defense-in-depth: the was_* values of a migrated record
    # were captured from the wrong manager and are flagged unverified.
    # Refuse to restore from them here too (before any bool handling),
    # so a direct rollback_component ec/all bypassing the EC gates
    # cannot act on untrusted state. The operator must verify/correct
    # was_enabled/was_active and remove the marker, then retry.
    if svc.get("scope_migrated_unverified") is True:
        problem("SERVICE_STATE_UNKNOWN",
                "UNKNOWN ORIGINAL STATE name=%s scope_migrated_unverified=true; "
                "skipping ALL state changes, record kept" % name)
        remaining_services.append(svc)
        continue

    if service_target(svc) == keyd_target and keyd_count != 1:
        problem("SERVICE_STATE_UNKNOWN",
                "UNKNOWN ORIGINAL STATE name=%s scope=%s duplicate keyd service records; "
                "skipping ALL state changes, records kept" % (name, scope))
        remaining_services.append(svc)
        continue

    if svc.get("component") == "power" and power_targets[service_target(svc)] != 1:
        problem("SERVICE_STATE_UNKNOWN",
                "UNKNOWN ORIGINAL STATE name=%s scope=%s duplicate power service records; "
                "skipping ALL state changes, records kept" % (name, scope))
        remaining_services.append(svc)
        continue

    # Proven ownership cannot make a contradictory baseline restorable.
    if svc.get("was_present") is False and (svc.get("was_enabled") or svc.get("was_active")):
        problem("SERVICE_STATE_UNKNOWN",
                "UNKNOWN ORIGINAL STATE name=%s attempt_pending=%s pending_pre_state=%s "
                "baseline=inconsistent:present:%d:%d; skipping ALL state changes, record kept" %
                (name, repr(svc.get("attempt_pending"))[:200],
                 repr(svc.get("pending_pre_state"))[:200], svc["was_enabled"], svc["was_active"]))
        remaining_services.append(svc)
        continue

    # #64 unpromoted provenance + R74 attempt journal: a record minted
    # by the power pre-install capture (project_mutated=false) whose
    # install never verifiably mutated the unit is consumed with NO
    # systemctl verbs — whatever state the unit is in now did not come
    # from this project (e.g. an admin installed/enabled it after a
    # failed install), so disabling/stopping it would undo non-project
    # state. `is False` is load-bearing: an ABSENT project_mutated
    # field is a legacy record (proven) and keeps the verbatim legacy
    # path below; a present non-bool field never reaches here (the
    # validator rejected the manifest), and would not satisfy
    # `is False` either. Placed after the skip/unverified fail-closed
    # handling above, before any was_* handling, so
    # skipped/deferred/unverified records are retained exactly as
    # before.
    # R74-08: project_mutated=false alone does NOT prove no-mutation.
    # Only an explicit attempt_pending=false (NEVER_MUTATED: every
    # attempt began and resolved equal, or none ever began) may be
    # consumed verb-less. A PENDING record — attempt_pending=true, or
    # absent on a HEAD-minted record (implied pending) — means an
    # operation ran (or was interrupted) without a proven outcome:
    # retain the record, run ZERO verbs, and fail via problem() so
    # the false success and the discard can never happen silently.
    # The verb-less predicate mirrors the install reader
    # (_manifest_service_attempt_state): a stray pending_pre_state
    # alongside attempt_pending=false, or a was_present=false claim
    # inconsistent with a true was_enabled/was_active, is UNKNOWN to
    # the reader (rc1 forever) and must therefore be retained here
    # too — never silently discarded rc0. The validator guarantees
    # was_enabled/was_active are bools.
    # A promoted record carrying a stray pending journal (tamper)
    # keeps the verb path below unchanged — INTENTIONAL asymmetry:
    # ownership is already proven (project_mutated=true), so
    # restoring was_* is correct, unlike the unproven false case
    # above; the promote writer heals such a journal on retry.
    if svc.get("project_mutated") is False:
        if svc.get("attempt_pending") is False and "pending_pre_state" not in svc:
            print("Consuming service record without systemctl verbs (project_mutated=false; this project never mutated %s): %s" % (name, name))
            consumed_service_ids.add(id(svc))
            continue
        if svc.get("was_present") is False:
            _baseline = "absent"
        else:
            _baseline = "present:%d:%d" % (svc["was_enabled"], svc["was_active"])
        problem("SERVICE_STATE_UNKNOWN",
                "UNKNOWN ORIGINAL STATE name=%s attempt_pending=%s "
                "pending_pre_state=%s baseline=%s; mutation outcome "
                "unknown, skipping ALL state changes, record kept" %
                (name, repr(svc.get("attempt_pending"))[:200],
                 repr(svc.get("pending_pre_state"))[:200], _baseline))
        remaining_services.append(svc)
        continue

    was_enabled = svc.get("was_enabled", UNKNOWN)
    was_active = svc.get("was_active", UNKNOWN)
    if not isinstance(was_enabled, bool) or not isinstance(was_active, bool):
        missing = ",".join(k for k, v in (("was_enabled", was_enabled),
                                          ("was_active", was_active))
                           if not isinstance(v, bool))
        problem("SERVICE_STATE_UNKNOWN",
                "UNKNOWN ORIGINAL STATE name=%s missing_or_invalid=%s; "
                "skipping ALL state changes, record kept" % (name, missing))
        remaining_services.append(svc)
        continue

    absent_goal_ok = (was_enabled is False and was_active is False)
    scope = svc.get("scope", "system")
    print("Restoring service state: %s (scope=%s)" % (name, scope))
    ok = True
    if scope == "user":
        verb = "enable" if was_enabled else "disable"
        ok = run_cmd(["systemctl", "--global", verb, name],
                     name, "--global " + verb, absent_goal_ok)
        if ok:
            user, uid, xdg = user_manager()
            if xdg:
                verb2 = "start" if was_active else "stop"
                ok = run_cmd(["sudo", "-u", user, "env", "XDG_RUNTIME_DIR=" + xdg,
                              "LC_ALL=C",
                              "systemctl", "--user", verb2, name],
                             name, "--user " + verb2, absent_goal_ok)
            elif was_active:
                # was_active=true but no per-user bus: the original active
                # state cannot be reached, so this record is NOT restorable.
                problem("SERVICE_RESTORE_FAILED",
                        "name=%s action=--user start rc=unavailable stderr=%s" %
                        (name, repr("no user manager (SUDO_USER=%s, uid=%s)" %
                                    (user or "<unset>", uid or "<unknown>"))[:200]))
                ok = False
            # was_active=false + no bus: target already stopped; --global
            # disable above prevents auto-start, so the goal is achieved.
    else:
        verb = "enable" if was_enabled else "disable"
        ok = run_cmd(["systemctl", verb, name], name, verb, absent_goal_ok)
        if ok:
            verb = "start" if was_active else "stop"
            ok = run_cmd(["systemctl", verb, name], name, verb, absent_goal_ok)

    if ok:
        consumed_service_ids.add(id(svc))
        print("  [RESTORED SERVICE] %s" % name)
    else:
        print("  [SERVICE RESTORE INCOMPLETE] %s; record kept for retry" % name,
              file=sys.stderr)
        remaining_services.append(svc)

data["services"] = [s for s in services if id(s) not in consumed_service_ids]

records = data.get("records", [])
remaining_records = []
PROTECTED_DIRS = {"/", "/etc", "/usr", "/var", "/bin", "/sbin", "/lib", "/lib64", "/home", "/root", "/usr/bin", "/usr/sbin", "/usr/lib", "/usr/lib64"}

def scope_cand(t):
    # Canonical scope candidate for a target spelling: normpath lex with
    # the PARENT realpath resolved and the final component appended
    # verbatim. Used by BOTH the scope check and duplicate keying so
    # kernel-equal spellings (e.g. via a parent symlink or a "." component
    # that normpath collapses before realpath) group together. The
    # degenerate fallback returns realpath(lex) (empty stays "") rather
    # than lex verbatim: normpath preserves a leading "//" that realpath
    # collapses to "/", so cand for "//" is the protected root too --
    # belt and braces alongside the explicit leading-"//" rejection.
    lex = os.path.normpath(t) if isinstance(t, str) and t else ""
    if not lex:
        return ""
    if os.path.basename(lex) in ("", "/"):
        return os.path.realpath(lex)
    return os.path.join(os.path.realpath(os.path.dirname(lex) or "/"),
                        os.path.basename(lex))

def remove_path(path):
    """Return None on success, an error string on failure; never raise."""
    try:
        if os.path.isdir(path) and not os.path.islink(path):
            shutil.rmtree(path)
        else:
            os.remove(path)
        return None
    except OSError as exc:
        return str(exc)

def restore_original(target, backup):
    """Stage next to the target, then swap atomically. Return None on success.

    A failed swap NEVER removes an existing target: the ordinary file/symlink
    path is a single os.replace(); only directory-involving swaps move the old
    path aside (and move it back on failure), because os.replace() cannot
    replace a non-empty dir nor cross the file <-> directory type boundary.
    """
    # Belt-and-braces type defense, BEFORE any staging write: the resolver
    # already excludes special-file backups, but if one reaches here
    # anyway (e.g. swapped in after resolution), fail deterministically
    # with an error string (-> RECORD_RESTORE_FAILED, record retained)
    # instead of relying on copy2 raising shutil.SpecialFileError -- an
    # OSError subclass, so the handler below would catch it, but the
    # explicit check keeps the outcome obvious and pre-staging.
    try:
        backup_mode = os.lstat(backup).st_mode
    except OSError as exc:
        return str(exc)
    if not (stat.S_ISREG(backup_mode) or stat.S_ISLNK(backup_mode)
            or stat.S_ISDIR(backup_mode)):
        return "unsupported special backup file: %s" % backup
    # Random suffixes (A9): predictable pid-based stage/old names can be
    # preplanted (e.g. as symlinks to a victim) by anyone who can write
    # the target directory; secrets tokens make collision/preplanting
    # practically impossible, and the lexists checks below fail closed
    # on the residual collision instead of following/writing through it.
    # Caveat: on that residual collision the exception handler below
    # removes the stage path, which may remove a preplanted stage entry
    # rather than a file this rollback itself staged.
    stage = target + ".cros-rollback-tmp-" + secrets.token_hex(8)
    old = None
    try:
        parent = os.path.dirname(target)
        if parent and not os.path.isdir(parent):
            os.makedirs(parent, exist_ok=True)

        if os.path.lexists(stage):
            raise OSError("rollback stage already exists")

        # islink FIRST: os.path.isdir() is also true for a symlink to a dir.
        if os.path.islink(backup):
            os.symlink(os.readlink(backup), stage)
        elif os.path.isdir(backup):
            shutil.copytree(backup, stage, symlinks=True, dirs_exist_ok=True)
            shutil.copystat(backup, stage, follow_symlinks=False)
        else:
            shutil.copy2(backup, stage, follow_symlinks=False)

        # cp -a preserved ownership; copy2/copytree do not. Best effort only:
        # some filesystems reject chown on symlinks, owner is not safety data.
        st = os.lstat(backup)
        try:
            os.chown(stage, st.st_uid, st.st_gid, follow_symlinks=False)
        except (OSError, NotImplementedError):
            pass

        # A directory stage cannot replace an existing non-directory (ENOTDIR),
        # and a non-directory stage cannot replace a directory (EISDIR); a dir
        # stage also cannot replace a non-empty dir (ENOTEMPTY). Move the old
        # entry aside ONLY for those cases. Regular file / symlink -> regular
        # file / symlink stays a single atomic replace with NO unlink window.
        stage_is_dir = os.path.isdir(stage) and not os.path.islink(stage)
        target_is_dir = os.path.isdir(target) and not os.path.islink(target)
        bind_unit = target == ec_unit
        if bind_unit:
            staged_unit = os.lstat(stage)
            if stat.S_ISLNK(staged_unit.st_mode):
                # The backup may point nowhere in its backup tree. Read
                # the literal link there, then resolve the staged link in
                # the original parent. Pin the referent across the rename.
                if os.readlink(stage) != os.readlink(backup):
                    raise OSError("EC unit symlink changed during restore")
                staged_identity = unit_identity(stage)
                # A mask has no referent identity. Compare only its
                # literal digest since renaming changes the link ctime.
                if staged_identity.startswith("mask:"):
                    original = staged_identity.split(":")[-1:]
                else:
                    original = staged_identity.split(":")[-4:]
            else:
                original = unit_identity(backup).split(":")[-1:]
        if (stage_is_dir or target_is_dir) and os.path.lexists(target):
            old = target + ".cros-rollback-old-" + secrets.token_hex(8)
            if os.path.lexists(old):
                raise OSError("rollback old already exists")
            os.rename(target, old)
        try:
            os.replace(stage, target)
        except OSError:
            if old is not None:
                os.rename(old, target)   # put the installed entry back
                old = None
            raise
        if bind_unit:
            identity = unit_identity(target)
            if not os.path.samestat(staged_unit, os.lstat(target)) or \
                    identity.split(":")[-len(original):] != original:
                raise OSError("restored EC unit does not match the staged original")
            if stat.S_ISLNK(staged_unit.st_mode):
                fsync_dir_chain(parent)
            else:
                fsync_file_and_dir_chain(target)
            reload_actions[0]["evidence"] = goal + identity
        if old is not None:
            remove_path(old)             # best effort; handles file/link/dir alike
        return None
    except OSError as exc:
        try:
            if os.path.isdir(stage) and not os.path.islink(stage):
                shutil.rmtree(stage)
            elif os.path.lexists(stage):
                os.remove(stage)
        except OSError:
            pass
        return str(exc)

# A2: duplicate targets are ambiguous ownership. Group ALL records by
# their scope_cand key (kernel-equal spellings group together); a group
# with more than one record is a duplicate group only when at least one
# record in it is scoped to THIS rollback (target_comp == "all" or the
# component matches). Each duplicate group is reported once and its
# scoped records are retained, never processed (a first-wins guess could
# delete/restore the wrong lifecycle state). Groups containing ONLY
# other-component records produce no problem and stay untouched.
# Duplicate-group counting is deliberately UNCHANGED by
# SKIP_COMPONENTS: a skipped-component record still counts, so a group
# mixing a skipped record with a processed one is retain-both
# (conservative: ambiguous ownership is never resolved by guessing).
dup_groups = {}
for dup_rec in records:
    dup_target = dup_rec.get("target", "")
    dup_key = scope_cand(dup_target)
    dup_group = dup_groups.setdefault(dup_key, [0, 0, dup_target])
    dup_group[0] += 1
    if target_comp == "all" or dup_rec.get("component", "") == target_comp:
        dup_group[1] += 1
duplicate_cands = set()
for dup_key, dup_group in dup_groups.items():
    if dup_group[0] > 1 and dup_group[1] >= 1:
        duplicate_cands.add(dup_key)
        problem("RECORD_DUPLICATE_TARGET",
                "target=%s component=%s count=%d; duplicate scoped records retained, not processed" %
                (dup_group[2], target_comp, dup_group[0]))

for rec in records:
    comp = rec.get("component", "")
    target = rec.get("target", "")

    if target_comp != "all" and comp != target_comp:
        remaining_records.append(rec)
        continue

    # Skipped component (after the component filter, before the
    # duplicate/was_existing/scope handling): retain the record
    # verbatim, no delete/restore, no problems[] entry for the skip
    # itself. (A duplicate group it belongs to was already counted
    # above unchanged, so a co-target processed record is still
    # retained via the duplicate path — retain-both.)
    if comp in SKIP_COMPONENTS:
        print("Skipping file rollback (component skipped by caller): %s" % target)
        remaining_records.append(rec)
        continue

    if scope_cand(target) in duplicate_cands:
        remaining_records.append(rec)
        continue

    was_existing = rec.get("was_existing", UNKNOWN)
    if not isinstance(was_existing, bool):
        problem("RECORD_STATE_UNKNOWN",
                "UNKNOWN ORIGINAL STATE target=%s field=was_existing; "
                "no delete and no restore, record kept" % target)
        remaining_records.append(rec)
        continue

    # R73-02 Stage 4 direct-rollback hardening: a fingerprint seed record
    # in intent/legacy shape (was_existing is False but added_by_project
    # is not True) is NOT deletion evidence — the deployment may never
    # have completed, so a seed now on disk may belong to an external driver.
    # Retain the record and keep the seed (no problem() entry: keeping
    # it is the successful, intended outcome here); the fingerprint
    # uninstall gate strips such records before rollback, so this guard
    # only fires on direct rollback_component calls. Identification:
    # lib/backup.sh is generic and has no _FP_SEED_PATH constant (that
    # lives in the fingerprint installer), so the most specific check
    # available here is component==fingerprint AND the canonical seed
    # suffix "/crfpmoc.key" — exact-suffix, fingerprint-scoped, so the
    # was_existing=false deletes of other components are untouched, and a
    # created record (flag True) still deletes below.
    if (comp == "fingerprint" and was_existing is False
            and rec.get("added_by_project") is not True
            and isinstance(target, str) and target.endswith("/crfpmoc.key")):
        print("  [KEPT SEED] %s: no completed-install ownership evidence "
              "(intent/legacy record); seed kept, record retained" % target,
              file=sys.stderr)
        remaining_records.append(rec)
        continue

    # R70-05/A6 scope predicate: judged on lex (normalized literal target)
    # and cand (parent-realpath + final component), NOT on full realpath.
    # remove_path/restore_original never follow a final-component symlink
    # (they unlink/replace the link itself), so a final link pointing
    # outside stays actionable; a PARENT symlink escape is blocked via
    # cand, and merged-/usr style parent links (lib -> usr/lib) land in
    # PROTECTED_DIRS via cand even though lex looks harmless. The
    # protected test is EXACT set membership on cand, not a prefix: it
    # fires when cand itself equals a protected entry (e.g. target
    # ".../lib" with lib -> usr/lib gives cand == "/usr/lib"), while a
    # child (".../lib/foo") has cand "/usr/lib/foo" and is judged purely
    # by scope.
    # Non-canonical spellings (target != normpath(target): "..", ".",
    # "//", trailing slash) are rejected fail-closed BEFORE acting: the
    # kernel resolves ".." against the symlink target while normpath
    # collapses it lexically, so acting on the raw spelling while judging
    # the normalized one could delete/restore a path outside the judged
    # scope (e.g. etc/link/../victim) or rmtree through a trailing-slash
    # link. Canonical writers emit canonical targets by construction, but
    # manifest_add_entry accepts any absolute, NUL-free target (the meson
    # commit now re-validates the full predicate), so action sites
    # re-judge canonicality and scope here rather than trusting stored
    # spellings; canonical targets reach
    # the actions with lex == target by construction.
    lex = os.path.normpath(target) if isinstance(target, str) and target else ""
    cand = scope_cand(target)
    # normpath preserves a leading "//" (POSIX allows an implementation
    # defined meaning), so target == lex alone would let "//..." slip the
    # canonical check; reject a leading "//" explicitly as non-canonical.
    noncanonical = (not isinstance(target, str) or target != lex
                    or target.startswith("//"))
    if (not target or noncanonical or lex in PROTECTED_DIRS
            or cand in PROTECTED_DIRS or not in_scope(cand)):
        # #63: retaining the record is right (target untouched), but the
        # rollback is incomplete, so it must fail non-zero via problem().
        if not target:
            reason = "empty target"
        elif noncanonical:
            reason = "non-canonical target lex=%s cand=%s" % (lex, cand)
        elif lex in PROTECTED_DIRS:
            reason = "protected target (lex) lex=%s cand=%s" % (lex, cand)
        elif cand in PROTECTED_DIRS:
            reason = "protected target (cand) lex=%s cand=%s" % (lex, cand)
        else:
            reason = "out-of-scope target lex=%s cand=%s" % (lex, cand)
        print("  [SKIPPED OUT-OF-SCOPE TARGET] %s" % target, file=sys.stderr)
        problem("RECORD_OUT_OF_SCOPE",
                "target=%s component=%s reason=%s; not touched, record kept" %
                (target, comp, reason))
        remaining_records.append(rec)
        continue

    print("Processing rollback for: %s (component: %s)" % (target, comp))
    if was_existing:
        # Resolve the backup REGARDLESS of whether the target still exists.
        # A user or another tool may have removed our installed file; the
        # original must still be restored (finding #2).
        # Bound records (#58) name the exact backup this lifecycle created:
        # use exactly it, and never fall back to a historical match.
        # Legacy unbound records are conservative: exactly one match is
        # unambiguous, zero is missing, and more than one is ambiguous.
        # Keep the record for a later retry on every failure, but do NOT
        # invent a file. Each failure reports via problem() so the single
        # write-back still happens and the final rc is non-zero, while
        # other services/files keep rolling back normally.
        outcome, backup, backup_count = resolve_record_backup(rec)
        if outcome == "bound_invalid":
            bound = rec.get("backup")
            print("  [WARN NO BACKUP] %s: bound backup unavailable; record kept" %
                  target, file=sys.stderr)
            problem("RECORD_BACKUP_MISSING",
                    "target=%s component=%s backup=%s backup_base=%s; bound backup missing or outside backup base; original unavailable; record kept" %
                    (target, comp, bound, backup_base))
            remaining_records.append(rec)
            continue
        if outcome == "ambiguous":
            print("  [WARN AMBIGUOUS BACKUP] %s: %d legacy backups; record kept" %
                  (target, backup_count), file=sys.stderr)
            problem("RECORD_BACKUP_AMBIGUOUS",
                    "target=%s component=%s matches=%d backup_base=%s; legacy record has multiple candidate backups; record kept" %
                    (target, comp, backup_count, backup_base))
            remaining_records.append(rec)
            continue
        if outcome == "error":
            print("  [WARN BACKUP ERROR] %s: backup lookup failed; record kept" %
                  target, file=sys.stderr)
            problem("RECORD_BACKUP_ERROR",
                    "target=%s component=%s backup_base=%s; backup lookup error; original unavailable; record kept" %
                    (target, comp, backup_base))
            remaining_records.append(rec)
            continue
        if outcome != "ok" or backup is None:
            # missing (legacy, no candidate): same retained rc1 contract.
            print("  [WARN NO BACKUP] %s: original unavailable; record kept" %
                  target, file=sys.stderr)
            problem("RECORD_BACKUP_MISSING",
                    "target=%s component=%s backup_base=%s; original unavailable; record kept" %
                    (target, comp, backup_base))
            remaining_records.append(rec)
            continue
        err = restore_original(target, backup)
        if err is not None:
            problem("RECORD_RESTORE_FAILED",
                    "target=%s backup=%s stderr=%s; record kept" %
                    (target, backup, repr(err)[:200]))
            remaining_records.append(rec)
            continue
        print("  [RESTORED PREVIOUS BACKUP] %s -> %s" % (backup, target))
    else:
        # We created this target: only delete it when it is still present.
        # Absence is a safe no-op (goal already reached) and consumes the record.
        if not os.path.lexists(target):
            print("  [NOTE] %s already absent; nothing to remove" % target)
            continue
        kind = "DIR" if os.path.isdir(target) and not os.path.islink(target) else "FILE"
        err = remove_path(target)
        if err is not None:
            problem("RECORD_REMOVE_FAILED",
                    "target=%s stderr=%s; record kept" % (target, repr(err)[:200]))
            remaining_records.append(rec)
            continue
        print("  [REMOVED %s] %s" % (kind, target))

# SINGLE atomic write-back of the retained records. This MUST happen before
# any non-zero exit, otherwise a failure would erase the records needed for
# the next retry (and erase untouched records of other components as well).
# Unique same-directory temp (atomic_write_json) replaces the old shared .tmp.
data["records"] = remaining_records
atomic_write_json(manifest_path, data)

if problems:
    print("ROLLBACK_INCOMPLETE: %d item(s) retained (see WARN lines above)" %
          len(problems), file=sys.stderr)
    sys.exit(1)
' "$MANIFEST_FILE" "$target_comp" "$BACKUP_BASE_DIR" "$allowed_prefixes"; then
            log_error "rollback of $target_comp failed; service/file state may be partial (retained records remain for retry)"
            rc=1
        fi
    else
        log_error "python3 not found; automatic rollback unavailable. Files may need manual restoration."
        rc=1
    fi
    return "$rc"
}
