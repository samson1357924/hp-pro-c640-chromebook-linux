#!/usr/bin/env bash
# SPDX-License-Identifier: MIT
# scripts/sysreport.sh - Unified System Diagnostic & Hardware Report Generator for HP Pro c640
#
# Fail-closed redaction (#61): hostname discovery, validation, and escaping,
# file listing with find (including an empty result), temporary file
# creation, per-file redaction with sed, and replacement of each collected
# file must all succeed. Any such failure aborts before an archive is
# created, exits non-zero, and never publishes or describes an unredacted
# bundle as redacted. Redaction is best-effort pattern-based (MAC/IP/email/
# hostname/home/serial, including the discovered hostname and, when safely
# derivable, its ordinary short/FQDN form; very short derived names may be
# skipped to avoid over-redaction), not guaranteed anonymization; review the
# bundle before sharing.
#
# Blocking operations (collectors, redaction sed, tar, publish mv) run in
# the background and are awaited interruptibly so TERM/INT/HUP terminate the
# active child promptly; the EXIT trap removes the staging directory, the
# file list, and the private temporary archive directory on every exit path,
# including termination (which exits with conventional 128+signal status).
# The archive is built under umask 077 with normalized tar metadata
# (owner/group 0, numeric owner, empty user/group names) inside a private
# mode-0700 directory created with mktemp -d under OUTPUT_DIR. An inherited
# SGID bit is cleared without chmod -h (unavailable before coreutils 9.5):
# the directory identity is captured and validated first, no SGID means no
# chmod call at all, and a present SGID bit is cleared through an
# O_NOFOLLOW-opened descriptor whose fstat must match the capture (a
# symlink substituted at the temp path is never followed). The captured
# dev:inode pins the temp directory for the rest of the run: the recapture
# and the EXIT-trap cleanup require the same dev:inode, so a real directory
# swapped into the slot after capture is neither used nor deleted. Known
# residual: an owner-equivalent directory replacement landing BEFORE the
# capture is indistinguishable from the mktemp-created directory (the same
# safeguard level as the previous chmod -h flow); the pin guarantees
# everything after capture. The temporary
# archive file is created there with an O_EXCL/noclobber redirection and its
# file descriptor is kept open: tar writes compressed output to that already
# open descriptor and chmod operates through /proc/self/fd/<fd>, so replacing
# the temporary path with a symlink cannot redirect truncation or chmod to
# another file. tar output is explicitly bound to stdout (-f -) on that
# descriptor and archive-affecting inherited env (TAPE/TAR_OPTIONS/TAR_ARCHIVE)
# is unset (not emptied, since TAPE='' makes GNU tar fail) so tar cannot
# redirect the archive elsewhere. The temporary archive's dev:inode identity
# is recorded (cross-checked against the open descriptor), verified before
# and after publish attempts, and the retained archive is validated as
# readable and complete (gzip -t) before the descriptor is closed and the
# archive is published atomically with GNU mv -T -n -- (no clobber); only a
# matching regular non-symlink destination is accepted. A
# collision gets a unique _N suffix; a directory at the destination
# (including a race) aborts without touching it. The private temp directory
# is removed recursively without following symlinks. If the destination
# identity cannot be read after rename, the script reports that the publish
# outcome is unverified (an archive may exist at the destination), exits
# nonzero, and preserves the destination rather than claiming nothing was
# published.
#
# Optional collector issues warn per section with distinct categories
# (missing tool, nonzero exit with partial output, nonzero exit with empty
# output, success with empty output, absent optional source) and are listed
# in a final summary; they do not fail an otherwise fully redacted bundle.
# Definite redaction and tar/publish failures always abort nonzero without
# publishing an archive; an unverifiable post-rename outcome is reported
# honestly as unverified and never described as no archive published.
#
# Env seams:
#   C640_SYSREPORT_OUTPUT_DIR  - archive destination (default: repo root)
#   C640_SYSREPORT_BATTERY_DIR - battery sysfs directory (default: BAT0 path)
#   C640_SYSREPORT_DEV_DIR     - directory containing cros_* nodes (default: /dev)
set -e
set -o pipefail

SCRIPT_DIR="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)"
ROOT_DIR="$(cd -- "$SCRIPT_DIR/.." && pwd)"

# shellcheck source=lib/logger.sh
source "$ROOT_DIR/lib/logger.sh"

REPORT_DIR=""
FILE_LIST=""
TMP_ARCHIVE_DIR=""
TMP_ARCHIVE_DIR_META=""
TMP_ARCHIVE_DIR_PRE_DEVINO=""
TMP_ARCHIVE=""
TMP_ARCHIVE_ID=""
TAR_FD=""
ACTIVE_PID=""
PUBLISH_IN_FLIGHT=0
PUBLISHED_ARCHIVE=""
PUBLISH_UNVERIFIED=""

file_identity_status() {
    # $1=path; print dev:inode for a regular non-symlink file and return:
    #   0 ok, 1 missing (confirmed absent), 2 symlink/non-regular,
    #   3 identity or absence could not be established (unverified).
    local path="$1"
    local id=""
    local stat_rc=0
    if [ -L "$path" ]; then
        return 2
    fi
    if [ ! -e "$path" ]; then
        # Only ENOENT establishes absence. A diagnostic can include arbitrary
        # pathname text. Reserve a distinct status for a completed probe.
        if command -v perl > /dev/null 2>&1; then
            perl -e 'exit(lstat($ARGV[0]) ? 0 : $!{ENOENT} ? 42 : 3)' -- "$path" 2> /dev/null || stat_rc=$?
        elif command -v python3 > /dev/null 2>&1; then
            python3 -I -c '
import os, sys
try:
    os.lstat(sys.argv[1])
except FileNotFoundError:
    sys.exit(42)
' "$path" 2> /dev/null || stat_rc=$?
        fi
        [ "$stat_rc" -eq 42 ] && return 1
        return 3
    fi
    if [ ! -f "$path" ]; then
        return 2
    fi
    if ! id="$(stat -c '%d:%i' -- "$path" 2> /dev/null)"; then
        return 3
    fi
    if [ -z "$id" ]; then
        return 3
    fi
    printf '%s\n' "$id"
    return 0
}

