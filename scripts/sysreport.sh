#!/usr/bin/env bash
# SPDX-License-Identifier: MIT
# scripts/sysreport.sh - Unified System Diagnostic & Hardware Report Generator for HP Pro c640
#
# Fail-closed redaction (#61): any redaction failure (including failure to
# list collected files with find) aborts before an archive is created,
# exits non-zero, and never publishes or describes an unredacted bundle as
# redacted. An EXIT trap removes the staging directory, the file list, and
# any partial temporary archive on every exit path. The archive is built
# under umask 077 to a temporary name and chmod 600 before being moved
# into place, so the published archive is mode 0600.
#
# Missing/empty optional collectors only warn (per-section warning plus a
# final missing-sections summary); they do not fail an otherwise fully
# redacted bundle. Only collector misses are warn-only: redaction/listing
# failures always abort, and tar/publish failures also abort nonzero
# without publishing an archive.
#
# Env seams:
#   C640_SYSREPORT_OUTPUT_DIR - archive destination (default: repo root)
set -e
set -o pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
ROOT_DIR="$(cd "$SCRIPT_DIR/.." && pwd)"

# shellcheck source=lib/logger.sh
source "$ROOT_DIR/lib/logger.sh"

REPORT_DIR="$(mktemp -d -t c640-sysreport-XXXXXX)"
FILE_LIST=""
TMP_ARCHIVE=""

cleanup() {
    if [ -n "${REPORT_DIR:-}" ] && [ -d "$REPORT_DIR" ]; then
        rm -rf -- "$REPORT_DIR" || true
    fi
    if [ -n "${FILE_LIST:-}" ] && [ -f "$FILE_LIST" ]; then
        rm -f -- "$FILE_LIST" || true
    fi
    # Only the temporary archive name is removed here. After the final
    # mv, TMP_ARCHIVE is cleared, so the published archive is kept.
    if [ -n "${TMP_ARCHIVE:-}" ] && [ -f "$TMP_ARCHIVE" ]; then
        rm -f -- "$TMP_ARCHIVE" || true
    fi
}
trap cleanup EXIT

OUTPUT_DIR="${C640_SYSREPORT_OUTPUT_DIR:-$ROOT_DIR}"
ARCHIVE_NAME="c640-diagnostic-$(date '+%Y%m%d_%H%M%S').tar.gz"
FINAL_ARCHIVE="$OUTPUT_DIR/$ARCHIVE_NAME"
if ! mkdir -p "$OUTPUT_DIR"; then
    log_error "Redaction failure: could not create archive destination directory: $OUTPUT_DIR; aborting without creating an archive."
    exit 1
fi

# sed rules applied to every collected text file before bundling so personal
# information (MAC/IP/email/hostname/home dirs/serial numbers) never ships.
REDACT_HOSTNAME_RAW="$(hostname 2> /dev/null || true)"
REDACT_HOSTNAME=""
if [ -n "$REDACT_HOSTNAME_RAW" ]; then
    if ! REDACT_HOSTNAME="$(printf '%s' "$REDACT_HOSTNAME_RAW" | sed 's/[][\.|$(){}?+*^]/\\&/g')"; then
        log_error "Redaction failure: could not prepare hostname pattern for redaction; aborting without creating an archive."
        exit 1
    fi
fi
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
)
if [ -n "$REDACT_HOSTNAME" ]; then
    REDACT_ARGS+=(
        -e "s/([^A-Za-z0-9_])${REDACT_HOSTNAME}([^A-Za-z0-9_])/\\1<HOSTNAME>\\2/Ig"
        -e "s/^${REDACT_HOSTNAME}([^A-Za-z0-9_])/<HOSTNAME>\\1/Ig"
        -e "s/([^A-Za-z0-9_])${REDACT_HOSTNAME}\$/<HOSTNAME>\\1/Ig"
        -e "s/^${REDACT_HOSTNAME}\$/<HOSTNAME>/Ig"
    )
fi

