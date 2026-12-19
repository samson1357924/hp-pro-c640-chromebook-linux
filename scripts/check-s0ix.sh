#!/usr/bin/env bash
# SPDX-License-Identifier: MIT
# scripts/check-s0ix.sh - Automated S0ix Modern Standby & Package C-State Diagnostics for HP Pro c640
#
# Exit codes (#66, documented):
#   0  pass / assessable
#        --test-suspend: SLP_S0 residency delta >= PASS_THRESHOLD_US, where
#        PASS_THRESHOLD_US = SUSPEND_SECONDS * 700000 us (70% of the
#        configured suspend window; default 10s => 7000000 us / 7s). The
#        delta is measured between the effective BEFORE sample taken
#        immediately before suspend and the AFTER sample taken immediately
#        after resume; the pre-/post-sleep waits are excluded. A small sudo
#        handoff gap remains, so the delta brackets the suspend rather than
#        being a suspend-only counter.
#        info mode: s2idle is advertised AND the PMC counter is readable
#        and numeric. No suspend test is run in info mode, so 0 there
#        means "supported and assessable", not a residency pass.
#   1  fail
#        --test-suspend: delta == 0 (SLP_S0 counter did not increase / no
#        SLP_S0 residency was measured), or rtcwake is missing or exits
#        non-zero (captured explicitly).
#   2  partial
#        --test-suspend: 0 < delta < PASS_THRESHOLD_US (70% of the
#        configured suspend window).
#   3  unavailable
#        --test-suspend pre-suspend: mem_sleep unreadable/empty, s2idle not
#        advertised, PMC SLP_S0 counter unavailable before suspend (early
#        availability gate, or the effective-baseline re-read immediately
#        before suspend after the pre-sleep wait), or the privileged rtcwake
#        availability probe itself could not run (sudo/shell probe failure;
#        a missing rtcwake executable is exit 1).
#        --test-suspend post-suspend: PMC SLP_S0 counter unavailable after
#        suspend, or delta < 0 (counter reset/wrap: measurement invalid and
#        not comparable).
#        PMC counter availability failures are distinguished: privileged
#        access failure (sudo unavailable/denied/auth failed, or sudo test
#        probes unavailable), path missing (debugfs not mounted /
#        intel_pmc_core not loaded), non-regular path, privileged read
#        failure, or invalid counter value (non-numeric or > signed 64-bit
#        max 9223372036854775807). Counter validation accepts ASCII decimal
#        digits with optional surrounding ASCII whitespace (trimmed);
#        duration env values require ASCII decimal digits only (no
#        whitespace), regardless of locale.
#        Counter probes use the same privilege as the read (sudo), never
#        an unprivileged path gate. rtcwake availability is probed with the
#        same privileged sudo environment used to execute it (missing
#        rtcwake is exit 1; failed sudo/shell probe is exit 3). A failed read
#        is never treated as 0.
#        info mode: s2idle absent, mem_sleep unavailable, and/or PMC
#        unavailable also returns 3: the diagnostic cannot assess S0ix.
#   64 usage/config error
#        unknown option or extra positional argument, or invalid
#        C640_S0IX_*_SECONDS value (unsigned ASCII decimal integers with no
#        surrounding whitespace: SUSPEND 1..86400, PRE/POST 0..86400;
#        leading zeros normalized).
#        No suspend/rtcwake is run.
#
# Env seams (used by tests; production defaults preserved):
#   C640_PMC_DIR                    default /sys/kernel/debug/pmc_core
#   C640_MEM_SLEEP_FILE             default /sys/power/mem_sleep
#   C640_S0IX_PRE_SLEEP_SECONDS     default 3   (0..86400; the effective
#                                   BEFORE baseline is re-sampled immediately
#                                   after this wait, immediately before suspend)
#   C640_S0IX_SUSPEND_SECONDS       default 10  (1..86400)
#   C640_S0IX_POST_SLEEP_SECONDS    default 2   (0..86400; the AFTER sample is
#                                   taken immediately after resume, before
#                                   this wait elapses)
#   C640_S0IX_MOUNTS_FILE           default /proc/mounts (test-only seam:
#                                   debugfs mount detection)
# Test-only env seam C640_PRIV_PMC_DIR is handled by tests/check-s0ix-test.sh's
# sudo stub, not by this script.
#
# Privilege/mount model (R75-02):
#   Debugfs is typically root-only (0700). This script never relaxes
#   debugfs permissions; it probes existence/type/read with sudo. The
#   debugfs mount probe only applies to the default PMC path: it checks the
#   mounts table (C640_S0IX_MOUNTS_FILE) for debugfs at /sys/kernel/debug,
#   skips any mount attempt when the table already shows debugfs mounted
#   there, and only attempts `sudo mount -t debugfs none /sys/kernel/debug`
#   when it is not already mounted and sudo itself is available.
#   A customized C640_PMC_DIR never triggers an automatic mount.
#   PMC substate_requirements is checked and read with sudo as well.
set -e

