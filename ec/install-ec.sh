#!/usr/bin/env bash
# SPDX-License-Identifier: MIT
# ec/install-ec.sh - ChromeOS EC Tool & Battery Protection Installer for HP Pro c640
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

show_help() {
    echo "Usage: $0 [OPTIONS]"
    echo ""
    echo "Options:"
    echo "  --install, -i           Install c640-ec-control utility (default)"
    echo "  --enable-battery-limit  Enable automatic 90% battery protection service and sleep hook"
    echo "  --uninstall, -u         Uninstall EC tools and services"
    echo "  --dry-run, -n           Preview steps without execution"
    echo "  --help, -h              Show this help message"
}

_install_ec_tools_body() {
    log_section "Installing ChromeOS EC Utilities for HP Pro c640 ($DISTRO_NAME)"
    check_dmi_board || true

    local bin_dst="/usr/local/bin/c640-ec-control"
    local bin_src="$ROOT_DIR/scripts/c640-ec-control.sh"

    log_step 1 3 "Installing c640-ec-control to $bin_dst..."
    backup_file_manifest_aware "$bin_dst" "ec"
    if [ "${DRY_RUN:-0}" = "1" ]; then
        log_dryrun "Install -D -m 0755 $bin_src -> $bin_dst"
    else
        sudo install -D -m 0755 "$bin_src" "$bin_dst"
        log_success "Installed $bin_dst"
    fi

    # Install runtime libraries required by c640-ec-control (logger + syscheck).
    # Without these the installed binary fails on every boot (missing libs).
    local lib_dst_dir="/usr/local/lib/c640-ec"
    log_step 2 3 "Installing runtime libraries to $lib_dst_dir..."
    local lib_files=("logger.sh" "syscheck.sh")
    for lib in "${lib_files[@]}"; do
        local lib_dst="$lib_dst_dir/$lib"
        backup_file_manifest_aware "$lib_dst" "ec"
        if [ "${DRY_RUN:-0}" = "1" ]; then
            log_dryrun "Install -D -m 0644 $ROOT_DIR/lib/$lib -> $lib_dst"
        else
            sudo install -D -m 0644 "$ROOT_DIR/lib/$lib" "$lib_dst"
            log_success "Installed $lib_dst"
        fi
    done

    # Deploy bundled ectool if the user placed one in ec/bin/ (optional)
    if [ -f "$ROOT_DIR/ec/bin/ectool" ]; then
        local ectool_dst="/usr/local/bin/ectool"
        backup_file_manifest_aware "$ectool_dst" "ec"
        if [ "${DRY_RUN:-0}" = "1" ]; then
            log_dryrun "Install -D -m 0755 $ROOT_DIR/ec/bin/ectool -> $ectool_dst"
        else
            sudo install -D -m 0755 "$ROOT_DIR/ec/bin/ectool" "$ectool_dst"
            log_success "Installed $ectool_dst"
        fi
    fi

    # Install udev rule for /dev/cros_ec if not present
    local udev_dst="/etc/udev/rules.d/60-cros-ec.rules"
    backup_file_manifest_aware "$udev_dst" "ec"
    log_step 3 3 "Installing udev rule for /dev/cros_ec..."
    if [ "${DRY_RUN:-0}" = "1" ]; then
        log_dryrun "Install 60-cros-ec.rules"
    else
        sudo mkdir -p "$(dirname "$udev_dst")"
        echo 'KERNEL=="cros_ec", SUBSYSTEM=="misc", GROUP="plugdev", MODE="0660", TAG+="uaccess"' | sudo tee "$udev_dst" > /dev/null

        # Ensure plugdev group exists and add user
        if ! getent group plugdev > /dev/null 2>&1; then
            sudo groupadd plugdev 2> /dev/null || true
        fi
        local real_user
        real_user="$(get_real_user)"
        if [ -n "$real_user" ] && [ "$real_user" != "root" ]; then
            if id -u "$real_user" > /dev/null 2>&1; then
                # Record the original membership before changing /etc/group;
                # the helper rolls its own record back if usermod fails. Check
                # rc explicitly so a harness using `||` cannot swallow it.
                if ! ensure_group_membership "plugdev" "$real_user" "ec"; then
                    log_error "plugdev membership setup failed for '$real_user'; refusing to continue"
                    return 1
                fi
            else
                log_warn "User '$real_user' does not exist; skipping plugdev membership."
            fi
        fi

        sudo udevadm control --reload-rules 2> /dev/null || true
        sudo udevadm trigger --subsystem-match=misc 2> /dev/null || true
        [ -e /dev/cros_ec ] && sudo chmod 0660 /dev/cros_ec 2> /dev/null || true
        log_success "Configured udev access for /dev/cros_ec."
    fi

    log_section "c640-ec-control installed successfully! 🔋"
    echo "You can now run:"
    echo "    c640-ec-control status"
    echo "    c640-ec-control battery-limit 90"
}

