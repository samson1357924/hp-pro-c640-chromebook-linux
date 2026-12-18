#!/usr/bin/env bash
# SPDX-License-Identifier: MIT
# SPDX-FileCopyrightText: 2026 Samson <https://github.com/samson1357924>
# tests/sysreport-test.sh - Fail-closed redaction, collector honesty, publish
# semantics, and failure-path cleanup tests for scripts/sysreport.sh (#61/#75)
#
# Invocation (non-root, no hardware):
#   bash tests/sysreport-test.sh
#
# Hermetic: every collector command, core utility that can fail, date, and
# all PATH lookups use stubs in a restricted PATH (no /usr/bin fallback for
# collector tools such as aplay/wpctl). cat/sed/find/mktemp/mv/tar/chmod
# stubs delegate to the real tools unless a per-case marker forces a failure.
# Fake battery/device source paths and TMPDIR/output dirs are per-case
# sandboxes.
set -u

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "$SCRIPT_DIR/.." && pwd)"

PASS=0
FAIL=0

ok() {
    PASS=$((PASS + 1))
}

fail() {
    echo "FAIL: $1"
    FAIL=$((FAIL + 1))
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

SECRET_MAC="00:1a:2b:3c:4d:5e"
SECRET_IP="203.0.113.77"
SECRET_EMAIL="alice.secret@example.com"
SECRET_HOME="/home/alice.secret"
SECRET_HOSTNAME="c640secret-host"
SECRET_SERIAL="SECRET12345"
SECRET_BATTERY_SERIAL="BATSN-SECRET-998877"
FIXED_TS="20260102_030405"
export SECRET_MAC SECRET_IP SECRET_EMAIL SECRET_HOME SECRET_HOSTNAME SECRET_SERIAL SECRET_BATTERY_SERIAL
export FIXED_TS

TMP_BASE="${TMPDIR:-/tmp}"
while [ "$TMP_BASE" != "/" ] && [ "${TMP_BASE%/}" != "$TMP_BASE" ]; do
    TMP_BASE="${TMP_BASE%/}"
done
TMP_BASE="${TMP_BASE%/}"
[ -n "$TMP_BASE" ] || TMP_BASE="/"
SANDBOX_PREFIX="${TMP_BASE%/}/sysreport-test-"
SANDBOX="$(mktemp -d "${SANDBOX_PREFIX}XXXXXX")"
cleanup_sandbox() {
    local status=$?
    if [ -z "${SANDBOX:-}" ]; then
        echo "ERROR: test sandbox path is empty; cannot clean up" >&2
        if [ "$status" -eq 0 ]; then
            status=1
        fi
        exit "$status"
    fi
    case "$SANDBOX" in
        "${SANDBOX_PREFIX}"* | /tmp/sysreport-test-*)
            if [ ! -d "$SANDBOX" ]; then
                echo "ERROR: test sandbox directory missing at cleanup: $SANDBOX" >&2
                if [ "$status" -eq 0 ]; then
                    status=1
                fi
            elif ! rm -rf -- "$SANDBOX"; then
                echo "ERROR: failed to remove test sandbox: $SANDBOX" >&2
                if [ "$status" -eq 0 ]; then
                    status=1
                fi
            fi
            ;;
        *)
            echo "ERROR: refusing to remove unexpected sandbox path: $SANDBOX" >&2
            if [ "$status" -eq 0 ]; then
                status=1
            fi
            ;;
    esac
    exit "$status"
}
trap cleanup_sandbox EXIT

REAL_CAT="$(command -v cat)"
REAL_SED="$(command -v sed)"
REAL_FIND="$(command -v find)"
REAL_DATE="$(command -v date)"
REAL_MKTEMP="$(command -v mktemp)"
REAL_MV="$(command -v mv)"
REAL_TAR="$(command -v tar)"
REAL_CHMOD="$(command -v chmod)"
REAL_MKDIR="$(command -v mkdir)"
REAL_RM="$(command -v rm)"
REAL_STAT="$(command -v stat)"
REAL_SLEEP="$(command -v sleep)"
REAL_ENV="$(command -v env)"
REAL_BASH="$(command -v bash)"
REAL_PYTHON3="$(command -v python3)"
REAL_PERL="$(command -v perl)"
export REAL_CAT REAL_SED REAL_FIND REAL_DATE REAL_MKTEMP REAL_MV REAL_TAR \
    REAL_CHMOD REAL_MKDIR REAL_RM REAL_STAT REAL_SLEEP REAL_ENV REAL_BASH \
    REAL_PYTHON3 REAL_PERL

# ---------------------------------------------------------------------------
# Stub template. Marker files in $STUB_CASE_DIR force failures:
#   hostname.fail / hostname.empty / hostname.whitespace / hostname.newline
#   sed.hostname.fail / sed.hostname.empty -> hostname pattern preparation
#   sed.fail                               -> per-file redaction sed
#   find.fail / find.empty.success
#   mktemp.staging.fail / mktemp.filelist.fail
#   mktemp.redact.fail / mktemp.archive.fail (archive mktemp -d)
#   mktemp.sgid.swap (replace created archive temp dir with symlink to victim dir)
#   mkdir.staging.fail
#   stat.archive.fail (temp archive path identity)
#   stat.archive.race.symlink (after first temp stat, swap path to victim symlink)
#   stat.dir.swap (after the temp-dir identity-capture stat, swap the temp
#                  dir path to a symlink to victim-dir2700, so the SGID-clear
#                  O_NOFOLLOW open must fail and the victim stays 2700)
#   stat.dir.realswap (marker content "<capture|recapture> <victim-dir>": on
#                      the Nth temp-dir identity stat (1=capture,
#                      2=recapture; .count file counts them, .done guards
#                      re-entry) MOVE the real victim dir into the temp
#                      slot; for "capture" the real stat is answered first
#                      (capture sees ours, the backend open sees the victim),
#                      for "recapture" the move happens first (the recapture
#                      stat sees the victim identity). F1: the dev:inode pin
#                      must refuse to use or rm -rf the swapped-in dir)
#   stat.published.fail (published destination identity verification)
#   rm.cleanup.slow (writes rm.started then sleeps on staging rm)
#   mv.redact.fail / mv.redact.hang (writes mv.redact.pid then sleeps)
#   mv.publish.fail / mv.race.dir
#   mv.recreate.temp / mv.race.regular.once / mv.publish.replace.fail
#   mv.publish.hang (publishes, writes mv.pid, then hangs)
#   tar.fail / tar.hang (writes tar.pid then sleeps) / tar.empty (exit 0, no output)
#   chmod.fail (archive chmod 600) / chmod.sgid.fail (legacy g-s stub guard)
#   chmod.oldcoreutils (chmod stub rejects -h/--no-dereference like coreutils
#                       9.1/9.4; production must not call chmod -h at all)
#   sgid.clear.fail (per-case python3/perl wrappers in bin/ both fail, so the
#                    O_NOFOLLOW SGID clear backend fails closed; deleting
#                    bin/python3 simulates python3 absence, deleting both
#                    bin/python3 and bin/perl simulates no clear backend)
#   uname.fail / uname.empty / uname.partial
#   lspci.adjacent
# ---------------------------------------------------------------------------
TEMPLATE_STUB="$SANDBOX/template-stubbin"
mkdir -p "$TEMPLATE_STUB"

cat > "$TEMPLATE_STUB/hostname" << 'EOF'
#!/usr/bin/env bash
if [ -n "${STUB_CASE_DIR:-}" ]; then
    if [ -f "$STUB_CASE_DIR/hostname.fail" ]; then
        printf 'stub hostname: forced failure\n' >&2
        exit 1
    fi
    if [ -f "$STUB_CASE_DIR/hostname.empty" ]; then
        exit 0
    fi
    if [ -f "$STUB_CASE_DIR/hostname.whitespace" ]; then
        printf '   \t  \n'
        exit 0
    fi
    if [ -f "$STUB_CASE_DIR/hostname.newline" ]; then
        printf 'alpha\nbeta\n'
        exit 0
    fi
fi
case "${1:-}" in
    -d|--domain)
        printf '%s\n' "${SECRET_HOSTNAME_DOMAIN:-}"
        exit 0
        ;;
    -s|--short)
        printf '%s\n' "${SECRET_HOSTNAME_SHORT:-${SECRET_HOSTNAME:-c640secret-host}}"
        exit 0
        ;;
    -f|--fqdn|--long)
        printf '%s\n' "${SECRET_HOSTNAME_FQDN:-${SECRET_HOSTNAME:-c640secret-host}}"
        exit 0
        ;;
esac
printf '%s\n' "${SECRET_HOSTNAME:-c640secret-host}"
EOF

cat > "$TEMPLATE_STUB/date" << 'EOF'
#!/usr/bin/env bash
if [ "${1:-}" = "+%Y%m%d_%H%M%S" ]; then
    printf '%s\n' "${STUB_FIXED_TIMESTAMP:-20260102_030405}"
    exit 0
fi
exec "${REAL_DATE:-/usr/bin/date}" "$@"
EOF

cat > "$TEMPLATE_STUB/uname" << 'EOF'
#!/usr/bin/env bash
if [ -n "${STUB_CASE_DIR:-}" ]; then
    if [ -f "$STUB_CASE_DIR/uname.fail" ]; then
        printf 'stub uname: forced failure\n' >&2
        exit 1
    fi
    if [ -f "$STUB_CASE_DIR/uname.empty" ]; then
        exit 0
    fi
    if [ -f "$STUB_CASE_DIR/uname.partial" ]; then
        printf 'Linux partial %s mail %s\n' "${SECRET_HOSTNAME:-c640secret-host}" "${SECRET_EMAIL:-alice.secret@example.com}"
        exit 1
    fi
fi
printf 'Linux %s 6.0.0-test %s %s %s\n' "${SECRET_HOSTNAME:-c640secret-host}" "${SECRET_MAC:-00:1a:2b:3c:4d:5e}" "${SECRET_IP:-203.0.113.77}" "${SECRET_EMAIL:-alice.secret@example.com}"
EOF

cat > "$TEMPLATE_STUB/lspci" << 'EOF'
#!/usr/bin/env bash
if [ -n "${STUB_CASE_DIR:-}" ] && [ -f "$STUB_CASE_DIR/lspci.adjacent" ]; then
    host="${SECRET_HOSTNAME:-c640secret-host}"
    printf 'hosts=%s,%s=%s %s%s end\n' "$host" "$host" "$host" "$host" "$host"
    exit 0
fi
printf 'Ethernet %s addr %s mail %s home %s host=%s Serial Number: %s\n' "${SECRET_MAC:-00:1a:2b:3c:4d:5e}" "${SECRET_IP:-203.0.113.77}" "${SECRET_EMAIL:-alice.secret@example.com}" "${SECRET_HOME:-/home/alice.secret}" "${SECRET_HOSTNAME:-c640secret-host}" "${SECRET_SERIAL:-SECRET12345}"
if [ -n "${SECRET_HOSTNAME_ALT:-}" ]; then
    printf 'alt-host=%s fqdn=%s\n' "${SECRET_HOSTNAME_ALT}" "${SECRET_HOSTNAME_ALT}"
fi
EOF

cat > "$TEMPLATE_STUB/lsusb" << 'EOF'
#!/usr/bin/env bash
printf 'Bus 001 Device 002: ID 1234:5678 %s %s SN: %s\n' "${SECRET_MAC:-00:1a:2b:3c:4d:5e}" "${SECRET_EMAIL:-alice.secret@example.com}" "${SECRET_SERIAL:-SECRET12345}"
EOF

cat > "$TEMPLATE_STUB/dmesg" << 'EOF'
#!/usr/bin/env bash
printf 'kernel: device %s ip %s mail %s path %s host=%s Serial Number: %s\n' "${SECRET_MAC:-00:1a:2b:3c:4d:5e}" "${SECRET_IP:-203.0.113.77}" "${SECRET_EMAIL:-alice.secret@example.com}" "${SECRET_HOME:-/home/alice.secret}" "${SECRET_HOSTNAME:-c640secret-host}" "${SECRET_SERIAL:-SECRET12345}"
EOF

cat > "$TEMPLATE_STUB/aplay" << 'EOF'
#!/usr/bin/env bash
printf 'card 0: %s %s %s\n' "${SECRET_EMAIL:-alice.secret@example.com}" "${SECRET_IP:-203.0.113.77}" "${SECRET_HOME:-/home/alice.secret}"
EOF

cat > "$TEMPLATE_STUB/wpctl" << 'EOF'
#!/usr/bin/env bash
printf 'PipeWire %s %s\n' "${SECRET_HOSTNAME:-c640secret-host}" "${SECRET_MAC:-00:1a:2b:3c:4d:5e}"
EOF

cat > "$TEMPLATE_STUB/ls" << 'EOF'
#!/usr/bin/env bash
printf 'crwxrwx--- 1 root root 10, 200 /dev/cros_fp %s\n' "${SECRET_EMAIL:-alice.secret@example.com}"
EOF

cat > "$TEMPLATE_STUB/cat" << 'EOF'
#!/usr/bin/env bash
for arg in "$@"; do
    case "$arg" in
        *"/dmi/id/product_name")
            printf 'HP Pro c640 host=%s mac %s\n' "${SECRET_HOSTNAME:-c640secret-host}" "${SECRET_MAC:-00:1a:2b:3c:4d:5e}"
            exit 0
            ;;
        *"/dmi/id/product_family")
            printf 'Hatch family %s\n' "${SECRET_IP:-203.0.113.77}"
            exit 0
            ;;
        *"/dmi/id/bios_version")
            printf 'bios Serial Number: %s mail %s\n' "${SECRET_SERIAL:-SECRET12345}" "${SECRET_EMAIL:-alice.secret@example.com}"
            exit 0
            ;;
        "/proc/cmdline")
            printf 'BOOT_IMAGE=/vmlinuz root=UUID=x host=%s %s %s %s %s\n' "${SECRET_HOSTNAME:-c640secret-host}" "${SECRET_MAC:-00:1a:2b:3c:4d:5e}" "${SECRET_IP:-203.0.113.77}" "${SECRET_EMAIL:-alice.secret@example.com}" "${SECRET_HOME:-/home/alice.secret}"
            exit 0
            ;;
        "/etc/os-release")
            printf 'PRETTY_NAME="HP Pro c640 %s"\nID=ubuntu\n' "${SECRET_HOSTNAME:-c640secret-host}"
            exit 0
            ;;
        "/sys/power/mem_sleep")
            printf '[s2idle] deep\n'
            exit 0
            ;;
        *"/power_supply/BAT0/uevent")
            printf 'POWER_SUPPLY_NAME=BAT0\nPOWER_SUPPLY_TYPE=Battery\nPOWER_SUPPLY_STATUS=Discharging\nPOWER_SUPPLY_MODEL_NAME=Primary\nPOWER_SUPPLY_MANUFACTURER=Hewlett-Packard\nPOWER_SUPPLY_SERIAL_NUMBER=%s\nmail %s\n' "${SECRET_BATTERY_SERIAL:-BATSN-SECRET-998877}" "${SECRET_EMAIL:-alice.secret@example.com}"
            exit 0
            ;;
    esac
done
exec "${REAL_CAT:-/usr/bin/cat}" "$@"
EOF

cat > "$TEMPLATE_STUB/sed" << 'EOF'
#!/usr/bin/env bash
if [ -n "${STUB_CASE_DIR:-}" ]; then
    if [ -f "$STUB_CASE_DIR/sed.hostname.fail" ]; then
        for arg in "$@"; do
            case "$arg" in
                *'^$*+?(){}|#'*)
                    printf 'stub sed: forced hostname pattern failure\n' >&2
                    exit 1
                    ;;
            esac
        done
    fi
    if [ -f "$STUB_CASE_DIR/sed.hostname.empty" ]; then
        for arg in "$@"; do
            case "$arg" in
                *'^$*+?(){}|#'*)
                    exit 0
                    ;;
            esac
        done
    fi
    if [ -f "$STUB_CASE_DIR/sed.fail" ]; then
        for arg in "$@"; do
            case "$arg" in
                *"<MAC>"*)
                    printf 'stub sed: forced redaction failure\n' >&2
                    exit 1
                    ;;
            esac
        done
    fi
fi
exec "${REAL_SED:-/usr/bin/sed}" "$@"
EOF

cat > "$TEMPLATE_STUB/find" << 'EOF'
#!/usr/bin/env bash
if [ -n "${STUB_CASE_DIR:-}" ]; then
    if [ -f "$STUB_CASE_DIR/find.fail" ]; then
        printf 'stub find: forced failure\n' >&2
        exit 1
    fi
    if [ -f "$STUB_CASE_DIR/find.empty.success" ]; then
        exit 0
    fi
fi
exec "${REAL_FIND:-/usr/bin/find}" "$@"
EOF

cat > "$TEMPLATE_STUB/mktemp" << 'EOF'
#!/usr/bin/env bash
template="${!#}"
if [ -n "${STUB_CASE_DIR:-}" ]; then
    case "$template" in
        *.redact.XXXXXX)
            if [ -f "$STUB_CASE_DIR/mktemp.redact.fail" ]; then
                printf 'stub mktemp: forced redaction temp failure\n' >&2
                exit 1
            fi
            ;;
        *.c640-diagnostic-XXXXXX)
            if [ -f "$STUB_CASE_DIR/mktemp.archive.fail" ]; then
                printf 'stub mktemp: forced archive temp failure\n' >&2
                exit 1
            fi
            if [ -f "$STUB_CASE_DIR/mktemp.sgid.swap" ] \
                && [ ! -f "$STUB_CASE_DIR/mktemp.sgid.swap.done" ]; then
                real_dir="$("${REAL_MKTEMP:-/usr/bin/mktemp}" "$@")" || exit $?
                : > "$STUB_CASE_DIR/mktemp.sgid.swap.done"
                rm -rf -- "$real_dir"
                ln -s -- "$STUB_CASE_DIR/victim-dir" "$real_dir"
                printf '%s\n' "$real_dir"
                exit 0
            fi
            ;;
        *c640-sysreport-XXXXXX)
            if [ -f "$STUB_CASE_DIR/mktemp.staging.fail" ]; then
                printf 'stub mktemp: forced staging temp failure\n' >&2
                exit 1
            fi
            ;;
        *c640-sysreport-list.XXXXXX)
            if [ -f "$STUB_CASE_DIR/mktemp.filelist.fail" ]; then
                printf 'stub mktemp: forced file-list temp failure\n' >&2
                exit 1
            fi
            ;;
    esac
fi
exec "${REAL_MKTEMP:-/usr/bin/mktemp}" "$@"
EOF

cat > "$TEMPLATE_STUB/mv" << 'EOF'
#!/usr/bin/env bash
operands=()
after_dd=0
for arg in "$@"; do
    if [ "$after_dd" -eq 1 ]; then
        operands+=("$arg")
        continue
    fi
    if [ "$arg" = "--" ]; then
        after_dd=1
        continue
    fi
    case "$arg" in
        -*) continue ;;
        *) operands+=("$arg") ;;
    esac