file_identity() {
    # $1=path; print dev:inode only for a regular non-symlink file.
    local path="$1"
    local id=""
    if ! id="$(file_identity_status "$path" 2> /dev/null)"; then
        return 1
    fi
    if [ -z "$id" ]; then
        return 1
    fi
    printf '%s\n' "$id"
}

fd_identity() {
    # $1=open file descriptor; print dev:inode of the already-open inode.
    local fd="$1"
    local id=""
    if [ -z "$fd" ]; then
        return 1
    fi
    if [ ! -f "/proc/self/fd/$fd" ]; then
        return 1
    fi
    if ! id="$(stat -L -c '%d:%i' -- "/proc/self/fd/$fd" 2> /dev/null)"; then
        return 1
    fi
    if [ -z "$id" ]; then
        return 1
    fi
    printf '%s\n' "$id"
}

directory_identity() {
    # $1=path; print owner:mode:dev:inode for a non-symlink directory owned
    # by the current effective user.
    local path="$1"
    local meta=""
    if [ -L "$path" ] || [ ! -d "$path" ] || [ ! -O "$path" ]; then
        return 1
    fi
    if ! meta="$(stat -c '%u:%a:%d:%i' -- "$path" 2> /dev/null)"; then
        return 1
    fi
    if [ -z "$meta" ]; then
        return 1
    fi
    printf '%s\n' "$meta"
}

close_archive_fd() {
    if [ -n "${TAR_FD:-}" ]; then
        { exec {TAR_FD}>&-; } 2> /dev/null || true
        TAR_FD=""
    fi
}

remove_private_archive_dir() {
    local dir="${TMP_ARCHIVE_DIR:-}"
    local meta=""
    local meta_devino=""
    if [ -z "$dir" ]; then
        return 0
    fi
    if [ -L "$dir" ]; then
        # Unlink a substituted symlink itself (never follow it to a target).
        rm -f -- "$dir" || true
    else
        meta="$(directory_identity "$dir" 2> /dev/null || true)"
        if [ -n "${TMP_ARCHIVE_DIR_PRE_DEVINO:-}" ]; then
            # Identity pin (F1): after a successful capture, only remove
            # recursively when the directory now at the path is still the
            # captured inode. A foreign real directory swapped into the
            # slot after capture must be left intact, never rm -rf'd.
            if [ -n "$meta" ]; then
                meta_devino="${meta#*:*:}"
            fi
            if [ -n "$meta_devino" ] && [ "$meta_devino" = "$TMP_ARCHIVE_DIR_PRE_DEVINO" ] \
                && { [ -z "${TMP_ARCHIVE_DIR_META:-}" ] || [ "$meta" = "${TMP_ARCHIVE_DIR_META:-}" ]; }; then
                rm -rf -- "$dir" || true
            fi
        elif [ -n "$meta" ] && [ -n "${TMP_ARCHIVE_DIR_META:-}" ] \
            && [ "$meta" = "$TMP_ARCHIVE_DIR_META" ]; then
            rm -rf -- "$dir" || true
        elif [ -z "${TMP_ARCHIVE_DIR_META:-}" ] && [ -d "$dir" ] \
            && [ -O "$dir" ]; then
            # Pre-capture fallback (no pin was ever taken, e.g. a symlink
            # swap before capture): keep the previous owner-checked logic.
            rm -rf -- "$dir" || true
        fi
    fi
    TMP_ARCHIVE_DIR=""
    TMP_ARCHIVE_DIR_META=""
    TMP_ARCHIVE_DIR_PRE_DEVINO=""
    TMP_ARCHIVE=""
    TMP_ARCHIVE_ID=""
}

terminate_active_child() {
    local pid="${ACTIVE_PID:-}"
    [ -n "$pid" ] || return 0
    ACTIVE_PID=""
    kill -TERM -- "$pid" 2> /dev/null || true
    sleep 0.05 2> /dev/null || true
    if kill -0 "$pid" 2> /dev/null; then
        kill -KILL -- "$pid" 2> /dev/null || true
    fi
    wait "$pid" 2> /dev/null || true
}

reconcile_published_archive() {
    if [ -n "${PUBLISHED_ARCHIVE:-}" ]; then
        return 0
    fi
    if [ "${PUBLISH_IN_FLIGHT:-0}" -ne 1 ] || [ -z "${TMP_ARCHIVE_ID:-}" ] || [ -z "${FINAL_ARCHIVE:-}" ]; then
        return 0
    fi
    local dst_id=""
    local dst_rc=0
    dst_id="$(file_identity_status "$FINAL_ARCHIVE" 2> /dev/null)" || dst_rc=$?
    if [ "$dst_rc" -eq 0 ] && [ -n "$dst_id" ] && [ "$dst_id" = "$TMP_ARCHIVE_ID" ]; then
        PUBLISHED_ARCHIVE="$FINAL_ARCHIVE"
        PUBLISH_IN_FLIGHT=0
        TMP_ARCHIVE=""
        TMP_ARCHIVE_ID=""
    elif [ "$dst_rc" -eq 3 ]; then
        PUBLISH_UNVERIFIED="$FINAL_ARCHIVE"
    fi
}

cleanup() {
    local status=$?
    trap - EXIT
    # Ignore further termination signals while cleanup runs so a second
    # signal cannot kill the shell and leak staging/file-list/temp files.
    trap '' TERM INT HUP
    terminate_active_child || true
    close_archive_fd || true
    if [ -n "${REPORT_DIR:-}" ] && [ -d "$REPORT_DIR" ]; then
        rm -rf -- "$REPORT_DIR" || true
    fi
    if [ -n "${FILE_LIST:-}" ] && [ -f "$FILE_LIST" ]; then
        rm -f -- "$FILE_LIST" || true
    fi
    # Remove the private temp archive directory (and any partial archive or
    # attacker-replaced entry inside it) without following symlinks. The
    # recorded directory identity prevents deleting a substituted directory.
    remove_private_archive_dir || true
    exit "$status"
}

