#!/usr/bin/env bash
# SPDX-License-Identifier: MIT
# SPDX-FileCopyrightText: 2026 Samson <https://github.com/samson1357924>
# keyboard/install-keyboard.sh - Independent Keyboard Top-Row Mapping & Backlight Sync Installer
set -e

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
ROOT_DIR="$(cd "$SCRIPT_DIR/.." && pwd)"

# shellcheck source=lib/logger.sh
source "$ROOT_DIR/lib/logger.sh"
# shellcheck source=lib/distro.sh
source "$ROOT_DIR/lib/distro.sh"
# shellcheck source=lib/backup.sh
source "$ROOT_DIR/lib/backup.sh"
# shellcheck source=lib/syscheck.sh
source "$ROOT_DIR/lib/syscheck.sh"

HWDB_SRC="$SCRIPT_DIR/90-chromebook-keyboard.hwdb"
HWDB_DST="/etc/udev/hwdb.d/90-chromebook-keyboard.hwdb"
UDEV_SRC="$SCRIPT_DIR/udev/61-chromeos-kbd-backlight.rules"
UDEV_DST="/etc/udev/rules.d/61-chromeos-kbd-backlight.rules"
DAEMON_SRC="$SCRIPT_DIR/c640-kbd-backlight-sync"
DAEMON_DST="/usr/local/bin/c640-kbd-backlight-sync"
SERVICE_SRC="$SCRIPT_DIR/systemd/c640-kbd-backlight-sync.service"
SERVICE_DST="/etc/systemd/user/c640-kbd-backlight-sync.service"
SLEEP_SRC="$SCRIPT_DIR/systemd/c640-kbd-backlight-sleep.sh"
SLEEP_DST="/usr/lib/systemd/system-sleep/c640-kbd-backlight-sleep.sh"
BACKSPACE_DELETE_MODE="search"
BACKSPACE_DELETE_EXPLICIT=0
KEYD_SRC="$SCRIPT_DIR/keyd/cros.conf"
KEYD_DST="/etc/keyd/cros.conf"
KEYD_LINK="/etc/keyd/default.conf"
# Per-deploy keyd state snapshot. This lives OUTSIDE BACKUP_BASE_DIR and
# MANIFEST_DIR on purpose: lib/backup.sh's rollback helpers glob those trees
# and would otherwise treat a snapshot as the oldest backup, breaking the
# first-wins semantics that uninstall relies on. The default base is a
# root-owned sibling of MANIFEST_DIR under /var/lib, NOT a predictable path in
# a world-writable temporary directory (see _keyd_snapshot_base_prepare).
KEYD_SNAPSHOT_BASE="${CROS_ENABLEMENT_KEYD_SNAPSHOT_DIR:-/var/lib/cros-enablement-keyd-snapshots}"
KEYD_SNAPSHOT_DIR=""

# Echo 1 when the manifest records $2 (optionally restricted to component $3)
# as a pre-existing target, otherwise 0. Centralises the JSON probing used by
# both install-time recovery and uninstall-time rollback preparation.
# $1 (the manifest path) is retained for caller compatibility; the validated
# manifest_load() reads $MANIFEST_FILE, which is what every caller passes.
# Matching stays exact-target + first-match + component filter, and
# was_existing must be bool true, so semantics are identical to the former
# direct-json.load probe on every valid manifest. A missing/corrupt manifest,
# a non-bool was_existing, or an unavailable python3 all yield 0 (the former
# probe printed nothing on a parse exception, which the sole caller already
# treated as not-1/0).
_manifest_was_existing() {
    local target="${2:-}" component="${3:-}"
    if ! manifest_load; then
        echo 0
        return 0
    fi
    if [ "$MANIFEST_CREATED" = "1" ]; then
        echo 0
        return 0
    fi
    # shellcheck disable=SC2154 # MANIFEST_JSON is defined in lib/backup.sh
    printf '%s' "$MANIFEST_JSON" | python3 -c '
import json, sys
target = sys.argv[1]
component = sys.argv[2] if len(sys.argv) > 2 else ""
data = json.load(sys.stdin)
for record in data.get("records", []) or []:
    if not isinstance(record, dict):
        continue
    if record.get("target") != target:
        continue
    if component and record.get("component") != component:
        continue
    print(1 if record.get("was_existing") is True else 0)
    break
else:
    print(0)
' "$target" "$component" 2> /dev/null || echo 0
}

# Echo 1 when the manifest explicitly tracks a keyboard-scoped, system-scope
# keyd service WITH a valid original-state snapshot, otherwise 0. A record
# flagged scope_migrated_unverified (its was_* came from the wrong manager)
# never claims ownership. Neither does an unresolved record
# (project_mutated=false): the `project_mutated is not False` conjunct below
# excludes every false record, while legacy records with the field absent
# (and promoted true records) still pass it. A user-scope
# record (the kbd backlight sync service uses that scope) must never authorize
# disabling the system keyd. The service record's was_enabled/was_active are
# safety-decision fields: if either is missing or not a bool, the original
# state is UNKNOWN, so we must NOT claim ownership (and therefore must not
# disable/stop keyd before rollback). This is the SOLE authority for deciding
# whether uninstall may disable/stop keyd: manifest_add_service("keyd",
# "keyboard") writes that record and lib/backup.sh's rollback reads it. A mere
# on-disk cros.conf is NOT evidence of ownership (a user may have installed
# keyd and used the same filename), so it is deliberately not consulted here.
# Read-only, DRY_RUN-safe and fail-safe: any missing/unreadable/malformed
# manifest yields 0.
_keyd_managed_by_us() {
    # shellcheck disable=SC2154 # MANIFEST_FILE is defined in lib/backup.sh
    [ -f "$MANIFEST_FILE" ] || {
        echo 0
        return 0
    }
    # Go through the same validator every writer/rollback uses, so a record
    # with a missing/non-bool was_* flag can never be mistaken for ownership.
    # manifest_load is read-only (it only fills MANIFEST_JSON) and is safe in
    # DRY_RUN. On any failure fall back to "not managed".
    if ! manifest_load; then
        echo 0
        return 0
    fi
    # shellcheck disable=SC2154 # MANIFEST_JSON is defined in lib/backup.sh
    printf '%s' "$MANIFEST_JSON" | python3 -c '
import json, sys
data = json.load(sys.stdin)
matches = [svc for svc in data.get("services", []) or []
           if svc.get("name") in ("keyd", "keyd.service")
           and svc.get("scope", "system") == "system"]
print(int(len(matches) == 1 and matches[0].get("component") == "keyboard"
          and matches[0].get("was_present") is not False
          and matches[0].get("project_mutated") is not False
          and matches[0].get("attempt_pending") is not True
          and matches[0].get("scope_migrated_unverified") is not True
          and isinstance(matches[0].get("was_enabled"), bool)
          and isinstance(matches[0].get("was_active"), bool)))
' 2> /dev/null || echo 0
}

# Echo 1 when the manifest holds a legacy (v1.0) $KEYD_LINK file record with
# no (truthy) component yet — i.e. a record
# _normalize_keyd_link_manifest_component() was supposed to backfill to
# component=keyboard but did not (or, in DRY_RUN, would). Such a record is
# invisible to _prepare_keyd_link_for_rollback() and
# rollback_component("keyboard"), so treating it as "no keyboard evidence"
# would strand the tracked uninstall. Fail-safe direction is the opposite of
# _keyd_managed_by_us(): any load/python failure prints 1 (block, retain for
# retry) — the uninstall gate at _uninstall_keyboard_body() has already
# passed, so a transient failure here blocks rather than strands. A missing
# manifest is the one "no" case (no record can exist). Read-only and
# DRY_RUN-safe (manifest_load only fills MANIFEST_JSON).
_keyd_legacy_link_pending() {
    # shellcheck disable=SC2154 # MANIFEST_FILE is defined in lib/backup.sh
    [ -f "$MANIFEST_FILE" ] || {
        echo 0
        return 0
    }
    if ! manifest_load; then
        echo 1
        return 0
    fi
    # shellcheck disable=SC2154 # MANIFEST_JSON is defined in lib/backup.sh
    printf '%s' "$MANIFEST_JSON" | python3 -c '
import json, sys
target = sys.argv[1]
data = json.load(sys.stdin)
for record in data.get("records", []) or []:
    if record.get("target") == target and not record.get("component"):
        print(1)
        break
else:
    print(0)
' "$KEYD_LINK" 2> /dev/null || echo 1
}

# Resolve the backup lib/backup.sh rollback would use for $1 via the shared
# manifest_resolve_backup_path() resolver, scoped to component=keyboard: a
# bound record's exact backup wins, a legacy record resolves only on exactly
# one literal-scandir candidate, and records sharing the target's
# scope_key in ANY component refuse. Used before
# creating any placeholder so we never leave behind a file that rollback
# cannot replace. Prints the backup path on rc 0 only, or nothing otherwise;
# this helper itself always returns 0. lib/backup.sh is sourced at the top
# of this file, before any call site runs.
_find_rollback_backup() {
    local target="$1"
    [ -n "$target" ] || return 0
    local found=""
    if found="$(manifest_resolve_backup_path "$target" keyboard)"; then
        printf '%s\n' "$found"
    fi
    return 0
}