done
src="${operands[0]:-}"
dst="${operands[1]:-}"
if [ -n "${STUB_CASE_DIR:-}" ]; then
    case "$src" in
        *.redact.*)
            if [ -f "$STUB_CASE_DIR/mv.redact.fail" ]; then
                printf 'stub mv: forced redacted-file replacement failure\n' >&2
                exit 1
            fi
            if [ -f "$STUB_CASE_DIR/mv.redact.hang" ]; then
                printf '%s\n' "$$" > "$STUB_CASE_DIR/mv.redact.pid"
                exec "${REAL_SLEEP:-/usr/bin/sleep}" 30
            fi
            ;;
        */.c640-diagnostic-*/archive.tar.gz)
            if [ -f "$STUB_CASE_DIR/mv.publish.fail" ]; then
                printf 'stub mv: forced publish failure\n' >&2
                exit 1
            fi
            if [ -f "$STUB_CASE_DIR/mv.race.dir" ]; then
                mkdir -p -- "$dst"
                printf 'do-not-touch\n' > "$dst/sentinel"
            fi
            if [ -f "$STUB_CASE_DIR/mv.publish.replace.fail" ]; then
                # Hold the original inode open until the replacement exists so
                # filesystems that recycle freed inodes (e.g. ext4) cannot hand
                # the replacement the same dev:inode as the temp archive.
                exec 3< "$src"
                rm -f -- "$src"
                printf 'attacker-replacement\n' > "$src"
                exec 3<&-
                printf '%s\n' "$src" > "$STUB_CASE_DIR/attacker.temp.path"
                printf 'stub mv: forced publish failure after replacing source\n' >&2
                exit 1
            fi
            if [ -f "$STUB_CASE_DIR/mv.recreate.temp" ]; then
                rc=0
                "${REAL_MV:-/usr/bin/mv}" "$@" || rc=$?
                if [ "$rc" -eq 0 ]; then
                    printf 'attacker-replacement\n' > "$src"
                    printf '%s\n' "$src" > "$STUB_CASE_DIR/attacker.temp.path"
                fi
                exit "$rc"
            fi
            if [ -f "$STUB_CASE_DIR/mv.race.regular.once" ] && [ ! -f "$STUB_CASE_DIR/mv.race.regular.done" ]; then
                : > "$STUB_CASE_DIR/mv.race.regular.done"
                printf 'raced-attacker-regular\n' > "$dst"
            fi
            if [ -f "$STUB_CASE_DIR/mv.publish.hang" ]; then
                rc=0
                "${REAL_MV:-/usr/bin/mv}" "$@" || rc=$?
                if [ "$rc" -eq 0 ]; then
                    if [ -f "$STUB_CASE_DIR/mv.publish.uninspectable_dest" ]; then
                        chmod 000 -- "$(dirname -- "$dst")"
                    fi
                    printf '%s\n' "$$" > "$STUB_CASE_DIR/mv.pid"
                    exec "${REAL_SLEEP:-/usr/bin/sleep}" 30
                fi
                exit "$rc"
            fi
            if [ -f "$STUB_CASE_DIR/mv.publish.uninspectable_dest" ]; then
                rc=0
                "${REAL_MV:-/usr/bin/mv}" "$@" || rc=$?
                if [ "$rc" -eq 0 ]; then
                    chmod 000 -- "$(dirname -- "$dst")"
                fi
                exit "$rc"
            fi
            ;;
    esac
fi
exec "${REAL_MV:-/usr/bin/mv}" "$@"
EOF

cat > "$TEMPLATE_STUB/tar" << 'EOF'
#!/usr/bin/env bash
archive=""
expect_file=0
for arg in "$@"; do
    if [ "$expect_file" -eq 1 ]; then
        archive="$arg"
        expect_file=0
        continue
    fi
    case "$arg" in
        -czf | -czvf) expect_file=1 ;;
        --file=*) archive="${arg#--file=}" ;;
    esac
done
emit_partial() {
    if [ -n "$archive" ] && [ "$archive" != "-" ]; then
        printf 'partial-tar-bytes' > "$archive"
    else
        printf 'partial-tar-bytes'
    fi
}
if [ -n "${STUB_CASE_DIR:-}" ]; then
    if [ -f "$STUB_CASE_DIR/tar.hang" ]; then
        emit_partial
        printf '%s\n' "$$" > "$STUB_CASE_DIR/tar.pid"
        exec "${REAL_SLEEP:-/usr/bin/sleep}" 30
    fi
    if [ -f "$STUB_CASE_DIR/tar.fail" ]; then
        emit_partial
        printf 'stub tar: forced failure\n' >&2
        exit 1
    fi
    if [ -f "$STUB_CASE_DIR/tar.empty" ]; then
        exit 0
    fi
fi
exec "${REAL_TAR:-/usr/bin/tar}" "$@"
EOF

cat > "$TEMPLATE_STUB/chmod" << 'EOF'
#!/usr/bin/env bash
if [ -n "${STUB_CASE_DIR:-}" ] && [ -f "$STUB_CASE_DIR/chmod.oldcoreutils" ]; then
    for arg in "$@"; do
        case "$arg" in
            -h | --no-dereference)
                printf 'chmod: invalid option -- "h"\nTry '"'"'chmod --help'"'"' for more information.\n' >&2
                exit 1
                ;;
        esac
    done
fi
is_sgid_clear=0
for arg in "$@"; do
    if [ "$arg" = "g-s" ]; then
        is_sgid_clear=1
        break
    fi
done
if [ -n "${STUB_CASE_DIR:-}" ]; then
    if [ "$is_sgid_clear" -eq 1 ] && [ -f "$STUB_CASE_DIR/chmod.sgid.fail" ]; then
        printf 'stub chmod: forced setgid-clear failure\n' >&2
        exit 1
    fi
    if [ "$is_sgid_clear" -eq 0 ] && [ -f "$STUB_CASE_DIR/chmod.fail" ]; then
        printf 'stub chmod: forced failure\n' >&2
        exit 1
    fi
fi
exec "${REAL_CHMOD:-/usr/bin/chmod}" "$@"
EOF

cat > "$TEMPLATE_STUB/mkdir" << 'EOF'
#!/usr/bin/env bash
if [ -n "${STUB_CASE_DIR:-}" ] && [ -f "$STUB_CASE_DIR/mkdir.staging.fail" ]; then
    for arg in "$@"; do
        case "$arg" in
            */c640-sysreport-*/hardware|*/c640-sysreport-*/system|*/c640-sysreport-*/audio|*/c640-sysreport-*/fingerprint_ec)
                printf 'stub mkdir: forced staging mkdir failure\n' >&2
                exit 1
                ;;
        esac
    done
fi
exec "${REAL_MKDIR:-/usr/bin/mkdir}" "$@"
EOF

cat > "$TEMPLATE_STUB/rm" << 'EOF'
#!/usr/bin/env bash
if [ -n "${STUB_CASE_DIR:-}" ] && [ -f "$STUB_CASE_DIR/rm.cleanup.slow" ] \
    && [ ! -f "$STUB_CASE_DIR/rm.started" ]; then
    for arg in "$@"; do
        case "$arg" in
            *c640-sysreport-*)
                printf 'started\n' > "$STUB_CASE_DIR/rm.started"
                "${REAL_SLEEP:-/usr/bin/sleep}" 1
                break
                ;;
        esac
    done
fi
exec "${REAL_RM:-/usr/bin/rm}" "$@"
EOF

cat > "$TEMPLATE_STUB/stat" << 'EOF'
#!/usr/bin/env bash
if [ -n "${STUB_CASE_DIR:-}" ]; then
    for arg in "$@"; do
        case "$arg" in
            */.c640-diagnostic-*/archive.tar.gz)
                if [ -f "$STUB_CASE_DIR/stat.archive.fail" ]; then
                    printf 'stub stat: forced archive identity failure\n' >&2
                    exit 1
                fi
                if [ -f "$STUB_CASE_DIR/stat.archive.race.symlink" ] \
                    && [ ! -f "$STUB_CASE_DIR/stat.archive.race.done" ]; then
                    out="$("${REAL_STAT:-/usr/bin/stat}" "$@")"
                    rc=$?
                    : > "$STUB_CASE_DIR/stat.archive.race.done"
                    rm -f -- "$arg"
                    ln -s -- "$STUB_CASE_DIR/victim.txt" "$arg"
                    printf '%s\n' "$out"
                    exit "$rc"
                fi
                ;;
            */.c640-diagnostic-*)
                if [ -f "$STUB_CASE_DIR/stat.dir.swap" ] \
                    && [ ! -f "$STUB_CASE_DIR/stat.dir.swap.done" ]; then
                    out="$("${REAL_STAT:-/usr/bin/stat}" "$@")"
                    rc=$?
                    : > "$STUB_CASE_DIR/stat.dir.swap.done"
                    rm -rf -- "$arg"
                    ln -s -- "$STUB_CASE_DIR/victim-dir2700" "$arg"
                    printf '%s\n' "$out"
                    exit "$rc"
                fi
                if [ -f "$STUB_CASE_DIR/stat.dir.realswap" ] \
                    && [ ! -f "$STUB_CASE_DIR/stat.dir.realswap.done" ]; then
                    realswap_when=""
                    realswap_victim=""
                    IFS=' ' read -r realswap_when realswap_victim < "$STUB_CASE_DIR/stat.dir.realswap" || true
                    realswap_target=1
                    if [ "$realswap_when" = "recapture" ]; then
                        realswap_target=2
                    fi
                    realswap_count=0
                    if [ -f "$STUB_CASE_DIR/stat.dir.realswap.count" ]; then
                        read -r realswap_count < "$STUB_CASE_DIR/stat.dir.realswap.count" || realswap_count=0
                    fi
                    realswap_count=$((realswap_count + 1))
                    printf '%s\n' "$realswap_count" > "$STUB_CASE_DIR/stat.dir.realswap.count"
                    if [ "$realswap_count" -eq "$realswap_target" ]; then
                        : > "$STUB_CASE_DIR/stat.dir.realswap.done"
                        if [ "$realswap_when" = "capture" ]; then
                            # Capture must see ours; the swap lands between
                            # the capture stat and the backend open.
                            out="$("${REAL_STAT:-/usr/bin/stat}" "$@")"
                            rc=$?
                            rm -rf -- "$arg"
                            "${REAL_MV:-/usr/bin/mv}" -- "$realswap_victim" "$arg"
                        else
                            # Recapture must see the victim: swap lands
                            # between the clear and the recapture stat.
                            rm -rf -- "$arg"
                            "${REAL_MV:-/usr/bin/mv}" -- "$realswap_victim" "$arg"
                            out="$("${REAL_STAT:-/usr/bin/stat}" "$@")"
                            rc=$?
                        fi
                        printf '%s\n' "$out"
                        exit "$rc"
                    fi
                fi
                ;;
            */c640-diagnostic-*.tar.gz)
                if [ -f "$STUB_CASE_DIR/stat.published.fail" ]; then
                    printf 'stub stat: forced published archive identity failure\n' >&2
                    exit 1
                fi
                ;;
        esac
    done