handle_signal() {
    local sig="$1"
    local code="$2"
    trap '' TERM INT HUP
    terminate_active_child || true
    reconcile_published_archive || true
    if [ -n "${PUBLISHED_ARCHIVE:-}" ]; then
        log_warn "Diagnostic report interrupted by SIG${sig}; archive already published: ${PUBLISHED_ARCHIVE}; cleaning up remaining temporary files." || true
    elif [ -n "${PUBLISH_UNVERIFIED:-}" ]; then
        log_warn "Diagnostic report interrupted by SIG${sig}; publish outcome for ${PUBLISH_UNVERIFIED} is unverified (an archive may exist at the destination); cleaning up remaining temporary files." || true
    else
        log_warn "Diagnostic report interrupted by SIG${sig}; cleaning up partial output (no archive published)." || true
    fi
    exit "$code"
}

trap cleanup EXIT
trap 'handle_signal TERM 143' TERM
trap 'handle_signal INT 130' INT
trap 'handle_signal HUP 129' HUP

OUTPUT_DIR="${C640_SYSREPORT_OUTPUT_DIR:-$ROOT_DIR}"
BATTERY_DIR="${C640_SYSREPORT_BATTERY_DIR:-/sys/class/power_supply/BAT0}"
DEV_DIR="${C640_SYSREPORT_DEV_DIR:-/dev}"

# Hostname is required for redaction. Fail closed before collection and
# before creating any archive if discovery, validation, or escaping fails.
if ! REDACT_HOSTNAME_RAW="$(hostname 2> /dev/null)"; then
    log_error "Redaction failure: could not determine hostname for redaction; aborting without creating an archive."
    exit 1
fi
if [ -z "${REDACT_HOSTNAME_RAW//[[:space:]]/}" ]; then
    log_error "Redaction failure: hostname is empty or whitespace-only; cannot apply hostname redaction; aborting without creating an archive."
    exit 1
fi
case "$REDACT_HOSTNAME_RAW" in
    *[[:cntrl:]]*)
        log_error "Redaction failure: could not prepare hostname pattern for redaction: hostname contains newline or control characters; aborting without creating an archive."
        exit 1
        ;;
esac
REDACT_HOSTNAME=""
# Escape every ERE/sed metacharacter, backslash, and the chosen '#' delimiter.
if ! REDACT_HOSTNAME="$(printf '%s' "$REDACT_HOSTNAME_RAW" | sed 's/[][\\.^$*+?(){}|#]/\\&/g')"; then
    log_error "Redaction failure: could not prepare hostname pattern for redaction; aborting without creating an archive."
    exit 1
fi
case "$REDACT_HOSTNAME" in
    *[[:cntrl:]]*)
        log_error "Redaction failure: could not prepare hostname pattern for redaction: escaped hostname pattern contains control characters; aborting without creating an archive."
        exit 1
        ;;
esac
if [ -z "$REDACT_HOSTNAME" ] || [ -z "${REDACT_HOSTNAME//[[:space:]]/}" ]; then
    log_error "Redaction failure: prepared hostname pattern is empty; aborting without creating an archive."
    exit 1
fi

# Best-effort extra hostname forms (short <-> FQDN). Never fail closed.
REDACT_HOSTNAME_EXTRA_RAW=()
case "$REDACT_HOSTNAME_RAW" in
    *.*)
        _c640_hn_short="${REDACT_HOSTNAME_RAW%%.*}"
        # Avoid over-redaction for very short/common derived names.
        if [ "${#_c640_hn_short}" -ge 6 ] && [ "${_c640_hn_short,,}" != "${REDACT_HOSTNAME_RAW,,}" ]; then
            REDACT_HOSTNAME_EXTRA_RAW+=("$_c640_hn_short")
        fi
        ;;
    *)
        _c640_hn_domain="$(hostname -d 2> /dev/null || true)"
        _c640_hn_domain="${_c640_hn_domain%$'\n'}"
        _c640_hn_domain="${_c640_hn_domain%$'\r'}"
        if [ -n "$_c640_hn_domain" ] && [ "$_c640_hn_domain" != "(none)" ] && [[ $_c640_hn_domain != *[[:cntrl:][:space:]]* ]]; then
            _c640_hn_fqdn="${REDACT_HOSTNAME_RAW}.${_c640_hn_domain}"
            if [ "${_c640_hn_fqdn,,}" != "${REDACT_HOSTNAME_RAW,,}" ] && [[ ${_c640_hn_fqdn,,} == "${REDACT_HOSTNAME_RAW,,}."* ]]; then
                REDACT_HOSTNAME_EXTRA_RAW+=("$_c640_hn_fqdn")
            fi
        fi
        ;;
esac

