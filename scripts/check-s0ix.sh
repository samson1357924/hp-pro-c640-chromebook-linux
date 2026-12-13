#!/usr/bin/env bash
# SPDX-License-Identifier: MIT
# scripts/check-s0ix.sh - Automated S0ix Modern Standby & Package C-State Diagnostics for HP Pro c640
#
# Exit codes (#66, documented):
#   0  pass / assessable
#        --test-suspend: SLP_S0 residency delta >= 7s (7000000 usec, i.e.
#        >=70% of the default 10s suspend; existing threshold preserved)
#        info mode: s2idle is advertised AND the PMC counter is readable
#        and numeric. No suspend test is run in info mode, so 0 there
#        means "supported and assessable", not a residency pass.
#   1  fail
#        --test-suspend: delta <= 0 (counter reset / no residency), or
#        rtcwake is missing or exits non-zero (captured explicitly)
#   2  partial
#        --test-suspend: 0 < delta < 7s (existing PARTIAL threshold
#        preserved)
#   3  unavailable
#        PMC SLP_S0 counter missing, unreadable, or non-numeric at the
#        BEFORE or AFTER read (validated against ^[0-9]+$ after trimming;
#        a read error is never treated as 0). In info mode, s2idle absent
#        and/or PMC unavailable also returns 3: the diagnostic cannot
#        assess S0ix.
#
# Env seams (used by tests; production defaults preserved):
#   C640_PMC_DIR                    default /sys/kernel/debug/pmc_core
#   C640_MEM_SLEEP_FILE             default /sys/power/mem_sleep
#   C640_S0IX_PRE_SLEEP_SECONDS     default 3
#   C640_S0IX_SUSPEND_SECONDS       default 10
#   C640_S0IX_POST_SLEEP_SECONDS    default 2
set -e

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
ROOT_DIR="$(cd "$SCRIPT_DIR/.." && pwd)"

# shellcheck source=lib/logger.sh
source "$ROOT_DIR/lib/logger.sh"
# shellcheck source=lib/syscheck.sh
source "$ROOT_DIR/lib/syscheck.sh"

if [ "${1:-}" = "--help" ] || [ "${1:-}" = "-h" ]; then
    cat << 'EOF'
Usage: scripts/check-s0ix.sh [--test-suspend|-t]

Info mode (default) reports s2idle support and the current SLP_S0
residency counter without suspending. --test-suspend performs an
rtcwake freeze suspend and measures the SLP_S0 delta.

Exit codes:
  0  pass (test: delta >= 7s; info: s2idle advertised and PMC readable)
  1  fail (test: delta <= 0, or rtcwake missing/non-zero)
  2  partial (test: 0 < delta < 7s)
  3  unavailable (PMC counter missing/unreadable/non-numeric; in info
     mode also when s2idle is absent or PMC is unavailable)
EOF
    exit 0
fi

PMC_DIR="${C640_PMC_DIR:-/sys/kernel/debug/pmc_core}"
PMC_COUNTER_FILE="$PMC_DIR/slp_s0_residency_usec"
MEM_SLEEP_FILE="${C640_MEM_SLEEP_FILE:-/sys/power/mem_sleep}"
PRE_SLEEP_SECONDS="${C640_S0IX_PRE_SLEEP_SECONDS:-3}"
SUSPEND_SECONDS="${C640_S0IX_SUSPEND_SECONDS:-10}"
POST_SLEEP_SECONDS="${C640_S0IX_POST_SLEEP_SECONDS:-2}"
S2IDLE_AVAILABLE=0
PMC_AVAILABLE=0

