#!/usr/bin/env bash
# SPDX-License-Identifier: MIT
# SPDX-FileCopyrightText: 2026 Samson <https://github.com/samson1357924>
# tests/check-s0ix-test.sh - Exit-status, privilege-model and honest-measurement
# tests for scripts/check-s0ix.sh (#61/#66)
#
# Invocation (non-root or root, no hardware, no real suspend):
#   bash tests/check-s0ix-test.sh
#
# Hermetic model:
#   - A fake mem_sleep file is injected via C640_MEM_SLEEP_FILE; duration seams
#     default to 0/10/0 (PRE/SUSPEND/POST) and can be overridden per case.
#     Helper overrides also allow locale selection (LC_ALL/LANG) and omitting
#     the duration seams to test production defaults. No real suspend is ever
#     run; sleep is a logging stub.
#   - The real PMC path passed via C640_PMC_DIR is deliberately absent (and
#     thus unavailable even to root). The sudo stub is test-only privileged:
#     it maps path arguments under C640_PMC_DIR to a separate fixture dir
#     C640_PRIV_PMC_DIR (default: <case>/priv_pmc) while preserving arguments
#     such as `--`. Scripts must probe/read the PMC path through sudo, so the
#     actual path being missing/locked never blocks a privileged read.
#   - Stubs live in PATH:
#       sudo     logs "$*" to sudo.log; maps C640_PMC_DIR -> C640_PRIV_PMC_DIR;
#                prepends <case>/privbin to PATH when present (models sudo's
#                privileged PATH/secure_path differing from the invoking user's
#                PATH); supports markers in the case dir:
#                  sudo.deny            fail every sudo invocation
#                  sudo.deny.after      fail all sudo only after rtcwake.done
#                  sudo.sh.fail         fail privileged `sh -c` probes
#                  sudo.sh.unexpected   make privileged `sh -c` probes print
#                                       unexpected output (exit 0)
#                  sudo.test-e.fail     fail all `test -e` calls (incl sentinel)
#                  sudo.test-f.fail     fail all `test -f` calls (incl sentinel)
#                  sudo.cat.fail        fail `sudo cat` reads
#                  sudo.cat.fail.after  fail `sudo cat` only after rtcwake.done
#                  sudo.cat.fail.nth    fail only the Nth counter `sudo cat`
#                                       (counted in counter-cat.count; test
#                                       numbering: #1 info, #2 early BEFORE,
#                                       #3 effective baseline, #4 AFTER)
#       rtcwake  stateful: logs "$*" to rtcwake.log; exits rtcwake.rc if set;
#                touches rtcwake.done, then writes after.txt into the
#                privileged fixture counter, or removes the counter when
#                rtcwake.remove-after is set, or replaces it with a directory
#                when rtcwake.dir-after is set, or additively applies
#                rtcwake.delta (remove/dir markers take precedence, then
#                delta, then after.txt)
#       mount    logs to mount.log (should be empty except default-path
#                mount-probe tests)
#       sleep    logs to sleep.log and returns immediately; additively
#                applies sleep.pre.delta (before rtcwake.done) or
#                sleep.post.delta (after it) to the counter fixture when
#                those markers are present (no marker => no-op)
#       lspci    prints a fixed ASPM line
#       cat      prints synthetic /sys/class/dmi/id/{board_name,product_name,
#                sys_vendor} for lib/syscheck.sh check_dmi_board and
#                delegates all other invocations to REAL_CAT, preserving args
#   - C640_S0IX_MOUNTS_FILE points at a per-case mounts fixture (default
#     /proc/mounts in production). Customized C640_PMC_DIR must never mount.
#   - The missing-rtcwake, privileged-only-rtcwake and missing-sudo
#     regression tests build a restricted PATH containing only required
#     coreutils/stubs/bash/sh (no host rtcwake or sudo leak) and invoke the
#     script with an absolute bash path. The privileged-only fixture places
#     the rtcwake stub in <case>/privbin, which only the sudo stub adds to
#     PATH (models sbin-only/secure_path divergence).
#   - Locale tests exercise ASCII-only validation under C and an available
#     non-C UTF-8 locale when present. The sandbox is created under a
#     normalized TMPDIR (trailing slashes stripped) and cleanup warns loudly
#     on removal failure or unexpected paths.
set -u

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "$SCRIPT_DIR/.." && pwd)"
HOST_PATH="$PATH"
BASH_BIN="$(command -v bash)" || {
    echo "ERROR: bash not found in host PATH" >&2
    exit 1
}
REAL_CAT="$(command -v cat)" || {
    echo "ERROR: cat not found in host PATH" >&2
    exit 1
}
ENV_BIN="$(command -v env)" || {
    echo "ERROR: env not found in host PATH" >&2
    exit 1
}
export REAL_CAT

TMP_BASE="${TMPDIR:-/tmp}"
while [ "$TMP_BASE" != "/" ] && [ "${TMP_BASE%/}" != "$TMP_BASE" ]; do
    TMP_BASE="${TMP_BASE%/}"
done
TMP_BASE="${TMP_BASE%/}"
[ -n "$TMP_BASE" ] || TMP_BASE="/"
SANDBOX_PREFIX="${TMP_BASE%/}/check-s0ix-test-"

NON_C_LOCALE="C"
if command -v locale > /dev/null 2>&1; then
    LOCALE_LIST="$(locale -a 2> /dev/null || true)"
    for candidate in zh_TW.UTF-8 zh_TW.utf8 C.UTF-8 C.utf8 en_US.UTF-8 en_US.utf8; do
        if printf '%s\n' "$LOCALE_LIST" | grep -qxF -- "$candidate"; then
            NON_C_LOCALE="$candidate"
            break
        fi
    done
    if [ "$NON_C_LOCALE" = "C" ]; then
        NON_C_LOCALE="$(printf '%s\n' "$LOCALE_LIST" | grep -E '\.(UTF-8|utf8)$' | grep -v '^C\.' | head -n 1 || true)"
        [ -n "$NON_C_LOCALE" ] || NON_C_LOCALE="C"
    fi
fi

PASS=0
FAIL=0

ok() {
    PASS=$((PASS + 1))
}

fail() {
    echo "FAIL: $1"
    FAIL=$((FAIL + 1))
}

die() {
    echo "ERROR: $1" >&2
    exit 1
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

assert_file_empty() {
    # $1=file $2=message
    local file="$1"
    local message="$2"
    local content=""
    if [ -e "$file" ] && [ -s "$file" ]; then
        content="$(cat "$file" 2> /dev/null || true)"
        fail "$message (unexpected content: '$content')"
    else
        ok
    fi
}

assert_file_absent() {
    # $1=path $2=message
    if [ ! -e "$1" ]; then
        ok
    else
        fail "$2 (unexpected path: '$1')"
    fi
}

assert_file_contains_literal() {
    # $1=file $2=literal needle $3=message
    if [ -f "$1" ] && grep -qF -- "$2" "$1" 2> /dev/null; then
        ok
    else
        fail "$3 (file '$1' missing: '$2')"
    fi
}

SANDBOX=""
cleanup_sandbox() {
    local rc=$?
    trap - EXIT
    if [ -n "${SANDBOX:-}" ] && [ -e "$SANDBOX" ]; then
        case "$SANDBOX" in
            "${SANDBOX_PREFIX}"*)
                chmod -R u+rwx -- "$SANDBOX" 2> /dev/null || true
                if ! rm -rf -- "$SANDBOX"; then
                    echo "WARN: cleanup_sandbox failed to remove sandbox: $SANDBOX" >&2
                fi
                ;;
            *)
                echo "WARN: cleanup_sandbox refusing to remove unexpected path: $SANDBOX" >&2
                ;;
        esac
    fi
    exit "$rc"
}
trap cleanup_sandbox EXIT

SANDBOX="$(mktemp -d "${SANDBOX_PREFIX}XXXXXX")" || die "failed to create test sandbox"
[ -d "$SANDBOX" ] || die "test sandbox was not created: $SANDBOX"

# ---------------------------------------------------------------------------
# Stub template.
# ---------------------------------------------------------------------------
TEMPLATE_STUB="$SANDBOX/template-stubbin"
mkdir -p -- "$TEMPLATE_STUB" || die "failed to create template stub dir"

write_template_file() {
    local path="$1"
    cat > "$path" || die "failed to write template stub: $path"
}

write_template_file "$TEMPLATE_STUB/sudo" << 'EOF'
#!/usr/bin/env bash
if [ -n "${STUB_CASE_DIR:-}" ]; then
    printf '%s\n' "$*" >> "$STUB_CASE_DIR/sudo.log"
    if [ -f "$STUB_CASE_DIR/sudo.deny" ]; then
        exit 1
    fi
    if [ -f "$STUB_CASE_DIR/sudo.deny.after" ] && [ -f "$STUB_CASE_DIR/rtcwake.done" ]; then
        exit 1
    fi
fi

if [ "${1:-}" = "-u" ]; then
    shift 2
fi

map_arg() {
    local p="$1"
    if [ -n "${C640_PRIV_PMC_DIR:-}" ] && [ -n "${C640_PMC_DIR:-}" ]; then
        case "$p" in
            "$C640_PMC_DIR")
                p="$C640_PRIV_PMC_DIR"
                ;;
            "$C640_PMC_DIR"/*)
                p="$C640_PRIV_PMC_DIR/${p#"$C640_PMC_DIR"/}"
                ;;
        esac
    fi
    MAPPED_ARG="$p"
}

MAPPED_ARGS=()
for arg in "$@"; do
    map_arg "$arg"
    MAPPED_ARGS+=("$MAPPED_ARG")
done
set -- "${MAPPED_ARGS[@]}"

if [ "${1:-}" = "test" ] && [ -n "${STUB_CASE_DIR:-}" ]; then
    if [[ ${3:-} == */slp_s0_residency_usec && -f "$STUB_CASE_DIR/target${2:-}.deny" ]]; then
        exit 1
    fi
    if [ "${2:-}" = "-e" ] && [ -f "$STUB_CASE_DIR/sudo.test-e.fail" ]; then
        exit 1
    fi
    if [ "${2:-}" = "-f" ] && [ -f "$STUB_CASE_DIR/sudo.test-f.fail" ]; then
        exit 1
    fi
fi

if [ "${1:-}" = "sh" ] && [ -n "${STUB_CASE_DIR:-}" ] \
    && [ -f "$STUB_CASE_DIR/sudo.sh.fail" ]; then
    exit 1
fi

if [ "${1:-}" = "sh" ] && [ -n "${STUB_CASE_DIR:-}" ] \
    && [ -f "$STUB_CASE_DIR/sudo.sh.unexpected" ]; then
    printf 'unexpected-probe-result\n'
    exit 0
fi

if [ "${1:-}" = "cat" ] && [ -n "${STUB_CASE_DIR:-}" ]; then
    case "${@: -1}" in
        *slp_s0_residency_usec)
            cat_count=0
            if [ -f "$STUB_CASE_DIR/counter-cat.count" ]; then
                IFS= read -r cat_count < "$STUB_CASE_DIR/counter-cat.count" || true
            fi
            case "$cat_count" in
                ''|*[!0-9]*) cat_count=0 ;;
            esac
            cat_count=$((cat_count + 1))
            printf '%s\n' "$cat_count" > "$STUB_CASE_DIR/counter-cat.count"
            if [ -f "$STUB_CASE_DIR/sudo.cat.fail.nth" ]; then
                fail_nth=""
                IFS= read -r fail_nth < "$STUB_CASE_DIR/sudo.cat.fail.nth" || true
                case "$fail_nth" in
                    ''|*[!0-9]*) ;;
                    *)
                        if [ "$cat_count" -eq "$fail_nth" ]; then
                            exit 1
                        fi
                        ;;
                esac
            fi
            ;;
    esac
    if [ -f "$STUB_CASE_DIR/sudo.cat.fail" ]; then
        exit 1
    fi
    if [ -f "$STUB_CASE_DIR/sudo.cat.fail.after" ] && [ -f "$STUB_CASE_DIR/rtcwake.done" ]; then
        exit 1
    fi
fi

if [ -n "${STUB_CASE_DIR:-}" ] && [ -d "$STUB_CASE_DIR/privbin" ]; then
    PATH="$STUB_CASE_DIR/privbin:$PATH"
    export PATH
fi

exec "$@"
EOF

write_template_file "$TEMPLATE_STUB/rtcwake" << 'EOF'
#!/usr/bin/env bash
if [ -n "${STUB_CASE_DIR:-}" ]; then
    printf '%s\n' "$*" >> "$STUB_CASE_DIR/rtcwake.log"
    if [ -f "$STUB_CASE_DIR/rtcwake.rc" ]; then
        rc="$(cat "$STUB_CASE_DIR/rtcwake.rc")"
        exit "$rc"
    fi
    : > "$STUB_CASE_DIR/rtcwake.done"
    if [ -n "${C640_PRIV_PMC_DIR:-}" ]; then
        if [ -f "$STUB_CASE_DIR/rtcwake.dir-after" ]; then
            rm -f -- "$C640_PRIV_PMC_DIR/slp_s0_residency_usec"
            mkdir -p -- "$C640_PRIV_PMC_DIR/slp_s0_residency_usec"
        elif [ -f "$STUB_CASE_DIR/rtcwake.remove-after" ]; then
            rm -f -- "$C640_PRIV_PMC_DIR/slp_s0_residency_usec"
        elif [ -f "$STUB_CASE_DIR/rtcwake.delta" ]; then
            delta=""
            current=""
            IFS= read -r delta < "$STUB_CASE_DIR/rtcwake.delta" || true
            IFS= read -r current < "$C640_PRIV_PMC_DIR/slp_s0_residency_usec" || true
            if [[ "$delta" =~ ^-?[0-9]+$ ]] && [[ "$current" =~ ^[0-9]+$ ]]; then
                printf '%s\n' "$((current + delta))" > "$C640_PRIV_PMC_DIR/slp_s0_residency_usec"
            fi
        elif [ -f "$STUB_CASE_DIR/after.txt" ]; then
            cat "$STUB_CASE_DIR/after.txt" > "$C640_PRIV_PMC_DIR/slp_s0_residency_usec"
        fi
    fi
fi
exit 0
EOF

write_template_file "$TEMPLATE_STUB/mount" << 'EOF'
#!/usr/bin/env bash
if [ -n "${STUB_CASE_DIR:-}" ]; then
    printf '%s\n' "$*" >> "$STUB_CASE_DIR/mount.log"
fi
exit 0
EOF