REDACT_ARGS=(
    -E
    -e 's/([0-9A-Fa-f]{2}:){5}[0-9A-Fa-f]{2}/<MAC>/g'
    -e 's/([0-9A-Fa-f]{2}-){5}[0-9A-Fa-f]{2}/<MAC>/g'
    -e 's/([0-9A-Fa-f]{4}\.){2}[0-9A-Fa-f]{4}/<MAC>/g'
    -e 's/([0-9]{1,3}\.){3}[0-9]{1,3}/<IP>/g'
    -e 's/[0-9A-Fa-f]{1,4}(:[0-9A-Fa-f]{1,4})*::[0-9A-Fa-f]{0,4}(:[0-9A-Fa-f]{1,4})*/<IP6>/g'
    -e 's/::[0-9][0-9A-Fa-f]{0,3}(:[0-9A-Fa-f]{1,4})*/<IP6>/g'
    -e 's/::[Ff]{4}:([0-9]{1,3}\.){3}[0-9]{1,3}/<IP6>/g'
    -e 's/::[0-9A-Fa-f]{1,4}:[0-9A-Fa-f]{1,4}(:[0-9A-Fa-f]{1,4})+/<IP6>/g'
    -e 's/[0-9A-Fa-f]{1,4}(:[0-9A-Fa-f]{1,4}){3,}/<IP6>/g'
    -e 's/[A-Za-z0-9._%+-]+@[A-Za-z0-9.-]+\.[A-Za-z]{2,}/<EMAIL>/g'
    -e 's/[A-Za-z0-9._%+-]+@[A-Za-z0-9][A-Za-z0-9-]*/<EMAIL>/g'
    -e 's|/home/[A-Za-z0-9._-]+|/home/<USER>|g'
    -e 's/[Ss]erial[[:space:]]+[Nn]umber[[:space:]]*[:=]?[[:space:]]*[A-Za-z0-9][A-Za-z0-9_-]{2,}/<SERIAL>/g'
    -e 's/[Ss][Ee][Rr][Ii][Aa][Ll][Nn][Uu][Mm][Bb][Ee][Rr][[:space:]]*[:=]?[[:space:]]*[A-Za-z0-9][A-Za-z0-9_-]{2,}/<SERIAL>/g'
    -e 's/[Ss]erial[[:space:]]+[Nn][Oo]\.?[[:space:]]*[:=]?[[:space:]]*[A-Za-z0-9][A-Za-z0-9_-]{2,}/<SERIAL>/g'
    -e 's|([Ss])/[Nn][[:space:]]*[:=]?[[:space:]]*[A-Za-z0-9][A-Za-z0-9_-]{2,}|<SERIAL>|g'
    -e 's/[Ss][Nn][[:space:]]*[:=]?[[:space:]]*[A-Za-z0-9][A-Za-z0-9_-]{2,}/<SERIAL>/g'
    -e 's/[Ss][Ee][Rr][Ii][Aa][Ll][[:space:]]*[:=][[:space:]]*[A-Za-z0-9][A-Za-z0-9_-]{2,}/<SERIAL>/g'
    -e 's/[Ss][Ee][Rr][Ii][Aa][Ll][[:space:]]+[A-Za-z0-9][A-Za-z0-9_-]{2,}/<SERIAL>/g'
    -e 's/(^|[^A-Za-z0-9_])(SERIAL_NUMBER|[A-Za-z0-9_]+_SERIAL_NUMBER)=[^[:space:]]+/\1\2=<SERIAL>/gI'
)
# Unconditional hostname replacement (no boundary consumption) so repeated
# adjacent occurrences separated by punctuation/whitespace are all redacted.
# Longer forms must be redacted before shorter overlapping forms (R75-13):
# otherwise a short primary can partially replace an FQDN and leave a residual
# domain suffix.
_c640_hn_all_raw=("$REDACT_HOSTNAME_RAW")
if [ "${#REDACT_HOSTNAME_EXTRA_RAW[@]}" -gt 0 ]; then
    for _c640_hn_extra in "${REDACT_HOSTNAME_EXTRA_RAW[@]}"; do
        [ -n "$_c640_hn_extra" ] && _c640_hn_all_raw+=("$_c640_hn_extra")
    done
fi
# Sort by length descending so longer overlapping forms are redacted first.
_c640_hn_sorted_raw=()
for _c640_hn_extra in "${_c640_hn_all_raw[@]}"; do
    [ -n "$_c640_hn_extra" ] || continue
    _c640_hn_inserted=0
    _c640_hn_new_sorted=()
    for _c640_hn_existing in "${_c640_hn_sorted_raw[@]+"${_c640_hn_sorted_raw[@]}"}"; do
        if [ "$_c640_hn_inserted" -eq 0 ] && [ "${#_c640_hn_extra}" -gt "${#_c640_hn_existing}" ]; then
            _c640_hn_new_sorted+=("$_c640_hn_extra")
            _c640_hn_inserted=1
        fi
        _c640_hn_new_sorted+=("$_c640_hn_existing")
    done
    if [ "$_c640_hn_inserted" -eq 0 ]; then
        _c640_hn_new_sorted+=("$_c640_hn_extra")
    fi
    _c640_hn_sorted_raw=("${_c640_hn_new_sorted[@]+"${_c640_hn_new_sorted[@]}"}")
done
_c640_hn_seen_lower=" "
for _c640_hn_extra in "${_c640_hn_sorted_raw[@]+"${_c640_hn_sorted_raw[@]}"}"; do
    [ -n "$_c640_hn_extra" ] || continue
    _c640_hn_lower="${_c640_hn_extra,,}"
    case "$_c640_hn_seen_lower" in
        *" $_c640_hn_lower "*) continue ;;
    esac
    _c640_hn_seen_lower="${_c640_hn_seen_lower}${_c640_hn_lower} "
    # Primary was already validated/escaped; escape extras with same rules.
    if [ "$_c640_hn_extra" = "$REDACT_HOSTNAME_RAW" ]; then
        _c640_hn_extra_escaped="$REDACT_HOSTNAME"
    else
        _c640_hn_extra_escaped="$(printf '%s' "$_c640_hn_extra" | sed 's/[][\\.^$*+?(){}|#]/\\&/g')"
        [ -n "$_c640_hn_extra_escaped" ] || continue
        case "$_c640_hn_extra_escaped" in
            *[[:cntrl:]]*) continue ;;
        esac
    fi
    REDACT_ARGS+=(-e "s#${_c640_hn_extra_escaped}#<HOSTNAME>#gI")
done
unset _c640_hn_extra _c640_hn_extra_escaped _c640_hn_short _c640_hn_domain _c640_hn_fqdn _c640_hn_extra_raw _c640_hn_all_raw _c640_hn_seen_lower _c640_hn_sorted_raw _c640_hn_lower _c640_hn_inserted _c640_hn_new_sorted _c640_hn_existing 2> /dev/null || true

wait_active_child() {
    local rc=0
    if wait "$ACTIVE_PID"; then
        rc=0
    else
        rc=$?
    fi
    ACTIVE_PID=""
    return "$rc"
}

run_blocking() {
    # Run a command in the background and wait interruptibly so trapped
    # signals terminate the active child promptly instead of being deferred
    # until a foreground child exits.
    "$@" &
    ACTIVE_PID=$!
    wait_active_child
}

run_blocking_stdout() {
    # Like run_blocking but redirects only the background child's stdout/
    # stderr, keeping the shell's stderr available for signal warnings.
    local out="$1"
    shift
    "$@" > "$out" 2> /dev/null &
    ACTIVE_PID=$!
    wait_active_child
}

