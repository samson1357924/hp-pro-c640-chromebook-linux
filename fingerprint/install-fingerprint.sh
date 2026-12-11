#!/usr/bin/env bash
# SPDX-License-Identifier: MIT
# fingerprint/install-fingerprint.sh - Cross-Distro Fingerprint Driver (crfpmoc) Installer & Manager
# Supports Hybrid A+C Architecture: Fast Prebuilt Packages with Automatic Source Build Fallback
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
# shellcheck source=lib/pam.sh
source "$ROOT_DIR/lib/pam.sh"

PKG_VERSION="${PKG_VERSION:-1.94.10}"
RELEASE_REPO="${RELEASE_REPO:-samson1357924/hp-pro-c640-chromebook-linux}"
RELEASE_TAG="${RELEASE_TAG:-latest}"
INSTALL_MODE="auto" # "auto" (Hybrid), "source" (Plan A), "prebuilt" (Plan C)
# #56 opt-in: when 1, a source install backs up (manifest-aware) and removes
# conflicting pre-existing /usr/local libfprint artifacts instead of refusing.
# CLI-only by design (parser below): an inherited environment value must
# never silently opt in to deleting /usr/local artifacts, so this is reset
# unconditionally here rather than defaulted from the environment.
CLEAN_LOCAL_LIBFPRINT=0

# Validate PKG_VERSION format (e.g. 1.94.10 or 1.94.10-2) to prevent path traversal
if ! [[ "$PKG_VERSION" =~ ^[0-9]+\.[0-9]+\.[0-9]+(-[0-9]+)?$ ]]; then
    echo "Invalid PKG_VERSION: $PKG_VERSION (expected X.Y.Z or X.Y.Z-N)" >&2
    exit 1
fi
# Derive base version without release suffix for candidate construction (avoid double -2)
PKG_BASE="${PKG_VERSION%%-*}"

# Validate RELEASE_REPO and RELEASE_TAG to prevent URL injection
if ! [[ "$RELEASE_REPO" =~ ^[A-Za-z0-9_.-]+/[A-Za-z0-9_.-]+$ ]]; then
    echo "Invalid RELEASE_REPO: $RELEASE_REPO (expected owner/repo)" >&2
    exit 1
fi
if ! [[ "$RELEASE_TAG" =~ ^[A-Za-z0-9._-]+$ ]] && [ "$RELEASE_TAG" != "latest" ]; then
    echo "Invalid RELEASE_TAG: $RELEASE_TAG" >&2
    exit 1
fi

show_help() {
    echo "Usage: $0 [OPTIONS]"
    echo ""
    echo "Options:"
    echo "  --install, -i           Install crfpmoc driver (Hybrid: prebuilt package with source fallback)"
    echo "  --source, --build       Force building from source (Plan A: pinned commit + driver overlay)"
    echo "  --prebuilt, --pkg       Force installing prebuilt package only (Plan C)"
    echo "  --release-tag <TAG>     GitHub Release tag to fetch prebuilt packages from (default: latest)"
    echo "  --release-repo <REPO>   GitHub repository for releases (default: samson1357924/hp-pro-c640-chromebook-linux)"
    echo "  --check, -c             Check fingerprint hardware, node, and driver status"
    echo "  --uninstall, -u         Uninstall custom libfprint driver & restore system package"
    echo "  --clean-local-libfprint Back up and remove conflicting /usr/local libfprint artifacts before a source install (explicit opt-in, #56)"
    echo "  --dry-run, -n           Preview steps without executing commands"
    echo "  --help, -h              Show this help message"
}

check_fp_status() {
    log_section "HP Pro c640 Fingerprint Hardware & Driver Status"
    check_dmi_board || true
    check_cros_fp_device || true

    local real_user
    real_user="$(get_real_user)"

    log_info "fprintd Device List for user '$real_user':"
    if command -v fprintd-list > /dev/null 2>&1; then
        fprintd-list "$real_user" || log_warn "fprintd-list returned non-zero. Device may not be registered yet."
    else
        log_warn "fprintd-list command not found in PATH."
    fi

    log_info "Installed libfprint libraries in $LIBDIR:"
    ls -la "$LIBDIR"/libfprint-2.so* 2> /dev/null || log_warn "No libfprint-2.so found in $LIBDIR."
}

# ---------------------------------------------------------------------------
# R70-09 (PR70 round-4): global fingerprint operation-entry recovery gate.
#
# The meson install-plan journal is the transaction boundary for the source
# install, but the other fingerprint install modes write the SAME /usr
# destinations: auto and explicit prebuilt both install libfprint-crfpmoc
# through dpkg/dnf/pacman and can overwrite files while a source journal is
# still pending. Uninstall likewise removes/restores those destinations.
# Recovery therefore cannot live only inside backup_meson_install_plan
# (source staging) and rollback_component: it must run at the fingerprint
# operation entry for EVERY install mode AND uninstall, BEFORE udev/sleep
# hook mutation, mode selection, package install, the crfpmoc.key ownership
# record, group removal, package removal or PAM/ldconfig cleanup.
#
# The callers run under run_manifest_operation's operation lock; the
# recovery function takes manifest_lock itself but is nested-safe (depth
# counter), so it re-reads the authoritative under-lock journal state.
# Semantics:
#  - no journal            -> rc0 (nothing to recover);
#  - staged                -> recovery drops it (install never ran);
#  - classified            -> recovery completes the terminal classify
#                             commit BEFORE mode selection or removal;
#  - terminal matching txn -> recovery clears journal + recorded GC only;
#  - attempted-without-outcome / corrupt / failed recovery -> refuse the
#    WHOLE fingerprint operation rc1, retaining journal and backups.
# This is a PREFLIGHT only: a rollback_component failure AFTER the gate
# keeps the existing "rollback started; a single service/file restore
# failure is best-effort cleanup" contract in _uninstall_fp_body.
# DRY_RUN keeps _meson_plan_journal_recover's warn-only rc0 behavior and
# performs no mutation. Source staging keeps its own recovery call as
# defense in depth; this gate makes the isolation boundary global.
# Fail-closed asymmetry (safe, intentional): a durable-terminal journal whose
# replay clear cannot fsync the backup directory refuses the operation until
# that fsync problem is repaired. The durable batch is GC-only (nothing is
# lost), but an unconfirmed clear is never treated as cleared.
# ---------------------------------------------------------------------------
_fingerprint_recovery_gate() {
    local operation="${1:-operation}" gate_rc=0
    _meson_plan_journal_recover || gate_rc=$?
    if [ "$gate_rc" -ne 0 ]; then
        log_error "Pending meson install-plan journal recovery failed; refusing fingerprint operation ${operation} (journal and backups retained)"
        return 1
    fi
    return 0
}

_uninstall_fp_body() {
    # Global operation-entry recovery gate (see _fingerprint_recovery_gate).
    # It MUST run before the crfpmoc.key ownership record, rollback_component,
    # group removal, package removal and udev/PAM/ldconfig cleanup below: an
    # ambiguous pending source transaction must refuse the WHOLE uninstall
    # before anything (especially package removal) can mutate the destinations
    # its journal still needs to classify. The gate is a preflight only;
    # rollback_component failures AFTER it still take the existing
    # best-effort-cleanup path below.
    if ! _fingerprint_recovery_gate "uninstall"; then
        return 1
    fi
    log_section "Uninstalling Custom crfpmoc Driver"
    # The encryption seed is created at driver runtime (first device open),
    # not at install time, so it can only be cleaned up on uninstall.
    if [ -f /var/lib/fprint/crfpmoc.key ]; then
        manifest_add_entry /var/lib/fprint/crfpmoc.key "fingerprint" "0"
        log_warn "Will remove /var/lib/fprint/crfpmoc.key (enrolled prints must be re-enrolled after reinstall)"
    fi
    # rollback_component now returns non-zero when a service/file could not be
    # restored. With `set -e` an unguarded call would abort here and SKIP the
    # group removal and the udev/PAM cleanup below. Capture the rc, finish
    # every cleanup step, and propagate it at the very end of the function.
    local rollback_rc=0
    rollback_component "fingerprint" || rollback_rc=$?
    # gpasswd -d failure is reported by the helper as rc 1; capture it here so
    # `set -e` does not skip the udev/PAM cleanup below, then fold it in.
    local group_rc=0
    remove_group_membership "plugdev" "$(get_real_user)" "fingerprint" || group_rc=$?
    [ "$group_rc" -eq 0 ] || rollback_rc="$group_rc"

    # Remove prebuilt package if installed via package manager
    if [ "${DRY_RUN:-0}" != "1" ]; then
        case "$DISTRO_FAMILY" in
            debian)
                if dpkg -s libfprint-crfpmoc > /dev/null 2>&1; then
                    log_info "Removing libfprint-crfpmoc package via apt..."
                    sudo env DEBIAN_FRONTEND=noninteractive apt-get remove -y libfprint-crfpmoc || true
                fi
                ;;
            fedora)
                if rpm -q libfprint-crfpmoc > /dev/null 2>&1; then
                    log_info "Removing libfprint-crfpmoc package via dnf..."
                    sudo dnf remove -y libfprint-crfpmoc || true
                fi
                ;;
            arch)
                if pacman -Q libfprint-crfpmoc > /dev/null 2>&1; then
                    log_info "Removing libfprint-crfpmoc package via pacman..."
                    sudo pacman -R --noconfirm libfprint-crfpmoc || true
                fi
                ;;
            suse)
                if rpm -q libfprint-crfpmoc > /dev/null 2>&1; then
                    log_info "Removing libfprint-crfpmoc package via zypper..."
                    sudo zypper --non-interactive remove -y libfprint-crfpmoc || true
                fi
                ;;
        esac

        sudo udevadm control --reload-rules 2> /dev/null || true
        log_info "Reloaded udev rules."

        # Revert PAM. Do not swallow a restore failure: fold its rc into the
        # final rollback_rc, but only AFTER all cleanup below has run.
        local pam_rc=0
        disable_pam_fingerprint || pam_rc=$?
        [ "$pam_rc" -eq 0 ] || rollback_rc="$pam_rc"

        # Re-register restored stock libraries
        sudo ldconfig

        log_info "To restore your distribution's stock libfprint package, run:"
        case "$DISTRO_FAMILY" in
            debian) echo "  sudo apt install --reinstall -y libfprint-2-2" ;;
            fedora) echo "  sudo dnf reinstall -y libfprint" ;;
            arch) echo "  sudo pacman -S --overwrite='*' libfprint" ;;
            suse) echo "  sudo zypper install --force libfprint-2-2" ;;
            *) echo "  Reinstall libfprint package via your distribution's package manager." ;;
        esac
    else
        log_dryrun "Remove package libfprint-crfpmoc if present"
        log_dryrun "udevadm control --reload-rules"
        log_dryrun "disable_pam_fingerprint"
        log_dryrun "ldconfig"
        log_dryrun "Reinstall stock libfprint package via your distribution's package manager"
    fi
    # Only report success after EVERY cleanup step (rollback, group removal,
    # PAM disable) has run AND rollback succeeded. A failed rollback retains
    # state for a later retry, so a SUCCESS line here would
    # contradict the WARN/FAIL lines and the documented contract.
    if [ "$rollback_rc" -eq 0 ]; then
        log_success "Fingerprint driver uninstallation finished."
    else
        log_error "Uninstall incomplete; retained state will be retried (see FAIL/WARN lines above)."
    fi
    # Propagate a rollback failure only after ALL cleanup above has run.
    return "$rollback_rc"
}