# shellcheck disable=SC2120 # thin wrapper forwards caller args
install_ec_tools() {
    run_manifest_operation _install_ec_tools_body "$@"
}

_enable_battery_service_body() {
    log_section "Enabling 90% Battery Protection Service & Sleep Hook"
    local srv_dst="/etc/systemd/system/c640-battery-limit.service"
    local srv_src="$SCRIPT_DIR/systemd/c640-battery-limit.service"
    local sleep_dst="/usr/lib/systemd/system-sleep/c640-ec-sleep.sh"
    local sleep_src="$SCRIPT_DIR/systemd/c640-ec-sleep.sh"

    # Deploy system-sleep hook for instant resume protection
    if [ -f "$sleep_src" ]; then
        backup_file_manifest_aware "$sleep_dst" "ec"
        if [ "${DRY_RUN:-0}" = "1" ]; then
            log_dryrun "Install -D -m 0755 $sleep_src -> $sleep_dst"
        else
            sudo install -D -m 0755 "$sleep_src" "$sleep_dst"
            log_success "Installed $sleep_dst (resume hook)"
        fi
    fi

    if [ -f "$srv_src" ]; then
        backup_file_manifest_aware "$srv_dst" "ec"
        if [ "${DRY_RUN:-0}" = "1" ]; then
            log_dryrun "Deploy and enable $srv_dst"
        else
            sudo install -D -m 0644 "$srv_src" "$srv_dst"
            manifest_add_service "c640-battery-limit.service" "ec"
            # R73-03 install seam (Stage 6A): record the durable
            # battery-full-pending intent BEFORE the daemon is enabled
            # — i.e. before anything may change charging state. If this
            # write fails we return 1 and `enable --now` is NEVER
            # called: without the intent a crash here would leave a
            # running charging daemon with no reset evidence on
            # uninstall. The standard _install_ec_tools_body path
            # writes no action at all.
            local pending_rc=0
            manifest_add_action "ec" "battery-full-pending" || pending_rc=$?
            if [ "$pending_rc" -ne 0 ]; then
                log_error "Failed to record the battery-full-pending reset intent (rc=$pending_rc); refusing to enable c640-battery-limit.service (charging state unchanged)."
                return 1
            fi
            local reload_rc=0 enable_rc=0
            sudo systemctl daemon-reload || reload_rc=$?
            if [ "$reload_rc" -ne 0 ]; then
                log_error "systemctl daemon-reload failed (rc=$reload_rc); c640-battery-limit.service not enabled. The battery-full-pending intent is retained for the uninstall reset authorization."
                return 1
            fi
            # An enable failure leaves the pending intent durable on
            # purpose: the service may have partially started, so the
            # uninstall treats battery-full-pending exactly like
            # battery-full (conservative deliberate choice) until the
            # staged uninstall (Stage 6B) consumes it.
            sudo systemctl enable --now c640-battery-limit.service || enable_rc=$?
            if [ "$enable_rc" -ne 0 ]; then
                log_error "Failed to enable c640-battery-limit.service (rc=$enable_rc); the battery-full-pending intent is retained so an uninstall can still reset charging state."
                return 1
            fi
            # Daemon successfully enabled, so this project may actually
            # have changed charging state: record the reset
            # authorization. A bare binary/service record must never
            # authorize a forced hardware reset on uninstall. If this
            # write fails, return 1 with the pending intent retained —
            # the running service may already have changed charging
            # state, and the pending marker still authorizes the reset.
            local auth_rc=0
            manifest_add_action "ec" "battery-full" || auth_rc=$?
            if [ "$auth_rc" -ne 0 ]; then
                log_error "Failed to record the battery-full reset authorization (rc=$auth_rc); the battery-full-pending intent is retained so an uninstall can still reset charging state."
                return 1
            fi
            # Both markers authorize identically; consume the pending
            # intent now that battery-full is durable. Warn-only on
            # failure: the retained pending marker is harmless (a later
            # uninstall consumes it after a verified reset).
            local intent_consume_rc=0
            manifest_remove_action "ec" "battery-full-pending" || intent_consume_rc=$?
            if [ "$intent_consume_rc" -ne 0 ]; then
                log_warn "Failed to consume the battery-full-pending intent after recording battery-full (rc=$intent_consume_rc); both markers authorize the same reset and will be consumed by the uninstall."
            fi
            log_success "90% Battery protection service and resume hook enabled!"
        fi
    fi
}

