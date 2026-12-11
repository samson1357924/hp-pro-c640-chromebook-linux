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
            installed | half)
                if [ "${STUB_DPKG_EFFECT:-installed}" = "half" ]; then
                    printf 'install ok half-configured' > "${STUB_PKG_STATUS_FILE:?}"
                else
                    printf 'install ok installed' > "${STUB_PKG_STATUS_FILE:?}"
                fi
                printf '%s' "${STUB_PKG_VERSION:-1.94.10-2}" > "${STUB_PKG_VERSION_FILE:?}"
                ;;
            unchanged) : ;;
        esac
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
[ -f "${STUB_PKG_STATUS_FILE:?}" ] || exit 1
case "$*" in
    *Status*) cat "$STUB_PKG_STATUS_FILE" ;;
    *Version*) cat "${STUB_PKG_VERSION_FILE:?}" ;;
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
            removed) rm -f "${STUB_PKG_STATUS_FILE:?}" "${STUB_PKG_VERSION_FILE:?}" ;;
            installed)
                printf 'install ok installed' > "${STUB_PKG_STATUS_FILE:?}"
                printf '%s' "${STUB_PKG_VERSION:-1.94.10-2}" > "${STUB_PKG_VERSION_FILE:?}"
                ;;
            unchanged) : ;;
        esac
        exit "${STUB_APT_RC:-0}"
        ;;
    *remove*)
        if [ "${STUB_APT_REMOVE_EFFECT:-removed}" = "removed" ]; then
            rm -f "${STUB_PKG_STATUS_FILE:?}" "${STUB_PKG_VERSION_FILE:?}"
        fi
        exit "${STUB_APT_REMOVE_RC:-0}"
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
        exit "${STUB_DNF_RC:-0}"
        ;;
    *remove*)
        rm -f "${STUB_RPM_Q_FILE:?}"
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
        exit "${STUB_DNF_RC:-0}"
        ;;
    *remove*)
        rm -f "${STUB_RPM_Q_FILE:?}"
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
        if [ -f "${STUB_RPM_Q_FILE:?}" ]; then
            cat "$STUB_RPM_Q_FILE"
            exit 0
        fi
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
        exit "${STUB_PACMAN_RC:-0}"
        ;;
    *-R*)
        rm -f "${STUB_PACMAN_Q_FILE:?}"
        exit "${STUB_PACMAN_REMOVE_RC:-0}"
        ;;
    *-Q*)
        if [ -f "${STUB_PACMAN_Q_FILE:?}" ]; then
            cat "$STUB_PACMAN_Q_FILE"
            printf '\n'
            exit 0
        fi
        exit 1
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
    # $1 = sandbox; writes run.sh up to (and including) function overrides.
    local sandbox="$1"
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
export STUB_RPM_Q_FILE="$SANDBOX/rpm.q"
export STUB_PACMAN_Q_FILE="$SANDBOX/pacman.q"
cd "$SANDBOX"
source "$SANDBOX/install-fp-sandbox.sh"
# --clean-local-libfprint is CLI-only: opt-in snippets below assign the
# variable exactly as the installer's CLI parser does, never via inherited
# env (the installer resets it to 0 unconditionally at startup).
install_packages() {
    printf 'install_packages %s\n' "$*" >> "$STUB_CALL_LOG"
    return "${STUB_INSTALL_PACKAGES_RC:-0}"
}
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

# True iff the manifest's packages[] section records libfprint-crfpmoc
# ownership for the fingerprint component (#55).
manifest_package_record_ok() {
    python3 - "$1/manifest/install-manifest.json" << 'PY'
import json, sys
try:
    data = json.load(open(sys.argv[1]))
except Exception:
    sys.exit(1)
for p in data.get("packages", []) or []:
    if p.get("name") == "libfprint-crfpmoc" and p.get("component") == "fingerprint":
        sys.exit(0)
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
    # #55: a source install records NO package ownership.
    if manifest_package_record_ok "$s"; then
        fail "#55 source install: no package record may be written"
    else
        ok
    fi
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
    setup_case_sandbox "pkg-dep-fail"
    local s="$CASE_SANDBOX"
    setup_prebuilt_fixture "$s" deb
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
    assert_eq "1" "$(cat "$s/fn.rc" 2> /dev/null || echo MISSING)" "#60 dep failure: try rc 1 (not available, pre-mutation)"
    assert_not_contains "dpkg -i" "$(calls_log "$s")" "#60 dep failure: dpkg stub never invoked"
    assert_not_contains "apt-get install -f" "$(calls_log "$s")" "#60 dep failure: no repair attempted"
}

