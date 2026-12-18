#!/usr/bin/env bash
# SPDX-License-Identifier: MIT
# SPDX-FileCopyrightText: 2026 Samson <https://github.com/samson1357924>
# tests/audio-install-test.sh - Honest restart/verify tests for
# audio/install-audio.sh (#67)
#
# Invocation (non-root, no hardware, no real systemctl/sudo):
#   bash tests/audio-install-test.sh
#
# Hermetic: the installer copy is the real script with only the CLI
# dispatcher stripped (fingerprint-harness pattern); SCRIPT_DIR/ROOT_DIR
# are rewritten to the repo, and every host destination is redirected by
# the script's env seams (CROS_ENABLEMENT_UCM_DST /
# CROS_ENABLEMENT_RUN_USER_DIR / manifest+backup dirs in lib/backup.sh).
# PATH is stubbin:farm where farm is a symlink farm of real coreutils, so
# no host systemctl/wpctl/aplay/alsactl/sudo is ever reachable. sudo is a
# passthrough stub (strips -u, rejects ALL bare VAR=val assignments for
# lack of the sudoers SETENV tag -- production routes them through env(1);
# exports the secure PATH securebin:farm before exec; escapes to host
# paths exit 99). manifest_lock/manifest_unlock are depth counters (with a real flock for the stalled probe) in the
# runner (non-root CI cannot satisfy lib/backup.sh's root-owned lock);
# all manifest WRITES still run for real against the sandbox manifest.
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
    if [ "$1" = "$2" ]; then
        ok
    else
        fail "$3 (expected: '$1', got: '$2')"
    fi
}

assert_contains() {
    if printf '%s' "$2" | grep -qF -- "$1"; then
        ok
    else
        fail "$3 (missing: '$1')"
    fi
}

assert_not_contains() {
    if printf '%s' "$2" | grep -qF -- "$1"; then
        fail "$3 (unexpected: '$1')"
    else
        ok
    fi
}

assert_rc_nonzero() {
    # $1=rc $2=message
    if [ "$1" != "0" ]; then
        ok
    else
        fail "$2 (rc is 0)"
    fi
}

assert_no_restart_attempted() {
    # $1=case dir $2=message prefix: the user-manager probe ran and
    # no restart was attempted in either context.
    assert_contains "show-environment" "$(cat "$1/systemctl.log")" "$2: user-manager probe attempted"
    assert_not_contains "restart" "$(cat "$1/systemctl.log")" "$2: no restart attempted"
}

count_matches() {
    # $1=fixed string $2=file -> number of matching lines (0 if none)
    grep -cF -- "$1" "$2" 2> /dev/null || true
}

count_in_text() {
    # $1=fixed string $2=text -> number of matching lines (0 if none)
    printf '%s\n' "$2" | grep -cF -- "$1" || true
}

assert_probe_before_restart() {
    # $1=case dir $2=message prefix: systemctl.log contains the
    # show-environment probe and its first line precedes the first
    # restart line (the probe classifies before any restart job).
    local probe_line="" restart_line=""
    probe_line="$(grep -n 'show-environment' "$1/systemctl.log" 2> /dev/null | head -n 1 | cut -d: -f1)"
    restart_line="$(grep -n 'restart' "$1/systemctl.log" 2> /dev/null | head -n 1 | cut -d: -f1)"
    assert_contains "show-environment" "$(cat "$1/systemctl.log")" "$2: show-environment probe attempted"
    if [ -n "$probe_line" ] && [ -n "$restart_line" ] && [ "$probe_line" -lt "$restart_line" ]; then
        ok
    else
        fail "$2: probe before restart (probe='$probe_line' restart='$restart_line')"
    fi
}

SANDBOX="$(mktemp -d "${TMPDIR:-/tmp}/audio-install-test-XXXXXX")"
cleanup_sandbox() {
    case "$SANDBOX" in
        "${TMPDIR:-/tmp}"/audio-install-test-* | /tmp/audio-install-test-*)
            rm -rf -- "$SANDBOX"
            ;;
    esac
}
trap cleanup_sandbox EXIT

REAL_CP="$(command -v cp)"
REAL_BASH="$(command -v bash)"
export REAL_CP

# ---------------------------------------------------------------------------
# Real-coreutils farm (symlinks; alsactl/wpctl/aplay/systemctl deliberately
# absent so the stubs are the only resolution -- and the alsactl-missing
# case is deterministic on any host).
# ---------------------------------------------------------------------------
FARM="$SANDBOX/realbin"
mkdir -p "$FARM"
for _t in bash env sh cat date dirname basename grep head tail ls mkdir rmdir \
    mktemp python3 realpath readlink rm stat tee install chmod chown timeout sleep \
    sort uniq tr wc sed awk id getent ps flock touch ln seq uname; do
    _p="$(command -v "$_t" 2> /dev/null || true)"
    if [ -n "$_p" ]; then
        ln -s "$_p" "$FARM/$_t"
    fi
done

# ---------------------------------------------------------------------------
# Stub templates. Per-case env knobs:
#   STUB_SYSTEMCTL_RC    legacy systemctl restart exit code (default 0)
#   STUB_MANAGER_RC      show-environment probe exit code (default 0)
#   STUB_MANAGER_ERR     show-environment probe stderr on failure;
#                        unset -> __DEFAULT_CONN__ sentinel (default
#                        connection-failure/absent message); set-empty
#                        prints a newline only (silent probe failure)
#   STUB_RESTART_RC      restart exit code (default: STUB_SYSTEMCTL_RC;
#                        empty/unset falls back to the legacy knob)
#   STUB_RESTART_ERR     restart stderr (default "")
#   STUB_ALSACTL_RC      alsactl exit code (default 0)
#   STUB_APLAY_SOFR      1 -> aplay -l lists sofrt5682 (default 1)
#   STUB_APLAY_RC        aplay exit code (default 0)
#   STUB_WPCTL_SPEAKER   legacy: 1 -> good fixture, 0 -> empty (default 1)
#   STUB_WPCTL_FIXTURE   good|bare|outside-only|not-default|
#                        unassociated-default|empty (default: derived
#                        from STUB_WPCTL_SPEAKER)
#   STUB_WPCTL_RC        wpctl status exit code on fixture (default 0)
#   STUB_WPCTL_FAIL_ATTEMPTS / STUB_WPCTL_FAIL_RC / STUB_WPCTL_FAIL_ERR
#                        first N status attempts fail (default none)
#   STUB_WPCTL_DELAY_ATTEMPTS
#                        next N status attempts print the empty fixture
#   STUB_WPCTL_INSPECT_RC / STUB_WPCTL_INSPECT_ERR
#                        wpctl inspect failure (default: success)
#   STUB_WPCTL_ASSOC     1 -> inspect associated, 0 -> unassociated
#                        (default: derived from the fixture)
#   STUB_SUDO_PROBE      ok | auth-fail | sh-missing (default ok)
# stubbin is the caller PATH; securebin is sudo's secure_path (alsactl
# lives only there, so the probe/init decision uses sudo's PATH only).
# ---------------------------------------------------------------------------
TEMPLATE_STUB="$SANDBOX/template-stubbin"
TEMPLATE_SECUREBIN="$SANDBOX/template-securebin"
mkdir -p "$TEMPLATE_STUB" "$TEMPLATE_SECUREBIN"

