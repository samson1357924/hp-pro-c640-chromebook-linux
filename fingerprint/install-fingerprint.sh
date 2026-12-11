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

# Package-manager state probe for libfprint-crfpmoc:
#   0 = present, 1 = strictly absent, 2 = query error / unknown family.
# Absence must be STRICT, never inferred from a bare non-zero rc:
#  - debian (tristate, round-2 m1): `dpkg -s` exits 0 for installed AND
#    config-files remnants, so presence is the dpkg-query Status
#    predicate (the same idiom the prebuilt postcondition uses):
#    rc 0 + a *-config-files Status = strictly absent (binaries gone);
#    rc 0 + any other non-empty Status (install ok installed,
#    half-configured, unpacked, triggers-*, ...) = present, and the
#    removal attempt resolves the state; rc 1 (no such package) =
#    strictly absent; any other rc (db error, 127, ...) = query error.
#  - fedora/suse (rpm -q) and arch (pacman -Q): absent ONLY on rc 1 with
#    the not-installed/not-found wording; any other rc or output is a
#    query error (2), never absent — a broken rpmdb must not let us
#    consume the ownership record.
# All queries run LC_ALL=C so the wording/status matching is locale-proof.
_fp_pkg_query_state() {
    local out="" rc=0 status=""
    case "$DISTRO_FAMILY" in
        debian)
            status="$(LC_ALL=C dpkg-query -W -f='${Status}' libfprint-crfpmoc 2> /dev/null)" || rc=$?
            if [ "$rc" -eq 0 ]; then
                case "$status" in
                    *"config-files"*) return 1 ;;
                    "") return 2 ;;
                    *) return 0 ;;
                esac
            fi
            if [ "$rc" -eq 1 ]; then
                return 1
            fi
            return 2
            ;;
        fedora | suse)
            out="$(LC_ALL=C rpm -q libfprint-crfpmoc 2>&1)" || rc=$?
            if [ "$rc" -eq 0 ]; then
                return 0
            fi
            if [ "$rc" -eq 1 ] && printf '%s' "$out" | grep -q "not installed"; then
                return 1
            fi
            return 2
            ;;
        arch)
            out="$(LC_ALL=C pacman -Q libfprint-crfpmoc 2>&1)" || rc=$?
            if [ "$rc" -eq 0 ]; then
                return 0
            fi
            if [ "$rc" -eq 1 ] && printf '%s' "$out" | grep -q "not found"; then
                return 1
            fi
            return 2
            ;;
        *) return 2 ;;
    esac
}

_fp_pkg_manager_name() {
    case "$DISTRO_FAMILY" in
        debian) echo "apt" ;;
        fedora) echo "dnf" ;;
        arch) echo "pacman" ;;
        suse) echo "zypper" ;;
        *) echo "your package manager" ;;
    esac
}