fi
exec "${REAL_STAT:-/usr/bin/stat}" "$@"
EOF
chmod +x "$TEMPLATE_STUB"/*

CASE_DIR=""
CASE_OUT_DIR=""
CASE_BATTERY_DIR=""
CASE_DEV_DIR=""
CASE_HOSTNAME=""
LAST_RC=0
LAST_OUT=""
LAST_STDOUT=""
LAST_STDERR=""

create_restricted_bin() {
    local bin_dir="$1"
    local tool real
    mkdir -p -- "$bin_dir"
    for tool in bash dirname gzip id sleep ln; do
        real="$(command -v "$tool")"
        ln -s -- "$real" "$bin_dir/$tool"
    done
    # python3 wrapper (sysreport needs it only to clear an inherited SGID
    # bit): marker-forced failure simulates a broken python3; deleting
    # bin/python3 simulates its absence.
    cat > "$bin_dir/python3" << 'EOF'
#!/usr/bin/env bash
if [ -n "${STUB_CASE_DIR:-}" ]; then
    if [ -f "$STUB_CASE_DIR/sgid.clear.fail" ]; then
        printf 'stub python3: forced sgid clear failure\n' >&2
        exit 1
    fi
fi
exec "${REAL_PYTHON3:-/usr/bin/python3}" "$@"
EOF
    chmod +x "$bin_dir/python3"
    cat > "$bin_dir/perl" << 'EOF'
#!/usr/bin/env bash
if [ -n "${STUB_CASE_DIR:-}" ]; then
    if [ -f "$STUB_CASE_DIR/sgid.clear.fail" ]; then
        printf 'stub perl: forced sgid clear failure\n' >&2
        exit 1
    fi
fi
exec "${REAL_PERL:-/usr/bin/perl}" "$@"
EOF
    chmod +x "$bin_dir/perl"
}

new_case() {
    # $1=case name (unique)
    CASE_DIR="$SANDBOX/$1"
    CASE_OUT_DIR="$CASE_DIR/out"
    CASE_BATTERY_DIR="$CASE_DIR/sys/class/power_supply/BAT0"
    CASE_DEV_DIR="$CASE_DIR/dev"
    CASE_HOSTNAME=""
    CASE_TAPE=""
    CASE_TAR_OPTIONS=""
    CASE_TAR_ARCHIVE=""
    CASE_HOSTNAME_DOMAIN=""
    CASE_HOSTNAME_ALT=""
    mkdir -p -- "$CASE_DIR/stubbin" "$CASE_DIR/bin" "$CASE_DIR/tmp" \
        "$CASE_OUT_DIR" "$CASE_BATTERY_DIR" "$CASE_DEV_DIR"
    cp "$TEMPLATE_STUB"/* "$CASE_DIR/stubbin/"
    create_restricted_bin "$CASE_DIR/bin"
    : > "$CASE_DIR/dev/cros_fp"
    : > "$CASE_BATTERY_DIR/uevent"
    : > "$CASE_DIR/sysreport.log"
}

run_sysreport() {
    local case_dir="$1"
    local -a extra_env=()
    if [ -n "${CASE_TAPE:-}" ]; then
        extra_env+=("TAPE=$CASE_TAPE")
    fi
    if [ -n "${CASE_TAR_OPTIONS:-}" ]; then
        extra_env+=("TAR_OPTIONS=$CASE_TAR_OPTIONS")
    fi
    if [ -n "${CASE_TAR_ARCHIVE:-}" ]; then
        extra_env+=("TAR_ARCHIVE=$CASE_TAR_ARCHIVE")
    fi
    "$REAL_ENV" \
        "PATH=$case_dir/bin:$case_dir/stubbin" \
        "TMPDIR=$case_dir/tmp" \
        "LOG_FILE=$case_dir/sysreport.log" \
        "STUB_CASE_DIR=$case_dir" \
        "STUB_FIXED_TIMESTAMP=$FIXED_TS" \
        "SECRET_HOSTNAME=${CASE_HOSTNAME:-$SECRET_HOSTNAME}" \
        "SECRET_HOSTNAME_DOMAIN=${CASE_HOSTNAME_DOMAIN:-}" \
        "SECRET_HOSTNAME_ALT=${CASE_HOSTNAME_ALT:-}" \
        "C640_SYSREPORT_OUTPUT_DIR=$CASE_OUT_DIR" \
        "C640_SYSREPORT_BATTERY_DIR=$CASE_BATTERY_DIR" \
        "C640_SYSREPORT_DEV_DIR=$CASE_DEV_DIR" \
        ${extra_env[@]+"${extra_env[@]}"} \
        "$REAL_BASH" "$REPO_ROOT/scripts/sysreport.sh" "$@"
}

invoke_sysreport() {
    local case_dir="$1"
    LAST_RC=0
    LAST_STDOUT=""
    LAST_STDERR=""
    run_sysreport "$case_dir" > "$case_dir/out.txt" 2> "$case_dir/err.txt" || LAST_RC=$?
    LAST_STDOUT="$(cat "$case_dir/out.txt" 2> /dev/null || true)"
    LAST_STDERR="$(cat "$case_dir/err.txt" 2> /dev/null || true)"
    LAST_OUT="$LAST_STDOUT
$LAST_STDERR"
}

find_archives() {
    # $1=dir -> archive/temp-archive paths under it (may be empty).
    # Temp archives are mktemp-created as .c640-diagnostic-XXXXXX (#61 F1).
    find "$1" -name 'c640-diagnostic-*.tar.gz' -o -name '.c640-diagnostic-*' 2> /dev/null || true
}

list_repo_archives() {
    find "$REPO_ROOT" -maxdepth 1 \
        \( -name 'c640-diagnostic-*.tar.gz' -o -name '.c640-diagnostic-*' \) \
        2> /dev/null | sort || true
}

list_cwd_archives() {
    find "$PWD" -maxdepth 1 \
        \( -name 'c640-diagnostic-*.tar.gz' -o -name '.c640-diagnostic-*' \) \
        2> /dev/null | sort || true
}

assert_valid_archive_0600() {
    # $1=archive path $2=message prefix
    if [ -f "$1" ] && [ ! -L "$1" ]; then
        ok
    else
        fail "$2: archive exists as a regular non-symlink file"
        return
    fi
    assert_eq "600" "$(stat -c %a "$1" 2> /dev/null || true)" "$2: archive mode 0600"
    if tar -tzf "$1" > /dev/null 2>&1; then
        ok
    else
        fail "$2: archive is a valid tar.gz"
    fi
}

SNAP_REPO_BEFORE=""
SNAP_CWD_BEFORE=""

take_archive_snapshots() {
    # Snapshot repo-root and cwd archive lists before a run, so abort-case
    # assertions can require "no NEW archive" without false-failing on a
    # pre-existing archive from a manual local sysreport run. Hidden
    # temporary archive names are included so leaked temp files are caught.
    SNAP_REPO_BEFORE="$(list_repo_archives)"
    SNAP_CWD_BEFORE="$(list_cwd_archives)"
}

assert_no_archive_anywhere() {
    # $1=case dir $2=message prefix. Case dir must be absolutely empty of
    # archives; repo root/cwd must show no NEW archive vs the snapshot
    # taken before the run (call take_archive_snapshots first).
    local found=""
    found="$(find_archives "$1")"
    assert_eq "" "$found" "$2: no archive in case dir"
    found="$(list_repo_archives)"
    assert_eq "$SNAP_REPO_BEFORE" "$found" "$2: no new archive in repo root dest dir"
    found="$(list_cwd_archives)"
    assert_eq "$SNAP_CWD_BEFORE" "$found" "$2: no new archive in cwd"
}

assert_no_published_archive_files() {
    # $1=case dir $2=message prefix. Same as above but ignores directories
    # (used when a pre-created/raced directory intentionally occupies the
    # base archive path).
    local found=""
    found="$(find "$1/out" -maxdepth 1 -type f -name 'c640-diagnostic-*.tar.gz' 2> /dev/null || true)"
    assert_eq "" "$found" "$2: no regular archive published in output dir"
    found="$(list_repo_archives)"
    assert_eq "$SNAP_REPO_BEFORE" "$found" "$2: no new archive in repo root dest dir"
    found="$(list_cwd_archives)"
    assert_eq "$SNAP_CWD_BEFORE" "$found" "$2: no new archive in cwd"
}

assert_no_staging_left() {
    # $1=case dir $2=message prefix
    local found=""
    found="$(find "$1/tmp" -maxdepth 1 -name 'c640-sysreport-*' 2> /dev/null || true)"
    assert_eq "" "$found" "$2: REPORT_DIR/file-list staging cleaned from TMPDIR sandbox"
}

assert_no_hidden_temp_archive() {
    # $1=output dir $2=message prefix. Recursive so a temp archive moved
    # into a colliding directory is still detected.
    local found=""
    found="$(find "$1" -name '.c640-diagnostic-*' 2> /dev/null || true)"
    assert_eq "" "$found" "$2: no hidden temp archive left in output dir"
}

assert_no_success_or_redaction_claim() {
    # $1=output $2=message prefix
    assert_not_contains "generated successfully" "$1" "$2: no success line"
    assert_not_contains "Best-effort pattern-based redaction" "$1" "$2: no redaction-applied note"
    assert_not_contains "not guaranteed anonymization" "$1" "$2: no redaction disclaimer note"
    assert_not_contains "bundle is redacted" "$1" "$2: never claims bundle is redacted"
}

assert_secrets_redacted() {
    # $1=extracted tree $2=message prefix
    local secret=""
    for secret in "$SECRET_MAC" "$SECRET_IP" "$SECRET_EMAIL" "$SECRET_HOME" "$SECRET_HOSTNAME" "$SECRET_SERIAL" "$SECRET_BATTERY_SERIAL"; do
        if grep -R -qF -- "$secret" "$1" 2> /dev/null; then
            fail "$2: secret leaked into bundle: $secret"
        else
            ok
        fi
    done
}

assert_replacements_present() {
    # $1=extracted tree $2=message prefix
    local replacement=""
    for replacement in "<MAC>" "<IP>" "<EMAIL>" "<HOSTNAME>" "<SERIAL>" "<USER>"; do
        if grep -R -qF -- "$replacement" "$1" 2> /dev/null; then
            ok
        else
            fail "$2: redaction replacement present: $replacement"
        fi
    done
}

assert_expected_sections_present() {
    # $1=extracted tree $2=message prefix
    local section=""
    for section in \
        hardware/dmi_product \
        hardware/dmi_family \
        hardware/bios_version \
        hardware/lspci.txt \
        hardware/lsusb.txt \
        system/uname.txt \
        system/cmdline.txt \
        system/os-release.txt \
        system/mem_sleep.txt \
        audio/aplay.txt \
        audio/wpctl.txt \
        fingerprint_ec/dev_nodes.txt \
        fingerprint_ec/battery.txt \
        system/dmesg_warnings.txt; do
        if [ -s "$1/$section" ]; then
            ok
        else
            fail "$2: expected section missing or empty: $section"
        fi
    done
}

# (a) Redaction (sed) failure -> rc!=0, no archive, staging cleaned.
test_redaction_failure_aborts() {
    new_case redact-fail
    : > "$CASE_DIR/sed.fail"

    take_archive_snapshots
    invoke_sysreport "$CASE_DIR"
    assert_eq "1" "$LAST_RC" "redact-fail: rc 1 on sed failure during redaction"
    assert_contains "Redaction failure" "$LAST_STDERR" "redact-fail: stderr mentions redaction failure"
    assert_contains "Redaction failure for collected file:" "$LAST_STDERR" "redact-fail: per-file redaction failure message"
    assert_contains "refusing to archive unredacted diagnostic data" "$LAST_STDERR" "redact-fail: refuses to archive unredacted data"
    assert_not_contains "prepare hostname pattern" "$LAST_STDERR" "redact-fail: not mislabeled as hostname pattern preparation failure"
    assert_not_contains "Redaction failure" "$LAST_STDOUT" "redact-fail: error not printed on stdout"
    assert_no_success_or_redaction_claim "$LAST_OUT" "redact-fail"
    assert_no_archive_anywhere "$CASE_DIR" "redact-fail"
    assert_no_hidden_temp_archive "$CASE_OUT_DIR" "redact-fail"
    assert_no_staging_left "$CASE_DIR" "redact-fail"
}

# (b) Success: archive mode 0600, no synthetic secret leaks, replacements
# and every expected section present, honest redaction note, clean streams.
test_success_redacts() {
    new_case success

    invoke_sysreport "$CASE_DIR"
    assert_eq "0" "$LAST_RC" "success: rc 0"
    local expected_archive="$CASE_OUT_DIR/c640-diagnostic-$FIXED_TS.tar.gz"
    assert_contains "generated successfully: $expected_archive" "$LAST_STDERR" "success: logger success line has full destination path on stderr"
    assert_not_contains "generated successfully" "$LAST_STDOUT" "success: logger success line not duplicated on stdout"
    assert_contains "community assistance: $expected_archive" "$LAST_STDOUT" "success: attachment line has full destination path on stdout"
    assert_not_contains "community assistance" "$LAST_STDERR" "success: attachment line not on stderr"
    assert_contains "Best-effort pattern-based redaction rules were applied" "$LAST_STDOUT" "success: honest redaction note on stdout"
    assert_not_contains "Best-effort pattern-based redaction rules were applied" "$LAST_STDERR" "success: redaction note not on stderr"
    assert_contains "not guaranteed anonymization" "$LAST_STDOUT" "success: notes redaction is best-effort"
    assert_contains "Review the bundle before sharing" "$LAST_STDOUT" "success: asks user to review before sharing"
    assert_not_contains "bundle is redacted" "$LAST_OUT" "success: old overclaim absent"
    assert_not_contains "Diagnostic section" "$LAST_OUT" "success: no spurious section warnings or summary"
    assert_not_contains "Diagnostic sections warnings summary" "$LAST_STDERR" "success: no spurious warning summary on stderr"

    if [ -f "$expected_archive" ]; then
        ok
    else
        fail "success: archive exists at deterministic destination path"
        return
    fi
    assert_eq "600" "$(stat -c %a "$expected_archive")" "success: archive mode 0600"

    local extract_dir="$CASE_DIR/extract"
    mkdir -p -- "$extract_dir"
    if ! tar -xzf "$expected_archive" -C "$extract_dir" 2> /dev/null; then
        fail "success: archive extracts"
        return
    fi
    ok

    assert_expected_sections_present "$extract_dir" "success"
    assert_secrets_redacted "$extract_dir" "success"
    assert_replacements_present "$extract_dir" "success"
    local battery_txt="$extract_dir/fingerprint_ec/battery.txt"
    assert_not_contains "$SECRET_BATTERY_SERIAL" "$(cat "$battery_txt")" "success: battery serial redacted"
    assert_contains "POWER_SUPPLY_SERIAL_NUMBER=<SERIAL>" "$(cat "$battery_txt")" "success: battery structured serial key redacted in place"
    assert_contains "POWER_SUPPLY_NAME=BAT0" "$(cat "$battery_txt")" "success: battery name preserved"
    assert_contains "POWER_SUPPLY_MODEL_NAME=Primary" "$(cat "$battery_txt")" "success: battery model preserved"
    assert_no_hidden_temp_archive "$CASE_OUT_DIR" "success"
    assert_no_staging_left "$CASE_DIR" "success"
}

# (b2) Archive tar headers store normalized numeric ownership with no real
# invoking username/group name, while preserving mode 0600 and valid tar.gz.
test_archive_metadata_normalized() {
    new_case archive-meta
    invoke_sysreport "$CASE_DIR"
    assert_eq "0" "$LAST_RC" "archive-meta: rc 0"

    local archive_path="$CASE_OUT_DIR/c640-diagnostic-$FIXED_TS.tar.gz"
    if [ ! -f "$archive_path" ]; then
        fail "archive-meta: archive exists"
        return
    fi
    local real_user real_group py_out=""
    real_user="$(id -un)"
    real_group="$(id -gn)"
    if py_out="$(
        python3 - "$archive_path" "$real_user" "$real_group" 2>&1 << 'PY'
import sys
import tarfile

path, real_user, real_group = sys.argv[1], sys.argv[2], sys.argv[3]
with tarfile.open(path, "r:gz") as tf:
    members = tf.getmembers()
    if not members:
        raise SystemExit("archive has no members")
    for member in members:
        if member.uid != 0 or member.gid != 0:
            raise SystemExit(
                f"member {member.name!r} has uid={member.uid} gid={member.gid}"
            )
        if member.uname != "" or member.gname != "":
            raise SystemExit(
                f"member {member.name!r} has uname={member.uname!r} gname={member.gname!r}"
            )
        if real_user and real_user in (member.uname, member.gname):
            raise SystemExit(f"member {member.name!r} stores real user {real_user!r}")
        if real_group and real_group in (member.uname, member.gname):
            raise SystemExit(f"member {member.name!r} stores real group {real_group!r}")
        if ".redact." in member.name:
            raise SystemExit(
                f"member {member.name!r} leaks temporary redaction path"
            )
print("archive metadata normalized")
PY
    )"; then
        ok
        assert_contains "archive metadata normalized" "$py_out" "archive-meta: tarfile inspection confirms normalized ownership"
    else
        fail "archive-meta: tar metadata normalization failed: $py_out"
    fi
    assert_eq "600" "$(stat -c %a "$archive_path")" "archive-meta: archive mode 0600"
    assert_no_hidden_temp_archive "$CASE_OUT_DIR" "archive-meta"
    assert_no_staging_left "$CASE_DIR" "archive-meta"
}

# (c) find/list failure -> rc!=0, no archive.
test_find_failure_aborts() {
    new_case find-fail
    : > "$CASE_DIR/find.fail"

    take_archive_snapshots
    invoke_sysreport "$CASE_DIR"
    assert_eq "1" "$LAST_RC" "find-fail: rc 1 on find failure"
    assert_contains "Redaction failure" "$LAST_STDERR" "find-fail: stderr mentions redaction/listing failure"
    assert_contains "failed to list" "$LAST_STDERR" "find-fail: stderr names listing failure"
    assert_not_contains "Redaction failure" "$LAST_STDOUT" "find-fail: error not printed on stdout"
    assert_no_success_or_redaction_claim "$LAST_OUT" "find-fail"
    assert_no_archive_anywhere "$CASE_DIR" "find-fail"
    assert_no_hidden_temp_archive "$CASE_OUT_DIR" "find-fail"
    assert_no_staging_left "$CASE_DIR" "find-fail"
}

# (c2) find succeeds with an empty list -> fail closed, no archive.
test_find_empty_success_aborts() {
    new_case find-empty
    : > "$CASE_DIR/find.empty.success"

    take_archive_snapshots
    invoke_sysreport "$CASE_DIR"
    assert_eq "1" "$LAST_RC" "find-empty: rc 1 on empty find result"
    assert_contains "Redaction failure" "$LAST_STDERR" "find-empty: stderr mentions redaction failure"
    assert_contains "empty list" "$LAST_STDERR" "find-empty: stderr names empty file list"
    assert_not_contains "Redaction failure" "$LAST_STDOUT" "find-empty: error not printed on stdout"
    assert_no_success_or_redaction_claim "$LAST_OUT" "find-empty"
    assert_no_archive_anywhere "$CASE_DIR" "find-empty"
    assert_no_hidden_temp_archive "$CASE_OUT_DIR" "find-empty"
    assert_no_staging_left "$CASE_DIR" "find-empty"
}

# (c3) Hostname fail-closed variants.
test_hostname_fail_closed() {
    local variant marker expected
    for variant in fail empty whitespace newline pattern-fail pattern-empty; do
        new_case "hostname-$variant"
        case "$variant" in
            fail) marker="hostname.fail" expected="could not determine hostname" ;;
            empty) marker="hostname.empty" expected="empty or whitespace-only" ;;
            whitespace) marker="hostname.whitespace" expected="empty or whitespace-only" ;;
            newline) marker="hostname.newline" expected="newline or control characters" ;;
            pattern-fail) marker="sed.hostname.fail" expected="prepare hostname pattern" ;;
            pattern-empty) marker="sed.hostname.empty" expected="hostname pattern is empty" ;;
        esac
        : > "$CASE_DIR/$marker"

        take_archive_snapshots
        invoke_sysreport "$CASE_DIR"
        assert_eq "1" "$LAST_RC" "hostname-$variant: rc 1"
        assert_contains "Redaction failure" "$LAST_STDERR" "hostname-$variant: explicit redaction error on stderr"
        assert_contains "$expected" "$LAST_STDERR" "hostname-$variant: specific error message"
        assert_not_contains "Redaction failure" "$LAST_STDOUT" "hostname-$variant: error not on stdout"
        case "$variant" in
            newline | pattern-fail)
                assert_contains "prepare hostname pattern" "$LAST_STDERR" "hostname-$variant: redaction pattern preparation error"
                ;;
        esac
        assert_not_contains "Redaction failure for collected file:" "$LAST_STDERR" "hostname-$variant: not mislabeled as per-file redaction failure"
        assert_not_contains "refusing to archive unredacted diagnostic data" "$LAST_STDERR" "hostname-$variant: not mislabeled as unredacted-archive refusal"
        assert_no_success_or_redaction_claim "$LAST_OUT" "hostname-$variant"
        assert_no_archive_anywhere "$CASE_DIR" "hostname-$variant"
        assert_no_hidden_temp_archive "$CASE_OUT_DIR" "hostname-$variant"
        assert_no_staging_left "$CASE_DIR" "hostname-$variant"
    done
}

# (d) Collector nonzero exit with empty output -> rc0, category warning +
# summary, archive exists.
test_collector_failure_warns() {
    new_case collector-fail
    : > "$CASE_DIR/uname.fail"

    invoke_sysreport "$CASE_DIR"
    assert_eq "0" "$LAST_RC" "collector-fail: rc 0 despite failed optional collector"
    assert_contains "Diagnostic section failed" "$LAST_STDERR" "collector-fail: warning names failed section on stderr"
    assert_not_contains "Diagnostic section failed" "$LAST_STDOUT" "collector-fail: warning not printed on stdout"
    assert_contains "exited 1 with empty output" "$LAST_STDERR" "collector-fail: warning distinguishes nonzero empty output"
    assert_contains "system/uname.txt" "$LAST_STDERR" "collector-fail: warning includes section name"
    assert_contains "Diagnostic sections warnings summary" "$LAST_STDERR" "collector-fail: final summary printed on stderr"
    assert_contains "system/uname.txt [failed-empty-output]" "$LAST_STDERR" "collector-fail: summary lists failed category"
    assert_contains "Best-effort pattern-based redaction rules were applied" "$LAST_STDOUT" "collector-fail: honest redaction note on warned bundle on stdout"
    local archive_path="$CASE_OUT_DIR/c640-diagnostic-$FIXED_TS.tar.gz"
    assert_valid_archive_0600 "$archive_path" "collector-fail"
    assert_no_hidden_temp_archive "$CASE_OUT_DIR" "collector-fail"
    assert_no_staging_left "$CASE_DIR" "collector-fail"
}

# (d2) Collector nonzero exit with partial output -> warning + summary,
# partial content retained and redacted, archive retained.
test_collector_partial_output_warns_and_redacts() {
    new_case collector-partial
    : > "$CASE_DIR/uname.partial"

    invoke_sysreport "$CASE_DIR"
    assert_eq "0" "$LAST_RC" "collector-partial: rc 0 with partial collector output"
    assert_contains "Diagnostic section incomplete" "$LAST_STDERR" "collector-partial: warning names incomplete section on stderr"
    assert_not_contains "Diagnostic section incomplete" "$LAST_STDOUT" "collector-partial: warning not printed on stdout"
    assert_contains "exited 1 with partial output" "$LAST_STDERR" "collector-partial: warning distinguishes partial output"
    assert_contains "system/uname.txt" "$LAST_STDERR" "collector-partial: warning includes section name"
    assert_contains "system/uname.txt [incomplete-partial-output]" "$LAST_STDERR" "collector-partial: summary lists incomplete category"
    assert_not_contains "$SECRET_HOSTNAME" "$LAST_OUT" "collector-partial: warning output has no hostname secret"
    assert_not_contains "$SECRET_EMAIL" "$LAST_OUT" "collector-partial: warning output has no email secret"
    assert_contains "Best-effort pattern-based redaction rules were applied" "$LAST_STDOUT" "collector-partial: honest redaction note on stdout"

    local archive_path="$CASE_OUT_DIR/c640-diagnostic-$FIXED_TS.tar.gz"
    assert_valid_archive_0600 "$archive_path" "collector-partial"
    if [ ! -f "$archive_path" ]; then
        fail "collector-partial: archive retained"
        return
    fi
    ok
    local extract_dir="$CASE_DIR/extract"
    mkdir -p -- "$extract_dir"
    if ! tar -xzf "$archive_path" -C "$extract_dir" 2> /dev/null; then
        fail "collector-partial: archive extracts"
        return
    fi
    ok
    if [ -s "$extract_dir/system/uname.txt" ]; then
        ok
    else
        fail "collector-partial: partial uname output retained in archive"
    fi
    assert_contains "<HOSTNAME>" "$(cat "$extract_dir/system/uname.txt")" "collector-partial: partial output hostname redacted"
    assert_contains "<EMAIL>" "$(cat "$extract_dir/system/uname.txt")" "collector-partial: partial output email redacted"
    assert_not_contains "$SECRET_HOSTNAME" "$(cat "$extract_dir/system/uname.txt")" "collector-partial: raw hostname absent"
    assert_not_contains "$SECRET_EMAIL" "$(cat "$extract_dir/system/uname.txt")" "collector-partial: raw email absent"
    assert_no_hidden_temp_archive "$CASE_OUT_DIR" "collector-partial"
    assert_no_staging_left "$CASE_DIR" "collector-partial"
}

# (d3) Collector exits 0 with empty output -> distinct warning + summary.
test_collector_empty_success_warns() {
    new_case collector-empty
    : > "$CASE_DIR/uname.empty"

    invoke_sysreport "$CASE_DIR"
    assert_eq "0" "$LAST_RC" "collector-empty: rc 0 when collector succeeds empty"
    assert_contains "Diagnostic section empty" "$LAST_STDERR" "collector-empty: warning names empty section on stderr"
    assert_contains "succeeded with empty output" "$LAST_STDERR" "collector-empty: warning distinguishes exit 0 empty output"
    assert_contains "system/uname.txt [empty-output]" "$LAST_STDERR" "collector-empty: summary lists empty-output category"
    assert_contains "Best-effort pattern-based redaction rules were applied" "$LAST_STDOUT" "collector-empty: honest redaction note on stdout"
    assert_valid_archive_0600 "$CASE_OUT_DIR/c640-diagnostic-$FIXED_TS.tar.gz" "collector-empty"
    assert_no_hidden_temp_archive "$CASE_OUT_DIR" "collector-empty"
    assert_no_staging_left "$CASE_DIR" "collector-empty"
}

# (d4) Missing collector tool -> distinct warning, no host binary fallback.
test_missing_tool_warns() {
    new_case missing-tool
    rm -f -- "$CASE_DIR/stubbin/aplay" "$CASE_DIR/stubbin/wpctl"

    invoke_sysreport "$CASE_DIR"
    assert_eq "0" "$LAST_RC" "missing-tool: rc 0 despite missing optional tools"
    assert_contains "missing tool 'aplay'" "$LAST_STDERR" "missing-tool: warning identifies missing aplay on stderr"
    assert_not_contains "missing tool 'aplay'" "$LAST_STDOUT" "missing-tool: warning not printed on stdout"
    assert_contains "audio/aplay.txt [missing-tool]" "$LAST_STDERR" "missing-tool: summary lists aplay missing-tool"
    assert_contains "missing tool 'wpctl'" "$LAST_STDERR" "missing-tool: warning identifies missing wpctl"
    assert_contains "audio/wpctl.txt [missing-tool]" "$LAST_STDERR" "missing-tool: summary lists wpctl missing-tool"
    assert_contains "Best-effort pattern-based redaction rules were applied" "$LAST_STDOUT" "missing-tool: honest redaction note on stdout"
    assert_valid_archive_0600 "$CASE_OUT_DIR/c640-diagnostic-$FIXED_TS.tar.gz" "missing-tool"
    assert_no_hidden_temp_archive "$CASE_OUT_DIR" "missing-tool"
    assert_no_staging_left "$CASE_DIR" "missing-tool"
}

# (d5) Absent optional sources (battery dir / cros dev nodes) -> distinct
# warning + summary, deterministic via sandbox seams.
test_absent_optional_source_warns() {
    new_case absent-source
    rm -rf -- "$CASE_BATTERY_DIR"
    rm -f -- "$CASE_DEV_DIR/cros_fp"

    invoke_sysreport "$CASE_DIR"
    assert_eq "0" "$LAST_RC" "absent-source: rc 0 when optional sources absent"
    assert_contains "optional source absent" "$LAST_STDERR" "absent-source: warning distinguishes absent source on stderr"
    assert_not_contains "optional source absent" "$LAST_STDOUT" "absent-source: warning not printed on stdout"
    assert_contains "fingerprint_ec/battery.txt [source-absent]" "$LAST_STDERR" "absent-source: summary lists battery source-absent"
    assert_contains "fingerprint_ec/dev_nodes.txt [source-absent]" "$LAST_STDERR" "absent-source: summary lists dev_nodes source-absent"
    assert_contains "Best-effort pattern-based redaction rules were applied" "$LAST_STDOUT" "absent-source: honest redaction note on stdout"
    assert_valid_archive_0600 "$CASE_OUT_DIR/c640-diagnostic-$FIXED_TS.tar.gz" "absent-source"
    assert_no_hidden_temp_archive "$CASE_OUT_DIR" "absent-source"
    assert_no_staging_left "$CASE_DIR" "absent-source"
}

# (e) Pre-planted symlink at the literal mktemp template name in the
# output dir must be ignored: the mktemp-created archive is an
# unpredictable O_EXCL regular file, so the symlink target (victim)
# stays byte-unchanged and the published archive is a regular 0600 file.
test_preplanted_symlink_ignored() {
    new_case symlink-plant
    printf 'victim-bytes-do-not-touch\n' > "$CASE_DIR/victim.txt"
    ln -s "$CASE_DIR/victim.txt" "$CASE_OUT_DIR/.c640-diagnostic-XXXXXX"

    invoke_sysreport "$CASE_DIR"
    assert_eq "0" "$LAST_RC" "symlink-plant: rc 0 on success run"
    assert_eq "victim-bytes-do-not-touch" "$(cat "$CASE_DIR/victim.txt")" "symlink-plant: victim bytes unchanged"
    if [ -L "$CASE_OUT_DIR/.c640-diagnostic-XXXXXX" ]; then
        ok
    else
        fail "symlink-plant: planted symlink itself untouched"
    fi

    local archive_path="$CASE_OUT_DIR/c640-diagnostic-$FIXED_TS.tar.gz"
    if [ -z "$archive_path" ] || [ ! -f "$archive_path" ]; then
        fail "symlink-plant: published archive exists"
        return
    fi
    ok
    if [ -f "$archive_path" ] && [ ! -L "$archive_path" ]; then
        ok
    else
        fail "symlink-plant: published archive is a regular file, not a symlink"
    fi
    assert_eq "600" "$(stat -c %a "$archive_path")" "symlink-plant: archive mode 0600"
    assert_contains "generated successfully: $archive_path" "$LAST_STDERR" "symlink-plant: success line on stderr"
    assert_contains "community assistance: $archive_path" "$LAST_STDOUT" "symlink-plant: attachment line on stdout"
    local extra_hidden=""
    extra_hidden="$(find "$CASE_OUT_DIR" -name '.c640-diagnostic-*' ! -name '.c640-diagnostic-XXXXXX' 2> /dev/null || true)"
    assert_eq "" "$extra_hidden" "symlink-plant: no extra hidden temp archive left"
    assert_no_staging_left "$CASE_DIR" "symlink-plant"
}

# (f) Final archive path pre-created as a directory -> abort nonzero,
# directory untouched, nothing published, temp archive cleaned by trap.
test_final_archive_is_directory() {
    new_case final-is-dir
    local final_dir="$CASE_OUT_DIR/c640-diagnostic-$FIXED_TS.tar.gz"
    mkdir -p -- "$final_dir"
    printf 'keep-me\n' > "$final_dir/sentinel.txt"
    local entries_before=""
    entries_before="$(find "$final_dir" -mindepth 1 -maxdepth 1 2> /dev/null | sort)"

    take_archive_snapshots
    invoke_sysreport "$CASE_DIR"
    assert_eq "1" "$LAST_RC" "final-is-dir: rc 1 when final archive path is a directory"
    assert_contains "is a directory" "$LAST_STDERR" "final-is-dir: guard message printed on stderr"
    assert_not_contains "is a directory" "$LAST_STDOUT" "final-is-dir: guard message not on stdout"
    assert_no_success_or_redaction_claim "$LAST_OUT" "final-is-dir"

    assert_no_published_archive_files "$CASE_DIR" "final-is-dir"
    assert_no_hidden_temp_archive "$CASE_OUT_DIR" "final-is-dir"
    if [ -d "$final_dir" ]; then
        ok
    else
        fail "final-is-dir: pre-created directory fixture survived (guard did not delete it)"
    fi
    assert_eq "keep-me" "$(cat "$final_dir/sentinel.txt" 2> /dev/null || true)" "final-is-dir: directory contents untouched"
    local entries_after=""
    entries_after="$(find "$final_dir" -mindepth 1 -maxdepth 1 2> /dev/null | sort)"
    assert_eq "$entries_before" "$entries_after" "final-is-dir: directory entry set unchanged"
    assert_eq "$final_dir/sentinel.txt" "$entries_before" "final-is-dir: directory contains only expected sentinel entry"
    assert_no_staging_left "$CASE_DIR" "final-is-dir"
}

# (g) Two same-second runs to the same output dir: second run must not
# overwrite first archive; chooses unique suffix and logs full final path.
test_same_second_archive_collision() {
    new_case same-second
    local first_archive="$CASE_OUT_DIR/c640-diagnostic-$FIXED_TS.tar.gz"
    local first_copy="$CASE_DIR/first-copy.tar.gz"

    invoke_sysreport "$CASE_DIR"
    assert_eq "0" "$LAST_RC" "same-second: first run rc 0"
    if [ ! -f "$first_archive" ]; then
        fail "same-second: first archive created at base path"
        return
    fi
    ok
    cp -- "$first_archive" "$first_copy"
    local first_meta=""
    first_meta="$(stat -c '%s:%a' "$first_archive")"

    invoke_sysreport "$CASE_DIR"
    assert_eq "0" "$LAST_RC" "same-second: second run rc 0"
    local second_archive="$CASE_OUT_DIR/c640-diagnostic-${FIXED_TS}_1.tar.gz"
    if [ -f "$second_archive" ]; then
        ok
    else
        fail "same-second: second run published unique suffixed archive"
    fi
    if cmp -s -- "$first_archive" "$first_copy"; then
        ok
    else
        fail "same-second: first archive bytes were overwritten"
    fi
    assert_eq "$first_meta" "$(stat -c '%s:%a' "$first_archive")" "same-second: first archive metadata unchanged"
    assert_eq "600" "$(stat -c %a "$second_archive" 2> /dev/null || true)" "same-second: second archive mode 0600"
    assert_contains "generated successfully: $second_archive" "$LAST_STDERR" "same-second: success line logs full suffixed destination path on stderr"
    assert_contains "community assistance: $second_archive" "$LAST_STDOUT" "same-second: attachment line logs full suffixed destination path on stdout"
    if tar -tzf "$first_archive" > /dev/null 2>&1; then
        ok
    else
        fail "same-second: first archive remains valid tar.gz"
    fi
    if tar -tzf "$second_archive" > /dev/null 2>&1; then
        ok
    else
        fail "same-second: second archive is valid tar.gz"
    fi
    local count=""
    count="$(find "$CASE_OUT_DIR" -maxdepth 1 -type f -name 'c640-diagnostic-*.tar.gz' 2> /dev/null | wc -l | tr -d ' ')"
    assert_eq "2" "$count" "same-second: both archives survive"
    assert_no_hidden_temp_archive "$CASE_OUT_DIR" "same-second"
    assert_no_staging_left "$CASE_DIR" "same-second"
}

# (h) Directory collision race during publish -> abort nonzero, raced
# directory untouched, temp archive cleaned, nothing else published.
test_publish_directory_race_aborts() {
    new_case publish-race
    : > "$CASE_DIR/mv.race.dir"
    local raced_dir="$CASE_OUT_DIR/c640-diagnostic-$FIXED_TS.tar.gz"

    take_archive_snapshots
    invoke_sysreport "$CASE_DIR"
    assert_eq "1" "$LAST_RC" "publish-race: rc 1 on directory race at publish"
    assert_contains "is a directory" "$LAST_STDERR" "publish-race: stderr names directory collision"
    assert_not_contains "is a directory" "$LAST_STDOUT" "publish-race: error not on stdout"
    assert_no_success_or_redaction_claim "$LAST_OUT" "publish-race"
    assert_no_published_archive_files "$CASE_DIR" "publish-race"
    assert_no_hidden_temp_archive "$CASE_OUT_DIR" "publish-race"
    if [ -d "$raced_dir" ]; then
        ok
    else
        fail "publish-race: raced directory left untouched"
    fi
    assert_eq "do-not-touch" "$(cat "$raced_dir/sentinel" 2> /dev/null || true)" "publish-race: raced directory contents untouched"
    local raced_entries=""
    raced_entries="$(find "$raced_dir" -mindepth 1 -maxdepth 1 2> /dev/null | sort)"
    assert_eq "$raced_dir/sentinel" "$raced_entries" "publish-race: raced directory contains only expected sentinel entry"
    assert_no_staging_left "$CASE_DIR" "publish-race"
}

# (i) Publish mv failure -> abort nonzero, temp cleaned, no archive.
test_publish_mv_failure_aborts() {
    new_case publish-mv-fail
    : > "$CASE_DIR/mv.publish.fail"

    take_archive_snapshots
    invoke_sysreport "$CASE_DIR"
    assert_eq "1" "$LAST_RC" "publish-mv-fail: rc 1 on publish mv failure"
    assert_contains "Failed to publish diagnostic archive" "$LAST_STDERR" "publish-mv-fail: explicit publish error on stderr"
    assert_not_contains "Failed to publish diagnostic archive" "$LAST_STDOUT" "publish-mv-fail: error not on stdout"
    assert_no_success_or_redaction_claim "$LAST_OUT" "publish-mv-fail"
    assert_no_archive_anywhere "$CASE_DIR" "publish-mv-fail"
    assert_no_hidden_temp_archive "$CASE_OUT_DIR" "publish-mv-fail"
    assert_no_staging_left "$CASE_DIR" "publish-mv-fail"
}

# (j) Redacted-file replacement mv failure -> hard redaction abort.
test_redaction_replace_mv_failure_aborts() {
    new_case redact-mv-fail
    : > "$CASE_DIR/mv.redact.fail"

    take_archive_snapshots
    invoke_sysreport "$CASE_DIR"
    assert_eq "1" "$LAST_RC" "redact-mv-fail: rc 1 on redaction replacement mv failure"
    assert_contains "Redaction failure" "$LAST_STDERR" "redact-mv-fail: explicit redaction failure on stderr"
    assert_contains "could not replace collected file" "$LAST_STDERR" "redact-mv-fail: names replacement failure"
    assert_not_contains "Redaction failure" "$LAST_STDOUT" "redact-mv-fail: error not on stdout"
    assert_no_success_or_redaction_claim "$LAST_OUT" "redact-mv-fail"
    assert_no_archive_anywhere "$CASE_DIR" "redact-mv-fail"
    assert_no_hidden_temp_archive "$CASE_OUT_DIR" "redact-mv-fail"
    assert_no_staging_left "$CASE_DIR" "redact-mv-fail"
}

# (k) Redaction temp mktemp failure -> hard redaction abort.
test_redaction_mktemp_failure_aborts() {
    new_case redact-mktemp-fail
    : > "$CASE_DIR/mktemp.redact.fail"

    take_archive_snapshots
    invoke_sysreport "$CASE_DIR"
    assert_eq "1" "$LAST_RC" "redact-mktemp-fail: rc 1 on redaction temp mktemp failure"
    assert_contains "Redaction failure" "$LAST_STDERR" "redact-mktemp-fail: explicit redaction failure on stderr"
    assert_contains "temporary redacted file" "$LAST_STDERR" "redact-mktemp-fail: names temp creation failure"
    assert_not_contains "Redaction failure" "$LAST_STDOUT" "redact-mktemp-fail: error not on stdout"
    assert_no_success_or_redaction_claim "$LAST_OUT" "redact-mktemp-fail"
    assert_no_archive_anywhere "$CASE_DIR" "redact-mktemp-fail"
    assert_no_hidden_temp_archive "$CASE_OUT_DIR" "redact-mktemp-fail"
    assert_no_staging_left "$CASE_DIR" "redact-mktemp-fail"
}

# (l) Archive mktemp failure -> explicit log_error, abort no archive.
test_archive_mktemp_failure_aborts() {
    new_case archive-mktemp-fail
    : > "$CASE_DIR/mktemp.archive.fail"

    take_archive_snapshots
    invoke_sysreport "$CASE_DIR"
    assert_eq "1" "$LAST_RC" "archive-mktemp-fail: rc 1 on archive mktemp failure"
    assert_contains "Failed to create temporary archive" "$LAST_STDERR" "archive-mktemp-fail: explicit log_error on stderr"
    assert_not_contains "Failed to create temporary archive" "$LAST_STDOUT" "archive-mktemp-fail: error not on stdout"
    assert_no_success_or_redaction_claim "$LAST_OUT" "archive-mktemp-fail"
    assert_no_archive_anywhere "$CASE_DIR" "archive-mktemp-fail"
    assert_no_hidden_temp_archive "$CASE_OUT_DIR" "archive-mktemp-fail"
    assert_no_staging_left "$CASE_DIR" "archive-mktemp-fail"
}

# (m) tar failure -> abort nonzero, partial temp archive cleaned by trap.
test_tar_failure_aborts() {
    new_case tar-fail
    : > "$CASE_DIR/tar.fail"

    take_archive_snapshots
    invoke_sysreport "$CASE_DIR"
    assert_eq "1" "$LAST_RC" "tar-fail: rc 1 on tar failure"
    assert_contains "Failed to create diagnostic archive" "$LAST_STDERR" "tar-fail: explicit tar error on stderr"
    assert_not_contains "Failed to create diagnostic archive" "$LAST_STDOUT" "tar-fail: error not on stdout"
    assert_no_success_or_redaction_claim "$LAST_OUT" "tar-fail"
    assert_no_archive_anywhere "$CASE_DIR" "tar-fail"
    assert_no_hidden_temp_archive "$CASE_OUT_DIR" "tar-fail"
    assert_no_staging_left "$CASE_DIR" "tar-fail"
}

test_tar_nondefault_tape_config_does_not_redirect() {
    new_case tar-tape-redirect
    CASE_TAPE="$CASE_DIR/tape-device.tar"

    take_archive_snapshots
    invoke_sysreport "$CASE_DIR"
    CASE_TAPE=""

    assert_eq "0" "$LAST_RC" "tar-tape-redirect: rc 0 with inherited TAPE set"
    assert_contains "generated successfully" "$LAST_STDERR" "tar-tape-redirect: success logged on stderr"
    assert_contains "community assistance:" "$LAST_STDOUT" "tar-tape-redirect: attachment line on stdout"
    assert_not_contains "Failed to create diagnostic archive" "$LAST_OUT" "tar-tape-redirect: no archive failure"
    assert_not_contains "temporary archive is missing, unreadable, or incomplete" "$LAST_OUT" "tar-tape-redirect: no empty/incomplete archive error"
    assert_no_staging_left "$CASE_DIR" "tar-tape-redirect"

    local archive_count=0
    local archive=""
    for archive in "$CASE_OUT_DIR"/c640-diagnostic-*.tar.gz; do
        if [ -e "$archive" ]; then
            archive_count=$((archive_count + 1))
        fi
    done
    assert_eq "1" "$archive_count" "tar-tape-redirect: exactly one archive in output dir"
    local out_archive="$CASE_OUT_DIR/c640-diagnostic-$FIXED_TS.tar.gz"
    assert_valid_archive_0600 "$out_archive" "tar-tape-redirect"
    if [ ! -e "$CASE_DIR/tape-device.tar" ]; then
        ok
    else
        fail "tar-tape-redirect: TAPE target must not be created"
    fi
}

test_tar_empty_success_aborts() {
    new_case tar-empty
    : > "$CASE_DIR/tar.empty"

    take_archive_snapshots
    invoke_sysreport "$CASE_DIR"
    assert_eq "1" "$LAST_RC" "tar-empty: rc 1 on successful-but-empty archive"
    assert_contains "temporary archive is missing, unreadable, or incomplete" "$LAST_STDERR" "tar-empty: explicit incomplete-archive error on stderr"
    assert_not_contains "temporary archive is missing, unreadable, or incomplete" "$LAST_STDOUT" "tar-empty: error not on stdout"
    assert_no_success_or_redaction_claim "$LAST_OUT" "tar-empty"
    assert_no_archive_anywhere "$CASE_DIR" "tar-empty"
    assert_no_hidden_temp_archive "$CASE_OUT_DIR" "tar-empty"
    assert_no_staging_left "$CASE_DIR" "tar-empty"
}

# (n) chmod failure -> abort nonzero, temp archive cleaned by trap.
test_chmod_failure_aborts() {
    new_case chmod-fail
    : > "$CASE_DIR/chmod.fail"

    take_archive_snapshots
    invoke_sysreport "$CASE_DIR"
    assert_eq "1" "$LAST_RC" "chmod-fail: rc 1 on chmod failure"
    assert_contains "Failed to set restrictive permissions" "$LAST_STDERR" "chmod-fail: explicit chmod error on stderr"
    assert_not_contains "Failed to set restrictive permissions" "$LAST_STDOUT" "chmod-fail: error not on stdout"
    assert_no_success_or_redaction_claim "$LAST_OUT" "chmod-fail"
    assert_no_archive_anywhere "$CASE_DIR" "chmod-fail"
    assert_no_hidden_temp_archive "$CASE_OUT_DIR" "chmod-fail"
    assert_no_staging_left "$CASE_DIR" "chmod-fail"
}

# (o) Output-dir mkdir failure (path is an existing file) -> abort
# nonzero, explicit non-redaction error, staging cleaned.
test_output_dir_mkdir_failure_aborts() {
    new_case outdir-mkdir-fail
    CASE_OUT_DIR="$CASE_DIR/output-is-file"
    printf 'not-a-directory\n' > "$CASE_OUT_DIR"

    take_archive_snapshots
    invoke_sysreport "$CASE_DIR"
    assert_eq "1" "$LAST_RC" "outdir-mkdir-fail: rc 1 when output dir creation fails"
    assert_contains "Failed to create archive destination directory" "$LAST_STDERR" "outdir-mkdir-fail: explicit destination error on stderr"
    assert_not_contains "Failed to create archive destination directory" "$LAST_STDOUT" "outdir-mkdir-fail: error not on stdout"
    assert_not_contains "Redaction failure" "$LAST_OUT" "outdir-mkdir-fail: not mislabeled as redaction failure"
    assert_no_success_or_redaction_claim "$LAST_OUT" "outdir-mkdir-fail"
    assert_eq "not-a-directory" "$(cat "$CASE_OUT_DIR")" "outdir-mkdir-fail: existing file path untouched"
    assert_no_archive_anywhere "$CASE_DIR" "outdir-mkdir-fail"
    assert_no_staging_left "$CASE_DIR" "outdir-mkdir-fail"
}

wait_for_nonempty_file() {
    local path="$1"
    local max_iterations="${2:-800}"
    local waited=0
    while [ ! -s "$path" ] && [ "$waited" -lt "$max_iterations" ]; do
        sleep 0.01
        waited=$((waited + 1))
    done
    [ -s "$path" ]
}

wait_for_pid_exit() {
    local pid="$1"
    local max_iterations="${2:-800}"
    local waited=0
    while kill -0 "$pid" 2> /dev/null && [ "$waited" -lt "$max_iterations" ]; do
        sleep 0.01
        waited=$((waited + 1))
    done
    ! kill -0 "$pid" 2> /dev/null
}

# (p) TERM/INT/HUP during hung tar -> conventional 128+signal exit, active
# child terminated by the script (test signals ONLY the script PID), staging/
# file-list/temp archive cleaned, no archive.
run_hung_tar_signal_case() {
    local sig="$1"
    local expected_code="$2"
    local prefix="sig${sig}"
    new_case "signal-${sig}"
    : > "$CASE_DIR/tar.hang"
    take_archive_snapshots

    (
        trap - INT
        exec "$REAL_ENV" \
            "PATH=$CASE_DIR/bin:$CASE_DIR/stubbin" \
            "TMPDIR=$CASE_DIR/tmp" \
            "LOG_FILE=$CASE_DIR/sysreport.log" \
            "STUB_CASE_DIR=$CASE_DIR" \
            "STUB_FIXED_TIMESTAMP=$FIXED_TS" \
            "SECRET_HOSTNAME=$SECRET_HOSTNAME" \
            "C640_SYSREPORT_OUTPUT_DIR=$CASE_OUT_DIR" \
            "C640_SYSREPORT_BATTERY_DIR=$CASE_BATTERY_DIR" \
            "C640_SYSREPORT_DEV_DIR=$CASE_DEV_DIR" \
            "$REAL_BASH" "$REPO_ROOT/scripts/sysreport.sh"
    ) > "$CASE_DIR/out.txt" 2> "$CASE_DIR/err.txt" &
    local script_pid=$!

    if ! wait_for_nonempty_file "$CASE_DIR/tar.pid"; then
        kill -KILL "$script_pid" 2> /dev/null || true
        wait "$script_pid" 2> /dev/null || true
        fail "$prefix: sysreport reached hung tar stub before timeout"
        return
    fi

    local stub_pid=""
    stub_pid="$(cat "$CASE_DIR/tar.pid" 2> /dev/null || true)"
    kill -"$sig" "$script_pid" 2> /dev/null || true

    if ! wait_for_pid_exit "$script_pid"; then
        kill -KILL "$script_pid" 2> /dev/null || true
        wait "$script_pid" 2> /dev/null || true
        fail "$prefix: sysreport exited within timeout after SIG${sig}"
        return
    fi
    LAST_RC=0
    wait "$script_pid" || LAST_RC=$?
    if [ -n "$stub_pid" ] && kill -0 "$stub_pid" 2> /dev/null; then
        fail "$prefix: hung tar stub child left alive (not terminated by script)"
    else
        ok
    fi
    LAST_STDOUT="$(cat "$CASE_DIR/out.txt" 2> /dev/null || true)"
    LAST_STDERR="$(cat "$CASE_DIR/err.txt" 2> /dev/null || true)"
    LAST_OUT="$LAST_STDOUT
$LAST_STDERR"
    assert_eq "$expected_code" "$LAST_RC" "$prefix: conventional ${expected_code} exit code"
    assert_contains "interrupted by SIG${sig}" "$LAST_STDERR" "$prefix: interruption warning logged on stderr"
    assert_not_contains "interrupted by SIG${sig}" "$LAST_STDOUT" "$prefix: interruption warning not on stdout"
    assert_contains "no archive published" "$LAST_STDERR" "$prefix: warning honestly notes no archive published"
    assert_no_success_or_redaction_claim "$LAST_OUT" "$prefix"
    assert_no_archive_anywhere "$CASE_DIR" "$prefix"
    assert_no_hidden_temp_archive "$CASE_OUT_DIR" "$prefix"
    assert_no_staging_left "$CASE_DIR" "$prefix"
}

test_signal_cleanup() {
    run_hung_tar_signal_case TERM 143
    run_hung_tar_signal_case INT 130
    run_hung_tar_signal_case HUP 129
}

# (q) Signal after the archive has been published but before the script
# exits -> warn that the archive is already published (not "no archive"),
# keep the archive, clean staging, exit 143.
test_signal_after_publish_is_honest() {
    new_case signal-after-publish
    : > "$CASE_DIR/mv.publish.hang"
    take_archive_snapshots

    (
        trap - INT
        exec "$REAL_ENV" \
            "PATH=$CASE_DIR/bin:$CASE_DIR/stubbin" \
            "TMPDIR=$CASE_DIR/tmp" \
            "LOG_FILE=$CASE_DIR/sysreport.log" \
            "STUB_CASE_DIR=$CASE_DIR" \
            "STUB_FIXED_TIMESTAMP=$FIXED_TS" \
            "SECRET_HOSTNAME=$SECRET_HOSTNAME" \
            "C640_SYSREPORT_OUTPUT_DIR=$CASE_OUT_DIR" \
            "C640_SYSREPORT_BATTERY_DIR=$CASE_BATTERY_DIR" \
            "C640_SYSREPORT_DEV_DIR=$CASE_DEV_DIR" \
            "$REAL_BASH" "$REPO_ROOT/scripts/sysreport.sh"
    ) > "$CASE_DIR/out.txt" 2> "$CASE_DIR/err.txt" &
    local script_pid=$!

    if ! wait_for_nonempty_file "$CASE_DIR/mv.pid"; then
        kill -KILL "$script_pid" 2> /dev/null || true
        wait "$script_pid" 2> /dev/null || true
        fail "signal-after-publish: sysreport published and reached hanging mv stub before timeout"
        return
    fi
    local stub_pid=""
    stub_pid="$(cat "$CASE_DIR/mv.pid" 2> /dev/null || true)"
    kill -TERM "$script_pid" 2> /dev/null || true
    if ! wait_for_pid_exit "$script_pid"; then
        kill -KILL "$script_pid" 2> /dev/null || true
        wait "$script_pid" 2> /dev/null || true
        fail "signal-after-publish: sysreport exited within timeout after SIGTERM"
        return
    fi
    LAST_RC=0
    wait "$script_pid" || LAST_RC=$?
    if [ -n "$stub_pid" ] && kill -0 "$stub_pid" 2> /dev/null; then
        fail "signal-after-publish: hung mv stub child left alive"
    else
        ok
    fi
    LAST_STDOUT="$(cat "$CASE_DIR/out.txt" 2> /dev/null || true)"
    LAST_STDERR="$(cat "$CASE_DIR/err.txt" 2> /dev/null || true)"
    LAST_OUT="$LAST_STDOUT
$LAST_STDERR"
    local expected_archive="$CASE_OUT_DIR/c640-diagnostic-$FIXED_TS.tar.gz"
    assert_eq "143" "$LAST_RC" "signal-after-publish: conventional 143 exit code"
    assert_contains "interrupted by SIGTERM" "$LAST_STDERR" "signal-after-publish: interruption warning on stderr"
    assert_contains "archive already published: $expected_archive" "$LAST_STDERR" "signal-after-publish: warning reports published archive path"
    assert_not_contains "no archive published" "$LAST_STDERR" "signal-after-publish: does not misreport no archive"
    assert_not_contains "interrupted by SIGTERM" "$LAST_STDOUT" "signal-after-publish: warning not on stdout"
    assert_valid_archive_0600 "$expected_archive" "signal-after-publish"
    assert_no_hidden_temp_archive "$CASE_OUT_DIR" "signal-after-publish"
    assert_no_staging_left "$CASE_DIR" "signal-after-publish"
}

# (q2) Signal after publish when the destination becomes uninspectable after
# rename -> warn with honest unverified wording (not "no archive", not
# "archive already published"), keep the archive, clean staging, exit 143.
test_signal_after_publish_uninspectable_dest_is_honest() {
    new_case signal-after-publish-uninspectable
    : > "$CASE_DIR/mv.publish.hang"
    : > "$CASE_DIR/mv.publish.uninspectable_dest"
    take_archive_snapshots

    (
        trap - INT
        exec "$REAL_ENV" \
            "PATH=$CASE_DIR/bin:$CASE_DIR/stubbin" \
            "TMPDIR=$CASE_DIR/tmp" \
            "LOG_FILE=$CASE_DIR/sysreport.log" \
            "STUB_CASE_DIR=$CASE_DIR" \
            "STUB_FIXED_TIMESTAMP=$FIXED_TS" \
            "SECRET_HOSTNAME=$SECRET_HOSTNAME" \
            "C640_SYSREPORT_OUTPUT_DIR=$CASE_OUT_DIR" \
            "C640_SYSREPORT_BATTERY_DIR=$CASE_BATTERY_DIR" \
            "C640_SYSREPORT_DEV_DIR=$CASE_DEV_DIR" \
            "$REAL_BASH" "$REPO_ROOT/scripts/sysreport.sh"
    ) > "$CASE_DIR/out.txt" 2> "$CASE_DIR/err.txt" &
    local script_pid=$!

    if ! wait_for_nonempty_file "$CASE_DIR/mv.pid"; then
        chmod 700 -- "$CASE_OUT_DIR" 2> /dev/null || true
        find "$CASE_OUT_DIR" -mindepth 1 -maxdepth 1 -type d -name '.c640-diagnostic-*' -exec chmod 700 {} \; -exec rm -rf -- {} + 2> /dev/null || true
        kill -KILL "$script_pid" 2> /dev/null || true
        wait "$script_pid" 2> /dev/null || true
        fail "signal-after-publish-uninspectable: sysreport published and reached hanging mv stub before timeout"
        return
    fi
    local stub_pid=""
    stub_pid="$(cat "$CASE_DIR/mv.pid" 2> /dev/null || true)"
    kill -TERM "$script_pid" 2> /dev/null || true
    if ! wait_for_pid_exit "$script_pid"; then
        chmod 700 -- "$CASE_OUT_DIR" 2> /dev/null || true
        find "$CASE_OUT_DIR" -mindepth 1 -maxdepth 1 -type d -name '.c640-diagnostic-*' -exec chmod 700 {} \; -exec rm -rf -- {} + 2> /dev/null || true
        kill -KILL "$script_pid" 2> /dev/null || true
        wait "$script_pid" 2> /dev/null || true
        fail "signal-after-publish-uninspectable: sysreport exited within timeout after SIGTERM"
        return
    fi
    LAST_RC=0
    wait "$script_pid" || LAST_RC=$?
    chmod 700 -- "$CASE_OUT_DIR" 2> /dev/null || true
    find "$CASE_OUT_DIR" -mindepth 1 -maxdepth 1 -type d -name '.c640-diagnostic-*' -exec chmod 700 {} \; -exec rm -rf -- {} + 2> /dev/null || true
    if [ -n "$stub_pid" ] && kill -0 "$stub_pid" 2> /dev/null; then
        fail "signal-after-publish-uninspectable: hung mv stub child left alive"
    else
        ok
    fi
    LAST_STDOUT="$(cat "$CASE_DIR/out.txt" 2> /dev/null || true)"
    LAST_STDERR="$(cat "$CASE_DIR/err.txt" 2> /dev/null || true)"
    LAST_OUT="$LAST_STDOUT
$LAST_STDERR"
    local expected_archive="$CASE_OUT_DIR/c640-diagnostic-$FIXED_TS.tar.gz"
    assert_eq "143" "$LAST_RC" "signal-after-publish-uninspectable: conventional 143 exit code"
    assert_contains "interrupted by SIGTERM" "$LAST_STDERR" "signal-after-publish-uninspectable: interruption warning on stderr"
    assert_contains "publish outcome for $expected_archive is unverified" "$LAST_STDERR" "signal-after-publish-uninspectable: warning reports unverified publish outcome"
    assert_contains "may exist at the destination" "$LAST_STDERR" "signal-after-publish-uninspectable: warning notes destination may contain archive"
    assert_not_contains "no archive published" "$LAST_STDERR" "signal-after-publish-uninspectable: does not misreport no archive published"
    assert_not_contains "archive already published" "$LAST_STDERR" "signal-after-publish-uninspectable: does not claim verified publication"
    assert_not_contains "no archive" "$LAST_STDERR" "signal-after-publish-uninspectable: does not claim no archive"
    assert_not_contains "interrupted by SIGTERM" "$LAST_STDOUT" "signal-after-publish-uninspectable: warning not on stdout"
    assert_valid_archive_0600 "$expected_archive" "signal-after-publish-uninspectable"
    assert_no_hidden_temp_archive "$CASE_OUT_DIR" "signal-after-publish-uninspectable"
    assert_no_staging_left "$CASE_DIR" "signal-after-publish-uninspectable"
}

# (r) Adjacent repeated hostnames on one line separated by comma, '=', and
# spaces (plus back-to-back) are all redacted without boundary consumption.
test_hostname_adjacent_redaction() {
    new_case hostname-adjacent
    : > "$CASE_DIR/lspci.adjacent"

    invoke_sysreport "$CASE_DIR"
    assert_eq "0" "$LAST_RC" "hostname-adjacent: rc 0"
    local archive_path="$CASE_OUT_DIR/c640-diagnostic-$FIXED_TS.tar.gz"
    assert_valid_archive_0600 "$archive_path" "hostname-adjacent"
    if [ ! -f "$archive_path" ]; then
        return
    fi
    local extract_dir="$CASE_DIR/extract"
    mkdir -p -- "$extract_dir"
    if ! tar -xzf "$archive_path" -C "$extract_dir" 2> /dev/null; then
        fail "hostname-adjacent: archive extracts"
        return
    fi
    ok
    local lspci_file="$extract_dir/hardware/lspci.txt"
    if [ ! -f "$lspci_file" ]; then
        fail "hostname-adjacent: lspci output present"
        return
    fi
    local lspci_content=""
    lspci_content="$(cat "$lspci_file")"
    assert_eq "hosts=<HOSTNAME>,<HOSTNAME>=<HOSTNAME> <HOSTNAME><HOSTNAME> end" \
        "$lspci_content" "hostname-adjacent: all adjacent hostname occurrences redacted"
    assert_not_contains "$SECRET_HOSTNAME" "$lspci_content" "hostname-adjacent: raw hostname absent"
    assert_no_hidden_temp_archive "$CASE_OUT_DIR" "hostname-adjacent"
    assert_no_staging_left "$CASE_DIR" "hostname-adjacent"
}

# (s) Hostname containing '/', regex metacharacters, the chosen delimiter,
# and backslash is escaped so literal occurrences are all redacted.
test_hostname_metachar_redaction() {
    new_case hostname-meta
    CASE_HOSTNAME='c640/a.b+c(d)[e]{1}?|^$*#\host'
    : > "$CASE_DIR/lspci.adjacent"

    invoke_sysreport "$CASE_DIR"
    assert_eq "0" "$LAST_RC" "hostname-meta: rc 0"
    local archive_path="$CASE_OUT_DIR/c640-diagnostic-$FIXED_TS.tar.gz"
    assert_valid_archive_0600 "$archive_path" "hostname-meta"
    if [ ! -f "$archive_path" ]; then
        return
    fi
    local extract_dir="$CASE_DIR/extract"
    mkdir -p -- "$extract_dir"
    if ! tar -xzf "$archive_path" -C "$extract_dir" 2> /dev/null; then
        fail "hostname-meta: archive extracts"
        return
    fi
    ok
    if grep -R -qF -- "$CASE_HOSTNAME" "$extract_dir" 2> /dev/null; then
        fail "hostname-meta: metacharacter hostname leaked into bundle"
    else
        ok
    fi
    local lspci_content=""
    lspci_content="$(cat "$extract_dir/hardware/lspci.txt")"
    assert_eq "hosts=<HOSTNAME>,<HOSTNAME>=<HOSTNAME> <HOSTNAME><HOSTNAME> end" \
        "$lspci_content" "hostname-meta: all adjacent metacharacter hostname occurrences redacted"
    assert_contains "<HOSTNAME>" "$(cat "$extract_dir/system/uname.txt")" "hostname-meta: hostname redacted in uname output"
    assert_no_hidden_temp_archive "$CASE_OUT_DIR" "hostname-meta"
    assert_no_staging_left "$CASE_DIR" "hostname-meta"
}

# (t) Staging subdirectory mkdir failure -> explicit contextual log_error,
# rc1, no archive, output fixture untouched, staging cleaned.
test_hostname_short_fqdn_forms_redacted() {
    # R75-13: cover ordinary short/FQDN hostname counterparts with bounded
    # matching; do not over-redact very short derived names.
    local expected_archive extract_dir lspci_file lspci_content

    # Case A: FQDN primary -> derived short form is also redacted.
    new_case hostname-fqdn-primary
    CASE_HOSTNAME="myhost.example.test"
    CASE_HOSTNAME_ALT="myhost"
    invoke_sysreport "$CASE_DIR"
    assert_eq "0" "$LAST_RC" "hostname-fqdn-primary: rc 0"
    expected_archive="$CASE_OUT_DIR/c640-diagnostic-$FIXED_TS.tar.gz"
    if [ ! -f "$expected_archive" ]; then
        fail "hostname-fqdn-primary: archive published"
    else
        ok
        extract_dir="$CASE_DIR/extract"
        mkdir -p -- "$extract_dir"
        if tar -xzf "$expected_archive" -C "$extract_dir" 2> /dev/null; then
            ok
            lspci_file="$extract_dir/hardware/lspci.txt"
            lspci_content="$(cat "$lspci_file" 2> /dev/null || true)"
            assert_not_contains "myhost.example.test" "$lspci_content" "hostname-fqdn-primary: fqdn redacted"
            assert_not_contains "alt-host=myhost" "$lspci_content" "hostname-fqdn-primary: short alt redacted"
            assert_not_contains "example.test" "$lspci_content" "hostname-fqdn-primary: no residual domain suffix"
            assert_contains "host=<HOSTNAME>" "$lspci_content" "hostname-fqdn-primary: primary marker present"
            assert_contains "alt-host=<HOSTNAME>" "$lspci_content" "hostname-fqdn-primary: short alt marker present"
            if grep -R -qF -- "myhost.example.test" "$extract_dir" 2> /dev/null; then
                fail "hostname-fqdn-primary: fqdn leaked elsewhere"
            else
                ok
            fi
            if grep -R -qF -- "example.test" "$extract_dir" 2> /dev/null; then
                fail "hostname-fqdn-primary: residual domain suffix leaked elsewhere"
            else
                ok
            fi
            if grep -R -qF -- "myhost" "$extract_dir" 2> /dev/null; then
                fail "hostname-fqdn-primary: short hostname leaked elsewhere"
            else
                ok
            fi
        else
            fail "hostname-fqdn-primary: archive extracts"
        fi
    fi

    # Case B: short primary -> hostname -d composes FQDN that is redacted.
    new_case hostname-short-primary
    CASE_HOSTNAME="myhost"
    CASE_HOSTNAME_DOMAIN="example.test"
    CASE_HOSTNAME_ALT="myhost.example.test"
    invoke_sysreport "$CASE_DIR"
    assert_eq "0" "$LAST_RC" "hostname-short-primary: rc 0"
    expected_archive="$CASE_OUT_DIR/c640-diagnostic-$FIXED_TS.tar.gz"
    if [ ! -f "$expected_archive" ]; then
        fail "hostname-short-primary: archive published"
    else
        ok
        extract_dir="$CASE_DIR/extract"
        mkdir -p -- "$extract_dir"
        if tar -xzf "$expected_archive" -C "$extract_dir" 2> /dev/null; then
            ok
            lspci_file="$extract_dir/hardware/lspci.txt"
            lspci_content="$(cat "$lspci_file" 2> /dev/null || true)"
            assert_not_contains "myhost.example.test" "$lspci_content" "hostname-short-primary: fqdn alt redacted"
            assert_not_contains "host=myhost" "$lspci_content" "hostname-short-primary: short primary redacted"
            assert_not_contains "example.test" "$lspci_content" "hostname-short-primary: no residual domain suffix (partial-replacement guard)"
            assert_contains "host=<HOSTNAME>" "$lspci_content" "hostname-short-primary: short primary replaced"
            assert_contains "alt-host=<HOSTNAME>" "$lspci_content" "hostname-short-primary: fqdn alt fully replaced"
            if grep -R -qF -- "myhost.example.test" "$extract_dir" 2> /dev/null; then
                fail "hostname-short-primary: fqdn leaked elsewhere"
            else
                ok
            fi
            if grep -R -qF -- "example.test" "$extract_dir" 2> /dev/null; then
                fail "hostname-short-primary: residual domain suffix leaked elsewhere (partial replacement)"
            else
                ok
            fi
        else
            fail "hostname-short-primary: archive extracts"
        fi
    fi

    # Case C: derived short name is too short/common (<6) -> do not over-redact.
    new_case hostname-short-guard
    CASE_HOSTNAME="c640.local"
    CASE_HOSTNAME_ALT="c640"
    invoke_sysreport "$CASE_DIR"
    assert_eq "0" "$LAST_RC" "hostname-short-guard: rc 0"
    expected_archive="$CASE_OUT_DIR/c640-diagnostic-$FIXED_TS.tar.gz"
    if [ ! -f "$expected_archive" ]; then
        fail "hostname-short-guard: archive published"
    else
        ok
        extract_dir="$CASE_DIR/extract"
        mkdir -p -- "$extract_dir"
        if tar -xzf "$expected_archive" -C "$extract_dir" 2> /dev/null; then
            ok
            lspci_content="$(cat "$extract_dir/hardware/lspci.txt" 2> /dev/null || true)"
            assert_not_contains "c640.local" "$lspci_content" "hostname-short-guard: primary fqdn redacted"
            local dmi_content=""
            dmi_content="$(cat "$extract_dir/hardware/dmi_product" 2> /dev/null || true)"
            assert_contains "HP Pro c640" "$dmi_content" "hostname-short-guard: product token preserved (no over-redaction)"
        else
            fail "hostname-short-guard: archive extracts"
        fi
    fi
}

test_staging_mkdir_failure_aborts() {
    new_case staging-mkdir-fail
    printf 'output-fixture\n' > "$CASE_OUT_DIR/fixture.txt"
    : > "$CASE_DIR/mkdir.staging.fail"

    take_archive_snapshots
    invoke_sysreport "$CASE_DIR"
    assert_eq "1" "$LAST_RC" "staging-mkdir-fail: rc 1 on staging mkdir failure"
    assert_contains "Failed to create staging directory for hardware" "$LAST_STDERR" "staging-mkdir-fail: explicit contextual staging error"
    assert_contains "aborting without creating an archive." "$LAST_STDERR" "staging-mkdir-fail: explicit abort message"
    assert_not_contains "Failed to create staging directory" "$LAST_STDOUT" "staging-mkdir-fail: error not on stdout"
    assert_not_contains "Redaction failure" "$LAST_OUT" "staging-mkdir-fail: not mislabeled as redaction failure"
    assert_no_success_or_redaction_claim "$LAST_OUT" "staging-mkdir-fail"
    assert_no_archive_anywhere "$CASE_DIR" "staging-mkdir-fail"
    assert_no_hidden_temp_archive "$CASE_OUT_DIR" "staging-mkdir-fail"
    assert_eq "output-fixture" "$(cat "$CASE_OUT_DIR/fixture.txt")" "staging-mkdir-fail: output fixture untouched"
    assert_no_staging_left "$CASE_DIR" "staging-mkdir-fail"
}

# (u) Staging mktemp -d failure -> explicit error, rc1, no archive, cleanup,
# output fixture untouched.
test_staging_mktemp_failure_aborts() {
    new_case staging-mktemp-fail
    printf 'output-fixture\n' > "$CASE_OUT_DIR/fixture.txt"
    : > "$CASE_DIR/mktemp.staging.fail"

    take_archive_snapshots
    invoke_sysreport "$CASE_DIR"
    assert_eq "1" "$LAST_RC" "staging-mktemp-fail: rc 1 on staging mktemp failure"
    assert_contains "Failed to create temporary staging directory; aborting without creating an archive." \
        "$LAST_STDERR" "staging-mktemp-fail: exact staging mktemp error"
    assert_not_contains "Failed to create temporary staging directory" "$LAST_STDOUT" "staging-mktemp-fail: error not on stdout"
    assert_no_success_or_redaction_claim "$LAST_OUT" "staging-mktemp-fail"
    assert_no_archive_anywhere "$CASE_DIR" "staging-mktemp-fail"
    assert_no_hidden_temp_archive "$CASE_OUT_DIR" "staging-mktemp-fail"
    assert_eq "output-fixture" "$(cat "$CASE_OUT_DIR/fixture.txt")" "staging-mktemp-fail: output fixture untouched"
    assert_no_staging_left "$CASE_DIR" "staging-mktemp-fail"
}

# (v) File-list mktemp failure -> explicit redaction error, rc1, no archive,
# staging cleaned.
test_file_list_mktemp_failure_aborts() {
    new_case filelist-mktemp-fail
    : > "$CASE_DIR/mktemp.filelist.fail"

    take_archive_snapshots
    invoke_sysreport "$CASE_DIR"
    assert_eq "1" "$LAST_RC" "filelist-mktemp-fail: rc 1 on file-list mktemp failure"
    assert_contains "Redaction failure: could not create temporary file list; aborting without creating an archive." \
        "$LAST_STDERR" "filelist-mktemp-fail: exact file-list mktemp error"
    assert_not_contains "Redaction failure" "$LAST_STDOUT" "filelist-mktemp-fail: error not on stdout"
    assert_no_success_or_redaction_claim "$LAST_OUT" "filelist-mktemp-fail"
    assert_no_archive_anywhere "$CASE_DIR" "filelist-mktemp-fail"
    assert_no_hidden_temp_archive "$CASE_OUT_DIR" "filelist-mktemp-fail"
    assert_no_staging_left "$CASE_DIR" "filelist-mktemp-fail"
}

# (w) Battery directory exists but uevent is missing -> source-absent
# category, not failed-empty-output, and archive still produced.
test_battery_dir_without_uevent_source_absent() {
    new_case battery-no-uevent
    rm -f -- "$CASE_BATTERY_DIR/uevent"

    invoke_sysreport "$CASE_DIR"
    assert_eq "0" "$LAST_RC" "battery-no-uevent: rc 0"
    assert_contains "optional source absent" "$LAST_STDERR" "battery-no-uevent: warning says optional source absent"
    assert_contains "fingerprint_ec/battery.txt [source-absent]" "$LAST_STDERR" "battery-no-uevent: summary lists source-absent"
    assert_not_contains "Diagnostic section failed" "$LAST_STDERR" "battery-no-uevent: not failed-empty-output"
    assert_not_contains "failed-empty-output" "$LAST_STDERR" "battery-no-uevent: no failed-empty-output category"
    assert_contains "Best-effort pattern-based redaction rules were applied" "$LAST_STDOUT" "battery-no-uevent: honest redaction note on stdout"
    assert_valid_archive_0600 "$CASE_OUT_DIR/c640-diagnostic-$FIXED_TS.tar.gz" "battery-no-uevent"
    assert_no_hidden_temp_archive "$CASE_OUT_DIR" "battery-no-uevent"
    assert_no_staging_left "$CASE_DIR" "battery-no-uevent"
}

# (x) Missing cat and ls tools -> rc0, exact missing-tool warnings and
# summary entries, valid 0600 archive, staging clean.
test_missing_cat_and_ls_tools_warn() {
    local tool section
    for tool in cat ls; do
        new_case "missing-tool-${tool}"
        rm -f -- "$CASE_DIR/stubbin/$tool"

        invoke_sysreport "$CASE_DIR"
        assert_eq "0" "$LAST_RC" "missing-tool-${tool}: rc 0"
        if [ "$tool" = "cat" ]; then
            for section in \
                hardware/dmi_product \
                hardware/dmi_family \
                hardware/bios_version \
                system/cmdline.txt \
                system/os-release.txt \
                system/mem_sleep.txt \
                fingerprint_ec/battery.txt; do
                assert_contains "Diagnostic section unavailable (missing tool 'cat'): ${section}" \
                    "$LAST_STDERR" "missing-tool-cat: exact warning for ${section}"
                assert_contains "${section} [missing-tool]" \
                    "$LAST_STDERR" "missing-tool-cat: summary entry for ${section}"
            done
        else
            assert_contains "Diagnostic section unavailable (missing tool 'ls'): fingerprint_ec/dev_nodes.txt" \
                "$LAST_STDERR" "missing-tool-ls: exact warning for dev_nodes"
            assert_contains "fingerprint_ec/dev_nodes.txt [missing-tool]" \
                "$LAST_STDERR" "missing-tool-ls: summary entry for dev_nodes"
        fi
        assert_not_contains "Diagnostic section unavailable" "$LAST_STDOUT" "missing-tool-${tool}: warnings not on stdout"
        assert_contains "Best-effort pattern-based redaction rules were applied" \
            "$LAST_STDOUT" "missing-tool-${tool}: honest redaction note on stdout"
        assert_valid_archive_0600 "$CASE_OUT_DIR/c640-diagnostic-$FIXED_TS.tar.gz" "missing-tool-${tool}"
        assert_no_hidden_temp_archive "$CASE_OUT_DIR" "missing-tool-${tool}"
        assert_no_staging_left "$CASE_DIR" "missing-tool-${tool}"
    done
}

# (y) mv stub recreates the vacated temporary path inside the private temp
# directory after real mv -> real archive published at base, rc0, no _1,
# private temp directory (and recreated entry inside it) cleaned safely.
test_publish_temp_recreated_after_mv() {
    new_case publish-recreate-temp
    : > "$CASE_DIR/mv.recreate.temp"

    invoke_sysreport "$CASE_DIR"
    assert_eq "0" "$LAST_RC" "publish-recreate-temp: rc 0"
    local archive_path="$CASE_OUT_DIR/c640-diagnostic-$FIXED_TS.tar.gz"
    local suffixed_path="$CASE_OUT_DIR/c640-diagnostic-${FIXED_TS}_1.tar.gz"
    assert_valid_archive_0600 "$archive_path" "publish-recreate-temp"
    if [ -e "$suffixed_path" ] || [ -L "$suffixed_path" ]; then
        fail "publish-recreate-temp: no _1 suffix archive created"
    else
        ok
    fi
    local attacker_path=""
    attacker_path="$(cat "$CASE_DIR/attacker.temp.path" 2> /dev/null || true)"
    case "$attacker_path" in
        */.c640-diagnostic-*/archive.tar.gz)
            ok
            ;;
        *)
            fail "publish-recreate-temp: recreated path was inside private temp dir (got: '$attacker_path')"
            ;;
    esac
    if [ ! -e "$attacker_path" ] && [ ! -L "$attacker_path" ]; then
        ok
    else
        fail "publish-recreate-temp: recreated entry removed with private temp dir"
    fi
    assert_no_hidden_temp_archive "$CASE_OUT_DIR" "publish-recreate-temp"
    assert_contains "generated successfully: $archive_path" "$LAST_STDERR" "publish-recreate-temp: success line logs base path on stderr"
    assert_contains "community assistance: $archive_path" "$LAST_STDOUT" "publish-recreate-temp: attachment line logs base path on stdout"
    assert_no_staging_left "$CASE_DIR" "publish-recreate-temp"
}