# One operation lock for udev/PAM records, driver deployment and service setup.
# The body itself starts with _fingerprint_recovery_gate, which completes or
# clears any pending source install-plan transaction BEFORE any uninstall
# mutation, and refuses the whole operation (no key record, no package/group/
# PAM cleanup) when recovery is ambiguous. rollback_component keeps its own
# nested recovery as defense in depth.
# shellcheck disable=SC2120 # thin wrapper forwards caller args
uninstall_fp() {
    run_manifest_operation _uninstall_fp_body "$@"
}

configure_udev_and_sleep_hook() {
    local real_user
    real_user="$(get_real_user)"

    # Configure udev device permissions & user group
    log_info "Configuring udev permissions for /dev/cros_fp..."
    local udev_rule_dst="/etc/udev/rules.d/60-cros-fp.rules"
    backup_file_manifest_aware "$udev_rule_dst" "fingerprint"

    if [ "${DRY_RUN:-0}" = "1" ]; then
        log_dryrun "Install 60-cros-fp.rules to $udev_rule_dst"
        log_dryrun "Add user '$real_user' to group plugdev"
    else
        sudo install -D -m 0644 "$SCRIPT_DIR/60-cros-fp.rules" "$udev_rule_dst"

        # Ensure plugdev group exists and add user
        if ! getent group plugdev > /dev/null 2>&1; then
            sudo groupadd plugdev 2> /dev/null || true
        fi
        if [ -n "$real_user" ] && [ "$real_user" != "root" ]; then
            if id -u "$real_user" > /dev/null 2>&1; then
                # Record the original membership before changing /etc/group;
                # the helper rolls its own record back if usermod fails. Check
                # rc explicitly so a harness using `||` cannot swallow it.
                if ! ensure_group_membership "plugdev" "$real_user" "fingerprint"; then
                    log_error "plugdev membership setup failed for '$real_user'; refusing to continue"
                    return 1
                fi
            else
                log_warn "User '$real_user' does not exist; skipping plugdev membership."
            fi
        fi

        sudo udevadm control --reload-rules 2> /dev/null || true
        sudo udevadm trigger --subsystem-match=misc 2> /dev/null || true
        [ -e /dev/cros_fp ] && sudo chmod 0660 /dev/cros_fp 2> /dev/null || true
    fi

    # Install system-sleep hook: stop fprintd before sleep so the first
    # unlock after resume gets a fresh daemon and a fully re-initialized
    # FPMCU (see docs/TROUBLESHOOTING.md §13 / gnome-shell#7791).
    local sleep_hook_dst="/usr/lib/systemd/system-sleep/fprintd-sleep.sh"
    backup_file_manifest_aware "$sleep_hook_dst" "fingerprint"
    if [ "${DRY_RUN:-0}" = "1" ]; then
        log_dryrun "Install $SCRIPT_DIR/systemd/fprintd-sleep.sh -> $sleep_hook_dst"
    else
        sudo install -D -m 0755 "$SCRIPT_DIR/systemd/fprintd-sleep.sh" "$sleep_hook_dst"
        log_success "Installed fprintd system-sleep hook."
    fi
}

configure_service_and_pam() {
    local real_user
    real_user="$(get_real_user)"

    log_info "Configuring fprintd service & PAM integration..."
    if [ "${DRY_RUN:-0}" = "1" ]; then
        log_dryrun "systemctl restart fprintd"
        log_dryrun "configure_pam_fingerprint"
        log_dryrun "fprintd-list $real_user"
    else
        # NOTE: deliberately do NOT create any fprintd.service.d drop-in.
        # The device-claim race on unlock (GNOME/gdm#1071) is fixed at the
        # PAM layer by configure_pam_fingerprint (fprintd out of common-auth,
        # fingerprint in sudo only) — see docs/TROUBLESHOOTING.md §13.
        sudo systemctl daemon-reload
        sudo systemctl restart fprintd.service 2> /dev/null || sudo systemctl restart fprintd 2> /dev/null || true
        configure_pam_fingerprint
        fprintd-list "$real_user" || true
    fi
}

# Prebuilt-install return-code contract (#60, R72-01/R72-04/R72-05).
# try_install_prebuilt_package() is invoked from _install_fp_body() in a
# tested context (`cmd || rc=$?`), which suppresses errexit throughout the
# function, so every failure below is checked explicitly instead of relying
# on set -e. It snapshots the libfprint-crfpmoc package-manager state before
# ANY manager mutation (runtime deps or the candidate install) and then
# classifies the outcome by comparing snapshot, post-install state and the
# candidate identity:
#   rc 0  success: the manager transaction/repair succeeded
#         (manager_final_ok) AND the verified postcondition holds. A failed
#         manager rc is never masked by a pre-existing matching package.
#   rc 1  not available / rejected with no state change: no candidate could
#         be attempted, or the attempt left the (absent-clean) snapshot
#         unchanged, so the auto-mode source fallback stays safe.
#   rc 2  new partial mutation: the snapshot was absent-clean and the
#         post-install state differs (a package the failed candidate just
#         introduced). Callers may run the snapshot-gated cleanup, which
#         removes only this case; never fall back blindly.
#   rc 3  preserved/unknown: the snapshot was a pre-existing healthy or
#         dirty package (preserved intact, never removed here), the state
#         changed under a present snapshot, the manager failed while the
#         desired version was already recorded, a dependency failure left
#         a present/changed state, or a state query was unknown. Callers
#         must not clean up by removal, fall back, or configure PAM.
PREBUILT_QUERY_CLASS="unknown"
PREBUILT_QUERY_EVRA=""
PREBUILT_QUERY_ARCH=""
PREBUILT_SNAP_CLASS=""
PREBUILT_SNAP_EVRA=""
PREBUILT_SNAP_ARCH=""
PREBUILT_SNAP_PKG_TYPE=""
PREBUILT_POST_CLASS="unknown"
PREBUILT_POST_EVRA=""
PREBUILT_POST_ARCH=""
PREBUILT_EXPECTED_EVRA=""
PREBUILT_EXPECTED_ARCH=""