cat > "$TEMPLATE_STUB/sudo" << 'EOF'
#!/usr/bin/env bash
printf 'sudo %s\n' "$*" >> "${STUB_CASE_DIR:?}/sudo.log"
for _a in "$@"; do
    _check="$_a"
    case "$_check" in *=*) _check="${_check#*=}" ;; esac
    case "$_check" in
        /usr/share/alsa | /usr/share/alsa/* | /var/lib/cros-enablement | /var/lib/cros-enablement/* | /var/backups/cros-enablement | /var/backups/cros-enablement/* | /usr/local | /usr/local/* | /etc | /etc/* | /run/user | /run/user/*)
            printf 'STUB ESCAPE: sudo asked to touch host path: %s\n' "$_a" >&2
            exit 99
            ;;
    esac
done
if [ "${1:-}" = "-u" ]; then
    shift 2
fi
while case "${1:-}" in *=*) true ;; *) false ;; esac; do
    printf 'sudo: %s: command not permitted (stubbed sudoers SETENV policy)\n' "${1%%=*}" >&2
    exit 1
done
if [ "${1:-}" = "command" ]; then
    printf "sudo: 'command': command not found\n" >&2
    exit 1
fi
if [ "${1:-}" = "sh" ] && [ "${STUB_SUDO_PROBE:-ok}" != "ok" ]; then
    case "${STUB_SUDO_PROBE:-ok}" in
        auth-fail)
            printf 'sudo: a password is required\n' >&2
            ;;
        sh-missing)
            printf "sudo: 'sh': command not found\n" >&2
            ;;
        *)
            printf 'sudo: a password is required\n' >&2
            ;;
    esac
    exit 1
fi
export PATH="$STUB_CASE_DIR/securebin:${STUB_FARM_DIR:?}"
export STUB_VIA_SUDO=1
exec "$@"
EOF

cat > "$TEMPLATE_STUB/systemctl" << 'EOF'
#!/usr/bin/env bash
printf 'systemctl %s\n' "$*" >> "${STUB_CASE_DIR:?}/systemctl.log"
if [ "${STUB_VIA_SUDO:-0}" = "1" ] && [ -s "${STUB_CASE_DIR}/expected-xdg" ]; then
    if [ "${XDG_RUNTIME_DIR:-}" != "$(cat "${STUB_CASE_DIR}/expected-xdg")" ]; then
        printf 'stub systemctl: XDG_RUNTIME_DIR mismatch\n' >&2
        exit 99
    fi
fi
for _a in "$@"; do
    case "$_a" in
        show-environment)
            if [ "${STUB_MANAGER_RC:-0}" != "0" ]; then
                case "${STUB_MANAGER_ERR:-__DEFAULT_CONN__}" in
                    __DEFAULT_CONN__)
                        printf '%s\n' "Failed to connect to user scope bus via local transport: No such file or directory" >&2
                        ;;
                    *)
                        printf '%s\n' "${STUB_MANAGER_ERR:-}" >&2
                        ;;
                esac
                exit "${STUB_MANAGER_RC:-0}"
            fi
            printf 'PATH=/usr/bin\n'
            exit 0
            ;;
        restart)
            if [ -n "${STUB_RESTART_ERR:-}" ]; then
                printf '%s\n' "$STUB_RESTART_ERR" >&2
            fi
            exit "${STUB_RESTART_RC:-${STUB_SYSTEMCTL_RC:-0}}"
            ;;
    esac
done
exit 0
EOF

cat > "$TEMPLATE_SECUREBIN/alsactl" << 'EOF'
#!/usr/bin/env bash
printf 'alsactl %s\n' "$*" >> "${STUB_CASE_DIR:?}/alsactl.log"
exit "${STUB_ALSACTL_RC:-0}"
EOF

cat > "$TEMPLATE_STUB/id" << 'EOF'
#!/bin/bash
echo "${STUB_TARGET_UID:-$EUID}"
exit "${STUB_ID_RC:-0}"
EOF
cat > "$TEMPLATE_STUB/aplay" << 'EOF'
#!/usr/bin/env bash
printf 'aplay %s\n' "$*" >> "${STUB_CASE_DIR:?}/aplay.log"
if [ "${STUB_APLAY_SOFR:-1}" = "1" ]; then
    printf 'card 0: sofrt5682 [HP Pro c640], device 0: sof-rt5682\n'
else
    printf 'card 0: PCH [HDA Intel PCH], device 0: ALC256 Analog\n'
fi
exit "${STUB_APLAY_RC:-0}"
EOF

cat > "$TEMPLATE_STUB/wpctl" << 'EOF'
#!/usr/bin/env bash
printf 'wpctl %s\n' "$*" >> "${STUB_CASE_DIR:?}/wpctl.log"
if [ "${STUB_VIA_SUDO:-0}" = "1" ] && [ -s "${STUB_CASE_DIR}/expected-xdg" ]; then
    if [ "${XDG_RUNTIME_DIR:-}" != "$(cat "${STUB_CASE_DIR}/expected-xdg")" ]; then
        printf 'stub wpctl: XDG_RUNTIME_DIR mismatch\n' >&2
        exit 99
    fi
fi
_print_wpctl_fixture() {
    case "${1:-good}" in
        bare)
            cat <<'WPCTL_FIXTURE_EOF'
 PipeWire
 │
 └─ Audio
    ├─ Sinks:
    │  *  50. Speaker [vol: 0.50]
    │
    └─ Sources:
       *  51. Mic [vol: 1.00]
WPCTL_FIXTURE_EOF
            ;;
        outside-only)
            cat <<'WPCTL_FIXTURE_EOF'
 PipeWire
 │
 ├─ Audio
 │  ├─ Sinks:
 │  │  *  60. HDMI Output [vol: 0.50]
 │  │
 │  ├─ Sources:
 │  │  *  61. USB Speaker Mic [vol: 1.00]
 │  │
 │  └─ Streams:
 │        71. Speaker [vol: 0.50]
 │
 └─ Video
    └─ Sources:
          70. Camera [vol: 1.00]
WPCTL_FIXTURE_EOF
            ;;
        mixed)
            printf '%s\n' Audio Sinks: '* 51. cAVS Speaker' ' 52. Speaker'
            ;;
        stalled) sleep 90 ;;
        failed) exit 2 ;;
        not-default)
            cat <<'WPCTL_FIXTURE_EOF'
 PipeWire
 │
 ├─ Audio
 │  ├─ Devices:
 │  │      89. 400 Series Chipset Family On-Package HD Audio [alsa]
 │  │
 │  ├─ Sinks:
 │  │  *  118. 400 Series Chipset Family On-Package HD Audio HDMI [vol: 0.50]
 │  │      119. 400 Series Chipset Family On-Package HD Audio Speaker [vol: 0.06]
 │  │
 │  └─ Sources:
 │     *  120. 400 Series Chipset Family On-Package HD Audio Microphone [vol: 1.00]
 │
 └─ Video
    └─ Sources:
          121. Integrated Camera [vol: 1.00]
WPCTL_FIXTURE_EOF
            ;;
        unassociated-default)
            cat <<'WPCTL_FIXTURE_EOF'
 PipeWire
 │
 ├─ Audio
 │  ├─ Devices:
 │  │      89. 400 Series Chipset Family On-Package HD Audio [alsa]
 │  │
 │  ├─ Sinks:
 │  │  *  52. USB Audio Speaker [vol: 0.50]
 │  │
 │  └─ Sources:
 │     *  53. USB Audio Microphone [vol: 1.00]
 │
 └─ Video
    └─ Sources:
          54. Integrated Camera [vol: 1.00]
WPCTL_FIXTURE_EOF
            ;;
        empty)
            cat <<'WPCTL_FIXTURE_EOF'
 PipeWire
 │
 ├─ Audio
 │  ├─ Sinks:
 │  │
 │  └─ Sources:
 │
 └─ Video
    └─ Sources:
WPCTL_FIXTURE_EOF
            ;;
        *)
            cat <<'WPCTL_FIXTURE_EOF'
 PipeWire                                     #0.48.0
 │
 ├─ Clients:
 │      76. WirePlumber
 │
 ├─ Audio
 │  ├─ Devices:
 │  │      89. 400 Series Chipset Family On-Package HD Audio [alsa]
 │  │
 │  ├─ Sinks:
 │  │  *  118. 400 Series Chipset Family On-Package HD Audio Speaker [vol: 0.06]
 │  │      119. 400 Series Chipset Family On-Package HD Audio Headphones [vol: 0.40]
 │  │
 │  ├─ Sources:
 │  │  *  120. 400 Series Chipset Family On-Package HD Audio Microphone [vol: 1.00]
 │  │
 │  ├─ Sink endpoints:
 │  │
 │  ├─ Source endpoints:
 │  │
 │  ├─ Filters:
 │  │
 │  └─ Streams:
 │
 └─ Video
    ├─ Devices:
    │      90. Integrated Camera [v4l2]
    │
    └─ Sources:
          121. Integrated Camera [vol: 1.00]
WPCTL_FIXTURE_EOF
            ;;
    esac
}
_fixture="${STUB_WPCTL_FIXTURE:-}"
if [ -z "$_fixture" ]; then
    if [ "${STUB_WPCTL_SPEAKER:-1}" = "1" ]; then
        _fixture="good"
    else
        _fixture="empty"
    fi
fi
if [ "${1:-status}" = "inspect" ]; then
    if [ "${STUB_WPCTL_INSPECT_RC:-0}" != "0" ]; then
        if [ -n "${STUB_WPCTL_INSPECT_OUTPUT:-}" ]; then
            printf '%s\n' "${STUB_WPCTL_INSPECT_OUTPUT}"
        fi
        printf '%s\n' "${STUB_WPCTL_INSPECT_ERR:-Could not connect to PipeWire}" >&2
        exit "${STUB_WPCTL_INSPECT_RC:-0}"
    fi
    if [ -n "${STUB_WPCTL_INSPECT_OUTPUT:-}" ]; then
        printf '%s\n' "${STUB_WPCTL_INSPECT_OUTPUT}"
        exit 0
    fi
    if [ -n "${STUB_WPCTL_FIXTURE_SEQUENCE:-}" ]; then
        _fixture="$(cat "$STUB_CASE_DIR/current-fixture")"
    fi
    case "$_fixture:$2" in
        outside-only:60 | not-default:118)
            printf '%s\n' 'alsa.card_name = "sof-rt5682"' 'device.profile.name = "HiFi: HDMI: sink"'
            exit 0 ;;
    esac
    if [ "${STUB_WPCTL_ASSOC:-}" = "1" ]; then
        _assoc=1
    elif [ "${STUB_WPCTL_ASSOC:-}" = "0" ]; then
        _assoc=0
    else
        case "$_fixture" in
            mixed) if [ "$2" = 52 ]; then _assoc=1; else _assoc=0; fi ;;
            unassociated-default) _assoc=0 ;;
            *) _assoc=1 ;;
        esac
    fi
    if [ "$_assoc" = "1" ]; then
        cat <<'WPCTL_FIXTURE_EOF'
id 118, type "PipeWire:Interface:Node/3"
    alsa.card_name = "sof-rt5682"
    alsa.id = "sofrt5682"
    object.path = "alsa:acp:sofrt5682:0:playback"
    media.class = "Audio/Sink"
    node.name = "alsa_output.pci-cml_rt5682_def.HiFi__Speaker__sink"
    node.nick = "Speaker"
WPCTL_FIXTURE_EOF
    else
        cat <<'WPCTL_FIXTURE_EOF'
id 118, type "PipeWire:Interface:Node/3"
    alsa.card_name = "USB-Audio"
    media.class = "Audio/Sink"
    node.name = "alsa_output.usb-Speaker"
    node.nick = "Speaker"
WPCTL_FIXTURE_EOF
    fi
    exit 0
fi
_count_file="${STUB_CASE_DIR}/wpctl-count"
_count=0
if [ -f "$_count_file" ]; then
    _count="$(cat "$_count_file" 2> /dev/null || true)"
    case "$_count" in
        "" | *[!0-9]*) _count=0 ;;
    esac
fi
_count=$((_count + 1))
printf '%s\n' "$_count" > "$_count_file"
_fail="${STUB_WPCTL_FAIL_ATTEMPTS:-0}"
_delay="${STUB_WPCTL_DELAY_ATTEMPTS:-0}"
case "$_fail" in
    "" | *[!0-9]*) _fail=0 ;;
esac
case "$_delay" in
    "" | *[!0-9]*) _delay=0 ;;
esac
if [ -n "${STUB_WPCTL_FIXTURE_SEQUENCE:-}" ]; then
    IFS=',' read -r -a _seq <<< "${STUB_WPCTL_FIXTURE_SEQUENCE}"
    _idx=$((_count - 1))
    if [ "$_idx" -lt 0 ]; then _idx=0; fi
    if [ "$_idx" -ge "${#_seq[@]}" ]; then _idx=$((${#_seq[@]} - 1)); fi
    _fixture="${_seq[$_idx]}"
    echo "$_fixture" > "$STUB_CASE_DIR/current-fixture"
fi
if [ "$_count" -le "$_fail" ]; then
    printf '%s\n' "${STUB_WPCTL_FAIL_ERR:-Could not connect to PipeWire}" >&2
    exit "${STUB_WPCTL_FAIL_RC:-2}"
fi
if [ "$_count" -le $((_fail + _delay)) ]; then
    _print_wpctl_fixture empty
    exit 0
fi
_print_wpctl_fixture "$_fixture"
exit "${STUB_WPCTL_RC:-0}"
EOF

cat > "$TEMPLATE_STUB/cp" << 'EOF'
#!/usr/bin/env bash
printf 'cp %s\n' "$*" >> "${STUB_CASE_DIR:?}/cp.log"
exec "${REAL_CP:?REAL_CP unset}" "$@"
EOF

cat > "$TEMPLATE_STUB/lsmod" << 'EOF'
#!/usr/bin/env bash
exit 0
EOF
cp "$TEMPLATE_STUB/systemctl" "$TEMPLATE_SECUREBIN/systemctl"
cp "$TEMPLATE_STUB/aplay" "$TEMPLATE_SECUREBIN/aplay"
cp "$TEMPLATE_STUB/wpctl" "$TEMPLATE_SECUREBIN/wpctl"
chmod +x "$TEMPLATE_STUB"/* "$TEMPLATE_SECUREBIN"/*

# Installer copy: real script, dispatcher stripped, dirs pinned to repo.
INSTALL_COPY="$SANDBOX/install-audio-sandbox.sh"
sed \
    -e "s|^SCRIPT_DIR=.*|SCRIPT_DIR=\"$REPO_ROOT/audio\"|" \
    -e "s|^ROOT_DIR=.*|ROOT_DIR=\"$REPO_ROOT\"|" \
    -e '/^ACTION=/,$d' \
    "$REPO_ROOT/audio/install-audio.sh" > "$INSTALL_COPY"

# Runner: source the copy, replace real-user probes and the (root-only)
# manifest lock with deterministic test doubles, then call install_audio
# as a bare final command so set -e propagation stays intact.
RUNNER="$SANDBOX/runner.sh"
cat > "$RUNNER" << 'EOF'
#!/usr/bin/env bash
# shellcheck disable=SC1090
source "${AUDIO_INSTALL_COPY:?}"
export SUDO_USER=testuser
manifest_lock() {
    if [ "$MANIFEST_LOCK_DEPTH" = 0 ] && [ "${STUB_WPCTL_FIXTURE:-}" = stalled ]; then
        exec 9> "$STUB_CASE_DIR/manifest/.install-manifest.lock"
        flock -n 9 || return 1
    fi
    MANIFEST_LOCK_DEPTH=$((MANIFEST_LOCK_DEPTH + 1))
    return 0
}
manifest_unlock() {
    if [ "$MANIFEST_LOCK_DEPTH" -gt 0 ]; then
        MANIFEST_LOCK_DEPTH=$((MANIFEST_LOCK_DEPTH - 1))
    fi
    if [ "$MANIFEST_LOCK_DEPTH" = 0 ] && [ "${STUB_WPCTL_FIXTURE:-}" = stalled ]; then
        exec 9>&-
    fi
    return 0
}
if [ "${STUB_CHECK:-0}" = 1 ]; then
    check_audio_status
else
    install_audio
fi
EOF

CASE_DIR=""
LAST_RC=0
LAST_OUT=""

new_case() {
    # $1=case name (unique)
    CASE_DIR="$SANDBOX/$1"
    mkdir -p "$CASE_DIR/stubbin" "$CASE_DIR/securebin" "$CASE_DIR/tmp" "$CASE_DIR/manifest" \
        "$CASE_DIR/backups" "$CASE_DIR/run-user" "$CASE_DIR/ucm-dst"
    cp "$TEMPLATE_STUB"/* "$CASE_DIR/stubbin/"
    cp "$TEMPLATE_SECUREBIN"/* "$CASE_DIR/securebin/"
    : > "$CASE_DIR/sudo.log"
    : > "$CASE_DIR/systemctl.log"
    : > "$CASE_DIR/alsactl.log"
    : > "$CASE_DIR/aplay.log"
    : > "$CASE_DIR/wpctl.log"
    : > "$CASE_DIR/cp.log"
}

invoke_audio() {
    # $1=case dir. Knobs come from the caller's environment:
    # STUB_SYSTEMCTL_RC STUB_MANAGER_RC STUB_MANAGER_ERR STUB_RESTART_RC
    # STUB_RESTART_ERR STUB_ALSACTL_RC STUB_APLAY_SOFR STUB_APLAY_RC
    # STUB_WPCTL_SPEAKER STUB_WPCTL_RC STUB_WPCTL_FIXTURE
    # STUB_WPCTL_DELAY_ATTEMPTS STUB_WPCTL_FAIL_ATTEMPTS STUB_WPCTL_FAIL_RC
    # STUB_WPCTL_FAIL_ERR STUB_WPCTL_INSPECT_RC STUB_WPCTL_INSPECT_ERR
    # STUB_WPCTL_ASSOC STUB_SUDO_PROBE
    # CROS_ENABLEMENT_WPCTL_VERIFY_ATTEMPTS / _INTERVAL (harness-fast
    # defaults 3 / 0 here; the production installer defaults to 10 / 1
    # when the env vars are unset)
    # CASE_DRY_RUN (1 -> DRY_RUN=1) CASE_SESSION (1 -> run-user/$EUID exists)
    # CASE_STUBBIN (stubbin dir; default $1/stubbin)
    local case_dir="$1"
    if [ "${CASE_SESSION:-0}" = "1" ]; then
        mkdir -p "$case_dir/run-user/$EUID"
        printf '%s' "$case_dir/run-user/$EUID" > "$case_dir/expected-xdg"
    else
        : > "$case_dir/expected-xdg"
    fi
    # Legacy derivation: STUB_RESTART_RC (empty/unset after reset_knobs)
    # falls back to STUB_SYSTEMCTL_RC, so the legacy knob alone drives
    # the restart rc (see test_restart_failure); STUB_MANAGER_ERR uses
    # "-" (not ":-") so unset yields the __DEFAULT_CONN__ sentinel
    # while an explicitly set-empty value stays empty (silent failure).
    LAST_RC=0
    # shellcheck disable=SC2097,SC2098 # prefix expansions intentionally see the caller's values, not same-command assignments
    PATH="${CASE_STUBBIN:-$case_dir/stubbin}:$FARM" \
        STUB_CASE_DIR="$case_dir" \
        AUDIO_INSTALL_COPY="$INSTALL_COPY" \
        LOG_FILE="$case_dir/install.log" \
        TMPDIR="$case_dir/tmp" \
        CROS_ENABLEMENT_MANIFEST_DIR="$case_dir/manifest" \
        CROS_ENABLEMENT_BACKUP_DIR="$case_dir/backups" \
        CROS_ENABLEMENT_UCM_DST="$case_dir/ucm-dst" \
        CROS_ENABLEMENT_RUN_USER_DIR="$case_dir/run-user" \
        DRY_RUN="${CASE_DRY_RUN:-0}" \
        STUB_SYSTEMCTL_RC="${STUB_SYSTEMCTL_RC:-0}" \
        STUB_MANAGER_RC="${STUB_MANAGER_RC:-0}" \
        STUB_MANAGER_ERR="${STUB_MANAGER_ERR-__DEFAULT_CONN__}" \
        STUB_RESTART_RC="${STUB_RESTART_RC:-${STUB_SYSTEMCTL_RC:-0}}" \
        STUB_RESTART_ERR="${STUB_RESTART_ERR:-}" \
        STUB_ALSACTL_RC="${STUB_ALSACTL_RC:-0}" \
        STUB_APLAY_SOFR="${STUB_APLAY_SOFR:-1}" \
        STUB_APLAY_RC="${STUB_APLAY_RC:-0}" \
        STUB_WPCTL_SPEAKER="${STUB_WPCTL_SPEAKER:-1}" \
        STUB_WPCTL_RC="${STUB_WPCTL_RC:-}" \
        STUB_WPCTL_FIXTURE="${STUB_WPCTL_FIXTURE:-}" \
        STUB_WPCTL_FIXTURE_SEQUENCE="${STUB_WPCTL_FIXTURE_SEQUENCE:-}" \
        STUB_WPCTL_DELAY_ATTEMPTS="${STUB_WPCTL_DELAY_ATTEMPTS:-0}" \
        STUB_WPCTL_FAIL_ATTEMPTS="${STUB_WPCTL_FAIL_ATTEMPTS:-0}" \
        STUB_WPCTL_FAIL_RC="${STUB_WPCTL_FAIL_RC:-}" \
        STUB_WPCTL_FAIL_ERR="${STUB_WPCTL_FAIL_ERR:-}" \
        STUB_WPCTL_INSPECT_RC="${STUB_WPCTL_INSPECT_RC:-}" \
        STUB_WPCTL_INSPECT_ERR="${STUB_WPCTL_INSPECT_ERR:-}" \
        STUB_WPCTL_INSPECT_OUTPUT="${STUB_WPCTL_INSPECT_OUTPUT:-}" \
        STUB_WPCTL_ASSOC="${STUB_WPCTL_ASSOC:-}" \
        CROS_ENABLEMENT_WPCTL_VERIFY_ATTEMPTS="${CROS_ENABLEMENT_WPCTL_VERIFY_ATTEMPTS:-3}" \
        CROS_ENABLEMENT_WPCTL_VERIFY_INTERVAL="${CROS_ENABLEMENT_WPCTL_VERIFY_INTERVAL:-0}" \
        STUB_SUDO_PROBE="${STUB_SUDO_PROBE:-ok}" \
        STUB_FARM_DIR="$FARM" \
        REAL_CP="$REAL_CP" \
        "$REAL_BASH" "$RUNNER" > "$case_dir/out.txt" 2> "$case_dir/err.txt" || LAST_RC=$?
    LAST_OUT="$(cat "$case_dir/out.txt" "$case_dir/err.txt" 2> /dev/null || true)"
}

reset_knobs() {
    STUB_SYSTEMCTL_RC=0
    STUB_MANAGER_RC=0
    unset STUB_MANAGER_ERR
    STUB_RESTART_RC=""
    STUB_RESTART_ERR=""
    STUB_ALSACTL_RC=0
    STUB_APLAY_SOFR=1
    STUB_APLAY_RC=""
    STUB_WPCTL_SPEAKER=1
    STUB_WPCTL_RC=""
    STUB_WPCTL_FIXTURE=""
    STUB_WPCTL_FIXTURE_SEQUENCE=""
    STUB_WPCTL_DELAY_ATTEMPTS=""
    STUB_WPCTL_FAIL_ATTEMPTS=""
    STUB_WPCTL_FAIL_RC=""
    STUB_WPCTL_FAIL_ERR=""
    STUB_WPCTL_INSPECT_RC=""
    STUB_WPCTL_INSPECT_ERR=""
    STUB_WPCTL_INSPECT_OUTPUT=""
    STUB_WPCTL_ASSOC=""
    CROS_ENABLEMENT_WPCTL_VERIFY_ATTEMPTS=""
    CROS_ENABLEMENT_WPCTL_VERIFY_INTERVAL=""
    STUB_SUDO_PROBE=ok
    CASE_DRY_RUN=0
    CASE_SESSION=0
    CASE_STUBBIN=""
}

installed_count() {
    # $1=case dir -> number of UCM files deployed into the sandbox dst
    find "$1/ucm-dst" -type f 2> /dev/null | wc -l | tr -d ' '
}

# (a) Session present, manager reachable, restart rc1 (legacy
# STUB_SYSTEMCTL_RC knob) -> rc!=0, no restarted/final success, error
# names NOT restarted + remediation; files WERE installed. The probe
# precedes the restart in systemctl.log.
test_restart_failure() {
    reset_knobs
    new_case restart-fail
    export STUB_SYSTEMCTL_RC=1 CASE_SESSION=1
    invoke_audio "$CASE_DIR"
    assert_rc_nonzero "$LAST_RC" "restart-fail: rc nonzero on systemctl restart failure"
    assert_contains "installed but PipeWire/WirePlumber NOT restarted" "$LAST_OUT" "restart-fail: error says installed but NOT restarted"
    assert_contains "systemctl --user restart pipewire wireplumber" "$LAST_OUT" "restart-fail: remediation command named"
    assert_not_contains "PipeWire & WirePlumber restarted for session user" "$LAST_OUT" "restart-fail: no restarted success line"
    assert_not_contains "completed successfully" "$LAST_OUT" "restart-fail: no final success banner"
    assert_contains "Audio UCM configuration FAILED" "$LAST_OUT" "restart-fail: FAIL banner printed"
    assert_contains "restart pipewire wireplumber" "$(cat "$CASE_DIR/sudo.log")" "restart-fail: sudo restart was attempted"
    assert_probe_before_restart "$CASE_DIR" "restart-fail"
    assert_eq "8" "$(installed_count "$CASE_DIR")" "restart-fail: all 8 UCM files installed into sandbox dst"
}

# (b) No session (no run-user/<uid>) and caller user manager absent
# (probe connection failure) -> deferred wording, qualified banner,
# rc0, and no restart attempted in either context.
test_no_session_deferred() {
    reset_knobs
    new_case no-session
    export STUB_MANAGER_RC=1 CASE_SESSION=0
    invoke_audio "$CASE_DIR"
    assert_eq "0" "$LAST_RC" "no-session: rc 0 (deferred is not a failure)"
    assert_contains "No active user audio session found for caller '" "$LAST_OUT" "no-session: deferred message names caller context"
    assert_contains "will take effect after next login or reboot" "$LAST_OUT" "no-session: deferred message says will take effect after next login"
    assert_contains "(deferred activation)" "$LAST_OUT" "no-session: qualified banner"
    assert_contains "will activate on next login or reboot" "$LAST_OUT" "no-session: banner says will activate on next login"
    assert_not_contains "installed and restarted; routing verified" "$LAST_OUT" "no-session: no unqualified restarted banner"
    assert_not_contains "Audio UCM configuration FAILED" "$LAST_OUT" "no-session: no FAIL banner"
    assert_not_contains "restart pipewire wireplumber" "$(cat "$CASE_DIR/sudo.log")" "no-session: primary sudo restart not attempted"
    assert_no_restart_attempted "$CASE_DIR" "no-session"
}

# (c) Session present, restart rc0, verification passes -> restarted +
# final success, rc0.
test_restart_success() {
    reset_knobs
    new_case restart-ok
    export CASE_SESSION=1
    invoke_audio "$CASE_DIR"
    assert_eq "0" "$LAST_RC" "restart-ok: rc 0"
    assert_contains "PipeWire & WirePlumber restarted for session user 'testuser'." "$LAST_OUT" "restart-ok: restarted success line"
    assert_contains "Audio UCM configuration completed successfully!" "$LAST_OUT" "restart-ok: final success banner"
    assert_contains "installed and restarted; routing verified" "$LAST_OUT" "restart-ok: banner distinguishes restarted"
    assert_contains "PipeWire Speaker sink verified!" "$LAST_OUT" "restart-ok: wpctl verification positive"
    assert_contains "ALSA card 'sofrt5682' is active." "$LAST_OUT" "restart-ok: aplay verification positive"
    assert_contains "-u testuser env XDG_RUNTIME_DIR=" "$(cat "$CASE_DIR/sudo.log")" "restart-ok: restart ran as session user with XDG_RUNTIME_DIR via env(1)"
    assert_contains "env XDG_RUNTIME_DIR=" "$(cat "$CASE_DIR/sudo.log")" "restart-ok: XDG_RUNTIME_DIR routed through env(1) (bare sudo VAR= needs SETENV)"
    assert_contains "LC_ALL=C wpctl status" "$(cat "$CASE_DIR/sudo.log")" "restart-ok: wpctl via sudo session, LC_ALL behind env(1)"
    assert_contains "wpctl inspect 118" "$(cat "$CASE_DIR/sudo.log")" "restart-ok: wpctl inspect ran via sudo for sink 118"
    assert_eq "1" "$(count_in_text "PipeWire Speaker sink verified!" "$LAST_OUT")" "restart-ok: exactly one verified line"
    assert_eq "8" "$(installed_count "$CASE_DIR")" "restart-ok: all 8 UCM files installed"
}

# (d) Restart rc0 but verification fails -> rc!=0, no final success.
test_verify_wpctl_failure() {
    reset_knobs
    new_case verify-wpctl-fail
    export CASE_SESSION=1 STUB_WPCTL_SPEAKER=0
    invoke_audio "$CASE_DIR"
    assert_rc_nonzero "$LAST_RC" "verify-wpctl-fail: rc nonzero when Speaker sink missing"
    assert_contains "PipeWire & WirePlumber restarted for session user" "$LAST_OUT" "verify-wpctl-fail: restart itself reported"
    assert_contains "Verification failed: PipeWire Speaker sink" "$LAST_OUT" "verify-wpctl-fail: verification error printed"
    assert_contains "timed out after 3 attempt" "$LAST_OUT" "verify-wpctl-fail: empty fixture exhausts the poll with timeout wording"
    assert_eq "3" "$(count_matches "wpctl status" "$CASE_DIR/wpctl.log")" "verify-wpctl-fail: polled status three times (harness default attempts)"
    assert_not_contains "completed successfully" "$LAST_OUT" "verify-wpctl-fail: no final success banner"
}

test_verify_aplay_failure() {
    reset_knobs
    new_case verify-aplay-fail
    export CASE_SESSION=1 STUB_APLAY_SOFR=0
    invoke_audio "$CASE_DIR"
    assert_rc_nonzero "$LAST_RC" "verify-aplay-fail: rc nonzero when sofrt5682 card missing"
    assert_contains "Verification failed: ALSA card 'sofrt5682'" "$LAST_OUT" "verify-aplay-fail: verification error printed"
    assert_not_contains "completed successfully" "$LAST_OUT" "verify-aplay-fail: no final success banner"
}

# (e1) alsactl present but rc1 -> log_error, install fails even though
# restart+verification pass.
test_alsactl_failure() {
    reset_knobs
    new_case alsactl-fail
    export CASE_SESSION=1 STUB_ALSACTL_RC=1
    invoke_audio "$CASE_DIR"
    assert_rc_nonzero "$LAST_RC" "alsactl-fail: rc nonzero on alsactl init failure"
    assert_contains "alsactl init failed (rc=1)" "$LAST_OUT" "alsactl-fail: visible alsactl error"
    assert_contains "PipeWire & WirePlumber restarted for session user" "$LAST_OUT" "alsactl-fail: restart still attempted and reported"
    assert_not_contains "completed successfully" "$LAST_OUT" "alsactl-fail: no final success banner"
}

# (e2) alsactl missing from PATH -> visible warn, NOT fatal.
test_alsactl_missing() {
    reset_knobs
    new_case alsactl-missing
    rm -f "$CASE_DIR/securebin/alsactl"
    export CASE_SESSION=1
    invoke_audio "$CASE_DIR"
    assert_eq "0" "$LAST_RC" "alsactl-missing: rc 0 (missing binary is warn-only)"
    assert_contains "alsactl not found; skipping ALSA control initialization" "$LAST_OUT" "alsactl-missing: visible warn"
    assert_contains "installed and restarted; routing verified" "$LAST_OUT" "alsactl-missing: final success banner still printed"
    assert_eq "" "$(cat "$CASE_DIR/alsactl.log")" "alsactl-missing: alsactl stub never invoked"
}

# (f) Dry-run -> rc0, dry-run lines only, zero stub mutations recorded
# (manager/restart knobs are failing traps: the probe must never run).
test_dry_run() {
    reset_knobs
    new_case dry-run
    export CASE_SESSION=1 CASE_DRY_RUN=1 STUB_MANAGER_RC=1 STUB_RESTART_RC=1
    invoke_audio "$CASE_DIR"
    assert_eq "0" "$LAST_RC" "dry-run: rc 0"
    assert_contains "DRY-RUN" "$LAST_OUT" "dry-run: dry-run lines present"
    assert_contains "Dry-run complete: no system changes were made." "$LAST_OUT" "dry-run: dry-run completion line"
    assert_not_contains "Installed conf.d" "$LAST_OUT" "dry-run: no Installed success lines"
    assert_not_contains "completed successfully" "$LAST_OUT" "dry-run: no final success banner"
    assert_not_contains "restarted for session user" "$LAST_OUT" "dry-run: no restarted success line"
    assert_eq "" "$(cat "$CASE_DIR/sudo.log")" "dry-run: sudo never invoked"
    assert_eq "" "$(cat "$CASE_DIR/systemctl.log")" "dry-run: systemctl never invoked"
    assert_eq "" "$(cat "$CASE_DIR/alsactl.log")" "dry-run: alsactl never invoked"
    assert_eq "" "$(cat "$CASE_DIR/cp.log")" "dry-run: cp never invoked"
    assert_eq "0" "$(installed_count "$CASE_DIR")" "dry-run: nothing installed into dst"
}

# (g) No session dir, caller manager reachable, fallback own-session
# WirePlumber restart succeeds -> treated as restarted (wireplumber-only
# scope), verification gates, rc0. The probe precedes the restart.
test_fallback_restart_success() {
    reset_knobs
    new_case fallback-ok
    export CASE_SESSION=0 STUB_MANAGER_RC=0 STUB_RESTART_RC=0
    invoke_audio "$CASE_DIR"
    assert_eq "0" "$LAST_RC" "fallback-ok: rc 0"
    assert_contains "WirePlumber restarted in the caller's user session" "$LAST_OUT" "fallback-ok: fallback restarted line names caller session"
    assert_contains "restart wireplumber" "$(cat "$CASE_DIR/systemctl.log")" "fallback-ok: fallback systemctl attempted"
    assert_probe_before_restart "$CASE_DIR" "fallback-ok"
    assert_contains "WirePlumber restarted (caller session)" "$LAST_OUT" "fallback-ok: final banner names caller-session scope"
}

# (i) Deferred + BOTH verification misses -> rc0, warn-only wording,
# deferred banner, no FAIL. Mutation-sensitive: making verification
# unconditional-fatal (dropping the restart_state guard) fails here.
test_deferred_verify_failure() {
    reset_knobs
    new_case deferred-verify-fail
    export CASE_SESSION=0 STUB_MANAGER_RC=1 STUB_WPCTL_SPEAKER=0 STUB_APLAY_SOFR=0
    invoke_audio "$CASE_DIR"
    assert_eq "0" "$LAST_RC" "deferred-verify-fail: rc 0 (verify misses not separately fatal when deferred)"
    assert_contains "(not separately fatal: no restarted session to verify against)" "$LAST_OUT" "deferred-verify-fail: warn-only wording present"
    assert_contains "(deferred activation)" "$LAST_OUT" "deferred-verify-fail: deferred banner present"
    assert_not_contains "Verification failed:" "$LAST_OUT" "deferred-verify-fail: no verification error lines"
    assert_not_contains "Audio UCM configuration FAILED" "$LAST_OUT" "deferred-verify-fail: no FAIL banner"
    assert_no_restart_attempted "$CASE_DIR" "deferred-verify-fail"
}

# (ii) Deferred + alsactl present-but-failing -> rc!=0 (fatal): a real
# alsactl init failure is not swallowed by absent manager/deferred state.
test_deferred_alsactl_failure() {
    reset_knobs
    new_case deferred-alsactl-fail
    export CASE_SESSION=0 STUB_MANAGER_RC=1 STUB_ALSACTL_RC=1 STUB_WPCTL_SPEAKER=0 STUB_APLAY_SOFR=0
    invoke_audio "$CASE_DIR"
    assert_rc_nonzero "$LAST_RC" "deferred-alsactl-fail: rc nonzero (alsactl init failure is fatal)"
    assert_contains "alsactl init failed (rc=1)" "$LAST_OUT" "deferred-alsactl-fail: alsactl error printed"
    assert_not_contains "alsactl init failure is not separately fatal" "$LAST_OUT" "deferred-alsactl-fail: no deferred-warn-only wording"
    assert_contains "Audio UCM configuration FAILED" "$LAST_OUT" "deferred-alsactl-fail: FAIL banner present"
    assert_not_contains "completed successfully" "$LAST_OUT" "deferred-alsactl-fail: no success banner"
    assert_no_restart_attempted "$CASE_DIR" "deferred-alsactl-fail"
}

# (iii) Fallback restart rc0 (restarted via fallback) + verify fail ->
# rc1 fatal: the verify guard applies to fallback-restarted state too.
test_fallback_verify_failure() {
    reset_knobs
    new_case fallback-verify-fail
    export CASE_SESSION=0 STUB_MANAGER_RC=0 STUB_RESTART_RC=0 STUB_WPCTL_SPEAKER=0
    invoke_audio "$CASE_DIR"
    assert_rc_nonzero "$LAST_RC" "fallback-verify-fail: rc nonzero (fallback-restarted verify failure is fatal)"
    assert_contains "WirePlumber restarted in the caller's user session" "$LAST_OUT" "fallback-verify-fail: fallback restarted line"
    assert_contains "Verification failed: PipeWire Speaker sink" "$LAST_OUT" "fallback-verify-fail: verification error printed"
    assert_contains "verify manually: wpctl status; aplay -l" "$LAST_OUT" "fallback-verify-fail: manual-verify hint printed"
    assert_not_contains "completed successfully" "$LAST_OUT" "fallback-verify-fail: no final success banner"
}

# (iv) sudo probe auth failure -> always fatal rc1 even though the
# session restart+verify succeed: could-not-probe is not alsactl-missing.
test_probe_auth_failure() {
    reset_knobs
    new_case probe-auth-fail
    export CASE_SESSION=1 STUB_SUDO_PROBE=auth-fail
    invoke_audio "$CASE_DIR"
    assert_rc_nonzero "$LAST_RC" "probe-auth-fail: rc nonzero on sudo probe auth failure"
    assert_contains "Could not probe alsactl via sudo" "$LAST_OUT" "probe-auth-fail: probe error printed"
    assert_contains "a password is required" "$LAST_OUT" "probe-auth-fail: sudo stderr surfaced"
    assert_not_contains "alsactl not found" "$LAST_OUT" "probe-auth-fail: not misreported as missing alsactl"
    assert_contains "Audio UCM configuration FAILED" "$LAST_OUT" "probe-auth-fail: FAIL banner printed"
    assert_eq "" "$(cat "$CASE_DIR/alsactl.log")" "probe-auth-fail: alsactl init never attempted"
    assert_eq "0" "$(find "$CASE_DIR/tmp" -type f 2> /dev/null | wc -l | tr -d ' ')" "probe-auth-fail: no leftover probe temp files"
}

# (v) sudo probe sh-missing -> always fatal rc1, probe error printed.
test_probe_sh_missing() {
    reset_knobs
    new_case probe-sh-missing
    export CASE_SESSION=1 STUB_SUDO_PROBE=sh-missing
    invoke_audio "$CASE_DIR"
    assert_rc_nonzero "$LAST_RC" "probe-sh-missing: rc nonzero on sudo probe sh failure"
    assert_contains "Could not probe alsactl via sudo" "$LAST_OUT" "probe-sh-missing: probe error printed"
    assert_contains "'sh': command not found" "$LAST_OUT" "probe-sh-missing: sudo stderr surfaced"
    assert_not_contains "alsactl not found" "$LAST_OUT" "probe-sh-missing: not misreported as missing alsactl"
    assert_contains "Audio UCM configuration FAILED" "$LAST_OUT" "probe-sh-missing: FAIL banner printed"
    assert_eq "" "$(cat "$CASE_DIR/alsactl.log")" "probe-sh-missing: alsactl init never attempted"
    assert_eq "0" "$(find "$CASE_DIR/tmp" -type f 2> /dev/null | wc -l | tr -d ' ')" "probe-sh-missing: no leftover probe temp files"
}

# (v-bis) Deferred + probe failure -> always fatal rc1: probe failure is
# NOT routed through alsactl_failed (warn-only when deferred). Kills the
# mutant setting alsactl_failed=1 instead of result_rc=1 in the probe
# branch: that mutant would report deferred success rc0 here while still
# passing the restarted probe tests above (alsactl_failed is fatal there).
test_deferred_probe_failure() {
    reset_knobs
    new_case deferred-probe-fail
    export CASE_SESSION=0 STUB_MANAGER_RC=1 STUB_SUDO_PROBE=auth-fail
    invoke_audio "$CASE_DIR"
    assert_rc_nonzero "$LAST_RC" "deferred-probe-fail: rc nonzero on probe failure even when deferred"
    assert_contains "Could not probe alsactl via sudo" "$LAST_OUT" "deferred-probe-fail: probe error printed"
    assert_contains "Audio UCM configuration FAILED" "$LAST_OUT" "deferred-probe-fail: FAIL banner printed"
    assert_not_contains "(deferred activation)" "$LAST_OUT" "deferred-probe-fail: no deferred success banner"
    assert_eq "" "$(cat "$CASE_DIR/alsactl.log")" "deferred-probe-fail: alsactl init never attempted"
    assert_eq "0" "$(find "$CASE_DIR/tmp" -type f 2> /dev/null | wc -l | tr -d ' ')" "deferred-probe-fail: no leftover probe temp files"
    assert_no_restart_attempted "$CASE_DIR" "deferred-probe-fail"
}

# (vi) alsactl only on caller PATH (stubbin), absent from sudo's secure
# PATH (securebin) -> probe MISSING, init never attempted, rc0.
# Kills the caller-PATH probe mutant.
test_alsactl_caller_only() {
    reset_knobs
    new_case alsactl-caller-only
    cp "$CASE_DIR/securebin/alsactl" "$CASE_DIR/stubbin/alsactl"
    rm -f "$CASE_DIR/securebin/alsactl"
    export CASE_SESSION=1
    invoke_audio "$CASE_DIR"
    assert_eq "0" "$LAST_RC" "alsactl-caller-only: rc 0 (caller-PATH alsactl ignored under sudo)"
    assert_contains "alsactl not found; skipping" "$LAST_OUT" "alsactl-caller-only: probe reports missing in secure PATH"
    assert_eq "" "$(cat "$CASE_DIR/alsactl.log")" "alsactl-caller-only: alsactl stub never invoked"
}

# (vii) Primary session dir exists but its user manager is absent
# (probe connection failure) -> deferred rc0, unreachable wording,
# no restart attempted, no unqualified restarted banner.
test_primary_stale_dir() {
    reset_knobs
    new_case primary-stale-dir
    export CASE_SESSION=1 STUB_MANAGER_RC=1
    invoke_audio "$CASE_DIR"
    assert_eq "0" "$LAST_RC" "primary-stale-dir: rc 0 (deferred is not a failure)"
    assert_contains "(deferred activation)" "$LAST_OUT" "primary-stale-dir: deferred banner"
    assert_contains "unreachable" "$LAST_OUT" "primary-stale-dir: unreachable wording"
    assert_no_restart_attempted "$CASE_DIR" "primary-stale-dir"
    assert_not_contains "Audio UCM configuration FAILED" "$LAST_OUT" "primary-stale-dir: no FAIL banner"
    assert_not_contains "installed and restarted" "$LAST_OUT" "primary-stale-dir: no unqualified restarted banner"
}

# (viii) Primary probe indeterminate (sudo denial text) -> rc!=0,
# FAIL banner, probe error surfaced, no restart attempted.
test_primary_probe_indeterminate() {
    reset_knobs
    new_case primary-probe-indeterminate
    export CASE_SESSION=1 STUB_MANAGER_RC=1 STUB_MANAGER_ERR="sudo: a password is required"
    invoke_audio "$CASE_DIR"
    assert_rc_nonzero "$LAST_RC" "primary-probe-indeterminate: rc nonzero on indeterminate probe"
    assert_contains "Audio UCM configuration FAILED" "$LAST_OUT" "primary-probe-indeterminate: FAIL banner printed"
    assert_contains "a password is required" "$LAST_OUT" "primary-probe-indeterminate: probe error surfaced"
    assert_not_contains "(deferred activation)" "$LAST_OUT" "primary-probe-indeterminate: no deferred banner"
    assert_no_restart_attempted "$CASE_DIR" "primary-probe-indeterminate"
}

# (viii-b) Primary probe: socket Permission denied is NOT absence -> rc!=0.
test_primary_probe_socket_permission_denied() {
    reset_knobs
    new_case primary-probe-socket-perm
    export CASE_SESSION=1 STUB_MANAGER_RC=1 STUB_MANAGER_ERR="Failed to connect to socket /run/user/1000/systemd/private: Permission denied"
    invoke_audio "$CASE_DIR"
    assert_rc_nonzero "$LAST_RC" "primary-probe-socket-perm: rc nonzero (permission denied is not absence)"
    assert_contains "Audio UCM configuration FAILED" "$LAST_OUT" "primary-probe-socket-perm: FAIL banner"
    assert_contains "Permission denied" "$LAST_OUT" "primary-probe-socket-perm: probe error surfaced"
    assert_not_contains "(deferred activation)" "$LAST_OUT" "primary-probe-socket-perm: no deferred banner"
    assert_no_restart_attempted "$CASE_DIR" "primary-probe-socket-perm"
}

# (viii-c) Primary probe: socket no-such-file is genuine absence -> deferred rc0.
test_primary_probe_socket_no_such_file_deferred() {
    reset_knobs
    new_case primary-probe-socket-nosuch
    export CASE_SESSION=1 STUB_MANAGER_RC=1 STUB_MANAGER_ERR="Failed to connect to socket /run/user/1000/bus: No such file or directory"
    invoke_audio "$CASE_DIR"
    assert_eq "0" "$LAST_RC" "primary-probe-socket-nosuch: rc 0 (deferred on genuine no-socket)"
    assert_contains "(deferred activation)" "$LAST_OUT" "primary-probe-socket-nosuch: deferred banner"
    assert_no_restart_attempted "$CASE_DIR" "primary-probe-socket-nosuch"
}

# (ix) Caller manager reachable but WirePlumber restart rc1 -> rc!=0,
# NOT-restarted error with wireplumber-only remediation.
test_fallback_restart_failure() {
    reset_knobs
    new_case fallback-restart-fail
    export CASE_SESSION=0 STUB_MANAGER_RC=0 STUB_RESTART_RC=1
    invoke_audio "$CASE_DIR"
    assert_rc_nonzero "$LAST_RC" "fallback-restart-fail: rc nonzero on caller restart failure"
    assert_contains "WirePlumber NOT restarted" "$LAST_OUT" "fallback-restart-fail: NOT restarted error"
    assert_contains "systemctl --user restart wireplumber" "$LAST_OUT" "fallback-restart-fail: remediation names wireplumber only"
    assert_not_contains "No active user audio session" "$LAST_OUT" "fallback-restart-fail: not misreported as no session"
    assert_contains "Audio UCM configuration FAILED" "$LAST_OUT" "fallback-restart-fail: FAIL banner printed"
}

# (x) Caller WirePlumber unit missing (restart rc5) -> rc!=0, unit
# error visible, FAIL banner.
test_fallback_unit_missing() {
    reset_knobs
    new_case fallback-unit-missing
    export CASE_SESSION=0 STUB_MANAGER_RC=0 STUB_RESTART_RC=5 STUB_RESTART_ERR="Failed to restart wireplumber.service: Unit wireplumber.service not found."
    invoke_audio "$CASE_DIR"
    assert_rc_nonzero "$LAST_RC" "fallback-unit-missing: rc nonzero on missing unit"
    assert_contains "Unit wireplumber.service not found" "$LAST_OUT" "fallback-unit-missing: unit error visible"
    assert_contains "Audio UCM configuration FAILED" "$LAST_OUT" "fallback-unit-missing: FAIL banner printed"
}

test_fallback_probe_systemctl_missing() {
    local mode
    for mode in 0 1; do
        reset_knobs
        new_case "probe-missing-bin-$mode"
        export CASE_SESSION="$mode" STUB_MANAGER_RC=127 STUB_MANAGER_ERR="env: systemctl: No such file or directory"
        invoke_audio "$CASE_DIR"
        assert_rc_nonzero "$LAST_RC" "missing systemctl fails"
        assert_not_contains "(deferred activation)" "$LAST_OUT" "no false deferred banner"
        assert_no_restart_attempted "$CASE_DIR" "probe-missing-bin"
    done
}

# (xi-b) Fallback probe: socket Permission denied is NOT absence -> rc!=0.
test_fallback_probe_socket_permission_denied() {
    reset_knobs
    new_case fallback-probe-socket-perm
    export CASE_SESSION=0 STUB_MANAGER_RC=1 STUB_MANAGER_ERR="Failed to connect to socket /run/user/1000/systemd/private: Permission denied"
    invoke_audio "$CASE_DIR"
    assert_rc_nonzero "$LAST_RC" "fallback-probe-socket-perm: rc nonzero (permission denied is not absence)"
    assert_contains "Audio UCM configuration FAILED" "$LAST_OUT" "fallback-probe-socket-perm: FAIL banner"
    assert_not_contains "(deferred activation)" "$LAST_OUT" "fallback-probe-socket-perm: no deferred banner"
    assert_no_restart_attempted "$CASE_DIR" "fallback-probe-socket-perm"
}

# (xi-c) Fallback probe: socket no-such-file is genuine absence -> deferred rc0.
test_fallback_probe_socket_no_such_file_deferred() {
    reset_knobs
    new_case fallback-probe-socket-nosuch
    export CASE_SESSION=0 STUB_MANAGER_RC=1 STUB_MANAGER_ERR="Failed to connect to socket /run/user/1000/bus: No such file or directory"
    invoke_audio "$CASE_DIR"
    assert_eq "0" "$LAST_RC" "fallback-probe-socket-nosuch: rc 0 (deferred on genuine no-socket)"
    assert_contains "(deferred activation)" "$LAST_OUT" "fallback-probe-socket-nosuch: deferred banner"
    assert_no_restart_attempted "$CASE_DIR" "fallback-probe-socket-nosuch"
}

# (xii) Sink enumerates only on the third poll -> bounded polling
# recovers, rc0, status counted three times, verified exactly once.
test_delayed_sink() {
    reset_knobs
    new_case delayed-sink
    export CASE_SESSION=1 STUB_WPCTL_DELAY_ATTEMPTS=2
    export CROS_ENABLEMENT_WPCTL_VERIFY_ATTEMPTS=5 CROS_ENABLEMENT_WPCTL_VERIFY_INTERVAL=0
    invoke_audio "$CASE_DIR"
    assert_eq "0" "$LAST_RC" "delayed-sink: rc 0 after delayed sink appears"
    assert_eq "3" "$(count_matches "wpctl status" "$CASE_DIR/wpctl.log")" "delayed-sink: polled status three times"
    assert_eq "1" "$(count_in_text "PipeWire Speaker sink verified!" "$LAST_OUT")" "delayed-sink: verified exactly once"
}

# (xiii) wpctl cannot connect for two attempts, then succeeds ->
# transient tool failure is retried, rc0.
test_transient_connect_failure() {
    reset_knobs
    new_case transient-connect
    export CASE_SESSION=1 STUB_WPCTL_FAIL_ATTEMPTS=2 STUB_WPCTL_FAIL_RC=2
    export CROS_ENABLEMENT_WPCTL_VERIFY_ATTEMPTS=5 CROS_ENABLEMENT_WPCTL_VERIFY_INTERVAL=0
    invoke_audio "$CASE_DIR"
    assert_eq "0" "$LAST_RC" "transient-connect: rc 0 after transient wpctl failure"
    assert_eq "3" "$(count_matches "wpctl status" "$CASE_DIR/wpctl.log")" "transient-connect: polled status three times"
    assert_eq "1" "$(count_in_text "PipeWire Speaker sink verified!" "$LAST_OUT")" "transient-connect: verified exactly once"
}

# (xiv) Sink never appears -> polling exhausts with timeout wording,
# rc!=0, FAIL banner, status counted per attempt.
test_persistent_absence_timeout() {
    reset_knobs
    new_case persistent-absence
    export CASE_SESSION=1 STUB_WPCTL_FIXTURE=empty
    export CROS_ENABLEMENT_WPCTL_VERIFY_ATTEMPTS=3 CROS_ENABLEMENT_WPCTL_VERIFY_INTERVAL=0
    invoke_audio "$CASE_DIR"
    assert_rc_nonzero "$LAST_RC" "persistent-absence: rc nonzero when sink never appears"
    assert_contains "timed out after 3 attempt" "$LAST_OUT" "persistent-absence: timeout wording"
    assert_contains "Verification failed: PipeWire Speaker sink" "$LAST_OUT" "persistent-absence: verification error printed"
    assert_eq "3" "$(count_matches "wpctl status" "$CASE_DIR/wpctl.log")" "persistent-absence: polled status three times"
    assert_not_contains "PipeWire Speaker sink verified!" "$LAST_OUT" "persistent-absence: no verified line"
    assert_contains "Audio UCM configuration FAILED" "$LAST_OUT" "persistent-absence: FAIL banner printed"
}

# (xv) Speaker appears only outside Audio Sinks (Sources/Streams) ->
# not a sink, rc!=0.
test_speaker_outside_sinks() {
    reset_knobs
    new_case speaker-outside-sinks
    export CASE_SESSION=1 STUB_WPCTL_FIXTURE=outside-only
    export CROS_ENABLEMENT_WPCTL_VERIFY_ATTEMPTS=2 CROS_ENABLEMENT_WPCTL_VERIFY_INTERVAL=0
    invoke_audio "$CASE_DIR"
    assert_rc_nonzero "$LAST_RC" "speaker-outside-sinks: rc nonzero when Speaker is outside Sinks"
    assert_contains "Verification failed: PipeWire Speaker sink" "$LAST_OUT" "speaker-outside-sinks: verification error printed"
    assert_not_contains "PipeWire Speaker sink verified!" "$LAST_OUT" "speaker-outside-sinks: no verified line"
}

# (xvi) Associated target Speaker present but not the default -> qualified
# warning, rc0 (R77-07). Banner must not claim routing verified.
test_not_default() {
    reset_knobs
    new_case not-default
    export CASE_SESSION=1 STUB_WPCTL_FIXTURE=not-default
    export CROS_ENABLEMENT_WPCTL_VERIFY_ATTEMPTS=2 CROS_ENABLEMENT_WPCTL_VERIFY_INTERVAL=0
    invoke_audio "$CASE_DIR"
    assert_eq "0" "$LAST_RC" "not-default: rc 0 when target Speaker verified but not default"
    assert_contains "NOT the current default sink" "$LAST_OUT" "not-default: qualified non-default wording"
    assert_contains "routing unchanged" "$LAST_OUT" "not-default: banner states routing unchanged"
    assert_not_contains "routing verified" "$LAST_OUT" "not-default: no generic routing-verified banner"
    assert_not_contains "Audio UCM configuration FAILED" "$LAST_OUT" "not-default: no FAIL banner"
}

# (xvii) Default sink is a Speaker but line-unassociated (USB) ->
# verification failure, rc!=0.
test_unassociated_default() {
    reset_knobs
    new_case unassociated-default
    export CASE_SESSION=1 STUB_WPCTL_FIXTURE=unassociated-default
    export CROS_ENABLEMENT_WPCTL_VERIFY_ATTEMPTS=2 CROS_ENABLEMENT_WPCTL_VERIFY_INTERVAL=0
    invoke_audio "$CASE_DIR"
    assert_rc_nonzero "$LAST_RC" "unassociated-default: rc nonzero for unassociated default Speaker"
    assert_contains "Verification failed: PipeWire Speaker sink" "$LAST_OUT" "unassociated-default: verification error printed"
    assert_contains "not associated with sofrt5682" "$LAST_OUT" "unassociated-default: not-associated wording"
    assert_not_contains "PipeWire Speaker sink verified!" "$LAST_OUT" "unassociated-default: no verified line"
}

# (xviii) Line tier says verified-default but inspect shows a
# different card -> inspect-negative overrides, rc!=0.
test_inspect_unassociated_overrides() {
    reset_knobs
    new_case inspect-unassociated
    export CASE_SESSION=1 STUB_WPCTL_FIXTURE=good STUB_WPCTL_ASSOC=0
    export CROS_ENABLEMENT_WPCTL_VERIFY_ATTEMPTS=2 CROS_ENABLEMENT_WPCTL_VERIFY_INTERVAL=0
    invoke_audio "$CASE_DIR"
    assert_rc_nonzero "$LAST_RC" "inspect-unassociated: rc nonzero when inspect overrides line tier"
    assert_contains "Verification failed: PipeWire Speaker sink" "$LAST_OUT" "inspect-unassociated: verification error printed"
    assert_contains "not associated with sofrt5682" "$LAST_OUT" "inspect-unassociated: not-associated wording"
    assert_not_contains "PipeWire Speaker sink verified!" "$LAST_OUT" "inspect-unassociated: no verified line"
}

# (xix) wpctl inspect fails generically (not connect/missing) ->
# must not verify without positive identity (R77-02).
test_inspect_failure_line_fallback() {
    reset_knobs
    new_case inspect-failure-fallback
    export CASE_SESSION=1 STUB_WPCTL_FIXTURE=good STUB_WPCTL_INSPECT_RC=1
    export STUB_WPCTL_INSPECT_ERR="inspect failed"
    export CROS_ENABLEMENT_WPCTL_VERIFY_ATTEMPTS=2 CROS_ENABLEMENT_WPCTL_VERIFY_INTERVAL=0
    invoke_audio "$CASE_DIR"
    assert_rc_nonzero "$LAST_RC" "inspect-failure-fallback: rc nonzero without positive identity"
    assert_not_contains "PipeWire Speaker sink verified" "$LAST_OUT" "inspect-failure-fallback: not verified"
}

# (xx) wpctl status prints a good fixture but exits rc1 -> output is
# never trusted, timeout wording with rc=1, rc!=0.
test_wpctl_rc_with_output() {
    reset_knobs
    new_case wpctl-rc-output
    export CASE_SESSION=1 STUB_WPCTL_FIXTURE=good STUB_WPCTL_RC=1
    export CROS_ENABLEMENT_WPCTL_VERIFY_ATTEMPTS=2 CROS_ENABLEMENT_WPCTL_VERIFY_INTERVAL=0
    invoke_audio "$CASE_DIR"
    assert_rc_nonzero "$LAST_RC" "wpctl-rc-output: rc nonzero when wpctl exits rc1 despite output"
    assert_contains "Verification failed: PipeWire Speaker sink not ready" "$LAST_OUT" "wpctl-rc-output: not-ready wording"
    assert_contains "rc=1" "$LAST_OUT" "wpctl-rc-output: last rc reported"
    assert_not_contains "PipeWire Speaker sink verified!" "$LAST_OUT" "wpctl-rc-output: no verified line"
    assert_not_contains "completed successfully" "$LAST_OUT" "wpctl-rc-output: no final success banner"
}

# (xxi) wpctl missing in the session context -> distinct
# not-available error, no status run counted, rc!=0.
test_wpctl_missing_restarted() {
    reset_knobs
    new_case wpctl-missing-restarted
    rm -f "$CASE_DIR/stubbin/wpctl" "$CASE_DIR/securebin/wpctl"
    export CASE_SESSION=1
    export CROS_ENABLEMENT_WPCTL_VERIFY_ATTEMPTS=5 CROS_ENABLEMENT_WPCTL_VERIFY_INTERVAL=0
    invoke_audio "$CASE_DIR"
    assert_rc_nonzero "$LAST_RC" "wpctl-missing-restarted: rc nonzero when wpctl missing"
    assert_contains "wpctl is not available" "$LAST_OUT" "wpctl-missing-restarted: not-available wording"
    assert_eq "0" "$(count_matches "wpctl status" "$CASE_DIR/wpctl.log")" "wpctl-missing-restarted: no status run counted"
    assert_not_contains "PipeWire Speaker sink verified!" "$LAST_OUT" "wpctl-missing-restarted: no verified line"
}

# (xxii) aplay missing after a restarted session -> distinct
# not-available error (not the card-absent wording), rc!=0.
test_aplay_missing_restarted() {
    reset_knobs
    new_case aplay-missing-restarted
    rm -f "$CASE_DIR/stubbin/aplay" "$CASE_DIR/securebin/aplay"
    export CASE_SESSION=1
    invoke_audio "$CASE_DIR"
    assert_rc_nonzero "$LAST_RC" "aplay-missing-restarted: rc nonzero when aplay missing"
    assert_contains "aplay is not available" "$LAST_OUT" "aplay-missing-restarted: not-available wording"
    assert_not_contains "ALSA card 'sofrt5682' not found" "$LAST_OUT" "aplay-missing-restarted: not misreported as absent card"
}

# (xxiii) aplay missing while deferred -> warn-only with the
# not-separately-fatal parenthetical, deferred rc0.
test_aplay_missing_deferred() {
    reset_knobs
    new_case aplay-missing-deferred
    rm -f "$CASE_DIR/stubbin/aplay" "$CASE_DIR/securebin/aplay"
    export CASE_SESSION=0 STUB_MANAGER_RC=1
    invoke_audio "$CASE_DIR"
    assert_eq "0" "$LAST_RC" "aplay-missing-deferred: rc 0 (deferred)"
    assert_contains "aplay is not available" "$LAST_OUT" "aplay-missing-deferred: not-available wording"
    assert_contains "(not separately fatal: no restarted session to verify against)" "$LAST_OUT" "aplay-missing-deferred: warn-only parenthetical"
    assert_contains "(deferred activation)" "$LAST_OUT" "aplay-missing-deferred: deferred banner"
    assert_not_contains "Audio UCM configuration FAILED" "$LAST_OUT" "aplay-missing-deferred: no FAIL banner"
}

# (xxiv) aplay runs but exits rc1 -> distinct failed wording, rc!=0.
test_aplay_command_fails() {
    reset_knobs
    new_case aplay-command-fails
    export CASE_SESSION=1 STUB_APLAY_RC=1 STUB_APLAY_SOFR=1
    invoke_audio "$CASE_DIR"
    assert_rc_nonzero "$LAST_RC" "aplay-command-fails: rc nonzero when aplay fails"
    assert_contains "'aplay -l' failed (rc=1" "$LAST_OUT" "aplay-command-fails: failed wording with rc"
}

# (xxv) Bare default `Speaker` sink (older wpctl) -> verified, rc0.
test_bare_speaker() {
    reset_knobs
    new_case bare-speaker
    export CASE_SESSION=1 STUB_WPCTL_FIXTURE=bare
    invoke_audio "$CASE_DIR"
    assert_eq "0" "$LAST_RC" "bare-speaker: rc 0 for bare Speaker sink"
    assert_contains "PipeWire Speaker sink verified!" "$LAST_OUT" "bare-speaker: verified line"
    assert_contains "wpctl inspect 50" "$(cat "$CASE_DIR/wpctl.log")" "bare-speaker: inspect ran for bare sink id 50"
}

# (xxvi) Deferred never polls: a single caller-context status run
# even with a large attempts knob, deferred rc0.
test_deferred_does_not_poll() {
    reset_knobs
    new_case deferred-no-poll
    export CASE_SESSION=0 STUB_MANAGER_RC=1 STUB_WPCTL_SPEAKER=0
    export CROS_ENABLEMENT_WPCTL_VERIFY_ATTEMPTS=5 CROS_ENABLEMENT_WPCTL_VERIFY_INTERVAL=0
    invoke_audio "$CASE_DIR"
    assert_eq "0" "$LAST_RC" "deferred-no-poll: rc 0 (deferred)"
    assert_eq "1" "$(count_matches "wpctl status" "$CASE_DIR/wpctl.log")" "deferred-no-poll: exactly one status run"
    assert_contains "(deferred activation)" "$LAST_OUT" "deferred-no-poll: deferred banner"
    assert_not_contains "PipeWire Speaker sink verified!" "$LAST_OUT" "deferred-no-poll: no verified line"
}

# (xxvii) Invalid poll knobs warn and fall back to defaults; a good
# fixture still verifies on the first try.
test_invalid_poll_env() {
    reset_knobs
    new_case invalid-poll-env
    export CASE_SESSION=1
    export CROS_ENABLEMENT_WPCTL_VERIFY_ATTEMPTS=abc CROS_ENABLEMENT_WPCTL_VERIFY_INTERVAL=xyz
    invoke_audio "$CASE_DIR"
    assert_eq "0" "$LAST_RC" "invalid-poll-env: rc 0 with defaults after invalid knobs"
    assert_contains "Invalid CROS_ENABLEMENT_WPCTL_VERIFY_ATTEMPTS" "$LAST_OUT" "invalid-poll-env: attempts warn"
    assert_contains "Invalid CROS_ENABLEMENT_WPCTL_VERIFY_INTERVAL" "$LAST_OUT" "invalid-poll-env: interval warn"
    assert_eq "1" "$(count_matches "wpctl status" "$CASE_DIR/wpctl.log")" "invalid-poll-env: verified on first try"
}

# (xxviii) Caller probe reports the no-systemd message -> classified
# absent (deferred), rc0, no restart attempted.
test_fallback_no_systemd_deferred() {
    reset_knobs
    new_case fallback-no-systemd
    export CASE_SESSION=0 STUB_MANAGER_RC=1
    export STUB_MANAGER_ERR="System has not been booted with systemd as init system (PID 1). Not booting."
    invoke_audio "$CASE_DIR"
    assert_eq "0" "$LAST_RC" "fallback-no-systemd: rc 0 (deferred)"
    assert_contains "(deferred activation)" "$LAST_OUT" "fallback-no-systemd: deferred banner"
    assert_no_restart_attempted "$CASE_DIR" "fallback-no-systemd"
}

# (xxix) Overflow-length poll attempts knob -> length-capped
# validation rejects it before any arithmetic (no "integer
# expected" noise, no wrapped bound); defaults apply and the good
# fixture verifies on the first try.
test_poll_env_overflow() {
    reset_knobs
    new_case poll-env-overflow
    export CASE_SESSION=1
    export CROS_ENABLEMENT_WPCTL_VERIFY_ATTEMPTS=99999999999999999999999 CROS_ENABLEMENT_WPCTL_VERIFY_INTERVAL=0
    invoke_audio "$CASE_DIR"
    assert_eq "0" "$LAST_RC" "poll-env-overflow: rc 0 (first-try success with defaulted attempts)"
    assert_contains "Invalid CROS_ENABLEMENT_WPCTL_VERIFY_ATTEMPTS" "$LAST_OUT" "poll-env-overflow: invalid attempts warn"
    assert_not_contains "integer expected" "$LAST_OUT" "poll-env-overflow: no arithmetic overflow noise"
}

# (xxx) Fractional interval must not bypass total-budget cap (R77-14).
test_poll_env_fractional_budget_capped() {
    reset_knobs
    new_case poll-env-fractional-cap
    export CASE_SESSION=1
    export CROS_ENABLEMENT_WPCTL_VERIFY_ATTEMPTS=200 CROS_ENABLEMENT_WPCTL_VERIFY_INTERVAL=0.9
    invoke_audio "$CASE_DIR"
    assert_eq "0" "$LAST_RC" "poll-env-fractional-cap: rc 0 (capped budget still verifies)"
    assert_contains "exceeds 120s; capping to 10 attempts x 1s" "$LAST_OUT" "poll-env-fractional-cap: budget cap warning"
    assert_contains "PipeWire Speaker sink verified!" "$LAST_OUT" "poll-env-fractional-cap: still verified after cap"
}

# (xxxi) Inspect output mentions rt5682 in an unrelated property but
# alsa.card_name is not sof-rt5682 -> must NOT verify (R77-12).
test_inspect_unrelated_rt5682_property_not_verified() {
    reset_knobs
    new_case inspect-unrelated-rt5682
    export CASE_SESSION=1 STUB_WPCTL_FIXTURE=good
    export STUB_WPCTL_INSPECT_OUTPUT='id 118, type PipeWire:Interface:Node
    alsa.card_name = "USB-Audio"
    node.nick = "rt5682-mic"
    media.class = "Audio/Sink"'
    export CROS_ENABLEMENT_WPCTL_VERIFY_ATTEMPTS=2 CROS_ENABLEMENT_WPCTL_VERIFY_INTERVAL=0
    invoke_audio "$CASE_DIR"
    assert_rc_nonzero "$LAST_RC" "inspect-unrelated-rt5682: rc nonzero (card_name not sof-rt5682)"
    assert_not_contains "PipeWire Speaker sink verified" "$LAST_OUT" "inspect-unrelated-rt5682: no verified line"
}

test_poll_wait_failure() {
    local rc reason
    for rc in 7 124; do
        reset_knobs
        new_case "wait-failed-$rc"
        export CASE_SESSION=1 STUB_WPCTL_FIXTURE=not-default
        printf '#!/bin/sh\nexit %s\n' "$rc" > "$CASE_DIR/stubbin/sleep"
        chmod +x "$CASE_DIR/stubbin/sleep"
        invoke_audio "$CASE_DIR"
        reason=failed
        if [ "$rc" = 124 ]; then reason="timed out"; fi
        assert_rc_nonzero "$LAST_RC" "failed wait stops verification"
        assert_contains "polling wait $reason after attempt 1 (rc=$rc)" "$LAST_OUT" "wait diagnostic preserves rc"
        assert_not_contains "PipeWire probe timed out" "$LAST_OUT" "wait failure is separate from probe timeout"
    done
}

test_deadline_and_candidates() {
    reset_knobs
    new_case mixed
    export CASE_SESSION=1 STUB_WPCTL_FIXTURE=mixed
    export CROS_ENABLEMENT_WPCTL_VERIFY_ATTEMPTS=14 CROS_ENABLEMENT_WPCTL_VERIFY_INTERVAL=010
    invoke_audio "$CASE_DIR"
    assert_contains "budgeted 140s" "$LAST_OUT" "decimal interval"
    assert_contains "routing unchanged" "$LAST_OUT" "second Speaker confirmed"

    reset_knobs
    new_case unrelated-mixed
    export CASE_SESSION=1 STUB_WPCTL_FIXTURE=mixed STUB_WPCTL_ASSOC=0
    invoke_audio "$CASE_DIR"
    assert_contains "matched: * 51. cAVS Speaker" "$LAST_OUT" "unassociated default line retained"

    reset_knobs
    new_case deferred-timeout
    export CASE_SESSION=0 STUB_MANAGER_RC=1 STUB_APLAY_RC=124 STUB_WPCTL_RC=124
    invoke_audio "$CASE_DIR"
    assert_rc_nonzero "$LAST_RC" "deferred timeouts fail"
    assert_contains "Verification failed: aplay timed out" "$LAST_OUT" "fatal aplay timeout"
    assert_contains "Verification failed: PipeWire probe timed out" "$LAST_OUT" "fatal wpctl timeout"

    reset_knobs
    new_case status-mixed
    export STUB_WPCTL_FIXTURE=mixed
    STUB_CHECK=1 invoke_audio "$CASE_DIR"
    assert_contains "routing unchanged" "$LAST_OUT" "status finds second Speaker"

    reset_knobs
    new_case stale-status
    export CASE_SESSION=1 STUB_WPCTL_FIXTURE_SEQUENCE='not-default,failed'
    invoke_audio "$CASE_DIR"
    assert_rc_nonzero "$LAST_RC" "failed status invalidates prior match"
    assert_not_contains "routing unchanged" "$LAST_OUT" "no stale success"

    reset_knobs
    new_case stalled
    export CASE_SESSION=1 STUB_WPCTL_FIXTURE=stalled
    local start=$SECONDS
    invoke_audio "$CASE_DIR"
    assert_rc_nonzero "$LAST_RC" "stalled command fails"
    assert_contains "timed out on attempt 1" "$LAST_OUT" "timeout diagnostic"
    assert_eq 1 "$((SECONDS - start < 35))" "bounded stall"
    local lock="$CASE_DIR/manifest/.install-manifest.lock"
    [ -f "$lock" ] && flock -n "$lock" true || fail "stalled probe did not release manifest lock"
}

# (xxxii) Nondefault identity verified on poll 1 but sink disappears by poll 2
# -> must NOT succeed as verified-nondefault (R77-13 fresh evidence).
test_nondefault_disappears_during_poll() {
    reset_knobs
    new_case nondefault-disappears
    export CASE_SESSION=1 STUB_WPCTL_FIXTURE_SEQUENCE='not-default,empty'
    export CROS_ENABLEMENT_WPCTL_VERIFY_ATTEMPTS=2 CROS_ENABLEMENT_WPCTL_VERIFY_INTERVAL=0
    invoke_audio "$CASE_DIR"
    assert_rc_nonzero "$LAST_RC" "nondefault-disappears: rc nonzero when nondefault sink disappears"
    assert_not_contains "routing unchanged" "$LAST_OUT" "nondefault-disappears: no nondefault success banner"
    assert_not_contains "completed successfully" "$LAST_OUT" "nondefault-disappears: no success banner"
}

# (xxxiii) Nondefault identity-verified sink remains present across polls ->
# qualified success, banner must not claim routing verified (R77-13).
test_nondefault_stable_across_polls() {
    reset_knobs
    new_case nondefault-stable
    export CASE_SESSION=1 STUB_WPCTL_FIXTURE_SEQUENCE='empty,not-default,not-default'
    export CROS_ENABLEMENT_WPCTL_VERIFY_ATTEMPTS=3 CROS_ENABLEMENT_WPCTL_VERIFY_INTERVAL=0
    invoke_audio "$CASE_DIR"
    assert_eq "0" "$LAST_RC" "nondefault-stable: rc 0 when nondefault target stays verified"
    assert_contains "NOT the current default sink" "$LAST_OUT" "nondefault-stable: qualified warning"
    assert_contains "routing unchanged" "$LAST_OUT" "nondefault-stable: banner says routing unchanged"
    assert_not_contains "routing verified" "$LAST_OUT" "nondefault-stable: no generic routing-verified banner"
}

# (xxxiv) Failed inspect whose output mentions rt5682 must NOT verify (R77-12).
test_inspect_failure_output_mentions_rt5682() {
    reset_knobs
    new_case inspect-fail-mentions-rt5682
    export CASE_SESSION=1 STUB_WPCTL_FIXTURE=good
    export STUB_WPCTL_INSPECT_RC=1
    export STUB_WPCTL_INSPECT_OUTPUT='alsa.card_name = "sof-rt5682"'
    export STUB_WPCTL_INSPECT_ERR="inspect failed"
    export CROS_ENABLEMENT_WPCTL_VERIFY_ATTEMPTS=2 CROS_ENABLEMENT_WPCTL_VERIFY_INTERVAL=0
    invoke_audio "$CASE_DIR"
    assert_rc_nonzero "$LAST_RC" "inspect-fail-mentions-rt5682: rc nonzero (inspect failed)"
    assert_not_contains "PipeWire Speaker sink verified" "$LAST_OUT" "inspect-fail-mentions-rt5682: no verified line"
}

test_endpoint_and_probe_errors() {
    reset_knobs
    new_case localized
    export CASE_SESSION=1 STUB_WPCTL_FIXTURE=mixed
    sed -i 's/52\. Speaker/52. Lautsprecher/' "$CASE_DIR/stubbin/wpctl" "$CASE_DIR/securebin/wpctl"
    invoke_audio "$CASE_DIR"
    assert_contains "routing unchanged" "$LAST_OUT" "renamed target after unrelated Speaker"

    reset_knobs
    new_case headphones
    export CASE_SESSION=1
    export STUB_WPCTL_INSPECT_OUTPUT='alsa.card_name = "sof-rt5682"
device.profile.name = "HiFi: Headphones: sink"'
    invoke_audio "$CASE_DIR"
    assert_rc_nonzero "$LAST_RC" "same-card headphones mislabeled Speaker"

    reset_knobs
    new_case unrelated-caller
    CASE_SESSION=0 STUB_TARGET_UID=$((EUID + 1)) invoke_audio "$CASE_DIR"
    assert_eq "0" "$LAST_RC" "different caller defers activation"
    assert_contains "deferred activation" "$LAST_OUT" "different caller banner"
    assert_eq "" "$(cat "$CASE_DIR/systemctl.log" "$CASE_DIR/wpctl.log")" "no unrelated session contacted"

    reset_knobs
    new_case stalled-default
    sed -i '/case "\$_fixture:\$2" in/a\        mixed:51) exit 124 ;;' "$CASE_DIR/stubbin/wpctl" "$CASE_DIR/securebin/wpctl"
    CASE_SESSION=1 STUB_WPCTL_FIXTURE=mixed invoke_audio "$CASE_DIR"
    assert_eq "0" "$LAST_RC" "inspect remaining sinks after timeout"
    assert_contains "routing unchanged" "$LAST_OUT" "confirmed nondefault after timeout"

    reset_knobs
    new_case lookup
    CASE_SESSION=1 STUB_ID_RC=124 invoke_audio "$CASE_DIR"
    assert_rc_nonzero "$LAST_RC" "UID lookup timeout"
    assert_contains "Could not resolve UID" "$LAST_OUT" "failed lookup discards printed UID"
    assert_eq "" "$(cat "$CASE_DIR/systemctl.log")" "no manager contacted"

    reset_knobs
    new_case failed-check
    STUB_CHECK=1 STUB_APLAY_RC=2 invoke_audio "$CASE_DIR"
    assert_contains "aplay failed (rc=2)" "$LAST_OUT" "failed check reports rc"
    assert_not_contains "card 0:" "$LAST_OUT" "failed check ignores card output"

    reset_knobs
    new_case missing-timeout
    mv "$FARM/timeout" "$FARM/saved-timeout"
    STUB_CHECK=1 invoke_audio "$CASE_DIR"
    mv "$FARM/saved-timeout" "$FARM/timeout"
    assert_contains "GNU timeout unavailable" "$LAST_OUT" "missing check dependency"
    assert_eq "" "$(cat "$CASE_DIR/aplay.log" "$CASE_DIR/wpctl.log")" "no unbounded probes"
}
test_endpoint_and_probe_errors
test_restart_failure
test_primary_stale_dir
test_primary_probe_indeterminate
test_primary_probe_socket_permission_denied
test_primary_probe_socket_no_such_file_deferred
test_no_session_deferred
test_restart_success
test_verify_wpctl_failure
test_verify_aplay_failure
test_alsactl_failure
test_alsactl_missing
test_dry_run
test_fallback_restart_success
test_fallback_restart_failure
test_fallback_unit_missing
test_fallback_probe_systemctl_missing
test_fallback_probe_socket_permission_denied
test_fallback_probe_socket_no_such_file_deferred
test_deferred_verify_failure
test_deferred_alsactl_failure
test_fallback_verify_failure
test_probe_auth_failure
test_probe_sh_missing
test_deferred_probe_failure
test_alsactl_caller_only
test_delayed_sink
test_transient_connect_failure
test_persistent_absence_timeout
test_speaker_outside_sinks
test_not_default
test_unassociated_default
test_inspect_unassociated_overrides
test_inspect_failure_line_fallback
test_wpctl_rc_with_output
test_wpctl_missing_restarted
test_aplay_missing_restarted
test_aplay_missing_deferred
test_aplay_command_fails
test_bare_speaker
test_deferred_does_not_poll
test_invalid_poll_env
test_fallback_no_systemd_deferred
test_poll_env_overflow
test_poll_env_fractional_budget_capped
test_inspect_unrelated_rt5682_property_not_verified
test_poll_wait_failure
test_deadline_and_candidates
test_nondefault_disappears_during_poll
test_nondefault_stable_across_polls
test_inspect_failure_output_mentions_rt5682

echo "audio-install-test: PASS=$PASS FAIL=$FAIL"
if [ "$FAIL" -ne 0 ]; then
    exit 1
fi