write_template_file "$TEMPLATE_STUB/sleep" << 'EOF'
#!/usr/bin/env bash
if [ -n "${STUB_CASE_DIR:-}" ]; then
    printf '%s\n' "$*" >> "$STUB_CASE_DIR/sleep.log"
    if [ -n "${C640_PRIV_PMC_DIR:-}" ] && [ -f "$C640_PRIV_PMC_DIR/slp_s0_residency_usec" ]; then
        if [ -f "$STUB_CASE_DIR/rtcwake.done" ]; then
            delta_file="$STUB_CASE_DIR/sleep.post.delta"
        else
            delta_file="$STUB_CASE_DIR/sleep.pre.delta"
        fi
        if [ -f "$delta_file" ]; then
            delta=""
            current=""
            IFS= read -r delta < "$delta_file" || true
            IFS= read -r current < "$C640_PRIV_PMC_DIR/slp_s0_residency_usec" || true
            if [[ "$delta" =~ ^-?[0-9]+$ ]] && [[ "$current" =~ ^[0-9]+$ ]]; then
                printf '%s\n' "$((current + delta))" > "$C640_PRIV_PMC_DIR/slp_s0_residency_usec"
            fi
        fi
    fi
fi
exit 0
EOF

write_template_file "$TEMPLATE_STUB/lspci" << 'EOF'
#!/usr/bin/env bash
printf '%s\n' "00:1c.0 PCI bridge LnkCtl: ASPM L1 Enabled"
EOF

write_template_file "$TEMPLATE_STUB/cat" << 'EOF'
#!/usr/bin/env bash
REAL_CAT="${REAL_CAT:?REAL_CAT must be set}"
target=""
if [ "$#" -eq 1 ]; then
    target="$1"
elif [ "$#" -eq 2 ] && [ "$1" = "--" ]; then
    target="$2"
fi
case "$target" in
    /sys/class/dmi/id/board_name)
        printf '%s\n' "Dratini"
        exit 0
        ;;
    /sys/class/dmi/id/product_name)
        printf '%s\n' "HP Pro c640 Chromebook"
        exit 0
        ;;
    /sys/class/dmi/id/sys_vendor)
        printf '%s\n' "Google"
        exit 0
        ;;
esac
exec "$REAL_CAT" "$@"
EOF