query_prebuilt_package_state() {
    # $1 = pkg_type (deb|rpm|arch). Normalized tri-state query captured with
    # LC_ALL=C so the absent message matching is locale-independent:
    #   rc 0  decidable present; PREBUILT_QUERY_CLASS is present-healthy or
    #         present-dirty and PREBUILT_QUERY_EVRA/_ARCH hold its identity
    #   rc 1  proven absent-clean (strict allowlist per family, below)
    #   rc 2  unknown/query-error (any other rc/stderr, empty or multi-line
    #         or malformed output); PREBUILT_QUERY_CLASS is "unknown"
    # A query error is never treated as absence (R72-04).
    local pkg_type="${1:-}"
    PREBUILT_QUERY_CLASS="unknown"
    PREBUILT_QUERY_EVRA=""
    PREBUILT_QUERY_ARCH=""
    case "$pkg_type" in
        deb | rpm | arch) ;;
        *)
            log_error "Prebuilt package state query failed: unknown package type '$pkg_type'"
            return 2
            ;;
    esac
    local out="" err="" qrc=0 err_file=""
    err_file="$(mktemp -t crfpmoc-query-XXXXXX 2> /dev/null)" || err_file=""
    if [ -z "$err_file" ] || [ ! -f "$err_file" ]; then
        log_error "Prebuilt package state query failed: cannot create a temporary file for stderr capture (package type '$pkg_type')"
        return 2
    fi
    case "$pkg_type" in
        deb)
            out="$(LC_ALL=C dpkg-query -W -f='${Status}\t${Version}\t${Architecture}' libfprint-crfpmoc 2> "$err_file")" || qrc=$?
            ;;
        rpm)
            out="$(LC_ALL=C rpm -q --queryformat '%{NAME}\t%{EPOCH}\t%{VERSION}\t%{RELEASE}\t%{ARCH}\n' libfprint-crfpmoc 2> "$err_file")" || qrc=$?
            ;;
        arch)
            out="$(LC_ALL=C pacman -Q libfprint-crfpmoc 2> "$err_file")" || qrc=$?
            ;;
    esac
    err="$(cat "$err_file" 2> /dev/null)" || err=""
    rm -f "$err_file"
    case "$pkg_type" in
        deb)
            if [ "$qrc" -ne 0 ]; then
                case "$err" in
                    *"no packages found matching"*)
                        PREBUILT_QUERY_CLASS="absent-clean"
                        return 1
                        ;;
                esac
                return 2
            fi
            case "$out" in
                "" | *$'\n'*)
                    return 2
                    ;;
            esac
            # Split the TSV manually (not IFS read): tab is IFS whitespace,
            # so an IFS split would collapse empty Version/Architecture
            # fields of a not-installed row.
            local deb_rest="$out" deb_status="" deb_version="" deb_arch="" deb_extra=""
            case "$deb_rest" in
                *$'\t'*)
                    deb_status="${deb_rest%%$'\t'*}"
                    deb_rest="${deb_rest#*$'\t'}"
                    case "$deb_rest" in
                        *$'\t'*)
                            deb_version="${deb_rest%%$'\t'*}"
                            deb_arch="${deb_rest#*$'\t'}"
                            case "$deb_arch" in
                                *$'\t'*) deb_extra="1" ;;
                            esac
                            ;;
                        *)
                            return 2
                            ;;
                    esac
                    ;;
                *)
                    return 2
                    ;;
            esac
            if [ -n "$deb_extra" ]; then
                return 2
            fi
            local deb_want="" deb_err="" deb_state="" deb_extra_tok=""
            read -r deb_want deb_err deb_state deb_extra_tok <<< "$deb_status" || true
            if [ -z "$deb_want" ] || [ -z "$deb_err" ] || [ -z "$deb_state" ] || [ -n "$deb_extra_tok" ]; then
                return 2
            fi
            PREBUILT_QUERY_EVRA="$deb_version"
            PREBUILT_QUERY_ARCH="$deb_arch"
            case "$deb_want/$deb_err/$deb_state" in
                install/ok/installed | hold/ok/installed)
                    if [ -z "$deb_version" ] || [ -z "$deb_arch" ]; then
                        PREBUILT_QUERY_EVRA=""
                        PREBUILT_QUERY_ARCH=""
                        return 2
                    fi
                    PREBUILT_QUERY_CLASS="present-healthy"
                    return 0
                    ;;
                deinstall/ok/not-installed | deinstall/ok/config-files | purge/ok/not-installed | purge/ok/config-files | unknown/ok/not-installed | unknown/ok/config-files)
                    # Clear the identity: every absent-clean state compares
                    # equal (as rpm/arch already do), regardless of any
                    # version retained for config-file remnants.
                    PREBUILT_QUERY_EVRA=""
                    PREBUILT_QUERY_ARCH=""
                    PREBUILT_QUERY_CLASS="absent-clean"
                    return 1
                    ;;
            esac
            PREBUILT_QUERY_CLASS="present-dirty"
            return 0
            ;;
        rpm)
            if [ "$qrc" -eq 1 ]; then
                case "$err" in
                    *"is not installed"*)
                        PREBUILT_QUERY_CLASS="absent-clean"
                        return 1
                        ;;
                esac
                return 2
            fi
            if [ "$qrc" -ne 0 ]; then
                return 2
            fi
            case "$out" in
                "" | *$'\n'*)
                    return 2
                    ;;
            esac
            local rpm_rest="$out" rpm_name="" rpm_epoch="" rpm_version="" rpm_release="" rpm_arch="" rpm_extra=""
            case "$rpm_rest" in
                *$'\t'*)
                    rpm_name="${rpm_rest%%$'\t'*}"
                    rpm_rest="${rpm_rest#*$'\t'}"
                    case "$rpm_rest" in
                        *$'\t'*)
                            rpm_epoch="${rpm_rest%%$'\t'*}"
                            rpm_rest="${rpm_rest#*$'\t'}"
                            case "$rpm_rest" in
                                *$'\t'*)
                                    rpm_version="${rpm_rest%%$'\t'*}"
                                    rpm_rest="${rpm_rest#*$'\t'}"
                                    case "$rpm_rest" in
                                        *$'\t'*)
                                            rpm_release="${rpm_rest%%$'\t'*}"
                                            rpm_arch="${rpm_rest#*$'\t'}"
                                            case "$rpm_arch" in
                                                *$'\t'*) rpm_extra="1" ;;
                                            esac
                                            ;;
                                        *)
                                            return 2
                                            ;;
                                    esac
                                    ;;
                                *)
                                    return 2
                                    ;;
                            esac
                            ;;
                        *)
                            return 2
                            ;;
                    esac
                    ;;
                *)
                    return 2
                    ;;
            esac
            if [ -n "$rpm_extra" ] || [ "$rpm_name" != "libfprint-crfpmoc" ] || [ -z "$rpm_version" ] || [ -z "$rpm_release" ] || [ -z "$rpm_arch" ]; then
                return 2
            fi
            # Normalize no-epoch spellings so EVRA compares equal across
            # rpm builds; a real nonzero epoch stays in the EVRA prefix.
            case "$rpm_epoch" in
                "(none)" | "" | "0") rpm_epoch="" ;;
            esac
            if [ -n "$rpm_epoch" ]; then
                PREBUILT_QUERY_EVRA="${rpm_epoch}:${rpm_version}-${rpm_release}.${rpm_arch}"
            else
                PREBUILT_QUERY_EVRA="${rpm_version}-${rpm_release}.${rpm_arch}"
            fi
            PREBUILT_QUERY_ARCH="$rpm_arch"
            PREBUILT_QUERY_CLASS="present-healthy"
            return 0
            ;;
        arch)
            if [ "$qrc" -eq 1 ]; then
                case "$err" in
                    *"was not found"*)
                        PREBUILT_QUERY_CLASS="absent-clean"
                        return 1
                        ;;
                esac
                return 2
            fi
            if [ "$qrc" -ne 0 ]; then
                return 2
            fi
            case "$out" in
                "" | *$'\n'*)
                    return 2
                    ;;
            esac
            local arch_name="" arch_version="" arch_extra=""
            read -r arch_name arch_version arch_extra <<< "$out" || true
            if [ "$arch_name" != "libfprint-crfpmoc" ] || [ -z "$arch_version" ] || [ -n "$arch_extra" ]; then
                return 2
            fi
            PREBUILT_QUERY_EVRA="$arch_version"
            PREBUILT_QUERY_ARCH=""
            PREBUILT_QUERY_CLASS="present-healthy"
            return 0
            ;;
    esac
    return 2
}

snapshot_prebuilt_package_state() {
    # $1 = pkg_type. Records PREBUILT_SNAP_CLASS/_EVRA/_ARCH (and the type)
    # from query_prebuilt_package_state; returns that helper's tri-state rc
    # (0 present, 1 absent-clean, 2 unknown).
    local pkg_type="${1:-}" qrc=0
    PREBUILT_SNAP_PKG_TYPE="$pkg_type"
    # Reset the post-attempt state so rc-3 dispatch can never mistake a
    # stale post value from an earlier attempt for this attempt's outcome.
    PREBUILT_POST_CLASS="unknown"
    PREBUILT_POST_EVRA=""
    PREBUILT_POST_ARCH=""
    query_prebuilt_package_state "$pkg_type" || qrc=$?
    PREBUILT_SNAP_CLASS="$PREBUILT_QUERY_CLASS"
    PREBUILT_SNAP_EVRA="$PREBUILT_QUERY_EVRA"
    PREBUILT_SNAP_ARCH="$PREBUILT_QUERY_ARCH"
    return "$qrc"
}

candidate_expected_identity() {
    # $1 = pkg_type, $2 = candidate package file. Sets PREBUILT_EXPECTED_EVRA
    # /_ARCH from the candidate filename (metadata validation is a later
    # phase); returns 1 when the basename does not parse for its type.
    local pkg_type="${1:-}" pkg_file="${2:-}" base="" core=""
    PREBUILT_EXPECTED_EVRA=""
    PREBUILT_EXPECTED_ARCH=""
    base="${pkg_file##*/}"
    case "$pkg_type" in
        deb)
            case "$base" in
                libfprint-crfpmoc_*_amd64.deb) ;;
                *) return 1 ;;
            esac
            core="${base#libfprint-crfpmoc_}"
            core="${core%_amd64.deb}"
            [ -n "$core" ] || return 1
            PREBUILT_EXPECTED_EVRA="$core"
            PREBUILT_EXPECTED_ARCH="amd64"
            ;;
        rpm)
            case "$base" in
                libfprint-crfpmoc-*.x86_64.rpm) ;;
                *) return 1 ;;
            esac
            core="${base#libfprint-crfpmoc-}"
            core="${core%.x86_64.rpm}"
            [ -n "$core" ] || return 1
            PREBUILT_EXPECTED_EVRA="${core}.x86_64"
            PREBUILT_EXPECTED_ARCH="x86_64"
            ;;
        arch)
            case "$base" in
                libfprint-crfpmoc-*-x86_64.pkg.tar.*) ;;
                *) return 1 ;;
            esac
            core="${base#libfprint-crfpmoc-}"
            core="${core%%-x86_64*}"
            [ -n "$core" ] || return 1
            PREBUILT_EXPECTED_EVRA="$core"
            PREBUILT_EXPECTED_ARCH="x86_64"
            ;;
        *)
            return 1
            ;;
    esac
    return 0
}

verify_prebuilt_package_installed() {
    # $1 = pkg_type (deb|rpm|arch), $2 = candidate package file. Reimplemented
    # on the structured query helper: success requires a present-healthy
    # record whose EVRA (and architecture, where the query carries one)
    # exactly equals the candidate-filename identity — no trailing-junk
    # wildcard. The caller in try_install_prebuilt_package additionally
    # requires manager_final_ok, so a pre-existing matching package cannot
    # mask a failed candidate transaction (R72-05).
    local pkg_type="$1" pkg_file="$2"
    local base="${pkg_file##*/}"
    if ! candidate_expected_identity "$pkg_type" "$pkg_file"; then
        log_error "Prebuilt postcondition failed: cannot derive the expected version from candidate $base (package type '$pkg_type')"
        return 1
    fi
    local expected_evra="$PREBUILT_EXPECTED_EVRA" expected_arch="$PREBUILT_EXPECTED_ARCH" qrc=0
    query_prebuilt_package_state "$pkg_type" || qrc=$?
    if [ "$qrc" -eq 1 ]; then
        log_error "Prebuilt postcondition failed: libfprint-crfpmoc is absent-clean, expected version $expected_evra (candidate $base)"
        return 1
    fi
    if [ "$qrc" -ne 0 ]; then
        log_error "Prebuilt postcondition failed: libfprint-crfpmoc package state query is unknown, expected version $expected_evra (candidate $base)"
        return 1
    fi
    if [ "$PREBUILT_QUERY_CLASS" != "present-healthy" ]; then
        log_error "Prebuilt postcondition failed: libfprint-crfpmoc state is '${PREBUILT_QUERY_CLASS}' (${PREBUILT_QUERY_EVRA}), expected a healthy install of $expected_evra (candidate $base)"
        return 1
    fi
    if [ "$PREBUILT_QUERY_EVRA" != "$expected_evra" ]; then
        log_error "Prebuilt postcondition failed: installed libfprint-crfpmoc identity '${PREBUILT_QUERY_EVRA}' != candidate identity '$expected_evra' (candidate $base)"
        return 1
    fi
    case "$pkg_type" in
        deb | rpm)
            if [ "$PREBUILT_QUERY_ARCH" != "$expected_arch" ]; then
                log_error "Prebuilt postcondition failed: installed libfprint-crfpmoc architecture '${PREBUILT_QUERY_ARCH}' != candidate architecture '$expected_arch' (candidate $base)"
                return 1
            fi
            ;;
        arch)
            # pacman -Q carries no architecture; name+EVRA exactness above
            # (the query helper validates the name) is the identity check.
            ;;
    esac
    return 0
}