# (z) One-shot mv race creates a regular file at dst during first publish ->
# both survive, archive published at _1, full suffix path logged.
test_publish_race_regular_file_at_destination() {
    new_case publish-race-regular
    : > "$CASE_DIR/mv.race.regular.once"

    invoke_sysreport "$CASE_DIR"
    assert_eq "0" "$LAST_RC" "publish-race-regular: rc 0 after suffix retry"
    local base_path="$CASE_OUT_DIR/c640-diagnostic-$FIXED_TS.tar.gz"
    local suffixed_path="$CASE_OUT_DIR/c640-diagnostic-${FIXED_TS}_1.tar.gz"
    if [ -f "$base_path" ] && [ ! -L "$base_path" ]; then
        ok
    else
        fail "publish-race-regular: raced regular file survives at base path"
    fi
    assert_eq "raced-attacker-regular" "$(cat "$base_path" 2> /dev/null || true)" "publish-race-regular: raced file contents untouched"
    assert_valid_archive_0600 "$suffixed_path" "publish-race-regular"
    assert_contains "generated successfully: $suffixed_path" "$LAST_STDERR" "publish-race-regular: success line logs full _1 path on stderr"
    assert_contains "community assistance: $suffixed_path" "$LAST_STDOUT" "publish-race-regular: attachment line logs full _1 path on stdout"
    local count=""
    count="$(find "$CASE_OUT_DIR" -maxdepth 1 -type f -name 'c640-diagnostic-*.tar.gz' 2> /dev/null | wc -l | tr -d ' ')"
    assert_eq "2" "$count" "publish-race-regular: both raced file and archive survive"
    assert_no_hidden_temp_archive "$CASE_OUT_DIR" "publish-race-regular"
    assert_no_staging_left "$CASE_DIR" "publish-race-regular"
}