redact() {
    sed "${REDACT_ARGS[@]}"
}

MISSING_SECTIONS=()
note_missing_section() {
    MISSING_SECTIONS+=("$1")
    log_warn "Diagnostic section missing or empty: $1"
}

check_collected_file() {
    # $1 = collected file path, $2 = section name shown in warnings
    if [ ! -s "$1" ]; then
        note_missing_section "$2"
    fi
}

log_section "Generating HP Pro c640 Linux Diagnostic Bundle"
log_info "Collecting system information into temporary folder: $REPORT_DIR..."

# 1. Hardware & DMI
mkdir -p "$REPORT_DIR/hardware"
cat /sys/class/dmi/id/product_name > "$REPORT_DIR/hardware/dmi_product" 2> /dev/null || true
check_collected_file "$REPORT_DIR/hardware/dmi_product" "hardware/dmi_product"
cat /sys/class/dmi/id/product_family > "$REPORT_DIR/hardware/dmi_family" 2> /dev/null || true
check_collected_file "$REPORT_DIR/hardware/dmi_family" "hardware/dmi_family"
cat /sys/class/dmi/id/bios_version > "$REPORT_DIR/hardware/bios_version" 2> /dev/null || true
check_collected_file "$REPORT_DIR/hardware/bios_version" "hardware/bios_version"
lspci -nnk > "$REPORT_DIR/hardware/lspci.txt" 2> /dev/null || true
check_collected_file "$REPORT_DIR/hardware/lspci.txt" "hardware/lspci.txt"
lsusb -tv > "$REPORT_DIR/hardware/lsusb.txt" 2> /dev/null || true
check_collected_file "$REPORT_DIR/hardware/lsusb.txt" "hardware/lsusb.txt"

# 2. Kernel & OS
mkdir -p "$REPORT_DIR/system"
uname -a > "$REPORT_DIR/system/uname.txt" 2> /dev/null || true
check_collected_file "$REPORT_DIR/system/uname.txt" "system/uname.txt"
cat /proc/cmdline > "$REPORT_DIR/system/cmdline.txt" 2> /dev/null || true
check_collected_file "$REPORT_DIR/system/cmdline.txt" "system/cmdline.txt"
cat /etc/os-release > "$REPORT_DIR/system/os-release.txt" 2> /dev/null || true
check_collected_file "$REPORT_DIR/system/os-release.txt" "system/os-release.txt"
cat /sys/power/mem_sleep > "$REPORT_DIR/system/mem_sleep.txt" 2> /dev/null || true
check_collected_file "$REPORT_DIR/system/mem_sleep.txt" "system/mem_sleep.txt"

# 3. Audio & PipeWire
mkdir -p "$REPORT_DIR/audio"
if command -v aplay > /dev/null 2>&1; then
    LC_ALL=C aplay -l > "$REPORT_DIR/audio/aplay.txt" 2> /dev/null || true
fi
check_collected_file "$REPORT_DIR/audio/aplay.txt" "audio/aplay.txt"
if command -v wpctl > /dev/null 2>&1; then
    wpctl status > "$REPORT_DIR/audio/wpctl.txt" 2> /dev/null || true
fi
check_collected_file "$REPORT_DIR/audio/wpctl.txt" "audio/wpctl.txt"

# 4. Fingerprint & EC
mkdir -p "$REPORT_DIR/fingerprint_ec"
ls -la /dev/cros_* > "$REPORT_DIR/fingerprint_ec/dev_nodes.txt" 2> /dev/null || true
check_collected_file "$REPORT_DIR/fingerprint_ec/dev_nodes.txt" "fingerprint_ec/dev_nodes.txt"
if [ -d "/sys/class/power_supply/BAT0" ]; then
    cat /sys/class/power_supply/BAT0/uevent > "$REPORT_DIR/fingerprint_ec/battery.txt" 2> /dev/null || true
fi
check_collected_file "$REPORT_DIR/fingerprint_ec/battery.txt" "fingerprint_ec/battery.txt"