test_auto_rc2_apt_repair_removes_package() {
    # (a) dpkg -i fails, apt-get install -f "succeeds" by removing the
    # package -> rc 2, cleanup attempted, NO source fallback, NO PAM, no
    # success log.
    setup_case_sandbox "pkg-auto-rc2"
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

    assert_eq "1" "$(cat "$s/fn.rc" 2> /dev/null || echo MISSING)" "#60 auto rc2: body rc 1 (fail, no fallback)"
    assert_contains "apt-get remove" "$(calls_log "$s")" "#60 auto rc2: cleanup apt-get remove attempted"
    assert_not_contains "source" "$(cat "$s/body.log")" "#60 auto rc2: source build NEVER invoked"
    assert_not_contains "pam" "$(cat "$s/body.log")" "#60 auto rc2: PAM configuration NEVER invoked"
    assert_not_contains "Prebuilt package installed successfully" "$(run_log "$s")" "#60 auto rc2: no prebuilt success log"
    assert_not_contains "Fingerprint setup completed successfully" "$(run_log "$s")" "#60 auto rc2: no final success banner"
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

test_auto_rc2_cleanup_failure_still_no_fallback() {
    # Version mismatch -> rc 2; cleanup removal leaves the package recorded
    # installed, so cleanup cannot verify a clean state. Auto mode must
    # still fail with instructions: no source fallback, no PAM, no success.
    setup_case_sandbox "pkg-auto-rc2-cleanup-fail"
    local s="$CASE_SANDBOX"
    setup_prebuilt_fixture "$s" deb
    write_runner_header "$s"
    cat >> "$s/run.sh" << 'EOF'
DISTRO_FAMILY=debian
export STUB_DPKG_RC=0
export STUB_DPKG_EFFECT=installed
export STUB_PKG_VERSION=1.94.10-1
export STUB_APT_REMOVE_EFFECT=unchanged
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

    assert_eq "1" "$(cat "$s/fn.rc" 2> /dev/null || echo MISSING)" "#60 auto rc2 cleanup-fail: body rc 1 (fail, no fallback)"
    assert_contains "apt-get remove" "$(calls_log "$s")" "#60 auto rc2 cleanup-fail: cleanup attempted"
    assert_contains "cleanup could not verify a clean package state" "$(run_log "$s")" "#60 auto rc2 cleanup-fail: instructions logged"
    assert_not_contains "source" "$(cat "$s/body.log")" "#60 auto rc2 cleanup-fail: source build NEVER invoked"
    assert_not_contains "pam" "$(cat "$s/body.log")" "#60 auto rc2 cleanup-fail: PAM configuration NEVER invoked"
}

test_auto_unexpected_prebuilt_rc_fails_closed() {
    # A#7a: an rc outside the documented 0/1/2 contract must fail closed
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
    # #55: the postcondition-verified install records real package ownership.
    if manifest_package_record_ok "$s"; then
        ok
    else
        fail "#55 happy deb: packages[] must contain libfprint-crfpmoc/fingerprint"
    fi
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
    if manifest_package_record_ok "$s"; then
        ok
    else
        fail "#55 happy rpm: packages[] must contain libfprint-crfpmoc/fingerprint"
    fi
}

test_prebuilt_rpm_not_installed_rc2() {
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

    assert_eq "2" "$(cat "$s/fn.rc" 2> /dev/null || echo MISSING)" "#60 rpm manager ok but not recorded: rc 2"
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
    if manifest_package_record_ok "$s"; then
        ok
    else
        fail "#55 happy arch: packages[] must contain libfprint-crfpmoc/fingerprint"
    fi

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
    assert_eq "2" "$(cat "$s/fn.rc" 2> /dev/null || echo MISSING)" "#60 arch manager ok but not recorded: rc 2"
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
test_auto_rc2_apt_repair_removes_package
test_auto_apt_repair_success_installs
test_auto_rc2_cleanup_failure_still_no_fallback
test_auto_unexpected_prebuilt_rc_fails_closed
test_prebuilt_half_configured_rc2
test_prebuilt_version_mismatch_rc2
test_prebuilt_deb_happy
test_prebuilt_rpm_happy
test_prebuilt_rpm_not_installed_rc2
test_prebuilt_arch_happy_and_missing
test_cli_surface

printf 'fingerprint-install-test: %s passed, %s failed\n' "$PASS" "$FAIL"
[ "$FAIL" -eq 0 ]