run_redaction() {
    local input="$1"
    local output="$2"
    sed "${REDACT_ARGS[@]}" < "$input" > "$output" 2> /dev/null &
    ACTIVE_PID=$!
    wait_active_child
}

run_redaction_replace() {
    local src="$1"
    local dst="$2"
    mv -f -- "$src" "$dst" 2> /dev/null &
    ACTIVE_PID=$!
    wait_active_child
}

run_publish_mv() {
    mv -T -n -- "$TMP_ARCHIVE" "$FINAL_ARCHIVE" 2> /dev/null &
    ACTIVE_PID=$!
    wait_active_child
}

WARNED_SECTIONS=()
note_section_warning() {
    local category="$1"
    local section="$2"
    local message="$3"
    WARNED_SECTIONS+=("$section [$category]")
    log_warn "$message"
}

note_missing_tool() {
    local section="$1"
    local tool="$2"
    note_section_warning "missing-tool" "$section" \
        "Diagnostic section unavailable (missing tool '${tool}'): ${section}"
}

note_source_absent() {
    local section="$1"
    local source_desc="$2"
    note_section_warning "source-absent" "$section" \
        "Diagnostic section unavailable (optional source absent: ${source_desc}): ${section}"
}

record_collector_result() {
    local section="$1"
    local collector="$2"
    local rc="$3"
    local out="$REPORT_DIR/$section"
    if [ "$rc" -ne 0 ]; then
        if [ -s "$out" ]; then
            note_section_warning "incomplete-partial-output" "$section" \
                "Diagnostic section incomplete (collector '${collector}' exited ${rc} with partial output): ${section}"
        else
            note_section_warning "failed-empty-output" "$section" \
                "Diagnostic section failed (collector '${collector}' exited ${rc} with empty output): ${section}"
        fi
    elif [ ! -s "$out" ]; then
        note_section_warning "empty-output" "$section" \
            "Diagnostic section empty (collector '${collector}' succeeded with empty output): ${section}"
    fi
}

collect_command() {
    # $1=section $2=tool name for PATH lookup $3=collector label, rest=command
    local section="$1"
    local tool="$2"
    local collector="$3"
    shift 3
    local out="$REPORT_DIR/$section"
    local rc=0
    if ! command -v -- "$tool" > /dev/null 2>&1; then
        note_missing_tool "$section" "$tool"
        return 0
    fi
    if run_blocking_stdout "$out" "$@"; then
        rc=0
    else
        rc=$?
    fi
    record_collector_result "$section" "$collector" "$rc" "$out"
}

collect_cat() {
    # $1=section $2=source path $3=collector label
    local section="$1"
    local src="$2"
    local collector="$3"
    local out="$REPORT_DIR/$section"
    local rc=0
    if ! command -v -- cat > /dev/null 2>&1; then
        note_missing_tool "$section" cat
        return 0
    fi
    if run_blocking_stdout "$out" cat -- "$src"; then
        rc=0
    else
        rc=$?
    fi
    record_collector_result "$section" "$collector" "$rc" "$out"
}

make_staging_dir() {
    local label="$1"
    local dir="$2"
    if ! mkdir -p -- "$dir"; then
        log_error "Failed to create staging directory for ${label}: ${dir}; aborting without creating an archive."
        exit 1
    fi
}

if ! mkdir -p -- "$OUTPUT_DIR"; then
    log_error "Failed to create archive destination directory: $OUTPUT_DIR; aborting without creating an archive."
    exit 1
fi

REPORT_DIR_RAW=""
if ! REPORT_DIR_RAW="$(mktemp -d -- "${TMPDIR:-/tmp}/c640-sysreport-XXXXXX" 2> /dev/null)"; then
    REPORT_DIR_RAW=""
    log_error "Failed to create temporary staging directory; aborting without creating an archive."
    exit 1
fi
REPORT_DIR="$REPORT_DIR_RAW"
if ! REPORT_DIR="$(cd -- "$REPORT_DIR_RAW" && pwd)"; then
    REPORT_DIR="$REPORT_DIR_RAW"
    log_error "Failed to resolve temporary staging directory to an absolute path; aborting without creating an archive."
    exit 1
fi

log_section "Generating HP Pro c640 Linux Diagnostic Bundle"
log_info "Collecting system information into temporary folder: $REPORT_DIR..."

# 1. Hardware & DMI
make_staging_dir "hardware" "$REPORT_DIR/hardware"
collect_cat "hardware/dmi_product" "/sys/class/dmi/id/product_name" "cat"
collect_cat "hardware/dmi_family" "/sys/class/dmi/id/product_family" "cat"
collect_cat "hardware/bios_version" "/sys/class/dmi/id/bios_version" "cat"
collect_command "hardware/lspci.txt" "lspci" "lspci" lspci -nnk
collect_command "hardware/lsusb.txt" "lsusb" "lsusb" lsusb -tv

# 2. Kernel & OS
make_staging_dir "system" "$REPORT_DIR/system"
collect_command "system/uname.txt" "uname" "uname" uname -a
collect_cat "system/cmdline.txt" "/proc/cmdline" "cat"
collect_cat "system/os-release.txt" "/etc/os-release" "cat"
collect_cat "system/mem_sleep.txt" "/sys/power/mem_sleep" "cat"

# 3. Audio & PipeWire
make_staging_dir "audio" "$REPORT_DIR/audio"
LC_ALL=C collect_command "audio/aplay.txt" "aplay" "aplay" aplay -l
collect_command "audio/wpctl.txt" "wpctl" "wpctl" wpctl status

# 4. Fingerprint & EC
make_staging_dir "fingerprint_ec" "$REPORT_DIR/fingerprint_ec"
dev_nodes_found=0
for dev_node in "$DEV_DIR"/cros_*; do
    if [ -e "$dev_node" ] || [ -L "$dev_node" ]; then
        dev_nodes_found=1
        break
    fi
done
if [ "$dev_nodes_found" -eq 0 ]; then
    note_source_absent "fingerprint_ec/dev_nodes.txt" "no ${DEV_DIR}/cros_* device nodes"
else
    collect_command "fingerprint_ec/dev_nodes.txt" "ls" "ls" ls -la -- "$DEV_DIR"/cros_*