# 5. Dmesg Errors & Warnings
dmesg -T -l err,warn > "$REPORT_DIR/system/dmesg_warnings.txt" 2> /dev/null || true
check_collected_file "$REPORT_DIR/system/dmesg_warnings.txt" "system/dmesg_warnings.txt"

if [ "${#MISSING_SECTIONS[@]}" -gt 0 ]; then
    missing_summary="$(
        IFS=,
        printf '%s' "${MISSING_SECTIONS[*]}"
    )"
    log_warn "Missing or empty diagnostic sections (${#MISSING_SECTIONS[@]}): $missing_summary"
fi

# 6. Uniform privacy redaction across every collected file.
# Fail closed (#61): any failure aborts before tar, with no archive.
log_info "Redacting personal information (MAC/IP/email/hostname/home/serial)..."
FILE_LIST="$(mktemp "${TMPDIR:-/tmp}/c640-sysreport-list.XXXXXX")"
if ! find "$REPORT_DIR" -type f -print0 > "$FILE_LIST"; then
    log_error "Redaction failure: failed to list collected files for redaction (find failed); aborting without creating an archive."
    exit 1
fi

REDACTION_FAILED=0
while IFS= read -r -d '' f; do
    tmp="${f}.redact.$$"
    if ! redact < "$f" > "$tmp" 2> /dev/null; then
        log_error "Redaction failure for collected file: ${f#"$REPORT_DIR"/}; aborting without creating an archive."
        rm -f "$tmp" || true
        REDACTION_FAILED=1
        break
    fi
    if ! mv -f "$tmp" "$f"; then
        log_error "Redaction failure: could not replace collected file ${f#"$REPORT_DIR"/} with its redacted version; aborting without creating an archive."
        rm -f "$tmp" || true
        REDACTION_FAILED=1
        break
    fi
done < "$FILE_LIST"

if [ "$REDACTION_FAILED" -ne 0 ]; then
    log_error "Redaction failed: refusing to archive unredacted diagnostic data; no archive was created."
    exit 1
fi

# Compress into tar.gz. Build to a temporary name under umask 077, chmod
# 600, then move into place; the EXIT trap removes only the temp name, so
# a finished archive survives the trap while a partial one does not.
log_info "Compressing redacted report into $ARCHIVE_NAME..."
# The output directory is trusted to the invoking user's account, but a
# predictable temporary name in it could still be pre-planted as a symlink
# (e.g. by a concurrent local process). mktemp creates an unpredictable
# O_EXCL regular file (mode 0600), so tar can never be steered into
# truncating a planted symlink target; tar truncating this mktemp-owned
# file itself is safe. A mktemp failure aborts nonzero via set -e and the
# EXIT trap, publishing nothing.
TMP_ARCHIVE="$(mktemp "$OUTPUT_DIR/.c640-diagnostic-XXXXXX")"
if ! (
    umask 077
    tar -czf "$TMP_ARCHIVE" -C "$REPORT_DIR" .
); then
    log_error "Failed to create diagnostic archive; aborting without publishing an archive."
    exit 1
fi
if ! chmod 600 "$TMP_ARCHIVE"; then
    log_error "Failed to set restrictive permissions (0600) on diagnostic archive; aborting without publishing an archive."
    exit 1
fi
if [ -d "$FINAL_ARCHIVE" ]; then
    log_error "Destination archive path is a directory: $FINAL_ARCHIVE; aborting without publishing an archive."
    exit 1
fi
if ! mv -f "$TMP_ARCHIVE" "$FINAL_ARCHIVE"; then
    log_error "Failed to publish diagnostic archive to $FINAL_ARCHIVE; aborting."
    exit 1
fi
TMP_ARCHIVE=""

log_success "Diagnostic report generated successfully: $ARCHIVE_NAME"
echo "You can attach this file when opening issues or seeking community assistance."
echo "NOTE: The bundle is redacted, but double-check it before sharing."
exit 0