# True when $1 (default: $KEYD_LINK) is a symlink pointing at keyd's cros.conf.
# Accepts relative spellings such as "cros.conf", "./cros.conf" and
# "../keyd/cros.conf" as well as absolute paths. Used by status check and
# install/upgrade cleanup so the readlink comparison lives in exactly one
# place. It is deliberately NOT used to decide service ownership on uninstall
# (see _keyd_managed_by_us).
is_our_legacy_keyd_link() {
    local link="${1:-$KEYD_LINK}"
    [ -L "$link" ] || return 1
    local target target_abs expected resolved link_dir
    target="$(readlink "$link" 2> /dev/null || echo "")"
    [ -n "$target" ] || return 1
    case "$target" in
        /*) target_abs="$target" ;;
        *)
            link_dir="$(cd -P "$(dirname "$link")" 2> /dev/null && pwd)" || link_dir="$(dirname "$link")"
            target_abs="$link_dir/$target"
            ;;
    esac
    if ! resolved="$(readlink -m "$target_abs" 2> /dev/null)"; then
        log_warn "Could not canonicalize keyd symlink target '$target_abs'; legacy-link detection may be inaccurate"
        resolved="$target_abs"
    fi
    if ! expected="$(readlink -m "$KEYD_DST" 2> /dev/null)"; then
        log_warn "Could not canonicalize $KEYD_DST; legacy-link detection may be inaccurate"
        expected="$KEYD_DST"
    fi
    [ "$resolved" = "$expected" ]
}

# Print the on-disk kind of $1: absent, symlink, file, dir or other. The
# symlink flag is tested FIRST so a dangling symlink is still reported as a
# symlink; -e/-f/-d follow the link and would misclassify it.
_keyd_path_kind() {
    local path="$1"
    if [ -L "$path" ]; then
        echo symlink
    elif [ -d "$path" ]; then
        echo dir
    elif [ -f "$path" ]; then
        echo file
    elif [ -e "$path" ]; then
        echo other
    else
        echo absent
    fi
}

# Echo the backspace-delete mode of the deployed keyd config: search
# (backspace = delete under [meta:M] only), alt (under [alt:A] only), both,
# conflict, unknown, or none. Read-only and fail-safe: a
# missing/unreadable file yields unknown (not none, so the caller can
# distinguish a missing file from a readable file with no mapping) and
# the helper always returns 0, so --check never fails on it.
#
# Conservative contract, mirroring Stage 1 Python
# (keyboard/tests/check-keyd-backspace-delete-variants.py::_parse_config):
# a single trailing carriage return is stripped per line first, so CRLF
# line endings are tolerated (other exotic whitespace Python's
# splitlines would handle -- \r alone, VT/FF -- is out of scope here);
# trim space/tab from both ends of each line; a blank line is OK and a
# full-line comment is a trimmed line starting with '#'; any other '#'
# on a line => unknown. A header line is a trimmed line starting with
# '[' and must match exactly
# '^\[[A-Za-z][A-Za-z0-9_-]*(:[A-Za-z0-9_-]+)?\]$' (no spaces inside,
# no trailing junk); any other line starting with '[' => unknown and
# section "other". A valid '[aliases]' header => unknown. A trimmed
# 'include' line (include followed by space/tab/EOL) => unknown, never
# followed. Collect ALL backspace assignments: key is the trimmed text
# before the first '=', and only key == "backspace" counts, per section
# (meta:M -> meta, alt:A -> alt, else other including pre-header "").
# rhs == "delete" exactly counts as delete, else as a non-delete
# backspace assignment. END precedence: unknown flag => unknown; any
# section with >1 backspace assignment => conflict; any non-delete
# backspace assignment => unknown; meta delete==1 && alt delete==1
# (other==0) => both; meta delete==1 only => search; alt delete==1
# only => alt; no backspace assignments at all => none; else (delete
# under other) => unknown.
_keyd_backspace_delete_mode() {
    local file="${1:-$KEYD_DST}"
    [ -r "$file" ] || {
        echo unknown
        return 0
    }
    awk '
        function trim(s) {
            sub(/^[ \t]+/, "", s)
            sub(/[ \t]+$/, "", s)
            return s
        }
        BEGIN {
            unknown = 0
            section = "other"
            meta_total = 0; alt_total = 0; other_total = 0
            meta_delete = 0; alt_delete = 0; other_delete = 0
            nondelete = 0
        }
        {
            line = $0
            sub(/\r$/, "", line)
            t = trim(line)
            if (t == "") { next }
            if (substr(t, 1, 1) == "#") { next }
            if (index(t, "#") > 0) { unknown = 1; next }
            if (t == "include" || t ~ /^include[ \t]/) { unknown = 1; next }
            if (substr(t, 1, 1) == "[") {
                if (t ~ /^\[[A-Za-z][A-Za-z0-9_-]*\]$/ || t ~ /^\[[A-Za-z][A-Za-z0-9_-]*:[A-Za-z0-9_-]+\]$/) {
                    name = substr(t, 2, length(t) - 2)
                    if (name == "meta:M") { section = "meta" }
                    else if (name == "alt:A") { section = "alt" }
                    else { section = "other" }
                    if (name == "aliases") { unknown = 1 }
                } else {
                    unknown = 1
                    section = "other"
                }
                next
            }
            eq = index(t, "=")
            if (eq > 0) {
                key = trim(substr(t, 1, eq - 1))
                rhs = trim(substr(t, eq + 1))
                if (key == "backspace") {
                    if (section == "meta") {
                        meta_total++
                        if (rhs == "delete") { meta_delete++ } else { nondelete++ }
                    } else if (section == "alt") {
                        alt_total++
                        if (rhs == "delete") { alt_delete++ } else { nondelete++ }
                    } else {
                        other_total++
                        if (rhs == "delete") { other_delete++ } else { nondelete++ }
                    }
                }
            }
        }
        END {
            total = meta_total + alt_total + other_total
            if (unknown) { print "unknown" }
            else if (meta_total > 1 || alt_total > 1 || other_total > 1) { print "conflict" }
            else if (nondelete > 0) { print "unknown" }
            else if (meta_delete == 1 && alt_delete == 1 && other_delete == 0) { print "both" }
            else if (meta_delete == 1 && alt_delete == 0 && other_delete == 0) { print "search" }
            else if (alt_delete == 1 && meta_delete == 0 && other_delete == 0) { print "alt" }
            else if (total == 0) { print "none" }
            else { print "unknown" }
        }
    ' "$file" 2> /dev/null || echo unknown
    return 0
}

# Fail-closed validation of the snapshot base. A predictable, world-writable
# base would let an unprivileged user pre-create (or symlink) the directory and
# later swap snapshot children, feeding arbitrary .kind/.data to the privileged
# restore path. EVERY component (including the base and any custom path) must be
# root-owned: a caller-owned directory is NOT acceptable because root's sudo
# writes into it could be renamed/replaced by that directory's owner. Every
# component is checked WITHOUT following symlinks, and an existing base is never
# "repaired" (no chown/chmod): an unsafe one is rejected so the installer
# refuses to hand a poisoned snapshot to a root restore. The default base under
# /var/lib is root-owned and unaffected; custom paths are held to the same bar.
_keyd_snapshot_base_prepare() {
    local base="$1" p="" part="" uid="" mode="" m=""
    local -a parts=()

    case "$base" in
        /*) ;;
        *)
            log_error "Keyd snapshot base '$base' is not an absolute path; refusing to deploy keyd config"
            return 1
            ;;
    esac
    IFS='/' read -r -a parts <<< "${base#/}"
    if [ "${#parts[@]}" -eq 0 ]; then
        log_error "Keyd snapshot base '$base' is empty; refusing to deploy keyd config"
        return 1
    fi

    local idx=0 last=$((${#parts[@]} - 1))
    for part in "${parts[@]}"; do
        case "$part" in
            "" | . | ..)
                log_error "Keyd snapshot base '$base' has an unsafe path component '$part'; refusing to deploy keyd config"
                return 1
                ;;
        esac
        p="$p/$part"
        if [ -L "$p" ]; then
            log_error "Keyd snapshot base '$base' traverses a symlink at '$p'; refusing to deploy keyd config"
            return 1
        fi
        if ! uid="$(sudo stat -c '%u' -- "$p" 2> /dev/null)"; then
            if [ "$idx" -eq "$last" ] && [ "$p" = "$base" ]; then
                # Absent base: create it atomically with the right owner/mode.
                if ! sudo install -d -m 700 -o 0 -g 0 -- "$base" 2> /dev/null; then
                    log_error "Could not create keyd snapshot base '$base'; refusing to deploy keyd config"
                    return 1
                fi
                return 0
            fi
            log_error "Keyd snapshot base '$base' has a missing or unreadable parent '$p'; refusing to deploy keyd config"
            return 1
        fi
        if [ "$uid" != "0" ]; then
            log_error "Keyd snapshot base '$base' component '$p' is owned by uid '$uid' (must be root-owned); refusing to deploy keyd config"
            return 1
        fi
        if ! mode="$(sudo stat -c '%a' -- "$p" 2> /dev/null)"; then
            log_error "Could not read the mode of '$p' in keyd snapshot base '$base'; refusing to deploy keyd config"
            return 1
        fi
        case "$mode" in
            "" | *[!0-7]*)
                log_error "Invalid mode '$mode' on '$p' in keyd snapshot base '$base'; refusing to deploy keyd config"
                return 1
                ;;
        esac
        m=$((8#$mode))
        if [ "$idx" -eq "$last" ]; then
            # The base itself must be private (strict 0700; no special/sticky bits).
            if (((m & 07777) != 0700)); then
                log_error "Keyd snapshot base '$base' has unsafe mode '$mode' (must be 0700); refusing to deploy keyd config"
                return 1
            fi
        else
            # A sticky intermediate ancestor (e.g. /tmp) is tolerated, but the
            # DIRECT parent must never be group/other-writable: even with a
            # sticky bit, its owner could rename/replace the base's children.
            if (((m & 022) != 0)); then
                if [ "$idx" -eq "$((last - 1))" ]; then
                    log_error "Keyd snapshot base '$base' has a group/other-writable parent directory '$p' (mode $mode); refusing to deploy keyd config"
                    return 1
                fi
                if (((m & 01000) == 0)); then
                    log_error "Keyd snapshot base '$base' traverses group/other-writable directory '$p' (mode $mode) without a sticky bit; refusing to deploy keyd config"
                    return 1
                fi
            fi
        fi
        idx=$((idx + 1))
    done
    return 0
}

# Best-effort housekeeping: drop snapshot directories older than seven days.
# Stale-snapshot cleanup must never fail a deployment. A .failed marker means
# the snapshot is the only remaining V1 evidence after a failed restore, so it
# is retained for manual recovery.
_keyd_snapshot_prune_old() {
    [ -d "$KEYD_SNAPSHOT_BASE" ] || return 0
    sudo find "$KEYD_SNAPSHOT_BASE" -mindepth 1 -maxdepth 1 -type d -mtime +7 -print 2> /dev/null \
        | while IFS= read -r old; do
            [ -n "$old" ] || continue
            if sudo test -f "$old/.failed"; then
                continue
            fi
            sudo rm -rf -- "$old" 2> /dev/null || true
        done
    return 0
}

# Forget and remove the active snapshot. The path is guarded so an unexpected
# empty or base path can never turn into a destructive rm -rf.
_keyd_snapshot_cleanup() {
    local d="${KEYD_SNAPSHOT_DIR:-}"
    KEYD_SNAPSHOT_DIR=""
    case "$d" in
        "" | "/" | "$KEYD_SNAPSHOT_BASE") return 0 ;;
    esac
    sudo rm -rf -- "$d" 2> /dev/null || true
}

# Write one snapshot field through sudo. All snapshot I/O must stay on the
# privileged side: a non-root caller may own the installer process but not the
# root-owned snapshot base created by an earlier sudo run.
_keyd_snapshot_write() {
    local file="$1" content="$2"
    printf '%s\n' "$content" | sudo tee "$file" > /dev/null 2>&1
}

# Create an isolated, per-deploy snapshot of the keyd paths and service state.
# The first-wins manifest exists only for uninstall; this snapshot always
# captures the state RIGHT NOW, so a failed upgrade restores V1 rather than
# the original pre-V1 file (or nothing at all). Fail closed: if anything
# cannot be recorded, nothing is deployed.
_keyd_snapshot_create() {
    if [ "${DRY_RUN:-0}" = "1" ]; then
        log_dryrun "Would create pre-deploy keyd snapshot"
        KEYD_SNAPSHOT_DIR=""
        return 0
    fi

    local d="" prefix="" path="" kind="" target="" mode="" failed=0
    if ! _keyd_snapshot_base_prepare "$KEYD_SNAPSHOT_BASE"; then
        KEYD_SNAPSHOT_DIR=""
        return 1
    fi
    _keyd_snapshot_prune_old || true
    if ! d="$(sudo mktemp -d -- "$KEYD_SNAPSHOT_BASE/keyd.XXXXXXXX" 2> /dev/null)"; then
        log_error "Could not create a keyd snapshot directory under $KEYD_SNAPSHOT_BASE; refusing to deploy keyd config"
        KEYD_SNAPSHOT_DIR=""
        return 1
    fi
    KEYD_SNAPSHOT_DIR="$d"

    for prefix in cros link; do
        if [ "$prefix" = "cros" ]; then
            path="$KEYD_DST"
        else
            path="$KEYD_LINK"
        fi
        kind="$(_keyd_path_kind "$path")"
        # Fail closed on path types we cannot round-trip safely. cp -a would
        # snapshot a directory as a directory .data and a special file (e.g. a
        # FIFO) as that special file, but _keyd_restore_one puts paths back via
        # install(1), which cannot restore directories or special files. A
        # snapshot that "succeeded" but could not be restored would leave a
        # failed deploy unrecoverable. Real keyd paths are always a regular
        # file or symlink, so this only guards against unusual on-disk states.
        case "$kind" in
            dir | other)
                _keyd_snapshot_cleanup
                log_error "Unsupported keyd path type '$kind' at $path; keyd paths must be a regular file, symlink or absent; refusing to deploy keyd config"
                return 1
                ;;
        esac
        if ! _keyd_snapshot_write "$d/$prefix.kind" "$kind"; then
            failed=1
            break
        fi
        case "$kind" in
            symlink)
                # One field per file, always quoted: no eval/source of targets.
                if ! target="$(readlink "$path" 2> /dev/null)"; then
                    failed=1
                    break
                fi
                if ! _keyd_snapshot_write "$d/$prefix.target" "$target"; then
                    failed=1
                    break
                fi
                ;;
            absent) ;;
            *)
                if ! mode="$(sudo stat -c '%a' "$path" 2> /dev/null)"; then
                    failed=1
                    break
                fi
                if ! _keyd_snapshot_write "$d/$prefix.mode" "$mode"; then
                    failed=1
                    break
                fi
                if ! sudo cp -a -- "$path" "$d/$prefix.data" 2> /dev/null; then
                    failed=1
                    break
                fi
                ;;
        esac
    done

    if [ "$failed" -eq 0 ]; then
        local svc_enabled=0 svc_active=0
        # A non-zero is-enabled/is-active is a legitimate "not enabled/active"
        # state, not a snapshot failure.
        if systemctl is-enabled keyd > /dev/null 2>&1; then
            svc_enabled=1
        fi
        if systemctl is-active keyd > /dev/null 2>&1; then
            svc_active=1
        fi
        if ! _keyd_snapshot_write "$d/svc.enabled" "$svc_enabled"; then
            failed=1
        elif ! _keyd_snapshot_write "$d/svc.active" "$svc_active"; then
            failed=1
        fi
    fi

    if [ "$failed" -ne 0 ]; then
        _keyd_snapshot_cleanup
        log_error "Keyd pre-deploy snapshot is incomplete; refusing to deploy keyd config"
        return 1
    fi
    log_info "Created pre-deploy keyd snapshot at $d"
    return 0
}

# Restore one keyd path from snapshot prefix <prefix>. Symlinks are rebuilt
# from .target with ln -s; we deliberately do NOT restore them from .data
# (cp -a of a dangling link would leave a dangling link in the snapshot dir).
_keyd_restore_one() {
    local dst="$1" prefix="$2" d="${KEYD_SNAPSHOT_DIR:-}" kind="" target="" mode=""
    local kind_file="$d/$prefix.kind"
    if ! sudo test -f "$kind_file"; then
        log_warn "Keyd snapshot has no $prefix.kind; cannot restore $dst"
        return 1
    fi
    if ! kind="$(sudo cat "$kind_file" 2> /dev/null)"; then
        log_warn "Could not read $kind_file; cannot restore $dst"
        return 1
    fi
    # 'dir' is deliberately NOT a valid restore kind: snapshot creation above
    # rejects directories, and install(1) cannot restore a directory .data
    # anyway. A dir kind here means a tampered/legacy snapshot -> fail closed
    # via the unknown-kind branch instead of attempting a doomed restore.
    case "$kind" in
        absent | symlink | file) ;;
        *)
            log_warn "Keyd snapshot has unknown kind '$kind' for $dst (only absent, symlink and file are restorable)"
            return 1
            ;;
    esac

    # Clear the current state first, symlink flag first (a dangling link is
    # still a link), then directories, then everything else. The keyd paths
    # are root-owned, so every mutation must go through sudo just like the
    # deployment and service operations do. Snapshot metadata lives in the
    # root-owned 0700 base, so its reads are privileged too; only the read of
    # the destination path type (-L/-d/-e) stays unprivileged.
    if [ -L "$dst" ]; then
        if ! sudo rm -f -- "$dst" 2> /dev/null; then
            log_warn "Could not remove $dst symlink while restoring keyd snapshot"
            return 1
        fi
    elif [ -d "$dst" ]; then
        if ! sudo rm -rf -- "$dst" 2> /dev/null; then
            log_warn "Could not remove $dst directory while restoring keyd snapshot"
            return 1
        fi
    elif [ -e "$dst" ]; then
        if ! sudo rm -f -- "$dst" 2> /dev/null; then
            log_warn "Could not remove $dst while restoring keyd snapshot"
            return 1
        fi
    fi

    case "$kind" in
        absent)
            return 0
            ;;
        symlink)
            if ! target="$(sudo cat "$d/$prefix.target" 2> /dev/null)"; then
                log_warn "Could not read $d/$prefix.target; cannot restore $dst"
                return 1
            fi
            if ! sudo mkdir -p -- "$(dirname "$dst")" 2> /dev/null; then
                log_warn "Could not create parent directory for $dst"
                return 1
            fi
            if ! sudo ln -s -- "$target" "$dst" 2> /dev/null; then
                log_warn "Could not recreate $dst as a symlink to $target"
                return 1
            fi
            ;;
        file)
            if ! mode="$(sudo cat "$d/$prefix.mode" 2> /dev/null)"; then
                log_warn "Could not read $d/$prefix.mode; cannot restore $dst"
                return 1
            fi
            if ! sudo test -f "$d/$prefix.data"; then
                log_warn "Keyd snapshot has no $prefix.data; cannot restore $dst"
                return 1
            fi
            if ! sudo install -D -m "$mode" "$d/$prefix.data" "$dst" 2> /dev/null; then
                log_warn "Could not restore $dst from keyd snapshot"
                return 1
            fi
            ;;
    esac
    return 0
}

# Restore the per-deploy snapshot: both keyd paths (including their symlink
# types) and the service's enabled state. The active state is recorded in
# .active_wanted for the caller, which stops keyd after the health-check
# restart if it was inactive before deployment.
_keyd_snapshot_restore() {
    local d="${KEYD_SNAPSHOT_DIR:-}" enabled="" active="" rc=0
    if [ -z "$d" ] || ! sudo test -f "$d/cros.kind"; then
        log_warn "No pre-deploy keyd snapshot available; cannot restore previous keyd state"
        return 1
    fi
    if ! _keyd_restore_one "$KEYD_DST" "cros"; then
        rc=1
    fi
    if ! _keyd_restore_one "$KEYD_LINK" "link"; then
        rc=1
    fi

    if ! sudo test -f "$d/svc.enabled" || ! enabled="$(sudo cat "$d/svc.enabled" 2> /dev/null)"; then
        log_warn "Keyd snapshot has no readable svc.enabled; service enablement left unchanged"
        rc=1
    else
        case "$enabled" in
            1)
                if ! sudo systemctl enable keyd > /dev/null 2>&1; then
                    log_warn "Could not re-enable keyd while restoring the pre-deploy snapshot"
                    rc=1
                fi
                ;;
            0)
                if ! sudo systemctl disable keyd > /dev/null 2>&1; then
                    log_warn "Could not disable keyd while restoring the pre-deploy snapshot"
                    rc=1
                fi
                ;;
            *)
                log_warn "Keyd snapshot has an invalid svc.enabled value '$enabled'"
                rc=1
                ;;
        esac
    fi

    if ! sudo test -f "$d/svc.active" || ! active="$(sudo cat "$d/svc.active" 2> /dev/null)"; then
        log_warn "Keyd snapshot has no readable svc.active"
        rc=1
    elif ! _keyd_snapshot_write "$d/.active_wanted" "$active"; then
        log_warn "Could not record the pre-deploy keyd active state"
        rc=1
    fi
    return "$rc"
}

# After an unrecoverable restore the snapshot is the ONLY remaining evidence
# of the pre-deploy (V1) keyd state. Mark it so pruning keeps it, and print an
# absolute path so an operator can still recover manually.
_keyd_snapshot_retain_notice() {
    local reason="${1:-restore failed}"
    local d="${KEYD_SNAPSHOT_DIR:-}"
    case "$d" in
        "" | "/" | "$KEYD_SNAPSHOT_BASE") return 0 ;;
    esac
    if ! sudo test -d "$d"; then
        return 0
    fi
    printf 'failed\n' | sudo tee "$d/.failed" > /dev/null 2>&1 || true
    log_warn "Keyd snapshot RETAINED at $d ($reason); manual recovery preserved"
}

# Undo a failed keyd deployment by restoring the PER-DEPLOY snapshot (V1,
# not the first-ever backup that only serves uninstall), then run a final
# health-check restart. If keyd was inactive before deployment it is stopped
# again afterwards: the brief health-check start is acceptable, the final
# state is not.
# Returns 2 when the snapshot was fully restored AND the final restart
# succeeded (safe revert: the new dual-role config is NOT active), and 1 when
# recovery (or the final stop of a previously inactive service) could not be
# completed. This helper is only called after a restart has already failed, so
# there is no "no revert needed" case in practice: 0 is reserved purely as a
# defensive/future-compatible value and is never returned on the current paths.
# Callers MUST treat 2 like a failure: dual-role must never be reported as
# active after a revert.
_restore_keyd_after_failed_restart() {
    local restored=0 wanted_active=""
    if _keyd_snapshot_restore; then
        restored=1
        log_info "Restored pre-deploy keyd state from snapshot after failed restart"
    else
        log_warn "Could not fully restore the pre-deploy keyd state from snapshot after failed restart"
    fi

    if ! sudo systemctl restart keyd 2> /dev/null; then
        log_warn "keyd still failed to restart after restoring previous config; check 'journalctl -u keyd' manually"
        _keyd_snapshot_retain_notice
        return 1
    fi
    if [ "$restored" -eq 1 ]; then
        log_success "keyd restart succeeded after restoring previous config"
    else
        # Never claim a successful restore here: the running config may still
        # be the new (broken) one that failed the health-check restart.
        log_warn "keyd restarted, but snapshot restore FAILED — the active config may be the new (broken) one"
    fi

    if [ "$restored" -eq 1 ] && sudo test -f "${KEYD_SNAPSHOT_DIR:-}/.active_wanted"; then
        if ! wanted_active="$(sudo cat "${KEYD_SNAPSHOT_DIR:-}/.active_wanted" 2> /dev/null)"; then
            wanted_active=""
            log_warn "Could not read the recorded pre-deploy keyd active state"
        fi
        if [ "$wanted_active" = "0" ]; then
            if ! sudo systemctl stop keyd 2> /dev/null; then
                log_warn "Could not stop keyd after recovery; service was inactive before deployment"
                restored=0
            else
                log_info "Stopped keyd after recovery: service was inactive before deployment (brief health-check start only)"
            fi
        fi
    fi

    if [ "$restored" -eq 1 ]; then
        # The system is back on its pre-deploy config, so the config we just
        # deployed is NOT active even though keyd now runs.
        return 2
    fi
    # Snapshot restoration (or the final stop) could not be completed.
    _keyd_snapshot_retain_notice
    return 1
}

# Current lib/backup.sh rollback restores a was_existing=true target from
# its backup even when the target is absent at rollback time (finding #2:
# the backup is resolved regardless of target existence and
# restore_original creates the parent and atomically creates/replaces the
# entry), so this placeholder is not required for rollback to recreate the
# removed legacy default.conf symlink. It is retained so the link entry
# exists before rollback (the pre-finding-#2 / legacy rollback behaviour
# this helper was written for, and any tooling that expects the entry to be
# present); rollback then atomically replaces the placeholder with the
# original symlink from the backup. A placeholder is created ONLY when
# _find_rollback_backup() (the shared resolver, component=keyboard)
# resolves a usable backup; otherwise rollback would retain the record and
# a placeholder would permanently leave a 0-byte regular file where the
# symlink was, masking the still-unrestored original. Caveat: the
# placeholder is harmless only on a successful rollback; a failed
# rollback leaves the placeholder in place (until a retry succeeds), so
# the link entry temporarily reads as an empty regular file, not the
# original symlink.
_prepare_keyd_link_for_rollback() {
    [ "${DRY_RUN:-0}" != "1" ] || return 0
    [ ! -e "$KEYD_LINK" ] && [ ! -L "$KEYD_LINK" ] || return 0
    # shellcheck disable=SC2154 # MANIFEST_FILE is defined in lib/backup.sh
    [ -f "$MANIFEST_FILE" ] || return 0
    local was_existing backup
    was_existing="$(_manifest_was_existing "$MANIFEST_FILE" "$KEYD_LINK" "keyboard")"
    [ "$was_existing" = "1" ] || return 0

    backup="$(_find_rollback_backup "$KEYD_LINK")"
    if [ -z "$backup" ] || { [ ! -e "$backup" ] && [ ! -L "$backup" ]; }; then
        log_warn "No backup found for $KEYD_LINK; cannot restore the original symlink on rollback, leaving no placeholder"
        return 0
    fi

    if sudo install -D -m 0644 /dev/null "$KEYD_LINK" 2> /dev/null; then
        log_info "Prepared placeholder at $KEYD_LINK so rollback can restore the original symlink"
    else
        log_warn "Could not prepare placeholder at $KEYD_LINK; rollback may not be able to restore the original symlink"
    fi
}

# Older (version 1.0) manifests can contain a record for $KEYD_LINK with no
# "component" field. backup_file_manifest_aware() keeps such a record on
# re-install (first-wins), so neither _prepare_keyd_link_for_rollback() nor
# rollback_component("keyboard") claims it and the symlink removed by the
# installer is never restored. Backfill the component BEFORE that call: the
# original backup and was_existing flag are left untouched, so first-wins
# semantics are preserved while the record becomes visible to the
# keyboard-scoped rollback helpers. Only records for $KEYD_LINK that have no
# (truthy) component are changed; every other record and field is preserved.
_normalize_keyd_link_manifest_component() {
    # The manifest path comes from lib/backup.sh.
    [ -f "$MANIFEST_FILE" ] || return 0

    if [ "${DRY_RUN:-0}" = "1" ]; then
        log_dryrun "Would backfill component=keyboard on legacy $KEYD_LINK manifest record (if present)"
        return 0
    fi
    if ! command -v python3 > /dev/null 2>&1; then
        log_warn "python3 not found; cannot backfill component on legacy $KEYD_LINK manifest record; rollback may not restore the original symlink"
        return 0
    fi

    # This is the SIXTH manifest writer (direct json.load + os.replace), so it
    # must share the exact same cross-process lock as lib/backup.sh's writers.
    # python re-reads the manifest under the lock, so it never backfills a
    # stale snapshot. Failure remains a no-op + warn (rc 0) by design.
    if ! manifest_lock; then
        log_warn "Could not lock the manifest; skipping component backfill on legacy $KEYD_LINK record"
        return 0
    fi
    local updated
    if ! updated="$(sudo python3 -c "$_MANIFEST_ATOMIC_WRITE_PY"'import json, sys, os

manifest_path, target, component = sys.argv[1:4]
try:
    with open(manifest_path) as f:
        data = json.load(f)
except Exception:
    sys.exit(1)

changed = 0
for record in data.get("records", []):
    if record.get("target") != target or record.get("component"):
        continue
    record["component"] = component
    changed += 1

if changed:
    atomic_write_json(manifest_path, data)
print(changed)
' "$MANIFEST_FILE" "$KEYD_LINK" "keyboard" 2> /dev/null)"; then
        log_warn "Failed to backfill component on legacy $KEYD_LINK manifest record; rollback may not restore the original symlink"
    elif [ "${updated:-0}" != "0" ]; then
        log_info "Backfilled component=keyboard on $updated legacy manifest record(s) for $KEYD_LINK"
    fi
    manifest_unlock
    return 0
}

# Single authority for the optional keyd step. Validation runs against the
# source file *before* any deployment so an invalid config can never break a
# running keyd daemon. Returns 1 when deployment was skipped, when deployment
# itself failed, or when the restart failed and recovery had to revert to the
# pre-install config (dual-role is not active in all of those cases).
_install_keyd_step_body() {
    local had_legacy_link=0 link_target=""
    if [ "${DRY_RUN:-0}" = "1" ]; then
        local dry_rc=0
        backup_file_manifest_aware "$KEYD_DST" "keyboard" || dry_rc=$?
        if [ "$dry_rc" -ne 0 ]; then
            log_error "Dry-run backup gate failed for $KEYD_DST (rc=$dry_rc); refusing to plan keyd deployment"
            return "$dry_rc"
        fi
        if is_our_legacy_keyd_link; then
            _normalize_keyd_link_manifest_component
            dry_rc=0
            backup_file_manifest_aware "$KEYD_LINK" "keyboard" || dry_rc=$?
            if [ "$dry_rc" -ne 0 ]; then
                log_error "Dry-run backup gate failed for $KEYD_LINK (rc=$dry_rc); refusing to plan keyd deployment"
                return "$dry_rc"
            fi
            log_dryrun "Would remove redundant symlink $KEYD_LINK -> $(readlink "$KEYD_LINK" 2> /dev/null || echo "?")"
        fi
        log_dryrun "Would create pre-deploy keyd snapshot"
        log_dryrun "Would deploy keyd dual-role config"
        log_dryrun "Install -D -m 0644 $KEYD_SRC -> $KEYD_DST"
        log_dryrun "Would record service state: keyd (keyboard)"
        log_dryrun "keyd check (only >= 2.6) then systemctl enable keyd && systemctl restart keyd (if keyd installed)"
        KEYD_STATE="planned"
        return 0
    fi

    if [ ! -f "$KEYD_SRC" ]; then
        log_warn "keyd source not found at $KEYD_SRC, skipping"
        KEYD_STATE="failed"
        return 1
    fi

    local rc=0 keyd_cmd=""
    keyd_cmd="$(keyd_bin 2> /dev/null || true)"
    if [ -n "$keyd_cmd" ]; then
        keyd_check_config "$KEYD_SRC" || rc=$?
        # keyd_check_config() also returns 2 (keyd binary not found), but this
        # branch is only reached when $keyd_cmd is non-empty, so rc=2 is
        # unreachable here. It is kept in the failure group defensively; do
        # not read its presence as "the binary can disappear mid-check".
        case "$rc" in
            0) log_success "keyd config syntax valid ($KEYD_SRC)" ;;
            1 | 2)
                log_error "keyd config validation failed for $KEYD_SRC (rc=$rc): skipping deployment of $KEYD_DST and leaving the keyd service untouched. Fix the config and re-run with --with-keyd."
                KEYD_STATE="failed"
                return 1
                ;;
            # No state change: rc=3 still allows an active service (the daemon
            # reload validates the config on keyd < 2.6).
            3) log_info "keyd < 2.6 has no 'check' subcommand; relying on daemon reload" ;;
            *)
                log_error "keyd config check returned unexpected rc=$rc for $KEYD_SRC: skipping deployment of $KEYD_DST and leaving the keyd service untouched."
                KEYD_STATE="failed"
                return 1
                ;;
        esac
    else
        log_warn "keyd binary not found; cannot validate $KEYD_SRC. Deploying config only (no enable/restart). Install keyd for dual-role: sudo apt install keyd (Ubuntu>=25.04) or see keyboard/README.md"
    fi

    # Capture the state we are about to replace. This is independent of the
    # first-wins manifest/uninstall backups: a failed upgrade must restore the
    # version that was live just before THIS deploy (V1), not the original.
    if ! _keyd_snapshot_create; then
        KEYD_STATE="failed"
        return 1
    fi

    # Backups must be taken before the symlink is removed or cros.conf replaced.
    # A failed backup or manifest write must abort BEFORE either original is
    # touched: without a claimed backup, rollback cannot restore it. The
    # snapshot is kept (and marked) because it is the only V1 evidence left.
    if ! backup_file_manifest_aware "$KEYD_DST" "keyboard"; then
        log_error "Keyd pre-deploy backup/manifest failed for $KEYD_DST; refusing to deploy keyd config"
        _keyd_snapshot_retain_notice "backup failed"
        KEYD_STATE="failed"
        return 1
    fi
    if is_our_legacy_keyd_link; then
        link_target="$(readlink "$KEYD_LINK" 2> /dev/null || echo "")"
        _normalize_keyd_link_manifest_component
        # Keep the snapshot and the symlink intact on any backup failure: the
        # cros.conf backup above may already exist, but removing the link now
        # would make the original unrecoverable.
        if ! backup_file_manifest_aware "$KEYD_LINK" "keyboard"; then
            log_error "Keyd pre-deploy backup/manifest failed for $KEYD_LINK; refusing to deploy keyd config"
            _keyd_snapshot_retain_notice "backup failed"
            KEYD_STATE="failed"
            return 1
        fi
        had_legacy_link=1
    fi

    # Ownership must be claimed BEFORE any deployment or service mutation:
    # enabling/restarting keyd without a service record would leave the unit
    # active but unknown to uninstall's ownership guard. This stays AFTER both
    # file backups so a failed backup keeps its own fail-closed semantics, and
    # BEFORE the symlink removal/config deploy so no half-deployed state remains.
    if ! manifest_add_service "keyd" "keyboard" "system"; then
        log_error "Keyd service manifest write failed; refusing to deploy keyd config or enable/restart keyd (uninstall would not restore service state)"
        _keyd_snapshot_retain_notice "service manifest failed"
        KEYD_STATE="failed"
        return 1
    fi
    if [ "$had_legacy_link" -eq 1 ]; then
        sudo rm -f "$KEYD_LINK" 2> /dev/null || true
        log_info "Removed redundant symlink $KEYD_LINK -> $link_target"
    fi

    # Guard the deployment: under `set -e` an unguarded failure would abort
    # the installer before the pre-install keyd state could be restored.
    if ! sudo install -D -m 0644 "$KEYD_SRC" "$KEYD_DST"; then
        log_error "Failed to deploy $KEYD_DST; restoring previous keyd state"
        local recovery_rc=0
        _restore_keyd_after_failed_restart || recovery_rc=$?
        if [ "$recovery_rc" -eq 2 ]; then
            # Only a FULL revert consumes the snapshot: V1 is live again.
            _keyd_snapshot_cleanup
            log_warn "keyd config reverted after install failure; dual-role NOT active"
        else
            log_error "keyd config could not be restored after the install failure; snapshot kept at ${KEYD_SNAPSHOT_DIR:-<none>} for manual recovery"
        fi
        KEYD_STATE="failed"
        return 1
    fi

    if [ -z "$keyd_cmd" ]; then
        # Config was deployed, but there is no keyd service to validate or
        # activate it. This is a distinct, non-success state: the caller must
        # not report dual-role as included unless it explicitly opted in.
        KEYD_STATE="config-only"
        _keyd_snapshot_cleanup
        return 3
    fi

    # Capture the enable rc explicitly (system scope, no --now) but
    # still attempt the restart below: restart proves the deployed
    # config loads. Enablement is what makes keyd start at boot, so an
    # enable failure must not be reported as dual-role included (see
    # the post-restart check); the --with-keyd help promises failure
    # (rc 1/3) when the service cannot be activated.
    local keyd_enable_rc=0
    sudo systemctl enable keyd || keyd_enable_rc=$?
    if ! sudo systemctl restart keyd 2> /dev/null; then
        if [ "$keyd_enable_rc" -ne 0 ]; then
            log_error "keyd enable also failed (rc=$keyd_enable_rc) before the restart failure; attempting recovery of the previous config below"
        fi
        KEYD_STATE="failed"
        log_warn "Failed to restart keyd after deploying $KEYD_DST; restoring previous config and retrying"
        local recovery_rc=0
        # `|| rc=$?` records the real status: `if ! cmd` would only expose the
        # negated status (0) inside its then-branch. `set -e` is not triggered
        # by the left-hand side of `||`.
        _restore_keyd_after_failed_restart || recovery_rc=$?
        case "$recovery_rc" in
            2)
                # The daemon was restarted, but on the ORIGINAL config. The
                # system is safe, yet dual-role is NOT deployed: the caller
                # captures our rc via `|| keyd_rc=$?` and keeps
                # KEYD_DEPLOYED=0 from our failure status. Only this fully
                # reverted path consumes (cleans) the snapshot.
                _keyd_snapshot_cleanup
                log_warn "keyd config reverted after restart failure; dual-role NOT active"
                return 1
                ;;
            0 | 1 | *)
                # Recovery did NOT finish, so the snapshot is the only V1
                # evidence left. Keep it (with its .failed marker) instead of
                # destroying the evidence. The restart failed, so dual-role
                # must never be reported as active on any of these paths.
                log_error "keyd restart could not be recovered; dual-role config is not active"
                log_warn "Keyd snapshot kept at ${KEYD_SNAPSHOT_DIR:-<none>} for manual recovery; snapshot not consumed"
                return 1
                ;;
        esac
    fi

    if [ "$keyd_enable_rc" -ne 0 ]; then
        # Restart succeeded, so the deployed config is loaded and
        # running, but keyd is NOT enabled at boot: the caller must not
        # claim dual-role included. Retain the snapshot (marked) for
        # retry/manual recovery instead of consuming it, mirroring the
        # restart-failure retain branch above; a retry re-captures a
        # fresh per-deploy snapshot and the first-wins service record
        # above is preserved.
        KEYD_STATE="failed"
        log_error "Failed to enable keyd (rc=$keyd_enable_rc); keyd config is deployed and running (restart succeeded) but keyd is not enabled at boot, so dual-role is NOT included. Fix enablement (e.g. unmask keyd) and retry the install, or enable manually: sudo systemctl enable keyd"
        _keyd_snapshot_retain_notice "keyd enable failed"
        return 1
    fi

    # Recommend libinput quirk for GNOME Wayland
    if [ ! -f /etc/libinput/local-overrides.quirks ] || ! grep -q "keyd" /etc/libinput/local-overrides.quirks 2> /dev/null; then
        log_info "Tip: for GNOME Wayland trackpad, consider adding /etc/libinput/local-overrides.quirks (see keyboard/README.md)"
    fi
    # rc=0 means keyd check verified the config; rc=3 means the old daemon
    # (no check subcommand) is running the config without a usable verifier.
    if [ "$rc" -eq 0 ]; then
        KEYD_STATE="verified"
    else
        KEYD_STATE="active"
    fi
    _keyd_snapshot_cleanup
    return 0
}

# Operation-level lock: the keyd step has its own backup -> deploy -> service
# sequence, and tests call it directly. run_manifest_operation() is re-entrant
# when install_keyboard() already holds the lock.
# shellcheck disable=SC2120 # thin wrapper forwards caller args
install_keyd_step() {
    run_manifest_operation _install_keyd_step_body "$@"
}

show_help() {
    echo "Usage: $0 [OPTIONS]"
    echo ""
    echo "Options:"
    echo "  --install, -i      Install Chromebook top-row udev hwdb mapping + kbd backlight sync (default)"
    echo "  --with-keyd        Also install keyd advanced dual-role config (Search tap= CapsLock, hold=Super, Search+TopRow=F1-F10)"
    echo "                     Fails if the keyd service cannot be activated (rc 1/3)"
    echo "  --keyd             Alias for --with-keyd"
    echo "  --keyd-config-only Also install the keyd config but accept that no keyd service is active (implies --with-keyd)"
    echo "  --backspace-delete=<search|alt>  Backspace-as-Delete chord (default: search) (install action only; requires --with-keyd or --keyd-config-only)"
    echo "                     search = Search+Backspace -> Delete; alt = LeftAlt+Backspace -> Delete (replaces LeftAlt+Backspace word-delete; RightAlt/AltGr unchanged)"
    echo "  --check, -c        Check current keyboard hwdb and backlight sync status"
    echo "  --uninstall, -u    Uninstall top-row hwdb mapping and backlight sync (and keyd config if present)"
    echo "  --dry-run, -n      Preview changes without modifying files"
    echo "  --help, -h         Show this help message"
    echo ""
    echo "Examples:"
    echo "  $0                              # hwdb + backlight"
    echo "  $0 --with-keyd                  # hwdb + backlight + keyd dual-role"
    echo "  $0 --with-keyd --dry-run        # preview all"
    echo "  $0 --keyd-config-only           # deploy keyd config only (no keyd service)"
    echo "  $0 --with-keyd --backspace-delete=alt  # hwdb + backlight + keyd (LeftAlt+Backspace -> Delete)"
}

check_keyboard_status() {
    log_section "HP Pro c640 Keyboard Hardware & hwdb Status"
    check_dmi_board || true

    if [ -f "$HWDB_DST" ]; then
        log_success "Keyboard hwdb mapping is installed at $HWDB_DST."
    else
        log_warn "Keyboard hwdb mapping is NOT installed in /etc/udev/hwdb.d/."
    fi

    log_info "=== Keyboard Backlight Sync Status ==="
    if [ -f "$DAEMON_DST" ]; then
        log_success "Backlight daemon installed at $DAEMON_DST"
        if [ -x "$DAEMON_DST" ]; then
            "$DAEMON_DST" --check 2> /dev/null | sed 's/^/  /' || true
        fi
    else
        log_warn "Backlight daemon NOT installed at $DAEMON_DST"
    fi
    if [ -f "$UDEV_DST" ]; then
        log_success "Backlight udev rule installed at $UDEV_DST"
    else
        log_warn "Backlight udev rule NOT installed"
    fi
    if [ -f "$SERVICE_DST" ]; then
        log_success "Backlight user service installed at $SERVICE_DST"
        if systemctl --global is-enabled c640-kbd-backlight-sync.service > /dev/null 2>&1; then
            log_success "  User service is enabled (global)"
        else
            log_warn "  User service is NOT enabled (global)"
        fi
        local real_user
        real_user="$(get_real_user)"
        if [ -n "$real_user" ] && [ "$real_user" != "root" ]; then
            local uid
            uid="$(id -u "$real_user" 2> /dev/null || echo "")"
            if [ -n "$uid" ] && [ -d "/run/user/$uid" ]; then
                if sudo -u "$real_user" XDG_RUNTIME_DIR="/run/user/$uid" systemctl --user is-active c640-kbd-backlight-sync.service > /dev/null 2>&1; then
                    log_success "  User service is active for $real_user"
                else
                    log_info "  User service not active for $real_user (will start on next graphical login)"
                fi
            fi
        fi
    else
        log_warn "Backlight user service NOT installed"
    fi
    if [ -f "$SLEEP_DST" ]; then
        log_success "Backlight sleep hook installed at $SLEEP_DST"
    else
        log_warn "Backlight sleep hook NOT installed"
    fi
    if [ -f "/sys/class/leds/chromeos::kbd_backlight/brightness" ]; then
        local curr max
        curr="$(cat /sys/class/leds/chromeos::kbd_backlight/brightness 2> /dev/null || echo "?")"
        max="$(cat /sys/class/leds/chromeos::kbd_backlight/max_brightness 2> /dev/null || echo "?")"
        log_info "Current kbd backlight: $curr / $max"
        local led="/sys/class/leds/chromeos::kbd_backlight/brightness"
        local led_mode led_group
        led_mode="$(stat -c '%a' "$led" 2> /dev/null || echo "?")"
        led_group="$(stat -c '%G' "$led" 2> /dev/null || echo "?")"
        case "$led_mode" in
            66[04] | 66[26]) log_success "  backlight node writable by group $led_group (mode $led_mode)" ;;
            *) log_warn "  backlight node is $led_mode $led_group - udev chmod not applied yet (run: sudo udevadm trigger --subsystem-match=leds)" ;;
        esac
    else
        log_warn "No kbd backlight sysfs found (/sys/class/leds/chromeos::kbd_backlight)"
    fi

    log_info "=== keyd Advanced Dual-Role Status ==="
    if [ -f "$KEYD_DST" ] || [ -f "$KEYD_LINK" ] || [ -L "$KEYD_LINK" ]; then
        if [ -f "$KEYD_DST" ]; then
            log_success "keyd config installed at $KEYD_DST"
        fi
        if [ -L "$KEYD_LINK" ]; then
            local link_target
            link_target="$(readlink "$KEYD_LINK" 2> /dev/null || echo "?")"
            if is_our_legacy_keyd_link; then
                log_warn "  default.conf -> $link_target (redundant symlink; keyd loads all *.conf automatically)"
            else
                log_info "  default.conf -> $link_target"
            fi
            if [ ! -e "$KEYD_LINK" ]; then
                log_warn "  default.conf is dangling symlink (target missing)"
            fi
        elif [ -f "$KEYD_LINK" ]; then
            log_info "keyd default.conf exists at $KEYD_LINK"
        fi
        local keyd_cmd=""
        keyd_cmd="$(keyd_bin 2> /dev/null || true)"
        if [ -n "$keyd_cmd" ]; then
            log_info "  keyd binary: $keyd_cmd"
            log_info "  keyd version: $("$keyd_cmd" --version 2> /dev/null | head -n1 || echo "unknown")"
        else
            log_warn "  keyd binary not found (install with: sudo apt install keyd or see keyboard/README.md)"
        fi
        if systemctl is-active --quiet keyd 2> /dev/null; then
            log_success "  keyd service is active"
        elif systemctl is-enabled --quiet keyd 2> /dev/null; then
            log_warn "  keyd service is enabled but not active"
        else
            log_info "  keyd service not active (run: sudo systemctl enable --now keyd)"
        fi
        local keyd_syntax="none"
        if [ -n "$keyd_cmd" ] && [ -f "$KEYD_DST" ]; then
            local rc=0
            keyd_check_config "$KEYD_DST" || rc=$?
            case "$rc" in
                0)
                    keyd_syntax="ok"
                    log_success "  keyd config syntax valid ($KEYD_DST)"
                    ;;
                3)
                    keyd_syntax="unavailable"
                    log_info "  keyd < 2.6 has no 'check' subcommand; syntax validated on daemon reload"
                    ;;
                *)
                    keyd_syntax="failed"
                    log_warn "  keyd config syntax check failed for $KEYD_DST"
                    ;;
            esac
        elif [ ! -f "$KEYD_DST" ]; then
            log_warn "  deployed config missing at $KEYD_DST, skipping syntax check"
        fi
        local backspace_delete_mode
        backspace_delete_mode="$(_keyd_backspace_delete_mode "$KEYD_DST" 2> /dev/null || echo unknown)"
        case "$backspace_delete_mode" in
            search)
                if [ "$keyd_syntax" = "ok" ]; then
                    log_success "  backspace-delete mode: search (Search+Backspace -> Delete; keyd syntax check passed)"
                else
                    log_warn "  backspace-delete mode: search (Search+Backspace -> Delete) detected textually in $KEYD_DST but NOT verified (keyd syntax check: $keyd_syntax)"
                fi
                ;;
            alt)
                if [ "$keyd_syntax" = "ok" ]; then
                    log_success "  backspace-delete mode: alt (LeftAlt+Backspace -> Delete; keyd syntax check passed)"
                else
                    log_warn "  backspace-delete mode: alt (LeftAlt+Backspace -> Delete) detected textually in $KEYD_DST but NOT verified (keyd syntax check: $keyd_syntax)"
                fi
                ;;
            both) log_warn "  backspace-delete mode: both (backspace = delete under both [meta:M] and [alt:A] in $KEYD_DST; only one variant is supported)" ;;
            conflict) log_warn "  backspace-delete mode: conflict (duplicate or conflicting backspace assignments in $KEYD_DST; not a supported single variant)" ;;
            unknown)
                if [ ! -r "$KEYD_DST" ]; then
                    log_warn "  backspace-delete mode: unknown (no deployed config readable at $KEYD_DST)"
                else
                    log_warn "  backspace-delete mode: unknown (could not be determined confidently from $KEYD_DST; malformed or unsupported config text)"
                fi
                ;;
            none) log_warn "  no backspace-delete mapping detected in $KEYD_DST" ;;
            *) log_warn "  backspace-delete mode: unknown (unrecognized mode '$backspace_delete_mode' from $KEYD_DST)" ;;
        esac
    else
        log_info "keyd config not installed (optional, use --with-keyd to enable Search tap=CapsLock hold=Super)"
    fi
}

# Print the daemon-saved brightness from state file $1 iff it is a VALID
# value under the sync daemon's grammar (single-line bare non-negative
# decimal integer) AND short enough to be a real LED value: >9 digits is
# rejected outright, so the caller's arithmetic can never overflow/wrap
# negative on a corrupt or hostile state file. rc 1 = absent/invalid.
_kbd_saved_brightness_from_file() {
    local path="$1" raw=""
    [ -f "$path" ] || return 1
    raw="$(cat "$path" 2> /dev/null || echo "")"
    case "$raw" in
        *$'\n'*) return 1 ;;
    esac
    [[ "$raw" =~ ^[0-9]+$ ]] || return 1
    [ "${#raw}" -le 9 ] || return 1
    printf '%s' "$raw"
}

# Durable pending-cleanup sidecar for the kbd backlight uninstall
# cleanup (R73-04 Stage 7). actions[] entries have no payload field,
# so the daemon-saved brightness captured before rollback is
# persisted beside the manifest (the PAM sidecar idiom: first-wins
# hard-link publish via a tmp file + `ln -T`, chmod 0644 so a
# non-root uninstaller can read it back). The location derives from
# $MANIFEST_FILE, so the CROS_ENABLEMENT_MANIFEST_DIR sandbox
# override works unchanged. Content is exactly one line
# `saved=<token> uid=<uid>`: <token> is "none" or a validated bare
# decimal integer (1-9 digits, the same grammar as
# _kbd_saved_brightness_from_file) when no valid daemon-saved value
# existed at capture time, and <uid> binds the capture to the real
# user who first captured it (Stage 7 uid gate: a retry under a
# different user is refused). A legacy single-token sidecar is
# invalid under this grammar and fails closed at the gate.
_kbd_backlight_cleanup_file() {
    # shellcheck disable=SC2154 # MANIFEST_FILE/MANIFEST_DIR are defined in lib/backup.sh
    local dir="${MANIFEST_FILE%/*}"
    if [ "$dir" = "$MANIFEST_FILE" ]; then
        dir="${MANIFEST_DIR:-.}"
    fi
    printf '%s/kbd-backlight-cleanup-pending' "$dir"
}

# Print "<token> <uid>" iff the sidecar is a regular (non-symlink)
# file holding exactly one line `saved=<token> uid=<uid>` with
# token = none|^[0-9]{1,9}$ and uid = ^(0|[1-9][0-9]*)$ (<=10
# digits). rc 1 = absent, symlink, unreadable, multi-line, legacy
# (single bare token) or otherwise invalid.
_kbd_cleanup_evidence_from_sidecar() {
    local file="" raw=""
    file="$(_kbd_backlight_cleanup_file)"
    if [ -L "$file" ]; then
        return 1
    fi
    if [ ! -f "$file" ]; then
        return 1
    fi
    raw="$(cat "$file" 2> /dev/null || echo "")"
    case "$raw" in
        *$'\n'*) return 1 ;;
    esac
    if ! [[ "$raw" =~ ^saved=(none|[0-9]{1,9})\ uid=(0|[1-9][0-9]*)$ ]]; then
        return 1
    fi
    if [ "${#BASH_REMATCH[2]}" -gt 10 ]; then
        return 1
    fi
    printf '%s %s' "${BASH_REMATCH[1]}" "${BASH_REMATCH[2]}"
}

# Print only the sidecar token (wrapper kept for existing callers).
_kbd_cleanup_saved_from_sidecar() {
    local evidence=""
    evidence="$(_kbd_cleanup_evidence_from_sidecar)" || return 1
    printf '%s' "${evidence%% *}"
}

# Print the uid of the current real user (Stage 7 uid binding):
# root => 0, a resolvable user => `id -u`, anything else rc 1 (no
# fallback uid is invented). get_real_user() itself always prints
# a name, so an empty/unresolvable name is the failure case.
_kbd_current_uid() {
    local ru="" uid=""
    ru="$(get_real_user)"
    if [ -z "$ru" ]; then
        return 1
    fi
    if [ "$ru" = "root" ]; then
        printf '0'
        return 0
    fi
    uid="$(id -u "$ru" 2> /dev/null || echo "")"
    if ! [[ "$uid" =~ ^[0-9]+$ ]]; then
        return 1
    fi
    printf '%s' "$uid"
}

# Echo the currently-valid daemon-saved brightness (per-user state
# first, then the root state — the same source order the pre-marker
# cleanup used), or "none" when neither source carries a valid
# value. Read-only; always returns 0 so the caller can persist the
# resulting token.
_kbd_capture_saved_brightness() {
    # $1 = optional bound uid for the per-user state path (the
    # Stage 7 uid capture); empty resolves the current real user.
    local saved_val="" saved_user="" saved_uid="${1:-}"
    if [ -z "$saved_uid" ]; then
        saved_user="$(get_real_user)"
        if [ -n "$saved_user" ] && [ "$saved_user" != "root" ]; then
            saved_uid="$(id -u "$saved_user" 2> /dev/null || echo "")"
        fi
    fi
    if [ -n "${saved_uid:-}" ] \
        && saved_val="$(_kbd_saved_brightness_from_file "/run/user/$saved_uid/c640-kbd-backlight.state")"; then
        printf '%s' "$saved_val"
        return 0
    fi
    if saved_val="$(_kbd_saved_brightness_from_file "/run/c640-kbd-backlight/state")"; then
        printf '%s' "$saved_val"
        return 0
    fi
    printf 'none'
}

# Publish $1 (a validated token from _kbd_capture_saved_brightness)
# bound to $2 (the uid that first captured it) as the pending-cleanup
# sidecar, FIRST-WINS: a pre-existing VALID sidecar is kept
# untouched and rc 0 is returned, so a later reading (possibly
# "none" after a partial cleanup) can never replace the value
# captured before rollback. A pre-existing INVALID sidecar fails
# closed rc 1 WITHOUT deleting it (foreign/unknown evidence is
# preserved for manual recovery). Atomic tmp + hard-link publish
# mirrors lib/pam.sh. rc 0 = a validated sidecar is durable
# afterwards; on any post-link validation failure of the file THIS
# call just linked, that file is unlinked again before rc 1, so no
# poisoned (partial-write) sidecar remains. If the hard-link loses
# a race to a competing winner this call did NOT publish, the
# winner is NEVER unlinked: the call succeeds only when the
# winner's full "<token> <uid>" content equals the intended one,
# and otherwise fails closed rc 1 with the winner preserved
# byte-identical. Either rc 1 path makes the caller abort BEFORE
# rollback_component consumes any record.
_kbd_write_cleanup_sidecar_once() {
    local token="$1" bound_uid="${2:-}" file="" tmp="" rc=0 got=""
    local intended="$token $bound_uid"
    file="$(_kbd_backlight_cleanup_file)"
    if [ -e "$file" ] || [ -L "$file" ]; then
        if _kbd_cleanup_evidence_from_sidecar > /dev/null; then
            return 0
        fi
        log_error "Pending kbd backlight cleanup sidecar $file already exists but is invalid (not exactly 'saved=<token> uid=<uid>' with token 'none' or a <=9-digit integer and a decimal uid, in a single-line regular non-symlink file); refusing to overwrite or delete it (foreign/unknown evidence preserved) and aborting before rollback — inspect/remove the sidecar manually (verify its saved value and uid manually, or remove it plus the kbd-backlight-cleanup marker if it is not genuine project state), then rerun uninstall."
        return 1
    fi
    tmp="${file}.tmp.$$"
    sudo rm -f -- "$tmp" > /dev/null 2>&1 || true
    printf 'saved=%s uid=%s\n' "$token" "$bound_uid" | sudo tee "$tmp" > /dev/null 2>&1 || rc=$?
    if [ "$rc" -eq 0 ]; then
        sudo chmod 0644 -- "$tmp" 2> /dev/null || rc=$?
    fi
    if [ "$rc" -eq 0 ]; then
        if sudo ln -T -- "$tmp" "$file" 2> /dev/null; then
            # Branch (a): this call published the link, so a failed
            # read-back may unlink it (proven ours).
            got="$(_kbd_cleanup_evidence_from_sidecar)" || rc=1
            if [ "$rc" -eq 0 ] && [ "$got" != "$intended" ]; then
                rc=1
            fi
            if [ "$rc" -ne 0 ]; then
                sudo rm -f -- "$file" > /dev/null 2>&1 || true
            fi
        elif [ -e "$file" ] || [ -L "$file" ]; then
            # Branch (b): a competing winner appeared and this call
            # did NOT publish it — never unlink it. Succeed only on
            # an exact full-content (<token> <uid>) match.
            got="$(_kbd_cleanup_evidence_from_sidecar)" || rc=1
            if [ "$rc" -eq 0 ] && [ "$got" = "$intended" ]; then
                rc=0
            else
                log_error "Pending kbd backlight cleanup sidecar $file was published by a competing writer (hard-link race lost) with content '${got:-invalid/unreadable}' != intended '$intended'; preserving the winner byte-identical (never unlinking a sidecar this call did not publish) and aborting before rollback — inspect/remove the sidecar manually if its saved value/uid cannot be verified, then rerun uninstall."
                rc=1
            fi
        else
            rc=1
        fi
    fi
    sudo rm -f -- "$tmp" > /dev/null 2>&1 || true
    return "$rc"
}

# --- Deferred original-service restore evidence (R73-04 Stage 6) -------
# The restore stage is bound to the SAME user/scope identity as the
# cleanup stage and is consumed LAST (after the original service
# state is restored and its record consumed): a distinct pending
# restore marker + sidecar survives every cleanup-stage failure, so
# a retry can never rebind the user-scope restore to whoever runs
# it. The sidecar lives beside the manifest (same derivation as the
# cleanup sidecar) and holds exactly one line
# `scopes=<system|user|user,system> uid=<none|uint> user=<none|name>`
# (0644 regular non-symlink, first-wins publish like the cleanup
# sidecar). uid=none iff there is no user scope; user=none iff
# uid=none.
_kbd_backlight_restore_file() {
    # shellcheck disable=SC2154 # MANIFEST_FILE/MANIFEST_DIR are defined in lib/backup.sh
    local dir="${MANIFEST_FILE%/*}"
    if [ "$dir" = "$MANIFEST_FILE" ]; then
        dir="${MANIFEST_DIR:-.}"
    fi
    printf '%s/kbd-backlight-restore-pending' "$dir"
}

# Print "<scopes> <uid> <user>" iff the restore sidecar is a regular
# (non-symlink) file holding exactly one line of the grammar above
# with the cross-field rules enforced (system-only <=> uid/user
# none; a user scope <=> a decimal uid and a name). rc 1 = absent,
# symlink, unreadable, multi-line or otherwise invalid.
_kbd_restore_evidence_from_sidecar() {
    local file="" raw="" scopes="" uid="" user=""
    file="$(_kbd_backlight_restore_file)"
    if [ -L "$file" ]; then
        return 1
    fi
    if [ ! -f "$file" ]; then
        return 1
    fi
    raw="$(cat "$file" 2> /dev/null || echo "")"
    case "$raw" in
        *$'\n'*) return 1 ;;
    esac
    if ! [[ "$raw" =~ ^scopes=(user,system|user|system)\ uid=(none|0|[1-9][0-9]*)\ user=(none|[A-Za-z0-9_.+-]+)$ ]]; then
        return 1
    fi
    scopes="${BASH_REMATCH[1]}"
    uid="${BASH_REMATCH[2]}"
    user="${BASH_REMATCH[3]}"
    if [ "$uid" != "none" ] && [ "${#uid}" -gt 10 ]; then
        return 1
    fi
    if [ "$scopes" = "system" ]; then
        if [ "$uid" != "none" ] || [ "$user" != "none" ]; then
            return 1
        fi
    else
        if [ "$uid" = "none" ] || [ "$user" = "none" ]; then
            return 1
        fi
    fi
    printf '%s %s %s' "$scopes" "$uid" "$user"
}

# Publish ($1=scopes $2=uid $3=user) as the pending-restore sidecar,
# FIRST-WINS with the same loser-never-unlinked discipline as
# _kbd_write_cleanup_sidecar_once: a pre-existing VALID sidecar is
# kept untouched rc 0; a pre-existing INVALID one fails rc 1 without
# deleting it; a hard-link race loser succeeds only on an exact
# full-content match and never unlinks the competing winner. Only a
# file THIS call linked may be unlinked on read-back failure.
_kbd_write_restore_sidecar_once() {
    local scopes="$1" bound_uid="$2" bound_user="$3" file="" tmp="" rc=0 got=""
    local intended="$scopes $bound_uid $bound_user"
    file="$(_kbd_backlight_restore_file)"
    if [ -e "$file" ] || [ -L "$file" ]; then
        if _kbd_restore_evidence_from_sidecar > /dev/null; then
            return 0
        fi
        log_error "Pending kbd backlight restore sidecar $file already exists but is invalid (not exactly 'scopes=<system|user|user,system> uid=<none|uint> user=<none|name>' with uid=none iff no user scope, in a single-line regular non-symlink file); refusing to overwrite or delete it (foreign/unknown evidence preserved) and aborting before rollback — inspect/remove the sidecar manually (remove it plus the kbd-backlight-service-restore marker only if the deferred restore is genuinely not owed), then rerun uninstall."
        return 1
    fi
    tmp="${file}.tmp.$$"
    sudo rm -f -- "$tmp" > /dev/null 2>&1 || true
    printf 'scopes=%s uid=%s user=%s\n' "$scopes" "$bound_uid" "$bound_user" | sudo tee "$tmp" > /dev/null 2>&1 || rc=$?
    if [ "$rc" -eq 0 ]; then
        sudo chmod 0644 -- "$tmp" 2> /dev/null || rc=$?
    fi
    if [ "$rc" -eq 0 ]; then
        if sudo ln -T -- "$tmp" "$file" 2> /dev/null; then
            got="$(_kbd_restore_evidence_from_sidecar)" || rc=1
            if [ "$rc" -eq 0 ] && [ "$got" != "$intended" ]; then
                rc=1
            fi
            if [ "$rc" -ne 0 ]; then
                sudo rm -f -- "$file" > /dev/null 2>&1 || true
            fi
        elif [ -e "$file" ] || [ -L "$file" ]; then
            got="$(_kbd_restore_evidence_from_sidecar)" || rc=1
            if [ "$rc" -eq 0 ] && [ "$got" = "$intended" ]; then
                rc=0
            else
                log_error "Pending kbd backlight restore sidecar $file was published by a competing writer (hard-link race lost) with content '${got:-invalid/unreadable}' != intended '$intended'; preserving the winner byte-identical (never unlinking a sidecar this call did not publish) and aborting before rollback — inspect/remove the sidecar manually if its scopes/uid/user cannot be verified, then rerun uninstall."
                rc=1
            fi
        else
            rc=1
        fi
    fi
    sudo rm -f -- "$tmp" > /dev/null 2>&1 || true
    return "$rc"
}

# Remove every kbd backlight state file the uninstall cleanup owns.
# $1 = optional bound uid (Stage 7: the uid captured in the sidecar,
# so a retry cleans the ORIGINAL user's per-user paths even when it
# is driven through a different session); empty resolves the
# current real user exactly as before.
# rc 0 only when every targeted path is actually gone afterwards
# (a failed rm, or a path that still exists, is rc 1 so the caller
# retains the cleanup marker for an idempotent retry). The empty
# /run/c640-kbd-backlight directory removal stays best-effort: a
# directory left non-empty by foreign files is not our state.
_kbd_cleanup_backlight_state_files() {
    local state_rc=0 ru="" bound_uid="${1:-}" kbd_tmpdir="" root_fallback="" root_tmpdir="" p=""
    local -a state_paths=()
    sudo rm -f /run/c640-kbd-backlight/state 2> /dev/null || state_rc=1
    state_paths+=("/run/c640-kbd-backlight/state")
    if [ -z "$bound_uid" ]; then
        ru="$(get_real_user)"
        if [ -n "$ru" ] && [ "$ru" != "root" ]; then
            bound_uid="$(id -u "$ru" 2> /dev/null || echo "")"
        fi
    fi
    if [[ "$bound_uid" =~ ^[0-9]+$ ]]; then
        sudo rm -f "/run/user/$bound_uid/c640-kbd-backlight.state" 2> /dev/null || state_rc=1
        state_paths+=("/run/user/$bound_uid/c640-kbd-backlight.state")
        sudo rm -f "/run/user/$bound_uid/c640-kbd-backlight.lock" 2> /dev/null || state_rc=1
        state_paths+=("/run/user/$bound_uid/c640-kbd-backlight.lock")
        sudo rm -f "/run/user/$bound_uid/c640-kbd-backlight.state.lock" 2> /dev/null || state_rc=1
        state_paths+=("/run/user/$bound_uid/c640-kbd-backlight.state.lock")
        kbd_tmpdir="${TMPDIR:-/tmp}/c640-kbd-$bound_uid"
        if [ -n "$kbd_tmpdir" ] && [ "$kbd_tmpdir" != "/" ] && [ "$kbd_tmpdir" != "/tmp" ]; then
            sudo rm -rf -- "$kbd_tmpdir" 2> /dev/null || state_rc=1
            state_paths+=("$kbd_tmpdir")
        fi
    fi
    root_fallback="/tmp/c640-kbd-0"
    if [ -n "$root_fallback" ] && [ "$root_fallback" != "/" ] && [ "$root_fallback" != "/tmp" ]; then
        sudo rm -rf -- "$root_fallback" 2> /dev/null || state_rc=1
        state_paths+=("$root_fallback")
    fi
    root_tmpdir="${TMPDIR:-/tmp}/c640-kbd-$(id -u 2> /dev/null || echo 0)"
    if [ -n "$root_tmpdir" ] && [ "$root_tmpdir" != "/" ] && [ "$root_tmpdir" != "/tmp" ]; then
        sudo rm -rf -- "$root_tmpdir" 2> /dev/null || state_rc=1
        state_paths+=("$root_tmpdir")
    fi
    sudo rmdir /run/c640-kbd-backlight 2> /dev/null || true
    for p in "${state_paths[@]}"; do
        if [ -e "$p" ] || [ -L "$p" ]; then
            log_error "kbd backlight state path $p still exists after cleanup; saved state/cleanup marker retained for retry."
            state_rc=1
        fi
    done
    return "$state_rc"
}

# Restore the kbd backlight brightness ONLY from the validated
# daemon-saved value persisted in the pending-cleanup sidecar (the
# half-max heuristic is gone: it was never ownership evidence or the
# user's original value). There is no valid saved value -> no write
# at all, brightness left as-is with honest manual guidance. Saved
# values above max_brightness clamp to max. A write goes through one
# privileged path (`sudo tee`, the _keyd_snapshot_write idiom) whose
# rc is captured, then the sysfs value is read back and compared
# exactly (10# semantics) with the intended value; current already
# at intended (including saved 0 with the backlight off) is a
# verified success without any write. rc 0 = verified complete (or
# honestly nothing to write / no sysfs node); rc 1 = write or
# read-back failure, in which case no success is claimed and the
# caller retains the state files and the cleanup marker for retry.
_kbd_restore_saved_brightness() {
    local brightness_path="/sys/class/leds/chromeos::kbd_backlight/brightness"
    local max_path="/sys/class/leds/chromeos::kbd_backlight/max_brightness"
    local saved_token="" curr="" max="" readback="" sidecar_file=""
    local intended=0 write_rc=0 readback_ok=0
    if [ ! -f "$brightness_path" ]; then
        log_warn "kbd backlight sysfs node $brightness_path is absent; nothing to restore (adjust brightness manually if the hardware exposes a backlight node)."
        return 0
    fi
    curr="$(cat "$brightness_path" 2> /dev/null || echo "")"
    if ! [[ "$curr" =~ ^[0-9]+$ ]] || [ "${#curr}" -gt 9 ]; then
        curr=""
    fi
    max="$(cat "$max_path" 2> /dev/null || echo "")"
    if ! [[ "$max" =~ ^[0-9]+$ ]] || [ "${#max}" -gt 9 ]; then
        max=100
    elif [ "$max" -eq 0 ]; then
        max=100
    fi
    sidecar_file="$(_kbd_backlight_cleanup_file)"
    if ! saved_token="$(_kbd_cleanup_saved_from_sidecar)"; then
        if [ -e "$sidecar_file" ] || [ -L "$sidecar_file" ]; then
            log_warn "Pending kbd backlight saved brightness at $sidecar_file is invalid; ignoring it (no valid daemon-saved value to restore)."
        fi
        saved_token="none"
    fi
    if [ "$saved_token" = "none" ]; then
        log_warn "No valid daemon-saved kbd backlight brightness is pending, so brightness is left unchanged (current: ${curr:-unknown}). To set kbd backlight brightness manually, write an integer between 0 and $max to $brightness_path (e.g. printf '%s\\n' 50 | sudo tee $brightness_path), or use your desktop brightness controls."
        return 0
    fi
    intended=$((10#$saved_token))
    if [ "$intended" -gt "$max" ]; then
        log_info "Daemon-saved kbd backlight brightness $intended exceeds max $max; clamping to $max."
        intended=$((10#$max))
    fi
    if [ -n "$curr" ] && [ $((10#$curr)) -eq "$intended" ]; then
        if [ "$intended" -eq 0 ]; then
            log_info "kbd backlight already at the daemon-saved brightness 0/$max (saved with the backlight off); leaving it unchanged, no write needed."
        else
            log_info "kbd backlight already at daemon-saved brightness $intended/$max; no write needed."
        fi
        return 0
    fi
    printf '%s\n' "$intended" | sudo tee "$brightness_path" > /dev/null 2>&1 || write_rc=$?
    if [ "$write_rc" -ne 0 ]; then
        log_error "Failed to write kbd backlight brightness $intended to $brightness_path (tee rc=$write_rc); brightness NOT verified as restored, saved state and cleanup marker retained for retry."
        return 1
    fi
    readback="$(cat "$brightness_path" 2> /dev/null || echo "")"
    if [[ "$readback" =~ ^[0-9]+$ ]] && [ "${#readback}" -le 9 ] && [ $((10#$readback)) -eq "$intended" ]; then
        readback_ok=1
    fi
    if [ "$readback_ok" -ne 1 ]; then
        log_error "kbd backlight read-back '${readback:-unreadable}' != intended $intended after write; brightness NOT verified as restored, saved state and cleanup marker retained for retry."
        return 1
    fi
    log_info "Restored kbd backlight to $intended/$max after uninstall (daemon saved brightness)."
    return 0
}

# --- Stage 7 quiescence / original-state restore helpers (R73-04) -----
# _KBD_SCOPE_STATE is set by _kbd_scope_active_state on every call:
# active|inactive|unknown. _KBD_SCOPE_USER/_KBD_SCOPE_UID are set by
# _kbd_scope_user_bus when the (bound) user's bus directory exists.
# _KBD_BOUND_USER/_KBD_BOUND_UID are the deferred-restore identity
# resolved at binding time in _uninstall_keyboard_body (record
# owner > restore sidecar > cleanup sidecar; no evidence at all is
# an ambiguous refusal, never the current user);
# when set they take precedence over get_real_user in
# _kbd_scope_user_bus, so EVERY user-scope verb (probe, quiesce,
# required reload, Stage-8 restore) targets the originally bound
# user, never whoever happens to run a retry.
_KBD_SCOPE_STATE="unknown"
_KBD_SCOPE_USER=""
_KBD_SCOPE_UID=""
_KBD_BOUND_USER=""
_KBD_BOUND_UID=""

_kbd_scope_user_bus() {
    if [ -n "${_KBD_BOUND_USER:-}" ] || [ -n "${_KBD_BOUND_UID:-}" ]; then
        _KBD_SCOPE_USER="${_KBD_BOUND_USER:-}"
        _KBD_SCOPE_UID="${_KBD_BOUND_UID:-}"
        if [ -z "$_KBD_SCOPE_UID" ]; then
            _KBD_SCOPE_UID="$(id -u "$_KBD_SCOPE_USER" 2> /dev/null || echo "")"
        fi
    else
        _KBD_SCOPE_USER="$(get_real_user)"
        _KBD_SCOPE_UID=""
        if [ -z "$_KBD_SCOPE_USER" ] || [ "$_KBD_SCOPE_USER" = "root" ]; then
            return 1
        fi
        _KBD_SCOPE_UID="$(id -u "$_KBD_SCOPE_USER" 2> /dev/null || echo "")"
    fi
    if [ -z "$_KBD_SCOPE_USER" ] || [ "$_KBD_SCOPE_USER" = "root" ]; then
        return 1
    fi
    if ! [[ "$_KBD_SCOPE_UID" =~ ^[0-9]+$ ]]; then
        return 1
    fi
    [ -d "/run/user/$_KBD_SCOPE_UID" ] || return 1
    return 0
}

_kbd_scope_active_state() {
    # $1 = user|system. Read-only is-active probe (user: the same
    # sudo -u env form as the disable; system: plain systemctl).
    # rc 0+"active" => active; rc 3+"inactive" => inactive (loaded
    # but not running); rc 4+"inactive" => inactive too (systemd 259
    # absent-unit form — verified on host: is-active of a missing
    # unit prints "inactive" rc 4, not rc 3 and not a could-not-be-
    # found line); the exact could-not-be-found line => inactive
    # (unit absent, older releases); anything else (rc 3/rc 4 with
    # other tokens such as activating/deactivating/failed/garbage,
    # rc 0 non-"active", any other rc) => unknown, which callers
    # fail closed on: only "active" triggers the single stop in
    # _kbd_verify_scope_quiesced, and "failed" fails closed
    # deliberately. A user scope with no resolvable bound user or
    # no bus directory in the bound user's manager has no running
    # user instance by construction => inactive.
    local scope="$1" out="" probe_rc=0 uid=""
    _KBD_SCOPE_STATE="unknown"
    case "$scope" in
        user)
            if ! _kbd_scope_user_bus; then
                _KBD_SCOPE_STATE="inactive"
                return 0
            fi
            out="$(sudo -u "$_KBD_SCOPE_USER" XDG_RUNTIME_DIR="/run/user/$_KBD_SCOPE_UID" LC_ALL=C systemctl --user is-active c640-kbd-backlight-sync.service 2>&1)" || probe_rc=$?
            ;;
        system)
            out="$(LC_ALL=C systemctl is-active c640-kbd-backlight-sync.service 2>&1)" || probe_rc=$?
            ;;
        *)
            return 0
            ;;
    esac
    out="${out#"${out%%[![:space:]]*}"}"
    out="${out%"${out##*[![:space:]]}"}"
    if [ "$probe_rc" -eq 0 ] && [ "$out" = "active" ]; then
        _KBD_SCOPE_STATE="active"
    elif { [ "$probe_rc" -eq 3 ] || [ "$probe_rc" -eq 4 ]; } && [ "$out" = "inactive" ]; then
        _KBD_SCOPE_STATE="inactive"
    elif [ "$out" = "Unit c640-kbd-backlight-sync.service could not be found." ]; then
        _KBD_SCOPE_STATE="inactive"
    else
        _KBD_SCOPE_STATE="unknown"
    fi
    return 0
}

_kbd_scope_enabled_state() {
    # $1 = user|system. Read-only is-enabled probe (user: --global
    # exact form, system: plain systemctl, both forced LC_ALL=C
    # through `sudo env`): rc 0+"enabled" => enabled; rc
    # 1+"disabled" => disabled; anything else => unknown in
    # _KBD_SCOPE_STATE (reused, set on every call). Only the
    # verify-first Stage-8 path consumes this, and unknown there
    # falls through to the unconditional verb path.
    local scope="$1" out="" probe_rc=0
    _KBD_SCOPE_STATE="unknown"
    case "$scope" in
        user)
            out="$(sudo env LC_ALL=C systemctl --global is-enabled c640-kbd-backlight-sync.service 2>&1)" || probe_rc=$?
            ;;
        system)
            out="$(sudo env LC_ALL=C systemctl is-enabled c640-kbd-backlight-sync.service 2>&1)" || probe_rc=$?
            ;;
        *)
            return 0
            ;;
    esac
    out="${out#"${out%%[![:space:]]*}"}"
    out="${out%"${out##*[![:space:]]}"}"
    if [ "$probe_rc" -eq 0 ] && [ "$out" = "enabled" ]; then
        _KBD_SCOPE_STATE="enabled"
    elif [ "$probe_rc" -eq 1 ] && [ "$out" = "disabled" ]; then
        _KBD_SCOPE_STATE="disabled"
    else
        _KBD_SCOPE_STATE="unknown"
    fi
    return 0
}

_kbd_scope_stop_once() {
    # $1 = user|system: one best-effort stop attempt; rc is the
    # stop verb's own rc (callers re-verify regardless).
    local scope="$1" rc=0
    case "$scope" in
        user)
            if _kbd_scope_user_bus; then
                sudo -u "$_KBD_SCOPE_USER" XDG_RUNTIME_DIR="/run/user/$_KBD_SCOPE_UID" LC_ALL=C systemctl --user stop c640-kbd-backlight-sync.service > /dev/null 2>&1 || rc=$?
            fi
            ;;
        system)
            sudo env LC_ALL=C systemctl stop c640-kbd-backlight-sync.service > /dev/null 2>&1 || rc=$?
            ;;
    esac
    return "$rc"
}

_kbd_verify_scope_quiesced() {
    # $1 = user|system: rc 0 iff the scope is verified inactive.
    # An active scope gets exactly ONE stop attempt plus one
    # re-verify; still-active and inconclusive both rc 1.
    local scope="$1" stop_rc=0
    _kbd_scope_active_state "$scope"
    if [ "$_KBD_SCOPE_STATE" = "inactive" ]; then
        return 0
    fi
    if [ "$_KBD_SCOPE_STATE" = "active" ]; then
        _kbd_scope_stop_once "$scope" || stop_rc=$?
        if [ "$stop_rc" -ne 0 ]; then
            log_warn "Stop attempt for c640-kbd-backlight-sync.service ($scope scope) returned rc=$stop_rc; re-verifying state."
        fi
        _kbd_scope_active_state "$scope"
        if [ "$_KBD_SCOPE_STATE" = "inactive" ]; then
            return 0
        fi
    fi
    return 1
}

_kbd_quiesce_scope() {
    # $1 = user|system: quiesce this scope (user: --user stop where
    # the bus exists — never a per-user disable, which would destroy
    # a pre-existing per-user local enablement this installer never
    # captured or changed — then the required --global disable,
    # the only user-scope enablement the installer ever changed;
    # system: plain disable --now so a running system daemon is
    # actually stopped, not merely disenabled), then verify
    # inactivity. Stderr is captured with LC_ALL=C forced through
    # `sudo env` (a prefix on sudo does not survive env_reset) so
    # the verb-matched unit-absent exemption is locale-stable; an
    # absent unit only ever exempts the off-target verb for that
    # step. The stop exemption accepts rc 1 (older not-found form)
    # or rc 5 (systemd 259 not-loaded form, stop only — verified on
    # host); a disable exemption stays rc 1. A stop/disable failure
    # returns 1 here, before the --global disable below and before
    # any marker persist.
    # rc 1 = quiesce not proven; the caller aborts before any
    # marker persist or record rollback.
    local scope="$1" rc=0 err=""
    case "$scope" in
        user)
            if _kbd_scope_user_bus; then
                err="$(sudo -u "$_KBD_SCOPE_USER" XDG_RUNTIME_DIR="/run/user/$_KBD_SCOPE_UID" LC_ALL=C systemctl --user stop c640-kbd-backlight-sync.service 2>&1 > /dev/null)" || rc=$?
                if [ "$rc" -ne 0 ]; then
                    if { [ "$rc" -eq 1 ] || [ "$rc" -eq 5 ]; } && systemctl_stderr_unit_absent "c640-kbd-backlight-sync.service" "$err" "stop"; then
                        log_info "c640-kbd-backlight-sync.service (--user stop): unit does not exist; nothing for this scope to stop."
                    else
                        log_error "Failed to quiesce c640-kbd-backlight-sync.service (--user stop, rc=$rc); refusing to persist the cleanup marker or roll back records while the daemon may rewrite brightness/state."
                        return 1
                    fi
                fi
            fi
            rc=0
            err=""
            err="$(sudo env LC_ALL=C systemctl --global disable c640-kbd-backlight-sync.service 2>&1 > /dev/null)" || rc=$?
            if [ "$rc" -ne 0 ]; then
                if [ "$rc" -eq 1 ] && systemctl_stderr_unit_absent "c640-kbd-backlight-sync.service" "$err" "disable"; then
                    log_info "c640-kbd-backlight-sync.service (--global disable): unit does not exist; nothing for this scope to disable."
                else
                    log_error "Failed to quiesce c640-kbd-backlight-sync.service (--global disable, rc=$rc); refusing to persist the cleanup marker or roll back records while the daemon may rewrite brightness/state."
                    return 1
                fi
            fi
            ;;
        system)
            err="$(sudo env LC_ALL=C systemctl disable --now c640-kbd-backlight-sync.service 2>&1 > /dev/null)" || rc=$?
            if [ "$rc" -ne 0 ]; then
                if [ "$rc" -eq 1 ] && systemctl_stderr_unit_absent "c640-kbd-backlight-sync.service" "$err" "disable"; then
                    log_info "c640-kbd-backlight-sync.service (system disable): unit does not exist; nothing for this scope to disable."
                else
                    log_error "Failed to quiesce c640-kbd-backlight-sync.service (system disable --now, rc=$rc); refusing to persist the cleanup marker or roll back records while the daemon may rewrite brightness/state."
                    return 1
                fi
            fi
            ;;
        *)
            return 1
            ;;
    esac
    if ! _kbd_verify_scope_quiesced "$scope"; then
        log_error "Could not verify c640-kbd-backlight-sync.service ($scope scope) inactive after the quiesce disable/stop attempt; refusing to persist the cleanup marker or roll back records while the daemon may rewrite brightness/state."
        return 1
    fi
    return 0
}

_kbd_restore_backlight_orig() {
    # $1 = user|system $2 = was_enabled (0/1) $3 = was_active (0/1)
    # $4 = verify_first (0/1, default 0): when 1 (cleanup-done was
    # already present at entry, so a prior run may have started the
    # original service and crashed before consuming this record),
    # probe active+enabled first and return 0 with ZERO verbs on an
    # exact both-match with the original goal (the caller then
    # consumes the record). Any mismatch or unknown probe falls
    # through to the unconditional verb path below unchanged — an
    # active goal's verb is start, never stop, so fall-through can
    # never stop a goal-active service.
    # restore the ORIGINAL pre-install enable/active goal in
    # enable|disable-then-start|stop order against whatever unit
    # the file rollback left. The unit-absent exemption applies
    # per verb only when that verb's target is the off state and
    # the verb-matched stderr matches exactly (LC_ALL=C forced
    # through `sudo env`): rc 1 (enable/disable and older stop
    # forms) or, for stop only, rc 5 (systemd 259 not-loaded form).
    # A start failure is NEVER exempted: an absent unit cannot
    # achieve a was_active=1 start goal, so the record is retained.
    # An absent unit with an enabled/active original goal can never
    # be a success. No SERVICE_DST
    # pre-check: the systemctl verbs themselves are the probe.
    # rc 1 = goal not restored; the caller retains the record.
    local scope="$1" was_enabled="${2:-0}" was_active="${3:-0}" verify_first="${4:-0}"
    local verb1="" verb2="" rc=0 err="" absent_goal=0 verb=""
    local -a verbs=()
    if [ "$verify_first" = "1" ]; then
        local _vf_active="" _vf_enabled=""
        _kbd_scope_active_state "$scope"
        _vf_active="$_KBD_SCOPE_STATE"
        _kbd_scope_enabled_state "$scope"
        _vf_enabled="$_KBD_SCOPE_STATE"
        if { { [ "$_vf_active" = "active" ] && [ "$was_active" = "1" ]; } || { [ "$_vf_active" = "inactive" ] && [ "$was_active" = "0" ]; }; } && { { [ "$_vf_enabled" = "enabled" ] && [ "$was_enabled" = "1" ]; } || { [ "$_vf_enabled" = "disabled" ] && [ "$was_enabled" = "0" ]; }; }; then
            log_info "c640-kbd-backlight-sync.service ($scope scope) original state already reached (active=$_vf_active enabled=$_vf_enabled vs was_active=$was_active was_enabled=$was_enabled; cleanup already completed in a prior run); consuming the record with no verbs."
            return 0
        fi
        log_info "c640-kbd-backlight-sync.service ($scope scope) original state not yet verified (active=$_vf_active enabled=$_vf_enabled vs was_active=$was_active was_enabled=$was_enabled); restoring via verbs."
    fi
    if [ "$was_enabled" = "1" ]; then verb1="enable"; else verb1="disable"; fi
    if [ "$was_active" = "1" ]; then verb2="start"; else verb2="stop"; fi
    case "$scope" in
        user)
            rc=0
            err=""
            err="$(sudo env LC_ALL=C systemctl --global "$verb1" c640-kbd-backlight-sync.service 2>&1 > /dev/null)" || rc=$?
            if [ "$rc" -ne 0 ]; then
                if [ "$verb1" = "disable" ] && [ "$rc" -eq 1 ] && systemctl_stderr_unit_absent "c640-kbd-backlight-sync.service" "$err" "$verb1"; then
                    absent_goal=1
                    log_info "c640-kbd-backlight-sync.service original-state restore (--global $verb1): unit does not exist; disabled goal already achieved."
                else
                    log_error "Failed to restore the original c640-kbd-backlight-sync.service state (--global $verb1, rc=$rc); service record retained for retry."
                    return 1
                fi
            fi
            if _kbd_scope_user_bus; then
                rc=0
                err=""
                err="$(sudo -u "$_KBD_SCOPE_USER" XDG_RUNTIME_DIR="/run/user/$_KBD_SCOPE_UID" LC_ALL=C systemctl --user "$verb2" c640-kbd-backlight-sync.service 2>&1 > /dev/null)" || rc=$?
                if [ "$rc" -ne 0 ]; then
                    if [ "$verb2" = "stop" ] && { [ "$rc" -eq 1 ] || [ "$rc" -eq 5 ]; } && systemctl_stderr_unit_absent "c640-kbd-backlight-sync.service" "$err" "$verb2"; then
                        absent_goal=1
                        log_info "c640-kbd-backlight-sync.service original-state restore (--user $verb2): unit does not exist; stopped goal already achieved."
                    else
                        log_error "Failed to restore the original c640-kbd-backlight-sync.service state (--user $verb2, rc=$rc); service record retained for retry."
                        return 1
                    fi
                fi
            elif [ "$was_active" = "1" ]; then
                log_error "Cannot restore the original c640-kbd-backlight-sync.service active state: no user bus in the bound user's manager (${_KBD_BOUND_USER:-original user}, original was_active=1); service record retained for retry (rerun from a graphical session of the bound user)."
                return 1
            fi
            ;;
        system)
            verbs=("$verb1" "$verb2")
            for verb in "${verbs[@]}"; do
                rc=0
                err=""
                err="$(sudo env LC_ALL=C systemctl "$verb" c640-kbd-backlight-sync.service 2>&1 > /dev/null)" || rc=$?
                if [ "$rc" -ne 0 ]; then
                    if { [ "$verb" = "disable" ] || [ "$verb" = "stop" ]; } && { [ "$rc" -eq 1 ] || { [ "$verb" = "stop" ] && [ "$rc" -eq 5 ]; }; } && systemctl_stderr_unit_absent "c640-kbd-backlight-sync.service" "$err" "$verb"; then
                        absent_goal=1
                        log_info "c640-kbd-backlight-sync.service original-state restore ($verb): unit does not exist; original $verb state already achieved."
                    else
                        log_error "Failed to restore the original c640-kbd-backlight-sync.service state ($verb, rc=$rc); service record retained for retry."
                        return 1
                    fi
                fi
            done
            ;;
        *)
            return 1
            ;;
    esac
    if [ "$absent_goal" -eq 1 ] && { [ "$was_enabled" != "0" ] || [ "$was_active" != "0" ]; }; then
        log_error "Original c640-kbd-backlight-sync.service state was enabled/active (was_enabled=$was_enabled was_active=$was_active) but the unit is absent; its original state cannot be restored from nothing. Service record retained for retry (redeploy the original unit file, then retry uninstall)."
        return 1
    fi
    return 0
}

_uninstall_keyboard_body() {
    log_section "Uninstalling Keyboard Top-Row hwdb Mapping & Backlight Sync"

    # Fail closed before any service/group side effect. _keyd_managed_by_us()
    # (below) calls `systemctl disable --now keyd` BEFORE rollback_component(),
    # and both it and _normalize_keyd_link_manifest_component() would otherwise
    # trust a schema-invalid manifest (e.g. was_enabled="false" is truthy in
    # Python).
    # shellcheck disable=SC2154 # MANIFEST_FILE is defined in lib/backup.sh
    if [ -f "$MANIFEST_FILE" ] && ! manifest_load; then
        log_error "Manifest at $MANIFEST_FILE is corrupt/invalid; refusing to change service/group state during uninstall"
        return 1
    fi

    # The deferred-restore identity is re-resolved from durable
    # evidence on every invocation (binding resolution below);
    # never inherit a previous call's binding in this shell.
    _KBD_BOUND_USER=""
    _KBD_BOUND_UID=""

    # Backfill the component on legacy (v1.0) KEYD_LINK records BEFORE any
    # rollback/placeholder decision. install_keyd_step() only normalizes while
    # the symlink is still present; an earlier install may already have removed
    # it, leaving a component-less record that neither
    # _prepare_keyd_link_for_rollback() nor rollback_component("keyboard") can
    # see. Doing it here is a no-op when no such record exists, and DRY_RUN
    # only logs, so no existing uninstall behaviour changes. It runs BEFORE
    # the ownership probe because a backfilled legacy record IS keyboard
    # ownership evidence the probe must be able to see.
    _normalize_keyd_link_manifest_component

    # Scoped-B (A-m7): _normalize_keyd_link_manifest_component() returns 0 on
    # EVERY failure by design, so a failed backfill is invisible above.
    # Whenever ANY component-less legacy KEYD_LINK record remains, it is
    # invisible to the placeholder/rollback helpers and would strand its
    # symlink restore (and, when it is the sole keyboard evidence, the
    # probe below would additionally no-op rc 0, stranding hwdb/backlight
    # state). Refuse BEFORE any side effect instead; the record is
    # retained for retry. DRY_RUN is exempt here — it previews the
    # would-be backfill in the probe's absent branch below.
    if [ "${DRY_RUN:-0}" != "1" ] && [ "$(_keyd_legacy_link_pending)" = "1" ]; then
        log_error "Legacy $KEYD_LINK manifest record exists but its component backfill failed; refusing to uninstall (no side effects performed) — record retained for retry; if the failure persists, backfill component=keyboard manually or remove the record (see docs/UNINSTALL.md)."
        return 1
    fi

    # Ownership gate (#55): a missing manifest, or a valid manifest with
    # no keyboard records, means this project never installed the keyboard
    # component — a no-op (no backlight-service disable, no brightness or
    # state-file changes). Corrupt state already returned 1 above.
    local kbd_probe_rc=0 orphan_sidecar=0 orphan_restore_sidecar=0
    local _kbd_sidecar_probe="" _kbd_restore_probe=""
    _kbd_sidecar_probe="$(_kbd_backlight_cleanup_file)"
    if [ -e "$_kbd_sidecar_probe" ] || [ -L "$_kbd_sidecar_probe" ]; then
        orphan_sidecar=1
    fi
    _kbd_restore_probe="$(_kbd_backlight_restore_file)"
    if [ -e "$_kbd_restore_probe" ] || [ -L "$_kbd_restore_probe" ]; then
        orphan_restore_sidecar=1
    fi
    manifest_component_state "keyboard" || kbd_probe_rc=$?
    case "$kbd_probe_rc" in
        0) ;;
        1)
            if { [ "$orphan_sidecar" -eq 1 ] || [ "$orphan_restore_sidecar" -eq 1 ]; } && [ "$(_keyd_legacy_link_pending)" != "1" ]; then
                # Orphaned pending-cleanup and/or pending-restore
                # sidecar (a consume step lost its action first, or
                # the manifest records are fully drained): do NOT
                # no-op. Fall through so the uid gate, binding
                # resolution, gate-2 quiesce re-verify and the
                # consume-last stage finish the orphaned evidence.
                log_info "Keyboard component has no manifest records, but a pending kbd backlight cleanup/restore sidecar exists; proceeding to finish the orphaned cleanup/restore."
            elif [ "${DRY_RUN:-0}" = "1" ] && [ "$(_keyd_legacy_link_pending)" = "1" ]; then
                # A-m7 DRY_RUN: the backfill above only logged, so the probe
                # cannot see the legacy record — but a real run would
                # backfill and then track it. Preview that tracked flow
                # (everything below is log-only in DRY_RUN: the service
                # gate is manifest-service-record based, rollback and
                # group removal return before any lock/mutation, and the
                # placeholder helper, hwdb/udev and brightness cleanup
                # all stay in their dry branches) instead of no-oping.
                log_dryrun "Would backfill component=keyboard on legacy $KEYD_LINK record and proceed with the tracked uninstall preview"
            else
                log_info "Keyboard component was not installed by this project; nothing to do (no keyboard records in the manifest)."
                return 0
            fi
            ;;
        *)
            log_error "Manifest at $MANIFEST_FILE is corrupt/invalid; refusing to change service/group state during uninstall (no side effects performed)."
            return 1
            ;;
    esac

    # Stage 6c (R73-04) evidence probes — ALL read-only and ALL before
    # rollback_component(): rollback consumes the very daemon/service
    # file records and service records read here, so probing afterwards
    # would flip owned->false on a successful rollback. The captured
    # booleans gate the disables below and the brightness/state cleanup
    # after rollback. A corrupt probe (rc 2) aborts before ANY disable.
    local backlight_user_rc=0 backlight_system_rc=0 daemon_file_rc=0 service_file_rc=0
    manifest_has_service "c640-kbd-backlight-sync.service" "keyboard" "user" || backlight_user_rc=$?
    manifest_has_service "c640-kbd-backlight-sync.service" "keyboard" "system" || backlight_system_rc=$?
    manifest_has_target "$DAEMON_DST" "keyboard" || daemon_file_rc=$?
    manifest_has_target "$SERVICE_DST" "keyboard" || service_file_rc=$?
    if [ "$backlight_user_rc" -gt 1 ] || [ "$backlight_system_rc" -gt 1 ] || [ "$daemon_file_rc" -gt 1 ] || [ "$service_file_rc" -gt 1 ]; then
        log_error "Manifest at $MANIFEST_FILE is corrupt/invalid; refusing to change backlight service state during uninstall (no side effects performed)."
        return 1
    fi
    local backlight_owned=0
    if [ "$backlight_user_rc" -eq 0 ] && [ "$daemon_file_rc" -eq 0 ] && [ "$service_file_rc" -eq 0 ]; then
        backlight_owned=1
    fi

    # Original-state capture (Stage 7): for each scope WITH a
    # service record, capture the recorded was_enabled/was_active
    # pair BEFORE the deferred rollback can be tempted to restore
    # it early. A failed capture on a matched record (rc 1 or
    # corrupt rc 2) aborts rc 1 with zero side effects: without a
    # trustworthy original goal the deferred restore stage could
    # not be proven later. svc_deferred_owed remembers that a
    # service record existed at entry (the restore-only retry after
    # the cleanup marker was consumed re-derives it the same way).
    local svc_deferred_owed=0
    local _orig_rc=0 _orig_out=""
    # Per-scope original was_active captured at entry: the required
    # daemon-reload stage needs it to decide the no-bus user case
    # (was_active=1 with no bound-user manager is a reload failure;
    # was_active=0 is vacuously fine), so it must be retained here
    # rather than discarded after the regex validation.
    local _orig_user_active=0 _orig_system_active=0
    if [ "$backlight_user_rc" -eq 0 ]; then
        svc_deferred_owed=1
        _orig_rc=0
        _orig_out="$(manifest_service_state "c640-kbd-backlight-sync.service" "keyboard" "user")" || _orig_rc=$?
        if [ "$_orig_rc" -ne 0 ] || ! [[ "$_orig_out" =~ ^([01])\ ([01])$ ]]; then
            log_error "Could not capture the original user-scope state of c640-kbd-backlight-sync.service (rc=$_orig_rc); refusing to change backlight service state during uninstall (no side effects performed, records retained)."
            return 1
        fi
        _orig_user_active="${BASH_REMATCH[2]}"
    fi
    if [ "$backlight_system_rc" -eq 0 ]; then
        svc_deferred_owed=1
        _orig_rc=0
        _orig_out="$(manifest_service_state "c640-kbd-backlight-sync.service" "keyboard" "system")" || _orig_rc=$?
        if [ "$_orig_rc" -ne 0 ] || ! [[ "$_orig_out" =~ ^([01])\ ([01])$ ]]; then
            log_error "Could not capture the original system-scope state of c640-kbd-backlight-sync.service (rc=$_orig_rc); refusing to change backlight service state during uninstall (no side effects performed, records retained)."
            return 1
        fi
        _orig_system_active="${BASH_REMATCH[2]}"
    fi

    # Durable cleanup marker (R73-04 Stage 7): brightness/state
    # cleanup stays retryable even when a partial rollback consumes
    # the backlight evidence records while an unrelated record
    # (e.g. hwdb) fails — on the next run the probes above read
    # owned=0, but the retained marker still owes the cleanup. A
    # manifest drained to this actions[] entry alone still reads
    # tracked via manifest_component_state, so the retry reaches
    # here. Corrupt (rc 2) fails closed before any side effect.
    local cleanup_marker_rc=0 cleanup_marker_present=0 cleanup_owed=0 cleanup_owed_at_entry=0
    manifest_has_action "keyboard" "kbd-backlight-cleanup" || cleanup_marker_rc=$?
    if [ "$cleanup_marker_rc" -gt 1 ]; then
        log_error "Manifest at $MANIFEST_FILE is corrupt/invalid; refusing to change kbd backlight cleanup state during uninstall (no side effects performed)."
        return 1
    fi
    if [ "$cleanup_marker_rc" -eq 0 ]; then
        cleanup_marker_present=1
    fi
    if [ "$backlight_owned" -eq 1 ] || [ "$cleanup_marker_present" -eq 1 ] || [ "$orphan_sidecar" -eq 1 ]; then
        cleanup_owed_at_entry=1
        cleanup_owed=1
    fi

    # Durable restore marker (Stage 6): the deferred original-service
    # restore is owed when a user/system service record exists at
    # entry OR this marker is already present from a previous run
    # (the marker-only tail after Stage 8 consumed the service
    # records, or after a crash in the final consume, must still
    # proceed to the consume-last stage without quiesce — the
    # per-scope skips there handle the absent records). The marker
    # is minted at the same pre-rollback mint point as the cleanup
    # marker whenever a deferred restore is owed, EVEN when
    # cleanup_owed=0. Corrupt (rc 2) fails closed before any
    # disable.
    local restore_marker_rc=0 restore_marker_present=0
    manifest_has_action "keyboard" "kbd-backlight-service-restore" || restore_marker_rc=$?
    if [ "$restore_marker_rc" -gt 1 ]; then
        log_error "Manifest at $MANIFEST_FILE is corrupt/invalid; refusing to change kbd backlight service-restore state during uninstall (no side effects performed)."
        return 1
    fi
    if [ "$restore_marker_rc" -eq 0 ]; then
        restore_marker_present=1
        svc_deferred_owed=1
    fi

    # Durable cleanup-completed marker (R73-04A): minted by gate-2
    # in a prior run immediately after the brightness restore AND
    # the state cleanup both verified, BEFORE the original service
    # was restarted. Its presence at entry means cleanup already
    # completed and the restored original service may own live
    # runtime state again: cleanup_owed is therefore masked to 0
    # (no mint, no gate-2 replay, no gate-1 quiesce), while
    # cleanup_owed_at_entry above keeps the pre-mask snapshot for
    # final-consume eligibility. cleanup_done_present is the
    # mutable form (set again only after a verified in-run mint);
    # the done marker alone never binds the deferred restore
    # (binding trigger unchanged) and is not a cleanup source.
    # Corrupt (rc > 1) fails closed before any disable.
    local cleanup_done_rc=0 cleanup_done_at_entry=0 cleanup_done_present=0
    manifest_has_action "keyboard" "kbd-backlight-cleanup-done" || cleanup_done_rc=$?
    if [ "$cleanup_done_rc" -gt 1 ]; then
        log_error "Manifest at $MANIFEST_FILE is corrupt/invalid; refusing to change kbd backlight cleanup state during uninstall (no side effects performed)."
        return 1
    fi
    if [ "$cleanup_done_rc" -eq 0 ]; then
        cleanup_done_at_entry=1
        cleanup_done_present=1
        cleanup_owed=0
    fi

    # UID GATE (Stage 7, BEFORE any disable): a pending cleanup
    # (marker present OR sidecar exists, including an orphaned
    # sidecar) is bound to the uid captured in the sidecar. An
    # invalid/legacy sidecar, an unresolvable current user, or a
    # uid mismatch refuses rc 1 with zero side effects — retrying
    # under a different real user must never target that user's
    # /run/user state with another user's saved value. Carve-out:
    # a marker without a sidecar binds to the current user (the
    # state files have not been deleted in that seam yet) and only
    # warns. DRY_RUN logs a would-refuse and previews on at rc 0.
    local cleanup_bound_uid="" sidecar_path="" sidecar_exists=0
    sidecar_path="$(_kbd_backlight_cleanup_file)"
    if [ -e "$sidecar_path" ] || [ -L "$sidecar_path" ]; then
        sidecar_exists=1
    fi
    if [ "$cleanup_marker_present" -eq 1 ] || [ "$sidecar_exists" -eq 1 ]; then
        local _gate_current_uid="" _gate_current_rc=0 _gate_evidence="" _gate_evidence_rc=0
        _gate_current_uid="$(_kbd_current_uid)" || _gate_current_rc=$?
        if [ "$sidecar_exists" -eq 1 ]; then
            _gate_evidence="$(_kbd_cleanup_evidence_from_sidecar)" || _gate_evidence_rc=$?
            if [ "$_gate_evidence_rc" -ne 0 ]; then
                if [ "${DRY_RUN:-0}" = "1" ]; then
                    log_dryrun "Would REFUSE the uninstall: pending kbd backlight cleanup sidecar $sidecar_path is invalid/legacy (not exactly 'saved=<token> uid=<uid>'); inspect/remove the sidecar manually (verify the saved value manually, remove sidecar+marker, then rerun)"
                else
                    log_error "Pending kbd backlight cleanup sidecar $sidecar_path is invalid/legacy (not exactly 'saved=<token> uid=<uid>' in a single-line regular non-symlink file); refusing to uninstall with no side effects (evidence retained) — inspect/remove the sidecar manually (verify the saved value manually, remove the sidecar plus the kbd-backlight-cleanup marker, then rerun uninstall)."
                    return 1
                fi
            elif [ "$_gate_current_rc" -ne 0 ] || [ "${_gate_evidence##* }" != "$_gate_current_uid" ]; then
                if [ "${DRY_RUN:-0}" = "1" ]; then
                    log_dryrun "Would REFUSE the uninstall: pending kbd backlight cleanup is bound to uid ${_gate_evidence##* } but the current real user resolves to '${_gate_current_uid:-unresolvable}'; rerun as the original user"
                else
                    log_error "Pending kbd backlight cleanup is bound to uid ${_gate_evidence##* } (sidecar $sidecar_path) but the current real user resolves to '${_gate_current_uid:-unresolvable}'; refusing to uninstall with no side effects (evidence retained) — rerun the uninstall as the original user who captured it (e.g. sudo ./keyboard/install-keyboard.sh --uninstall from that account)."
                    return 1
                fi
            else
                cleanup_bound_uid="${_gate_evidence##* }"
            fi
        else
            # Marker present, sidecar absent: bind to the current user.
            if [ "$_gate_current_rc" -ne 0 ]; then
                if [ "${DRY_RUN:-0}" = "1" ]; then
                    log_dryrun "Would REFUSE the uninstall: pending kbd-backlight-cleanup marker exists but the current real user uid is unresolvable, so the cleanup cannot be bound; rerun as the original user"
                else
                    log_error "Pending kbd-backlight-cleanup marker exists but the current real user uid is unresolvable; refusing to uninstall with no side effects (evidence retained) — rerun the uninstall as the original user who captured the cleanup."
                    return 1
                fi
            else
                cleanup_bound_uid="$_gate_current_uid"
                log_warn "Pending kbd-backlight-cleanup marker exists without a saved-brightness sidecar; binding this cleanup to the current user uid $cleanup_bound_uid (a new sidecar is captured before rollback)."
            fi
        fi
    fi

    # BINDING RESOLUTION (Stage 6, AFTER the uid gate above and
    # BEFORE gate-1 quiesce): the deferred original-service restore
    # is bound to ONE user identity for the whole uninstall.
    # Resolution runs only when a user-scope service record exists
    # at entry or the restore marker is present. Sources, in
    # priority order: record owner (manifest_service_owner) >
    # restore sidecar > cleanup sidecar uid. EVERY present source
    # must agree and, for owner/sidecar bindings, the current user
    # must match; any disagreement, a corrupt/partial owner probe,
    # an invalid restore sidecar, or no evidence at all is
    # ambiguous rc 1 with ZERO mutations — never derive the user
    # from the current invoker. Single-user policy (R73-04B): the
    # backlight lifecycle is install/reinstall/uninstall as the
    # record owner (the install owner gate enforces it), so intact
    # daemon/service FILE records are not ownership evidence and
    # never bind a legacy unbound record to whoever happens to
    # retry — the operator must first verify the original user and
    # annotate the record (see the recovery diagnostic below; a
    # root-created record annotates 0/"root"). The single exception
    # is the marker-only tail: marker present but every service
    # record and all cleanup evidence already consumed, which
    # proceeds unbound (no quiesce/reload/restore verbs remain) to
    # drain in the consume-last stage. DRY_RUN logs a would-refuse
    # and previews on, mirroring the uid gate above.
    local _bind_needed=0 _bind_uid="" _bind_user="" _bind_source=""
    local _bind_current_uid="" _bind_current_rc=0
    local _bind_owner_rc=1 _bind_owner_uid="" _bind_owner_user="" _bind_owner_out=""
    local _bind_restore_exists=0 _bind_restore_rc=0 _bind_r_scopes="" _bind_r_uid="" _bind_r_user=""
    local _bind_cleanup_uid="" _bind_error="" _bind_mismatch=0 _bind_resolved_uid=""
    local _bind_restore_path=""
    _bind_restore_path="$(_kbd_backlight_restore_file)"
    if [ -e "$_bind_restore_path" ] || [ -L "$_bind_restore_path" ]; then
        _bind_restore_exists=1
    fi
    if [ "$backlight_user_rc" -eq 0 ] || [ "$restore_marker_present" -eq 1 ]; then
        _bind_needed=1
    fi
    if [ "$_bind_needed" -eq 1 ]; then
        _bind_current_uid="$(_kbd_current_uid)" || _bind_current_rc=$?
        if [ "$backlight_user_rc" -eq 0 ]; then
            _bind_owner_rc=0
            _bind_owner_out="$(manifest_service_owner "c640-kbd-backlight-sync.service" "keyboard" "user")" || _bind_owner_rc=$?
            if [ "$_bind_owner_rc" -eq 0 ]; then
                read -r _bind_owner_uid _bind_owner_user <<< "$_bind_owner_out"
            fi
        fi
        if [ "$sidecar_exists" -eq 1 ]; then
            local _bind_cleanup_evidence="" _bind_cleanup_e_rc=0
            _bind_cleanup_evidence="$(_kbd_cleanup_evidence_from_sidecar)" || _bind_cleanup_e_rc=$?
            if [ "$_bind_cleanup_e_rc" -eq 0 ]; then
                _bind_cleanup_uid="${_bind_cleanup_evidence##* }"
            fi
        fi
        if [ "$_bind_restore_exists" -eq 1 ]; then
            local _bind_restore_evidence=""
            _bind_restore_evidence="$(_kbd_restore_evidence_from_sidecar)" || _bind_restore_rc=$?
            if [ "$_bind_restore_rc" -eq 0 ]; then
                read -r _bind_r_scopes _bind_r_uid _bind_r_user <<< "$_bind_restore_evidence"
            fi
        fi
        if [ "$backlight_user_rc" -eq 0 ] && [ "$_bind_owner_rc" -eq 2 ]; then
            _bind_error="the user-scope service record owner probe is corrupt or partial (manifest_service_owner rc=2)"
        elif [ "$_bind_restore_exists" -eq 1 ] && [ "$_bind_restore_rc" -ne 0 ]; then
            _bind_error="the pending kbd-backlight-restore sidecar $_bind_restore_path is invalid"
        elif [ "$_bind_owner_rc" -eq 0 ]; then
            _bind_uid="$_bind_owner_uid"
            _bind_user="$_bind_owner_user"
            _bind_source="record owner"
            _bind_resolved_uid="$(id -u "$_bind_owner_user" 2> /dev/null || echo "")"
            if [ "$_bind_current_rc" -ne 0 ] || [ "$_bind_current_uid" != "$_bind_uid" ] || [ "$_bind_resolved_uid" != "$_bind_uid" ]; then
                _bind_mismatch=1
                _bind_error="record owner uid $_bind_uid ($_bind_owner_user) does not match the current real user ('${_bind_current_uid:-unresolvable}', id -u $_bind_owner_user='${_bind_resolved_uid:-unresolvable}')"
            fi
        elif [ "$_bind_restore_exists" -eq 1 ]; then
            _bind_uid="$_bind_r_uid"
            _bind_user="$_bind_r_user"
            _bind_source="restore sidecar"
            if [ "$backlight_user_rc" -eq 0 ]; then
                case "$_bind_r_scopes" in
                    user | user,system) ;;
                    *) _bind_error="restore sidecar scopes '$_bind_r_scopes' do not include the user scope still recorded in the manifest" ;;
                esac
                if [ -z "$_bind_error" ]; then
                    _bind_resolved_uid="$(id -u "$_bind_user" 2> /dev/null || echo "")"
                    if [ "$_bind_current_rc" -ne 0 ] || [ "$_bind_current_uid" != "$_bind_uid" ]; then
                        _bind_mismatch=1
                        _bind_error="restore sidecar uid $_bind_uid ($_bind_user) does not match the current real user ('${_bind_current_uid:-unresolvable}')"
                    elif [[ "$_bind_resolved_uid" =~ ^[0-9]+$ ]] && [ "$_bind_resolved_uid" != "$_bind_uid" ]; then
                        _bind_mismatch=1
                        _bind_error="id -u $_bind_user resolves to $_bind_resolved_uid, not the restore sidecar uid $_bind_uid"
                    fi
                fi
            fi
        elif [ -n "$_bind_cleanup_uid" ]; then
            _bind_uid="$_bind_cleanup_uid"
            _bind_source="cleanup sidecar"
            if [ "$_bind_current_rc" -ne 0 ] || [ "$_bind_current_uid" != "$_bind_uid" ]; then
                _bind_mismatch=1
                _bind_error="cleanup sidecar uid $_bind_uid does not match the current real user ('${_bind_current_uid:-unresolvable}')"
            else
                _bind_user="$(get_real_user)"
            fi
        elif [ "$backlight_user_rc" -ne 0 ] && [ "$restore_marker_present" -eq 1 ] && [ "$cleanup_marker_present" -ne 1 ] && [ "$sidecar_exists" -ne 1 ] && [ "$_bind_restore_exists" -ne 1 ]; then
            _bind_needed=0
            log_warn "kbd-backlight-service-restore marker remains after its service records and cleanup evidence were consumed; proceeding unbound to drain it in the consume-last stage."
        else
            _bind_error="no trustworthy binding evidence (no record owner and no valid restore/cleanup sidecar)"
        fi
        if [ -z "$_bind_error" ] && [ -n "$_bind_uid" ] && [ "$_bind_uid" != "none" ]; then
            if [ -n "$_bind_cleanup_uid" ] && [ "$_bind_cleanup_uid" != "$_bind_uid" ]; then
                _bind_error="evidence sources disagree: cleanup sidecar uid $_bind_cleanup_uid != $_bind_source uid $_bind_uid"
            elif [ -n "$cleanup_bound_uid" ] && [ "$cleanup_bound_uid" != "$_bind_uid" ]; then
                _bind_error="evidence sources disagree: cleanup bound uid $cleanup_bound_uid != restore bound uid $_bind_uid"
            elif [ "$_bind_owner_rc" -eq 0 ] && [ "$_bind_restore_exists" -eq 1 ] && { [ "$_bind_r_uid" != "$_bind_owner_uid" ] || [ "$_bind_r_user" != "$_bind_owner_user" ]; }; then
                _bind_error="evidence sources disagree: restore sidecar uid/user ($_bind_r_uid/$_bind_r_user) != record owner ($_bind_owner_uid/$_bind_owner_user)"
            fi
        fi
        if [ -n "$_bind_error" ]; then
            if [ "${DRY_RUN:-0}" = "1" ]; then
                log_dryrun "Would REFUSE the uninstall: ambiguous deferred kbd backlight restore binding ($_bind_error); zero service mutations would occur — legacy recovery: verify the original user, then annotate the user-scope record with \"owner_uid\":<int>,\"owner_user\":\"<name>\" or remove the stale kbd-backlight-service-restore marker and kbd-backlight-restore-pending sidecar, then rerun"
            else
                if [ "$_bind_mismatch" -eq 1 ]; then
                    log_error "Deferred kbd backlight restore is bound to uid ${_bind_uid:-unknown} (${_bind_user:-unknown user}) via $_bind_source, but $_bind_error; refusing to uninstall with no side effects (evidence and records retained) — rerun the uninstall as the original user who installed it (e.g. sudo ./keyboard/install-keyboard.sh --uninstall from that account)."
                else
                    log_error "Ambiguous deferred kbd backlight restore binding: $_bind_error; refusing to uninstall with no side effects (evidence and records retained). Legacy recovery (no env override): verify the original user who installed the keyboard backlight service, then either annotate the user-scope c640-kbd-backlight-sync.service manifest record with \"owner_uid\":<int>,\"owner_user\":\"<name>\" (validator-legal) and rerun as that user, or remove the stale kbd-backlight-service-restore marker and the kbd-backlight-restore-pending sidecar (only if no deferred restore is genuinely owed) and rerun uninstall. Never rebind by assuming the current invoker."
                fi
                return 1
            fi
        elif [ "$_bind_needed" -eq 1 ] && [ -n "$_bind_uid" ] && [ "$_bind_uid" != "none" ]; then
            _KBD_BOUND_UID="$_bind_uid"
            _KBD_BOUND_USER="$_bind_user"
            log_info "Deferred kbd backlight restore bound to user ${_bind_user:-unknown} (uid $_bind_uid) via $_bind_source."
        fi
    fi

    # QUIESCE gate-1 (Stage 7, replacing the warn-only disables):
    # before rollback, per scope WITH that scope's project service
    # record, quiesce and VERIFY the daemon is inactive. The
    # user-scope record gates both the --user stop (stops the
    # running daemon for the real user, only where the bus exists,
    # leaving per-user local enablement untouched — the installer
    # only ever changed global enablement) and the --global
    # disable (an absent bus is vacuously inactive but the
    # --global disable rc is still required); a system-scope
    # record gates the plain system disable --now (a running
    # system daemon is actually stopped, not merely disenabled).
    # A foreign same-name unit in any scope has no record and is
    # left untouched. Any stop/disable failure or an unverified
    # still-active scope ABORTS rc 1 before the marker
    # persist below and before rollback: a pre-existing marker is
    # retained, nothing is consumed, and the retry re-runs the
    # idempotent quiesce.
    # Cleanup-done at entry skips ONLY the backlight quiesce calls
    # below (quiesced flags stay 0, so gate-2 does no stop attempts
    # either): cleanup already verified in a prior run and the
    # original service may legitimately be running again. Rollback,
    # group removal, the required reload and the keyd managed check
    # after this block are RETAINED on the done path.
    local quiesced_user=0 quiesced_system=0
    if [ "${DRY_RUN:-0}" != "1" ]; then
        if [ "$cleanup_done_at_entry" -eq 1 ]; then
            log_info "Skipping kbd backlight quiesce (gate-1): kbd-backlight-cleanup-done already present at entry (cleanup completed in a prior run; the restored original service may own live state, so no backlight disable/stop is attempted)."
        else
            if [ "$backlight_user_rc" -eq 0 ]; then
                if _kbd_quiesce_scope "user"; then
                    quiesced_user=1
                else
                    log_error "Uninstall incomplete; retained state will be retried (see FAIL/WARN lines above)."
                    return 1
                fi
            else
                log_info "Leaving c640-kbd-backlight-sync.service untouched in user/global scopes (no keyboard user-scope service record in the manifest; not managed by this project)."
            fi
            if [ "$backlight_system_rc" -eq 0 ]; then
                if _kbd_quiesce_scope "system"; then
                    quiesced_system=1
                else
                    log_error "Uninstall incomplete; retained state will be retried (see FAIL/WARN lines above)."
                    return 1
                fi
            else
                log_info "Leaving c640-kbd-backlight-sync.service untouched in system scope (no keyboard system-scope service record in the manifest; not managed by this project)."
            fi
        fi
        # Only disable keyd when the manifest explicitly records it as a
        # keyboard service installed by this project. File/symlink existence
        # is NOT ownership: a user-installed keyd with an identically named
        # cros.conf must be left running. This check must stay BEFORE
        # _prepare_keyd_link_for_rollback()/rollback_component("keyboard"):
        # rollback_component("keyboard") is what consumes (and clears) the
        # service record, while _prepare_keyd_link_for_rollback() only touches
        # the file record / placeholder.
        if systemctl is-active --quiet keyd 2> /dev/null || systemctl is-enabled --quiet keyd 2> /dev/null; then
            local keyd_managed
            keyd_managed="$(_keyd_managed_by_us)"
            if [ "$keyd_managed" = "1" ]; then
                sudo systemctl disable --now keyd 2> /dev/null || true
                log_info "Disabled project-managed keyd service (rollback will restore its original state)"
            else
                log_info "keyd is active/enabled but has no keyboard service record in the manifest; leaving it untouched (not managed by this project)"
            fi
        fi
    else
        if [ "$cleanup_done_at_entry" -eq 1 ]; then
            log_dryrun "Would skip kbd backlight quiesce (gate-1): kbd-backlight-cleanup-done already present at entry (cleanup already completed; no backlight disable/stop would run in any scope, quiesced flags stay 0)"
            log_dryrun "Would leave c640-kbd-backlight-sync.service untouched in user/global and system scopes for quiesce (cleanup-done at entry; rollback, group removal and the required reload per retained records still preview below)"
        elif [ "$backlight_user_rc" -eq 0 ]; then
            quiesced_user=1
            log_dryrun "Would quiesce user service: c640-kbd-backlight-sync.service (--user stop where the bus exists plus --global disable, then verify inactive; project user-scope record present)"
            log_dryrun "Would disable user service: c640-kbd-backlight-sync.service (--global disable plus --user stop where the bus exists; per-user local enablement untouched, project user-scope record present)"
        else
            log_dryrun "Would leave c640-kbd-backlight-sync.service untouched in user/global scopes (no project user-scope record)"
        fi
        if [ "$cleanup_done_at_entry" -eq 1 ]; then
            :
        elif [ "$backlight_system_rc" -eq 0 ]; then
            quiesced_system=1
            log_dryrun "Would quiesce system-scope service: c640-kbd-backlight-sync.service (disable --now, then verify inactive; project system-scope record present)"
            log_dryrun "Would disable system service: c640-kbd-backlight-sync.service (disable --now, project system-scope record present)"
        else
            log_dryrun "Would leave c640-kbd-backlight-sync.service untouched in system scope (no project system-scope record)"
        fi
        # Keep DRY_RUN consistent with the real path without touching
        # systemctl: the manifest service record is the only ownership proof.
        local keyd_managed_dryrun
        keyd_managed_dryrun="$(_keyd_managed_by_us)"
        if [ "$keyd_managed_dryrun" = "1" ]; then
            log_dryrun "Would disable project-managed keyd service (if active/enabled)"
        else
            log_dryrun "Would leave keyd service untouched (no keyboard service record in manifest)"
        fi
    fi

    # Persist AFTER the scoped disables above (the daemon is stopped,
    # so the state files hold their final saved value) and BEFORE
    # _prepare_keyd_link_for_rollback()/rollback_component() can
    # consume the records that prove ownership, in this order:
    # cleanup sidecar (first-wins, never overwritten by a later
    # reading) -> cleanup marker -> restore sidecar -> restore
    # marker. The restore evidence is minted whenever a deferred
    # service restore is owed (a user/system service record at
    # entry), EVEN when cleanup_owed=0, and binds the scopes and the
    # user resolved above. A crash between writes leaves every
    # record untouched and the retry completes the rest (the
    # writers are first-wins idempotent); any write failure aborts
    # rc 1 here with nothing consumed (the disables are idempotent
    # and rollback restores the recorded service state on the
    # retry). DRY_RUN previews only: manifest_add_action is a no-op
    # logger there and the sidecar writers must not run at all.
    local restore_mint_needed=0
    if { [ "$backlight_user_rc" -eq 0 ] || [ "$backlight_system_rc" -eq 0 ]; } && [ "$restore_marker_present" -ne 1 ]; then
        restore_mint_needed=1
    fi
    if [ "${DRY_RUN:-0}" = "1" ]; then
        if [ "$cleanup_done_at_entry" -eq 1 ]; then
            log_dryrun "Would use the pending kbd-backlight-cleanup-done marker (pending cleanup-done, no replay of brightness/state cleanup); no marker/saved-value or brightness write in dry-run"
        elif [ "$cleanup_owed" -eq 1 ]; then
            if [ "$cleanup_marker_present" -eq 1 ]; then
                log_dryrun "Would use the pending kbd-backlight-cleanup marker and its saved brightness (only if valid) after rollback; no marker/saved-value or brightness write in dry-run"
            else
                log_dryrun "Would persist the kbd-backlight-cleanup marker and the daemon-saved brightness (if valid) before rollback, then restore brightness only from that valid saved value (no half-max heuristic); no writes in dry-run"
            fi
        fi
        if [ "$restore_mint_needed" -eq 1 ]; then
            log_dryrun "Would persist the kbd-backlight-service-restore marker and its scopes/uid/user sidecar (bound identity above) before rollback, consumed last after the original-service restore; no writes in dry-run"
        elif [ "$restore_marker_present" -eq 1 ]; then
            log_dryrun "Would use the pending kbd-backlight-service-restore marker and its scopes/uid/user sidecar (bound identity above); no writes in dry-run"
        fi
    elif [ "$cleanup_owed" -eq 1 ] || [ "$restore_mint_needed" -eq 1 ]; then
        local marker_ensure_rc=0 captured_saved=""
        if [ "$cleanup_owed" -eq 1 ]; then
            # Bound uid = the uid AT FIRST CAPTURE: the uid gate above
            # already bound a pre-existing sidecar/marker to the
            # current user; a fresh capture binds to the current real
            # user now (root => 0). Unresolvable aborts rc 1 BEFORE
            # rollback — never invent a fallback uid for the evidence.
            if [ -z "$cleanup_bound_uid" ]; then
                cleanup_bound_uid="$(_kbd_current_uid)" || marker_ensure_rc=$?
                if [ "$marker_ensure_rc" -ne 0 ]; then
                    log_error "Cannot resolve the current real user uid to bind the kbd backlight cleanup evidence; refusing to consume keyboard records before the marker is durable (records retained for retry)."
                    log_error "Uninstall incomplete; retained state will be retried (see FAIL/WARN lines above)."
                    return 1
                fi
            fi
            captured_saved="$(_kbd_capture_saved_brightness "$cleanup_bound_uid")"
            _kbd_write_cleanup_sidecar_once "$captured_saved" "$cleanup_bound_uid" || marker_ensure_rc=$?
            if [ "$marker_ensure_rc" -eq 0 ] && [ "$cleanup_marker_present" -ne 1 ]; then
                manifest_add_action "keyboard" "kbd-backlight-cleanup" || marker_ensure_rc=$?
            fi
            if [ "$marker_ensure_rc" -ne 0 ]; then
                log_error "Failed to persist the kbd backlight cleanup marker/saved brightness (rc=$marker_ensure_rc); refusing to consume keyboard records before the marker is durable (records retained for retry; the scoped disables above are idempotent)."
                log_error "Uninstall incomplete; retained state will be retried (see FAIL/WARN lines above)."
                return 1
            fi
            cleanup_marker_present=1
        fi
        if [ "$restore_mint_needed" -eq 1 ]; then
            local _restore_scopes_str="" _restore_uid="none" _restore_user="none"
            if [ "$backlight_user_rc" -eq 0 ] && [ "$backlight_system_rc" -eq 0 ]; then
                _restore_scopes_str="user,system"
            elif [ "$backlight_user_rc" -eq 0 ]; then
                _restore_scopes_str="user"
            else
                _restore_scopes_str="system"
            fi
            if [ "$backlight_user_rc" -eq 0 ]; then
                _restore_uid="${_KBD_BOUND_UID:-}"
                _restore_user="${_KBD_BOUND_USER:-}"
                if [ -z "$_restore_uid" ] || [ -z "$_restore_user" ]; then
                    log_error "Cannot bind the kbd backlight service-restore evidence to a user identity; refusing to consume keyboard records before the marker is durable (records retained for retry)."
                    log_error "Uninstall incomplete; retained state will be retried (see FAIL/WARN lines above)."
                    return 1
                fi
            fi
            _kbd_write_restore_sidecar_once "$_restore_scopes_str" "$_restore_uid" "$_restore_user" || marker_ensure_rc=$?
            if [ "$marker_ensure_rc" -eq 0 ]; then
                manifest_add_action "keyboard" "kbd-backlight-service-restore" || marker_ensure_rc=$?
            fi
            if [ "$marker_ensure_rc" -ne 0 ]; then
                log_error "Failed to persist the kbd backlight service-restore marker/sidecar (rc=$marker_ensure_rc); refusing to consume keyboard records before the marker is durable (records retained for retry; the scoped disables above are idempotent)."
                log_error "Uninstall incomplete; retained state will be retried (see FAIL/WARN lines above)."
                return 1
            fi
            restore_marker_present=1
        fi
    fi

    # The installer deletes our legacy default.conf symlink. Rollback
    # restores an absent was_existing=true target from its backup, so the
    # placeholder _prepare_keyd_link_for_rollback() may create is
    # vestigial-but-harmless on a successful rollback (it only ensures
    # the link entry exists before rollback); rollback performs the
    # actual restoration either way. If that rollback fails, the
    # placeholder remains in place until a retry succeeds.
    # There is deliberately no post-rollback deletion of default.conf here.
    _prepare_keyd_link_for_rollback
    # rollback_component now returns non-zero when a service/file could not be
    # restored (its record is retained for a later retry). With `set -e` an
    # unguarded call would abort here and SKIP the group removal and the
    # udev/brightness/state cleanup below. Capture the rc, finish every
    # cleanup step, and propagate it at the very end of the function.
    # Neither records_rc (file/service record rollback) nor group_rc
    # gates the brightness/state cleanup below (Stage 7): cleanup is
    # owed by the ownership evidence captured before rollback or by
    # the durable marker persisted above, and runs regardless of
    # this run's rollback outcome — a partial rollback may already
    # have consumed the backlight FILE records while an unrelated
    # record failed, and gating on records_rc would strand the
    # cleanup forever (the retry re-probes owned=0). (The deferred
    # SERVICE records are a different matter: their Stage 8 restore
    # below IS gated on records_rc/group_rc and cleanup success.)
    # All rcs fold into the final rc at the end of the function.
    local records_rc=0 group_rc=0 rollback_rc=0 brightness_rc=0 cleanup_succeeded=0 service_restore_rc=0 reload_rc=0
    # Stage 5 (files): the backlight service records are DEFERRED
    # with qualified name@scope skip entries (S4 grammar; a bare
    # name would defer every scope): generic rollback restores
    # files only and must never restart the (possibly restored
    # original) backlight unit before the cleanup gate-2 and the
    # deferred original-state restore below own it, nor consume
    # the service records that restore needs. Passing both
    # qualified scopes is harmless when only one record exists.
    rollback_component "keyboard" "c640-kbd-backlight-sync.service@system,c640-kbd-backlight-sync.service@user" || records_rc=$?
    # gpasswd -d failure is reported by the helper as rc 1; capture it here so
    # `set -e` does not skip the udev/brightness cleanup below, then fold it in.
    remove_group_membership "plugdev" "$(get_real_user)" "keyboard" || group_rc=$?
    [ "$records_rc" -eq 0 ] || rollback_rc="$records_rc"
    [ "$group_rc" -eq 0 ] || rollback_rc="$group_rc"

    if [ "${DRY_RUN:-0}" != "1" ]; then
        sudo systemd-hwdb update 2> /dev/null || true
        sudo udevadm control --reload-rules 2> /dev/null || true
        sudo udevadm trigger --subsystem-match=input 2> /dev/null || true
        sudo udevadm trigger --subsystem-match=leds 2> /dev/null || true
        # VERIFIED daemon-reload (Stage 6): the hwdb/udev refresh
        # above stays best-effort (its own policy), but before the
        # deferred original-service restore the RESTORED unit
        # definition must be provably loaded in every REMAINING
        # scope (entry service-record probes; a scope already
        # consumed by a prior partial run needs no reload). Any
        # required reload failure sets reload_rc=1: gate-2,
        # brightness cleanup, Stage 8 and the final consume are
        # ALL skipped with every marker/sidecar/record retained,
        # and the retry re-attempts the reload. A user scope with
        # no bound-user manager (root-bound uid 0/none counts the
        # same) fails the reload only when the original service was
        # active; inactive is vacuously fine. With no remaining
        # backlight scope at all, the generic best-effort system
        # reload below preserves the plain hwdb/keyd refresh.
        if [ "$backlight_system_rc" -eq 0 ]; then
            local _sys_reload_rc=0
            sudo env LC_ALL=C systemctl daemon-reload > /dev/null 2>&1 || _sys_reload_rc=$?
            if [ "$_sys_reload_rc" -ne 0 ]; then
                reload_rc=1
                log_error "Required system daemon-reload for c640-kbd-backlight-sync.service failed (rc=$_sys_reload_rc); skipping gate-2, brightness/state cleanup and the original-service restore (all evidence retained for retry)."
            fi
        fi
        if [ "$backlight_user_rc" -eq 0 ]; then
            if [ -z "${_KBD_BOUND_UID:-}" ] || [ "${_KBD_BOUND_UID:-}" = "0" ] || [ -z "${_KBD_BOUND_USER:-}" ] || [ "${_KBD_BOUND_USER:-}" = "root" ]; then
                if [ "$_orig_user_active" = "1" ]; then
                    reload_rc=1
                    log_error "Required user daemon-reload for c640-kbd-backlight-sync.service cannot run: the restore is bound to uid ${_KBD_BOUND_UID:-none} (${_KBD_BOUND_USER:-none}) with no user manager, but the original service was active; skipping gate-2, brightness/state cleanup and the original-service restore (all evidence retained for retry; rerun from a graphical session of the bound user)."
                fi
            elif _kbd_scope_user_bus; then
                local _user_reload_rc=0
                sudo -u "$_KBD_BOUND_USER" XDG_RUNTIME_DIR="/run/user/$_KBD_BOUND_UID" LC_ALL=C systemctl --user daemon-reload > /dev/null 2>&1 || _user_reload_rc=$?
                if [ "$_user_reload_rc" -ne 0 ]; then
                    reload_rc=1
                    log_error "Required user daemon-reload for c640-kbd-backlight-sync.service (bound user $_KBD_BOUND_USER) failed (rc=$_user_reload_rc); skipping gate-2, brightness/state cleanup and the original-service restore (all evidence retained for retry)."
                fi
            elif [ "$_orig_user_active" = "1" ]; then
                reload_rc=1
                log_error "Required user daemon-reload for c640-kbd-backlight-sync.service cannot run: no user bus in the bound user's manager ($_KBD_BOUND_USER, uid $_KBD_BOUND_UID), but the original service was active; skipping gate-2, brightness/state cleanup and the original-service restore (all evidence retained for retry; rerun from a graphical session of the bound user)."
            fi
        fi
        if [ "$backlight_system_rc" -ne 0 ] && [ "$backlight_user_rc" -ne 0 ]; then
            sudo systemctl daemon-reload 2> /dev/null || true
        fi
        if [ "$reload_rc" -eq 0 ]; then
            log_info "Updated systemd-hwdb and udev; required daemon-reload verified where a backlight scope remains."
        fi

        # GATE-2 + brightness/state cleanup (Stage 7): runs when
        # cleanup is owed -- ownership evidence captured before
        # rollback OR the durable kbd-backlight-cleanup marker /
        # orphan sidecar -- REGARDLESS of records_rc/group_rc (the
        # deferred Stage 8 service restore IS gated on those).
        # Gate-2 first RE-VERIFIES inactivity for every scope
        # quiesced at gate-1 (the daemon may have been reactivated
        # by the reload above): one stop attempt plus re-verify
        # per scope; still active/inconclusive skips brightness,
        # state cleanup and consume with everything retained. The
        # saved brightness always comes from the sidecar token
        # (never a fresh state read). NOTHING is consumed here
        # (Stage 6 consume-last): gate-2 success only marks the
        # cleanup verified; the evidence is consumed after the
        # Stage-8 original-service restore, in the final stage.
        # A required-reload failure above skips gate-2 entirely.
        if [ "$reload_rc" -ne 0 ]; then
            brightness_rc=1
            log_error "Skipping gate-2 and kbd backlight brightness/state cleanup: the required daemon-reload did not succeed (all evidence and service records retained for retry)."
        elif [ "$cleanup_done_at_entry" -eq 1 ]; then
            cleanup_succeeded=1
            log_info "Skipping gate-2 kbd backlight brightness/state cleanup: cleanup already completed in a prior run (kbd-backlight-cleanup-done present at entry, recorded before the original service was restarted); brightness and state files untouched, no stop attempts."
        elif [ "$cleanup_owed" -ne 1 ]; then
            cleanup_succeeded=1
            log_info "Skipping kbd backlight brightness/state cleanup: backlight daemon/service is not owned by this project (missing daemon/service file or user-scope service record) and no pending cleanup marker exists; brightness and state files untouched."
        else
            local gate2_ok=1
            if [ "$quiesced_user" -eq 1 ] && ! _kbd_verify_scope_quiesced "user"; then
                gate2_ok=0
                log_error "Gate-2 quiescence re-verify failed for c640-kbd-backlight-sync.service (user scope): still active or inconclusive after reload; skipping brightness/state cleanup and marker consume (all evidence retained for retry)."
            fi
            if [ "$quiesced_system" -eq 1 ] && ! _kbd_verify_scope_quiesced "system"; then
                gate2_ok=0
                log_error "Gate-2 quiescence re-verify failed for c640-kbd-backlight-sync.service (system scope): still active or inconclusive after reload; skipping brightness/state cleanup and marker consume (all evidence retained for retry)."
            fi
            if [ "$gate2_ok" -ne 1 ]; then
                brightness_rc=1
            else
                log_info "Running kbd backlight brightness/state cleanup from the durable pending cleanup marker."
                _kbd_restore_saved_brightness || brightness_rc=$?
                if [ "$brightness_rc" -eq 0 ]; then
                    local state_cleanup_rc=0
                    _kbd_cleanup_backlight_state_files "$cleanup_bound_uid" || state_cleanup_rc=$?
                    if [ "$state_cleanup_rc" -ne 0 ]; then
                        brightness_rc=1
                        log_error "kbd backlight state cleanup failed; saved state and cleanup marker retained for retry."
                    else
                        local done_write_rc=0 done_probe_rc=0
                        manifest_add_action "keyboard" "kbd-backlight-cleanup-done" || done_write_rc=$?
                        if [ "$done_write_rc" -eq 0 ]; then
                            manifest_has_action "keyboard" "kbd-backlight-cleanup-done" || done_probe_rc=$?
                            if [ "$done_probe_rc" -ne 0 ]; then
                                done_write_rc=1
                            fi
                        fi
                        if [ "$done_write_rc" -ne 0 ]; then
                            brightness_rc=1
                            log_error "Failed to record the kbd-backlight-cleanup-done marker after the verified brightness/state cleanup (rc=$done_write_rc); cleanup is NOT marked complete, the original-service restore is skipped and all evidence is retained for retry (the original service was never started, so replaying the cleanup on retry is safe)."
                        else
                            cleanup_done_present=1
                            cleanup_succeeded=1
                            log_info "kbd backlight brightness/state cleanup verified complete and recorded durably (kbd-backlight-cleanup-done) before the original-service restart; pending evidence retained until the original-service restore completes and the final consume drains it (consume last)."
                        fi
                    fi
                else
                    log_error "kbd backlight brightness cleanup not verified; state files and cleanup marker retained for retry."
                fi
            fi
        fi
    else
        log_dryrun "Would run: systemd-hwdb update, udevadm trigger, daemon-reload"
        if [ "$backlight_system_rc" -eq 0 ]; then
            log_dryrun "Would run required system daemon-reload (sudo env LC_ALL=C systemctl daemon-reload) for c640-kbd-backlight-sync.service and require rc 0 before gate-2 and the original-service restore (failure retains all evidence)"
        fi
        if [ "$backlight_user_rc" -eq 0 ]; then
            log_dryrun "Would run required user daemon-reload for the bound user (\${_KBD_BOUND_USER:-original user}, uid \${_KBD_BOUND_UID:-none}) via sudo -u … systemctl --user daemon-reload and require rc 0 before gate-2 and the original-service restore (failure retains all evidence)"
        fi
        if [ "$backlight_system_rc" -ne 0 ] && [ "$backlight_user_rc" -ne 0 ]; then
            log_dryrun "Would run the best-effort systemctl daemon-reload (no remaining backlight scope; hwdb/udev refresh stays best-effort)"
        fi
        if [ "$cleanup_done_at_entry" -eq 1 ]; then
            log_dryrun "Would skip gate-2 (already completed): kbd-backlight-cleanup-done present at entry, so no brightness write, state-file deletion or stop attempt would run; cleanup evidence would only be drained at the final consume"
        elif [ "$cleanup_owed" -eq 1 ]; then
            if [ "$cleanup_marker_present" -eq 1 ]; then
                log_dryrun "Would restore brightness only from the pending daemon-saved value if valid (no half-max heuristic; no write when already at the saved value), clean state files only after that verified restore, then consume the pending evidence last after the original-service restore: /run/c640-kbd-backlight/state, /run/user/\$UID/c640-kbd-backlight.state*, TMPDIR fallback"
            else
                log_dryrun "Would persist the kbd-backlight-cleanup marker and daemon-saved brightness (if valid) before rollback, then restore brightness only from that valid saved value (no half-max heuristic), clean state files only after the verified restore, then consume the evidence last after the original-service restore: /run/c640-kbd-backlight/state, /run/user/\$UID/c640-kbd-backlight.state*, TMPDIR fallback"
            fi
            log_dryrun "Would record cleanup-done (kbd-backlight-cleanup-done) after verified cleanup, required before Stage-8 (the original-service restart); a failed record would retain all evidence with the original never started"
        else
            log_dryrun "Would skip kbd backlight brightness/state cleanup (backlight daemon/service not owned by this project and no pending cleanup marker)"
        fi
        if [ "$cleanup_owed" -eq 1 ]; then
            log_dryrun "Would re-verify c640-kbd-backlight-sync.service inactive (gate-2, one stop attempt per quiesced scope) before any brightness/state cleanup or evidence consume"
        fi
        if [ "$svc_deferred_owed" -eq 1 ]; then
            log_dryrun "Would restore the original c640-kbd-backlight-sync.service enabled/active state per recorded scope after the verified cleanup and required daemon-reload (and consume its deferred service record), then consume the pending evidence last"
            if [ "$cleanup_done_at_entry" -eq 1 ]; then
                log_dryrun "Would verify-first the original c640-kbd-backlight-sync.service enabled/active goal per recorded scope (cleanup-done present at entry): an exact active+enabled match would consume the record with zero verbs; any mismatch or unknown would fall through to the restore verbs"
            fi
        else
            log_dryrun "Would skip the original c640-kbd-backlight-sync.service state restore (no project service record)"
        fi
        if [ "$cleanup_owed" -eq 1 ] || [ "$cleanup_done_at_entry" -eq 1 ] || [ "$cleanup_done_present" -eq 1 ] || [ "$restore_marker_present" -eq 1 ] || [ "$restore_mint_needed" -eq 1 ]; then
            log_dryrun "Would consume the pending evidence LAST, in order (each verified gone): kbd-backlight-cleanup action, cleanup sidecar, kbd-backlight-cleanup-done action, restore sidecar, kbd-backlight-service-restore action"
        fi
    fi

    # Stage 8 (original-service restore, deferred past rollback,
    # required daemon-reload and cleanup): iff the file rollback
    # and group removal succeeded AND the required reload succeeded
    # AND (no cleanup was owed OR the cleanup verified), restore
    # each still-recorded scope's ORIGINAL enable/active goal
    # against whatever unit the rollback left (user verbs target
    # the BOUND user resolved at binding time, never the current
    # invoker), then consume that scope's service record. A retry
    # re-enters here directly: per-scope re-probe rc 1 = already
    # consumed (skip), rc 2/corrupt = fail-closed retained. Any
    # failure folds rc 1 with the record AND all pending evidence
    # retained. DRY_RUN only previews.
    local stage8_eligible=0
    if [ "$records_rc" -eq 0 ] && [ "$group_rc" -eq 0 ] && [ "$reload_rc" -eq 0 ] && { [ "$cleanup_owed" -ne 1 ] || [ "$cleanup_succeeded" -eq 1 ]; }; then
        stage8_eligible=1
    fi
    if [ "${DRY_RUN:-0}" = "1" ]; then
        :
    elif [ "$stage8_eligible" -eq 1 ]; then
        local _restore_scope="" _restore_rc=0 _restore_out=""
        local -a _restore_scopes=("user" "system")
        for _restore_scope in "${_restore_scopes[@]}"; do
            _restore_rc=0
            _restore_out=""
            _restore_out="$(manifest_service_state "c640-kbd-backlight-sync.service" "keyboard" "$_restore_scope")" || _restore_rc=$?
            if [ "$_restore_rc" -eq 1 ]; then
                log_info "c640-kbd-backlight-sync.service ($_restore_scope scope) record already consumed; original-state goal already reached."
                continue
            fi
            if [ "$_restore_rc" -ne 0 ]; then
                log_error "Manifest service record for c640-kbd-backlight-sync.service ($_restore_scope scope) is corrupt/invalid at the original-state restore stage (rc=$_restore_rc); records retained for retry."
                service_restore_rc=1
                break
            fi
            local _restore_enabled=0 _restore_active=0
            read -r _restore_enabled _restore_active <<< "$_restore_out"
            if ! _kbd_restore_backlight_orig "$_restore_scope" "$_restore_enabled" "$_restore_active" "$cleanup_done_at_entry"; then
                service_restore_rc=1
                continue
            fi
            local _restore_consume_rc=0
            manifest_remove_service "c640-kbd-backlight-sync.service" "keyboard" "$_restore_scope" || _restore_consume_rc=$?
            if [ "$_restore_consume_rc" -ne 0 ]; then
                log_error "Failed to consume the c640-kbd-backlight-sync.service record ($_restore_scope scope) after restoring its original state (rc=$_restore_consume_rc); records retained for retry."
                service_restore_rc=1
            fi
        done
    fi

    # FINAL CONSUME (Stage 6, LAST): only now — after the deferred
    # service records are restored and consumed (or were already
    # consumed by a prior partial run) — is the pending evidence
    # consumed, in order: cleanup action -> cleanup sidecar ->
    # cleanup-done action -> restore sidecar -> restore action,
    # each verified gone, stop at the first failure with the
    # remainder retained. The done marker is removed only after
    # the cleanup action and sidecar are verified gone, so its
    # presence always means a retry must drain — never replay —
    # the cleanup. Until this point all markers/sidecars (and
    # therefore the bound identity and the install gate) survive
    # EVERY earlier failure, so a crash anywhere after mint
    # retries idempotently here; a marker-only tail (service
    # records already consumed) drains through this same stage.
    # Skipped entirely when Stage 8 was not eligible or a scope
    # restore failed.
    local final_consume_rc=0 evidence_cleanup_pending=0 evidence_done_pending=0 evidence_restore_pending=0
    if [ "$cleanup_owed_at_entry" -eq 1 ] || [ "$cleanup_done_present" -eq 1 ]; then
        evidence_cleanup_pending=1
    fi
    if [ "$cleanup_done_at_entry" -eq 1 ] || [ "$cleanup_done_present" -eq 1 ]; then
        evidence_done_pending=1
    fi
    if [ "$restore_marker_present" -eq 1 ] || [ "$_bind_restore_exists" -eq 1 ]; then
        evidence_restore_pending=1
    fi
    if [ "${DRY_RUN:-0}" != "1" ] && [ "$stage8_eligible" -eq 1 ] && [ "$service_restore_rc" -eq 0 ] && { [ "$evidence_cleanup_pending" -eq 1 ] || [ "$evidence_done_pending" -eq 1 ] || [ "$evidence_restore_pending" -eq 1 ]; }; then
        local _consume_rc=0 _consume_probe_rc=0 _consume_cleanup_sidecar="" _consume_restore_sidecar=""
        _consume_cleanup_sidecar="$(_kbd_backlight_cleanup_file)"
        _consume_restore_sidecar="$(_kbd_backlight_restore_file)"
        if [ "$evidence_cleanup_pending" -eq 1 ]; then
            _consume_rc=0
            manifest_remove_action "keyboard" "kbd-backlight-cleanup" || _consume_rc=$?
            if [ "$_consume_rc" -eq 0 ]; then
                _consume_probe_rc=0
                manifest_has_action "keyboard" "kbd-backlight-cleanup" || _consume_probe_rc=$?
                if [ "$_consume_probe_rc" -ne 1 ]; then
                    _consume_rc=1
                fi
            fi
            if [ "$_consume_rc" -eq 0 ]; then
                _consume_rc=0
                sudo rm -f -- "$_consume_cleanup_sidecar" 2> /dev/null || _consume_rc=$?
                if [ "$_consume_rc" -eq 0 ] && { [ -e "$_consume_cleanup_sidecar" ] || [ -L "$_consume_cleanup_sidecar" ]; }; then
                    _consume_rc=1
                fi
            fi
            if [ "$_consume_rc" -ne 0 ]; then
                final_consume_rc=1
                log_error "Failed to consume the pending kbd backlight cleanup evidence (rc=$_consume_rc); the remainder (cleanup sidecar if still present, kbd-backlight-cleanup-done marker, restore sidecar and restore marker) is retained for retry — the retry resumes the consume-last sequence without replaying a recorded-complete cleanup."
            fi
        fi
        if [ "$final_consume_rc" -eq 0 ] && [ "$evidence_done_pending" -eq 1 ]; then
            _consume_rc=0
            manifest_remove_action "keyboard" "kbd-backlight-cleanup-done" || _consume_rc=$?
            if [ "$_consume_rc" -eq 0 ]; then
                _consume_probe_rc=0
                manifest_has_action "keyboard" "kbd-backlight-cleanup-done" || _consume_probe_rc=$?
                if [ "$_consume_probe_rc" -ne 1 ]; then
                    _consume_rc=1
                fi
            fi
            if [ "$_consume_rc" -ne 0 ]; then
                final_consume_rc=1
                log_error "Failed to consume the pending kbd backlight cleanup-done evidence (rc=$_consume_rc); the done marker and the restore remainder are retained for retry (cleanup is already recorded complete and will not be replayed)."
            fi
        fi
        if [ "$final_consume_rc" -eq 0 ] && [ "$evidence_restore_pending" -eq 1 ]; then
            _consume_rc=0
            sudo rm -f -- "$_consume_restore_sidecar" 2> /dev/null || _consume_rc=$?
            if [ "$_consume_rc" -eq 0 ] && { [ -e "$_consume_restore_sidecar" ] || [ -L "$_consume_restore_sidecar" ]; }; then
                _consume_rc=1
            fi
            if [ "$_consume_rc" -eq 0 ]; then
                _consume_rc=0
                manifest_remove_action "keyboard" "kbd-backlight-service-restore" || _consume_rc=$?
                if [ "$_consume_rc" -eq 0 ]; then
                    _consume_probe_rc=0
                    manifest_has_action "keyboard" "kbd-backlight-service-restore" || _consume_probe_rc=$?
                    if [ "$_consume_probe_rc" -ne 1 ]; then
                        _consume_rc=1
                    fi
                fi
            fi
            if [ "$_consume_rc" -ne 0 ]; then
                final_consume_rc=1
                log_error "Failed to consume the pending kbd backlight service-restore evidence (rc=$_consume_rc); the restore marker/sidecar remainder is retained for retry."
            fi
        fi
        if [ "$final_consume_rc" -eq 0 ]; then
            log_info "Pending kbd backlight cleanup/restore evidence consumed last, after the original-service restore."
        fi
    fi
    [ "$service_restore_rc" -eq 0 ] || rollback_rc=1
    [ "$final_consume_rc" -eq 0 ] || rollback_rc=1
    [ "$brightness_rc" -eq 0 ] || rollback_rc=1
    # Only report success when rollback fully succeeded. A failed rollback
    # retains state for a later retry, so a SUCCESS line here
    # would mislead both users and log parsers (see docs/UNINSTALL.md).
    if [ "$rollback_rc" -eq 0 ]; then
        if [ "${DRY_RUN:-0}" = "1" ]; then
            log_dryrun "Uninstall preview complete; no component changes were applied."
        else
            log_success "Keyboard mapping uninstallation completed."
        fi
    elif [ "${DRY_RUN:-0}" = "1" ]; then
        log_error "Uninstall preview failed; no component changes were applied."
    else
        log_error "Uninstall incomplete; retained state will be retried (see FAIL/WARN lines above)."
    fi
    # Propagate a rollback failure only after ALL cleanup above has run.
    return "$rollback_rc"
}

# Keep the whole uninstall (service/group mutation, rollback_component and
# cleanup) under one operation lock so a concurrent install cannot deploy a
# file after we consumed its manifest record.
# shellcheck disable=SC2120 # thin wrapper forwards caller args
uninstall_keyboard() {
    run_manifest_operation _uninstall_keyboard_body "$@"
}

_install_keyboard_body() {
    log_section "Installing Chromebook Top-Row Function Keys Mapping & Backlight Sync"
    check_dmi_board || true

    # Always reset: an earlier call in the same shell (or an inherited
    # environment) must not leak a keyd result into this run. Do NOT reset
    # KEYD_ALLOW_CONFIG_ONLY here: it is a CLI opt-in set before this function
    # runs, and resetting it would silently discard `--keyd-config-only`.
    KEYD_STATE="not-requested"
    KEYD_DEPLOYED=0

    # Pending install gate (Stage 7 + Stage 6, inside the operation
    # lock, before log_step 1 / any mutation): while a kbd backlight
    # uninstall is still pending — the kbd-backlight-cleanup OR the
    # kbd-backlight-service-restore OR the kbd-backlight-cleanup-done
    # marker present (rc > 1 corrupt on any refuses too), OR either
    # sidecar present including an
    # orphan left by a consume seam — a fresh install must NOT
    # redeploy over the pending evidence. Because evidence is now
    # consumed LAST, this gate covers the whole lifecycle including
    # the cleanup-done -> restore-pending window. Finish the
    # uninstall first. DRY_RUN refuses too: it is read-only, so
    # refusing costs nothing and previews the real gate faithfully.
    local _install_gate_rc=0 _install_restore_gate_rc=0 _install_done_gate_rc=0 _install_sidecar="" _install_restore_sidecar=""
    manifest_has_action "keyboard" "kbd-backlight-cleanup" || _install_gate_rc=$?
    manifest_has_action "keyboard" "kbd-backlight-service-restore" || _install_restore_gate_rc=$?
    manifest_has_action "keyboard" "kbd-backlight-cleanup-done" || _install_done_gate_rc=$?
    _install_sidecar="$(_kbd_backlight_cleanup_file)"
    _install_restore_sidecar="$(_kbd_backlight_restore_file)"
    if [ "$_install_gate_rc" -gt 1 ] || [ "$_install_restore_gate_rc" -gt 1 ] || [ "$_install_done_gate_rc" -gt 1 ]; then
        log_error "Manifest at $MANIFEST_FILE is corrupt/invalid; refusing to install keyboard/backlight (no deployments performed) — repair the manifest first, then retry the install."
        return 1
    fi
    if [ "$_install_gate_rc" -eq 0 ] || [ "$_install_restore_gate_rc" -eq 0 ] || [ "$_install_done_gate_rc" -eq 0 ] || [ -e "$_install_sidecar" ] || [ -L "$_install_sidecar" ] || [ -e "$_install_restore_sidecar" ] || [ -L "$_install_restore_sidecar" ]; then
        log_error "A kbd backlight cleanup/restore uninstall is still pending (kbd-backlight-cleanup and/or kbd-backlight-cleanup-done and/or kbd-backlight-service-restore marker/sidecar); refusing to install keyboard/backlight over it — finish the cleanup first: run ./keyboard/install-keyboard.sh --uninstall to completion, then retry the install."
        return 1
    fi

    # Owner gate (R73-04B, AFTER the pending gate above, still inside
    # the operation lock and before log_step 1 / any deployment;
    # DRY_RUN refuses too, mirroring the pending gate): the backlight
    # lifecycle is single-user. When a user-scope service record for
    # c640-kbd-backlight-sync.service already exists, only its
    # recorded owner may (re)install: a reinstall by anyone else
    # would keep the first owner's record yet restart the globally
    # enabled service in the wrong user manager, and no later
    # uninstall by either user could cover both instances. Probe
    # order: manifest_has_service rc 1 (no record — fresh install)
    # allows WITHOUT resolving any identity, so fresh installs are
    # unaffected (including harness runs with empty resolvers);
    # rc 2 (corrupt) refuses. With a record present,
    # manifest_service_owner rc 2 (partial/corrupt owner) refuses,
    # and rc 1 (legacy unbound record) refuses EVERY installer —
    # root included, no exemption — with the annotation recovery:
    # verify the original installing user, annotate the record in
    # $MANIFEST_FILE with "owner_uid":<int>,"owner_user":"<name>"
    # (root-created records annotate 0/"root"), then rerun as that
    # user. rc 0 binds only when the installer identity
    # (_kbd_current_uid + get_real_user) matches the owner uid AND
    # `id -u owner_user` resolves back to it; an unresolvable
    # installer identity with a record present refuses too. Scope:
    # only the backlight user record is gated — the keyd system
    # record is unaffected, but a gate refusal blocks the whole
    # install (intended: no partial deploy under a foreign owner).
    local _install_owner_rc=0 _install_owner_out="" _install_owner_uid="" _install_owner_user=""
    local _install_current_rc=0 _install_current_uid="" _install_current_user="" _install_owner_resolved_uid=""
    manifest_has_service "c640-kbd-backlight-sync.service" "keyboard" "user" || _install_owner_rc=$?
    if [ "$_install_owner_rc" -gt 1 ]; then
        log_error "Manifest at $MANIFEST_FILE is corrupt/invalid; refusing to install keyboard/backlight (no deployments performed) — repair the manifest first, then retry the install."
        return 1
    fi
    if [ "$_install_owner_rc" -eq 0 ]; then
        _install_owner_rc=0
        _install_owner_out="$(manifest_service_owner "c640-kbd-backlight-sync.service" "keyboard" "user")" || _install_owner_rc=$?
        if [ "$_install_owner_rc" -eq 2 ]; then
            log_error "Existing user-scope c640-kbd-backlight-sync.service record in $MANIFEST_FILE has a partial/corrupt owner binding (manifest_service_owner rc=2); refusing to install keyboard/backlight (no deployments performed) — repair the owner_uid/owner_user fields on that record first, then retry the install."
            return 1
        fi
        if [ "$_install_owner_rc" -eq 1 ]; then
            log_error "Existing user-scope c640-kbd-backlight-sync.service record in $MANIFEST_FILE has no recorded owner (legacy unbound record); refusing to install keyboard/backlight (no deployments performed) — verify the original user who installed the keyboard backlight service, annotate that record with \"owner_uid\":<int>,\"owner_user\":\"<name>\" (root-created records annotate 0/\"root\"), then rerun the install as that user."
            return 1
        fi
        if [ "$_install_owner_rc" -ne 0 ]; then
            log_error "Existing user-scope c640-kbd-backlight-sync.service record owner probe failed rc=$_install_owner_rc; refusing to install keyboard/backlight (no deployments performed) — repair the manifest first, then retry the install."
            return 1
        fi
        read -r _install_owner_uid _install_owner_user <<< "$_install_owner_out"
        _install_current_uid="$(_kbd_current_uid)" || _install_current_rc=$?
        _install_current_user="$(get_real_user)"
        _install_owner_resolved_uid="$(id -u "$_install_owner_user" 2> /dev/null || echo "")"
        if [ "$_install_current_rc" -ne 0 ] || [ "$_install_current_uid" != "$_install_owner_uid" ] || [ "$_install_owner_resolved_uid" != "$_install_owner_uid" ] || [ "$_install_current_user" != "$_install_owner_user" ]; then
            log_error "Existing user-scope c640-kbd-backlight-sync.service record is bound to user $_install_owner_user (uid $_install_owner_uid), but the current installer is '${_install_current_user:-unresolvable}' (uid '${_install_current_uid:-unresolvable}', id -u $_install_owner_user='${_install_owner_resolved_uid:-unresolvable}'); refusing to install keyboard/backlight (no deployments performed) — uninstall/reinstall as that user first (run ./keyboard/install-keyboard.sh --uninstall, then the install, as $_install_owner_user)."
            return 1
        fi
    fi

    local total_steps=5
    if [ "${WITH_KEYD:-0}" = "1" ]; then
        total_steps=6
    fi

    log_step 1 $total_steps "Installing hwdb mapping to $HWDB_DST..."
    backup_file_manifest_aware "$HWDB_DST" "keyboard"

    if [ "${DRY_RUN:-0}" = "1" ]; then
        log_dryrun "Install -D -m 0644 $HWDB_SRC -> $HWDB_DST"
    else
        sudo install -D -m 0644 "$HWDB_SRC" "$HWDB_DST"
    fi

    log_step 2 $total_steps "Installing kbd backlight udev rule to $UDEV_DST..."
    backup_file_manifest_aware "$UDEV_DST" "keyboard"
    if [ "${DRY_RUN:-0}" = "1" ]; then
        log_dryrun "Install -D -m 0644 $UDEV_SRC -> $UDEV_DST"
    else
        sudo install -D -m 0644 "$UDEV_SRC" "$UDEV_DST"
        # Ensure plugdev group exists and add user if rule references it
        if grep -q 'GROUP="plugdev"' "$UDEV_SRC" 2> /dev/null; then
            if ! getent group plugdev > /dev/null 2>&1; then
                sudo groupadd plugdev 2> /dev/null || true
            fi
            local real_user
            real_user="$(get_real_user)"
            if [ -n "$real_user" ] && [ "$real_user" != "root" ]; then
                if id -u "$real_user" > /dev/null 2>&1; then
                    # The helper records the original membership FIRST and only
                    # then touches /etc/group; it rolls its own record back if
                    # usermod fails. Check rc explicitly: the test harness calls
                    # install_keyboard with `||`, which suppresses errexit.
                    if ! ensure_group_membership "plugdev" "$real_user" "keyboard"; then
                        log_error "plugdev membership setup failed for '$real_user'; refusing to continue (udev rule would grant backlight access with no uninstall ownership record)"
                        return 1
                    fi
                fi
            fi
        fi
    fi

    log_step 3 $total_steps "Installing kbd backlight sync daemon to $DAEMON_DST..."
    backup_file_manifest_aware "$DAEMON_DST" "keyboard"
    if [ "${DRY_RUN:-0}" = "1" ]; then
        log_dryrun "Install -D -m 0755 $DAEMON_SRC -> $DAEMON_DST"
    else
        sudo install -D -m 0755 "$DAEMON_SRC" "$DAEMON_DST"
    fi

    log_step 4 $total_steps "Installing kbd backlight user service to $SERVICE_DST..."
    backup_file_manifest_aware "$SERVICE_DST" "keyboard"
    if [ "${DRY_RUN:-0}" = "1" ]; then
        log_dryrun "Install -D -m 0644 $SERVICE_SRC -> $SERVICE_DST"
        log_dryrun "systemctl --global enable c640-kbd-backlight-sync.service"
        log_dryrun "systemctl --user daemon-reload (as $(get_real_user))"
    else
        sudo install -D -m 0644 "$SERVICE_SRC" "$SERVICE_DST"
        # Record service state before enabling (first-wins). Check rc
        # explicitly (mirrors the keyd call site): under an
        # errexit-suppressed invocation (e.g. the test harness's `||`
        # dispatch) a writer refusal must still abort before the
        # --global enable/restart below, or the service would run with
        # no baseline record for uninstall to restore from.
        if ! manifest_add_service "c640-kbd-backlight-sync.service" "keyboard" "user"; then
            log_error "Could not record original backlight service state for c640-kbd-backlight-sync.service; refusing to enable/restart it (uninstall would not restore service state) - resolve the manifest/service query failure and retry the install"
            return 1
        fi
        sudo systemctl daemon-reload 2> /dev/null || true
        # Reload user manager and enable globally
        local real_user3
        real_user3="$(get_real_user)"
        if [ -n "$real_user3" ] && [ "$real_user3" != "root" ]; then
            local uid3
            uid3="$(id -u "$real_user3" 2> /dev/null || echo "")"
            if [ -n "$uid3" ] && [ -d "/run/user/$uid3" ]; then
                sudo -u "$real_user3" XDG_RUNTIME_DIR="/run/user/$uid3" systemctl --user daemon-reload 2> /dev/null || true
            fi
        fi
        # daemon-reload above stays best-effort (no bus/session may
        # exist), but --global enable differs: it is a pure file
        # operation needing no bus, and it is this step's core goal.
        # Check its rc explicitly (errexit may be suppressed by the
        # caller's dispatch) and refuse to claim success on failure;
        # the original-state record above is retained for retry.
        local global_enable_rc=0
        sudo systemctl --global enable c640-kbd-backlight-sync.service || global_enable_rc=$?
        if [ "$global_enable_rc" -ne 0 ]; then
            log_error "Failed to enable c640-kbd-backlight-sync.service globally (rc=$global_enable_rc); refusing to claim success - unmask/fix and retry (original-state record retained for uninstall/retry)."
            return 1
        fi
        # Try to start for current user if graphical session is active.
        # Use restart (not start): an upgrade replaces the daemon binary, but
        # `start` is a no-op when the service is already active, so the OLD
        # daemon would keep running with stale logic until the next login
        # (observed on real hardware: pre-upgrade daemon kept rejecting the
        # blank-side suspend handoff after the binary was replaced).
        # `restart` also starts a fresh install, so both paths are covered.
        if [ -n "${real_user3:-}" ] && [ "$real_user3" != "root" ]; then
            local uid4
            uid4="$(id -u "$real_user3" 2> /dev/null || echo "")"
            if [ -n "$uid4" ] && [ -d "/run/user/$uid4" ]; then
                sudo -u "$real_user3" XDG_RUNTIME_DIR="/run/user/$uid4" systemctl --user restart c640-kbd-backlight-sync.service 2> /dev/null || true
            fi
        fi
        log_success "User service enabled (global) and started where possible"
    fi

    log_step 5 $total_steps "Installing kbd backlight sleep hook to $SLEEP_DST..."
    backup_file_manifest_aware "$SLEEP_DST" "keyboard"
    if [ "${DRY_RUN:-0}" = "1" ]; then
        log_dryrun "Install -D -m 0755 $SLEEP_SRC -> $SLEEP_DST"
        log_dryrun "sudo systemd-hwdb update"
        log_dryrun "sudo udevadm trigger --subsystem-match=input"
        log_dryrun "sudo udevadm trigger --subsystem-match=leds"
        log_dryrun "sudo systemctl daemon-reload"
    else
        sudo install -D -m 0755 "$SLEEP_SRC" "$SLEEP_DST"

        log_info "Updating systemd-hwdb and udev..."
        sudo systemd-hwdb update 2> /dev/null || true
        sudo udevadm control --reload-rules 2> /dev/null || true
        sudo udevadm trigger --subsystem-match=input 2> /dev/null || true
        sudo udevadm trigger --subsystem-match=leds 2> /dev/null || true
        sudo systemctl daemon-reload 2> /dev/null || true
        local real_user4
        real_user4="$(get_real_user)"
        if [ -n "$real_user4" ] && [ "$real_user4" != "root" ]; then
            local uid5
            uid5="$(id -u "$real_user4" 2> /dev/null || echo "")"
            if [ -n "$uid5" ] && [ -d "/run/user/$uid5" ]; then
                sudo -u "$real_user4" XDG_RUNTIME_DIR="/run/user/$uid5" systemctl --user daemon-reload 2> /dev/null || true
            fi
        fi
    fi

    # Optional keyd dual-role step
    if [ "${WITH_KEYD:-0}" = "1" ]; then
        log_step 6 $total_steps "Installing keyd dual-role config to $KEYD_DST..."
        # Guard with || under set -e so the step's real status can be handled.
        local keyd_rc=0
        install_keyd_step || keyd_rc=$?
        case "$keyd_rc" in
            0)
                # A dry run only previews the keyd step; never claim deployment.
                if [ "${DRY_RUN:-0}" != "1" ]; then
                    # shellcheck disable=SC2034 # consumed by callers/tests after install_keyboard returns
                    KEYD_DEPLOYED=1
                fi
                ;;
            3)
                log_warn "keyd config deployed but no keyd service is active; dual-role NOT active (install keyd or use --keyd-config-only to accept this explicitly)"
                ;;
            *)
                log_error "keyd step did not complete (config rejected, install failed, enable failed or restart failed/reverted; rc=$keyd_rc); keyboard hwdb/backlight changes are still installed"
                ;;
        esac
    fi

    log_success "Chromebook top-row keyboard mapping and backlight sync installed! ⌨️"
    # In a dry run install_keyd_step already printed "Would deploy keyd
    # dual-role config"; do not claim deployment (or a real failure) here.
    if [ "${WITH_KEYD:-0}" = "1" ] && [ "${DRY_RUN:-0}" != "1" ]; then
        case "${KEYD_STATE:-not-requested}" in
            verified)
                log_success "keyd dual-role included (verified) (Search tap=CapsLock hold=Super, Search+TopRow=F1-F10)"
                ;;
            active)
                log_success "keyd dual-role active (check unavailable) (Search tap=CapsLock hold=Super, Search+TopRow=F1-F10)"
                ;;
            config-only)
                # The config was written, but no keyd service is active. Never
                # claim dual-role is included; the caller's warning above
                # explains the missing service.
                ;;
            failed)
                log_error "keyd dual-role NOT deployed (enable/restart failed or config rejected; see errors above)"
                ;;
            *)
                log_error "keyd dual-role NOT deployed (keyd step reported state '${KEYD_STATE:-unset}'; see errors above)"
                ;;
        esac
    fi
    if [ "${DRY_RUN:-0}" = "1" ]; then
        log_info "Dry-run: no system files were changed. Run without --dry-run to apply."
    else
        log_info "Tip: re-login or run 'systemctl --user start c640-kbd-backlight-sync.service' to start the daemon immediately."
        log_info "Test blank: c640-kbd-backlight-sync --test-blank  && c640-kbd-backlight-sync --test-unblank"
        if [ "${WITH_KEYD:-0}" = "1" ]; then
            log_info "Test keyd: sudo python3 $SCRIPT_DIR/tests/capture-keyd-output.py  # tap Search -> capslock, hold -> meta"
            log_info "Automated check: sudo python3 $SCRIPT_DIR/tests/keyd-dualrole-uinput.py"
        fi
    fi

    # An explicit --with-keyd that did not take effect is a failure (rc 3 for
    # config-only, rc 1 otherwise). --check/--uninstall and dry runs keep rc 0.
    local final_rc=0
    if [ "${WITH_KEYD:-0}" = "1" ] && [ "${DRY_RUN:-0}" != "1" ]; then
        case "${KEYD_STATE:-not-requested}" in
            verified | active) : ;;
            config-only) [ "${KEYD_ALLOW_CONFIG_ONLY:-0}" = "1" ] || final_rc=3 ;;
            *) final_rc=1 ;;
        esac
    fi
    return "$final_rc"
}

# One lock for the FULL install: every backup_file_manifest_aware call and the
# matching `sudo install -D` deployments stay in the same transaction, so an
# uninstall cannot slip in between the manifest record and the real deploy.
# shellcheck disable=SC2120 # thin wrapper forwards caller args
install_keyboard() {
    run_manifest_operation _install_keyboard_body "$@"
}

# CLI Argument Parsing
ACTION="install"
WITH_KEYD=0
# Reset before parsing so an inherited KEYD_ALLOW_CONFIG_ONLY=1 cannot opt in
# to config-only mode implicitly; `--keyd-config-only` re-enables it below.
KEYD_ALLOW_CONFIG_ONLY=0
while [ $# -gt 0 ]; do
    case "$1" in
        --install | -i)
            ACTION="install"
            shift
            ;;
        --with-keyd | --keyd | --enable-keyd)
            WITH_KEYD=1
            export WITH_KEYD
            shift
            ;;
        --keyd-config-only)
            WITH_KEYD=1
            export WITH_KEYD
            KEYD_ALLOW_CONFIG_ONLY=1
            export KEYD_ALLOW_CONFIG_ONLY
            shift
            ;;
        --backspace-delete)
            log_error "--backspace-delete requires a value: --backspace-delete=<search|alt>"
            show_help
            exit 1
            ;;
        --backspace-delete=*)
            new_backspace_delete_mode="${1#--backspace-delete=}"
            case "$new_backspace_delete_mode" in
                search | alt) ;;
                *)
                    log_error "Invalid --backspace-delete value '$new_backspace_delete_mode' (expected search or alt)"
                    show_help
                    exit 1
                    ;;
            esac
            if [ "${BACKSPACE_DELETE_EXPLICIT:-0}" = "1" ] && [ "$new_backspace_delete_mode" != "$BACKSPACE_DELETE_MODE" ]; then
                log_error "conflicting --backspace-delete values ($BACKSPACE_DELETE_MODE then $new_backspace_delete_mode); refusing to guess which variant to deploy"
                show_help
                exit 1
            fi
            BACKSPACE_DELETE_MODE="$new_backspace_delete_mode"
            BACKSPACE_DELETE_EXPLICIT=1
            export BACKSPACE_DELETE_MODE BACKSPACE_DELETE_EXPLICIT
            if [ "$BACKSPACE_DELETE_MODE" = "alt" ]; then
                KEYD_SRC="$SCRIPT_DIR/keyd/cros-alt-backspace-delete.conf"
            else
                KEYD_SRC="$SCRIPT_DIR/keyd/cros.conf"
            fi
            shift
            ;;
        --check | -c)
            ACTION="check"
            shift
            ;;
        --uninstall | -u)
            ACTION="uninstall"
            shift
            ;;
        --dry-run | -n)
            export DRY_RUN=1
            shift
            ;;
        --help | -h)
            show_help
            exit 0
            ;;
        *)
            log_error "Unknown option: $1"
            show_help
            exit 1
            ;;
    esac
done

# --backspace-delete only selects between keyd config variants, so it is
# meaningless (and must not be silently ignored) when keyd is not being
# installed. WITH_KEYD covers --with-keyd/--keyd/--enable-keyd and
# --keyd-config-only (which implies --with-keyd above).
if [ "${BACKSPACE_DELETE_EXPLICIT:-0}" = "1" ] && [ "${WITH_KEYD:-0}" != "1" ]; then
    log_error "--backspace-delete=$BACKSPACE_DELETE_MODE requires --with-keyd (or --keyd-config-only); refusing to ignore it"
    exit 1
fi

# --backspace-delete only selects an install-time keyd variant, so it
# must not be silently ignored with --check/--uninstall either. The
# final ACTION after the full parse wins, in any argument order.
if [ "${BACKSPACE_DELETE_EXPLICIT:-0}" = "1" ] && [ "${WITH_KEYD:-0}" = "1" ] && [ "$ACTION" != "install" ]; then
    log_error "--backspace-delete=$BACKSPACE_DELETE_MODE requires the install action; it is not accepted with --check or --uninstall (refusing to ignore it)"
    exit 1
fi

case "$ACTION" in
    install)
        # Bare call: as an `||` left operand the whole function would run with
        # errexit suppressed, swallowing failures in later install steps.
        install_keyboard
        ;;
    check)
        check_keyboard_status
        ;;
    uninstall)
        uninstall_keyboard
        ;;
esac
exit $?