fi
if [ ! -d "$BATTERY_DIR" ]; then
    note_source_absent "fingerprint_ec/battery.txt" "battery directory ${BATTERY_DIR} not present"
elif [ ! -f "${BATTERY_DIR}/uevent" ] || [ ! -r "${BATTERY_DIR}/uevent" ]; then
    note_source_absent "fingerprint_ec/battery.txt" "battery uevent ${BATTERY_DIR}/uevent not present or unreadable"
else
    collect_cat "fingerprint_ec/battery.txt" "${BATTERY_DIR}/uevent" "cat"
fi

# 5. Dmesg Errors & Warnings
collect_command "system/dmesg_warnings.txt" "dmesg" "dmesg" dmesg -T -l err,warn

if [ "${#WARNED_SECTIONS[@]}" -gt 0 ]; then
    warning_summary="$(
        IFS=,
        printf '%s' "${WARNED_SECTIONS[*]}"
    )"
    log_warn "Diagnostic sections warnings summary (${#WARNED_SECTIONS[@]}): $warning_summary"
fi

# 6. Uniform privacy redaction across every collected file.
# Fail closed (#61): any failure aborts before tar, with no archive.
log_info "Redacting personal information (MAC/IP/email/hostname/home/serial)..."
if ! FILE_LIST="$(mktemp -- "${TMPDIR:-/tmp}/c640-sysreport-list.XXXXXX" 2> /dev/null)"; then
    FILE_LIST=""
    log_error "Redaction failure: could not create temporary file list; aborting without creating an archive."
    exit 1
fi
if ! run_blocking_stdout "$FILE_LIST" find -- "$REPORT_DIR" -type f -print0; then
    log_error "Redaction failure: failed to list collected files for redaction (find failed); aborting without creating an archive."
    exit 1
fi
if [ ! -s "$FILE_LIST" ]; then
    log_error "Redaction failure: no collected files were listed for redaction (find returned an empty list); aborting without creating an archive."
    exit 1
fi

REDACTION_FAILED=0
while IFS= read -r -d '' f; do
    tmp=""
    if ! tmp="$(mktemp -- "${f}.redact.XXXXXX" 2> /dev/null)"; then
        log_error "Redaction failure: could not create temporary redacted file for ${f#"$REPORT_DIR"/}; aborting without creating an archive."
        REDACTION_FAILED=1
        break
    fi
    if ! run_redaction "$f" "$tmp"; then
        log_error "Redaction failure for collected file: ${f#"$REPORT_DIR"/}; aborting without creating an archive."
        rm -f -- "$tmp" || true
        REDACTION_FAILED=1
        break
    fi
    if ! run_redaction_replace "$tmp" "$f"; then
        log_error "Redaction failure: could not replace collected file ${f#"$REPORT_DIR"/} with its redacted version; aborting without creating an archive."
        rm -f -- "$tmp" || true
        REDACTION_FAILED=1
        break
    fi
done < "$FILE_LIST"

if [ "$REDACTION_FAILED" -ne 0 ]; then
    log_error "Redaction failed: refusing to archive unredacted diagnostic data; no archive was created."
    exit 1
fi

# Compress into tar.gz inside a private mode-0700 directory created with
# mktemp -d under OUTPUT_DIR. The archive file is created with O_EXCL
# (noclobber) under umask 077 and kept open on TAR_FD: tar writes to that
# already-open descriptor and chmod uses /proc/self/fd, so a path/symlink
# swap cannot redirect truncation or chmod to another file. Normalized tar
# ownership metadata avoids storing the invoking username/group. The EXIT
# trap removes the private directory recursively without following symlinks.
TIMESTAMP="$(date '+%Y%m%d_%H%M%S')"
collision_index=0
FINAL_ARCHIVE="$OUTPUT_DIR/c640-diagnostic-${TIMESTAMP}.tar.gz"
# Pick an unused regular-file suffix for logging (publish still uses atomic
# no-clobber mv below and handles races). A directory or symlink at the base
# path is left for publish to reject or treat as a collision.
while [ -f "$FINAL_ARCHIVE" ] && [ ! -L "$FINAL_ARCHIVE" ]; do
    collision_index=$((collision_index + 1))
    FINAL_ARCHIVE="$OUTPUT_DIR/c640-diagnostic-${TIMESTAMP}_${collision_index}.tar.gz"
done
log_info "Compressing redacted report into $FINAL_ARCHIVE..."
if ! TMP_ARCHIVE_DIR="$(mktemp -d -- "$OUTPUT_DIR/.c640-diagnostic-XXXXXX" 2> /dev/null)"; then
    TMP_ARCHIVE_DIR=""
    log_error "Failed to create temporary archive directory in $OUTPUT_DIR; aborting without publishing an archive."
    exit 1
fi
# A setgid OUTPUT_DIR can cause mktemp -d to inherit the SGID bit (mode
# 2700). The private archive directory must be a non-symlink mode 0700
# directory (validated below). Do NOT use `chmod -h`: that option needs
# GNU coreutils 9.5+, but Ubuntu 24.04 (9.4), Debian 12 (9.1) and
# Ubuntu 22.04 (8.32) are supported and lack it. Instead capture the
# directory identity first (rejecting a symlink, a non-directory, a
# non-owner, or any mode other than exactly 0700/2700 before touching
# anything), skip the clear entirely when no SGID bit was inherited,
# and when SGID is present clear it on an O_NOFOLLOW-opened descriptor
# (python3, else perl): the open itself fails if the path was swapped
# for a symlink, and fstat must match the captured uid:dev:inode and
# exact 2700 mode before the mode is lowered to 0700. A capability
# chain is needed because python3 is absent from minimal Debian/Ubuntu
# installs while perl-base (with Fcntl) is part of their base systems.
# Fail closed if the inherited bit cannot be cleared.
TMP_ARCHIVE_DIR_META_PRE="$(directory_identity "$TMP_ARCHIVE_DIR" 2> /dev/null || true)"
if [ -z "$TMP_ARCHIVE_DIR_META_PRE" ]; then
    log_error "Failed to verify temporary archive directory is a private non-symlink directory owned by the current user; aborting without publishing an archive."
    exit 1