# Remove libfprint-crfpmoc ONLY when the manifest's packages[] section
# proves this project installed it (#55). The removal rc is captured and
# absence is verified with the same manager query before the ownership
# entry is consumed; any failure retains the entry for retry and returns
# 1. A present package with no ownership record (pre-existing, or
# installed before packages[] tracking existed) is left untouched.
_fp_remove_owned_package() {
    local state_rc=0 probe_rc=0 remove_rc=0 manager=""
    manager="$(_fp_pkg_manager_name)"
    case "$DISTRO_FAMILY" in
        debian | fedora | arch | suse) ;;
        *)
            log_warn "Unknown distro family '$DISTRO_FAMILY'; cannot verify libfprint-crfpmoc state, leaving the package and its ownership record untouched."
            return 0
            ;;
    esac
    _fp_pkg_query_state || state_rc=$?
    manifest_has_package "libfprint-crfpmoc" "fingerprint" || probe_rc=$?
    case "$probe_rc" in
        2)
            log_error "Manifest at $MANIFEST_FILE is corrupt/invalid; refusing to remove the libfprint-crfpmoc package."
            return 1
            ;;
        1)
            # No ownership record: never remove. Warn only on a STRICTLY
            # present package (on the PAM-strand retry path the package
            # is normally already gone, where a "leaving package" warn
            # would be misleading); a query error warns unverified.
            if [ "$state_rc" -eq 0 ]; then
                log_warn "libfprint-crfpmoc is installed but has no package-ownership record in the manifest (no ownership record: pre-ownership-tracking install or a failed record write); leaving package; remove manually via $manager if desired."
            elif [ "$state_rc" -eq 2 ]; then
                log_warn "Cannot determine whether libfprint-crfpmoc is installed (package-manager query failed); leaving the package untouched — verify manually via $manager if desired."
            else
                log_info "libfprint-crfpmoc package is not installed; nothing to remove."
            fi
            return 0
            ;;
    esac
    # probe_rc 0: this project installed the package.
    if [ "$state_rc" -eq 1 ]; then
        # Strictly absent (verified by the query): consume the stale
        # ownership record without a removal attempt.
        log_info "libfprint-crfpmoc is already absent (verified by package-manager query); consuming its stale package-ownership record."
        if ! manifest_remove_package "libfprint-crfpmoc" "fingerprint"; then
            log_error "Could not consume the libfprint-crfpmoc package-ownership record; keeping it for retry."
            return 1
        fi
        return 0
    fi
    if [ "$state_rc" -eq 2 ]; then
        # Query error is never absence: attempt the removal anyway, then
        # re-verify strictly below; the record is retained on any doubt.
        log_error "Package-manager query for libfprint-crfpmoc failed (state unverified); attempting removal anyway and re-verifying strictly."
    fi
    case "$DISTRO_FAMILY" in
        debian)
            log_info "Removing libfprint-crfpmoc package via apt..."
            sudo env DEBIAN_FRONTEND=noninteractive apt-get remove -y libfprint-crfpmoc || remove_rc=$?
            ;;
        fedora)
            log_info "Removing libfprint-crfpmoc package via dnf..."
            sudo dnf remove -y libfprint-crfpmoc || remove_rc=$?
            ;;
        arch)
            log_info "Removing libfprint-crfpmoc package via pacman..."
            sudo pacman -R --noconfirm libfprint-crfpmoc || remove_rc=$?
            ;;
        suse)
            log_info "Removing libfprint-crfpmoc package via zypper..."
            sudo zypper --non-interactive remove -y libfprint-crfpmoc || remove_rc=$?
            ;;
    esac
    state_rc=0
    _fp_pkg_query_state || state_rc=$?
    if [ "$state_rc" -eq 0 ]; then
        log_error "libfprint-crfpmoc is still installed after the removal attempt (rc=$remove_rc); keeping its ownership record for retry."
        return 1
    fi
    if [ "$state_rc" -eq 2 ]; then
        log_error "Cannot verify libfprint-crfpmoc absence after the removal attempt (package-manager query error); keeping its ownership record for retry."
        return 1
    fi
    # Absence verified by the manager query. A non-zero removal rc that
    # still reached the goal state is a warning (the PR2 cleanup pattern),
    # not a retained-record failure.
    if [ "$remove_rc" -ne 0 ]; then
        log_warn "Removal command exited rc=$remove_rc, but the package-manager query confirms libfprint-crfpmoc is no longer installed"
    fi
    if ! manifest_remove_package "libfprint-crfpmoc" "fingerprint"; then
        log_error "Could not consume the libfprint-crfpmoc package-ownership record; keeping it for retry."
        return 1
    fi
    log_info "Removed libfprint-crfpmoc package and consumed its ownership record."
    return 0
}