# shellcheck disable=SC2120 # thin wrapper forwards caller args
enable_battery_service() {
    run_manifest_operation _enable_battery_service_body "$@"
}

# _EC_EFFECTIVE_UNIT_DETAIL: machine-readable reason token set by
# _ec_effective_unit_trusted on failure (dropin|fragment|execstart|
# execstop|show-failed|unparseable); empty when trusted/absent.
_EC_EFFECTIVE_UNIT_DETAIL=""

_ec_effective_unit_trusted() {
    # $1=expected FragmentPath ($ec_unit_dst) $2=expected effective
    # ExecStart argv string $3=expected effective ExecStop argv string.
    # Verify the unit systemd would ACTUALLY run (R73-04): the on-disk
    # fragment byte-compare alone missed drop-ins and a cached/different
    # ExecStop. Runs UNPRIVILEGED `systemctl show` (read-only, so it is
    # safe in DRY_RUN; never sudo). The python3 stdin probe mirrors the
    # manifest_has_action sentinel pattern (lib/backup.sh): exit 0 =
    # trusted, 10 = untrusted, 20 = effective-absent; python also prints
    # a one-word detail token on stdout for the caller's recovery text.
    # Returns: 0 trusted, 1 effective-absent, 2 untrusted/parse failure.
    # Effective-absent is ONLY rc!=0 with the exact line
    # "Unit c640-battery-limit.service could not be found."; any other
    # rc!=0 (or unparseable output) fails closed as untrusted.
    local expected_fragment="${1:-}" expected_start="${2:-}" expected_stop="${3:-}"
    local show_out="" show_rc=0 probe_out="" probe_rc=0
    _EC_EFFECTIVE_UNIT_DETAIL=""
    show_out="$(LC_ALL=C systemctl show --property=FragmentPath,DropInPaths,ExecStart,ExecStop c640-battery-limit.service 2>&1)" || show_rc=$?
    probe_out="$(printf '%s\n' "$show_out" | python3 -c '
import re, sys
show_rc = int(sys.argv[1])
expected_fragment, expected_start, expected_stop = sys.argv[2:5]
text = sys.stdin.read()
if show_rc != 0:
    if text.strip() == "Unit c640-battery-limit.service could not be found.":
        print("absent")
        sys.exit(20)
    print("show-failed")
    sys.exit(10)
props = {}
cur = None
bad = False
for line in text.splitlines():
    m = re.match(r"^([A-Za-z]+)=", line)
    if m:
        cur = m.group(1)
        props[cur] = line[m.end():]
    elif cur is not None:
        props[cur] += "\n" + line
    else:
        bad = True
        break
if bad or not all(k in props for k in ("FragmentPath", "DropInPaths", "ExecStart", "ExecStop")):
    print("unparseable")
    sys.exit(10)
if props["FragmentPath"].strip() != expected_fragment:
    print("fragment")
    sys.exit(10)
if props["DropInPaths"].strip():
    print("dropin")
    sys.exit(10)
def argvs(value):
    return [a.strip() for a in re.findall(r"argv\[\]=([^;]*);", value)]
if argvs(props["ExecStart"]) != [expected_start]:
    print("execstart")
    sys.exit(10)
if argvs(props["ExecStop"]) != [expected_stop]:
    print("execstop")
    sys.exit(10)
print("ok")
sys.exit(0)
' "$show_rc" "$expected_fragment" "$expected_start" "$expected_stop" 2> /dev/null)" || probe_rc=$?
    case "$probe_rc" in
        0)
            return 0
            ;;
        20)
            _EC_EFFECTIVE_UNIT_DETAIL=""
            return 1
            ;;
        *)
            case "$probe_out" in
                dropin | fragment | execstart | execstop | show-failed | unparseable)
                    _EC_EFFECTIVE_UNIT_DETAIL="$probe_out"
                    ;;
                *)
                    _EC_EFFECTIVE_UNIT_DETAIL="unparseable"
                    ;;
            esac
            return 2
            ;;
    esac
}