fi
# Pin the captured dev:inode immediately (meta format uid:mode:dev:ino is
# guaranteed by directory_identity) for BOTH the 0700 and 2700 branches:
# the recapture below and remove_private_archive_dir require this same
# dev:inode, so a directory swapped into the slot after capture is
# neither used nor deleted (F1).
IFS=: read -r _pre_uid _pre_mode _pre_dev _pre_ino <<< "$TMP_ARCHIVE_DIR_META_PRE"
TMP_ARCHIVE_DIR_PRE_DEVINO="${_pre_dev}:${_pre_ino}"
case "$TMP_ARCHIVE_DIR_META_PRE" in
    "${EUID:-$UID}:700:"*) ;;
    "${EUID:-$UID}:2700:"*)
        sgid_cleared=0
        if command -v python3 > /dev/null 2>&1 && python3 -I -c '
import os, sys, stat
a = sys.argv[2:]
path, dev, ino, uid = a[0], int(a[1]), int(a[2]), int(a[3])
fd = os.open(path, os.O_RDONLY | os.O_DIRECTORY | os.O_NOFOLLOW | os.O_CLOEXEC)
try:
    st = os.fstat(fd)
    if not stat.S_ISDIR(st.st_mode):
        raise SystemExit("not a directory")
    if (st.st_dev, st.st_ino) != (dev, ino):
        raise SystemExit("inode mismatch")
    if st.st_uid != uid:
        raise SystemExit("uid mismatch")
    if stat.S_IMODE(st.st_mode) != 0o2700:
        raise SystemExit("unexpected mode")
    os.fchmod(fd, 0o700)
finally:
    os.close(fd)
' -- "$TMP_ARCHIVE_DIR" "$_pre_dev" "$_pre_ino" "$_pre_uid" 2> /dev/null; then
            sgid_cleared=1
        fi
        if [ "$sgid_cleared" -ne 1 ] && command -v perl > /dev/null 2>&1 && perl -MFcntl -e '
my ($path, $dev, $ino, $uid) = @ARGV;
sysopen(my $fh, $path, Fcntl::O_RDONLY() | Fcntl::O_DIRECTORY() | Fcntl::O_NOFOLLOW()) or exit 1;
my @st = stat($fh) or exit 1;
exit 1 unless ($st[2] & 0170000) == 0040000;
exit 1 unless $st[0] == $dev && $st[1] == $ino;
exit 1 unless $st[4] == $uid;
exit 1 unless ($st[2] & 07777) == 02700;
chmod(0700, "/proc/self/fd/" . fileno($fh)) or exit 1;
close($fh);
' -- "$TMP_ARCHIVE_DIR" "$_pre_dev" "$_pre_ino" "$_pre_uid" 2> /dev/null; then
            sgid_cleared=1
        fi
        if [ "$sgid_cleared" -ne 1 ]; then
            log_error "Failed to clear inherited setgid bit on temporary archive directory; aborting without publishing an archive."
            exit 1
        fi
        ;;
    *)
        log_error "Temporary archive directory is not mode 0700 and owned by the current user; aborting without publishing an archive."
        exit 1
        ;;
esac
# Recapture into a temp var first (F1): TMP_ARCHIVE_DIR_META is assigned
# only after the recaptured identity is proven to be mode 0700 AND the
# same pinned dev:inode, so a swapped-in directory can never become the
# cleanup target on an abort path below.
TMP_ARCHIVE_DIR_META_RECAP="$(directory_identity "$TMP_ARCHIVE_DIR" 2> /dev/null || true)"
if [ -z "$TMP_ARCHIVE_DIR_META_RECAP" ]; then
    log_error "Failed to verify temporary archive directory is a private non-symlink directory owned by the current user; aborting without publishing an archive."
    exit 1
fi
case "$TMP_ARCHIVE_DIR_META_RECAP" in
    "${EUID:-$UID}:700:"*) ;;
    *)
        log_error "Temporary archive directory is not mode 0700 and owned by the current user; aborting without publishing an archive."
        exit 1
        ;;
esac
case "$TMP_ARCHIVE_DIR_META_RECAP" in
    "${EUID:-$UID}:700:${TMP_ARCHIVE_DIR_PRE_DEVINO}") ;;
    *)
        case "$TMP_ARCHIVE_DIR_META_PRE" in
            "${EUID:-$UID}:2700:"*)
                log_error "Temporary archive directory changed while clearing inherited setgid bit; aborting without publishing an archive."
                ;;
            *)
                log_error "Temporary archive directory changed after identity capture; aborting without publishing an archive."
                ;;
        esac
        exit 1
        ;;
esac
TMP_ARCHIVE_DIR_META="$TMP_ARCHIVE_DIR_META_RECAP"
TMP_ARCHIVE="$TMP_ARCHIVE_DIR/archive.tar.gz"
SAVED_UMASK="$(umask)"
umask 077
set -C
ARCHIVE_OPENED=0
if { exec {TAR_FD}> "$TMP_ARCHIVE"; } 2> /dev/null; then
    ARCHIVE_OPENED=1
fi
set +C
umask "$SAVED_UMASK"
if [ "$ARCHIVE_OPENED" -ne 1 ]; then
    TAR_FD=""
    log_error "Failed to create temporary archive in $OUTPUT_DIR; aborting without publishing an archive."
    exit 1
fi
# Confirm the directory path still identifies the private directory we
# created, and that the already-open descriptor matches the path identity.
CURRENT_DIR_META="$(directory_identity "$TMP_ARCHIVE_DIR" 2> /dev/null || true)"
if [ -z "$CURRENT_DIR_META" ] || [ "$CURRENT_DIR_META" != "$TMP_ARCHIVE_DIR_META" ]; then
    log_error "Temporary archive directory changed during setup; aborting without publishing an archive."
    exit 1
fi
if ! TMP_ARCHIVE_ID="$(file_identity "$TMP_ARCHIVE" 2> /dev/null)"; then
    TMP_ARCHIVE_ID=""
    log_error "Failed to verify temporary archive is a regular non-symlink file with a recorded identity; aborting without publishing an archive."
    exit 1