usage() {
    cat << 'EOF'
Usage: scripts/check-s0ix.sh [--test-suspend|-t]
       scripts/check-s0ix.sh [--help|-h]

Info mode (default) reports s2idle support and the current SLP_S0
residency counter without suspending. --test-suspend performs an
rtcwake freeze suspend and measures the SLP_S0 delta. Test mode requires
mem_sleep to advertise s2idle and a valid BEFORE PMC counter, otherwise
it returns 3 before sleeping or invoking rtcwake. The delta is the
effective BEFORE sample taken immediately before suspend (re-read after
the pre-sleep wait) to the AFTER sample taken immediately after resume
(before the post-sleep wait): the pre-/post-sleep waits are excluded, a
small sudo handoff gap remains, so the delta brackets the suspend rather
than being a suspend-only counter. The requested suspend window sets the
70% pass threshold; delta is measured over that bracketing interval.

Exit codes:
  0  pass (test: delta >= 70% of configured suspend window,
     i.e. SUSPEND_SECONDS * 700000 us; default 10s => 7000000 us;
     info: s2idle advertised and PMC readable/numeric)
  1  fail (test: delta == 0 / SLP_S0 counter did not increase /
     no residency measured; or rtcwake missing in the privileged sudo
     environment / non-zero)
  2  partial (test: 0 < delta < 70% of configured suspend window)
  3  unavailable (mem_sleep unreadable/empty, s2idle not advertised;
     PMC counter unavailable at BEFORE/AFTER read (including the
     effective-baseline re-read immediately before suspend): privilege/sudo
     failure, missing path/debugfs not mounted/module not loaded,
     non-regular path, read failure, non-numeric/out-of-range value
     (counter accepts ASCII digits with optional surrounding ASCII
     whitespace, trimmed); delta < 0 counter reset/wrap => invalid/
     not-comparable measurement; privileged rtcwake availability probe
     failure; info mode also when s2idle/mem_sleep/PMC unavailable)
 64  usage/config error (unknown option, extra argument, or invalid
     C640_S0IX_*_SECONDS value: ASCII decimal digits only, no
     surrounding whitespace; no suspend or rtcwake is run)

Env seams (production defaults preserved):
  C640_PMC_DIR                  default /sys/kernel/debug/pmc_core
  C640_MEM_SLEEP_FILE           default /sys/power/mem_sleep
  C640_S0IX_PRE_SLEEP_SECONDS   default 3  (0..86400; effective BEFORE
                                baseline re-sampled after this wait,
                                immediately before suspend)
  C640_S0IX_SUSPEND_SECONDS     default 10 (1..86400; pass threshold is
                                70% of this: SUSPEND_SECONDS * 700000 us)
  C640_S0IX_POST_SLEEP_SECONDS  default 2  (0..86400; AFTER sampled
                                immediately after resume, before this
                                wait elapses)
  C640_S0IX_MOUNTS_FILE         default /proc/mounts (test-only seam
                                for debugfs mount detection)
EOF
}

usage_error() {
    echo "Error: $1" >&2
    echo >&2
    usage >&2
    exit 64
}

# Strict CLI parsing happens before sourcing logger/syscheck, touching
# hardware, or creating any log file.
MODE=""
if [ "$#" -eq 0 ]; then
    MODE="info"
elif [ "$#" -gt 1 ]; then
    usage_error "expected at most one argument, got $#"
else
    case "$1" in
        -t | --test-suspend)
            MODE="test"
            ;;
        -h | --help)
            usage
            exit 0
            ;;
        *)
            usage_error "unknown argument: $1"
            ;;
    esac
fi

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
ROOT_DIR="$(cd "$SCRIPT_DIR/.." && pwd)"