# True when a PAM restore snapshot survives next to the manifest (the
# Debian selection sidecar halves, or a Fedora/SUSE baseline). Uses
# lib/pam.sh's env-seam variables (this installer sources lib/pam.sh, and
# the variables share the same manifest-dir derivation); falls back to
# the same derived defaults when a variable is unset.
_fp_pam_restore_pending() {
    local sidecar="${_PAM_SEL_SIDECAR:-${MANIFEST_FILE%/*}/pam-selection}"
    local saved="${_PAM_SAVED_SNAPSHOT_DIR:-${sidecar}.saved}"
    local common="${_PAM_COMMON_SNAPSHOT_DIR:-${sidecar}.common}"
    local fedora="${_PAM_FEDORA_BASELINE:-${MANIFEST_FILE%/*}/pam-fedora-baseline}"
    local suse="${_PAM_SUSE_BASELINE:-${MANIFEST_FILE%/*}/pam-suse-baseline}"
    local f=""
    for f in "$sidecar" "$saved" "$common" "$fedora" "$suse"; do
        if [ -e "$f" ] || [ -L "$f" ]; then
            return 0
        fi
    done
    return 1
}

_uninstall_fp_body() {
    log_section "Uninstalling Custom crfpmoc Driver"
    # Ownership gate (#55) BEFORE any side effect: a corrupt manifest
    # fails closed with zero mutations, and a manifest with no fingerprint
    # entries (or no manifest at all) is a no-op — EXCEPT when a PAM
    # restore snapshot is still pending (#55 strand): an earlier partial
    # uninstall may have drained every manifest record while its PAM
    # restore failed, and a no-op here would strand that restore forever.
    # In that case fall through the tracked flow (rollback/group/package
    # steps no-op on the drained manifest; disable_pam_fingerprint runs
    # the pending restore). This probe is read-only.
    local probe_rc=0
    manifest_component_state "fingerprint" || probe_rc=$?
    case "$probe_rc" in
        0) ;;
        1)
            if _fp_pam_restore_pending; then
                log_info "No fingerprint records in the manifest, but a PAM restore snapshot is pending; proceeding so the PAM restore can complete (manifest records already drained by an earlier partial uninstall)."
            else
                log_info "Fingerprint component was not installed by this project; nothing to do (no fingerprint records in the manifest)."
                return 0
            fi
            ;;
        *)
            log_error "Manifest at $MANIFEST_FILE is corrupt/invalid; refusing to uninstall fingerprint (no side effects performed)."
            return 1
            ;;
    esac
    # The encryption seed is created at driver runtime (first device open),
    # not at install time, so it can only be cleaned up on uninstall.
    # Record it BEFORE rollback so rollback deletes it; capture the rc
    # (#55 A3) — an unrecorded seed deletion would be unrecoverable, so a
    # failed record also gates the destructive cleanup below.
    local seed_rc=0
    if [ -f /var/lib/fprint/crfpmoc.key ]; then
        if ! manifest_add_entry /var/lib/fprint/crfpmoc.key "fingerprint" "0"; then
            seed_rc=1
            log_error "Could not record the fingerprint seed /var/lib/fprint/crfpmoc.key in the manifest; refusing the destructive cleanup steps below."
            log_error "The seed file /var/lib/fprint/crfpmoc.key remains on disk unrecorded and will not be cleaned up; if a later uninstall finds no fingerprint records it will no-op, so the stranded seed may then need manual removal."
        else
            log_warn "Will remove /var/lib/fprint/crfpmoc.key (enrolled prints must be re-enrolled after reinstall)"
        fi
    fi
    # rollback_component now returns non-zero when a service/file could not be
    # restored. With `set -e` an unguarded call would abort here. Capture
    # the rc and propagate it at the very end. When rollback (or the seed
    # record) failed, the group/package/udev/PAM steps are SKIPPED (#55):
    # their records stay in the manifest for a later retry instead of
    # being consumed by cleanup that assumes the files were restored.
    local rollback_rc=0
    rollback_component "fingerprint" || rollback_rc=$?
    local cleanup_ok=0
    if [ "$rollback_rc" -eq 0 ] && [ "$seed_rc" -eq 0 ]; then
        cleanup_ok=1
    fi

    if [ "${DRY_RUN:-0}" != "1" ]; then
        if [ "$cleanup_ok" = "1" ]; then
            # gpasswd -d failure is reported by the helper as rc 1; capture
            # it here so `set -e` does not skip the udev/PAM cleanup below,
            # then fold it in.
            local group_rc=0
            remove_group_membership "plugdev" "$(get_real_user)" "fingerprint" || group_rc=$?
            [ "$group_rc" -eq 0 ] || rollback_rc="$group_rc"

            # Remove the prebuilt package only with recorded ownership
            # (packages[]); the rc is folded and absence is verified.
            local pkg_rc=0
            _fp_remove_owned_package || pkg_rc=$?
            [ "$pkg_rc" -eq 0 ] || rollback_rc="$pkg_rc"

            sudo udevadm control --reload-rules 2> /dev/null || true
            log_info "Reloaded udev rules."

            # Revert PAM. Do not swallow a restore failure: fold its rc
            # into the final rollback_rc, but only AFTER all cleanup below
            # has run.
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
            log_error "Skipping group/package/udev/PAM cleanup because fingerprint rollback (or the seed record) failed; records are retained for retry."
        fi
    else
        log_dryrun "Remove package libfprint-crfpmoc if present"
        log_dryrun "udevadm control --reload-rules"
        log_dryrun "disable_pam_fingerprint"
        log_dryrun "ldconfig"
        log_dryrun "Reinstall stock libfprint package via your distribution's package manager"
    fi
    [ "$seed_rc" -eq 0 ] || rollback_rc="$seed_rc"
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