# (aa) Pre-existing symlink at final base path pointing to victim -> victim
# and symlink untouched, archive published at _1, full path logged.
test_publish_existing_symlink_collision() {
    new_case publish-symlink-collision
    printf 'victim-bytes-do-not-touch\n' > "$CASE_DIR/victim.txt"
    local base_path="$CASE_OUT_DIR/c640-diagnostic-$FIXED_TS.tar.gz"
    local suffixed_path="$CASE_OUT_DIR/c640-diagnostic-${FIXED_TS}_1.tar.gz"
    ln -s "$CASE_DIR/victim.txt" "$base_path"

    invoke_sysreport "$CASE_DIR"
    assert_eq "0" "$LAST_RC" "publish-symlink-collision: rc 0 after suffix retry"
    if [ -L "$base_path" ]; then
        ok
    else
        fail "publish-symlink-collision: pre-existing symlink at base path untouched"
    fi
    assert_eq "$CASE_DIR/victim.txt" "$(readlink -- "$base_path" 2> /dev/null || true)" "publish-symlink-collision: symlink target unchanged"
    assert_eq "victim-bytes-do-not-touch" "$(cat "$CASE_DIR/victim.txt")" "publish-symlink-collision: victim bytes unchanged"
    assert_valid_archive_0600 "$suffixed_path" "publish-symlink-collision"
    assert_contains "generated successfully: $suffixed_path" "$LAST_STDERR" "publish-symlink-collision: success line logs full _1 path on stderr"
    assert_contains "community assistance: $suffixed_path" "$LAST_STDOUT" "publish-symlink-collision: attachment line logs full _1 path on stdout"
    assert_no_hidden_temp_archive "$CASE_OUT_DIR" "publish-symlink-collision"
    assert_no_staging_left "$CASE_DIR" "publish-symlink-collision"
}

