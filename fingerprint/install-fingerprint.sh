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

    # 3. Install runtime dependencies
    log_info "Installing runtime dependencies for $DISTRO_FAMILY..."
    read -r -a runtime_deps <<< "$(get_fingerprint_runtime_deps)"
    install_packages "${runtime_deps[@]}"

    # 4. Install native package
    log_info "Installing package ($pkg_type): $pkg_file..."
    if [ "${DRY_RUN:-0}" = "1" ]; then
        log_dryrun "Install prebuilt package ($pkg_type): $pkg_file"
    else
        case "$pkg_type" in
            deb)
                local deb_ok=0
                if sudo dpkg -i "$pkg_file"; then
                    deb_ok=1
                else
                    log_info "Resolving deb dependencies with apt-get..."
                    if sudo env DEBIAN_FRONTEND=noninteractive apt-get install -f -y; then
                        deb_ok=1
                    fi
                fi
                if [ "$deb_ok" = "1" ]; then
                    manifest_add_entry "package:libfprint-crfpmoc" "fingerprint" "0"
                else
                    log_error "Failed to install deb package: $pkg_file"
                    return 1
                fi
                ;;
            rpm)
                local rpm_ok=0
                if [ "$DISTRO_FAMILY" = "fedora" ]; then
                    if sudo dnf install -y "$pkg_file"; then rpm_ok=1; fi
                else
                    if sudo zypper --non-interactive install --allow-unsigned-rpm "$pkg_file"; then rpm_ok=1; fi
                fi
                if [ "$rpm_ok" = "1" ]; then
                    manifest_add_entry "package:libfprint-crfpmoc" "fingerprint" "0"
                else
                    log_error "Failed to install rpm package: $pkg_file"
                    return 1
                fi
                ;;
            arch)
                local arch_ok=0
                if sudo pacman -U --noconfirm --overwrite='*' "$pkg_file"; then arch_ok=1; fi
                if [ "$arch_ok" = "1" ]; then
                    manifest_add_entry "package:libfprint-crfpmoc" "fingerprint" "0"
                else
                    log_error "Failed to install arch package: $pkg_file"
                    return 1
                fi
                ;;
        esac

        if [ -n "${tmp_download_dir:-}" ] && [ -d "$tmp_download_dir" ]; then
            rm -rf "$tmp_download_dir"
        fi
    fi

    return 0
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
        cp -f "$SCRIPT_DIR"/driver/crfpmoc* "$crfpmoc_dir/libfprint/drivers/crfpmoc/" 2> /dev/null || true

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

        # Clean any stale /usr/local artifacts
        sudo rm -f /usr/local/lib/*/libfprint-2.so* \
            /usr/local/lib/libfprint-2.so* \
            /usr/local/lib/*/pkgconfig/libfprint-2.pc \
            /usr/local/lib/*/girepository-1.0/FPrint-2.0.typelib \
            /usr/local/share/gir-1.0/FPrint-2.0.gir || true
        sudo rm -rf /usr/local/include/libfprint-2 || true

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

    # Select installation path (Hybrid A+C)
    local installed_ok=0
    if [ "$INSTALL_MODE" = "prebuilt" ]; then
        if try_install_prebuilt_package; then
            installed_ok=1
        else
            log_error "Prebuilt package installation requested, but no matching package could be installed."
            return 1
        fi
    elif [ "$INSTALL_MODE" = "source" ]; then
        install_fp_from_source
        installed_ok=1
    else
        # "auto" (Hybrid): try prebuilt package first, fallback to source
        if try_install_prebuilt_package; then
            log_success "Prebuilt package installed successfully! (Plan C)"
            installed_ok=1
        else
            log_info "No prebuilt package available or download failed; falling back to source compilation (Plan A)..."
            install_fp_from_source
            installed_ok=1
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