# Prebuilt-install return-code contract (#60). try_install_prebuilt_package()
# is invoked from _install_fp_body() in a tested context (`cmd || rc=$?`),
# which suppresses errexit throughout the function, so every failure below
# is checked explicitly instead of relying on set -e:
#   rc 0  package manager records libfprint-crfpmoc installed at the version
#         encoded in the candidate filename (postcondition verified);
#   rc 1  not available / not attempted — no libfprint-crfpmoc package-manager
#         mutation happened, so the auto-mode source fallback stays safe.
#         This includes runtime-dependency failure: the crfpmoc package
#         itself was never attempted (only distro deps may be partial, and
#         the source path re-runs its own build-dependency install);
#   rc 2  partial mutation — a package-manager install/repair was attempted
#         and the postcondition failed (package absent, half-configured, or
#         a different version than the candidate file). The dpkg/rpm/pacman
#         state may be dirty, so callers must NEVER fall back blindly.
verify_prebuilt_package_installed() {
    # $1 = pkg_type (deb|rpm|arch), $2 = candidate package file. The expected
    # version is derived from the candidate filename itself, so an arbitrary
    # local candidate picked by `find|head -n1` (A7) must prove that exactly
    # that file's version is recorded installed — a manager command's exit
    # status alone is never install proof (#60).
    local pkg_type="$1" pkg_file="$2"
    local base="${pkg_file##*/}" core=""
    case "$pkg_type" in
        deb)
            core="${base#libfprint-crfpmoc_}"
            core="${core%_amd64.deb}"
            [ -n "$core" ] || return 1
            local status=""
            if ! status="$(dpkg-query -W -f='${Status}' libfprint-crfpmoc 2> /dev/null)"; then
                log_error "Prebuilt postcondition failed: dpkg-query cannot find libfprint-crfpmoc (candidate $base)"
                return 1
            fi
            if [ "$status" != "install ok installed" ]; then
                log_error "Prebuilt postcondition failed: libfprint-crfpmoc dpkg status is '$status', expected 'install ok installed' (candidate $base)"
                return 1
            fi
            local version=""
            if ! version="$(dpkg-query -W -f='${Version}' libfprint-crfpmoc 2> /dev/null)"; then
                log_error "Prebuilt postcondition failed: dpkg-query cannot read libfprint-crfpmoc version (candidate $base)"
                return 1
            fi
            if [ "$version" != "$core" ]; then
                log_error "Prebuilt postcondition failed: installed libfprint-crfpmoc version '$version' != candidate version '$core' (candidate $base)"
                return 1
            fi
            ;;
        rpm)
            core="${base#libfprint-crfpmoc-}"
            core="${core%.x86_64.rpm}"
            [ -n "$core" ] || return 1
            local queried=""
            if ! queried="$(rpm -q libfprint-crfpmoc 2> /dev/null)"; then
                log_error "Prebuilt postcondition failed: rpm -q cannot find libfprint-crfpmoc (candidate $base)"
                return 1
            fi
            case "$queried" in
                "libfprint-crfpmoc-${core}".* | "libfprint-crfpmoc-${core}") ;;
                *)
                    log_error "Prebuilt postcondition failed: rpm -q reports '$queried', expected libfprint-crfpmoc-$core (candidate $base)"
                    return 1
                    ;;
            esac
            ;;
        arch)
            core="${base#libfprint-crfpmoc-}"
            core="${core%%-x86_64*}"
            [ -n "$core" ] || return 1
            local queried="" queried_version=""
            if ! queried="$(pacman -Q libfprint-crfpmoc 2> /dev/null)"; then
                log_error "Prebuilt postcondition failed: pacman -Q cannot find libfprint-crfpmoc (candidate $base)"
                return 1
            fi
            queried_version="${queried#libfprint-crfpmoc }"
            if [ "$queried_version" != "$core" ]; then
                log_error "Prebuilt postcondition failed: pacman -Q reports '$queried', expected 'libfprint-crfpmoc $core' (candidate $base)"
                return 1
            fi
            ;;
        *)
            log_error "Prebuilt postcondition failed: unknown package type '$pkg_type'"
            return 1
            ;;
    esac
    return 0
}