# (ab) Pre-existing broken symlink at final base path -> symlink untouched,
# archive published at _1.
test_publish_existing_broken_symlink_collision() {
    new_case publish-broken-symlink
    local base_path="$CASE_OUT_DIR/c640-diagnostic-$FIXED_TS.tar.gz"
    local suffixed_path="$CASE_OUT_DIR/c640-diagnostic-${FIXED_TS}_1.tar.gz"
    ln -s "$CASE_DIR/no-such-victim" "$base_path"

    invoke_sysreport "$CASE_DIR"
    assert_eq "0" "$LAST_RC" "publish-broken-symlink: rc 0 after suffix retry"
    if [ -L "$base_path" ] && [ ! -e "$base_path" ]; then
        ok
    else
        fail "publish-broken-symlink: pre-existing broken symlink at base path untouched"
    fi
    assert_valid_archive_0600 "$suffixed_path" "publish-broken-symlink"
    assert_contains "generated successfully: $suffixed_path" "$LAST_STDERR" "publish-broken-symlink: success line logs full _1 path on stderr"
    assert_no_hidden_temp_archive "$CASE_OUT_DIR" "publish-broken-symlink"
    assert_no_staging_left "$CASE_DIR" "publish-broken-symlink"
}

# (ac) Publish mv failure that replaces the source path inside the private
# temp dir with a different inode -> fail closed without moving attacker
# file or publishing an archive; cleanup removes the private temp workspace
# safely without leaking hidden temp entries.
test_publish_source_replaced_fail_closed() {
    new_case publish-source-replaced
    : > "$CASE_DIR/mv.publish.replace.fail"

    take_archive_snapshots
    invoke_sysreport "$CASE_DIR"
    assert_eq "1" "$LAST_RC" "publish-source-replaced: rc 1 when temporary archive identity changes"
    assert_contains "temporary archive was replaced or disappeared" "$LAST_STDERR" "publish-source-replaced: fail-closed identity error on stderr"
    assert_not_contains "temporary archive was replaced or disappeared" "$LAST_STDOUT" "publish-source-replaced: error not on stdout"
    assert_no_success_or_redaction_claim "$LAST_OUT" "publish-source-replaced"
    assert_no_published_archive_files "$CASE_DIR" "publish-source-replaced"
    local attacker_path=""
    attacker_path="$(cat "$CASE_DIR/attacker.temp.path" 2> /dev/null || true)"
    case "$attacker_path" in
        */.c640-diagnostic-*/archive.tar.gz)
            ok
            ;;
        *)
            fail "publish-source-replaced: replaced path was inside private temp dir (got: '$attacker_path')"
            ;;
    esac
    if [ ! -e "$attacker_path" ] && [ ! -L "$attacker_path" ]; then
        ok
    else
        fail "publish-source-replaced: private temp dir cleanup removed replacement entry"
    fi
    assert_no_hidden_temp_archive "$CASE_OUT_DIR" "publish-source-replaced"
    assert_no_staging_left "$CASE_DIR" "publish-source-replaced"
}

# (ad) Relative TMPDIR with a leading dash and leading-dash output/battery/dev
# paths -> canonicalized staging path works, archive succeeds.
test_relative_and_leading_dash_paths_succeed() {
    new_case relative-paths
    mkdir -p -- "$CASE_DIR/-tmp" "$CASE_DIR/-out" \
        "$CASE_DIR/-sys/class/power_supply/BAT0" "$CASE_DIR/-dev"
    : > "$CASE_DIR/-sys/class/power_supply/BAT0/uevent"
    : > "$CASE_DIR/-dev/cros_fp"

    local rc=0
    (
        cd -- "$CASE_DIR" || exit 1
        exec "$REAL_ENV" \
            "PATH=$CASE_DIR/bin:$CASE_DIR/stubbin" \
            "TMPDIR=-tmp" \
            "LOG_FILE=$CASE_DIR/sysreport.log" \
            "STUB_CASE_DIR=$CASE_DIR" \
            "STUB_FIXED_TIMESTAMP=$FIXED_TS" \
            "SECRET_HOSTNAME=$SECRET_HOSTNAME" \
            "C640_SYSREPORT_OUTPUT_DIR=-out" \
            "C640_SYSREPORT_BATTERY_DIR=-sys/class/power_supply/BAT0" \
            "C640_SYSREPORT_DEV_DIR=-dev" \
            "$REAL_BASH" "$REPO_ROOT/scripts/sysreport.sh"
    ) > "$CASE_DIR/out.txt" 2> "$CASE_DIR/err.txt" || rc=$?
    LAST_RC="$rc"
    LAST_STDOUT="$(cat "$CASE_DIR/out.txt" 2> /dev/null || true)"
    LAST_STDERR="$(cat "$CASE_DIR/err.txt" 2> /dev/null || true)"
    LAST_OUT="$LAST_STDOUT
$LAST_STDERR"

    assert_eq "0" "$LAST_RC" "relative-paths: rc 0 with relative leading-dash paths"
    assert_not_contains "Diagnostic section" "$LAST_OUT" "relative-paths: no spurious section warnings"
    local archive_path="$CASE_DIR/-out/c640-diagnostic-$FIXED_TS.tar.gz"
    assert_valid_archive_0600 "$archive_path" "relative-paths"
    assert_contains "generated successfully: -out/c640-diagnostic-$FIXED_TS.tar.gz" "$LAST_STDERR" "relative-paths: success line on stderr"
    assert_contains "community assistance: -out/c640-diagnostic-$FIXED_TS.tar.gz" "$LAST_STDOUT" "relative-paths: attachment line on stdout"
    if [ -f "$archive_path" ]; then
        local extract_dir="$CASE_DIR/extract"
        mkdir -p -- "$extract_dir"
        if tar -xzf "$archive_path" -C "$extract_dir" 2> /dev/null; then
            ok
        else
            fail "relative-paths: archive extracts"
        fi
        if [ -s "$extract_dir/fingerprint_ec/battery.txt" ]; then
            ok
        else
            fail "relative-paths: leading-dash battery path collected"
        fi
        if [ -s "$extract_dir/fingerprint_ec/dev_nodes.txt" ]; then
            ok
        else
            fail "relative-paths: leading-dash dev path collected"
        fi
    fi
    local staging_left=""
    staging_left="$(find "$CASE_DIR/-tmp" -maxdepth 1 -name 'c640-sysreport-*' 2> /dev/null || true)"
    assert_eq "" "$staging_left" "relative-paths: staging cleaned from relative TMPDIR"
    assert_no_hidden_temp_archive "$CASE_DIR/-out" "relative-paths"
}

# (ae) A second TERM/INT arriving while cleanup is in progress (slow rm)
# must be ignored so staging/file-list/temp archive are still removed and
# the first signal's exit status is preserved.
run_cleanup_second_signal_case() {
    local second_sig="$1"
    local prefix="cleanup-second-${second_sig}"
    new_case "cleanup-second-${second_sig}"
    : > "$CASE_DIR/tar.hang"
    : > "$CASE_DIR/rm.cleanup.slow"
    take_archive_snapshots

    (
        trap - INT
        exec "$REAL_ENV" \
            "PATH=$CASE_DIR/bin:$CASE_DIR/stubbin" \
            "TMPDIR=$CASE_DIR/tmp" \
            "LOG_FILE=$CASE_DIR/sysreport.log" \
            "STUB_CASE_DIR=$CASE_DIR" \
            "STUB_FIXED_TIMESTAMP=$FIXED_TS" \
            "SECRET_HOSTNAME=$SECRET_HOSTNAME" \
            "C640_SYSREPORT_OUTPUT_DIR=$CASE_OUT_DIR" \
            "C640_SYSREPORT_BATTERY_DIR=$CASE_BATTERY_DIR" \
            "C640_SYSREPORT_DEV_DIR=$CASE_DEV_DIR" \
            "$REAL_BASH" "$REPO_ROOT/scripts/sysreport.sh"
    ) > "$CASE_DIR/out.txt" 2> "$CASE_DIR/err.txt" &
    local script_pid=$!

    if ! wait_for_nonempty_file "$CASE_DIR/tar.pid"; then
        kill -KILL "$script_pid" 2> /dev/null || true
        wait "$script_pid" 2> /dev/null || true
        fail "$prefix: sysreport reached hung tar stub before timeout"
        return
    fi
    kill -TERM "$script_pid" 2> /dev/null || true
    if ! wait_for_nonempty_file "$CASE_DIR/rm.started"; then
        kill -KILL "$script_pid" 2> /dev/null || true
        wait "$script_pid" 2> /dev/null || true
        fail "$prefix: sysreport entered slow cleanup rm before timeout"
        return
    fi
    kill -"$second_sig" "$script_pid" 2> /dev/null || true
    if ! wait_for_pid_exit "$script_pid"; then
        kill -KILL "$script_pid" 2> /dev/null || true
        wait "$script_pid" 2> /dev/null || true
        fail "$prefix: sysreport completed cleanup within timeout after second SIG${second_sig}"
        return
    fi
    LAST_RC=0
    wait "$script_pid" || LAST_RC=$?
    LAST_STDOUT="$(cat "$CASE_DIR/out.txt" 2> /dev/null || true)"
    LAST_STDERR="$(cat "$CASE_DIR/err.txt" 2> /dev/null || true)"
    LAST_OUT="$LAST_STDOUT
$LAST_STDERR"
    assert_eq "143" "$LAST_RC" "$prefix: preserves first SIGTERM exit status"
    assert_contains "interrupted by SIGTERM" "$LAST_STDERR" "$prefix: first interruption warning on stderr"
    assert_contains "no archive published" "$LAST_STDERR" "$prefix: warning honestly notes no archive published"
    assert_no_success_or_redaction_claim "$LAST_OUT" "$prefix"
    assert_no_archive_anywhere "$CASE_DIR" "$prefix"
    assert_no_hidden_temp_archive "$CASE_OUT_DIR" "$prefix"
    assert_no_staging_left "$CASE_DIR" "$prefix"
}

