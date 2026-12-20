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
SKIP=0

fail() {
    echo "FAIL: $1"
    FAIL=$((FAIL + 1))
}

ok() {
    PASS=$((PASS + 1))
}

skip() {
    # $1 = reason text after "SKIP: ". Probe-gated cases only; not a pass.
    echo "SKIP: $1"
    SKIP=$((SKIP + 1))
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
    # $SANDBOX/usrlocal (same technique as tests/rollback-test.sh), and
    # the literal /proc/self/mountinfo rewritten to the sandbox fixture
    # (snapshot taken in setup_case_sandbox; mount cases overwrite it).
    # Real-mount cases set FP_NO_MOUNTINFO_REWRITE=1 before
    # setup_case_sandbox so the copy reads the live mountinfo of its
    # mount namespace instead; the production file is never rewritten.
    local sandbox="$1"
    if [ "${FP_NO_MOUNTINFO_REWRITE:-0}" = "1" ]; then
        sed \
            -e "s|^SCRIPT_DIR=.*|SCRIPT_DIR=\"$sandbox/fingerprint\"|" \
            -e "s|^ROOT_DIR=.*|ROOT_DIR=\"$REPO_ROOT\"|" \
            -e "s|/usr/local|$sandbox/usrlocal|g" \
            -e "s|/var/lib/fprint/crfpmoc.key|$sandbox/fp/crfpmoc.key|g" \
            -e '/^ACTION=/,$d' \
            "$REPO_ROOT/fingerprint/install-fingerprint.sh" > "$sandbox/install-fp-sandbox.sh"
    else
        sed \
            -e "s|^SCRIPT_DIR=.*|SCRIPT_DIR=\"$sandbox/fingerprint\"|" \
            -e "s|^ROOT_DIR=.*|ROOT_DIR=\"$REPO_ROOT\"|" \
            -e "s|/usr/local|$sandbox/usrlocal|g" \
            -e "s|/var/lib/fprint/crfpmoc.key|$sandbox/fp/crfpmoc.key|g" \
            -e "s|/proc/self/mountinfo|$sandbox/mountinfo.fixture|g" \
            -e '/^ACTION=/,$d' \
            "$REPO_ROOT/fingerprint/install-fingerprint.sh" > "$sandbox/install-fp-sandbox.sh"
    fi
}

write_stubs() {
    # $1 = sandbox. Stubs log to $STUB_CALL_LOG and are env-driven so each
    # case picks its failure mode without rewriting the stub dir.
    # Phase 1 (#60) extensions, all backward-compatible with existing seeds:
    #   dpkg-query: one-call Status/Version/Architecture TSV form, hold
    #     status, forced rc/stderr/stdout (STUB_DPKG_QUERY_RC/_ERR/_OUT),
    #     and post-manager query-error marker (see below); missing status
    #     file exits 1 with the real "no packages found matching" stderr.
    #   dpkg -i: effects installed|half|hold|unchanged|removed (removed
    #     deletes the pkg state files, like the apt-get removed effect).
    #     The version/arch it records are STUB_DPKG_EFFECT_VERSION /
    #     STUB_DPKG_EFFECT_ARCH when set (empty counts as unset),
    #     falling back to STUB_PKG_VERSION / STUB_PKG_ARCH, then to
    #     1.94.10-2 / amd64 — decoupled from the apt-get stub so a
    #     post-dpkg observation D can carry a wrong identity while the
    #     apt repair still records the desired one (R72-05).
    #   rpm -q --queryformat: emits name/epoch/version/release/arch TSV from
    #     rpm.q; a legacy plain "name-ver-rel.arch" seed is parsed into
    #     fields, a TSV seed is passed through. Absent exits 1 with the
    #     "is not installed" line on STDOUT (real RPMLOG_NOTICE routing,
    #     R72-04), stderr empty. Forced via STUB_RPM_Q_RC/_ERR/_OUT.
    #   pacman -Qi (installed query) / -Q (legacy bare query): absent
    #     exits 1 with "was not found" stderr; forced -Qi/-Q via
    #     STUB_PACMAN_Q_RC/_ERR/_OUT (and *_POST marker variants). -Qi
    #     emits padded Name/Version/Architecture lines parsed from
    #     pacman.q + pacman.arch (default arch x86_64). Remove effects
    #     via *_REMOVE_EFFECT.
    #   Forced *_OUT vars are emitted to stdout independently of *_ERR
    #   (stderr) in the forced branch; *_OUT_POST / *_ERR_POST /
    #   *_RC_POST do the same in the query-error-marker branch.
    #   Precedence: forced RC > marker > seed file > default-absent
    #   (in the dpkg-query stub, the STUB_DPKG_QUERY_FAIL_ON_CALL hook
    #   runs above all of these).
    #   apt-get: update rc (STUB_APT_UPDATE_RC), regular install rc
    #     (STUB_APT_INSTALL_RC), remove effects removed|unchanged|half|
    #     config-files (STUB_APT_REMOVE_EFFECT).
    #   R73-05 simulate plans (apt -s / dnf --assumeno / zypper
    #     --dry-run, matched BEFORE *remove* in each stub, never
    #     mutating): STUB_<MGR>_PLAN_EFFECT=only-target|extra|unknown|
    #     malformed (+STUB_<MGR>_PLAN_RC override), default only-target.
    #     STUB_APT_SIM_STDERR=warning|junk emits the apt stable-CLI
    #     WARNING line (or an unknown line) on simulate stderr.
    #   R2-P2 dependency-transaction effects (install_packages override
    #     in write_runner_header; env-gated, applied BEFORE the forced
    #     STUB_INSTALL_PACKAGES_RC return so effect + rc 1 models a
    #     changed-then-failed dependency transaction):
    #     STUB_DEP_EFFECT_DEB_VERSION (+STUB_DEP_EFFECT_DEB_STATUS,
    #     default "install ok installed", +STUB_DEP_EFFECT_DEB_ARCH,
    #     default amd64) writes pkg.status/.version/.arch;
    #     STUB_DEP_EFFECT_RPM_Q writes rpm.q verbatim;
    #     STUB_DEP_EFFECT_PACMAN_VERSION writes pacman.q only (-Qi stub
    #     defaults arch to x86_64 without a pacman.arch seed).
    #   Query-error-after-manager/remove: manager stubs touch
    #     $STUB_SANDBOX/query-error.marker when STUB_QUERY_ERROR_AFTER_MANAGER
    #     / _AFTER_REMOVE is 1; query stubs then fail with a non-absent
    #     error (STUB_DPKG_QUERY_RC_POST/_ERR_POST/_OUT_POST,
    #     STUB_RPM_Q_RC_POST/_ERR_POST/_OUT_POST,
    #     STUB_PACMAN_Q_RC_POST/_ERR_POST/_OUT_POST), simulating a database error
    #     that appears only after the install/remove attempt.
    #   Phase 3 (#60 candidate metadata, R72-05.2/.4): dpkg-deb / rpm -qp /
    #     pacman -Qip stubs derive candidate metadata from the BASENAME
    #     (a well-formed package whose internal metadata matches its name,
    #     so name-seeded fixtures stay valid) unless overridden:
    #     STUB_META_NAME / STUB_META_VERSION / STUB_META_RELEASE /
    #     STUB_META_EPOCH / STUB_META_ARCH force fields,
    #     STUB_META_BAD_BASENAME_SUBSTR forces a wrong Name for candidates
    #     whose basename contains the substring (remote/local -2 vs -1),
    #     and STUB_METADATA_RC (unified, all three tools) forces a
    #     metadata-tool failure rc. curl/wget stubs serve a non-empty
    #     download (STUB_CURL_RC / STUB_WGET_RC force failure;
    #     STUB_CURL_SIGNAL=INT|TERM signals the parent shell first,
    #     recording the target in $STUB_SANDBOX/curl-target.txt).
    #   Phase 4b hooks (all sandbox-confined, env-gated, once-only where
    #   stated): ninja build creates STUB_NINJA_BUILD_CREATE_FILE on a
    #   non-install call; cp parent-swap (STUB_CP_MUTATE_PARENT_BASENAME +
    #   _PARENT_TARGET symlinks the source dirname to TARGET after its
    #   backup) and cp append (STUB_CP_MUTATE_APPEND_BASENAME appends bytes
    #   in place after backup); R2-P5 cp hooks (all once-only via
    #   marker files in $STUB_SANDBOX): same-size in-place rewrite
    #   (STUB_CP_MUTATE_SAMESIZE_BASENAME), nested same-size rewrite
    #   (STUB_CP_MUTATE_NESTED_BASENAME + _INNER), dir-add
    #   (STUB_CP_MUTATE_DIR_ADD_BASENAME + _NAME), and symlink retarget
    #   (STUB_CP_MUTATE_SYMLINK_BASENAME + _TARGET); R72-13 mountinfo
    #   hook (STUB_CP_MUTATE_MOUNTINFO_BASENAME + _LINE appends a line
    #   to the sandbox mountinfo fixture after backup); staging-time
    #   late-conflict hook (STUB_CP_CREATE_ON_BACKUP_BASENAME +
    #   STUB_CP_CREATE_FILE (+_CONTENT) creates the file after a
    #   successful cp -a of the named source basename, exactly once);
    #   alias-retarget hook (R72-17A,
    #   STUB_CP_RETARGET_ALIAS_ON_BACKUP_BASENAME +
    #   STUB_CP_RETARGET_ALIAS_PATH + STUB_CP_RETARGET_ALIAS_TARGET
    #   repoints the ALIAS_PATH symlink at ALIAS_TARGET via ln -sfn
    #   after a successful cp -a of the named source basename, exactly
    #   once via $STUB_SANDBOX/cp-retarget-alias.done);
    #   torn-backup dest hook (R72-14, STUB_CP_MUTATE_BACKUP_DEST_BASENAME
    #   same-size X-fills the backup DEST ($3) after a successful
    #   cp -a of the named source — the torn copy itself, unlike the
    #   source hooks above which mutate $2; once-only via
    #   $STUB_SANDBOX/cp-mutate-backup-dest.done, delete that marker to
    #   re-arm for a retry run); rm recreate hook (R72-16,
    #   STUB_RM_RECREATE_ON_BASENAME + STUB_RM_RECREATE_FILE (+_CONTENT)
    #   recreates STUB_RM_RECREATE_FILE after a successful sudo rm of
    #   the named usrlocal basename, exactly once via
    #   $STUB_SANDBOX/rm-recreate.done); sha256sum fail-once hook
    #   (STUB_SHA256SUM_FAIL_BACKUP_ONCE=1 fails once when an argument
    #   path is under $STUB_SANDBOX/backups/, marker
    #   $STUB_SANDBOX/sha256sum-fail-backup-once.done, delete to re-arm;
    #   every other call passes through to /usr/bin/sha256sum);
    #   dpkg-query fails
    #   call N (STUB_DPKG_QUERY_
    #   FAIL_ON_CALL, counting only TSV queries in
    #   $STUB_SANDBOX/dpkg-query.counter) with a transient non-absent
    #   error; the sed stub fails only the targeted meson.build crfpmoc
    #   patch (STUB_SED_RC) and otherwise passes through to /usr/bin/sed;
    #   the git stub records the clone target (git-clone-target.txt),
    #   optionally copies STUB_GIT_CLONE_TEMPLATE into it, and forces rc
    #   via STUB_GIT_RC; meson STUB_MESON_FAKE_SETUP=1 materializes
    #   build/build.ninja + a valid install plan on a successful setup
    #   (a real meson would), STUB_MESON_RC forces failure before that.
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
if [ "${1:-}" = "rm" ] && [ -n "${STUB_RM_FAIL_BASENAME:-}" ]; then
    _last=""
    for _a in "$@"; do _last="$_a"; done
    if [ "${_last##*/}" = "$STUB_RM_FAIL_BASENAME" ]; then exit 1; fi
fi
if [ "${1:-}" = "rm" ] && [ -n "${STUB_RM_RECREATE_ON_BASENAME:-}" ] \
    && [ -n "${STUB_RM_RECREATE_FILE:-}" ] && [ -n "${STUB_SANDBOX:-}" ] \
    && [ ! -e "$STUB_SANDBOX/rm-recreate.done" ]; then
    _rm_last=""; for _a in "$@"; do _rm_last="$_a"; done
    case "$_rm_last" in "$STUB_SANDBOX"/usrlocal/*)
        if [ "${_rm_last##*/}" = "$STUB_RM_RECREATE_ON_BASENAME" ]; then
            /usr/bin/rm "${@:2}"; _rm_rc=$?
            if [ "$_rm_rc" -eq 0 ]; then
                : > "$STUB_SANDBOX/rm-recreate.done"
                mkdir -p -- "$(dirname -- "$STUB_RM_RECREATE_FILE")"
                printf '%s\n' "${STUB_RM_RECREATE_CONTENT:-RECREATED-DURING-CLEANUP}" > "$STUB_RM_RECREATE_FILE"
            fi
            exit "$_rm_rc"
        fi ;; esac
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
if [ "${1:-}" = "-a" ] && [ -n "${STUB_CP_BACKUP_FAIL_BASENAME:-}" ] && [ -n "${2:-}" ]; then
    if [ "${2##*/}" = "$STUB_CP_BACKUP_FAIL_BASENAME" ]; then exit 1; fi
fi
/usr/bin/cp "$@"
_cp_rc=$?
# TOCTOU hook (Phase 2): after a successful backup cp of the named
# source basename, replace the source file (new inode) exactly once, so
# the installer's captured identity no longer matches at removal time.
if [ "$_cp_rc" -eq 0 ] && [ "${1:-}" = "-a" ] && [ -n "${STUB_CP_MUTATE_SOURCE_BASENAME:-}" ] \
    && [ -n "${2:-}" ] && [ "${2##*/}" = "$STUB_CP_MUTATE_SOURCE_BASENAME" ] \
    && [ -n "${STUB_SANDBOX:-}" ] && [ ! -e "$STUB_SANDBOX/cp-mutate.done" ]; then
    : > "$STUB_SANDBOX/cp-mutate.done"
    rm -f -- "$2"
    printf 'MUTATED-AFTER-BACKUP\n' > "$2"
fi
# TOCTOU parent-swap hook (Phase 4b): after a successful backup cp of
# the named source basename, rename dirname(source) aside inside the
# sandbox and symlink STUB_CP_MUTATE_PARENT_TARGET into its place
# (exactly once), so _backup_conflict_verified's under-lock
# canonical-parent check (against the parent captured in the backup
# loop) must abort at the backup stage instead of removing through
# the swapped parent.
if [ "$_cp_rc" -eq 0 ] && [ "${1:-}" = "-a" ] && [ -n "${STUB_CP_MUTATE_PARENT_BASENAME:-}" ] \
    && [ -n "${STUB_CP_MUTATE_PARENT_TARGET:-}" ] \
    && [ -n "${2:-}" ] && [ "${2##*/}" = "$STUB_CP_MUTATE_PARENT_BASENAME" ] \
    && [ -n "${STUB_SANDBOX:-}" ] && [ ! -e "$STUB_SANDBOX/cp-mutate-parent.done" ]; then
    : > "$STUB_SANDBOX/cp-mutate-parent.done"
    _cp_parent="$(dirname -- "$2")"
    mv -- "$_cp_parent" "$STUB_SANDBOX/cp-mutate-parent-aside"
    ln -s -- "$STUB_CP_MUTATE_PARENT_TARGET" "$_cp_parent"
fi
# TOCTOU append hook (Phase 4b): after a successful backup cp of the
# named basename, append bytes in place (same inode), so only the size
# component of the captured identity differs at removal time.
if [ "$_cp_rc" -eq 0 ] && [ "${1:-}" = "-a" ] && [ -n "${STUB_CP_MUTATE_APPEND_BASENAME:-}" ] \
    && [ -n "${2:-}" ] && [ "${2##*/}" = "$STUB_CP_MUTATE_APPEND_BASENAME" ] \
    && [ -n "${STUB_SANDBOX:-}" ] && [ ! -e "$STUB_SANDBOX/cp-append.done" ]; then
    : > "$STUB_SANDBOX/cp-append.done"
    printf 'APPENDED-AFTER-BACKUP\n' >> "$2"
fi
# TOCTOU same-size hook (R2-P5): after a successful backup cp of the
# named basename, rewrite the source in place with different bytes of
# exactly the same size (same inode, redirection truncates in place),
# so only the content hash (and mtime) of the captured identity differ.
if [ "$_cp_rc" -eq 0 ] && [ "${1:-}" = "-a" ] && [ -n "${STUB_CP_MUTATE_SAMESIZE_BASENAME:-}" ] \
    && [ -n "${2:-}" ] && [ "${2##*/}" = "$STUB_CP_MUTATE_SAMESIZE_BASENAME" ] \
    && [ -n "${STUB_SANDBOX:-}" ] && [ ! -e "$STUB_SANDBOX/cp-mutate-samesize.done" ]; then
    : > "$STUB_SANDBOX/cp-mutate-samesize.done"
    _cp_sz="$(stat -c %s -- "$2")"
    head -c "$_cp_sz" /dev/zero | tr '\0' 'X' > "$2"
fi
# TOCTOU nested same-size hook (R2-P5): after a successful backup cp of
# a directory whose basename matches, rewrite "$2/$INNER" in place
# with same-size different bytes (same inode), so only the directory
# manifest's content hash for that entry differs.
if [ "$_cp_rc" -eq 0 ] && [ "${1:-}" = "-a" ] && [ -n "${STUB_CP_MUTATE_NESTED_BASENAME:-}" ] \
    && [ -n "${STUB_CP_MUTATE_NESTED_INNER:-}" ] \
    && [ -n "${2:-}" ] && [ "${2##*/}" = "$STUB_CP_MUTATE_NESTED_BASENAME" ] \
    && [ -n "${STUB_SANDBOX:-}" ] && [ ! -e "$STUB_SANDBOX/cp-mutate-nested.done" ]; then
    : > "$STUB_SANDBOX/cp-mutate-nested.done"
    _cp_sz="$(stat -c %s -- "$2/$STUB_CP_MUTATE_NESTED_INNER")"
    head -c "$_cp_sz" /dev/zero | tr '\0' 'X' > "$2/$STUB_CP_MUTATE_NESTED_INNER"
fi
# TOCTOU dir-add hook (R2-P5): after a successful backup cp of a
# directory whose basename matches, create a new file "$2/$NAME"
# inside the source directory, so the source manifest gains an entry
# the backup copy does not have.
if [ "$_cp_rc" -eq 0 ] && [ "${1:-}" = "-a" ] && [ -n "${STUB_CP_MUTATE_DIR_ADD_BASENAME:-}" ] \
    && [ -n "${STUB_CP_MUTATE_DIR_ADD_NAME:-}" ] \
    && [ -n "${2:-}" ] && [ "${2##*/}" = "$STUB_CP_MUTATE_DIR_ADD_BASENAME" ] \
    && [ -n "${STUB_SANDBOX:-}" ] && [ ! -e "$STUB_SANDBOX/cp-mutate-dir-add.done" ]; then
    : > "$STUB_SANDBOX/cp-mutate-dir-add.done"
    printf 'ADDED-AFTER-BACKUP\n' > "$2/$STUB_CP_MUTATE_DIR_ADD_NAME"
fi
# TOCTOU symlink-retarget hook (R2-P5): after a successful backup cp
# of the named symlink basename, replace the link with one pointing at
# STUB_CP_MUTATE_SYMLINK_TARGET (tests supply a same-length target, so
# link size is unchanged and only the target hash differs).
if [ "$_cp_rc" -eq 0 ] && [ "${1:-}" = "-a" ] && [ -n "${STUB_CP_MUTATE_SYMLINK_BASENAME:-}" ] \
    && [ -n "${STUB_CP_MUTATE_SYMLINK_TARGET:-}" ] \
    && [ -n "${2:-}" ] && [ "${2##*/}" = "$STUB_CP_MUTATE_SYMLINK_BASENAME" ] \
    && [ -n "${STUB_SANDBOX:-}" ] && [ ! -e "$STUB_SANDBOX/cp-mutate-symlink.done" ]; then
    : > "$STUB_SANDBOX/cp-mutate-symlink.done"
    rm -f -- "$2"
    ln -s -- "$STUB_CP_MUTATE_SYMLINK_TARGET" "$2"
fi
# TOCTOU mountinfo hook (R72-13 P1): after a successful backup cp of
# the named source basename, append STUB_CP_MUTATE_MOUNTINFO_LINE to
# the sandbox mountinfo fixture (exactly once), so the removal-time
# mount-boundary recheck must abort before any rm.
if [ "$_cp_rc" -eq 0 ] && [ "${1:-}" = "-a" ] && [ -n "${STUB_CP_MUTATE_MOUNTINFO_BASENAME:-}" ] \
    && [ -n "${STUB_CP_MUTATE_MOUNTINFO_LINE:-}" ] \
    && [ -n "${2:-}" ] && [ "${2##*/}" = "$STUB_CP_MUTATE_MOUNTINFO_BASENAME" ] \
    && [ -n "${STUB_SANDBOX:-}" ] && [ ! -e "$STUB_SANDBOX/cp-mutate-mountinfo.done" ]; then
    : > "$STUB_SANDBOX/cp-mutate-mountinfo.done"
    printf '%s\n' "$STUB_CP_MUTATE_MOUNTINFO_LINE" >> "$STUB_SANDBOX/mountinfo.fixture"
fi
# Torn-backup dest hook (R72-14): after a successful backup cp of the
# named source basename, same-size X-fill the backup DEST ($3) in place
# (the torn copy itself; source hooks above mutate $2). Exactly once via
# $STUB_SANDBOX/cp-mutate-backup-dest.done — delete that marker to
# re-arm the hook for a retry run.
if [ "$_cp_rc" -eq 0 ] && [ "${1:-}" = "-a" ] && [ -n "${STUB_CP_MUTATE_BACKUP_DEST_BASENAME:-}" ] \
    && [ -n "${2:-}" ] && [ "${2##*/}" = "$STUB_CP_MUTATE_BACKUP_DEST_BASENAME" ] \
    && [ -n "${3:-}" ] && [ -n "${STUB_SANDBOX:-}" ] && [ ! -e "$STUB_SANDBOX/cp-mutate-backup-dest.done" ]; then
    : > "$STUB_SANDBOX/cp-mutate-backup-dest.done"
    _cp_sz="$(stat -c %s -- "$3")"
    head -c "$_cp_sz" /dev/zero | tr '\0' 'X' > "$3"
fi
# Late-conflict-during-staging hook (R72-08 P3): after a successful
# cp -a of the named source basename, create STUB_CP_CREATE_FILE
# exactly once. Meson plan staging backs up an existing plan dest via
# backup_file -> sudo cp -a, so naming that dest's basename creates
# the conflict deterministically DURING staging (after the late
# preflight snapshot, before cleanup), for the after-staging
# revalidation to refuse.
if [ "$_cp_rc" -eq 0 ] && [ "${1:-}" = "-a" ] && [ -n "${STUB_CP_CREATE_ON_BACKUP_BASENAME:-}" ] \
    && [ -n "${STUB_CP_CREATE_FILE:-}" ] \
    && [ -n "${2:-}" ] && [ "${2##*/}" = "$STUB_CP_CREATE_ON_BACKUP_BASENAME" ] \
    && [ -n "${STUB_SANDBOX:-}" ] && [ ! -e "$STUB_SANDBOX/cp-create-late.done" ]; then
    : > "$STUB_SANDBOX/cp-create-late.done"
    printf '%s\n' "${STUB_CP_CREATE_CONTENT:-CREATED-DURING-STAGING}" > "$STUB_CP_CREATE_FILE"
fi
# Alias-retarget hook (R72-17A): after a successful backup cp -a of the
# named source basename, repoint STUB_CP_RETARGET_ALIAS_PATH at
# STUB_CP_RETARGET_ALIAS_TARGET exactly once, so a staged plan dest
# named through that parent alias must refuse at validate-staged --
# ninja would otherwise write through the retargeted alias to a victim
# path the staged entries (recorded at the pre-retarget canonical cand)
# never claimed. Env-unset: byte-identical fallthrough (no-op).
if [ "$_cp_rc" -eq 0 ] && [ "${1:-}" = "-a" ] && [ -n "${STUB_CP_RETARGET_ALIAS_ON_BACKUP_BASENAME:-}" ] \
    && [ -n "${STUB_CP_RETARGET_ALIAS_PATH:-}" ] && [ -n "${STUB_CP_RETARGET_ALIAS_TARGET:-}" ] \
    && [ -n "${2:-}" ] && [ "${2##*/}" = "$STUB_CP_RETARGET_ALIAS_ON_BACKUP_BASENAME" ] \
    && [ -n "${STUB_SANDBOX:-}" ] && [ ! -e "$STUB_SANDBOX/cp-retarget-alias.done" ]; then
    : > "$STUB_SANDBOX/cp-retarget-alias.done"
    ln -sfn -- "$STUB_CP_RETARGET_ALIAS_TARGET" "$STUB_CP_RETARGET_ALIAS_PATH"
fi
exit "$_cp_rc"
EOF

    cat > "$stub/meson" << 'EOF'
#!/usr/bin/env bash
printf 'meson %s\n' "$*" >> "${STUB_CALL_LOG:?STUB_CALL_LOG unset}"
_meson_rc="${STUB_MESON_RC:-0}"
# Fake-setup hook (Phase 4b): on a successful setup, materialize the
# build.ninja + install plan a real meson setup would create (needed
# by the fresh-setup branch, which rm -rf's any stale build dir first).
# A forced meson failure exits before creating anything.
if [ "$_meson_rc" -eq 0 ] && [ "${STUB_MESON_FAKE_SETUP:-0}" = "1" ] && [ -n "${STUB_SANDBOX:-}" ]; then
    mkdir -p build/meson-info
    : > build/build.ninja
    printf '{"libfprint.so": "%s/usr/lib/libfprint-2.so.2", "fprint.h": "%s/usr/include/libfprint-2/fprint.h"}\n' \
        "$STUB_SANDBOX" "$STUB_SANDBOX" > build/meson-info/intro-installed.json
fi
exit "$_meson_rc"
EOF

    cat > "$stub/ninja" << 'EOF'
#!/usr/bin/env bash
printf 'ninja %s\n' "$*" >> "${STUB_CALL_LOG:?STUB_CALL_LOG unset}"
case " $* " in
    *" install "*)
        : > "${STUB_NINJA_INSTALL_MARKER:?STUB_NINJA_INSTALL_MARKER unset}"
        # Partial-deploy hook: materialize the fixture install-plan
        # dests before exiting (models a failed install that deployed
        # files, so the lib classify commit records them).
        if [ "${STUB_NINJA_INSTALL_WRITE_DESTS:-0}" = "1" ] && [ -n "${STUB_SANDBOX:-}" ]; then
            mkdir -p "$STUB_SANDBOX/usr/lib" "$STUB_SANDBOX/usr/include/libfprint-2"
            printf 'INSTALLED-BY-NINJA-STUB\n' > "$STUB_SANDBOX/usr/lib/libfprint-2.so.2"
            printf 'INSTALLED-BY-NINJA-STUB\n' > "$STUB_SANDBOX/usr/include/libfprint-2/fprint.h"
        fi
        exit "${STUB_NINJA_INSTALL_RC:-0}"
        ;;
esac
# Build-time creation hook (Phase 4b): a non-install ninja call creates
# STUB_NINJA_BUILD_CREATE_FILE once (parent dir pre-created by the
# fixture), simulating a conflict appearing during the build.
if [ -n "${STUB_NINJA_BUILD_CREATE_FILE:-}" ] && [ ! -e "$STUB_NINJA_BUILD_CREATE_FILE" ]; then
    printf 'CREATED-BY-NINJA-STUB\n' > "$STUB_NINJA_BUILD_CREATE_FILE"
fi
exit "${STUB_NINJA_BUILD_RC:-0}"
EOF

    cat > "$stub/git" << 'EOF'
#!/usr/bin/env bash
printf 'git %s\n' "$*" >> "${STUB_CALL_LOG:?STUB_CALL_LOG unset}"
if [ "${1:-}" = "clone" ]; then
    _git_last=""
    for _git_a in "$@"; do _git_last="$_git_a"; done
    if [ -n "${STUB_SANDBOX:-}" ]; then
        printf '%s' "$_git_last" > "$STUB_SANDBOX/git-clone-target.txt"
    fi
    if [ -n "${STUB_GIT_CLONE_TEMPLATE:-}" ] && [ -d "$STUB_GIT_CLONE_TEMPLATE" ]; then
        mkdir -p "$_git_last"
        /usr/bin/cp -a "$STUB_GIT_CLONE_TEMPLATE/." "$_git_last/"
    fi
fi
exit "${STUB_GIT_RC:-0}"
EOF

    cat > "$stub/sed" << 'EOF'
#!/usr/bin/env bash
printf 'sed %s\n' "$*" >> "${STUB_CALL_LOG:?STUB_CALL_LOG unset}"
# Targeted failure only for the installer's meson.build crfpmoc patch
# (sed -i + crfpmoc + meson.build); every other invocation passes
# through to the real sed unchanged.
case "$*" in
    *"-i "*crfpmoc*meson.build*)
        if [ -n "${STUB_SED_RC:-}" ]; then
            exit "$STUB_SED_RC"
        fi
        ;;
esac
exec /usr/bin/sed "$@"
EOF

    cat > "$stub/sha256sum" << 'EOF'
#!/usr/bin/env bash
printf 'sha256sum %s\n' "$*" >> "${STUB_CALL_LOG:?STUB_CALL_LOG unset}"
# Fail-once hook (R72-14): with STUB_SHA256SUM_FAIL_BACKUP_ONCE=1, the
# first call carrying an argument path under $STUB_SANDBOX/backups/
# fails (marker $STUB_SANDBOX/sha256sum-fail-backup-once.done; delete
# the marker to re-arm). Every other call passes through unchanged.
if [ "${STUB_SHA256SUM_FAIL_BACKUP_ONCE:-0}" = "1" ] && [ -n "${STUB_SANDBOX:-}" ] \
    && [ ! -e "$STUB_SANDBOX/sha256sum-fail-backup-once.done" ]; then
    for _sha_a in "$@"; do
        case "$_sha_a" in
            *"$STUB_SANDBOX/backups/"*)
                : > "$STUB_SANDBOX/sha256sum-fail-backup-once.done"
                exit 1
                ;;
        esac
    done
fi
exec /usr/bin/sha256sum "$@"
EOF

    cat > "$stub/ldconfig" << 'EOF'
#!/usr/bin/env bash
printf 'ldconfig %s\n' "$*" >> "${STUB_CALL_LOG:?STUB_CALL_LOG unset}"
exit "${STUB_LDCONFIG_RC:-0}"
EOF

    cat > "$stub/systemctl" << 'EOF'
#!/usr/bin/env bash
printf 'systemctl %s\n' "$*" >> "${STUB_CALL_LOG:?STUB_CALL_LOG unset}"
case "$*" in
    *daemon-reload*) exit "${STUB_DAEMON_RELOAD_RC:-0}" ;;
    *restart*) exit "${STUB_SYSTEMCTL_RESTART_RC:-0}" ;;
esac
exit 0
EOF

    cat > "$stub/fprintd-list" << 'EOF'
#!/usr/bin/env bash
printf 'fprintd-list %s\n' "$*" >> "${STUB_CALL_LOG:?STUB_CALL_LOG unset}"
exit "${STUB_FPRINTD_LIST_RC:-0}"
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
                printf '%s' "${STUB_DPKG_EFFECT_VERSION:-${STUB_PKG_VERSION:-1.94.10-2}}" > "${STUB_PKG_VERSION_FILE:?}"
                if [ -n "${STUB_PKG_ARCH_FILE:-}" ]; then
                    printf '%s' "${STUB_DPKG_EFFECT_ARCH:-${STUB_PKG_ARCH:-amd64}}" > "$STUB_PKG_ARCH_FILE"
                fi
                ;;
            removed)
                rm -f "${STUB_PKG_STATUS_FILE:?}" "${STUB_PKG_VERSION_FILE:?}"
                if [ -n "${STUB_PKG_ARCH_FILE:-}" ]; then rm -f "$STUB_PKG_ARCH_FILE"; fi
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
# Per-call failure hook (Phase 4b): count only TSV queries (the
# Status/Version/Architecture one-call form) in a sandbox counter; the
# Nth such call exits 2 with a transient non-absent error, all other
# calls proceed normally.
if [ -n "${STUB_DPKG_QUERY_FAIL_ON_CALL:-}" ] && [ -n "${STUB_SANDBOX:-}" ]; then
    case "$*" in
        *'${Status}'*'${Version}'*'${Architecture}'*)
            _dq_count=0
            if [ -f "$STUB_SANDBOX/dpkg-query.counter" ]; then
                _dq_count="$(cat "$STUB_SANDBOX/dpkg-query.counter")"
            fi
            _dq_count=$((_dq_count + 1))
            printf '%s\n' "$_dq_count" > "$STUB_SANDBOX/dpkg-query.counter"
            if [ "$_dq_count" -eq "$STUB_DPKG_QUERY_FAIL_ON_CALL" ]; then
                printf 'dpkg-query: simulated transient failure (stub)\n' >&2
                exit 2
            fi
            ;;
    esac
fi
if [ -n "${STUB_DPKG_QUERY_RC:-}" ]; then
    if [ -n "${STUB_DPKG_QUERY_ERR:-}" ]; then
        printf '%s\n' "$STUB_DPKG_QUERY_ERR" >&2
    fi
    if [ -n "${STUB_DPKG_QUERY_OUT:-}" ]; then
        printf '%s\n' "$STUB_DPKG_QUERY_OUT"
    fi
    exit "$STUB_DPKG_QUERY_RC"
fi
if [ -n "${STUB_SANDBOX:-}" ] && [ -f "$STUB_SANDBOX/query-error.marker" ]; then
    printf '%s\n' "${STUB_DPKG_QUERY_ERR_POST:-dpkg-query: error: unable to open the dpkg database (stub)}" >&2
    if [ -n "${STUB_DPKG_QUERY_OUT_POST:-}" ]; then
        printf '%s\n' "$STUB_DPKG_QUERY_OUT_POST"
    fi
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

    cat > "$stub/dpkg-deb" << 'EOF'
#!/usr/bin/env bash
# Candidate-metadata stub (Phase 3): emits "Field: value" lines like
# modern dpkg-deb -f. Fields derive from the basename unless the
# STUB_META_* overrides (see write_stubs header) say otherwise.
printf 'dpkg-deb %s\n' "$*" >> "${STUB_CALL_LOG:?STUB_CALL_LOG unset}"
if [ -n "${STUB_METADATA_RC:-}" ] && [ "$STUB_METADATA_RC" != "0" ]; then
    printf 'dpkg-deb: error: corrupt control area (stub)\n' >&2
    exit "$STUB_METADATA_RC"
fi
_file="" _prev=""
for _a in "$@"; do
    if [ "$_prev" = "-f" ] || [ "$_prev" = "--field" ]; then
        _file="$_a"
        break
    fi
    _prev="$_a"
done
_base="${_file##*/}"
_name="${STUB_META_NAME:-libfprint-crfpmoc}"
if [ -z "${STUB_META_NAME:-}" ] && [ -n "${STUB_META_BAD_BASENAME_SUBSTR:-}" ]; then
    case "$_base" in
        *"$STUB_META_BAD_BASENAME_SUBSTR"*) _name="evil-libfprint" ;;
    esac
fi
if [ -n "${STUB_META_VERSION:-}" ]; then
    _version="$STUB_META_VERSION"
else
    _version="${_base#libfprint-crfpmoc_}"
    _version="${_version%_amd64.deb}"
fi
printf 'Package: %s\nVersion: %s\nArchitecture: %s\n' "$_name" "$_version" "${STUB_META_ARCH:-amd64}"
exit 0
EOF

    cat > "$stub/apt-get" << 'EOF'
#!/usr/bin/env bash
printf 'apt-get %s\n' "$*" >> "${STUB_CALL_LOG:?STUB_CALL_LOG unset}"
case "$*" in
    *"-s remove"* | *--simulate* | *--dry-run*)
        # R73-05 simulate (Stage 4c): matched BEFORE *remove* so the
        # simulate argv never triggers a remove effect; never mutates.
        case "${STUB_APT_PLAN_EFFECT:-only-target}" in
            extra)
                printf 'Reading package lists... Done\nBuilding dependency tree... Done\nReading state information... Done\nThe following packages will be REMOVED:\n  fprintd libfprint-crfpmoc\n0 upgraded, 0 newly installed, 2 to remove and 0 not upgraded.\nRemv fprintd [1.94.10]\nRemv libfprint-crfpmoc [1.94.10-2]\n'
                ;;
            unknown)
                printf 'E: stub apt simulate failure\n' >&2
                exit "${STUB_APT_PLAN_RC:-100}"
                ;;
            malformed)
                printf 'Reading package lists... Done\n'
                ;;
            *)
                printf 'Reading package lists... Done\nBuilding dependency tree... Done\nReading state information... Done\nThe following packages will be REMOVED:\n  libfprint-crfpmoc\n0 upgraded, 0 newly installed, 1 to remove and 0 not upgraded.\nRemv libfprint-crfpmoc [1.94.10-2]\n'
                ;;
        esac
        # Simulate-stderr seam (see write_stubs header): warning is
        # the benign apt stable-CLI line; junk is an unknown line.
        case "${STUB_APT_SIM_STDERR:-}" in
            warning) printf 'WARNING: apt does not have a stable CLI interface. Use with caution in scripts.\n' >&2 ;;
            junk) printf 'stub apt simulate junk stderr\n' >&2 ;;
        esac
        exit "${STUB_APT_PLAN_RC:-0}"
        ;;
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
                printf '%s' "${STUB_APT_REMOVE_STATUS:-deinstall ok config-files}" > "${STUB_PKG_STATUS_FILE:?}"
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
    *--assumeno*)
        # R73-05 simulate (Stage 4c): matched BEFORE *remove*; never
        # mutates. --assumeno aborts rc1 with the exact aborted line.
        case "${STUB_DNF_PLAN_EFFECT:-only-target}" in
            extra)
                printf 'Package              Arch      Version              Repository           Size\nRemoving:\n libfprint-crfpmoc   x86_64    0:1.94.10-2.fc42     fedora               1.0 MiB\nRemoving dependent packages:\n fprintd             x86_64    0:1.94.10-1.fc42     fedora               2.0 MiB\n\nTransaction Summary:\n Removing: 2 packages\n\nOperation aborted by the user.\n'
                ;;
            unknown)
                printf 'Error: stub solver failure\n' >&2
                exit "${STUB_DNF_PLAN_RC:-1}"
                ;;
            malformed)
                printf 'stub dnf plan garbage\n'
                ;;
            *)
                printf 'Package              Arch      Version              Repository           Size\nRemoving:\n libfprint-crfpmoc   x86_64    0:1.94.10-2.fc42     fedora               1.0 MiB\n\nTransaction Summary:\n Removing: 1 packages\n\nOperation aborted by the user.\n'
                ;;
        esac
        exit "${STUB_DNF_PLAN_RC:-1}"
        ;;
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
    *--dry-run*)
        # R73-05 simulate (Stage 4c): matched BEFORE *remove*; never
        # mutates.
        case "${STUB_ZYPPER_PLAN_EFFECT:-only-target}" in
            extra)
                printf 'Loading repository data...\nReading installed packages...\nThe following packages will be REMOVED:\n  fprintd libfprint-crfpmoc\n'
                ;;
            unknown)
                printf 'stub zypper solver failure\n' >&2
                exit "${STUB_ZYPPER_PLAN_RC:-4}"
                ;;
            malformed)
                printf 'Loading repository data...\n'
                ;;
            *)
                printf 'Loading repository data...\nReading installed packages...\nThe following package will be REMOVED:\n  libfprint-crfpmoc\n'
                ;;
        esac
        exit "${STUB_ZYPPER_PLAN_RC:-0}"
        ;;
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
    -qp)
        # Candidate-metadata stub (Phase 3): TSV from the basename
        # unless STUB_META_* overrides apply (see write_stubs header).
        if [ -n "${STUB_METADATA_RC:-}" ] && [ "$STUB_METADATA_RC" != "0" ]; then
            printf 'rpm: error: corrupt package (stub)\n' >&2
            exit "$STUB_METADATA_RC"
        fi
        _file=""
        for _a in "$@"; do _file="$_a"; done
        _base="${_file##*/}"
        _name="${STUB_META_NAME:-libfprint-crfpmoc}"
        if [ -z "${STUB_META_NAME:-}" ] && [ -n "${STUB_META_BAD_BASENAME_SUBSTR:-}" ]; then
            case "$_base" in
                *"$STUB_META_BAD_BASENAME_SUBSTR"*) _name="evil-libfprint" ;;
            esac
        fi
        _rest="${_base#libfprint-crfpmoc-}"
        _rest="${_rest%.x86_64.rpm}"
        _ver="${STUB_META_VERSION:-${_rest%%-*}}"
        _rel="${_rest#*-}"
        if [ "$_rel" = "$_rest" ]; then _rel=""; fi
        _rel="${STUB_META_RELEASE:-$_rel}"
        _epoch="${STUB_META_EPOCH:-(none)}"
        printf '%s\t%s\t%s\t%s\t%s\n' "$_name" "$_epoch" "$_ver" "$_rel" "${STUB_META_ARCH:-x86_64}"
        exit 0
        ;;
    -q)
        if [ -n "${STUB_RPM_Q_RC:-}" ]; then
            if [ -n "${STUB_RPM_Q_ERR:-}" ]; then
                printf '%s\n' "$STUB_RPM_Q_ERR" >&2
            fi
            if [ -n "${STUB_RPM_Q_OUT:-}" ]; then
                printf '%s\n' "$STUB_RPM_Q_OUT"
            fi
            exit "$STUB_RPM_Q_RC"
        fi
        if [ -n "${STUB_SANDBOX:-}" ] && [ -f "$STUB_SANDBOX/query-error.marker" ]; then
            printf '%s\n' "${STUB_RPM_Q_ERR_POST:-error: rpmdb open failed (stub)}" >&2
            if [ -n "${STUB_RPM_Q_OUT_POST:-}" ]; then
                printf '%s\n' "$STUB_RPM_Q_OUT_POST"
            fi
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
        printf 'package libfprint-crfpmoc is not installed\n'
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
    *-Qip*)
        # Candidate-metadata stub (R2-P3): padded Name/Version/
        # Architecture lines derived from the basename unless STUB_META_*
        # overrides apply. MUST precede the -Qi branch below ("-Qip ..."
        # also matches *-Qi*) and the -Qp branch. NOT subject to the
        # forced STUB_PACMAN_Q_* envs (metadata branch, like -Qp).
        if [ -n "${STUB_METADATA_RC:-}" ] && [ "$STUB_METADATA_RC" != "0" ]; then
            printf 'error: could not open package (stub)\n' >&2
            exit "$STUB_METADATA_RC"
        fi
        _file=""
        for _a in "$@"; do _file="$_a"; done
        _base="${_file##*/}"
        _name="${STUB_META_NAME:-libfprint-crfpmoc}"
        if [ -z "${STUB_META_NAME:-}" ] && [ -n "${STUB_META_BAD_BASENAME_SUBSTR:-}" ]; then
            case "$_base" in
                *"$STUB_META_BAD_BASENAME_SUBSTR"*) _name="evil-libfprint" ;;
            esac
        fi
        _rest="${_base#libfprint-crfpmoc-}"
        _ver="${STUB_META_VERSION:-${_rest%%-x86_64*}}"
        printf 'Name            : %s\n' "$_name"
        printf 'Version         : %s\n' "$_ver"
        printf 'Architecture    : %s\n' "${STUB_META_ARCH:-x86_64}"
        exit 0
        ;;
    *-Qi*)
        # Installed-query stub (R2-P3): padded Name/Version/Architecture
        # lines parsed from the pacman.q seed ("name version") plus the
        # pacman.arch seed (default x86_64 when the arch file is absent).
        # Forced STUB_PACMAN_Q_* and the query-error marker apply exactly
        # as in the bare -Q branch below.
        if [ -n "${STUB_PACMAN_Q_RC:-}" ]; then
            if [ -n "${STUB_PACMAN_Q_ERR:-}" ]; then
                printf '%s\n' "$STUB_PACMAN_Q_ERR" >&2
            fi
            if [ -n "${STUB_PACMAN_Q_OUT:-}" ]; then
                printf '%s\n' "$STUB_PACMAN_Q_OUT"
            fi
            exit "$STUB_PACMAN_Q_RC"
        fi
        if [ -n "${STUB_SANDBOX:-}" ] && [ -f "$STUB_SANDBOX/query-error.marker" ]; then
            printf '%s\n' "${STUB_PACMAN_Q_ERR_POST:-error: could not open local database (stub)}" >&2
            if [ -n "${STUB_PACMAN_Q_OUT_POST:-}" ]; then
                printf '%s\n' "$STUB_PACMAN_Q_OUT_POST"
            fi
            exit "${STUB_PACMAN_Q_RC_POST:-1}"
        fi
        if [ -f "${STUB_PACMAN_Q_FILE:?}" ]; then
            _content="$(cat "$STUB_PACMAN_Q_FILE")"
            _qname="" _qver="" _qextra=""
            read -r _qname _qver _qextra <<< "$_content" || true
            _qarch="x86_64"
            if [ -n "${STUB_PACMAN_ARCH_FILE:-}" ] && [ -f "$STUB_PACMAN_ARCH_FILE" ]; then
                _qarch="$(cat "$STUB_PACMAN_ARCH_FILE")"
            fi
            printf 'Name            : %s\n' "$_qname"
            printf 'Version         : %s\n' "$_qver"
            printf 'Architecture    : %s\n' "$_qarch"
            exit 0
        fi
        printf "error: package 'libfprint-crfpmoc' was not found\n" >&2
        exit 1
        ;;
    *-Qp*)
        # Candidate-metadata stub (Phase 3): "name ver-rel" derived from
        # the basename unless STUB_META_* overrides apply (see
        # write_stubs header). Must precede the -Q branch below.
        if [ -n "${STUB_METADATA_RC:-}" ] && [ "$STUB_METADATA_RC" != "0" ]; then
            printf 'error: could not open package (stub)\n' >&2
            exit "$STUB_METADATA_RC"
        fi
        _file=""
        for _a in "$@"; do _file="$_a"; done
        _base="${_file##*/}"
        _name="${STUB_META_NAME:-libfprint-crfpmoc}"
        if [ -z "${STUB_META_NAME:-}" ] && [ -n "${STUB_META_BAD_BASENAME_SUBSTR:-}" ]; then
            case "$_base" in
                *"$STUB_META_BAD_BASENAME_SUBSTR"*) _name="evil-libfprint" ;;
            esac
        fi
        _rest="${_base#libfprint-crfpmoc-}"
        _ver="${STUB_META_VERSION:-${_rest%%-x86_64*}}"
        printf '%s %s\n' "$_name" "$_ver"
        exit 0
        ;;
    *-U*)
        if [ "${STUB_PACMAN_EFFECT:-installed}" = "installed" ]; then
            printf 'libfprint-crfpmoc %s' "${STUB_PACMAN_VERSION:-1.94.10-2}" > "${STUB_PACMAN_Q_FILE:?}"
            if [ -n "${STUB_PACMAN_ARCH_FILE:-}" ]; then
                printf '%s' "${STUB_PACMAN_ARCH:-${STUB_META_ARCH:-x86_64}}" > "$STUB_PACMAN_ARCH_FILE"
            fi
        fi
        if [ "${STUB_QUERY_ERROR_AFTER_MANAGER:-0}" = "1" ] && [ -n "${STUB_SANDBOX:-}" ]; then
            : > "$STUB_SANDBOX/query-error.marker"
        fi
        exit "${STUB_PACMAN_RC:-0}"
        ;;
    *-R*)
        if [ "${STUB_PACMAN_REMOVE_EFFECT:-removed}" = "removed" ]; then
            rm -f "${STUB_PACMAN_Q_FILE:?}"
            if [ -n "${STUB_PACMAN_ARCH_FILE:-}" ]; then rm -f "$STUB_PACMAN_ARCH_FILE"; fi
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
            if [ -n "${STUB_PACMAN_Q_OUT:-}" ]; then
                printf '%s\n' "$STUB_PACMAN_Q_OUT"
            fi
            exit "$STUB_PACMAN_Q_RC"
        fi
        if [ -n "${STUB_SANDBOX:-}" ] && [ -f "$STUB_SANDBOX/query-error.marker" ]; then
            printf '%s\n' "${STUB_PACMAN_Q_ERR_POST:-error: could not open local database (stub)}" >&2
            if [ -n "${STUB_PACMAN_Q_OUT_POST:-}" ]; then
                printf '%s\n' "$STUB_PACMAN_Q_OUT_POST"
            fi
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

    cat > "$stub/curl" << 'EOF'
#!/usr/bin/env bash
printf 'curl %s\n' "$*" >> "${STUB_CALL_LOG:?STUB_CALL_LOG unset}"
_out="" _prev=""
for _a in "$@"; do
    if [ "$_prev" = "-o" ]; then _out="$_a"; fi
    _prev="$_a"
done
if [ -n "${STUB_CURL_SIGNAL:-}" ]; then
    # Behavioral trap test (Phase 3, FRESH-04): signal the parent shell
    # (the snippet running try_install_prebuilt_package), record the
    # download target for cleanup assertions, then fail the download.
    printf '%s' "$_out" > "${STUB_SANDBOX:?}/curl-target.txt"
    kill -"$STUB_CURL_SIGNAL" "$PPID" 2> /dev/null
    exit 22
fi
if [ -n "${STUB_CURL_RC:-}" ] && [ "$STUB_CURL_RC" != "0" ]; then
    exit "$STUB_CURL_RC"
fi
printf 'fake downloaded package\n' > "$_out"
exit 0
EOF

    cat > "$stub/wget" << 'EOF'
#!/usr/bin/env bash
printf 'wget %s\n' "$*" >> "${STUB_CALL_LOG:?STUB_CALL_LOG unset}"
_out="" _prev=""
for _a in "$@"; do
    if [ "$_prev" = "-O" ]; then _out="$_a"; fi
    _prev="$_a"
done
if [ -n "${STUB_WGET_RC:-}" ] && [ "$STUB_WGET_RC" != "0" ]; then
    exit "$STUB_WGET_RC"
fi
printf 'fake downloaded package\n' > "$_out"
exit 0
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
    # Snapshot the real mount topology so non-mount cases (whose copied
    # installer reads mountinfo.fixture) see true mounts; mount cases
    # overwrite this file with their fixture directly.
    cp /proc/self/mountinfo "$CASE_SANDBOX/mountinfo.fixture"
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
export STUB_PACMAN_ARCH_FILE="$SANDBOX/pacman.arch"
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
    # R2-P2 dependency-transaction effect hooks (env-gated; applied
    # BEFORE the forced rc return so effect + RC=1 models a dependency
    # transaction that changed the custom package and then failed):
    #   STUB_DEP_EFFECT_DEB_VERSION (+_STATUS default "install ok
    #     installed", +_ARCH default amd64) writes pkg.status/.version/
    #     .arch seed files via STUB_PKG_*_FILE.
    #   STUB_DEP_EFFECT_RPM_Q writes rpm.q (STUB_RPM_Q_FILE) verbatim.
    #   STUB_DEP_EFFECT_PACMAN_VERSION writes pacman.q
    #     (STUB_PACMAN_Q_FILE) only (no pacman.arch seed; the -Qi stub
    #     then defaults the architecture to x86_64).
    if [ -n "${STUB_DEP_EFFECT_DEB_VERSION:-}" ]; then
        printf '%s' "${STUB_DEP_EFFECT_DEB_STATUS:-install ok installed}" > "$STUB_PKG_STATUS_FILE"
        printf '%s' "$STUB_DEP_EFFECT_DEB_VERSION" > "$STUB_PKG_VERSION_FILE"
        printf '%s' "${STUB_DEP_EFFECT_DEB_ARCH:-amd64}" > "$STUB_PKG_ARCH_FILE"
    fi
    if [ -n "${STUB_DEP_EFFECT_RPM_Q:-}" ]; then
        printf '%s' "$STUB_DEP_EFFECT_RPM_Q" > "$STUB_RPM_Q_FILE"
    fi
    if [ -n "${STUB_DEP_EFFECT_PACMAN_VERSION:-}" ]; then
        printf 'libfprint-crfpmoc %s' "$STUB_DEP_EFFECT_PACMAN_VERSION" > "$STUB_PACMAN_Q_FILE"
    fi
    return "${STUB_INSTALL_PACKAGES_RC:-0}"
}
EOF
    fi
    cat >> "$sandbox/run.sh" << 'EOF'
get_real_user() { echo testuser; }
# R73-05 Stage 3: the guarded cleanup/uninstall removal is TTY-bound
# (apt/dnf/zypper execute interactively); this harness has no terminal,
# so claim one via the function seam (a snippet may re-override after
# this header to model the no-TTY refusal).
_fp_remove_tty_ok() { return 0; }
EOF
}

run_snippet() {
    # $1 = sandbox; records the snippet exit code in $SANDBOX/run.rc.
    local sandbox="$1" rc=0
    env -u DRY_RUN -u CLEAN_LOCAL_LIBFPRINT bash "$sandbox/run.sh" "$REPO_ROOT" "$sandbox" \
        > "$sandbox/run.stdout" 2>&1 || rc=$?
    printf '%s\n' "$rc" > "$sandbox/run.rc"
}

run_snippet_inherit_clean() {
    # Phase 2 env-inheritance variant: unlike run_snippet this does NOT
    # unset CLEAN_LOCAL_LIBFPRINT and presets it to 1 in the environment.
    # The installer resets it to 0 unconditionally at source time
    # (CLI-only opt-in), so a snippet that never assigns it must still
    # refuse conflicts.
    local sandbox="$1" rc=0
    env -u DRY_RUN CLEAN_LOCAL_LIBFPRINT=1 bash "$sandbox/run.sh" "$REPO_ROOT" "$sandbox" \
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

manifest_has_record() {
    # $1 = sandbox, $2 = target. True iff a record with
    # was_existing exactly False exists for the target (meson
    # install-plan destinations are committed with no pre-existing
    # file, hence no backup is required).
    python3 - "$1/manifest/install-manifest.json" "$2" << 'PY'
import json, sys
mp, target = sys.argv[1:3]
try:
    data = json.load(open(mp))
except Exception:
    sys.exit(1)
for r in data.get("records", []):
    if isinstance(r, dict) and r.get("target") == target:
        sys.exit(0 if r.get("was_existing") is False else 1)
sys.exit(1)
PY
}

assert_no_manifest_record() {
    # $1 = sandbox, $2 = target. Passes when the manifest is absent or
    # contains no record for the target (any component).
    local sandbox="$1" target="$2" py_rc=0
    if [ ! -e "$sandbox/manifest/install-manifest.json" ]; then
        ok
        return 0
    fi
    python3 - "$sandbox/manifest/install-manifest.json" "$target" << 'PY' || py_rc=$?
import json, sys
mp, target = sys.argv[1:3]
try:
    data = json.load(open(mp))
except Exception:
    sys.exit(1)
for r in data.get("records", []):
    if isinstance(r, dict) and r.get("target") == target:
        sys.exit(1)
sys.exit(0)
PY
    if [ "$py_rc" -eq 0 ]; then
        ok
    else
        fail "no manifest record for $target (sandbox $sandbox)"
    fi
}

seed_headers_only_conflict() {
    # $1 = sandbox. Minimal conflict set: only the headers directory.
    local sandbox="$1" base="$1/usrlocal"
    mkdir -p "$base/include/libfprint-2/sub"
    printf 'MANUAL-HDR\n' > "$base/include/libfprint-2/fprint.h"
    printf 'MANUAL-HDR-SUB\n' > "$base/include/libfprint-2/sub/extra.h"
}

snapshot_manifest() {
    # $1 = sandbox; copies the seeded manifest for byte-compare checks.
    cp "$1/manifest/install-manifest.json" "$1/expected-manifest.json"
}

assert_manifest_unchanged() {
    # $1 = sandbox (snapshot_manifest must have run first).
    if cmp -s "$1/expected-manifest.json" "$1/manifest/install-manifest.json"; then
        ok
    else
        fail "manifest unchanged byte-for-byte (sandbox $1)"
    fi
}

# Tristate probe of the manifest's packages[] record for
# libfprint-crfpmoc/fingerprint (#55): rc 0 = recorded, 1 = absent in a
# valid manifest, 2 = invalid (unparseable / wrong shape), 3 = manifest
# file missing. The old boolean helper conflated 1/2/3 into exit 1, so
# negative assertions built on it false-passed on a corrupt or missing
# manifest (B-m3).
manifest_package_state() {
    python3 - "$1/manifest/install-manifest.json" << 'PY'
import json, sys
try:
    data = json.load(open(sys.argv[1]))
except FileNotFoundError:
    sys.exit(3)
except Exception:
    sys.exit(2)
if not isinstance(data, dict):
    sys.exit(2)
pkgs = data.get("packages", [])
if not isinstance(pkgs, list):
    sys.exit(2)
for p in pkgs:
    if not isinstance(p, dict):
        sys.exit(2)
    if p.get("name") == "libfprint-crfpmoc" and p.get("component") == "fingerprint":
        sys.exit(0)
sys.exit(1)
PY
}

# True iff the manifest's packages[] section records libfprint-crfpmoc
# ownership for the fingerprint component (#55). Safe for positive
# sites only: every non-zero state (absent/invalid/missing) fails.
manifest_package_record_ok() {
    local rc=0
    manifest_package_state "$1" || rc=$?
    [ "$rc" -eq 0 ]
}

# Assert NO package record in a manifest that exists and parses: the
# tristate must be exactly 1 (absent-in-valid). A recorded (0), invalid
# (2) or missing (3) manifest fails — seed a valid manifest first with
# seed_empty_manifest where the fixture would otherwise have none.
assert_no_package_record() {
    # $1 = sandbox, $2 = label
    local rc=0
    manifest_package_state "$1" || rc=$?
    if [ "$rc" -eq 1 ]; then
        ok
    else
        fail "$2 (manifest_package_state rc=$rc; want 1 absent-in-valid, got recorded/invalid/missing)"
    fi
}

# Seed a minimal valid empty manifest (the shape manifest_load itself
# synthesizes for a missing file, lib/backup.sh) so the
# exists-and-parses half of assert_no_package_record is meaningful.
seed_empty_manifest() {
    # $1 = sandbox (its manifest/ dir must already exist).
    printf '%s\n' '{"records":[],"services":[],"version":"2.0","groups":[],"packages":[]}' \
        > "$1/manifest/install-manifest.json"
}

seed_fingerprint_package_record() {
    # $1 = sandbox, $2 = recorded evra, $3 = recorded arch (either may
    # be empty to seed a legacy (both empty) or partial (one empty)
    # packages[] record for libfprint-crfpmoc/fingerprint).
    python3 - "$1/manifest/install-manifest.json" "$2" "$3" << 'PY'
import json, sys
mp, evra, arch = sys.argv[1:4]
entry = {"name": "libfprint-crfpmoc", "component": "fingerprint"}
if evra:
    entry["evra"] = evra
if arch:
    entry["arch"] = arch
json.dump({"version": "2.0", "records": [], "services": [], "groups": [],
           "packages": [entry]}, open(mp, "w"))
PY
}

package_record_field() {
    # $1 = sandbox, $2 = field (evra|arch). Prints the recorded field
    # for libfprint-crfpmoc/fingerprint (empty when absent).
    python3 - "$1/manifest/install-manifest.json" "$2" << 'PY'
import json, sys
mp, field = sys.argv[1:3]
try:
    data = json.load(open(mp))
except Exception:
    sys.exit(1)
for p in data.get("packages", []) or []:
    if isinstance(p, dict) and p.get("name") == "libfprint-crfpmoc" and p.get("component") == "fingerprint":
        print(p.get(field) or "")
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
    # $1 = sandbox, $2 = pacman version (e.g. 1.94.10-1), $3 = optional
    # Architecture written to pacman.arch (omit: no arch file is written
    # and the -Qi stub defaults the architecture to x86_64).
    printf 'libfprint-crfpmoc %s' "$2" > "$1/pacman.q"
    if [ "$#" -ge 3 ]; then
        printf '%s' "$3" > "$1/pacman.arch"
    fi
}

append_manifest_record() {
    # $1 = sandbox, $2 = target, $3 = component, $4 = was_existing as a
    # JSON literal (true/false/"true"), $5 = bound backup path or "-"
    # for a legacy record with no "backup" key. Creates the manifest
    # when absent, appends otherwise (duplicate-record seeding).
    local s="$1"
    python3 - "$s/manifest/install-manifest.json" "$2" "$3" "$4" "$5" << 'PY'
import json, os, sys
mp, target, comp, was_arg, backup = sys.argv[1:6]
if os.path.exists(mp):
    doc = json.load(open(mp))
else:
    doc = {"version": "2.0", "records": [], "services": [], "groups": []}
rec = {"target": target, "component": comp, "was_existing": json.loads(was_arg)}
if backup != "-":
    rec["backup"] = backup
doc.setdefault("records", []).append(rec)
doc.setdefault("services", [])
doc.setdefault("groups", [])
json.dump(doc, open(mp, "w"))
PY
}

assert_guard_refusal_common() {
    # $1 = sandbox, $2 = label. Shared Phase 2 guard-refusal contract:
    # rc 1, no ninja install, seeded tree byte-intact, no conflict
    # removal attempted, manifest byte-identical to its seeded bytes.
    local s="$1" label="$2"
    assert_eq "1" "$(cat "$s/run.rc")" "$label: rc 1 (refused)"
    assert_absent "$s/ninja-install.called" "$label: ninja install never invoked"
    assert_conflict_tree_intact "$s"
    assert_not_contains "sudo rm -rf -- $s/usrlocal" "$(calls_log "$s")" "$label: nothing removed"
    assert_not_contains "install_packages" "$(calls_log "$s")" "$label: refused in preflight before build deps"
    assert_manifest_unchanged "$s"
}

append_optin_source_snippet() {
    # $1 = sandbox (run.sh header already written by caller).
    cat >> "$1/run.sh" << 'EOF'
export CRFPMOC_DIR="$SANDBOX/crfpmoc"
CLEAN_LOCAL_LIBFPRINT=1
install_fp_from_source
EOF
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
export STUB_NINJA_INSTALL_WRITE_DESTS=1
install_fp_from_source
EOF
    run_snippet "$s"

    assert_eq "1" "$(cat "$s/run.rc")" "#56 opt-in: ninja install failure propagates"
    assert_present "$s/ninja-install.called" "#56 opt-in: ninja install was attempted"
    assert_conflict_tree_removed "$s"
    assert_conflicts_backed_up "$s"
    # Commit-on-failure: the classify commit records the deployed
    # fixture install-plan destinations (stub wrote them before
    # failing) with was_existing:false; undeployed dests would skip.
    if manifest_has_record "$s" "$s/usr/lib/libfprint-2.so.2"; then
        ok
    else
        fail "#56 opt-in ninja-fail: plan record was_existing:false for libfprint-2.so.2"
    fi
    if manifest_has_record "$s" "$s/usr/include/libfprint-2/fprint.h"; then
        ok
    else
        fail "#56 opt-in ninja-fail: plan record was_existing:false for fprint.h"
    fi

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
export STUB_NINJA_INSTALL_WRITE_DESTS=1
install_fp_from_source
EOF
    run_snippet "$s"

    assert_eq "0" "$(cat "$s/run.rc")" "#56 opt-in happy: install rc 0"
    assert_present "$s/ninja-install.called" "#56 opt-in happy: ninja install invoked"
    assert_conflict_tree_removed "$s"
    assert_conflicts_backed_up "$s"
    # Commit-on-success under PR70 round-3 semantics: the installer
    # classify-records outcomes immediately after ninja (any rc), so
    # the journal is "classified" before the plain commit and the
    # commit consumes those outcomes in both modes -- only deployed
    # dests (post snapshot != pre) are recorded, undeployed dests are
    # dropped into meson_txn.dropped. The stub must therefore deploy
    # the fixture dests like a real rc0 ninja install would
    # (STUB_NINJA_INSTALL_WRITE_DESTS, same hook as the ninja-fail
    # case); a stub that writes nothing classifies both dests
    # undeployed and the plain commit records neither. Deployed dests
    # commit with was_existing:false, as before.
    if manifest_has_record "$s" "$s/usr/lib/libfprint-2.so.2"; then
        ok
    else
        fail "#56 opt-in happy: plan record was_existing:false for libfprint-2.so.2"
    fi
    if manifest_has_record "$s" "$s/usr/include/libfprint-2/fprint.h"; then
        ok
    else
        fail "#56 opt-in happy: plan record was_existing:false for fprint.h"
    fi
}

test_source_no_conflicts_proceeds() {
    setup_case_sandbox "src-clean"
    local s="$CASE_SANDBOX"
    setup_source_fixture "$s" valid
    seed_empty_manifest "$s"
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
    assert_no_package_record "$s" "#55 source install: no package record may be written"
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
    # R72-08: this fixture seeds no manifest, and the invalid-plan abort
    # happens before any manifest write, so no records may exist.
    assert_absent "$s/manifest/install-manifest.json" "#57 invalid plan: no manifest records written on abort"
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

test_source_outside_symlink_conflict_refuses() {
    # Phase 2 (R72-03 leaf): a leaf symlink whose realpath -m resolved
    # target lies outside the rollback allowed prefixes is REFUSED in
    # preflight (old warn+proceed contract replaced; nothing is deleted,
    # so the backup-preservation guarantee is superseded by refusal).
    # The default harness allowed-prefix env contains the whole sandbox
    # ($SANDBOX/), which would false-pass an external-inside-sandbox
    # target, so this snippet explicitly tightens CROS_ENABLEMENT_
    # ALLOWED_PREFIXES to exclude the external dir.
    setup_case_sandbox "src-outside-symlink"
    local s="$CASE_SANDBOX"
    setup_source_fixture "$s" valid
    seed_local_conflicts "$s"
    mkdir -p "$s/external"
    printf 'EXTERNAL-TARGET\n' > "$s/external/manual.so"
    ln -s "$s/external/manual.so" "$s/usrlocal/lib/libfprint-2.so.abs"
    rm -rf "$s/expected-usrlocal"
    cp -a "$s/usrlocal" "$s/expected-usrlocal"
    write_runner_header "$s"
    cat >> "$s/run.sh" << 'EOF'
export CRFPMOC_DIR="$SANDBOX/crfpmoc"
export CROS_ENABLEMENT_ALLOWED_PREFIXES="$SANDBOX/usrlocal/ $SANDBOX/usr/ /etc/ /usr/ /lib/ /lib64/ /opt/ /var/lib/fprint/"
CLEAN_LOCAL_LIBFPRINT=1
install_fp_from_source
EOF
    run_snippet "$s"

    assert_eq "1" "$(cat "$s/run.rc")" "#56 outside leaf symlink: rc 1 (refused in preflight)"
    assert_absent "$s/ninja-install.called" "#56 outside leaf symlink: ninja install never invoked"
    assert_conflict_tree_intact "$s"
    assert_present "$s/usrlocal/lib/libfprint-2.so.abs" "#56 outside leaf symlink: leaf link intact"
    assert_eq "$s/external/manual.so" "$(readlink "$s/usrlocal/lib/libfprint-2.so.abs")" "#56 outside leaf symlink: link target unchanged"
    assert_eq "EXTERNAL-TARGET" "$(cat "$s/external/manual.so")" "#56 outside leaf symlink: external target bytes intact"
    assert_contains "outside rollback allowed prefixes" "$(run_log "$s")" "#56 outside leaf symlink: refusal reason logged"
    assert_contains "libfprint-2.so.abs" "$(run_log "$s")" "#56 outside leaf symlink: refusal names the conflict"
    assert_not_contains "sudo rm -rf -- $s/usrlocal" "$(calls_log "$s")" "#56 outside leaf symlink: nothing removed"
    assert_absent "$s/manifest/install-manifest.json" "#56 outside leaf symlink: no manifest/plan records written (early preflight)"
}

# ---------------------------------------------------------------------------
# Phase 2 (#56, R72-02/03/07/08): restorability guard mirror, canonical
# parent containment, leaf policy, preflight side-effect freedom,
# TOCTOU identity, partial-failure ordering, dry-run preview, source
# errexit hardening and the temp-tree RETURN trap.
# ---------------------------------------------------------------------------

test_source_guard_legacy_zero_refuses() {
    setup_case_sandbox "src-guard-legacy0"
    local s="$CASE_SANDBOX"
    setup_source_fixture "$s" valid
    seed_local_conflicts "$s"
    local target="$s/usrlocal/lib/x86_64-linux-gnu/libfprint-2.so.2.0.0"
    append_manifest_record "$s" "$target" "fingerprint" "true" "-"
    snapshot_manifest "$s"
    write_runner_header "$s"
    append_optin_source_snippet "$s"
    run_snippet "$s"
    assert_guard_refusal_common "$s" "guard legacy-0 (no matching backup)"
}

test_source_guard_legacy_two_refuses() {
    setup_case_sandbox "src-guard-legacy2"
    local s="$CASE_SANDBOX"
    setup_source_fixture "$s" valid
    seed_local_conflicts "$s"
    local target="$s/usrlocal/lib/x86_64-linux-gnu/libfprint-2.so.2.0.0"
    local b1="$s/backups/20260101_000001$target" b2="$s/backups/20260101_000002$target"
    mkdir -p "$(dirname "$b1")" "$(dirname "$b2")"
    printf 'LEGACY-1\n' > "$b1"
    printf 'LEGACY-2\n' > "$b2"
    append_manifest_record "$s" "$target" "fingerprint" "true" "-"
    snapshot_manifest "$s"
    write_runner_header "$s"
    append_optin_source_snippet "$s"
    run_snippet "$s"
    assert_guard_refusal_common "$s" "guard legacy-2 (ambiguous backups)"
}

test_source_guard_legacy_one_proceeds_rollback_restores() {
    setup_case_sandbox "src-guard-legacy1"
    local s="$CASE_SANDBOX"
    setup_source_fixture "$s" valid
    seed_local_conflicts "$s"
    local target="$s/usrlocal/lib/x86_64-linux-gnu/libfprint-2.so.2.0.0"
    local legacy="$s/backups/20260101_000003$target"
    mkdir -p "$(dirname "$legacy")"
    printf 'LEGACY-ORIGINAL\n' > "$legacy"
    append_manifest_record "$s" "$target" "fingerprint" "true" "-"
    write_runner_header "$s"
    append_optin_source_snippet "$s"
    run_snippet "$s"

    assert_eq "0" "$(cat "$s/run.rc")" "guard legacy-1: opt-in install rc 0"
    assert_present "$s/ninja-install.called" "guard legacy-1: ninja install invoked"
    assert_conflict_tree_removed "$s"
    write_runner_header "$s"
    cat >> "$s/run.sh" << 'EOF'
rollback_component fingerprint
EOF
    run_snippet "$s"
    assert_eq "0" "$(cat "$s/run.rc")" "guard legacy-1: rollback rc 0"
    assert_eq "LEGACY-ORIGINAL" "$(cat "$target")" "guard legacy-1: rollback restored the unique legacy backup bytes"
}

test_source_guard_bound_suffix_mismatch_refuses() {
    setup_case_sandbox "src-guard-bound-suffix"
    local s="$CASE_SANDBOX"
    setup_source_fixture "$s" valid
    seed_local_conflicts "$s"
    local target="$s/usrlocal/lib/x86_64-linux-gnu/libfprint-2.so.2.0.0"
    local wrong="$s/backups/20260101_000000$s/usrlocal/lib/x86_64-linux-gnu/libfprint-2.so.9.9.9"
    mkdir -p "$(dirname "$wrong")"
    printf 'WRONG-SUFFIX\n' > "$wrong"
    append_manifest_record "$s" "$target" "fingerprint" "true" "$wrong"
    snapshot_manifest "$s"
    write_runner_header "$s"
    append_optin_source_snippet "$s"
    run_snippet "$s"
    assert_guard_refusal_common "$s" "guard bound suffix-mismatch (existing but wrong target)"
}

test_source_guard_bound_wrong_base_refuses() {
    setup_case_sandbox "src-guard-bound-wrongbase"
    local s="$CASE_SANDBOX"
    setup_source_fixture "$s" valid
    seed_local_conflicts "$s"
    local target="$s/usrlocal/lib/x86_64-linux-gnu/libfprint-2.so.2.0.0"
    local wrong="$s/wrongbase/20260101_000000$target"
    mkdir -p "$(dirname "$wrong")"
    printf 'WRONG-BASE\n' > "$wrong"
    append_manifest_record "$s" "$target" "fingerprint" "true" "$wrong"
    snapshot_manifest "$s"
    write_runner_header "$s"
    append_optin_source_snippet "$s"
    run_snippet "$s"
    assert_guard_refusal_common "$s" "guard bound wrong-base (existing outside backup base)"
}

test_source_guard_bound_parent_symlink_escape_refuses() {
    setup_case_sandbox "src-guard-bound-parent-escape"
    local s="$CASE_SANDBOX"
    setup_source_fixture "$s" valid
    seed_local_conflicts "$s"
    local target="$s/usrlocal/lib/x86_64-linux-gnu/libfprint-2.so.2.0.0"
    local bound="$s/backups/20260101_000000$target"
    local ext_ts="$s/external-backup/20260101_000000"
    mkdir -p "$(dirname "$ext_ts$target")"
    printf 'ESCAPED-BACKUP\n' > "$ext_ts$target"
    ln -s "$ext_ts" "$s/backups/20260101_000000"
    append_manifest_record "$s" "$target" "fingerprint" "true" "$bound"
    snapshot_manifest "$s"
    write_runner_header "$s"
    append_optin_source_snippet "$s"
    run_snippet "$s"
    assert_guard_refusal_common "$s" "guard bound parent-symlink-escape"
    assert_eq "ESCAPED-BACKUP" "$(cat "$ext_ts$target")" "guard bound parent-symlink-escape: external backup bytes intact"
}

test_source_guard_was_existing_false_refuses() {
    setup_case_sandbox "src-guard-was-false"
    local s="$CASE_SANDBOX"
    setup_source_fixture "$s" valid
    seed_local_conflicts "$s"
    local target="$s/usrlocal/lib/x86_64-linux-gnu/libfprint-2.so.2.0.0"
    local bound="$s/backups/20260101_000000$target"
    mkdir -p "$(dirname "$bound")"
    printf 'BOUND-BYTES\n' > "$bound"
    append_manifest_record "$s" "$target" "fingerprint" "false" "$bound"
    snapshot_manifest "$s"
    write_runner_header "$s"
    append_optin_source_snippet "$s"
    run_snippet "$s"
    assert_guard_refusal_common "$s" "guard was_existing:false (+bound)"
}

test_source_guard_duplicate_records_refuse() {
    setup_case_sandbox "src-guard-duplicates"
    local s="$CASE_SANDBOX"
    setup_source_fixture "$s" valid
    seed_local_conflicts "$s"
    local target="$s/usrlocal/lib/x86_64-linux-gnu/libfprint-2.so.2.0.0"
    local bound="$s/backups/20260101_000000$target"
    mkdir -p "$(dirname "$bound")"
    printf 'BOUND-BYTES\n' > "$bound"
    append_manifest_record "$s" "$target" "fingerprint" "true" "$bound"
    append_manifest_record "$s" "$target" "fingerprint" "true" "$bound"
    snapshot_manifest "$s"
    write_runner_header "$s"
    append_optin_source_snippet "$s"
    run_snippet "$s"
    assert_guard_refusal_common "$s" "guard duplicate fingerprint records"
}

test_source_guard_other_component_only_refuses() {
    # backup_file_manifest_aware is component-blind first-wins but a
    # fingerprint rollback skips other-component records, so a conflict
    # tracked only under another component can never be restored by the
    # fingerprint rollback: refuse (documented in the installer guard).
    setup_case_sandbox "src-guard-other-component"
    local s="$CASE_SANDBOX"
    setup_source_fixture "$s" valid
    seed_local_conflicts "$s"
    local target="$s/usrlocal/lib/x86_64-linux-gnu/libfprint-2.so.2.0.0"
    local bound="$s/backups/20260101_000000$target"
    mkdir -p "$(dirname "$bound")"
    printf 'BOUND-BYTES\n' > "$bound"
    append_manifest_record "$s" "$target" "keyboard" "true" "$bound"
    snapshot_manifest "$s"
    write_runner_header "$s"
    append_optin_source_snippet "$s"
    run_snippet "$s"
    assert_guard_refusal_common "$s" "guard other-component-only tracked"
}

test_source_guard_valid_bound_first_wins_rollback_restores_original() {
    setup_case_sandbox "src-guard-valid-bound"
    local s="$CASE_SANDBOX"
    setup_source_fixture "$s" valid
    seed_local_conflicts "$s"
    local target="$s/usrlocal/lib/x86_64-linux-gnu/libfprint-2.so.2.0.0"
    local bound="$s/backups/20260101_000000$target"
    mkdir -p "$(dirname "$bound")"
    printf 'ORIGINAL-BOUND\n' > "$bound"
    append_manifest_record "$s" "$target" "fingerprint" "true" "$bound"
    write_runner_header "$s"
    append_optin_source_snippet "$s"
    run_snippet "$s"

    assert_eq "0" "$(cat "$s/run.rc")" "guard valid bound: opt-in install rc 0 (first-wins reused)"
    assert_present "$s/ninja-install.called" "guard valid bound: ninja install invoked"
    assert_conflict_tree_removed "$s"
    write_runner_header "$s"
    cat >> "$s/run.sh" << 'EOF'
rollback_component fingerprint
EOF
    run_snippet "$s"
    assert_eq "0" "$(cat "$s/run.rc")" "guard valid bound: rollback rc 0"
    assert_eq "ORIGINAL-BOUND" "$(cat "$target")" "guard valid bound: rollback restored ORIGINAL bound bytes (not current file bytes)"
}

test_source_guard_invalid_manifest_refuses() {
    setup_case_sandbox "src-guard-invalid-manifest"
    local s="$CASE_SANDBOX"
    setup_source_fixture "$s" valid
    seed_local_conflicts "$s"
    printf 'this is not json\n' > "$s/manifest/install-manifest.json"
    snapshot_manifest "$s"
    write_runner_header "$s"
    append_optin_source_snippet "$s"
    run_snippet "$s"
    assert_guard_refusal_common "$s" "guard invalid manifest JSON"
}

test_source_parent_symlink_external_so_refuses() {
    setup_case_sandbox "src-parent-alias-so"
    local s="$CASE_SANDBOX"
    setup_source_fixture "$s" valid
    mkdir -p "$s/external-lib" "$s/usrlocal/lib"
    printf 'EXTERNAL-SO\n' > "$s/external-lib/libfprint-2.so.2.0.0"
    ln -s "$s/external-lib" "$s/usrlocal/lib/alias"
    write_runner_header "$s"
    append_optin_source_snippet "$s"
    run_snippet "$s"

    assert_eq "1" "$(cat "$s/run.rc")" "parent alias .so: rc 1 (canonical parent escapes)"
    assert_absent "$s/ninja-install.called" "parent alias .so: ninja install never invoked"
    assert_eq "EXTERNAL-SO" "$(cat "$s/external-lib/libfprint-2.so.2.0.0")" "parent alias .so: external bytes intact"
    assert_contains "canonical parent" "$(run_log "$s")" "parent alias .so: refusal reason logged"
    assert_not_contains "sudo rm -rf -- $s/usrlocal/lib/alias" "$(calls_log "$s")" "parent alias .so: external file never targeted for removal"
    assert_absent "$s/manifest/install-manifest.json" "parent alias .so: no plan records (early preflight)"
}

test_source_parent_symlink_external_headers_refuses() {
    setup_case_sandbox "src-parent-alias-headers"
    local s="$CASE_SANDBOX"
    setup_source_fixture "$s" valid
    mkdir -p "$s/external-include/libfprint-2" "$s/usrlocal"
    printf 'EXTERNAL-HDR\n' > "$s/external-include/libfprint-2/fprint.h"
    ln -s "$s/external-include" "$s/usrlocal/include"
    write_runner_header "$s"
    append_optin_source_snippet "$s"
    run_snippet "$s"

    assert_eq "1" "$(cat "$s/run.rc")" "parent alias headers: rc 1 (canonical parent escapes)"
    assert_absent "$s/ninja-install.called" "parent alias headers: ninja install never invoked"
    assert_eq "EXTERNAL-HDR" "$(cat "$s/external-include/libfprint-2/fprint.h")" "parent alias headers: external header intact"
    assert_not_contains "sudo rm -rf -- $s/usrlocal/include" "$(calls_log "$s")" "parent alias headers: external dir never targeted for removal"
}

test_source_parent_alias_inside_proceeds() {
    setup_case_sandbox "src-parent-alias-inside"
    local s="$CASE_SANDBOX"
    setup_source_fixture "$s" valid
    # Real dir is nested (lib/<arch>/realdir) so only the alias path
    # matches the lib/*/libfprint-2.so* glob, not the real path twice.
    mkdir -p "$s/usrlocal/lib/x86_64-linux-gnu/realdir"
    printf 'ALIAS-INSIDE\n' > "$s/usrlocal/lib/x86_64-linux-gnu/realdir/libfprint-2.so.9"
    ln -s x86_64-linux-gnu/realdir "$s/usrlocal/lib/alias"
    write_runner_header "$s"
    append_optin_source_snippet "$s"
    run_snippet "$s"

    assert_eq "0" "$(cat "$s/run.rc")" "parent alias inside /usr/local: opt-in install rc 0"
    assert_present "$s/ninja-install.called" "parent alias inside: ninja install invoked"
    assert_absent "$s/usrlocal/lib/x86_64-linux-gnu/realdir/libfprint-2.so.9" "parent alias inside: conflict removed via alias"
    if manifest_record_backup_ok "$s" "$s/usrlocal/lib/alias/libfprint-2.so.9"; then
        ok
    else
        fail "parent alias inside: manifest backup record for alias-path conflict"
    fi
}

test_source_parent_lib_itself_aliased_refuses() {
    setup_case_sandbox "src-parent-lib-aliased"
    local s="$CASE_SANDBOX"
    setup_source_fixture "$s" valid
    mkdir -p "$s/external-lib2" "$s/usrlocal"
    printf 'LIB-ALIAS\n' > "$s/external-lib2/libfprint-2.so"
    ln -s "$s/external-lib2" "$s/usrlocal/lib"
    write_runner_header "$s"
    append_optin_source_snippet "$s"
    run_snippet "$s"

    assert_eq "1" "$(cat "$s/run.rc")" "parent /usr/local/lib itself aliased: rc 1"
    assert_absent "$s/ninja-install.called" "parent lib aliased: ninja install never invoked"
    assert_eq "LIB-ALIAS" "$(cat "$s/external-lib2/libfprint-2.so")" "parent lib aliased: external bytes intact"
    assert_not_contains "sudo rm -rf -- $s/usrlocal/lib" "$(calls_log "$s")" "parent lib aliased: nothing removed"
}

test_source_leaf_external_dir_refuses() {
    # Leaf (not parent) symlink to an external directory. Parent is
    # inside /usr/local, so only the leaf allowed-prefix policy can
    # refuse; the snippet tightens the env to exclude the external dir.
    setup_case_sandbox "src-leaf-external-dir"
    local s="$CASE_SANDBOX"
    setup_source_fixture "$s" valid
    mkdir -p "$s/external-headers" "$s/usrlocal/include"
    printf 'EXTERNAL-HDR\n' > "$s/external-headers/fprint.h"
    ln -s "$s/external-headers" "$s/usrlocal/include/libfprint-2"
    write_runner_header "$s"
    cat >> "$s/run.sh" << 'EOF'
export CRFPMOC_DIR="$SANDBOX/crfpmoc"
export CROS_ENABLEMENT_ALLOWED_PREFIXES="$SANDBOX/usrlocal/ $SANDBOX/usr/ /etc/ /usr/ /lib/ /lib64/ /opt/ /var/lib/fprint/"
CLEAN_LOCAL_LIBFPRINT=1
install_fp_from_source
EOF
    run_snippet "$s"

    assert_eq "1" "$(cat "$s/run.rc")" "leaf -> external dir: rc 1 (leaf policy)"
    assert_absent "$s/ninja-install.called" "leaf -> external dir: ninja install never invoked"
    assert_eq "EXTERNAL-HDR" "$(cat "$s/external-headers/fprint.h")" "leaf -> external dir: external header intact"
    assert_eq "$s/external-headers" "$(readlink "$s/usrlocal/include/libfprint-2")" "leaf -> external dir: link intact"
    assert_contains "leaf symlink" "$(run_log "$s")" "leaf -> external dir: leaf refusal logged"
    assert_not_contains "sudo rm -rf -- $s/usrlocal/include" "$(calls_log "$s")" "leaf -> external dir: nothing removed"
}

test_source_leaf_dangling_inside_proceeds_rollback() {
    setup_case_sandbox "src-leaf-dangling-inside"
    local s="$CASE_SANDBOX"
    setup_source_fixture "$s" valid
    mkdir -p "$s/usrlocal/lib"
    ln -s libfprint-2.so.9.9.9 "$s/usrlocal/lib/libfprint-2.so.2"
    write_runner_header "$s"
    append_optin_source_snippet "$s"
    run_snippet "$s"

    assert_eq "0" "$(cat "$s/run.rc")" "leaf dangling-inside: opt-in install rc 0"
    assert_present "$s/ninja-install.called" "leaf dangling-inside: ninja install invoked"
    assert_absent "$s/usrlocal/lib/libfprint-2.so.2" "leaf dangling-inside: dangling link removed under opt-in"
    write_runner_header "$s"
    cat >> "$s/run.sh" << 'EOF'
rollback_component fingerprint
EOF
    run_snippet "$s"
    assert_eq "0" "$(cat "$s/run.rc")" "leaf dangling-inside: rollback rc 0"
    assert_present "$s/usrlocal/lib/libfprint-2.so.2" "leaf dangling-inside: rollback restored the link"
    assert_eq "libfprint-2.so.9.9.9" "$(readlink "$s/usrlocal/lib/libfprint-2.so.2")" "leaf dangling-inside: restored link target unchanged"
}

test_source_newline_conflict_refuses() {
    setup_case_sandbox "src-newline-conflict"
    local s="$CASE_SANDBOX"
    setup_source_fixture "$s" valid
    mkdir -p "$s/usrlocal/lib"
    printf 'NORMAL-SO\n' > "$s/usrlocal/lib/libfprint-2.so"
    local newline_name=$'libfprint-2.so.2\ninjected'
    printf 'NEWLINE-SO\n' > "$s/usrlocal/lib/$newline_name"
    printf 'SENTINEL\n' > "$s/crfpmoc/injected"
    write_runner_header "$s"
    append_optin_source_snippet "$s"
    run_snippet "$s"

    assert_eq "1" "$(cat "$s/run.rc")" "newline filename: rc 1 (preflight refusal)"
    assert_absent "$s/ninja-install.called" "newline filename: ninja install never invoked"
    assert_eq "NORMAL-SO" "$(cat "$s/usrlocal/lib/libfprint-2.so")" "newline filename: normal conflict intact"
    assert_eq "NEWLINE-SO" "$(cat "$s/usrlocal/lib/$newline_name")" "newline filename: newline-named conflict intact"
    assert_eq "SENTINEL" "$(cat "$s/crfpmoc/injected")" "newline filename: fragment-basename sentinel in build cwd untouched"
    assert_contains "control characters" "$(run_log "$s")" "newline filename: control-character refusal logged"
    assert_not_contains "install_packages" "$(calls_log "$s")" "newline filename: refused before build deps"
    assert_not_contains "sudo rm" "$(calls_log "$s")" "newline filename: no removal attempted"
    assert_absent "$s/manifest/install-manifest.json" "newline filename: no fragment (or any) manifest records written"
}

test_source_default_refusal_no_side_effects() {
    # Explicit --source through _install_fp_body: preflight (body call
    # site, before udev) must refuse with the seeded manifest
    # byte-identical, no build-dep install, no udev sudo-install, no
    # meson-plan backup records. configure_udev_and_sleep_hook is
    # deliberately NOT stubbed here: the real one must never run.
    setup_case_sandbox "src-default-no-side-effects"
    local s="$CASE_SANDBOX"
    setup_source_fixture "$s" valid
    seed_local_conflicts "$s"
    append_manifest_record "$s" "$s/usr/lib/seeded-marker" "fingerprint" "true" "-"
    snapshot_manifest "$s"
    write_runner_header "$s"
    cat >> "$s/run.sh" << 'EOF'
export CRFPMOC_DIR="$SANDBOX/crfpmoc"
check_dmi_board() { return 0; }
check_cros_fp_device() { return 0; }
INSTALL_MODE=source
rc=0
_install_fp_body || rc=$?
printf '%s\n' "$rc" > "$SANDBOX/fn.rc"
EOF
    run_snippet "$s"

    assert_eq "1" "$(cat "$s/fn.rc" 2> /dev/null || echo MISSING)" "default refusal (explicit source body): rc 1"
    assert_manifest_unchanged "$s"
    assert_not_contains "/usr/lib/libfprint-2.so.2" "$(cat "$s/manifest/install-manifest.json")" "default refusal: no /usr meson-plan records written"
    assert_not_contains "install_packages" "$(calls_log "$s")" "default refusal: no build-dep install attempted (preflight before deps)"
    assert_not_contains "sudo install" "$(calls_log "$s")" "default refusal: no udev sudo-install attempted (preflight before udev)"
    assert_absent "$s/ninja-install.called" "default refusal: ninja install never invoked"
    assert_conflict_tree_intact "$s"
    assert_not_contains "sudo rm -rf -- $s/usrlocal" "$(calls_log "$s")" "default refusal: nothing removed"
}

test_source_env_inherited_clean_flag_refused() {
    # Behavioral env-inheritance proof: the runner presets
    # CLEAN_LOCAL_LIBFPRINT=1 in the environment (run_snippet_inherit_
    # clean does not unset it) and the snippet never assigns it, so the
    # installer's unconditional reset to 0 must keep the refusal.
    setup_case_sandbox "src-env-inherit-clean"
    local s="$CASE_SANDBOX"
    setup_source_fixture "$s" valid
    seed_local_conflicts "$s"
    write_runner_header "$s"
    cat >> "$s/run.sh" << 'EOF'
export CRFPMOC_DIR="$SANDBOX/crfpmoc"
install_fp_from_source
EOF
    run_snippet_inherit_clean "$s"

    assert_eq "1" "$(cat "$s/run.rc")" "env-inherited CLEAN_LOCAL_LIBFPRINT=1: still refuses rc 1"
    assert_absent "$s/ninja-install.called" "env-inherited flag: ninja install never invoked"
    assert_conflict_tree_intact "$s"
    assert_not_contains "sudo rm -rf -- $s/usrlocal" "$(calls_log "$s")" "env-inherited flag: nothing removed"
}

test_source_toctou_mutation_aborts() {
    # cp stub replaces libfprint-2.so.2.0.0 (new inode) after its backup
    # cp; the backup copy (old bytes) no longer matches the current
    # source, so the torn-copy compare aborts at the backup stage
    # (the captured full identity would also mismatch at removal):
    # mutated file intact, no ninja install.
    setup_case_sandbox "src-toctou-mutate"
    local s="$CASE_SANDBOX"
    setup_source_fixture "$s" valid
    seed_local_conflicts "$s"
    local target="$s/usrlocal/lib/x86_64-linux-gnu/libfprint-2.so.2.0.0"
    write_runner_header "$s"
    cat >> "$s/run.sh" << 'EOF'
export CRFPMOC_DIR="$SANDBOX/crfpmoc"
CLEAN_LOCAL_LIBFPRINT=1
export STUB_CP_MUTATE_SOURCE_BASENAME=libfprint-2.so.2.0.0
install_fp_from_source
EOF
    run_snippet "$s"

    assert_eq "1" "$(cat "$s/run.rc")" "TOCTOU mutation: rc 1 (backup-stage torn abort)"
    assert_absent "$s/ninja-install.called" "TOCTOU mutation: ninja install never invoked"
    assert_eq "MUTATED-AFTER-BACKUP" "$(cat "$target")" "TOCTOU mutation: mutated file intact (not removed)"
    assert_contains "TOCTOU abort" "$(run_log "$s")" "TOCTOU mutation: abort logged"
    assert_not_contains "rm -rf -- $target" "$(calls_log "$s")" "TOCTOU mutation: mutated target never rm-targeted"
    # R2-P5: the torn-copy compare now aborts at the backup stage for
    # this candidate (second in enumeration order), so only the
    # candidates backed up before it have manifest backup records;
    # later conflicts are simply not reached (and not removed).
    # R72-14: the aborted candidate itself is UNPUBLISHED — no manifest
    # record may bind its rejected backup as the restorable original.
    if manifest_record_backup_ok "$s" "$s/usrlocal/lib/x86_64-linux-gnu/libfprint-2.so.2"; then
        ok
    else
        fail "TOCTOU mutation: earlier symlink backup recorded before the mutated candidate"
    fi
    assert_no_manifest_record "$s" "$target"
    assert_eq "MANUAL-PC" "$(cat "$s/usrlocal/lib/x86_64-linux-gnu/pkgconfig/libfprint-2.pc")" "TOCTOU mutation: later conflicts intact"
}

test_source_torn_backup_dest_aborts_unpublished() {
    # R72-14: the cp stub X-fills the backup DEST itself after a
    # successful copy of libfprint-2.so.2.0.0 (source untouched). The
    # verified-backup compare must abort rc 1 UNPUBLISHED: live file
    # intact at its inode and never rm-targeted, no ninja install, no
    # manifest record for the torn target, its rejected backup copy
    # orphan-removed from under backups/, staged journal aborted, and
    # the earlier symlink conflict's record present.
    setup_case_sandbox "src-torn-backup-dest-unpublished"
    local s="$CASE_SANDBOX"
    setup_source_fixture "$s" valid
    seed_local_conflicts "$s"
    local target="$s/usrlocal/lib/x86_64-linux-gnu/libfprint-2.so.2.0.0"
    local inode_before=""
    inode_before="$(stat -c '%i' -- "$target")"
    write_runner_header "$s"
    cat >> "$s/run.sh" << 'EOF'
export CRFPMOC_DIR="$SANDBOX/crfpmoc"
CLEAN_LOCAL_LIBFPRINT=1
export STUB_CP_MUTATE_BACKUP_DEST_BASENAME=libfprint-2.so.2.0.0
install_fp_from_source
EOF
    run_snippet "$s"

    assert_eq "1" "$(cat "$s/run.rc")" "torn backup dest: rc 1 (torn abort)"
    assert_absent "$s/ninja-install.called" "torn backup dest: ninja install never invoked"
    assert_absent "$s/backups/.meson-plan-journal.json" "torn backup dest: staged journal aborted (absent)"
    assert_eq "MANUAL-SO-2.0.0" "$(cat "$target")" "torn backup dest: live bytes intact (not removed)"
    assert_eq "$inode_before" "$(stat -c '%i' -- "$target" 2> /dev/null || echo MISSING)" "torn backup dest: live inode unchanged"
    assert_not_contains "rm -rf -- $target" "$(calls_log "$s")" "torn backup dest: live target never rm-targeted"
    assert_contains "backup copy does not match captured source (TOCTOU abort)" "$(run_log "$s")" "torn backup dest: torn-copy abort logged"
    assert_no_manifest_record "$s" "$target"
    if find "$s/backups" -path "*libfprint-2.so.2.0.0*" -print | grep -q .; then
        fail "torn backup dest: rejected backup copy absent under backups/"
    else
        ok
    fi
    if manifest_record_backup_ok "$s" "$s/usrlocal/lib/x86_64-linux-gnu/libfprint-2.so.2"; then
        ok
    else
        fail "torn backup dest: earlier conflict backup recorded before the torn candidate"
    fi
}

test_source_torn_backup_retry_reverifies() {
    # R72-14 retry: a torn-backup abort publishes nothing for the torn
    # target, so a retry must copy + verify it FRESH (not skip on a
    # bound first-wins record). Attempt 1 torn-aborts; the dest hook is
    # re-armed by deleting its marker and attempt 2 torn-aborts again
    # (cp count for the source proves the fresh copy); attempt 3 with
    # the hook off succeeds: backed up, removed, ninja install runs.
    # P3 aborts the staged journal on each abort, so retries need no
    # force-classify handling.
    setup_case_sandbox "src-torn-backup-retry"
    local s="$CASE_SANDBOX"
    setup_source_fixture "$s" valid
    seed_local_conflicts "$s"
    local target="$s/usrlocal/lib/x86_64-linux-gnu/libfprint-2.so.2.0.0"
    local marker="$s/cp-mutate-backup-dest.done"
    local inode_before=""
    inode_before="$(stat -c '%i' -- "$target")"
    local cp_count=""

    write_runner_header "$s"
    cat >> "$s/run.sh" << 'EOF'
export CRFPMOC_DIR="$SANDBOX/crfpmoc"
CLEAN_LOCAL_LIBFPRINT=1
export STUB_CP_MUTATE_BACKUP_DEST_BASENAME=libfprint-2.so.2.0.0
install_fp_from_source
EOF
    run_snippet "$s"
    assert_eq "1" "$(cat "$s/run.rc")" "torn retry attempt 1: rc 1 (torn abort)"
    assert_absent "$s/ninja-install.called" "torn retry attempt 1: ninja install never invoked"
    assert_eq "MANUAL-SO-2.0.0" "$(cat "$target")" "torn retry attempt 1: live bytes intact"
    assert_eq "$inode_before" "$(stat -c '%i' -- "$target" 2> /dev/null || echo MISSING)" "torn retry attempt 1: live inode unchanged"
    assert_no_manifest_record "$s" "$target"
    assert_absent "$s/backups/.meson-plan-journal.json" "torn retry attempt 1: staged journal aborted (absent)"
    assert_present "$marker" "torn retry: dest hook marker present (delete it to re-arm)"

    rm -f -- "$marker"
    write_runner_header "$s"
    cat >> "$s/run.sh" << 'EOF'
export CRFPMOC_DIR="$SANDBOX/crfpmoc"
CLEAN_LOCAL_LIBFPRINT=1
export STUB_CP_MUTATE_BACKUP_DEST_BASENAME=libfprint-2.so.2.0.0
install_fp_from_source
EOF
    run_snippet "$s"
    assert_eq "1" "$(cat "$s/run.rc")" "torn retry attempt 2 (hook re-armed): rc 1 (fresh copy torn-aborts again)"
    assert_absent "$s/ninja-install.called" "torn retry attempt 2: ninja install never invoked"
    assert_eq "MANUAL-SO-2.0.0" "$(cat "$target")" "torn retry attempt 2: live bytes intact (not deleted)"
    assert_eq "$inode_before" "$(stat -c '%i' -- "$target" 2> /dev/null || echo MISSING)" "torn retry attempt 2: live inode unchanged"
    assert_no_manifest_record "$s" "$target"
    assert_not_contains "rm -rf -- $target" "$(calls_log "$s")" "torn retry attempt 2: live target never rm-targeted"
    cp_count="$(grep -c "^cp -a $target " "$s/calls.log" || true)"
    if [ "$cp_count" -ge 2 ]; then
        ok
    else
        fail "torn retry attempt 2: fresh backup cp per attempt (cp count >= 2, got $cp_count)"
    fi

    write_runner_header "$s"
    cat >> "$s/run.sh" << 'EOF'
export CRFPMOC_DIR="$SANDBOX/crfpmoc"
CLEAN_LOCAL_LIBFPRINT=1
install_fp_from_source
EOF
    run_snippet "$s"
    assert_eq "0" "$(cat "$s/run.rc")" "torn retry attempt 3 (hook off): rc 0"
    assert_present "$s/ninja-install.called" "torn retry attempt 3: ninja install invoked"
    assert_conflict_tree_removed "$s"
    assert_conflicts_backed_up "$s"
}

test_source_torn_backup_rollback_alone_does_not_overwrite() {
    # R72-14: single-conflict seed torn-aborts unpublished; a lone
    # rollback_component afterwards must leave the live bytes exactly
    # as they were (the rejected X-filled backup is bound to no
    # record, so rollback has nothing to restore over the live file).
    setup_case_sandbox "src-torn-backup-rollback-alone"
    local s="$CASE_SANDBOX"
    setup_source_fixture "$s" valid
    mkdir -p "$s/usrlocal/lib"
    local target="$s/usrlocal/lib/libfprint-2.so"
    printf 'SINGLE-LIVE-BYTES\n' > "$target"
    local inode_before=""
    inode_before="$(stat -c '%i' -- "$target")"
    write_runner_header "$s"
    cat >> "$s/run.sh" << 'EOF'
export CRFPMOC_DIR="$SANDBOX/crfpmoc"
CLEAN_LOCAL_LIBFPRINT=1
export STUB_CP_MUTATE_BACKUP_DEST_BASENAME=libfprint-2.so
install_fp_from_source
EOF
    run_snippet "$s"

    assert_eq "1" "$(cat "$s/run.rc")" "torn rollback-alone: rc 1 (torn abort)"
    assert_absent "$s/ninja-install.called" "torn rollback-alone: ninja install never invoked"
    assert_eq "SINGLE-LIVE-BYTES" "$(cat "$target")" "torn rollback-alone: live bytes intact after abort"
    assert_no_manifest_record "$s" "$target"
    if find "$s/backups" -path "*usrlocal/lib/libfprint-2.so" -print | grep -q .; then
        fail "torn rollback-alone: rejected backup copy absent under backups/"
    else
        ok
    fi
    write_runner_header "$s"
    cat >> "$s/run.sh" << 'EOF'
rollback_component fingerprint
EOF
    run_snippet "$s"
    assert_eq "0" "$(cat "$s/run.rc")" "torn rollback-alone: rollback rc 0"
    assert_eq "SINGLE-LIVE-BYTES" "$(cat "$target")" "torn rollback-alone: live bytes unchanged by rollback (no overwrite)"
    assert_eq "$inode_before" "$(stat -c '%i' -- "$target" 2> /dev/null || echo MISSING)" "torn rollback-alone: live inode unchanged by rollback"
    assert_no_manifest_record "$s" "$target"
}

test_source_hash_failure_backup_aborts_unpublished() {
    # R72-14: sha256sum fails once for a backup-copy path
    # (STUB_SHA256SUM_FAIL_BACKUP_ONCE=1). The verified backup must
    # abort rc 1 at "cannot hash backup copy" UNPUBLISHED (live intact,
    # no record, no staged backup/journal); the retry succeeds rc 0
    # because the hook is once-only (its marker persists).
    setup_case_sandbox "src-hash-failure-backup-unpublished"
    local s="$CASE_SANDBOX"
    setup_source_fixture "$s" valid
    mkdir -p "$s/usrlocal/lib"
    local target="$s/usrlocal/lib/libfprint-2.so"
    printf 'HASH-LIVE-BYTES\n' > "$target"
    local inode_before=""
    inode_before="$(stat -c '%i' -- "$target")"
    write_runner_header "$s"
    cat >> "$s/run.sh" << 'EOF'
export CRFPMOC_DIR="$SANDBOX/crfpmoc"
CLEAN_LOCAL_LIBFPRINT=1
export STUB_SHA256SUM_FAIL_BACKUP_ONCE=1
install_fp_from_source
EOF
    run_snippet "$s"

    assert_eq "1" "$(cat "$s/run.rc")" "hash failure backup: rc 1 (cannot hash backup copy abort)"
    assert_absent "$s/ninja-install.called" "hash failure backup: ninja install never invoked"
    assert_absent "$s/backups/.meson-plan-journal.json" "hash failure backup: staged journal aborted (absent)"
    assert_contains "cannot hash backup copy" "$(run_log "$s")" "hash failure backup: cannot-hash-backup reason logged"
    assert_eq "HASH-LIVE-BYTES" "$(cat "$target")" "hash failure backup: live bytes intact"
    assert_eq "$inode_before" "$(stat -c '%i' -- "$target" 2> /dev/null || echo MISSING)" "hash failure backup: live inode unchanged"
    assert_no_manifest_record "$s" "$target"
    if find "$s/backups" -path "*usrlocal/lib/libfprint-2.so" -print | grep -q .; then
        fail "hash failure backup: rejected backup copy absent under backups/"
    else
        ok
    fi

    write_runner_header "$s"
    cat >> "$s/run.sh" << 'EOF'
export CRFPMOC_DIR="$SANDBOX/crfpmoc"
CLEAN_LOCAL_LIBFPRINT=1
export STUB_SHA256SUM_FAIL_BACKUP_ONCE=1
install_fp_from_source
EOF
    run_snippet "$s"
    assert_eq "0" "$(cat "$s/run.rc")" "hash failure backup retry: rc 0 (hook once-only)"
    assert_present "$s/ninja-install.called" "hash failure backup retry: ninja install invoked"
    assert_absent "$target" "hash failure backup retry: conflict removed after verified backup"
    if manifest_record_backup_ok "$s" "$target"; then
        ok
    else
        fail "hash failure backup retry: manifest backup record for the conflict"
    fi
}

test_source_torn_abort_preserves_preexisting_first_wins() {
    # R72-14: a legitimately bound first-wins record (seeded for the
    # soname symlink conflict, bound backup a cp -a-style symlink)
    # must stay byte-identical — record JSON (whole-manifest snapshot),
    # bound backup link and inode, and the tracked live link — when a
    # torn abort on the NEXT conflict (.so.2.0.0) fires. The torn
    # target itself stays unpublished and intact.
    setup_case_sandbox "src-torn-abort-preserves-first-wins"
    local s="$CASE_SANDBOX"
    setup_source_fixture "$s" valid
    seed_local_conflicts "$s"
    local tracked="$s/usrlocal/lib/x86_64-linux-gnu/libfprint-2.so.2"
    local bound="$s/backups/20260101_000000$tracked"
    mkdir -p "$(dirname "$bound")"
    ln -s libfprint-2.so.2.0.0 "$bound"
    append_manifest_record "$s" "$tracked" "fingerprint" "true" "$bound"
    snapshot_manifest "$s"
    local bound_inode_before="" bound_link_before=""
    bound_inode_before="$(stat -c '%i' -- "$bound")"
    bound_link_before="$(readlink "$bound")"
    local target="$s/usrlocal/lib/x86_64-linux-gnu/libfprint-2.so.2.0.0"
    local inode_before=""
    inode_before="$(stat -c '%i' -- "$target")"
    write_runner_header "$s"
    cat >> "$s/run.sh" << 'EOF'
export CRFPMOC_DIR="$SANDBOX/crfpmoc"
CLEAN_LOCAL_LIBFPRINT=1
export STUB_CP_MUTATE_BACKUP_DEST_BASENAME=libfprint-2.so.2.0.0
install_fp_from_source
EOF
    run_snippet "$s"

    assert_eq "1" "$(cat "$s/run.rc")" "torn preserves first-wins: rc 1 (torn abort on next conflict)"
    assert_absent "$s/ninja-install.called" "torn preserves first-wins: ninja install never invoked"
    assert_absent "$s/backups/.meson-plan-journal.json" "torn preserves first-wins: staged journal aborted (absent)"
    assert_manifest_unchanged "$s"
    assert_no_manifest_record "$s" "$target"
    assert_eq "$bound_link_before" "$(readlink "$bound" 2> /dev/null || echo MISSING)" "torn preserves first-wins: bound backup link byte-identical"
    assert_eq "$bound_inode_before" "$(stat -c '%i' -- "$bound" 2> /dev/null || echo MISSING)" "torn preserves first-wins: bound backup inode unchanged (zero writes)"
    assert_eq "libfprint-2.so.2.0.0" "$(readlink "$tracked" 2> /dev/null || echo MISSING)" "torn preserves first-wins: tracked live link intact"
    assert_eq "MANUAL-SO-2.0.0" "$(cat "$target")" "torn preserves first-wins: torn target live bytes intact"
    assert_eq "$inode_before" "$(stat -c '%i' -- "$target" 2> /dev/null || echo MISSING)" "torn preserves first-wins: torn target inode unchanged"
    if find "$s/backups" -path "*libfprint-2.so.2.0.0*" -print | grep -q .; then
        fail "torn preserves first-wins: rejected backup copy absent under backups/"
    else
        ok
    fi
}

test_backup_conflict_verified_relative_target_refuses() {
    # P5 Nit 4 defense-in-depth (direct): _backup_conflict_verified
    # mirrors lib's non-absolute-TARGET bind refusal, placed pre-lock
    # after the DRY_RUN delegate and the tracked guard. A relative
    # target must rc 1 with no backup created, no manifest record, and
    # no lock taken (the refusal is pre-lock, so nothing to unlock).
    setup_case_sandbox "backup-conflict-relative-target"
    local s="$CASE_SANDBOX"
    printf 'RELATIVE-LIVE-BYTES\n' > "$s/relative-conflict.txt"
    write_runner_header "$s"
    cat >> "$s/run.sh" << 'EOF'
DRY_RUN=0
rc=0
_backup_conflict_verified "relative-conflict.txt" "$SANDBOX" || rc=$?
printf '%s\n' "$rc" > "$SANDBOX/fn.rc"
EOF
    run_snippet "$s"

    assert_eq "1" "$(cat "$s/fn.rc" 2> /dev/null || echo MISSING)" "relative conflict target: rc 1 (non-absolute refusal)"
    assert_contains "conflicting artifact path relative-conflict.txt is not absolute; refusing" "$(run_log "$s")" "relative conflict target: non-absolute refusal logged"
    assert_eq "RELATIVE-LIVE-BYTES" "$(cat "$s/relative-conflict.txt")" "relative conflict target: live file intact"
    assert_no_manifest_record "$s" "relative-conflict.txt"
    if [ -d "$s/backups" ] && [ -n "$(find "$s/backups" -mindepth 1 -print -quit)" ]; then
        fail "relative conflict target: no backup created under backups/"
    else
        ok
    fi
}

test_source_fifo_conflict_refuses() {
    setup_case_sandbox "src-fifo-conflict"
    local s="$CASE_SANDBOX"
    setup_source_fixture "$s" valid
    mkdir -p "$s/usrlocal/lib"
    mkfifo "$s/usrlocal/lib/libfprint-2.so.fifo"
    write_runner_header "$s"
    append_optin_source_snippet "$s"
    run_snippet "$s"

    assert_eq "1" "$(cat "$s/run.rc")" "fifo conflict: rc 1 (special-file refusal)"
    assert_absent "$s/ninja-install.called" "fifo conflict: ninja install never invoked"
    if [ -p "$s/usrlocal/lib/libfprint-2.so.fifo" ]; then
        ok
    else
        fail "fifo conflict: fifo intact"
    fi
    assert_contains "special file" "$(run_log "$s")" "fifo conflict: refusal reason logged"
    assert_not_contains "sudo rm -rf -- $s/usrlocal" "$(calls_log "$s")" "fifo conflict: nothing removed"
}

test_source_nested_fifo_in_headers_refuses() {
    # R72-13: a FIFO nested inside the headers conflict directory is an
    # unsupported descendant: refuse in the early preflight (rc 1),
    # before build deps, with the whole tree (FIFO included) intact.
    # A dry-run preview of the same tree logs would-refuse-invalid.
    setup_case_sandbox "src-nested-fifo-refuses"
    local s="$CASE_SANDBOX"
    setup_source_fixture "$s" valid
    seed_local_conflicts "$s"
    mkfifo "$s/usrlocal/include/libfprint-2/sub/pipe.fifo"
    write_runner_header "$s"
    append_optin_source_snippet "$s"
    run_snippet "$s"

    assert_eq "1" "$(cat "$s/run.rc")" "nested fifo: rc 1 (unsupported descendant refusal)"
    assert_absent "$s/ninja-install.called" "nested fifo: ninja install never invoked"
    assert_eq "MANUAL-HDR" "$(cat "$s/usrlocal/include/libfprint-2/fprint.h")" "nested fifo: fprint.h intact"
    assert_eq "MANUAL-HDR-SUB" "$(cat "$s/usrlocal/include/libfprint-2/sub/extra.h")" "nested fifo: extra.h intact"
    if [ -p "$s/usrlocal/include/libfprint-2/sub/pipe.fifo" ]; then
        ok
    else
        fail "nested fifo: fifo intact"
    fi
    assert_not_contains "install_packages" "$(calls_log "$s")" "nested fifo: refused in preflight before build deps"
    assert_not_contains "sudo rm" "$(calls_log "$s")" "nested fifo: nothing removed"
    assert_no_manifest_record "$s" "$s/usrlocal/include/libfprint-2"
    assert_contains "unsupported descendant" "$(run_log "$s")" "nested fifo: unsupported descendant reason logged"

    # Dry-run preview: would-refuse-invalid, rc 0, zero writes.
    write_runner_header "$s"
    cat >> "$s/run.sh" << 'EOF'
export CRFPMOC_DIR="$SANDBOX/crfpmoc"
export DRY_RUN=1
CLEAN_LOCAL_LIBFPRINT=1
install_fp_from_source
EOF
    run_snippet "$s"
    assert_eq "0" "$(cat "$s/run.rc")" "nested fifo dry: rc 0 (preview)"
    assert_contains "would-refuse-invalid:" "$(run_log "$s")" "nested fifo dry: would-refuse-invalid preview logged"
    assert_contains "unsupported descendant" "$(run_log "$s")" "nested fifo dry: unsupported descendant reason in preview"
    assert_eq "MANUAL-HDR" "$(cat "$s/usrlocal/include/libfprint-2/fprint.h")" "nested fifo dry: fprint.h intact"
    assert_absent "$s/ninja-install.called" "nested fifo dry: no ninja install"
    assert_no_manifest_record "$s" "$s/usrlocal/include/libfprint-2"
}

test_source_mount_boundary_refuses() {
    # R72-13 mountinfo boundary (files and directories): a mountpoint
    # strictly inside the headers candidate, or the candidate itself
    # mounted (any root/device/bind, root / included), refuses; an
    # unreadable mountinfo refuses file and directory conflicts alike;
    # a malformed mountinfo line refuses a directory conflict, as
    # does an empty (zero-line) mountinfo. Ancestor/prefix-sibling
    # mountpoints do not refuse. The copied installer reads the
    # sandbox mountinfo.fixture via the prepare rewrite (production
    # reads the literal /proc/self/mountinfo, no env override).
    # Fixture mountpoints use the realpath-resolved sandbox candidate
    # path, matching canonical mountinfo paths.
    assert_not_contains "_CROS_CONFLICT_MOUNTINFO_FILE" "$(cat "$REPO_ROOT/fingerprint/install-fingerprint.sh")" "mount boundary static: production installer has no mountinfo env override"
    setup_case_sandbox "src-mount-nested"
    local s="$CASE_SANDBOX"
    setup_source_fixture "$s" valid
    seed_local_conflicts "$s"
    local headers_real=""
    headers_real="$(realpath "$s/usrlocal/include/libfprint-2")"
    printf '%s\n' \
        "36 25 8:1 / / rw,relatime - ext4 /dev/sda1 rw" \
        "37 36 8:1 /some/subdir $headers_real/sub rw,relatime - ext4 /dev/sda1 rw" \
        > "$s/mountinfo.fixture"
    write_runner_header "$s"
    cat >> "$s/run.sh" << 'EOF'
export CRFPMOC_DIR="$SANDBOX/crfpmoc"
CLEAN_LOCAL_LIBFPRINT=1
install_fp_from_source
EOF
    run_snippet "$s"
    assert_eq "1" "$(cat "$s/run.rc")" "mount nested: rc 1 (nested mountpoint refusal)"
    assert_absent "$s/ninja-install.called" "mount nested: ninja install never invoked"
    assert_conflict_tree_intact "$s"
    assert_not_contains "install_packages" "$(calls_log "$s")" "mount nested: refused in preflight before build deps"
    assert_not_contains "sudo rm" "$(calls_log "$s")" "mount nested: nothing removed"
    assert_contains "nested mountpoint" "$(run_log "$s")" "mount nested: nested mountpoint reason logged"

    # Candidate itself a mountpoint with root != /.
    setup_case_sandbox "src-mount-candidate-nonroot"
    s="$CASE_SANDBOX"
    setup_source_fixture "$s" valid
    seed_local_conflicts "$s"
    headers_real="$(realpath "$s/usrlocal/include/libfprint-2")"
    printf '%s\n' \
        "36 25 8:1 / / rw,relatime - ext4 /dev/sda1 rw" \
        "38 36 8:1 /some/subdir $headers_real rw,relatime - ext4 /dev/sda1 rw" \
        > "$s/mountinfo.fixture"
    write_runner_header "$s"
    cat >> "$s/run.sh" << 'EOF'
export CRFPMOC_DIR="$SANDBOX/crfpmoc"
CLEAN_LOCAL_LIBFPRINT=1
install_fp_from_source
EOF
    run_snippet "$s"
    assert_eq "1" "$(cat "$s/run.rc")" "mount candidate non-/ root: rc 1 (mountpoint refusal)"
    assert_absent "$s/ninja-install.called" "mount candidate non-/ root: ninja install never invoked"
    assert_conflict_tree_intact "$s"
    assert_not_contains "install_packages" "$(calls_log "$s")" "mount candidate non-/ root: refused in preflight before build deps"
    assert_contains "itself a mountpoint" "$(run_log "$s")" "mount candidate non-/ root: candidate mountpoint reason logged"

    # Candidate itself a mountpoint with root / (plus unrelated
    # mountpoints): refused -- root/device/bind are irrelevant (rm -rf
    # on a mountpoint root deletes its contents before EBUSY). The
    # candidate root is octal-encoded (\057) to exercise decode; the
    # \057 line is kept to pin that root / no longer allows removal.
    setup_case_sandbox "src-mount-candidate-root"
    s="$CASE_SANDBOX"
    setup_source_fixture "$s" valid
    seed_headers_only_conflict "$s"
    headers_real="$(realpath "$s/usrlocal/include/libfprint-2")"
    printf '%s\n' \
        "36 25 8:1 / / rw,relatime - ext4 /dev/sda1 rw" \
        "37 36 8:1 /some/subdir /some/other/place rw,relatime - ext4 /dev/sda1 rw" \
        "38 36 8:2 \\057 $headers_real rw,relatime - ext4 /dev/sda2 rw" \
        > "$s/mountinfo.fixture"
    write_runner_header "$s"
    cat >> "$s/run.sh" << 'EOF'
export CRFPMOC_DIR="$SANDBOX/crfpmoc"
CLEAN_LOCAL_LIBFPRINT=1
install_fp_from_source
EOF
    run_snippet "$s"
    assert_eq "1" "$(cat "$s/run.rc")" "mount candidate root /: rc 1 (mountpoint refusal regardless of root)"
    assert_absent "$s/ninja-install.called" "mount candidate root /: ninja install never invoked"
    assert_eq "MANUAL-HDR" "$(cat "$s/usrlocal/include/libfprint-2/fprint.h")" "mount candidate root /: headers intact"
    assert_eq "MANUAL-HDR-SUB" "$(cat "$s/usrlocal/include/libfprint-2/sub/extra.h")" "mount candidate root /: nested headers intact"
    assert_not_contains "install_packages" "$(calls_log "$s")" "mount candidate root /: refused in preflight before build deps"
    assert_not_contains "sudo rm -rf -- $s/usrlocal/include/libfprint-2" "$(calls_log "$s")" "mount candidate root /: candidate never rm-targeted"
    assert_contains "itself a mountpoint" "$(run_log "$s")" "mount candidate root /: candidate mountpoint reason logged"

    # Unreadable mountinfo (fixture removed): a directory
    # conflict refuses fail-closed.
    setup_case_sandbox "src-mountinfo-unreadable-dir"
    s="$CASE_SANDBOX"
    setup_source_fixture "$s" valid
    seed_headers_only_conflict "$s"
    rm -f "$s/mountinfo.fixture"
    write_runner_header "$s"
    cat >> "$s/run.sh" << 'EOF'
export CRFPMOC_DIR="$SANDBOX/crfpmoc"
CLEAN_LOCAL_LIBFPRINT=1
install_fp_from_source
EOF
    run_snippet "$s"
    assert_eq "1" "$(cat "$s/run.rc")" "mountinfo unreadable dir: rc 1 (fail-closed refusal)"
    assert_absent "$s/ninja-install.called" "mountinfo unreadable dir: ninja install never invoked"
    assert_eq "MANUAL-HDR" "$(cat "$s/usrlocal/include/libfprint-2/fprint.h")" "mountinfo unreadable dir: headers intact"
    assert_contains "cannot read mountinfo" "$(run_log "$s")" "mountinfo unreadable dir: mountinfo reason logged"

    # Unreadable mountinfo with a file-only conflict set: files are
    # checked too now, so the install refuses fail-closed.
    setup_case_sandbox "src-mountinfo-unreadable-file"
    s="$CASE_SANDBOX"
    setup_source_fixture "$s" valid
    mkdir -p "$s/usrlocal/lib"
    printf 'MANUAL-SO-DIRECT\n' > "$s/usrlocal/lib/libfprint-2.so"
    rm -f "$s/mountinfo.fixture"
    write_runner_header "$s"
    cat >> "$s/run.sh" << 'EOF'
export CRFPMOC_DIR="$SANDBOX/crfpmoc"
CLEAN_LOCAL_LIBFPRINT=1
install_fp_from_source
EOF
    run_snippet "$s"
    assert_eq "1" "$(cat "$s/run.rc")" "mountinfo unreadable file-only: rc 1 (fail-closed refusal)"
    assert_absent "$s/ninja-install.called" "mountinfo unreadable file-only: ninja install never invoked"
    assert_eq "MANUAL-SO-DIRECT" "$(cat "$s/usrlocal/lib/libfprint-2.so")" "mountinfo unreadable file-only: .so intact"
    assert_contains "cannot read mountinfo" "$(run_log "$s")" "mountinfo unreadable file-only: mountinfo reason logged"

    # Malformed mountinfo line: a directory conflict refuses.
    setup_case_sandbox "src-mountinfo-malformed"
    s="$CASE_SANDBOX"
    setup_source_fixture "$s" valid
    seed_headers_only_conflict "$s"
    printf '%s\n' \
        "36 25 8:1 / / rw,relatime - ext4 /dev/sda1 rw" \
        "garbage line without a separator" \
        > "$s/mountinfo.fixture"
    write_runner_header "$s"
    cat >> "$s/run.sh" << 'EOF'
export CRFPMOC_DIR="$SANDBOX/crfpmoc"
CLEAN_LOCAL_LIBFPRINT=1
install_fp_from_source
EOF
    run_snippet "$s"
    assert_eq "1" "$(cat "$s/run.rc")" "mountinfo malformed: rc 1 (fail-closed refusal)"
    assert_absent "$s/ninja-install.called" "mountinfo malformed: ninja install never invoked"
    assert_eq "MANUAL-HDR" "$(cat "$s/usrlocal/include/libfprint-2/fprint.h")" "mountinfo malformed: headers intact"
    assert_contains "malformed mountinfo" "$(run_log "$s")" "mountinfo malformed: malformed reason logged"

    # Empty mountinfo (zero lines): malformed/refuse for a directory
    # conflict, tree intact (R2-P4 review P3).
    setup_case_sandbox "src-mountinfo-empty"
    s="$CASE_SANDBOX"
    setup_source_fixture "$s" valid
    seed_headers_only_conflict "$s"
    : > "$s/mountinfo.fixture"
    write_runner_header "$s"
    cat >> "$s/run.sh" << 'EOF'
export CRFPMOC_DIR="$SANDBOX/crfpmoc"
CLEAN_LOCAL_LIBFPRINT=1
install_fp_from_source
EOF
    run_snippet "$s"
    assert_eq "1" "$(cat "$s/run.rc")" "mountinfo empty: rc 1 (fail-closed refusal)"
    assert_absent "$s/ninja-install.called" "mountinfo empty: ninja install never invoked"
    assert_eq "MANUAL-HDR" "$(cat "$s/usrlocal/include/libfprint-2/fprint.h")" "mountinfo empty: headers intact"
    assert_eq "MANUAL-HDR-SUB" "$(cat "$s/usrlocal/include/libfprint-2/sub/extra.h")" "mountinfo empty: nested headers intact"
    assert_contains "malformed mountinfo" "$(run_log "$s")" "mountinfo empty: malformed mountinfo reason logged"

    # Mounted regular-file candidate: a mountpoint exactly at the .so
    # path refuses (files are checked too), .so intact.
    setup_case_sandbox "src-mount-file-candidate"
    s="$CASE_SANDBOX"
    setup_source_fixture "$s" valid
    mkdir -p "$s/usrlocal/lib"
    printf 'MANUAL-SO-DIRECT\n' > "$s/usrlocal/lib/libfprint-2.so"
    local file_real=""
    file_real="$(realpath "$s/usrlocal/lib/libfprint-2.so")"
    printf '%s\n' \
        "36 25 8:1 / / rw,relatime - ext4 /dev/sda1 rw" \
        "38 36 8:2 / $file_real rw,relatime - tmpfs tmpfs rw" \
        > "$s/mountinfo.fixture"
    write_runner_header "$s"
    cat >> "$s/run.sh" << 'EOF'
export CRFPMOC_DIR="$SANDBOX/crfpmoc"
CLEAN_LOCAL_LIBFPRINT=1
install_fp_from_source
EOF
    run_snippet "$s"
    assert_eq "1" "$(cat "$s/run.rc")" "mount file candidate: rc 1 (mounted-file refusal)"
    assert_absent "$s/ninja-install.called" "mount file candidate: ninja install never invoked"
    assert_eq "MANUAL-SO-DIRECT" "$(cat "$s/usrlocal/lib/libfprint-2.so")" "mount file candidate: .so intact"
    assert_not_contains "install_packages" "$(calls_log "$s")" "mount file candidate: refused in preflight before build deps"
    assert_contains "itself a mountpoint" "$(run_log "$s")" "mount file candidate: candidate mountpoint reason logged"

    # Ancestor/prefix-sibling positives: mountpoints at /, the parent
    # directory, the sandbox and usrlocal ancestors, and at the
    # prefix-sibling libfprint-2-old path must NOT refuse (trailing-
    # slash inside check). Fixture paths are the realpath-resolved
    # sandbox paths the copied installer canonicalizes against.
    setup_case_sandbox "src-mount-ancestor-positive"
    s="$CASE_SANDBOX"
    setup_source_fixture "$s" valid
    seed_headers_only_conflict "$s"
    headers_real="$(realpath "$s/usrlocal/include/libfprint-2")"
    local sandbox_real="" usrlocal_real="" parent_real=""
    sandbox_real="$(realpath "$s")"
    usrlocal_real="$(realpath "$s/usrlocal")"
    parent_real="$(dirname -- "$headers_real")"
    printf '%s\n' \
        "36 25 8:1 / / rw,relatime - ext4 /dev/sda1 rw" \
        "37 36 8:1 / $parent_real rw,relatime - ext4 /dev/sda1 rw" \
        "38 36 8:1 / $sandbox_real rw,relatime - ext4 /dev/sda1 rw" \
        "39 36 8:1 / $usrlocal_real rw,relatime - ext4 /dev/sda1 rw" \
        "40 36 8:1 / ${headers_real}-old rw,relatime - ext4 /dev/sda1 rw" \
        > "$s/mountinfo.fixture"
    write_runner_header "$s"
    cat >> "$s/run.sh" << 'EOF'
export CRFPMOC_DIR="$SANDBOX/crfpmoc"
CLEAN_LOCAL_LIBFPRINT=1
install_fp_from_source
EOF
    run_snippet "$s"
    assert_eq "0" "$(cat "$s/run.rc")" "mount ancestor positive: rc 0 (ancestor/sibling mountpoints ignored)"
    assert_present "$s/ninja-install.called" "mount ancestor positive: ninja install invoked"
    assert_absent "$s/usrlocal/include/libfprint-2" "mount ancestor positive: headers conflict removed"

    # Removal-time recheck: the cp hook appends a candidate-mountpoint
    # line to mountinfo.fixture after the (single) headers backup cp
    # succeeds, so the pre-backup recheck passed but the removal-loop
    # recheck must abort before any sudo rm, ninja never invoked.
    setup_case_sandbox "src-mount-removal-recheck"
    s="$CASE_SANDBOX"
    setup_source_fixture "$s" valid
    seed_headers_only_conflict "$s"
    headers_real="$(realpath "$s/usrlocal/include/libfprint-2")"
    local mount_line=""
    mount_line="39 36 8:1 /some/subdir $headers_real rw,relatime - ext4 /dev/sda1 rw"
    write_runner_header "$s"
    cat >> "$s/run.sh" << 'EOF'
export CRFPMOC_DIR="$SANDBOX/crfpmoc"
CLEAN_LOCAL_LIBFPRINT=1
export STUB_CP_MUTATE_MOUNTINFO_BASENAME=libfprint-2
EOF
    printf 'export STUB_CP_MUTATE_MOUNTINFO_LINE=%q\n' "$mount_line" >> "$s/run.sh"
    cat >> "$s/run.sh" << 'EOF'
install_fp_from_source
EOF
    run_snippet "$s"
    assert_eq "1" "$(cat "$s/run.rc")" "mount removal recheck: rc 1 (removal-time mountpoint refusal)"
    assert_absent "$s/ninja-install.called" "mount removal recheck: ninja install never invoked"
    assert_eq "MANUAL-HDR" "$(cat "$s/usrlocal/include/libfprint-2/fprint.h")" "mount removal recheck: headers intact"
    assert_eq "MANUAL-HDR-SUB" "$(cat "$s/usrlocal/include/libfprint-2/sub/extra.h")" "mount removal recheck: nested headers intact"
    assert_not_contains "sudo rm -rf -- $s/usrlocal/include/libfprint-2" "$(calls_log "$s")" "mount removal recheck: candidate never rm-targeted"
    assert_contains "itself a mountpoint" "$(run_log "$s")" "mount removal recheck: candidate mountpoint reason logged"
    assert_contains "$headers_real" "$(cat "$s/mountinfo.fixture")" "mount removal recheck: cp hook appended candidate mountpoint line"
}

test_source_mount_real_boundary_refuses() {
    # R72-13 P1 real-mount cases: probe-gated on `unshare -m` plus
    # tmpfs and bind mounts working in the harness context (the
    # harness runs via sudo). Probe failure is an explicit SKIP, not
    # a pass/fail; the simulated fixture cases above are mandatory
    # regardless. Real cases run with FP_NO_MOUNTINFO_REWRITE=1 so the
    # copied installer reads the live /proc/self/mountinfo of its
    # mount namespace.
    local probe_dir="$SANDBOX_ROOT/real-mount-probe" probe_rc=0 s="" ns_rc=0
    mkdir -p "$probe_dir/mnt"
    printf 'probe-backing\n' > "$probe_dir/backing"
    printf 'probe-target\n' > "$probe_dir/target"
    unshare -m bash -c '
        mount -t tmpfs tmpfs "$1" || exit 91
        umount "$1" || exit 92
        mount --bind "$2" "$3" || exit 93
        umount "$3" || exit 94
    ' _ "$probe_dir/mnt" "$probe_dir/backing" "$probe_dir/target" \
        > "$probe_dir/probe.out" 2>&1 || probe_rc=$?
    if [ "$probe_rc" -ne 0 ]; then
        skip "real-mount dir+file: unshare -m tmpfs/bind mounts unavailable in this context (probe rc $probe_rc: $(head -c 200 "$probe_dir/probe.out" 2> /dev/null))"
        return 0
    fi

    # Directory: tmpfs (root /) mounted over the headers candidate.
    export FP_NO_MOUNTINFO_REWRITE=1
    setup_case_sandbox "src-mount-real-dir"
    unset FP_NO_MOUNTINFO_REWRITE
    s="$CASE_SANDBOX"
    setup_source_fixture "$s" valid
    seed_headers_only_conflict "$s"
    write_runner_header "$s"
    append_optin_source_snippet "$s"
    cat > "$s/ns-run.sh" << 'EOF'
#!/usr/bin/env bash
# $1=target $2=sandbox $3=repo $4=tmpfs|bind $5=backing (bind only)
if [ "$4" = "bind" ]; then
    mount --bind "$5" "$1" || exit 99
else
    mount -t tmpfs tmpfs "$1" || exit 99
fi
bash "$2/run.sh" "$3" "$2" > "$2/run.stdout" 2>&1
printf '%s\n' "$?" > "$2/run.rc"
EOF
    ns_rc=0
    unshare -m bash "$s/ns-run.sh" "$s/usrlocal/include/libfprint-2" "$s" "$REPO_ROOT" tmpfs \
        > "$s/ns.out" 2>&1 || ns_rc=$?
    assert_eq "0" "$ns_rc" "real-mount dir: namespace wrapper rc 0 (tmpfs mount succeeded)"
    assert_eq "1" "$(cat "$s/run.rc" 2> /dev/null || echo MISSING)" "real-mount dir: rc 1 (preflight mountpoint refusal)"
    assert_absent "$s/ninja-install.called" "real-mount dir: ninja install never invoked"
    assert_eq "MANUAL-HDR" "$(cat "$s/usrlocal/include/libfprint-2/fprint.h")" "real-mount dir: headers intact after namespace exit"
    assert_eq "MANUAL-HDR-SUB" "$(cat "$s/usrlocal/include/libfprint-2/sub/extra.h")" "real-mount dir: nested headers intact after namespace exit"
    assert_contains "itself a mountpoint" "$(run_log "$s")" "real-mount dir: candidate mountpoint reason logged"

    # Regular file: bind mount of a backing file over the .so.
    export FP_NO_MOUNTINFO_REWRITE=1
    setup_case_sandbox "src-mount-real-file"
    unset FP_NO_MOUNTINFO_REWRITE
    s="$CASE_SANDBOX"
    setup_source_fixture "$s" valid
    mkdir -p "$s/usrlocal/lib"
    printf 'MANUAL-SO-DIRECT\n' > "$s/usrlocal/lib/libfprint-2.so"
    printf 'BIND-BACKING\n' > "$s/bind-backing.so"
    write_runner_header "$s"
    append_optin_source_snippet "$s"
    cat > "$s/ns-run.sh" << 'EOF'
#!/usr/bin/env bash
# $1=target $2=sandbox $3=repo $4=tmpfs|bind $5=backing (bind only)
if [ "$4" = "bind" ]; then
    mount --bind "$5" "$1" || exit 99
else
    mount -t tmpfs tmpfs "$1" || exit 99
fi
bash "$2/run.sh" "$3" "$2" > "$2/run.stdout" 2>&1
printf '%s\n' "$?" > "$2/run.rc"
EOF
    ns_rc=0
    unshare -m bash "$s/ns-run.sh" "$s/usrlocal/lib/libfprint-2.so" "$s" "$REPO_ROOT" bind "$s/bind-backing.so" \
        > "$s/ns.out" 2>&1 || ns_rc=$?
    assert_eq "0" "$ns_rc" "real-mount file: namespace wrapper rc 0 (bind mount succeeded)"
    assert_eq "1" "$(cat "$s/run.rc" 2> /dev/null || echo MISSING)" "real-mount file: rc 1 (preflight mountpoint refusal)"
    assert_absent "$s/ninja-install.called" "real-mount file: ninja install never invoked"
    assert_eq "MANUAL-SO-DIRECT" "$(cat "$s/usrlocal/lib/libfprint-2.so")" "real-mount file: .so intact after namespace exit"
    assert_contains "itself a mountpoint" "$(run_log "$s")" "real-mount file: candidate mountpoint reason logged"

    # A bind alias has its own rollback scope. The second leaf is a
    # mountpoint on only one spelling, despite identical parent inodes.
    FP_NO_MOUNTINFO_REWRITE=1 setup_case_sandbox "src-mount-lib64-bind"
    s="$CASE_SANDBOX"
    setup_source_fixture "$s" valid
    mkdir -p "$s/usrlocal/lib" "$s/usrlocal/lib64"
    printf 'FIRST\n' > "$s/usrlocal/lib/libfprint-2.so.1"
    printf 'SECOND\n' > "$s/usrlocal/lib/libfprint-2.so.2"
    printf 'MOUNTED\n' > "$s/backing.so"
    write_runner_header "$s"
    append_optin_source_snippet "$s"
    ns_rc=0
    unshare -m bash -c '
        mount --bind "$1/usrlocal/lib" "$1/usrlocal/lib64" || exit 98
        mount --bind "$1/backing.so" "$1/usrlocal/lib64/libfprint-2.so.2" || exit 99
        bash "$1/run.sh" "$2" "$1" > "$1/run.stdout" 2>&1
        printf "%s\n" "$?" > "$1/run.rc"
    ' _ "$s" "$REPO_ROOT" > "$s/ns.out" 2>&1 || ns_rc=$?
    assert_eq "0" "$ns_rc" "lib64 bind: both mounts succeeded"
    assert_eq "1" "$(cat "$s/run.rc" 2> /dev/null || echo MISSING)" "lib64 bind: preflight refused"
    assert_contains "different canonical path" "$(run_log "$s")" "lib64 bind: distinct rollback scope refused"
    assert_contains "lib64/libfprint-2.so.2 is itself a mountpoint" "$(run_log "$s")" "lib64 bind: mounted leaf detected"
    assert_absent "$s/ninja-install.called" "lib64 bind: no install"
    assert_absent "$s/manifest/install-manifest.json" "lib64 bind: no manifest records"
    assert_eq "" "$(ls -A "$s/backups")" "lib64 bind: no backup or staged plan"
    assert_not_contains "sudo rm -rf -- $s/usrlocal" "$(calls_log "$s")" "lib64 bind: no removal"
    assert_eq "FIRST" "$(cat "$s/usrlocal/lib/libfprint-2.so.1")" "lib64 bind: earlier file preserved"
    assert_eq "SECOND" "$(cat "$s/usrlocal/lib/libfprint-2.so.2")" "lib64 bind: second file preserved"
    assert_eq "MOUNTED" "$(cat "$s/backing.so")" "lib64 bind: backing file preserved"
}

test_source_nested_ordinary_tree_proceeds_rollback_restores() {
    # R72-13 positive control: an ordinary headers tree with a nested
    # symlink descendant (allowed type) passes the type walk and the
    # mount boundary check; opt-in removal proceeds and rollback
    # restores the tree including the nested symlink.
    setup_case_sandbox "src-nested-ordinary-tree"
    local s="$CASE_SANDBOX"
    setup_source_fixture "$s" valid
    seed_local_conflicts "$s"
    ln -s ../fprint.h "$s/usrlocal/include/libfprint-2/sub/link.h"
    # Re-snapshot the expected tree after adding the nested symlink.
    rm -rf "$s/expected-usrlocal"
    cp -a "$s/usrlocal" "$s/expected-usrlocal"
    write_runner_header "$s"
    append_optin_source_snippet "$s"
    run_snippet "$s"

    assert_eq "0" "$(cat "$s/run.rc")" "nested ordinary tree: rc 0 (opt-in install proceeds)"
    assert_present "$s/ninja-install.called" "nested ordinary tree: ninja install invoked"
    assert_conflict_tree_removed "$s"

    write_runner_header "$s"
    cat >> "$s/run.sh" << 'EOF'
rollback_component fingerprint
EOF
    run_snippet "$s"
    assert_eq "0" "$(cat "$s/run.rc")" "nested ordinary tree: rollback rc 0"
    assert_conflict_tree_intact "$s"
    assert_eq "../fprint.h" "$(readlink "$s/usrlocal/include/libfprint-2/sub/link.h" 2> /dev/null || echo MISSING)" "nested ordinary tree: nested symlink restored with its target"
    assert_eq "MANUAL-HDR" "$(cat "$s/usrlocal/include/libfprint-2/fprint.h")" "nested ordinary tree: fprint.h restored"
}

test_source_second_backup_failure_blocks_removal() {
    # Enumeration order: libfprint-2.so.2 (symlink) is backed up first,
    # libfprint-2.so.2.0.0 second. Failing the second backup cp must
    # leave EVERYTHING in place (all backups before any removal).
    setup_case_sandbox "src-second-backup-fail"
    local s="$CASE_SANDBOX"
    setup_source_fixture "$s" valid
    seed_local_conflicts "$s"
    write_runner_header "$s"
    cat >> "$s/run.sh" << 'EOF'
export CRFPMOC_DIR="$SANDBOX/crfpmoc"
CLEAN_LOCAL_LIBFPRINT=1
export STUB_CP_BACKUP_FAIL_BASENAME=libfprint-2.so.2.0.0
install_fp_from_source
EOF
    run_snippet "$s"

    assert_eq "1" "$(cat "$s/run.rc")" "2nd backup cp fails: rc 1"
    assert_absent "$s/ninja-install.called" "2nd backup cp fails: ninja install never invoked"
    assert_conflict_tree_intact "$s"
    assert_not_contains "sudo rm -rf -- $s/usrlocal" "$(calls_log "$s")" "2nd backup cp fails: nothing removed"
    if manifest_record_backup_ok "$s" "$s/usrlocal/lib/x86_64-linux-gnu/libfprint-2.so.2"; then
        ok
    else
        fail "2nd backup cp fails: first conflict backup recorded before the failure"
    fi
    if manifest_record_backup_ok "$s" "$s/usrlocal/lib/x86_64-linux-gnu/libfprint-2.so.2.0.0"; then
        fail "2nd backup cp fails: failed conflict must have no backup record"
    else
        ok
    fi
}

test_source_second_removal_failure_blocks_ninja() {
    # First removal (symlink) succeeds, second (libfprint-2.so.2.0.0)
    # fails: rc 1, no ninja, every backup recorded, rest intact.
    setup_case_sandbox "src-second-rm-fail"
    local s="$CASE_SANDBOX"
    setup_source_fixture "$s" valid
    seed_local_conflicts "$s"
    write_runner_header "$s"
    cat >> "$s/run.sh" << 'EOF'
export CRFPMOC_DIR="$SANDBOX/crfpmoc"
CLEAN_LOCAL_LIBFPRINT=1
export STUB_RM_FAIL_BASENAME=libfprint-2.so.2.0.0
install_fp_from_source
EOF
    run_snippet "$s"

    assert_eq "1" "$(cat "$s/run.rc")" "2nd rm fails: rc 1"
    assert_absent "$s/ninja-install.called" "2nd rm fails: ninja install never invoked"
    assert_conflicts_backed_up "$s"
    assert_absent "$s/usrlocal/lib/x86_64-linux-gnu/libfprint-2.so.2" "2nd rm fails: first conflict was removed (backed up)"
    assert_eq "MANUAL-SO-2.0.0" "$(cat "$s/usrlocal/lib/x86_64-linux-gnu/libfprint-2.so.2.0.0")" "2nd rm fails: failed target intact"
    assert_eq "MANUAL-PC" "$(cat "$s/usrlocal/lib/x86_64-linux-gnu/pkgconfig/libfprint-2.pc")" "2nd rm fails: later conflicts intact"
    assert_present "$s/usrlocal/include/libfprint-2" "2nd rm fails: headers dir intact"
}

test_source_backup_failure_aborts_staged_plan_rollback_sentinel_survives() {
    # R72-08 P3 (T1): a conflict-backup failure AFTER staging must
    # abort the staged meson plan (journal cleared, ninja never ran),
    # not leave an attempted journal. An independent file created at
    # a plan dest afterwards (absent at staging, never recorded) must
    # survive a fresh rollback byte-intact — including a repeat
    # rollback with force-classify attested.
    setup_case_sandbox "src-staged-abort-backup-fail"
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

    assert_eq "1" "$(cat "$s/run.rc")" "P3 T1 backup failure: rc 1"
    assert_absent "$s/ninja-install.called" "P3 T1 backup failure: ninja install never invoked"
    assert_absent "$s/backups/.meson-plan-journal.json" "P3 T1 backup failure: staged journal aborted (absent)"
    assert_conflict_tree_intact "$s"
    printf 'INDEPENDENT\n' > "$s/usr/lib/libfprint-2.so.2"
    assert_no_manifest_record "$s" "$s/usr/lib/libfprint-2.so.2"
    write_runner_header "$s"
    cat >> "$s/run.sh" << 'EOF'
rollback_component fingerprint
EOF
    run_snippet "$s"
    assert_eq "0" "$(cat "$s/run.rc")" "P3 T1 backup failure: rollback rc 0"
    assert_eq "INDEPENDENT" "$(cat "$s/usr/lib/libfprint-2.so.2")" "P3 T1 backup failure: independent plan dest byte-intact after rollback"
    assert_no_manifest_record "$s" "$s/usr/lib/libfprint-2.so.2"
    assert_conflict_tree_intact "$s"
    assert_absent "$s/backups/.meson-plan-journal.json" "P3 T1 backup failure: journal still absent after rollback"
    write_runner_header "$s"
    cat >> "$s/run.sh" << 'EOF'
export CROS_ENABLEMENT_MESON_JOURNAL_FORCE_CLASSIFY=1
rollback_component fingerprint
EOF
    run_snippet "$s"
    assert_eq "0" "$(cat "$s/run.rc")" "P3 T1 backup failure: force-classify rollback rc 0"
    assert_eq "INDEPENDENT" "$(cat "$s/usr/lib/libfprint-2.so.2")" "P3 T1 backup failure: independent plan dest byte-intact after force-classify rollback"
    assert_no_manifest_record "$s" "$s/usr/lib/libfprint-2.so.2"
}

test_source_partial_removal_aborts_staged_plan_rollback_restores_first() {
    # R72-08 P3 (T2): a second-removal failure (first conflict already
    # removed) must abort the staged plan (journal cleared, ninja
    # never ran) while the recorded conflict backups stay restorable:
    # rollback restores the first conflict byte-for-byte, later
    # conflicts stay intact, and an independent plan-dest file
    # created afterwards survives.
    setup_case_sandbox "src-staged-abort-partial-rm"
    local s="$CASE_SANDBOX"
    setup_source_fixture "$s" valid
    seed_local_conflicts "$s"
    write_runner_header "$s"
    cat >> "$s/run.sh" << 'EOF'
export CRFPMOC_DIR="$SANDBOX/crfpmoc"
CLEAN_LOCAL_LIBFPRINT=1
export STUB_RM_FAIL_BASENAME=libfprint-2.so.2.0.0
install_fp_from_source
EOF
    run_snippet "$s"

    assert_eq "1" "$(cat "$s/run.rc")" "P3 T2 partial removal: rc 1"
    assert_absent "$s/ninja-install.called" "P3 T2 partial removal: ninja install never invoked"
    assert_absent "$s/backups/.meson-plan-journal.json" "P3 T2 partial removal: staged journal aborted (absent)"
    assert_absent "$s/usrlocal/lib/x86_64-linux-gnu/libfprint-2.so.2" "P3 T2 partial removal: first conflict was removed (backed up)"
    assert_eq "MANUAL-SO-2.0.0" "$(cat "$s/usrlocal/lib/x86_64-linux-gnu/libfprint-2.so.2.0.0")" "P3 T2 partial removal: failed target intact"
    assert_eq "MANUAL-PC" "$(cat "$s/usrlocal/lib/x86_64-linux-gnu/pkgconfig/libfprint-2.pc")" "P3 T2 partial removal: later conflicts intact"
    printf 'INDEPENDENT\n' > "$s/usr/lib/libfprint-2.so.2"
    assert_no_manifest_record "$s" "$s/usr/lib/libfprint-2.so.2"
    write_runner_header "$s"
    cat >> "$s/run.sh" << 'EOF'
rollback_component fingerprint
EOF
    run_snippet "$s"
    assert_eq "0" "$(cat "$s/run.rc")" "P3 T2 partial removal: rollback rc 0"
    assert_eq "libfprint-2.so.2.0.0" "$(readlink "$s/usrlocal/lib/x86_64-linux-gnu/libfprint-2.so.2")" "P3 T2 partial removal: first conflict restored (symlink target byte-intact)"
    assert_conflict_tree_intact "$s"
    assert_eq "INDEPENDENT" "$(cat "$s/usr/lib/libfprint-2.so.2")" "P3 T2 partial removal: independent plan dest byte-intact after rollback"
    assert_no_manifest_record "$s" "$s/usr/lib/libfprint-2.so.2"
}

test_source_torn_backup_aborts_staged_plan_rollback_sentinel_survives() {
    # R72-08 P3 (T3): torn-copy variant — the cp stub replaces the
    # second conflict source after its backup, so the torn compare
    # aborts. Same contract as T1: staged journal aborted (absent),
    # ninja never invoked, independent plan-dest file survives
    # rollback with no manifest record.
    setup_case_sandbox "src-staged-abort-torn"
    local s="$CASE_SANDBOX"
    setup_source_fixture "$s" valid
    seed_local_conflicts "$s"
    write_runner_header "$s"
    cat >> "$s/run.sh" << 'EOF'
export CRFPMOC_DIR="$SANDBOX/crfpmoc"
CLEAN_LOCAL_LIBFPRINT=1
export STUB_CP_MUTATE_SOURCE_BASENAME=libfprint-2.so.2.0.0
install_fp_from_source
EOF
    run_snippet "$s"

    assert_eq "1" "$(cat "$s/run.rc")" "P3 T3 torn backup: rc 1"
    assert_absent "$s/ninja-install.called" "P3 T3 torn backup: ninja install never invoked"
    assert_absent "$s/backups/.meson-plan-journal.json" "P3 T3 torn backup: staged journal aborted (absent)"
    assert_eq "MUTATED-AFTER-BACKUP" "$(cat "$s/usrlocal/lib/x86_64-linux-gnu/libfprint-2.so.2.0.0")" "P3 T3 torn backup: mutated file intact (not removed)"
    printf 'INDEPENDENT\n' > "$s/usr/lib/libfprint-2.so.2"
    assert_no_manifest_record "$s" "$s/usr/lib/libfprint-2.so.2"
    write_runner_header "$s"
    cat >> "$s/run.sh" << 'EOF'
rollback_component fingerprint
EOF
    run_snippet "$s"
    assert_eq "0" "$(cat "$s/run.rc")" "P3 T3 torn backup: rollback rc 0"
    assert_eq "INDEPENDENT" "$(cat "$s/usr/lib/libfprint-2.so.2")" "P3 T3 torn backup: independent plan dest byte-intact after rollback"
    assert_no_manifest_record "$s" "$s/usr/lib/libfprint-2.so.2"
}

test_source_conflict_created_during_staging_refused() {
    # R72-08 P3 (T4): a conflict created DURING meson plan staging
    # (after the late preflight snapshot) must be refused by the
    # after-staging revalidation. Hook: an existing plan dest
    # ($s/usr/lib/libfprint-2.so.2, ORIGINAL) makes staging fire
    # backup_file -> sudo cp -a; the cp stub hook creates the late
    # conflict on that cp (deterministic, no sleeps). Cleanup never
    # runs: original conflicts intact, late file intact and never
    # backed up/removed, staged journal aborted, ninja never ran.
    setup_case_sandbox "src-conflict-during-staging"
    local s="$CASE_SANDBOX"
    setup_source_fixture "$s" valid
    seed_local_conflicts "$s"
    printf 'ORIGINAL-PLAN-DEST\n' > "$s/usr/lib/libfprint-2.so.2"
    write_runner_header "$s"
    cat >> "$s/run.sh" << 'EOF'
export CRFPMOC_DIR="$SANDBOX/crfpmoc"
CLEAN_LOCAL_LIBFPRINT=1
export STUB_CP_CREATE_ON_BACKUP_BASENAME=libfprint-2.so.2
export STUB_CP_CREATE_FILE="$SANDBOX/usrlocal/lib/libfprint-2.so.stagedlate"
install_fp_from_source
EOF
    run_snippet "$s"

    assert_eq "1" "$(cat "$s/run.rc")" "P3 T4 created during staging: rc 1 (revalidation refusal)"
    assert_absent "$s/ninja-install.called" "P3 T4 created during staging: ninja install never invoked"
    assert_absent "$s/backups/.meson-plan-journal.json" "P3 T4 created during staging: staged journal aborted (absent)"
    assert_contains "conflict list changed during staging" "$(run_log "$s")" "P3 T4 created during staging: refusal logged"
    assert_eq "CREATED-DURING-STAGING" "$(cat "$s/usrlocal/lib/libfprint-2.so.stagedlate" 2> /dev/null || echo MISSING)" "P3 T4 created during staging: late file intact"
    assert_not_contains "libfprint-2.so.stagedlate" "$(calls_log "$s")" "P3 T4 created during staging: late file never backed up or removed (no cp/rm call)"
    if manifest_record_backup_ok "$s" "$s/usrlocal/lib/libfprint-2.so.stagedlate"; then
        fail "P3 T4 created during staging: no manifest backup record may exist for the late target"
    else
        ok
    fi
    assert_eq "ORIGINAL-PLAN-DEST" "$(cat "$s/usr/lib/libfprint-2.so.2")" "P3 T4 created during staging: existing plan dest untouched"
    assert_eq "MANUAL-SO-2.0.0" "$(cat "$s/usrlocal/lib/x86_64-linux-gnu/libfprint-2.so.2.0.0")" "P3 T4 created during staging: original .so conflict intact"
    assert_eq "libfprint-2.so.2.0.0" "$(readlink "$s/usrlocal/lib/x86_64-linux-gnu/libfprint-2.so.2")" "P3 T4 created during staging: original symlink conflict intact"
    assert_eq "MANUAL-SO-DIRECT" "$(cat "$s/usrlocal/lib/libfprint-2.so")" "P3 T4 created during staging: original direct .so conflict intact"
    assert_eq "MANUAL-PC" "$(cat "$s/usrlocal/lib/x86_64-linux-gnu/pkgconfig/libfprint-2.pc")" "P3 T4 created during staging: original pkgconfig conflict intact"
    assert_eq "MANUAL-TYPELIB" "$(cat "$s/usrlocal/lib/x86_64-linux-gnu/girepository-1.0/FPrint-2.0.typelib")" "P3 T4 created during staging: original typelib conflict intact"
    assert_eq "MANUAL-GIR" "$(cat "$s/usrlocal/share/gir-1.0/FPrint-2.0.gir")" "P3 T4 created during staging: original gir conflict intact"
    assert_eq "MANUAL-HDR" "$(cat "$s/usrlocal/include/libfprint-2/fprint.h")" "P3 T4 created during staging: original headers conflict intact (cleanup never ran)"
}

test_source_conflict_recreated_during_cleanup_refused() {
    # R72-16: a conflict removed earlier in the removal loop and
    # recreated at the same pathname while later artifacts are still
    # being removed must refuse at the post-cleanup revalidation
    # (empty-set requirement), not pass on snapshot membership.
    # Hook: the sudo stub recreates libfprint-2.so.2.0.0 after its
    # successful rm (the symlink libfprint-2.so.2 was removed first);
    # later artifacts are still removed before the refusal.
    setup_case_sandbox "src-conflict-recreated-during-cleanup"
    local s="$CASE_SANDBOX"
    local recreated="$s/usrlocal/lib/x86_64-linux-gnu/libfprint-2.so.2.0.0"
    setup_source_fixture "$s" valid
    seed_local_conflicts "$s"
    write_runner_header "$s"
    cat >> "$s/run.sh" << 'EOF'
export CRFPMOC_DIR="$SANDBOX/crfpmoc"
CLEAN_LOCAL_LIBFPRINT=1
export STUB_NINJA_INSTALL_WRITE_DESTS=1
export STUB_RM_RECREATE_ON_BASENAME=libfprint-2.so.2.0.0
export STUB_RM_RECREATE_FILE="$SANDBOX/usrlocal/lib/x86_64-linux-gnu/libfprint-2.so.2.0.0"
export STUB_RM_RECREATE_CONTENT=RECREATED-DURING-CLEANUP
install_fp_from_source
EOF
    run_snippet "$s"

    assert_eq "1" "$(cat "$s/run.rc")" "R72-16 recreated during cleanup: rc 1 (refused)"
    assert_absent "$s/ninja-install.called" "R72-16 recreated during cleanup: ninja install never invoked"
    assert_absent "$s/backups/.meson-plan-journal.json" "R72-16 recreated during cleanup: staged journal aborted (absent)"
    assert_contains "conflict(s) remain under $s/usrlocal after cleanup" "$(run_log "$s")" "R72-16 recreated during cleanup: refusal logged"
    assert_contains "$recreated" "$(run_log "$s")" "R72-16 recreated during cleanup: recreated path listed"
    assert_eq "RECREATED-DURING-CLEANUP" "$(cat "$recreated" 2> /dev/null || echo MISSING)" "R72-16 recreated during cleanup: recreated bytes left intact"
    local rm_count=""
    rm_count="$(grep -cF "sudo rm -rf -- $recreated" "$s/calls.log" || true)"
    assert_eq "1" "$rm_count" "R72-16 recreated during cleanup: exactly one sudo rm targeted the recreated path"
    assert_absent "$s/usrlocal/lib/libfprint-2.so" "R72-16 recreated during cleanup: later direct .so removed"
    assert_absent "$s/usrlocal/lib/x86_64-linux-gnu/pkgconfig/libfprint-2.pc" "R72-16 recreated during cleanup: later pkgconfig removed"
    assert_absent "$s/usrlocal/lib/x86_64-linux-gnu/girepository-1.0/FPrint-2.0.typelib" "R72-16 recreated during cleanup: later typelib removed"
    assert_absent "$s/usrlocal/share/gir-1.0/FPrint-2.0.gir" "R72-16 recreated during cleanup: later gir removed"
    assert_absent "$s/usrlocal/include/libfprint-2" "R72-16 recreated during cleanup: later headers dir removed"
    if manifest_record_backup_ok "$s" "$recreated"; then
        ok
    else
        fail "R72-16 recreated during cleanup: pre-removal backup record remains restorable"
    fi
}

test_source_new_conflict_created_during_cleanup_refused() {
    # R72-16: a NEW conflict path created during the removal loop
    # (triggered on the libfprint-2.so.2.0.0 rm) must
    # refuse at the post-cleanup revalidation and be left intact:
    # never backed up, never removed, ninja never invoked.
    setup_case_sandbox "src-conflict-created-during-cleanup"
    local s="$CASE_SANDBOX"
    local created="$s/usrlocal/lib/libfprint-2.so.cleanuplate"
    setup_source_fixture "$s" valid
    seed_local_conflicts "$s"
    write_runner_header "$s"
    cat >> "$s/run.sh" << 'EOF'
export CRFPMOC_DIR="$SANDBOX/crfpmoc"
CLEAN_LOCAL_LIBFPRINT=1
export STUB_NINJA_INSTALL_WRITE_DESTS=1
export STUB_RM_RECREATE_ON_BASENAME=libfprint-2.so.2.0.0
export STUB_RM_RECREATE_FILE="$SANDBOX/usrlocal/lib/libfprint-2.so.cleanuplate"
export STUB_RM_RECREATE_CONTENT=CREATED-DURING-CLEANUP
install_fp_from_source
EOF
    run_snippet "$s"

    assert_eq "1" "$(cat "$s/run.rc")" "R72-16 created during cleanup: rc 1 (refused)"
    assert_absent "$s/ninja-install.called" "R72-16 created during cleanup: ninja install never invoked"
    assert_absent "$s/backups/.meson-plan-journal.json" "R72-16 created during cleanup: staged journal aborted (absent)"
    assert_contains "conflict(s) remain under $s/usrlocal after cleanup" "$(run_log "$s")" "R72-16 created during cleanup: refusal logged"
    assert_contains "$created" "$(run_log "$s")" "R72-16 created during cleanup: created path listed"
    assert_eq "CREATED-DURING-CLEANUP" "$(cat "$created" 2> /dev/null || echo MISSING)" "R72-16 created during cleanup: created bytes left intact"
    assert_not_contains "rm -rf -- $created" "$(calls_log "$s")" "R72-16 created during cleanup: created path never rm-targeted"
    assert_absent "$s/usrlocal/lib/x86_64-linux-gnu/libfprint-2.so.2.0.0" "R72-16 created during cleanup: snapshot .so.2.0.0 removed (not recreated)"
}

test_source_dest_created_during_cleanup_refused() {
    # R72-17 (T5): a plan destination created externally after staging
    # (here during the /usr/local conflict backup loop, via the cp
    # create hook on the libfprint-2.so.2.0.0 conflict backup) must
    # refuse at staged-destination revalidation, BEFORE mark attempted:
    # ninja never runs, the staged journal is aborted, the independent
    # dest bytes stay intact with no manifest record, and the already
    # recorded conflict backups remain restorable by rollback.
    setup_case_sandbox "src-dest-created-during-cleanup"
    local s="$CASE_SANDBOX"
    local dest="$s/usr/lib/libfprint-2.so.2"
    setup_source_fixture "$s" valid
    seed_local_conflicts "$s"
    mkdir -p "$s/usr/lib"
    write_runner_header "$s"
    cat >> "$s/run.sh" << 'EOF'
export CRFPMOC_DIR="$SANDBOX/crfpmoc"
CLEAN_LOCAL_LIBFPRINT=1
export STUB_NINJA_INSTALL_WRITE_DESTS=1
export STUB_CP_CREATE_ON_BACKUP_BASENAME=libfprint-2.so.2.0.0
export STUB_CP_CREATE_FILE="$SANDBOX/usr/lib/libfprint-2.so.2"
export STUB_CP_CREATE_CONTENT=INDEPENDENT-CREATED-DURING-CLEANUP
install_fp_from_source
EOF
    run_snippet "$s"

    assert_eq "1" "$(cat "$s/run.rc")" "R72-17 T5 dest created during cleanup: rc 1 (refused)"
    assert_absent "$s/ninja-install.called" "R72-17 T5 dest created during cleanup: ninja install never invoked"
    assert_absent "$s/backups/.meson-plan-journal.json" "R72-17 T5 dest created during cleanup: staged journal aborted (absent)"
    assert_contains "staged meson destinations changed since staging" "$(run_log "$s")" "R72-17 T5 dest created during cleanup: validate refusal logged"
    assert_contains "$dest" "$(run_log "$s")$(cat "$s/run.stdout" 2> /dev/null || echo '')" "R72-17 T5 dest created during cleanup: changed dest path logged"
    assert_eq "INDEPENDENT-CREATED-DURING-CLEANUP" "$(cat "$dest" 2> /dev/null || echo MISSING)" "R72-17 T5 dest created during cleanup: independent dest bytes intact"
    assert_conflict_tree_removed "$s"
    assert_conflicts_backed_up "$s"
    assert_no_manifest_record "$s" "$dest"

    write_runner_header "$s"
    cat >> "$s/run.sh" << 'EOF'
rollback_component fingerprint
EOF
    run_snippet "$s"
    assert_eq "0" "$(cat "$s/run.rc")" "R72-17 T5 dest created during cleanup: rollback rc 0"
    assert_eq "INDEPENDENT-CREATED-DURING-CLEANUP" "$(cat "$dest" 2> /dev/null || echo MISSING)" "R72-17 T5 dest created during cleanup: independent dest byte-intact after rollback"
    assert_no_manifest_record "$s" "$dest"
    assert_conflict_tree_intact "$s"
}

test_source_dest_replaced_during_cleanup_refused() {
    # R72-17 (T6): a plan destination present at staging (backed up,
    # was_existing=true) and replaced externally during the conflict
    # backup loop must refuse at staged-destination revalidation:
    # ninja never runs, the staged journal is aborted, and neither
    # the refusal nor a later rollback may restore the stale staged
    # ORIGINAL over the replacement (no manifest record claims it).
    setup_case_sandbox "src-dest-replaced-during-cleanup"
    local s="$CASE_SANDBOX"
    local dest="$s/usr/lib/libfprint-2.so.2"
    setup_source_fixture "$s" valid
    seed_local_conflicts "$s"
    mkdir -p "$s/usr/lib"
    printf 'ORIGINAL-PLAN-DEST\n' > "$dest"
    write_runner_header "$s"
    cat >> "$s/run.sh" << 'EOF'
export CRFPMOC_DIR="$SANDBOX/crfpmoc"
CLEAN_LOCAL_LIBFPRINT=1
export STUB_NINJA_INSTALL_WRITE_DESTS=1
export STUB_CP_CREATE_ON_BACKUP_BASENAME=libfprint-2.so.2.0.0
export STUB_CP_CREATE_FILE="$SANDBOX/usr/lib/libfprint-2.so.2"
export STUB_CP_CREATE_CONTENT=REPLACED-DURING-CLEANUP
install_fp_from_source
EOF
    run_snippet "$s"

    assert_eq "1" "$(cat "$s/run.rc")" "R72-17 T6 dest replaced during cleanup: rc 1 (refused)"
    assert_absent "$s/ninja-install.called" "R72-17 T6 dest replaced during cleanup: ninja install never invoked"
    assert_absent "$s/backups/.meson-plan-journal.json" "R72-17 T6 dest replaced during cleanup: staged journal aborted (absent)"
    assert_contains "staged meson destinations changed since staging" "$(run_log "$s")" "R72-17 T6 dest replaced during cleanup: validate refusal logged"
    assert_contains "$dest" "$(run_log "$s")$(cat "$s/run.stdout" 2> /dev/null || echo '')" "R72-17 T6 dest replaced during cleanup: changed dest path logged"
    assert_eq "REPLACED-DURING-CLEANUP" "$(cat "$dest" 2> /dev/null || echo MISSING)" "R72-17 T6 dest replaced during cleanup: replaced bytes still in place after refusal"
    assert_conflict_tree_removed "$s"
    assert_conflicts_backed_up "$s"
    assert_no_manifest_record "$s" "$dest"

    write_runner_header "$s"
    cat >> "$s/run.sh" << 'EOF'
rollback_component fingerprint
EOF
    run_snippet "$s"
    assert_eq "0" "$(cat "$s/run.rc")" "R72-17 T6 dest replaced during cleanup: rollback rc 0"
    assert_eq "REPLACED-DURING-CLEANUP" "$(cat "$dest" 2> /dev/null || echo MISSING)" "R72-17 T6 dest replaced during cleanup: no stale ORIGINAL restore after rollback"
    assert_no_manifest_record "$s" "$dest"
    assert_conflict_tree_intact "$s"
}

test_source_parent_alias_retargeted_during_cleanup_refused() {
    # R72-17A: the plan's libfprint dest is named through a parent
    # alias (usr/lib-alias -> usr/lib), so staging records the origin
    # spelling bound to the canonical A/foo cand. Retargeting the
    # alias to B during /usr/local conflict cleanup (cp hook on the
    # libfprint-2.so.2.0.0 conflict backup) must refuse at
    # validate-staged BEFORE mark attempted: ninja never runs (it
    # would write B's victim through the alias), the staged journal
    # is aborted, neither A nor B spelling gains a manifest record,
    # and the recorded conflict backups stay rollback-restorable.
    setup_case_sandbox "src-parent-alias-retargeted"
    local s="$CASE_SANDBOX"
    local dest_a="$s/usr/lib/libfprint-2.so.2"
    local dest_origin="$s/usr/lib-alias/libfprint-2.so.2"
    local victim_b="$s/usr/lib-b/libfprint-2.so.2"
    setup_source_fixture "$s" valid
    python3 - "$s/crfpmoc/build/meson-info/intro-installed.json" "$s" << 'PY'
import json, sys
plan_path, sandbox = sys.argv[1:3]
plan = {
    "libfprint.so": sandbox + "/usr/lib-alias/libfprint-2.so.2",
    "fprint.h": sandbox + "/usr/include/libfprint-2/fprint.h",
}
json.dump(plan, open(plan_path, "w"))
PY
    mkdir -p "$s/usr/lib" "$s/usr/lib-b"
    ln -s "$s/usr/lib" "$s/usr/lib-alias"
    printf 'B-VICTIM\n' > "$victim_b"
    seed_local_conflicts "$s"
    write_runner_header "$s"
    cat >> "$s/run.sh" << 'EOF'
export CRFPMOC_DIR="$SANDBOX/crfpmoc"
CLEAN_LOCAL_LIBFPRINT=1
export STUB_CP_RETARGET_ALIAS_ON_BACKUP_BASENAME=libfprint-2.so.2.0.0
export STUB_CP_RETARGET_ALIAS_PATH="$SANDBOX/usr/lib-alias"
export STUB_CP_RETARGET_ALIAS_TARGET="$SANDBOX/usr/lib-b"
install_fp_from_source
EOF
    run_snippet "$s"

    assert_eq "1" "$(cat "$s/run.rc")" "R72-17A parent alias retargeted: rc 1 (refused)"
    assert_absent "$s/ninja-install.called" "R72-17A parent alias retargeted: ninja install never invoked"
    assert_absent "$s/backups/.meson-plan-journal.json" "R72-17A parent alias retargeted: staged journal aborted (absent)"
    assert_contains "staged meson destinations changed since staging" "$(run_log "$s")" "R72-17A parent alias retargeted: validate refusal logged"
    assert_contains "$dest_origin" "$(run_log "$s")$(cat "$s/run.stdout" 2> /dev/null || echo '')" "R72-17A parent alias retargeted: origin path logged"
    assert_absent "$dest_a" "R72-17A parent alias retargeted: canonical A dest absent"
    assert_eq "B-VICTIM" "$(cat "$victim_b" 2> /dev/null || echo MISSING)" "R72-17A parent alias retargeted: B victim intact"
    assert_conflict_tree_removed "$s"
    assert_conflicts_backed_up "$s"
    assert_no_manifest_record "$s" "$dest_a"
    assert_no_manifest_record "$s" "$victim_b"

    write_runner_header "$s"
    cat >> "$s/run.sh" << 'EOF'
rollback_component fingerprint
EOF
    run_snippet "$s"
    assert_eq "0" "$(cat "$s/run.rc")" "R72-17A parent alias retargeted: rollback rc 0"
    assert_conflict_tree_intact "$s"
    assert_absent "$dest_a" "R72-17A parent alias retargeted: A dest still absent after rollback"
    assert_eq "B-VICTIM" "$(cat "$victim_b" 2> /dev/null || echo MISSING)" "R72-17A parent alias retargeted: B victim intact after rollback"
}

test_source_parent_alias_unchanged_proceeds_rollback_removes_canonical() {
    # R72-17A control: same alias-named plan dest as the retarget case
    # but the alias is never repointed (no cp hook env). Validate must
    # pass, the install commits a record at the canonical A dest, and
    # rollback removes the canonical file; B is never touched.
    setup_case_sandbox "src-parent-alias-unchanged"
    local s="$CASE_SANDBOX"
    local dest_a="$s/usr/lib/libfprint-2.so.2"
    local victim_b="$s/usr/lib-b/libfprint-2.so.2"
    setup_source_fixture "$s" valid
    python3 - "$s/crfpmoc/build/meson-info/intro-installed.json" "$s" << 'PY'
import json, sys
plan_path, sandbox = sys.argv[1:3]
plan = {
    "libfprint.so": sandbox + "/usr/lib-alias/libfprint-2.so.2",
    "fprint.h": sandbox + "/usr/include/libfprint-2/fprint.h",
}
json.dump(plan, open(plan_path, "w"))
PY
    mkdir -p "$s/usr/lib" "$s/usr/lib-b"
    ln -s "$s/usr/lib" "$s/usr/lib-alias"
    printf 'B-VICTIM\n' > "$victim_b"
    seed_local_conflicts "$s"
    write_runner_header "$s"
    cat >> "$s/run.sh" << 'EOF'
export CRFPMOC_DIR="$SANDBOX/crfpmoc"
CLEAN_LOCAL_LIBFPRINT=1
export STUB_NINJA_INSTALL_WRITE_DESTS=1
install_fp_from_source
EOF
    run_snippet "$s"

    assert_eq "0" "$(cat "$s/run.rc")" "R72-17A parent alias unchanged: rc 0"
    assert_present "$s/ninja-install.called" "R72-17A parent alias unchanged: ninja install invoked"
    assert_absent "$s/backups/.meson-plan-journal.json" "R72-17A parent alias unchanged: journal cleared by commit"
    if manifest_has_record "$s" "$dest_a"; then
        ok
    else
        fail "R72-17A parent alias unchanged: canonical plan record for libfprint-2.so.2"
    fi
    assert_no_manifest_record "$s" "$victim_b"
    assert_eq "INSTALLED-BY-NINJA-STUB" "$(cat "$dest_a" 2> /dev/null || echo MISSING)" "R72-17A parent alias unchanged: canonical dest written"
    assert_eq "B-VICTIM" "$(cat "$victim_b" 2> /dev/null || echo MISSING)" "R72-17A parent alias unchanged: B victim intact"

    write_runner_header "$s"
    cat >> "$s/run.sh" << 'EOF'
rollback_component fingerprint
EOF
    run_snippet "$s"
    assert_eq "0" "$(cat "$s/run.rc")" "R72-17A parent alias unchanged: rollback rc 0"
    assert_absent "$dest_a" "R72-17A parent alias unchanged: rollback removes canonical dest"
    assert_eq "B-VICTIM" "$(cat "$victim_b" 2> /dev/null || echo MISSING)" "R72-17A parent alias unchanged: B victim intact after rollback"
    assert_conflict_tree_intact "$s"
}

test_source_copy_dest_leaf_dangling_after_cleanup_refused() {
    # R72-18: the plan's library dest is an ABSOLUTE-src-key copy
    # entry whose destination is a leaf symlink into the seeded
    # /usr/local conflict tree (referent libfprint-2.so.2.0.0).
    # Staging sees a non-dangling link (parser allows it), then
    # opt-in conflict cleanup removes the referent, leaving the
    # copy dest dangling: meson's do_copyfile would follow the link
    # and write the untracked referent path, and the unchanged leaf
    # snapshot cannot see it -- validate-staged must refuse rc1
    # BEFORE mark attempted (ninja never runs, staged journal
    # aborted, no dest record), while the recorded conflict backups
    # stay rollback-restorable (referent restored, leaf untouched).
    setup_case_sandbox "src-copy-leaf-dangling-cleanup"
    local s="$CASE_SANDBOX"
    local dest="$s/usr/lib/libfprint-2.so.2"
    local referent="$s/usrlocal/lib/x86_64-linux-gnu/libfprint-2.so.2.0.0"
    setup_source_fixture "$s" valid
    python3 - "$s/crfpmoc/build/meson-info/intro-installed.json" "$s" << 'PY'
import json, sys
plan_path, sandbox = sys.argv[1:3]
plan = {
    sandbox + "/crfpmoc/build/libfprint-2.so.2.0.0": sandbox + "/usr/lib/libfprint-2.so.2",
    sandbox + "/crfpmoc/build/fprint.h": sandbox + "/usr/include/libfprint-2/fprint.h",
}
json.dump(plan, open(plan_path, "w"))
PY
    printf 'SRC-SO\n' > "$s/crfpmoc/build/libfprint-2.so.2.0.0"
    printf 'SRC-HDR\n' > "$s/crfpmoc/build/fprint.h"
    seed_local_conflicts "$s"
    mkdir -p "$s/usr/lib"
    ln -s "$referent" "$dest"
    if [ -L "$dest" ] && [ -e "$dest" ]; then ok; else fail "R72-18 copy leaf dangling after cleanup setup: dest must be a non-dangling symlink pre-run"; fi
    write_runner_header "$s"
    cat >> "$s/run.sh" << 'EOF'
export CRFPMOC_DIR="$SANDBOX/crfpmoc"
CLEAN_LOCAL_LIBFPRINT=1
export STUB_NINJA_INSTALL_WRITE_DESTS=1
install_fp_from_source
EOF
    run_snippet "$s"

    assert_eq "1" "$(cat "$s/run.rc")" "R72-18 copy leaf dangling after cleanup: rc 1 (refused)"
    assert_absent "$s/ninja-install.called" "R72-18 copy leaf dangling after cleanup: ninja install never invoked"
    assert_absent "$s/backups/.meson-plan-journal.json" "R72-18 copy leaf dangling after cleanup: staged journal aborted (absent)"
    assert_contains "staged meson destinations changed since staging" "$(run_log "$s")" "R72-18 copy leaf dangling after cleanup: validate refusal logged"
    assert_contains "dangling symlink destination" "$(run_log "$s")$(cat "$s/run.stdout" 2> /dev/null || echo '')" "R72-18 copy leaf dangling after cleanup: dangling copy refusal logged"
    assert_contains "$dest" "$(run_log "$s")$(cat "$s/run.stdout" 2> /dev/null || echo '')" "R72-18 copy leaf dangling after cleanup: dangling dest path logged"
    assert_contains "sudo rm -rf -- $referent" "$(calls_log "$s")" "R72-18 copy leaf dangling after cleanup: cleanup DID run (referent removed before validate)"
    assert_conflict_tree_removed "$s"
    if [ -L "$dest" ]; then ok; else fail "R72-18 copy leaf dangling after cleanup: leaf still a symlink"; fi
    assert_eq "$referent" "$(readlink "$dest" 2> /dev/null || echo MISSING)" "R72-18 copy leaf dangling after cleanup: leaf still targets the referent (original text)"
    assert_no_manifest_record "$s" "$dest"
    assert_conflicts_backed_up "$s"

    write_runner_header "$s"
    cat >> "$s/run.sh" << 'EOF'
rollback_component fingerprint
EOF
    run_snippet "$s"
    assert_eq "0" "$(cat "$s/run.rc")" "R72-18 copy leaf dangling after cleanup: rollback rc 0"
    assert_eq "MANUAL-SO-2.0.0" "$(cat "$referent" 2> /dev/null || echo MISSING)" "R72-18 copy leaf dangling after cleanup: referent restored by rollback"
    if [ -L "$dest" ]; then ok; else fail "R72-18 copy leaf dangling after cleanup: leaf unchanged by rollback (still a symlink)"; fi
    assert_eq "$referent" "$(readlink "$dest" 2> /dev/null || echo MISSING)" "R72-18 copy leaf dangling after cleanup: leaf text unchanged by rollback"
    if [ -e "$dest" ]; then ok; else fail "R72-18 copy leaf dangling after cleanup: dest resolves again after rollback"; fi
    if cmp -s "$dest" "$referent"; then ok; else fail "R72-18 copy leaf dangling after cleanup: cat dest equals referent bytes after rollback"; fi
}

test_source_copy_dest_leaf_nondangling_proceeds() {
    # R72-18 control (i): same absolute-src copy plan shape, but the
    # leaf dest points at a referent OUTSIDE the /usr/local cleanup
    # globs, so cleanup cannot dangle it: validate passes and the
    # install proceeds. Marker/rc only -- the ninja stub's `>` write
    # semantics differ from meson's do_copyfile, so no leaf-type or
    # referent-content asserts.
    setup_case_sandbox "src-copy-leaf-nondangling"
    local s="$CASE_SANDBOX"
    local dest="$s/usr/lib/libfprint-2.so.2"
    setup_source_fixture "$s" valid
    python3 - "$s/crfpmoc/build/meson-info/intro-installed.json" "$s" << 'PY'
import json, sys
plan_path, sandbox = sys.argv[1:3]
plan = {
    sandbox + "/crfpmoc/build/libfprint-2.so.2.0.0": sandbox + "/usr/lib/libfprint-2.so.2",
    sandbox + "/crfpmoc/build/fprint.h": sandbox + "/usr/include/libfprint-2/fprint.h",
}
json.dump(plan, open(plan_path, "w"))
PY
    printf 'SRC-SO\n' > "$s/crfpmoc/build/libfprint-2.so.2.0.0"
    printf 'SRC-HDR\n' > "$s/crfpmoc/build/fprint.h"
    seed_local_conflicts "$s"
    mkdir -p "$s/usr/lib" "$s/usr/lib-real"
    printf 'REAL-SO\n' > "$s/usr/lib-real/real.so"
    ln -s "$s/usr/lib-real/real.so" "$dest"
    if [ -L "$dest" ] && [ -e "$dest" ]; then ok; else fail "R72-18 copy leaf nondangling setup: dest must be a non-dangling symlink pre-run"; fi
    write_runner_header "$s"
    cat >> "$s/run.sh" << 'EOF'
export CRFPMOC_DIR="$SANDBOX/crfpmoc"
CLEAN_LOCAL_LIBFPRINT=1
export STUB_NINJA_INSTALL_WRITE_DESTS=1
install_fp_from_source
EOF
    run_snippet "$s"

    assert_eq "0" "$(cat "$s/run.rc")" "R72-18 copy leaf nondangling: rc 0 (proceeds)"
    assert_present "$s/ninja-install.called" "R72-18 copy leaf nondangling: ninja install invoked"
}

test_source_symlink_entry_leaf_dangling_exempt_proceeds() {
    # R72-18 control (ii): the UNMODIFIED fixture plan (bare src keys
    # = symlink kind) with the leaf dest pointing at the seeded
    # conflict referent. Cleanup dangles the leaf, but a symlink
    # entry is exempt from dangling revalidation (do_symlink never
    # follows the destination link), so the install proceeds.
    # Marker/rc only (stub write semantics differ from meson).
    setup_case_sandbox "src-symlink-leaf-dangling-exempt"
    local s="$CASE_SANDBOX"
    local dest="$s/usr/lib/libfprint-2.so.2"
    local referent="$s/usrlocal/lib/x86_64-linux-gnu/libfprint-2.so.2.0.0"
    setup_source_fixture "$s" valid
    seed_local_conflicts "$s"
    mkdir -p "$s/usr/lib"
    ln -s "$referent" "$dest"
    if [ -L "$dest" ] && [ -e "$dest" ]; then ok; else fail "R72-18 symlink leaf dangling exempt setup: dest must be a non-dangling symlink pre-run"; fi
    write_runner_header "$s"
    cat >> "$s/run.sh" << 'EOF'
export CRFPMOC_DIR="$SANDBOX/crfpmoc"
CLEAN_LOCAL_LIBFPRINT=1
export STUB_NINJA_INSTALL_WRITE_DESTS=1
install_fp_from_source
EOF
    run_snippet "$s"

    assert_eq "0" "$(cat "$s/run.rc")" "R72-18 symlink leaf dangling exempt: rc 0 (proceeds)"
    assert_present "$s/ninja-install.called" "R72-18 symlink leaf dangling exempt: ninja install invoked"
}

test_source_dryrun_conflict_preview() {
    # No flag: preview lists conflicts as would-refuse, rc 0, zero
    # manifest writes, no cp/rm/ninja calls.
    setup_case_sandbox "src-dryrun-noflag"
    local s="$CASE_SANDBOX"
    setup_source_fixture "$s" valid
    seed_local_conflicts "$s"
    write_runner_header "$s"
    cat >> "$s/run.sh" << 'EOF'
export CRFPMOC_DIR="$SANDBOX/crfpmoc"
export DRY_RUN=1
install_fp_from_source
EOF
    run_snippet "$s"

    assert_eq "0" "$(cat "$s/run.rc")" "dry-run no flag: rc 0 (preview)"
    assert_contains "would-refuse:" "$(run_log "$s")" "dry-run no flag: would-refuse preview logged"
    assert_contains "usrlocal/lib/x86_64-linux-gnu/libfprint-2.so.2.0.0" "$(run_log "$s")" "dry-run no flag: conflict listed"
    assert_conflict_tree_intact "$s"
    assert_absent "$s/manifest/install-manifest.json" "dry-run no flag: zero manifest writes"
    assert_absent "$s/ninja-install.called" "dry-run no flag: no ninja install"
    assert_not_contains "cp " "$(calls_log "$s")" "dry-run no flag: no cp calls"
    assert_not_contains "sudo rm" "$(calls_log "$s")" "dry-run no flag: no rm calls"
    assert_not_contains "ninja -C" "$(calls_log "$s")" "dry-run no flag: no ninja calls (ninja-build is only a dep package name)"

    # With flag: preview lists conflicts as would-back-up-and-remove.
    setup_case_sandbox "src-dryrun-flag"
    s="$CASE_SANDBOX"
    setup_source_fixture "$s" valid
    seed_local_conflicts "$s"
    write_runner_header "$s"
    cat >> "$s/run.sh" << 'EOF'
export CRFPMOC_DIR="$SANDBOX/crfpmoc"
export DRY_RUN=1
CLEAN_LOCAL_LIBFPRINT=1
install_fp_from_source
EOF
    run_snippet "$s"

    assert_eq "0" "$(cat "$s/run.rc")" "dry-run with flag: rc 0 (preview)"
    assert_contains "would-back-up-and-remove:" "$(run_log "$s")" "dry-run with flag: would-back-up-and-remove preview logged"
    assert_contains "usrlocal/include/libfprint-2" "$(run_log "$s")" "dry-run with flag: headers conflict listed"
    assert_conflict_tree_intact "$s"
    assert_absent "$s/manifest/install-manifest.json" "dry-run with flag: zero manifest writes"
    assert_absent "$s/ninja-install.called" "dry-run with flag: no ninja install"
    assert_not_contains "cp " "$(calls_log "$s")" "dry-run with flag: no cp calls"
    assert_not_contains "sudo rm" "$(calls_log "$s")" "dry-run with flag: no rm calls"
}

test_install_fp_body_source_failure_blocks_pam() {
    # Source mode: stub source fn returns 1 under the `|| rc=$?` tested
    # context; the body must capture it, return 1 and never configure PAM.
    setup_case_sandbox "body-src-fail"
    local s="$CASE_SANDBOX"
    write_runner_header "$s"
    cat >> "$s/run.sh" << 'EOF'
check_dmi_board() { return 0; }
check_cros_fp_device() { return 0; }
configure_udev_and_sleep_hook() { printf 'udev\n' >> "$SANDBOX/body.log"; }
configure_service_and_pam() { printf 'pam\n' >> "$SANDBOX/body.log"; }
install_fp_from_source() { printf 'source\n' >> "$SANDBOX/body.log"; return 1; }
INSTALL_MODE=source
rc=0
_install_fp_body || rc=$?
printf '%s\n' "$rc" > "$SANDBOX/fn.rc"
EOF
    run_snippet "$s"

    assert_eq "1" "$(cat "$s/fn.rc" 2> /dev/null || echo MISSING)" "body source-mode: stub source failure rc 1"
    assert_contains "source" "$(cat "$s/body.log")" "body source-mode: source fn was invoked"
    assert_not_contains "pam" "$(cat "$s/body.log")" "body source-mode: PAM NEVER invoked"

    # Auto-fallback mode: prebuilt rc 1, then stub source returns 1.
    setup_case_sandbox "body-auto-fallback-fail"
    s="$CASE_SANDBOX"
    write_runner_header "$s"
    cat >> "$s/run.sh" << 'EOF'
check_dmi_board() { return 0; }
check_cros_fp_device() { return 0; }
configure_udev_and_sleep_hook() { printf 'udev\n' >> "$SANDBOX/body.log"; }
configure_service_and_pam() { printf 'pam\n' >> "$SANDBOX/body.log"; }
try_install_prebuilt_package() { return 1; }
install_fp_from_source() { printf 'source\n' >> "$SANDBOX/body.log"; return 1; }
INSTALL_MODE=auto
rc=0
_install_fp_body || rc=$?
printf '%s\n' "$rc" > "$SANDBOX/fn.rc"
EOF
    run_snippet "$s"

    assert_eq "1" "$(cat "$s/fn.rc" 2> /dev/null || echo MISSING)" "body auto-fallback: stub source failure rc 1"
    assert_contains "source" "$(cat "$s/body.log")" "body auto-fallback: source fn was invoked"
    assert_not_contains "pam" "$(cat "$s/body.log")" "body auto-fallback: PAM NEVER invoked"
}

test_source_build_step_failures_hardened() {
    # Build-dep failure in a tested context (real source fn): rc 1, no
    # meson/ninja activity beyond the failed dep install.
    setup_case_sandbox "src-deps-fail"
    local s="$CASE_SANDBOX"
    setup_source_fixture "$s" valid
    write_runner_header "$s"
    cat >> "$s/run.sh" << 'EOF'
export CRFPMOC_DIR="$SANDBOX/crfpmoc"
export STUB_INSTALL_PACKAGES_RC=1
rc=0
install_fp_from_source || rc=$?
printf '%s\n' "$rc" > "$SANDBOX/fn.rc"
EOF
    run_snippet "$s"

    assert_eq "1" "$(cat "$s/fn.rc" 2> /dev/null || echo MISSING)" "build deps fail (tested context): source rc 1"
    assert_contains "install_packages" "$(calls_log "$s")" "build deps fail: dep install attempted"
    assert_not_contains "meson setup" "$(calls_log "$s")" "build deps fail: meson NEVER invoked"
    assert_absent "$s/ninja-install.called" "build deps fail: ninja install never invoked"
    assert_contains "Failed to install build dependencies" "$(run_log "$s")" "build deps fail: failure logged"

    # meson setup (--reconfigure branch, fixture has build.ninja) fails.
    setup_case_sandbox "src-meson-fail"
    s="$CASE_SANDBOX"
    setup_source_fixture "$s" valid
    write_runner_header "$s"
    cat >> "$s/run.sh" << 'EOF'
export CRFPMOC_DIR="$SANDBOX/crfpmoc"
export STUB_MESON_RC=1
rc=0
install_fp_from_source || rc=$?
printf '%s\n' "$rc" > "$SANDBOX/fn.rc"
EOF
    run_snippet "$s"

    assert_eq "1" "$(cat "$s/fn.rc" 2> /dev/null || echo MISSING)" "meson setup fails: source rc 1"
    assert_contains "meson setup" "$(calls_log "$s")" "meson setup fails: meson attempted"
    assert_not_contains "ninja -C" "$(calls_log "$s")" "meson setup fails: ninja NEVER invoked"
    assert_absent "$s/ninja-install.called" "meson setup fails: ninja install never invoked"

    # ninja build fails: no install marker.
    setup_case_sandbox "src-ninja-build-fail"
    s="$CASE_SANDBOX"
    setup_source_fixture "$s" valid
    write_runner_header "$s"
    cat >> "$s/run.sh" << 'EOF'
export CRFPMOC_DIR="$SANDBOX/crfpmoc"
export STUB_NINJA_BUILD_RC=1
rc=0
install_fp_from_source || rc=$?
printf '%s\n' "$rc" > "$SANDBOX/fn.rc"
EOF
    run_snippet "$s"

    assert_eq "1" "$(cat "$s/fn.rc" 2> /dev/null || echo MISSING)" "ninja build fails: source rc 1"
    assert_contains "ninja -C build" "$(calls_log "$s")" "ninja build fails: build attempted"
    assert_absent "$s/ninja-install.called" "ninja build fails: ninja install never invoked"

    # ldconfig fails after a successful ninja install: rc 1.
    setup_case_sandbox "src-ldconfig-fail"
    s="$CASE_SANDBOX"
    setup_source_fixture "$s" valid
    write_runner_header "$s"
    cat >> "$s/run.sh" << 'EOF'
export CRFPMOC_DIR="$SANDBOX/crfpmoc"
export STUB_LDCONFIG_RC=1
rc=0
install_fp_from_source || rc=$?
printf '%s\n' "$rc" > "$SANDBOX/fn.rc"
EOF
    run_snippet "$s"

    assert_eq "1" "$(cat "$s/fn.rc" 2> /dev/null || echo MISSING)" "ldconfig fails: source rc 1"
    assert_present "$s/ninja-install.called" "ldconfig fails: ninja install had run before ldconfig"
    assert_contains "ldconfig" "$(calls_log "$s")" "ldconfig fails: ldconfig attempted"
}

test_source_temp_build_tree_cleaned_on_clone_failure() {
    # No CRFPMOC_DIR and no sibling tree: the fn mktemps a build tree,
    # the (stubbed) git clone fails, and the RETURN trap must remove the
    # recorded mktemp dir.
    setup_case_sandbox "src-temp-clone-fail"
    local s="$CASE_SANDBOX"
    write_runner_header "$s"
    cat >> "$s/run.sh" << 'EOF'
ROOT_DIR="$SANDBOX/fake-root"
git() {
    local last=""
    for last in "$@"; do :; done
    printf '%s\n' "$last" > "$SANDBOX/git-clone-target.txt"
    return 1
}
install_fp_from_source
EOF
    run_snippet "$s"

    local temp_dir=""
    temp_dir="$(cat "$s/git-clone-target.txt" 2> /dev/null || echo MISSING)"
    assert_eq "1" "$(cat "$s/run.rc")" "temp tree clone failure: rc 1"
    assert_contains "Failed to clone" "$(run_log "$s")" "temp tree clone failure: clone failure logged"
    case "$(basename -- "$temp_dir")" in
        crfpmoc-build-*) ok ;;
        *) fail "temp tree clone failure: recorded target is a crfpmoc-build-* mktemp dir (got: $temp_dir)" ;;
    esac
    assert_absent "$temp_dir" "temp tree clone failure: RETURN trap removed the mktemp tree"
}

test_auto_prebuilt_success_clean_flag_warns() {
    setup_case_sandbox "pkg-auto-cleanflag-warn"
    local s="$CASE_SANDBOX"
    setup_prebuilt_fixture "$s" deb
    write_runner_header "$s"
    cat >> "$s/run.sh" << 'EOF'
DISTRO_FAMILY=debian
CLEAN_LOCAL_LIBFPRINT=1
export STUB_DPKG_RC=0
export STUB_DPKG_EFFECT=installed
export STUB_PKG_VERSION=1.94.10-2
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

    assert_eq "0" "$(cat "$s/fn.rc" 2> /dev/null || echo MISSING)" "auto prebuilt success + clean flag: body rc 0"
    assert_contains "--clean-local-libfprint had no effect" "$(run_log "$s")" "auto prebuilt success + clean flag: no-effect warning logged"
    assert_contains "pam" "$(cat "$s/body.log")" "auto prebuilt success + clean flag: PAM configured"
    assert_not_contains "source" "$(cat "$s/body.log")" "auto prebuilt success + clean flag: source build NEVER invoked"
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

test_prebuilt_dep_failure_rc3_mutating() {
    # R2-P2/R72-06: ANY runtime dependency failure is rc 3, even with an
    # unchanged absent-clean single-package state — the dependency
    # transaction may have partially mutated other packages, so no
    # source fallback is safe on a name-only query. The post-dep requery
    # is guidance only; the candidate is never attempted.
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
    assert_eq "3" "$(cat "$s/fn.rc" 2> /dev/null || echo MISSING)" "#60 dep failure: try rc 3 (conservative, dep transaction may have mutated)"
    assert_contains "runtime dependency installation failed" "$(run_log "$s")" "#60 dep failure: dep-failure refusal logged"
    assert_contains "refusing candidate install, source fallback and PAM" "$(run_log "$s")" "#60 dep failure: no-fallback refusal logged"
    assert_not_contains "returning rc=1" "$(run_log "$s")" "#60 dep failure: no rc1 fallback claim"
    assert_not_contains "dpkg -i" "$(calls_log "$s")" "#60 dep failure: dpkg stub never invoked"
    assert_not_contains "apt-get install -f" "$(calls_log "$s")" "#60 dep failure: no repair attempted"
    assert_contains "dpkg-query" "$(calls_log "$s")" "#60 dep failure: snapshot and post-dep requery ran"
    assert_contains "install_packages" "$(calls_log "$s")" "#60 dep failure: runtime dependency install attempted"
    assert_eq "deinstall ok config-files" "$(cat "$s/pkg.status" 2> /dev/null || echo MISSING)" "#60 dep failure: seed status intact"
    assert_eq "1.94.10-1" "$(cat "$s/pkg.version" 2> /dev/null || echo MISSING)" "#60 dep failure: seed version intact"
}

test_auto_apt_repair_removes_stops_no_fallback() {
    # R2-P2/R72-11: dpkg -i partially unpacks the candidate (half effect,
    # rc 1), apt-get install -f "succeeds" by removing it -> the
    # candidate transaction WAS attempted and the final state is
    # absent-clean, so try returns rc 3 DIRECTLY (attempted-absent): no
    # source fallback, no PAM, no cleanup removal, no success banner.
    # Final absence alone never proves an unchanged system.
    setup_case_sandbox "pkg-auto-repair-removes-stops"
    local s="$CASE_SANDBOX"
    setup_prebuilt_fixture "$s" deb
    write_runner_header "$s"
    cat >> "$s/run.sh" << 'EOF'
DISTRO_FAMILY=debian
export STUB_DPKG_RC=1
export STUB_DPKG_EFFECT=half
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

    assert_eq "1" "$(cat "$s/fn.rc" 2> /dev/null || echo MISSING)" "#60 apt repair removes: body rc 1 (try rc3 attempted-absent, stops)"
    assert_contains "apt-get install -f" "$(calls_log "$s")" "#60 apt repair removes: apt repair attempted"
    assert_not_contains "remove libfprint-crfpmoc" "$(calls_log "$s")" "#60 apt repair removes: no cleanup removal (direct rc3, already absent)"
    assert_not_contains "source" "$(cat "$s/body.log")" "#60 apt repair removes: source fallback NEVER invoked"
    assert_not_contains "pam" "$(cat "$s/body.log")" "#60 apt repair removes: PAM configuration NEVER invoked"
    assert_contains "candidate transaction was attempted" "$(run_log "$s")" "#60 apt repair removes: attempted-transaction refusal logged"
    assert_not_contains "safe fallback" "$(run_log "$s")" "#60 apt repair removes: no safe-fallback claim"
    assert_not_contains "Prebuilt package installed successfully" "$(run_log "$s")" "#60 apt repair removes: no prebuilt success log"
    assert_not_contains "Fingerprint setup completed successfully" "$(cat "$s/run.stdout" 2> /dev/null || echo '')" "#60 apt repair removes: no final success banner (stderr, not log.txt)"
    assert_absent "$s/pkg.status" "#60 apt repair removes: package absent after repair removal"
}

test_auto_apt_repair_noop_after_dpkg_reject_rc3() {
    # R2-P2/R72-05: dpkg rejects the candidate pre-unpack (rc 1,
    # unchanged, so the post-dpkg observation D equals the pre-candidate
    # snapshot P) and apt-get install -f then records the desired
    # package rc 0. Final == desired is NOT candidate-applied evidence
    # (D == P): try rc 3 identity-not-applied, no PAM, no success, no
    # manifest record. (A genuine repair is covered by
    # test_prebuilt_deb_apt_repair_positive_postdpkg_half_rc0.)
    setup_case_sandbox "pkg-auto-apt-repair-noop"
    local s="$CASE_SANDBOX"
    setup_prebuilt_fixture "$s" deb
    seed_empty_manifest "$s"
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

    assert_eq "1" "$(cat "$s/fn.rc" 2> /dev/null || echo MISSING)" "#60 apt repair noop: body rc 1 (try rc3 identity-not-applied)"
    assert_not_contains "pam" "$(cat "$s/body.log")" "#60 apt repair noop: PAM configuration NEVER invoked"
    assert_not_contains "source" "$(cat "$s/body.log")" "#60 apt repair noop: source build NEVER invoked"
    assert_not_contains "Prebuilt package installed successfully" "$(run_log "$s")" "#60 apt repair noop: no prebuilt success log"
    assert_contains "candidate not confirmed installed" "$(run_log "$s")" "#60 apt repair noop: candidate-not-confirmed logged"
    assert_contains "not claiming success" "$(run_log "$s")" "#60 apt repair noop: not-claiming-success logged"
    assert_contains "Status" "$(calls_log "$s")" "#60 apt repair noop: dpkg-query Status postcondition ran"
    assert_contains "apt-get install -f" "$(calls_log "$s")" "#60 apt repair noop: apt repair attempted"
    assert_no_package_record "$s" "#60 apt repair noop: no manifest package record added"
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
    assert_not_contains "remove libfprint-crfpmoc" "$(calls_log "$s")" "R72-01 preserved deb: NO removal of the healthy old package"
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
    # #55: the postcondition-verified install records real package ownership.
    if manifest_package_record_ok "$s"; then
        ok
    else
        fail "#55 happy deb: packages[] must contain libfprint-crfpmoc/fingerprint"
    fi
    # R73-01: the recorded identity is the verified post-install identity.
    assert_eq "1.94.10-2" "$(python3 -c 'import json,sys; d=json.load(open(sys.argv[1])); print([p.get("evra","") for p in d.get("packages",[]) if p.get("name")=="libfprint-crfpmoc"][0])' "$s/manifest/install-manifest.json" 2> /dev/null || echo MISSING)" "R73-01 happy deb: recorded evra is the candidate identity"
    assert_eq "amd64" "$(python3 -c 'import json,sys; d=json.load(open(sys.argv[1])); print([p.get("arch","") for p in d.get("packages",[]) if p.get("name")=="libfprint-crfpmoc"][0])' "$s/manifest/install-manifest.json" 2> /dev/null || echo MISSING)" "R73-01 happy deb: recorded arch is amd64"
}

test_prebuilt_deb_happy_add_package_failure_warn_only() {
    # C-NIT1: row 2 proved the candidate applied, so a failing
    # manifest_add_package is warn-only (installer fp:2007): try still
    # returns 0 and PAM is not denied, but no ownership record exists
    # afterwards — the uninstaller will leave the package in place.
    setup_case_sandbox "pkg-deb-happy-addpkg-fail"
    local s="$CASE_SANDBOX"
    setup_prebuilt_fixture "$s" deb
    seed_empty_manifest "$s"
    write_runner_header "$s"
    cat >> "$s/run.sh" << 'EOF'
DISTRO_FAMILY=debian
export STUB_DPKG_RC=0
export STUB_DPKG_EFFECT=installed
export STUB_PKG_VERSION=1.94.10-2
manifest_add_package() { return 1; }
rc=0
try_install_prebuilt_package || rc=$?
printf '%s\n' "$rc" > "$SANDBOX/fn.rc"
EOF
    run_try_prebuilt "$s"

    assert_eq "0" "$(cat "$s/fn.rc" 2> /dev/null || echo MISSING)" "#60 happy deb addpkg-fail: rc 0 (record failure is warn-only)"
    assert_contains "Status" "$(calls_log "$s")" "#60 happy deb addpkg-fail: dpkg-query Status postcondition ran"
    assert_contains "recording its package ownership in the manifest failed" "$(run_log "$s")" "#60 happy deb addpkg-fail: warn-only failure logged"
    assert_contains "uninstall will leave this package in place" "$(run_log "$s")" "#60 happy deb addpkg-fail: leave-in-place consequence logged"
    assert_no_package_record "$s" "#60 happy deb addpkg-fail: no package ownership record written"
}

test_prebuilt_rpm_happy() {
    # R72-04: the stub's default rpm absence now reports on stdout (real
    # RPMLOG_NOTICE routing), so this happy path also proves the strict
    # stdout-absence snapshot/postcondition handling end to end.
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
    assert_eq "1.94.10-2.fc42.x86_64" "$(python3 -c 'import json,sys; d=json.load(open(sys.argv[1])); print([p.get("evra","") for p in d.get("packages",[]) if p.get("name")=="libfprint-crfpmoc"][0])' "$s/manifest/install-manifest.json" 2> /dev/null || echo MISSING)" "R73-01 happy rpm: recorded evra is the candidate identity"
    assert_eq "x86_64" "$(python3 -c 'import json,sys; d=json.load(open(sys.argv[1])); print([p.get("arch","") for p in d.get("packages",[]) if p.get("name")=="libfprint-crfpmoc"][0])' "$s/manifest/install-manifest.json" 2> /dev/null || echo MISSING)" "R73-01 happy rpm: recorded arch is x86_64"
}

test_prebuilt_rpm_not_installed_stops_no_fallback() {
    # R2-P2/R72-11: manager ok but nothing recorded, snapshot/pre-
    # candidate/post all absent-clean => the transaction was attempted,
    # so try rc 3 attempted-absent (direct, no cleanup), NOT rc 1.
    setup_case_sandbox "pkg-rpm-missing"
    local s="$CASE_SANDBOX"
    setup_prebuilt_fixture "$s" rpm
    seed_empty_manifest "$s"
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

    assert_eq "3" "$(cat "$s/fn.rc" 2> /dev/null || echo MISSING)" "#60 rpm manager ok but not recorded unchanged absent: rc 3 (attempted-absent, stops)"
    assert_not_contains "returning rc=1 for safe fallback" "$(run_log "$s")" "#60 rpm not installed: no rc1 safe-fallback claim"
    assert_contains "candidate transaction was attempted" "$(run_log "$s")" "#60 rpm not installed: attempted-transaction refusal logged"
    assert_no_package_record "$s" "#60 rpm not installed: no manifest package record added"
    assert_contains "rpm -q" "$(calls_log "$s")" "#60 rpm not installed: rpm -q postcondition ran"
}

test_prebuilt_arch_happy_and_missing_stops() {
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
    assert_contains "pacman -Qip" "$(calls_log "$s")" "#60 happy arch: pacman -Qip candidate metadata query ran"
    assert_contains "pacman -Qi libfprint-crfpmoc" "$(calls_log "$s")" "#60 happy arch: pacman -Qi installed query ran"
    if manifest_package_record_ok "$s"; then
        ok
    else
        fail "#55 happy arch: packages[] must contain libfprint-crfpmoc/fingerprint"
    fi
    assert_eq "1.94.10-2" "$(python3 -c 'import json,sys; d=json.load(open(sys.argv[1])); print([p.get("evra","") for p in d.get("packages",[]) if p.get("name")=="libfprint-crfpmoc"][0])' "$s/manifest/install-manifest.json" 2> /dev/null || echo MISSING)" "R73-01 happy arch: recorded evra is the candidate identity"
    assert_eq "x86_64" "$(python3 -c 'import json,sys; d=json.load(open(sys.argv[1])); print([p.get("arch","") for p in d.get("packages",[]) if p.get("name")=="libfprint-crfpmoc"][0])' "$s/manifest/install-manifest.json" 2> /dev/null || echo MISSING)" "R73-01 happy arch: recorded arch is x86_64"

    setup_case_sandbox "pkg-arch-missing"
    s="$CASE_SANDBOX"
    setup_prebuilt_fixture "$s" arch
    seed_empty_manifest "$s"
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
    assert_eq "3" "$(cat "$s/fn.rc" 2> /dev/null || echo MISSING)" "#60 arch manager ok but not recorded unchanged absent: rc 3 (attempted-absent, stops)"
    assert_contains "candidate transaction was attempted" "$(run_log "$s")" "#60 arch missing: attempted-transaction refusal logged"
    assert_contains "pacman -Qip" "$(calls_log "$s")" "#60 arch missing: pacman -Qip candidate metadata query ran"
    assert_contains "pacman -Qi libfprint-crfpmoc" "$(calls_log "$s")" "#60 arch missing: pacman -Qi installed query ran"
    assert_no_package_record "$s" "#60 arch missing: no manifest package record added"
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
    assert_not_contains "remove libfprint-crfpmoc" "$(calls_log "$s")" "R72-01 preserved rpm: NO removal of the healthy old package"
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
    assert_contains "pacman -Qip" "$(calls_log "$s")" "R72-01 preserved arch: pacman -Qip metadata query ran"
    assert_contains "pacman -Qi libfprint-crfpmoc" "$(calls_log "$s")" "R72-01 preserved arch: pacman -Qi snapshot query ran"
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
    assert_contains "apt-get -o APT::Get::Assume-Yes=false -o APT::Get::Assume-No=false remove libfprint-crfpmoc" "$(calls_log "$s")" "absent+half cleanup ok: removal attempted"
    assert_absent "$s/pkg.status" "absent+half cleanup ok: package files removed"
    assert_contains "absence verified" "$(run_log "$s")" "absent+half cleanup ok: verified-absence guidance logged"
    assert_not_contains "source" "$(cat "$s/body.log")" "absent+half cleanup ok: source build NEVER invoked"
    assert_not_contains "pam" "$(cat "$s/body.log")" "absent+half cleanup ok: PAM configuration NEVER invoked"
    assert_not_contains "Prebuilt package installed successfully" "$(run_log "$s")" "absent+half cleanup ok: no prebuilt success log"
}

test_prebuilt_cleanup_apt_sim_stderr_warning_removes_verified() {
    # R73-05 simulate-stderr (cleanup site): same absent+half flow as
    # test_auto_absent_half_cleanup_removes_verified, but the apt
    # simulate also emits the benign stable-CLI WARNING line on
    # stderr — allowlisted, so the guarded cleanup still proceeds.
    setup_case_sandbox "pkg-auto-absent-half-cleanup-sim-warning"
    local s="$CASE_SANDBOX"
    setup_prebuilt_fixture "$s" deb
    write_runner_header "$s"
    cat >> "$s/run.sh" << 'EOF'
DISTRO_FAMILY=debian
export STUB_DPKG_RC=0
export STUB_DPKG_EFFECT=half
export STUB_APT_REMOVE_EFFECT=removed
export STUB_APT_REMOVE_RC=0
export STUB_APT_SIM_STDERR=warning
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

    assert_eq "1" "$(cat "$s/fn.rc" 2> /dev/null || echo MISSING)" "R73-05 sim-stderr apt warning: body rc 1 (fail, no fallback)"
    assert_contains "apt-get -s remove -y libfprint-crfpmoc" "$(calls_log "$s")" "R73-05 sim-stderr apt warning: simulate ran"
    assert_contains "apt-get -o APT::Get::Assume-Yes=false -o APT::Get::Assume-No=false remove libfprint-crfpmoc" "$(calls_log "$s")" "R73-05 sim-stderr apt warning: removal attempted"
    assert_absent "$s/pkg.status" "R73-05 sim-stderr apt warning: package files removed"
    assert_contains "absence verified" "$(run_log "$s")" "R73-05 sim-stderr apt warning: verified-absence guidance logged"
    assert_not_contains "source" "$(cat "$s/body.log")" "R73-05 sim-stderr apt warning: source build NEVER invoked"
    assert_not_contains "pam" "$(cat "$s/body.log")" "R73-05 sim-stderr apt warning: PAM configuration NEVER invoked"
}

test_prebuilt_cleanup_transaction_plan_extra_blocks_removal() {
    # R73-05 (cleanup site): I/P absent-clean, candidate leaves a
    # half-configured partial (rc 2); the snapshot-gated cleanup now
    # simulates first — stub plan would also remove fprintd, so the
    # real remove must NEVER run, the partial state stays intact,
    # and cleanup lands rc 3 (manual guidance, no fallback/PAM).
    setup_case_sandbox "pkg-auto-cleanup-plan-extra"
    local s="$CASE_SANDBOX"
    setup_prebuilt_fixture "$s" deb
    write_runner_header "$s"
    cat >> "$s/run.sh" << 'EOF'
DISTRO_FAMILY=debian
export STUB_DPKG_RC=0
export STUB_DPKG_EFFECT=half
export STUB_APT_REMOVE_EFFECT=removed
export STUB_APT_PLAN_EFFECT=extra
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

    assert_eq "1" "$(cat "$s/fn.rc" 2> /dev/null || echo MISSING)" "R73-05 cleanup plan-extra: body rc 1 (fail, no fallback)"
    assert_contains "apt-get -s remove -y libfprint-crfpmoc" "$(calls_log "$s")" "R73-05 cleanup plan-extra: simulate ran"
    assert_not_contains "remove libfprint-crfpmoc" "$(calls_log "$s")" "R73-05 cleanup plan-extra: real remove NEVER ran"
    assert_eq "install ok half-configured" "$(cat "$s/pkg.status" 2> /dev/null || echo MISSING)" "R73-05 cleanup plan-extra: half-configured state intact"
    assert_contains "would also remove: fprintd" "$(run_log "$s")" "R73-05 cleanup plan-extra: extra package named in refusal"
    assert_contains "cleanup outcome is unknown" "$(run_log "$s")" "R73-05 cleanup plan-extra: rc3 manual guidance logged"
    assert_contains "transaction plan rejected or unparseable" "$(run_log "$s")" "R73-05 cleanup plan-extra: rc3 reporter distinguishes the plan refusal"
    assert_contains "exact manual command was already logged by the guarded removal helper" "$(run_log "$s")" "R73-05 cleanup plan-extra: rc3 reporter references the already-logged manual command"
    assert_not_contains "absence verified" "$(run_log "$s")" "R73-05 cleanup plan-extra: no verified-absence claim"
    assert_not_contains "source" "$(cat "$s/body.log")" "R73-05 cleanup plan-extra: source build NEVER invoked"
    assert_not_contains "pam" "$(cat "$s/body.log")" "R73-05 cleanup plan-extra: PAM configuration NEVER invoked"
}

test_prebuilt_cleanup_no_tty_blocks_removal_rc3() {
    # R73-05 Stage 3 (cleanup site): same TTY-bound path as the owned
    # uninstall. With _fp_remove_tty_ok forced false (overriding the
    # runner-header seam), the clean simulate still runs but the real
    # remove must NEVER run; cleanup lands rc 3 (manual guidance,
    # exact manual command), partial state intact, no fallback/PAM.
    setup_case_sandbox "pkg-auto-cleanup-no-tty"
    local s="$CASE_SANDBOX"
    setup_prebuilt_fixture "$s" deb
    write_runner_header "$s"
    cat >> "$s/run.sh" << 'EOF'
DISTRO_FAMILY=debian
export STUB_DPKG_RC=0
export STUB_DPKG_EFFECT=half
export STUB_APT_REMOVE_EFFECT=removed
_fp_remove_tty_ok() { return 1; }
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

    assert_eq "1" "$(cat "$s/fn.rc" 2> /dev/null || echo MISSING)" "R73-05s3 cleanup no-tty: body rc 1 (fail, no fallback)"
    assert_contains "apt-get -s remove -y libfprint-crfpmoc" "$(calls_log "$s")" "R73-05s3 cleanup no-tty: advisory simulate ran"
    assert_not_contains "remove libfprint-crfpmoc" "$(calls_log "$s")" "R73-05s3 cleanup no-tty: real remove NEVER ran"
    assert_eq "install ok half-configured" "$(cat "$s/pkg.status" 2> /dev/null || echo MISSING)" "R73-05s3 cleanup no-tty: half-configured state intact"
    assert_contains "sudo apt-get remove libfprint-crfpmoc" "$(run_log "$s")" "R73-05s3 cleanup no-tty: exact manual command logged"
    assert_contains "cleanup outcome is unknown" "$(run_log "$s")" "R73-05s3 cleanup no-tty: rc3 manual guidance logged"
    assert_contains "guarded removal refused: stdin is not a terminal, so no automated removal ran" "$(run_log "$s")" "R73-05s3 cleanup no-tty: rc3 reporter distinguishes the TTY refusal"
    assert_contains "exact manual command was already logged by the guarded removal helper" "$(run_log "$s")" "R73-05s3 cleanup no-tty: rc3 reporter references the already-logged manual command"
    assert_not_contains "absence verified" "$(run_log "$s")" "R73-05s3 cleanup no-tty: no verified-absence claim"
    assert_not_contains "source" "$(cat "$s/body.log")" "R73-05s3 cleanup no-tty: source build NEVER invoked"
    assert_not_contains "pam" "$(cat "$s/body.log")" "R73-05s3 cleanup no-tty: PAM configuration NEVER invoked"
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
    assert_contains "apt-get -o APT::Get::Assume-Yes=false -o APT::Get::Assume-No=false remove libfprint-crfpmoc" "$(calls_log "$s")" "absent+half cleanup fails: removal attempted"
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
    assert_contains "apt-get -o APT::Get::Assume-Yes=false -o APT::Get::Assume-No=false remove libfprint-crfpmoc" "$(calls_log "$s")" "absent+half cleanup qerr: removal attempted"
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
    assert_not_contains "remove libfprint-crfpmoc" "$(calls_log "$s")" "same-version manager fail: NO removal attempted"
    assert_eq "1.94.10-2" "$(cat "$s/pkg.version" 2> /dev/null || echo MISSING)" "same-version manager fail: seed version intact"
    assert_not_contains "source" "$(cat "$s/body.log")" "same-version manager fail: source build NEVER invoked"
    assert_not_contains "pam" "$(cat "$s/body.log")" "same-version manager fail: PAM configuration NEVER invoked"
    assert_contains "not claiming success" "$(run_log "$s")" "same-version manager fail: not-claiming-success logged"
    assert_contains "1.94.10-2" "$(run_log "$s")" "same-version manager fail: desired EVR logged"
    assert_not_contains "Prebuilt package installed successfully" "$(run_log "$s")" "same-version manager fail: no prebuilt success log"
    assert_not_contains "Fingerprint setup completed successfully" "$(cat "$s/run.stdout" 2> /dev/null || echo '')" "same-version manager fail: no final success banner (stderr, not log.txt)"
}

test_prebuilt_deb_apt_noop_same_version_rc3() {
    # Provenance (final prebuilt-lane review §4, deb): preseeded
    # healthy -2 (the desired version), dpkg rejects the same-EVR
    # candidate pre-unpack (rc 1, unchanged) and apt-get install -f
    # no-ops rc 0 on the PRE-EXISTING package. manager_final_ok would
    # be 1 via apt alone, but no candidate bytes were applied
    # (dpkg rc != 0 and post == snapshot) => try rc 3, NOT a masked
    # success on pre-existing bytes: no PAM, no prebuilt success, no
    # manifest package record, seed intact, no removal. Mirrors the
    # both-fail variant above with apt_rc 0.
    setup_case_sandbox "pkg-deb-apt-noop-same-version"
    local s="$CASE_SANDBOX"
    setup_prebuilt_fixture "$s" deb
    seed_empty_manifest "$s"
    seed_deb_pkg "$s" "install ok installed" "1.94.10-2" "amd64"
    write_runner_header "$s"
    cat >> "$s/run.sh" << 'EOF'
DISTRO_FAMILY=debian
export STUB_DPKG_RC=1
export STUB_DPKG_EFFECT=unchanged
export STUB_APT_EFFECT=unchanged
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

    assert_eq "1" "$(cat "$s/fn.rc" 2> /dev/null || echo MISSING)" "apt noop same-version deb: body rc 1 (try rc3, not masked success)"
    assert_contains "apt-get install -f" "$(calls_log "$s")" "apt noop same-version deb: apt repair attempted rc0"
    assert_not_contains "remove libfprint-crfpmoc" "$(calls_log "$s")" "apt noop same-version deb: NO removal attempted"
    assert_eq "install ok installed" "$(cat "$s/pkg.status" 2> /dev/null || echo MISSING)" "apt noop same-version deb: seed status intact"
    assert_eq "1.94.10-2" "$(cat "$s/pkg.version" 2> /dev/null || echo MISSING)" "apt noop same-version deb: seed version intact"
    assert_not_contains "source" "$(cat "$s/body.log")" "apt noop same-version deb: source build NEVER invoked"
    assert_not_contains "pam" "$(cat "$s/body.log")" "apt noop same-version deb: PAM configuration NEVER invoked"
    assert_contains "candidate not confirmed installed" "$(run_log "$s")" "apt noop same-version deb: candidate-not-confirmed logged"
    assert_contains "not claiming success" "$(run_log "$s")" "apt noop same-version deb: not-claiming-success logged"
    assert_contains "1.94.10-2" "$(run_log "$s")" "apt noop same-version deb: desired EVR logged"
    assert_not_contains "Prebuilt package installed successfully" "$(run_log "$s")" "apt noop same-version deb: no prebuilt success log"
    assert_not_contains "Fingerprint setup completed successfully" "$(cat "$s/run.stdout" 2> /dev/null || echo '')" "apt noop same-version deb: no final success banner (stderr, not log.txt)"
    assert_no_package_record "$s" "apt noop same-version deb: no manifest package record added"
}

test_prebuilt_rpm_dnf_noop_same_version_rc3() {
    # Provenance (rpm symmetry): preseeded healthy desired EVRA (TSV
    # seed), candidate same version, dnf rc 0 with no state change
    # (already-installed skip) => post == snapshot, so candidate
    # bytes are not confirmed installed => try rc 3: no PAM, no
    # prebuilt success, no manifest package record, seed intact, no
    # removal.
    setup_case_sandbox "pkg-rpm-dnf-noop-same-version"
    local s="$CASE_SANDBOX"
    setup_prebuilt_fixture "$s" rpm
    seed_empty_manifest "$s"
    seed_rpm_pkg "$s" $'libfprint-crfpmoc\t(none)\t1.94.10\t2.fc42\tx86_64'
    write_runner_header "$s"
    cat >> "$s/run.sh" << 'EOF'
DISTRO_FAMILY=fedora
export STUB_DNF_EFFECT=none
export STUB_DNF_RC=0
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

    assert_eq "1" "$(cat "$s/fn.rc" 2> /dev/null || echo MISSING)" "dnf noop same-version rpm: body rc 1 (try rc3, not masked success)"
    assert_contains "dnf install" "$(calls_log "$s")" "dnf noop same-version rpm: dnf install attempted rc0"
    assert_not_contains "remove libfprint-crfpmoc" "$(calls_log "$s")" "dnf noop same-version rpm: NO removal attempted"
    assert_eq $'libfprint-crfpmoc\t(none)\t1.94.10\t2.fc42\tx86_64' "$(cat "$s/rpm.q" 2> /dev/null || echo MISSING)" "dnf noop same-version rpm: seed intact"
    assert_not_contains "source" "$(cat "$s/body.log")" "dnf noop same-version rpm: source build NEVER invoked"
    assert_not_contains "pam" "$(cat "$s/body.log")" "dnf noop same-version rpm: PAM configuration NEVER invoked"
    assert_contains "candidate not confirmed installed" "$(run_log "$s")" "dnf noop same-version rpm: candidate-not-confirmed logged"
    assert_contains "not claiming success" "$(run_log "$s")" "dnf noop same-version rpm: not-claiming-success logged"
    assert_not_contains "Prebuilt package installed successfully" "$(run_log "$s")" "dnf noop same-version rpm: no prebuilt success log"
    assert_not_contains "Fingerprint setup completed successfully" "$(cat "$s/run.stdout" 2> /dev/null || echo '')" "dnf noop same-version rpm: no final success banner (stderr, not log.txt)"
    assert_no_package_record "$s" "dnf noop same-version rpm: no manifest package record added"
}

test_prebuilt_arch_pacman_reinstall_same_version_rc0() {
    # Provenance control (arch): preseeded healthy desired version,
    # pacman -U rc 0 with no recorded state change => rc 0 + PAM,
    # because pacman -U reinstalls the same version by design
    # (candidate bytes ARE applied on rc 0, unlike dnf/apt no-ops).
    setup_case_sandbox "pkg-arch-pacman-reinstall-same-version"
    local s="$CASE_SANDBOX"
    setup_prebuilt_fixture "$s" arch
    seed_arch_pkg "$s" "1.94.10-2"
    seed_empty_manifest "$s"
    write_runner_header "$s"
    cat >> "$s/run.sh" << 'EOF'
DISTRO_FAMILY=arch
export STUB_PACMAN_EFFECT=none
export STUB_PACMAN_RC=0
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

    assert_eq "0" "$(cat "$s/fn.rc" 2> /dev/null || echo MISSING)" "pacman reinstall same-version arch: body rc 0"
    assert_contains "pacman -Qip" "$(calls_log "$s")" "pacman reinstall same-version arch: pacman -Qip metadata query ran"
    assert_contains "pacman -Qi libfprint-crfpmoc" "$(calls_log "$s")" "pacman reinstall same-version arch: pacman -Qi installed query ran"
    assert_contains "pacman -U" "$(calls_log "$s")" "pacman reinstall same-version arch: pacman -U attempted rc0"
    assert_not_contains "pacman -R" "$(calls_log "$s")" "pacman reinstall same-version arch: NO removal attempted"
    assert_eq "libfprint-crfpmoc 1.94.10-2" "$(cat "$s/pacman.q" 2> /dev/null || echo MISSING)" "pacman reinstall same-version arch: seed intact"
    assert_not_contains "source" "$(cat "$s/body.log")" "pacman reinstall same-version arch: source build NEVER invoked"
    assert_contains "pam" "$(cat "$s/body.log")" "pacman reinstall same-version arch: PAM configuration invoked"
    assert_contains "Prebuilt package installed successfully" "$(run_log "$s")" "pacman reinstall same-version arch: prebuilt success log"
    # R73-01: a same-version reinstall of a pre-existing package the
    # project never owned must NOT acquire uninstall delete rights.
    assert_no_package_record "$s" "R73-01 pacman same-version reinstall: no ownership record added"
    assert_contains "no package-ownership record was added" "$(run_log "$s")" "R73-01 pacman same-version reinstall: no-ownership warn logged"
    assert_contains "uninstall will leave this package in place" "$(run_log "$s")" "R73-01 pacman same-version reinstall: leave-in-place consequence logged"
}

test_prebuilt_hold_accepted() {
    # R72-05.3: a held (hold ok installed) package preseeded at the
    # candidate version with a successful manager rc is a valid install
    # (rc 0); the hold status itself must remain intact.
    setup_case_sandbox "pkg-hold-ok"
    local s="$CASE_SANDBOX"
    setup_prebuilt_fixture "$s" deb
    seed_deb_pkg "$s" "hold ok installed" "1.94.10-2" "amd64"
    seed_empty_manifest "$s"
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
    # R73-01: reinstalling a held pre-existing package grants no ownership.
    assert_no_package_record "$s" "R73-01 hold reinstall: no ownership record added"
    assert_contains "no package-ownership record was added" "$(run_log "$s")" "R73-01 hold reinstall: no-ownership warn logged"
}

# R73-01: row-2 ownership acquisition requires proof this project
# introduced the package (already owned, or I+P both absent-clean).
# A pre-existing package that is reinstalled/upgraded, or one the
# dependency transaction introduced, installs successfully (rc 0,
# PAM proceeds) but must never gain packages[] delete rights.

test_prebuilt_deb_same_version_reinstall_not_owned() {
    setup_case_sandbox "pkg-deb-same-version-reinstall"
    local s="$CASE_SANDBOX"
    setup_prebuilt_fixture "$s" deb
    seed_deb_pkg "$s" "install ok installed" "1.94.10-2" "amd64"
    seed_empty_manifest "$s"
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

    assert_eq "0" "$(cat "$s/fn.rc" 2> /dev/null || echo MISSING)" "R73-01 deb same-version reinstall: rc 0 (install itself succeeds)"
    assert_no_package_record "$s" "R73-01 deb same-version reinstall: no ownership record added"
    assert_contains "no package-ownership record was added" "$(run_log "$s")" "R73-01 deb same-version reinstall: no-ownership warn logged"
    assert_contains "uninstall will leave this package in place" "$(run_log "$s")" "R73-01 deb same-version reinstall: leave-in-place consequence logged"
}

test_prebuilt_deb_preexisting_upgrade_not_owned() {
    setup_case_sandbox "pkg-deb-preexisting-upgrade"
    local s="$CASE_SANDBOX"
    setup_prebuilt_fixture "$s" deb
    seed_deb_pkg "$s" "install ok installed" "1.94.10-1" "amd64"
    seed_empty_manifest "$s"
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

    assert_eq "0" "$(cat "$s/fn.rc" 2> /dev/null || echo MISSING)" "R73-01 deb pre-existing upgrade: rc 0"
    assert_eq "1.94.10-2" "$(cat "$s/pkg.version" 2> /dev/null || echo MISSING)" "R73-01 deb pre-existing upgrade: candidate version recorded installed"
    assert_no_package_record "$s" "R73-01 deb pre-existing upgrade: no ownership record added"
    assert_contains "no package-ownership record was added" "$(run_log "$s")" "R73-01 deb pre-existing upgrade: no-ownership warn logged"
}

test_prebuilt_rpm_upgrade_not_owned() {
    setup_case_sandbox "pkg-rpm-preexisting-upgrade"
    local s="$CASE_SANDBOX"
    setup_prebuilt_fixture "$s" rpm
    # A newer file in the working directory cannot override the project.
    printf 'fake rpm\n' > "$s/libfprint-crfpmoc-1.94.10-4.fc42.x86_64.rpm"
    # Keep the older -2 fixture in the first directory.
    mkdir -p "$s/fingerprint/packaging/output"
    printf 'fake rpm\n' > "$s/fingerprint/packaging/output/libfprint-crfpmoc-1.94.10-3.fc42.x86_64.rpm"
    seed_rpm_pkg "$s" "libfprint-crfpmoc-1.94.10-2.fc42.x86_64"
    seed_empty_manifest "$s"
    write_runner_header "$s"
    cat >> "$s/run.sh" << 'EOF'
DISTRO_FAMILY=fedora
export STUB_DNF_EFFECT=installed
export STUB_RPM_Q=libfprint-crfpmoc-1.94.10-3.fc42.x86_64
rc=0
try_install_prebuilt_package || rc=$?
printf '%s\n' "$rc" > "$SANDBOX/fn.rc"
EOF
    run_try_prebuilt "$s"

    assert_eq "0" "$(cat "$s/fn.rc" 2> /dev/null || echo MISSING)" "R73-01 rpm pre-existing upgrade: rc 0"
    assert_eq "libfprint-crfpmoc-1.94.10-3.fc42.x86_64" "$(cat "$s/rpm.q" 2> /dev/null || echo MISSING)" "R73-01 rpm pre-existing upgrade: candidate recorded installed"
    assert_contains "packaging/output/libfprint-crfpmoc-1.94.10-3.fc42.x86_64.rpm" "$(calls_log "$s" | grep "^dnf .*install")" "RPM upgrade selects -3 over local -2"
    assert_no_package_record "$s" "R73-01 rpm pre-existing upgrade: no ownership record added"
    assert_contains "no package-ownership record was added" "$(run_log "$s")" "R73-01 rpm pre-existing upgrade: no-ownership warn logged"
}

test_prebuilt_arch_upgrade_not_owned() {
    setup_case_sandbox "pkg-arch-preexisting-upgrade"
    local s="$CASE_SANDBOX"
    setup_prebuilt_fixture "$s" arch
    seed_arch_pkg "$s" "1.94.10-1"
    seed_empty_manifest "$s"
    write_runner_header "$s"
    cat >> "$s/run.sh" << 'EOF'
DISTRO_FAMILY=arch
export STUB_PACMAN_EFFECT=installed
export STUB_PACMAN_VERSION=1.94.10-2
export STUB_PACMAN_RC=0
rc=0
try_install_prebuilt_package || rc=$?
printf '%s\n' "$rc" > "$SANDBOX/fn.rc"
EOF
    run_try_prebuilt "$s"

    assert_eq "0" "$(cat "$s/fn.rc" 2> /dev/null || echo MISSING)" "R73-01 arch pre-existing upgrade: rc 0"
    assert_eq "libfprint-crfpmoc 1.94.10-2" "$(cat "$s/pacman.q" 2> /dev/null || echo MISSING)" "R73-01 arch pre-existing upgrade: candidate recorded installed"
    assert_no_package_record "$s" "R73-01 arch pre-existing upgrade: no ownership record added"
    assert_contains "no package-ownership record was added" "$(run_log "$s")" "R73-01 arch pre-existing upgrade: no-ownership warn logged"
}

test_prebuilt_dep_introduced_package_not_owned() {
    # deb subcase: I absent-clean, the dependency transaction itself
    # supplies the desired version (P present-healthy), dpkg rc0
    # leaves it unchanged => row 2 succeeds on applied evidence but
    # the candidate did not introduce the package.
    setup_case_sandbox "pkg-deb-dep-introduced"
    local s="$CASE_SANDBOX"
    setup_prebuilt_fixture "$s" deb
    seed_empty_manifest "$s"
    write_runner_header "$s"
    cat >> "$s/run.sh" << 'EOF'
DISTRO_FAMILY=debian
export STUB_DEP_EFFECT_DEB_VERSION=1.94.10-2
export STUB_DPKG_RC=0
export STUB_DPKG_EFFECT=unchanged
rc=0
try_install_prebuilt_package || rc=$?
printf '%s\n' "$rc" > "$SANDBOX/fn.rc"
EOF
    run_try_prebuilt "$s"

    assert_eq "0" "$(cat "$s/fn.rc" 2> /dev/null || echo MISSING)" "R73-01 dep-introduced deb: rc 0"
    assert_no_package_record "$s" "R73-01 dep-introduced deb: no ownership record added"
    assert_contains "already present before the candidate transaction" "$(run_log "$s")" "R73-01 dep-introduced deb: no-ownership warn logged"

    # rpm subcase: deps introduce -1 (P present), dnf upgrades to the
    # -2 candidate (F != P, applied) => row 2, still not eligible.
    setup_case_sandbox "pkg-rpm-dep-introduced"
    s="$CASE_SANDBOX"
    setup_prebuilt_fixture "$s" rpm
    seed_empty_manifest "$s"
    write_runner_header "$s"
    cat >> "$s/run.sh" << 'EOF'
DISTRO_FAMILY=fedora
export STUB_DEP_EFFECT_RPM_Q="libfprint-crfpmoc-1.94.10-1.fc42.x86_64"
export STUB_DNF_EFFECT=installed
rc=0
try_install_prebuilt_package || rc=$?
printf '%s\n' "$rc" > "$SANDBOX/fn.rc"
EOF
    run_try_prebuilt "$s"

    assert_eq "0" "$(cat "$s/fn.rc" 2> /dev/null || echo MISSING)" "R73-01 dep-introduced rpm: rc 0"
    assert_eq "libfprint-crfpmoc-1.94.10-2.fc42.x86_64" "$(cat "$s/rpm.q" 2> /dev/null || echo MISSING)" "R73-01 dep-introduced rpm: candidate recorded installed"
    assert_no_package_record "$s" "R73-01 dep-introduced rpm: no ownership record added"
    assert_contains "no package-ownership record was added" "$(run_log "$s")" "R73-01 dep-introduced rpm: no-ownership warn logged"
}

test_prebuilt_configfiles_only_not_owned() {
    # R73-06 split: a deb config-files remnant is NOT absent-clean, so
    # installing over it grants no ownership (conservative).
    setup_case_sandbox "pkg-deb-configfiles-not-owned"
    local s="$CASE_SANDBOX"
    setup_prebuilt_fixture "$s" deb
    seed_deb_pkg "$s" "deinstall ok config-files" "1.94.10-1" "amd64"
    seed_empty_manifest "$s"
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

    assert_eq "0" "$(cat "$s/fn.rc" 2> /dev/null || echo MISSING)" "R73-01 config-files-only install: rc 0"
    assert_eq "1.94.10-2" "$(cat "$s/pkg.version" 2> /dev/null || echo MISSING)" "R73-01 config-files-only install: candidate recorded installed"
    assert_no_package_record "$s" "R73-01 config-files-only install: no ownership record added"
    assert_contains "config-files-only" "$(run_log "$s")" "R73-01 config-files-only install: snapshot class in warn logged"
    assert_contains "no package-ownership record was added" "$(run_log "$s")" "R73-01 config-files-only install: no-ownership warn logged"
}

test_prebuilt_already_owned_preexisting_keeps_ownership() {
    # R73-01 continuity (inverted from the earlier refresh expectation):
    # a LEGACY owned entry (no recorded identity) + pre-existing older
    # package upgraded by the candidate proves NO continuity — the
    # empty-evidence record must NOT be refreshed into a delete right.
    # The record is revoked entirely BEFORE the candidate transaction
    # (stable no-record fixed point), the candidate stays installed,
    # and install still succeeds rc 0. The counting wrapper pins the
    # flag-gated single call: no second manifest_remove_package call
    # in the post-success Row C branch.
    setup_case_sandbox "pkg-deb-already-owned-upgrade"
    local s="$CASE_SANDBOX"
    setup_prebuilt_fixture "$s" deb
    seed_deb_pkg "$s" "install ok installed" "1.94.10-1" "amd64"
    seed_fingerprint_package_record "$s" "" ""
    write_runner_header "$s"
    cat >> "$s/run.sh" << 'EOF'
DISTRO_FAMILY=debian
export STUB_DPKG_RC=0
export STUB_DPKG_EFFECT=installed
export STUB_PKG_VERSION=1.94.10-2
eval "$(declare -f manifest_remove_package | sed '1s/^manifest_remove_package/manifest_remove_package_real/')"
manifest_remove_package() { printf 'remove_package\n' >> "$SANDBOX/remove-calls.log"; manifest_remove_package_real "$@"; }
rc=0
try_install_prebuilt_package || rc=$?
printf '%s\n' "$rc" > "$SANDBOX/fn.rc"
EOF
    run_try_prebuilt "$s"

    assert_eq "0" "$(cat "$s/fn.rc" 2> /dev/null || echo MISSING)" "R73-01 legacy-owned upgrade: rc 0 (install still succeeds)"
    assert_eq "1.94.10-2" "$(cat "$s/pkg.version" 2> /dev/null || echo MISSING)" "R73-01 legacy-owned upgrade: candidate recorded installed"
    assert_no_package_record "$s" "R73-01 legacy-owned upgrade: legacy record NOT refreshed (revoked outright)"
    assert_contains "ownership continuity for libfprint-crfpmoc could not be proven" "$(run_log "$s")" "R73-01 legacy-owned upgrade: continuity-unproven warn logged"
    assert_contains "stale package-ownership record was revoked before the candidate transaction" "$(run_log "$s")" "R73-01 legacy-owned upgrade: pre-transaction revocation logged"
    assert_eq "1" "$(grep -c . "$s/remove-calls.log" 2> /dev/null || echo MISSING)" "R73-01 legacy-owned upgrade: manifest_remove_package called exactly once (pre-transaction, flag-gated post-switch)"
    assert_not_contains "no package-ownership record was added" "$(run_log "$s")" "R73-01 legacy-owned upgrade: not the no-record warn"
}

test_prebuilt_full_identity_continuity_refreshes() {
    # R73-01 case B: old FULL identity (V1) == I == P, candidate V2 =>
    # the record is refreshed to the verified candidate identity
    # (still exactly one entry), rc 0.
    setup_case_sandbox "pkg-deb-continuity-refresh"
    local s="$CASE_SANDBOX"
    setup_prebuilt_fixture "$s" deb
    seed_deb_pkg "$s" "install ok installed" "1.94.10-1" "amd64"
    seed_fingerprint_package_record "$s" "1.94.10-1" "amd64"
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

    assert_eq "0" "$(cat "$s/fn.rc" 2> /dev/null || echo MISSING)" "R73-01 continuity refresh: rc 0"
    if manifest_package_record_ok "$s"; then
        ok
    else
        fail "R73-01 continuity refresh: ownership record kept"
    fi
    assert_eq "1" "$(python3 -c 'import json,sys; print(len(json.load(open(sys.argv[1])).get("packages", [])))' "$s/manifest/install-manifest.json")" \
        "R73-01 continuity refresh: still exactly one packages[] entry"
    assert_eq "1.94.10-2" "$(package_record_field "$s" evra 2> /dev/null || echo MISSING)" "R73-01 continuity refresh: identity refreshed to candidate evra"
    assert_eq "amd64" "$(package_record_field "$s" arch 2> /dev/null || echo MISSING)" "R73-01 continuity refresh: identity refreshed to candidate arch"
    assert_not_contains "could not be proven" "$(run_log "$s")" "R73-01 continuity refresh: no continuity-unproven warn"
}

test_prebuilt_identity_i_mismatch_removes_record() {
    # R73-01 case C (I mismatch): old record V1, but the live package
    # at I is already an external V9 — continuity is broken before the
    # candidate even runs. Installing the fixture candidate (-2) must
    # NOT wash the dead ownership back to valid: the record is
    # removed, install still rc 0.
    setup_case_sandbox "pkg-deb-i-mismatch"
    local s="$CASE_SANDBOX"
    setup_prebuilt_fixture "$s" deb
    seed_deb_pkg "$s" "install ok installed" "1.94.10-9" "amd64"
    seed_fingerprint_package_record "$s" "1.94.10-1" "amd64"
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

    assert_eq "0" "$(cat "$s/fn.rc" 2> /dev/null || echo MISSING)" "R73-01 I-mismatch: rc 0 (install still succeeds)"
    assert_eq "1.94.10-2" "$(cat "$s/pkg.version" 2> /dev/null || echo MISSING)" "R73-01 I-mismatch: candidate recorded installed"
    assert_no_package_record "$s" "R73-01 I-mismatch: stale record revoked pre-transaction (ownership NOT refreshed)"
    assert_contains "ownership continuity for libfprint-crfpmoc could not be proven" "$(run_log "$s")" "R73-01 I-mismatch: continuity-unproven warn logged"
    assert_contains "stale package-ownership record was revoked before the candidate transaction" "$(run_log "$s")" "R73-01 I-mismatch: pre-transaction revocation logged"
}

test_prebuilt_identity_p_mismatch_removes_record() {
    # R73-01 case C (P mismatch): old record V1 == I, but the runtime
    # dependency transaction bumps the live package to V9 between I
    # and P (STUB_DEP_EFFECT_DEB_VERSION deps seam), so P != old and
    # continuity is broken. The candidate install must not refresh
    # the record: it is removed, install still rc 0.
    setup_case_sandbox "pkg-deb-p-mismatch"
    local s="$CASE_SANDBOX"
    setup_prebuilt_fixture "$s" deb
    seed_deb_pkg "$s" "install ok installed" "1.94.10-1" "amd64"
    seed_fingerprint_package_record "$s" "1.94.10-1" "amd64"
    write_runner_header "$s"
    cat >> "$s/run.sh" << 'EOF'
DISTRO_FAMILY=debian
export STUB_DEP_EFFECT_DEB_VERSION=1.94.10-9
export STUB_DPKG_RC=0
export STUB_DPKG_EFFECT=installed
export STUB_PKG_VERSION=1.94.10-2
rc=0
try_install_prebuilt_package || rc=$?
printf '%s\n' "$rc" > "$SANDBOX/fn.rc"
EOF
    run_try_prebuilt "$s"

    assert_eq "0" "$(cat "$s/fn.rc" 2> /dev/null || echo MISSING)" "R73-01 P-mismatch: rc 0 (install still succeeds)"
    assert_eq "1.94.10-2" "$(cat "$s/pkg.version" 2> /dev/null || echo MISSING)" "R73-01 P-mismatch: candidate recorded installed"
    assert_no_package_record "$s" "R73-01 P-mismatch: stale record revoked pre-transaction (ownership NOT refreshed)"
    assert_contains "ownership continuity for libfprint-crfpmoc could not be proven" "$(run_log "$s")" "R73-01 P-mismatch: continuity-unproven warn logged"
    assert_contains "stale package-ownership record was revoked before the candidate transaction" "$(run_log "$s")" "R73-01 P-mismatch: pre-transaction revocation logged"
    assert_contains "pre-candidate present-healthy 1.94.10-9" "$(run_log "$s")" "R73-01 P-mismatch: P identity in warn is the deps-bumped version"
}

test_prebuilt_partial_identity_removes_record() {
    # R73-01 case C (partial old identity): evra recorded but arch
    # missing. The writer writes both-or-neither, so a partial record
    # is hand-corrupted/untrusted: even with I==P==evra, continuity is
    # unproven and the record is removed (not refreshed), rc 0.
    setup_case_sandbox "pkg-deb-partial-identity"
    local s="$CASE_SANDBOX"
    setup_prebuilt_fixture "$s" deb
    seed_deb_pkg "$s" "install ok installed" "1.94.10-1" "amd64"
    seed_fingerprint_package_record "$s" "1.94.10-1" ""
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

    assert_eq "0" "$(cat "$s/fn.rc" 2> /dev/null || echo MISSING)" "R73-01 partial identity: rc 0 (install still succeeds)"
    assert_eq "1.94.10-2" "$(cat "$s/pkg.version" 2> /dev/null || echo MISSING)" "R73-01 partial identity: candidate recorded installed"
    assert_no_package_record "$s" "R73-01 partial identity: partial record revoked pre-transaction (ownership NOT refreshed)"
    assert_contains "ownership continuity for libfprint-crfpmoc could not be proven" "$(run_log "$s")" "R73-01 partial identity: continuity-unproven warn logged"
    assert_contains "stale package-ownership record was revoked before the candidate transaction" "$(run_log "$s")" "R73-01 partial identity: pre-transaction revocation logged"
}

test_prebuilt_stale_record_absent_acquires() {
    # R73-01 case A with a stale record: old record V1 exists but the
    # package is absent-clean at both I and P, so the candidate
    # demonstrably introduces it: record ownership via the writer
    # (the single stale entry is refreshed to the candidate identity),
    # rc 0.
    setup_case_sandbox "pkg-deb-stale-record-absent"
    local s="$CASE_SANDBOX"
    setup_prebuilt_fixture "$s" deb
    seed_fingerprint_package_record "$s" "1.94.10-1" "amd64"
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

    assert_eq "0" "$(cat "$s/fn.rc" 2> /dev/null || echo MISSING)" "R73-01 stale-record absent: rc 0"
    if manifest_package_record_ok "$s"; then
        ok
    else
        fail "R73-01 stale-record absent: ownership record acquired"
    fi
    assert_eq "1" "$(python3 -c 'import json,sys; print(len(json.load(open(sys.argv[1])).get("packages", [])))' "$s/manifest/install-manifest.json")" \
        "R73-01 stale-record absent: still exactly one packages[] entry"
    assert_eq "1.94.10-2" "$(package_record_field "$s" evra 2> /dev/null || echo MISSING)" "R73-01 stale-record absent: record carries candidate evra"
    assert_eq "amd64" "$(package_record_field "$s" arch 2> /dev/null || echo MISSING)" "R73-01 stale-record absent: record carries candidate arch"
    assert_not_contains "could not be proven" "$(run_log "$s")" "R73-01 stale-record absent: no continuity-unproven warn"
}

test_prebuilt_rowc_revoke_failure_blocks_candidate_then_uninstall_refuses() {
    # R73-01 re-review 3 acceptance: old owned V1 record, live I=P=V2
    # (external replacement), the candidate would install successfully,
    # but the pre-transaction manifest_remove_package is stubbed to
    # FAIL. The candidate transaction must be refused (rc 3
    # revoke-failed — deps already ran, so rc 1 would falsely claim no
    # mutation): no dpkg -i call, live package still V2, the V1 record
    # intact. The uninstall leg in the SAME sandbox (the real
    # _fp_remove_owned_package identity gate) must then refuse with
    # rc 1 and ZERO removal calls: V2 != recorded V1.
    setup_case_sandbox "pkg-deb-rowc-revoke-fail"
    local s="$CASE_SANDBOX"
    setup_prebuilt_fixture "$s" deb
    seed_deb_pkg "$s" "install ok installed" "1.94.10-9" "amd64"
    seed_fingerprint_package_record "$s" "1.94.10-1" "amd64"
    write_runner_header "$s"
    cat >> "$s/run.sh" << 'EOF'
DISTRO_FAMILY=debian
export STUB_DPKG_RC=0
export STUB_DPKG_EFFECT=installed
export STUB_PKG_VERSION=1.94.10-2
manifest_remove_package() { printf 'remove_package\n' >> "$SANDBOX/remove-calls.log"; return 1; }
rc=0
try_install_prebuilt_package || rc=$?
printf '%s\n' "$rc" > "$SANDBOX/fn.rc"
urc=0
_fp_remove_owned_package || urc=$?
printf '%s\n' "$urc" > "$SANDBOX/uninstall.rc"
EOF
    run_try_prebuilt "$s"

    assert_eq "3" "$(cat "$s/fn.rc" 2> /dev/null || echo MISSING)" "R73-01 rowC revoke-fail: try rc 3 (revoke-failed, deps already ran)"
    assert_not_contains "dpkg -i" "$(calls_log "$s")" "R73-01 rowC revoke-fail: candidate transaction NEVER attempted (no dpkg -i)"
    assert_eq "1.94.10-9" "$(cat "$s/pkg.version" 2> /dev/null || echo MISSING)" "R73-01 rowC revoke-fail: live package still V2 (candidate state unchanged)"
    assert_eq "1.94.10-1" "$(package_record_field "$s" evra 2> /dev/null || echo MISSING)" "R73-01 rowC revoke-fail: V1 ownership record intact (revoke failed)"
    assert_eq "amd64" "$(package_record_field "$s" arch 2> /dev/null || echo MISSING)" "R73-01 rowC revoke-fail: V1 record arch intact"
    assert_eq "1" "$(grep -c . "$s/remove-calls.log" 2> /dev/null || echo MISSING)" "R73-01 rowC revoke-fail: exactly one (pre-transaction) revoke attempt"
    assert_contains "revoke-failed" "$(run_log "$s")" "R73-01 rowC revoke-fail: revoke-failed cause logged"
    assert_contains "ownership continuity for libfprint-crfpmoc could not be proven" "$(run_log "$s")" "R73-01 rowC revoke-fail: continuity-unproven logged"
    assert_contains "Fix the manifest write access/corruption and retry" "$(run_log "$s")" "R73-01 rowC revoke-fail: manifest-fix guidance logged"
    assert_eq "1" "$(cat "$s/uninstall.rc" 2> /dev/null || echo MISSING)" "R73-01 rowC revoke-fail: uninstall leg rc 1 (V2 != recorded V1)"
    assert_not_contains "remove libfprint-crfpmoc" "$(calls_log "$s")" "R73-01 rowC revoke-fail: uninstall made ZERO removal calls (no apt-get remove)"
    assert_not_contains "apt-get -s remove" "$(calls_log "$s")" "R73-01 rowC revoke-fail: uninstall made ZERO removal calls (no apt-get -s remove simulate)"
    assert_contains "externally replaced" "$(run_log "$s")" "R73-01 rowC revoke-fail: uninstall identity-mismatch refusal logged"
    assert_eq "1.94.10-9" "$(cat "$s/pkg.version" 2> /dev/null || echo MISSING)" "R73-01 rowC revoke-fail: package still V2 after uninstall leg"
}

test_prebuilt_rowc_revoked_before_failed_candidate() {
    # R73-01 re-review 3 timing pin: Row C (record V1, live I=P=V2=1.94.10-9)
    # with the REAL manifest writer and a FAILING candidate
    # (STUB_DPKG_RC=1, unchanged effects) => try rc 3, but the record is
    # already ABSENT (revoked pre-transaction; the old post-success-only
    # removal would have left it in place on this failure path) while
    # the live package is untouched at V2.
    setup_case_sandbox "pkg-deb-rowc-revoke-failed-candidate"
    local s="$CASE_SANDBOX"
    setup_prebuilt_fixture "$s" deb
    seed_deb_pkg "$s" "install ok installed" "1.94.10-9" "amd64"
    seed_fingerprint_package_record "$s" "1.94.10-1" "amd64"
    write_runner_header "$s"
    cat >> "$s/run.sh" << 'EOF'
DISTRO_FAMILY=debian
export STUB_DPKG_RC=1
export STUB_DPKG_EFFECT=unchanged
export STUB_APT_EFFECT=unchanged
export STUB_APT_RC=0
export STUB_PKG_VERSION=1.94.10-2
rc=0
try_install_prebuilt_package || rc=$?
printf '%s\n' "$rc" > "$SANDBOX/fn.rc"
EOF
    run_try_prebuilt "$s"

    assert_eq "3" "$(cat "$s/fn.rc" 2> /dev/null || echo MISSING)" "R73-01 rowC timing: failed candidate rc 3"
    assert_contains "dpkg -i" "$(calls_log "$s")" "R73-01 rowC timing: candidate transaction attempted AFTER revocation"
    assert_no_package_record "$s" "R73-01 rowC timing: record ABSENT despite candidate failure (revoked pre-transaction)"
    assert_eq "1.94.10-9" "$(cat "$s/pkg.version" 2> /dev/null || echo MISSING)" "R73-01 rowC timing: live package still V2"
    assert_contains "stale package-ownership record was revoked before the candidate transaction" "$(run_log "$s")" "R73-01 rowC timing: pre-transaction revocation logged"
}

test_prebuilt_corrupt_manifest_no_prerevoke_warn_only() {
    # R73-01 re-review 3 corrupt pin: a corrupt (unparseable) manifest
    # makes both ownership probes rc 2. There is NO pre-transaction
    # revoke attempt and no refusal: the candidate installs rc 0, the
    # post-success handling stays warn-only (record nothing, delete
    # nothing), and the manifest bytes are byte-identical afterwards.
    # (Uninstall fail-closes while the manifest is corrupt; a
    # full-body corrupt manifest already failed earlier at seed
    # recording.)
    setup_case_sandbox "pkg-deb-rowc-corrupt"
    local s="$CASE_SANDBOX"
    setup_prebuilt_fixture "$s" deb
    seed_deb_pkg "$s" "install ok installed" "1.94.10-1" "amd64"
    printf 'this is not json\n' > "$s/manifest/install-manifest.json"
    snapshot_manifest "$s"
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

    assert_eq "0" "$(cat "$s/fn.rc" 2> /dev/null || echo MISSING)" "R73-01 corrupt: rc 0 (candidate success, warn-only)"
    assert_eq "1.94.10-2" "$(cat "$s/pkg.version" 2> /dev/null || echo MISSING)" "R73-01 corrupt: candidate recorded installed"
    assert_manifest_unchanged "$s"
    assert_contains "no ownership record was added or removed" "$(run_log "$s")" "R73-01 corrupt: warn-only no-add/no-remove logged"
    assert_not_contains "revoked before the candidate transaction" "$(run_log "$s")" "R73-01 corrupt: NO pre-transaction revocation attempted"
    assert_not_contains "could not be proven" "$(run_log "$s")" "R73-01 corrupt: not the row-C continuity warn"
}

test_prebuilt_rowc_dryrun_leaves_record_untouched() {
    # R73-01 re-review 3 dry pin: a Row C setup (record V1, live
    # I=V2; P is never taken in DRY_RUN) under DRY_RUN=1 must stay a
    # pure preview: rc 0, no dpkg call, and the V1 record (and the
    # whole manifest) byte-untouched — the pre-transaction revocation
    # lives only in the non-dry branch.
    setup_case_sandbox "pkg-deb-rowc-dryrun"
    local s="$CASE_SANDBOX"
    setup_prebuilt_fixture "$s" deb
    seed_deb_pkg "$s" "install ok installed" "1.94.10-9" "amd64"
    seed_fingerprint_package_record "$s" "1.94.10-1" "amd64"
    snapshot_manifest "$s"
    write_runner_header "$s"
    cat >> "$s/run.sh" << 'EOF'
DISTRO_FAMILY=debian
export DRY_RUN=1
export STUB_DPKG_RC=0
export STUB_DPKG_EFFECT=installed
export STUB_PKG_VERSION=1.94.10-2
rc=0
try_install_prebuilt_package || rc=$?
printf '%s\n' "$rc" > "$SANDBOX/fn.rc"
EOF
    run_try_prebuilt "$s"

    assert_eq "0" "$(cat "$s/fn.rc" 2> /dev/null || echo MISSING)" "R73-01 rowC dry: rc 0 (preview semantics)"
    assert_contains "Would install prebuilt package" "$(run_log "$s")" "R73-01 rowC dry: would-install preview logged"
    assert_not_contains "dpkg -i" "$(calls_log "$s")" "R73-01 rowC dry: manager NEVER called"
    assert_eq "1.94.10-1" "$(package_record_field "$s" evra 2> /dev/null || echo MISSING)" "R73-01 rowC dry: V1 record untouched"
    assert_eq "1.94.10-9" "$(cat "$s/pkg.version" 2> /dev/null || echo MISSING)" "R73-01 rowC dry: live package still V2"
    assert_manifest_unchanged "$s"
    assert_not_contains "revoked before the candidate transaction" "$(run_log "$s")" "R73-01 rowC dry: NO revocation in dry run"
}

test_prebuilt_continuity_add_failure_then_uninstall_refuses() {
    # R73-01 re-review 3 judgment pin (row B timing unchanged): proven
    # continuity (record V1 == I == P) with the candidate installing V2
    # and manifest_add_package stubbed to fail => rc 0 warn-only, the
    # OLD V1 record kept. The uninstall leg in the same sandbox then
    # refuses (rc 1, zero removal calls): live V2 != kept record V1.
    # The kept record mints no new delete right on add failure — it
    # removes only on an exact live==old match (continuity proven).
    setup_case_sandbox "pkg-deb-continuity-addfail"
    local s="$CASE_SANDBOX"
    setup_prebuilt_fixture "$s" deb
    seed_deb_pkg "$s" "install ok installed" "1.94.10-1" "amd64"
    seed_fingerprint_package_record "$s" "1.94.10-1" "amd64"
    write_runner_header "$s"
    cat >> "$s/run.sh" << 'EOF'
DISTRO_FAMILY=debian
export STUB_DPKG_RC=0
export STUB_DPKG_EFFECT=installed
export STUB_PKG_VERSION=1.94.10-2
manifest_add_package() { return 1; }
rc=0
try_install_prebuilt_package || rc=$?
printf '%s\n' "$rc" > "$SANDBOX/fn.rc"
urc=0
_fp_remove_owned_package || urc=$?
printf '%s\n' "$urc" > "$SANDBOX/uninstall.rc"
EOF
    run_try_prebuilt "$s"

    assert_eq "0" "$(cat "$s/fn.rc" 2> /dev/null || echo MISSING)" "R73-01 continuity add-fail: rc 0 (record failure is warn-only)"
    assert_eq "1.94.10-2" "$(cat "$s/pkg.version" 2> /dev/null || echo MISSING)" "R73-01 continuity add-fail: candidate recorded installed"
    assert_eq "1.94.10-1" "$(package_record_field "$s" evra 2> /dev/null || echo MISSING)" "R73-01 continuity add-fail: old V1 record kept"
    assert_contains "recording its package ownership in the manifest failed" "$(run_log "$s")" "R73-01 continuity add-fail: warn-only failure logged"
    assert_not_contains "could not be proven" "$(run_log "$s")" "R73-01 continuity add-fail: no continuity-unproven warn"
    assert_eq "1" "$(cat "$s/uninstall.rc" 2> /dev/null || echo MISSING)" "R73-01 continuity add-fail: uninstall leg rc 1 (live V2 != kept record V1)"
    assert_not_contains "remove libfprint-crfpmoc" "$(calls_log "$s")" "R73-01 continuity add-fail: uninstall made ZERO removal calls (no apt-get remove)"
    assert_not_contains "apt-get -s remove" "$(calls_log "$s")" "R73-01 continuity add-fail: uninstall made ZERO removal calls (no apt-get -s remove simulate)"
}

test_auto_dep_failure_preserved_rc3() {
    # R2-P2/R72-06: runtime dependency failure with a preseeded healthy
    # package => rc 3 UNCONDITIONALLY (post-dep requery is guidance
    # only): no candidate attempt, no fallback/PAM, no removal, and the
    # rc-3 guidance must NOT claim the package was preserved unchanged —
    # the dependency transaction may have mutated other packages.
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
    assert_not_contains "remove libfprint-crfpmoc" "$(calls_log "$s")" "dep fail preserved: NO removal attempted"
    assert_eq "1.94.10-1" "$(cat "$s/pkg.version" 2> /dev/null || echo MISSING)" "dep fail preserved: seed version intact"
    assert_not_contains "source" "$(cat "$s/body.log")" "dep fail preserved: source build NEVER invoked"
    assert_not_contains "pam" "$(cat "$s/body.log")" "dep fail preserved: PAM configuration NEVER invoked"
    assert_contains "runtime dependency installation failed" "$(run_log "$s")" "dep fail preserved: dep-failure refusal logged"
    assert_contains "refusing candidate install, source fallback and PAM" "$(run_log "$s")" "dep fail preserved: no-fallback refusal logged"
    assert_contains "dependency transaction may have partially mutated other packages; health unproven" "$(run_log "$s")" "dep fail preserved: health-unproven guidance logged"
    assert_not_contains "preserved unchanged" "$(run_log "$s")" "dep fail preserved: NO preserved-unchanged claim even though post==snapshot"
    assert_not_contains "absence verified" "$(run_log "$s")" "dep fail preserved: no verified-absence claim"
}

test_prebuilt_real_distro_apt_update_failure_rc3() {
    # R72-06: real lib/distro.sh helper (runner WITHOUT the install_packages
    # override): apt-get update rc 1 must stop the helper before install,
    # and ANY install_packages failure is now rc 3 (R2-P2 conservative
    # dep-failure; no-mutation cannot be proven from one package name);
    # dpkg -i is never called.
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
    assert_eq "3" "$(cat "$s/fn.rc" 2> /dev/null || echo MISSING)" "real distro apt update fail: try rc 3 (dep-failed, conservative)"
    assert_contains "runtime dependency installation failed" "$(run_log "$s")" "real distro apt update fail: dep-failure refusal logged"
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
    assert_contains "apt-get -o APT::Get::Assume-Yes=false -o APT::Get::Assume-No=false remove libfprint-crfpmoc" "$(calls_log "$s")" "prebuilt-only rc2: cleanup removal attempted"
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
    assert_not_contains "remove libfprint-crfpmoc" "$(calls_log "$s")" "cleanup direct preserved: NO removal attempted"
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
    assert_not_contains "remove libfprint-crfpmoc" "$(calls_log "$s")" "cleanup direct absent-skip: NO removal attempted"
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

run_strict_query_case() {
    # $1 = case name suffix, $2 = pkg_type, $3 = env snippet for run.sh,
    # $4 = expected query rc, $5 = expected query class, $6 = assert label.
    # Fresh sandbox per subcase; asserts the query ran under `|| rc=$?`
    # (snippet rc 0), then the captured rc and class.
    setup_case_sandbox "pkg-strict-query-$1"
    local s="$CASE_SANDBOX"
    write_runner_header "$s"
    printf 'STRICT_PKG_TYPE=%s\n' "$2" >> "$s/run.sh"
    printf '%s\n' "$3" >> "$s/run.sh"
    cat >> "$s/run.sh" << 'EOF'
rc=0
query_prebuilt_package_state "$STRICT_PKG_TYPE" || rc=$?
printf '%s\n' "$rc" > "$SANDBOX/fn.rc"
printf '%s\n' "$PREBUILT_QUERY_CLASS" > "$SANDBOX/fn.class"
EOF
    run_snippet "$s"

    assert_eq "0" "$(cat "$s/run.rc")" "$6: snippet rc 0 (query rc captured)"
    assert_eq "$4" "$(cat "$s/fn.rc" 2> /dev/null || echo MISSING)" "$6: query rc $4"
    assert_eq "$5" "$(cat "$s/fn.class" 2> /dev/null || echo MISSING)" "$6: query class $5"
}

test_query_absence_strict_streams() {
    # R72-04: proven absence is a strict stream/shape allowlist per family
    # (deb: rc 1 + empty stdout + exact stderr line; rpm: rc 1 + exact
    # line on exactly one stream; arch: rc 1 + empty stdout + exact
    # stderr line). Any extra stream content, extra line, DB-error
    # lookalike or rc != 1 is unknown (rc 2), never absent-clean. The rpm
    # stderr-only exact form stays absent-clean as legacy tolerance.
    local env_snippet=""

    # Defaults: stub absence (rpm now defaults to the real stdout form).
    run_strict_query_case "deb-default" deb "$env_snippet" 1 "absent-clean" "strict absence deb default"
    run_strict_query_case "rpm-default" rpm "$env_snippet" 1 "absent-clean" "strict absence rpm default (stdout)"
    run_strict_query_case "arch-default" arch "$env_snippet" 1 "absent-clean" "strict absence arch default"

    # rpm variants.
    env_snippet='export STUB_RPM_Q_RC=1
export STUB_RPM_Q_OUT="package libfprint-crfpmoc is not installed"
export STUB_RPM_Q_ERR="error: rpmdb open failed (stub)"'
    run_strict_query_case "rpm-stdout-db-err" rpm "$env_snippet" 2 "unknown" "strict absence rpm exact stdout + DB stderr"
    env_snippet='export STUB_RPM_Q_RC=2
export STUB_RPM_Q_OUT="package libfprint-crfpmoc is not installed"'
    run_strict_query_case "rpm-rc2-exact" rpm "$env_snippet" 2 "unknown" "strict absence rpm rc2 + exact stdout"
    env_snippet='export STUB_RPM_Q_RC=1
export STUB_RPM_Q_ERR="package libfprint-crfpmoc is not installed"'
    run_strict_query_case "rpm-stderr-exact" rpm "$env_snippet" 1 "absent-clean" "strict absence rpm exact stderr only (legacy)"
    env_snippet='export STUB_RPM_Q_RC=1
export STUB_RPM_Q_OUT="$(printf "package libfprint-crfpmoc is not installed\nextra line")"'
    run_strict_query_case "rpm-exact-extra-line" rpm "$env_snippet" 2 "unknown" "strict absence rpm exact + extra stdout line"

    # deb variants.
    env_snippet='export STUB_DPKG_QUERY_RC=1
export STUB_DPKG_QUERY_ERR="$(printf "dpkg-query: no packages found matching libfprint-crfpmoc\ndpkg-query: error: unable to open the dpkg database (stub)")"'
    run_strict_query_case "deb-exact-extra-err" deb "$env_snippet" 2 "unknown" "strict absence deb exact + extra stderr line"
    env_snippet='export STUB_DPKG_QUERY_RC=2
export STUB_DPKG_QUERY_ERR="dpkg-query: no packages found matching libfprint-crfpmoc"'
    run_strict_query_case "deb-rc2-exact" deb "$env_snippet" 2 "unknown" "strict absence deb rc2 + exact stderr"
    env_snippet='export STUB_DPKG_QUERY_RC=1
export STUB_DPKG_QUERY_OUT="junk"
export STUB_DPKG_QUERY_ERR="dpkg-query: no packages found matching libfprint-crfpmoc"'
    run_strict_query_case "deb-exact-stdout-junk" deb "$env_snippet" 2 "unknown" "strict absence deb exact stderr + stdout junk"

    # arch variants (exact value carries single quotes; heredoc-built).
    env_snippet="$(
        cat << 'EOF'
export STUB_PACMAN_Q_RC=1
export STUB_PACMAN_Q_OUT="junk"
export STUB_PACMAN_Q_ERR="error: package 'libfprint-crfpmoc' was not found"
EOF
    )"
    run_strict_query_case "arch-exact-stdout-junk" arch "$env_snippet" 2 "unknown" "strict absence arch exact stderr + stdout junk"
    env_snippet="$(
        cat << 'EOF'
export STUB_PACMAN_Q_RC=2
export STUB_PACMAN_Q_ERR="error: package 'libfprint-crfpmoc' was not found"
EOF
    )"
    run_strict_query_case "arch-rc2-exact" arch "$env_snippet" 2 "unknown" "strict absence arch rc2 + exact stderr"
    env_snippet="$(
        cat << 'EOF'
export STUB_PACMAN_Q_RC=1
export STUB_PACMAN_Q_ERR="$(printf "error: package 'libfprint-crfpmoc' was not found\nextra line")"
EOF
    )"
    run_strict_query_case "arch-exact-extra-err" arch "$env_snippet" 2 "unknown" "strict absence arch exact + extra stderr line"
}

test_query_absence_marker_out_post_absent_clean() {
    # R72-04/F2: the rpm marker branch's STUB_RPM_Q_OUT_POST emission is
    # exercised behaviorally, not just inspected. Pre-create the query-
    # error marker ($STUB_SANDBOX/query-error.marker, checked by the rpm
    # stub's -q marker branch) and set RC_POST=1 with OUT_POST=exact
    # absence line. ERR_POST cannot be "" (the stub's ${VAR:-default}
    # substitutes the DB-error default for unset/empty), so it is a lone
    # newline: non-empty for the stub guard, and the installer's $()
    # stderr capture strips trailing newlines, leaving captured stderr
    # empty. rc1 + exact stdout + empty captured stderr is absent-clean
    # ONLY if the marker branch emits OUT_POST (without it both streams
    # are empty and the strict rule yields rc2 unknown), so the class
    # assert discriminates the _POST line itself.
    setup_case_sandbox "pkg-strict-query-marker-out-post"
    local s="$CASE_SANDBOX"
    write_runner_header "$s"
    : > "$s/query-error.marker"
    cat >> "$s/run.sh" << 'EOF'
DISTRO_FAMILY=fedora
export STUB_RPM_Q_RC_POST=1
export STUB_RPM_Q_ERR_POST=$'\n'
export STUB_RPM_Q_OUT_POST="package libfprint-crfpmoc is not installed"
rc=0
query_prebuilt_package_state rpm || rc=$?
printf '%s\n' "$rc" > "$SANDBOX/fn.rc"
printf '%s\n' "$PREBUILT_QUERY_CLASS" > "$SANDBOX/fn.class"
EOF
    run_snippet "$s"

    assert_eq "0" "$(cat "$s/run.rc")" "marker OUT_POST: snippet rc 0 (query rc captured)"
    assert_eq "1" "$(cat "$s/fn.rc" 2> /dev/null || echo MISSING)" "marker OUT_POST: query rc 1 (RC_POST=1 via marker branch)"
    assert_eq "absent-clean" "$(cat "$s/fn.class" 2> /dev/null || echo MISSING)" "marker OUT_POST: absent-clean proves _POST stdout emission executed"
}

test_prebuilt_rpm_absence_lookalike_db_error_rc3() {
    # R72-04 end to end: an absence-looking line alongside a DB error at
    # snapshot time is unknown, so try fails closed rc 3 before runtime
    # deps or any manager install — rpm subcase, then the deb twin.
    setup_case_sandbox "pkg-rpm-lookalike-db-error"
    local s="$CASE_SANDBOX"
    setup_prebuilt_fixture "$s" rpm
    write_runner_header "$s"
    cat >> "$s/run.sh" << 'EOF'
DISTRO_FAMILY=fedora
export STUB_RPM_Q_RC=1
export STUB_RPM_Q_OUT="package libfprint-crfpmoc is not installed"
export STUB_RPM_Q_ERR="error: rpmdb open failed (stub)"
rc=0
try_install_prebuilt_package || rc=$?
printf '%s\n' "$rc" > "$SANDBOX/fn.rc"
EOF
    run_try_prebuilt "$s"

    assert_eq "0" "$(cat "$s/run.rc")" "rpm lookalike DB error: snippet rc 0 (rc captured)"
    assert_eq "3" "$(cat "$s/fn.rc" 2> /dev/null || echo MISSING)" "rpm lookalike DB error: try rc 3 (unknown snapshot)"
    assert_contains "rpm -q" "$(calls_log "$s")" "rpm lookalike DB error: snapshot query ran"
    assert_not_contains "install_packages" "$(calls_log "$s")" "rpm lookalike DB error: runtime deps NEVER attempted"
    assert_not_contains "dnf " "$(calls_log "$s")" "rpm lookalike DB error: dnf NEVER invoked"

    setup_case_sandbox "pkg-deb-lookalike-db-error"
    s="$CASE_SANDBOX"
    setup_prebuilt_fixture "$s" deb
    write_runner_header "$s"
    cat >> "$s/run.sh" << 'EOF'
DISTRO_FAMILY=debian
export STUB_DPKG_QUERY_RC=1
export STUB_DPKG_QUERY_ERR=$'dpkg-query: no packages found matching libfprint-crfpmoc\ndpkg-query: error: unable to open the dpkg database (stub)'
rc=0
try_install_prebuilt_package || rc=$?
printf '%s\n' "$rc" > "$SANDBOX/fn.rc"
EOF
    run_try_prebuilt "$s"

    assert_eq "0" "$(cat "$s/run.rc")" "deb lookalike DB error: snippet rc 0 (rc captured)"
    assert_eq "3" "$(cat "$s/fn.rc" 2> /dev/null || echo MISSING)" "deb lookalike DB error: try rc 3 (unknown snapshot)"
    assert_contains "dpkg-query" "$(calls_log "$s")" "deb lookalike DB error: snapshot query ran"
    assert_not_contains "install_packages" "$(calls_log "$s")" "deb lookalike DB error: runtime deps NEVER attempted"
    assert_not_contains "dpkg -i" "$(calls_log "$s")" "deb lookalike DB error: dpkg -i NEVER invoked"
}

test_auto_cleanup_remove_fails_but_absent_manual_guidance() {
    # R72-04 tail: absent before, candidate leaves half-configured
    # (rc 2), the cleanup removal actually removes the package but its
    # command exits rc 1 => cleanup rc 4 (not rc 0): manual-inspection
    # guidance with the rc value, no verified-removal claim even though
    # the package is in fact absent, no source fallback, no PAM.
    setup_case_sandbox "pkg-auto-cleanup-rc4-remove-fails-absent"
    local s="$CASE_SANDBOX"
    setup_prebuilt_fixture "$s" deb
    write_runner_header "$s"
    cat >> "$s/run.sh" << 'EOF'
DISTRO_FAMILY=debian
export STUB_DPKG_RC=0
export STUB_DPKG_EFFECT=half
export STUB_APT_REMOVE_EFFECT=removed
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

    assert_eq "1" "$(cat "$s/fn.rc" 2> /dev/null || echo MISSING)" "cleanup rc4 remove fails but absent: body rc 1 (fail, no fallback)"
    assert_contains "apt-get -o APT::Get::Assume-Yes=false -o APT::Get::Assume-No=false remove libfprint-crfpmoc" "$(calls_log "$s")" "cleanup rc4 remove fails but absent: removal attempted"
    assert_absent "$s/pkg.status" "cleanup rc4 remove fails but absent: package actually absent"
    assert_contains "removal command failed (rc=1)" "$(run_log "$s")" "cleanup rc4 remove fails but absent: remove rc value logged"
    assert_contains "absent-clean by query" "$(run_log "$s")" "cleanup rc4 remove fails but absent: absent-by-query rc4 guidance logged"
    assert_contains "inspect/repair manually" "$(run_log "$s")" "cleanup rc4 remove fails but absent: manual-inspection guidance logged"
    assert_contains "before any --source re-run" "$(run_log "$s")" "cleanup rc4 remove fails but absent: not-safe-to-retry guidance logged"
    assert_not_contains "has been removed and its absence verified" "$(run_log "$s")" "cleanup rc4 remove fails but absent: no rc0 removed-and-verified claim"
    assert_not_contains "Cleanup removed the partially installed" "$(run_log "$s")" "cleanup rc4 remove fails but absent: cleanup did not claim verified removal"
    assert_not_contains "absence verified" "$(run_log "$s")" "cleanup rc4 remove fails but absent: no verified-absence claim anywhere"
    assert_not_contains "source" "$(cat "$s/body.log")" "cleanup rc4 remove fails but absent: source build NEVER invoked"
    assert_not_contains "pam" "$(cat "$s/body.log")" "cleanup rc4 remove fails but absent: PAM configuration NEVER invoked"
    assert_not_contains "Prebuilt package installed successfully" "$(run_log "$s")" "cleanup rc4 remove fails but absent: no prebuilt success log"
}

test_prebuilt_rpm_tsv_seed_not_applied_rc3() {
    # Stub fidelity + provenance: a TSV EVRA rpm.q seed passes through
    # --queryformat unchanged and verifies exactly (manager ok,
    # unchanged desired). dnf rc 0 with no state change on the
    # preseeded desired package is an already-installed skip, not
    # proof the candidate bytes were applied, so try rc 3 (not
    # claiming success) — reaching that branch still proves the TSV
    # post state verified at the desired identity.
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

    assert_eq "3" "$(cat "$s/fn.rc" 2> /dev/null || echo MISSING)" "rpm TSV seed: rc 3 (dnf noop on preseeded desired, candidate not confirmed)"
    assert_contains "rpm -q" "$(calls_log "$s")" "rpm TSV seed: rpm -q --queryformat postcondition ran"
    assert_contains "candidate not confirmed installed" "$(run_log "$s")" "rpm TSV seed: candidate-not-confirmed logged"
    assert_contains "not claiming success" "$(run_log "$s")" "rpm TSV seed: not-claiming-success logged"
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
    assert_not_contains "remove libfprint-crfpmoc" "$(calls_log "$s")" "rc3 changed: NO cleanup removal attempted"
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
    assert_not_contains "remove libfprint-crfpmoc" "$(calls_log "$s")" "post-manager qerr: NO removal attempted"
    assert_eq "install ok installed" "$(cat "$s/pkg.status" 2> /dev/null || echo MISSING)" "post-manager qerr: package status intact"
    assert_not_contains "source" "$(cat "$s/body.log")" "post-manager qerr: source build NEVER invoked"
    assert_not_contains "pam" "$(cat "$s/body.log")" "post-manager qerr: PAM configuration NEVER invoked"
    assert_not_contains "Prebuilt package installed successfully" "$(run_log "$s")" "post-manager qerr: no prebuilt success log"
}

# ---------------------------------------------------------------------------
# Phase 3 (#60 candidate metadata R72-05.2/.4 + NEW-4, dry-run honesty
# NEW-6/R2-03b, PAM capture R2-01, download trap FRESH-04, FP_FORCE_SOURCE
# FRESH-06, guard pass-code, TOCTOU size)
# ---------------------------------------------------------------------------

test_prebuilt_metadata_name_mismatch_per_family() {
    # Wrong internal Name for a well-named local candidate: rejected
    # pre-deps, pre-manager; absent-clean snapshot => try rc 1.
    setup_case_sandbox "pkg-meta-name-deb"
    local s="$CASE_SANDBOX"
    setup_prebuilt_fixture "$s" deb
    write_runner_header "$s"
    cat >> "$s/run.sh" << 'EOF'
DISTRO_FAMILY=debian
export STUB_META_NAME=evil-libfprint
rc=0
try_install_prebuilt_package || rc=$?
printf '%s\n' "$rc" > "$SANDBOX/fn.rc"
EOF
    run_try_prebuilt "$s"
    assert_eq "1" "$(cat "$s/fn.rc" 2> /dev/null || echo MISSING)" "meta name deb: rc 1 (absent-clean disposition)"
    assert_contains "metadata Name 'evil-libfprint'" "$(run_log "$s")" "meta name deb: rejection reason logged"
    assert_not_contains "install_packages" "$(calls_log "$s")" "meta name deb: deps NEVER installed"
    assert_not_contains "dpkg -i" "$(calls_log "$s")" "meta name deb: manager NEVER called"

    setup_case_sandbox "pkg-meta-name-rpm"
    s="$CASE_SANDBOX"
    setup_prebuilt_fixture "$s" rpm
    write_runner_header "$s"
    cat >> "$s/run.sh" << 'EOF'
DISTRO_FAMILY=fedora
export STUB_META_NAME=evil-libfprint
rc=0
try_install_prebuilt_package || rc=$?
printf '%s\n' "$rc" > "$SANDBOX/fn.rc"
EOF
    run_try_prebuilt "$s"
    assert_eq "1" "$(cat "$s/fn.rc" 2> /dev/null || echo MISSING)" "meta name rpm: rc 1 (absent-clean disposition)"
    assert_contains "metadata Name 'evil-libfprint'" "$(run_log "$s")" "meta name rpm: rejection reason logged"
    assert_not_contains "install_packages" "$(calls_log "$s")" "meta name rpm: deps NEVER installed"
    assert_not_contains "dnf install" "$(calls_log "$s")" "meta name rpm: manager NEVER called"

    setup_case_sandbox "pkg-meta-name-arch"
    s="$CASE_SANDBOX"
    setup_prebuilt_fixture "$s" arch
    write_runner_header "$s"
    cat >> "$s/run.sh" << 'EOF'
DISTRO_FAMILY=arch
export STUB_META_NAME=evil-libfprint
rc=0
try_install_prebuilt_package || rc=$?
printf '%s\n' "$rc" > "$SANDBOX/fn.rc"
EOF
    run_try_prebuilt "$s"
    assert_eq "1" "$(cat "$s/fn.rc" 2> /dev/null || echo MISSING)" "meta name arch: rc 1 (absent-clean disposition)"
    assert_contains "metadata Name 'evil-libfprint'" "$(run_log "$s")" "meta name arch: rejection reason logged"
    assert_not_contains "install_packages" "$(calls_log "$s")" "meta name arch: deps NEVER installed"
    assert_not_contains "pacman -U" "$(calls_log "$s")" "meta name arch: manager NEVER called"
}

test_prebuilt_metadata_version_and_arch_mismatch() {
    # Metadata Version disagreeing with the basename core is invalid.
    setup_case_sandbox "pkg-meta-version-deb"
    local s="$CASE_SANDBOX"
    setup_prebuilt_fixture "$s" deb
    write_runner_header "$s"
    cat >> "$s/run.sh" << 'EOF'
DISTRO_FAMILY=debian
export STUB_META_VERSION=9.9.9-9
rc=0
try_install_prebuilt_package || rc=$?
printf '%s\n' "$rc" > "$SANDBOX/fn.rc"
EOF
    run_try_prebuilt "$s"
    assert_eq "1" "$(cat "$s/fn.rc" 2> /dev/null || echo MISSING)" "meta version deb: rc 1 (basename disagreement rejected)"
    assert_contains "disagrees with filename version" "$(run_log "$s")" "meta version deb: disagreement logged"
    assert_not_contains "install_packages" "$(calls_log "$s")" "meta version deb: deps NEVER installed"
    assert_not_contains "dpkg -i" "$(calls_log "$s")" "meta version deb: manager NEVER called"

    # Metadata Architecture mismatch (deb amd64 required).
    setup_case_sandbox "pkg-meta-arch-deb"
    s="$CASE_SANDBOX"
    setup_prebuilt_fixture "$s" deb
    write_runner_header "$s"
    cat >> "$s/run.sh" << 'EOF'
DISTRO_FAMILY=debian
export STUB_META_ARCH=arm64
rc=0
try_install_prebuilt_package || rc=$?
printf '%s\n' "$rc" > "$SANDBOX/fn.rc"
EOF
    run_try_prebuilt "$s"
    assert_eq "1" "$(cat "$s/fn.rc" 2> /dev/null || echo MISSING)" "meta arch deb: rc 1 (arch mismatch rejected)"
    assert_contains "Architecture 'arm64'" "$(run_log "$s")" "meta arch deb: arch mismatch logged"
    assert_not_contains "dpkg -i" "$(calls_log "$s")" "meta arch deb: manager NEVER called"

    # Metadata ARCH mismatch (rpm x86_64 required).
    setup_case_sandbox "pkg-meta-arch-rpm"
    s="$CASE_SANDBOX"
    setup_prebuilt_fixture "$s" rpm
    write_runner_header "$s"
    cat >> "$s/run.sh" << 'EOF'
DISTRO_FAMILY=fedora
export STUB_META_ARCH=noarch
rc=0
try_install_prebuilt_package || rc=$?
printf '%s\n' "$rc" > "$SANDBOX/fn.rc"
EOF
    run_try_prebuilt "$s"
    assert_eq "1" "$(cat "$s/fn.rc" 2> /dev/null || echo MISSING)" "meta arch rpm: rc 1 (arch mismatch rejected)"
    assert_contains "ARCH 'noarch'" "$(run_log "$s")" "meta arch rpm: arch mismatch logged"
    assert_not_contains "dnf install" "$(calls_log "$s")" "meta arch rpm: manager NEVER called"

    # Metadata tool failure is fail-closed invalid, never a guess.
    setup_case_sandbox "pkg-meta-tool-fail"
    s="$CASE_SANDBOX"
    setup_prebuilt_fixture "$s" deb
    write_runner_header "$s"
    cat >> "$s/run.sh" << 'EOF'
DISTRO_FAMILY=debian
export STUB_METADATA_RC=2
rc=0
try_install_prebuilt_package || rc=$?
printf '%s\n' "$rc" > "$SANDBOX/fn.rc"
EOF
    run_try_prebuilt "$s"
    assert_eq "1" "$(cat "$s/fn.rc" 2> /dev/null || echo MISSING)" "meta tool rc2: rc 1 (fail closed, absent-clean)"
    assert_contains "metadata query failed" "$(run_log "$s")" "meta tool rc2: failure logged"
    assert_not_contains "dpkg -i" "$(calls_log "$s")" "meta tool rc2: manager NEVER called"
}

test_prebuilt_metadata_invalid_preserves_healthy_rc3() {
    # Same metadata rejection with a preseeded healthy old package:
    # rc 3 (preserved), seed intact, no deps/manager/remove.
    setup_case_sandbox "pkg-meta-invalid-preserved"
    local s="$CASE_SANDBOX"
    setup_prebuilt_fixture "$s" deb
    seed_deb_pkg "$s" "install ok installed" "1.94.10-1" "amd64"
    write_runner_header "$s"
    cat >> "$s/run.sh" << 'EOF'
DISTRO_FAMILY=debian
export STUB_META_NAME=evil-libfprint
rc=0
try_install_prebuilt_package || rc=$?
printf '%s\n' "$rc" > "$SANDBOX/fn.rc"
EOF
    run_try_prebuilt "$s"
    assert_eq "3" "$(cat "$s/fn.rc" 2> /dev/null || echo MISSING)" "meta invalid preserved: rc 3"
    assert_eq "install ok installed" "$(cat "$s/pkg.status" 2> /dev/null || echo MISSING)" "meta invalid preserved: seed status intact"
    assert_eq "1.94.10-1" "$(cat "$s/pkg.version" 2> /dev/null || echo MISSING)" "meta invalid preserved: seed version intact"
    assert_not_contains "install_packages" "$(calls_log "$s")" "meta invalid preserved: deps NEVER installed"
    assert_not_contains "dpkg -i" "$(calls_log "$s")" "meta invalid preserved: manager NEVER called"
    assert_not_contains "remove libfprint-crfpmoc" "$(calls_log "$s")" "meta invalid preserved: NO removal attempted"
}

test_prebuilt_rpm_epoch_candidate_not_applied_rc3() {
    # Discriminating epoch case: the basename carries no epoch, the
    # metadata EVRA does (1:...) and the preseeded state matches it,
    # so the epoch EVRA is accepted as the desired identity. dnf rc 0
    # with no state change on that preseeded package is an
    # already-installed skip, not candidate-bytes proof, so try rc 3
    # (not claiming success). A filename-derived expected identity
    # (Phase 1) would mismatch the epoch EVRA and never reach here.
    setup_case_sandbox "pkg-meta-rpm-epoch"
    local s="$CASE_SANDBOX"
    setup_prebuilt_fixture "$s" rpm
    seed_rpm_pkg "$s" $'libfprint-crfpmoc\t1\t1.94.10\t2.fc42\tx86_64'
    write_runner_header "$s"
    cat >> "$s/run.sh" << 'EOF'
DISTRO_FAMILY=fedora
export STUB_META_EPOCH=1
export STUB_DNF_EFFECT=none
export STUB_DNF_RC=0
rc=0
try_install_prebuilt_package || rc=$?
printf '%s\n' "$rc" > "$SANDBOX/fn.rc"
EOF
    run_try_prebuilt "$s"
    assert_eq "3" "$(cat "$s/fn.rc" 2> /dev/null || echo MISSING)" "meta rpm epoch: rc 3 (epoch EVRA desired, dnf noop candidate not confirmed)"
    assert_contains "rpm -qp" "$(calls_log "$s")" "meta rpm epoch: rpm -qp metadata query ran"
    assert_contains "1:1.94.10-2.fc42.x86_64" "$(run_log "$s")" "meta rpm epoch: epoch EVRA logged"
    assert_contains "candidate not confirmed installed" "$(run_log "$s")" "meta rpm epoch: candidate-not-confirmed logged"
}

test_prebuilt_deb_epoch_candidate_accepted() {
    # Deb Version with an epoch (1:1.94.10-2) whose filename omits the
    # epoch: accepted via metadata, verified against the full version.
    setup_case_sandbox "pkg-meta-deb-epoch"
    local s="$CASE_SANDBOX"
    setup_prebuilt_fixture "$s" deb
    write_runner_header "$s"
    cat >> "$s/run.sh" << 'EOF'
DISTRO_FAMILY=debian
export STUB_META_VERSION="1:1.94.10-2"
export STUB_PKG_VERSION="1:1.94.10-2"
export STUB_DPKG_RC=0
export STUB_DPKG_EFFECT=installed
rc=0
try_install_prebuilt_package || rc=$?
printf '%s\n' "$rc" > "$SANDBOX/fn.rc"
EOF
    run_try_prebuilt "$s"
    assert_eq "0" "$(cat "$s/fn.rc" 2> /dev/null || echo MISSING)" "meta deb epoch: rc 0 (epoch Version accepted via metadata)"
    assert_contains "dpkg-deb" "$(calls_log "$s")" "meta deb epoch: dpkg-deb metadata query ran"
}

test_package_release_assets() {
    local packaging="$REPO_ROOT/fingerprint/packaging"
    local spec="$packaging/libfprint-crfpmoc.spec" family s release expected
    assert_contains 'PKG_VERSION="${PKG_VERSION:-1.94.10-3}"' "$(cat "$packaging/build-deb.sh")" "DEB release"
    assert_contains 'DEB_FILE="$OUTPUT_DIR/${PKG_NAME}_${PKG_VERSION}_amd64.deb"' "$(cat "$packaging/build-deb.sh")" "DEB asset format"
    assert_eq 'libfprint-crfpmoc 1.94.10 3%{?dist}' "$(awk '/^(Name|Version|Release):/ {print $2}' "$spec" | paste -sd ' ')" "RPM release"
    assert_eq '1.94.10-3' "$(awk '/^%changelog/ {getline; print $NF; exit}' "$spec")" "RPM changelog"
    assert_eq 'libfprint-crfpmoc 1.94.10 3' "$(awk -F= '/^(pkgname|pkgver|pkgrel)=/ {print $2}' "$packaging/PKGBUILD" | paste -sd ' ')" "Arch release"

    # Exhaust every remote candidate and verify exact request order.
    for family in debian fedora suse arch; do
        setup_case_sandbox "pkg-release-$family"
        s="$CASE_SANDBOX"
        write_runner_header "$s"
        printf 'DISTRO_FAMILY=%s\n' "$family" >> "$s/run.sh"
        cat >> "$s/run.sh" << 'EOF'
export STUB_CURL_RC=22
try_install_prebuilt_package || :
EOF
        run_try_prebuilt "$s"
        expected="$(
            for release in 3 2 1; do
                case "$family" in
                    debian) echo "libfprint-crfpmoc_1.94.10-${release}_amd64.deb" ;;
                    fedora | suse)
                        echo "libfprint-crfpmoc-1.94.10-$release.fc42.x86_64.rpm"
                        echo "libfprint-crfpmoc-1.94.10-$release.x86_64.rpm"
                        ;;
                    arch) echo "libfprint-crfpmoc-1.94.10-$release-x86_64.pkg.tar.zst" ;;
                esac
            done
        )"
        assert_eq "$expected" "$(awk -F/ '/^curl / {print $NF}' "$s/calls.log")" "$family release asset order"
    done
}

test_prebuilt_remote_invalid_first_then_valid() {
    # Remote preference order is -3 then -2; the -3 download has evil
    # metadata (STUB_META_BAD_BASENAME_SUBSTR) and must be removed, the
    # -2 download validated and installed.
    setup_case_sandbox "pkg-meta-remote-skip"
    local s="$CASE_SANDBOX"
    write_runner_header "$s"
    cat >> "$s/run.sh" << 'EOF'
DISTRO_FAMILY=debian
RELEASE_REPO="example/repo"
RELEASE_TAG="latest"
PKG_BASE=1.94.10
export STUB_META_BAD_BASENAME_SUBSTR="_1.94.10-3_"
export STUB_DPKG_RC=0
export STUB_DPKG_EFFECT=installed
export STUB_PKG_VERSION=1.94.10-2
rc=0
try_install_prebuilt_package || rc=$?
printf '%s\n' "$rc" > "$SANDBOX/fn.rc"
EOF
    run_try_prebuilt "$s"
    assert_eq "0" "$(cat "$s/fn.rc" 2> /dev/null || echo MISSING)" "meta remote skip: rc 0 (second candidate installed)"
    assert_contains "libfprint-crfpmoc_1.94.10-3_amd64.deb" "$(calls_log "$s")" "meta remote skip: -3 candidate downloaded first"
    assert_contains "libfprint-crfpmoc_1.94.10-2_amd64.deb" "$(calls_log "$s")" "meta remote skip: -2 candidate downloaded second"
    assert_contains "dpkg -i" "$(calls_log "$s")" "meta remote skip: manager install ran"
    local dpkg_install_count=0
    dpkg_install_count="$(grep -c '^dpkg -i ' "$s/calls.log" || true)"
    assert_eq "1" "$dpkg_install_count" "meta remote skip: manager install invoked exactly once"
    assert_contains "1.94.10-2_amd64.deb" "$(calls_log "$s")" "meta remote skip: manager installed the -2 file"
    assert_contains "rejected on metadata validation" "$(run_log "$s")" "meta remote skip: -3 rejection logged"
}

test_prebuilt_local_multiple_matches_skips_invalid() {
    # Highest-valid selection (Phase 4b): enumeration within a directory
    # is version-descending, so with -1 and -2 both valid the -2 file
    # wins and is the only one reaching the manager. The invalid 0.0-1
    # match is never selected (it would enumerate last).
    setup_case_sandbox "pkg-meta-local-multi"
    local s="$CASE_SANDBOX"
    setup_prebuilt_fixture "$s" deb
    printf 'fake deb zero\n' > "$s/fingerprint/packages/libfprint-crfpmoc_0.0-1_amd64.deb"
    printf 'fake deb one\n' > "$s/fingerprint/packages/libfprint-crfpmoc_1.94.10-1_amd64.deb"
    write_runner_header "$s"
    cat >> "$s/run.sh" << 'EOF'
DISTRO_FAMILY=debian
export STUB_META_BAD_BASENAME_SUBSTR="_0.0-1_"
export STUB_DPKG_RC=0
export STUB_DPKG_EFFECT=installed
export STUB_PKG_VERSION=1.94.10-2
rc=0
try_install_prebuilt_package || rc=$?
printf '%s\n' "$rc" > "$SANDBOX/fn.rc"
EOF
    run_try_prebuilt "$s"
    assert_eq "0" "$(cat "$s/fn.rc" 2> /dev/null || echo MISSING)" "meta local multi: rc 0 (highest valid -2 selected)"
    assert_contains "dpkg -i" "$(calls_log "$s")" "meta local multi: manager install ran"
    assert_contains "1.94.10-2_amd64.deb" "$(calls_log "$s")" "meta local multi: manager installed the -2 file (highest valid)"
    assert_not_contains "1.94.10-1_amd64.deb" "$(calls_log "$s")" "meta local multi: -1 file never reached the manager"
    assert_not_contains "0.0-1_amd64.deb" "$(calls_log "$s")" "meta local multi: invalid 0.0-1 file never reached the manager"

    # Invalid-highest case: the highest version (-2) has bad metadata
    # and must be skipped to the next valid candidate (-1).
    setup_case_sandbox "pkg-meta-local-multi-invalid-highest"
    s="$CASE_SANDBOX"
    setup_prebuilt_fixture "$s" deb
    printf 'fake deb one\n' > "$s/fingerprint/packages/libfprint-crfpmoc_1.94.10-1_amd64.deb"
    write_runner_header "$s"
    cat >> "$s/run.sh" << 'EOF'
DISTRO_FAMILY=debian
export STUB_META_BAD_BASENAME_SUBSTR="_1.94.10-2_"
export STUB_DPKG_RC=0
export STUB_DPKG_EFFECT=installed
export STUB_PKG_VERSION=1.94.10-1
rc=0
try_install_prebuilt_package || rc=$?
printf '%s\n' "$rc" > "$SANDBOX/fn.rc"
EOF
    run_try_prebuilt "$s"
    assert_eq "0" "$(cat "$s/fn.rc" 2> /dev/null || echo MISSING)" "meta local multi invalid-highest: rc 0 (next valid -1 selected)"
    assert_contains "Rejected invalid local prebuilt candidate" "$(run_log "$s")" "meta local multi invalid-highest: -2 rejected and skipped"
    assert_contains "1.94.10-2_amd64.deb" "$(run_log "$s")" "meta local multi invalid-highest: rejection names the -2 candidate"
    assert_contains "dpkg -i" "$(calls_log "$s")" "meta local multi invalid-highest: manager install ran"
    assert_contains "1.94.10-1_amd64.deb" "$(calls_log "$s")" "meta local multi invalid-highest: manager installed the -1 file"
}

test_prebuilt_dryrun_no_success_claim() {
    # NEW-6: a dry-run prebuilt preview returns 0 but must never read
    # as an install that happened (no Plan C success banner, no
    # "installed successfully" anywhere, no manager call).
    setup_case_sandbox "pkg-dryrun-honesty"
    local s="$CASE_SANDBOX"
    setup_prebuilt_fixture "$s" deb
    write_runner_header "$s"
    cat >> "$s/run.sh" << 'EOF'
DISTRO_FAMILY=debian
export DRY_RUN=1
check_dmi_board() { return 0; }
check_cros_fp_device() { return 0; }
configure_udev_and_sleep_hook() { return 0; }
INSTALL_MODE=auto
rc=0
_install_fp_body || rc=$?
printf '%s\n' "$rc" > "$SANDBOX/fn.rc"
EOF
    run_snippet "$s"
    assert_eq "0" "$(cat "$s/fn.rc" 2> /dev/null || echo MISSING)" "dry prebuilt: body rc 0 (preview semantics)"
    assert_contains "Would install prebuilt package" "$(run_log "$s")" "dry prebuilt: would-install wording logged"
    assert_contains "would verify" "$(run_log "$s")" "dry prebuilt: would-verify wording logged"
    assert_not_contains "installed successfully" "$(run_log "$s")" "dry prebuilt: no installed-successfully claim in log"
    assert_not_contains "installed successfully" "$(cat "$s/run.stdout" 2> /dev/null || echo '')" "dry prebuilt: no installed-successfully claim in stdout"
    assert_not_contains "Prebuilt package installed successfully" "$(run_log "$s")" "dry prebuilt: no Plan C success banner in log"
    assert_not_contains "Prebuilt package installed successfully" "$(cat "$s/run.stdout" 2> /dev/null || echo '')" "dry prebuilt: no Plan C success banner in stdout"
    assert_not_contains "Fingerprint setup completed successfully" "$(run_log "$s")" "dry prebuilt: no terminal success banner in log"
    assert_not_contains "Fingerprint setup completed successfully" "$(cat "$s/run.stdout" 2> /dev/null || echo '')" "dry prebuilt: no terminal success banner in stdout"
    assert_not_contains "dpkg -i" "$(calls_log "$s")" "dry prebuilt: manager NEVER called"
}

test_source_dryrun_mixed_preview_invalid_and_valid() {
    # R2-03b: one invalid (newline) + one valid conflict, no flag:
    # the preview must show BOTH would-refuse-invalid AND would-refuse.
    setup_case_sandbox "src-dryrun-mixed"
    local s="$CASE_SANDBOX"
    setup_source_fixture "$s" valid
    mkdir -p "$s/usrlocal/lib"
    printf 'NORMAL-SO\n' > "$s/usrlocal/lib/libfprint-2.so"
    local newline_name=$'libfprint-2.so.2\ninjected'
    printf 'NEWLINE-SO\n' > "$s/usrlocal/lib/$newline_name"
    write_runner_header "$s"
    cat >> "$s/run.sh" << 'EOF'
export CRFPMOC_DIR="$SANDBOX/crfpmoc"
export DRY_RUN=1
install_fp_from_source
EOF
    run_snippet "$s"
    assert_eq "0" "$(cat "$s/run.rc")" "dry mixed: rc 0 (preview)"
    assert_contains "would-refuse-invalid:" "$(run_log "$s")" "dry mixed: invalid set previewed as would-refuse-invalid"
    assert_contains "would-refuse:" "$(run_log "$s")" "dry mixed: valid set previewed as would-refuse"
    assert_contains "usrlocal/lib/libfprint-2.so" "$(run_log "$s")" "dry mixed: valid conflict listed"
    assert_eq "NORMAL-SO" "$(cat "$s/usrlocal/lib/libfprint-2.so")" "dry mixed: valid conflict intact"
    assert_absent "$s/manifest/install-manifest.json" "dry mixed: zero manifest writes"
}

test_configure_service_and_pam_failure_blocks_success_banner() {
    # R2-01: configure_pam_fingerprint failure (tested context) must
    # make the body return 1 with no success banner.
    setup_case_sandbox "pkg-pam-fail"
    local s="$CASE_SANDBOX"
    setup_prebuilt_fixture "$s" deb
    write_runner_header "$s"
    cat >> "$s/run.sh" << 'EOF'
DISTRO_FAMILY=debian
export STUB_DPKG_RC=0
export STUB_DPKG_EFFECT=installed
export STUB_PKG_VERSION=1.94.10-2
check_dmi_board() { return 0; }
check_cros_fp_device() { return 0; }
configure_udev_and_sleep_hook() { printf 'udev\n' >> "$SANDBOX/body.log"; }
configure_pam_fingerprint() { return 1; }
INSTALL_MODE=auto
rc=0
_install_fp_body || rc=$?
printf '%s\n' "$rc" > "$SANDBOX/fn.rc"
EOF
    run_snippet "$s"
    assert_eq "1" "$(cat "$s/fn.rc" 2> /dev/null || echo MISSING)" "pam fail: body rc 1"
    assert_contains "PAM fingerprint configuration failed" "$(run_log "$s")" "pam fail: PAM failure logged"
    assert_contains "systemctl daemon-reload" "$(calls_log "$s")" "pam fail: daemon-reload attempted first"
    assert_not_contains "fprintd-list" "$(calls_log "$s")" "pam fail: fprintd-list never reached after PAM failure"
    assert_not_contains "Fingerprint setup completed successfully" "$(cat "$s/run.stdout" 2> /dev/null || echo '')" "pam fail: no success banner (stdout)"

    # daemon-reload failure variant: PAM must never be reached.
    setup_case_sandbox "pkg-daemonreload-fail"
    s="$CASE_SANDBOX"
    setup_prebuilt_fixture "$s" deb
    write_runner_header "$s"
    cat >> "$s/run.sh" << 'EOF'
DISTRO_FAMILY=debian
export STUB_DPKG_RC=0
export STUB_DPKG_EFFECT=installed
export STUB_PKG_VERSION=1.94.10-2
export STUB_DAEMON_RELOAD_RC=1
check_dmi_board() { return 0; }
check_cros_fp_device() { return 0; }
configure_udev_and_sleep_hook() { printf 'udev\n' >> "$SANDBOX/body.log"; }
configure_pam_fingerprint() { printf 'pam\n' >> "$SANDBOX/body.log"; }
INSTALL_MODE=auto
rc=0
_install_fp_body || rc=$?
printf '%s\n' "$rc" > "$SANDBOX/fn.rc"
EOF
    run_snippet "$s"
    assert_eq "1" "$(cat "$s/fn.rc" 2> /dev/null || echo MISSING)" "daemon-reload fail: body rc 1"
    assert_contains "daemon-reload failed" "$(run_log "$s")" "daemon-reload fail: failure logged"
    assert_not_contains "pam" "$(cat "$s/body.log")" "daemon-reload fail: PAM NEVER reached"
    assert_not_contains "Fingerprint setup completed successfully" "$(cat "$s/run.stdout" 2> /dev/null || echo '')" "daemon-reload fail: no success banner (stdout)"
}

test_download_trap_int_exit130() {
    # FRESH-04 static: INT/TERM traps exit 130/143; the restorability
    # guard is a hybrid delegate (probe + resolver overlay), so there
    # is no embedded python pass-code to pin any more.
    assert_contains "exit 130" "$(cat "$REPO_ROOT/fingerprint/install-fingerprint.sh")" "trap static: INT trap exits 130"
    assert_contains "exit 143" "$(cat "$REPO_ROOT/fingerprint/install-fingerprint.sh")" "trap static: TERM trap exits 143"
    assert_contains 'manifest_target_state "$target"' "$(cat "$REPO_ROOT/fingerprint/install-fingerprint.sh")" "guard static: probe delegates to manifest_target_state"
    assert_contains 'manifest_resolve_backup_path "$target" "fingerprint"' "$(cat "$REPO_ROOT/fingerprint/install-fingerprint.sh")" "guard static: overlay delegates to manifest_resolve_backup_path (fingerprint)"

    # Behavioral: the curl stub SIGINTs the snippet shell mid-download;
    # the download trap must clean the temp dir and exit 130 without
    # ever reaching the package manager. Timeout guards any hang.
    setup_case_sandbox "pkg-trap-int"
    local s="$CASE_SANDBOX"
    write_runner_header "$s"
    cat >> "$s/run.sh" << 'EOF'
DISTRO_FAMILY=debian
RELEASE_REPO="example/repo"
RELEASE_TAG="latest"
PKG_BASE=1.94.10
export STUB_CURL_SIGNAL=INT
try_install_prebuilt_package
EOF
    local trap_rc=0
    timeout 20 env -u DRY_RUN -u CLEAN_LOCAL_LIBFPRINT bash "$s/run.sh" "$REPO_ROOT" "$s" \
        > "$s/run.stdout" 2>&1 || trap_rc=$?
    assert_eq "130" "$trap_rc" "trap INT: snippet exit 130"
    assert_not_contains "dpkg -i" "$(calls_log "$s")" "trap INT: manager NEVER called"
    local curl_target=""
    curl_target="$(cat "$s/curl-target.txt" 2> /dev/null || echo MISSING)"
    if [ "$curl_target" != "MISSING" ] && [ -n "$curl_target" ]; then
        assert_absent "$(dirname -- "$curl_target")" "trap INT: download temp dir cleaned up"
    else
        fail "trap INT: curl stub recorded its target (got: $curl_target)"
    fi
}

test_cli_fp_force_source_env_ignored() {
    # FRESH-06: FP_FORCE_SOURCE preset in the environment must be reset
    # by setup.sh's parse init; only an explicit --source forces source.
    assert_contains "FP_FORCE_SOURCE=0" "$(cat "$REPO_ROOT/setup.sh")" "FP_FORCE_SOURCE: setup.sh resets it at parse init"

    # FRESH-07 hermetic CLI env: sandbox manifest/backup dirs (empty
    # manifest dir => manifest_load stays in-memory) and scrubbed
    # opt-in env leakage, except the deliberate FP_FORCE_SOURCE=1 preset
    # in the first subprocess below.
    local cli_manifest_dir="$SANDBOX_ROOT/cli-force-manifest" cli_backup_dir="$SANDBOX_ROOT/cli-force-backups"
    mkdir -p "$cli_manifest_dir" "$cli_backup_dir"
    local cli_rc=0
    env -u CLEAN_LOCAL_LIBFPRINT FP_FORCE_SOURCE=1 \
        CROS_ENABLEMENT_MANIFEST_DIR="$cli_manifest_dir" CROS_ENABLEMENT_BACKUP_DIR="$cli_backup_dir" \
        LOG_FILE="$SANDBOX_ROOT/cli.log" bash "$REPO_ROOT/setup.sh" \
        --fingerprint --dry-run > "$SANDBOX_ROOT/cli-env-force.out" 2>&1 || cli_rc=$?
    assert_eq "0" "$cli_rc" "FP_FORCE_SOURCE env=1: rc 0 (auto dry-run)"
    assert_contains "Checking for prebuilt package" "$(cat "$SANDBOX_ROOT/cli-env-force.out")" "FP_FORCE_SOURCE env=1: prebuilt (auto) attempt shown, env ignored"
    assert_not_contains "Compiling crfpmoc libfprint from Source" "$(cat "$SANDBOX_ROOT/cli-env-force.out")" "FP_FORCE_SOURCE env=1: env did NOT force a source build"

    cli_rc=0
    env -u CLEAN_LOCAL_LIBFPRINT -u FP_FORCE_SOURCE \
        CROS_ENABLEMENT_MANIFEST_DIR="$cli_manifest_dir" CROS_ENABLEMENT_BACKUP_DIR="$cli_backup_dir" \
        LOG_FILE="$SANDBOX_ROOT/cli.log" bash "$REPO_ROOT/setup.sh" \
        --source --dry-run > "$SANDBOX_ROOT/cli-explicit-source.out" 2>&1 || cli_rc=$?
    assert_eq "0" "$cli_rc" "FP_FORCE_SOURCE explicit --source: rc 0"
    assert_contains "Compiling crfpmoc libfprint from Source" "$(cat "$SANDBOX_ROOT/cli-explicit-source.out")" "FP_FORCE_SOURCE explicit --source: source marker shown (control)"
}

# ---------------------------------------------------------------------------
# CLI surface
# ---------------------------------------------------------------------------

test_cli_surface() {
    # FRESH-07 hermetic CLI env (see test_cli_fp_force_source_env_ignored):
    # every dry-run/check subprocess below gets sandbox manifest/backup
    # dirs and scrubbed CLEAN_LOCAL_LIBFPRINT/FP_FORCE_SOURCE leakage.
    local cli_manifest_dir="$SANDBOX_ROOT/cli-surface-manifest" cli_backup_dir="$SANDBOX_ROOT/cli-surface-backups"
    mkdir -p "$cli_manifest_dir" "$cli_backup_dir"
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
    env -u CLEAN_LOCAL_LIBFPRINT -u FP_FORCE_SOURCE \
        CROS_ENABLEMENT_MANIFEST_DIR="$cli_manifest_dir" CROS_ENABLEMENT_BACKUP_DIR="$cli_backup_dir" \
        LOG_FILE="$SANDBOX_ROOT/cli.log" bash "$REPO_ROOT/fingerprint/install-fingerprint.sh" \
        --source --clean-local-libfprint --dry-run > "$SANDBOX_ROOT/cli-fp.out" 2>&1 || cli_rc=$?
    assert_eq "0" "$cli_rc" "CLI: installer --source --clean-local-libfprint --dry-run rc 0 (flag parsed)"
    cli_rc=0
    env -u CLEAN_LOCAL_LIBFPRINT -u FP_FORCE_SOURCE \
        CROS_ENABLEMENT_MANIFEST_DIR="$cli_manifest_dir" CROS_ENABLEMENT_BACKUP_DIR="$cli_backup_dir" \
        LOG_FILE="$SANDBOX_ROOT/cli.log" bash "$REPO_ROOT/setup.sh" \
        --source --clean-local-libfprint --dry-run > "$SANDBOX_ROOT/cli-setup.out" 2>&1 || cli_rc=$?
    assert_eq "0" "$cli_rc" "CLI: setup.sh --source --clean-local-libfprint --dry-run rc 0 (flag forwarded)"
    cli_rc=0
    env -u CLEAN_LOCAL_LIBFPRINT -u FP_FORCE_SOURCE \
        CROS_ENABLEMENT_MANIFEST_DIR="$cli_manifest_dir" CROS_ENABLEMENT_BACKUP_DIR="$cli_backup_dir" \
        LOG_FILE="$SANDBOX_ROOT/cli.log" bash "$REPO_ROOT/fingerprint/install-fingerprint.sh" \
        --clean-local-libfprint --source --dry-run > "$SANDBOX_ROOT/cli-fp-first.out" 2>&1 || cli_rc=$?
    assert_eq "0" "$cli_rc" "CLI: installer flag-first ordering rc 0"
    cli_rc=0
    env -u CLEAN_LOCAL_LIBFPRINT -u FP_FORCE_SOURCE \
        CROS_ENABLEMENT_MANIFEST_DIR="$cli_manifest_dir" CROS_ENABLEMENT_BACKUP_DIR="$cli_backup_dir" \
        LOG_FILE="$SANDBOX_ROOT/cli.log" bash "$REPO_ROOT/setup.sh" \
        --clean-local-libfprint --source --dry-run > "$SANDBOX_ROOT/cli-setup-first.out" 2>&1 || cli_rc=$?
    assert_eq "0" "$cli_rc" "CLI: setup.sh flag-first ordering rc 0"
    # Inapplicable mode: setup.sh warns (and resets) instead of forwarding.
    cli_rc=0
    env -u CLEAN_LOCAL_LIBFPRINT -u FP_FORCE_SOURCE \
        CROS_ENABLEMENT_MANIFEST_DIR="$cli_manifest_dir" CROS_ENABLEMENT_BACKUP_DIR="$cli_backup_dir" \
        LOG_FILE="$SANDBOX_ROOT/cli.log" bash "$REPO_ROOT/setup.sh" \
        --audio --clean-local-libfprint --dry-run > "$SANDBOX_ROOT/cli-setup-audio.out" 2>&1 || cli_rc=$?
    assert_eq "0" "$cli_rc" "CLI: setup.sh --audio --clean-local-libfprint --dry-run rc 0 (warn-and-ignore)"
    assert_contains "--clean-local-libfprint only applies with --fingerprint, --all, or --source; ignoring for mode 'audio'" \
        "$(cat "$SANDBOX_ROOT/cli-setup-audio.out")" "CLI: inapplicable-mode warn text"
    # Direct installer flag applicability (Phase 2): after CLI parse the
    # flag is warned about and reset for check/uninstall/prebuilt. The
    # check action is read-only; the prebuilt dry-run makes no changes.
    cli_rc=0
    env -u CLEAN_LOCAL_LIBFPRINT -u FP_FORCE_SOURCE \
        CROS_ENABLEMENT_MANIFEST_DIR="$cli_manifest_dir" CROS_ENABLEMENT_BACKUP_DIR="$cli_backup_dir" \
        LOG_FILE="$SANDBOX_ROOT/cli.log" timeout 15 bash "$REPO_ROOT/fingerprint/install-fingerprint.sh" \
        --check --clean-local-libfprint > "$SANDBOX_ROOT/cli-check-clean.out" 2>&1 || cli_rc=$?
    assert_eq "0" "$cli_rc" "CLI: installer --check --clean-local-libfprint rc 0 (warn-and-ignore)"
    assert_contains "--clean-local-libfprint only applies to a source install" \
        "$(cat "$SANDBOX_ROOT/cli-check-clean.out")" "CLI: installer warn text for --check"
    cli_rc=0
    env -u CLEAN_LOCAL_LIBFPRINT -u FP_FORCE_SOURCE \
        CROS_ENABLEMENT_MANIFEST_DIR="$cli_manifest_dir" CROS_ENABLEMENT_BACKUP_DIR="$cli_backup_dir" \
        LOG_FILE="$SANDBOX_ROOT/cli.log" bash "$REPO_ROOT/fingerprint/install-fingerprint.sh" \
        --prebuilt --clean-local-libfprint --dry-run > "$SANDBOX_ROOT/cli-prebuilt-clean.out" 2>&1 || cli_rc=$?
    assert_eq "0" "$cli_rc" "CLI: installer --prebuilt --clean-local-libfprint --dry-run rc 0 (warn-and-ignore)"
    assert_contains "--clean-local-libfprint only applies to a source install" \
        "$(cat "$SANDBOX_ROOT/cli-prebuilt-clean.out")" "CLI: installer warn text for --prebuilt"
    # R3-01: a real-subprocess source dry-run must not print the terminal
    # success banner, while still logging its meson/ninja preview lines.
    assert_not_contains "Fingerprint setup completed successfully" \
        "$(cat "$SANDBOX_ROOT/cli-fp.out")" "CLI: source dry-run has no terminal success banner"
    local cli_preview_lines=0
    cli_preview_lines="$(grep -cE 'meson setup build|ninja -C build' "$SANDBOX_ROOT/cli-fp.out" || true)"
    assert_eq "2" "$cli_preview_lines" "CLI: source dry-run still logs meson + ninja preview lines"
}

# ---------------------------------------------------------------------------
# Phase 4b (#56/#60 deferrals): late-appearing conflicts, TOCTOU parent
# swap / append, udev-body gate, pkgconfig/typelib parent aliases,
# mixed-component guard, dry-run invalid preview, newline intermediate
# dirs, legacy/relative guard shapes.
# ---------------------------------------------------------------------------

test_source_conflict_appearing_during_build_late_refusal() {
    # G1: no conflicts at the early preflight; the ninja-build stub
    # creates a late conflict during `ninja -C build`. Without opt-in
    # the late preflight must refuse (rc 1): late file intact, no
    # manifest backup record for it, no backup/removal attempt, no
    # ninja-install marker. With opt-in the late file is backed up
    # (record + bound backup), removed, and the install proceeds.
    setup_case_sandbox "src-late-build-nooptin"
    local s="$CASE_SANDBOX"
    setup_source_fixture "$s" valid
    mkdir -p "$s/usrlocal/lib"
    write_runner_header "$s"
    cat >> "$s/run.sh" << 'EOF'
export CRFPMOC_DIR="$SANDBOX/crfpmoc"
export STUB_NINJA_BUILD_CREATE_FILE="$SANDBOX/usrlocal/lib/libfprint-2.so.late"
install_fp_from_source
EOF
    run_snippet "$s"

    assert_eq "1" "$(cat "$s/run.rc")" "G1 late conflict no-opt-in: rc 1 (late refusal)"
    assert_eq "CREATED-BY-NINJA-STUB" "$(cat "$s/usrlocal/lib/libfprint-2.so.late" 2> /dev/null || echo MISSING)" "G1 late conflict: late file intact"
    assert_absent "$s/ninja-install.called" "G1 late conflict: ninja install never invoked"
    assert_not_contains "libfprint-2.so.late" "$(calls_log "$s")" "G1 late conflict: late file never backed up or removed (no cp/rm call)"
    assert_contains "libfprint conflict re-validation" "$(run_log "$s")" "G1 late conflict: late refusal logged"
    if manifest_record_backup_ok "$s" "$s/usrlocal/lib/libfprint-2.so.late"; then
        fail "G1 late conflict: no manifest backup record may exist for the late target"
    else
        ok
    fi
    # R72-08 reorder: the late validation now runs BEFORE
    # backup_meson_install_plan, so this refusal writes NO plan records
    # at all (this fixture seeds no manifest). A plan target created
    # afterwards (it was absent from the plan backup that never ran)
    # must therefore survive a later rollback untouched.
    assert_absent "$s/manifest/install-manifest.json" "G1 late conflict: no plan records written on late refusal (manifest absent)"
    mkdir -p "$s/usr/lib"
    printf 'SENTINEL-PLAN-TARGET\n' > "$s/usr/lib/libfprint-2.so.2"
    write_runner_header "$s"
    cat >> "$s/run.sh" << 'EOF'
rollback_component fingerprint
EOF
    run_snippet "$s"
    assert_eq "0" "$(cat "$s/run.rc")" "G1 late conflict: rollback rc 0 with no plan records"
    assert_eq "SENTINEL-PLAN-TARGET" "$(cat "$s/usr/lib/libfprint-2.so.2")" "G1 late conflict: later-created plan target byte-intact after rollback"
    assert_no_manifest_record "$s" "$s/usr/lib/libfprint-2.so.2"

    setup_case_sandbox "src-late-build-optin"
    s="$CASE_SANDBOX"
    setup_source_fixture "$s" valid
    mkdir -p "$s/usrlocal/lib"
    write_runner_header "$s"
    cat >> "$s/run.sh" << 'EOF'
export CRFPMOC_DIR="$SANDBOX/crfpmoc"
CLEAN_LOCAL_LIBFPRINT=1
export STUB_NINJA_BUILD_CREATE_FILE="$SANDBOX/usrlocal/lib/libfprint-2.so.late"
install_fp_from_source
EOF
    run_snippet "$s"

    assert_eq "0" "$(cat "$s/run.rc")" "G1 late conflict opt-in: rc 0"
    assert_present "$s/ninja-install.called" "G1 late conflict opt-in: ninja install invoked"
    assert_absent "$s/usrlocal/lib/libfprint-2.so.late" "G1 late conflict opt-in: late file removed"
    if manifest_record_backup_ok "$s" "$s/usrlocal/lib/libfprint-2.so.late"; then
        ok
    else
        fail "G1 late conflict opt-in: manifest backup record for the late target"
    fi
}

test_source_toctou_parent_swap_aborts() {
    # G2: after the backup cp of FPrint-2.0.typelib (the last conflict
    # under lib/<arch>; triggering on an earlier .so would abort at a
    # later backup's pre-backup parent capture instead), the cp stub
    # renames dirname(source) -- the girepository-1.0 dir -- aside and
    # symlinks an external dir containing a same-named
    # FPrint-2.0.typelib into its place. Earlier conflicts are already
    # backed up (parents untouched); R72-14's verified backup must then
    # abort (rc 1) at the typelib candidate's post-copy canonical-parent
    # verification, unpublished and before removing anything through
    # the swapped parent (the removal loop is never reached). External
    # bytes and the renamed-aside original stay intact; no ninja.
    setup_case_sandbox "src-toctou-parent-swap"
    local s="$CASE_SANDBOX"
    setup_source_fixture "$s" valid
    seed_local_conflicts "$s"
    mkdir -p "$s/external-lib"
    cp -a "$s/usrlocal/lib/x86_64-linux-gnu/." "$s/external-lib/"
    printf 'EXTERNAL-SO\n' > "$s/external-lib/libfprint-2.so.2.0.0"
    printf 'EXTERNAL-TYPELIB\n' > "$s/external-lib/FPrint-2.0.typelib"
    write_runner_header "$s"
    cat >> "$s/run.sh" << 'EOF'
export CRFPMOC_DIR="$SANDBOX/crfpmoc"
CLEAN_LOCAL_LIBFPRINT=1
export STUB_CP_MUTATE_PARENT_BASENAME=FPrint-2.0.typelib
export STUB_CP_MUTATE_PARENT_TARGET="$SANDBOX/external-lib"
install_fp_from_source
EOF
    run_snippet "$s"

    assert_eq "1" "$(cat "$s/run.rc")" "G2 parent swap: rc 1 (backup-stage parent verification abort)"
    assert_absent "$s/ninja-install.called" "G2 parent swap: ninja install never invoked"
    assert_eq "EXTERNAL-SO" "$(cat "$s/external-lib/libfprint-2.so.2.0.0")" "G2 parent swap: external .so bytes intact"
    assert_eq "EXTERNAL-TYPELIB" "$(cat "$s/external-lib/FPrint-2.0.typelib")" "G2 parent swap: external typelib bytes intact"
    assert_eq "$s/external-lib" "$(readlink "$s/usrlocal/lib/x86_64-linux-gnu/girepository-1.0" 2> /dev/null || echo MISSING)" "G2 parent swap: swapped symlink left in place"
    assert_eq "MANUAL-TYPELIB" "$(cat "$s/cp-mutate-parent-aside/FPrint-2.0.typelib" 2> /dev/null || echo MISSING)" "G2 parent swap: renamed-aside original intact"
    assert_contains "TOCTOU abort" "$(run_log "$s")" "G2 parent swap: TOCTOU abort logged"
    assert_contains "canonical parent" "$(run_log "$s")" "G2 parent swap: canonical-parent reason logged"
    assert_not_contains "rm -rf -- $s/usrlocal/lib/x86_64-linux-gnu/girepository-1.0/FPrint-2.0.typelib" "$(calls_log "$s")" "G2 parent swap: swapped-parent candidate never rm-targeted"
    assert_no_manifest_record "$s" "$s/usrlocal/lib/x86_64-linux-gnu/girepository-1.0/FPrint-2.0.typelib"
}

test_install_fp_body_udev_failure_blocks_all() {
    # G3: configure_udev_and_sleep_hook fails (tested-context body,
    # source mode): rc 1 and neither source, prebuilt nor PAM markers.
    setup_case_sandbox "body-udev-fail"
    local s="$CASE_SANDBOX"
    write_runner_header "$s"
    cat >> "$s/run.sh" << 'EOF'
check_dmi_board() { return 0; }
check_cros_fp_device() { return 0; }
configure_udev_and_sleep_hook() { return 1; }
install_fp_from_source() { printf 'source\n' >> "$SANDBOX/body.log"; }
try_install_prebuilt_package() { printf 'prebuilt\n' >> "$SANDBOX/body.log"; }
configure_service_and_pam() { printf 'pam\n' >> "$SANDBOX/body.log"; }
INSTALL_MODE=source
rc=0
_install_fp_body || rc=$?
printf '%s\n' "$rc" > "$SANDBOX/fn.rc"
EOF
    run_snippet "$s"

    assert_eq "1" "$(cat "$s/fn.rc" 2> /dev/null || echo MISSING)" "G3 udev fail: body rc 1"
    assert_contains "udev/sleep-hook configuration failed" "$(run_log "$s")" "G3 udev fail: failure logged"
    assert_not_contains "source" "$(cat "$s/body.log")" "G3 udev fail: source NEVER invoked"
    assert_not_contains "prebuilt" "$(cat "$s/body.log")" "G3 udev fail: prebuilt NEVER invoked"
    assert_not_contains "pam" "$(cat "$s/body.log")" "G3 udev fail: PAM NEVER invoked"
}

test_install_fp_body_seed_absent_recorded_before_udev() {
    # R73-02 Stage-4 two-phase: with no seed on disk, the install-time
    # INTENT record (was_existing=false, added_by_project flag ABSENT)
    # must already exist when configure_udev_and_sleep_hook runs —
    # before any driver/device use. Only after the completed body
    # (configure stub rc0 + verified activation, seed absent before it)
    # is the intent upgraded to added_by_project=true.
    setup_case_sandbox "body-seed-absent"
    local s="$CASE_SANDBOX"
    write_runner_header "$s"
    cat >> "$s/run.sh" << 'EOF'
check_dmi_board() { return 0; }
check_cros_fp_device() { return 0; }
configure_udev_and_sleep_hook() {
    if python3 -c 'import json,sys; d=json.load(open(sys.argv[1])); r=[x for x in d.get("records", []) if x.get("target","").endswith("crfpmoc.key")]; sys.exit(0 if len(r) == 1 and r[0].get("was_existing") is False and "added_by_project" not in r[0] else 1)' "$SANDBOX/manifest/install-manifest.json" 2> /dev/null; then
        printf 'seed-before-udev\n' >> "$SANDBOX/body.log"
    else
        printf 'seed-MISSING-at-udev\n' >> "$SANDBOX/body.log"
    fi
    return 0
}
install_fp_from_source() { printf 'source\n' >> "$SANDBOX/body.log"; }
configure_service_and_pam() { printf 'pam\n' >> "$SANDBOX/body.log"; _FP_ACTIVATION_VERIFIED=1; }
INSTALL_MODE=source
rc=0
_install_fp_body || rc=$?
printf '%s\n' "$rc" > "$SANDBOX/fn.rc"
EOF
    run_snippet "$s"

    assert_eq "0" "$(cat "$s/fn.rc" 2> /dev/null || echo MISSING)" "R73-02 seed-absent: body rc0"
    assert_contains "seed-before-udev" "$(cat "$s/body.log")" "R73-02 seed-absent Stage4: intent record (was_existing=False, flag absent) present BEFORE udev hook ran"
    assert_not_contains "seed-MISSING-at-udev" "$(cat "$s/body.log")" "R73-02 seed-absent Stage4: intent record not missing at udev time"
    assert_contains "source" "$(cat "$s/body.log")" "R73-02 seed-absent Stage4: source stage ran after intent record"
    assert_eq "False True" \
        "$(python3 -c 'import json,sys; d=json.load(open(sys.argv[1])); r=[x for x in d.get("records", []) if x.get("target","").endswith("crfpmoc.key")][0]; print(r.get("was_existing"), r.get("added_by_project"))' "$s/manifest/install-manifest.json" 2> /dev/null || echo MISSING)" \
        "R73-02 seed-absent Stage4: after completed body record upgraded to was_existing=False + added_by_project=True"
    if [ ! -e "$s/fp/crfpmoc.key" ]; then ok; else fail "R73-02 seed-absent: installer itself never creates the seed"; fi
}

test_install_fp_body_seed_activation_unverified_retains_intent() {
    # R73-02 (review round 3): REAL configure_service_and_pam with the
    # PAM helper stubbed rc0. Seed absent before the restart, but
    # activation unverified (restart fail and/or fprintd-list fail) =>
    # the body still returns rc0 (the PAM rc contract is unchanged)
    # yet the Phase-1 intent is RETAINED (was_existing=False,
    # added_by_project flag ABSENT) with an activation-unverified
    # warning. Cases: both fail, restart-only fail, list-only fail.
    # Both-ok promotion is covered by
    # test_install_fp_body_seed_absent_recorded_before_udev above (its
    # configure stub reports verified activation).
    local mode s restart_rc list_rc
    for mode in both-fail restart-fail list-fail; do
        case "$mode" in
            both-fail)
                restart_rc=1
                list_rc=1
                ;;
            restart-fail)
                restart_rc=1
                list_rc=0
                ;;
            list-fail)
                restart_rc=0
                list_rc=1
                ;;
        esac
        setup_case_sandbox "body-seed-act-$mode"
        s="$CASE_SANDBOX"
        write_runner_header "$s"
        {
            printf 'export STUB_SYSTEMCTL_RESTART_RC=%s\n' "$restart_rc"
            printf 'export STUB_FPRINTD_LIST_RC=%s\n' "$list_rc"
        } >> "$s/run.sh"
        cat >> "$s/run.sh" << 'EOF'
check_dmi_board() { return 0; }
check_cros_fp_device() { return 0; }
configure_udev_and_sleep_hook() { printf 'udev\n' >> "$SANDBOX/body.log"; return 0; }
install_fp_from_source() { printf 'source\n' >> "$SANDBOX/body.log"; }
configure_pam_fingerprint() { printf 'pam\n' >> "$SANDBOX/body.log"; return 0; }
INSTALL_MODE=source
rc=0
_install_fp_body || rc=$?
printf '%s\n' "$rc" > "$SANDBOX/fn.rc"
EOF
        run_snippet "$s"

        assert_eq "0" "$(cat "$s/fn.rc" 2> /dev/null || echo MISSING)" "R73-02 activation ($mode): body rc0 despite unverified activation"
        assert_eq "False None" \
            "$(python3 -c 'import json,sys; d=json.load(open(sys.argv[1])); r=[x for x in d.get("records", []) if x.get("target","").endswith("crfpmoc.key")][0]; print(r.get("was_existing"), r.get("added_by_project"))' "$s/manifest/install-manifest.json" 2> /dev/null || echo MISSING)" \
            "R73-02 activation ($mode): intent retained (was_existing=False, flag absent)"
        assert_contains "activation unverified" "$(run_log "$s")" "R73-02 activation ($mode): activation-unverified warning logged"
        assert_contains "systemctl restart fprintd" "$(calls_log "$s")" "R73-02 activation ($mode): fprintd restart attempted"
        assert_contains "fprintd-list" "$(calls_log "$s")" "R73-02 activation ($mode): fprintd-list probe ran"
        assert_not_contains "Fingerprint setup completed successfully" "$(cat "$s/run.stdout" 2> /dev/null || echo '')" "R73-02 activation ($mode): no unverified success banner"
        assert_not_contains "fprintd-enroll" "$(cat "$s/run.stdout" 2> /dev/null || echo '')" "R73-02 activation ($mode): no enrollment instructions"
        if [ "$restart_rc" -ne 0 ]; then
            assert_contains "fprintd restart failed" "$(run_log "$s")" "R73-02 activation ($mode): restart failure logged"
        fi
        if [ "$list_rc" -ne 0 ]; then
            assert_contains "fprintd-list failed" "$(run_log "$s")" "R73-02 activation ($mode): list failure logged"
        fi
        if [ ! -e "$s/fp/crfpmoc.key" ]; then ok; else fail "R73-02 activation ($mode): installer itself never creates the seed"; fi
    done
}

test_install_fp_body_seed_preexisting_backed_up() {
    # R73-02 Stage 4: a pre-existing seed is backed up manifest-aware at
    # install time (was_existing=true + bound backup, flag ABSENT —
    # provenance `existing`); a reinstall keeps the original record and
    # backup byte-identical (first-wins).
    setup_case_sandbox "body-seed-existing"
    local s="$CASE_SANDBOX"
    mkdir -p "$s/fp"
    printf 'SEED-ORIGINAL\n' > "$s/fp/crfpmoc.key"
    write_runner_header "$s"
    cat >> "$s/run.sh" << 'EOF'
check_dmi_board() { return 0; }
check_cros_fp_device() { return 0; }
configure_udev_and_sleep_hook() { printf 'udev\n' >> "$SANDBOX/body.log"; return 0; }
install_fp_from_source() { printf 'source\n' >> "$SANDBOX/body.log"; }
try_install_prebuilt_package() { printf 'prebuilt\n' >> "$SANDBOX/body.log"; return 0; }
configure_service_and_pam() { printf 'pam\n' >> "$SANDBOX/body.log"; }
INSTALL_MODE=source
rc=0; _install_fp_body || rc=$?
printf '%s\n' "$rc" > "$SANDBOX/fn1.rc"
cp "$SANDBOX/manifest/install-manifest.json" "$SANDBOX/manifest.after1.json"
find "$SANDBOX/backups" -name crfpmoc.key 2> /dev/null | wc -l > "$SANDBOX/backups.after1.count"
rc=0; _install_fp_body || rc=$?
printf '%s\n' "$rc" > "$SANDBOX/fn2.rc"
find "$SANDBOX/backups" -name crfpmoc.key 2> /dev/null | wc -l > "$SANDBOX/backups.after2.count"
EOF
    run_snippet "$s"

    assert_eq "0" "$(cat "$s/fn1.rc" 2> /dev/null || echo MISSING)" "R73-02 seed-existing: first body rc0"
    assert_eq "0" "$(cat "$s/fn2.rc" 2> /dev/null || echo MISSING)" "R73-02 seed-existing: reinstall body rc0"
    local backup_path
    backup_path="$(python3 -c 'import json,sys; d=json.load(open(sys.argv[1])); r=[x for x in d.get("records", []) if x.get("target","").endswith("crfpmoc.key")][0]; print(r.get("backup") or "")' "$s/manifest/install-manifest.json" 2> /dev/null || echo MISSING)"
    assert_eq "True None" \
        "$(python3 -c 'import json,sys; d=json.load(open(sys.argv[1])); r=[x for x in d.get("records", []) if x.get("target","").endswith("crfpmoc.key")][0]; print(r.get("was_existing"), r.get("added_by_project"))' "$s/manifest/install-manifest.json" 2> /dev/null || echo MISSING)" \
        "R73-02 seed-existing Stage4: record is was_existing=True + added_by_project absent (token existing)"
    assert_eq "SEED-ORIGINAL" "$(cat "$backup_path" 2> /dev/null || echo MISSING)" \
        "R73-02 seed-existing: bound backup holds the original seed bytes"
    if cmp -s "$s/manifest.after1.json" "$s/manifest/install-manifest.json"; then ok; else fail "R73-02 seed-existing: reinstall left manifest byte-identical (first-wins)"; fi
    assert_eq "1" "$(cat "$s/backups.after1.count" 2> /dev/null || echo MISSING)" \
        "R73-02 seed-existing: exactly one seed backup after first install"
    assert_eq "1" "$(cat "$s/backups.after2.count" 2> /dev/null || echo MISSING)" \
        "R73-02 seed-existing: reinstall created no second backup"
    assert_eq "SEED-ORIGINAL" "$(cat "$s/fp/crfpmoc.key")" \
        "R73-02 seed-existing: live seed untouched by install recording"
}

test_install_fp_body_seed_record_failure_blocks_driver_use() {
    # R73-02: if the seed record cannot be written, install refuses rc1
    # BEFORE udev/source/prebuilt/PAM stages, leaves the seed intact, and
    # leaves no orphan backup or claimed record behind.
    setup_case_sandbox "body-seed-writefail"
    local s="$CASE_SANDBOX"
    mkdir -p "$s/fp"
    printf 'SEED-ORIGINAL\n' > "$s/fp/crfpmoc.key"
    write_runner_header "$s"
    cat >> "$s/run.sh" << 'EOF'
check_dmi_board() { return 0; }
check_cros_fp_device() { return 0; }
manifest_add_entry() { printf 'stub: manifest write refused\n' >&2; return 1; }
configure_udev_and_sleep_hook() { printf 'udev\n' >> "$SANDBOX/body.log"; return 0; }
install_fp_from_source() { printf 'source\n' >> "$SANDBOX/body.log"; }
try_install_prebuilt_package() { printf 'prebuilt\n' >> "$SANDBOX/body.log"; return 0; }
configure_service_and_pam() { printf 'pam\n' >> "$SANDBOX/body.log"; }
INSTALL_MODE=source
rc=0
_install_fp_body || rc=$?
printf '%s\n' "$rc" > "$SANDBOX/fn.rc"
EOF
    run_snippet "$s"

    assert_eq "1" "$(cat "$s/fn.rc" 2> /dev/null || echo MISSING)" "R73-02 seed-writefail: body rc1"
    assert_eq "" "$(cat "$s/body.log" 2> /dev/null || echo MISSING)" \
        "R73-02 seed-writefail: NO udev/source/prebuilt/PAM stage ran (no driver/device use)"
    assert_contains "seed ownership" "$(run_log "$s")" "R73-02 seed-writefail: refusal reason logged"
    assert_eq "SEED-ORIGINAL" "$(cat "$s/fp/crfpmoc.key")" \
        "R73-02 seed-writefail: pre-existing seed intact"
    assert_eq "0" "$(find "$s/backups" -name crfpmoc.key 2> /dev/null | wc -l)" \
        "R73-02 seed-writefail: orphan seed backup removed (none claimed)"
    assert_not_contains "crfpmoc.key" "$(cat "$s/manifest/install-manifest.json" 2> /dev/null || echo "")" \
        "R73-02 seed-writefail: no seed record claimed in manifest"
}

test_source_parent_symlink_external_pkgconfig_refuses() {
    # G4: the pkgconfig parent dir is a symlink to an external dir;
    # canonical parent containment must refuse (rc 1, external intact).
    setup_case_sandbox "src-parent-alias-pkgconfig"
    local s="$CASE_SANDBOX"
    setup_source_fixture "$s" valid
    mkdir -p "$s/external-pkgconfig" "$s/usrlocal/lib/x86_64-linux-gnu"
    printf 'EXTERNAL-PC\n' > "$s/external-pkgconfig/libfprint-2.pc"
    ln -s "$s/external-pkgconfig" "$s/usrlocal/lib/x86_64-linux-gnu/pkgconfig"
    write_runner_header "$s"
    append_optin_source_snippet "$s"
    run_snippet "$s"

    assert_eq "1" "$(cat "$s/run.rc")" "G4 parent alias pkgconfig: rc 1 (canonical parent escapes)"
    assert_absent "$s/ninja-install.called" "G4 parent alias pkgconfig: ninja install never invoked"
    assert_eq "EXTERNAL-PC" "$(cat "$s/external-pkgconfig/libfprint-2.pc")" "G4 parent alias pkgconfig: external bytes intact"
    assert_contains "canonical parent" "$(run_log "$s")" "G4 parent alias pkgconfig: refusal reason logged"
    assert_not_contains "sudo rm -rf -- $s/usrlocal/lib/x86_64-linux-gnu/pkgconfig" "$(calls_log "$s")" "G4 parent alias pkgconfig: external file never targeted for removal"
    assert_absent "$s/manifest/install-manifest.json" "G4 parent alias pkgconfig: no plan records (early preflight)"
}

test_source_parent_symlink_external_typelib_refuses() {
    # G4: the girepository-1.0 parent dir is a symlink to an external
    # dir; canonical parent containment must refuse (rc 1, intact).
    setup_case_sandbox "src-parent-alias-typelib"
    local s="$CASE_SANDBOX"
    setup_source_fixture "$s" valid
    mkdir -p "$s/external-girepository" "$s/usrlocal/lib/x86_64-linux-gnu"
    printf 'EXTERNAL-TYPELIB\n' > "$s/external-girepository/FPrint-2.0.typelib"
    ln -s "$s/external-girepository" "$s/usrlocal/lib/x86_64-linux-gnu/girepository-1.0"
    write_runner_header "$s"
    append_optin_source_snippet "$s"
    run_snippet "$s"

    assert_eq "1" "$(cat "$s/run.rc")" "G4 parent alias typelib: rc 1 (canonical parent escapes)"
    assert_absent "$s/ninja-install.called" "G4 parent alias typelib: ninja install never invoked"
    assert_eq "EXTERNAL-TYPELIB" "$(cat "$s/external-girepository/FPrint-2.0.typelib")" "G4 parent alias typelib: external bytes intact"
    assert_contains "canonical parent" "$(run_log "$s")" "G4 parent alias typelib: refusal reason logged"
    assert_not_contains "sudo rm -rf -- $s/usrlocal/lib/x86_64-linux-gnu/girepository-1.0" "$(calls_log "$s")" "G4 parent alias typelib: external file never targeted for removal"
    assert_absent "$s/manifest/install-manifest.json" "G4 parent alias typelib: no plan records (early preflight)"
}

test_source_guard_mixed_other_component_refuses() {
    # G5: the same target tracked under keyboard AND fingerprint, both
    # with valid bound backups. Under the current lib rollback,
    # records group by canonical scope key across ANY component and a
    # duplicate group is retained untouched, so neither bound is a
    # fingerprint-owned restorable original the fingerprint rollback
    # would restore. The hybrid guard (probe duplicate rc3) therefore
    # refuses at the early preflight, before build deps or staging:
    # rc 1, no ninja install, seeded tree and manifest byte-identical,
    # and nothing removed.
    setup_case_sandbox "src-guard-mixed-components"
    local s="$CASE_SANDBOX"
    setup_source_fixture "$s" valid
    seed_local_conflicts "$s"
    local target="$s/usrlocal/lib/x86_64-linux-gnu/libfprint-2.so.2.0.0"
    local fp_bound="$s/backups/20260101_000000$target"
    local kb_bound="$s/backups/20260101_000001$target"
    mkdir -p "$(dirname "$fp_bound")" "$(dirname "$kb_bound")"
    printf 'ORIGINAL-FP-BOUND\n' > "$fp_bound"
    printf 'KB-BOUND\n' > "$kb_bound"
    append_manifest_record "$s" "$target" "fingerprint" "true" "$fp_bound"
    append_manifest_record "$s" "$target" "keyboard" "true" "$kb_bound"
    snapshot_manifest "$s"
    write_runner_header "$s"
    append_optin_source_snippet "$s"
    run_snippet "$s"

    assert_guard_refusal_common "$s" "G5 mixed components"
}

test_source_dryrun_would_refuse_invalid_preview() {
    # G7a: newline conflict only, source dry-run: the invalid set is
    # previewed as would-refuse-invalid, rc 0, zero manifest writes.
    setup_case_sandbox "src-dryrun-invalid-only"
    local s="$CASE_SANDBOX"
    setup_source_fixture "$s" valid
    mkdir -p "$s/usrlocal/lib"
    local newline_name=$'libfprint-2.so.2\ninjected'
    printf 'NEWLINE-SO\n' > "$s/usrlocal/lib/$newline_name"
    write_runner_header "$s"
    cat >> "$s/run.sh" << 'EOF'
export CRFPMOC_DIR="$SANDBOX/crfpmoc"
export DRY_RUN=1
install_fp_from_source
EOF
    run_snippet "$s"

    assert_eq "0" "$(cat "$s/run.rc")" "G7a dry invalid-only: rc 0 (preview)"
    assert_contains "would-refuse-invalid:" "$(run_log "$s")" "G7a dry invalid-only: would-refuse-invalid preview logged"
    assert_not_contains "would-refuse:" "$(run_log "$s")" "G7a dry invalid-only: no plain would-refuse preview"
    assert_eq "NEWLINE-SO" "$(cat "$s/usrlocal/lib/$newline_name")" "G7a dry invalid-only: newline conflict intact"
    assert_absent "$s/manifest/install-manifest.json" "G7a dry invalid-only: zero manifest writes"
    assert_absent "$s/ninja-install.called" "G7a dry invalid-only: no ninja install"
}

test_source_newline_intermediate_dir_refuses() {
    # G7c: the control character is in an INTERMEDIATE directory
    # component, not the leaf name: preflight refuses (rc 1) before
    # any mutation; file intact, no manifest, no ninja.
    setup_case_sandbox "src-newline-intermediate"
    local s="$CASE_SANDBOX"
    setup_source_fixture "$s" valid
    local newline_dir=$'bad\ndir'
    mkdir -p "$s/usrlocal/lib/$newline_dir"
    printf 'NL-DIR-SO\n' > "$s/usrlocal/lib/$newline_dir/libfprint-2.so"
    write_runner_header "$s"
    append_optin_source_snippet "$s"
    run_snippet "$s"

    assert_eq "1" "$(cat "$s/run.rc")" "G7c newline intermediate dir: rc 1 (preflight refusal)"
    assert_absent "$s/ninja-install.called" "G7c newline intermediate dir: ninja install never invoked"
    assert_eq "NL-DIR-SO" "$(cat "$s/usrlocal/lib/$newline_dir/libfprint-2.so")" "G7c newline intermediate dir: conflict intact"
    assert_contains "control characters" "$(run_log "$s")" "G7c newline intermediate dir: control-character refusal logged"
    assert_not_contains "install_packages" "$(calls_log "$s")" "G7c newline intermediate dir: refused before build deps"
    assert_not_contains "sudo rm" "$(calls_log "$s")" "G7c newline intermediate dir: no removal attempted"
    assert_absent "$s/manifest/install-manifest.json" "G7c newline intermediate dir: no manifest records written"
}

test_source_guard_legacy_parent_escape_refuses() {
    # G7d: legacy (unbound) record whose sole <backup_base>/<ts>/ match
    # reaches its file through a <ts> symlink to an external dir: the
    # contained-in-base check on the match's real parent must refuse.
    setup_case_sandbox "src-guard-legacy-escape"
    local s="$CASE_SANDBOX"
    setup_source_fixture "$s" valid
    seed_local_conflicts "$s"
    local target="$s/usrlocal/lib/x86_64-linux-gnu/libfprint-2.so.2.0.0"
    local ext_ts="$s/external-backup/20260101_000009"
    mkdir -p "$(dirname "$ext_ts$target")"
    printf 'LEGACY-ESCAPED\n' > "$ext_ts$target"
    ln -s "$ext_ts" "$s/backups/20260101_000009"
    append_manifest_record "$s" "$target" "fingerprint" "true" "-"
    snapshot_manifest "$s"
    write_runner_header "$s"
    append_optin_source_snippet "$s"
    run_snippet "$s"
    assert_guard_refusal_common "$s" "G7d guard legacy parent-escape"
    assert_eq "LEGACY-ESCAPED" "$(cat "$ext_ts$target")" "G7d guard legacy parent-escape: external backup bytes intact"
}

test_source_guard_relative_bound_refuses() {
    # G7e: a bound backup stored as a RELATIVE path (even though that
    # file exists relative to the sandbox cwd) is not a valid bound
    # shape: guard refusal, everything intact.
    setup_case_sandbox "src-guard-relative-bound"
    local s="$CASE_SANDBOX"
    setup_source_fixture "$s" valid
    seed_local_conflicts "$s"
    local target="$s/usrlocal/lib/x86_64-linux-gnu/libfprint-2.so.2.0.0"
    mkdir -p "$s/relative"
    printf 'RELATIVE-BOUND\n' > "$s/relative/path.so"
    append_manifest_record "$s" "$target" "fingerprint" "true" "relative/path.so"
    snapshot_manifest "$s"
    write_runner_header "$s"
    append_optin_source_snippet "$s"
    run_snippet "$s"
    assert_guard_refusal_common "$s" "G7e guard relative bound shape"
    assert_eq "RELATIVE-BOUND" "$(cat "$s/relative/path.so")" "G7e guard relative bound: relative file intact"
}

test_source_toctou_append_mutation_aborts() {
    # Phase 3 size-only TOCTOU: the cp stub appends to the source file
    # in place after its backup (same inode, larger size). The captured
    # identity includes size, so removal aborts; the mutated content
    # (original + appended bytes) stays intact and the inode is the
    # original one.
    setup_case_sandbox "src-toctou-append"
    local s="$CASE_SANDBOX"
    setup_source_fixture "$s" valid
    seed_local_conflicts "$s"
    local target="$s/usrlocal/lib/x86_64-linux-gnu/libfprint-2.so.2.0.0"
    local inode_before=""
    inode_before="$(stat -c '%i' -- "$target")"
    write_runner_header "$s"
    cat >> "$s/run.sh" << 'EOF'
export CRFPMOC_DIR="$SANDBOX/crfpmoc"
CLEAN_LOCAL_LIBFPRINT=1
export STUB_CP_MUTATE_APPEND_BASENAME=libfprint-2.so.2.0.0
install_fp_from_source
EOF
    run_snippet "$s"

    assert_eq "1" "$(cat "$s/run.rc")" "TOCTOU append: rc 1 (torn abort on size/content change)"
    assert_absent "$s/ninja-install.called" "TOCTOU append: ninja install never invoked"
    assert_eq "$inode_before" "$(stat -c '%i' -- "$target" 2> /dev/null || echo MISSING)" "TOCTOU append: inode unchanged (in-place append)"
    assert_eq "$(printf 'MANUAL-SO-2.0.0\nAPPENDED-AFTER-BACKUP')" "$(cat "$target")" "TOCTOU append: mutated content intact with appended bytes"
    assert_contains "TOCTOU abort" "$(run_log "$s")" "TOCTOU append: abort logged"
    assert_not_contains "rm -rf -- $target" "$(calls_log "$s")" "TOCTOU append: mutated target never rm-targeted"
    assert_no_manifest_record "$s" "$target"
}

test_source_toctou_samesize_mutation_aborts() {
    # R72-12/R2-P5: the cp stub rewrites libfprint-2.so.2.0.0 in place
    # after its backup with different bytes of exactly the same size
    # (same inode). Stat dev/inode/size alone cannot see this; the
    # content hash (torn-copy compare at the backup stage, and the
    # full identity at removal) must abort: rc 1, X-filled file intact
    # at the original inode/size, never rm-targeted, no ninja install.
    setup_case_sandbox "src-toctou-samesize"
    local s="$CASE_SANDBOX"
    setup_source_fixture "$s" valid
    seed_local_conflicts "$s"
    local target="$s/usrlocal/lib/x86_64-linux-gnu/libfprint-2.so.2.0.0"
    local inode_before="" size_before="" xfill=""
    inode_before="$(stat -c '%i' -- "$target")"
    size_before="$(stat -c '%s' -- "$target")"
    xfill="$(head -c "$size_before" /dev/zero | tr '\0' 'X')"
    assert_eq "MANUAL-SO-2.0.0" "$(cat "$target")" "TOCTOU samesize: pre-run content is the seeded bytes"
    write_runner_header "$s"
    cat >> "$s/run.sh" << 'EOF'
export CRFPMOC_DIR="$SANDBOX/crfpmoc"
CLEAN_LOCAL_LIBFPRINT=1
export STUB_CP_MUTATE_SAMESIZE_BASENAME=libfprint-2.so.2.0.0
install_fp_from_source
EOF
    run_snippet "$s"

    assert_eq "1" "$(cat "$s/run.rc")" "TOCTOU samesize: rc 1 (torn abort)"
    assert_absent "$s/ninja-install.called" "TOCTOU samesize: ninja install never invoked"
    assert_contains "backup copy does not match captured source (TOCTOU abort)" "$(run_log "$s")" "TOCTOU samesize: torn-copy abort logged"
    assert_eq "$xfill" "$(cat "$target")" "TOCTOU samesize: X-filled content intact (not removed)"
    assert_eq "$inode_before" "$(stat -c '%i' -- "$target" 2> /dev/null || echo MISSING)" "TOCTOU samesize: inode unchanged (in-place rewrite)"
    assert_eq "$size_before" "$(stat -c '%s' -- "$target" 2> /dev/null || echo MISSING)" "TOCTOU samesize: size unchanged (same-size rewrite)"
    assert_not_contains "rm -rf -- $target" "$(calls_log "$s")" "TOCTOU samesize: mutated target never rm-targeted"
    assert_no_manifest_record "$s" "$target"
}

test_source_toctou_nested_mutation_aborts() {
    # R72-12/R2-P5: the cp stub rewrites sub/extra.h inside the headers
    # directory in place (same size, same inode) after the directory
    # backup. The directory manifest's per-entry hash must catch it:
    # rc 1, X-filled nested file intact, fprint.h untouched, headers
    # directory never rm-targeted, no ninja install.
    setup_case_sandbox "src-toctou-nested"
    local s="$CASE_SANDBOX"
    setup_source_fixture "$s" valid
    seed_local_conflicts "$s"
    local headers="$s/usrlocal/include/libfprint-2"
    local extra="$headers/sub/extra.h"
    local inode_before="" size_before="" xfill=""
    inode_before="$(stat -c '%i' -- "$extra")"
    size_before="$(stat -c '%s' -- "$extra")"
    xfill="$(head -c "$size_before" /dev/zero | tr '\0' 'X')"
    write_runner_header "$s"
    cat >> "$s/run.sh" << 'EOF'
export CRFPMOC_DIR="$SANDBOX/crfpmoc"
CLEAN_LOCAL_LIBFPRINT=1
export STUB_CP_MUTATE_NESTED_BASENAME=libfprint-2
export STUB_CP_MUTATE_NESTED_INNER=sub/extra.h
install_fp_from_source
EOF
    run_snippet "$s"

    assert_eq "1" "$(cat "$s/run.rc")" "TOCTOU nested: rc 1 (torn abort)"
    assert_absent "$s/ninja-install.called" "TOCTOU nested: ninja install never invoked"
    assert_contains "backup copy does not match captured source (TOCTOU abort)" "$(run_log "$s")" "TOCTOU nested: torn-copy abort logged"
    assert_eq "$xfill" "$(cat "$extra")" "TOCTOU nested: X-filled extra.h intact (not removed)"
    assert_eq "$inode_before" "$(stat -c '%i' -- "$extra" 2> /dev/null || echo MISSING)" "TOCTOU nested: extra.h inode unchanged (in-place rewrite)"
    assert_eq "$size_before" "$(stat -c '%s' -- "$extra" 2> /dev/null || echo MISSING)" "TOCTOU nested: extra.h size unchanged (same-size rewrite)"
    assert_eq "MANUAL-HDR" "$(cat "$headers/fprint.h")" "TOCTOU nested: fprint.h intact"
    assert_not_contains "rm -rf -- $headers" "$(calls_log "$s")" "TOCTOU nested: headers dir never rm-targeted"
    assert_no_manifest_record "$s" "$headers"
}

test_source_toctou_dir_add_aborts() {
    # R72-12/R2-P5: the cp stub creates newfile.h inside the headers
    # directory after its backup. The source directory manifest gains
    # an entry the backup lacks: rc 1, added file intact, no ninja.
    setup_case_sandbox "src-toctou-dir-add"
    local s="$CASE_SANDBOX"
    setup_source_fixture "$s" valid
    seed_local_conflicts "$s"
    local headers="$s/usrlocal/include/libfprint-2"
    write_runner_header "$s"
    cat >> "$s/run.sh" << 'EOF'
export CRFPMOC_DIR="$SANDBOX/crfpmoc"
CLEAN_LOCAL_LIBFPRINT=1
export STUB_CP_MUTATE_DIR_ADD_BASENAME=libfprint-2
export STUB_CP_MUTATE_DIR_ADD_NAME=newfile.h
install_fp_from_source
EOF
    run_snippet "$s"

    assert_eq "1" "$(cat "$s/run.rc")" "TOCTOU dir-add: rc 1 (torn abort)"
    assert_absent "$s/ninja-install.called" "TOCTOU dir-add: ninja install never invoked"
    assert_contains "backup copy does not match captured source (TOCTOU abort)" "$(run_log "$s")" "TOCTOU dir-add: torn-copy abort logged"
    assert_eq "ADDED-AFTER-BACKUP" "$(cat "$headers/newfile.h" 2> /dev/null || echo MISSING)" "TOCTOU dir-add: added file intact (not removed)"
    assert_eq "MANUAL-HDR" "$(cat "$headers/fprint.h")" "TOCTOU dir-add: fprint.h intact"
    assert_eq "MANUAL-HDR-SUB" "$(cat "$headers/sub/extra.h")" "TOCTOU dir-add: extra.h intact"
    assert_not_contains "rm -rf -- $headers" "$(calls_log "$s")" "TOCTOU dir-add: headers dir never rm-targeted"
    assert_no_manifest_record "$s" "$headers"
}

test_source_toctou_symlink_retarget_aborts() {
    # R72-12/R2-P5: the cp stub retargets the soname symlink after its
    # backup from libfprint-2.so.2.0.0 to the same-length
    # libfprint-2.so.2.0.1 (link size unchanged). The link-target hash
    # in the torn-copy compare must abort: rc 1, link intact pointing
    # at the new target, never rm-targeted, no ninja install.
    setup_case_sandbox "src-toctou-symlink-retarget"
    local s="$CASE_SANDBOX"
    setup_source_fixture "$s" valid
    seed_local_conflicts "$s"
    local link="$s/usrlocal/lib/x86_64-linux-gnu/libfprint-2.so.2"
    assert_eq "libfprint-2.so.2.0.0" "$(readlink "$link")" "TOCTOU symlink: pre-run target is the seeded soname target"
    write_runner_header "$s"
    cat >> "$s/run.sh" << 'EOF'
export CRFPMOC_DIR="$SANDBOX/crfpmoc"
CLEAN_LOCAL_LIBFPRINT=1
export STUB_CP_MUTATE_SYMLINK_BASENAME=libfprint-2.so.2
export STUB_CP_MUTATE_SYMLINK_TARGET=libfprint-2.so.2.0.1
install_fp_from_source
EOF
    run_snippet "$s"

    assert_eq "1" "$(cat "$s/run.rc")" "TOCTOU symlink: rc 1 (torn abort)"
    assert_absent "$s/ninja-install.called" "TOCTOU symlink: ninja install never invoked"
    assert_contains "backup copy does not match captured source (TOCTOU abort)" "$(run_log "$s")" "TOCTOU symlink: torn-copy abort logged"
    assert_eq "libfprint-2.so.2.0.1" "$(readlink "$link" 2> /dev/null || echo MISSING)" "TOCTOU symlink: retargeted link intact (not removed)"
    if grep -Eq -- "rm -rf -- ${link}([[:space:]]|$)" "$s/calls.log"; then
        fail "TOCTOU symlink: retargeted link never rm-targeted"
    else
        ok
    fi
    assert_no_manifest_record "$s" "$link"
}

# ---------------------------------------------------------------------------
# Phase 4b (continued): fresh meson setup branch, Phase 1 query-flap and
# config-files transitions, R2-05 tested-context failures, dry preview
# exactly-once through the body, temp-trap cleanup on a late refusal.
# ---------------------------------------------------------------------------

test_source_fresh_setup_branch() {
    # G7f: fixture WITHOUT build/build.ninja takes the fresh
    # `meson setup build` branch (not --reconfigure). The meson stub's
    # fake-setup hook materializes build.ninja + a valid install plan
    # (as a real meson would; the branch rm -rf's any stale build dir
    # first), so the opt-in happy path reaches the install marker.
    setup_case_sandbox "src-fresh-setup-happy"
    local s="$CASE_SANDBOX"
    setup_source_fixture "$s" valid
    rm -f "$s/crfpmoc/build/build.ninja"
    seed_local_conflicts "$s"
    write_runner_header "$s"
    cat >> "$s/run.sh" << 'EOF'
export CRFPMOC_DIR="$SANDBOX/crfpmoc"
CLEAN_LOCAL_LIBFPRINT=1
export STUB_MESON_FAKE_SETUP=1
rc=0
install_fp_from_source || rc=$?
printf '%s\n' "$rc" > "$SANDBOX/fn.rc"
EOF
    run_snippet "$s"

    assert_eq "0" "$(cat "$s/fn.rc" 2> /dev/null || echo MISSING)" "G7f fresh setup: rc 0 (opt-in happy)"
    assert_present "$s/ninja-install.called" "G7f fresh setup: ninja install invoked"
    assert_contains "meson setup build --prefix" "$(calls_log "$s")" "G7f fresh setup: meson setup attempted"
    assert_not_contains "meson setup build --reconfigure" "$(calls_log "$s")" "G7f fresh setup: NOT the reconfigure branch"
    assert_conflict_tree_removed "$s"
    assert_conflicts_backed_up "$s"

    # Same fresh branch with a failing meson: rc 1, ninja-build never
    # called.
    setup_case_sandbox "src-fresh-setup-meson-fail"
    s="$CASE_SANDBOX"
    setup_source_fixture "$s" valid
    rm -f "$s/crfpmoc/build/build.ninja"
    write_runner_header "$s"
    cat >> "$s/run.sh" << 'EOF'
export CRFPMOC_DIR="$SANDBOX/crfpmoc"
export STUB_MESON_FAKE_SETUP=1
export STUB_MESON_RC=1
rc=0
install_fp_from_source || rc=$?
printf '%s\n' "$rc" > "$SANDBOX/fn.rc"
EOF
    run_snippet "$s"

    assert_eq "1" "$(cat "$s/fn.rc" 2> /dev/null || echo MISSING)" "G7f fresh setup meson fail: rc 1"
    assert_not_contains "meson setup build --reconfigure" "$(calls_log "$s")" "G7f fresh setup meson fail: NOT the reconfigure branch"
    assert_not_contains "ninja -C" "$(calls_log "$s")" "G7f fresh setup meson fail: ninja-build NEVER invoked"
    assert_absent "$s/ninja-install.called" "G7f fresh setup meson fail: ninja install never invoked"
}

test_prebuilt_deb_query_flap_rc3_not_cleanup() {
    # Query flap (R2-P2 numbering): initial snapshot absent-clean
    # (call 1), pre-candidate snapshot (call 2), manager installs the
    # desired package (dpkg rc 0: no post-dpkg query), the VERIFY query
    # (call 3) fails transiently, the POST query (call 4) shows the
    # desired healthy package => inconsistent reads => try rc 3 (flap
    # guard), body rc 1, NO cleanup removal (rc 3 never removes), files
    # intact, no source fallback, no PAM, no success banner.
    setup_case_sandbox "pkg-deb-query-flap"
    local s="$CASE_SANDBOX"
    setup_prebuilt_fixture "$s" deb
    write_runner_header "$s"
    cat >> "$s/run.sh" << 'EOF'
DISTRO_FAMILY=debian
export STUB_DPKG_RC=0
export STUB_DPKG_EFFECT=installed
export STUB_PKG_VERSION=1.94.10-2
export STUB_DPKG_QUERY_FAIL_ON_CALL=3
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

    assert_eq "1" "$(cat "$s/fn.rc" 2> /dev/null || echo MISSING)" "query flap: body rc 1 (try rc 3, no fallback)"
    local dq_count=0
    dq_count="$(grep -c '^dpkg-query ' "$s/calls.log" || true)"
    if [ "$dq_count" -ge 4 ]; then
        ok
    else
        fail "query flap: dpkg-query post query ran (calls: $dq_count, expected >= 4: initial=1 precand=2 verify=3 post=4)"
    fi
    assert_not_contains "remove libfprint-crfpmoc" "$(calls_log "$s")" "query flap: NO cleanup removal attempted"
    assert_eq "install ok installed" "$(cat "$s/pkg.status" 2> /dev/null || echo MISSING)" "query flap: installed status intact"
    assert_eq "1.94.10-2" "$(cat "$s/pkg.version" 2> /dev/null || echo MISSING)" "query flap: installed version intact"
    assert_contains "inconsistent libfprint-crfpmoc package-state reads" "$(run_log "$s")" "query flap: flap-guard refusal logged"
    assert_not_contains "absence verified" "$(run_log "$s")" "query flap: no verified-absence claim"
    assert_not_contains "source" "$(cat "$s/body.log")" "query flap: source build NEVER invoked"
    assert_not_contains "pam" "$(cat "$s/body.log")" "query flap: PAM configuration NEVER invoked"
    assert_not_contains "Fingerprint setup completed successfully" "$(cat "$s/run.stdout" 2> /dev/null || echo '')" "query flap: no success banner"
}

test_auto_deb_configfiles_snapshot_to_absent_stops() {
    # R2-P2 deb transition: snapshot is deinstall/ok/config-files
    # (absent-clean, EVR cleared); dpkg -i fails unchanged and the
    # apt-get install -f repair removes the remnant (rc 0). The
    # candidate transaction WAS attempted and the final state is
    # absent-clean => try rc 3 attempted-absent DIRECT (no cleanup
    # removal), so auto STOPS: no source fallback, no PAM, no banner.
    setup_case_sandbox "pkg-deb-configfiles-transition"
    local s="$CASE_SANDBOX"
    setup_prebuilt_fixture "$s" deb
    seed_deb_pkg "$s" "deinstall ok config-files" "1.94.10-1" "amd64"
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

    assert_eq "1" "$(cat "$s/fn.rc" 2> /dev/null || echo MISSING)" "config-files transition: body rc 1 (try rc3 attempted-absent, stops)"
    assert_not_contains "source" "$(cat "$s/body.log")" "config-files transition: source fallback NEVER invoked"
    assert_not_contains "pam" "$(cat "$s/body.log")" "config-files transition: PAM configuration NEVER invoked"
    assert_not_contains "returning rc=1 for safe fallback" "$(run_log "$s")" "config-files transition: no rc1 safe-fallback claim"
    assert_contains "candidate transaction was attempted" "$(run_log "$s")" "config-files transition: attempted-transaction refusal logged"
    assert_not_contains "remove libfprint-crfpmoc" "$(calls_log "$s")" "config-files transition: NO cleanup removal attempted"
    assert_not_contains "absence verified" "$(run_log "$s")" "config-files transition: no rc2 cleanup verified-absence messaging"
    assert_not_contains "Prebuilt package installed successfully" "$(run_log "$s")" "config-files transition: no prebuilt success log"
    assert_not_contains "Fingerprint setup completed successfully" "$(cat "$s/run.stdout" 2> /dev/null || echo '')" "config-files transition: no success banner"
    assert_absent "$s/pkg.status" "config-files transition: repair removed the remnant files"
}

test_source_r205_clone_sed_ninja_install_failures() {
    # R2-05 tested-context failures through the REAL source function
    # (`install_fp_from_source || rc=$?`): clone rc, meson-patch sed
    # rc, and ninja-install rc must each stop the flow at that step.
    setup_case_sandbox "src-r205-clone-fail"
    local s="$CASE_SANDBOX"
    write_runner_header "$s"
    cat >> "$s/run.sh" << 'EOF'
ROOT_DIR="$SANDBOX/fake-root"
export STUB_GIT_RC=1
rc=0
install_fp_from_source || rc=$?
printf '%s\n' "$rc" > "$SANDBOX/fn.rc"
EOF
    run_snippet "$s"

    assert_eq "1" "$(cat "$s/fn.rc" 2> /dev/null || echo MISSING)" "R2-05 clone fail: source rc 1"
    assert_contains "git clone" "$(calls_log "$s")" "R2-05 clone fail: git clone attempted"
    assert_not_contains "meson setup" "$(calls_log "$s")" "R2-05 clone fail: meson NEVER invoked"
    assert_contains "Failed to clone" "$(run_log "$s")" "R2-05 clone fail: failure logged"

    setup_case_sandbox "src-r205-sed-fail"
    s="$CASE_SANDBOX"
    setup_source_fixture "$s" valid
    write_runner_header "$s"
    cat >> "$s/run.sh" << 'EOF'
export CRFPMOC_DIR="$SANDBOX/crfpmoc"
export STUB_SED_RC=1
rc=0
install_fp_from_source || rc=$?
printf '%s\n' "$rc" > "$SANDBOX/fn.rc"
EOF
    run_snippet "$s"

    assert_eq "1" "$(cat "$s/fn.rc" 2> /dev/null || echo MISSING)" "R2-05 sed fail: source rc 1"
    assert_contains "sed -i" "$(calls_log "$s")" "R2-05 sed fail: meson.build patch sed attempted"
    assert_not_contains "meson setup" "$(calls_log "$s")" "R2-05 sed fail: meson NEVER invoked"
    assert_absent "$s/ninja-install.called" "R2-05 sed fail: ninja install never invoked"
    assert_contains "Failed to patch" "$(run_log "$s")" "R2-05 sed fail: failure logged"

    setup_case_sandbox "src-r205-ninja-install-fail"
    s="$CASE_SANDBOX"
    setup_source_fixture "$s" valid
    write_runner_header "$s"
    cat >> "$s/run.sh" << 'EOF'
export CRFPMOC_DIR="$SANDBOX/crfpmoc"
export STUB_NINJA_INSTALL_RC=1
rc=0
install_fp_from_source || rc=$?
printf '%s\n' "$rc" > "$SANDBOX/fn.rc"
EOF
    run_snippet "$s"

    assert_eq "1" "$(cat "$s/fn.rc" 2> /dev/null || echo MISSING)" "R2-05 ninja-install fail: source rc 1"
    assert_present "$s/ninja-install.called" "R2-05 ninja-install fail: ninja install attempted"
    assert_not_contains "ldconfig" "$(calls_log "$s")" "R2-05 ninja-install fail: ldconfig NEVER invoked"
}

test_install_fp_body_dryrun_preview_once_r205() {
    # R2-05: _install_fp_body (explicit source) and
    # install_fp_from_source both run the conflict preflight in
    # DRY_RUN; the preview lines must appear exactly once per
    # conflict across both calls (LOCAL_CONFLICT_DRY_PREVIEW_LOGGED).
    setup_case_sandbox "src-dryrun-preview-once"
    local s="$CASE_SANDBOX"
    setup_source_fixture "$s" valid
    mkdir -p "$s/usrlocal/lib"
    printf 'SO-A\n' > "$s/usrlocal/lib/libfprint-2.so"
    printf 'SO-B\n' > "$s/usrlocal/lib/libfprint-2.so.2"
    write_runner_header "$s"
    cat >> "$s/run.sh" << 'EOF'
export CRFPMOC_DIR="$SANDBOX/crfpmoc"
export DRY_RUN=1
check_dmi_board() { return 0; }
check_cros_fp_device() { return 0; }
configure_udev_and_sleep_hook() { printf 'udev\n' >> "$SANDBOX/body.log"; }
INSTALL_MODE=source
rc=0
_install_fp_body || rc=$?
printf '%s\n' "$rc" > "$SANDBOX/fn.rc"
EOF
    run_snippet "$s"

    assert_eq "0" "$(cat "$s/fn.rc" 2> /dev/null || echo MISSING)" "dry preview-once: body rc 0 (preview)"
    local count_a=0 count_b=0 count_total=0
    count_a="$(grep -cF "would-refuse: conflict $s/usrlocal/lib/libfprint-2.so (" "$s/log.txt" || true)"
    count_b="$(grep -cF "would-refuse: conflict $s/usrlocal/lib/libfprint-2.so.2 (" "$s/log.txt" || true)"
    count_total="$(grep -c "would-refuse:" "$s/log.txt" || true)"
    assert_eq "1" "$count_a" "dry preview-once: libfprint-2.so previewed exactly once"
    assert_eq "1" "$count_b" "dry preview-once: libfprint-2.so.2 previewed exactly once"
    assert_eq "2" "$count_total" "dry preview-once: exactly two would-refuse lines total"
    assert_absent "$s/manifest/install-manifest.json" "dry preview-once: zero manifest writes"
    assert_absent "$s/ninja-install.called" "dry preview-once: no ninja install"
}

test_source_temp_trap_late_guard_refusal_r205() {
    # R2-05 temp trap on a LATE guard refusal: the build tree comes
    # from the git stub's clone template (build/build.ninja present,
    # so the reconfigure branch keeps the valid install plan); the
    # ninja-build stub creates a conflict whose path is already
    # tracked legacy-0 (no matching backup). The late opt-in guard
    # refuses (rc 1) and the RETURN trap must remove the recorded
    # crfpmoc-build-* temp tree; the late file stays intact.
    setup_case_sandbox "src-temp-late-guard-refusal"
    local s="$CASE_SANDBOX"
    setup_source_fixture "$s" valid
    # The template must NOT sit at $SANDBOX/crfpmoc: that is exactly the
    # sibling-tree path the source function would adopt instead of
    # cloning into a mktemp tree.
    mv "$s/crfpmoc" "$s/clone-template"
    mkdir -p "$s/usrlocal/lib"
    local late_target="$s/usrlocal/lib/libfprint-2.so.late"
    append_manifest_record "$s" "$late_target" "fingerprint" "true" "-"
    snapshot_manifest "$s"
    write_runner_header "$s"
    cat >> "$s/run.sh" << 'EOF'
ROOT_DIR="$SANDBOX/fake-root"
export STUB_GIT_CLONE_TEMPLATE="$SANDBOX/clone-template"
export STUB_NINJA_BUILD_CREATE_FILE="$SANDBOX/usrlocal/lib/libfprint-2.so.late"
CLEAN_LOCAL_LIBFPRINT=1
rc=0
install_fp_from_source || rc=$?
printf '%s\n' "$rc" > "$SANDBOX/fn.rc"
EOF
    run_snippet "$s"

    assert_eq "1" "$(cat "$s/fn.rc" 2> /dev/null || echo MISSING)" "R2-05 temp late refusal: source rc 1 (late guard refusal)"
    assert_eq "CREATED-BY-NINJA-STUB" "$(cat "$late_target" 2> /dev/null || echo MISSING)" "R2-05 temp late refusal: late file intact"
    assert_absent "$s/ninja-install.called" "R2-05 temp late refusal: ninja install never invoked"
    assert_contains "already-tracked conflict" "$(run_log "$s")" "R2-05 temp late refusal: guard refusal logged"
    assert_contains "git clone" "$(calls_log "$s")" "R2-05 temp late refusal: clone from template attempted"
    local temp_dir=""
    temp_dir="$(cat "$s/git-clone-target.txt" 2> /dev/null || echo MISSING)"
    case "$(basename -- "$temp_dir")" in
        crfpmoc-build-*) ok ;;
        *) fail "R2-05 temp late refusal: recorded target is a crfpmoc-build-* mktemp dir (got: $temp_dir)" ;;
    esac
    assert_absent "$temp_dir" "R2-05 temp late refusal: RETURN trap removed the mktemp tree"
    # R72-08 reorder: the late guard refusal now fires before
    # backup_meson_install_plan, so the seeded manifest is untouched.
    assert_manifest_unchanged "$s"
}

# ---------------------------------------------------------------------------
# Phase 4b (continued): Phase 3 metadata rejection shapes (release /
# arch-version mismatch, arch epoch, malformed basename, missing
# metadata tool, remote all-invalid, pure download failure, local
# none-valid no-curl), TERM download trap, rc2-cleanup symmetry for
# fedora/arch plus suse preservation, CLI --uninstall warn, setup
# dry-run banner gate, PAM success chain.
# ---------------------------------------------------------------------------

test_prebuilt_rpm_release_mismatch_rejected() {
    setup_case_sandbox "pkg-meta-rpm-release-mismatch"
    local s="$CASE_SANDBOX"
    setup_prebuilt_fixture "$s" rpm
    write_runner_header "$s"
    cat >> "$s/run.sh" << 'EOF'
DISTRO_FAMILY=fedora
export STUB_META_RELEASE=9.fc99
rc=0
try_install_prebuilt_package || rc=$?
printf '%s\n' "$rc" > "$SANDBOX/fn.rc"
EOF
    run_try_prebuilt "$s"
    assert_eq "1" "$(cat "$s/fn.rc" 2> /dev/null || echo MISSING)" "meta rpm release mismatch: rc 1 (absent-clean disposition)"
    assert_contains "VERSION-RELEASE '1.94.10-9.fc99' disagrees" "$(run_log "$s")" "meta rpm release mismatch: disagreement logged"
    assert_not_contains "install_packages" "$(calls_log "$s")" "meta rpm release mismatch: deps NEVER installed"
    assert_not_contains "dnf install" "$(calls_log "$s")" "meta rpm release mismatch: manager NEVER called"
}

test_prebuilt_arch_version_mismatch_rejected() {
    setup_case_sandbox "pkg-meta-arch-version-mismatch"
    local s="$CASE_SANDBOX"
    setup_prebuilt_fixture "$s" arch
    write_runner_header "$s"
    cat >> "$s/run.sh" << 'EOF'
DISTRO_FAMILY=arch
export STUB_META_VERSION=9.9-9
rc=0
try_install_prebuilt_package || rc=$?
printf '%s\n' "$rc" > "$SANDBOX/fn.rc"
EOF
    run_try_prebuilt "$s"
    assert_eq "1" "$(cat "$s/fn.rc" 2> /dev/null || echo MISSING)" "meta arch version mismatch: rc 1 (absent-clean disposition)"
    assert_contains "metadata version '9.9-9' disagrees" "$(run_log "$s")" "meta arch version mismatch: disagreement logged"
    assert_contains "pacman -Qip" "$(calls_log "$s")" "meta arch version mismatch: pacman -Qip metadata query ran"
    assert_not_contains "install_packages" "$(calls_log "$s")" "meta arch version mismatch: deps NEVER installed"
    assert_not_contains "pacman -U" "$(calls_log "$s")" "meta arch version mismatch: manager NEVER called"
}

test_prebuilt_arch_epoch_accepted() {
    # Arch epoch: metadata version 1:1.94.10-2 (filename omits the
    # epoch) matches the epoch-stripped basename version, and the
    # preseeded pacman -Qi state carries the full epoch token, so
    # manager-ok (effect none) + unchanged desired => rc 0.
    setup_case_sandbox "pkg-meta-arch-epoch"
    local s="$CASE_SANDBOX"
    setup_prebuilt_fixture "$s" arch
    seed_arch_pkg "$s" "1:1.94.10-2"
    write_runner_header "$s"
    cat >> "$s/run.sh" << 'EOF'
DISTRO_FAMILY=arch
export STUB_META_VERSION="1:1.94.10-2"
export STUB_PACMAN_EFFECT=none
export STUB_PACMAN_RC=0
rc=0
try_install_prebuilt_package || rc=$?
printf '%s\n' "$rc" > "$SANDBOX/fn.rc"
EOF
    run_try_prebuilt "$s"
    assert_eq "0" "$(cat "$s/fn.rc" 2> /dev/null || echo MISSING)" "meta arch epoch: rc 0 (epoch version accepted via metadata)"
    assert_contains "pacman -Qip" "$(calls_log "$s")" "meta arch epoch: pacman -Qip metadata query ran"
    assert_contains "pacman -Qi libfprint-crfpmoc" "$(calls_log "$s")" "meta arch epoch: pacman -Qi installed query ran"
    assert_contains "1:1.94.10-2" "$(run_log "$s")" "meta arch epoch: epoch identity logged"
}

test_prebuilt_arch_metadata_arch_mismatch_rejected() {
    # R2-P3/R72-05: candidate METADATA architecture (pacman -Qip) must be
    # x86_64; a renamed x86_64 filename is not architecture proof. With
    # STUB_META_ARCH=arm64 the candidate is rejected before any deps or
    # manager run (absent preseed => rc 1 disposition).
    setup_case_sandbox "pkg-meta-arch-arch-mismatch"
    local s="$CASE_SANDBOX"
    setup_prebuilt_fixture "$s" arch
    write_runner_header "$s"
    cat >> "$s/run.sh" << 'EOF'
DISTRO_FAMILY=arch
export STUB_META_ARCH=arm64
rc=0
try_install_prebuilt_package || rc=$?
printf '%s\n' "$rc" > "$SANDBOX/fn.rc"
EOF
    run_try_prebuilt "$s"
    assert_eq "1" "$(cat "$s/fn.rc" 2> /dev/null || echo MISSING)" "meta arch arch mismatch: rc 1 (absent-clean disposition)"
    assert_contains "Architecture 'arm64'" "$(run_log "$s")" "meta arch arch mismatch: arch mismatch logged"
    assert_contains "pacman -Qip" "$(calls_log "$s")" "meta arch arch mismatch: pacman -Qip metadata query ran"
    assert_not_contains "install_packages" "$(calls_log "$s")" "meta arch arch mismatch: deps NEVER installed"
    assert_not_contains "pacman -U" "$(calls_log "$s")" "meta arch arch mismatch: manager NEVER called"
}

test_prebuilt_arch_installed_arch_mismatch_rc3() {
    # R2-P3/R72-05: installed architecture (pacman -Qi) must equal the
    # candidate architecture. A preseeded desired-EVRA package on the
    # wrong architecture (armv7h) with a no-op manager rc 0 is NOT a
    # successful install: verify fails, the state is not desired, and
    # classification preserves it (F==P==I, row 6) with rc 3. Try-level
    # pattern cf. the arch epoch test: no success log, and no
    # packages[] ownership record (that write is row-2-success-only).
    setup_case_sandbox "pkg-arch-installed-arch-mismatch"
    local s="$CASE_SANDBOX"
    setup_prebuilt_fixture "$s" arch
    seed_empty_manifest "$s"
    seed_arch_pkg "$s" "1.94.10-2" "armv7h"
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
    assert_eq "3" "$(cat "$s/fn.rc" 2> /dev/null || echo MISSING)" "arch installed arch mismatch: rc 3 (preserved mismatched-arch preseed)"
    assert_contains "architecture 'armv7h'" "$(run_log "$s")" "arch installed arch mismatch: installed arch mismatch logged"
    assert_contains "pacman -Qi libfprint-crfpmoc" "$(calls_log "$s")" "arch installed arch mismatch: pacman -Qi installed query ran"
    assert_eq "libfprint-crfpmoc 1.94.10-2" "$(cat "$s/pacman.q" 2> /dev/null || echo MISSING)" "arch installed arch mismatch: seed version intact"
    assert_eq "armv7h" "$(cat "$s/pacman.arch" 2> /dev/null || echo MISSING)" "arch installed arch mismatch: seed arch intact"
    assert_no_package_record "$s" "arch installed arch mismatch: packages[] must NOT record libfprint-crfpmoc/fingerprint"
    assert_not_contains "Prebuilt package installed successfully" "$(run_log "$s")" "arch installed arch mismatch: no prebuilt success claim"
    assert_not_contains "Fingerprint setup completed successfully" "$(cat "$s/run.stdout" 2> /dev/null || echo '')" "arch installed arch mismatch: no final success banner (stderr, not log.txt)"
}

test_prebuilt_malformed_basename_rejected() {
    # libfprint-crfpmoc__amd64.deb matches the local glob but parses
    # to an empty version core: rejected by filename identity BEFORE
    # any metadata-tool call, deps or manager.
    setup_case_sandbox "pkg-meta-malformed-basename"
    local s="$CASE_SANDBOX"
    mkdir -p "$s/fingerprint/packages"
    printf 'fake deb\n' > "$s/fingerprint/packages/libfprint-crfpmoc__amd64.deb"
    write_runner_header "$s"
    cat >> "$s/run.sh" << 'EOF'
DISTRO_FAMILY=debian
rc=0
try_install_prebuilt_package || rc=$?
printf '%s\n' "$rc" > "$SANDBOX/fn.rc"
EOF
    run_try_prebuilt "$s"
    assert_eq "1" "$(cat "$s/fn.rc" 2> /dev/null || echo MISSING)" "meta malformed basename: rc 1 (absent-clean disposition)"
    assert_contains "unrecognized candidate filename" "$(run_log "$s")" "meta malformed basename: rejection reason logged"
    assert_not_contains "dpkg-deb" "$(calls_log "$s")" "meta malformed basename: metadata tool NEVER called"
    assert_not_contains "install_packages" "$(calls_log "$s")" "meta malformed basename: deps NEVER installed"
    assert_not_contains "dpkg -i" "$(calls_log "$s")" "meta malformed basename: manager NEVER called"
}

test_prebuilt_metadata_tool_missing_rejected() {
    # dpkg-deb genuinely unavailable: stub removed AND PATH restricted
    # to a sandbox nobin dir (symlinks to every /usr/bin tool EXCEPT
    # dpkg-deb; /bin omitted because merged-usr links it to /usr/bin).
    # Validation fails closed ("dpkg-deb is unavailable") => rc 1
    # disposition, no deps, no manager.
    setup_case_sandbox "pkg-meta-tool-missing"
    local s="$CASE_SANDBOX"
    setup_prebuilt_fixture "$s" deb
    mkdir -p "$s/nobin"
    local _tool=""
    for _tool in /usr/bin/*; do
        [ -e "$_tool" ] || continue
        if [ "${_tool##*/}" = "dpkg-deb" ]; then
            continue
        fi
        ln -s "$_tool" "$s/nobin/${_tool##*/}"
    done
    assert_absent "$s/nobin/dpkg-deb" "meta tool missing: nobin dir has no dpkg-deb"
    write_runner_header "$s"
    cat >> "$s/run.sh" << 'EOF'
DISTRO_FAMILY=debian
rm -f "$SANDBOX/stub/dpkg-deb"
export PATH="$SANDBOX/stub:$SANDBOX/nobin"
rc=0
try_install_prebuilt_package || rc=$?
printf '%s\n' "$rc" > "$SANDBOX/fn.rc"
EOF
    run_try_prebuilt "$s"
    assert_eq "1" "$(cat "$s/fn.rc" 2> /dev/null || echo MISSING)" "meta tool missing: rc 1 (absent-clean disposition)"
    assert_contains "dpkg-deb is unavailable" "$(run_log "$s")" "meta tool missing: unavailable rejection logged"
    assert_not_contains "install_packages" "$(calls_log "$s")" "meta tool missing: deps NEVER installed"
    assert_not_contains "dpkg -i" "$(calls_log "$s")" "meta tool missing: manager NEVER called"
}

test_auto_remote_all_invalid_disposition() {
    # Every remote candidate downloads but has evil metadata name:
    # both are rejected and removed, then the query-only disposition
    # (absent preseed) returns rc 1 so auto falls back to source.
    setup_case_sandbox "pkg-remote-all-invalid"
    local s="$CASE_SANDBOX"
    write_runner_header "$s"
    cat >> "$s/run.sh" << 'EOF'
DISTRO_FAMILY=debian
RELEASE_REPO="example/repo"
RELEASE_TAG="latest"
PKG_BASE=1.94.10
export STUB_META_NAME=evil-libfprint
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

    assert_eq "0" "$(cat "$s/fn.rc" 2> /dev/null || echo MISSING)" "remote all-invalid: body rc 0 via source fallback (rc1 disposition)"
    assert_contains "libfprint-crfpmoc_1.94.10-2_amd64.deb" "$(calls_log "$s")" "remote all-invalid: -2 candidate downloaded"
    assert_contains "libfprint-crfpmoc_1.94.10-1_amd64.deb" "$(calls_log "$s")" "remote all-invalid: -1 candidate downloaded"
    local reject_count=0
    reject_count="$(grep -c "rejected on metadata validation" "$s/log.txt" || true)"
    assert_eq "3" "$reject_count" "remote all-invalid: all three candidates rejected on metadata"
    assert_contains "source" "$(cat "$s/body.log")" "remote all-invalid: source fallback invoked"
    assert_contains "pam" "$(cat "$s/body.log")" "remote all-invalid: PAM configuration invoked after fallback"
    assert_not_contains "dpkg -i" "$(calls_log "$s")" "remote all-invalid: manager NEVER called"
}

test_prebuilt_download_failure_rc1() {
    # Pure download failure for every remote candidate (curl rc 22)
    # with no preseeded package: the shared no-candidate disposition
    # snapshots (dpkg-query runs) and proves absent-clean => rc 1; no
    # metadata query, no deps, no manager. (Present/unknown snapshots
    # are covered by test_auto_download_unavailable_preserves_existing.)
    setup_case_sandbox "pkg-download-failure"
    local s="$CASE_SANDBOX"
    write_runner_header "$s"
    cat >> "$s/run.sh" << 'EOF'
DISTRO_FAMILY=debian
RELEASE_REPO="example/repo"
RELEASE_TAG="latest"
PKG_BASE=1.94.10
export STUB_CURL_RC=22
rc=0
try_install_prebuilt_package || rc=$?
printf '%s\n' "$rc" > "$SANDBOX/fn.rc"
EOF
    run_try_prebuilt "$s"

    assert_eq "1" "$(cat "$s/fn.rc" 2> /dev/null || echo MISSING)" "download failure: try rc 1 (not available, proven absent-clean)"
    assert_contains "not available from GitHub Releases" "$(run_log "$s")" "download failure: not-available logged"
    assert_contains "curl " "$(calls_log "$s")" "download failure: curl attempted"
    assert_contains "dpkg-query" "$(calls_log "$s")" "download failure: disposition snapshot query ran"
    assert_not_contains "dpkg-deb" "$(calls_log "$s")" "download failure: metadata NEVER queried"
    assert_not_contains "install_packages" "$(calls_log "$s")" "download failure: deps NEVER installed"
    assert_not_contains "dpkg -i" "$(calls_log "$s")" "download failure: manager NEVER called"
}

test_prebuilt_local_none_valid_no_curl() {
    # Local matches exist but none validate: disposition returns
    # BEFORE any remote download attempt (no curl call at all).
    setup_case_sandbox "pkg-local-none-valid"
    local s="$CASE_SANDBOX"
    setup_prebuilt_fixture "$s" deb
    write_runner_header "$s"
    cat >> "$s/run.sh" << 'EOF'
DISTRO_FAMILY=debian
RELEASE_REPO="example/repo"
RELEASE_TAG="latest"
PKG_BASE=1.94.10
export STUB_META_NAME=evil-libfprint
rc=0
try_install_prebuilt_package || rc=$?
printf '%s\n' "$rc" > "$SANDBOX/fn.rc"
EOF
    run_try_prebuilt "$s"

    assert_eq "1" "$(cat "$s/fn.rc" 2> /dev/null || echo MISSING)" "local none-valid: rc 1 (absent-clean disposition)"
    assert_contains "Rejected invalid local prebuilt candidate" "$(run_log "$s")" "local none-valid: rejection logged"
    assert_not_contains "curl " "$(calls_log "$s")" "local none-valid: curl NEVER attempted (no remote fall-through)"
    assert_not_contains "install_packages" "$(calls_log "$s")" "local none-valid: deps NEVER installed"
    assert_not_contains "dpkg -i" "$(calls_log "$s")" "local none-valid: manager NEVER called"
}

test_download_trap_term_exit143() {
    # TERM mirror of the INT trap test: the curl stub SIGTERMs the
    # snippet shell mid-download; the trap cleans the temp dir and
    # exits 143 without ever reaching the package manager.
    setup_case_sandbox "pkg-trap-term"
    local s="$CASE_SANDBOX"
    write_runner_header "$s"
    cat >> "$s/run.sh" << 'EOF'
DISTRO_FAMILY=debian
RELEASE_REPO="example/repo"
RELEASE_TAG="latest"
PKG_BASE=1.94.10
export STUB_CURL_SIGNAL=TERM
try_install_prebuilt_package
EOF
    local trap_rc=0
    timeout 20 env -u DRY_RUN -u CLEAN_LOCAL_LIBFPRINT bash "$s/run.sh" "$REPO_ROOT" "$s" \
        > "$s/run.stdout" 2>&1 || trap_rc=$?
    assert_eq "143" "$trap_rc" "trap TERM: snippet exit 143"
    assert_not_contains "dpkg -i" "$(calls_log "$s")" "trap TERM: manager NEVER called"
    local curl_target=""
    curl_target="$(cat "$s/curl-target.txt" 2> /dev/null || echo MISSING)"
    if [ "$curl_target" != "MISSING" ] && [ -n "$curl_target" ]; then
        assert_absent "$(dirname -- "$curl_target")" "trap TERM: download temp dir cleaned up"
    else
        fail "trap TERM: curl stub recorded its target (got: $curl_target)"
    fi
}

test_auto_preserved_healthy_old_suse() {
    # Suse symmetry of the R72-01 preserved cases: preseeded healthy
    # 1.94.10-1.fc42, -2 candidate fails unchanged via zypper => rc 3
    # preserved, NO zypper removal, no fallback/PAM.
    setup_case_sandbox "pkg-auto-preserved-suse"
    local s="$CASE_SANDBOX"
    setup_prebuilt_fixture "$s" rpm
    seed_rpm_pkg "$s" "libfprint-crfpmoc-1.94.10-1.fc42.x86_64"
    write_runner_header "$s"
    cat >> "$s/run.sh" << 'EOF'
DISTRO_FAMILY=suse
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

    assert_eq "1" "$(cat "$s/fn.rc" 2> /dev/null || echo MISSING)" "preserved suse: body rc 1 (rc3, no fallback)"
    assert_contains "zypper" "$(calls_log "$s")" "preserved suse: zypper install attempted"
    assert_not_contains "zypper --non-interactive remove" "$(calls_log "$s")" "preserved suse: NO zypper removal of the healthy old package"
    assert_eq "libfprint-crfpmoc-1.94.10-1.fc42.x86_64" "$(cat "$s/rpm.q" 2> /dev/null || echo MISSING)" "preserved suse: seed intact"
    assert_not_contains "source" "$(cat "$s/body.log")" "preserved suse: source build NEVER invoked"
    assert_not_contains "pam" "$(cat "$s/body.log")" "preserved suse: PAM configuration NEVER invoked"
    assert_contains "preserved" "$(run_log "$s")" "preserved suse: preserved guidance logged"
    assert_not_contains "absence verified" "$(run_log "$s")" "preserved suse: no verified-absence claim"
}

test_auto_rc2_cleanup_still_installed_fedora() {
    # Fedora rc2 symmetry (cleanup fails): absent snapshot, dnf
    # install records a WRONG version (partial mutation => rc 2),
    # dnf remove leaves it unchanged => cleanup rc 1 guidance, no
    # verified-absence claim, no fallback/PAM.
    setup_case_sandbox "pkg-auto-rc2-cleanup-fail-fedora"
    local s="$CASE_SANDBOX"
    setup_prebuilt_fixture "$s" rpm
    write_runner_header "$s"
    cat >> "$s/run.sh" << 'EOF'
DISTRO_FAMILY=fedora
export STUB_DNF_EFFECT=installed
export STUB_RPM_Q="libfprint-crfpmoc-1.94.10-1.fc42.x86_64"
export STUB_DNF_RC=0
export STUB_DNF_REMOVE_EFFECT=unchanged
export STUB_DNF_REMOVE_RC=1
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

    assert_eq "1" "$(cat "$s/fn.rc" 2> /dev/null || echo MISSING)" "fedora rc2 cleanup fails: body rc 1 (no fallback)"
    assert_contains "dnf --setopt=assumeyes=False --setopt=defaultyes=False --setopt=assumeno=False remove libfprint-crfpmoc" "$(calls_log "$s")" "fedora rc2 cleanup fails: removal attempted"
    assert_eq "libfprint-crfpmoc-1.94.10-1.fc42.x86_64" "$(cat "$s/rpm.q" 2> /dev/null || echo MISSING)" "fedora rc2 cleanup fails: partial package still present"
    assert_not_contains "absence verified" "$(run_log "$s")" "fedora rc2 cleanup fails: no verified-absence claim"
    assert_contains "still present" "$(run_log "$s")" "fedora rc2 cleanup fails: still-present guidance logged"
    assert_not_contains "source" "$(cat "$s/body.log")" "fedora rc2 cleanup fails: source build NEVER invoked"
    assert_not_contains "pam" "$(cat "$s/body.log")" "fedora rc2 cleanup fails: PAM configuration NEVER invoked"
}

test_auto_rc2_cleanup_still_installed_arch() {
    # Arch rc2 symmetry (cleanup fails): absent snapshot, pacman -U
    # records a WRONG version (partial mutation => rc 2), pacman -R
    # leaves it unchanged => cleanup rc 1 guidance, no verified
    # claim, no fallback/PAM.
    setup_case_sandbox "pkg-auto-rc2-cleanup-fail-arch"
    local s="$CASE_SANDBOX"
    setup_prebuilt_fixture "$s" arch
    write_runner_header "$s"
    cat >> "$s/run.sh" << 'EOF'
DISTRO_FAMILY=arch
export STUB_PACMAN_EFFECT=installed
export STUB_PACMAN_VERSION=1.94.10-1
export STUB_PACMAN_RC=0
export STUB_PACMAN_REMOVE_EFFECT=unchanged
export STUB_PACMAN_REMOVE_RC=1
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

    assert_eq "1" "$(cat "$s/fn.rc" 2> /dev/null || echo MISSING)" "arch rc2 cleanup fails: body rc 1 (no fallback)"
    assert_contains "pacman -R" "$(calls_log "$s")" "arch rc2 cleanup fails: removal attempted"
    assert_eq "libfprint-crfpmoc 1.94.10-1" "$(cat "$s/pacman.q" 2> /dev/null || echo MISSING)" "arch rc2 cleanup fails: partial package still present"
    assert_not_contains "absence verified" "$(run_log "$s")" "arch rc2 cleanup fails: no verified-absence claim"
    assert_contains "still present" "$(run_log "$s")" "arch rc2 cleanup fails: still-present guidance logged"
    assert_not_contains "source" "$(cat "$s/body.log")" "arch rc2 cleanup fails: source build NEVER invoked"
    assert_not_contains "pam" "$(cat "$s/body.log")" "arch rc2 cleanup fails: PAM configuration NEVER invoked"
}

test_auto_rc2_cleanup_removes_verified_fedora() {
    # Fedora cleanup-success symmetry of the deb absent+half case:
    # absent snapshot, wrong-version partial (rc 2), dnf remove
    # succeeds and the final query proves absent => verified-absence
    # guidance, no fallback/PAM.
    setup_case_sandbox "pkg-auto-rc2-cleanup-ok-fedora"
    local s="$CASE_SANDBOX"
    setup_prebuilt_fixture "$s" rpm
    write_runner_header "$s"
    cat >> "$s/run.sh" << 'EOF'
DISTRO_FAMILY=fedora
export STUB_DNF_EFFECT=installed
export STUB_RPM_Q="libfprint-crfpmoc-1.94.10-1.fc42.x86_64"
export STUB_DNF_RC=0
export STUB_DNF_REMOVE_EFFECT=removed
export STUB_DNF_REMOVE_RC=0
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

    assert_eq "1" "$(cat "$s/fn.rc" 2> /dev/null || echo MISSING)" "fedora rc2 cleanup ok: body rc 1 (no fallback)"
    assert_contains "dnf --setopt=assumeyes=False --setopt=defaultyes=False --setopt=assumeno=False remove libfprint-crfpmoc" "$(calls_log "$s")" "fedora rc2 cleanup ok: removal attempted"
    assert_absent "$s/rpm.q" "fedora rc2 cleanup ok: package files removed"
    assert_contains "absence verified" "$(run_log "$s")" "fedora rc2 cleanup ok: verified-absence guidance logged"
    assert_not_contains "source" "$(cat "$s/body.log")" "fedora rc2 cleanup ok: source build NEVER invoked"
    assert_not_contains "pam" "$(cat "$s/body.log")" "fedora rc2 cleanup ok: PAM configuration NEVER invoked"
    assert_not_contains "Prebuilt package installed successfully" "$(run_log "$s")" "fedora rc2 cleanup ok: no prebuilt success log"
}

test_cli_uninstall_clean_local_warns() {
    # G7b real-subprocess --uninstall warn coverage. Safety audit
    # (why DRY is provably no-write here, and non-dry is NEVER run):
    # run_manifest_operation returns before the manifest lock in
    # DRY_RUN; with an empty sandbox manifest dir rollback_component
    # finds no manifest file and returns 0 without loading anything;
    # manifest_add_entry and remove_group_membership are dry-run
    # loggers; _uninstall_fp_body's manager/udev/PAM/ldconfig steps
    # exist only in its non-dry branch (dry branch is log-only).
    # Hermetic FRESH-07 envs + LOG_FILE land in the sandbox; timeout
    # bounds any hang. Expected: warn-and-ignore text, rc 0, and still
    # no manifest file afterwards. Since #55 the empty manifest dir is
    # an ABSENT component for the ownership probe, so the uninstaller
    # is a logged no-op BEFORE any dry preview lines (no package
    # removal is previewed for a component this project never tracked).
    local cli_manifest_dir="$SANDBOX_ROOT/cli-uninstall-manifest" cli_backup_dir="$SANDBOX_ROOT/cli-uninstall-backups"
    mkdir -p "$cli_manifest_dir" "$cli_backup_dir"
    local cli_rc=0
    timeout 15 env -u CLEAN_LOCAL_LIBFPRINT -u FP_FORCE_SOURCE \
        CROS_ENABLEMENT_MANIFEST_DIR="$cli_manifest_dir" CROS_ENABLEMENT_BACKUP_DIR="$cli_backup_dir" \
        LOG_FILE="$SANDBOX_ROOT/cli.log" bash "$REPO_ROOT/fingerprint/install-fingerprint.sh" \
        --uninstall --clean-local-libfprint --dry-run > "$SANDBOX_ROOT/cli-uninstall-clean.out" 2>&1 || cli_rc=$?
    assert_eq "0" "$cli_rc" "CLI uninstall warn: rc 0 (dry-run warn-and-ignore)"
    assert_contains "--clean-local-libfprint only applies to a source install" \
        "$(cat "$SANDBOX_ROOT/cli-uninstall-clean.out")" "CLI uninstall warn: warn text logged"
    assert_contains "ACTION=uninstall" \
        "$(cat "$SANDBOX_ROOT/cli-uninstall-clean.out")" "CLI uninstall warn: warn names the uninstall action"
    assert_contains "Fingerprint component was not installed by this project; nothing to do" \
        "$(cat "$SANDBOX_ROOT/cli-uninstall-clean.out")" "CLI uninstall warn: absent-component no-op logged (#55 ownership gate)"
    assert_not_contains "Remove package libfprint-crfpmoc if present" \
        "$(cat "$SANDBOX_ROOT/cli-uninstall-clean.out")" "CLI uninstall warn: no package-removal preview for absent component"
    assert_absent "$cli_manifest_dir/install-manifest.json" "CLI uninstall warn: dry run wrote no manifest"
}

test_fp_plan_parsers_blank_and_token_edges() {
    # Final Review A parser edges (direct parser calls in the sandbox
    # copy): blank lines must NOT terminate the dnf/zypper sections
    # (a name after blank lines counts toward the section above),
    # a header-shaped line after the dnf Transaction Summary
    # rejects, and apt name tokens accept at most one colon with a
    # [A-Za-z0-9_-]+ arch. Positive controls pin that the same
    # shapes without the edge still accept.
    setup_case_sandbox "pkg-plan-parser-edges"
    local s="$CASE_SANDBOX"
    write_runner_header "$s"
    cat >> "$s/run.sh" << 'RUN_EOF'
: > "$SANDBOX/parser-results.txt"
record_result() {
    printf '%s rc=%s extra=%s\n' "$1" "$2" "${_FP_REMOVE_PLAN_EXTRA:-}" >> "$SANDBOX/parser-results.txt"
}
# dnf: extra name after a blank line under Removing: counts (and is
# named as extra), even though the summary count matches.
cat > "$SANDBOX/plan-dnf-blank.txt" << 'PLAN_EOF'
Package              Arch      Version              Repository           Size
Removing:
 libfprint-crfpmoc   x86_64    0:1.94.10-2.fc42     fedora               1.0 MiB

 fprintd             x86_64    0:1.94.10-1.fc42     fedora               2.0 MiB

Transaction Summary:
 Removing: 2 packages

Operation aborted by the user.
PLAN_EOF
plan_out="$(cat "$SANDBOX/plan-dnf-blank.txt")"
rc=0; _fp_plan_parse_dnf "$plan_out" dnf5 || rc=$?
record_result "dnf-blank-extra" "$rc"
# dnf positive control: blank line between header and sole target.
cat > "$SANDBOX/plan-dnf-blank-ok.txt" << 'PLAN_EOF'
Package              Arch      Version              Repository           Size
Removing:

 libfprint-crfpmoc   x86_64    0:1.94.10-2.fc42     fedora               1.0 MiB

Transaction Summary:
 Removing: 1 packages

Operation aborted by the user.
PLAN_EOF
plan_out="$(cat "$SANDBOX/plan-dnf-blank-ok.txt")"
rc=0; _fp_plan_parse_dnf "$plan_out" dnf5 || rc=$?
record_result "dnf-blank-ok" "$rc"
# dnf: a header-shaped line after the Transaction Summary rejects
# (post-summary unknown section), despite a matching summary count.
cat > "$SANDBOX/plan-dnf-postsummary.txt" << 'PLAN_EOF'
Package              Arch      Version              Repository           Size
Removing:
 libfprint-crfpmoc   x86_64    0:1.94.10-2.fc42     fedora               1.0 MiB

Transaction Summary:
 Removing: 1 packages
Frobbing:

Operation aborted by the user.
PLAN_EOF
plan_out="$(cat "$SANDBOX/plan-dnf-postsummary.txt")"
rc=0; _fp_plan_parse_dnf "$plan_out" dnf5 || rc=$?
record_result "dnf-postsummary-header" "$rc"
# zypper: extra name after a blank line under the REMOVED header
# counts toward the section and rejects by name.
cat > "$SANDBOX/plan-zypper-blank.txt" << 'PLAN_EOF'
The following package will be REMOVED:

  libfprint-crfpmoc

  fprintd
PLAN_EOF
plan_out="$(cat "$SANDBOX/plan-zypper-blank.txt")"
rc=0; _fp_plan_parse_zypper "$plan_out" || rc=$?
record_result "zypper-blank-extra" "$rc"
# zypper positive control: blank line between header and sole target.
cat > "$SANDBOX/plan-zypper-blank-ok.txt" << 'PLAN_EOF'
The following package will be REMOVED:

  libfprint-crfpmoc
PLAN_EOF
plan_out="$(cat "$SANDBOX/plan-zypper-blank-ok.txt")"
rc=0; _fp_plan_parse_zypper "$plan_out" || rc=$?
record_result "zypper-blank-ok" "$rc"
# apt: multi-colon header token rejects.
cat > "$SANDBOX/plan-apt-header-multicolon.txt" << 'PLAN_EOF'
The following packages will be REMOVED:
  libfprint-crfpmoc:amd64:extra
0 upgraded, 0 newly installed, 1 to remove and 0 not upgraded.
Remv libfprint-crfpmoc [1.94.10-2]
PLAN_EOF
plan_out="$(cat "$SANDBOX/plan-apt-header-multicolon.txt")"
rc=0; _fp_plan_parse_apt "$plan_out" || rc=$?
record_result "apt-header-multicolon" "$rc"
# apt: multi-colon Remv token rejects.
cat > "$SANDBOX/plan-apt-remv-multicolon.txt" << 'PLAN_EOF'
The following package will be REMOVED:
  libfprint-crfpmoc
0 upgraded, 0 newly installed, 1 to remove and 0 not upgraded.
Remv libfprint-crfpmoc:amd64:extra [1.94.10-2]
PLAN_EOF
plan_out="$(cat "$SANDBOX/plan-apt-remv-multicolon.txt")"
rc=0; _fp_plan_parse_apt "$plan_out" || rc=$?
record_result "apt-remv-multicolon" "$rc"
# apt positive control: single-colon name:arch tokens accept.
cat > "$SANDBOX/plan-apt-arch-ok.txt" << 'PLAN_EOF'
The following package will be REMOVED:
  libfprint-crfpmoc:amd64
0 upgraded, 0 newly installed, 1 to remove and 0 not upgraded.
Remv libfprint-crfpmoc:amd64 [1.94.10-2]
PLAN_EOF
plan_out="$(cat "$SANDBOX/plan-apt-arch-ok.txt")"
rc=0; _fp_plan_parse_apt "$plan_out" || rc=$?
record_result "apt-arch-ok" "$rc"
RUN_EOF
    run_snippet "$s"

    local results=""
    results="$(cat "$s/parser-results.txt" 2> /dev/null || echo MISSING)"
    assert_contains "dnf-blank-extra rc=1 extra=fprintd" "$results" "Final-A dnf blank-line: extra name after blank line counts and rejects by name"
    assert_contains "dnf-blank-ok rc=0" "$results" "Final-A dnf blank-line: sole target after blank line still accepts"
    assert_contains "dnf-postsummary-header rc=1" "$results" "Final-A dnf post-summary: header-shaped line after Transaction Summary rejects"
    assert_contains "zypper-blank-extra rc=1 extra=fprintd" "$results" "Final-A zypper blank-line: extra name after blank line counts and rejects by name"
    assert_contains "zypper-blank-ok rc=0" "$results" "Final-A zypper blank-line: sole target after blank line still accepts"
    assert_contains "apt-header-multicolon rc=1" "$results" "Final-A apt tokens: multi-colon header token rejects"
    assert_contains "apt-remv-multicolon rc=1" "$results" "Final-A apt tokens: multi-colon Remv token rejects"
    assert_contains "apt-arch-ok rc=0" "$results" "Final-A apt tokens: single-colon name:arch tokens still accept"
}

test_fp_plan_format_fixtures() {
    # Real-format fixtures (tests/fixtures/plan-formats/, provenance
    # in that directory's README): manager stdout captured from the
    # distro-matrix CI logs (run 49208071475), with only the stock
    # witness package renamed to the production target
    # libfprint-crfpmoc (see fixture README for the per-file edits).
    # Pins the parsers against observed grammar: apt's autoremove
    # advisory block plus a non-zero "not upgraded" count, dnf's
    # wide-spacing Removing summary, and zypper's "is going to be
    # REMOVED:" header with its size-change trailer. Collateral
    # fixtures must reject with the extra packages named in
    # _FP_REMOVE_PLAN_EXTRA; clean fixtures must accept.
    setup_case_sandbox "pkg-plan-format-fixtures"
    local s="$CASE_SANDBOX"
    write_runner_header "$s"
    cat >> "$s/run.sh" << 'RUN_EOF'
: > "$SANDBOX/parser-results.txt"
record_result() {
    printf '%s rc=%s extra=%s\n' "$1" "$2" "${_FP_REMOVE_PLAN_EXTRA:-}" >> "$SANDBOX/parser-results.txt"
}
plan_out="$(cat "$REPO_ROOT/tests/fixtures/plan-formats/apt-clean.txt")"
rc=0; _fp_plan_parse_apt "$plan_out" || rc=$?
record_result "apt-clean" "$rc"
plan_out="$(cat "$REPO_ROOT/tests/fixtures/plan-formats/apt-collateral.txt")"
rc=0; _fp_plan_parse_apt "$plan_out" || rc=$?
record_result "apt-collateral" "$rc"
plan_out="$(cat "$REPO_ROOT/tests/fixtures/plan-formats/dnf-clean.txt")"
rc=0; _fp_plan_parse_dnf "$plan_out" dnf5 || rc=$?
record_result "dnf-clean" "$rc"
plan_out="$(cat "$REPO_ROOT/tests/fixtures/plan-formats/dnf-collateral.txt")"
rc=0; _fp_plan_parse_dnf "$plan_out" dnf5 || rc=$?
record_result "dnf-collateral" "$rc"
plan_out="$(cat "$REPO_ROOT/tests/fixtures/plan-formats/zypper-clean.txt")"
rc=0; _fp_plan_parse_zypper "$plan_out" || rc=$?
record_result "zypper-clean" "$rc"
plan_out="$(cat "$REPO_ROOT/tests/fixtures/plan-formats/zypper-collateral.txt")"
rc=0; _fp_plan_parse_zypper "$plan_out" || rc=$?
record_result "zypper-collateral" "$rc"
RUN_EOF
    run_snippet "$s"

    local results=""
    results="$(cat "$s/parser-results.txt" 2> /dev/null || echo MISSING)"
    assert_contains "apt-clean rc=0" "$results" "fixtures apt: real advisory + 31-not-upgraded single-target plan accepts"
    assert_contains "apt-collateral rc=1 extra=fprintd" "$results" "fixtures apt: real collateral plan rejects naming fprintd"
    assert_contains "dnf-clean rc=0" "$results" "fixtures dnf: real-spacing single-target plan accepts"
    assert_contains "dnf-collateral rc=1 extra=fprintd json-glib libgudev libgusb libusb1 pixman polkit-libs" "$results" "fixtures dnf: real collateral plan rejects naming every extra"
    assert_contains "zypper-clean rc=0" "$results" "fixtures zypper: real going-to-be single-target plan with trailer accepts"
    assert_contains "zypper-collateral rc=1 extra=fprintd" "$results" "fixtures zypper: plural going-to-be collateral plan rejects naming fprintd"
}

test_cli_uninstall_dryrun_package_preview() {
    # C-MINOR2 CLI variant: a real --uninstall --dry-run subprocess with
    # a pre-seeded tracked manifest previews the package step from the
    # packages[] ownership record (owned+full identity -> "Remove ...",
    # owned+legacy identity -> would-retain refusal, tracked-only
    # -> "Leave ..."), rc 0, manifest bytes unchanged. Dry safety is
    # the same audit as test_cli_uninstall_clean_local_warns above:
    # run_manifest_operation and rollback_component return before any
    # lock/mutation in DRY_RUN, manifest_add_entry is a dry logger at
    # the (sandbox-irrelevant) seed path, and the new preview probe
    # (manifest_has_package) is read-only/lock-free manifest_load only.
    local variant cli_manifest_dir cli_backup_dir cli_out cli_log cli_mp before after cli_rc expected
    for variant in owned legacy tracked; do
        cli_manifest_dir="$SANDBOX_ROOT/cli-dry-preview-$variant-manifest"
        cli_backup_dir="$SANDBOX_ROOT/cli-dry-preview-$variant-backups"
        cli_out="$SANDBOX_ROOT/cli-dry-preview-$variant.out"
        cli_log="$SANDBOX_ROOT/cli-dry-preview-$variant.log"
        cli_mp="$cli_manifest_dir/install-manifest.json"
        mkdir -p "$cli_manifest_dir" "$cli_backup_dir"
        python3 - "$cli_mp" "$variant" "$SANDBOX_ROOT/cli-dry-preview-$variant/etc/fingerprint.conf" << 'PY'
import json, sys
mp, variant, target = sys.argv[1:4]
data = {"version": "2.0",
        "records": [{"target": target, "component": "fingerprint",
                     "was_existing": False}],
        "services": [], "groups": [], "packages": []}
if variant == "owned":
    # Full recorded identity: the Remove preview below stays valid.
    data["packages"].append({"name": "libfprint-crfpmoc",
                             "component": "fingerprint",
                             "evra": "1.94.10-2", "arch": "amd64"})
elif variant == "legacy":
    # Ownership record without evra/arch (pre-identity-tracking):
    # the preview must refuse (would retain) instead of promising
    # a removal the real run would gate on identity continuity.
    data["packages"].append({"name": "libfprint-crfpmoc",
                             "component": "fingerprint"})
json.dump(data, open(mp, "w"), indent=2)
PY
        before="$(python3 -c 'import sys; print(open(sys.argv[1],"rb").read().hex())' "$cli_mp")"
        cli_rc=0
        timeout 15 env -u CLEAN_LOCAL_LIBFPRINT -u FP_FORCE_SOURCE \
            CROS_ENABLEMENT_MANIFEST_DIR="$cli_manifest_dir" CROS_ENABLEMENT_BACKUP_DIR="$cli_backup_dir" \
            LOG_FILE="$cli_log" bash "$REPO_ROOT/fingerprint/install-fingerprint.sh" \
            --uninstall --dry-run > "$cli_out" 2>&1 || cli_rc=$?
        after="$(python3 -c 'import sys; print(open(sys.argv[1],"rb").read().hex())' "$cli_mp")"
        assert_eq "0" "$cli_rc" "CLI dry preview ($variant): rc 0"
        assert_eq "$before" "$after" "CLI dry preview ($variant): manifest bytes unchanged (dry run wrote nothing)"
        if [ "$variant" = "owned" ]; then
            expected='Remove package libfprint-crfpmoc (owned: packages[] ownership record present)'
        elif [ "$variant" = "legacy" ]; then
            expected='would retain: no complete recorded identity'
        else
            expected='Leave package libfprint-crfpmoc untouched (no packages[] ownership record; pre-existing or pre-tracking packages are not removed)'
        fi
        assert_contains "$expected" "$(cat "$cli_out")" "CLI dry preview ($variant): ownership-aware preview line"
        if [ "$variant" = "legacy" ]; then
            assert_not_contains 'Remove package libfprint-crfpmoc (owned: packages[] ownership record present)' \
                "$(cat "$cli_out")" "CLI dry preview (legacy): no removal promise for a legacy identity"
        fi
        assert_not_contains "Remove package libfprint-crfpmoc if present" \
            "$(cat "$cli_out")" "CLI dry preview ($variant): old unconditional preview gone"
    done
}

test_setup_dryrun_all_no_success_banner() {
    # N2/R4a-03 setup banner, STATIC fallback (safety first): a real
    # `setup.sh --all --dry-run` subprocess would spawn the keyboard,
    # audio and power child installers plus the hardware check under
    # this root test process; those children run outside this
    # harness's stub confinement (only manifest/backup dirs could be
    # sandboxed via FRESH-07 envs, not their other host paths/tools),
    # so any unguarded dry-path write would hit the real host.
    # Instead assert the gate directly in setup.sh: inside the `all`
    # case, the success line is reachable only from the post-dry-run
    # else branch, and the fingerprint child's own dry banner is
    # likewise gated (behaviorally covered by the dry-run tests).
    local setup_text=""
    setup_text="$(cat "$REPO_ROOT/setup.sh")"
    assert_contains 'log_dryrun "Dry-run preview complete; no setup was performed"' "$setup_text" "setup dry banner: dry-run gate line present"
    assert_contains 'log_success "All setup commands completed.' "$setup_text" "setup dry banner: success line present (else-gated, proven below)"
    assert_contains 'log_dryrun "Dry-run preview complete; no fingerprint setup was performed"' \
        "$(cat "$REPO_ROOT/fingerprint/install-fingerprint.sh")" "setup dry banner: fingerprint child dry banner gated"
    local gate_rc=0
    python3 - "$REPO_ROOT/setup.sh" << 'PY' || gate_rc=$?
import sys
text = open(sys.argv[1]).read()
dry = text.index('log_dryrun "Dry-run preview complete; no setup was performed"')
else_idx = text.index("else", dry)
success = text.index('log_success "All setup commands completed.')
sys.exit(0 if dry < else_idx < success else 1)
PY
    assert_eq "0" "$gate_rc" "setup dry banner: success statement gated in the post-dry else branch"
}

test_configure_service_and_pam_success_banner() {
    # PAM success chain: the real configure_service_and_pam with the
    # PAM helper stubbed to rc 0 must reach fprintd-list (stubbed,
    # rc 0) and the terminal success banner.
    setup_case_sandbox "pkg-pam-success"
    local s="$CASE_SANDBOX"
    setup_prebuilt_fixture "$s" deb
    write_runner_header "$s"
    cat >> "$s/run.sh" << 'EOF'
DISTRO_FAMILY=debian
export STUB_DPKG_RC=0
export STUB_DPKG_EFFECT=installed
export STUB_PKG_VERSION=1.94.10-2
check_dmi_board() { return 0; }
check_cros_fp_device() { return 0; }
configure_udev_and_sleep_hook() { printf 'udev\n' >> "$SANDBOX/body.log"; }
configure_pam_fingerprint() { printf 'pam\n' >> "$SANDBOX/body.log"; return 0; }
INSTALL_MODE=auto
rc=0
_install_fp_body || rc=$?
printf '%s\n' "$rc" > "$SANDBOX/fn.rc"
EOF
    run_snippet "$s"

    assert_eq "0" "$(cat "$s/fn.rc" 2> /dev/null || echo MISSING)" "pam success: body rc 0"
    assert_contains "pam" "$(cat "$s/body.log")" "pam success: PAM helper invoked"
    assert_contains "systemctl daemon-reload" "$(calls_log "$s")" "pam success: daemon-reload ran first"
    assert_contains "fprintd-list" "$(calls_log "$s")" "pam success: fprintd-list probe ran (stub success path)"
    assert_contains "Prebuilt package installed successfully" "$(run_log "$s")" "pam success: prebuilt success log"
    assert_contains "Fingerprint setup completed successfully" "$(cat "$s/run.stdout" 2> /dev/null || echo '')" "pam success: success banner present (stdout)"
}

# ---------------------------------------------------------------------------
# R2-P2 transaction-contract cases (R72-05 provenance, R72-06 dep failure,
# R72-10 download-unavailable disposition, R72-11 attempted-absent rc3)
# ---------------------------------------------------------------------------

test_prebuilt_deb_dep_transaction_establishes_desired_candidate_fails_rc3() {
    # R72-05 regression (deb): the dependency transaction itself records
    # the desired -2 package, then dpkg rejects the candidate pre-unpack
    # (rc 1, unchanged: post-dpkg D == pre-candidate P) and apt -f no-ops
    # rc 0. Final == desired is dependency-transaction provenance, NOT
    # candidate-applied evidence => try rc 3, no manifest record.
    setup_case_sandbox "pkg-deb-dep-desired"
    local s="$CASE_SANDBOX"
    setup_prebuilt_fixture "$s" deb
    seed_empty_manifest "$s"
    write_runner_header "$s"
    cat >> "$s/run.sh" << 'EOF'
DISTRO_FAMILY=debian
export STUB_DEP_EFFECT_DEB_VERSION=1.94.10-2
export STUB_INSTALL_PACKAGES_RC=0
export STUB_DPKG_RC=1
export STUB_DPKG_EFFECT=unchanged
export STUB_APT_EFFECT=unchanged
export STUB_APT_RC=0
rc=0
try_install_prebuilt_package || rc=$?
printf '%s\n' "$rc" > "$SANDBOX/fn.rc"
EOF
    run_try_prebuilt "$s"

    assert_eq "3" "$(cat "$s/fn.rc" 2> /dev/null || echo MISSING)" "deb dep-desired: try rc 3 (identity-not-applied)"
    assert_contains "install_packages" "$(calls_log "$s")" "deb dep-desired: dependency transaction ran"
    assert_contains "dpkg -i" "$(calls_log "$s")" "deb dep-desired: candidate dpkg attempted"
    assert_contains "apt-get install -f" "$(calls_log "$s")" "deb dep-desired: apt repair attempted"
    assert_contains "candidate not confirmed installed" "$(run_log "$s")" "deb dep-desired: candidate-not-confirmed logged"
    assert_contains "not claiming success" "$(run_log "$s")" "deb dep-desired: not-claiming-success logged"
    assert_no_package_record "$s" "deb dep-desired: no manifest package record added"
    assert_eq "install ok installed" "$(cat "$s/pkg.status" 2> /dev/null || echo MISSING)" "deb dep-desired: dep-effect status intact"
    assert_eq "1.94.10-2" "$(cat "$s/pkg.version" 2> /dev/null || echo MISSING)" "deb dep-desired: dep-effect version intact"
}

test_prebuilt_rpm_dep_transaction_establishes_desired_dnf_noop_rc3() {
    # R72-05 regression (rpm): the dependency transaction records the
    # desired package, then dnf no-ops rc 0 (already installed). Final
    # == pre-candidate P, so no candidate-applied evidence => rc 3.
    setup_case_sandbox "pkg-rpm-dep-desired"
    local s="$CASE_SANDBOX"
    setup_prebuilt_fixture "$s" rpm
    seed_empty_manifest "$s"
    write_runner_header "$s"
    cat >> "$s/run.sh" << 'EOF'
DISTRO_FAMILY=fedora
export STUB_DEP_EFFECT_RPM_Q=$'libfprint-crfpmoc\t(none)\t1.94.10\t2.fc42\tx86_64'
export STUB_INSTALL_PACKAGES_RC=0
export STUB_DNF_EFFECT=none
export STUB_DNF_RC=0
rc=0
try_install_prebuilt_package || rc=$?
printf '%s\n' "$rc" > "$SANDBOX/fn.rc"
EOF
    run_try_prebuilt "$s"

    assert_eq "3" "$(cat "$s/fn.rc" 2> /dev/null || echo MISSING)" "rpm dep-desired: try rc 3 (identity-not-applied)"
    assert_contains "install_packages" "$(calls_log "$s")" "rpm dep-desired: dependency transaction ran"
    assert_contains "dnf install" "$(calls_log "$s")" "rpm dep-desired: dnf attempted"
    assert_contains "candidate not confirmed installed" "$(run_log "$s")" "rpm dep-desired: candidate-not-confirmed logged"
    assert_contains "not claiming success" "$(run_log "$s")" "rpm dep-desired: not-claiming-success logged"
    assert_no_package_record "$s" "rpm dep-desired: no manifest package record added"
    assert_eq $'libfprint-crfpmoc\t(none)\t1.94.10\t2.fc42\tx86_64' "$(cat "$s/rpm.q" 2> /dev/null || echo MISSING)" "rpm dep-desired: dep-effect seed intact"
}

test_prebuilt_deb_apt_repair_positive_postdpkg_half_rc0() {
    # Positive control: dependency transaction records old -1 healthy
    # (P), dpkg partially unpacks the candidate then fails (post-dpkg D
    # half-configured -2 != P), apt -f genuinely repairs to installed
    # -2 rc 0 => applied evidence (apt rc 0 && D!=P && F==desired) =>
    # try rc 0. R73-01: NO ownership record — the package was not
    # candidate-introduced from absent-clean (P is present-healthy
    # -1, introduced by the dependency transaction), so row 2 succeeds
    # install-wise but the eligibility gate denies delete rights.
    setup_case_sandbox "pkg-deb-apt-repair-positive"
    local s="$CASE_SANDBOX"
    setup_prebuilt_fixture "$s" deb
    seed_empty_manifest "$s"
    write_runner_header "$s"
    cat >> "$s/run.sh" << 'EOF'
DISTRO_FAMILY=debian
export STUB_DEP_EFFECT_DEB_VERSION=1.94.10-1
export STUB_INSTALL_PACKAGES_RC=0
export STUB_DPKG_RC=1
export STUB_DPKG_EFFECT=half
export STUB_APT_EFFECT=installed
export STUB_APT_RC=0
rc=0
try_install_prebuilt_package || rc=$?
printf '%s\n' "$rc" > "$SANDBOX/fn.rc"
EOF
    run_try_prebuilt "$s"

    assert_eq "0" "$(cat "$s/fn.rc" 2> /dev/null || echo MISSING)" "deb apt repair positive: try rc 0 (genuine repair applied)"
    assert_contains "install_packages" "$(calls_log "$s")" "deb apt repair positive: dependency transaction ran"
    assert_contains "apt-get install -f" "$(calls_log "$s")" "deb apt repair positive: apt repair attempted"
    # Authorship proof for the row-2 branch is now the rc0 + repair
    # evidence above plus the R73-01 no-ownership warn (row 2 reached,
    # eligibility denied because P was present): previously this
    # asserted an unconditional packages[] entry, which R73-01 removed.
    assert_no_package_record "$s" "deb apt repair positive (R73-01): dep-introduced package gains no ownership record"
    assert_contains "no package-ownership record was added" "$(run_log "$s")" "deb apt repair positive (R73-01): no-ownership warn logged"
    assert_eq "install ok installed" "$(cat "$s/pkg.status" 2> /dev/null || echo MISSING)" "deb apt repair positive: repaired status installed"
    assert_eq "1.94.10-2" "$(cat "$s/pkg.version" 2> /dev/null || echo MISSING)" "deb apt repair positive: candidate version recorded"
}

test_prebuilt_dep_failure_after_dep_mutation_rc3() {
    # R72-06: the dependency transaction changes the custom package
    # (desired -2 via the dep-effect hook) and THEN fails (rc 1):
    # try rc 3 with dep-failed guidance naming snapshot vs post-dep
    # state, candidate never attempted, dep-effect version intact.
    setup_case_sandbox "pkg-dep-fail-after-mutation"
    local s="$CASE_SANDBOX"
    setup_prebuilt_fixture "$s" deb
    write_runner_header "$s"
    cat >> "$s/run.sh" << 'EOF'
DISTRO_FAMILY=debian
export STUB_DEP_EFFECT_DEB_VERSION=1.94.10-2
export STUB_INSTALL_PACKAGES_RC=1
rc=0
try_install_prebuilt_package || rc=$?
printf '%s\n' "$rc" > "$SANDBOX/fn.rc"
EOF
    run_try_prebuilt "$s"

    assert_eq "3" "$(cat "$s/fn.rc" 2> /dev/null || echo MISSING)" "dep fail after mutation: try rc 3 (dep-failed)"
    assert_contains "runtime dependency installation failed" "$(run_log "$s")" "dep fail after mutation: dep-failure refusal logged"
    assert_contains "snapshot absent-clean" "$(run_log "$s")" "dep fail after mutation: snapshot state logged"
    assert_contains "post-dependency present-healthy" "$(run_log "$s")" "dep fail after mutation: changed post-dep state logged"
    assert_not_contains "preserved unchanged" "$(run_log "$s")" "dep fail after mutation: no preserved-unchanged claim"
    assert_not_contains "dpkg -i" "$(calls_log "$s")" "dep fail after mutation: candidate install NEVER attempted"
    assert_eq "1.94.10-2" "$(cat "$s/pkg.version" 2> /dev/null || echo MISSING)" "dep fail after mutation: dep-effect version intact"
}

test_prebuilt_precand_unknown_rc3() {
    # R2-P2/R72-05: initial snapshot (call 1) absent-clean, deps succeed,
    # pre-candidate query (call 2) fails transiently => rc 3 BEFORE the
    # manager runs (cause precand-unknown); deps WERE attempted.
    setup_case_sandbox "pkg-precand-unknown"
    local s="$CASE_SANDBOX"
    setup_prebuilt_fixture "$s" deb
    write_runner_header "$s"
    cat >> "$s/run.sh" << 'EOF'
DISTRO_FAMILY=debian
export STUB_DPKG_QUERY_FAIL_ON_CALL=2
rc=0
try_install_prebuilt_package || rc=$?
printf '%s\n' "$rc" > "$SANDBOX/fn.rc"
EOF
    run_try_prebuilt "$s"

    assert_eq "3" "$(cat "$s/fn.rc" 2> /dev/null || echo MISSING)" "precand unknown: try rc 3 (fail closed pre-manager)"
    assert_contains "install_packages" "$(calls_log "$s")" "precand unknown: runtime deps WAS attempted"
    assert_not_contains "dpkg -i" "$(calls_log "$s")" "precand unknown: candidate install NEVER attempted"
    assert_not_contains "apt-get install -f" "$(calls_log "$s")" "precand unknown: no repair attempted"
    assert_contains "pre-candidate snapshot is unknown" "$(run_log "$s")" "precand unknown: precand refusal logged"
    assert_contains "precand-unknown" "$(run_log "$s")" "precand unknown: cause named in log"
}

test_prebuilt_deb_repair_fail_absent_stops() {
    # R72-11 (failed repair): dpkg fails unchanged and apt -f also fails
    # unchanged with the package absent-clean => attempted transaction
    # ending absent => try rc 3 row 5 direct, no cleanup removal call.
    setup_case_sandbox "pkg-deb-repair-fail-absent"
    local s="$CASE_SANDBOX"
    setup_prebuilt_fixture "$s" deb
    seed_empty_manifest "$s"
    write_runner_header "$s"
    cat >> "$s/run.sh" << 'EOF'
DISTRO_FAMILY=debian
export STUB_DPKG_RC=1
export STUB_DPKG_EFFECT=unchanged
export STUB_APT_EFFECT=unchanged
export STUB_APT_RC=1
rc=0
try_install_prebuilt_package || rc=$?
printf '%s\n' "$rc" > "$SANDBOX/fn.rc"
EOF
    run_try_prebuilt "$s"

    assert_eq "3" "$(cat "$s/fn.rc" 2> /dev/null || echo MISSING)" "deb repair fail absent: try rc 3 (attempted-absent, stops)"
    assert_contains "candidate transaction was attempted" "$(run_log "$s")" "deb repair fail absent: attempted-transaction refusal logged"
    assert_contains "apt-get install -f" "$(calls_log "$s")" "deb repair fail absent: apt repair attempted"
    assert_not_contains "remove libfprint-crfpmoc" "$(calls_log "$s")" "deb repair fail absent: NO cleanup removal attempted"
    assert_no_package_record "$s" "deb repair fail absent: no manifest package record added"
}

test_prebuilt_deb_dep_introduced_changed_no_cleanup_rc3() {
    # R72-15 Layer A: I absent-clean, the dependency transaction
    # introduces healthy -1 (P), then the candidate transaction
    # changes it to half-configured -2 (F != P, not absent-clean,
    # not desired) and apt repair fails unchanged. The partial
    # state is not demonstrably candidate-introduced, so try returns
    # rc 3 DIRECTLY (no rc-2 cleanup removal), body rc 1, no
    # source/PAM, no success banner, no absence-verified claim,
    # and the half-configured -2 files stay intact.
    setup_case_sandbox "pkg-deb-dep-introduced-changed"
    local s="$CASE_SANDBOX"
    setup_prebuilt_fixture "$s" deb
    write_runner_header "$s"
    cat >> "$s/run.sh" << 'EOF'
DISTRO_FAMILY=debian
export STUB_DEP_EFFECT_DEB_VERSION=1.94.10-1
export STUB_INSTALL_PACKAGES_RC=0
export STUB_DPKG_RC=1
export STUB_DPKG_EFFECT=half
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

    assert_eq "1" "$(cat "$s/fn.rc" 2> /dev/null || echo MISSING)" "R72-15 dep-introduced changed: body rc 1 (try rc3, no cleanup)"
    assert_contains "runtime dependency transaction introduced" "$(run_log "$s")" "R72-15 dep-introduced changed: dep-introduced refusal logged"
    assert_contains "no automatic removal" "$(run_log "$s")" "R72-15 dep-introduced changed: no-automatic-removal logged"
    assert_not_contains "remove libfprint-crfpmoc" "$(calls_log "$s")" "R72-15 dep-introduced changed: NO cleanup removal attempted"
    assert_eq "install ok half-configured" "$(cat "$s/pkg.status" 2> /dev/null || echo MISSING)" "R72-15 dep-introduced changed: half-configured status intact"
    assert_eq "1.94.10-2" "$(cat "$s/pkg.version" 2> /dev/null || echo MISSING)" "R72-15 dep-introduced changed: half-configured version intact"
    assert_not_contains "source" "$(cat "$s/body.log")" "R72-15 dep-introduced changed: source build NEVER invoked"
    assert_not_contains "pam" "$(cat "$s/body.log")" "R72-15 dep-introduced changed: PAM configuration NEVER invoked"
    assert_not_contains "Prebuilt package installed successfully" "$(run_log "$s")" "R72-15 dep-introduced changed: no prebuilt success log"
    assert_not_contains "Fingerprint setup completed successfully" "$(cat "$s/run.stdout" 2> /dev/null || echo '')" "R72-15 dep-introduced changed: no final success banner"
    assert_not_contains "absence verified" "$(run_log "$s")" "R72-15 dep-introduced changed: no verified-absence claim"
}

test_auto_absent_half_cleanup_requery_unknown_no_remove() {
    # R72-15 Layer B (entry re-query unknown): I and P absent-clean,
    # dpkg half-configures the candidate (rc 0, so no post-dpkg
    # query) => F half -2, try rc 2. dpkg-query call numbering:
    # 1=I snapshot, 2=P snapshot, 3=verify, 4=F post, 5=cleanup
    # entry. Failing call 5 makes cleanup's own fresh query unknown:
    # no removal is attempted (the old warn-and-proceed path is
    # gone), the half state stays intact, and the reporter logs
    # unknown-outcome guidance. No source/PAM.
    setup_case_sandbox "pkg-absent-half-cleanup-requery-unknown"
    local s="$CASE_SANDBOX"
    setup_prebuilt_fixture "$s" deb
    write_runner_header "$s"
    cat >> "$s/run.sh" << 'EOF'
DISTRO_FAMILY=debian
export STUB_DPKG_RC=0
export STUB_DPKG_EFFECT=half
export STUB_APT_REMOVE_EFFECT=removed
export STUB_APT_REMOVE_RC=0
export STUB_DPKG_QUERY_FAIL_ON_CALL=5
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

    assert_eq "1" "$(cat "$s/fn.rc" 2> /dev/null || echo MISSING)" "R72-15 cleanup requery unknown: body rc 1 (try rc2, cleanup rc3)"
    assert_not_contains "remove libfprint-crfpmoc" "$(calls_log "$s")" "R72-15 cleanup requery unknown: NO removal attempted on unknown entry query"
    assert_eq "install ok half-configured" "$(cat "$s/pkg.status" 2> /dev/null || echo MISSING)" "R72-15 cleanup requery unknown: half-configured status intact"
    assert_eq "1.94.10-2" "$(cat "$s/pkg.version" 2> /dev/null || echo MISSING)" "R72-15 cleanup requery unknown: half-configured version intact"
    assert_contains "state query is unknown; no removal will be attempted" "$(run_log "$s")" "R72-15 cleanup requery unknown: unknown-entry refusal logged"
    assert_contains "cleanup outcome is unknown" "$(run_log "$s")" "R72-15 cleanup requery unknown: unknown-outcome guidance logged"
    assert_not_contains "absence verified" "$(run_log "$s")" "R72-15 cleanup requery unknown: no verified-absence claim"
    assert_not_contains "source" "$(cat "$s/body.log")" "R72-15 cleanup requery unknown: source build NEVER invoked"
    assert_not_contains "pam" "$(cat "$s/body.log")" "R72-15 cleanup requery unknown: PAM configuration NEVER invoked"
    assert_not_contains "Prebuilt package installed successfully" "$(run_log "$s")" "R72-15 cleanup requery unknown: no prebuilt success log"
}

test_cleanup_config_files_noop_message() {
    setup_case_sandbox "cleanup-config-files-noop"
    local s="$CASE_SANDBOX"
    setup_prebuilt_fixture "$s" deb
    write_runner_header "$s"
    cat >> "$s/run.sh" << 'EOF'
DISTRO_FAMILY=debian
snapshot_prebuilt_package_state deb || true
printf 'deinstall ok config-files' > "$STUB_PKG_STATUS_FILE"
printf '1.94.10-1' > "$STUB_PKG_VERSION_FILE"
printf 'amd64' > "$STUB_PKG_ARCH_FILE"
report_failed_prebuilt_cleanup
EOF
    run_snippet "$s"
    assert_contains "Cleanup skipped: libfprint-crfpmoc is already removed (configuration files remain)" "$(run_log "$s")" "config files no-op: skip reason"
    assert_contains "the package was already removed (configuration files remain) at cleanup time" "$(run_log "$s")" "config files no-op: failure summary"
    assert_not_contains "config-files-only (absent)" "$(run_log "$s")" "config files no-op: no misleading absence claim"
    assert_not_contains "remove libfprint-crfpmoc" "$(calls_log "$s")" "config files no-op: no removal"
}

test_cleanup_direct_precand_and_identity_gates() {
    # R72-15 Layer B direct gates (pattern
    # test_cleanup_direct_preserved_and_absent_skip, whose preserved /
    # already-absent returns precede these gates and stay rc 2):
    # subcase A: P absent-clean but the fresh state (healthy -1)
    # differs from the recorded failed-candidate state F (dirty -2)
    # => cleanup rc 3, no removal. Subcase B: fresh state equals F
    # but P was present-healthy, so the partial state was not
    # candidate-introduced => cleanup rc 3, no removal.
    setup_case_sandbox "pkg-cleanup-direct-identity-gate"
    local s="$CASE_SANDBOX"
    setup_prebuilt_fixture "$s" deb
    # No seed: snapshot is truly absent-clean (R73-06: a config-files
    # remnant is config-files-only, which takes cleanup's preserved
    # branch before these Layer-B gates).
    write_runner_header "$s"
    cat >> "$s/run.sh" << 'EOF'
DISTRO_FAMILY=debian
snapshot_prebuilt_package_state deb || true
printf 'install ok installed' > "$STUB_PKG_STATUS_FILE"
printf '1.94.10-1' > "$STUB_PKG_VERSION_FILE"
printf 'amd64' > "$STUB_PKG_ARCH_FILE"
PREBUILT_PRECAND_CLASS="absent-clean"
PREBUILT_PRECAND_EVRA=""
PREBUILT_PRECAND_ARCH=""
PREBUILT_PRECAND_TAKEN=1
PREBUILT_POST_CLASS="present-dirty"
PREBUILT_POST_EVRA="1.94.10-2"
PREBUILT_POST_ARCH="amd64"
crc=0
cleanup_failed_prebuilt_package || crc=$?
printf '%s\n' "$crc" > "$SANDBOX/fn.rc"
EOF
    run_snippet "$s"

    assert_eq "3" "$(cat "$s/fn.rc" 2> /dev/null || echo MISSING)" "R72-15 cleanup identity gate: rc 3 (fresh state != recorded F)"
    assert_not_contains "remove libfprint-crfpmoc" "$(calls_log "$s")" "R72-15 cleanup identity gate: NO removal attempted"
    assert_eq "1.94.10-1" "$(cat "$s/pkg.version" 2> /dev/null || echo MISSING)" "R72-15 cleanup identity gate: fresh version intact"
    assert_contains "changed from the recorded failed-candidate state" "$(run_log "$s")" "R72-15 cleanup identity gate: identity refusal logged"

    setup_case_sandbox "pkg-cleanup-direct-precand-gate"
    s="$CASE_SANDBOX"
    setup_prebuilt_fixture "$s" deb
    # No seed: snapshot is truly absent-clean (see identity-gate note).
    write_runner_header "$s"
    cat >> "$s/run.sh" << 'EOF'
DISTRO_FAMILY=debian
snapshot_prebuilt_package_state deb || true
printf 'install ok half-configured' > "$STUB_PKG_STATUS_FILE"
printf '1.94.10-2' > "$STUB_PKG_VERSION_FILE"
printf 'amd64' > "$STUB_PKG_ARCH_FILE"
PREBUILT_PRECAND_CLASS="present-healthy"
PREBUILT_PRECAND_EVRA="1.94.10-1"
PREBUILT_PRECAND_ARCH="amd64"
PREBUILT_PRECAND_TAKEN=1
PREBUILT_POST_CLASS="present-dirty"
PREBUILT_POST_EVRA="1.94.10-2"
PREBUILT_POST_ARCH="amd64"
crc=0
cleanup_failed_prebuilt_package || crc=$?
printf '%s\n' "$crc" > "$SANDBOX/fn.rc"
EOF
    run_snippet "$s"

    assert_eq "3" "$(cat "$s/fn.rc" 2> /dev/null || echo MISSING)" "R72-15 cleanup precand gate: rc 3 (P not absent-clean, fresh == F)"
    assert_not_contains "remove libfprint-crfpmoc" "$(calls_log "$s")" "R72-15 cleanup precand gate: NO removal attempted"
    assert_eq "install ok half-configured" "$(cat "$s/pkg.status" 2> /dev/null || echo MISSING)" "R72-15 cleanup precand gate: half-configured status intact"
    assert_eq "1.94.10-2" "$(cat "$s/pkg.version" 2> /dev/null || echo MISSING)" "R72-15 cleanup precand gate: half-configured version intact"
    assert_contains "pre-candidate snapshot was not absent-clean" "$(run_log "$s")" "R72-15 cleanup precand gate: eligibility refusal logged"
    assert_contains "not demonstrably candidate-introduced" "$(run_log "$s")" "R72-15 cleanup precand gate: not-candidate-introduced logged"
}

test_prebuilt_deb_repair_postdpkg_absent_not_candidate_rc3() {
    # R72-05 (deb repair arm): P healthy -1 (dependency transaction),
    # dpkg fails and removes the package files (D absent-clean, so
    # dpkg unpacked no candidate bytes), apt -f then records the
    # desired -2 rc 0. D != P alone is not candidate-applied
    # evidence: D must be the exact candidate => try rc 3 row 3,
    # no manifest record, final desired files intact, no success.
    setup_case_sandbox "pkg-deb-repair-postdpkg-absent"
    local s="$CASE_SANDBOX"
    setup_prebuilt_fixture "$s" deb
    write_runner_header "$s"
    cat >> "$s/run.sh" << 'EOF'
DISTRO_FAMILY=debian
export STUB_DEP_EFFECT_DEB_VERSION=1.94.10-1
export STUB_INSTALL_PACKAGES_RC=0
export STUB_DPKG_RC=1
export STUB_DPKG_EFFECT=removed
export STUB_APT_EFFECT=installed
export STUB_APT_RC=0
rc=0
try_install_prebuilt_package || rc=$?
printf '%s\n' "$rc" > "$SANDBOX/fn.rc"
EOF
    run_try_prebuilt "$s"

    assert_eq "3" "$(cat "$s/fn.rc" 2> /dev/null || echo MISSING)" "R72-05 repair D absent: try rc 3 (identity-not-applied)"
    assert_contains "candidate not confirmed installed" "$(run_log "$s")" "R72-05 repair D absent: candidate-not-confirmed logged"
    assert_contains "not claiming success" "$(run_log "$s")" "R72-05 repair D absent: not-claiming-success logged"
    assert_contains "post-dpkg state that is not the exact candidate" "$(run_log "$s")" "R72-05 repair D absent: not-exact-candidate logged"
    assert_not_contains "package:libfprint-crfpmoc" "$(cat "$s/manifest/install-manifest.json" 2> /dev/null || echo '')" "R72-05 repair D absent: no manifest package record added"
    assert_not_contains "skipping manifest entry with non-absolute target: package:libfprint-crfpmoc" "$(run_log "$s")" "R72-05 repair D absent: manifest record call NEVER reached"
    assert_eq "install ok installed" "$(cat "$s/pkg.status" 2> /dev/null || echo MISSING)" "R72-05 repair D absent: apt-recorded status intact"
    assert_eq "1.94.10-2" "$(cat "$s/pkg.version" 2> /dev/null || echo MISSING)" "R72-05 repair D absent: apt-recorded version intact"
    assert_eq "amd64" "$(cat "$s/pkg.arch" 2> /dev/null || echo MISSING)" "R72-05 repair D absent: apt-recorded arch intact"
    assert_not_contains "Prebuilt package installed successfully" "$(run_log "$s")" "R72-05 repair D absent: no prebuilt success log"
    assert_not_contains "Fingerprint setup completed successfully" "$(cat "$s/run.stdout" 2> /dev/null || echo '')" "R72-05 repair D absent: no final success banner"
}

test_prebuilt_deb_repair_postdpkg_wrong_evra_not_candidate_rc3() {
    # R72-05 (deb repair arm): P healthy -1, dpkg fails leaving a
    # half-configured package at the WRONG EVRA (-9 via the decoupled
    # dpkg effect version; D != P but D is not the exact candidate),
    # apt -f then records the desired -2 rc 0 => try rc 3 row 3,
    # no manifest record, final desired files intact, no success.
    # Positive control (D half at -2) is
    # test_prebuilt_deb_apt_repair_positive_postdpkg_half_rc0.
    setup_case_sandbox "pkg-deb-repair-postdpkg-wrong-evra"
    local s="$CASE_SANDBOX"
    setup_prebuilt_fixture "$s" deb
    write_runner_header "$s"
    cat >> "$s/run.sh" << 'EOF'
DISTRO_FAMILY=debian
export STUB_DEP_EFFECT_DEB_VERSION=1.94.10-1
export STUB_INSTALL_PACKAGES_RC=0
export STUB_DPKG_RC=1
export STUB_DPKG_EFFECT=half
export STUB_DPKG_EFFECT_VERSION=1.94.10-9
export STUB_APT_EFFECT=installed
export STUB_APT_RC=0
rc=0
try_install_prebuilt_package || rc=$?
printf '%s\n' "$rc" > "$SANDBOX/fn.rc"
EOF
    run_try_prebuilt "$s"

    assert_eq "3" "$(cat "$s/fn.rc" 2> /dev/null || echo MISSING)" "R72-05 repair D wrong EVRA: try rc 3 (identity-not-applied)"
    assert_contains "candidate not confirmed installed" "$(run_log "$s")" "R72-05 repair D wrong EVRA: candidate-not-confirmed logged"
    assert_contains "not claiming success" "$(run_log "$s")" "R72-05 repair D wrong EVRA: not-claiming-success logged"
    assert_contains "post-dpkg state that is not the exact candidate" "$(run_log "$s")" "R72-05 repair D wrong EVRA: not-exact-candidate logged"
    assert_not_contains "package:libfprint-crfpmoc" "$(cat "$s/manifest/install-manifest.json" 2> /dev/null || echo '')" "R72-05 repair D wrong EVRA: no manifest package record added"
    assert_not_contains "skipping manifest entry with non-absolute target: package:libfprint-crfpmoc" "$(run_log "$s")" "R72-05 repair D wrong EVRA: manifest record call NEVER reached"
    assert_eq "install ok installed" "$(cat "$s/pkg.status" 2> /dev/null || echo MISSING)" "R72-05 repair D wrong EVRA: apt-recorded status intact"
    assert_eq "1.94.10-2" "$(cat "$s/pkg.version" 2> /dev/null || echo MISSING)" "R72-05 repair D wrong EVRA: apt-recorded version intact"
    assert_eq "amd64" "$(cat "$s/pkg.arch" 2> /dev/null || echo MISSING)" "R72-05 repair D wrong EVRA: apt-recorded arch intact"
    assert_not_contains "Prebuilt package installed successfully" "$(run_log "$s")" "R72-05 repair D wrong EVRA: no prebuilt success log"
    assert_not_contains "Fingerprint setup completed successfully" "$(cat "$s/run.stdout" 2> /dev/null || echo '')" "R72-05 repair D wrong EVRA: no final success banner"
}

test_prebuilt_deb_repair_postdpkg_wrong_arch_not_candidate_rc3() {
    # R72-05 (deb repair arm): P healthy -1, dpkg fails leaving a
    # half-configured -2 package at the WRONG arch (arm64 via the
    # decoupled dpkg effect arch; D != P but D is not the exact
    # candidate), apt -f then records the desired -2/amd64 rc 0 =>
    # try rc 3 row 3, no manifest record, final files intact.
    setup_case_sandbox "pkg-deb-repair-postdpkg-wrong-arch"
    local s="$CASE_SANDBOX"
    setup_prebuilt_fixture "$s" deb
    write_runner_header "$s"
    cat >> "$s/run.sh" << 'EOF'
DISTRO_FAMILY=debian
export STUB_DEP_EFFECT_DEB_VERSION=1.94.10-1
export STUB_INSTALL_PACKAGES_RC=0
export STUB_DPKG_RC=1
export STUB_DPKG_EFFECT=half
export STUB_DPKG_EFFECT_ARCH=arm64
export STUB_APT_EFFECT=installed
export STUB_APT_RC=0
rc=0
try_install_prebuilt_package || rc=$?
printf '%s\n' "$rc" > "$SANDBOX/fn.rc"
EOF
    run_try_prebuilt "$s"

    assert_eq "3" "$(cat "$s/fn.rc" 2> /dev/null || echo MISSING)" "R72-05 repair D wrong arch: try rc 3 (identity-not-applied)"
    assert_contains "candidate not confirmed installed" "$(run_log "$s")" "R72-05 repair D wrong arch: candidate-not-confirmed logged"
    assert_contains "not claiming success" "$(run_log "$s")" "R72-05 repair D wrong arch: not-claiming-success logged"
    assert_contains "post-dpkg state that is not the exact candidate" "$(run_log "$s")" "R72-05 repair D wrong arch: not-exact-candidate logged"
    assert_not_contains "package:libfprint-crfpmoc" "$(cat "$s/manifest/install-manifest.json" 2> /dev/null || echo '')" "R72-05 repair D wrong arch: no manifest package record added"
    assert_not_contains "skipping manifest entry with non-absolute target: package:libfprint-crfpmoc" "$(run_log "$s")" "R72-05 repair D wrong arch: manifest record call NEVER reached"
    assert_eq "install ok installed" "$(cat "$s/pkg.status" 2> /dev/null || echo MISSING)" "R72-05 repair D wrong arch: apt-recorded status intact"
    assert_eq "1.94.10-2" "$(cat "$s/pkg.version" 2> /dev/null || echo MISSING)" "R72-05 repair D wrong arch: apt-recorded version intact"
    assert_eq "amd64" "$(cat "$s/pkg.arch" 2> /dev/null || echo MISSING)" "R72-05 repair D wrong arch: apt-recorded arch intact"
    assert_not_contains "Prebuilt package installed successfully" "$(run_log "$s")" "R72-05 repair D wrong arch: no prebuilt success log"
    assert_not_contains "Fingerprint setup completed successfully" "$(cat "$s/run.stdout" 2> /dev/null || echo '')" "R72-05 repair D wrong arch: no final success banner"
}

test_auto_download_unavailable_preserves_existing() {
    # R72-10: pure download failure (curl rc 22 for every candidate) on
    # supported families must run the shared no-candidate disposition,
    # never plain rc 1 over an existing package: healthy/dirty present
    # => try rc 3 preserved (no source/PAM/remove, seed intact, state
    # query ran); unknown snapshot => rc 3 fail closed; proven absent
    # => rc 1 and auto source fallback (control subcase).
    local s=""

    # deb healthy -1 preseeded.
    setup_case_sandbox "pkg-dl-unavail-deb-healthy"
    s="$CASE_SANDBOX"
    seed_deb_pkg "$s" "install ok installed" "1.94.10-1" "amd64"
    write_runner_header "$s"
    cat >> "$s/run.sh" << 'EOF'
DISTRO_FAMILY=debian
RELEASE_REPO="example/repo"
RELEASE_TAG="latest"
PKG_BASE=1.94.10
export STUB_CURL_RC=22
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
    assert_eq "1" "$(cat "$s/fn.rc" 2> /dev/null || echo MISSING)" "dl unavail deb healthy: body rc 1 (try rc3 preserved, no fallback)"
    assert_contains "dpkg-query" "$(calls_log "$s")" "dl unavail deb healthy: disposition snapshot query ran"
    assert_not_contains "dpkg-deb" "$(calls_log "$s")" "dl unavail deb healthy: metadata NEVER queried (download failed)"
    assert_not_contains "install_packages" "$(calls_log "$s")" "dl unavail deb healthy: deps NEVER installed"
    assert_not_contains "dpkg -i" "$(calls_log "$s")" "dl unavail deb healthy: manager NEVER called"
    assert_not_contains "remove libfprint-crfpmoc" "$(calls_log "$s")" "dl unavail deb healthy: NO removal attempted"
    assert_eq "install ok installed" "$(cat "$s/pkg.status" 2> /dev/null || echo MISSING)" "dl unavail deb healthy: seed status intact"
    assert_eq "1.94.10-1" "$(cat "$s/pkg.version" 2> /dev/null || echo MISSING)" "dl unavail deb healthy: seed version intact"
    assert_not_contains "source" "$(cat "$s/body.log")" "dl unavail deb healthy: source build NEVER invoked"
    assert_not_contains "pam" "$(cat "$s/body.log")" "dl unavail deb healthy: PAM configuration NEVER invoked"
    assert_contains "preserved unchanged" "$(run_log "$s")" "dl unavail deb healthy: preserved guidance logged"
    assert_not_contains "Prebuilt package installed successfully" "$(run_log "$s")" "dl unavail deb healthy: no prebuilt success log"

    # deb dirty (half-configured) preseeded.
    setup_case_sandbox "pkg-dl-unavail-deb-dirty"
    s="$CASE_SANDBOX"
    seed_deb_pkg "$s" "install ok half-configured" "1.94.10-1" "amd64"
    write_runner_header "$s"
    cat >> "$s/run.sh" << 'EOF'
DISTRO_FAMILY=debian
RELEASE_REPO="example/repo"
RELEASE_TAG="latest"
PKG_BASE=1.94.10
export STUB_CURL_RC=22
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
    assert_eq "1" "$(cat "$s/fn.rc" 2> /dev/null || echo MISSING)" "dl unavail deb dirty: body rc 1 (try rc3, no fallback)"
    assert_contains "dpkg-query" "$(calls_log "$s")" "dl unavail deb dirty: disposition snapshot query ran"
    assert_not_contains "dpkg-deb" "$(calls_log "$s")" "dl unavail deb dirty: metadata NEVER queried"
    assert_not_contains "remove libfprint-crfpmoc" "$(calls_log "$s")" "dl unavail deb dirty: NO removal attempted"
    assert_eq "install ok half-configured" "$(cat "$s/pkg.status" 2> /dev/null || echo MISSING)" "dl unavail deb dirty: seed status intact"
    assert_eq "1.94.10-1" "$(cat "$s/pkg.version" 2> /dev/null || echo MISSING)" "dl unavail deb dirty: seed version intact"
    assert_not_contains "source" "$(cat "$s/body.log")" "dl unavail deb dirty: source build NEVER invoked"
    assert_not_contains "pam" "$(cat "$s/body.log")" "dl unavail deb dirty: PAM configuration NEVER invoked"

    # deb unknown snapshot (forced query error).
    setup_case_sandbox "pkg-dl-unavail-deb-unknown"
    s="$CASE_SANDBOX"
    seed_deb_pkg "$s" "install ok installed" "1.94.10-1" "amd64"
    write_runner_header "$s"
    cat >> "$s/run.sh" << 'EOF'
DISTRO_FAMILY=debian
RELEASE_REPO="example/repo"
RELEASE_TAG="latest"
PKG_BASE=1.94.10
export STUB_CURL_RC=22
export STUB_DPKG_QUERY_RC=2
export STUB_DPKG_QUERY_ERR="dpkg-query: error: unable to open the dpkg database (stub)"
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
    assert_eq "1" "$(cat "$s/fn.rc" 2> /dev/null || echo MISSING)" "dl unavail deb unknown: body rc 1 (try rc3 fail closed)"
    assert_contains "dpkg-query" "$(calls_log "$s")" "dl unavail deb unknown: disposition snapshot query ran"
    assert_not_contains "dpkg-deb" "$(calls_log "$s")" "dl unavail deb unknown: metadata NEVER queried"
    assert_not_contains "remove libfprint-crfpmoc" "$(calls_log "$s")" "dl unavail deb unknown: NO removal attempted"
    assert_contains "snapshot is unknown" "$(run_log "$s")" "dl unavail deb unknown: unknown-snapshot refusal logged"
    assert_eq "1.94.10-1" "$(cat "$s/pkg.version" 2> /dev/null || echo MISSING)" "dl unavail deb unknown: seed version intact"
    assert_not_contains "source" "$(cat "$s/body.log")" "dl unavail deb unknown: source build NEVER invoked"
    assert_not_contains "pam" "$(cat "$s/body.log")" "dl unavail deb unknown: PAM configuration NEVER invoked"

    # rpm fedora healthy preseeded.
    setup_case_sandbox "pkg-dl-unavail-rpm-healthy"
    s="$CASE_SANDBOX"
    seed_rpm_pkg "$s" "libfprint-crfpmoc-1.94.10-1.fc42.x86_64"
    write_runner_header "$s"
    cat >> "$s/run.sh" << 'EOF'
DISTRO_FAMILY=fedora
RELEASE_REPO="example/repo"
RELEASE_TAG="latest"
PKG_BASE=1.94.10
export STUB_CURL_RC=22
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
    assert_eq "1" "$(cat "$s/fn.rc" 2> /dev/null || echo MISSING)" "dl unavail rpm healthy: body rc 1 (try rc3 preserved, no fallback)"
    assert_contains "rpm -q" "$(calls_log "$s")" "dl unavail rpm healthy: disposition snapshot query ran"
    assert_not_contains "dnf install" "$(calls_log "$s")" "dl unavail rpm healthy: manager NEVER called"
    assert_not_contains "remove libfprint-crfpmoc" "$(calls_log "$s")" "dl unavail rpm healthy: NO removal attempted"
    assert_eq "libfprint-crfpmoc-1.94.10-1.fc42.x86_64" "$(cat "$s/rpm.q" 2> /dev/null || echo MISSING)" "dl unavail rpm healthy: seed intact"
    assert_not_contains "source" "$(cat "$s/body.log")" "dl unavail rpm healthy: source build NEVER invoked"
    assert_not_contains "pam" "$(cat "$s/body.log")" "dl unavail rpm healthy: PAM configuration NEVER invoked"
    assert_contains "preserved unchanged" "$(run_log "$s")" "dl unavail rpm healthy: preserved guidance logged"

    # rpm suse healthy preseeded.
    setup_case_sandbox "pkg-dl-unavail-suse-healthy"
    s="$CASE_SANDBOX"
    seed_rpm_pkg "$s" "libfprint-crfpmoc-1.94.10-1.fc42.x86_64"
    write_runner_header "$s"
    cat >> "$s/run.sh" << 'EOF'
DISTRO_FAMILY=suse
RELEASE_REPO="example/repo"
RELEASE_TAG="latest"
PKG_BASE=1.94.10
export STUB_CURL_RC=22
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
    assert_eq "1" "$(cat "$s/fn.rc" 2> /dev/null || echo MISSING)" "dl unavail suse healthy: body rc 1 (try rc3 preserved, no fallback)"
    assert_contains "rpm -q" "$(calls_log "$s")" "dl unavail suse healthy: disposition snapshot query ran"
    assert_not_contains "zypper" "$(calls_log "$s")" "dl unavail suse healthy: zypper NEVER called"
    assert_eq "libfprint-crfpmoc-1.94.10-1.fc42.x86_64" "$(cat "$s/rpm.q" 2> /dev/null || echo MISSING)" "dl unavail suse healthy: seed intact"
    assert_not_contains "source" "$(cat "$s/body.log")" "dl unavail suse healthy: source build NEVER invoked"
    assert_not_contains "pam" "$(cat "$s/body.log")" "dl unavail suse healthy: PAM configuration NEVER invoked"

    # arch healthy preseeded.
    setup_case_sandbox "pkg-dl-unavail-arch-healthy"
    s="$CASE_SANDBOX"
    seed_arch_pkg "$s" "1.94.10-1"
    write_runner_header "$s"
    cat >> "$s/run.sh" << 'EOF'
DISTRO_FAMILY=arch
RELEASE_REPO="example/repo"
RELEASE_TAG="latest"
PKG_BASE=1.94.10
export STUB_CURL_RC=22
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
    assert_eq "1" "$(cat "$s/fn.rc" 2> /dev/null || echo MISSING)" "dl unavail arch healthy: body rc 1 (try rc3 preserved, no fallback)"
    assert_contains "pacman -Qi libfprint-crfpmoc" "$(calls_log "$s")" "dl unavail arch healthy: disposition snapshot query ran"
    assert_not_contains "pacman -U" "$(calls_log "$s")" "dl unavail arch healthy: manager NEVER called"
    assert_not_contains "pacman -R" "$(calls_log "$s")" "dl unavail arch healthy: NO removal attempted"
    assert_eq "libfprint-crfpmoc 1.94.10-1" "$(cat "$s/pacman.q" 2> /dev/null || echo MISSING)" "dl unavail arch healthy: seed intact"
    assert_not_contains "source" "$(cat "$s/body.log")" "dl unavail arch healthy: source build NEVER invoked"
    assert_not_contains "pam" "$(cat "$s/body.log")" "dl unavail arch healthy: PAM configuration NEVER invoked"

    # absent control: no preseed, proven absent-clean => rc 1 fallback.
    setup_case_sandbox "pkg-dl-unavail-absent-control"
    s="$CASE_SANDBOX"
    write_runner_header "$s"
    cat >> "$s/run.sh" << 'EOF'
DISTRO_FAMILY=debian
RELEASE_REPO="example/repo"
RELEASE_TAG="latest"
PKG_BASE=1.94.10
export STUB_CURL_RC=22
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
    assert_eq "0" "$(cat "$s/fn.rc" 2> /dev/null || echo MISSING)" "dl unavail absent control: body rc 0 via source fallback (rc1 disposition)"
    assert_contains "dpkg-query" "$(calls_log "$s")" "dl unavail absent control: disposition snapshot query ran"
    assert_contains "curl " "$(calls_log "$s")" "dl unavail absent control: downloads attempted"
    assert_not_contains "dpkg -i" "$(calls_log "$s")" "dl unavail absent control: manager NEVER called"
    assert_contains "source" "$(cat "$s/body.log")" "dl unavail absent control: source fallback invoked"
    assert_contains "pam" "$(cat "$s/body.log")" "dl unavail absent control: PAM configuration invoked after fallback"
}

test_issue71_flat_and_lib64_conflicts() {
    setup_case_sandbox "issue71-local-paths"
    local s="$CASE_SANDBOX" path
    setup_source_fixture "$s" valid
    for path in lib/pkgconfig/libfprint-2.pc lib/girepository-1.0/FPrint-2.0.typelib \
        lib64/pkgconfig/libfprint-2.pc lib64/girepository-1.0/FPrint-2.0.typelib lib64/libfprint-2.so.2; do
        mkdir -p "$s/usrlocal/$(dirname "$path")"
        printf 'local artifact %s\n' "$path" > "$s/usrlocal/$path"
    done
    write_runner_header "$s"
    cat >> "$s/run.sh" << 'EOF'
export CRFPMOC_DIR="$SANDBOX/crfpmoc"
install_fp_from_source
EOF
    run_snippet "$s"
    assert_eq "1" "$(cat "$s/run.rc")" "issue71 paths: default refuses"
    assert_absent "$s/ninja-install.called" "issue71 paths: no install before consent"
    for path in lib/pkgconfig/libfprint-2.pc lib/girepository-1.0/FPrint-2.0.typelib \
        lib64/pkgconfig/libfprint-2.pc lib64/girepository-1.0/FPrint-2.0.typelib lib64/libfprint-2.so.2; do
        assert_present "$s/usrlocal/$path" "issue71 paths: preserved $path"
        assert_contains "$s/usrlocal/$path" "$(run_log "$s")" "issue71 paths: conflict listed $path"
    done
    write_runner_header "$s"
    append_optin_source_snippet "$s"
    run_snippet "$s"
    for path in lib/pkgconfig/libfprint-2.pc lib/girepository-1.0/FPrint-2.0.typelib \
        lib64/pkgconfig/libfprint-2.pc lib64/girepository-1.0/FPrint-2.0.typelib lib64/libfprint-2.so.2; do
        assert_absent "$s/usrlocal/$path" "issue71 paths: opt-in removed $path"
        if manifest_record_backup_ok "$s" "$s/usrlocal/$path"; then ok; else fail "issue71 paths: backup record $path"; fi
    done
}

test_issue71_lib64_alias_deduplicated() {
    setup_case_sandbox "issue71-lib64-alias"
    local s="$CASE_SANDBOX"
    mkdir -p "$s/usrlocal/lib/pkgconfig" "$s/usrlocal/lib/girepository-1.0"
    ln -s lib "$s/usrlocal/lib64"
    printf 'metadata\n' > "$s/usrlocal/lib/pkgconfig/libfprint-2.pc"
    printf 'type\n' > "$s/usrlocal/lib/girepository-1.0/FPrint-2.0.typelib"
    printf 'library\n' > "$s/usrlocal/lib/libfprint-2.so.2.0"
    ln -s libfprint-2.so.2.0 "$s/usrlocal/lib/libfprint-2.so.2"
    write_runner_header "$s"
    cat >> "$s/run.sh" << 'EOF'
CLEAN_LOCAL_LIBFPRINT=1
preflight_local_libfprint_conflicts
printf '%s\n' "${LOCAL_LIBFPRINT_CONFLICTS[@]}" > "$SANDBOX/conflicts"
EOF
    run_snippet "$s"
    assert_eq "0" "$(cat "$s/run.rc")" "issue71 alias: preflight succeeds"
    assert_eq "4" "$(wc -l < "$s/conflicts" | tr -d ' ')" "issue71 alias: each artifact once including both sonames"
    assert_not_contains "$s/usrlocal/lib64/" "$(cat "$s/conflicts")" "issue71 alias: duplicate alias paths omitted"
    assert_contains "$s/usrlocal/lib/libfprint-2.so.2" "$(cat "$s/conflicts")" "issue71 alias: soname symlink retained"
    assert_contains "$s/usrlocal/lib/libfprint-2.so.2.0" "$(cat "$s/conflicts")" "issue71 alias: library retained"
}

test_issue71_lib64_alias_control_character() {
    setup_case_sandbox "issue71-lib64-newline"
    local s="$CASE_SANDBOX" target=$'lib\n'
    mkdir -p "$s/usrlocal/lib" "$s/usrlocal/$target"
    ln -s "$target" "$s/usrlocal/lib64"
    printf 'FIRST\n' > "$s/usrlocal/lib/libfprint-2.so"
    printf 'SECOND\n' > "$s/usrlocal/lib64/libfprint-2.so"
    write_runner_header "$s"
    cat >> "$s/run.sh" << 'EOF'
CLEAN_LOCAL_LIBFPRINT=1
preflight_local_libfprint_conflicts
EOF
    run_snippet "$s"
    assert_eq "1" "$(cat "$s/run.rc")" "issue71 alias: reject ambiguous canonical parent"
    assert_contains "canonical parent contains control characters" "$(run_log "$s")" "issue71 alias: trailing newline detected"
}

test_issue71_tempdir_failure() {
    setup_case_sandbox "issue71-mktemp-failure"
    local s="$CASE_SANDBOX"
    write_runner_header "$s"
    cat >> "$s/run.sh" << 'EOF'
DISTRO_FAMILY=debian
RELEASE_REPO=example/repo
RELEASE_TAG=latest
PKG_BASE=1.94.10
mktemp() { if [ "$*" = '-d -t crfpmoc-pkg-XXXXXX' ]; then return 1; fi; command mktemp "$@"; }
rc=0
try_install_prebuilt_package || rc=$?
printf '%s\n' "$rc" > "$SANDBOX/fn.rc"
printf '%s\n' "$PREBUILT_FAILURE_CAUSE" > "$SANDBOX/cause"
EOF
    run_try_prebuilt "$s"
    assert_eq "3" "$(cat "$s/fn.rc")" "issue71 mktemp: rc 3"
    assert_eq "download-dir-failed" "$(cat "$s/cause")" "issue71 mktemp: specific cause"
    assert_contains "Failed to create a secure temporary download directory" "$(run_log "$s")" "issue71 mktemp: error logged"
    assert_not_contains "curl " "$(calls_log "$s")" "issue71 mktemp: no curl"
    assert_not_contains "wget " "$(calls_log "$s")" "issue71 mktemp: no wget"
}

test_issue71_tempdir_body_failure() {
    local mode outcome s label forbidden
    for mode in auto prebuilt; do
        for outcome in failed file symlink; do
            label="issue71-mktemp-$mode-$outcome"
            setup_case_sandbox "$label"
            s="$CASE_SANDBOX"
            touch "$s/invalid-file"
            ln -s "$s" "$s/invalid-symlink"
            write_runner_header "$s"
            printf 'INSTALL_MODE=%s\noutcome=%s\n' "$mode" "$outcome" >> "$s/run.sh"
            cat >> "$s/run.sh" << 'EOF'
DISTRO_FAMILY=debian
ROOT_DIR="$SANDBOX"
RELEASE_REPO=example/repo
RELEASE_TAG=latest
check_dmi_board() { return 0; }
check_cros_fp_device() { return 0; }
configure_udev_and_sleep_hook() { echo udev >> "$SANDBOX/body.log"; }
configure_service_and_pam() { echo pam >> "$SANDBOX/body.log"; }
install_fp_from_source() { echo source >> "$SANDBOX/body.log"; }
cleanup_failed_prebuilt_package() { echo cleanup >> "$SANDBOX/body.log"; }
mktemp() {
    if [ "$*" = '-d -t crfpmoc-pkg-XXXXXX' ]; then
        [ "$outcome" != failed ] || return 1
        printf '%s\n' "$SANDBOX/invalid-$outcome"
    else
        command mktemp "$@"
    fi
}
rm() {
    if [ "$1" = -rf ]; then echo rm >> "$SANDBOX/body.log"; return 1; fi
    command rm "$@"
}
rc=0
_install_fp_body || rc=$?
printf '%s\n' "$rc" > "$SANDBOX/fn.rc"
EOF
            run_snippet "$s"
            assert_eq "1" "$(cat "$s/fn.rc")" "$label: caller failure"
            assert_contains "Remote prebuilt install stopped (rc=3)" "$(run_log "$s")" "$label: download failure guidance"
            assert_contains "seed ownership record, udev rules and sleep hook may remain" "$(run_log "$s")" "$label: prior changes explained"
            assert_contains "created the plugdev group or added the user to it" "$(run_log "$s")" "$label: prior group changes explained"
            assert_contains "./install-fingerprint.sh --uninstall" "$(run_log "$s")" "$label: rollback guidance"
            assert_eq "udev" "$(cat "$s/body.log")" "$label: no cleanup, recursive removal, fallback or PAM"
            for forbidden in "curl " "wget " install_packages "dpkg -i" apt-get; do
                assert_not_contains "$forbidden" "$(calls_log "$s")" "$label: no $forbidden"
            done
        done
    done
}

test_issue71_suse_success() {
    setup_case_sandbox "issue71-suse-success"
    local s="$CASE_SANDBOX"
    setup_prebuilt_fixture "$s" rpm
    write_runner_header "$s"
    cat >> "$s/run.sh" << 'EOF'
DISTRO_FAMILY=suse
export STUB_DNF_EFFECT=installed
export STUB_RPM_Q=libfprint-crfpmoc-1.94.10-2.fc42.x86_64
rc=0
try_install_prebuilt_package || rc=$?
printf '%s\n' "$rc" > "$SANDBOX/fn.rc"
EOF
    run_try_prebuilt "$s"
    assert_eq "0" "$(cat "$s/fn.rc")" "issue71 suse: success rc"
    assert_contains "zypper --non-interactive install" "$(calls_log "$s")" "issue71 suse: install invoked"
    if manifest_package_record_ok "$s"; then ok; else fail "issue71 suse: package ownership"; fi
}

test_issue71_suse_cleanup() {
    # SUSE cleanup-success symmetry of the deb absent+half case:
    # absent snapshot, wrong-version partial (rc 2), zypper remove
    # succeeds and the final query proves absent => verified-absence
    # guidance, no fallback/PAM.
    setup_case_sandbox "issue71-suse-cleanup"
    local s="$CASE_SANDBOX"
    setup_prebuilt_fixture "$s" rpm
    write_runner_header "$s"
    cat >> "$s/run.sh" << 'EOF'
DISTRO_FAMILY=suse
export STUB_DNF_EFFECT=installed
export STUB_RPM_Q="libfprint-crfpmoc-1.94.10-1.fc42.x86_64"
export STUB_DNF_RC=0
export STUB_DNF_REMOVE_EFFECT=removed
export STUB_DNF_REMOVE_RC=0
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

    assert_eq "1" "$(cat "$s/fn.rc" 2> /dev/null || echo MISSING)" "suse rc2 cleanup ok: body rc 1 (no fallback)"
    assert_contains "zypper remove libfprint-crfpmoc" "$(calls_log "$s")" "suse rc2 cleanup ok: removal attempted"
    assert_absent "$s/rpm.q" "suse rc2 cleanup ok: package files removed"
    assert_contains "absence verified" "$(run_log "$s")" "suse rc2 cleanup ok: verified-absence guidance logged"
    assert_not_contains "source" "$(cat "$s/body.log")" "suse rc2 cleanup ok: source build NEVER invoked"
    assert_not_contains "pam" "$(cat "$s/body.log")" "suse rc2 cleanup ok: PAM configuration NEVER invoked"
    assert_not_contains "Prebuilt package installed successfully" "$(run_log "$s")" "suse rc2 cleanup ok: no prebuilt success log"
}

test_issue71_arch_cleanup_success() {
    # Arch rc2 cleanup success: absent snapshot, pacman -U
    # records a WRONG version (partial mutation => rc 2), pacman -R
    # removes it => verified absence, no
    # fallback/PAM.
    setup_case_sandbox "issue71-arch-cleanup-success"
    local s="$CASE_SANDBOX"
    setup_prebuilt_fixture "$s" arch
    write_runner_header "$s"
    cat >> "$s/run.sh" << 'EOF'
DISTRO_FAMILY=arch
export STUB_PACMAN_EFFECT=installed
export STUB_PACMAN_VERSION=1.94.10-1
export STUB_PACMAN_RC=0
export STUB_PACMAN_REMOVE_EFFECT=removed
export STUB_PACMAN_REMOVE_RC=0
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

    assert_eq "1" "$(cat "$s/fn.rc" 2> /dev/null || echo MISSING)" "arch rc2 cleanup succeeds: body rc 1 (no fallback)"
    assert_contains "pacman -R" "$(calls_log "$s")" "arch rc2 cleanup succeeds: removal attempted"
    assert_absent "$s/pacman.q" "arch cleanup: package removed"
    assert_contains "absence verified" "$(run_log "$s")" "arch rc2 cleanup succeeds: verified-absence guidance logged"
    assert_not_contains "source" "$(cat "$s/body.log")" "arch rc2 cleanup succeeds: source build NEVER invoked"
    assert_not_contains "pam" "$(cat "$s/body.log")" "arch rc2 cleanup succeeds: PAM configuration NEVER invoked"
}

test_issue71_suse_cleanup_failure() {
    # SUSE rc2 symmetry (cleanup fails): absent snapshot, zypper
    # install records a WRONG version (partial mutation => rc 2),
    # zypper remove leaves it unchanged => cleanup rc 1 guidance, no
    # verified-absence claim, no fallback/PAM.
    setup_case_sandbox "issue71-suse-cleanup-failure"
    local s="$CASE_SANDBOX"
    setup_prebuilt_fixture "$s" rpm
    write_runner_header "$s"
    cat >> "$s/run.sh" << 'EOF'
DISTRO_FAMILY=suse
export STUB_DNF_EFFECT=installed
export STUB_RPM_Q="libfprint-crfpmoc-1.94.10-1.fc42.x86_64"
export STUB_DNF_RC=0
export STUB_DNF_REMOVE_EFFECT=unchanged
export STUB_DNF_REMOVE_RC=1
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

    assert_eq "1" "$(cat "$s/fn.rc" 2> /dev/null || echo MISSING)" "suse rc2 cleanup fails: body rc 1 (no fallback)"
    assert_contains "zypper remove libfprint-crfpmoc" "$(calls_log "$s")" "suse rc2 cleanup fails: removal attempted"
    assert_eq "libfprint-crfpmoc-1.94.10-1.fc42.x86_64" "$(cat "$s/rpm.q" 2> /dev/null || echo MISSING)" "suse rc2 cleanup fails: partial package still present"
    assert_not_contains "absence verified" "$(run_log "$s")" "suse rc2 cleanup fails: no verified-absence claim"
    assert_contains "still present" "$(run_log "$s")" "suse rc2 cleanup fails: still-present guidance logged"
    assert_not_contains "source" "$(cat "$s/body.log")" "suse rc2 cleanup fails: source build NEVER invoked"
    assert_not_contains "pam" "$(cat "$s/body.log")" "suse rc2 cleanup fails: PAM configuration NEVER invoked"
}

test_issue71_deb_cleanup_query_allowlist() {
    local state expected s idx=0
    for state in 'purge ok not-installed' 'deinstall ok config-files' 'deinstall ok not-installed' \
        'unknown ok not-installed' 'purge ok config-files' 'unknown ok config-files'; do
        idx=$((idx + 1))
        setup_case_sandbox "issue71-deb-query-$idx"
        s="$CASE_SANDBOX"
        seed_deb_pkg "$s" "$state" "1.94.10-2" amd64
        write_runner_header "$s"
        cat >> "$s/run.sh" << 'EOF'
rc=0
query_prebuilt_package_state deb cleanup || rc=$?
printf '%s\n' "$rc" > "$SANDBOX/fn.rc"
EOF
        run_snippet "$s"
        case "$state" in
            'purge ok not-installed' | 'deinstall ok config-files') expected=1 ;;
            *) expected=2 ;;
        esac
        assert_eq "$expected" "$(cat "$s/fn.rc")" "issue71 fresh cleanup query $state"
    done
    setup_case_sandbox "issue71-deb-query-no-record"
    s="$CASE_SANDBOX"
    write_runner_header "$s"
    cat >> "$s/run.sh" << 'EOF'
rc=0
query_prebuilt_package_state deb cleanup || rc=$?
printf '%s\n' "$rc" > "$SANDBOX/fn.rc"
EOF
    run_snippet "$s"
    assert_eq "1" "$(cat "$s/fn.rc")" "issue71 fresh cleanup query: missing record is absent"
}

test_issue71_deb_cleanup_ambiguous_snapshot() {
    local state s
    for state in 'deinstall ok not-installed' 'purge ok config-files'; do
        setup_case_sandbox "issue71-deb-ambiguous-${state##* }"
        s="$CASE_SANDBOX"
        seed_deb_pkg "$s" "$state" "1.94.10-2" amd64
        write_runner_header "$s"
        cat >> "$s/run.sh" << 'EOF'
rc=0
snapshot_prebuilt_package_state deb || rc=$?
printf '%s\n' "$rc" > "$SANDBOX/snap.rc"
rc=0
cleanup_failed_prebuilt_package deb || rc=$?
printf '%s\n' "$rc" > "$SANDBOX/fn.rc"
EOF
        run_snippet "$s"
        assert_eq "1" "$(cat "$s/snap.rc")" "$state: general snapshot sees no binaries"
        assert_eq "3" "$(cat "$s/fn.rc")" "$state: cleanup requires manual review even if unchanged"
        assert_contains "Cannot verify cleanup" "$(run_log "$s")" "$state: no claim of clean state"
        assert_not_contains "remove libfprint-crfpmoc" "$(calls_log "$s")" "$state: no removal"
    done
}

test_issue71_deb_cleanup_state_allowlist() {
    local state s idx=0 remove_rc
    for state in 'purge ok not-installed' 'deinstall ok config-files' 'deinstall ok not-installed' \
        'unknown ok not-installed' 'purge ok config-files' 'unknown ok config-files' 'deinstall ok config-files:failed'; do
        remove_rc=0
        if [[ "$state" == *:failed ]]; then
            state="${state%:failed}"
            remove_rc=1
        fi
        idx=$((idx + 1))
        setup_case_sandbox "issue71-deb-cleanup-$idx"
        s="$CASE_SANDBOX"
        setup_prebuilt_fixture "$s" deb
        write_runner_header "$s"
        printf 'export STUB_APT_REMOVE_STATUS=%q STUB_APT_REMOVE_RC=%s\n' "$state" "$remove_rc" >> "$s/run.sh"
        cat >> "$s/run.sh" << 'EOF'
DISTRO_FAMILY=debian
export STUB_DPKG_EFFECT=half STUB_APT_REMOVE_EFFECT=config-files
check_dmi_board() { return 0; }
check_cros_fp_device() { return 0; }
configure_udev_and_sleep_hook() { return 0; }
configure_service_and_pam() { return 0; }
INSTALL_MODE=auto
rc=0
_install_fp_body || rc=$?
printf '%s\n' "$rc" > "$SANDBOX/fn.rc"
EOF
        run_snippet "$s"
        assert_eq "1" "$(cat "$s/fn.rc")" "issue71 cleanup $state: overall install failed"
        assert_contains "remove libfprint-crfpmoc" "$(calls_log "$s")" "issue71 cleanup $state: removal attempted"
        case "$state" in
            'deinstall ok config-files')
                assert_not_contains "absence verified" "$(run_log "$s")" "config files: no full absence claim"
                assert_contains "binaries were removed, but configuration files remain" "$(run_log "$s")" "config files: accurate summary"
                if [ "$remove_rc" = 1 ]; then
                    assert_contains "removal command failed (rc=1)" "$(run_log "$s")" "config files: removal error retained"
                    assert_contains "inspect/repair manually" "$(run_log "$s")" "config files: rc4 manual guidance"
                else
                    assert_contains "re-run with --source explicitly" "$(run_log "$s")" "config files: rc0 guidance"
                fi
                ;;
            'purge ok not-installed')
                assert_contains "absence verified" "$(run_log "$s")" "issue71 cleanup $state: clean state verified"
                ;;
            *)
                assert_not_contains "absence verified" "$(run_log "$s")" "issue71 cleanup $state: no verified absence"
                assert_contains "no clean state was verified" "$(run_log "$s")" "issue71 cleanup $state: unknown outcome explained"
                ;;
        esac
    done
}

# ---------------------------------------------------------------------------
# Run
# ---------------------------------------------------------------------------

test_issue71_flat_and_lib64_conflicts
test_issue71_lib64_alias_deduplicated
test_issue71_lib64_alias_control_character
test_issue71_tempdir_failure
test_issue71_tempdir_body_failure
test_issue71_deb_cleanup_ambiguous_snapshot
test_issue71_suse_success
test_issue71_suse_cleanup
test_issue71_suse_cleanup_failure
test_issue71_arch_cleanup_success
test_issue71_deb_cleanup_state_allowlist
test_issue71_deb_cleanup_query_allowlist
test_source_refuses_without_optin
test_source_optin_ninja_failure_rollback_restores
test_source_optin_happy
test_source_no_conflicts_proceeds
test_source_invalid_plan_blocks_everything
test_source_driver_sync_failure
test_source_backup_failure_blocks_removal
test_source_removal_failure_blocks_ninja
test_source_tracked_conflict_missing_bound_backup_refuses
test_source_outside_symlink_conflict_refuses
test_source_guard_legacy_zero_refuses
test_source_guard_legacy_two_refuses
test_source_guard_legacy_one_proceeds_rollback_restores
test_source_guard_bound_suffix_mismatch_refuses
test_source_guard_bound_wrong_base_refuses
test_source_guard_bound_parent_symlink_escape_refuses
test_source_guard_was_existing_false_refuses
test_source_guard_duplicate_records_refuse
test_source_guard_other_component_only_refuses
test_source_guard_valid_bound_first_wins_rollback_restores_original
test_source_guard_invalid_manifest_refuses
test_source_parent_symlink_external_so_refuses
test_source_parent_symlink_external_headers_refuses
test_source_parent_alias_inside_proceeds
test_source_parent_lib_itself_aliased_refuses
test_source_leaf_external_dir_refuses
test_source_leaf_dangling_inside_proceeds_rollback
test_source_newline_conflict_refuses
test_source_default_refusal_no_side_effects
test_source_env_inherited_clean_flag_refused
test_source_toctou_mutation_aborts
test_source_torn_backup_dest_aborts_unpublished
test_source_torn_backup_retry_reverifies
test_source_torn_backup_rollback_alone_does_not_overwrite
test_source_hash_failure_backup_aborts_unpublished
test_source_torn_abort_preserves_preexisting_first_wins
test_backup_conflict_verified_relative_target_refuses
test_source_fifo_conflict_refuses
test_source_nested_fifo_in_headers_refuses
test_source_mount_boundary_refuses
test_source_mount_real_boundary_refuses
test_source_nested_ordinary_tree_proceeds_rollback_restores
test_source_second_backup_failure_blocks_removal
test_source_second_removal_failure_blocks_ninja
test_source_backup_failure_aborts_staged_plan_rollback_sentinel_survives
test_source_partial_removal_aborts_staged_plan_rollback_restores_first
test_source_torn_backup_aborts_staged_plan_rollback_sentinel_survives
test_source_conflict_created_during_staging_refused
test_source_conflict_recreated_during_cleanup_refused
test_source_new_conflict_created_during_cleanup_refused
test_source_dest_created_during_cleanup_refused
test_source_dest_replaced_during_cleanup_refused
test_source_parent_alias_retargeted_during_cleanup_refused
test_source_parent_alias_unchanged_proceeds_rollback_removes_canonical
test_source_copy_dest_leaf_dangling_after_cleanup_refused
test_source_copy_dest_leaf_nondangling_proceeds
test_source_symlink_entry_leaf_dangling_exempt_proceeds
test_source_dryrun_conflict_preview
test_install_fp_body_source_failure_blocks_pam
test_source_build_step_failures_hardened
test_source_temp_build_tree_cleaned_on_clone_failure
test_auto_prebuilt_success_clean_flag_warns
test_prebuilt_dep_failure_rc3_mutating
test_auto_apt_repair_removes_stops_no_fallback
test_auto_apt_repair_noop_after_dpkg_reject_rc3
test_auto_preserved_healthy_old_deb
test_auto_unexpected_prebuilt_rc_fails_closed
test_prebuilt_half_configured_rc2
test_prebuilt_version_mismatch_rc2
test_prebuilt_deb_happy
test_prebuilt_deb_happy_add_package_failure_warn_only
test_prebuilt_rpm_happy
test_prebuilt_rpm_not_installed_stops_no_fallback
test_prebuilt_arch_happy_and_missing_stops
test_auto_preserved_healthy_old_rpm
test_auto_preserved_healthy_old_arch
test_auto_absent_half_cleanup_removes_verified
test_prebuilt_cleanup_apt_sim_stderr_warning_removes_verified
test_prebuilt_cleanup_transaction_plan_extra_blocks_removal
test_prebuilt_cleanup_no_tty_blocks_removal_rc3
test_auto_absent_half_cleanup_remove_fails
test_auto_absent_half_cleanup_query_error
test_auto_same_version_manager_fail_rc3
test_prebuilt_deb_apt_noop_same_version_rc3
test_prebuilt_rpm_dnf_noop_same_version_rc3
test_prebuilt_arch_pacman_reinstall_same_version_rc0
test_prebuilt_hold_accepted
test_prebuilt_deb_same_version_reinstall_not_owned
test_prebuilt_deb_preexisting_upgrade_not_owned
test_prebuilt_rpm_upgrade_not_owned
test_prebuilt_arch_upgrade_not_owned
test_prebuilt_dep_introduced_package_not_owned
test_prebuilt_configfiles_only_not_owned
test_prebuilt_already_owned_preexisting_keeps_ownership
test_prebuilt_full_identity_continuity_refreshes
test_prebuilt_identity_i_mismatch_removes_record
test_prebuilt_identity_p_mismatch_removes_record
test_prebuilt_partial_identity_removes_record
test_prebuilt_stale_record_absent_acquires
test_prebuilt_rowc_revoke_failure_blocks_candidate_then_uninstall_refuses
test_prebuilt_rowc_revoked_before_failed_candidate
test_prebuilt_corrupt_manifest_no_prerevoke_warn_only
test_prebuilt_rowc_dryrun_leaves_record_untouched
test_prebuilt_continuity_add_failure_then_uninstall_refuses
test_auto_dep_failure_preserved_rc3
test_prebuilt_real_distro_apt_update_failure_rc3
test_prebuilt_only_rc2_cleanup_guidance
test_cleanup_direct_preserved_and_absent_skip
test_prebuilt_snapshot_unknown_rc3
test_query_absence_strict_streams
test_query_absence_marker_out_post_absent_clean
test_prebuilt_rpm_absence_lookalike_db_error_rc3
test_auto_cleanup_remove_fails_but_absent_manual_guidance
test_prebuilt_rpm_tsv_seed_not_applied_rc3
test_auto_rc3_changed_state_not_preserved
test_auto_post_manager_query_error_rc3
test_prebuilt_metadata_name_mismatch_per_family
test_prebuilt_metadata_version_and_arch_mismatch
test_prebuilt_metadata_invalid_preserves_healthy_rc3
test_prebuilt_rpm_epoch_candidate_not_applied_rc3
test_prebuilt_deb_epoch_candidate_accepted
test_package_release_assets
test_prebuilt_remote_invalid_first_then_valid
test_prebuilt_local_multiple_matches_skips_invalid
test_prebuilt_dryrun_no_success_claim
test_source_dryrun_mixed_preview_invalid_and_valid
test_configure_service_and_pam_failure_blocks_success_banner
test_download_trap_int_exit130
test_cli_fp_force_source_env_ignored
test_cli_surface
test_source_conflict_appearing_during_build_late_refusal
test_source_toctou_parent_swap_aborts
test_install_fp_body_udev_failure_blocks_all
test_install_fp_body_seed_absent_recorded_before_udev
test_install_fp_body_seed_activation_unverified_retains_intent
test_install_fp_body_seed_preexisting_backed_up
test_install_fp_body_seed_record_failure_blocks_driver_use
test_source_parent_symlink_external_pkgconfig_refuses
test_source_parent_symlink_external_typelib_refuses
test_source_guard_mixed_other_component_refuses
test_source_dryrun_would_refuse_invalid_preview
test_source_newline_intermediate_dir_refuses
test_source_guard_legacy_parent_escape_refuses
test_source_guard_relative_bound_refuses
test_source_toctou_append_mutation_aborts
test_source_toctou_samesize_mutation_aborts
test_source_toctou_nested_mutation_aborts
test_source_toctou_dir_add_aborts
test_source_toctou_symlink_retarget_aborts
test_source_fresh_setup_branch
test_prebuilt_deb_query_flap_rc3_not_cleanup
test_auto_deb_configfiles_snapshot_to_absent_stops
test_source_r205_clone_sed_ninja_install_failures
test_install_fp_body_dryrun_preview_once_r205
test_source_temp_trap_late_guard_refusal_r205
test_prebuilt_rpm_release_mismatch_rejected
test_prebuilt_arch_version_mismatch_rejected
test_prebuilt_arch_epoch_accepted
test_prebuilt_arch_metadata_arch_mismatch_rejected
test_prebuilt_arch_installed_arch_mismatch_rc3
test_prebuilt_malformed_basename_rejected
test_prebuilt_metadata_tool_missing_rejected
test_auto_remote_all_invalid_disposition
test_prebuilt_download_failure_rc1
test_prebuilt_local_none_valid_no_curl
test_download_trap_term_exit143
test_auto_preserved_healthy_old_suse
test_auto_rc2_cleanup_still_installed_fedora
test_auto_rc2_cleanup_still_installed_arch
test_auto_rc2_cleanup_removes_verified_fedora
test_cli_uninstall_clean_local_warns
test_cli_uninstall_dryrun_package_preview
test_fp_plan_parsers_blank_and_token_edges
test_fp_plan_format_fixtures
test_setup_dryrun_all_no_success_banner
test_configure_service_and_pam_success_banner
test_prebuilt_deb_dep_transaction_establishes_desired_candidate_fails_rc3
test_prebuilt_rpm_dep_transaction_establishes_desired_dnf_noop_rc3
test_prebuilt_deb_apt_repair_positive_postdpkg_half_rc0
test_prebuilt_dep_failure_after_dep_mutation_rc3
test_prebuilt_precand_unknown_rc3
test_prebuilt_deb_repair_fail_absent_stops
test_prebuilt_deb_dep_introduced_changed_no_cleanup_rc3
test_auto_absent_half_cleanup_requery_unknown_no_remove
test_cleanup_config_files_noop_message
test_cleanup_direct_precand_and_identity_gates
test_prebuilt_deb_repair_postdpkg_absent_not_candidate_rc3
test_prebuilt_deb_repair_postdpkg_wrong_evra_not_candidate_rc3
test_prebuilt_deb_repair_postdpkg_wrong_arch_not_candidate_rc3
test_auto_download_unavailable_preserves_existing

if [ "$SKIP" -gt 0 ]; then
    printf 'fingerprint-install-test: %s passed, %s failed, %s skipped\n' "$PASS" "$FAIL" "$SKIP"
else
    printf 'fingerprint-install-test: %s passed, %s failed\n' "$PASS" "$FAIL"
fi
[ "$FAIL" -eq 0 ]