cleanup_failed_prebuilt_package() {
    # Best-effort removal of libfprint-crfpmoc after an rc-2 postcondition
    # failure (#60). Returns 0 only when the package manager confirms the
    # package is no longer installed; called from a tested context, so every
    # rc is captured explicitly rather than relying on errexit.
    local remove_rc=0
    case "$DISTRO_FAMILY" in
        debian)
            sudo env DEBIAN_FRONTEND=noninteractive apt-get remove -y libfprint-crfpmoc || remove_rc=$?
            local status=""
            status="$(dpkg-query -W -f='${Status}' libfprint-crfpmoc 2> /dev/null)" || status=""
            if [ "$status" = "install ok installed" ]; then
                log_error "Cleanup failed: libfprint-crfpmoc is still installed after apt-get remove"
                return 1
            fi
            ;;
        fedora)
            sudo dnf remove -y libfprint-crfpmoc || remove_rc=$?
            if rpm -q libfprint-crfpmoc > /dev/null 2>&1; then
                log_error "Cleanup failed: libfprint-crfpmoc is still installed after dnf remove"
                return 1
            fi
            ;;
        suse)
            sudo zypper --non-interactive remove -y libfprint-crfpmoc || remove_rc=$?
            if rpm -q libfprint-crfpmoc > /dev/null 2>&1; then
                log_error "Cleanup failed: libfprint-crfpmoc is still installed after zypper remove"
                return 1
            fi
            ;;
        arch)
            sudo pacman -R --noconfirm libfprint-crfpmoc || remove_rc=$?
            if pacman -Q libfprint-crfpmoc > /dev/null 2>&1; then
                log_error "Cleanup failed: libfprint-crfpmoc is still installed after pacman -R"
                return 1
            fi
            ;;
        *)
            log_warn "Cleanup skipped: unknown distro family '$DISTRO_FAMILY' (no removal command known)"
            return 1
            ;;
    esac
    if [ "$remove_rc" -ne 0 ]; then
        log_warn "Cleanup removal command exited rc=$remove_rc, but the package-manager query confirms libfprint-crfpmoc is no longer installed"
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

    # 3. Install runtime dependencies. Explicit rc check: this function runs
    # in an errexit-suppressed context at the call site, so a bare
    # install_packages call would let execution continue into the package
    # install after a dependency failure (#60). No libfprint-crfpmoc
    # mutation has been attempted yet, so this maps to rc 1 (see contract
    # above verify_prebuilt_package_installed).
    log_info "Installing runtime dependencies for $DISTRO_FAMILY..."
    read -r -a runtime_deps <<< "$(get_fingerprint_runtime_deps)"
    if ! install_packages "${runtime_deps[@]}"; then
        log_error "Runtime dependency installation failed for $DISTRO_FAMILY; refusing to attempt installing $pkg_file"
        return 1
    fi

    # 4. Install native package
    log_info "Installing package ($pkg_type): $pkg_file..."
    if [ "${DRY_RUN:-0}" = "1" ]; then
        log_dryrun "Install prebuilt package ($pkg_type): $pkg_file"
    else
        # Every branch below captures the manager rc explicitly and then
        # requires the postcondition (see verify_prebuilt_package_installed)
        # before claiming success: a zero manager rc is not proof (apt-get
        # install -f can "succeed" by REMOVING a package dpkg -i rejected),
        # and a non-zero manager rc does not prove absence either. Success
        # is exactly "postcondition passed"; postcondition failure after an
        # attempted mutation is rc 2 (partial mutation, never a clean
        # fallback — see contract above).
        case "$pkg_type" in
            deb)
                local dpkg_rc=0 apt_rc=0
                sudo dpkg -i "$pkg_file" || dpkg_rc=$?
                if [ "$dpkg_rc" -ne 0 ]; then
                    log_info "dpkg -i failed (rc=$dpkg_rc); attempting dependency repair with apt-get install -f (repair success alone is NOT install proof — the postcondition below decides)..."
                    sudo env DEBIAN_FRONTEND=noninteractive apt-get install -f -y || apt_rc=$?
                    if [ "$apt_rc" -ne 0 ]; then
                        log_warn "apt-get install -f repair also failed (rc=$apt_rc)"
                    fi
                fi
                if verify_prebuilt_package_installed "$pkg_type" "$pkg_file"; then
                    # Real packages[] ownership (#55). A recording failure is
                    # warn-only: the postcondition already proved the install,
                    # so PAM must not be denied over a manifest write; the
                    # uninstaller will then leave the package in place.
                    if ! manifest_add_package "libfprint-crfpmoc" "fingerprint"; then
                        log_warn "Prebuilt package installed and verified, but recording its package ownership in the manifest failed; uninstall will leave this package in place."
                    fi
                else
                    log_error "Failed to install deb package $pkg_file: libfprint-crfpmoc is not recorded installed at the candidate version (package state may be mutated/partial)"
                    return 2
                fi
                ;;
            rpm)
                local rpm_rc=0
                if [ "$DISTRO_FAMILY" = "fedora" ]; then
                    sudo dnf install -y "$pkg_file" || rpm_rc=$?
                else
                    sudo zypper --non-interactive install --allow-unsigned-rpm "$pkg_file" || rpm_rc=$?
                fi
                if [ "$rpm_rc" -ne 0 ]; then
                    log_warn "rpm manager install exited rc=$rpm_rc; checking the recorded package state before deciding"
                fi
                if verify_prebuilt_package_installed "$pkg_type" "$pkg_file"; then
                    # Real packages[] ownership (#55). A recording failure is
                    # warn-only: the postcondition already proved the install,
                    # so PAM must not be denied over a manifest write; the
                    # uninstaller will then leave the package in place.
                    if ! manifest_add_package "libfprint-crfpmoc" "fingerprint"; then
                        log_warn "Prebuilt package installed and verified, but recording its package ownership in the manifest failed; uninstall will leave this package in place."
                    fi
                else
                    log_error "Failed to install rpm package $pkg_file: libfprint-crfpmoc is not recorded installed at the candidate version (package state may be mutated/partial)"
                    return 2
                fi
                ;;
            arch)
                local arch_rc=0
                sudo pacman -U --noconfirm --overwrite='*' "$pkg_file" || arch_rc=$?
                if [ "$arch_rc" -ne 0 ]; then
                    log_warn "pacman -U exited rc=$arch_rc; checking the recorded package state before deciding"
                fi
                if verify_prebuilt_package_installed "$pkg_type" "$pkg_file"; then
                    # Real packages[] ownership (#55). A recording failure is
                    # warn-only: the postcondition already proved the install,
                    # so PAM must not be denied over a manifest write; the
                    # uninstaller will then leave the package in place.
                    if ! manifest_add_package "libfprint-crfpmoc" "fingerprint"; then
                        log_warn "Prebuilt package installed and verified, but recording its package ownership in the manifest failed; uninstall will leave this package in place."
                    fi
                else
                    log_error "Failed to install arch package $pkg_file: libfprint-crfpmoc is not recorded installed at the candidate version (package state may be mutated/partial)"
                    return 2
                fi
                ;;
        esac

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

        # Back up every file that ninja install will write (libraries with
        # soname symlinks, pkgconfig, GIR/typelib, headers, metainfo, udev
        # rules) from meson's install plan, so uninstall can restore or
        # remove all of them — not just libfprint-2.so*. The plan must
        # validate before ANY privileged mutation below, including the
        # /usr/local conflict handling (#56).
        if ! backup_meson_install_plan "$crfpmoc_dir/build" "fingerprint"; then
            log_error "Meson install-plan backup failed; refusing to run privileged 'ninja install' without rollback coverage"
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

        sudo ninja -C build install
        sudo ldconfig

        # Clean up temporary build tree if generated
        if [ "$is_temp_dir" = "1" ] && [ -d "$crfpmoc_dir" ]; then
            rm -rf "$crfpmoc_dir"
        fi
    fi
}