test_cleanup_ignores_second_signal() {
    run_cleanup_second_signal_case TERM
    run_cleanup_second_signal_case INT
}

# (af) TERM/INT/HUP deferred while foreground redaction replacement mv hangs
# -> mv runs as background active child; signal only script PID, active mv
# stub terminated, prompt 143 exit, cleanup no archive/leak.
test_redaction_replace_mv_signal_cleanup() {
    new_case redact-mv-hang
    : > "$CASE_DIR/mv.redact.hang"
    take_archive_snapshots

    (
        trap - INT
        exec "$REAL_ENV" \
            "PATH=$CASE_DIR/bin:$CASE_DIR/stubbin" \
            "TMPDIR=$CASE_DIR/tmp" \
            "LOG_FILE=$CASE_DIR/sysreport.log" \
            "STUB_CASE_DIR=$CASE_DIR" \
            "STUB_FIXED_TIMESTAMP=$FIXED_TS" \
            "SECRET_HOSTNAME=$SECRET_HOSTNAME" \
            "C640_SYSREPORT_OUTPUT_DIR=$CASE_OUT_DIR" \
            "C640_SYSREPORT_BATTERY_DIR=$CASE_BATTERY_DIR" \
            "C640_SYSREPORT_DEV_DIR=$CASE_DEV_DIR" \
            "$REAL_BASH" "$REPO_ROOT/scripts/sysreport.sh"
    ) > "$CASE_DIR/out.txt" 2> "$CASE_DIR/err.txt" &
    local script_pid=$!

    if ! wait_for_nonempty_file "$CASE_DIR/mv.redact.pid"; then
        kill -KILL "$script_pid" 2> /dev/null || true
        wait "$script_pid" 2> /dev/null || true
        fail "redact-mv-hang: sysreport reached hung redaction mv stub before timeout"
        return
    fi
    local stub_pid=""
    stub_pid="$(cat "$CASE_DIR/mv.redact.pid" 2> /dev/null || true)"
    kill -TERM "$script_pid" 2> /dev/null || true
    if ! wait_for_pid_exit "$script_pid"; then
        kill -KILL "$script_pid" 2> /dev/null || true
        wait "$script_pid" 2> /dev/null || true
        fail "redact-mv-hang: sysreport exited within timeout after SIGTERM"
        return
    fi
    LAST_RC=0
    wait "$script_pid" || LAST_RC=$?
    if [ -n "$stub_pid" ] && kill -0 "$stub_pid" 2> /dev/null; then
        fail "redact-mv-hang: hung redaction mv stub child left alive"
    else
        ok
    fi
    LAST_STDOUT="$(cat "$CASE_DIR/out.txt" 2> /dev/null || true)"
    LAST_STDERR="$(cat "$CASE_DIR/err.txt" 2> /dev/null || true)"
    LAST_OUT="$LAST_STDOUT
$LAST_STDERR"
    assert_eq "143" "$LAST_RC" "redact-mv-hang: conventional 143 exit code"
    assert_contains "interrupted by SIGTERM" "$LAST_STDERR" "redact-mv-hang: interruption warning on stderr"
    assert_not_contains "interrupted by SIGTERM" "$LAST_STDOUT" "redact-mv-hang: interruption warning not on stdout"
    assert_contains "no archive published" "$LAST_STDERR" "redact-mv-hang: warning honestly notes no archive published"
    assert_no_success_or_redaction_claim "$LAST_OUT" "redact-mv-hang"
    assert_no_archive_anywhere "$CASE_DIR" "redact-mv-hang"
    assert_no_hidden_temp_archive "$CASE_OUT_DIR" "redact-mv-hang"
    assert_no_staging_left "$CASE_DIR" "redact-mv-hang"
}

# (ag) Temporary archive identity stat failure -> explicit error, rc1, and
# cleanup removes the just-created hidden temp archive/staging/file list.
test_archive_identity_stat_failure_aborts() {
    new_case archive-stat-fail
    : > "$CASE_DIR/stat.archive.fail"

    take_archive_snapshots
    invoke_sysreport "$CASE_DIR"
    assert_eq "1" "$LAST_RC" "archive-stat-fail: rc 1 when temp archive identity stat fails"
    assert_contains "Failed to verify temporary archive is a regular non-symlink file with a recorded identity" \
        "$LAST_STDERR" "archive-stat-fail: explicit identity verification error on stderr"
    assert_not_contains "Failed to verify temporary archive" "$LAST_STDOUT" "archive-stat-fail: error not on stdout"
    assert_no_success_or_redaction_claim "$LAST_OUT" "archive-stat-fail"
    assert_no_archive_anywhere "$CASE_DIR" "archive-stat-fail"
    assert_no_hidden_temp_archive "$CASE_OUT_DIR" "archive-stat-fail"
    assert_no_staging_left "$CASE_DIR" "archive-stat-fail"
}

# (ah) Temp archive path swapped to a symlink pointing at a victim file right
# after the initial identity stat -> tar and chmod use the already-open fd so
# the victim is untouched, identity recheck aborts fail-closed, no archive is
# published, and the private temp dir is cleaned without following symlinks.
test_archive_temp_symlink_race_untouched() {
    new_case archive-race-symlink
    printf 'victim-bytes-do-not-touch\n' > "$CASE_DIR/victim.txt"
    chmod 644 -- "$CASE_DIR/victim.txt"
    local victim_mode_before=""
    victim_mode_before="$(stat -c '%a' -- "$CASE_DIR/victim.txt" 2> /dev/null || true)"
    assert_eq "644" "$victim_mode_before" "archive-race-symlink: victim mode fixture normalized to 644"
    : > "$CASE_DIR/stat.archive.race.symlink"

    take_archive_snapshots
    invoke_sysreport "$CASE_DIR"
    assert_eq "1" "$LAST_RC" "archive-race-symlink: rc 1 when temp path is swapped to symlink"
    assert_contains "temporary archive identity changed or disappeared" "$LAST_STDERR" \
        "archive-race-symlink: fail-closed identity error on stderr"
    assert_not_contains "temporary archive identity changed or disappeared" "$LAST_STDOUT" \
        "archive-race-symlink: error not on stdout"
    assert_no_success_or_redaction_claim "$LAST_OUT" "archive-race-symlink"
    assert_eq "victim-bytes-do-not-touch" "$(cat "$CASE_DIR/victim.txt" 2> /dev/null || true)" \
        "archive-race-symlink: symlink victim bytes untouched"
    if [ -f "$CASE_DIR/victim.txt" ] && [ ! -L "$CASE_DIR/victim.txt" ]; then
        ok
    else
        fail "archive-race-symlink: victim remains a regular non-symlink file"
    fi
    assert_eq "$victim_mode_before" \
        "$(stat -c '%a' -- "$CASE_DIR/victim.txt" 2> /dev/null || true)" \
        "archive-race-symlink: symlink victim mode unchanged (chmod used fd, not path)"
    if [ -f "$CASE_DIR/stat.archive.race.done" ]; then
        ok
    else
        fail "archive-race-symlink: race fixture swapped temp path during identity check"
    fi
    assert_no_archive_anywhere "$CASE_DIR" "archive-race-symlink"
    assert_no_hidden_temp_archive "$CASE_OUT_DIR" "archive-race-symlink"
    assert_no_staging_left "$CASE_DIR" "archive-race-symlink"
}

# (ai) Destination identity stat fails after a successful rename -> exit
# nonzero with honest unverified wording (not claiming no archive), preserve
# the archive now at the destination, and clean temp/staging.
test_publish_after_rename_stat_failure_honest() {
    new_case publish-stat-fail
    : > "$CASE_DIR/stat.published.fail"

    invoke_sysreport "$CASE_DIR"
    local archive_path="$CASE_OUT_DIR/c640-diagnostic-$FIXED_TS.tar.gz"
    assert_eq "1" "$LAST_RC" "publish-stat-fail: rc 1 when published identity verification fails"
    assert_contains "Failed to verify published archive at $archive_path" "$LAST_STDERR" \
        "publish-stat-fail: verification failure names destination on stderr"
    assert_contains "unverified" "$LAST_STDERR" \
        "publish-stat-fail: reports publish outcome as unverified"
    assert_contains "may exist at the destination" "$LAST_STDERR" \
        "publish-stat-fail: notes archive may exist at destination"
    assert_not_contains "Failed to verify published archive" "$LAST_STDOUT" \
        "publish-stat-fail: verification error not on stdout"
    assert_not_contains "without publishing an archive" "$LAST_STDERR" \
        "publish-stat-fail: does not claim no archive after successful rename"
    assert_not_contains "no archive was published" "$LAST_STDERR" \
        "publish-stat-fail: does not falsely claim no archive published"
    assert_not_contains "temporary archive was replaced or disappeared" "$LAST_STDERR" \
        "publish-stat-fail: not misreported as temp replacement failure"
    assert_no_success_or_redaction_claim "$LAST_OUT" "publish-stat-fail"
    assert_valid_archive_0600 "$archive_path" "publish-stat-fail"
    assert_no_hidden_temp_archive "$CASE_OUT_DIR" "publish-stat-fail"
    assert_no_staging_left "$CASE_DIR" "publish-stat-fail"
}

# (ai2) Destination becomes uninspectable after a successful rename (e.g.
# OUTPUT_DIR perms deny traversal) -> exit nonzero with honest unverified
# wording (not claiming no archive), preserve the archive at the destination,
# and clean staging. Restores perms after invoke so assertions can inspect.
test_publish_uninspectable_dest_after_rename_honest() {
    new_case "publish-uninspectable-dest-No such file or directory"
    : > "$CASE_DIR/mv.publish.uninspectable_dest"

    invoke_sysreport "$CASE_DIR"
    chmod 700 -- "$CASE_OUT_DIR" 2> /dev/null || true
    find "$CASE_OUT_DIR" -mindepth 1 -maxdepth 1 -type d -name '.c640-diagnostic-*' -exec chmod 700 {} \; -exec rm -rf -- {} + 2> /dev/null || true

    local archive_path="$CASE_OUT_DIR/c640-diagnostic-$FIXED_TS.tar.gz"
    assert_eq "1" "$LAST_RC" "publish-uninspectable-dest: rc 1 when published destination becomes uninspectable"
    assert_contains "Failed to verify published archive at $archive_path" "$LAST_STDERR" \
        "publish-uninspectable-dest: verification failure names destination on stderr"
    assert_contains "unverified" "$LAST_STDERR" \
        "publish-uninspectable-dest: reports publish outcome as unverified"
    assert_contains "may exist at the destination" "$LAST_STDERR" \
        "publish-uninspectable-dest: notes archive may exist at destination"
    assert_not_contains "Failed to verify published archive" "$LAST_STDOUT" \
        "publish-uninspectable-dest: verification error not on stdout"
    assert_not_contains "without publishing an archive" "$LAST_STDERR" \
        "publish-uninspectable-dest: does not claim no archive after successful rename"
    assert_not_contains "no archive was published" "$LAST_STDERR" \
        "publish-uninspectable-dest: does not falsely claim no archive published"
    assert_not_contains "no archive published" "$LAST_STDERR" \
        "publish-uninspectable-dest: does not claim no archive published"
    assert_not_contains "temporary archive was replaced or disappeared" "$LAST_STDERR" \
        "publish-uninspectable-dest: not misreported as temp replacement failure"
    assert_no_success_or_redaction_claim "$LAST_OUT" "publish-uninspectable-dest"
    assert_valid_archive_0600 "$archive_path" "publish-uninspectable-dest"
    assert_no_hidden_temp_archive "$CASE_OUT_DIR" "publish-uninspectable-dest"
    assert_no_staging_left "$CASE_DIR" "publish-uninspectable-dest"
}

# (aj) Setgid OUTPUT_DIR makes mktemp -d inherit SGID (mode 2700); the
# script clears the inherited SGID via its O_NOFOLLOW backend and publishes
# a regular 0600 archive while cleaning the private subdirectory.
test_sgid_output_dir_succeeds() {
    new_case sgid-output-dir
    if ! chmod g+s -- "$CASE_OUT_DIR" 2> /dev/null; then
        echo "SKIP: sgid-output-dir: filesystem cannot set setgid bit" >&2
        return
    fi
    local out_mode=""
    out_mode="$(stat -c '%a' -- "$CASE_OUT_DIR" 2> /dev/null || true)"
    case "$out_mode" in
        2* | 3*) ;;
        *)
            echo "SKIP: sgid-output-dir: setgid bit not effective (mode '$out_mode')" >&2
            return
            ;;
    esac

    invoke_sysreport "$CASE_DIR"
    assert_eq "0" "$LAST_RC" "sgid-output-dir: rc 0 under SGID output dir"
    local archive_path="$CASE_OUT_DIR/c640-diagnostic-$FIXED_TS.tar.gz"
    assert_valid_archive_0600 "$archive_path" "sgid-output-dir"
    assert_contains "generated successfully: $archive_path" "$LAST_STDERR" \
        "sgid-output-dir: success line on stderr"
    assert_contains "community assistance: $archive_path" "$LAST_STDOUT" \
        "sgid-output-dir: attachment line on stdout"
    assert_eq "$out_mode" "$(stat -c '%a' -- "$CASE_OUT_DIR" 2> /dev/null || true)" \
        "sgid-output-dir: output dir mode/SGID unchanged"
    assert_no_hidden_temp_archive "$CASE_OUT_DIR" "sgid-output-dir"
    local leftover_dirs=""
    leftover_dirs="$(find "$CASE_OUT_DIR" -mindepth 1 -maxdepth 1 -type d 2> /dev/null || true)"
    assert_eq "" "$leftover_dirs" "sgid-output-dir: private temp subdir cleaned"
    assert_no_staging_left "$CASE_DIR" "sgid-output-dir"
}

# (ak) Failure to clear the inherited SGID bit fails closed before archive
# creation/redaction publishing, with explicit error and cleanup. Needs a
# real SGID output dir so the clear is attempted at all (a plain 0700 temp
# dir needs no clear), and fails the python3 clear backend.
test_archive_sgid_clear_failure_aborts() {
    new_case archive-sgid-chmod-fail
    if ! chmod g+s -- "$CASE_OUT_DIR" 2> /dev/null; then
        echo "SKIP: sgid-chmod-fail: filesystem cannot set setgid bit" >&2
        return
    fi
    case "$(stat -c '%a' -- "$CASE_OUT_DIR" 2> /dev/null || true)" in
        2* | 3*) ;;
        *)
            echo "SKIP: sgid-chmod-fail: setgid bit not effective" >&2
            return
            ;;
    esac
    : > "$CASE_DIR/sgid.clear.fail"

    take_archive_snapshots
    invoke_sysreport "$CASE_DIR"
    assert_eq "1" "$LAST_RC" "sgid-chmod-fail: rc 1 when clearing inherited SGID fails"
    assert_contains "Failed to clear inherited setgid bit on temporary archive directory" \
        "$LAST_STDERR" "sgid-chmod-fail: explicit setgid-clear error on stderr"
    assert_not_contains "Failed to clear inherited setgid bit" "$LAST_STDOUT" \
        "sgid-chmod-fail: error not on stdout"
    assert_no_success_or_redaction_claim "$LAST_OUT" "sgid-chmod-fail"
    assert_no_archive_anywhere "$CASE_DIR" "sgid-chmod-fail"
    assert_no_hidden_temp_archive "$CASE_OUT_DIR" "sgid-chmod-fail"
    assert_no_staging_left "$CASE_DIR" "sgid-chmod-fail"
}

# (al) Temp archive dir path swapped to a symlink pointing at a 2755 victim
# directory between mktemp -d and the identity capture -> capture rejects the
# symlink before any clear is attempted, the victim mode/SGID and contents
# stay untouched, cleanup unlinks only the symlink, and nothing is published.
test_sgid_swap_symlink_victim_untouched() {
    new_case archive-sgid-swap-symlink
    local victim_dir="$CASE_DIR/victim-dir"
    mkdir -p -- "$victim_dir"
    printf 'victim-dir-sentinel\n' > "$victim_dir/sentinel"
    if ! chmod 2755 -- "$victim_dir" 2> /dev/null; then
        echo "SKIP: archive-sgid-swap-symlink: filesystem cannot set setgid bit" >&2
        return
    fi
    local victim_mode_before=""
    victim_mode_before="$(stat -c '%a' -- "$victim_dir" 2> /dev/null || true)"
    case "$victim_mode_before" in
        27*) ;;
        *)
            echo "SKIP: archive-sgid-swap-symlink: setgid bit not effective (mode '$victim_mode_before')" >&2
            return
            ;;
    esac
    : > "$CASE_DIR/mktemp.sgid.swap"

    take_archive_snapshots
    invoke_sysreport "$CASE_DIR"
    assert_eq "1" "$LAST_RC" "sgid-swap-symlink: rc 1 after temp dir path is swapped to symlink"
    assert_contains "Failed to verify temporary archive directory is a private non-symlink directory" \
        "$LAST_STDERR" "sgid-swap-symlink: non-symlink validation failure on stderr"
    assert_not_contains "Failed to verify temporary archive directory" "$LAST_STDOUT" \
        "sgid-swap-symlink: validation error not on stdout"
    assert_not_contains "Failed to clear inherited setgid bit" "$LAST_STDERR" \
        "sgid-swap-symlink: no SGID clear attempted on symlink path"
    assert_no_success_or_redaction_claim "$LAST_OUT" "sgid-swap-symlink"
    if [ -d "$victim_dir" ] && [ ! -L "$victim_dir" ]; then
        ok
    else
        fail "sgid-swap-symlink: victim directory remains a real non-symlink directory"
    fi
    assert_eq "$victim_mode_before" \
        "$(stat -c '%a' -- "$victim_dir" 2> /dev/null || true)" \
        "sgid-swap-symlink: victim directory mode/SGID unchanged (capture rejects symlink)"
    assert_eq "victim-dir-sentinel" \
        "$(cat "$victim_dir/sentinel" 2> /dev/null || true)" \
        "sgid-swap-symlink: victim directory contents untouched"
    if [ -f "$CASE_DIR/mktemp.sgid.swap.done" ]; then
        ok
    else
        fail "sgid-swap-symlink: mktemp fixture swapped temp dir path before capture"
    fi
    assert_no_archive_anywhere "$CASE_DIR" "sgid-swap-symlink"
    assert_no_hidden_temp_archive "$CASE_OUT_DIR" "sgid-swap-symlink"
    assert_no_staging_left "$CASE_DIR" "sgid-swap-symlink"
}

# (am) Simulated pre-9.5 coreutils chmod (rejects -h): normal output dir
# still succeeds (no -h call, and no chmod call at all without SGID).
test_oldcoreutils_normal_succeeds() {
    new_case oldcoreutils-normal
    : > "$CASE_DIR/chmod.oldcoreutils"
    invoke_sysreport "$CASE_DIR"
    assert_eq "0" "$LAST_RC" "oldcoreutils-normal: rc 0 with chmod lacking -h"
    assert_valid_archive_0600 "$CASE_OUT_DIR/c640-diagnostic-$FIXED_TS.tar.gz" "oldcoreutils-normal"
    assert_no_hidden_temp_archive "$CASE_OUT_DIR" "oldcoreutils-normal"
    assert_no_staging_left "$CASE_DIR" "oldcoreutils-normal"
}