fi
TMP_ARCHIVE_FD_ID="$(fd_identity "$TAR_FD" 2> /dev/null || true)"
if [ -z "$TMP_ARCHIVE_FD_ID" ] || [ "$TMP_ARCHIVE_FD_ID" != "$TMP_ARCHIVE_ID" ]; then
    log_error "Failed to verify temporary archive identity matches the open file descriptor; aborting without publishing an archive."
    exit 1
fi
create_diagnostic_tar() {
    # Unset (not empty-assign: TAPE='' makes GNU tar fail) archive-affecting
    # inherited env so tar cannot redirect output; bind output explicitly to
    # stdout (-f -) which is already duped to the open archive descriptor.
    unset TAPE TAR_OPTIONS TAR_ARCHIVE
    umask 077
    exec tar --owner=0 --group=0 --numeric-owner -czf - -C "$REPORT_DIR" -- . >&"$TAR_FD"
}
if ! run_blocking create_diagnostic_tar; then
    log_error "Failed to create diagnostic archive; aborting without publishing an archive."
    exit 1
fi
if ! chmod 600 -- "/proc/self/fd/$TAR_FD"; then
    log_error "Failed to set restrictive permissions (0600) on diagnostic archive; aborting without publishing an archive."
    exit 1
fi
current_archive_id="$(file_identity "$TMP_ARCHIVE" 2> /dev/null || true)"
if [ -z "$current_archive_id" ] || [ "$current_archive_id" != "$TMP_ARCHIVE_ID" ]; then
    log_error "Failed to publish diagnostic archive: temporary archive identity changed or disappeared before publish; aborting without publishing an archive."
    exit 1
fi
if ! run_blocking_stdout /dev/null gzip -t -- "$TMP_ARCHIVE"; then
    log_error "Failed to create diagnostic archive: temporary archive is missing, unreadable, or incomplete; aborting without publishing an archive."
    exit 1
fi
current_archive_id="$(file_identity "$TMP_ARCHIVE" 2> /dev/null || true)"
if [ -z "$current_archive_id" ] || [ "$current_archive_id" != "$TMP_ARCHIVE_ID" ]; then
    log_error "Failed to publish diagnostic archive: temporary archive identity changed or disappeared before publish; aborting without publishing an archive."
    exit 1
fi
close_archive_fd || true

# Publish with GNU mv -T -n (single-file, no-clobber). GNU mv -n returns 0
# when it skips an existing destination, so success is verified strictly by
# destination dev:inode matching the original temporary archive, never by
# the temporary path disappearing. Existing regular files or symlinks cause
# a unique _N suffix; directories (including from a race) abort without
# touching them. An unverified/recreated temporary path is never moved.
PUBLISH_IN_FLIGHT=1
while :; do
    src_id="$(file_identity "$TMP_ARCHIVE" 2> /dev/null || true)"
    if [ -z "$src_id" ] || [ "$src_id" != "$TMP_ARCHIVE_ID" ]; then
        log_error "Failed to publish diagnostic archive: temporary archive was replaced or disappeared before publish; aborting without publishing an archive."
        exit 1
    fi
    run_publish_mv || true
    dst_rc=0
    dst_id="$(file_identity_status "$FINAL_ARCHIVE" 2> /dev/null)" || dst_rc=$?
    if [ "$dst_rc" -eq 0 ] && [ -n "$dst_id" ] && [ "$dst_id" = "$TMP_ARCHIVE_ID" ]; then
        PUBLISHED_ARCHIVE="$FINAL_ARCHIVE"
        PUBLISH_IN_FLIGHT=0
        TMP_ARCHIVE=""
        TMP_ARCHIVE_ID=""
        break
    fi
    if [ "$dst_rc" -eq 3 ]; then
        PUBLISH_UNVERIFIED="$FINAL_ARCHIVE"
        PUBLISH_IN_FLIGHT=0
        log_error "Failed to verify published archive at $FINAL_ARCHIVE after rename: publish outcome is unverified (an archive may exist at the destination); aborting."
        exit 1
    fi
    if [ "$dst_rc" -eq 2 ] && [ -d "$FINAL_ARCHIVE" ] && [ ! -L "$FINAL_ARCHIVE" ]; then
        log_error "Destination archive path is a directory: $FINAL_ARCHIVE; aborting without publishing an archive."
        exit 1
    fi
    if [ "$dst_rc" -eq 0 ] || [ "$dst_rc" -eq 2 ] \
        || [ -e "$FINAL_ARCHIVE" ] || [ -L "$FINAL_ARCHIVE" ]; then
        src_id="$(file_identity "$TMP_ARCHIVE" 2> /dev/null || true)"
        if [ -z "$src_id" ] || [ "$src_id" != "$TMP_ARCHIVE_ID" ]; then
            log_error "Failed to publish diagnostic archive to $FINAL_ARCHIVE: temporary archive was replaced or disappeared before retrying; aborting without publishing an archive."
            exit 1
        fi
        collision_index=$((collision_index + 1))
        FINAL_ARCHIVE="$OUTPUT_DIR/c640-diagnostic-${TIMESTAMP}_${collision_index}.tar.gz"
        continue
    fi
    src_id="$(file_identity "$TMP_ARCHIVE" 2> /dev/null || true)"
    if [ -z "$src_id" ] || [ "$src_id" != "$TMP_ARCHIVE_ID" ]; then
        log_error "Failed to publish diagnostic archive: temporary archive was replaced or disappeared without a verified destination; aborting without publishing an archive."
        exit 1
    fi
    log_error "Failed to publish diagnostic archive to $FINAL_ARCHIVE; aborting without publishing an archive."
    exit 1
done

log_success "Diagnostic report generated successfully: $FINAL_ARCHIVE"
echo "You can attach this file when opening issues or seeking community assistance: $FINAL_ARCHIVE"
echo "NOTE: Best-effort pattern-based redaction rules were applied (including the discovered hostname and, when safely derivable, its ordinary short/FQDN form; very short derived names may be skipped to avoid over-redaction), but this is not guaranteed anonymization. Review the bundle before sharing."
exit 0