# shellcheck source=lib/logger.sh
source "$ROOT_DIR/lib/logger.sh"
# shellcheck source=lib/syscheck.sh
source "$ROOT_DIR/lib/syscheck.sh"

DEFAULT_PMC_DIR="/sys/kernel/debug/pmc_core"
PMC_DIR="${C640_PMC_DIR:-$DEFAULT_PMC_DIR}"
PMC_COUNTER_FILE="$PMC_DIR/slp_s0_residency_usec"
SUBSTATE_REQUIREMENTS_FILE="$PMC_DIR/substate_requirements"
MEM_SLEEP_FILE="${C640_MEM_SLEEP_FILE:-/sys/power/mem_sleep}"
S0IX_MOUNTS_FILE="${C640_S0IX_MOUNTS_FILE:-/proc/mounts}"
S2IDLE_AVAILABLE=0
PMC_AVAILABLE=0
PMC_VALUE=""
PMC_ERROR=""
PASS_THRESHOLD_US=0

validate_duration_seam() {
    local LC_ALL=C
    local name="$1"
    local raw="$2"
    local min="$3"
    local out_var="$4"
    local normalized=""
    if ! [[ "$raw" =~ ^[0123456789]+$ ]]; then
        log_error "Invalid $name='$raw': must be a non-negative ASCII integer in range ${min}..86400 (digits only)."
        exit 64
    fi
    normalized="${raw#"${raw%%[!0]*}"}"
    normalized="${normalized:-0}"
    if [ "${#normalized}" -gt 5 ] || [ "$normalized" -lt "$min" ] || [ "$normalized" -gt 86400 ]; then
        log_error "Invalid $name='$raw': must be in range ${min}..86400 seconds."
        exit 64
    fi
    printf -v "$out_var" '%s' "$normalized"
}

PRE_SLEEP_SECONDS=""
SUSPEND_SECONDS=""
POST_SLEEP_SECONDS=""
validate_duration_seam "C640_S0IX_PRE_SLEEP_SECONDS" "${C640_S0IX_PRE_SLEEP_SECONDS-3}" 0 PRE_SLEEP_SECONDS
validate_duration_seam "C640_S0IX_SUSPEND_SECONDS" "${C640_S0IX_SUSPEND_SECONDS-10}" 1 SUSPEND_SECONDS
validate_duration_seam "C640_S0IX_POST_SLEEP_SECONDS" "${C640_S0IX_POST_SLEEP_SECONDS-2}" 0 POST_SLEEP_SECONDS
PASS_THRESHOLD_US=$((SUSPEND_SECONDS * 700000))