cleanup_failed_prebuilt_package() {
    # Snapshot-gated cleanup after an rc-2 failure (#60, R72-01/R72-04).
    # $1 (optional) = pkg_type; defaults to the snapshot type, then to the
    # distro family. Returns:
    #   0  verified absent-clean after an eligible removal
    #   1  still present/dirty after an attempted removal
    #   2  preserved/no-remove: snapshot present-healthy/dirty unchanged, or
    #      snapshot absent-clean and already absent-clean (no spurious rm)
    #   3  unknown: query error, no decidable snapshot, a present snapshot
    #      whose state changed, or no removal command for the family
    # A removal is attempted ONLY when the snapshot was absent-clean and the
    # current state is not absent-clean (i.e. only a partial package this
    # candidate just introduced). A failed removal command is never
    # downgraded to verified absence: only a final absent-clean query (rc 1
    # from the helper) returns 0. Called from a tested context, so every rc
    # is captured explicitly rather than relying on errexit.
    local pkg_type="${1:-${PREBUILT_SNAP_PKG_TYPE:-}}"
    if [ -z "$pkg_type" ]; then
        case "${DISTRO_FAMILY:-}" in
            debian) pkg_type="deb" ;;
            fedora | suse) pkg_type="rpm" ;;
            arch) pkg_type="arch" ;;
        esac
    fi
    if [ -z "${PREBUILT_SNAP_CLASS:-}" ] || [ "$PREBUILT_SNAP_CLASS" = "unknown" ]; then
        log_error "Cleanup skipped: no decidable pre-transaction snapshot for libfprint-crfpmoc, so no removal will be attempted"
        return 3
    fi
    if [ -z "$pkg_type" ]; then
        log_error "Cleanup skipped: unknown package type for distro family '${DISTRO_FAMILY:-}'"
        return 3
    fi
    local post_rc=0
    query_prebuilt_package_state "$pkg_type" || post_rc=$?
    local post_class="$PREBUILT_QUERY_CLASS" post_evra="$PREBUILT_QUERY_EVRA" post_arch="$PREBUILT_QUERY_ARCH"
    if [ "$PREBUILT_SNAP_CLASS" != "absent-clean" ]; then
        if [ "$post_rc" -eq 2 ]; then
            log_error "Cleanup skipped: libfprint-crfpmoc state query is unknown and the snapshot was ${PREBUILT_SNAP_CLASS} ${PREBUILT_SNAP_EVRA}; no removal will be attempted"
            return 3
        fi
        if [ "$post_class" = "$PREBUILT_SNAP_CLASS" ] && [ "$post_evra" = "$PREBUILT_SNAP_EVRA" ] && [ "$post_arch" = "$PREBUILT_SNAP_ARCH" ]; then
            log_warn "Cleanup skipped: previous libfprint-crfpmoc version ${PREBUILT_SNAP_EVRA} preserved unchanged; no removal attempted"
            return 2
        fi
        log_error "Cleanup skipped: libfprint-crfpmoc state changed from snapshot (${PREBUILT_SNAP_CLASS} ${PREBUILT_SNAP_EVRA}) to ${post_class} ${post_evra}; manual recovery required, no removal attempted"
        return 3
    fi
    if [ "$post_rc" -eq 1 ]; then
        log_info "Cleanup skipped: libfprint-crfpmoc is already absent-clean; no removal necessary"
        return 2
    fi
    if [ "$post_rc" -eq 2 ]; then
        log_warn "Cleanup: libfprint-crfpmoc state query is currently unknown, but the snapshot was absent-clean, so removal of the newly introduced partial package will be attempted"
    fi
    local remove_rc=0
    case "${DISTRO_FAMILY:-}" in
        debian)
            sudo env DEBIAN_FRONTEND=noninteractive apt-get remove -y libfprint-crfpmoc || remove_rc=$?
            ;;
        fedora)
            sudo dnf remove -y libfprint-crfpmoc || remove_rc=$?
            ;;
        suse)
            sudo zypper --non-interactive remove -y libfprint-crfpmoc || remove_rc=$?
            ;;
        arch)
            sudo pacman -R --noconfirm libfprint-crfpmoc || remove_rc=$?
            ;;
        *)
            log_error "Cleanup skipped: unknown distro family '${DISTRO_FAMILY:-}' (no removal command known)"
            return 3
            ;;
    esac
    local final_rc=0
    query_prebuilt_package_state "$pkg_type" || final_rc=$?
    if [ "$final_rc" -eq 1 ]; then
        if [ "$remove_rc" -ne 0 ]; then
            log_warn "Cleanup removal command exited rc=$remove_rc, but the package-manager query confirms libfprint-crfpmoc is absent-clean"
        fi
        log_info "Cleanup removed the partially installed libfprint-crfpmoc; its absence verified"
        return 0
    fi
    if [ "$final_rc" -eq 2 ]; then
        log_error "Cleanup failed: libfprint-crfpmoc state is unknown after a removal attempt (remove rc=$remove_rc); no clean state was verified"
        return 3
    fi
    log_error "Cleanup failed: libfprint-crfpmoc is still present (${PREBUILT_QUERY_CLASS} ${PREBUILT_QUERY_EVRA}) after a removal attempt (remove rc=$remove_rc)"
    return 1
}

report_failed_prebuilt_cleanup() {
    # Runs the snapshot-gated cleanup for an rc-2 prebuilt failure and logs
    # outcome-specific guidance per cleanup rc. Always returns 0 (the
    # failure itself is reported by the caller returning 1); never falls
    # back to a source build or configures PAM.
    local cleanup_rc=0
    cleanup_failed_prebuilt_package || cleanup_rc=$?
    case "$cleanup_rc" in
        0)
            log_error "Prebuilt install left libfprint-crfpmoc partially mutated (rc=2); the package has been removed and its absence verified. Refusing to fall back to a source build automatically — re-run with --source explicitly if you want Plan A."
            ;;
        2)
            if [ "${PREBUILT_SNAP_CLASS:-}" = "absent-clean" ]; then
                log_error "Prebuilt install left libfprint-crfpmoc partially mutated (rc=2); the package is already absent-clean and its absence verified, so no removal was necessary. Refusing to fall back to a source build automatically — re-run with --source explicitly if you want Plan A."
            else
                log_error "Prebuilt install failed (rc=2); previous version ${PREBUILT_SNAP_EVRA:-unknown} preserved intact and no removal was attempted, candidate not installed. Fix the candidate or remove the previous package manually before re-running with --source explicitly."
            fi
            ;;
        1)
            log_error "Prebuilt install left libfprint-crfpmoc partially mutated (rc=2) and cleanup removal was attempted but the package is still present/dirty; a clean package state could not be verified. Inspect the libfprint-crfpmoc package state manually before retrying (or remove it with your package manager)."
            ;;
        3)
            log_error "Prebuilt install left libfprint-crfpmoc partially mutated (rc=2) and the cleanup outcome is unknown (package-manager query error); no clean state was verified. Inspect the libfprint-crfpmoc package state manually before retrying (or remove it with your package manager)."
            ;;
        *)
            log_error "Prebuilt install left libfprint-crfpmoc partially mutated (rc=2) and cleanup returned unexpected rc=$cleanup_rc. Inspect the libfprint-crfpmoc package state manually before retrying."
            ;;
    esac
    return 0
}

log_prebuilt_rc3_guidance() {
    # Logs honest rc-3 guidance from the snapshot/post globals propagated
    # out of try_install_prebuilt_package: "preserved unchanged" is claimed
    # ONLY when the post state provably equals the snapshot; a changed
    # post state says the previous version is NOT intact, and an unknown
    # post state says so. Always returns 0 (callers return 1 themselves).
    local snap_class="${PREBUILT_SNAP_CLASS:-unknown}" snap_evra="${PREBUILT_SNAP_EVRA:-}" snap_arch="${PREBUILT_SNAP_ARCH:-}"
    local post_class="${PREBUILT_POST_CLASS:-unknown}" post_evra="${PREBUILT_POST_EVRA:-}" post_arch="${PREBUILT_POST_ARCH:-}"
    if [ "$post_class" = "unknown" ]; then
        log_error "Prebuilt install failed (rc=3); libfprint-crfpmoc current state unknown (snapshot ${snap_class} ${snap_evra}); refusing cleanup removal, source fallback or PAM on unknown state. Inspect the package state manually before retrying."
    elif [ "$snap_class" != "absent-clean" ] && [ "$post_class" = "$snap_class" ] && [ "$post_evra" = "$snap_evra" ] && [ "$post_arch" = "$snap_arch" ]; then
        log_error "Prebuilt install failed (rc=3); previous libfprint-crfpmoc version ${snap_evra} preserved unchanged (snapshot ${snap_class}), no cleanup removal, source fallback or PAM will be attempted. Fix the candidate or inspect the package state manually before retrying."
    else
        log_error "Prebuilt install failed (rc=3); libfprint-crfpmoc recorded ${snap_class} ${snap_evra} before the attempt, current state is ${post_class} ${post_evra} — previous version is NOT intact; refusing cleanup removal, source fallback or PAM. Inspect the package state manually before retrying."
    fi
    return 0
}