_install_fp_body() {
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
    # clean, mutation-free case that may fall back to source; rc 2 means
    # the package-manager state may be mutated and must never fall back
    # blindly (#60).
    local installed_ok=0
    local prebuilt_rc=0
    if [ "$INSTALL_MODE" = "prebuilt" ]; then
        try_install_prebuilt_package || prebuilt_rc=$?
        if [ "$prebuilt_rc" -eq 0 ]; then
            installed_ok=1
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
            # Partial mutation: attempt verified cleanup, then fail with
            # instructions instead of silently starting a source build on
            # top of dirty package-manager state. The user can re-run with
            # --source explicitly once the state is known-clean.
            if cleanup_failed_prebuilt_package; then
                log_error "Prebuilt install left libfprint-crfpmoc partially mutated (rc=2); the package has been removed and its absence verified. Refusing to fall back to a source build automatically — re-run with --source explicitly if you want Plan A."
            else
                log_error "Prebuilt install left libfprint-crfpmoc partially mutated (rc=2) and cleanup could not verify a clean package state. Inspect the libfprint-crfpmoc package state manually before retrying (or remove it with your package manager)."
            fi
            return 1
        elif [ "$prebuilt_rc" -eq 1 ]; then
            log_info "No prebuilt package available or download failed; falling back to source compilation (Plan A)..."
            install_fp_from_source
            installed_ok=1
        else
            # Fail closed: rc outside the documented 0/1/2 contract means
            # the package-manager state is unknown — never fall back to a
            # source build on top of it, and never configure PAM.
            log_error "Prebuilt package installation returned unexpected rc=$prebuilt_rc (expected 0, 1 or 2); refusing to fall back to a source build or configure PAM on unknown package state"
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