# Read and validate the PMC counter using the same privilege for probes and
# read. Sets PMC_VALUE on success. On failure, sets a distinct PMC_ERROR
# reason; callers must not treat a failed read as 0 (#66).
read_pmc_counter() {
    local LC_ALL=C
    local counter_file="$1"
    local raw=""
    local normalized=""
    PMC_VALUE=""
    PMC_ERROR=""

    # Check sudo itself first so privilege/auth failure is not misreported as
    # a missing path. Existence and type probes run with the same privilege
    # as the actual read; no user-side -e/-f gate is used.
    if ! sudo true > /dev/null 2>&1; then
        PMC_ERROR="privileged access failure: sudo unavailable, denied, or authentication failed"
        return 1
    fi

    if ! sudo test -e "$counter_file" > /dev/null 2>&1; then
        # Confirm sudo can still perform test -e at all. If even the known
        # sentinel fails, this is a privilege failure, not a missing path.
        if ! sudo test -e / > /dev/null 2>&1; then
            PMC_ERROR="privileged access failure: sudo test -e probe failed (privileged access denied or sudo test unsupported)"
            return 1
        fi
        PMC_ERROR="cannot verify $counter_file (path missing or privileged access denied; check debugfs and intel_pmc_core)"
        return 1
    fi

    if ! sudo test -f "$counter_file" > /dev/null 2>&1; then
        # Same sentinel check for the regular-file probe, using a known
        # regular file so a denied test -f is not misreported as non-regular.
        if ! sudo test -f /proc/self/status > /dev/null 2>&1; then
            PMC_ERROR="privileged access failure: sudo test -f probe failed (privileged access denied or sudo test unsupported)"
            return 1
        fi
        PMC_ERROR="cannot verify file type for $counter_file (non-regular path or privileged access denied)"
        return 1
    fi

    if ! raw="$(sudo cat -- "$counter_file" 2> /dev/null)"; then
        PMC_ERROR="read failure: privileged read of $counter_file failed"
        return 1
    fi

    raw="${raw#"${raw%%[![:space:]]*}"}"
    raw="${raw%"${raw##*[![:space:]]}"}"
    if ! [[ "$raw" =~ ^[0123456789]+$ ]]; then
        PMC_ERROR="invalid counter value: non-numeric input '${raw}'"
        return 1
    fi

    # Strip leading zeros before the range check so huge values cannot
    # overflow bash arithmetic and legitimate leading zeros still work.
    normalized="${raw#"${raw%%[!0]*}"}"
    normalized="${normalized:-0}"
    # Intentional lexicographic string comparison of equal-length digit
    # strings (not numeric -gt) so out-of-range values cannot overflow.
    # LC_ALL=C is set locally above for deterministic ASCII collation.
    # shellcheck disable=SC2071
    if [ "${#normalized}" -gt 19 ] || { [ "${#normalized}" -eq 19 ] && [[ "$normalized" > "9223372036854775807" ]]; }; then
        PMC_ERROR="invalid counter value: ${raw} exceeds signed 64-bit maximum 9223372036854775807"
        return 1
    fi

    PMC_VALUE="$normalized"
    return 0
}

is_debugfs_mounted_at_sys_kernel_debug() {
    local mounts_file="$1"
    local mount_point=""
    local fs_type=""
    # Reject non-regular/unreadable inputs (e.g. FIFOs) so a malformed custom
    # mounts seam cannot hang the diagnostic.
    if [ ! -r "$mounts_file" ] || [ ! -f "$mounts_file" ]; then
        return 1
    fi
    while read -r _ mount_point fs_type _ || [ -n "$mount_point" ]; do
        if [ "$mount_point" = "/sys/kernel/debug" ] && [ "$fs_type" = "debugfs" ]; then
            return 0
        fi
        mount_point=""
    done < "$mounts_file"
    return 1
}

mount_debugfs_if_needed() {
    local mounts_file="$1"
    # Never auto-mount for a customized PMC path (avoids dangerous or
    # unnecessary mounts in tests and non-default configurations).
    if [ "$PMC_DIR" != "$DEFAULT_PMC_DIR" ]; then
        return 0
    fi
    if is_debugfs_mounted_at_sys_kernel_debug "$mounts_file"; then
        return 0
    fi
    # Do not attempt a privileged mount if sudo itself is unavailable; the
    # PMC read will then report the privileged-access failure reason.
    if ! sudo true > /dev/null 2>&1; then
        return 0
    fi
    sudo mount -t debugfs none /sys/kernel/debug > /dev/null 2>&1 || true
}

print_substate_requirements() {
    local substate_file="$1"
    if sudo test -f "$substate_file" > /dev/null 2>&1; then
        log_info "PMC Substate Requirements:"
        sudo cat -- "$substate_file" 2> /dev/null || true
    fi
}

log_section "HP Pro c640 S0ix (s2idle) Modern Standby Diagnostic"
check_dmi_board || true

# 1. Check mem_sleep mode, distinguishing unreadable/empty from a readable
#    file that simply does not advertise s2idle.
MEM_SLEEP=""
MEM_SLEEP_RAW=""
# Reject non-regular inputs (FIFOs/sockets/dirs) before reading so a malformed
# custom seam cannot hang the diagnostic; bound the read as defense in depth.
if [ -f "$MEM_SLEEP_FILE" ] && [ -r "$MEM_SLEEP_FILE" ] && MEM_SLEEP_RAW="$(head -c 4096 -- "$MEM_SLEEP_FILE" 2> /dev/null)"; then
    if [ -z "${MEM_SLEEP_RAW//[[:space:]]/}" ]; then
        log_info "[1/4] Supported ACPI Sleep Modes ($MEM_SLEEP_FILE): <empty>"
        log_warn "  [WARN] Sleep mode file '$MEM_SLEEP_FILE' is empty; S0ix support cannot be determined."
    else
        MEM_SLEEP="$MEM_SLEEP_RAW"
        log_info "[1/4] Supported ACPI Sleep Modes ($MEM_SLEEP_FILE): $MEM_SLEEP"
        if [[ "$MEM_SLEEP" == *"s2idle"* ]]; then
            MEM_SLEEP_DEFAULT="${MEM_SLEEP##*[}"
            MEM_SLEEP_DEFAULT="${MEM_SLEEP_DEFAULT%]*}"
            S2IDLE_AVAILABLE=1
            log_success "  [OK] S0ix Modern Standby (s2idle) is supported; current default: $MEM_SLEEP_DEFAULT"
            log_info "  Switch to S0ix for the session: echo s2idle | sudo tee /sys/power/mem_sleep"
            log_info "  Make it persistent: add mem_sleep_default=s2idle to GRUB_CMDLINE_LINUX_DEFAULT, then sudo update-grub"
        else
            log_warn "  [WARN] S0ix (s2idle) is not advertised; check firmware (Coreboot) settings."
        fi
    fi
else
    log_info "[1/4] Supported ACPI Sleep Modes ($MEM_SLEEP_FILE): <unreadable>"
    log_warn "  [WARN] Sleep mode file '$MEM_SLEEP_FILE' could not be read (missing, unreadable, or not a regular file); S0ix support cannot be determined."
fi

# 2. Check Intel PMC Core debugfs interface with privileged probes.
mount_debugfs_if_needed "$S0IX_MOUNTS_FILE"

log_info "[2/4] Intel PMC Core SLP_S0 Residency Counter:"
CURRENT_SLP=""
if read_pmc_counter "$PMC_COUNTER_FILE"; then
    CURRENT_SLP="$PMC_VALUE"
    PMC_AVAILABLE=1
    log_success "  Found PMC Core debugfs: Current SLP_S0 residency = ${CURRENT_SLP} µs"
else
    log_warn "  intel_pmc_core debugfs interface not available or unreadable: ${PMC_ERROR}."
fi

# 3. Check PCIe ASPM & Wi-Fi WoWLAN
log_info "[3/4] PCIe ASPM & Peripheral Power Gating:"
if command -v lspci > /dev/null 2>&1; then
    ASPM_STATUS="$(lspci -vv 2> /dev/null | grep -E "(ASPM.*Enabled|LnkCtl:.*ASPM)" | head -n 4 || true)"
    if [ -n "$ASPM_STATUS" ]; then
        echo "$ASPM_STATUS"
    fi
fi

# 4. Optional Standby Stress Test
if [ "$MODE" = "test" ]; then
    log_info "[4/4] Executing ${SUSPEND_SECONDS}-second S0ix Standby Test (via rtcwake)..."
    if [ "$S2IDLE_AVAILABLE" -ne 1 ]; then
        log_error "S0ix Test UNAVAILABLE: s2idle is not advertised or mem_sleep could not be read; refusing to suspend."
        exit 3
    fi
    # Early BEFORE read: availability gate only, before the privileged
    # rtcwake probe and the pre-sleep wait. Its value is NOT the delta
    # baseline; BEFORE_SLP is overwritten by the effective baseline re-read
    # immediately before suspend below.
    if ! read_pmc_counter "$PMC_COUNTER_FILE"; then
        log_error "S0ix Test UNAVAILABLE: PMC SLP_S0 counter unavailable before suspend (${PMC_ERROR}); cannot measure residency."
        exit 3
    fi
    BEFORE_SLP="$PMC_VALUE"
    # Probe rtcwake in the same privileged sudo environment used to execute
    # it (sudo may use a secure_path that differs from the invoking user's
    # PATH). Distinguish a missing rtcwake (exit 1) from a failed sudo/shell
    # probe (exit 3, unavailable).
    RTCWAKE_PROBE=""
    if ! RTCWAKE_PROBE="$(sudo sh -c 'if command -v -- rtcwake > /dev/null 2>&1; then printf "found"; else printf "missing"; fi' 2> /dev/null)"; then
        if ! sudo true > /dev/null 2>&1; then
            log_error "S0ix Test UNAVAILABLE: privileged access failure while checking for rtcwake (sudo unavailable, denied, or authentication failed); cannot run suspend test."
            exit 3
        fi
        log_error "S0ix Test UNAVAILABLE: could not probe rtcwake in the privileged sudo environment; cannot run suspend test."
        exit 3
    fi
    case "$RTCWAKE_PROBE" in
        found) ;;
        missing)
            log_error "rtcwake command not found in the privileged sudo environment. Please install util-linux."
            exit 1
            ;;
        *)
            log_error "S0ix Test UNAVAILABLE: unexpected privileged rtcwake availability probe result; cannot run suspend test."
            exit 3
            ;;
    esac

    log_info "Going to sleep in ${PRE_SLEEP_SECONDS} seconds... System will automatically wake up after ${SUSPEND_SECONDS}s."
    sleep "$PRE_SLEEP_SECONDS"
    RTCWAKE_RC=0
    # Effective baseline: re-read immediately before suspend (nothing between
    # this read and the rtcwake call) so pre-sleep wait does not contaminate
    # the delta. Unconditional, even when PRE_SLEEP_SECONDS is 0.
    if ! read_pmc_counter "$PMC_COUNTER_FILE"; then
        log_error "S0ix Test UNAVAILABLE: PMC SLP_S0 counter unavailable immediately before suspend (${PMC_ERROR}); refusing to suspend."
        exit 3
    fi
    BEFORE_SLP="$PMC_VALUE"
    sudo rtcwake -m freeze -s "$SUSPEND_SECONDS" || RTCWAKE_RC=$?
    if [ "$RTCWAKE_RC" -ne 0 ]; then
        log_error "❌ S0ix Test FAILED: rtcwake/resume failed (rc=${RTCWAKE_RC}); residency not measured."
        exit 1
    fi
    # AFTER sample immediately after resume, before the post-sleep wait, so
    # the post-sleep wait does not contaminate the delta. Fail-fast: on this
    # failure the post-sleep wait is skipped.
    if ! read_pmc_counter "$PMC_COUNTER_FILE"; then
        log_error "S0ix Test UNAVAILABLE: PMC SLP_S0 counter unavailable after suspend (sampled immediately after resume, before post-sleep wait) (${PMC_ERROR}); cannot measure residency."
        exit 3
    fi
    AFTER_SLP="$PMC_VALUE"
    sleep "$POST_SLEEP_SECONDS"

    DELTA=$((AFTER_SLP - BEFORE_SLP))
    if [ "$DELTA" -gt 0 ]; then
        DELTA_DISPLAY="+${DELTA}"
    else
        DELTA_DISPLAY="${DELTA}"
    fi
    log_info "Post-suspend SLP_S0 Residency: ${AFTER_SLP} µs (Before: ${BEFORE_SLP} µs, Delta: ${DELTA_DISPLAY} µs)"
    log_info "Measurement interval: delta between immediately-before-suspend and immediately-after-resume SLP_S0 samples (pre- and post-sleep waits excluded; a small sudo handoff gap remains)."
    if [ "$DELTA" -lt 0 ]; then
        log_error "❌ S0ix Test UNAVAILABLE: SLP_S0 counter reset/wrap detected (Delta: ${DELTA_DISPLAY} µs); measurement is invalid and not comparable."
        exit 3
    elif [ "$DELTA" -ge "$PASS_THRESHOLD_US" ]; then
        log_success "🎉 S0ix Test PASSED! SLP_S0 delta ${DELTA} µs >= ${PASS_THRESHOLD_US} µs (70% of configured ${SUSPEND_SECONDS}s suspend window; delta measured between immediately-before-suspend and immediately-after-resume samples, pre/post waits excluded)."
        exit 0
    elif [ "$DELTA" -gt 0 ]; then
        log_warn "⚠️ S0ix Test PARTIAL: SLP_S0 counter increased but residency ${DELTA} µs is below ${PASS_THRESHOLD_US} µs (70% of configured ${SUSPEND_SECONDS}s suspend window; delta measured between immediately-before-suspend and immediately-after-resume samples, pre/post waits excluded)."
        exit 2
    else
        log_error "❌ S0ix Test FAILED: SLP_S0 counter did not increase (delta 0 µs); no SLP_S0 residency was measured during the configured ${SUSPEND_SECONDS}s suspend window."
        log_warn "  Possible causes include peripheral or power-gating blockers and unmet PMC substate requirements; this result does not by itself identify a specific device."
        print_substate_requirements "$SUBSTATE_REQUIREMENTS_FILE"
        exit 1
    fi
else
    log_info "[4/4] S0ix Live Test: pass '--test-suspend' to run a ${SUSPEND_SECONDS}s rtcwake sleep test."
    if [ "$S2IDLE_AVAILABLE" -ne 1 ] || [ "$PMC_AVAILABLE" -ne 1 ]; then
        log_warn "S0ix status UNAVAILABLE: s2idle and/or PMC counter unavailable; diagnostic cannot assess S0ix in info mode."
        exit 3
    fi
    exit 0
fi