_uninstall_ec_tools_body() {
    log_section "Uninstalling ChromeOS EC Utilities"
    # Ownership gate (#55) BEFORE executing anything. A corrupt manifest
    # fails closed with zero side effects; an absent component is a
    # no-op. R73-03/R73-04 evidence model (per-target, below):
    #   * the battery hardware reset runs ONLY with the actions[]
    #     "battery-full" authorization recorded after the battery
    #     daemon was successfully enabled — never from a bare binary
    #     record (a standard install therefore resets nothing; no
    #     install path ever changed fan state, so there is no fan
    #     reset at all). Stage 6A: the install-time
    #     "battery-full-pending" intent (written BEFORE enable so a
    #     crash on the enable/write seam still leaves reset evidence)
    #     is treated IDENTICALLY to "battery-full" here — a
    #     pending-only install gets the same verified reset instead of
    #     relying on the pre-disable ExecStop assumption; Stage 6B's
    #     staged uninstall owns the finer-grained consumption;
    #   * the binary is executed only when its ec-component manifest
    #     record exists AND it (and its runtime libs, plus the installed
    #     unit file when the service is owned) byte-match the project
    #     artifacts of this checkout — proven BEFORE the pre-disable,
    #     whose ExecStop would otherwise run it as root;
    #   * the battery service is disabled only with its own ec,
    #     system-scope service record;
    #   * required failures (pre-disable, reset, marker writes) abort
    #     BEFORE rollback_component consumes anything, so a re-run
    #     retries; the "uninstall-daemon-reload" actions[] marker is
    #     written before rollback and consumed only after a successful
    #     daemon-reload, so a reload failure is retryable even though
    #     the file/service records are already gone.
    local probe_rc=0
    manifest_component_state "ec" || probe_rc=$?
    case "$probe_rc" in
        0) ;;
        1)
            log_info "EC component was not installed by this project; nothing to do (no ec records in the manifest)."
            return 0
            ;;
        *)
            log_error "Manifest at $MANIFEST_FILE is corrupt/invalid; refusing to uninstall EC utilities (no side effects performed)."
            return 1
            ;;
    esac
    local ec_binary="/usr/local/bin/c640-ec-control"
    local reset_probe_rc=0 intent_probe_rc=0 svc_probe_rc=0 pending_probe_rc=0
    manifest_has_action "ec" "battery-full" || reset_probe_rc=$?
    # Stage 6A: battery-full-pending is read with the same tristate
    # and folded into reset_auth below, so a pending-only install
    # (crash between enable and the battery-full write) authorizes
    # the verified reset exactly like battery-full; rc 2 (corrupt)
    # fails closed like every other probe here.
    manifest_has_action "ec" "battery-full-pending" || intent_probe_rc=$?
    manifest_has_service "c640-battery-limit.service" "ec" "system" || svc_probe_rc=$?
    manifest_has_action "ec" "uninstall-daemon-reload" || pending_probe_rc=$?
    if [ "$reset_probe_rc" -gt 1 ] || [ "$intent_probe_rc" -gt 1 ] || [ "$svc_probe_rc" -gt 1 ] || [ "$pending_probe_rc" -gt 1 ]; then
        log_error "Manifest at $MANIFEST_FILE is corrupt/invalid; refusing to uninstall EC utilities (no side effects performed)."
        return 1
    fi
    local reset_auth=0 svc_owned=0 pending_retry=0
    if [ "$reset_probe_rc" -eq 0 ] || [ "$intent_probe_rc" -eq 0 ]; then reset_auth=1; fi
    if [ "$svc_probe_rc" -eq 0 ]; then svc_owned=1; fi
    if [ "$pending_probe_rc" -eq 0 ]; then pending_retry=1; fi

    # Final-fix (Fix 1): binary/unit trust is computed BEFORE any
    # execution path — in particular before the pre-disable below,
    # whose ExecStop runs the installed binary as root. Trust is
    # required whenever either path may execute the binary:
    # svc_owned==1 (disable --now fires ExecStop) or reset_auth==1
    # (explicit battery-full). The installed unit file is byte-compared
    # too when svc_owned, so a tampered unit cannot smuggle a foreign
    # ExecStop past the binary check. R73-04: byte-comparing the
    # on-disk fragment is not enough — systemd may additionally apply
    # drop-ins or a cached definition — so when svc_owned the
    # EFFECTIVE unit (FragmentPath / DropInPaths / ExecStart /
    # ExecStop via unprivileged `systemctl show`) must also match
    # (see _ec_effective_unit_trusted). Effective-absent (systemd
    # reports the unit could not be found) waives ONLY the on-disk
    # unit compare: binary/lib trust still gates the reset, and the
    # pre-disable exemption below handles the missing unit. Read-only
    # probes (safe in DRY_RUN): manifest record + -x + byte-compare of
    # binary, runtime libs, and (svc_owned) the installed unit against
    # this checkout, plus the effective-unit show.
    local ec_unit_dst="${CROS_ENABLEMENT_EC_UNIT_DST:-/etc/systemd/system/c640-battery-limit.service}"
    local ec_unit_src="${CROS_ENABLEMENT_EC_UNIT_SRC:-$SCRIPT_DIR/systemd/c640-battery-limit.service}"
    local ec_src="${CROS_ENABLEMENT_EC_CONTROL_SRC:-$ROOT_DIR/scripts/c640-ec-control.sh}"
    local ec_lib_dir="${CROS_ENABLEMENT_EC_LIB_DIR:-/usr/local/lib/c640-ec}"
    local need_trust=0 trusted=1 trust_reason=""
    local ec_eff_absent=0 ec_eff_detail="" eff_rc=0
    if [ "$svc_owned" -eq 1 ] || [ "$reset_auth" -eq 1 ]; then
        need_trust=1
    fi
    if [ "$need_trust" -eq 1 ]; then
        local bin_rc=0
        manifest_has_target "$ec_binary" "ec" || bin_rc=$?
        if [ "$bin_rc" -gt 1 ]; then
            log_error "Manifest at $MANIFEST_FILE is corrupt/invalid; refusing to execute $ec_binary or disable c640-battery-limit.service (no side effects performed)."
            return 1
        fi
        if [ "$bin_rc" -ne 0 ]; then
            trusted=0
            trust_reason="no ec-component manifest record for the binary"
        fi
        if [ "$trusted" -eq 1 ] && [ ! -x "$ec_binary" ]; then
            trusted=0
            trust_reason="$ec_binary is missing or not executable"
        fi
        if [ "$trusted" -eq 1 ] && ! cmp -s "$ec_binary" "$ec_src"; then
            trusted=0
            trust_reason="$ec_binary differs from the project artifact $ec_src"
        fi
        if [ "$trusted" -eq 1 ] && ! cmp -s "$ec_lib_dir/logger.sh" "$ROOT_DIR/lib/logger.sh"; then
            trusted=0
            trust_reason="installed runtime library logger.sh ($ec_lib_dir/logger.sh) differs from the project artifact"
        fi
        if [ "$trusted" -eq 1 ] && ! cmp -s "$ec_lib_dir/syscheck.sh" "$ROOT_DIR/lib/syscheck.sh"; then
            trusted=0
            trust_reason="installed runtime library syscheck.sh ($ec_lib_dir/syscheck.sh) differs from the project artifact"
        fi
        # Effective-unit check (svc_owned only; runs before the
        # on-disk compare so effective-absent can waive it). All
        # earlier checks in the chain still gate it (trusted==1).
        if [ "$trusted" -eq 1 ] && [ "$svc_owned" -eq 1 ]; then
            _EC_EFFECTIVE_UNIT_DETAIL=""
            _ec_effective_unit_trusted "$ec_unit_dst" "$ec_binary battery-daemon 90" "$ec_binary battery-full" || eff_rc=$?
            ec_eff_detail="$_EC_EFFECTIVE_UNIT_DETAIL"
            case "$eff_rc" in
                0) ;;
                1)
                    ec_eff_absent=1
                    ;;
                *)
                    trusted=0
                    case "$ec_eff_detail" in
                        dropin)
                            trust_reason="systemd effective unit for c640-battery-limit.service has drop-in override(s) (DropInPaths is non-empty)"
                            ;;
                        fragment)
                            trust_reason="systemd effective unit FragmentPath does not match the installed unit $ec_unit_dst"
                            ;;
                        execstart)
                            trust_reason="systemd effective ExecStart does not match expected '$ec_binary battery-daemon 90'"
                            ;;
                        execstop)
                            trust_reason="systemd effective ExecStop does not match expected '$ec_binary battery-full'"
                            ;;
                        *)
                            trust_reason="could not verify the systemd effective unit for c640-battery-limit.service (systemctl show failed or output unparseable)"
                            ;;
                    esac
                    ;;
            esac
        fi
        if [ "$trusted" -eq 1 ] && [ "$svc_owned" -eq 1 ] && [ "$ec_eff_absent" -eq 0 ] && ! cmp -s "$ec_unit_dst" "$ec_unit_src"; then
            trusted=0
            trust_reason="installed unit file $ec_unit_dst differs from the project artifact $ec_unit_src"
        fi
    fi

    if [ "${DRY_RUN:-0}" = "1" ]; then
        if [ "$need_trust" -eq 1 ] && [ "$trusted" -eq 0 ]; then
            log_dryrun "Would REFUSE to disable c640-battery-limit.service or execute $ec_binary (untrusted artifacts: ${trust_reason}); nothing would execute"
            if [ "$ec_eff_detail" = "dropin" ]; then
                log_dryrun "Would refuse because of systemd drop-in override(s): remove $(dirname "$ec_unit_dst")/c640-battery-limit.service.d/* and redeploy via ./ec/install-ec.sh, then retry"
            fi
        elif [ "$svc_owned" -eq 1 ]; then
            log_dryrun "Would disable --now c640-battery-limit.service (project ec system-scope service record; verified binary/unit, ExecStop runs battery-full as first pass)"
        else
            log_dryrun "Would skip c640-battery-limit.service pre-disable (no project service record)"
        fi
        if [ "$reset_auth" -eq 1 ]; then
            if [ "$trusted" -eq 0 ]; then
                log_dryrun "Would refuse EC hardware reset (untrusted artifacts: ${trust_reason})"
            else
                log_dryrun "Would run: $ec_binary battery-full (verified project artifact: ec record + byte-compare with this checkout)"
            fi
        else
            log_dryrun "Would skip EC hardware reset (no battery-full/battery-full-pending authorization recorded)"
        fi
        if [ "$pending_retry" -eq 1 ]; then
            log_dryrun "Would retry the pending EC daemon-reload from a previous incomplete uninstall"
        fi
        log_dryrun "Would record the ec uninstall-daemon-reload retry marker, roll back ec records, remove plugdev membership, run systemctl daemon-reload, and consume the marker"
        return 0
    fi
    if [ "$pending_retry" -eq 1 ]; then
        log_info "Previous EC uninstall left a pending daemon-reload; retrying the post-rollback steps (already-completed resets and consumed records are not repeated)."
    fi

    # Untrusted artifacts: abort BEFORE any disable/execute — the
    # pre-disable's ExecStop would otherwise run the untrusted binary
    # (or a tampered unit's ExecStop) as root. Nothing is consumed.
    if [ "$need_trust" -eq 1 ] && [ "$trusted" -eq 0 ]; then
        log_error "Refusing to disable c640-battery-limit.service or execute $ec_binary: not verified project artifacts (${trust_reason}). Nothing was executed; EC battery state may not have been reset."
        log_error "Recovery: redeploy the matching binary and unit from this checkout via ./ec/install-ec.sh (with --enable-battery-limit for the unit), then retry the uninstall. To reset charging state only, run scripts/c640-ec-control.sh battery-full directly from a trusted checkout."
        if [ "$ec_eff_detail" = "dropin" ]; then
            log_error "Recovery: remove systemd drop-in override(s) under $(dirname "$ec_unit_dst")/c640-battery-limit.service.d/* (e.g. remove $(dirname "$ec_unit_dst")/c640-battery-limit.service.d/*), daemon-reload, and redeploy via ./ec/install-ec.sh, then retry the uninstall."
        fi
        log_error "Uninstall incomplete; retained state will be retried (see FAIL/WARN lines above)."
        return 1
    fi

    # Step 1 (REQUIRED when owned): stop the battery daemon first, so
    # its loop cannot re-apply charge limits after the explicit reset
    # below (its ExecStop also runs battery-full as a first pass).
    # Reaching this point with svc_owned==1 implies trust was proven
    # above, so the ExecStop binary/unit are verified project files.
    if [ "$svc_owned" -eq 1 ]; then
        local disable_rc=0 disable_err=""
        # LC_ALL=C must reach systemctl itself: `sudo env LC_ALL=C …`
        # (a prefix on sudo would be stripped by env_reset). The
        # unit-absent exemption is the anchored full-line matcher from
        # lib/backup.sh, scoped to exactly this pre-disable step.
        disable_err="$(sudo env LC_ALL=C systemctl disable --now c640-battery-limit.service 2>&1 > /dev/null)" || disable_rc=$?
        if [ "$disable_rc" -ne 0 ]; then
            if [ "$disable_rc" -eq 1 ] && systemctl_stderr_unit_absent "c640-battery-limit.service" "$disable_err" "disable"; then
                log_info "c640-battery-limit.service pre-disable: unit file does not exist; nothing for this step to disable (rollback service restore applies the same goal-achieved rule for a disabled+inactive unit)."
            else
                log_error "Failed to disable c640-battery-limit.service (rc=$disable_rc)."
                log_error "Uninstall incomplete; retained state will be retried (see FAIL/WARN lines above)."
                return 1
            fi
        fi
    else
        log_info "c640-battery-limit.service was never deployed by this project (battery-limit opt-in not enabled); skipping service disable."
    fi

    # Step 2 (REQUIRED when authorized): prove the charging reset with
    # the verified project binary BEFORE any record is consumed (trust
    # was proven above, before the pre-disable). Only c640-ec-control's
    # DONE rc (0) counts — FAIL (1) and UNSUPPORTED (2) both abort with
    # everything retained for a retry. Legacy svc_owned without an
    # authorization skips this step: the pre-disable's ExecStop already
    # ran battery-full as its first pass.
    if [ "$reset_auth" -eq 1 ]; then
        local battery_rc=0
        "$ec_binary" battery-full 2> /dev/null || battery_rc=$?
        if [ "$battery_rc" -ne 0 ]; then
            log_error "c640-ec-control battery-full failed (rc=$battery_rc); EC battery state may not have been reset. Records retained for retry."
            log_error "Uninstall incomplete; retained state will be retried (see FAIL/WARN lines above)."
            return 1
        fi
        # Consume the authorization only now that the reset is proven.
        # Stage 6A: consume battery-full-pending too (both markers
        # authorize identically; a remove of an absent marker is an
        # idempotent rc 0). A failed consume aborts BEFORE rollback
        # with everything retained — the reset is idempotent, so the
        # retry simply re-runs it; leaving a marker behind past the
        # rollback would strand an actions-only component the trust
        # gate can never pass again.
        local consume_rc=0 intent_consume_rc=0
        manifest_remove_action "ec" "battery-full" || consume_rc=$?
        if [ "$consume_rc" -ne 0 ]; then
            log_error "Failed to consume the battery-full reset authorization after a successful reset (rc=$consume_rc); records retained for retry."
            log_error "Uninstall incomplete; retained state will be retried (see FAIL/WARN lines above)."
            return 1
        fi
        manifest_remove_action "ec" "battery-full-pending" || intent_consume_rc=$?
        if [ "$intent_consume_rc" -ne 0 ]; then
            log_error "Failed to consume the battery-full-pending reset intent after a successful reset (rc=$intent_consume_rc); records retained for retry."
            log_error "Uninstall incomplete; retained state will be retried (see FAIL/WARN lines above)."
            return 1
        fi
    else
        log_info "Skipping EC hardware reset: no battery-full/battery-full-pending reset authorization pending (a standard install without the battery-limit opt-in never changed charging state)."
    fi

    # Step 3 (REQUIRED write): the daemon-reload retry marker, durable
    # BEFORE rollback_component consumes the records it protects.
    local marker_rc=0
    manifest_add_action "ec" "uninstall-daemon-reload" || marker_rc=$?
    if [ "$marker_rc" -ne 0 ]; then
        log_error "Failed to record the EC daemon-reload retry marker (rc=$marker_rc); refusing to consume EC records before the marker is durable."
        log_error "Uninstall incomplete; retained state will be retried (see FAIL/WARN lines above)."
        return 1
    fi

    # Step 4: rollback + group removal. rollback_component now returns
    # non-zero when a service/file could not be restored (its records
    # are retained). With `set -e` an unguarded call would abort here
    # and SKIP the group removal and the daemon-reload below. Capture
    # the rc, finish every cleanup step, and propagate it at the end.
    local rollback_rc=0 group_rc=0
    rollback_component "ec" || rollback_rc=$?
    # gpasswd -d failure is reported by the helper as rc 1; capture it
    # here so `set -e` does not skip the daemon-reload below, then fold.
    remove_group_membership "plugdev" "$(get_real_user)" "ec" || group_rc=$?
    [ "$group_rc" -eq 0 ] || rollback_rc="$group_rc"

    # Step 5 (REQUIRED): daemon-reload. A failure is folded as rc 1
    # (not warn-only: a stale unit cache means the service state
    # rollback just restored may not be in effect) AND the retry
    # marker from step 3 is retained, so a re-run retries exactly this
    # reload instead of reporting an absent-component no-op.
    local reload_rc=0
    sudo systemctl daemon-reload || reload_rc=$?
    if [ "$reload_rc" -ne 0 ]; then
        log_error "systemctl daemon-reload failed (rc=$reload_rc); the EC uninstall retry marker is retained so a re-run retries the reload."
        log_error "Uninstall incomplete; retained state will be retried (see FAIL/WARN lines above)."
        return 1
    fi
    local pending_consume_rc=0
    manifest_remove_action "ec" "uninstall-daemon-reload" || pending_consume_rc=$?
    if [ "$pending_consume_rc" -ne 0 ]; then
        log_error "Failed to consume the EC daemon-reload retry marker (rc=$pending_consume_rc); marker retained for retry."
        log_error "Uninstall incomplete; retained state will be retried (see FAIL/WARN lines above)."
        return 1
    fi
    # Only report success when rollback fully succeeded. A failed
    # rollback retains state for a later retry, so a SUCCESS line here
    # would mislead both users and log parsers (see docs/UNINSTALL.md).
    if [ "$rollback_rc" -eq 0 ]; then
        log_success "EC utilities removed."
    else
        log_error "Uninstall incomplete; retained state will be retried (see FAIL/WARN lines above)."
    fi
    return "$rollback_rc"
}

# shellcheck disable=SC2120 # thin wrapper forwards caller args
uninstall_ec_tools() {
    run_manifest_operation _uninstall_ec_tools_body "$@"
}

ACTION="install"
ENABLE_BATTERY=0

while [ $# -gt 0 ]; do
    case "$1" in
        --install | -i)
            ACTION="install"
            shift
            ;;
        --enable-battery-limit)
            ENABLE_BATTERY=1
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

case "$ACTION" in
    install)
        install_ec_tools
        if [ "$ENABLE_BATTERY" = "1" ]; then
            enable_battery_service
        fi
        ;;
    uninstall)
        uninstall_ec_tools
        ;;
esac