# Read and validate the PMC counter. Prints the trimmed decimal value on
# stdout and returns non-zero on any missing/unreadable/non-numeric
# input; callers must not treat a failed read as 0 (#66).
read_pmc_counter() {
    local counter_file="$1"
    local raw=""
    if [ ! -f "$counter_file" ]; then
        return 1
    fi
    if ! raw="$(sudo cat "$counter_file" 2> /dev/null)"; then
        return 1
    fi
    raw="${raw#"${raw%%[![:space:]]*}"}"
    raw="${raw%"${raw##*[![:space:]]}"}"
    if ! [[ "$raw" =~ ^[0-9]+$ ]]; then
        return 1
    fi
    printf '%s\n' "$raw"
}

log_section "HP Pro c640 S0ix (s2idle) Modern Standby Diagnostic"
check_dmi_board || true

# 1. Check mem_sleep mode
MEM_SLEEP=$(cat "$MEM_SLEEP_FILE" 2> /dev/null || echo "unknown")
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

# 2. Check Intel PMC Core debugfs interface
if [ ! -d "$PMC_DIR" ]; then
    sudo mount -t debugfs none /sys/kernel/debug 2> /dev/null || true
fi

log_info "[2/4] Intel PMC Core SLP_S0 Residency Counter:"
CURRENT_SLP=""
if CURRENT_SLP="$(read_pmc_counter "$PMC_COUNTER_FILE")"; then
    PMC_AVAILABLE=1
    log_success "  Found PMC Core debugfs: Current SLP_S0 residency = ${CURRENT_SLP} µs"
else
    log_warn "  intel_pmc_core debugfs interface not available or unreadable (debugfs mounted? kernel module loaded?)."
fi

# 3. Check PCIe ASPM & Wi-Fi WoWLAN
log_info "[3/4] PCIe ASPM & Peripheral Power Gating:"
if command -v lspci > /dev/null 2>&1; then
    ASPM_STATUS=$(lspci -vv 2> /dev/null | grep -E "(ASPM.*Enabled|LnkCtl:.*ASPM)" | head -n 4 || true)
    if [ -n "$ASPM_STATUS" ]; then
        echo "$ASPM_STATUS"
    fi
fi

# 4. Optional Standby Stress Test
if [ "${1:-}" = "--test-suspend" ] || [ "${1:-}" = "-t" ]; then
    log_info "[4/4] Executing ${SUSPEND_SECONDS}-second S0ix Standby Test (via rtcwake)..."
    if ! command -v rtcwake > /dev/null 2>&1; then
        log_error "rtcwake command not found. Please install util-linux."
        exit 1
    fi

    BEFORE_SLP=""
    if ! BEFORE_SLP="$(read_pmc_counter "$PMC_COUNTER_FILE")"; then
        log_error "S0ix Test UNAVAILABLE: PMC SLP_S0 counter missing, unreadable, or non-numeric before suspend; cannot measure residency."
        exit 3
    fi

    log_info "Going to sleep in ${PRE_SLEEP_SECONDS} seconds... System will automatically wake up after ${SUSPEND_SECONDS}s."
    sleep "$PRE_SLEEP_SECONDS"
    RTCWAKE_RC=0
    sudo rtcwake -m freeze -s "$SUSPEND_SECONDS" || RTCWAKE_RC=$?
    if [ "$RTCWAKE_RC" -ne 0 ]; then
        log_error "❌ S0ix Test FAILED: rtcwake/resume failed (rc=${RTCWAKE_RC}); residency not measured."
        exit 1
    fi
    sleep "$POST_SLEEP_SECONDS"

    AFTER_SLP=""
    if ! AFTER_SLP="$(read_pmc_counter "$PMC_COUNTER_FILE")"; then
        log_error "S0ix Test UNAVAILABLE: PMC SLP_S0 counter missing, unreadable, or non-numeric after suspend; cannot measure residency."
        exit 3
    fi

    DELTA=$((10#$AFTER_SLP - 10#$BEFORE_SLP))
    log_info "Post-suspend SLP_S0 Residency: ${AFTER_SLP} µs (Delta: +${DELTA} µs)"
    if [ "$DELTA" -ge 7000000 ]; then
        log_success "🎉 S0ix Test PASSED! System spent >70% time in hardware SLP_S0 state!"
        exit 0
    elif [ "$DELTA" -gt 0 ]; then
        log_warn "⚠️ S0ix Test PARTIAL: SLP_S0 counter increased but residency was low (+${DELTA} µs)."
        exit 2
    else
        log_error "❌ S0ix Test FAILED: SLP_S0 counter did not increase. A peripheral blocked Package C10."
        if [ -f "$PMC_DIR/substate_requirements" ]; then
            log_info "PMC Substate Requirements:"
            sudo cat "$PMC_DIR/substate_requirements" 2> /dev/null || true
        fi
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