chmod +x "$TEMPLATE_STUB"/* || die "failed to mark template stubs executable"

CASE_DIR=""
LAST_RC=0
LAST_OUT=""
LAST_STDOUT=""
LAST_STDERR=""
INVOKE_PRE=0
INVOKE_SUSPEND=10
INVOKE_POST=0
INVOKE_PMC_DIR=""
INVOKE_PRIV_PMC_DIR=""
INVOKE_MOUNTS_FILE=""
INVOKE_MEM_SLEEP=""
INVOKE_PATH=""
INVOKE_BASH=""
INVOKE_LANG="C"
INVOKE_LC_ALL="C"
INVOKE_UNSET_DURATIONS=0

new_case() {
    # $1=case name (must be unique)
    local case_name="$1"
    CASE_DIR="$SANDBOX/$case_name"
    [ ! -e "$CASE_DIR" ] || die "duplicate case name: $case_name"
    INVOKE_PRE=0
    INVOKE_SUSPEND=10
    INVOKE_POST=0
    INVOKE_PMC_DIR=""
    INVOKE_PRIV_PMC_DIR=""
    INVOKE_MOUNTS_FILE=""
    INVOKE_MEM_SLEEP=""
    INVOKE_PATH=""
    INVOKE_BASH=""
    INVOKE_LANG="C"
    INVOKE_LC_ALL="C"
    INVOKE_UNSET_DURATIONS=0
    # The real PMC dir ($CASE_DIR/pmc) is intentionally not created: fixtures
    # live in $CASE_DIR/priv_pmc via the privileged sudo stub mapping.
    mkdir -p -- "$CASE_DIR/stubbin" "$CASE_DIR/priv_pmc" \
        || die "failed to create fixture directories for case $case_name"
    cp "$TEMPLATE_STUB"/* "$CASE_DIR/stubbin/" \
        || die "failed to copy stubs for case $case_name"
    printf '[s2idle] deep\n' > "$CASE_DIR/mem_sleep" \
        || die "failed to write mem_sleep fixture for case $case_name"
    printf 'proc /proc proc rw 0 0\n' > "$CASE_DIR/mounts" \
        || die "failed to write mounts fixture for case $case_name"
    : > "$CASE_DIR/sudo.log" || die "failed to init sudo.log for case $case_name"
    : > "$CASE_DIR/rtcwake.log" || die "failed to init rtcwake.log for case $case_name"
    : > "$CASE_DIR/mount.log" || die "failed to init mount.log for case $case_name"
    : > "$CASE_DIR/sleep.log" || die "failed to init sleep.log for case $case_name"
}

invoke_s0ix() {
    # $1=case dir, rest = check-s0ix args. Sets LAST_RC/LAST_OUT/LAST_STDOUT/
    # LAST_STDERR. Per-case overrides (reset by new_case):
    #   INVOKE_PRE, INVOKE_SUSPEND, INVOKE_POST      duration seams (strings)
    #   INVOKE_PMC_DIR                              C640_PMC_DIR override
    #   INVOKE_PRIV_PMC_DIR                         privileged fixture dir
    #   INVOKE_MOUNTS_FILE                          C640_S0IX_MOUNTS_FILE
    #   INVOKE_MEM_SLEEP                            C640_MEM_SLEEP_FILE
    #   INVOKE_PATH                                 exact PATH for stubs/tools
    #   INVOKE_BASH                                 bash binary for invocation
    #   INVOKE_LANG, INVOKE_LC_ALL                  locale environment (C default)
    #   INVOKE_UNSET_DURATIONS=1                    omit/unset duration seams
    local case_dir="$1"
    shift
    local pmc_dir="${INVOKE_PMC_DIR:-$case_dir/pmc}"
    local priv_pmc_dir="${INVOKE_PRIV_PMC_DIR:-$case_dir/priv_pmc}"
    local mounts_file="${INVOKE_MOUNTS_FILE:-$case_dir/mounts}"
    local mem_sleep_file="${INVOKE_MEM_SLEEP:-$case_dir/mem_sleep}"
    local call_path="${INVOKE_PATH:-$case_dir/stubbin:$HOST_PATH}"
    local bash_bin="${INVOKE_BASH:-$BASH_BIN}"
    local pre="${INVOKE_PRE-0}"
    local suspend="${INVOKE_SUSPEND-10}"
    local post="${INVOKE_POST-0}"
    local invoke_lang="${INVOKE_LANG-C}"
    local invoke_lc_all="${INVOKE_LC_ALL-C}"
    LAST_RC=0
    if [ "${INVOKE_UNSET_DURATIONS:-0}" = "1" ]; then
        "$ENV_BIN" -u C640_S0IX_PRE_SLEEP_SECONDS \
            -u C640_S0IX_SUSPEND_SECONDS \
            -u C640_S0IX_POST_SLEEP_SECONDS \
            PATH="$call_path" \
            STUB_CASE_DIR="$case_dir" \
            LANG="$invoke_lang" \
            LC_ALL="$invoke_lc_all" \
            LOG_FILE="$case_dir/check-s0ix.log" \
            C640_PMC_DIR="$pmc_dir" \
            C640_PRIV_PMC_DIR="$priv_pmc_dir" \
            C640_MEM_SLEEP_FILE="$mem_sleep_file" \
            C640_S0IX_MOUNTS_FILE="$mounts_file" \
            REAL_CAT="$REAL_CAT" \
            "$bash_bin" "$REPO_ROOT/scripts/check-s0ix.sh" "$@" \
            > "$case_dir/out.txt" 2> "$case_dir/err.txt" || LAST_RC=$?
    else
        "$ENV_BIN" \
            PATH="$call_path" \
            STUB_CASE_DIR="$case_dir" \
            LANG="$invoke_lang" \
            LC_ALL="$invoke_lc_all" \
            LOG_FILE="$case_dir/check-s0ix.log" \
            C640_PMC_DIR="$pmc_dir" \
            C640_PRIV_PMC_DIR="$priv_pmc_dir" \
            C640_MEM_SLEEP_FILE="$mem_sleep_file" \
            C640_S0IX_MOUNTS_FILE="$mounts_file" \
            C640_S0IX_PRE_SLEEP_SECONDS="$pre" \
            C640_S0IX_SUSPEND_SECONDS="$suspend" \
            C640_S0IX_POST_SLEEP_SECONDS="$post" \
            REAL_CAT="$REAL_CAT" \
            "$bash_bin" "$REPO_ROOT/scripts/check-s0ix.sh" "$@" \
            > "$case_dir/out.txt" 2> "$case_dir/err.txt" || LAST_RC=$?
    fi
    LAST_OUT="$(cat "$case_dir/out.txt" "$case_dir/err.txt" 2> /dev/null || true)"
    LAST_STDOUT="$(cat "$case_dir/out.txt" 2> /dev/null || true)"
    LAST_STDERR="$(cat "$case_dir/err.txt" 2> /dev/null || true)"
}

set_counter() {
    # $1=case dir $2=before value $3=after value (both in privileged fixture)
    local case_dir="$1"
    local before="$2"
    local after="$3"
    printf '%s\n' "$before" > "$case_dir/priv_pmc/slp_s0_residency_usec" \
        || die "failed to write BEFORE counter fixture for $case_dir"
    printf '%s\n' "$after" > "$case_dir/after.txt" \
        || die "failed to write AFTER counter fixture for $case_dir"
}

set_additive_counter() {
    # $1=case dir $2=base value $3=pre delta $4=rtcwake delta $5=post delta
    # Writes only the delta markers (no after.txt): the sleep/rtcwake stubs
    # additively apply each delta to the privileged counter fixture.
    local case_dir="$1"
    local base="$2"
    local pre_delta="$3"
    local rtc_delta="$4"
    local post_delta="$5"
    printf '%s\n' "$base" > "$case_dir/priv_pmc/slp_s0_residency_usec" \
        || die "failed to write base counter fixture for $case_dir"
    printf '%s\n' "$pre_delta" > "$case_dir/sleep.pre.delta" \
        || die "failed to write sleep.pre.delta fixture for $case_dir"
    printf '%s\n' "$rtc_delta" > "$case_dir/rtcwake.delta" \
        || die "failed to write rtcwake.delta fixture for $case_dir"
    printf '%s\n' "$post_delta" > "$case_dir/sleep.post.delta" \
        || die "failed to write sleep.post.delta fixture for $case_dir"
}

build_restricted_path_without() {
    # $1=case dir, rest=command/stub names to exclude. Builds a PATH
    # containing required host coreutils, all other stubs, and bash (needed
    # by /usr/bin/env in stub shebangs), then verifies excluded commands do
    # not leak from the host.
    local case_dir="$1"
    shift
    local rbin="$case_dir/restricted-bin"
    local tool=""
    local target=""
    local stub_path=""
    local stub_name=""
    local excluded=" $* "
    local missing_tool=""
    mkdir -p -- "$rbin" || die "failed to create restricted bin dir for $case_dir"
    for tool in bash sh env dirname date mkdir id true test rm grep head; do
        target="$(type -P "$tool" 2> /dev/null)" \
            || die "required host tool not found for restricted PATH: $tool"
        ln -s -- "$target" "$rbin/$tool" \
            || die "failed to link host tool into restricted PATH: $tool"
    done
    for stub_path in "$TEMPLATE_STUB"/*; do
        stub_name="$(basename "$stub_path")" || die "failed to derive stub name: $stub_path"
        if [[ "$excluded" == *" $stub_name "* ]]; then
            continue
        fi
        cp "$stub_path" "$rbin/$stub_name" \
            || die "failed to copy stub into restricted PATH: $stub_name"
    done
    for missing_tool in "$@"; do
        if PATH="$rbin" command -v "$missing_tool" > /dev/null 2>&1; then
            die "restricted PATH unexpectedly resolves $missing_tool"
        fi
    done
    printf '%s\n' "$rbin"
}

# ---------------------------------------------------------------------------
# Privileged fixture model, info mode and test mode basics
# ---------------------------------------------------------------------------
test_priv_fixture_info_ok() {
    new_case info-ok-priv
    set_counter "$CASE_DIR" "12345" "12345"
    invoke_s0ix "$CASE_DIR"
    assert_eq "0" "$LAST_RC" "info privileged fixture: rc 0 assessable"
    assert_contains "Found PMC Core" "$LAST_OUT" "info privileged fixture: PMC value printed"
    assert_contains "12345" "$LAST_OUT" "info privileged fixture: counter value shown"
    assert_file_absent "$CASE_DIR/pmc" "info privileged fixture: actual PMC dir stays absent"
    assert_file_contains_literal "$CASE_DIR/sudo.log" "test -e $CASE_DIR/pmc/slp_s0_residency_usec" \
        "info privileged fixture: existence probed via sudo"
    assert_file_contains_literal "$CASE_DIR/sudo.log" "cat -- $CASE_DIR/pmc/slp_s0_residency_usec" \
        "info privileged fixture: read used sudo cat --"
    assert_file_empty "$CASE_DIR/rtcwake.log" "info privileged fixture: rtcwake never invoked"
    assert_file_empty "$CASE_DIR/sleep.log" "info privileged fixture: sleep never invoked"
    assert_file_empty "$CASE_DIR/mount.log" "info privileged fixture: mount never invoked"
}

test_test_suspend_pass_default() {
    new_case test-pass-default
    set_counter "$CASE_DIR" "1000000" "9000000"
    invoke_s0ix "$CASE_DIR" --test-suspend
    assert_eq "0" "$LAST_RC" "test pass default: rc 0"
    assert_contains "PASSED" "$LAST_OUT" "test pass default: PASSED summary printed"
    assert_contains "PASSED" "$LAST_STDERR" "test pass default: PASSED log goes to stderr"
    assert_not_contains "PASSED" "$LAST_STDOUT" "test pass default: PASSED log not on stdout"
    assert_contains "Post-suspend SLP_S0 Residency" "$LAST_STDERR" \
        "test pass default: Post-suspend log goes to stderr"
    assert_not_contains "Post-suspend SLP_S0 Residency" "$LAST_STDOUT" \
        "test pass default: Post-suspend log not on stdout"
    assert_contains "00:1c.0 PCI bridge LnkCtl: ASPM L1 Enabled" "$LAST_STDOUT" \
        "test pass default: lspci ASPM line appears on stdout"
    assert_not_contains "00:1c.0 PCI bridge LnkCtl: ASPM L1 Enabled" "$LAST_STDERR" \
        "test pass default: lspci ASPM line not on stderr"
    assert_contains "delta 8000000 µs" "$LAST_OUT" "test pass default: delta shown"
    assert_contains "7000000 µs" "$LAST_OUT" "test pass default: default threshold shown"
    assert_contains "70% of configured 10s suspend window" "$LAST_OUT" \
        "test pass default: configured window shown in PASS message"
    assert_not_contains ">70%" "$LAST_OUT" "test pass default: no false >70% wording"
    assert_eq "-m freeze -s 10" "$(cat "$CASE_DIR/rtcwake.log" 2> /dev/null || true)" \
        "test pass default: rtcwake invoked exactly once with expected args"
    assert_file_contains_literal "$CASE_DIR/sudo.log" "rtcwake -m freeze -s 10" \
        "test pass default: rtcwake invoked through sudo"
    assert_file_contains_literal "$CASE_DIR/sudo.log" "cat -- $CASE_DIR/pmc/slp_s0_residency_usec" \
        "test pass default: counter read via sudo cat --"
    assert_file_empty "$CASE_DIR/mount.log" "test pass default: no mount invocation"
    assert_not_contains "mount -t debugfs" "$(cat "$CASE_DIR/sudo.log" 2> /dev/null || true)" \
        "test pass default: sudo log has no mount command"
}

test_dash_t_alias() {
    new_case test-alias-t
    set_counter "$CASE_DIR" "1000000" "9000000"
    invoke_s0ix "$CASE_DIR" -t
    assert_eq "0" "$LAST_RC" "test -t alias: rc 0"
    assert_contains "PASSED" "$LAST_OUT" "test -t alias: PASSED summary printed"
    assert_eq "-m freeze -s 10" "$(cat "$CASE_DIR/rtcwake.log" 2> /dev/null || true)" \
        "test -t alias: rtcwake invoked once with expected args"
}

# ---------------------------------------------------------------------------
# Info-mode failure categories
# ---------------------------------------------------------------------------
test_info_missing_pmc() {
    new_case info-missing-pmc
    invoke_s0ix "$CASE_DIR"
    assert_eq "3" "$LAST_RC" "info missing PMC: rc 3 unavailable"
    assert_contains "path missing" "$LAST_OUT" "info missing PMC: distinct missing-path reason"
    assert_contains "not available or unreadable" "$LAST_OUT" "info missing PMC: warning kept"
    assert_contains "not available or unreadable" "$LAST_STDERR" \
        "info missing PMC: failure log goes to stderr"
    assert_not_contains "not available or unreadable" "$LAST_STDOUT" \
        "info missing PMC: failure log not on stdout"
    assert_contains "UNAVAILABLE" "$LAST_OUT" "info missing PMC: unavailable summary printed"
    assert_contains "UNAVAILABLE" "$LAST_STDERR" "info missing PMC: unavailable summary on stderr"
    assert_not_contains "UNAVAILABLE" "$LAST_STDOUT" "info missing PMC: unavailable summary not on stdout"
    assert_file_empty "$CASE_DIR/rtcwake.log" "info missing PMC: rtcwake never invoked"
    assert_file_empty "$CASE_DIR/sleep.log" "info missing PMC: sleep never invoked"
    assert_file_empty "$CASE_DIR/mount.log" "info missing PMC: mount never invoked"
}

test_info_readfail_pmc() {
    new_case info-readfail-pmc
    set_counter "$CASE_DIR" "12345" "9000000"
    : > "$CASE_DIR/sudo.cat.fail" || die "failed to create sudo.cat.fail marker"
    invoke_s0ix "$CASE_DIR"
    assert_eq "3" "$LAST_RC" "info read failure: rc 3 unavailable"
    assert_contains "read failure" "$LAST_OUT" "info read failure: distinct read-failure reason"
    assert_contains "privileged read" "$LAST_OUT" "info read failure: privileged read detail"
    assert_contains "read failure" "$LAST_STDERR" "info read failure: failure log goes to stderr"
    assert_not_contains "read failure" "$LAST_STDOUT" "info read failure: failure log not on stdout"
    assert_contains "UNAVAILABLE" "$LAST_OUT" "info read failure: unavailable summary printed"
    assert_file_empty "$CASE_DIR/rtcwake.log" "info read failure: rtcwake never invoked"
    assert_file_empty "$CASE_DIR/sleep.log" "info read failure: sleep never invoked"
    assert_file_empty "$CASE_DIR/mount.log" "info read failure: mount never invoked"
}

test_info_nonnumeric_pmc() {
    new_case info-nonnumeric-pmc
    set_counter "$CASE_DIR" "not-a-number" "9000000"
    invoke_s0ix "$CASE_DIR"
    assert_eq "3" "$LAST_RC" "info non-numeric: rc 3 unavailable"
    assert_contains "non-numeric" "$LAST_OUT" "info non-numeric: distinct invalid-value reason"
    assert_contains "non-numeric" "$LAST_STDERR" "info non-numeric: failure log goes to stderr"
    assert_not_contains "non-numeric" "$LAST_STDOUT" "info non-numeric: failure log not on stdout"
    assert_contains "UNAVAILABLE" "$LAST_OUT" "info non-numeric: unavailable summary printed"
    assert_file_empty "$CASE_DIR/rtcwake.log" "info non-numeric: rtcwake never invoked"
    assert_file_empty "$CASE_DIR/sleep.log" "info non-numeric: sleep never invoked"
    assert_file_empty "$CASE_DIR/mount.log" "info non-numeric: mount never invoked"
}

test_info_sudo_deny() {
    new_case info-sudo-deny
    set_counter "$CASE_DIR" "12345" "9000000"
    : > "$CASE_DIR/sudo.deny" || die "failed to create sudo.deny marker"
    invoke_s0ix "$CASE_DIR"
    assert_eq "3" "$LAST_RC" "info sudo denied: rc 3 unavailable"
    assert_contains "privileged access failure" "$LAST_OUT" "info sudo denied: distinct privilege reason"
    assert_not_contains "path missing" "$LAST_OUT" "info sudo denied: not misreported as missing"
    assert_contains "UNAVAILABLE" "$LAST_OUT" "info sudo denied: unavailable summary printed"
    assert_file_empty "$CASE_DIR/rtcwake.log" "info sudo denied: rtcwake never invoked"
    assert_file_empty "$CASE_DIR/sleep.log" "info sudo denied: sleep never invoked"
    assert_file_empty "$CASE_DIR/mount.log" "info sudo denied: mount never invoked"
}

test_info_nonregular() {
    new_case info-nonregular
    mkdir -p -- "$CASE_DIR/priv_pmc/slp_s0_residency_usec" \
        || die "failed to create non-regular counter fixture"
    invoke_s0ix "$CASE_DIR"
    assert_eq "3" "$LAST_RC" "info non-regular path: rc 3 unavailable"
    assert_contains "non-regular path" "$LAST_OUT" "info non-regular path: distinct non-regular reason"
    assert_contains "UNAVAILABLE" "$LAST_OUT" "info non-regular path: unavailable summary printed"
    assert_file_empty "$CASE_DIR/rtcwake.log" "info non-regular path: rtcwake never invoked"
    assert_file_empty "$CASE_DIR/sleep.log" "info non-regular path: sleep never invoked"
    assert_file_empty "$CASE_DIR/mount.log" "info non-regular path: mount never invoked"
}

test_info_oversized() {
    new_case info-oversized
    set_counter "$CASE_DIR" "9223372036854775808" "9000000"
    invoke_s0ix "$CASE_DIR"
    assert_eq "3" "$LAST_RC" "info oversized counter: rc 3 unavailable"
    assert_contains "exceeds signed 64-bit maximum" "$LAST_OUT" \
        "info oversized counter: distinct out-of-range reason"
    assert_contains "UNAVAILABLE" "$LAST_OUT" "info oversized counter: unavailable summary printed"
    assert_file_empty "$CASE_DIR/rtcwake.log" "info oversized counter: rtcwake never invoked"
    assert_file_empty "$CASE_DIR/sleep.log" "info oversized counter: sleep never invoked"
    assert_file_empty "$CASE_DIR/mount.log" "info oversized counter: mount never invoked"
}

test_info_max_counter_ok() {
    new_case info-max-counter
    set_counter "$CASE_DIR" "9223372036854775807" "9000000"
    invoke_s0ix "$CASE_DIR"
    assert_eq "0" "$LAST_RC" "info max signed 64-bit counter: rc 0 accepted"
    assert_contains "9223372036854775807" "$LAST_OUT" "info max counter: value printed"
    assert_file_empty "$CASE_DIR/rtcwake.log" "info max counter: rtcwake never invoked"
    assert_file_empty "$CASE_DIR/sleep.log" "info max counter: sleep never invoked"
    assert_file_empty "$CASE_DIR/mount.log" "info max counter: mount never invoked"
}

test_info_no_s2idle() {
    new_case info-no-s2idle
    printf 'deep [mem]\n' > "$CASE_DIR/mem_sleep" || die "failed to write mem_sleep fixture"
    set_counter "$CASE_DIR" "12345" "9000000"
    invoke_s0ix "$CASE_DIR"
    assert_eq "3" "$LAST_RC" "info s2idle absent: rc 3 unavailable"
    assert_contains "not advertised" "$LAST_OUT" "info s2idle absent: warning kept"
    assert_contains "check firmware" "$LAST_OUT" "info s2idle absent: firmware warning kept"
    assert_contains "UNAVAILABLE" "$LAST_OUT" "info s2idle absent: unavailable summary printed"
    assert_file_empty "$CASE_DIR/rtcwake.log" "info s2idle absent: rtcwake never invoked"
    assert_file_empty "$CASE_DIR/sleep.log" "info s2idle absent: sleep never invoked"
    assert_file_empty "$CASE_DIR/mount.log" "info s2idle absent: mount never invoked"
}

test_info_mem_sleep_missing() {
    new_case info-mem-sleep-missing
    set_counter "$CASE_DIR" "12345" "9000000"
    INVOKE_MEM_SLEEP="$CASE_DIR/no-such-mem-sleep"
    invoke_s0ix "$CASE_DIR"
    assert_eq "3" "$LAST_RC" "info mem_sleep missing: rc 3 unavailable"
    assert_contains "could not be read" "$LAST_OUT" "info mem_sleep missing: read-failure warning"
    assert_not_contains "firmware" "$LAST_OUT" "info mem_sleep missing: firmware not blamed"
    assert_contains "UNAVAILABLE" "$LAST_OUT" "info mem_sleep missing: unavailable summary printed"
    assert_file_empty "$CASE_DIR/rtcwake.log" "info mem_sleep missing: rtcwake never invoked"
    assert_file_empty "$CASE_DIR/sleep.log" "info mem_sleep missing: sleep never invoked"
    assert_file_empty "$CASE_DIR/mount.log" "info mem_sleep missing: mount never invoked"
}

test_info_mem_sleep_directory() {
    new_case info-mem-sleep-dir
    mkdir -p -- "$CASE_DIR/mem_sleep_dir" || die "failed to create directory mem_sleep fixture"
    set_counter "$CASE_DIR" "12345" "9000000"
    INVOKE_MEM_SLEEP="$CASE_DIR/mem_sleep_dir"
    invoke_s0ix "$CASE_DIR"
    assert_eq "3" "$LAST_RC" "info mem_sleep directory: rc 3 unavailable"
    assert_contains "could not be read" "$LAST_OUT" "info mem_sleep directory: read-failure warning"
    assert_not_contains "firmware" "$LAST_OUT" "info mem_sleep directory: firmware not blamed"
    assert_contains "UNAVAILABLE" "$LAST_OUT" "info mem_sleep directory: unavailable summary printed"
    assert_file_empty "$CASE_DIR/rtcwake.log" "info mem_sleep directory: rtcwake never invoked"
    assert_file_empty "$CASE_DIR/sleep.log" "info mem_sleep directory: sleep never invoked"
    assert_file_empty "$CASE_DIR/mount.log" "info mem_sleep directory: mount never invoked"
}

test_info_mem_sleep_fifo() {
    new_case info-mem-sleep-fifo
    mkfifo -- "$CASE_DIR/mem_sleep_fifo" || die "failed to create fifo mem_sleep fixture"
    set_counter "$CASE_DIR" "12345" "9000000"
    INVOKE_MEM_SLEEP="$CASE_DIR/mem_sleep_fifo"
    invoke_s0ix "$CASE_DIR"
    assert_eq "3" "$LAST_RC" "info mem_sleep fifo: rc 3 unavailable"
    assert_contains "could not be read" "$LAST_OUT" "info mem_sleep fifo: read-failure warning"
    assert_not_contains "firmware" "$LAST_OUT" "info mem_sleep fifo: firmware not blamed"
    assert_contains "UNAVAILABLE" "$LAST_OUT" "info mem_sleep fifo: unavailable summary printed"
    assert_file_empty "$CASE_DIR/rtcwake.log" "info mem_sleep fifo: rtcwake never invoked"
    assert_file_empty "$CASE_DIR/sleep.log" "info mem_sleep fifo: sleep never invoked"
    assert_file_empty "$CASE_DIR/mount.log" "info mem_sleep fifo: mount never invoked"
}

test_test_mem_sleep_fifo_gate() {
    new_case test-mem-sleep-fifo
    mkfifo -- "$CASE_DIR/mem_sleep_fifo" || die "failed to create fifo mem_sleep fixture"
    set_counter "$CASE_DIR" "1000000" "9000000"
    INVOKE_MEM_SLEEP="$CASE_DIR/mem_sleep_fifo"
    invoke_s0ix "$CASE_DIR" --test-suspend
    assert_eq "3" "$LAST_RC" "test mem_sleep fifo: rc 3 pre-suspend"
    assert_contains "refusing to suspend" "$LAST_OUT" "test mem_sleep fifo: gate message"
    assert_contains "UNAVAILABLE" "$LAST_OUT" "test mem_sleep fifo: unavailable summary"
    assert_file_empty "$CASE_DIR/rtcwake.log" "test mem_sleep fifo: rtcwake never invoked"
    assert_file_empty "$CASE_DIR/sleep.log" "test mem_sleep fifo: sleep never invoked"
    assert_file_empty "$CASE_DIR/mount.log" "test mem_sleep fifo: mount never invoked"
}

test_info_mem_sleep_empty() {
    new_case info-mem-sleep-empty
    : > "$CASE_DIR/mem_sleep" || die "failed to truncate mem_sleep fixture"
    set_counter "$CASE_DIR" "12345" "9000000"
    invoke_s0ix "$CASE_DIR"
    assert_eq "3" "$LAST_RC" "info mem_sleep empty: rc 3 unavailable"
    assert_contains "is empty" "$LAST_OUT" "info mem_sleep empty: empty-file warning"
    assert_not_contains "firmware" "$LAST_OUT" "info mem_sleep empty: firmware not blamed"
    assert_contains "UNAVAILABLE" "$LAST_OUT" "info mem_sleep empty: unavailable summary printed"
    assert_file_empty "$CASE_DIR/rtcwake.log" "info mem_sleep empty: rtcwake never invoked"
    assert_file_empty "$CASE_DIR/sleep.log" "info mem_sleep empty: sleep never invoked"
    assert_file_empty "$CASE_DIR/mount.log" "info mem_sleep empty: mount never invoked"
}

# ---------------------------------------------------------------------------
# Test-mode pre-suspend gates and BEFORE-invalid cases (no rtcwake/sleep)
# ---------------------------------------------------------------------------
test_test_no_s2idle_gate() {
    new_case test-no-s2idle
    printf 'deep [mem]\n' > "$CASE_DIR/mem_sleep" || die "failed to write mem_sleep fixture"
    set_counter "$CASE_DIR" "1000000" "9000000"
    invoke_s0ix "$CASE_DIR" --test-suspend
    assert_eq "3" "$LAST_RC" "test s2idle absent: rc 3 pre-suspend"
    assert_contains "refusing to suspend" "$LAST_OUT" "test s2idle absent: gate message"
    assert_contains "UNAVAILABLE" "$LAST_OUT" "test s2idle absent: unavailable summary"
    assert_file_empty "$CASE_DIR/rtcwake.log" "test s2idle absent: rtcwake never invoked"
    assert_file_empty "$CASE_DIR/sleep.log" "test s2idle absent: sleep never invoked"
    assert_file_empty "$CASE_DIR/mount.log" "test s2idle absent: mount never invoked"
}

test_test_mem_sleep_unreadable_gate() {
    new_case test-mem-sleep-missing
    set_counter "$CASE_DIR" "1000000" "9000000"
    INVOKE_MEM_SLEEP="$CASE_DIR/no-such-mem-sleep"
    invoke_s0ix "$CASE_DIR" --test-suspend
    assert_eq "3" "$LAST_RC" "test mem_sleep unreadable: rc 3 pre-suspend"
    assert_contains "could not be read" "$LAST_OUT" "test mem_sleep unreadable: read warning"
    assert_not_contains "firmware" "$LAST_OUT" "test mem_sleep unreadable: firmware not blamed"
    assert_contains "refusing to suspend" "$LAST_OUT" "test mem_sleep unreadable: gate message"
    assert_file_empty "$CASE_DIR/rtcwake.log" "test mem_sleep unreadable: rtcwake never invoked"
    assert_file_empty "$CASE_DIR/sleep.log" "test mem_sleep unreadable: sleep never invoked"
    assert_file_empty "$CASE_DIR/mount.log" "test mem_sleep unreadable: mount never invoked"
}

test_test_mem_sleep_empty_gate() {
    new_case test-mem-sleep-empty
    : > "$CASE_DIR/mem_sleep" || die "failed to truncate mem_sleep fixture"
    set_counter "$CASE_DIR" "1000000" "9000000"
    invoke_s0ix "$CASE_DIR" --test-suspend
    assert_eq "3" "$LAST_RC" "test mem_sleep empty: rc 3 pre-suspend"
    assert_contains "is empty" "$LAST_OUT" "test mem_sleep empty: empty warning"
    assert_not_contains "firmware" "$LAST_OUT" "test mem_sleep empty: firmware not blamed"
    assert_contains "refusing to suspend" "$LAST_OUT" "test mem_sleep empty: gate message"
    assert_file_empty "$CASE_DIR/rtcwake.log" "test mem_sleep empty: rtcwake never invoked"
    assert_file_empty "$CASE_DIR/sleep.log" "test mem_sleep empty: sleep never invoked"
    assert_file_empty "$CASE_DIR/mount.log" "test mem_sleep empty: mount never invoked"
}

test_test_mem_sleep_directory_gate() {
    new_case test-mem-sleep-dir
    mkdir -p -- "$CASE_DIR/mem_sleep_dir" || die "failed to create directory mem_sleep fixture"
    set_counter "$CASE_DIR" "1000000" "9000000"
    INVOKE_MEM_SLEEP="$CASE_DIR/mem_sleep_dir"
    invoke_s0ix "$CASE_DIR" --test-suspend
    assert_eq "3" "$LAST_RC" "test mem_sleep directory: rc 3 pre-suspend"
    assert_contains "could not be read" "$LAST_OUT" "test mem_sleep directory: read warning"
    assert_not_contains "firmware" "$LAST_OUT" "test mem_sleep directory: firmware not blamed"
    assert_contains "refusing to suspend" "$LAST_OUT" "test mem_sleep directory: gate message"
    assert_file_empty "$CASE_DIR/rtcwake.log" "test mem_sleep directory: rtcwake never invoked"
    assert_file_empty "$CASE_DIR/sleep.log" "test mem_sleep directory: sleep never invoked"
    assert_file_empty "$CASE_DIR/mount.log" "test mem_sleep directory: mount never invoked"
}

test_before_missing() {
    new_case before-missing
    invoke_s0ix "$CASE_DIR" --test-suspend
    assert_eq "3" "$LAST_RC" "before missing: rc 3 unavailable"
    assert_contains "path missing" "$LAST_OUT" "before missing: distinct missing-path reason"
    assert_contains "UNAVAILABLE" "$LAST_OUT" "before missing: unavailable summary printed"
    assert_file_empty "$CASE_DIR/rtcwake.log" "before missing: rtcwake never invoked"
    assert_file_empty "$CASE_DIR/sleep.log" "before missing: sleep never invoked"
    assert_file_empty "$CASE_DIR/mount.log" "before missing: mount never invoked"
}

test_before_nonregular() {
    new_case before-nonregular
    mkdir -p -- "$CASE_DIR/priv_pmc/slp_s0_residency_usec" \
        || die "failed to create non-regular counter fixture"
    printf '9000000\n' > "$CASE_DIR/after.txt" || die "failed to write AFTER fixture"
    invoke_s0ix "$CASE_DIR" --test-suspend
    assert_eq "3" "$LAST_RC" "before non-regular: rc 3 unavailable"
    assert_contains "non-regular path" "$LAST_OUT" "before non-regular: distinct non-regular reason"
    assert_contains "UNAVAILABLE" "$LAST_OUT" "before non-regular: unavailable summary printed"
    assert_file_empty "$CASE_DIR/rtcwake.log" "before non-regular: rtcwake never invoked"
    assert_file_empty "$CASE_DIR/sleep.log" "before non-regular: sleep never invoked"
    assert_file_empty "$CASE_DIR/mount.log" "before non-regular: mount never invoked"
}

test_before_sudo_deny() {
    new_case before-sudo-deny
    set_counter "$CASE_DIR" "1000000" "9000000"
    : > "$CASE_DIR/sudo.deny" || die "failed to create sudo.deny marker"
    invoke_s0ix "$CASE_DIR" --test-suspend
    assert_eq "3" "$LAST_RC" "before sudo denied: rc 3 unavailable"
    assert_contains "privileged access failure" "$LAST_OUT" "before sudo denied: distinct privilege reason"
    assert_not_contains "path missing" "$LAST_OUT" "before sudo denied: not misreported as missing"
    assert_contains "UNAVAILABLE" "$LAST_OUT" "before sudo denied: unavailable summary printed"
    assert_file_empty "$CASE_DIR/rtcwake.log" "before sudo denied: rtcwake never invoked"
    assert_file_empty "$CASE_DIR/sleep.log" "before sudo denied: sleep never invoked"
    assert_file_empty "$CASE_DIR/mount.log" "before sudo denied: mount never invoked"
}

test_target_denied() {
    local flag
    for flag in -e -f; do
        new_case "target${flag}-deny"
        set_counter "$CASE_DIR" "1000000" "9000000"
        : > "$CASE_DIR/target${flag}.deny"
        invoke_s0ix "$CASE_DIR" --test-suspend
        assert_eq "3" "$LAST_RC" "target $flag denied: unavailable"
        assert_contains "or privileged access denied" "$LAST_OUT" "target $flag denied: ambiguous probe"
        assert_file_empty "$CASE_DIR/rtcwake.log" "target $flag denied: no suspend"
    done
}

test_before_sudo_test_e_denied() {
    new_case before-sudo-test-e-deny
    set_counter "$CASE_DIR" "1000000" "9000000"
    : > "$CASE_DIR/sudo.test-e.fail" || die "failed to create sudo.test-e.fail marker"
    invoke_s0ix "$CASE_DIR" --test-suspend
    assert_eq "3" "$LAST_RC" "before sudo test-e denied: rc 3 unavailable"
    assert_contains "privileged access failure" "$LAST_OUT" \
        "before sudo test-e denied: distinct privilege reason"
    assert_contains "sudo test -e probe failed" "$LAST_OUT" \
        "before sudo test-e denied: test -e probe failure named"
    assert_not_contains "path missing" "$LAST_OUT" \
        "before sudo test-e denied: not misreported as missing path"
    assert_contains "UNAVAILABLE" "$LAST_OUT" "before sudo test-e denied: unavailable summary printed"
    assert_file_empty "$CASE_DIR/rtcwake.log" "before sudo test-e denied: rtcwake never invoked"
    assert_file_empty "$CASE_DIR/sleep.log" "before sudo test-e denied: sleep never invoked"
    assert_file_empty "$CASE_DIR/mount.log" "before sudo test-e denied: mount never invoked"
}

test_before_sudo_test_f_denied() {
    new_case before-sudo-test-f-deny
    set_counter "$CASE_DIR" "1000000" "9000000"
    : > "$CASE_DIR/sudo.test-f.fail" || die "failed to create sudo.test-f.fail marker"
    invoke_s0ix "$CASE_DIR" --test-suspend
    assert_eq "3" "$LAST_RC" "before sudo test-f denied: rc 3 unavailable"
    assert_contains "privileged access failure" "$LAST_OUT" \
        "before sudo test-f denied: distinct privilege reason"
    assert_contains "sudo test -f probe failed" "$LAST_OUT" \
        "before sudo test-f denied: test -f probe failure named"
    assert_not_contains "non-regular path" "$LAST_OUT" \
        "before sudo test-f denied: not misreported as non-regular"
    assert_contains "UNAVAILABLE" "$LAST_OUT" "before sudo test-f denied: unavailable summary printed"
    assert_file_empty "$CASE_DIR/rtcwake.log" "before sudo test-f denied: rtcwake never invoked"
    assert_file_empty "$CASE_DIR/sleep.log" "before sudo test-f denied: sleep never invoked"
    assert_file_empty "$CASE_DIR/mount.log" "before sudo test-f denied: mount never invoked"
}

test_before_readfail() {
    new_case before-readfail
    set_counter "$CASE_DIR" "1000000" "9000000"
    : > "$CASE_DIR/sudo.cat.fail" || die "failed to create sudo.cat.fail marker"
    invoke_s0ix "$CASE_DIR" --test-suspend
    assert_eq "3" "$LAST_RC" "before read failure: rc 3 unavailable"
    assert_contains "read failure" "$LAST_OUT" "before read failure: distinct read-failure reason"
    assert_contains "UNAVAILABLE" "$LAST_OUT" "before read failure: unavailable summary printed"
    assert_file_empty "$CASE_DIR/rtcwake.log" "before read failure: rtcwake never invoked"
    assert_file_empty "$CASE_DIR/sleep.log" "before read failure: sleep never invoked"
    assert_file_empty "$CASE_DIR/mount.log" "before read failure: mount never invoked"
}

test_before_nonnumeric() {
    new_case before-nonnumeric
    set_counter "$CASE_DIR" "not-a-number" "9000000"
    invoke_s0ix "$CASE_DIR" --test-suspend
    assert_eq "3" "$LAST_RC" "before non-numeric: rc 3 unavailable"
    assert_contains "non-numeric" "$LAST_OUT" "before non-numeric: distinct invalid-value reason"
    assert_contains "UNAVAILABLE" "$LAST_OUT" "before non-numeric: unavailable summary printed"
    assert_file_empty "$CASE_DIR/rtcwake.log" "before non-numeric: rtcwake never invoked"
    assert_file_empty "$CASE_DIR/sleep.log" "before non-numeric: sleep never invoked"
    assert_file_empty "$CASE_DIR/mount.log" "before non-numeric: mount never invoked"
}

test_before_oversized() {
    new_case before-oversized
    set_counter "$CASE_DIR" "9223372036854775808" "9000000"
    invoke_s0ix "$CASE_DIR" --test-suspend
    assert_eq "3" "$LAST_RC" "before oversized counter: rc 3 unavailable"
    assert_contains "exceeds signed 64-bit maximum" "$LAST_OUT" \
        "before oversized counter: distinct out-of-range reason"
    assert_contains "UNAVAILABLE" "$LAST_OUT" "before oversized counter: unavailable summary printed"
    assert_file_empty "$CASE_DIR/rtcwake.log" "before oversized counter: rtcwake never invoked"
    assert_file_empty "$CASE_DIR/sleep.log" "before oversized counter: sleep never invoked"
    assert_file_empty "$CASE_DIR/mount.log" "before oversized counter: mount never invoked"

    new_case before-huge-counter
    set_counter "$CASE_DIR" "999999999999999999999999999999" "9000000"
    invoke_s0ix "$CASE_DIR" --test-suspend
    assert_eq "3" "$LAST_RC" "before huge counter: rc 3 unavailable without overflow"
    assert_contains "exceeds signed 64-bit maximum" "$LAST_OUT" \
        "before huge counter: distinct out-of-range reason"
    assert_file_empty "$CASE_DIR/rtcwake.log" "before huge counter: rtcwake never invoked"
    assert_file_empty "$CASE_DIR/sleep.log" "before huge counter: sleep never invoked"
}

# ---------------------------------------------------------------------------
# Measurement outcomes and honest wording
# ---------------------------------------------------------------------------
test_delta_zero() {
    new_case delta-zero
    set_counter "$CASE_DIR" "1000000" "1000000"
    printf '%s\n' "POWER_GATING: check Wi-Fi" > "$CASE_DIR/priv_pmc/substate_requirements" \
        || die "failed to write substate_requirements fixture"
    invoke_s0ix "$CASE_DIR" --test-suspend
    assert_eq "1" "$LAST_RC" "delta 0: rc 1 fail"
    assert_contains "FAILED" "$LAST_OUT" "delta 0: FAILED summary printed"
    assert_not_contains "PASSED" "$LAST_OUT" "delta 0: never reports PASSED"
    assert_contains "did not increase" "$LAST_OUT" "delta 0: honest counter wording"
    assert_contains "no SLP_S0 residency was measured" "$LAST_OUT" "delta 0: no residency measured wording"
    assert_not_contains "A peripheral blocked Package C10" "$LAST_OUT" "delta 0: no definitive peripheral claim"
    assert_not_contains "blocked Package C10" "$LAST_OUT" "delta 0: no definitive Package C10 claim"
    assert_contains "POWER_GATING: check Wi-Fi" "$LAST_OUT" "delta 0: substate requirements printed"
    assert_file_contains_literal "$CASE_DIR/sudo.log" "test -f $CASE_DIR/pmc/substate_requirements" \
        "delta 0: substate requirements type probe via sudo"
    assert_file_contains_literal "$CASE_DIR/sudo.log" "cat -- $CASE_DIR/pmc/substate_requirements" \
        "delta 0: substate requirements read via sudo cat --"
    assert_eq "-m freeze -s 10" "$(cat "$CASE_DIR/rtcwake.log" 2> /dev/null || true)" \
        "delta 0: rtcwake invoked exactly once with expected args"
}

test_numeric_zero_fail() {
    new_case numeric-zero-fail
    set_counter "$CASE_DIR" "0" "0"
    invoke_s0ix "$CASE_DIR" --test-suspend
    assert_eq "1" "$LAST_RC" "numeric zero 0->0: rc 1 fail (not unavailable)"
    assert_contains "FAILED" "$LAST_OUT" "numeric zero 0->0: FAILED summary printed"
    assert_not_contains "PASSED" "$LAST_OUT" "numeric zero 0->0: never reports PASSED"
    assert_contains "did not increase" "$LAST_OUT" "numeric zero 0->0: honest counter wording"
    assert_not_contains "UNAVAILABLE" "$LAST_OUT" "numeric zero 0->0: not treated as unavailable"
    assert_eq "-m freeze -s 10" "$(cat "$CASE_DIR/rtcwake.log" 2> /dev/null || true)" \
        "numeric zero 0->0: rtcwake invoked exactly once"
}

test_numeric_zero_pass() {
    new_case numeric-zero-pass
    set_counter "$CASE_DIR" "0" "8000000"
    invoke_s0ix "$CASE_DIR" --test-suspend
    assert_eq "0" "$LAST_RC" "numeric zero 0->high: rc 0 pass"
    assert_contains "PASSED" "$LAST_OUT" "numeric zero 0->high: PASSED summary printed"
    assert_contains "delta 8000000 µs" "$LAST_OUT" "numeric zero 0->high: delta shown"
    assert_not_contains "UNAVAILABLE" "$LAST_OUT" "numeric zero 0->high: not treated as unavailable"
    assert_eq "-m freeze -s 10" "$(cat "$CASE_DIR/rtcwake.log" 2> /dev/null || true)" \
        "numeric zero 0->high: rtcwake invoked exactly once"
}

test_delta_low() {
    new_case delta-low
    set_counter "$CASE_DIR" "1000000" "2000000"
    invoke_s0ix "$CASE_DIR" --test-suspend
    assert_eq "2" "$LAST_RC" "delta 1s (<7s): rc 2 partial"
    assert_contains "PARTIAL" "$LAST_OUT" "delta low: PARTIAL summary printed"
    assert_contains "7000000 µs" "$LAST_OUT" "delta low: threshold shown in PARTIAL message"
    assert_contains "70% of configured 10s suspend window" "$LAST_OUT" \
        "delta low: configured window shown in PARTIAL message"
    assert_eq "-m freeze -s 10" "$(cat "$CASE_DIR/rtcwake.log" 2> /dev/null || true)" \
        "delta low: rtcwake invoked exactly once with expected args"
}

test_delta_high() {
    new_case delta-high
    set_counter "$CASE_DIR" "1000000" "9000000"
    invoke_s0ix "$CASE_DIR" --test-suspend
    assert_eq "0" "$LAST_RC" "delta 8s (>=7s): rc 0 pass"
    assert_contains "PASSED" "$LAST_OUT" "delta high: PASSED summary printed"
    assert_contains "7000000 µs" "$LAST_OUT" "delta high: threshold shown in PASS message"
}

test_threshold_boundary_7s() {
    new_case boundary-7s-partial
    set_counter "$CASE_DIR" "0" "6999999"
    invoke_s0ix "$CASE_DIR" --test-suspend
    assert_eq "2" "$LAST_RC" "boundary 6999999 us: rc 2 partial"
    assert_contains "PARTIAL" "$LAST_OUT" "boundary 6999999 us: PARTIAL summary printed"
    assert_eq "-m freeze -s 10" "$(cat "$CASE_DIR/rtcwake.log" 2> /dev/null || true)" \
        "boundary 6999999 us: rtcwake invoked exactly once"

    new_case boundary-7s-pass
    set_counter "$CASE_DIR" "0" "7000000"
    invoke_s0ix "$CASE_DIR" --test-suspend
    assert_eq "0" "$LAST_RC" "boundary 7000000 us: rc 0 pass"
    assert_contains "PASSED" "$LAST_OUT" "boundary 7000000 us: PASSED summary printed"
    assert_contains "7000000 µs >= 7000000 µs" "$LAST_OUT" \
        "boundary 7000000 us: PASS condition matches threshold"
    assert_eq "-m freeze -s 10" "$(cat "$CASE_DIR/rtcwake.log" 2> /dev/null || true)" \
        "boundary 7000000 us: rtcwake invoked exactly once"
}

test_threshold_custom_suspend_20s() {
    new_case threshold-20s-partial
    set_counter "$CASE_DIR" "0" "7000000"
    INVOKE_SUSPEND=20
    invoke_s0ix "$CASE_DIR" --test-suspend
    assert_eq "2" "$LAST_RC" "custom 20s suspend 7s delta: rc 2 partial"
    assert_contains "PARTIAL" "$LAST_OUT" "custom 20s suspend 7s delta: PARTIAL summary printed"
    assert_contains "14000000 µs" "$LAST_OUT" "custom 20s suspend 7s delta: derived threshold shown"
    assert_contains "70% of configured 20s suspend window" "$LAST_OUT" \
        "custom 20s suspend 7s delta: configured window shown"
    assert_eq "-m freeze -s 20" "$(cat "$CASE_DIR/rtcwake.log" 2> /dev/null || true)" \
        "custom 20s suspend 7s delta: rtcwake args use configured duration"

    new_case threshold-20s-pass
    set_counter "$CASE_DIR" "0" "14000000"
    INVOKE_SUSPEND=20
    invoke_s0ix "$CASE_DIR" --test-suspend
    assert_eq "0" "$LAST_RC" "custom 20s suspend 14s delta: rc 0 pass"
    assert_contains "PASSED" "$LAST_OUT" "custom 20s suspend 14s delta: PASSED summary printed"
    assert_contains "14000000 µs >= 14000000 µs" "$LAST_OUT" \
        "custom 20s suspend 14s delta: derived threshold condition matches"
    assert_contains "70% of configured 20s suspend window" "$LAST_OUT" \
        "custom 20s suspend 14s delta: configured window shown"
    assert_eq "-m freeze -s 20" "$(cat "$CASE_DIR/rtcwake.log" 2> /dev/null || true)" \
        "custom 20s suspend 14s delta: rtcwake args use configured duration"

    new_case threshold-20s-below-pass-boundary
    set_counter "$CASE_DIR" "0" "13999999"
    INVOKE_SUSPEND=20
    invoke_s0ix "$CASE_DIR" --test-suspend
    assert_eq "2" "$LAST_RC" "custom 20s suspend 13999999 us delta: rc 2 partial"
    assert_contains "PARTIAL" "$LAST_OUT" \
        "custom 20s suspend 13999999 us delta: PARTIAL summary printed"
    assert_contains "14000000 µs" "$LAST_OUT" \
        "custom 20s suspend 13999999 us delta: derived threshold shown"
    assert_contains "70% of configured 20s suspend window" "$LAST_OUT" \
        "custom 20s suspend 13999999 us delta: configured window shown"
    assert_eq "-m freeze -s 20" "$(cat "$CASE_DIR/rtcwake.log" 2> /dev/null || true)" \
        "custom 20s suspend 13999999 us delta: rtcwake invoked exactly once"
}

test_leading_zeros() {
    new_case leading-zeros
    set_counter "$CASE_DIR" "0001000000" "0009000000"
    invoke_s0ix "$CASE_DIR" --test-suspend
    assert_eq "0" "$LAST_RC" "leading zeros 0001000000->0009000000: rc 0 pass"
    assert_contains "PASSED" "$LAST_OUT" "leading zeros: PASSED summary printed"
    assert_contains "Delta: +8000000" "$LAST_OUT" "leading zeros: delta computed as 8s"
    assert_eq "-m freeze -s 10" "$(cat "$CASE_DIR/rtcwake.log" 2> /dev/null || true)" \
        "leading zeros: rtcwake invoked exactly once"
}

test_leading_zero_range_boundary() {
    new_case leading-zero-max
    set_counter "$CASE_DIR" "0009223372036854775807" "9000000"
    invoke_s0ix "$CASE_DIR"
    assert_eq "0" "$LAST_RC" "leading-zero max signed 64-bit counter: rc 0 accepted"
    assert_contains "9223372036854775807" "$LAST_OUT" \
        "leading-zero max counter: normalized max value printed"
    assert_file_empty "$CASE_DIR/rtcwake.log" "leading-zero max counter: rtcwake never invoked"

    new_case leading-zero-over-max
    set_counter "$CASE_DIR" "0009223372036854775808" "9000000"
    invoke_s0ix "$CASE_DIR" --test-suspend
    assert_eq "3" "$LAST_RC" "leading-zero over-max counter: rc 3 unavailable"
    assert_contains "exceeds signed 64-bit maximum" "$LAST_OUT" \
        "leading-zero over-max counter: distinct out-of-range reason"
    assert_contains "UNAVAILABLE" "$LAST_OUT" "leading-zero over-max counter: unavailable summary printed"
    assert_file_empty "$CASE_DIR/rtcwake.log" "leading-zero over-max counter: rtcwake never invoked"
    assert_file_empty "$CASE_DIR/sleep.log" "leading-zero over-max counter: sleep never invoked"
    assert_file_empty "$CASE_DIR/mount.log" "leading-zero over-max counter: mount never invoked"
}

test_whitespace_padded_counter() {
    new_case whitespace-padded-counter
    printf ' \t1000000  \n' > "$CASE_DIR/priv_pmc/slp_s0_residency_usec" \
        || die "failed to write whitespace-padded BEFORE fixture"
    printf '\t 9000000 \n' > "$CASE_DIR/after.txt" \
        || die "failed to write whitespace-padded AFTER fixture"
    invoke_s0ix "$CASE_DIR" --test-suspend
    assert_eq "0" "$LAST_RC" "whitespace-padded counter: rc 0 pass after trimming"
    assert_contains "PASSED" "$LAST_OUT" "whitespace-padded counter: PASSED summary printed"
    assert_contains "Delta: +8000000" "$LAST_OUT" \
        "whitespace-padded counter: delta computed after trimming"
    assert_eq "-m freeze -s 10" "$(cat "$CASE_DIR/rtcwake.log" 2> /dev/null || true)" \
        "whitespace-padded counter: rtcwake invoked exactly once"
}

test_sleep_duration_pre_post_and_suspend() {
    new_case sleep-duration-4-5
    set_counter "$CASE_DIR" "0" "8400000"
    INVOKE_PRE=4
    INVOKE_SUSPEND=12
    INVOKE_POST=5
    invoke_s0ix "$CASE_DIR" --test-suspend
    assert_eq "0" "$LAST_RC" "sleep PRE=4 POST=5 SUSPEND=12: rc 0 pass"
    assert_contains "PASSED" "$LAST_OUT" "sleep duration case: PASSED summary printed"
    assert_contains "8400000 µs" "$LAST_OUT" "sleep duration case: derived threshold shown"
    assert_eq "$(printf '4\n5')" "$(cat "$CASE_DIR/sleep.log" 2> /dev/null || true)" \
        "sleep duration case: sleep.log is exactly 4 then 5"
    assert_eq "-m freeze -s 12" "$(cat "$CASE_DIR/rtcwake.log" 2> /dev/null || true)" \
        "sleep duration case: rtcwake uses configured suspend duration"
}

# ---------------------------------------------------------------------------
# Measurement interval (R75-09): delta must exclude pre/post waits.
# SUSPEND=10 => threshold 7,000,000 us; base=1,000,000; PRE=4/POST=5.
# ---------------------------------------------------------------------------
test_measurement_excludes_pre_wait() {
    new_case measurement-excludes-pre
    set_additive_counter "$CASE_DIR" "1000000" "8000000" "1000000" "0"
    INVOKE_PRE=4
    INVOKE_POST=5
    invoke_s0ix "$CASE_DIR" --test-suspend
    assert_eq "2" "$LAST_RC" "excludes pre wait: rc 2 partial (pre delta not counted)"
    assert_contains "Post-suspend SLP_S0 Residency: 10000000 µs (Before: 9000000 µs, Delta: +1000000 µs)" \
        "$LAST_OUT" "excludes pre wait: Before 9M After 10M Delta +1M"
    assert_contains "PARTIAL" "$LAST_OUT" "excludes pre wait: PARTIAL summary printed"
    assert_not_contains "PASSED" "$LAST_OUT" "excludes pre wait: never reports PASSED"
    assert_contains "immediately-before-suspend and immediately-after-resume" \
        "$LAST_OUT" "excludes pre wait: measurement interval stated"
    assert_contains "pre- and post-sleep waits excluded" \
        "$LAST_OUT" "excludes pre wait: waits excluded stated"
    assert_eq "$(printf '4\n5')" "$(cat "$CASE_DIR/sleep.log" 2> /dev/null || true)" \
        "excludes pre wait: sleep.log is exactly 4 then 5"
    assert_eq "-m freeze -s 10" "$(cat "$CASE_DIR/rtcwake.log" 2> /dev/null || true)" \
        "excludes pre wait: rtcwake invoked exactly once with expected args"
}

test_measurement_excludes_post_wait() {
    new_case measurement-excludes-post
    set_additive_counter "$CASE_DIR" "1000000" "0" "1000000" "8000000"
    INVOKE_PRE=4
    INVOKE_POST=5
    invoke_s0ix "$CASE_DIR" --test-suspend
    assert_eq "2" "$LAST_RC" "excludes post wait: rc 2 partial (post delta not counted)"
    assert_contains "Post-suspend SLP_S0 Residency: 2000000 µs (Before: 1000000 µs, Delta: +1000000 µs)" \
        "$LAST_OUT" "excludes post wait: Before 1M After 2M Delta +1M"
    assert_contains "PARTIAL" "$LAST_OUT" "excludes post wait: PARTIAL summary printed"
    assert_eq "$(printf '4\n5')" "$(cat "$CASE_DIR/sleep.log" 2> /dev/null || true)" \
        "excludes post wait: sleep.log is exactly 4 then 5"
    assert_eq "-m freeze -s 10" "$(cat "$CASE_DIR/rtcwake.log" 2> /dev/null || true)" \
        "excludes post wait: rtcwake invoked exactly once with expected args"
}

test_measurement_excludes_both_waits() {
    new_case measurement-excludes-both
    set_additive_counter "$CASE_DIR" "1000000" "8000000" "0" "8000000"
    INVOKE_PRE=4
    INVOKE_POST=5
    invoke_s0ix "$CASE_DIR" --test-suspend
    assert_eq "1" "$LAST_RC" "excludes both waits: rc 1 fail (suspend delta 0)"
    assert_contains "Post-suspend SLP_S0 Residency: 9000000 µs (Before: 9000000 µs, Delta: 0 µs)" \
        "$LAST_OUT" "excludes both waits: Before 9M After 9M Delta 0"
    assert_contains "FAILED" "$LAST_OUT" "excludes both waits: FAILED summary printed"
    assert_not_contains "PASSED" "$LAST_OUT" "excludes both waits: never reports PASSED"
    assert_eq "$(printf '4\n5')" "$(cat "$CASE_DIR/sleep.log" 2> /dev/null || true)" \
        "excludes both waits: sleep.log is exactly 4 then 5"
    assert_eq "-m freeze -s 10" "$(cat "$CASE_DIR/rtcwake.log" 2> /dev/null || true)" \
        "excludes both waits: rtcwake invoked exactly once with expected args"
}

test_measurement_suspend_pass_control() {
    new_case measurement-suspend-pass
    set_additive_counter "$CASE_DIR" "1000000" "8000000" "8000000" "8000000"
    INVOKE_PRE=4
    INVOKE_POST=5
    invoke_s0ix "$CASE_DIR" --test-suspend
    assert_eq "0" "$LAST_RC" "suspend pass control: rc 0 pass (suspend delta counted)"
    assert_contains "Post-suspend SLP_S0 Residency: 17000000 µs (Before: 9000000 µs, Delta: +8000000 µs)" \
        "$LAST_OUT" "suspend pass control: Before 9M After 17M Delta +8M"
    assert_contains "PASSED" "$LAST_OUT" "suspend pass control: PASSED summary printed"
    assert_eq "$(printf '4\n5')" "$(cat "$CASE_DIR/sleep.log" 2> /dev/null || true)" \
        "suspend pass control: sleep.log is exactly 4 then 5"
    assert_eq "-m freeze -s 10" "$(cat "$CASE_DIR/rtcwake.log" 2> /dev/null || true)" \
        "suspend pass control: rtcwake invoked exactly once with expected args"
}

test_second_before_failure_no_suspend() {
    new_case second-before-fail
    set_counter "$CASE_DIR" "1000000" "9000000"
    printf '3\n' > "$CASE_DIR/sudo.cat.fail.nth" || die "failed to write sudo.cat.fail.nth fixture"
    INVOKE_PRE=4
    INVOKE_POST=5
    invoke_s0ix "$CASE_DIR" --test-suspend
    assert_eq "3" "$LAST_RC" "second BEFORE failure: rc 3 unavailable"
    assert_contains "immediately before suspend" "$LAST_STDERR" \
        "second BEFORE failure: stderr names effective-baseline read"
    assert_contains "read failure" "$LAST_STDERR" \
        "second BEFORE failure: stderr carries read-failure reason"
    assert_contains "UNAVAILABLE" "$LAST_STDERR" \
        "second BEFORE failure: stderr carries UNAVAILABLE summary"
    assert_contains "refusing to suspend" "$LAST_STDERR" \
        "second BEFORE failure: stderr refuses to suspend"
    assert_file_empty "$CASE_DIR/rtcwake.log" "second BEFORE failure: rtcwake never invoked"
    assert_eq "4" "$(cat "$CASE_DIR/sleep.log" 2> /dev/null || true)" \
        "second BEFORE failure: only PRE slept, POST never reached"
    assert_eq "3" "$(cat "$CASE_DIR/counter-cat.count" 2> /dev/null || true)" \
        "second BEFORE failure: AFTER never attempted (3 counter cats)"
    assert_not_contains "PASSED" "$LAST_OUT" "second BEFORE failure: never reports PASSED"
}

test_default_durations() {
    new_case defaults-durations
    set_counter "$CASE_DIR" "1000000" "9000000"
    INVOKE_UNSET_DURATIONS=1
    invoke_s0ix "$CASE_DIR" --test-suspend
    assert_eq "0" "$LAST_RC" "default durations: rc 0 pass"
    assert_contains "PASSED" "$LAST_OUT" "default durations: PASSED summary printed"
    assert_contains "7000000 µs" "$LAST_OUT" "default durations: default threshold 7000000 us"
    assert_contains "70% of configured 10s suspend window" "$LAST_OUT" \
        "default durations: default 10s window documented in message"
    assert_eq "-m freeze -s 10" "$(cat "$CASE_DIR/rtcwake.log" 2> /dev/null || true)" \
        "default durations: rtcwake uses default suspend 10"
    assert_eq "$(printf '3\n2')" "$(cat "$CASE_DIR/sleep.log" 2> /dev/null || true)" \
        "default durations: sleep.log is exactly default 3 then 2"
}

test_duration_leading_zeros_normalized() {
    new_case duration-leading-zeros
    set_counter "$CASE_DIR" "0" "8000000"
    INVOKE_PRE=04
    INVOKE_SUSPEND=010
    INVOKE_POST=005
    invoke_s0ix "$CASE_DIR" --test-suspend
    assert_eq "0" "$LAST_RC" "leading-zero durations: rc 0 pass"
    assert_contains "PASSED" "$LAST_OUT" "leading-zero durations: PASSED summary printed"
    assert_contains "70% of configured 10s suspend window" "$LAST_OUT" \
        "leading-zero durations: SUSPEND 010 normalized to 10"
    assert_eq "-m freeze -s 10" "$(cat "$CASE_DIR/rtcwake.log" 2> /dev/null || true)" \
        "leading-zero durations: rtcwake sees normalized suspend 10"
    assert_eq "$(printf '4\n5')" "$(cat "$CASE_DIR/sleep.log" 2> /dev/null || true)" \
        "leading-zero durations: sleep sees normalized 4 then 5"
}

test_delta_negative_reset() {
    new_case delta-negative
    set_counter "$CASE_DIR" "9000000" "1000000"
    invoke_s0ix "$CASE_DIR" --test-suspend
    assert_eq "3" "$LAST_RC" "negative delta counter reset: rc 3 unavailable"
    assert_contains "UNAVAILABLE" "$LAST_OUT" "negative delta counter reset: unavailable summary printed"
    assert_contains "reset/wrap" "$LAST_OUT" "negative delta counter reset: reset/wrap reason printed"
    assert_contains "invalid and not comparable" "$LAST_OUT" \
        "negative delta counter reset: invalid measurement wording"
    assert_contains "Delta: -8000000" "$LAST_OUT" "negative delta counter reset: signed delta shown"
    assert_not_contains "+-" "$LAST_OUT" "negative delta counter reset: no +- formatting"
    assert_not_contains "blocked Package C10" "$LAST_OUT" \
        "negative delta counter reset: no definitive peripheral claim"
    assert_eq "-m freeze -s 10" "$(cat "$CASE_DIR/rtcwake.log" 2> /dev/null || true)" \
        "negative delta counter reset: rtcwake invoked exactly once"
}

test_rtcwake_failure() {
    new_case rtcwake-fail
    set_counter "$CASE_DIR" "1000000" "9000000"
    printf '1\n' > "$CASE_DIR/rtcwake.rc" || die "failed to write rtcwake.rc fixture"
    invoke_s0ix "$CASE_DIR" --test-suspend
    assert_eq "1" "$LAST_RC" "rtcwake rc1: rc 1 fail"
    assert_contains "FAILED" "$LAST_OUT" "rtcwake rc1: FAILED summary printed"
    assert_contains "rtcwake/resume failed" "$LAST_OUT" "rtcwake rc1: failure reason printed"
    assert_eq "-m freeze -s 10" "$(cat "$CASE_DIR/rtcwake.log" 2> /dev/null || true)" \
        "rtcwake rc1: rtcwake invoked exactly once with expected args"
}

test_missing_rtcwake_restricted_path() {
    new_case missing-rtcwake
    set_counter "$CASE_DIR" "1000000" "9000000"
    local restricted_bin=""
    restricted_bin="$(build_restricted_path_without "$CASE_DIR" rtcwake)" \
        || die "failed to build restricted PATH without rtcwake"
    INVOKE_PATH="$restricted_bin"
    INVOKE_BASH="$BASH_BIN"
    invoke_s0ix "$CASE_DIR" --test-suspend
    assert_eq "1" "$LAST_RC" "missing rtcwake restricted PATH: rc 1 fail"
    assert_contains "rtcwake command not found" "$LAST_OUT" "missing rtcwake: documented message kept"
    assert_file_empty "$CASE_DIR/rtcwake.log" "missing rtcwake: rtcwake stub never invoked"
    assert_file_empty "$CASE_DIR/sleep.log" "missing rtcwake: sleep never invoked"
    assert_file_empty "$CASE_DIR/mount.log" "missing rtcwake: mount never invoked"
}

test_rtcwake_available_only_in_sudo_path() {
    new_case rtcwake-privileged-path
    set_counter "$CASE_DIR" "1000000" "9000000"
    local restricted_bin=""
    restricted_bin="$(build_restricted_path_without "$CASE_DIR" rtcwake)" \
        || die "failed to build restricted PATH without rtcwake for privileged-path case"
    mkdir -p -- "$CASE_DIR/privbin" \
        || die "failed to create privileged bin dir for rtcwake-privileged-path"
    cp "$TEMPLATE_STUB/rtcwake" "$CASE_DIR/privbin/rtcwake" \
        || die "failed to copy rtcwake stub into privileged bin dir"
    chmod +x "$CASE_DIR/privbin/rtcwake" \
        || die "failed to mark privileged rtcwake stub executable"
    INVOKE_PATH="$restricted_bin"
    INVOKE_BASH="$BASH_BIN"
    invoke_s0ix "$CASE_DIR" --test-suspend
    assert_eq "0" "$LAST_RC" "privileged-path rtcwake: rc 0 when only sudo PATH has rtcwake"
    assert_contains "PASSED" "$LAST_OUT" "privileged-path rtcwake: PASSED summary printed"
    assert_eq "-m freeze -s 10" "$(cat "$CASE_DIR/rtcwake.log" 2> /dev/null || true)" \
        "privileged-path rtcwake: rtcwake invoked exactly once with expected args"
    assert_file_contains_literal "$CASE_DIR/sudo.log" "rtcwake -m freeze -s 10" \
        "privileged-path rtcwake: rtcwake executed through sudo"
    assert_file_contains_literal "$CASE_DIR/sudo.log" "sh -c" \
        "privileged-path rtcwake: availability probed via privileged sh"
    assert_file_empty "$CASE_DIR/mount.log" "privileged-path rtcwake: mount never invoked"
}

test_rtcwake_probe_sudo_failure_unavailable() {
    new_case rtcwake-probe-sudo-fail
    set_counter "$CASE_DIR" "1000000" "9000000"
    : > "$CASE_DIR/sudo.sh.fail" || die "failed to create sudo.sh.fail marker"
    invoke_s0ix "$CASE_DIR" --test-suspend
    assert_eq "3" "$LAST_RC" "rtcwake probe sudo/sh failure: rc 3 unavailable"
    assert_contains "UNAVAILABLE" "$LAST_OUT" \
        "rtcwake probe sudo/sh failure: unavailable summary printed"
    assert_contains "could not probe rtcwake" "$LAST_OUT" \
        "rtcwake probe sudo/sh failure: distinguished from missing rtcwake"
    assert_not_contains "rtcwake command not found" "$LAST_OUT" \
        "rtcwake probe sudo/sh failure: not misreported as missing rtcwake"
    assert_file_empty "$CASE_DIR/rtcwake.log" "rtcwake probe sudo/sh failure: rtcwake never invoked"
    assert_file_empty "$CASE_DIR/sleep.log" "rtcwake probe sudo/sh failure: sleep never invoked"
    assert_file_empty "$CASE_DIR/mount.log" "rtcwake probe sudo/sh failure: mount never invoked"
}

test_rtcwake_probe_unexpected_output_unavailable() {
    new_case rtcwake-probe-unexpected
    set_counter "$CASE_DIR" "1000000" "9000000"
    : > "$CASE_DIR/sudo.sh.unexpected" || die "failed to create sudo.sh.unexpected marker"
    invoke_s0ix "$CASE_DIR" --test-suspend
    assert_eq "3" "$LAST_RC" "rtcwake probe unexpected output: rc 3 unavailable"
    assert_contains "UNAVAILABLE" "$LAST_OUT" \
        "rtcwake probe unexpected output: unavailable summary printed"
    assert_contains "unexpected privileged rtcwake availability probe result" "$LAST_OUT" \
        "rtcwake probe unexpected output: explicit unexpected-result reason"
    assert_not_contains "rtcwake command not found" "$LAST_OUT" \
        "rtcwake probe unexpected output: not misreported as missing rtcwake"
    assert_not_contains "could not probe rtcwake" "$LAST_OUT" \
        "rtcwake probe unexpected output: not misreported as probe command failure"
    assert_file_contains_literal "$CASE_DIR/sudo.log" "sh -c" \
        "rtcwake probe unexpected output: availability probed via privileged sh"
    assert_file_empty "$CASE_DIR/rtcwake.log" "rtcwake probe unexpected output: rtcwake never invoked"
    assert_file_empty "$CASE_DIR/sleep.log" "rtcwake probe unexpected output: sleep never invoked"
    assert_file_empty "$CASE_DIR/mount.log" "rtcwake probe unexpected output: mount never invoked"
}

test_sudo_absent_restricted_path() {
    new_case missing-sudo
    set_counter "$CASE_DIR" "1000000" "9000000"
    local restricted_bin=""
    restricted_bin="$(build_restricted_path_without "$CASE_DIR" rtcwake sudo)" \
        || die "failed to build restricted PATH without rtcwake or sudo"
    INVOKE_PATH="$restricted_bin"
    INVOKE_BASH="$BASH_BIN"
    invoke_s0ix "$CASE_DIR"
    assert_eq "3" "$LAST_RC" "missing sudo restricted PATH: rc 3 unavailable"
    assert_contains "privileged access failure" "$LAST_OUT" \
        "missing sudo restricted PATH: distinct privilege failure reason"
    assert_contains "sudo unavailable" "$LAST_OUT" "missing sudo restricted PATH: unavailable sudo detail"
    assert_contains "UNAVAILABLE" "$LAST_OUT" "missing sudo restricted PATH: unavailable summary printed"
    assert_file_empty "$CASE_DIR/rtcwake.log" "missing sudo restricted PATH: rtcwake never invoked"
    assert_file_empty "$CASE_DIR/sleep.log" "missing sudo restricted PATH: sleep never invoked"
    assert_file_empty "$CASE_DIR/mount.log" "missing sudo restricted PATH: mount never invoked"
}

# ---------------------------------------------------------------------------
# AFTER-read failures (rtcwake invoked exactly once)
# ---------------------------------------------------------------------------
test_after_missing() {
    new_case after-missing
    set_counter "$CASE_DIR" "1000000" "9000000"
    : > "$CASE_DIR/rtcwake.remove-after" || die "failed to create rtcwake.remove-after marker"
    invoke_s0ix "$CASE_DIR" --test-suspend
    assert_eq "3" "$LAST_RC" "after missing: rc 3 unavailable"
    assert_contains "Found PMC Core" "$LAST_OUT" "after missing: BEFORE read succeeded"
    assert_contains "after suspend" "$LAST_OUT" "after missing: after-suspend context printed"
    assert_contains "path missing" "$LAST_OUT" "after missing: distinct missing-path reason"
    assert_contains "UNAVAILABLE" "$LAST_OUT" "after missing: unavailable summary printed"
    assert_eq "-m freeze -s 10" "$(cat "$CASE_DIR/rtcwake.log" 2> /dev/null || true)" \
        "after missing: rtcwake invoked exactly once with expected args"
    assert_eq "0" "$(cat "$CASE_DIR/sleep.log" 2> /dev/null || true)" \
        "after missing: post-sleep skipped on AFTER failure (only PRE slept)"
}

test_after_readfail() {
    new_case after-readfail
    set_counter "$CASE_DIR" "1000000" "9000000"
    : > "$CASE_DIR/sudo.cat.fail.after" || die "failed to create sudo.cat.fail.after marker"
    invoke_s0ix "$CASE_DIR" --test-suspend
    assert_eq "3" "$LAST_RC" "after read failure: rc 3 unavailable"
    assert_contains "Found PMC Core" "$LAST_OUT" "after read failure: BEFORE read succeeded"
    assert_contains "after suspend" "$LAST_OUT" "after read failure: after-suspend context printed"
    assert_contains "read failure" "$LAST_OUT" "after read failure: distinct read-failure reason"
    assert_contains "UNAVAILABLE" "$LAST_OUT" "after read failure: unavailable summary printed"
    assert_eq "-m freeze -s 10" "$(cat "$CASE_DIR/rtcwake.log" 2> /dev/null || true)" \
        "after read failure: rtcwake invoked exactly once with expected args"
    assert_eq "0" "$(cat "$CASE_DIR/sleep.log" 2> /dev/null || true)" \
        "after read failure: post-sleep skipped on AFTER failure (only PRE slept)"
}

test_after_nonnumeric() {
    new_case after-nonnumeric
    set_counter "$CASE_DIR" "1000000" "garbage"
    invoke_s0ix "$CASE_DIR" --test-suspend
    assert_eq "3" "$LAST_RC" "after non-numeric: rc 3 unavailable"
    assert_contains "Found PMC Core" "$LAST_OUT" "after non-numeric: BEFORE read succeeded"
    assert_contains "after suspend" "$LAST_OUT" "after non-numeric: after-suspend context printed"
    assert_contains "non-numeric" "$LAST_OUT" "after non-numeric: distinct invalid-value reason"
    assert_contains "UNAVAILABLE" "$LAST_OUT" "after non-numeric: unavailable summary printed"
    assert_eq "-m freeze -s 10" "$(cat "$CASE_DIR/rtcwake.log" 2> /dev/null || true)" \
        "after non-numeric: rtcwake invoked exactly once with expected args"
    assert_eq "0" "$(cat "$CASE_DIR/sleep.log" 2> /dev/null || true)" \
        "after non-numeric: post-sleep skipped on AFTER failure (only PRE slept)"
}

test_after_sudo_deny() {
    new_case after-sudo-deny
    set_counter "$CASE_DIR" "1000000" "9000000"
    : > "$CASE_DIR/sudo.deny.after" || die "failed to create sudo.deny.after marker"
    invoke_s0ix "$CASE_DIR" --test-suspend
    assert_eq "3" "$LAST_RC" "after sudo denied: rc 3 unavailable"
    assert_contains "Found PMC Core" "$LAST_OUT" "after sudo denied: BEFORE read succeeded"
    assert_contains "after suspend" "$LAST_OUT" "after sudo denied: after-suspend context printed"
    assert_contains "privileged access failure" "$LAST_OUT" \
        "after sudo denied: distinct privilege failure reason"
    assert_contains "UNAVAILABLE" "$LAST_OUT" "after sudo denied: unavailable summary printed"
    assert_eq "-m freeze -s 10" "$(cat "$CASE_DIR/rtcwake.log" 2> /dev/null || true)" \
        "after sudo denied: rtcwake invoked exactly once with expected args"
    assert_eq "0" "$(cat "$CASE_DIR/sleep.log" 2> /dev/null || true)" \
        "after sudo denied: post-sleep skipped on AFTER failure (only PRE slept)"
}

test_after_nonregular() {
    new_case after-nonregular
    set_counter "$CASE_DIR" "1000000" "9000000"
    : > "$CASE_DIR/rtcwake.dir-after" || die "failed to create rtcwake.dir-after marker"
    invoke_s0ix "$CASE_DIR" --test-suspend
    assert_eq "3" "$LAST_RC" "after non-regular: rc 3 unavailable"
    assert_contains "Found PMC Core" "$LAST_OUT" "after non-regular: BEFORE read succeeded"
    assert_contains "after suspend" "$LAST_OUT" "after non-regular: after-suspend context printed"
    assert_contains "non-regular path" "$LAST_OUT" "after non-regular: distinct non-regular reason"
    assert_contains "UNAVAILABLE" "$LAST_OUT" "after non-regular: unavailable summary printed"
    assert_eq "-m freeze -s 10" "$(cat "$CASE_DIR/rtcwake.log" 2> /dev/null || true)" \
        "after non-regular: rtcwake invoked exactly once with expected args"
    assert_eq "0" "$(cat "$CASE_DIR/sleep.log" 2> /dev/null || true)" \
        "after non-regular: post-sleep skipped on AFTER failure (only PRE slept)"
}

test_after_oversized() {
    new_case after-oversized
    set_counter "$CASE_DIR" "1000000" "9223372036854775808"
    invoke_s0ix "$CASE_DIR" --test-suspend
    assert_eq "3" "$LAST_RC" "after oversized: rc 3 unavailable"
    assert_contains "Found PMC Core" "$LAST_OUT" "after oversized: BEFORE read succeeded"
    assert_contains "after suspend" "$LAST_OUT" "after oversized: after-suspend context printed"
    assert_contains "exceeds signed 64-bit maximum" "$LAST_OUT" \
        "after oversized: distinct out-of-range reason"
    assert_contains "UNAVAILABLE" "$LAST_OUT" "after oversized: unavailable summary printed"
    assert_eq "-m freeze -s 10" "$(cat "$CASE_DIR/rtcwake.log" 2> /dev/null || true)" \
        "after oversized: rtcwake invoked exactly once with expected args"
    assert_eq "0" "$(cat "$CASE_DIR/sleep.log" 2> /dev/null || true)" \
        "after oversized: post-sleep skipped on AFTER failure (only PRE slept)"
}

# ---------------------------------------------------------------------------
# Config validation (exit 64, no hardware/sleep/rtcwake)
# ---------------------------------------------------------------------------
run_invalid_duration_case() {
    # $1=case name $2=seam key (pre|suspend|post) $3=value $4=expected env var name
    # Optional $5=locale override (defaults to helper's C locale)
    local case_name="$1"
    local key="$2"
    local value="$3"
    local expected_var="$4"
    local locale_override="${5:-}"
    new_case "$case_name"
    set_counter "$CASE_DIR" "1000000" "9000000"
    if [ -n "$locale_override" ]; then
        INVOKE_LC_ALL="$locale_override"
        INVOKE_LANG="$locale_override"
    fi
    case "$key" in
        pre) INVOKE_PRE="$value" ;;
        suspend) INVOKE_SUSPEND="$value" ;;
        post) INVOKE_POST="$value" ;;
        *) die "unknown duration seam key: $key" ;;
    esac
    invoke_s0ix "$CASE_DIR" --test-suspend
    assert_eq "64" "$LAST_RC" "$case_name: rc 64 config error"
    assert_eq "" "$LAST_STDOUT" "$case_name: stdout empty on config error"
    assert_contains "Invalid $expected_var" "$LAST_OUT" "$case_name: clear config error message"
    assert_contains "Invalid $expected_var" "$LAST_STDERR" "$case_name: config error on stderr"
    assert_not_contains "Invalid $expected_var" "$LAST_STDOUT" "$case_name: config error not on stdout"
    assert_not_contains "PASSED" "$LAST_OUT" "$case_name: invalid config never reports PASSED"
    assert_not_contains "syntax error" "$LAST_OUT" "$case_name: no arithmetic syntax diagnostics"
    assert_not_contains "value too great for base" "$LAST_OUT" "$case_name: no arithmetic base diagnostics"
    assert_not_contains "invalid arithmetic operator" "$LAST_OUT" "$case_name: no arithmetic operator diagnostics"
    assert_not_contains "arithmetic syntax error" "$LAST_OUT" "$case_name: no arithmetic error diagnostics"
    assert_file_empty "$CASE_DIR/sudo.log" "$case_name: no sudo/hardware probes"
    assert_file_empty "$CASE_DIR/rtcwake.log" "$case_name: rtcwake never invoked"
    assert_file_empty "$CASE_DIR/sleep.log" "$case_name: sleep never invoked"
    assert_file_empty "$CASE_DIR/mount.log" "$case_name: mount never invoked"
}

test_invalid_durations() {
    run_invalid_duration_case invalid-pre-abc pre "abc" C640_S0IX_PRE_SLEEP_SECONDS
    run_invalid_duration_case invalid-pre-negative pre "-1" C640_S0IX_PRE_SLEEP_SECONDS
    run_invalid_duration_case invalid-pre-too-large pre "86401" C640_S0IX_PRE_SLEEP_SECONDS
    run_invalid_duration_case invalid-pre-empty pre "" C640_S0IX_PRE_SLEEP_SECONDS
    run_invalid_duration_case invalid-suspend-zero suspend "0" C640_S0IX_SUSPEND_SECONDS
    run_invalid_duration_case invalid-suspend-negative suspend "-5" C640_S0IX_SUSPEND_SECONDS
    run_invalid_duration_case invalid-suspend-too-large suspend "86401" C640_S0IX_SUSPEND_SECONDS
    run_invalid_duration_case invalid-suspend-huge suspend "999999999999999999999999" C640_S0IX_SUSPEND_SECONDS
    run_invalid_duration_case invalid-post-nonnumeric post "2s" C640_S0IX_POST_SLEEP_SECONDS
    run_invalid_duration_case invalid-post-too-large post "86401" C640_S0IX_POST_SLEEP_SECONDS
    run_invalid_duration_case invalid-pre-space-leading pre " 3" C640_S0IX_PRE_SLEEP_SECONDS
    run_invalid_duration_case invalid-pre-space-trailing pre "3 " C640_S0IX_PRE_SLEEP_SECONDS
    run_invalid_duration_case invalid-pre-tab-leading pre $'\t3' C640_S0IX_PRE_SLEEP_SECONDS
    run_invalid_duration_case invalid-suspend-space-leading suspend " 3" C640_S0IX_SUSPEND_SECONDS
    run_invalid_duration_case invalid-suspend-space-trailing suspend "3 " C640_S0IX_SUSPEND_SECONDS
    run_invalid_duration_case invalid-suspend-tab-leading suspend $'\t3' C640_S0IX_SUSPEND_SECONDS
    run_invalid_duration_case invalid-post-space-leading post " 3" C640_S0IX_POST_SLEEP_SECONDS
    run_invalid_duration_case invalid-post-space-trailing post "3 " C640_S0IX_POST_SLEEP_SECONDS
    run_invalid_duration_case invalid-post-tab-leading post $'\t3' C640_S0IX_POST_SLEEP_SECONDS
}

test_locale_unicode_validation() {
    local locales=("C")
    local locale_name=""
    if [ "$NON_C_LOCALE" != "C" ]; then
        locales+=("$NON_C_LOCALE")
    fi
    for locale_name in "${locales[@]}"; do
        # Non-ASCII Unicode digits must be rejected as config errors (exit 64)
        # before any sudo/sleep/rtcwake or arithmetic diagnostics.
        run_invalid_duration_case "unicode-pre-$locale_name" pre "٣" \
            C640_S0IX_PRE_SLEEP_SECONDS "$locale_name"
        run_invalid_duration_case "unicode-suspend-$locale_name" suspend "３" \
            C640_S0IX_SUSPEND_SECONDS "$locale_name"
        run_invalid_duration_case "unicode-post-$locale_name" post "³" \
            C640_S0IX_POST_SLEEP_SECONDS "$locale_name"

        new_case "unicode-info-pmc-$locale_name"
        set_counter "$CASE_DIR" "１２３" "9000000"
        INVOKE_LC_ALL="$locale_name"
        INVOKE_LANG="$locale_name"
        invoke_s0ix "$CASE_DIR"
        assert_eq "3" "$LAST_RC" "locale $locale_name info unicode counter: rc 3 unavailable"
        assert_contains "non-numeric" "$LAST_OUT" \
            "locale $locale_name info unicode counter: distinct non-numeric reason"
        assert_contains "UNAVAILABLE" "$LAST_OUT" \
            "locale $locale_name info unicode counter: unavailable summary printed"
        assert_file_empty "$CASE_DIR/rtcwake.log" \
            "locale $locale_name info unicode counter: rtcwake never invoked"
        assert_file_empty "$CASE_DIR/sleep.log" \
            "locale $locale_name info unicode counter: sleep never invoked"
        assert_file_empty "$CASE_DIR/mount.log" \
            "locale $locale_name info unicode counter: mount never invoked"

        new_case "unicode-before-pmc-$locale_name"
        set_counter "$CASE_DIR" "٣" "9000000"
        INVOKE_LC_ALL="$locale_name"
        INVOKE_LANG="$locale_name"
        invoke_s0ix "$CASE_DIR" --test-suspend
        assert_eq "3" "$LAST_RC" "locale $locale_name BEFORE unicode counter: rc 3 unavailable"
        assert_contains "non-numeric" "$LAST_OUT" \
            "locale $locale_name BEFORE unicode counter: distinct non-numeric reason"
        assert_contains "UNAVAILABLE" "$LAST_OUT" \
            "locale $locale_name BEFORE unicode counter: unavailable summary printed"
        assert_file_empty "$CASE_DIR/rtcwake.log" \
            "locale $locale_name BEFORE unicode counter: rtcwake never invoked"
        assert_file_empty "$CASE_DIR/sleep.log" \
            "locale $locale_name BEFORE unicode counter: sleep never invoked"
        assert_file_empty "$CASE_DIR/mount.log" \
            "locale $locale_name BEFORE unicode counter: mount never invoked"

        new_case "unicode-after-pmc-$locale_name"
        set_counter "$CASE_DIR" "0" "³"
        INVOKE_LC_ALL="$locale_name"
        INVOKE_LANG="$locale_name"
        invoke_s0ix "$CASE_DIR" --test-suspend
        assert_eq "3" "$LAST_RC" "locale $locale_name AFTER unicode counter: rc 3 unavailable"
        assert_contains "Found PMC Core" "$LAST_OUT" \
            "locale $locale_name AFTER unicode counter: BEFORE read succeeded"
        assert_contains "after suspend" "$LAST_OUT" \
            "locale $locale_name AFTER unicode counter: after-suspend context printed"
        assert_contains "non-numeric" "$LAST_OUT" \
            "locale $locale_name AFTER unicode counter: distinct non-numeric reason"
        assert_contains "UNAVAILABLE" "$LAST_OUT" \
            "locale $locale_name AFTER unicode counter: unavailable summary printed"
        assert_eq "-m freeze -s 10" "$(cat "$CASE_DIR/rtcwake.log" 2> /dev/null || true)" \
            "locale $locale_name AFTER unicode counter: rtcwake invoked exactly once"
    done

    if [ "$NON_C_LOCALE" != "C" ]; then
        new_case "non-c-valid-ascii-$NON_C_LOCALE"
        set_counter "$CASE_DIR" "0" "7000000"
        INVOKE_LC_ALL="$NON_C_LOCALE"
        INVOKE_LANG="$NON_C_LOCALE"
        invoke_s0ix "$CASE_DIR" --test-suspend
        assert_eq "0" "$LAST_RC" "non-C locale valid ASCII: rc 0 pass with nonzero threshold"
        assert_contains "PASSED" "$LAST_OUT" "non-C locale valid ASCII: PASSED summary printed"
        assert_contains "7000000 µs" "$LAST_OUT" "non-C locale valid ASCII: threshold is nonzero 7000000 us"
        assert_contains "70% of configured 10s suspend window" "$LAST_OUT" \
            "non-C locale valid ASCII: configured window shown"
        assert_eq "-m freeze -s 10" "$(cat "$CASE_DIR/rtcwake.log" 2> /dev/null || true)" \
            "non-C locale valid ASCII: rtcwake invoked exactly once"
    fi
}

# ---------------------------------------------------------------------------
# Strict CLI handling (no hardware/log side effects)
# ---------------------------------------------------------------------------
run_cli_error_case() {
    local case_name="$1"
    shift
    new_case "$case_name"
    invoke_s0ix "$CASE_DIR" "$@"
    assert_eq "64" "$LAST_RC" "$case_name: rc 64 usage error"
    assert_eq "" "$LAST_STDOUT" "$case_name: stdout empty on usage error"
    assert_contains "Usage:" "$LAST_STDERR" "$case_name: usage printed to stderr"
    assert_file_empty "$CASE_DIR/sudo.log" "$case_name: no sudo/hardware probes"
    assert_file_empty "$CASE_DIR/rtcwake.log" "$case_name: rtcwake never invoked"
    assert_file_empty "$CASE_DIR/sleep.log" "$case_name: sleep never invoked"
    assert_file_empty "$CASE_DIR/mount.log" "$case_name: mount never invoked"
    assert_file_absent "$CASE_DIR/check-s0ix.log" "$case_name: no log file side effect"
}

test_help_long() {
    new_case help-long
    invoke_s0ix "$CASE_DIR" --help
    assert_eq "0" "$LAST_RC" "help --help: rc 0"
    assert_contains "Usage:" "$LAST_STDOUT" "help --help: usage on stdout"
    assert_contains "Exit codes:" "$LAST_STDOUT" "help --help: exit codes documented"
    assert_contains "64" "$LAST_STDOUT" "help --help: usage/config exit 64 documented"
    assert_contains "70% of configured" "$LAST_STDOUT" "help --help: threshold formula documented"
    assert_contains "immediately before suspend" "$LAST_STDOUT" \
        "help --help: effective BEFORE sample documented"
    assert_contains "immediately after resume" "$LAST_STDOUT" \
        "help --help: immediate AFTER sample documented"
    assert_contains "counter reset/wrap" "$LAST_STDOUT" "help --help: reset measurement documented"
    assert_eq "" "$LAST_STDERR" "help --help: stderr empty"
    assert_file_empty "$CASE_DIR/sudo.log" "help --help: no sudo/hardware probes"
    assert_file_empty "$CASE_DIR/rtcwake.log" "help --help: rtcwake never invoked"
    assert_file_empty "$CASE_DIR/sleep.log" "help --help: sleep never invoked"
    assert_file_empty "$CASE_DIR/mount.log" "help --help: mount never invoked"
    assert_file_absent "$CASE_DIR/check-s0ix.log" "help --help: no log file side effect"
}

test_help_short() {
    new_case help-short
    invoke_s0ix "$CASE_DIR" -h
    assert_eq "0" "$LAST_RC" "help -h: rc 0"
    assert_contains "Usage:" "$LAST_STDOUT" "help -h: usage on stdout"
    assert_contains "Exit codes:" "$LAST_STDOUT" "help -h: exit codes documented"
    assert_eq "" "$LAST_STDERR" "help -h: stderr empty"
    assert_file_empty "$CASE_DIR/sudo.log" "help -h: no sudo/hardware probes"
    assert_file_empty "$CASE_DIR/rtcwake.log" "help -h: rtcwake never invoked"
    assert_file_empty "$CASE_DIR/mount.log" "help -h: mount never invoked"
    assert_file_absent "$CASE_DIR/check-s0ix.log" "help -h: no log file side effect"
}

test_cli_errors() {
    run_cli_error_case cli-typo --test-suspends
    assert_contains "unknown argument" "$LAST_STDERR" "CLI typo: unknown argument named"
    run_cli_error_case cli-extra-help --test-suspend --help
    assert_contains "at most one argument" "$LAST_STDERR" "CLI extra --help: too many arguments named"
    run_cli_error_case cli-extra-positional -t extra
    run_cli_error_case cli-positional foo
}

# ---------------------------------------------------------------------------
# Mount-probe behavior (default path vs customized PMC dir)
# ---------------------------------------------------------------------------
test_mount_probe_custom_dir_skipped() {
    new_case mount-custom-skipped
    set_counter "$CASE_DIR" "12345" "9000000"
    invoke_s0ix "$CASE_DIR"
    assert_eq "0" "$LAST_RC" "custom PMC dir without debugfs mount: rc 0 via privileged fixture"
    assert_contains "Found PMC Core" "$LAST_OUT" "custom PMC dir: counter read succeeds"
    assert_file_empty "$CASE_DIR/mount.log" "custom PMC dir: mount never invoked"
    assert_not_contains "mount -t debugfs" "$(cat "$CASE_DIR/sudo.log" 2> /dev/null || true)" \
        "custom PMC dir: sudo log has no mount command"
}

test_mount_probe_default_not_mounted() {
    new_case mount-default-missing
    set_counter "$CASE_DIR" "12345" "9000000"
    printf '%s\n' \
        'proc /proc proc rw 0 0' \
        'none /sys/kernel/debug tracefs rw 0 0' \
        'debugfs /sys/kernel/debugfs debugfs rw 0 0' > "$CASE_DIR/mounts" \
        || die "failed to write not-mounted fixture"
    INVOKE_PMC_DIR="/sys/kernel/debug/pmc_core"
    INVOKE_MOUNTS_FILE="$CASE_DIR/mounts"
    invoke_s0ix "$CASE_DIR"
    assert_eq "0" "$LAST_RC" "default PMC dir not mounted: rc 0 via privileged fixture"
    assert_contains "Found PMC Core" "$LAST_OUT" "default PMC dir not mounted: counter read succeeds"
    assert_eq "-t debugfs none /sys/kernel/debug" "$(cat "$CASE_DIR/mount.log" 2> /dev/null || true)" \
        "default PMC dir not mounted: mount attempted exactly once"
    assert_file_contains_literal "$CASE_DIR/sudo.log" "mount -t debugfs none /sys/kernel/debug" \
        "default PMC dir not mounted: mount attempted through sudo"
}

test_mount_probe_default_already_mounted() {
    new_case mount-default-mounted
    set_counter "$CASE_DIR" "12345" "9000000"
    printf '%s\n' 'none /sys/kernel/debug debugfs rw,relatime 0 0' > "$CASE_DIR/mounts" \
        || die "failed to write mounted fixture"
    INVOKE_PMC_DIR="/sys/kernel/debug/pmc_core"
    INVOKE_MOUNTS_FILE="$CASE_DIR/mounts"
    invoke_s0ix "$CASE_DIR"
    assert_eq "0" "$LAST_RC" "default PMC dir already mounted: rc 0"
    assert_contains "Found PMC Core" "$LAST_OUT" "default PMC dir already mounted: counter read succeeds"
    assert_file_empty "$CASE_DIR/mount.log" "default PMC dir already mounted: mount never invoked"
    assert_not_contains "mount -t debugfs" "$(cat "$CASE_DIR/sudo.log" 2> /dev/null || true)" \
        "default PMC dir already mounted: sudo log has no mount command"
}

test_mount_probe_default_sudo_denied() {
    new_case mount-default-sudo-deny
    set_counter "$CASE_DIR" "12345" "9000000"
    INVOKE_PMC_DIR="/sys/kernel/debug/pmc_core"
    INVOKE_MOUNTS_FILE="$CASE_DIR/mounts"
    : > "$CASE_DIR/sudo.deny" || die "failed to create sudo.deny marker"
    invoke_s0ix "$CASE_DIR"
    assert_eq "3" "$LAST_RC" "default PMC dir sudo denied: rc 3 unavailable"
    assert_contains "privileged access failure" "$LAST_OUT" \
        "default PMC dir sudo denied: distinct privilege failure reason"
    assert_contains "UNAVAILABLE" "$LAST_OUT" "default PMC dir sudo denied: unavailable summary printed"
    assert_file_empty "$CASE_DIR/mount.log" \
        "default PMC dir sudo denied: mount never invoked"
    assert_not_contains "mount -t debugfs" "$(cat "$CASE_DIR/sudo.log" 2> /dev/null || true)" \
        "default PMC dir sudo denied: sudo log has no mount command"
    assert_file_empty "$CASE_DIR/rtcwake.log" "default PMC dir sudo denied: rtcwake never invoked"
    assert_file_empty "$CASE_DIR/sleep.log" "default PMC dir sudo denied: sleep never invoked"
}

test_mounts_fifo_does_not_hang() {
    new_case mounts-fifo
    mkfifo -- "$CASE_DIR/mounts_fifo" || die "failed to create fifo mounts fixture"
    set_counter "$CASE_DIR" "12345" "9000000"
    # Default PMC dir so is_debugfs_mounted_at_sys_kernel_debug() actually
    # inspects the mounts seam (custom PMC dir would skip the check entirely).
    INVOKE_PMC_DIR="/sys/kernel/debug/pmc_core"
    INVOKE_MOUNTS_FILE="$CASE_DIR/mounts_fifo"
    invoke_s0ix "$CASE_DIR"
    # Non-regular mounts input is rejected (no hang). mount_debugfs_if_needed
    # then treats debugfs as unmounted and may attempt a harmless stubbed mount.
    assert_eq "0" "$LAST_RC" "mounts fifo: rc 0 (non-regular mounts input rejected, no hang)"
    assert_contains "Found PMC Core" "$LAST_OUT" "mounts fifo: info read still works"
    assert_file_empty "$CASE_DIR/rtcwake.log" "mounts fifo: rtcwake never invoked"
}

test_priv_fixture_info_ok
test_test_suspend_pass_default
test_dash_t_alias
test_info_missing_pmc
test_info_readfail_pmc
test_info_nonnumeric_pmc
test_info_sudo_deny
test_info_nonregular
test_info_oversized
test_info_max_counter_ok
test_info_no_s2idle
test_info_mem_sleep_missing
test_info_mem_sleep_directory
test_info_mem_sleep_fifo
test_info_mem_sleep_empty
test_test_no_s2idle_gate
test_test_mem_sleep_unreadable_gate
test_test_mem_sleep_empty_gate
test_test_mem_sleep_directory_gate
test_test_mem_sleep_fifo_gate
test_before_missing
test_before_nonregular
test_before_sudo_deny
test_target_denied
test_before_sudo_test_e_denied
test_before_sudo_test_f_denied
test_before_readfail
test_before_nonnumeric
test_before_oversized
test_delta_zero
test_numeric_zero_fail
test_numeric_zero_pass
test_delta_low
test_delta_high
test_threshold_boundary_7s
test_threshold_custom_suspend_20s
test_leading_zeros
test_leading_zero_range_boundary
test_whitespace_padded_counter
test_sleep_duration_pre_post_and_suspend
test_measurement_excludes_pre_wait
test_measurement_excludes_post_wait
test_measurement_excludes_both_waits
test_measurement_suspend_pass_control
test_second_before_failure_no_suspend
test_default_durations
test_duration_leading_zeros_normalized
test_delta_negative_reset
test_rtcwake_failure
test_missing_rtcwake_restricted_path
test_rtcwake_available_only_in_sudo_path
test_rtcwake_probe_sudo_failure_unavailable
test_rtcwake_probe_unexpected_output_unavailable
test_sudo_absent_restricted_path
test_after_missing
test_after_readfail
test_after_nonnumeric
test_after_sudo_deny
test_after_nonregular
test_after_oversized
test_invalid_durations
test_locale_unicode_validation
test_help_long
test_help_short
test_cli_errors
test_mount_probe_custom_dir_skipped
test_mount_probe_default_not_mounted
test_mount_probe_default_already_mounted
test_mount_probe_default_sudo_denied
test_mounts_fifo_does_not_hang

echo "check-s0ix-test: PASS=$PASS FAIL=$FAIL"
if [ "$FAIL" -ne 0 ]; then
    exit 1
fi