# (an) Simulated pre-9.5 coreutils chmod under an SGID output dir: the
# fd-based clear succeeds without -h and the output dir SGID is preserved.
test_oldcoreutils_sgid_succeeds() {
    new_case oldcoreutils-sgid
    if ! chmod g+s -- "$CASE_OUT_DIR" 2> /dev/null; then
        echo "SKIP: oldcoreutils-sgid: filesystem cannot set setgid bit" >&2
        return
    fi
    local out_mode=""
    out_mode="$(stat -c '%a' -- "$CASE_OUT_DIR" 2> /dev/null || true)"
    case "$out_mode" in
        2* | 3*) ;;
        *)
            echo "SKIP: oldcoreutils-sgid: setgid bit not effective" >&2
            return
            ;;
    esac
    : > "$CASE_DIR/chmod.oldcoreutils"
    invoke_sysreport "$CASE_DIR"
    assert_eq "0" "$LAST_RC" "oldcoreutils-sgid: rc 0 with chmod lacking -h under SGID dir"
    assert_valid_archive_0600 "$CASE_OUT_DIR/c640-diagnostic-$FIXED_TS.tar.gz" "oldcoreutils-sgid"
    assert_eq "$out_mode" "$(stat -c '%a' -- "$CASE_OUT_DIR" 2> /dev/null || true)" \
        "oldcoreutils-sgid: output dir mode/SGID unchanged"
    assert_no_hidden_temp_archive "$CASE_OUT_DIR" "oldcoreutils-sgid"
    assert_no_staging_left "$CASE_DIR" "oldcoreutils-sgid"
}

# (ao) SGID output dir but neither python3 nor perl available: fail
# closed (an O_NOFOLLOW clear backend is required when the bit is present).
test_sgid_without_python3_aborts() {
    new_case sgid-no-python3
    if ! chmod g+s -- "$CASE_OUT_DIR" 2> /dev/null; then
        echo "SKIP: sgid-no-python3: filesystem cannot set setgid bit" >&2
        return
    fi
    case "$(stat -c '%a' -- "$CASE_OUT_DIR" 2> /dev/null || true)" in
        2* | 3*) ;;
        *)
            echo "SKIP: sgid-no-python3: setgid bit not effective" >&2
            return
            ;;
    esac
    rm -f -- "$CASE_DIR/bin/python3" "$CASE_DIR/bin/perl"
    take_archive_snapshots
    invoke_sysreport "$CASE_DIR"
    assert_eq "1" "$LAST_RC" "sgid-no-python3: rc 1 when no clear backend available under SGID dir"
    assert_contains "Failed to clear inherited setgid bit on temporary archive directory" \
        "$LAST_STDERR" "sgid-no-python3: explicit setgid-clear error on stderr"
    assert_no_success_or_redaction_claim "$LAST_OUT" "sgid-no-python3"
    assert_no_archive_anywhere "$CASE_DIR" "sgid-no-python3"
    assert_no_hidden_temp_archive "$CASE_OUT_DIR" "sgid-no-python3"
    assert_no_staging_left "$CASE_DIR" "sgid-no-python3"
}

# (ap) Normal output dir and python3 unavailable: succeeds (no SGID bit
# to clear, so no python3 needed in the common case).
test_normal_without_python3_succeeds() {
    new_case normal-no-python3
    rm -f -- "$CASE_DIR/bin/python3"
    invoke_sysreport "$CASE_DIR"
    assert_eq "0" "$LAST_RC" "normal-no-python3: rc 0 without python3 in normal case"
    assert_valid_archive_0600 "$CASE_OUT_DIR/c640-diagnostic-$FIXED_TS.tar.gz" "normal-no-python3"
    assert_no_hidden_temp_archive "$CASE_OUT_DIR" "normal-no-python3"
    assert_no_staging_left "$CASE_DIR" "normal-no-python3"
}

# (aq) Temp dir path swapped to a symlink to a 2700 victim AFTER the
# identity capture (stat stub swaps right after the capture stat, before
# the SGID clear): the O_NOFOLLOW clear fails, the victim is untouched,
# and cleanup unlinks only the symlink.
test_sgid_swap_after_capture_victim_untouched() {
    new_case archive-sgid-swap-after-capture
    local victim_dir="$CASE_DIR/victim-dir2700"
    mkdir -p -- "$victim_dir"
    printf 'victim-dir-sentinel\n' > "$victim_dir/sentinel"
    if ! chmod 2700 -- "$victim_dir" 2> /dev/null; then
        echo "SKIP: sgid-swap-after-capture: filesystem cannot set setgid bit" >&2
        return
    fi
    local victim_mode_before=""
    victim_mode_before="$(stat -c '%a' -- "$victim_dir" 2> /dev/null || true)"
    case "$victim_mode_before" in
        2700) ;;
        *)
            echo "SKIP: sgid-swap-after-capture: setgid bit not effective (mode '$victim_mode_before')" >&2
            return
            ;;
    esac
    if ! chmod g+s -- "$CASE_OUT_DIR" 2> /dev/null; then
        echo "SKIP: sgid-swap-after-capture: filesystem cannot set setgid bit on out dir" >&2
        return
    fi
    case "$(stat -c '%a' -- "$CASE_OUT_DIR" 2> /dev/null || true)" in
        2* | 3*) ;;
        *)
            echo "SKIP: sgid-swap-after-capture: out dir setgid not effective" >&2
            return
            ;;
    esac
    : > "$CASE_DIR/stat.dir.swap"
    take_archive_snapshots
    invoke_sysreport "$CASE_DIR"
    assert_eq "1" "$LAST_RC" "sgid-swap-after-capture: rc 1 when path swapped after capture"
    assert_contains "Failed to clear inherited setgid bit on temporary archive directory" \
        "$LAST_STDERR" "sgid-swap-after-capture: clear failure on stderr"
    assert_no_success_or_redaction_claim "$LAST_OUT" "sgid-swap-after-capture"
    if [ -d "$victim_dir" ] && [ ! -L "$victim_dir" ]; then ok; else fail "sgid-swap-after-capture: victim remains a real dir"; fi
    assert_eq "$victim_mode_before" "$(stat -c '%a' -- "$victim_dir" 2> /dev/null || true)" \
        "sgid-swap-after-capture: victim 2700 mode untouched (O_NOFOLLOW clear)"
    assert_eq "victim-dir-sentinel" "$(cat "$victim_dir/sentinel" 2> /dev/null || true)" \
        "sgid-swap-after-capture: victim contents untouched"
    if [ -f "$CASE_DIR/stat.dir.swap.done" ]; then ok; else fail "sgid-swap-after-capture: swap fixture ran"; fi
    assert_no_archive_anywhere "$CASE_DIR" "sgid-swap-after-capture"
    assert_no_hidden_temp_archive "$CASE_OUT_DIR" "sgid-swap-after-capture"
    assert_no_staging_left "$CASE_DIR" "sgid-swap-after-capture"
}

# (ar) SGID output dir, python3 unavailable but perl present (minimal
# Debian/Ubuntu installs): the perl O_NOFOLLOW fallback clears the bit.
test_sgid_perl_fallback_succeeds() {
    new_case sgid-perl-fallback
    if ! chmod g+s -- "$CASE_OUT_DIR" 2> /dev/null; then
        echo "SKIP: sgid-perl-fallback: filesystem cannot set setgid bit" >&2
        return
    fi
    local out_mode=""
    out_mode="$(stat -c '%a' -- "$CASE_OUT_DIR" 2> /dev/null || true)"
    case "$out_mode" in
        2* | 3*) ;;
        *)
            echo "SKIP: sgid-perl-fallback: setgid bit not effective" >&2
            return
            ;;
    esac
    rm -f -- "$CASE_DIR/bin/python3"
    invoke_sysreport "$CASE_DIR"
    assert_eq "0" "$LAST_RC" "sgid-perl-fallback: rc 0 via perl fallback when python3 absent"
    assert_valid_archive_0600 "$CASE_OUT_DIR/c640-diagnostic-$FIXED_TS.tar.gz" "sgid-perl-fallback"
    assert_eq "$out_mode" "$(stat -c '%a' -- "$CASE_OUT_DIR" 2> /dev/null || true)" \
        "sgid-perl-fallback: output dir mode/SGID unchanged"
    assert_no_hidden_temp_archive "$CASE_OUT_DIR" "sgid-perl-fallback"
    assert_no_staging_left "$CASE_DIR" "sgid-perl-fallback"
}

# Shared asserts for (as)-(au): the real victim dir moved into the temp
# slot must still be intact there (mode + sentinel); cleanup_realswap_slot
# then removes the attacker-planted slot (the test cleans it itself).
assert_realswap_victim_intact() {
    # $1=expected victim mode $2=message prefix
    local expected_mode="$1"
    local prefix="$2"
    local sentinel_path=""
    local slot_dir=""
    sentinel_path="$(find "$CASE_OUT_DIR" -name sentinel -print 2> /dev/null | head -n 1)"
    if [ -n "$sentinel_path" ]; then
        ok
    else
        fail "$prefix: victim sentinel present at swapped slot"
        return
    fi
    slot_dir="$(dirname -- "$sentinel_path")"
    if [ -d "$slot_dir" ] && [ ! -L "$slot_dir" ]; then
        ok
    else
        fail "$prefix: victim at slot is a real non-symlink dir"
    fi
    assert_eq "$expected_mode" "$(stat -c '%a' -- "$slot_dir" 2> /dev/null || true)" \
        "$prefix: victim mode unchanged at slot (script did not delete/chmod it)"
    assert_eq "victim-dir-sentinel" "$(cat "$slot_dir/sentinel" 2> /dev/null || true)" \
        "$prefix: victim sentinel intact at slot"
}

cleanup_realswap_slot() {
    local sentinel_path=""
    sentinel_path="$(find "$CASE_OUT_DIR" -name sentinel -print 2> /dev/null | head -n 1)"
    if [ -n "$sentinel_path" ]; then
        rm -rf -- "$(dirname -- "$sentinel_path")" || true
    fi
}

# (as) F1-A: SGID temp dir swapped to a REAL euid-owned 2700 victim dir
# after the identity-capture stat, before the backend open. The backends
# refuse (dev:ino mismatch), and EXIT-trap cleanup must NOT rm -rf the
# victim (META is still empty here, so only the dev:ino pin protects it).
test_sgid_realswap_after_capture_victim_untouched() {
    new_case sgid-realswap-after-capture
    local victim_dir="$CASE_DIR/victim-real2700"
    mkdir -p -- "$victim_dir"
    printf 'victim-dir-sentinel\n' > "$victim_dir/sentinel"
    if ! chmod 2700 -- "$victim_dir" 2> /dev/null; then
        echo "SKIP: sgid-realswap-after-capture: filesystem cannot set setgid bit" >&2
        return
    fi
    case "$(stat -c '%a' -- "$victim_dir" 2> /dev/null || true)" in
        2700) ;;
        *)
            echo "SKIP: sgid-realswap-after-capture: setgid bit not effective" >&2
            return
            ;;
    esac
    if ! chmod g+s -- "$CASE_OUT_DIR" 2> /dev/null; then
        echo "SKIP: sgid-realswap-after-capture: filesystem cannot set setgid bit on out dir" >&2
        return
    fi
    case "$(stat -c '%a' -- "$CASE_OUT_DIR" 2> /dev/null || true)" in
        2* | 3*) ;;
        *)
            echo "SKIP: sgid-realswap-after-capture: out dir setgid not effective" >&2
            return
            ;;
    esac
    printf 'capture %s\n' "$victim_dir" > "$CASE_DIR/stat.dir.realswap"
    take_archive_snapshots
    invoke_sysreport "$CASE_DIR"
    assert_eq "1" "$LAST_RC" "sgid-realswap-after-capture: rc 1 when real dir swapped in after capture"
    assert_contains "Failed to clear inherited setgid bit on temporary archive directory" \
        "$LAST_STDERR" "sgid-realswap-after-capture: clear failure on stderr"
    assert_no_success_or_redaction_claim "$LAST_OUT" "sgid-realswap-after-capture"
    assert_realswap_victim_intact "2700" "sgid-realswap-after-capture"
    if [ -f "$CASE_DIR/stat.dir.realswap.done" ]; then ok; else fail "sgid-realswap-after-capture: realswap fixture ran"; fi
    assert_no_published_archive_files "$CASE_DIR" "sgid-realswap-after-capture"
    assert_no_staging_left "$CASE_DIR" "sgid-realswap-after-capture"
    cleanup_realswap_slot
}

# (at) F1-B: SGID temp dir swapped to a REAL 0700 victim dir on the
# recapture stat (after the clear). Recapture dev:ino mismatch aborts,
# and cleanup must not rm -rf the victim via the recaptured identity.
test_sgid_realswap_after_clear_victim_untouched() {
    new_case sgid-realswap-after-clear
    local victim_dir="$CASE_DIR/victim-real700"
    mkdir -p -- "$victim_dir"
    printf 'victim-dir-sentinel\n' > "$victim_dir/sentinel"
    if ! chmod 700 -- "$victim_dir" 2> /dev/null; then
        echo "SKIP: sgid-realswap-after-clear: cannot set victim mode" >&2
        return
    fi
    case "$(stat -c '%a' -- "$victim_dir" 2> /dev/null || true)" in
        700) ;;
        *)
            echo "SKIP: sgid-realswap-after-clear: victim mode not effective" >&2
            return
            ;;
    esac
    if ! chmod g+s -- "$CASE_OUT_DIR" 2> /dev/null; then
        echo "SKIP: sgid-realswap-after-clear: filesystem cannot set setgid bit on out dir" >&2
        return
    fi
    case "$(stat -c '%a' -- "$CASE_OUT_DIR" 2> /dev/null || true)" in
        2* | 3*) ;;
        *)
            echo "SKIP: sgid-realswap-after-clear: out dir setgid not effective" >&2
            return
            ;;
    esac
    printf 'recapture %s\n' "$victim_dir" > "$CASE_DIR/stat.dir.realswap"
    take_archive_snapshots
    invoke_sysreport "$CASE_DIR"
    assert_eq "1" "$LAST_RC" "sgid-realswap-after-clear: rc 1 when real dir swapped in at recapture"
    assert_contains "changed while clearing inherited setgid bit" \
        "$LAST_STDERR" "sgid-realswap-after-clear: changed-identity error on stderr"
    assert_no_success_or_redaction_claim "$LAST_OUT" "sgid-realswap-after-clear"
    assert_realswap_victim_intact "700" "sgid-realswap-after-clear"
    if [ -f "$CASE_DIR/stat.dir.realswap.done" ]; then ok; else fail "sgid-realswap-after-clear: realswap fixture ran"; fi
    assert_no_published_archive_files "$CASE_DIR" "sgid-realswap-after-clear"
    assert_no_staging_left "$CASE_DIR" "sgid-realswap-after-clear"
    cleanup_realswap_slot
}

# (au) F1-C: normal 0700 temp dir swapped to a REAL 0700 victim dir on
# the recapture stat. The 0700 branch is pinned too: recapture must
# abort (not proceed inside the victim), and cleanup must leave it.
test_normal_realswap_at_recapture_victim_untouched() {
    new_case normal-realswap-at-recapture
    local victim_dir="$CASE_DIR/victim-real700"
    mkdir -p -- "$victim_dir"
    printf 'victim-dir-sentinel\n' > "$victim_dir/sentinel"
    if ! chmod 700 -- "$victim_dir" 2> /dev/null; then
        echo "SKIP: normal-realswap-at-recapture: cannot set victim mode" >&2
        return
    fi
    case "$(stat -c '%a' -- "$victim_dir" 2> /dev/null || true)" in
        700) ;;
        *)
            echo "SKIP: normal-realswap-at-recapture: victim mode not effective" >&2
            return
            ;;
    esac
    printf 'recapture %s\n' "$victim_dir" > "$CASE_DIR/stat.dir.realswap"
    take_archive_snapshots
    invoke_sysreport "$CASE_DIR"
    assert_eq "1" "$LAST_RC" "normal-realswap-at-recapture: rc 1 when real dir swapped in at recapture"
    assert_contains "changed after identity capture" \
        "$LAST_STDERR" "normal-realswap-at-recapture: changed-identity error on stderr"
    assert_no_success_or_redaction_claim "$LAST_OUT" "normal-realswap-at-recapture"
    assert_realswap_victim_intact "700" "normal-realswap-at-recapture"
    if [ -f "$CASE_DIR/stat.dir.realswap.done" ]; then ok; else fail "normal-realswap-at-recapture: realswap fixture ran"; fi
    assert_no_published_archive_files "$CASE_DIR" "normal-realswap-at-recapture"
    assert_no_staging_left "$CASE_DIR" "normal-realswap-at-recapture"
    cleanup_realswap_slot
}

# (av) SGID output dir, perl unavailable but python3 present: the python3
# O_NOFOLLOW backend alone clears the bit (symmetric to (ar)).
test_sgid_python_only_succeeds() {
    new_case sgid-python-only
    if ! chmod g+s -- "$CASE_OUT_DIR" 2> /dev/null; then
        echo "SKIP: sgid-python-only: filesystem cannot set setgid bit" >&2
        return
    fi
    local out_mode=""
    out_mode="$(stat -c '%a' -- "$CASE_OUT_DIR" 2> /dev/null || true)"
    case "$out_mode" in
        2* | 3*) ;;
        *)
            echo "SKIP: sgid-python-only: setgid bit not effective" >&2
            return
            ;;
    esac
    rm -f -- "$CASE_DIR/bin/perl"
    invoke_sysreport "$CASE_DIR"
    assert_eq "0" "$LAST_RC" "sgid-python-only: rc 0 via python3 backend when perl absent"
    assert_valid_archive_0600 "$CASE_OUT_DIR/c640-diagnostic-$FIXED_TS.tar.gz" "sgid-python-only"
    assert_eq "$out_mode" "$(stat -c '%a' -- "$CASE_OUT_DIR" 2> /dev/null || true)" \
        "sgid-python-only: output dir mode/SGID unchanged"
    assert_no_hidden_temp_archive "$CASE_OUT_DIR" "sgid-python-only"
    assert_no_staging_left "$CASE_DIR" "sgid-python-only"
}

test_redaction_failure_aborts
test_success_redacts
test_archive_metadata_normalized
test_find_failure_aborts
test_find_empty_success_aborts
test_hostname_fail_closed
test_collector_failure_warns
test_collector_partial_output_warns_and_redacts
test_collector_empty_success_warns
test_missing_tool_warns
test_absent_optional_source_warns
test_preplanted_symlink_ignored
test_final_archive_is_directory
test_same_second_archive_collision
test_publish_directory_race_aborts
test_publish_mv_failure_aborts
test_redaction_replace_mv_failure_aborts
test_redaction_mktemp_failure_aborts
test_archive_mktemp_failure_aborts
test_tar_failure_aborts
test_tar_nondefault_tape_config_does_not_redirect
test_tar_empty_success_aborts
test_chmod_failure_aborts
test_output_dir_mkdir_failure_aborts
test_signal_cleanup
test_signal_after_publish_is_honest
test_signal_after_publish_uninspectable_dest_is_honest
test_hostname_adjacent_redaction
test_hostname_metachar_redaction
test_hostname_short_fqdn_forms_redacted
test_staging_mkdir_failure_aborts
test_staging_mktemp_failure_aborts
test_file_list_mktemp_failure_aborts
test_battery_dir_without_uevent_source_absent
test_missing_cat_and_ls_tools_warn
test_publish_temp_recreated_after_mv
test_publish_race_regular_file_at_destination
test_publish_existing_symlink_collision
test_publish_existing_broken_symlink_collision
test_publish_source_replaced_fail_closed
test_relative_and_leading_dash_paths_succeed
test_cleanup_ignores_second_signal
test_redaction_replace_mv_signal_cleanup
test_archive_identity_stat_failure_aborts
test_archive_temp_symlink_race_untouched
test_publish_after_rename_stat_failure_honest
test_publish_uninspectable_dest_after_rename_honest
test_sgid_output_dir_succeeds
test_archive_sgid_clear_failure_aborts
test_sgid_swap_symlink_victim_untouched
test_oldcoreutils_normal_succeeds
test_oldcoreutils_sgid_succeeds
test_sgid_without_python3_aborts
test_normal_without_python3_succeeds
test_sgid_swap_after_capture_victim_untouched
test_sgid_perl_fallback_succeeds
test_sgid_realswap_after_capture_victim_untouched
test_sgid_realswap_after_clear_victim_untouched
test_normal_realswap_at_recapture_victim_untouched
test_sgid_python_only_succeeds

echo "sysreport-test: PASS=$PASS FAIL=$FAIL"
if [ "$FAIL" -ne 0 ]; then
    exit 1
fi