try_install_prebuilt_package() {
    log_info "Checking for prebuilt package for $DISTRO_FAMILY ($DISTRO_NAME)..."
    local arch_name
    arch_name="$(uname -m)"
    if [ "$arch_name" != "x86_64" ]; then
        log_warn "Architecture '$arch_name' is not x86_64; skipping prebuilt package."
        return 1
    fi

    local pkg_file=""
    local pkg_type=""

    # 1. Search local directories first
    local search_dirs=("$SCRIPT_DIR/packages" "$SCRIPT_DIR/packaging/output" "$ROOT_DIR/packages" "$PWD")
    case "$DISTRO_FAMILY" in
        debian)
            for d in "${search_dirs[@]}"; do
                local match
                match="$(find "$d" -maxdepth 1 -name "libfprint-crfpmoc_*_amd64.deb" 2> /dev/null | head -n 1 || true)"
                if [ -n "$match" ] && [ -f "$match" ]; then
                    pkg_file="$match"
                    pkg_type="deb"
                    log_info "Found local Debian package: $pkg_file"
                    break
                fi
            done
            ;;
        fedora | suse)
            for d in "${search_dirs[@]}"; do
                local match
                match="$(find "$d" -maxdepth 1 -name "libfprint-crfpmoc-*.x86_64.rpm" 2> /dev/null | head -n 1 || true)"
                if [ -n "$match" ] && [ -f "$match" ]; then
                    pkg_file="$match"
                    pkg_type="rpm"
                    log_info "Found local RPM package: $pkg_file"
                    break
                fi
            done
            ;;
        arch)
            for d in "${search_dirs[@]}"; do
                local match
                match="$(find "$d" -maxdepth 1 -name "libfprint-crfpmoc-*-x86_64.pkg.tar.*" 2> /dev/null | head -n 1 || true)"
                if [ -n "$match" ] && [ -f "$match" ]; then
                    pkg_file="$match"
                    pkg_type="arch"
                    log_info "Found local Arch package: $pkg_file"
                    break
                fi
            done
            ;;
    esac

    # 2. If no local package found, try downloading from GitHub Releases
    if [ -z "$pkg_file" ]; then
        # Re-validate RELEASE_* (may have been overridden via CLI args)
        if ! [[ "$RELEASE_REPO" =~ ^[A-Za-z0-9_.-]+/[A-Za-z0-9_.-]+$ ]]; then
            log_error "Invalid RELEASE_REPO: $RELEASE_REPO"
            return 1
        fi
        if ! [[ "$RELEASE_TAG" =~ ^[A-Za-z0-9._-]+$ ]] && [ "$RELEASE_TAG" != "latest" ]; then
            log_error "Invalid RELEASE_TAG: $RELEASE_TAG"
            return 1
        fi
        local release_base_url
        if [ "$RELEASE_TAG" = "latest" ]; then
            release_base_url="https://github.com/${RELEASE_REPO}/releases/latest/download"
        else
            release_base_url="https://github.com/${RELEASE_REPO}/releases/download/${RELEASE_TAG}"
        fi

        local remote_filename=""
        local -a remote_candidates=()
        case "$DISTRO_FAMILY" in
            debian)
                remote_candidates=(
                    "libfprint-crfpmoc_${PKG_BASE}-2_amd64.deb"
                    "libfprint-crfpmoc_${PKG_BASE}-1_amd64.deb"
                )
                pkg_type="deb"
                ;;
            fedora | suse)
                remote_candidates=(
                    "libfprint-crfpmoc-${PKG_BASE}-2.fc42.x86_64.rpm"
                    "libfprint-crfpmoc-${PKG_BASE}-2.x86_64.rpm"
                    "libfprint-crfpmoc-${PKG_BASE}-1.fc42.x86_64.rpm"
                    "libfprint-crfpmoc-${PKG_BASE}-1.x86_64.rpm"
                )
                pkg_type="rpm"
                ;;
            arch)
                remote_candidates=(
                    "libfprint-crfpmoc-${PKG_BASE}-2-x86_64.pkg.tar.zst"
                    "libfprint-crfpmoc-${PKG_BASE}-1-x86_64.pkg.tar.zst"
                )
                pkg_type="arch"
                ;;
            *)
                log_info "No official prebuilt package format for distro family '$DISTRO_FAMILY'."
                return 1
                ;;
        esac

        local tmp_download_dir
        tmp_download_dir="$(mktemp -d -t crfpmoc-pkg-XXXXXX)"
        # Ensure temp dir is cleaned on function return and on interrupt/exit
        trap 'rm -rf "${tmp_download_dir:-}"; trap - RETURN; trap - EXIT; trap - INT; trap - TERM' RETURN
        trap 'rm -rf "${tmp_download_dir:-}"; trap - RETURN; trap - EXIT; trap - INT; trap - TERM' EXIT INT TERM
        local tmp_target=""
        local download_url=""
        remote_filename=""

        if [ "${DRY_RUN:-0}" = "1" ]; then
            remote_filename="${remote_candidates[0]}"
            tmp_target="${tmp_download_dir}/${remote_filename}"
            log_dryrun "Would attempt download from ${release_base_url}/${remote_filename} -> $tmp_target (candidates: ${remote_candidates[*]})"
            pkg_file="$tmp_target"
            # DRY_RUN: keep trap for cleanup on return, but do not return early
        else
            local download_ok=0
            for candidate in "${remote_candidates[@]}"; do
                remote_filename="$candidate"
                tmp_target="${tmp_download_dir}/${remote_filename}"
                download_url="${release_base_url}/${remote_filename}"
                log_info "Downloading prebuilt package: $remote_filename ..."
                if command -v curl > /dev/null 2>&1; then
                    if curl -sSL -f -o "$tmp_target" "$download_url" 2> /dev/null && [ -s "$tmp_target" ]; then
                        download_ok=1
                        break
                    fi
                elif command -v wget > /dev/null 2>&1; then
                    if wget -q -O "$tmp_target" "$download_url" 2> /dev/null && [ -s "$tmp_target" ]; then
                        download_ok=1
                        break
                    fi
                fi
                rm -f "$tmp_target"
            done

            if [ "$download_ok" = "1" ] && [ -s "$tmp_target" ]; then
                log_success "Downloaded prebuilt package: $remote_filename"
                pkg_file="$tmp_target"
            else
                log_info "Prebuilt package not available from GitHub Releases (HTTP 404 or network unavailable)."
                rm -rf "$tmp_download_dir"
                return 1
            fi
        fi
    fi

    # Snapshot the package-manager state before ANY manager mutation
    # (runtime deps below, then the candidate install). Placement choice:
    # immediately before the dependency install, once the candidate and its
    # pkg_type are known — searching/downloading above performs no manager
    # mutation, so this is still strictly pre-mutation, and a missing
    # candidate keeps its rc-1 (not-available) meaning. An unknown snapshot
    # fails closed with rc 3 before anything is mutated.
    local snap_rc=0
    snapshot_prebuilt_package_state "$pkg_type" || snap_rc=$?
    if [ "$snap_rc" -eq 2 ] || [ "$PREBUILT_SNAP_CLASS" = "unknown" ]; then
        log_error "Prebuilt package state snapshot before installation is unknown for libfprint-crfpmoc (query rc=$snap_rc); refusing to mutate the package state (rc=3)"
        return 3
    fi
    log_info "Prebuilt package snapshot before installation: ${PREBUILT_SNAP_CLASS} ${PREBUILT_SNAP_EVRA} ${PREBUILT_SNAP_ARCH}"

    # 3. Install runtime dependencies. Explicit rc capture: this function
    # runs in an errexit-suppressed context at the call site, so a bare
    # install_packages call would let execution continue into the package
    # install after a dependency failure (#60). A dependency failure is
    # reclassified by re-querying the crfpmoc package state (NEW-1): only an
    # unchanged absent-clean state keeps rc 1 (the source path re-runs its
    # own build-dependency install); a present, changed or unknown state is
    # rc 3, because the dependency transaction may have mutated it.
    log_info "Installing runtime dependencies for $DISTRO_FAMILY..."
    read -r -a runtime_deps <<< "$(get_fingerprint_runtime_deps)"
    local deps_rc=0
    install_packages "${runtime_deps[@]}" || deps_rc=$?
    if [ "$deps_rc" -ne 0 ]; then
        local dep_post_rc=0
        query_prebuilt_package_state "$pkg_type" || dep_post_rc=$?
        PREBUILT_POST_CLASS="$PREBUILT_QUERY_CLASS"
        PREBUILT_POST_EVRA="$PREBUILT_QUERY_EVRA"
        PREBUILT_POST_ARCH="$PREBUILT_QUERY_ARCH"
        if [ "$dep_post_rc" -eq 1 ] && [ "$PREBUILT_SNAP_CLASS" = "absent-clean" ] && [ "$PREBUILT_QUERY_CLASS" = "absent-clean" ] && [ "$PREBUILT_QUERY_EVRA" = "$PREBUILT_SNAP_EVRA" ] && [ "$PREBUILT_QUERY_ARCH" = "$PREBUILT_SNAP_ARCH" ]; then
            log_error "Runtime dependency installation failed for $DISTRO_FAMILY; libfprint-crfpmoc unchanged and absent-clean, refusing to attempt installing $pkg_file (rc=1)"
            return 1
        fi
        if [ "$dep_post_rc" -eq 2 ]; then
            log_error "Runtime dependency installation failed for $DISTRO_FAMILY and the post-dependency libfprint-crfpmoc state is unknown (snapshot ${PREBUILT_SNAP_CLASS} ${PREBUILT_SNAP_EVRA}); refusing candidate install and fallback (rc=3)"
        elif [ "$PREBUILT_QUERY_CLASS" = "$PREBUILT_SNAP_CLASS" ] && [ "$PREBUILT_QUERY_EVRA" = "$PREBUILT_SNAP_EVRA" ] && [ "$PREBUILT_QUERY_ARCH" = "$PREBUILT_SNAP_ARCH" ]; then
            log_error "Runtime dependency installation failed for $DISTRO_FAMILY; libfprint-crfpmoc state is not unchanged absent-clean but is unchanged from the snapshot (snapshot ${PREBUILT_SNAP_CLASS} ${PREBUILT_SNAP_EVRA}, post-dependency ${PREBUILT_QUERY_CLASS} ${PREBUILT_QUERY_EVRA}); previous state preserved unchanged, refusing candidate install and fallback (rc=3)"
        else
            log_error "Runtime dependency installation failed for $DISTRO_FAMILY and libfprint-crfpmoc state changed during the dependency attempt (snapshot ${PREBUILT_SNAP_CLASS} ${PREBUILT_SNAP_EVRA}, post-dependency ${PREBUILT_QUERY_CLASS} ${PREBUILT_QUERY_EVRA}); previous version is NOT intact, refusing candidate install and fallback (rc=3)"
        fi
        return 3
    fi

    # 4. Install native package
    log_info "Installing package ($pkg_type): $pkg_file..."
    if [ "${DRY_RUN:-0}" = "1" ]; then
        log_dryrun "Install prebuilt package ($pkg_type): $pkg_file"
    else
        # Capture every manager rc explicitly, run the verified
        # postcondition, re-query the post state, then classify by
        # snapshot/post/desired comparison (see the contract above
        # verify_prebuilt_package_installed). Success (fall through to
        # rc 0) requires manager_final_ok AND verify_ok AND the post state
        # at the desired identity; a failed manager is never masked by a
        # pre-existing matching package (R72-05).
        local manager_final_ok=0 dpkg_rc=0 apt_rc=0 rpm_rc=0 arch_rc=0
        case "$pkg_type" in
            deb)
                sudo dpkg -i "$pkg_file" || dpkg_rc=$?
                if [ "$dpkg_rc" -ne 0 ]; then
                    log_info "dpkg -i failed (rc=$dpkg_rc); attempting dependency repair with apt-get install -f (repair success alone is NOT install proof — the postcondition below decides)..."
                    sudo env DEBIAN_FRONTEND=noninteractive apt-get install -f -y || apt_rc=$?
                    if [ "$apt_rc" -ne 0 ]; then
                        log_warn "apt-get install -f repair also failed (rc=$apt_rc)"
                    fi
                fi
                # Explicit final-ok assignment: dpkg success alone counts;
                # otherwise only a successful apt repair (which ran only
                # because dpkg failed) counts.
                if [ "$dpkg_rc" -eq 0 ]; then
                    manager_final_ok=1
                elif [ "$apt_rc" -eq 0 ]; then
                    manager_final_ok=1
                fi
                ;;
            rpm)
                if [ "$DISTRO_FAMILY" = "fedora" ]; then
                    sudo dnf install -y "$pkg_file" || rpm_rc=$?
                else
                    sudo zypper --non-interactive install --allow-unsigned-rpm "$pkg_file" || rpm_rc=$?
                fi
                if [ "$rpm_rc" -ne 0 ]; then
                    log_warn "rpm manager install exited rc=$rpm_rc; checking the recorded package state before deciding"
                fi
                if [ "$rpm_rc" -eq 0 ]; then
                    manager_final_ok=1
                fi
                ;;
            arch)
                sudo pacman -U --noconfirm --overwrite='*' "$pkg_file" || arch_rc=$?
                if [ "$arch_rc" -ne 0 ]; then
                    log_warn "pacman -U exited rc=$arch_rc; checking the recorded package state before deciding"
                fi
                if [ "$arch_rc" -eq 0 ]; then
                    manager_final_ok=1
                fi
                ;;
            *)
                log_error "Failed to install package $pkg_file: unknown package type '$pkg_type' (rc=3)"
                return 3
                ;;
        esac

        local verify_ok=0
        if verify_prebuilt_package_installed "$pkg_type" "$pkg_file"; then
            verify_ok=1
        fi
        local post_rc=0
        query_prebuilt_package_state "$pkg_type" || post_rc=$?
        local post_class="$PREBUILT_QUERY_CLASS" post_evra="$PREBUILT_QUERY_EVRA" post_arch="$PREBUILT_QUERY_ARCH"
        PREBUILT_POST_CLASS="$post_class"
        PREBUILT_POST_EVRA="$post_evra"
        PREBUILT_POST_ARCH="$post_arch"
        local expected_ok=0 expected_evra="" expected_arch=""
        if candidate_expected_identity "$pkg_type" "$pkg_file"; then
            expected_ok=1
            expected_evra="$PREBUILT_EXPECTED_EVRA"
            expected_arch="$PREBUILT_EXPECTED_ARCH"
        fi
        local post_is_snapshot=0 post_is_desired=0
        if [ "$post_class" = "$PREBUILT_SNAP_CLASS" ] && [ "$post_evra" = "$PREBUILT_SNAP_EVRA" ] && [ "$post_arch" = "$PREBUILT_SNAP_ARCH" ]; then
            post_is_snapshot=1
        fi
        if [ "$expected_ok" -eq 1 ] && [ "$post_class" = "present-healthy" ] && [ "$post_evra" = "$expected_evra" ]; then
            case "$pkg_type" in
                deb | rpm)
                    if [ "$post_arch" = "$expected_arch" ]; then
                        post_is_desired=1
                    fi
                    ;;
                arch)
                    post_is_desired=1
                    ;;
            esac
        fi

        if [ "$post_rc" -eq 2 ]; then
            log_error "Failed to install $pkg_type package $pkg_file: post-install libfprint-crfpmoc state query is unknown (snapshot ${PREBUILT_SNAP_CLASS} ${PREBUILT_SNAP_EVRA}); refusing to claim success (rc=3)"
            return 3
        elif [ "$manager_final_ok" -eq 1 ] && [ "$verify_ok" -eq 1 ] && [ "$post_is_desired" -eq 1 ]; then
            manifest_add_entry "package:libfprint-crfpmoc" "fingerprint" "0"
        elif [ "$verify_ok" -eq 1 ] && [ "$manager_final_ok" -ne 1 ] && [ "$post_is_snapshot" -eq 1 ] && [ "$post_is_desired" -eq 1 ]; then
            log_error "Failed to install $pkg_type package $pkg_file: libfprint-crfpmoc already recorded at desired version $expected_evra but candidate install/repair failed; preserved unchanged and not claiming success (rc=3)"
            return 3
        elif [ "$verify_ok" -eq 1 ]; then
            log_error "Failed to install $pkg_type package $pkg_file: manager success was not confirmed (transaction failed or post state inconsistent) but libfprint-crfpmoc is recorded at desired version $expected_evra; not claiming success and refusing fallback on an unconfirmed transaction (rc=3)"
            return 3
        elif [ "$manager_final_ok" -eq 1 ] && [ "$post_is_desired" -eq 1 ] && [ "$verify_ok" -ne 1 ]; then
            # Query-flap guard: the postcondition read failed transiently
            # but the post-install query shows the desired healthy
            # package. Reads are inconsistent — fail closed with rc 3 so
            # the snapshot/rc2 branches (and cleanup) can never remove a
            # genuinely installed desired package.
            log_error "Failed to install $pkg_type package $pkg_file: inconsistent libfprint-crfpmoc package-state reads (postcondition failed but post-install query shows desired version $expected_evra); refusing to claim success or remove the package (rc=3)"
            return 3
        elif [ "$post_is_snapshot" -eq 1 ]; then
            case "$PREBUILT_SNAP_CLASS" in
                absent-clean)
                    if [ "$manager_final_ok" -eq 1 ]; then
                        log_warn "Failed to install $pkg_type package $pkg_file: manager completed but libfprint-crfpmoc is not recorded at the candidate version; state remains absent-clean (snapshot unchanged), returning rc=1 for safe fallback"
                    else
                        log_warn "Failed to install $pkg_type package $pkg_file: candidate rejected with no state change; libfprint-crfpmoc remains absent-clean (snapshot unchanged), returning rc=1 for safe fallback"
                    fi
                    return 1
                    ;;
                present-healthy)
                    log_error "Failed to install $pkg_type package $pkg_file: previous libfprint-crfpmoc version $PREBUILT_SNAP_EVRA preserved intact (unchanged healthy snapshot); candidate not installed and no removal will be attempted (rc=3)"
                    return 3
                    ;;
                present-dirty)
                    log_error "Failed to install $pkg_type package $pkg_file: previous libfprint-crfpmoc state ($PREBUILT_SNAP_EVRA) preserved unchanged (dirty snapshot); candidate not installed and no removal will be attempted (rc=3)"
                    return 3
                    ;;
                *)
                    log_error "Failed to install $pkg_type package $pkg_file: package state unchanged from an unknown snapshot; refusing to claim success (rc=3)"
                    return 3
                    ;;
            esac
        else
            case "$PREBUILT_SNAP_CLASS" in
                absent-clean)
                    log_error "Failed to install $pkg_type package $pkg_file: libfprint-crfpmoc is not recorded installed at the candidate version and a new partial state was introduced (post ${post_class} ${post_evra} differs from the absent-clean snapshot); partial mutation (rc=2)"
                    return 2
                    ;;
                present-healthy | present-dirty)
                    log_error "Failed to install $pkg_type package $pkg_file: libfprint-crfpmoc state changed from snapshot (${PREBUILT_SNAP_CLASS} $PREBUILT_SNAP_EVRA) to ${post_class} ${post_evra}; manual recovery required, no automatic removal (rc=3)"
                    return 3
                    ;;
                *)
                    log_error "Failed to install $pkg_type package $pkg_file: libfprint-crfpmoc state changed from an unknown snapshot (${post_class} ${post_evra}); manual recovery required (rc=3)"
                    return 3
                    ;;
            esac
        fi

        if [ -n "${tmp_download_dir:-}" ] && [ -d "$tmp_download_dir" ]; then
            rm -rf "$tmp_download_dir"
        fi
    fi

    return 0
}

