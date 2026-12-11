#!/usr/bin/env bash
# SPDX-License-Identifier: MIT
# SPDX-FileCopyrightText: 2026 Samson <https://github.com/samson1357924>
# tests/fingerprint-install-test.sh - Sandboxed tests for the fingerprint
# installer's source-install /usr/local conflict handling (#56) and prebuilt
# package postconditions + rc mapping (#60, A4, A7).
#
# Run as root:  sudo bash tests/fingerprint-install-test.sh
# Root is required because lib/backup.sh's manifest lock demands
# root-controlled ancestors (same constraint as tests/rollback-test.sh);
# every privileged tool (sudo passthrough, dpkg/apt/dnf/rpm/pacman/meson/
# ninja/cp) is stubbed on PATH and every host path the exercised code can
# touch is redirected into a mktemp sandbox (the installer copy has its
# /usr/local prefix rewritten to $SANDBOX/usrlocal, mirroring
# prepare_caller_sandbox_script in tests/rollback-test.sh).
set -e

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "$SCRIPT_DIR/.." && pwd)"

if [ "$(id -u)" != "0" ]; then
    echo "FAIL: tests/fingerprint-install-test.sh must run as root (sudo bash tests/fingerprint-install-test.sh);" >&2
    echo "lib/backup.sh manifest locking requires root-owned ancestors." >&2
    exit 1
fi

PASS=0
FAIL=0

fail() {
    echo "FAIL: $1"
    FAIL=$((FAIL + 1))
}

ok() {
    PASS=$((PASS + 1))
}

assert_eq() {
    # $1=expected $2=actual $3=message
    if [ "$1" = "$2" ]; then
        ok
    else
        fail "$3 (expected: '$1', got: '$2')"
    fi
}

assert_contains() {
    # $1=needle $2=haystack $3=message
    if printf '%s' "$2" | grep -qF -- "$1"; then
        ok
    else
        fail "$3 (missing: '$1')"
    fi
}

assert_not_contains() {
    # $1=needle $2=haystack $3=message
    if printf '%s' "$2" | grep -qF -- "$1"; then
        fail "$3 (unexpected: '$1')"
    else
        ok
    fi
}

assert_absent() {
    # $1=path $2=message
    if [ -e "$1" ] || [ -L "$1" ]; then
        fail "$2 (still present: $1)"
    else
        ok
    fi
}

assert_present() {
    # $1=path $2=message
    if [ -e "$1" ] || [ -L "$1" ]; then
        ok
    else
        fail "$2 (missing: $1)"
    fi
}

SANDBOX_ROOT="$(mktemp -d /tmp/c640-fp-install-test-XXXXXX)"
trap 'rm -rf "$SANDBOX_ROOT"' EXIT
CASE_SANDBOX=""

# ---------------------------------------------------------------------------
# Sandbox/stub plumbing
# ---------------------------------------------------------------------------

prepare_fp_sandbox_script() {
    # $1 = sandbox. Real installer functions with CLI dispatcher stripped,
    # SCRIPT_DIR redirected to the sandbox, /usr/local prefix rewritten to
    # $SANDBOX/usrlocal (same technique as tests/rollback-test.sh).
    local sandbox="$1"
    sed \
        -e "s|^SCRIPT_DIR=.*|SCRIPT_DIR=\"$sandbox/fingerprint\"|" \
        -e "s|^ROOT_DIR=.*|ROOT_DIR=\"$REPO_ROOT\"|" \
        -e "s|/usr/local|$sandbox/usrlocal|g" \
        -e '/^ACTION=/,$d' \
        "$REPO_ROOT/fingerprint/install-fingerprint.sh" > "$sandbox/install-fp-sandbox.sh"
}

write_stubs() {
    # $1 = sandbox. Stubs log to $STUB_CALL_LOG and are env-driven so each
    # case picks its failure mode without rewriting the stub dir.
    # Phase 1 (#60) extensions, all backward-compatible with existing seeds:
    #   dpkg-query: one-call Status/Version/Architecture TSV form, hold
    #     status, forced rc/stderr (STUB_DPKG_QUERY_RC/_ERR), and post-manager
    #     query-error marker (see below); missing status file now exits 1
    #     with the real "no packages found matching" stderr.
    #   rpm -q --queryformat: emits name/epoch/version/release/arch TSV from
    #     rpm.q; a legacy plain "name-ver-rel.arch" seed is parsed into
    #     fields, a TSV seed is passed through. Absent exits 1 with the
    #     "is not installed" stderr. Forced via STUB_RPM_Q_RC/_ERR.
    #   pacman -Q: absent exits 1 with "was not found" stderr; forced via
    #     STUB_PACMAN_Q_RC/_ERR. Remove effects via *_REMOVE_EFFECT.
    #   apt-get: update rc (STUB_APT_UPDATE_RC), regular install rc
    #     (STUB_APT_INSTALL_RC), remove effects removed|unchanged|half|
    #     config-files (STUB_APT_REMOVE_EFFECT).
    #   Query-error-after-manager/remove: manager stubs touch
    #     $STUB_SANDBOX/query-error.marker when STUB_QUERY_ERROR_AFTER_MANAGER
    #     / _AFTER_REMOVE is 1; query stubs then fail with a non-absent
    #     error (STUB_DPKG_QUERY_RC_POST/_ERR_POST, STUB_RPM_Q_RC_POST/_ERR_POST,
    #     STUB_PACMAN_Q_RC_POST/_ERR_POST), simulating a database error
    #     that appears only after the install/remove attempt.
    local sandbox="$1" stub="$1/stub"
    mkdir -p "$stub"

    cat > "$stub/sudo" << 'EOF'
#!/usr/bin/env bash
printf 'sudo %s\n' "$*" >> "${STUB_CALL_LOG:?STUB_CALL_LOG unset}"
for _a in "$@"; do
    case "$_a" in
        /usr/local/*|/etc/udev/*|/etc/pam.d/*|/var/lib/fprint/*|/var/lib/cros-enablement/*|/var/backups/cros-enablement/*|/usr/lib/systemd/system-sleep/*)
            printf 'STUB ESCAPE: sudo asked to touch host path: %s\n' "$_a" >&2
            exit 99
            ;;
    esac
done
if [ "${1:-}" = "rm" ] && [ "${STUB_RM_FAIL:-0}" = "1" ]; then
    case "$*" in *usrlocal*) exit 1 ;; esac
fi
exec "$@"
EOF

    cat > "$stub/cp" << 'EOF'
#!/usr/bin/env bash
printf 'cp %s\n' "$*" >> "${STUB_CALL_LOG:?STUB_CALL_LOG unset}"
if [ "${STUB_CP_SYNC_FAIL:-0}" = "1" ]; then
    case "$*" in *drivers/crfpmoc/*) exit 1 ;; esac
fi
if [ "${STUB_CP_BACKUP_FAIL:-0}" = "1" ]; then
    case "$*" in "-a "*usrlocal*) exit 1 ;; esac
fi
exec /usr/bin/cp "$@"
EOF

    cat > "$stub/meson" << 'EOF'
#!/usr/bin/env bash
printf 'meson %s\n' "$*" >> "${STUB_CALL_LOG:?STUB_CALL_LOG unset}"
exit "${STUB_MESON_RC:-0}"
EOF

    cat > "$stub/ninja" << 'EOF'
#!/usr/bin/env bash
printf 'ninja %s\n' "$*" >> "${STUB_CALL_LOG:?STUB_CALL_LOG unset}"
case " $* " in
    *" install "*)
        : > "${STUB_NINJA_INSTALL_MARKER:?STUB_NINJA_INSTALL_MARKER unset}"
        exit "${STUB_NINJA_INSTALL_RC:-0}"
        ;;
esac
exit 0
EOF

    cat > "$stub/ldconfig" << 'EOF'
#!/usr/bin/env bash
printf 'ldconfig %s\n' "$*" >> "${STUB_CALL_LOG:?STUB_CALL_LOG unset}"
exit 0
EOF

    cat > "$stub/systemctl" << 'EOF'
#!/usr/bin/env bash
printf 'systemctl %s\n' "$*" >> "${STUB_CALL_LOG:?STUB_CALL_LOG unset}"
exit 0
EOF

    cat > "$stub/dpkg" << 'EOF'
#!/usr/bin/env bash
printf 'dpkg %s\n' "$*" >> "${STUB_CALL_LOG:?STUB_CALL_LOG unset}"
case "${1:-}" in
    -i)
        case "${STUB_DPKG_EFFECT:-installed}" in
            installed | half | hold)
                case "${STUB_DPKG_EFFECT:-installed}" in
                    half) printf 'install ok half-configured' > "${STUB_PKG_STATUS_FILE:?}" ;;
                    hold) printf 'hold ok installed' > "${STUB_PKG_STATUS_FILE:?}" ;;
                    *) printf 'install ok installed' > "${STUB_PKG_STATUS_FILE:?}" ;;
                esac
                printf '%s' "${STUB_PKG_VERSION:-1.94.10-2}" > "${STUB_PKG_VERSION_FILE:?}"
                if [ -n "${STUB_PKG_ARCH_FILE:-}" ]; then
                    printf '%s' "${STUB_PKG_ARCH:-amd64}" > "$STUB_PKG_ARCH_FILE"
                fi
                ;;
            unchanged) : ;;
        esac
        if [ "${STUB_QUERY_ERROR_AFTER_MANAGER:-0}" = "1" ] && [ -n "${STUB_SANDBOX:-}" ]; then
            : > "$STUB_SANDBOX/query-error.marker"
        fi
        exit "${STUB_DPKG_RC:-0}"
        ;;
    *)
        exit "${STUB_DPKG_RC:-0}"
        ;;
esac
EOF

    cat > "$stub/dpkg-query" << 'EOF'
#!/usr/bin/env bash
printf 'dpkg-query %s\n' "$*" >> "${STUB_CALL_LOG:?STUB_CALL_LOG unset}"
if [ -n "${STUB_DPKG_QUERY_RC:-}" ]; then
    if [ -n "${STUB_DPKG_QUERY_ERR:-}" ]; then
        printf '%s\n' "$STUB_DPKG_QUERY_ERR" >&2
    fi
    exit "$STUB_DPKG_QUERY_RC"
fi
if [ -n "${STUB_SANDBOX:-}" ] && [ -f "$STUB_SANDBOX/query-error.marker" ]; then
    printf '%s\n' "${STUB_DPKG_QUERY_ERR_POST:-dpkg-query: error: unable to open the dpkg database (stub)}" >&2
    exit "${STUB_DPKG_QUERY_RC_POST:-2}"
fi
if [ ! -f "${STUB_PKG_STATUS_FILE:?}" ]; then
    printf 'dpkg-query: no packages found matching libfprint-crfpmoc\n' >&2
    exit 1
fi
case "$*" in
    *'${Status}'*'${Version}'*'${Architecture}'*)
        _ver=""
        if [ -f "${STUB_PKG_VERSION_FILE:?}" ]; then
            _ver="$(cat "$STUB_PKG_VERSION_FILE")"
        fi
        _arch="amd64"
        if [ -n "${STUB_PKG_ARCH_FILE:-}" ] && [ -f "$STUB_PKG_ARCH_FILE" ]; then
            _arch="$(cat "$STUB_PKG_ARCH_FILE")"
        fi
        printf '%s\t%s\t%s\n' "$(cat "$STUB_PKG_STATUS_FILE")" "$_ver" "$_arch"
        ;;
    *Status*) cat "$STUB_PKG_STATUS_FILE" ;;
    *Version*) cat "${STUB_PKG_VERSION_FILE:?}" ;;
    *Architecture*)
        if [ -n "${STUB_PKG_ARCH_FILE:-}" ] && [ -f "$STUB_PKG_ARCH_FILE" ]; then
            cat "$STUB_PKG_ARCH_FILE"
        else
            printf 'amd64'
        fi
        ;;
    *) printf 'libfprint-crfpmoc\t%s\n' "$(cat "${STUB_PKG_VERSION_FILE:?}")" ;;
esac
exit 0
EOF

    cat > "$stub/apt-get" << 'EOF'
#!/usr/bin/env bash
printf 'apt-get %s\n' "$*" >> "${STUB_CALL_LOG:?STUB_CALL_LOG unset}"
case "$*" in
    *"install -f"*)
        case "${STUB_APT_EFFECT:-unchanged}" in
            removed)
                rm -f "${STUB_PKG_STATUS_FILE:?}" "${STUB_PKG_VERSION_FILE:?}"
                if [ -n "${STUB_PKG_ARCH_FILE:-}" ]; then rm -f "$STUB_PKG_ARCH_FILE"; fi
                ;;
            installed)
                printf 'install ok installed' > "${STUB_PKG_STATUS_FILE:?}"
                printf '%s' "${STUB_PKG_VERSION:-1.94.10-2}" > "${STUB_PKG_VERSION_FILE:?}"
                if [ -n "${STUB_PKG_ARCH_FILE:-}" ]; then
                    printf '%s' "${STUB_PKG_ARCH:-amd64}" > "$STUB_PKG_ARCH_FILE"
                fi
                ;;
            unchanged) : ;;
        esac
        if [ "${STUB_QUERY_ERROR_AFTER_MANAGER:-0}" = "1" ] && [ -n "${STUB_SANDBOX:-}" ]; then
            : > "$STUB_SANDBOX/query-error.marker"
        fi
        exit "${STUB_APT_RC:-0}"
        ;;
    *update*)
        exit "${STUB_APT_UPDATE_RC:-0}"
        ;;
    *remove*)
        case "${STUB_APT_REMOVE_EFFECT:-removed}" in
            removed)
                rm -f "${STUB_PKG_STATUS_FILE:?}" "${STUB_PKG_VERSION_FILE:?}"
                if [ -n "${STUB_PKG_ARCH_FILE:-}" ]; then rm -f "$STUB_PKG_ARCH_FILE"; fi
                ;;
            half)
                printf 'install ok half-configured' > "${STUB_PKG_STATUS_FILE:?}"
                if [ ! -f "${STUB_PKG_VERSION_FILE:?}" ]; then
                    printf '%s' "${STUB_PKG_VERSION:-1.94.10-2}" > "$STUB_PKG_VERSION_FILE"
                fi
                ;;
            config-files)
                printf 'deinstall ok config-files' > "${STUB_PKG_STATUS_FILE:?}"
                if [ ! -f "${STUB_PKG_VERSION_FILE:?}" ]; then
                    printf '%s' "${STUB_PKG_VERSION:-1.94.10-2}" > "$STUB_PKG_VERSION_FILE"
                fi
                ;;
            unchanged) : ;;
        esac
        if [ "${STUB_QUERY_ERROR_AFTER_REMOVE:-0}" = "1" ] && [ -n "${STUB_SANDBOX:-}" ]; then
            : > "$STUB_SANDBOX/query-error.marker"
        fi
        exit "${STUB_APT_REMOVE_RC:-0}"
        ;;
    *install*)
        exit "${STUB_APT_INSTALL_RC:-0}"
        ;;
    *)
        exit 0
        ;;
esac
EOF

    cat > "$stub/dnf" << 'EOF'
#!/usr/bin/env bash
printf 'dnf %s\n' "$*" >> "${STUB_CALL_LOG:?STUB_CALL_LOG unset}"
case "$*" in
    *install*)
        if [ "${STUB_DNF_EFFECT:-installed}" = "installed" ]; then
            printf '%s' "${STUB_RPM_Q:-libfprint-crfpmoc-1.94.10-2.fc42.x86_64}" > "${STUB_RPM_Q_FILE:?}"
        fi
        if [ "${STUB_QUERY_ERROR_AFTER_MANAGER:-0}" = "1" ] && [ -n "${STUB_SANDBOX:-}" ]; then
            : > "$STUB_SANDBOX/query-error.marker"
        fi
        exit "${STUB_DNF_RC:-0}"
        ;;
    *remove*)
        if [ "${STUB_DNF_REMOVE_EFFECT:-removed}" = "removed" ]; then
            rm -f "${STUB_RPM_Q_FILE:?}"
        fi
        if [ "${STUB_QUERY_ERROR_AFTER_REMOVE:-0}" = "1" ] && [ -n "${STUB_SANDBOX:-}" ]; then
            : > "$STUB_SANDBOX/query-error.marker"
        fi
        exit "${STUB_DNF_REMOVE_RC:-0}"
        ;;
    *)
        exit 0
        ;;
esac
EOF

    cat > "$stub/zypper" << 'EOF'
#!/usr/bin/env bash
printf 'zypper %s\n' "$*" >> "${STUB_CALL_LOG:?STUB_CALL_LOG unset}"
case "$*" in
    *install*)
        if [ "${STUB_DNF_EFFECT:-installed}" = "installed" ]; then
            printf '%s' "${STUB_RPM_Q:-libfprint-crfpmoc-1.94.10-2.x86_64}" > "${STUB_RPM_Q_FILE:?}"
        fi
        if [ "${STUB_QUERY_ERROR_AFTER_MANAGER:-0}" = "1" ] && [ -n "${STUB_SANDBOX:-}" ]; then
            : > "$STUB_SANDBOX/query-error.marker"
        fi
        exit "${STUB_DNF_RC:-0}"
        ;;
    *remove*)
        if [ "${STUB_DNF_REMOVE_EFFECT:-removed}" = "removed" ]; then
            rm -f "${STUB_RPM_Q_FILE:?}"
        fi
        if [ "${STUB_QUERY_ERROR_AFTER_REMOVE:-0}" = "1" ] && [ -n "${STUB_SANDBOX:-}" ]; then
            : > "$STUB_SANDBOX/query-error.marker"
        fi
        exit "${STUB_DNF_REMOVE_RC:-0}"
        ;;
    *)
        exit 0
        ;;
esac
EOF

    cat > "$stub/rpm" << 'EOF'
#!/usr/bin/env bash
printf 'rpm %s\n' "$*" >> "${STUB_CALL_LOG:?STUB_CALL_LOG unset}"
case "${1:-}" in
    -q)
        if [ -n "${STUB_RPM_Q_RC:-}" ]; then
            if [ -n "${STUB_RPM_Q_ERR:-}" ]; then
                printf '%s\n' "$STUB_RPM_Q_ERR" >&2
            fi
            exit "$STUB_RPM_Q_RC"
        fi
        if [ -n "${STUB_SANDBOX:-}" ] && [ -f "$STUB_SANDBOX/query-error.marker" ]; then
            printf '%s\n' "${STUB_RPM_Q_ERR_POST:-error: rpmdb open failed (stub)}" >&2
            exit "${STUB_RPM_Q_RC_POST:-1}"
        fi
        if [ -f "${STUB_RPM_Q_FILE:?}" ]; then
            case "$*" in
                *--queryformat*)
                    _content="$(cat "$STUB_RPM_Q_FILE")"
                    case "$_content" in
                        *$'\t'*)
                            printf '%s\n' "$_content"
                            ;;
                        *)
                            _rest="${_content#libfprint-crfpmoc-}"
                            _arch="${_rest##*.}"
                            _verrel="${_rest%.*}"
                            _ver="${_verrel%%-*}"
                            _rel="${_verrel#*-}"
                            if [ "$_rel" = "$_verrel" ]; then _rel=""; fi
                            printf 'libfprint-crfpmoc\t(none)\t%s\t%s\t%s\n' "$_ver" "$_rel" "$_arch"
                            ;;
                    esac
                    ;;
                *)
                    cat "$STUB_RPM_Q_FILE"
                    ;;
            esac
            exit 0
        fi
        printf 'package libfprint-crfpmoc is not installed\n' >&2
        exit 1
        ;;
    *)
        exit 1
        ;;
esac
EOF

    cat > "$stub/pacman" << 'EOF'
#!/usr/bin/env bash
printf 'pacman %s\n' "$*" >> "${STUB_CALL_LOG:?STUB_CALL_LOG unset}"
case "$*" in
    *-U*)
        if [ "${STUB_PACMAN_EFFECT:-installed}" = "installed" ]; then
            printf 'libfprint-crfpmoc %s' "${STUB_PACMAN_VERSION:-1.94.10-2}" > "${STUB_PACMAN_Q_FILE:?}"
        fi
        if [ "${STUB_QUERY_ERROR_AFTER_MANAGER:-0}" = "1" ] && [ -n "${STUB_SANDBOX:-}" ]; then
            : > "$STUB_SANDBOX/query-error.marker"
        fi
        exit "${STUB_PACMAN_RC:-0}"
        ;;
    *-R*)
        if [ "${STUB_PACMAN_REMOVE_EFFECT:-removed}" = "removed" ]; then
            rm -f "${STUB_PACMAN_Q_FILE:?}"
        fi
        if [ "${STUB_QUERY_ERROR_AFTER_REMOVE:-0}" = "1" ] && [ -n "${STUB_SANDBOX:-}" ]; then
            : > "$STUB_SANDBOX/query-error.marker"
        fi
        exit "${STUB_PACMAN_REMOVE_RC:-0}"
        ;;
    *-Q*)
        if [ -n "${STUB_PACMAN_Q_RC:-}" ]; then
            if [ -n "${STUB_PACMAN_Q_ERR:-}" ]; then
                printf '%s\n' "$STUB_PACMAN_Q_ERR" >&2
            fi
            exit "$STUB_PACMAN_Q_RC"
        fi
        if [ -n "${STUB_SANDBOX:-}" ] && [ -f "$STUB_SANDBOX/query-error.marker" ]; then
            printf '%s\n' "${STUB_PACMAN_Q_ERR_POST:-error: could not open local database (stub)}" >&2
            exit "${STUB_PACMAN_Q_RC_POST:-1}"
        fi
        if [ -f "${STUB_PACMAN_Q_FILE:?}" ]; then
            cat "$STUB_PACMAN_Q_FILE"
            printf '\n'
            exit 0
        fi
        printf "error: package 'libfprint-crfpmoc' was not found\n" >&2
        exit 1
        ;;
    *-S*)
        exit "${STUB_PACMAN_INSTALL_RC:-0}"
        ;;
    *)
        exit 1
        ;;
esac
EOF

    chmod +x "$stub/"*
}

setup_case_sandbox() {
    # $1 = case name; sets CASE_SANDBOX.
    CASE_SANDBOX="$SANDBOX_ROOT/$1"
    rm -rf "$CASE_SANDBOX"
    mkdir -p "$CASE_SANDBOX/backups" "$CASE_SANDBOX/manifest" "$CASE_SANDBOX/stub" \
        "$CASE_SANDBOX/fingerprint/driver" "$CASE_SANDBOX/usr/lib"
    : > "$CASE_SANDBOX/manifest/.install-manifest.lock"
    chmod 0600 "$CASE_SANDBOX/manifest/.install-manifest.lock"
    : > "$CASE_SANDBOX/calls.log"
    : > "$CASE_SANDBOX/log.txt"
    : > "$CASE_SANDBOX/body.log"
    write_stubs "$CASE_SANDBOX"
    prepare_fp_sandbox_script "$CASE_SANDBOX"
}

write_runner_header() {
    # $1 = sandbox; $2 = override (default) | real. Writes run.sh up to (and
    # including) function overrides. "real" omits the install_packages
    # override so the snippet exercises the real lib/distro.sh helper
    # against the apt-get stub (R72-06 coverage).
    local sandbox="$1" mode="${2:-override}"
    cat > "$sandbox/run.sh" << 'EOF'
#!/usr/bin/env bash
REPO_ROOT="$1"
SANDBOX="$2"
export CROS_ENABLEMENT_BACKUP_DIR="$SANDBOX/backups"
export CROS_ENABLEMENT_MANIFEST_DIR="$SANDBOX/manifest"
export CROS_ENABLEMENT_ALLOWED_PREFIXES="$SANDBOX/ /etc/ /usr/ /lib/ /lib64/ /opt/ /var/lib/fprint/"
export LOG_FILE="$SANDBOX/log.txt"
export PATH="$SANDBOX/stub:/usr/bin:/bin"
export STUB_CALL_LOG="$SANDBOX/calls.log"
export STUB_SANDBOX="$SANDBOX"
export STUB_NINJA_INSTALL_MARKER="$SANDBOX/ninja-install.called"
export STUB_PKG_STATUS_FILE="$SANDBOX/pkg.status"
export STUB_PKG_VERSION_FILE="$SANDBOX/pkg.version"
export STUB_PKG_ARCH_FILE="$SANDBOX/pkg.arch"
export STUB_RPM_Q_FILE="$SANDBOX/rpm.q"
export STUB_PACMAN_Q_FILE="$SANDBOX/pacman.q"
cd "$SANDBOX"
source "$SANDBOX/install-fp-sandbox.sh"
# --clean-local-libfprint is CLI-only: opt-in snippets below assign the
# variable exactly as the installer's CLI parser does, never via inherited
# env (the installer resets it to 0 unconditionally at startup).
EOF
    if [ "$mode" != "real" ]; then
        cat >> "$sandbox/run.sh" << 'EOF'
install_packages() {
    printf 'install_packages %s\n' "$*" >> "$STUB_CALL_LOG"
    return "${STUB_INSTALL_PACKAGES_RC:-0}"
}
EOF
    fi
    cat >> "$sandbox/run.sh" << 'EOF'
get_real_user() { echo testuser; }
EOF
}

run_snippet() {
    # $1 = sandbox; records the snippet exit code in $SANDBOX/run.rc.
    local sandbox="$1" rc=0
    env -u DRY_RUN -u CLEAN_LOCAL_LIBFPRINT bash "$sandbox/run.sh" "$REPO_ROOT" "$sandbox" \
        > "$sandbox/run.stdout" 2>&1 || rc=$?
    printf '%s\n' "$rc" > "$sandbox/run.rc"
}

calls_log() { cat "$1/calls.log" 2> /dev/null || echo ""; }
run_log() { cat "$1/log.txt" 2> /dev/null || echo ""; }

# ---------------------------------------------------------------------------
# Fixtures
# ---------------------------------------------------------------------------

seed_local_conflicts() {
    # $1 = sandbox. Seeds the exact /usr/local path set the old rm block
    # targeted (files, a soname symlink, pkgconfig, typelib, gir, headers
    # directory) and snapshots it to expected-usrlocal/ for byte compares.
    local sandbox="$1" base="$1/usrlocal"
    mkdir -p "$base/lib/x86_64-linux-gnu/pkgconfig" \
        "$base/lib/x86_64-linux-gnu/girepository-1.0" \
        "$base/share/gir-1.0" \
        "$base/include/libfprint-2/sub"
    printf 'MANUAL-SO-2.0.0\n' > "$base/lib/x86_64-linux-gnu/libfprint-2.so.2.0.0"
    ln -s libfprint-2.so.2.0.0 "$base/lib/x86_64-linux-gnu/libfprint-2.so.2"
    printf 'MANUAL-SO-DIRECT\n' > "$base/lib/libfprint-2.so"
    printf 'MANUAL-PC\n' > "$base/lib/x86_64-linux-gnu/pkgconfig/libfprint-2.pc"
    printf 'MANUAL-TYPELIB\n' > "$base/lib/x86_64-linux-gnu/girepository-1.0/FPrint-2.0.typelib"
    printf 'MANUAL-GIR\n' > "$base/share/gir-1.0/FPrint-2.0.gir"
    printf 'MANUAL-HDR\n' > "$base/include/libfprint-2/fprint.h"
    printf 'MANUAL-HDR-SUB\n' > "$base/include/libfprint-2/sub/extra.h"
    rm -rf "$sandbox/expected-usrlocal"
    cp -a "$base" "$sandbox/expected-usrlocal"
}

assert_conflict_tree_intact() {
    # $1 = sandbox, compares the whole seeded tree byte-for-byte.
    local sandbox="$1"
    if diff -r "$sandbox/expected-usrlocal" "$sandbox/usrlocal" > /dev/null 2>&1 \
        && [ "$(readlink "$sandbox/usrlocal/lib/x86_64-linux-gnu/libfprint-2.so.2" 2> /dev/null)" = "libfprint-2.so.2.0.0" ]; then
        ok
    else
        fail "seeded /usr/local artifacts byte-identical (sandbox $sandbox)"
    fi
}

assert_conflict_tree_removed() {
    # $1 = sandbox
    local sandbox="$1" base="$1/usrlocal"
    assert_absent "$base/lib/x86_64-linux-gnu/libfprint-2.so.2.0.0" "conflict .so file removed"
    assert_absent "$base/lib/x86_64-linux-gnu/libfprint-2.so.2" "conflict soname symlink removed"
    assert_absent "$base/lib/libfprint-2.so" "conflict direct .so removed"
    assert_absent "$base/lib/x86_64-linux-gnu/pkgconfig/libfprint-2.pc" "conflict pkgconfig removed"
    assert_absent "$base/lib/x86_64-linux-gnu/girepository-1.0/FPrint-2.0.typelib" "conflict typelib removed"
    assert_absent "$base/share/gir-1.0/FPrint-2.0.gir" "conflict gir removed"
    assert_absent "$base/include/libfprint-2" "conflict headers directory removed"
}

manifest_record_backup_ok() {
    # $1 = sandbox, $2 = target. True iff a was_existing record with an
    # existing bound backup exists for the target.
    python3 - "$1/manifest/install-manifest.json" "$2" << 'PY'
import json, os, sys
mp, target = sys.argv[1:3]
try:
    data = json.load(open(mp))
except Exception:
    sys.exit(1)
for r in data.get("records", []):
    if r.get("target") == target:
        b = r.get("backup", "")
        sys.exit(0 if (r.get("was_existing") is True and b and os.path.lexists(b)) else 1)
sys.exit(1)
PY
}

assert_conflicts_backed_up() {
    # $1 = sandbox
    local sandbox="$1" base="$1/usrlocal"
    local target
    for target in \
        "$base/lib/x86_64-linux-gnu/libfprint-2.so.2.0.0" \
        "$base/lib/x86_64-linux-gnu/libfprint-2.so.2" \
        "$base/lib/libfprint-2.so" \
        "$base/lib/x86_64-linux-gnu/pkgconfig/libfprint-2.pc" \
        "$base/lib/x86_64-linux-gnu/girepository-1.0/FPrint-2.0.typelib" \
        "$base/share/gir-1.0/FPrint-2.0.gir" \
        "$base/include/libfprint-2"; do
        if manifest_record_backup_ok "$sandbox" "$target"; then
            ok
        else
            fail "manifest backup record for conflict $target"
        fi
    done
}

setup_source_fixture() {
    # $1 = sandbox, $2 = valid|invalid (meson install plan shape)
    local sandbox="$1" plan="$2"
    mkdir -p "$sandbox/crfpmoc/libfprint/drivers/crfpmoc" \
        "$sandbox/crfpmoc/build/meson-info" \
        "$sandbox/fingerprint/driver"
    printf "%s\n" "sources = [" \
        "  'drivers/crfpmoc/crfpmoc.c'," \
        "  'drivers/crfpmoc/crfpmoc-ec-transfer.c'," \
        "]" > "$sandbox/crfpmoc/libfprint/meson.build"
    : > "$sandbox/crfpmoc/build/build.ninja"
    if [ "$plan" = "valid" ]; then
        python3 - "$sandbox/crfpmoc/build/meson-info/intro-installed.json" "$sandbox" << 'PY'
import json, sys
plan_path, sandbox = sys.argv[1:3]
plan = {
    "libfprint.so": sandbox + "/usr/lib/libfprint-2.so.2",
    "fprint.h": sandbox + "/usr/include/libfprint-2/fprint.h",
}
json.dump(plan, open(plan_path, "w"))
PY
    else
        printf 'this is not a valid install plan\n' > "$sandbox/crfpmoc/build/meson-info/intro-installed.json"
    fi
    printf 'driver-c\n' > "$sandbox/fingerprint/driver/crfpmoc.c"
    printf 'driver-proto\n' > "$sandbox/fingerprint/driver/crfpmoc-proto.c"
    printf 'driver-transfer\n' > "$sandbox/fingerprint/driver/crfpmoc-ec-transfer.c"
}

setup_prebuilt_fixture() {
    # $1 = sandbox, $2 = deb|rpm|arch
    local sandbox="$1" type="$2"
    mkdir -p "$sandbox/fingerprint/packages"
    case "$type" in
        deb) printf 'fake deb\n' > "$sandbox/fingerprint/packages/libfprint-crfpmoc_1.94.10-2_amd64.deb" ;;
        rpm) printf 'fake rpm\n' > "$sandbox/fingerprint/packages/libfprint-crfpmoc-1.94.10-2.fc42.x86_64.rpm" ;;
        arch) printf 'fake arch\n' > "$sandbox/fingerprint/packages/libfprint-crfpmoc-1.94.10-2-x86_64.pkg.tar.zst" ;;
    esac
}

seed_deb_pkg() {
    # $1 = sandbox, $2 = dpkg Status, $3 = Version, $4 = Architecture (amd64)
    printf '%s' "$2" > "$1/pkg.status"
    printf '%s' "$3" > "$1/pkg.version"
    printf '%s' "${4:-amd64}" > "$1/pkg.arch"
}

seed_rpm_pkg() {
    # $1 = sandbox, $2 = rpm.q content: legacy plain
    # "name-version-release.arch" string or a TSV EVRA seed line.
    printf '%s' "$2" > "$1/rpm.q"
}

seed_arch_pkg() {
    # $1 = sandbox, $2 = pacman version (e.g. 1.94.10-1)
    printf 'libfprint-crfpmoc %s' "$2" > "$1/pacman.q"
}

# ---------------------------------------------------------------------------
# #56 source-install cases
# ---------------------------------------------------------------------------

test_source_refuses_without_optin() {
    setup_case_sandbox "src-refuse"
    local s="$CASE_SANDBOX"
    setup_source_fixture "$s" valid
    seed_local_conflicts "$s"
    write_runner_header "$s"
    cat >> "$s/run.sh" << 'EOF'
export CRFPMOC_DIR="$SANDBOX/crfpmoc"
# no opt-in: --clean-local-libfprint not given (CLI-only, defaults to 0)
install_fp_from_source
EOF
    run_snippet "$s"

    assert_eq "1" "$(cat "$s/run.rc")" "#56 refuse: rc 1 without --clean-local-libfprint"
    assert_absent "$s/ninja-install.called" "#56 refuse: ninja install never invoked"
    assert_conflict_tree_intact "$s"
    assert_not_contains "sudo rm" "$(calls_log "$s")" "#56 refuse: no deletion recorded in sudo log"
    assert_contains "usrlocal/lib/x86_64-linux-gnu/libfprint-2.so.2.0.0" "$(run_log "$s")" "#56 refuse: conflicting .so listed"
    assert_contains "usrlocal/lib/x86_64-linux-gnu/libfprint-2.so.2" "$(run_log "$s")" "#56 refuse: conflicting symlink listed"
    assert_contains "usrlocal/include/libfprint-2" "$(run_log "$s")" "#56 refuse: headers dir listed"
    assert_contains "--clean-local-libfprint" "$(run_log "$s")" "#56 refuse: opt-in instructions logged"
}

test_source_optin_ninja_failure_rollback_restores() {
    setup_case_sandbox "src-optin-ninja-fail"
    local s="$CASE_SANDBOX"
    setup_source_fixture "$s" valid
    seed_local_conflicts "$s"
    write_runner_header "$s"
    cat >> "$s/run.sh" << 'EOF'
export CRFPMOC_DIR="$SANDBOX/crfpmoc"
CLEAN_LOCAL_LIBFPRINT=1
export STUB_NINJA_INSTALL_RC=1
install_fp_from_source
EOF
    run_snippet "$s"

    assert_eq "1" "$(cat "$s/run.rc")" "#56 opt-in: ninja install failure propagates"
    assert_present "$s/ninja-install.called" "#56 opt-in: ninja install was attempted"
    assert_conflict_tree_removed "$s"
    assert_conflicts_backed_up "$s"

    # Rollback (the uninstall restore path) must bring every artifact back
    # byte-for-byte, including the symlink and the headers directory.
    write_runner_header "$s"
    cat >> "$s/run.sh" << 'EOF'
rollback_component fingerprint
EOF
    run_snippet "$s"
    assert_eq "0" "$(cat "$s/run.rc")" "#56 opt-in: rollback rc 0 after ninja failure"
    assert_conflict_tree_intact "$s"
}

test_source_optin_happy() {
    setup_case_sandbox "src-optin-happy"
    local s="$CASE_SANDBOX"
    setup_source_fixture "$s" valid
    seed_local_conflicts "$s"
    write_runner_header "$s"
    cat >> "$s/run.sh" << 'EOF'
export CRFPMOC_DIR="$SANDBOX/crfpmoc"
CLEAN_LOCAL_LIBFPRINT=1
install_fp_from_source
EOF
    run_snippet "$s"

    assert_eq "0" "$(cat "$s/run.rc")" "#56 opt-in happy: install rc 0"
    assert_present "$s/ninja-install.called" "#56 opt-in happy: ninja install invoked"
    assert_conflict_tree_removed "$s"
    assert_conflicts_backed_up "$s"
}

test_source_no_conflicts_proceeds() {
    setup_case_sandbox "src-clean"
    local s="$CASE_SANDBOX"
    setup_source_fixture "$s" valid
    write_runner_header "$s"
    cat >> "$s/run.sh" << 'EOF'
export CRFPMOC_DIR="$SANDBOX/crfpmoc"
# no opt-in: --clean-local-libfprint not given (CLI-only, defaults to 0)
install_fp_from_source
EOF
    run_snippet "$s"

    assert_eq "0" "$(cat "$s/run.rc")" "#56 no conflicts: install proceeds rc 0"
    assert_present "$s/ninja-install.called" "#56 no conflicts: ninja install invoked"
}

test_source_invalid_plan_blocks_everything() {
    # PR1 deferred assertion: an invalid meson plan must fail closed before
    # EITHER the conflict backup/removal OR ninja install runs.
    setup_case_sandbox "src-invalid-plan"
    local s="$CASE_SANDBOX"
    setup_source_fixture "$s" invalid
    seed_local_conflicts "$s"
    write_runner_header "$s"
    cat >> "$s/run.sh" << 'EOF'
export CRFPMOC_DIR="$SANDBOX/crfpmoc"
CLEAN_LOCAL_LIBFPRINT=1
install_fp_from_source
EOF
    run_snippet "$s"

    assert_eq "1" "$(cat "$s/run.rc")" "#56/#57 invalid plan: rc 1"
    assert_absent "$s/ninja-install.called" "#57 invalid plan: ninja install marker absent"
    assert_conflict_tree_intact "$s"
    assert_not_contains "sudo rm" "$(calls_log "$s")" "#57 invalid plan: no deletion before plan validation"
}

test_source_driver_sync_failure() {
    # A4: cp failure at the driver-sync point must abort the install.
    setup_case_sandbox "src-cp-fail"
    local s="$CASE_SANDBOX"
    setup_source_fixture "$s" valid
    write_runner_header "$s"
    cat >> "$s/run.sh" << 'EOF'
export CRFPMOC_DIR="$SANDBOX/crfpmoc"
export STUB_CP_SYNC_FAIL=1
install_fp_from_source
EOF
    run_snippet "$s"

    assert_eq "1" "$(cat "$s/run.rc")" "A4 driver sync cp failure: rc 1"
    assert_absent "$s/ninja-install.called" "A4 driver sync cp failure: no install attempted"
    assert_contains "Failed to sync bundled crfpmoc driver" "$(run_log "$s")" "A4 driver sync cp failure: error logged"
}

test_source_backup_failure_blocks_removal() {
    setup_case_sandbox "src-backup-fail"
    local s="$CASE_SANDBOX"
    setup_source_fixture "$s" valid
    seed_local_conflicts "$s"
    write_runner_header "$s"
    cat >> "$s/run.sh" << 'EOF'
export CRFPMOC_DIR="$SANDBOX/crfpmoc"
CLEAN_LOCAL_LIBFPRINT=1
export STUB_CP_BACKUP_FAIL=1
install_fp_from_source
EOF
    run_snippet "$s"

    assert_eq "1" "$(cat "$s/run.rc")" "#56 backup failure: rc 1"
    assert_absent "$s/ninja-install.called" "#56 backup failure: ninja install never invoked"
    assert_conflict_tree_intact "$s"
    assert_not_contains "sudo rm -rf -- $s/usrlocal" "$(calls_log "$s")" "#56 backup failure: nothing removed"
}

test_source_removal_failure_blocks_ninja() {
    # Removal failure after successful backups: rc 1, ninja never invoked,
    # every artifact still present (and every backup already recorded,
    # proving all backups complete before any removal starts).
    setup_case_sandbox "src-rm-fail"
    local s="$CASE_SANDBOX"
    setup_source_fixture "$s" valid
    seed_local_conflicts "$s"
    write_runner_header "$s"
    cat >> "$s/run.sh" << 'EOF'
export CRFPMOC_DIR="$SANDBOX/crfpmoc"
CLEAN_LOCAL_LIBFPRINT=1
export STUB_RM_FAIL=1
install_fp_from_source
EOF
    run_snippet "$s"

    assert_eq "1" "$(cat "$s/run.rc")" "#56 removal failure: rc 1"
    assert_absent "$s/ninja-install.called" "#56 removal failure: ninja install never invoked"
    assert_conflict_tree_intact "$s"
    assert_conflicts_backed_up "$s"
}

test_source_tracked_conflict_missing_bound_backup_refuses() {
    # A#1: a conflict already tracked with a bound backup that no longer
    # exists must be refused under opt-in (first-wins would reuse the
    # missing backup; removal would be unrecoverable) — rc 1, artifact
    # preserved, ninja never invoked.
    setup_case_sandbox "src-tracked-missing-backup"
    local s="$CASE_SANDBOX"
    setup_source_fixture "$s" valid
    seed_local_conflicts "$s"
    local tracked_target="$s/usrlocal/lib/x86_64-linux-gnu/libfprint-2.so.2.0.0"
    local bound_backup="$s/backups-gone/libfprint-2.so.2.0.0"
    python3 - "$s/manifest/install-manifest.json" "$tracked_target" "$bound_backup" << 'PY'
import json, sys
doc = {
    "version": "2.0",
    "records": [{
        "target": sys.argv[2],
        "component": "fingerprint",
        "was_existing": True,
        "backup": sys.argv[3],
    }],
    "services": [],
    "groups": [],
}
json.dump(doc, open(sys.argv[1], "w"))
PY
    write_runner_header "$s"
    cat >> "$s/run.sh" << 'EOF'
export CRFPMOC_DIR="$SANDBOX/crfpmoc"
CLEAN_LOCAL_LIBFPRINT=1
install_fp_from_source
EOF
    run_snippet "$s"

    assert_eq "1" "$(cat "$s/run.rc")" "#56 tracked missing bound backup: rc 1"
    assert_absent "$s/ninja-install.called" "#56 tracked missing bound backup: ninja install never invoked"
    assert_conflict_tree_intact "$s"
    assert_contains "manifest-bound backup is missing or unusable" "$(run_log "$s")" "#56 tracked missing bound backup: refusal logged"
    assert_contains "libfprint-2.so.2.0.0" "$(run_log "$s")" "#56 tracked missing bound backup: path named"
    assert_not_contains "sudo rm -rf -- $s/usrlocal" "$(calls_log "$s")" "#56 tracked missing bound backup: nothing removed"
}

test_source_outside_symlink_conflict_warns() {
    # A#2: an absolute symlink conflict resolving outside /usr/local gets
    # the warning (rollback scope-check may refuse auto-restore; backup
    # preserved); the opt-in flow otherwise proceeds correctly.
    setup_case_sandbox "src-outside-symlink"
    local s="$CASE_SANDBOX"
    setup_source_fixture "$s" valid
    seed_local_conflicts "$s"
    ln -s /etc/libfprint-manual.so "$s/usrlocal/lib/libfprint-2.so.abs"
    rm -rf "$s/expected-usrlocal"
    cp -a "$s/usrlocal" "$s/expected-usrlocal"
    write_runner_header "$s"
    cat >> "$s/run.sh" << 'EOF'
export CRFPMOC_DIR="$SANDBOX/crfpmoc"
CLEAN_LOCAL_LIBFPRINT=1
install_fp_from_source
EOF
    run_snippet "$s"

    assert_eq "0" "$(cat "$s/run.rc")" "#56 outside symlink: opt-in install rc 0"
    assert_present "$s/ninja-install.called" "#56 outside symlink: ninja install invoked"
    assert_contains "rollback scope-check may refuse auto-restore" "$(run_log "$s")" "#56 outside symlink: scope warning logged"
    assert_contains "libfprint-2.so.abs" "$(run_log "$s")" "#56 outside symlink: warning names the conflict"
    assert_absent "$s/usrlocal/lib/libfprint-2.so.abs" "#56 outside symlink: conflict removed under opt-in"
    assert_conflict_tree_removed "$s"
    if manifest_record_backup_ok "$s" "$s/usrlocal/lib/libfprint-2.so.abs"; then
        ok
    else
        fail "#56 outside symlink: manifest backup record for absolute symlink conflict"
    fi
}

# ---------------------------------------------------------------------------
# #60 prebuilt cases (try_install_prebuilt_package called in the same
# `|| rc=$?` tested context _install_fp_body uses, proving the explicit
# rc checks are immune to errexit suppression)
# ---------------------------------------------------------------------------

run_try_prebuilt() {
    # $1 = sandbox; body appended by caller beforehand ends with the
    # captured call writing $SANDBOX/fn.rc.
    local s="$1"
    run_snippet "$s"
}

test_prebuilt_dep_failure() {
    # Phase 1 (NEW-1): preseed an absent-clean config-files row; a runtime
    # dependency failure with the state unchanged absent-clean keeps rc 1.
    setup_case_sandbox "pkg-dep-fail"
    local s="$CASE_SANDBOX"
    setup_prebuilt_fixture "$s" deb
    seed_deb_pkg "$s" "deinstall ok config-files" "1.94.10-1" "amd64"
    write_runner_header "$s"
    cat >> "$s/run.sh" << 'EOF'
DISTRO_FAMILY=debian
export STUB_INSTALL_PACKAGES_RC=1
rc=0
try_install_prebuilt_package || rc=$?
printf '%s\n' "$rc" > "$SANDBOX/fn.rc"
EOF
    run_try_prebuilt "$s"

    assert_eq "0" "$(cat "$s/run.rc")" "#60 dep failure: snippet rc 0 (rc captured)"
    assert_eq "1" "$(cat "$s/fn.rc" 2> /dev/null || echo MISSING)" "#60 dep failure: try rc 1 (unchanged absent-clean after dep failure)"
    assert_not_contains "dpkg -i" "$(calls_log "$s")" "#60 dep failure: dpkg stub never invoked"
    assert_not_contains "apt-get install -f" "$(calls_log "$s")" "#60 dep failure: no repair attempted"
    assert_contains "dpkg-query" "$(calls_log "$s")" "#60 dep failure: snapshot and post-dep requery ran"
    assert_contains "install_packages" "$(calls_log "$s")" "#60 dep failure: runtime dependency install attempted"
    assert_eq "deinstall ok config-files" "$(cat "$s/pkg.status" 2> /dev/null || echo MISSING)" "#60 dep failure: seed status intact"
    assert_eq "1.94.10-1" "$(cat "$s/pkg.version" 2> /dev/null || echo MISSING)" "#60 dep failure: seed version intact"
}

test_auto_apt_repair_removes_falls_back() {
    # Phase 1 contract change: dpkg -i fails, apt-get install -f
    # "succeeds" by removing the package -> the post state is verified
    # absent-clean and unchanged from the snapshot, so try returns rc 1
    # and auto mode MAY fall back to source (no cleanup removal needed).
    setup_case_sandbox "pkg-auto-repair-removes"
    local s="$CASE_SANDBOX"
    setup_prebuilt_fixture "$s" deb
    write_runner_header "$s"
    cat >> "$s/run.sh" << 'EOF'
DISTRO_FAMILY=debian
export STUB_DPKG_RC=1
export STUB_DPKG_EFFECT=unchanged
export STUB_APT_EFFECT=removed
export STUB_APT_RC=0
check_dmi_board() { return 0; }
check_cros_fp_device() { return 0; }
configure_udev_and_sleep_hook() { printf 'udev\n' >> "$SANDBOX/body.log"; }
configure_service_and_pam() { printf 'pam\n' >> "$SANDBOX/body.log"; }
install_fp_from_source() { printf 'source\n' >> "$SANDBOX/body.log"; }
INSTALL_MODE=auto
rc=0
_install_fp_body || rc=$?
printf '%s\n' "$rc" > "$SANDBOX/fn.rc"
EOF
    run_snippet "$s"

    assert_eq "0" "$(cat "$s/fn.rc" 2> /dev/null || echo MISSING)" "#60 apt repair removes: body rc 0 via source fallback"
    assert_contains "apt-get install -f" "$(calls_log "$s")" "#60 apt repair removes: apt repair attempted"
    assert_not_contains "apt-get remove" "$(calls_log "$s")" "#60 apt repair removes: no cleanup removal (verified unchanged absent-clean)"
    assert_contains "source" "$(cat "$s/body.log")" "#60 apt repair removes: source fallback invoked"
    assert_contains "pam" "$(cat "$s/body.log")" "#60 apt repair removes: PAM configuration invoked after fallback"
    assert_not_contains "Prebuilt package installed successfully" "$(run_log "$s")" "#60 apt repair removes: no prebuilt success log"
    assert_contains "Fingerprint setup completed successfully" "$(cat "$s/run.stdout" 2> /dev/null || echo '')" "#60 apt repair removes: final success banner via source (stderr, not log.txt)"
}

test_auto_apt_repair_success_installs() {
    # dpkg -i fails, apt-get install -f genuinely installs the package ->
    # the postcondition passes, so auto mode succeeds via prebuilt: body
    # rc 0, PAM configured, prebuilt success logged, no source fallback.
    setup_case_sandbox "pkg-auto-apt-repair-ok"
    local s="$CASE_SANDBOX"
    setup_prebuilt_fixture "$s" deb
    write_runner_header "$s"
    cat >> "$s/run.sh" << 'EOF'
DISTRO_FAMILY=debian
export STUB_DPKG_RC=1
export STUB_DPKG_EFFECT=unchanged
export STUB_APT_EFFECT=installed
export STUB_APT_RC=0
check_dmi_board() { return 0; }
check_cros_fp_device() { return 0; }
configure_udev_and_sleep_hook() { printf 'udev\n' >> "$SANDBOX/body.log"; }
configure_service_and_pam() { printf 'pam\n' >> "$SANDBOX/body.log"; }
install_fp_from_source() { printf 'source\n' >> "$SANDBOX/body.log"; }
INSTALL_MODE=auto
rc=0
_install_fp_body || rc=$?
printf '%s\n' "$rc" > "$SANDBOX/fn.rc"
EOF
    run_snippet "$s"

    assert_eq "0" "$(cat "$s/fn.rc" 2> /dev/null || echo MISSING)" "#60 apt repair success: body rc 0"
    assert_contains "pam" "$(cat "$s/body.log")" "#60 apt repair success: PAM configuration invoked"
    assert_not_contains "source" "$(cat "$s/body.log")" "#60 apt repair success: source build NEVER invoked"
    assert_contains "Prebuilt package installed successfully" "$(run_log "$s")" "#60 apt repair success: prebuilt success log"
    assert_contains "Status" "$(calls_log "$s")" "#60 apt repair success: dpkg-query Status postcondition ran"
    assert_contains "apt-get install -f" "$(calls_log "$s")" "#60 apt repair success: apt repair attempted"
}

test_auto_preserved_healthy_old_deb() {
    # R72-01 core (deb): a healthy 1.94.10-1 is PRESEEDED directly (not
    # installed by the manager in this run). The -2 candidate and its
    # repair both fail without changing state, so try returns rc 3
    # (preserved): NO removal of the healthy old package, no source
    # fallback, no PAM, no absence-verified claim. This remodels the old
    # test_auto_rc2_cleanup_failure case, which seeded -1 via a manager
    # install in the same run and therefore encoded the R72-01 bug.
    setup_case_sandbox "pkg-auto-preserved-deb"
    local s="$CASE_SANDBOX"
    setup_prebuilt_fixture "$s" deb
    seed_deb_pkg "$s" "install ok installed" "1.94.10-1" "amd64"
    write_runner_header "$s"
    cat >> "$s/run.sh" << 'EOF'
DISTRO_FAMILY=debian
export STUB_DPKG_RC=1
export STUB_DPKG_EFFECT=unchanged
export STUB_APT_EFFECT=unchanged
export STUB_APT_RC=1
check_dmi_board() { return 0; }
check_cros_fp_device() { return 0; }
configure_udev_and_sleep_hook() { printf 'udev\n' >> "$SANDBOX/body.log"; }
configure_service_and_pam() { printf 'pam\n' >> "$SANDBOX/body.log"; }
install_fp_from_source() { printf 'source\n' >> "$SANDBOX/body.log"; }
INSTALL_MODE=auto
rc=0
_install_fp_body || rc=$?
printf '%s\n' "$rc" > "$SANDBOX/fn.rc"
EOF
    run_snippet "$s"

    assert_eq "1" "$(cat "$s/fn.rc" 2> /dev/null || echo MISSING)" "R72-01 preserved deb: body rc 1 (fail, no fallback)"
    assert_not_contains "apt-get remove" "$(calls_log "$s")" "R72-01 preserved deb: NO removal of the healthy old package"
    assert_eq "install ok installed" "$(cat "$s/pkg.status" 2> /dev/null || echo MISSING)" "R72-01 preserved deb: seed status intact"
    assert_eq "1.94.10-1" "$(cat "$s/pkg.version" 2> /dev/null || echo MISSING)" "R72-01 preserved deb: seed version intact"
    assert_not_contains "source" "$(cat "$s/body.log")" "R72-01 preserved deb: source build NEVER invoked"
    assert_not_contains "pam" "$(cat "$s/body.log")" "R72-01 preserved deb: PAM configuration NEVER invoked"
    assert_contains "preserved" "$(run_log "$s")" "R72-01 preserved deb: preserved guidance logged"
    assert_contains "1.94.10-1" "$(run_log "$s")" "R72-01 preserved deb: old EVR logged"
    assert_not_contains "absence verified" "$(run_log "$s")" "R72-01 preserved deb: no verified-absence claim"
    assert_not_contains "Prebuilt package installed successfully" "$(run_log "$s")" "R72-01 preserved deb: no prebuilt success log"
}

test_auto_unexpected_prebuilt_rc_fails_closed() {
    # A#7a: an rc outside the documented 0/1/2/3 contract must fail closed
    # in auto mode — no source fallback, no PAM.
    setup_case_sandbox "pkg-auto-unexpected-rc"
    local s="$CASE_SANDBOX"
    setup_prebuilt_fixture "$s" deb
    write_runner_header "$s"
    cat >> "$s/run.sh" << 'EOF'
DISTRO_FAMILY=debian
try_install_prebuilt_package() { return 7; }
check_dmi_board() { return 0; }
check_cros_fp_device() { return 0; }
configure_udev_and_sleep_hook() { printf 'udev\n' >> "$SANDBOX/body.log"; }
configure_service_and_pam() { printf 'pam\n' >> "$SANDBOX/body.log"; }
install_fp_from_source() { printf 'source\n' >> "$SANDBOX/body.log"; }
INSTALL_MODE=auto
rc=0
_install_fp_body || rc=$?
printf '%s\n' "$rc" > "$SANDBOX/fn.rc"
EOF
    run_snippet "$s"

    assert_eq "1" "$(cat "$s/fn.rc" 2> /dev/null || echo MISSING)" "#60 unexpected rc: body rc 1 (fail closed)"
    assert_contains "unexpected rc=7" "$(run_log "$s")" "#60 unexpected rc: refusal logged"
    assert_not_contains "source" "$(cat "$s/body.log")" "#60 unexpected rc: source build NEVER invoked"
    assert_not_contains "pam" "$(cat "$s/body.log")" "#60 unexpected rc: PAM configuration NEVER invoked"
}

test_prebuilt_half_configured_rc2() {
    setup_case_sandbox "pkg-half"
    local s="$CASE_SANDBOX"
    setup_prebuilt_fixture "$s" deb
    write_runner_header "$s"
    cat >> "$s/run.sh" << 'EOF'
DISTRO_FAMILY=debian
export STUB_DPKG_RC=0
export STUB_DPKG_EFFECT=half
rc=0
try_install_prebuilt_package || rc=$?
printf '%s\n' "$rc" > "$SANDBOX/fn.rc"
EOF
    run_try_prebuilt "$s"

    assert_eq "2" "$(cat "$s/fn.rc" 2> /dev/null || echo MISSING)" "#60 half-configured status: rc 2"
    assert_contains "dpkg-query" "$(calls_log "$s")" "#60 half-configured: postcondition queried dpkg"
}

test_prebuilt_version_mismatch_rc2() {
    setup_case_sandbox "pkg-ver-mismatch"
    local s="$CASE_SANDBOX"
    setup_prebuilt_fixture "$s" deb
    write_runner_header "$s"
    cat >> "$s/run.sh" << 'EOF'
DISTRO_FAMILY=debian
export STUB_DPKG_RC=0
export STUB_DPKG_EFFECT=installed
export STUB_PKG_VERSION=1.94.10-1
rc=0
try_install_prebuilt_package || rc=$?
printf '%s\n' "$rc" > "$SANDBOX/fn.rc"
EOF
    run_try_prebuilt "$s"

    assert_eq "2" "$(cat "$s/fn.rc" 2> /dev/null || echo MISSING)" "#60 version mismatch vs filename: rc 2"
    assert_contains "Version" "$(calls_log "$s")" "#60 version mismatch: dpkg-query Version postcondition ran"
}

test_prebuilt_deb_happy() {
    setup_case_sandbox "pkg-deb-happy"
    local s="$CASE_SANDBOX"
    setup_prebuilt_fixture "$s" deb
    write_runner_header "$s"
    cat >> "$s/run.sh" << 'EOF'
DISTRO_FAMILY=debian
export STUB_DPKG_RC=0
export STUB_DPKG_EFFECT=installed
export STUB_PKG_VERSION=1.94.10-2
rc=0
try_install_prebuilt_package || rc=$?
printf '%s\n' "$rc" > "$SANDBOX/fn.rc"
EOF
    run_try_prebuilt "$s"

    assert_eq "0" "$(cat "$s/fn.rc" 2> /dev/null || echo MISSING)" "#60 happy deb: rc 0"
    assert_contains "Status" "$(calls_log "$s")" "#60 happy deb: dpkg-query Status postcondition ran"
}

test_prebuilt_rpm_happy() {
    setup_case_sandbox "pkg-rpm-happy"
    local s="$CASE_SANDBOX"
    setup_prebuilt_fixture "$s" rpm
    write_runner_header "$s"
    cat >> "$s/run.sh" << 'EOF'
DISTRO_FAMILY=fedora
export STUB_DNF_EFFECT=installed
rc=0
try_install_prebuilt_package || rc=$?
printf '%s\n' "$rc" > "$SANDBOX/fn.rc"
EOF
    run_try_prebuilt "$s"

    assert_eq "0" "$(cat "$s/fn.rc" 2> /dev/null || echo MISSING)" "#60 happy rpm: rc 0"
    assert_contains "rpm -q" "$(calls_log "$s")" "#60 happy rpm: rpm -q postcondition ran"
}

test_prebuilt_rpm_not_installed_rc1_unchanged_absent() {
    # Phase 1 matrix: manager ok but nothing recorded, snapshot and post
    # both absent-clean and unchanged => rc 1 (safe fallback), not rc 2.
    setup_case_sandbox "pkg-rpm-missing"
    local s="$CASE_SANDBOX"
    setup_prebuilt_fixture "$s" rpm
    write_runner_header "$s"
    cat >> "$s/run.sh" << 'EOF'
DISTRO_FAMILY=fedora
export STUB_DNF_EFFECT=none
export STUB_DNF_RC=0
rc=0
try_install_prebuilt_package || rc=$?
printf '%s\n' "$rc" > "$SANDBOX/fn.rc"
EOF
    run_try_prebuilt "$s"

    assert_eq "1" "$(cat "$s/fn.rc" 2> /dev/null || echo MISSING)" "#60 rpm manager ok but not recorded unchanged absent: rc 1"
    assert_contains "rpm -q" "$(calls_log "$s")" "#60 rpm not installed: rpm -q postcondition ran"
}

test_prebuilt_arch_happy_and_missing() {
    setup_case_sandbox "pkg-arch-happy"
    local s="$CASE_SANDBOX"
    setup_prebuilt_fixture "$s" arch
    write_runner_header "$s"
    cat >> "$s/run.sh" << 'EOF'
DISTRO_FAMILY=arch
export STUB_PACMAN_EFFECT=installed
rc=0
try_install_prebuilt_package || rc=$?
printf '%s\n' "$rc" > "$SANDBOX/fn.rc"
EOF
    run_try_prebuilt "$s"
    assert_eq "0" "$(cat "$s/fn.rc" 2> /dev/null || echo MISSING)" "#60 happy arch: rc 0"
    assert_contains "pacman -Q" "$(calls_log "$s")" "#60 happy arch: pacman -Q postcondition ran"

    setup_case_sandbox "pkg-arch-missing"
    s="$CASE_SANDBOX"
    setup_prebuilt_fixture "$s" arch
    write_runner_header "$s"
    cat >> "$s/run.sh" << 'EOF'
DISTRO_FAMILY=arch
export STUB_PACMAN_EFFECT=none
export STUB_PACMAN_RC=0
rc=0
try_install_prebuilt_package || rc=$?
printf '%s\n' "$rc" > "$SANDBOX/fn.rc"
EOF
    run_try_prebuilt "$s"
    assert_eq "1" "$(cat "$s/fn.rc" 2> /dev/null || echo MISSING)" "#60 arch manager ok but not recorded unchanged absent: rc 1"
}

test_auto_preserved_healthy_old_rpm() {
    # R72-01 (rpm/fedora): preseeded healthy 1.94.10-1.fc42, -2 candidate
    # manager fails unchanged => rc 3 preserved, no dnf remove.
    setup_case_sandbox "pkg-auto-preserved-rpm"
    local s="$CASE_SANDBOX"
    setup_prebuilt_fixture "$s" rpm
    seed_rpm_pkg "$s" "libfprint-crfpmoc-1.94.10-1.fc42.x86_64"
    write_runner_header "$s"
    cat >> "$s/run.sh" << 'EOF'
DISTRO_FAMILY=fedora
export STUB_DNF_EFFECT=none
export STUB_DNF_RC=1
check_dmi_board() { return 0; }
check_cros_fp_device() { return 0; }
configure_udev_and_sleep_hook() { printf 'udev\n' >> "$SANDBOX/body.log"; }
configure_service_and_pam() { printf 'pam\n' >> "$SANDBOX/body.log"; }
install_fp_from_source() { printf 'source\n' >> "$SANDBOX/body.log"; }
INSTALL_MODE=auto
rc=0
_install_fp_body || rc=$?
printf '%s\n' "$rc" > "$SANDBOX/fn.rc"
EOF
    run_snippet "$s"

    assert_eq "1" "$(cat "$s/fn.rc" 2> /dev/null || echo MISSING)" "R72-01 preserved rpm: body rc 1 (fail, no fallback)"
    assert_not_contains "dnf remove" "$(calls_log "$s")" "R72-01 preserved rpm: NO removal of the healthy old package"
    assert_eq "libfprint-crfpmoc-1.94.10-1.fc42.x86_64" "$(cat "$s/rpm.q" 2> /dev/null || echo MISSING)" "R72-01 preserved rpm: seed intact"
    assert_not_contains "source" "$(cat "$s/body.log")" "R72-01 preserved rpm: source build NEVER invoked"
    assert_not_contains "pam" "$(cat "$s/body.log")" "R72-01 preserved rpm: PAM configuration NEVER invoked"
    assert_contains "preserved" "$(run_log "$s")" "R72-01 preserved rpm: preserved guidance logged"
    assert_contains "1.94.10-1" "$(run_log "$s")" "R72-01 preserved rpm: old EVR logged"
    assert_not_contains "absence verified" "$(run_log "$s")" "R72-01 preserved rpm: no verified-absence claim"
}

test_auto_preserved_healthy_old_arch() {
    # R72-01 (arch/pacman): preseeded healthy 1.94.10-1, -2 candidate
    # manager fails unchanged => rc 3 preserved, no pacman -R.
    setup_case_sandbox "pkg-auto-preserved-arch"
    local s="$CASE_SANDBOX"
    setup_prebuilt_fixture "$s" arch
    seed_arch_pkg "$s" "1.94.10-1"
    write_runner_header "$s"
    cat >> "$s/run.sh" << 'EOF'
DISTRO_FAMILY=arch
export STUB_PACMAN_EFFECT=none
export STUB_PACMAN_RC=1
check_dmi_board() { return 0; }
check_cros_fp_device() { return 0; }
configure_udev_and_sleep_hook() { printf 'udev\n' >> "$SANDBOX/body.log"; }
configure_service_and_pam() { printf 'pam\n' >> "$SANDBOX/body.log"; }
install_fp_from_source() { printf 'source\n' >> "$SANDBOX/body.log"; }
INSTALL_MODE=auto
rc=0
_install_fp_body || rc=$?
printf '%s\n' "$rc" > "$SANDBOX/fn.rc"
EOF
    run_snippet "$s"

    assert_eq "1" "$(cat "$s/fn.rc" 2> /dev/null || echo MISSING)" "R72-01 preserved arch: body rc 1 (fail, no fallback)"
    assert_not_contains "pacman -R" "$(calls_log "$s")" "R72-01 preserved arch: NO removal of the healthy old package"
    assert_eq "libfprint-crfpmoc 1.94.10-1" "$(cat "$s/pacman.q" 2> /dev/null || echo MISSING)" "R72-01 preserved arch: seed intact"
    assert_not_contains "source" "$(cat "$s/body.log")" "R72-01 preserved arch: source build NEVER invoked"
    assert_not_contains "pam" "$(cat "$s/body.log")" "R72-01 preserved arch: PAM configuration NEVER invoked"
    assert_contains "preserved" "$(run_log "$s")" "R72-01 preserved arch: preserved guidance logged"
    assert_contains "1.94.10-1" "$(run_log "$s")" "R72-01 preserved arch: old EVR logged"
    assert_not_contains "absence verified" "$(run_log "$s")" "R72-01 preserved arch: no verified-absence claim"
}

test_auto_absent_half_cleanup_removes_verified() {
    # Absent before, half-configured after the candidate => rc 2, cleanup
    # removes the newly introduced partial package and the final query
    # proves absent-clean => verified-absence guidance, no fallback/PAM.
    setup_case_sandbox "pkg-auto-absent-half-cleanup-ok"
    local s="$CASE_SANDBOX"
    setup_prebuilt_fixture "$s" deb
    write_runner_header "$s"
    cat >> "$s/run.sh" << 'EOF'
DISTRO_FAMILY=debian
export STUB_DPKG_RC=0
export STUB_DPKG_EFFECT=half
export STUB_APT_REMOVE_EFFECT=removed
export STUB_APT_REMOVE_RC=0
check_dmi_board() { return 0; }
check_cros_fp_device() { return 0; }
configure_udev_and_sleep_hook() { printf 'udev\n' >> "$SANDBOX/body.log"; }
configure_service_and_pam() { printf 'pam\n' >> "$SANDBOX/body.log"; }
install_fp_from_source() { printf 'source\n' >> "$SANDBOX/body.log"; }
INSTALL_MODE=auto
rc=0
_install_fp_body || rc=$?
printf '%s\n' "$rc" > "$SANDBOX/fn.rc"
EOF
    run_snippet "$s"

    assert_eq "1" "$(cat "$s/fn.rc" 2> /dev/null || echo MISSING)" "absent+half cleanup ok: body rc 1 (fail, no fallback)"
    assert_contains "apt-get remove" "$(calls_log "$s")" "absent+half cleanup ok: removal attempted"
    assert_absent "$s/pkg.status" "absent+half cleanup ok: package files removed"
    assert_contains "absence verified" "$(run_log "$s")" "absent+half cleanup ok: verified-absence guidance logged"
    assert_not_contains "source" "$(cat "$s/body.log")" "absent+half cleanup ok: source build NEVER invoked"
    assert_not_contains "pam" "$(cat "$s/body.log")" "absent+half cleanup ok: PAM configuration NEVER invoked"
    assert_not_contains "Prebuilt package installed successfully" "$(run_log "$s")" "absent+half cleanup ok: no prebuilt success log"
}

test_auto_absent_half_cleanup_remove_fails() {
    # R72-04: absent before, half-configured after, removal fails and
    # leaves half-configured => cleanup rc 1, manual guidance, and NO
    # verified-absence claim (a failed remove is never downgraded).
    setup_case_sandbox "pkg-auto-absent-half-cleanup-fail"
    local s="$CASE_SANDBOX"
    setup_prebuilt_fixture "$s" deb
    write_runner_header "$s"
    cat >> "$s/run.sh" << 'EOF'
DISTRO_FAMILY=debian
export STUB_DPKG_RC=0
export STUB_DPKG_EFFECT=half
export STUB_APT_REMOVE_EFFECT=half
export STUB_APT_REMOVE_RC=1
check_dmi_board() { return 0; }
check_cros_fp_device() { return 0; }
configure_udev_and_sleep_hook() { printf 'udev\n' >> "$SANDBOX/body.log"; }
configure_service_and_pam() { printf 'pam\n' >> "$SANDBOX/body.log"; }
install_fp_from_source() { printf 'source\n' >> "$SANDBOX/body.log"; }
INSTALL_MODE=auto
rc=0
_install_fp_body || rc=$?
printf '%s\n' "$rc" > "$SANDBOX/fn.rc"
EOF
    run_snippet "$s"

    assert_eq "1" "$(cat "$s/fn.rc" 2> /dev/null || echo MISSING)" "absent+half cleanup fails: body rc 1 (fail, no fallback)"
    assert_contains "apt-get remove" "$(calls_log "$s")" "absent+half cleanup fails: removal attempted"
    assert_eq "install ok half-configured" "$(cat "$s/pkg.status" 2> /dev/null || echo MISSING)" "absent+half cleanup fails: half-configured state remains"
    assert_not_contains "absence verified" "$(run_log "$s")" "absent+half cleanup fails: no verified-absence claim"
    assert_contains "still present" "$(run_log "$s")" "absent+half cleanup fails: still-present guidance logged"
    assert_not_contains "source" "$(cat "$s/body.log")" "absent+half cleanup fails: source build NEVER invoked"
    assert_not_contains "pam" "$(cat "$s/body.log")" "absent+half cleanup fails: PAM configuration NEVER invoked"
}

test_auto_absent_half_cleanup_query_error() {
    # R72-04 query-error variant: removal fails and the final state query
    # errors (marker created by the remove stub) => cleanup rc 3, manual
    # guidance, no verified-absence claim.
    setup_case_sandbox "pkg-auto-absent-half-cleanup-qerr"
    local s="$CASE_SANDBOX"
    setup_prebuilt_fixture "$s" deb
    write_runner_header "$s"
    cat >> "$s/run.sh" << 'EOF'
DISTRO_FAMILY=debian
export STUB_DPKG_RC=0
export STUB_DPKG_EFFECT=half
export STUB_APT_REMOVE_EFFECT=half
export STUB_APT_REMOVE_RC=1
export STUB_QUERY_ERROR_AFTER_REMOVE=1
check_dmi_board() { return 0; }
check_cros_fp_device() { return 0; }
configure_udev_and_sleep_hook() { printf 'udev\n' >> "$SANDBOX/body.log"; }
configure_service_and_pam() { printf 'pam\n' >> "$SANDBOX/body.log"; }
install_fp_from_source() { printf 'source\n' >> "$SANDBOX/body.log"; }
INSTALL_MODE=auto
rc=0
_install_fp_body || rc=$?
printf '%s\n' "$rc" > "$SANDBOX/fn.rc"
EOF
    run_snippet "$s"

    assert_eq "1" "$(cat "$s/fn.rc" 2> /dev/null || echo MISSING)" "absent+half cleanup qerr: body rc 1 (fail, no fallback)"
    assert_contains "apt-get remove" "$(calls_log "$s")" "absent+half cleanup qerr: removal attempted"
    assert_eq "install ok half-configured" "$(cat "$s/pkg.status" 2> /dev/null || echo MISSING)" "absent+half cleanup qerr: half-configured state remains"
    assert_not_contains "absence verified" "$(run_log "$s")" "absent+half cleanup qerr: no verified-absence claim"
    assert_contains "cleanup outcome is unknown" "$(run_log "$s")" "absent+half cleanup qerr: unknown-outcome guidance logged"
    assert_not_contains "source" "$(cat "$s/body.log")" "absent+half cleanup qerr: source build NEVER invoked"
    assert_not_contains "pam" "$(cat "$s/body.log")" "absent+half cleanup qerr: PAM configuration NEVER invoked"
}

test_auto_same_version_manager_fail_rc3() {
    # R72-05.1: preseeded healthy -2 (the desired version), candidate and
    # repair both fail unchanged => rc 3, NOT a masked success: no PAM,
    # no success banner, no removal.
    setup_case_sandbox "pkg-auto-same-version-fail"
    local s="$CASE_SANDBOX"
    setup_prebuilt_fixture "$s" deb
    seed_deb_pkg "$s" "install ok installed" "1.94.10-2" "amd64"
    write_runner_header "$s"
    cat >> "$s/run.sh" << 'EOF'
DISTRO_FAMILY=debian
export STUB_DPKG_RC=1
export STUB_DPKG_EFFECT=unchanged
export STUB_APT_EFFECT=unchanged
export STUB_APT_RC=1
check_dmi_board() { return 0; }
check_cros_fp_device() { return 0; }
configure_udev_and_sleep_hook() { printf 'udev\n' >> "$SANDBOX/body.log"; }
configure_service_and_pam() { printf 'pam\n' >> "$SANDBOX/body.log"; }
install_fp_from_source() { printf 'source\n' >> "$SANDBOX/body.log"; }
INSTALL_MODE=auto
rc=0
_install_fp_body || rc=$?
printf '%s\n' "$rc" > "$SANDBOX/fn.rc"
EOF
    run_snippet "$s"

    assert_eq "1" "$(cat "$s/fn.rc" 2> /dev/null || echo MISSING)" "same-version manager fail: body rc 1 (rc3, not masked success)"
    assert_not_contains "apt-get remove" "$(calls_log "$s")" "same-version manager fail: NO removal attempted"
    assert_eq "1.94.10-2" "$(cat "$s/pkg.version" 2> /dev/null || echo MISSING)" "same-version manager fail: seed version intact"
    assert_not_contains "source" "$(cat "$s/body.log")" "same-version manager fail: source build NEVER invoked"
    assert_not_contains "pam" "$(cat "$s/body.log")" "same-version manager fail: PAM configuration NEVER invoked"
    assert_contains "not claiming success" "$(run_log "$s")" "same-version manager fail: not-claiming-success logged"
    assert_contains "1.94.10-2" "$(run_log "$s")" "same-version manager fail: desired EVR logged"
    assert_not_contains "Prebuilt package installed successfully" "$(run_log "$s")" "same-version manager fail: no prebuilt success log"
    assert_not_contains "Fingerprint setup completed successfully" "$(cat "$s/run.stdout" 2> /dev/null || echo '')" "same-version manager fail: no final success banner (stderr, not log.txt)"
}

test_prebuilt_hold_accepted() {
    # R72-05.3: a held (hold ok installed) package preseeded at the
    # candidate version with a successful manager rc is a valid install
    # (rc 0); the hold status itself must remain intact.
    setup_case_sandbox "pkg-hold-ok"
    local s="$CASE_SANDBOX"
    setup_prebuilt_fixture "$s" deb
    seed_deb_pkg "$s" "hold ok installed" "1.94.10-2" "amd64"
    write_runner_header "$s"
    cat >> "$s/run.sh" << 'EOF'
DISTRO_FAMILY=debian
export STUB_DPKG_RC=0
export STUB_DPKG_EFFECT=unchanged
rc=0
try_install_prebuilt_package || rc=$?
printf '%s\n' "$rc" > "$SANDBOX/fn.rc"
EOF
    run_try_prebuilt "$s"

    assert_eq "0" "$(cat "$s/fn.rc" 2> /dev/null || echo MISSING)" "hold ok installed + dpkg rc0: rc 0"
    assert_eq "hold ok installed" "$(cat "$s/pkg.status" 2> /dev/null || echo MISSING)" "hold ok installed: seed status still hold"
    assert_contains "Status" "$(calls_log "$s")" "hold ok installed: dpkg-query Status postcondition ran"
}

test_auto_dep_failure_preserved_rc3() {
    # NEW-1: runtime dependency failure with a preseeded healthy package
    # => post-dep requery unchanged present => rc 3, no candidate attempt,
    # no fallback/PAM, no removal.
    setup_case_sandbox "pkg-auto-dep-fail-preserved"
    local s="$CASE_SANDBOX"
    setup_prebuilt_fixture "$s" deb
    seed_deb_pkg "$s" "install ok installed" "1.94.10-1" "amd64"
    write_runner_header "$s"
    cat >> "$s/run.sh" << 'EOF'
DISTRO_FAMILY=debian
export STUB_INSTALL_PACKAGES_RC=1
check_dmi_board() { return 0; }
check_cros_fp_device() { return 0; }
configure_udev_and_sleep_hook() { printf 'udev\n' >> "$SANDBOX/body.log"; }
configure_service_and_pam() { printf 'pam\n' >> "$SANDBOX/body.log"; }
install_fp_from_source() { printf 'source\n' >> "$SANDBOX/body.log"; }
INSTALL_MODE=auto
rc=0
_install_fp_body || rc=$?
printf '%s\n' "$rc" > "$SANDBOX/fn.rc"
EOF
    run_snippet "$s"

    assert_eq "1" "$(cat "$s/fn.rc" 2> /dev/null || echo MISSING)" "dep fail preserved: body rc 1 (rc3, no fallback)"
    assert_not_contains "dpkg -i" "$(calls_log "$s")" "dep fail preserved: candidate install NEVER attempted"
    assert_not_contains "apt-get remove" "$(calls_log "$s")" "dep fail preserved: NO removal attempted"
    assert_eq "1.94.10-1" "$(cat "$s/pkg.version" 2> /dev/null || echo MISSING)" "dep fail preserved: seed version intact"
    assert_not_contains "source" "$(cat "$s/body.log")" "dep fail preserved: source build NEVER invoked"
    assert_not_contains "pam" "$(cat "$s/body.log")" "dep fail preserved: PAM configuration NEVER invoked"
    assert_contains "preserved unchanged" "$(run_log "$s")" "dep fail preserved: preserved-unchanged guidance logged (post==snapshot)"
    assert_not_contains "absence verified" "$(run_log "$s")" "dep fail preserved: no verified-absence claim"
}

test_prebuilt_real_distro_apt_update_failure() {
    # R72-06: real lib/distro.sh helper (runner WITHOUT the install_packages
    # override): apt-get update rc 1 must stop the helper before install,
    # so the prebuilt attempt is rc 1 (unchanged absent-clean) and dpkg -i
    # is never called.
    setup_case_sandbox "pkg-real-distro-update-fail"
    local s="$CASE_SANDBOX"
    setup_prebuilt_fixture "$s" deb
    write_runner_header "$s" real
    cat >> "$s/run.sh" << 'EOF'
DISTRO_FAMILY=debian
export STUB_APT_UPDATE_RC=1
export STUB_APT_INSTALL_RC=0
rc=0
try_install_prebuilt_package || rc=$?
printf '%s\n' "$rc" > "$SANDBOX/fn.rc"
EOF
    run_try_prebuilt "$s"

    assert_eq "0" "$(cat "$s/run.rc")" "real distro apt update fail: snippet rc 0 (rc captured)"
    assert_eq "1" "$(cat "$s/fn.rc" 2> /dev/null || echo MISSING)" "real distro apt update fail: try rc 1 (unchanged absent-clean)"
    assert_contains "apt-get update" "$(calls_log "$s")" "real distro apt update fail: apt-get update attempted"
    assert_not_contains "apt-get install -y --no-install-recommends" "$(calls_log "$s")" "real distro apt update fail: install skipped after update failure"
    assert_not_contains "dpkg -i" "$(calls_log "$s")" "real distro apt update fail: dpkg -i NEVER invoked"
}

test_prebuilt_only_rc2_cleanup_guidance() {
    # NEW-5: prebuilt-only mode runs the same snapshot-aware cleanup and
    # guidance on rc 2 (no fallback exists in this mode), returning 1.
    setup_case_sandbox "pkg-prebuilt-only-rc2"
    local s="$CASE_SANDBOX"
    setup_prebuilt_fixture "$s" deb
    write_runner_header "$s"
    cat >> "$s/run.sh" << 'EOF'
DISTRO_FAMILY=debian
export STUB_DPKG_RC=0
export STUB_DPKG_EFFECT=half
export STUB_APT_REMOVE_EFFECT=removed
export STUB_APT_REMOVE_RC=0
check_dmi_board() { return 0; }
check_cros_fp_device() { return 0; }
configure_udev_and_sleep_hook() { printf 'udev\n' >> "$SANDBOX/body.log"; }
configure_service_and_pam() { printf 'pam\n' >> "$SANDBOX/body.log"; }
install_fp_from_source() { printf 'source\n' >> "$SANDBOX/body.log"; }
INSTALL_MODE=prebuilt
rc=0
_install_fp_body || rc=$?
printf '%s\n' "$rc" > "$SANDBOX/fn.rc"
EOF
    run_snippet "$s"

    assert_eq "1" "$(cat "$s/fn.rc" 2> /dev/null || echo MISSING)" "prebuilt-only rc2: body rc 1"
    assert_contains "apt-get remove" "$(calls_log "$s")" "prebuilt-only rc2: cleanup removal attempted"
    assert_absent "$s/pkg.status" "prebuilt-only rc2: package files removed by cleanup"
    assert_contains "absence verified" "$(run_log "$s")" "prebuilt-only rc2: verified-absence guidance logged"
    assert_not_contains "source" "$(cat "$s/body.log")" "prebuilt-only rc2: source build NEVER invoked"
    assert_not_contains "pam" "$(cat "$s/body.log")" "prebuilt-only rc2: PAM configuration NEVER invoked"
}

test_cleanup_direct_preserved_and_absent_skip() {
    # Direct cleanup rc contract: snapshot present-healthy unchanged =>
    # rc 2 with no removal; snapshot absent-clean and already absent-clean
    # => rc 2 with no spurious removal.
    setup_case_sandbox "pkg-cleanup-direct-preserved"
    local s="$CASE_SANDBOX"
    setup_prebuilt_fixture "$s" deb
    seed_deb_pkg "$s" "install ok installed" "1.94.10-1" "amd64"
    write_runner_header "$s"
    cat >> "$s/run.sh" << 'EOF'
DISTRO_FAMILY=debian
snapshot_prebuilt_package_state deb || true
crc=0
cleanup_failed_prebuilt_package || crc=$?
printf '%s\n' "$crc" > "$SANDBOX/fn.rc"
EOF
    run_snippet "$s"

    assert_eq "2" "$(cat "$s/fn.rc" 2> /dev/null || echo MISSING)" "cleanup direct preserved: rc 2 (no-remove)"
    assert_not_contains "apt-get remove" "$(calls_log "$s")" "cleanup direct preserved: NO removal attempted"
    assert_eq "1.94.10-1" "$(cat "$s/pkg.version" 2> /dev/null || echo MISSING)" "cleanup direct preserved: seed version intact"

    setup_case_sandbox "pkg-cleanup-direct-absent-skip"
    s="$CASE_SANDBOX"
    setup_prebuilt_fixture "$s" deb
    seed_deb_pkg "$s" "deinstall ok config-files" "1.94.10-1" "amd64"
    write_runner_header "$s"
    cat >> "$s/run.sh" << 'EOF'
DISTRO_FAMILY=debian
snapshot_prebuilt_package_state deb || true
crc=0
cleanup_failed_prebuilt_package || crc=$?
printf '%s\n' "$crc" > "$SANDBOX/fn.rc"
EOF
    run_snippet "$s"

    assert_eq "2" "$(cat "$s/fn.rc" 2> /dev/null || echo MISSING)" "cleanup direct absent-skip: rc 2 (no-remove)"
    assert_not_contains "apt-get remove" "$(calls_log "$s")" "cleanup direct absent-skip: NO removal attempted"
}

test_prebuilt_snapshot_unknown_rc3() {
    # Unknown snapshot (forced dpkg-query error, no absent message) =>
    # rc 3 before ANY manager mutation, including runtime deps.
    setup_case_sandbox "pkg-snapshot-unknown"
    local s="$CASE_SANDBOX"
    setup_prebuilt_fixture "$s" deb
    write_runner_header "$s"
    cat >> "$s/run.sh" << 'EOF'
DISTRO_FAMILY=debian
export STUB_DPKG_QUERY_RC=2
export STUB_DPKG_QUERY_ERR="dpkg-query: error: unable to open the dpkg database (stub)"
rc=0
try_install_prebuilt_package || rc=$?
printf '%s\n' "$rc" > "$SANDBOX/fn.rc"
EOF
    run_try_prebuilt "$s"

    assert_eq "3" "$(cat "$s/fn.rc" 2> /dev/null || echo MISSING)" "snapshot unknown: try rc 3 (fail closed pre-mutation)"
    assert_not_contains "install_packages" "$(calls_log "$s")" "snapshot unknown: runtime deps NEVER attempted"
    assert_not_contains "dpkg -i" "$(calls_log "$s")" "snapshot unknown: dpkg stub never invoked"
}

test_prebuilt_rpm_tsv_seed_happy() {
    # Stub fidelity: a TSV EVRA rpm.q seed passes through --queryformat
    # unchanged and verifies exactly (manager ok, unchanged desired).
    setup_case_sandbox "pkg-rpm-tsv-seed"
    local s="$CASE_SANDBOX"
    setup_prebuilt_fixture "$s" rpm
    seed_rpm_pkg "$s" $'libfprint-crfpmoc\t(none)\t1.94.10\t2.fc42\tx86_64'
    write_runner_header "$s"
    cat >> "$s/run.sh" << 'EOF'
DISTRO_FAMILY=fedora
export STUB_DNF_EFFECT=none
export STUB_DNF_RC=0
rc=0
try_install_prebuilt_package || rc=$?
printf '%s\n' "$rc" > "$SANDBOX/fn.rc"
EOF
    run_try_prebuilt "$s"

    assert_eq "0" "$(cat "$s/fn.rc" 2> /dev/null || echo MISSING)" "rpm TSV seed: rc 0"
    assert_contains "rpm -q" "$(calls_log "$s")" "rpm TSV seed: rpm -q --queryformat postcondition ran"
}

test_auto_rc3_changed_state_not_preserved() {
    # Required P2 regression: preseeded healthy -1, dpkg -i fails and the
    # apt-get install -f repair REMOVES the package (apt_rc 0). Try
    # returns rc 3 with a changed post state, so dispatch must NOT claim
    # the previous version was "preserved unchanged" — it must say the
    # state changed and the previous version is NOT intact. No cleanup
    # removal (rc 3), no source fallback, no PAM.
    setup_case_sandbox "pkg-auto-rc3-changed"
    local s="$CASE_SANDBOX"
    setup_prebuilt_fixture "$s" deb
    seed_deb_pkg "$s" "install ok installed" "1.94.10-1" "amd64"
    write_runner_header "$s"
    cat >> "$s/run.sh" << 'EOF'
DISTRO_FAMILY=debian
export STUB_DPKG_RC=1
export STUB_DPKG_EFFECT=unchanged
export STUB_APT_EFFECT=removed
export STUB_APT_RC=0
check_dmi_board() { return 0; }
check_cros_fp_device() { return 0; }
configure_udev_and_sleep_hook() { printf 'udev\n' >> "$SANDBOX/body.log"; }
configure_service_and_pam() { printf 'pam\n' >> "$SANDBOX/body.log"; }
install_fp_from_source() { printf 'source\n' >> "$SANDBOX/body.log"; }
INSTALL_MODE=auto
rc=0
_install_fp_body || rc=$?
printf '%s\n' "$rc" > "$SANDBOX/fn.rc"
EOF
    run_snippet "$s"

    assert_eq "1" "$(cat "$s/fn.rc" 2> /dev/null || echo MISSING)" "rc3 changed: body rc 1 (fail, no fallback)"
    assert_not_contains "preserved unchanged" "$(run_log "$s")" "rc3 changed: NO false preserved-unchanged claim"
    assert_contains "NOT intact" "$(run_log "$s")" "rc3 changed: changed-state guidance logged"
    assert_contains "current state is absent-clean" "$(run_log "$s")" "rc3 changed: current absent-clean state logged"
    assert_contains "1.94.10-1" "$(run_log "$s")" "rc3 changed: snapshot EVR logged"
    assert_not_contains "apt-get remove" "$(calls_log "$s")" "rc3 changed: NO cleanup removal attempted"
    assert_absent "$s/pkg.status" "rc3 changed: repair really removed the package files"
    assert_not_contains "source" "$(cat "$s/body.log")" "rc3 changed: source build NEVER invoked"
    assert_not_contains "pam" "$(cat "$s/body.log")" "rc3 changed: PAM configuration NEVER invoked"
    assert_not_contains "absence verified" "$(run_log "$s")" "rc3 changed: no verified-absence claim"
}

test_auto_post_manager_query_error_rc3() {
    # F2: the package-state query starts failing only AFTER the manager
    # install (marker created by the dpkg stub): verify and post queries
    # are unknown => rc 3, honest unknown-state guidance, no removal,
    # no source fallback, no PAM, and no preserved-unchanged claim.
    setup_case_sandbox "pkg-auto-postmgr-qerr"
    local s="$CASE_SANDBOX"
    setup_prebuilt_fixture "$s" deb
    seed_deb_pkg "$s" "install ok installed" "1.94.10-2" "amd64"
    write_runner_header "$s"
    cat >> "$s/run.sh" << 'EOF'
DISTRO_FAMILY=debian
export STUB_DPKG_RC=0
export STUB_DPKG_EFFECT=installed
export STUB_PKG_VERSION=1.94.10-2
export STUB_QUERY_ERROR_AFTER_MANAGER=1
check_dmi_board() { return 0; }
check_cros_fp_device() { return 0; }
configure_udev_and_sleep_hook() { printf 'udev\n' >> "$SANDBOX/body.log"; }
configure_service_and_pam() { printf 'pam\n' >> "$SANDBOX/body.log"; }
install_fp_from_source() { printf 'source\n' >> "$SANDBOX/body.log"; }
INSTALL_MODE=auto
rc=0
_install_fp_body || rc=$?
printf '%s\n' "$rc" > "$SANDBOX/fn.rc"
EOF
    run_snippet "$s"

    assert_eq "1" "$(cat "$s/fn.rc" 2> /dev/null || echo MISSING)" "post-manager qerr: body rc 1 (rc3, no fallback)"
    assert_contains "state query is unknown" "$(run_log "$s")" "post-manager qerr: unknown postcondition logged"
    assert_contains "current state unknown" "$(run_log "$s")" "post-manager qerr: unknown-state dispatch guidance logged"
    assert_not_contains "preserved unchanged" "$(run_log "$s")" "post-manager qerr: NO preserved-unchanged claim"
    assert_not_contains "apt-get remove" "$(calls_log "$s")" "post-manager qerr: NO removal attempted"
    assert_eq "install ok installed" "$(cat "$s/pkg.status" 2> /dev/null || echo MISSING)" "post-manager qerr: package status intact"
    assert_not_contains "source" "$(cat "$s/body.log")" "post-manager qerr: source build NEVER invoked"
    assert_not_contains "pam" "$(cat "$s/body.log")" "post-manager qerr: PAM configuration NEVER invoked"
    assert_not_contains "Prebuilt package installed successfully" "$(run_log "$s")" "post-manager qerr: no prebuilt success log"
}

# ---------------------------------------------------------------------------
# CLI surface
# ---------------------------------------------------------------------------

test_cli_surface() {
    local out=""
    out="$(bash "$REPO_ROOT/fingerprint/install-fingerprint.sh" --help 2>&1)"
    assert_contains "--clean-local-libfprint" "$out" "CLI: fingerprint --help lists --clean-local-libfprint"
    out="$(bash "$REPO_ROOT/setup.sh" --help 2>&1)"
    assert_contains "--clean-local-libfprint" "$out" "CLI: setup.sh --help lists --clean-local-libfprint"
    assert_contains "--clean-local-libfprint)" "$(cat "$REPO_ROOT/fingerprint/install-fingerprint.sh")" "CLI: fingerprint installer parses --clean-local-libfprint"
    assert_contains 'fp_args+=(--clean-local-libfprint)' "$(cat "$REPO_ROOT/setup.sh")" "CLI: setup.sh forwards --clean-local-libfprint to the fingerprint installer"
    assert_not_contains "sudo rm -f /usr/local" "$(cat "$REPO_ROOT/fingerprint/install-fingerprint.sh")" "#56 static: no unconditional rm -f of /usr/local remains"
    assert_not_contains "sudo rm -rf /usr/local" "$(cat "$REPO_ROOT/fingerprint/install-fingerprint.sh")" "#56 static: no unconditional rm -rf of /usr/local remains"
    assert_contains "CLEAN_LOCAL_LIBFPRINT=0" "$(cat "$REPO_ROOT/fingerprint/install-fingerprint.sh")" "CLI: installer resets CLEAN_LOCAL_LIBFPRINT unconditionally (CLI-only opt-in)"
    assert_not_contains 'CLEAN_LOCAL_LIBFPRINT="${CLEAN_LOCAL_LIBFPRINT' "$(cat "$REPO_ROOT/fingerprint/install-fingerprint.sh")" "CLI: installer does not default the opt-in from the environment"

    # Real CLI parse coverage: an unknown option exits 1 before dispatch, so
    # a clean dry-run proves both entrypoints accept (and setup.sh forwards)
    # --clean-local-libfprint. Dry-run is side-effect free by design.
    local cli_rc=0
    LOG_FILE="$SANDBOX_ROOT/cli.log" bash "$REPO_ROOT/fingerprint/install-fingerprint.sh" \
        --source --clean-local-libfprint --dry-run > "$SANDBOX_ROOT/cli-fp.out" 2>&1 || cli_rc=$?
    assert_eq "0" "$cli_rc" "CLI: installer --source --clean-local-libfprint --dry-run rc 0 (flag parsed)"
    cli_rc=0
    LOG_FILE="$SANDBOX_ROOT/cli.log" bash "$REPO_ROOT/setup.sh" \
        --source --clean-local-libfprint --dry-run > "$SANDBOX_ROOT/cli-setup.out" 2>&1 || cli_rc=$?
    assert_eq "0" "$cli_rc" "CLI: setup.sh --source --clean-local-libfprint --dry-run rc 0 (flag forwarded)"
    cli_rc=0
    LOG_FILE="$SANDBOX_ROOT/cli.log" bash "$REPO_ROOT/fingerprint/install-fingerprint.sh" \
        --clean-local-libfprint --source --dry-run > "$SANDBOX_ROOT/cli-fp-first.out" 2>&1 || cli_rc=$?
    assert_eq "0" "$cli_rc" "CLI: installer flag-first ordering rc 0"
    cli_rc=0
    LOG_FILE="$SANDBOX_ROOT/cli.log" bash "$REPO_ROOT/setup.sh" \
        --clean-local-libfprint --source --dry-run > "$SANDBOX_ROOT/cli-setup-first.out" 2>&1 || cli_rc=$?
    assert_eq "0" "$cli_rc" "CLI: setup.sh flag-first ordering rc 0"
    # Inapplicable mode: setup.sh warns (and resets) instead of forwarding.
    cli_rc=0
    LOG_FILE="$SANDBOX_ROOT/cli.log" bash "$REPO_ROOT/setup.sh" \
        --audio --clean-local-libfprint --dry-run > "$SANDBOX_ROOT/cli-setup-audio.out" 2>&1 || cli_rc=$?
    assert_eq "0" "$cli_rc" "CLI: setup.sh --audio --clean-local-libfprint --dry-run rc 0 (warn-and-ignore)"
    assert_contains "--clean-local-libfprint only applies with --fingerprint, --all, or --source; ignoring for mode 'audio'" \
        "$(cat "$SANDBOX_ROOT/cli-setup-audio.out")" "CLI: inapplicable-mode warn text"
}

# ---------------------------------------------------------------------------
# Run
# ---------------------------------------------------------------------------

test_source_refuses_without_optin
test_source_optin_ninja_failure_rollback_restores
test_source_optin_happy
test_source_no_conflicts_proceeds
test_source_invalid_plan_blocks_everything
test_source_driver_sync_failure
test_source_backup_failure_blocks_removal
test_source_removal_failure_blocks_ninja
test_source_tracked_conflict_missing_bound_backup_refuses
test_source_outside_symlink_conflict_warns
test_prebuilt_dep_failure
test_auto_apt_repair_removes_falls_back
test_auto_apt_repair_success_installs
test_auto_preserved_healthy_old_deb
test_auto_unexpected_prebuilt_rc_fails_closed
test_prebuilt_half_configured_rc2
test_prebuilt_version_mismatch_rc2
test_prebuilt_deb_happy
test_prebuilt_rpm_happy
test_prebuilt_rpm_not_installed_rc1_unchanged_absent
test_prebuilt_arch_happy_and_missing
test_auto_preserved_healthy_old_rpm
test_auto_preserved_healthy_old_arch
test_auto_absent_half_cleanup_removes_verified
test_auto_absent_half_cleanup_remove_fails
test_auto_absent_half_cleanup_query_error
test_auto_same_version_manager_fail_rc3
test_prebuilt_hold_accepted
test_auto_dep_failure_preserved_rc3
test_prebuilt_real_distro_apt_update_failure
test_prebuilt_only_rc2_cleanup_guidance
test_cleanup_direct_preserved_and_absent_skip
test_prebuilt_snapshot_unknown_rc3
test_prebuilt_rpm_tsv_seed_happy
test_auto_rc3_changed_state_not_preserved
test_auto_post_manager_query_error_rc3
test_cli_surface

printf 'fingerprint-install-test: %s passed, %s failed\n' "$PASS" "$FAIL"
[ "$FAIL" -eq 0 ]