# Echo, one per line, the pre-existing /usr/local libfprint artifacts a
# source install would conflict with (#56). This is exactly the path set the
# old unconditional `sudo rm` block deleted: libraries + soname symlinks,
# pkgconfig, GIR/typelib, and the headers directory. An unmatched glob stays
# literal and is filtered out by the existence test; a dangling symlink
# still counts (-L), because removing/replacing it would destroy it.
enumerate_local_libfprint_conflicts() {
    local candidate
    for candidate in \
        /usr/local/lib/*/libfprint-2.so* \
        /usr/local/lib/libfprint-2.so* \
        /usr/local/lib/*/pkgconfig/libfprint-2.pc \
        /usr/local/lib/*/girepository-1.0/FPrint-2.0.typelib \
        /usr/local/share/gir-1.0/FPrint-2.0.gir \
        /usr/local/include/libfprint-2; do
        if [ -e "$candidate" ] || [ -L "$candidate" ]; then
            printf '%s\n' "$candidate"
        fi
    done
}

# A#1 first-wins guard for #56 opt-in removals. Returns 0 when $1 is
# already tracked in the manifest with an unusable bound backup: a
# record carrying a "backup" path that no longer exists (or is not a
# usable path string), or a manifest/python3 read failure (fail
# closed). backup_file_manifest_aware would reuse such a missing
# bound backup without creating a new one (first-wins), so removing
# the artifact would be unrecoverable. Returns 1 when the target is
# untracked, its bound backup still exists, or the record is a legacy
# unbound record (no "backup" key — rollback's legacy resolution is
# out of scope here, mirroring keyboard/_find_rollback_backup).
tracked_conflict_has_unusable_bound_backup() {
    # $1 = target. Python exit codes: 0 = bound backup unusable,
    # 1 = usable / untracked / legacy unbound, 2 = read/parse failure.
    local target="$1" guard_rc=0
    # shellcheck disable=SC2154 # MANIFEST_FILE is defined in lib/backup.sh
    [ -f "$MANIFEST_FILE" ] || return 1
    if ! command -v python3 > /dev/null 2>&1; then
        log_error "Cannot verify the tracked backup for $target (python3 unavailable); refusing to remove it"
        return 0
    fi
    # shellcheck disable=SC2154 # MANIFEST_FILE is defined in lib/backup.sh
    python3 - "$MANIFEST_FILE" "$target" << 'PY' || guard_rc=$?
import json, os, sys
manifest, target = sys.argv[1:3]
try:
    records = json.load(open(manifest)).get("records", [])
except Exception:
    sys.exit(2)
for record in records:
    if not isinstance(record, dict) or record.get("target") != target:
        continue
    if "backup" in record:
        bound = record.get("backup")
        sys.exit(1 if isinstance(bound, str) and bound and os.path.lexists(bound) else 0)
    sys.exit(1)
sys.exit(1)
PY
    if [ "$guard_rc" -eq 0 ] || [ "$guard_rc" -gt 1 ]; then
        return 0
    fi
    return 1
}

install_fp_from_source() {
    log_section "Compiling crfpmoc libfprint from Source (Plan A)"

    # 1. Install build dependencies
    log_step 1 4 "Installing compilation tools and dependencies for $DISTRO_FAMILY..."
    read -r -a build_deps <<< "$(get_fingerprint_build_deps)"
    install_packages "${build_deps[@]}"

    # 2. Prepare crfpmoc build tree
    log_step 2 4 "Preparing crfpmoc libfprint build tree..."
    local crfpmoc_dir="${CRFPMOC_DIR:-}"
    local is_temp_dir=0

    if [ -n "$crfpmoc_dir" ] && [ -d "$crfpmoc_dir" ]; then
        log_info "Using user-specified CRFPMOC_DIR: $crfpmoc_dir"
    elif [ -d "$ROOT_DIR/../crfpmoc" ]; then
        crfpmoc_dir="$(cd "$ROOT_DIR/../crfpmoc" && pwd)"
        log_info "Found sibling repository: $crfpmoc_dir"
    else
        if [ "${DRY_RUN:-0}" = "1" ]; then
            crfpmoc_dir="/tmp/crfpmoc-dryrun"
            log_dryrun "Would clone 3v1n0/libfprint (feature/crfpmoc) into secure temporary directory"
        else
            crfpmoc_dir="$(mktemp -d -t crfpmoc-build-XXXXXX)"
            is_temp_dir=1
            log_info "Cloning crfpmoc libfprint (pinned 3v1n0/libfprint feature/crfpmoc @ 5644259) into secure directory: $crfpmoc_dir..."
            git clone --depth 1 --branch feature/crfpmoc --single-branch https://gitlab.freedesktop.org/3v1n0/libfprint.git "$crfpmoc_dir"
            git -C "$crfpmoc_dir" fetch --depth 1 origin 56442591a5c302a906289f30988fb50fc3d82ed6 || {
                log_error "Failed to fetch pinned commit 56442591a5c302a906289f30988fb50fc3d82ed6 of 3v1n0/libfprint (feature/crfpmoc)."
                log_info "The pinned commit may have been rewritten upstream; verify against https://gitlab.freedesktop.org/3v1n0/libfprint."
                # return, not exit: keep the operation wrapper's unlock path.
                return 1
            }
            git -C "$crfpmoc_dir" checkout --detach FETCH_HEAD
        fi
    fi

    # Sync bundled driver source into the build tree
    if [ "${DRY_RUN:-0}" = "1" ]; then
        log_dryrun "Sync $SCRIPT_DIR/driver/* -> $crfpmoc_dir/libfprint/drivers/crfpmoc/"
        log_dryrun "Patch meson.build: add crfpmoc-proto.c to crfpmoc sources (if not already listed)"
    elif [ -d "$SCRIPT_DIR/driver" ] && [ -d "$crfpmoc_dir/libfprint/drivers/crfpmoc" ]; then
        log_info "Syncing local audited driver source files to build tree..."
        # A4: a failed sync must not silently build with a stale/partial
        # driver overlay — fail the install instead.
        if ! cp -f "$SCRIPT_DIR"/driver/crfpmoc* "$crfpmoc_dir/libfprint/drivers/crfpmoc/" 2> /dev/null; then
            log_error "Failed to sync bundled crfpmoc driver sources into the build tree; refusing to build with a stale or partial driver overlay"
            return 1
        fi

        # Upstream meson.build only lists crfpmoc.c + crfpmoc-ec-transfer.c;
        # the audited driver also ships crfpmoc-proto.c (pure protocol
        # parsing, used by crfpmoc.c) — add it to the source list idempotently.
        local meson_build="$crfpmoc_dir/libfprint/meson.build"
        if [ -f "$SCRIPT_DIR/driver/crfpmoc-proto.c" ] && [ -f "$meson_build" ] \
            && ! grep -q "drivers/crfpmoc/crfpmoc-proto.c" "$meson_build"; then
            log_info "Adding crfpmoc-proto.c to libfprint meson.build..."
            sed -i "s|'drivers/crfpmoc/crfpmoc-ec-transfer.c',|'drivers/crfpmoc/crfpmoc-ec-transfer.c',\n        'drivers/crfpmoc/crfpmoc-proto.c',|" "$meson_build"
        fi
    fi

    # 3. Build & Install libfprint
    log_step 3 4 "Building and installing libfprint with crfpmoc driver..."
    local meson_libdir="${LIBDIR#/usr/}"
    [ -z "$meson_libdir" ] && meson_libdir="lib"

    if [ "${DRY_RUN:-0}" = "1" ]; then
        # Dry-run preview only: meson install-plan validation is NOT
        # performed here (it requires a configured build tree).
        log_dryrun "meson setup build --prefix=/usr --libdir=$meson_libdir in $crfpmoc_dir"
        log_dryrun "ninja -C build && sudo ninja -C build install"
    else
        cd "$crfpmoc_dir"
        if [ ! -f "build/build.ninja" ]; then
            rm -rf build
            meson setup build --prefix=/usr --libdir="$meson_libdir" \
                -Ddrivers=default -Dintrospection=true \
                -Dgtk-examples=false -Ddoc=false
        else
            meson setup build --reconfigure --prefix=/usr --libdir="$meson_libdir" \
                -Ddrivers=default -Dintrospection=true \
                -Dgtk-examples=false -Ddoc=false
        fi

        ninja -C build

        # Stage -> mark attempted -> install -> commit (journal-backed):
        # stage backups for the untracked destinations ninja install will
        # write (libraries with soname symlinks, pkgconfig, GIR/typelib,
        # headers, metainfo, udev rules) from meson's install plan, so
        # uninstall can restore or remove all of them — not just
        # libfprint-2.so*. backup_meson_install_plan validates the plan,
        # stages backups with ZERO manifest writes and journals the stage;
        # backup_meson_install_plan_mark_attempted then records that an
        # install is about to happen. Immediately after ninja (any rc) this
        # caller classify-records the live outcomes into the journal --
        # trusted same-attempt snapshots that recovery later consumes
        # verbatim and never re-derives (recovery refuses attempted
        # journals without outcomes unless force-attested). Success then
        # plain-commits; a failed install classify-commits only deployed
        # destinations so unwritten dests stay untracked and their staged
        # backups are deleted. install_fp holds run_manifest_operation
        # across the whole sequence.
        # The plan/stage check must validate before ANY privileged mutation
        # below; the /usr/local cleanup's removal/refusal is #56/PR2, but it
        # must not run ahead of a failed plan check either.
        if ! backup_meson_install_plan "$crfpmoc_dir/build" "fingerprint"; then
            log_error "Meson install-plan staging failed; refusing to run privileged 'ninja install' without rollback coverage"
            return 1
        fi
        # Mark BEFORE the /usr/local cleanup on purpose: a crash during
        # cleanup must find the journal already attempted (cleanup touches
        # only /usr/local patterns, never --prefix=/usr dests; classify-record
        # after the attempt then records outcomes recovery can trust).
        # Do not reorder mark after cleanup.
        if ! backup_meson_install_plan_mark_attempted; then
            log_error "Could not mark staged meson install plan as attempted; refusing to run privileged 'ninja install' (staged journal retained at $BACKUP_BASE_DIR/.meson-plan-journal.json for recovery; staged backups remain)"
            return 1
        fi

        # #56: pre-existing /usr/local libfprint artifacts are outside the
        # /usr install plan above and may be a manually installed libfprint.
        # Never delete them unconditionally: without the explicit
        # --clean-local-libfprint opt-in, refuse (deleting nothing, running
        # no install) and list every conflicting path. With the opt-in,
        # back up each conflict first via backup_file_manifest_aware
        # (regular files, symlinks via cp -a, and the headers directory;
        # rollback restores all three), only then remove exactly the
        # enumerated paths. Already-tracked conflicts are NOT re-backed-up:
        # first-wins keeps (and rollback reuses) the pre-existing original
        # backup, so a tracked conflict whose bound backup no longer exists
        # is refused outright below — removal would be unrecoverable. (The
        # resulting stale-content delta — rollback restores the first-wins
        # bytes, not today's — is PR1 first-wins semantics, documented here,
        # not redesigned in PR2.) Any backup/removal failure aborts before
        # `ninja install`.
        local -a local_conflicts=()
        local conflict_path=""
        while IFS= read -r conflict_path; do
            if [ -n "$conflict_path" ]; then
                local_conflicts+=("$conflict_path")
            fi
        done < <(enumerate_local_libfprint_conflicts)
        # A#2 (warning only, installer-side): a conflict symlink resolving
        # outside /usr/local may fall outside rollback's restore scope, so
        # auto-restore can refuse it even though its backup is preserved.
        # Redesigning that scope check is a PR1-owned follow-up; here we
        # only warn so the opt-in removal is never a silent surprise.
        for conflict_path in "${local_conflicts[@]}"; do
            if [ -L "$conflict_path" ]; then
                local resolved_link=""
                resolved_link="$(realpath -m -- "$conflict_path" 2> /dev/null)" || resolved_link=""
                if [ -n "$resolved_link" ]; then
                    case "$resolved_link" in
                        /usr/local/* | /usr/local) ;;
                        *)
                            log_warn "conflict $conflict_path is a symlink resolving outside /usr/local (to $resolved_link): rollback scope-check may refuse auto-restore of such absolute links, although the backup itself is preserved"
                            ;;
                    esac
                fi
            fi
        done
        if [ "${#local_conflicts[@]}" -gt 0 ] && [ "${CLEAN_LOCAL_LIBFPRINT}" != "1" ]; then
            log_error "Refusing to install from source: conflicting libfprint artifacts already exist under /usr/local (outside the /usr install plan; they may be a manually installed libfprint):"
            for conflict_path in "${local_conflicts[@]}"; do
                log_error "  conflict: $conflict_path"
            done
            log_error "Nothing was deleted and no install was run. Re-run with --clean-local-libfprint to back up each untracked conflict and remove these /usr/local artifacts (already-tracked artifacts reuse their original first-wins backup; uninstall/rollback restores from it), or remove them manually and re-run."
            return 1
        fi
        if [ "${#local_conflicts[@]}" -gt 0 ]; then
            log_warn "--clean-local-libfprint given: backing up each untracked conflict (already-tracked artifacts reuse their first-wins backup) and removing ${#local_conflicts[@]} conflicting /usr/local libfprint artifact(s) (rollback can restore them)"
            # A#1: refuse before ANY removal (and before any new backup)
            # when an already-tracked conflict's bound backup is missing:
            # first-wins would reuse that missing backup, so removal
            # would be unrecoverable.
            for conflict_path in "${local_conflicts[@]}"; do
                if tracked_conflict_has_unusable_bound_backup "$conflict_path"; then
                    log_error "Refusing to remove already-tracked conflict $conflict_path: its manifest-bound backup is missing or unusable, so removal would be unrecoverable (restore the bound backup, or remove the artifact manually)"
                    return 1
                fi
            done
            for conflict_path in "${local_conflicts[@]}"; do
                if ! backup_file_manifest_aware "$conflict_path" "fingerprint"; then
                    log_error "Backup of conflicting artifact $conflict_path failed; refusing to remove any /usr/local artifact or run 'ninja install'"
                    return 1
                fi
            done
            for conflict_path in "${local_conflicts[@]}"; do
                if ! sudo rm -rf -- "$conflict_path"; then
                    log_error "Failed to remove conflicting artifact $conflict_path (a backup is recorded for it; rollback can restore it); refusing to run 'ninja install'"
                    return 1
                fi
            done
        fi

        local ninja_install_rc=0
        sudo ninja -C build install || ninja_install_rc=$?
        if ! backup_meson_install_plan_classify_record; then
            log_error "Could not classify-record staged meson install plan outcomes; journal retained at $BACKUP_BASE_DIR/.meson-plan-journal.json (attempted; recovery will refuse pending force)"
            return 1
        fi
        if [ "$ninja_install_rc" -ne 0 ]; then
            log_error "Privileged 'ninja install' failed (rc=$ninja_install_rc); classifying staged meson install plan to commit only deployed files"
            if backup_meson_install_plan_commit --classify; then
                log_info "Meson install-plan records committed covering partially installed files"
            else
                log_error "Meson install-plan classify commit failed after failed install: journal retained at $BACKUP_BASE_DIR/.meson-plan-journal.json; staged backups remain unclaimed under the backup base; manual recovery may be required"
            fi
            return 1
        fi
        if ! backup_meson_install_plan_commit; then
            log_error "Meson install-plan commit failed: files installed but rollback records not committed; journal retained at $BACKUP_BASE_DIR/.meson-plan-journal.json"
            return 1
        fi
        local ldconfig_rc=0
        sudo ldconfig || ldconfig_rc=$?
        if [ "$ldconfig_rc" -ne 0 ]; then
            log_error "ldconfig failed (rc=$ldconfig_rc) after installing libfprint"
            return 1
        fi

        # Clean up temporary build tree if generated
        if [ "$is_temp_dir" = "1" ] && [ -d "$crfpmoc_dir" ]; then
            rm -rf "$crfpmoc_dir"
        fi
    fi
}

_install_fp_body() {
    # Global operation-entry recovery gate (see _fingerprint_recovery_gate).
    # This runs BEFORE check_dmi_board/check_cros_fp_device,
    # configure_udev_and_sleep_hook, mode selection and both
    # try_install_prebuilt_package and install_fp_from_source. A pending
    # attempted source journal must refuse all three modes; a classified one
    # must complete its terminal classify commit before the package branch can
    # overwrite the same /usr destinations.
    if ! _fingerprint_recovery_gate "install"; then
        return 1
    fi
    log_section "Installing crfpmoc Fingerprint Driver for HP Pro c640 ($DISTRO_NAME)"

    # 0. Preflight checks
    check_dmi_board || true
    if ! check_cros_fp_device; then
        if [ "${DRY_RUN:-0}" != "1" ]; then
            log_error "Preflight failed: /dev/cros_fp not found. Aborting install (run --check for details)."
            return 1
        fi
    fi

    # Configure udev & sleep hook first
    configure_udev_and_sleep_hook

    # Select installation path (Hybrid A+C). The prebuilt rc is captured
    # explicitly (`|| rc=$?`): try_install_prebuilt_package runs in an
    # errexit-suppressed context, and its rc contract (see
    # verify_prebuilt_package_installed) decides what may happen next —
    # rc 0 only reaches the success log and PAM setup below; rc 1 is the
    # clean, unchanged-absent case that may fall back to source; rc 2 is a
    # newly introduced partial mutation whose snapshot-gated cleanup runs
    # before failing; rc 3 is a preserved/unknown state that must never be
    # removed, fallen back from, or PAM-configured on top of (#60).
    local installed_ok=0
    local prebuilt_rc=0
    if [ "$INSTALL_MODE" = "prebuilt" ]; then
        try_install_prebuilt_package || prebuilt_rc=$?
        if [ "$prebuilt_rc" -eq 0 ]; then
            installed_ok=1
        elif [ "$prebuilt_rc" -eq 2 ]; then
            # NEW-5: prebuilt-only mode gets the same snapshot-aware
            # cleanup and outcome guidance as auto mode (no fallback/PAM).
            report_failed_prebuilt_cleanup
            return 1
        elif [ "$prebuilt_rc" -eq 3 ]; then
            log_prebuilt_rc3_guidance
            return 1
        else
            log_error "Prebuilt package installation requested, but no matching package could be installed (rc=$prebuilt_rc)."
            return 1
        fi
    elif [ "$INSTALL_MODE" = "source" ]; then
        install_fp_from_source
        installed_ok=1
    else
        # "auto" (Hybrid): try prebuilt package first, fallback to source
        try_install_prebuilt_package || prebuilt_rc=$?
        if [ "$prebuilt_rc" -eq 0 ]; then
            log_success "Prebuilt package installed successfully! (Plan C)"
            installed_ok=1
        elif [ "$prebuilt_rc" -eq 2 ]; then
            # New partial mutation: attempt snapshot-gated cleanup, then
            # fail with outcome-specific instructions instead of silently
            # starting a source build on top of dirty package-manager
            # state. Cleanup only ever removes a package this candidate
            # introduced (snapshot absent-clean); a pre-existing package
            # is preserved by construction (it returns rc 3, not rc 2).
            report_failed_prebuilt_cleanup
            return 1
        elif [ "$prebuilt_rc" -eq 3 ]; then
            log_prebuilt_rc3_guidance
            return 1
        elif [ "$prebuilt_rc" -eq 1 ]; then
            log_info "No prebuilt package available or download failed; falling back to source compilation (Plan A)..."
            install_fp_from_source
            installed_ok=1
        else
            # Fail closed: rc outside the documented 0/1/2/3 contract means
            # the package-manager state is unknown — never fall back to a
            # source build on top of it, and never configure PAM.
            log_error "Prebuilt package installation returned unexpected rc=$prebuilt_rc (expected 0, 1, 2 or 3); refusing to fall back to a source build or configure PAM on unknown package state"
            return 1
        fi
    fi

    if [ "$installed_ok" != "1" ]; then
        log_error "Failed to install crfpmoc driver."
        return 1
    fi

    # Configure PAM & restart fprintd service
    configure_service_and_pam

    local real_user
    real_user="$(get_real_user)"
    log_section "Fingerprint setup completed successfully! 🎉"
    echo "To enroll your fingerprint, run:"
    echo "    fprintd-enroll \"$real_user\""
    echo "To verify enrollment, run:"
    echo "    fprintd-verify \"$real_user\""
}

# One operation lock for udev/PAM records, driver deployment and service setup.
# The body itself starts with _fingerprint_recovery_gate: every install mode
# (auto/source/prebuilt) completes or clears a pending source install-plan
# transaction before any udev mutation or package/source deployment, and an
# ambiguous recovery refuses the operation with journal+backups retained.
# backup_meson_install_plan keeps its own recovery call as defense in depth.
# shellcheck disable=SC2120 # thin wrapper forwards caller args
install_fp() {
    run_manifest_operation _install_fp_body "$@"
}

# CLI Argument Parsing
ACTION="install"
while [ $# -gt 0 ]; do
    case "$1" in
        --install | -i)
            ACTION="install"
            shift
            ;;
        --source | --build | --build-from-source)
            ACTION="install"
            INSTALL_MODE="source"
            shift
            ;;
        --prebuilt | --pkg)
            ACTION="install"
            INSTALL_MODE="prebuilt"
            shift
            ;;
        --clean-local-libfprint)
            CLEAN_LOCAL_LIBFPRINT=1
            shift
            ;;
        --release-tag)
            if [ $# -lt 2 ] || [ -z "${2:-}" ] || [[ "${2:-}" == --* ]]; then
                log_error "--release-tag requires a non-empty argument"
                show_help
                exit 1
            fi
            RELEASE_TAG="$2"
            if ! [[ "$RELEASE_TAG" =~ ^[A-Za-z0-9._-]+$ ]] && [ "$RELEASE_TAG" != "latest" ]; then
                log_error "Invalid RELEASE_TAG: $RELEASE_TAG"
                exit 1
            fi
            shift 2
            ;;
        --release-repo)
            if [ $# -lt 2 ] || [ -z "${2:-}" ] || [[ "${2:-}" == --* ]]; then
                log_error "--release-repo requires a non-empty argument"
                show_help
                exit 1
            fi
            RELEASE_REPO="$2"
            if ! [[ "$RELEASE_REPO" =~ ^[A-Za-z0-9_.-]+/[A-Za-z0-9_.-]+$ ]]; then
                log_error "Invalid RELEASE_REPO: $RELEASE_REPO (expected owner/repo)"
                exit 1
            fi
            shift 2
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

case "$ACTION" in
    install)
        install_fp
        ;;
    check)
        check_fp_status
        ;;
    uninstall)
        uninstall_fp
        ;;
esac
