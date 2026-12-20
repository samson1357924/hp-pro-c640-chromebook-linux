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
# Encryption seed created by the crfpmoc driver at first device open
# (R73-02): ownership is recorded at install time, before first use.
_FP_SEED_PATH="/var/lib/fprint/crfpmoc.key"

# Validate PKG_VERSION format (e.g. 1.94.10 or 1.94.10-3) to prevent path traversal
if ! [[ "$PKG_VERSION" =~ ^[0-9]+\.[0-9]+\.[0-9]+(-[0-9]+)?$ ]]; then
    echo "Invalid PKG_VERSION: $PKG_VERSION (expected X.Y.Z or X.Y.Z-N)" >&2
    exit 1
fi
# Derive base version without release suffix for candidate construction (avoid duplicate suffixes)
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
    echo "  --install, -i           Install crfpmoc driver (Hybrid: prebuilt package with source fallback only when a prebuilt package is safely unavailable)"
    echo "  --source, --build       Force building from source (Plan A: pinned commit + driver overlay)"
    echo "  --prebuilt, --pkg       Force installing prebuilt package only (Plan C)"
    echo "  --release-tag <TAG>     GitHub Release tag to fetch prebuilt packages from (default: latest)"
    echo "  --release-repo <REPO>   GitHub repository for releases (default: samson1357924/hp-pro-c640-chromebook-linux)"
    echo "  --check, -c             Check fingerprint hardware, node, and driver status"
    echo "  --uninstall, -u         Uninstall custom libfprint driver & restore system package"
    echo "  --clean-local-libfprint Back up and remove conflicting /usr/local libfprint artifacts before a source install (explicit opt-in, #56)"
    echo "  --dry-run, -n           Preview steps without modifying the system"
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

# Package-manager state probe for libfprint-crfpmoc (uninstall side):
#   0 = present, 1 = strictly absent, 2 = query error / unknown family.
# R73-06: this is a thin delegate to query_prebuilt_package_state (the
# single strict allowlist parser shared with the install side), so the
# uninstaller can never diverge from the installer's absence contract:
# exact-stream equality for rpm/pacman absence lines, exact dpkg-query
# "no packages found" stderr, structured Status triples, rc0 with any
# stderr = unknown, and never a bare-rc or substring inference. Bash
# resolves the delegate at call time (the whole file is sourced before
# any uninstall entry runs), so its later definition is fine.
# On a decidable present result, _FP_PKG_EVRA/_FP_PKG_ARCH expose the
# queried identity (for the Stage-4b externally-replaced check); they
# are cleared on every call otherwise.
_FP_PKG_EVRA=""
_FP_PKG_ARCH=""
# Set by configure_service_and_pam only when the fprintd restart AND the
# fprintd-list probe both succeed; consumed as the $2 argument of
# _fp_complete_seed_ownership to gate seed-ownership promotion.
_FP_ACTIVATION_VERIFIED=0
_fp_pkg_query_state() {
    local pkg_type="" qrc=0
    _FP_PKG_EVRA=""
    _FP_PKG_ARCH=""
    case "$DISTRO_FAMILY" in
        debian) pkg_type="deb" ;;
        fedora | suse) pkg_type="rpm" ;;
        arch) pkg_type="arch" ;;
        *) return 2 ;;
    esac
    query_prebuilt_package_state "$pkg_type" || qrc=$?
    [ "$qrc" -eq 2 ] && return 2
    case "$PREBUILT_QUERY_CLASS" in
        present-healthy | present-dirty)
            _FP_PKG_EVRA="$PREBUILT_QUERY_EVRA"
            _FP_PKG_ARCH="$PREBUILT_QUERY_ARCH"
            return 0
            ;;
        absent-clean | config-files-only) return 1 ;;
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

_fp_manual_remove_cmd() {
    # Exact manual removal command for the current family (printed when
    # automated removal refuses, e.g. the non-TTY gate below). Keep in
    # sync with the executing commands in _fp_guarded_remove_package.
    case "$DISTRO_FAMILY" in
        debian) echo "sudo apt-get remove libfprint-crfpmoc" ;;
        fedora) echo "sudo dnf remove libfprint-crfpmoc" ;;
        suse) echo "sudo zypper remove libfprint-crfpmoc" ;;
        arch) echo "sudo pacman -R libfprint-crfpmoc" ;;
        *) echo "sudo $(_fp_pkg_manager_name) remove libfprint-crfpmoc" ;;
    esac
}

_fp_remove_tty_ok() {
    # Function seam for tests (harnesses override this after sourcing,
    # following the get_real_user idiom); deliberately NO env backdoor.
    [ -t 0 ]
}

# --- R73-05 transaction-plan gate -------------------------------------------
# apt/dnf/zypper removals can cascade to untracked reverse dependencies
# (e.g. stock libfprint consumers such as fprintd conflict with the
# custom package). _fp_guarded_remove_package therefore simulates the
# removal first and proceeds ONLY when the simulated plan removes
# exactly libfprint-crfpmoc and nothing else — no other removal names,
# no non-removal action sections (dnf Installing*/Upgrading* sections
# or counts, zypper will-be-installed/upgraded/... sections), and no
# unknown/unparseable plan; any violation rejects with NOTHING
# removed, naming the extra packages where the plan named them.
#
# TRANSACTION BINDING (R73-05): the simulate above is an ADVISORY
# pre-check only. No supported manager has a CLI to execute a saved
# plan (`apt-get -s` is informational; `dnf --assumeno` resolves and
# aborts; `zypper --dry-run` only reports), and the dependency
# database can change between the simulate and the real invocation —
# so a clean simulate is NOT proof of the actual transaction. The
# binding is instead the EXECUTING invocation's own approval: the
# real removal is forced interactive PER MANAGER, because merely
# omitting the auto-confirm flag does not guarantee a prompt — a
# manager config file can set it (apt APT::Get::Assume-Yes=true,
# dnf [main] assumeyes=True). Guarantee basis per manager:
#   apt:    `-o APT::Get::Assume-Yes=false
#           -o APT::Get::Assume-No=false` on the command line
#           override every apt config file, so apt must prompt.
#   dnf:    `--setopt=assumeyes=False
#           --setopt=defaultyes=False
#           --setopt=assumeno=False` override any [main]
#           assumeyes/defaultyes/assumeno, so dnf must prompt.
#           Evidence level (honest): dnf documentation plus the
#           Fedora CI probe in distro-matrix.yml, which fails
#           loudly if the override does not hold on Fedora's dnf5;
#           if that probe ever fails, dnf removal falls back to
#           manual-only (see the probe comment there).
#   zypper: no auto-confirm config mechanism exists (upstream
#           zypper.conf has no transaction auto-confirm key; the
#           CLI-only --non-interactive is absent here), so flag
#           omission plus the TTY gate below guarantees the prompt.
# Stdin is inherited untouched (never piped, never /dev/null), so
# the prompt that executes presents the plan that actually
# executes and requires an affirmative answer (apt default [Y/n];
# dnf/zypper default n — stated in the log). A plan that gained
# collateral by execution time is seen and must be declined by the
# user at that prompt; nothing is auto-confirmed.
# TTY gate: without a terminal on stdin the executing prompt could
# not be answered interactively, so automated removal refuses
# (rc 1, _FP_REMOVE_PLAN_REJECTED=1, exact manual command printed)
# and never reads non-TTY stdin (it cannot hang on a prompt).
# SIMULATE STDERR POLICY: the simulate's stderr is captured
# separately and judged line-by-line against a tight per-manager
# benign allowlist of anchored full-line patterns. fedora admits
# exactly "Operation aborted by the user." (dnf5 generation
# anchor), "Operation aborted." (dnf4 generation anchor), and
# "After this operation, ..." (the size line real dnf5 prints on
# stderr); debian admits exactly the apt stable-CLI warning
# ("WARNING: apt does not have a stable CLI interface...."); suse
# admits nothing (its dry-run stderr is empty in CI evidence).
# Parser input is stdout plus the allowlisted stderr lines
# appended in order, so the dnf generation anchor that real dnf5
# emits on stderr counts and the parsers see the
# terminal-equivalent plan. ANY other stderr line (incl. a sudo
# prompt) rejects exactly as the former empty-stderr gate did
# (rc 1, _FP_REMOVE_PLAN_REJECTED=1, nothing removed).
# Pacman is EXEMPT from both the simulate and the TTY gate: a single
# `pacman -R --noconfirm` resolves and executes one libalpm
# transaction in the same invocation and refuses to break
# dependencies rather than cascading, so plan and execution are
# already bound; it still runs only behind the Stage-2 identity
# guard in the caller and never with -s/-n/-u.
# Contract:
#   rc 0  plan clean, real remove executed rc 0 (_FP_REMOVE_RC=0)
#   rc 1  plan rejected/unknown OR non-TTY gate, nothing removed
#         (_FP_REMOVE_PLAN_REJECTED=1, _FP_REMOVE_PLAN_EXTRA=extra names)
#   rc 2  plan clean, real remove executed rc != 0 (_FP_REMOVE_RC set;
#         includes declined-at-prompt: the manager's own rc governs)
#   rc 3  unknown distro family (no removal command known)
# Stage-5 interface: an rc1 rejection retains the caller's state (for
# the owned caller, the packages[] record) — the uninstaller's PAM
# finalize must stay deferred while that record is retained. The
# cleanup caller maps rc1 to its rc 3 (manual recovery) path.
_FP_REMOVE_PLAN_REJECTED=0
_FP_REMOVE_PLAN_EXTRA=""
_FP_REMOVE_RC=0
_FP_REMOVE_TTY_REFUSED=0

# Validate one apt package token ("name" or "name:arch"): at most
# one colon, a non-empty name in the pre-existing header charset,
# and — when the colon is present — a non-empty arch suffix of
# [A-Za-z0-9_-] only. Multiple colons (or an invalid arch) reject.
_fp_plan_apt_token_valid() {
    local tok="$1" name_part="" arch_part=""
    case "$tok" in
        *:*)
            name_part="${tok%%:*}"
            arch_part="${tok#*:}"
            case "$arch_part" in
                *:* | "" | *[!A-Za-z0-9_-]*) return 1 ;;
            esac
            ;;
        *) name_part="$tok" ;;
    esac
    [ -n "$name_part" ] || return 1
    case "$name_part" in
        *[!A-Za-z0-9._+-]*) return 1 ;;
    esac
    return 0
}

_fp_plan_parse_apt() {
    # $1 = `apt-get -s remove` parser input (stdout plus any
    # allowlisted stderr lines appended — see the simulate stderr
    # policy in the contract above). Strict allowlist, fail-safe by
    # design (a false reject only routes to the manual flow): blank
    # lines, the inert apt stable-CLI WARNING line,
    # Reading.../Building... progress lines, the REMOVED
    # header, indented header names, the summary, the autoremove
    # advisory block (below), and Remv/Purg/Inst/Conf lines —
    # anything else rejects. Accept iff exactly one REMOVED header
    # and exactly one anchored summary
    # "0 upgraded, 0 newly installed, 1 to remove and N not upgraded."
    # (any N >= 0 — packages held back from upgrade are unrelated to
    # this removal), the header name set and the Remv name set are
    # each exactly {libfprint-crfpmoc} (a header-only extra rejects
    # by name; a summary-shaped line with any other counts rejects),
    # no other Remv/Purg line, no Inst/Conf line at all, and any
    # autoremove advisory block is well paired (see below). The
    # advisory names are inert annotations — apt only prints them to
    # suggest `apt autoremove`, which this code NEVER executes — so
    # they are token-validated and DISCARDED, never collected into
    # the header/Remv sets; an invalid advisory token still rejects.
    local plan_out="$1" line="" rest="" tok="" name="" extra="" not_upgraded=""
    local -a header_names=() remv_names=() toks=()
    local target_count=0 summary_count=0 header_count=0 in_header=0 reject=0
    local advisory_header_count=0 advisory_use_count=0 in_advisory=0
    local i=0
    while IFS= read -r line; do
        case "$line" in
            "")
                in_header=0
                in_advisory=0
                ;;
            "WARNING: apt does not have a stable CLI interface."*)
                # Inert allowlisted stderr line (production appends
                # it to the parser input); never a plan element.
                in_header=0
                in_advisory=0
                ;;
            Reading\ * | Building\ *)
                in_header=0
                in_advisory=0
                ;;
            "The following packages will be REMOVED:" | "The following package will be REMOVED:")
                header_count=$((header_count + 1))
                in_header=1
                in_advisory=0
                ;;
            "The following packages were automatically installed and are no longer required:" | \
                "The following package was automatically installed and is no longer required:")
                advisory_header_count=$((advisory_header_count + 1))
                in_advisory=1
                in_header=0
                ;;
            "Use 'apt autoremove' to remove them." | "Use 'apt autoremove' to remove it." | \
                "Use 'apt-get autoremove' to remove them." | "Use 'apt-get autoremove' to remove it.")
                advisory_use_count=$((advisory_use_count + 1))
                in_advisory=0
                in_header=0
                ;;
            "0 upgraded, 0 newly installed, 1 to remove and "*" not upgraded.")
                not_upgraded="${line#* and }"
                not_upgraded="${not_upgraded% not upgraded.}"
                case "$not_upgraded" in
                    "" | *[!0-9]*) reject=1 ;;
                    *) summary_count=$((summary_count + 1)) ;;
                esac
                in_header=0
                in_advisory=0
                ;;
            *" upgraded, "*" newly installed, "*" to remove and "*" not upgraded.")
                reject=1
                in_header=0
                in_advisory=0
                ;;
            Remv\ *)
                rest="${line#* }"
                tok="${rest%% *}"
                if ! _fp_plan_apt_token_valid "$tok"; then
                    reject=1
                fi
                name="${tok%%:*}"
                remv_names+=("$name")
                if [ "$name" = "libfprint-crfpmoc" ]; then
                    target_count=$((target_count + 1))
                else
                    case " $extra " in
                        *" $tok "*) ;;
                        *) extra="${extra}${tok} " ;;
                    esac
                fi
                in_header=0
                in_advisory=0
                ;;
            Purg\ * | Inst\ * | Conf\ *)
                rest="${line#* }"
                tok="${rest%% *}"
                case " $extra " in
                    *" $tok "*) ;;
                    *) extra="${extra}${tok} " ;;
                esac
                in_header=0
                in_advisory=0
                ;;
            [[:space:]]*)
                if [ "$in_advisory" -eq 1 ]; then
                    # Autoremove advisory names: validate every token
                    # but DISCARD them — they never join the header or
                    # Remv sets (apt would only remove them via a
                    # separate `apt autoremove` run, which is never
                    # executed here). An invalid token rejects.
                    read -r -a toks <<< "$line" || true
                    i=0
                    while [ "$i" -lt "${#toks[@]}" ]; do
                        if ! _fp_plan_apt_token_valid "${toks[$i]}"; then
                            reject=1
                        fi
                        i=$((i + 1))
                    done
                elif [ "$in_header" -eq 1 ]; then
                    read -r -a toks <<< "$line" || true
                    i=0
                    while [ "$i" -lt "${#toks[@]}" ]; do
                        tok="${toks[$i]}"
                        if ! _fp_plan_apt_token_valid "$tok"; then
                            reject=1
                        else
                            name="${tok%%:*}"
                            header_names+=("$name")
                            if [ "$name" != "libfprint-crfpmoc" ]; then
                                case " $extra " in
                                    *" $tok "*) ;;
                                    *) extra="${extra}${tok} " ;;
                                esac
                            fi
                        fi
                        i=$((i + 1))
                    done
                else
                    reject=1
                fi
                ;;
            *)
                reject=1
                in_header=0
                in_advisory=0
                ;;
        esac
    done <<< "$plan_out"
    _FP_REMOVE_PLAN_EXTRA="${extra% }"
    # Advisory pairing: every advisory header must be matched by its
    # "Use 'apt autoremove'..." line, and at most one advisory block
    # may appear (0 headers == 0 use-lines is the no-advisory case).
    [ "$reject" -eq 0 ] && [ "$header_count" -eq 1 ] \
        && [ "$summary_count" -eq 1 ] && [ "$target_count" -eq 1 ] \
        && [ "${#remv_names[@]}" -eq 1 ] && [ "${#header_names[@]}" -eq 1 ] \
        && [ "${header_names[0]:-}" = "libfprint-crfpmoc" ] \
        && [ "${remv_names[0]:-}" = "libfprint-crfpmoc" ] && [ -z "$extra" ] \
        && [ "$advisory_use_count" -eq "$advisory_header_count" ] \
        && [ "$advisory_header_count" -le 1 ]
}

_fp_plan_parse_dnf() {
    # $1 = `dnf remove --assumeno` parser input (stdout plus any
    # allowlisted stderr lines appended — see the simulate stderr
    # policy in the contract above); $2 = aborted-line kind
    # (dnf5: "Operation aborted by the user."; dnf4: "Operation
    # aborted."). Collect first-token names under the Removing:/
    # Removing dependent packages:/Removing unused dependencies:
    # sections; tokens under ANY non-removal action section
    # (Installing*, Reinstalling:, Upgrading:, Downgrading:,
    # Replacing:) reject by name, as do non-zero Install*/Upgrade*
    # summary counts. Summary contract differs by generation:
    #   dnf5: "Removing: N packages" is REQUIRED, numeric, == the
    #         collected count (absent/non-numeric/mismatch rejects).
    #   dnf4: the dnf5 summary is not required (wording differs);
    #         a present "Remove N Package" count must match the
    #         collected names, and no contradictory count may appear.
    # More than one Removing:/Remove summary line, or any unlisted
    # `...:` section header before the summary, rejects (fail-safe).
    # Blank lines never terminate a section (an indented name after
    # a blank line still counts toward the current section), and a
    # header-shaped non-empty line after the summary (a new unknown
    # section) likewise rejects.
    local plan_out="$1" aborted_kind="${2:-}"
    local line="" tok="" trimmed="" rest="" word1="" word2=""
    local -a names=() bad_names=()
    local in_section=0 summary_seen=0 collected=0 extra="" i=0
    local summary_remove="" summary_bad=0 summary_ok=1
    local summary_remove_count=0 unknown_section=0
    while IFS= read -r line; do
        case "$line" in
            "Transaction Summary" | "Transaction Summary:")
                summary_seen=1
                in_section=0
                continue
                ;;
        esac
        trimmed="${line#"${line%%[![:space:]]*}"}"
        if [ "$summary_seen" -eq 1 ]; then
            # Post-summary unknown section: a header-shaped line
            # (non-space first char, no other colon, colon then only
            # blanks) rejects. Summary lines such as the indented
            # " Removing: N packages" never match this shape.
            if [[ "$line" =~ ^[^[:space:]][^:]*:[[:space:]]*$ ]]; then
                unknown_section=1
                continue
            fi
            word1="${trimmed%%[[:space:]]*}"
            rest="${trimmed#"$word1"}"
            rest="${rest#"${rest%%[![:space:]]*}"}"
            word2="${rest%%[[:space:]]*}"
            case "$word1" in
                Removing: | Remove)
                    summary_remove="$word2"
                    summary_remove_count=$((summary_remove_count + 1))
                    ;;
                Installing: | Upgrading: | Downgrading: | Reinstalling: | Replacing: | \
                    Install | Upgrade | Downgrade | Reinstall | Replace)
                    case "$word2" in
                        "" | *[!0-9]* | [!0]*) summary_bad=1 ;;
                    esac
                    ;;
            esac
            continue
        fi
        case "$line" in
            "Removing:" | "Removing dependent packages:" | "Removing unused dependencies:")
                in_section=1
                continue
                ;;
            "Installing:" | "Installing dependencies:" | "Installing weak dependencies:" | \
                "Reinstalling:" | "Upgrading:" | "Downgrading:" | "Replacing:")
                in_section=2
                continue
                ;;
        esac
        # Catch-all (fail-safe): any other non-indented line ending in
        # ':' before the summary is an unlisted section header (e.g.
        # "Upgrading dependent packages:"). Treat its indented names
        # as bad (in_section=2, mirroring the enumerated non-removal
        # sections) and reject overall via unknown_section — never
        # silently end the current section and ignore its names.
        case "$line" in
            [[:space:]]* | "") ;;
            *:)
                unknown_section=1
                in_section=2
                continue
                ;;
        esac
        # A blank line does not terminate the current section: an
        # indented name after blank lines still counts toward the
        # section above them (whitespace-only lines already behave
        # this way via the [[:space:]]* arms below).
        case "$line" in
            "") continue ;;
        esac
        if [ "$in_section" -eq 1 ]; then
            case "$line" in
                [[:space:]]*)
                    tok="${trimmed%%[[:space:]]*}"
                    if [ -n "$tok" ]; then
                        names+=("$tok")
                    fi
                    ;;
                *) in_section=0 ;;
            esac
        elif [ "$in_section" -eq 2 ]; then
            case "$line" in
                [[:space:]]*)
                    tok="${trimmed%%[[:space:]]*}"
                    if [ -n "$tok" ]; then
                        bad_names+=("$tok")
                    fi
                    ;;
                *) in_section=0 ;;
            esac
        fi
    done <<< "$plan_out"
    collected="${#names[@]}"
    i=0
    while [ "$i" -lt "$collected" ]; do
        tok="${names[$i]}"
        case "$tok" in
            *[!A-Za-z0-9._+-]*) extra="${extra}${tok} " ;;
            libfprint-crfpmoc) ;;
            *) extra="${extra}${tok} " ;;
        esac
        i=$((i + 1))
    done
    i=0
    while [ "$i" -lt "${#bad_names[@]}" ]; do
        extra="${extra}${bad_names[$i]} "
        i=$((i + 1))
    done
    _FP_REMOVE_PLAN_EXTRA="${extra% }"
    if [ "$aborted_kind" = "dnf5" ] && [ -z "$summary_remove" ]; then
        summary_ok=0
    fi
    if [ -n "$summary_remove" ]; then
        case "$summary_remove" in
            *[!0-9]*) summary_ok=0 ;;
        esac
        if [ "$summary_ok" -eq 1 ] && [ "$summary_remove" -ne "$collected" ]; then
            summary_ok=0
        fi
    fi
    [ "$collected" -eq 1 ] && [ "${names[0]:-}" = "libfprint-crfpmoc" ] \
        && [ -z "$extra" ] && [ "$summary_ok" -eq 1 ] && [ "$summary_bad" -eq 0 ] \
        && [ "$summary_remove_count" -le 1 ] && [ "$unknown_section" -eq 0 ]
}

_fp_plan_parse_zypper() {
    # $1 = `zypper remove --dry-run` parser input (stdout plus any
    # allowlisted stderr lines appended — none are allowlisted for
    # zypper; see the contract above). Collect every name token
    # on the indented lines under any REMOVED header form —
    # "The following package(s) will be REMOVED:" (older zypper) or
    # "The following package is going to be REMOVED:" /
    # "The following packages are going to be REMOVED:" (current
    # Leap 16 zypper, observed in CI capture); accept iff exactly
    # the target once, under exactly one REMOVED header whose
    # singular/plural form matches the count.
    # Tokens under any non-removal action section ("... will be
    # installed:", "... NEW packages ...", upgraded/downgraded/
    # replaced variants) reject by name, mirroring the apt Inst/Conf
    # and dnf Installing guards; any other will-be/going-to-be section
    # header not enumerated rejects via the catch-all below.
    local plan_out="$1" line="" tok="" extra=""
    local -a names=() toks=() bad_names=()
    local in_section=0 collected=0 i=0 j=0
    local removed_header_count=0 removed_singular=0 unknown_will_be=0 plural_ok=1
    while IFS= read -r line; do
        case "$line" in
            "The following package will be REMOVED:")
                removed_header_count=$((removed_header_count + 1))
                removed_singular=1
                in_section=1
                continue
                ;;
            "The following packages will be REMOVED:")
                removed_header_count=$((removed_header_count + 1))
                removed_singular=0
                in_section=1
                continue
                ;;
            "The following package is going to be REMOVED:")
                removed_header_count=$((removed_header_count + 1))
                removed_singular=1
                in_section=1
                continue
                ;;
            "The following packages are going to be REMOVED:")
                removed_header_count=$((removed_header_count + 1))
                removed_singular=0
                in_section=1
                continue
                ;;
            "The following package will be installed:" | "The following packages will be installed:" | \
                "The following NEW package will be installed:" | "The following NEW packages will be installed:" | \
                "The following package is going to be installed:" | "The following packages are going to be installed:" | \
                "The following NEW package is going to be installed:" | "The following NEW packages are going to be installed:" | \
                "The following package will be upgraded:" | "The following packages will be upgraded:" | \
                "The following package is going to be upgraded:" | "The following packages are going to be upgraded:" | \
                "The following package will be downgraded:" | "The following packages will be downgraded:" | \
                "The following package is going to be downgraded:" | "The following packages are going to be downgraded:" | \
                "The following package will be replaced:" | "The following packages will be replaced:" | \
                "The following package is going to be replaced:" | "The following packages are going to be replaced:")
                in_section=2
                continue
                ;;
            *"will be "*: | *"going to be "*:)
                # Catch-all (fail-safe): any other will-be/going-to-be
                # section header not enumerated above (e.g. a locked/
                # downgraded variant). Its indented names collect as
                # bad and the plan rejects overall — never ignored.
                # No trailer/total shape is required: only observed
                # duplicate-header and unknown-section shapes reject.
                unknown_will_be=1
                in_section=2
                continue
                ;;
        esac
        # A blank line does not terminate the current section: an
        # indented name after blank lines still counts toward the
        # section above them.
        case "$line" in
            "") continue ;;
        esac
        if [ "$in_section" -eq 1 ] || [ "$in_section" -eq 2 ]; then
            case "$line" in
                [[:space:]]*)
                    read -r -a toks <<< "$line" || true
                    j=0
                    while [ "$j" -lt "${#toks[@]}" ]; do
                        if [ "$in_section" -eq 1 ]; then
                            names+=("${toks[$j]}")
                        else
                            bad_names+=("${toks[$j]}")
                        fi
                        j=$((j + 1))
                    done
                    ;;
                *) in_section=0 ;;
            esac
        fi
    done <<< "$plan_out"
    collected="${#names[@]}"
    i=0
    while [ "$i" -lt "$collected" ]; do
        tok="${names[$i]}"
        case "$tok" in
            *[!A-Za-z0-9._+-]*) extra="${extra}${tok} " ;;
            libfprint-crfpmoc) ;;
            *) extra="${extra}${tok} " ;;
        esac
        i=$((i + 1))
    done
    i=0
    while [ "$i" -lt "${#bad_names[@]}" ]; do
        extra="${extra}${bad_names[$i]} "
        i=$((i + 1))
    done
    _FP_REMOVE_PLAN_EXTRA="${extra% }"
    # Singular/plural consistency: the singular header form takes
    # exactly one name; the plural form must not take exactly one.
    if [ "$removed_singular" -eq 0 ] && [ "$collected" -eq 1 ]; then
        plural_ok=0
    fi
    [ "$collected" -eq 1 ] && [ "${names[0]:-}" = "libfprint-crfpmoc" ] && [ -z "$extra" ] \
        && [ "$removed_header_count" -eq 1 ] && [ "$unknown_will_be" -eq 0 ] \
        && [ "$plural_ok" -eq 1 ]
}

_fp_guarded_remove_package() {
    # $1 = owned|cleanup (tunes only the retention clause of the
    # rejection log). See the contract above.
    local context="${1:-owned}" manager="" plan_rc=0 plan_out="" plan_err=""
    local err_file="" plan_ok=0 aborted_kind="" reason="" retained_note=""
    local plan_parse_input="" plan_err_ok=1 err_line=""
    _FP_REMOVE_PLAN_REJECTED=0
    _FP_REMOVE_PLAN_EXTRA=""
    _FP_REMOVE_RC=0
    _FP_REMOVE_TTY_REFUSED=0
    manager="$(_fp_pkg_manager_name)"
    case "$DISTRO_FAMILY" in
        debian | fedora | suse)
            err_file="$(mktemp -t crfpmoc-plan-XXXXXX 2> /dev/null)" || err_file=""
            if [ -n "$err_file" ] && [ -f "$err_file" ]; then
                case "$DISTRO_FAMILY" in
                    debian)
                        plan_out="$(sudo env LC_ALL=C DEBIAN_FRONTEND=noninteractive apt-get -s remove -y libfprint-crfpmoc 2> "$err_file")" || plan_rc=$?
                        ;;
                    fedora)
                        plan_out="$(sudo env LC_ALL=C dnf remove --assumeno libfprint-crfpmoc 2> "$err_file")" || plan_rc=$?
                        ;;
                    suse)
                        plan_out="$(sudo env LC_ALL=C zypper --non-interactive remove --dry-run libfprint-crfpmoc 2> "$err_file")" || plan_rc=$?
                        ;;
                esac
                plan_err="$(cat "$err_file" 2> /dev/null)" || plan_err=""
                rm -f "$err_file"
                # Simulate stderr policy (see contract above): judge
                # stderr line-by-line against the tight per-manager
                # benign allowlist; allowlisted lines append to the
                # parser input in order, ANY other line (incl. a sudo
                # prompt) makes the plan unknown — the same reject
                # path the former empty-stderr gate took.
                plan_parse_input="$plan_out"
                plan_err_ok=1
                if [ -n "$plan_err" ]; then
                    while IFS= read -r err_line; do
                        case "$DISTRO_FAMILY" in
                            debian)
                                case "$err_line" in
                                    "WARNING: apt does not have a stable CLI interface."*)
                                        plan_parse_input="${plan_parse_input}"$'\n'"${err_line}"
                                        ;;
                                    *) plan_err_ok=0 ;;
                                esac
                                ;;
                            fedora)
                                case "$err_line" in
                                    "Operation aborted by the user." | "Operation aborted." | "After this operation, "*)
                                        plan_parse_input="${plan_parse_input}"$'\n'"${err_line}"
                                        ;;
                                    *) plan_err_ok=0 ;;
                                esac
                                ;;
                            *)
                                # suse: no allowlist — stderr must be
                                # empty, as before.
                                plan_err_ok=0
                                ;;
                        esac
                    done <<< "$plan_err"
                fi
                if [ "$plan_err_ok" -eq 1 ]; then
                    case "$DISTRO_FAMILY" in
                        debian)
                            if [ "$plan_rc" -eq 0 ] && _fp_plan_parse_apt "$plan_parse_input"; then
                                plan_ok=1
                            fi
                            ;;
                        fedora)
                            # dnf5 aborts with the exact anchored line
                            # "Operation aborted by the user.", dnf4 with
                            # "Operation aborted."; rc is 0 or 1 for both
                            # (--assumeno). The parser's summary contract
                            # differs per generation (see there).
                            case $'\n'"$plan_parse_input"$'\n' in
                                *$'\nOperation aborted by the user.\n'*) aborted_kind="dnf5" ;;
                                *$'\nOperation aborted.\n'*) aborted_kind="dnf4" ;;
                            esac
                            if { [ "$plan_rc" -eq 0 ] || [ "$plan_rc" -eq 1 ]; } \
                                && [ -n "$aborted_kind" ] \
                                && _fp_plan_parse_dnf "$plan_parse_input" "$aborted_kind"; then
                                plan_ok=1
                            fi
                            ;;
                        suse)
                            if [ "$plan_rc" -eq 0 ] && _fp_plan_parse_zypper "$plan_parse_input"; then
                                plan_ok=1
                            fi
                            ;;
                    esac
                fi
            fi
            ;;
        arch)
            # No cascade possible: pacman -R without -s/-n/-u only.
            plan_ok=1
            ;;
        *)
            log_error "Refusing to remove libfprint-crfpmoc: unknown distro family '${DISTRO_FAMILY:-}' (no removal command known); no packages were removed."
            return 3
            ;;
    esac
    if [ "$plan_ok" -ne 1 ]; then
        _FP_REMOVE_PLAN_REJECTED=1
        reason="unknown or unparseable"
        if [ -n "$_FP_REMOVE_PLAN_EXTRA" ]; then
            reason="would also remove: ${_FP_REMOVE_PLAN_EXTRA}"
        fi
        if [ "$context" = "cleanup" ]; then
            retained_note="manual recovery is required"
        else
            retained_note="its ownership record is retained for retry"
        fi
        log_error "Refusing to remove libfprint-crfpmoc: package-manager transaction plan is ${reason}; no packages were removed and ${retained_note} — inspect reverse dependencies (e.g. stock libfprint consumers such as fprintd) and remove manually via ${manager} if desired: $(_fp_manual_remove_cmd)"
        return 1
    fi
    # TTY gate (apt/dnf/zypper only; pacman exempt — see contract):
    # the executing invocation must be able to present its own plan
    # for interactive confirmation. Without a terminal we refuse
    # BEFORE the real remove (never read non-TTY stdin, never hang)
    # and print the exact manual command. The cleanup caller maps
    # this rc 1 to its existing rc 3 manual-recovery path.
    if [ "$DISTRO_FAMILY" != "arch" ] && ! _fp_remove_tty_ok; then
        _FP_REMOVE_PLAN_REJECTED=1
        _FP_REMOVE_TTY_REFUSED=1
        if [ "$context" = "cleanup" ]; then
            retained_note="manual recovery is required"
        else
            retained_note="its ownership record is retained for retry"
        fi
        log_error "Refusing automated removal of libfprint-crfpmoc: stdin is not a terminal, so the executing package-manager invocation cannot obtain interactive confirmation of its actual transaction plan (the earlier simulate is advisory only and cannot bind the executing transaction; apt prompt default is [Y/n], dnf/zypper default is n); no packages were removed and ${retained_note} — remove manually if desired: $(_fp_manual_remove_cmd)"
        return 1
    fi
    case "$DISTRO_FAMILY" in
        debian)
            log_info "Removing libfprint-crfpmoc package via apt (interactive confirmation required: review the plan presented by the following executing apt-get invocation and confirm; apt prompt default is [Y/n])..."
            sudo env DEBIAN_FRONTEND=noninteractive apt-get -o APT::Get::Assume-Yes=false -o APT::Get::Assume-No=false remove libfprint-crfpmoc || _FP_REMOVE_RC=$?
            ;;
        fedora)
            log_info "Removing libfprint-crfpmoc package via dnf (interactive confirmation required: review the plan presented by the following executing dnf invocation and confirm; dnf prompt default is n [y/N])..."
            sudo dnf --setopt=assumeyes=False --setopt=defaultyes=False --setopt=assumeno=False remove libfprint-crfpmoc || _FP_REMOVE_RC=$?
            ;;
        arch)
            log_info "Removing libfprint-crfpmoc package via pacman..."
            sudo pacman -R --noconfirm libfprint-crfpmoc || _FP_REMOVE_RC=$?
            ;;
        suse)
            log_info "Removing libfprint-crfpmoc package via zypper (interactive confirmation required: review the plan presented by the following executing zypper invocation and confirm; zypper prompt default is n [y/N])..."
            sudo zypper remove libfprint-crfpmoc || _FP_REMOVE_RC=$?
            ;;
    esac
    [ "$_FP_REMOVE_RC" -eq 0 ] && return 0
    # Manager rc != 0 (declined at the executing prompt, or a genuine
    # manager error — the interactive output is deliberately not
    # captured, so the two are logged together): existing rc 2
    # mapping; the caller retains its record while the package is
    # still present (verified by its post-removal query).
    if [ "$DISTRO_FAMILY" = "arch" ]; then
        log_error "libfprint-crfpmoc removal via ${manager} failed (rc=$_FP_REMOVE_RC); remove manually if desired: $(_fp_manual_remove_cmd)"
    else
        log_error "libfprint-crfpmoc removal via ${manager} did not complete (rc=$_FP_REMOVE_RC): the transaction was declined at the manager prompt or the manager reported an error; remove manually if desired: $(_fp_manual_remove_cmd)"
    fi
    return 2
}

# Remove libfprint-crfpmoc ONLY when the manifest's packages[] section
# proves this project installed it (#55). The removal rc is captured and
# absence is verified with the same manager query before the ownership
# entry is consumed; any failure retains the entry for retry and returns
# 1. A present package with no ownership record (pre-existing, or
# installed before packages[] tracking existed) is left untouched.
_fp_remove_owned_package() {
    local state_rc=0 probe_rc=0 remove_rc=0 manager=""
    local identity_out="" identity_rc=0 recorded_evra="" recorded_arch=""
    manager="$(_fp_pkg_manager_name)"
    case "$DISTRO_FAMILY" in
        debian | fedora | arch | suse) ;;
        *)
            # Probe ownership FIRST (A-m6): an unknown family must not
            # report success while stranding an owned package. Only the
            # PAM side (lib/pam.sh) judges PAM-pending state, so no
            # pending-path check belongs here.
            probe_rc=0
            manifest_has_package "libfprint-crfpmoc" "fingerprint" || probe_rc=$?
            case "$probe_rc" in
                0)
                    log_error "Unknown distro family '$DISTRO_FAMILY'; libfprint-crfpmoc is owned by this project (packages[] ownership record present) but cannot be removed without a known package manager — remove libfprint-crfpmoc manually via your package manager; its ownership record is retained for retry."
                    return 1
                    ;;
                2)
                    log_error "Manifest at $MANIFEST_FILE is corrupt/invalid; refusing to remove the libfprint-crfpmoc package."
                    return 1
                    ;;
                *)
                    log_warn "Unknown distro family '$DISTRO_FAMILY'; cannot verify libfprint-crfpmoc state, leaving the package and its ownership record untouched."
                    return 0
                    ;;
            esac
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
    # probe_rc 0: this project installed the package. Read the recorded
    # identity BEFORE any removal decision (R73-01 continuity): removal
    # is authorised only when the live package is PROVEN to still carry
    # the recorded identity — a full (evra AND arch) recorded identity
    # plus a successful live query that matches it. An unreadable or
    # corrupt identity record (rc!=0) fails closed: retain, no removal.
    # Identity match proves only that the same EVRA/arch is installed,
    # NOT provenance: an external reinstall of the identical EVRA/arch
    # is indistinguishable via the package databases. (Install-date
    # alternatives were rejected: unreliable and clock-dependent.)
    identity_out="$(manifest_package_identity "libfprint-crfpmoc" "fingerprint")" || identity_rc=$?
    if [ "$identity_rc" -ne 0 ]; then
        log_error "Cannot read the recorded libfprint-crfpmoc package identity (manifest_package_identity rc=$identity_rc); refusing to remove the package and keeping its ownership record for retry."
        return 1
    fi
    recorded_evra="${identity_out%%$'\t'*}"
    recorded_arch="${identity_out#*$'\t'}"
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
    # From here the package is present (state_rc 0) or its state is
    # unverified (state_rc 2, query error). Either way a removal needs
    # proven identity continuity with the record:
    #   - legacy (both fields empty) or partial (one field empty)
    #     recorded identity: untrusted — evra/arch recording was
    #     introduced in this PR stack, the writer (lib/backup.sh)
    #     writes both-or-neither, so a partial record is hand-corrupted
    #     and an empty-evidence record proves nothing about what was
    #     installed. Fail closed (retain, zero removal); manual
    #     removal followed by a rerun unblocks via the strict-absent
    #     consume above.
    #   - full recorded identity but the live query failed (rc2): the
    #     current package cannot be proven to still be the recorded
    #     one (it may have been externally replaced while the query
    #     was erroring). Fail closed (retain, zero removal).
    #   - full recorded identity, live query ok, identity differs:
    #     externally replaced — refuse, retain, manual guidance.
    #   - full recorded identity, live query ok, identity matches:
    #     proceed to the transaction-plan gate below.
    # The Stage-4c transaction-plan check (_fp_guarded_remove_package)
    # runs after this guard, immediately before the real remove; a
    # plan rejection retains the record (Stage 5 defers PAM finalize
    # while it is retained).
    if [ -z "$recorded_evra" ] || [ -z "$recorded_arch" ]; then
        log_error "libfprint-crfpmoc package-ownership record has no complete recorded identity (evra='${recorded_evra:-}' arch='${recorded_arch:-}'; legacy or partial record), so it cannot prove the installed package is the one this project installed; refusing to remove it and retaining its ownership record for retry — remove libfprint-crfpmoc manually via $manager if desired, then rerun uninstall (the strict-absence query will then consume the stale record)."
        return 1
    fi
    if [ "$state_rc" -eq 2 ]; then
        log_error "Package-manager query for libfprint-crfpmoc failed (state unverified); cannot prove the installed package still carries the recorded identity (${recorded_evra} (${recorded_arch})), so refusing to remove it and retaining its ownership record for retry — remove libfprint-crfpmoc manually via $manager if desired, then rerun uninstall."
        return 1
    fi
    if [ "$_FP_PKG_EVRA" != "$recorded_evra" ] || [ "$_FP_PKG_ARCH" != "$recorded_arch" ]; then
        log_error "libfprint-crfpmoc was externally replaced: recorded identity is ${recorded_evra} (${recorded_arch}), current identity is ${_FP_PKG_EVRA} (${_FP_PKG_ARCH}); refusing to remove a package this project did not install in its recorded form — remove libfprint-crfpmoc manually via $manager if desired; its ownership record is retained for retry."
        return 1
    fi
    # Stage-4c transaction-plan gate: simulate first, remove only an
    # exactly-target plan. rc1 (rejected/unknown, helper logged) and
    # the defensive rc3 retain the ownership record, no removal ran.
    local guarded_rc=0
    _fp_guarded_remove_package owned || guarded_rc=$?
    case "$guarded_rc" in
        0) remove_rc=0 ;;
        2) remove_rc="$_FP_REMOVE_RC" ;;
        *) return 1 ;;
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

# Record seed ownership BEFORE first driver/device use (R73-02, Stage-4
# two-phase): the seed file is created by the driver at first device open,
# so install time is the only point where "pre-existing" vs "absent" is
# knowable — but absence at install START is not proof this lifecycle
# created a later seed (the deployment may fail before the driver ever
# runs, and an external driver may create the seed afterwards). Phase 1
# therefore records only an INTENT: the added_by_project flag argument is
# deliberately dropped, so an absent seed yields {was_existing:false}
# with NO flag key (provenance `legacy`), while a present seed yields
# {was_existing:true, backup} (provenance `existing`, unchanged).
# Phase 2 (_fp_complete_seed_ownership, after configure_service_and_pam
# succeeds) upgrades the intent to `created` only when the seed was still
# absent immediately before that restart AND activation was verified
# (fprintd restart + fprintd-list both succeeded); otherwise the intent
# is retained. First-wins on reinstall.
# Failure refuses the install before udev/package/fprintd mutation; retry
# is idempotent. DRY_RUN is a read-only probe + logger via the aware
# helper. Migration: was_existing=false+added_by_project=true records
# minted by the pre-Stage-4 PR code are grandfathered as created
# (indistinguishable from a genuinely completed install; that minting
# only exists on unmerged PR #73, so the population is PR testers).
# Downgrade-safe: pre-flag readers treat an intent record as legacy and
# keep the seed.
_fp_record_seed_ownership() {
    if ! backup_file_manifest_aware "$_FP_SEED_PATH" "fingerprint"; then
        log_error "Could not record fingerprint seed ownership for $_FP_SEED_PATH; refusing to install before any driver/device use (a seed created later without this record is treated conservatively and kept on uninstall)"
        return 1
    fi
    return 0
}

# Phase-2 seed ownership completion (R73-02 Stage 4): called from
# _install_fp_body AFTER configure_service_and_pam succeeds, with $1 =
# seed_seen_before_pam (1 when the seed lexisted immediately BEFORE that
# call — captured in _install_fp_body between the installed_ok check and
# the configure call) and $2 = activation_verified (1 only when that
# call's fprintd restart AND fprintd-list probe both succeeded; default
# 0 fail-safe). Discriminator 0 + verified (seed absent at first
# restart): the deployed driver is the only plausible creator of a seed
# appearing from now on, so upgrade the Phase-1 intent via
# manifest_mark_record_added (the writer itself no-ops on
# was_existing=true records and refuses missing/duplicate/corrupt
# shapes). Discriminator 1 (seed appeared before the new driver ran):
# do NOT upgrade — it may be external — and warn when its provenance is
# still legacy/intent. Discriminator 0 but unverified: do NOT upgrade
# either — successful package/PAM setup is not evidence the driver ever
# ran, so a later external seed must stay indistinguishable from intent
# and be kept on uninstall; warn and return 0 (the install itself still
# succeeds; its rc contract is unchanged). DRY_RUN is a log-only no-op
# rc0 (no manifest mutation, no lock) and precedes every gate below.
_fp_complete_seed_ownership() {
    local seed_seen_before_pam="${1:-1}" activation_verified="${2:-0}"
    if [ "${DRY_RUN:-0}" = "1" ]; then
        log_dryrun "Fingerprint seed ownership completion is a dry-run no-op (no manifest change): $_FP_SEED_PATH (seed_seen_before_pam=$seed_seen_before_pam)"
        return 0
    fi
    if [ "$seed_seen_before_pam" = "1" ]; then
        local seed_token=""
        # Provenance tokens print on stdout even on rc!=0 (untracked/
        # corrupt/duplicate), so only a legacy token matters here and a
        # probe failure simply leaves seed_token empty (no upgrade).
        seed_token="$(manifest_record_provenance "$_FP_SEED_PATH")" || true
        if [ "$seed_token" = "legacy" ]; then
            log_warn "Fingerprint seed $_FP_SEED_PATH appeared before completed deployment; kept on uninstall — remove manually if desired (no ownership upgrade; intent record retained)"
        fi
        return 0
    fi
    if [ "$activation_verified" != "1" ]; then
        log_warn "Fingerprint activation unverified (fprintd restart and/or fprintd-list probe did not both succeed); seed ownership intent retained for $_FP_SEED_PATH — the seed will be kept on uninstall, remove manually if desired (no ownership upgrade)"
        return 0
    fi
    if ! manifest_mark_record_added "$_FP_SEED_PATH" "fingerprint"; then
        log_error "Could not complete fingerprint seed ownership for $_FP_SEED_PATH (manifest_mark_record_added failed; intent record retained unchanged)"
        return 1
    fi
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
    # Global operation-entry recovery gate (see _fingerprint_recovery_gate).
    # It MUST run before the crfpmoc.key seed gate, rollback_component,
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
    # Ownership gate (#55) BEFORE any side effect: a corrupt manifest
    # fails closed with zero mutations, and a manifest with no fingerprint
    # entries (or no manifest at all) is a no-op — EXCEPT when a PAM
    # restore snapshot is still pending (#55 strand): an earlier partial
    # uninstall may have drained every manifest record while its PAM
    # restore failed, and a no-op here would strand that restore forever.
    # In that case run a PAM-ONLY retry (R73-02): seed/rollback/group/
    # package/udev/ldconfig steps are scoped out entirely (they would no-op
    # on the drained manifest, except the old seed-record mint, which could
    # delete a seed this lifecycle never owned). A mismatched-kind pending
    # snapshot also enters here, solely so the PAM restore phase's
    # preflight can fail closed rc1 with recovery guidance instead of a
    # false-success no-op. This probe is read-only.
    local probe_rc=0 pam_only=0
    manifest_component_state "fingerprint" || probe_rc=$?
    case "$probe_rc" in
        0) ;;
        1)
            if _fp_pam_restore_pending; then
                pam_only=1
                log_info "No fingerprint records in the manifest, but a PAM restore snapshot is pending; proceeding in PAM-only mode so the PAM restore can complete (manifest records already drained by an earlier partial uninstall)."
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
    # Seed ownership gate (R73-02), BEFORE rollback_component: the seed is
    # created at driver runtime, but its ownership was recorded at install
    # time (before first driver use, see _fp_record_seed_ownership). NEVER
    # mint a record here — existence alone is not evidence. created ->
    # rollback deletes; existing -> rollback restores the install-time
    # backup (seed kept); legacy (no-evidence record — a pre-tracking
    # record OR an incomplete-install intent record left by a failed
    # Stage-4 Phase-1 install) -> strip the record first so rollback
    # cannot delete, seed KEPT; untracked -> keep seed.
    # duplicate/corrupt/unrestorable/strip-failure fail closed: seed_rc=1,
    # rollback skipped entirely, every record retained for retry. In
    # DRY_RUN the gate is read-only (no strip) and failure tokens only
    # change the preview wording, never the dry-run rc.
    local seed_rc=0 seed_skip_rollback=0 seed_token="" seed_probe_rc=0
    local seed_state_rc=0 seed_state="" reprobe_token="" reprobe_rc=0
    if [ "$pam_only" != "1" ]; then
        seed_token="$(manifest_record_provenance "$_FP_SEED_PATH")" || seed_probe_rc=$?
        case "$seed_token" in
            created)
                if [ -e "$_FP_SEED_PATH" ] || [ -L "$_FP_SEED_PATH" ]; then
                    log_warn "Will remove $_FP_SEED_PATH (enrolled prints must be re-enrolled after reinstall)"
                fi
                ;;
            existing)
                seed_state="$(manifest_target_state "$_FP_SEED_PATH")" || seed_state_rc=$?
                if [ "$seed_state_rc" -eq 0 ]; then
                    log_info "Pre-existing fingerprint seed $_FP_SEED_PATH will be restored from its install-time backup (seed kept)"
                else
                    log_error "Pre-existing fingerprint seed $_FP_SEED_PATH has no restorable install-time backup (manifest_target_state rc=$seed_state_rc token=${seed_state:-none}); keeping the seed and all records for retry/manual recovery"
                    seed_skip_rollback=1
                    [ "${DRY_RUN:-0}" = "1" ] || seed_rc=1
                fi
                ;;
            legacy)
                if [ "${DRY_RUN:-0}" != "1" ]; then
                    # Strip first, then RE-PROBE (defense in depth): a
                    # zero-row strip (legacy record under another
                    # component, or a record rewritten after the first
                    # probe) still reads legacy/duplicate here and must
                    # fail closed exactly like a writer failure, so
                    # rollback can never see a no-evidence seed record.
                    # Scope-alias duplicates need no gate of their own:
                    # rollback's scope grouping retains duplicates
                    # untouched, so the seed cannot be deleted through one.
                    if manifest_remove_record "$_FP_SEED_PATH" "fingerprint"; then
                        reprobe_token="$(manifest_record_provenance "$_FP_SEED_PATH")" || reprobe_rc=$?
                        case "$reprobe_token" in
                            legacy | duplicate | corrupt)
                                log_error "Legacy or incomplete-install intent fingerprint seed record for $_FP_SEED_PATH still present after consume attempt (re-probe provenance=$reprobe_token rc=$reprobe_rc); keeping the seed and all records for retry (rollback skipped so the seed cannot be deleted)"
                                seed_rc=1
                                seed_skip_rollback=1
                                ;;
                            *)
                                log_warn "Fingerprint seed $_FP_SEED_PATH has no install-time ownership evidence (legacy record consumed; an incomplete-install intent record reads the same way and is consumed identically); keeping it on disk — remove it manually if desired (enrolled prints must be re-enrolled after reinstall)"
                                ;;
                        esac
                    else
                        log_error "Could not consume the legacy or incomplete-install intent fingerprint seed record for $_FP_SEED_PATH; keeping the seed and all records for retry (rollback skipped so the seed cannot be deleted)"
                        seed_rc=1
                        seed_skip_rollback=1
                    fi
                fi
                ;;
            untracked)
                if [ -e "$_FP_SEED_PATH" ] || [ -L "$_FP_SEED_PATH" ]; then
                    log_warn "Fingerprint seed $_FP_SEED_PATH has no install-time ownership record; keeping it on disk — remove it manually if desired (enrolled prints must be re-enrolled after reinstall)"
                fi
                ;;
            *)
                log_error "Cannot establish fingerprint seed ownership for $_FP_SEED_PATH (provenance=${seed_token:-none} rc=$seed_probe_rc); keeping the seed and all records for retry/manual recovery"
                seed_skip_rollback=1
                [ "${DRY_RUN:-0}" = "1" ] || seed_rc=1
                ;;
        esac
    fi
    # rollback_component now returns non-zero when a service/file could not be
    # restored. With `set -e` an unguarded call would abort here. Capture
    # the rc and propagate it at the very end. When rollback (or the seed
    # gate) failed, the group/package/udev/ldconfig steps are SKIPPED
    # (#55): their records stay in the manifest for a later retry instead
    # of being consumed by cleanup that assumes the files were restored.
    # The PAM restore phase below is still attempted in that case:
    # lib/pam.sh self-gates it via _pam_rollback_complete (it refuses to
    # run while PAM manifest records survive), so a purely non-PAM
    # rollback failure no longer strands the PAM sidecar/baseline.
    local rollback_rc=0
    if [ "$pam_only" = "1" ]; then
        : # PAM-only retry: no rollback (manifest already drained for fp)
    elif [ "$seed_skip_rollback" = "1" ] && [ "${DRY_RUN:-0}" != "1" ]; then
        # Real path only: in DRY_RUN the seed gate must never fold rc1
        # (failure tokens change preview wording only, contract above);
        # fall through to rollback_component's dry-run logger below.
        rollback_rc=1
    else
        rollback_component "fingerprint" || rollback_rc=$?
    fi
    local cleanup_ok=0
    if [ "$rollback_rc" -eq 0 ] && [ "$seed_rc" -eq 0 ] && [ "$pam_only" != "1" ]; then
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
        elif [ "$pam_only" != "1" ]; then
            log_error "Skipping group/package/udev/ldconfig cleanup because fingerprint rollback (or the seed record) failed; records are retained for retry. Attempting the PAM restore, which itself refuses to run while PAM manifest records survive."
        fi

        # Revert PAM (restore phase, R73-05b). Hoisted out of the
        # cleanup_ok gate above: lib/pam.sh self-gates the sidecar/baseline
        # restore via _pam_rollback_complete, so it is safe (and necessary,
        # lest a non-PAM rollback failure strand it) to attempt it even when
        # rollback failed, while it still refuses to run whenever a PAM
        # manifest record survives. The restore phase replays live PAM
        # state to the snapshot but does NOT consume it: consumption is
        # deferred to disable_pam_fingerprint_finalize at the very end,
        # after package operations can no longer re-mutate PAM, so a
        # package-removal failure retains the snapshot for the retry's
        # re-restore. Do not swallow a restore failure: fold its rc.
        local pam_rc=0
        disable_pam_fingerprint_restore || pam_rc=$?
        [ "$pam_rc" -eq 0 ] || rollback_rc="$pam_rc"

        if [ "$cleanup_ok" = "1" ]; then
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
        fi

        # Finalize PAM (consume): only now — after rollback, seed gate,
        # group and package operations have ALL succeeded and PAM was
        # re-verified against the retained snapshot by the finalize phase.
        # Any pre-PAM failure (rollback/seed/group/package/restore) defers
        # consumption; the retained snapshot (or the surviving manifest
        # records) re-enters the retry, PAM-only if fully drained.
        if [ "$pam_rc" -eq 0 ] && [ "$seed_rc" -eq 0 ] && [ "$rollback_rc" -eq 0 ]; then
            local pam_fin_rc=0
            disable_pam_fingerprint_finalize || pam_fin_rc=$?
            [ "$pam_fin_rc" -eq 0 ] || rollback_rc="$pam_fin_rc"
        fi
    else
        # Owned-aware preview: manifest_has_package is read-only and
        # lock-free, so it is safe to probe in DRY_RUN; a corrupt manifest
        # was already refused closed by the probe gate above, but stay
        # fail-closed in wording if that state is somehow reached here.
        # Package-known set mirrors the real path by construction:
        # package removal (_fp_remove_owned_package /
        # _fp_pkg_query_state) knows debian|fedora|arch|suse only —
        # nixos falls into its `*)' unknown branch and fails closed
        # rc1 for an owned package. The PAM note instead uses lib/pam.sh's
        # kind-mismatch probe (R73-10): any pending snapshot kind the
        # current family cannot restore fails closed rc1 in a real run,
        # on every family (arch/nixos included).
        if [ "$pam_only" = "1" ]; then
            log_dryrun "PAM-only retry: would restore then finalize the pending PAM snapshot (no seed/rollback/group/package/udev/ldconfig steps)"
            if _pam_pending_mismatch_paths > /dev/null; then
                case "${DISTRO_FAMILY:-}" in
                    debian | fedora | suse | arch | nixos)
                        log_dryrun "PAM restore would fail closed rc1: a PAM restore snapshot pending does not match distro family '${DISTRO_FAMILY:-}' (snapshot retained for manual recovery)"
                        ;;
                    *)
                        log_dryrun "PAM restore would fail closed rc1 on unknown distro family '${DISTRO_FAMILY:-}' with a PAM restore snapshot pending (snapshot retained for retry/manual recovery)"
                        ;;
                esac
            fi
        else
            local pkg_probe_rc=0 fp_pkg_family_known=0
            local pkg_identity_out="" pkg_identity_rc=0 pkg_rec_evra="" pkg_rec_arch=""
            case "${DISTRO_FAMILY:-}" in
                debian | fedora | arch | suse)
                    fp_pkg_family_known=1
                    ;;
            esac
            manifest_has_package "libfprint-crfpmoc" "fingerprint" || pkg_probe_rc=$?
            case "$pkg_probe_rc" in
                0)
                    if [ "$fp_pkg_family_known" = "1" ]; then
                        # Read-only identity probe (same probe class as
                        # the has_package check above): a legacy or
                        # partial recorded identity cannot prove the
                        # installed package is ours, so a real run
                        # would retain it — preview that refusal
                        # instead of promising a removal. A complete
                        # identity previews the removal below exactly
                        # as before.
                        pkg_identity_out="$(manifest_package_identity "libfprint-crfpmoc" "fingerprint")" || pkg_identity_rc=$?
                        if [ "$pkg_identity_rc" -eq 0 ]; then
                            pkg_rec_evra="${pkg_identity_out%%$'\t'*}"
                            pkg_rec_arch="${pkg_identity_out#*$'\t'}"
                        fi
                        if [ "$pkg_identity_rc" -ne 0 ]; then
                            log_dryrun "Cannot preview package identity for libfprint-crfpmoc (manifest_package_identity rc=$pkg_identity_rc); a real uninstall would fail closed and retain the ownership record instead of removing it"
                        elif [ -z "$pkg_rec_evra" ] || [ -z "$pkg_rec_arch" ]; then
                            log_dryrun "Leave package libfprint-crfpmoc in place (owned, but would retain: no complete recorded identity — legacy or partial record; a real uninstall would fail closed rc1 and retain the ownership record instead of removing it)"
                        else
                            case "${DISTRO_FAMILY:-}" in
                                arch)
                                    log_dryrun "Remove package libfprint-crfpmoc (owned: packages[] ownership record present); a real run executes pacman -R --noconfirm directly — single-transaction bound, no interactive confirmation or TTY required"
                                    ;;
                                *)
                                    log_dryrun "Remove package libfprint-crfpmoc (owned: packages[] ownership record present); a real run requires interactive confirmation at the executing package-manager prompt — apt default [Y/n], dnf/zypper default n — and refuses automated removal without a terminal; manual alternative: $(_fp_manual_remove_cmd)"
                                    ;;
                            esac
                        fi
                    else
                        log_dryrun "Leave package libfprint-crfpmoc in place (owned, but distro family '${DISTRO_FAMILY:-}' is unknown; a real uninstall would fail closed rc1 and retain the ownership record instead of removing it)"
                    fi
                    ;;
                1) log_dryrun "Leave package libfprint-crfpmoc untouched (no packages[] ownership record; pre-existing or pre-tracking packages are not removed)" ;;
                *) log_dryrun "Cannot preview package ownership for libfprint-crfpmoc (manifest corrupt); a real uninstall would fail closed before any package removal" ;;
            esac
            case "$seed_token" in
                created) log_dryrun "Would remove fingerprint seed $_FP_SEED_PATH via rollback (install-time ownership record)" ;;
                existing)
                    if [ "$seed_state_rc" -eq 0 ]; then
                        log_dryrun "Would restore pre-existing fingerprint seed $_FP_SEED_PATH from its install-time backup (seed kept)"
                    else
                        log_dryrun "Would NOT restore pre-existing fingerprint seed $_FP_SEED_PATH (no restorable install-time backup; a real uninstall would skip rollback, keep the seed and retain all records, rc1)"
                    fi
                    ;;
                legacy) log_dryrun "Would keep fingerprint seed $_FP_SEED_PATH in place (legacy or incomplete-install intent record without install-time ownership evidence; remove manually if desired)" ;;
                untracked) log_dryrun "Leave fingerprint seed $_FP_SEED_PATH untouched (no install-time ownership record)" ;;
                *) log_dryrun "Cannot preview fingerprint seed ownership for $_FP_SEED_PATH (provenance=${seed_token:-none}); a real uninstall would fail closed and retain all records" ;;
            esac
            log_dryrun "udevadm control --reload-rules"
            log_dryrun "disable_pam_fingerprint"
            if _pam_pending_mismatch_paths > /dev/null; then
                case "${DISTRO_FAMILY:-}" in
                    debian | fedora | suse | arch | nixos)
                        log_dryrun "PAM restore would fail closed rc1: a PAM restore snapshot pending does not match distro family '${DISTRO_FAMILY:-}' (snapshot retained for manual recovery)"
                        ;;
                    *)
                        log_dryrun "PAM restore would fail closed rc1 on unknown distro family '${DISTRO_FAMILY:-}' with a PAM restore snapshot pending (snapshot retained for retry/manual recovery)"
                        ;;
                esac
            fi
            log_dryrun "ldconfig"
            log_dryrun "Reinstall stock libfprint package via your distribution's package manager"
        fi
    fi
    [ "$seed_rc" -eq 0 ] || rollback_rc="$seed_rc"
    # Only report success after EVERY cleanup step (rollback, group removal,
    # PAM disable) has run AND rollback succeeded. A failed rollback retains
    # state for a later retry, so a SUCCESS line here would
    # contradict the WARN/FAIL lines and the documented contract.
    if [ "$rollback_rc" -eq 0 ]; then
        if [ "${DRY_RUN:-0}" = "1" ]; then
            log_dryrun "Uninstall preview complete; no component changes were applied."
        else
            log_success "Fingerprint driver uninstallation finished."
        fi
    elif [ "${DRY_RUN:-0}" = "1" ]; then
        log_error "Uninstall preview failed; no component changes were applied."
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
    if ! backup_file_manifest_aware "$udev_rule_dst" "fingerprint"; then
        log_error "Backup of $udev_rule_dst failed; refusing to install the udev rule without rollback coverage"
        return 1
    fi

    if [ "${DRY_RUN:-0}" = "1" ]; then
        log_dryrun "Install 60-cros-fp.rules to $udev_rule_dst"
        log_dryrun "Add user '$real_user' to group plugdev"
    else
        if ! sudo install -D -m 0644 "$SCRIPT_DIR/60-cros-fp.rules" "$udev_rule_dst"; then
            log_error "Failed to install udev rule to $udev_rule_dst; refusing to continue"
            return 1
        fi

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
    if ! backup_file_manifest_aware "$sleep_hook_dst" "fingerprint"; then
        log_error "Backup of $sleep_hook_dst failed; refusing to install the sleep hook without rollback coverage"
        return 1
    fi
    if [ "${DRY_RUN:-0}" = "1" ]; then
        log_dryrun "Install $SCRIPT_DIR/systemd/fprintd-sleep.sh -> $sleep_hook_dst"
    else
        if ! sudo install -D -m 0755 "$SCRIPT_DIR/systemd/fprintd-sleep.sh" "$sleep_hook_dst"; then
            log_error "Failed to install system-sleep hook to $sleep_hook_dst; refusing to continue"
            return 1
        fi
        log_success "Installed fprintd system-sleep hook."
    fi
}

configure_service_and_pam() {
    local real_user restart_rc=0 list_rc=0
    # Activation evidence is per-call: reset before anything (the
    # DRY_RUN branch below never verifies, so the global stays 0).
    _FP_ACTIVATION_VERIFIED=0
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
        # daemon-reload and PAM configuration are rc-checked explicitly
        # (this runs in an errexit-suppressed tested context when called
        # from _install_fp_body): a silent failure here must not fall
        # through to the success banner. The fprintd restart and the
        # fprintd-list probe are advisory. Both must succeed before we
        # can promote seed ownership or print enrollment instructions.
        if ! sudo systemctl daemon-reload; then
            log_error "systemctl daemon-reload failed; refusing to continue with fprintd/PAM configuration"
            return 1
        fi
        if ! sudo systemctl restart fprintd.service 2> /dev/null; then
            sudo systemctl restart fprintd 2> /dev/null || restart_rc=$?
            if [ "$restart_rc" -ne 0 ]; then
                log_error "fprintd restart failed (rc=$restart_rc). Check 'journalctl -u fprintd.service -b' and retry 'sudo systemctl restart fprintd.service'. Continuing with PAM configuration."
            fi
        fi
        if ! configure_pam_fingerprint; then
            log_error "PAM fingerprint configuration failed; refusing to claim a successful fingerprint setup"
            return 1
        fi
        fprintd-list "$real_user" || list_rc=$?
        if [ "$list_rc" -ne 0 ]; then
            log_error "fprintd-list failed (rc=$list_rc). Check /dev/cros_fp and 'journalctl -u fprintd.service -b', then retry 'fprintd-list \"$real_user\"'."
        fi
        if [ "$restart_rc" -eq 0 ] && [ "$list_rc" -eq 0 ]; then
            _FP_ACTIVATION_VERIFIED=1
        fi
    fi
    return 0
}

# Prebuilt-install return-code contract (#60, R72-01/R72-04/R72-05/R72-10/
# R72-11, R2-P2 transaction contract).
# try_install_prebuilt_package() is invoked from _install_fp_body() in a
# tested context (`cmd || rc=$?`), which suppresses errexit throughout the
# function, so every failure below is checked explicitly instead of relying
# on set -e. It snapshots the libfprint-crfpmoc package-manager state before
# ANY manager mutation (the initial snapshot I, before runtime deps) and
# again immediately before the candidate transaction (the pre-candidate
# snapshot P, after deps succeed; deb additionally observes the immediate
# post-dpkg state D when dpkg fails, before apt repair). The outcome is
# classified by comparing I, P, D, the final post state F and the candidate
# identity (see the row table above the classification in
# try_install_prebuilt_package):
#   rc 0  success: manager_final_ok AND the verified postcondition holds
#         AND applied evidence (see below) proves the candidate
#         transaction, not a pre-existing/dependency-transaction package.
#         A failed manager rc is never masked by a matching package.
#         Only this row adds the manifest package record.
#   rc 1  no mutation attempted; safe to fall back in auto mode: either
#         a no-candidate disposition (invalid candidate rejected
#         pre-mutation, or the pure download-unavailable disposition)
#         whose snapshot proves absent-clean, or a plain
#         pre-transaction environment refusal before any package
#         operation and before any snapshot exists (e.g. non-x86_64
#         architecture, invalid RELEASE_REPO/RELEASE_TAG, or an
#         unsupported distro family with no prebuilt package format).
#         Classification after an attempted
#         transaction NEVER returns rc 1: an attempted-but-unsuccessful
#         transaction with a final absent-clean state is rc 3 (below),
#         because absence of this one package name does not prove the
#         wider transaction left the system unchanged.
#   rc 2  newly introduced partial mutation (the ONLY rc-2 row): the
#         initial snapshot I AND the pre-candidate snapshot P were both
#         absent-clean, the final state differs from both, is not
#         absent-clean and is not the desired identity. Callers may run
#         the snapshot-gated cleanup, which removes only this case and
#         only when a fresh cleanup-time query still equals the
#         recorded failed-candidate outcome F; an unknown or changed
#         fresh state means no removal is attempted (cleanup rc 3,
#         manual guidance). Never fall back blindly.
#   rc 3  fail-closed stop: download directory creation failed
#         (download-dir-failed), a dependency failure (always, cause
#         dep-failed), an unknown pre-candidate snapshot (precand-unknown),
#         a stale-record revocation that cannot be persisted before the
#         candidate transaction (revoke-failed),
#         an unknown initial snapshot (snapshot-unknown), an unknown final
#         query, an attempted transaction ending absent-clean
#         (attempted-absent), candidate identity recorded but not proven
#         applied (identity-not-applied), a preserved pre-existing package,
#         a state changed by the dependency transaction, or any other
#         changed/unclassifiable state. Callers must not clean up by
#         removal, fall back, or configure PAM.
#   rc 4  (cleanup only, not a try_install_prebuilt_package outcome):
#         the snapshot-gated cleanup's removal command failed yet its
#         final query confirms removal (Debian config may remain). Wider
#         transaction/database health is NOT proven, so the cleanup
#         returns 4 and the reporter demands guided manual inspection
#         of transaction health before any retry/re-run; no source
#         fallback or PAM configuration is implied.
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
# R2-P2 provenance: pre-candidate snapshot P (fresh query after deps
# succeed, immediately before the candidate transaction), deb-only
# post-dpkg observation D (only when dpkg fails, before apt repair), the
# attempted flag, and the failure cause recorded for rc-3 dispatch
# guidance ("", dep-failed, precand-unknown, revoke-failed,
# snapshot-unknown, attempted-absent). All are reset at
# try_install_prebuilt_package entry.
PREBUILT_PRECAND_CLASS="unknown"
PREBUILT_PRECAND_EVRA=""
PREBUILT_PRECAND_ARCH=""
PREBUILT_PRECAND_TAKEN=0
PREBUILT_POST_DPKG_CLASS=""
PREBUILT_POST_DPKG_EVRA=""
PREBUILT_POST_DPKG_ARCH=""
PREBUILT_ATTEMPTED=0
PREBUILT_FAILURE_CAUSE=""
PREBUILT_EXPECTED_EVRA=""
PREBUILT_EXPECTED_ARCH=""
# Candidate identity derived from package METADATA (Phase 3, R72-05.2/.4):
# set only by validate_prebuilt_candidate_metadata for the selected
# candidate; verify_prebuilt_package_installed compares against these.
CANDIDATE_NAME=""
CANDIDATE_EVRA=""
CANDIDATE_ARCH=""
PREBUILT_SNAP_TAKEN=0
# Removal-command rc recorded by cleanup_failed_prebuilt_package for the
# reporter (set only when a removal was attempted; rc 4 carries it).
PREBUILT_CLEANUP_REMOVE_RC=""

query_prebuilt_package_state() {
    # Optional $2=cleanup narrows the Debian absence check for failed
    # candidate cleanup only. Install and uninstall keep their ownership
    # classifications, including the separate config-files-only class.
    # $1 = pkg_type (deb|rpm|arch). Normalized tri-state query captured with
    # LC_ALL=C so the absent message matching is locale-independent:
    #   rc 0  decidable present; PREBUILT_QUERY_CLASS is present-healthy or
    #         present-dirty and PREBUILT_QUERY_EVRA/_ARCH hold its identity
    #   rc 1  proven absent: absent-clean, or (deb only) config-files-only
    #         (exact */ok/config-files Status; binaries gone, remnant kept.
    #         Classification rows keyed on "absent-clean" do NOT match it,
    #         so a config-files-only state degrades to preserved/manual)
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
            out="$(LC_ALL=C pacman -Qi libfprint-crfpmoc 2> "$err_file")" || qrc=$?
            ;;
    esac
    err="$(cat "$err_file" 2> /dev/null)" || err=""
    rm -f "$err_file"
    case "$pkg_type" in
        deb)
            if [ "$qrc" -ne 0 ]; then
                # Strict absence (R72-04): rc 1, empty stdout, and stderr
                # exactly the single "no packages found matching" line
                # ($() already stripped any trailing newline; an interior
                # extra line fails this equality).
                if [ "$qrc" -eq 1 ] && [ -z "$out" ] && [ "$err" = "dpkg-query: no packages found matching libfprint-crfpmoc" ]; then
                    PREBUILT_QUERY_CLASS="absent-clean"
                    return 1
                fi
                return 2
            fi
            # R73-06: rc 0 with any stderr is unknown, never a guessed
            # presence (a diagnostic alongside a plausible Status line).
            if [ -n "$err" ]; then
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
            # The exact no-record diagnostic already returned above. For
            # a remaining dpkg row, accept only the expected removal and
            # purge outcomes. Any other absence-like row needs review.
            if [ "${2:-}" = cleanup ]; then
                case "$deb_state" in
                    not-installed | config-files)
                        case "$deb_status" in
                            "purge ok not-installed" | "deinstall ok config-files") ;;
                            *)
                                log_error "Cannot verify cleanup of libfprint-crfpmoc with dpkg status '$deb_status'. Inspect the package state manually."
                                return 2
                                ;;
                        esac
                        ;;
                esac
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
                deinstall/ok/not-installed | purge/ok/not-installed | unknown/ok/not-installed)
                    # Clear the identity: every absent-clean state compares
                    # equal (as rpm/arch already do), regardless of any
                    # version retained for config-file remnants.
                    PREBUILT_QUERY_EVRA=""
                    PREBUILT_QUERY_ARCH=""
                    PREBUILT_QUERY_CLASS="absent-clean"
                    return 1
                    ;;
                deinstall/ok/config-files | purge/ok/config-files | unknown/ok/config-files)
                    # R73-06: binaries are gone but a config remnant stays.
                    # Still rc 1 (absent for removal/consume purposes),
                    # but a distinct class so absent-clean-keyed install
                    # classification and cleanup eligibility degrade to
                    # preserved/manual instead of treating the remnant
                    # as a proven-clean slate.
                    PREBUILT_QUERY_EVRA=""
                    PREBUILT_QUERY_ARCH=""
                    PREBUILT_QUERY_CLASS="config-files-only"
                    return 1
                    ;;
            esac
            PREBUILT_QUERY_CLASS="present-dirty"
            return 0
            ;;
        rpm)
            if [ "$qrc" -eq 1 ]; then
                # Strict absence (R72-04): rc 1 and the exact absence line
                # on exactly one stream with the other empty. Real RPM
                # reports it via RPMLOG_NOTICE on stdout; the stderr form
                # is tolerated as legacy, but an accompanying DB error on
                # the other stream (or extra lines) fails equality.
                if [ -z "$err" ] && [ "$out" = "package libfprint-crfpmoc is not installed" ]; then
                    PREBUILT_QUERY_CLASS="absent-clean"
                    return 1
                fi
                if [ -z "$out" ] && [ "$err" = "package libfprint-crfpmoc is not installed" ]; then
                    PREBUILT_QUERY_CLASS="absent-clean"
                    return 1
                fi
                return 2
            fi
            if [ "$qrc" -ne 0 ]; then
                return 2
            fi
            # R73-06: rc 0 with any stderr is unknown (see deb branch).
            if [ -n "$err" ]; then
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
                # Strict absence (R72-04): rc 1, empty stdout, stderr
                # exactly the single "was not found" line.
                if [ -z "$out" ] && [ "$err" = "error: package 'libfprint-crfpmoc' was not found" ]; then
                    PREBUILT_QUERY_CLASS="absent-clean"
                    return 1
                fi
                return 2
            fi
            if [ "$qrc" -ne 0 ]; then
                return 2
            fi
            # R73-06: rc 0 with any stderr is unknown (see deb branch).
            if [ -n "$err" ]; then
                return 2
            fi
            # pacman -Qi prints padded "Key : value" lines (R2-P3); require
            # Name, Version and Architecture exactly once each, with the
            # name matching. Any unparseable rc-0 output is unknown, never
            # a guessed identity. The strict absence rule above is
            # unchanged (it applies to the -Qi invocation identically).
            local arch_name="" arch_version="" arch_arch=""
            local arch_name_count=0 arch_version_count=0 arch_arch_count=0
            local arch_line="" arch_key="" arch_value=""
            while IFS= read -r arch_line; do
                arch_line="${arch_line%$'\r'}"
                [ -n "$arch_line" ] || continue
                case "$arch_line" in
                    *:*)
                        arch_key="${arch_line%%:*}"
                        arch_value="${arch_line#*:}"
                        while [ "$arch_key" != "${arch_key#[[:space:]]}" ]; do arch_key="${arch_key#[[:space:]]}"; done
                        while [ "$arch_key" != "${arch_key%[[:space:]]}" ]; do arch_key="${arch_key%[[:space:]]}"; done
                        while [ "$arch_value" != "${arch_value#[[:space:]]}" ]; do arch_value="${arch_value#[[:space:]]}"; done
                        while [ "$arch_value" != "${arch_value%[[:space:]]}" ]; do arch_value="${arch_value%[[:space:]]}"; done
                        case "$arch_key" in
                            Name)
                                arch_name_count=$((arch_name_count + 1))
                                arch_name="$arch_value"
                                ;;
                            Version)
                                arch_version_count=$((arch_version_count + 1))
                                arch_version="$arch_value"
                                ;;
                            Architecture)
                                arch_arch_count=$((arch_arch_count + 1))
                                arch_arch="$arch_value"
                                ;;
                        esac
                        ;;
                esac
            done <<< "$out"
            if [ "$arch_name_count" -ne 1 ] || [ "$arch_version_count" -ne 1 ] || [ "$arch_arch_count" -ne 1 ] \
                || [ "$arch_name" != "libfprint-crfpmoc" ] || [ -z "$arch_version" ] || [ -z "$arch_arch" ]; then
                return 2
            fi
            PREBUILT_QUERY_EVRA="$arch_version"
            PREBUILT_QUERY_ARCH="$arch_arch"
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
    PREBUILT_SNAP_TAKEN=0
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

take_pre_candidate_snapshot() {
    # $1 = pkg_type. R2-P2 pre-candidate snapshot P: a FRESH query taken
    # after the runtime-dependency transaction succeeds, immediately
    # before the candidate transaction (never in DRY_RUN, whose preview
    # branch returns earlier). Records into PREBUILT_PRECAND_* only — the
    # initial snapshot I (PREBUILT_SNAP_*) remains the recorded baseline
    # (rc2 cleanup additionally requires P absent-clean + identity
    # revalidation in the cleanup fn) and the post globals are untouched.
    # Returns the query tri-state rc (0 present, 1 absent-clean,
    # 2 unknown); PREBUILT_PRECAND_TAKEN is 1
    # only for a decidable (rc 0/1) snapshot. An unknown result fails
    # closed in the caller BEFORE the manager is ever invoked, because
    # the dependency transaction may have mutated state this attempt can
    # no longer attribute.
    local pkg_type="${1:-}" qrc=0
    PREBUILT_PRECAND_TAKEN=0
    query_prebuilt_package_state "$pkg_type" || qrc=$?
    PREBUILT_PRECAND_CLASS="$PREBUILT_QUERY_CLASS"
    PREBUILT_PRECAND_EVRA="$PREBUILT_QUERY_EVRA"
    PREBUILT_PRECAND_ARCH="$PREBUILT_QUERY_ARCH"
    if [ "$qrc" -ne 2 ] && [ "$PREBUILT_PRECAND_CLASS" != "unknown" ]; then
        PREBUILT_PRECAND_TAKEN=1
    fi
    return "$qrc"
}

candidate_filename_identity() {
    # $1 = pkg_type, $2 = candidate package file. Sets PREBUILT_EXPECTED_EVRA
    # /_ARCH from the candidate filename only; returns 1 when the basename
    # does not parse for its type. Metadata validation compares against
    # this, and the DRY_RUN preview derives its expected identity from it.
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

candidate_expected_identity() {
    # $1 = pkg_type, $2 = candidate package file. Sets PREBUILT_EXPECTED_EVRA
    # /_ARCH: from the selected candidate's validated METADATA
    # (CANDIDATE_EVRA/_ARCH, Phase 3) whenever set; the filename-derived
    # identity is a fallback ONLY in DRY_RUN (candidate files do not exist
    # there). Otherwise fails closed: an unvalidated real candidate must
    # never verify against a name-derived guess.
    local pkg_type="${1:-}" pkg_file="${2:-}"
    PREBUILT_EXPECTED_EVRA=""
    PREBUILT_EXPECTED_ARCH=""
    if [ -n "${CANDIDATE_EVRA:-}" ] && [ -n "${CANDIDATE_ARCH:-}" ]; then
        PREBUILT_EXPECTED_EVRA="$CANDIDATE_EVRA"
        PREBUILT_EXPECTED_ARCH="$CANDIDATE_ARCH"
        return 0
    fi
    if [ "${DRY_RUN:-0}" = "1" ]; then
        if candidate_filename_identity "$pkg_type" "$pkg_file"; then
            return 0
        fi
        return 1
    fi
    return 1
}

ensure_prebuilt_snapshot() {
    # $1 = pkg_type. Lazy snapshot (Phase 3): taken at first need — an
    # invalid-candidate disposition or the pre-dependency snapshot in
    # try_install_prebuilt_package — and reused afterwards. Still strictly
    # pre-mutation: both needs arise before any manager mutation. Returns
    # 0 when a decidable snapshot is recorded, 2 when it is unknown.
    local pkg_type="${1:-}" snap_rc=0
    if [ "${PREBUILT_SNAP_TAKEN:-0}" = "1" ]; then
        return 0
    fi
    snapshot_prebuilt_package_state "$pkg_type" || snap_rc=$?
    if [ "$snap_rc" -eq 2 ] || [ "$PREBUILT_SNAP_CLASS" = "unknown" ]; then
        return 2
    fi
    PREBUILT_SNAP_TAKEN=1
    return 0
}

no_candidate_prebuilt_disposition() {
    # $1 = pkg_type, $2 = subject phrase naming why no candidate was
    # attempted. Shared query-only core (R2-P2) for the two no-candidate
    # dispositions that run before ANY manager mutation: a candidate
    # rejected by metadata validation (invalid_prebuilt_candidate_disposition
    # passes "Rejected invalid prebuilt candidate <basename>") and a pure
    # download failure on a supported family (the caller passes a
    # "GitHub Releases download" label, R72-10). Snapshot (lazily, via
    # ensure_prebuilt_snapshot) then: rc 1 when the snapshot proves
    # absent-clean (safe source fallback), rc 3 when a package is present
    # (preserved — no mutation happened, so post == snapshot) or the
    # snapshot is unknown. These are the snapshot-proven rc-1 returns;
    # plain pre-transaction environment refusals in
    # try_install_prebuilt_package also return plain 1 (see header
    # contract).
    local pkg_type="${1:-}" subject="${2:-}"
    local snap_status=0
    ensure_prebuilt_snapshot "$pkg_type" || snap_status=$?
    if [ "$snap_status" -ne 0 ] || [ "$PREBUILT_SNAP_CLASS" = "unknown" ]; then
        log_error "$subject; the libfprint-crfpmoc package state snapshot is unknown, refusing to mutate it or fall back (rc=3)"
        return 3
    fi
    # No manager mutation has run, so the post state provably equals the
    # snapshot just taken; record it for honest rc-3 guidance upstream.
    PREBUILT_POST_CLASS="$PREBUILT_SNAP_CLASS"
    PREBUILT_POST_EVRA="$PREBUILT_SNAP_EVRA"
    PREBUILT_POST_ARCH="$PREBUILT_SNAP_ARCH"
    if [ "$PREBUILT_SNAP_CLASS" = "absent-clean" ]; then
        log_error "$subject before any package-manager mutation; libfprint-crfpmoc is absent-clean, returning rc=1 for safe fallback"
        return 1
    fi
    log_error "$subject before any package-manager mutation; previous libfprint-crfpmoc version $PREBUILT_SNAP_EVRA preserved unchanged (snapshot ${PREBUILT_SNAP_CLASS}), returning rc=3"
    return 3
}

invalid_prebuilt_candidate_disposition() {
    # $1 = pkg_type, $2 = rejected candidate (path or label). Thin wrapper
    # over no_candidate_prebuilt_disposition preserving the exact
    # invalid-candidate log wording and rc mapping.
    local pkg_type="${1:-}" candidate="${2:-}"
    local base="${candidate##*/}"
    local disposition_rc=0
    no_candidate_prebuilt_disposition "$pkg_type" "Rejected invalid prebuilt candidate $base" || disposition_rc=$?
    return "$disposition_rc"
}

validate_prebuilt_candidate_metadata() {
    # $1 = pkg_type (deb|rpm|arch), $2 = candidate package file. Derives
    # CANDIDATE_NAME/_EVRA/_ARCH from the package METADATA and fails
    # (return 1, candidate rejected, fail closed) on: missing tool, tool
    # rc != 0, unparseable output, Name != libfprint-crfpmoc, architecture
    # mismatch (deb amd64, rpm/arch x86_64; the arch metadata comes from
    # pacman -Qip, never from the filename), or basename/metadata
    # disagreement. Epoch handling:
    # rpm EVRA carries a nonzero epoch prefix (matching the state query)
    # while basename agreement compares the epoch-free VERSION-RELEASE;
    # deb/arch agreement tolerates an epoch omitted from the filename
    # (Debian pool filenames omit epochs), comparing the full metadata
    # version/EVRA first and then its epoch-stripped form. The caller
    # (try_install_prebuilt_package) owns the rc1/rc3 disposition.
    local pkg_type="${1:-}" pkg_file="${2:-}"
    local base="${pkg_file##*/}"
    CANDIDATE_NAME=""
    CANDIDATE_EVRA=""
    CANDIDATE_ARCH=""
    if [ ! -f "$pkg_file" ]; then
        log_error "Prebuilt candidate $base rejected: candidate file does not exist"
        return 1
    fi
    if ! candidate_filename_identity "$pkg_type" "$pkg_file"; then
        log_error "Prebuilt candidate $base rejected: unrecognized candidate filename for package type '$pkg_type'"
        return 1
    fi
    local base_evra="$PREBUILT_EXPECTED_EVRA" base_arch="$PREBUILT_EXPECTED_ARCH"
    PREBUILT_EXPECTED_EVRA=""
    PREBUILT_EXPECTED_ARCH=""
    local meta_out="" meta_rc=0
    case "$pkg_type" in
        deb)
            if ! command -v dpkg-deb > /dev/null 2>&1; then
                log_error "Prebuilt candidate $base rejected: dpkg-deb is unavailable to read the candidate metadata"
                return 1
            fi
            meta_out="$(dpkg-deb -f "$pkg_file" Package Version Architecture 2> /dev/null)" || meta_rc=$?
            ;;
        rpm)
            if ! command -v rpm > /dev/null 2>&1; then
                log_error "Prebuilt candidate $base rejected: rpm is unavailable to read the candidate metadata"
                return 1
            fi
            meta_out="$(rpm -qp --queryformat '%{NAME}\t%{EPOCH}\t%{VERSION}\t%{RELEASE}\t%{ARCH}\n' "$pkg_file" 2> /dev/null)" || meta_rc=$?
            ;;
        arch)
            if ! command -v pacman > /dev/null 2>&1; then
                log_error "Prebuilt candidate $base rejected: pacman is unavailable to read the candidate metadata"
                return 1
            fi
            meta_out="$(LC_ALL=C pacman -Qip "$pkg_file" 2> /dev/null)" || meta_rc=$?
            ;;
        *)
            log_error "Prebuilt candidate $base rejected: unknown package type '$pkg_type'"
            return 1
            ;;
    esac
    if [ "$meta_rc" -ne 0 ]; then
        log_error "Prebuilt candidate $base rejected: metadata query failed (rc=$meta_rc)"
        return 1
    fi
    case "$pkg_type" in
        deb)
            # dpkg-deb -f prints "Field: value" lines on modern dpkg and
            # bare values (Package, Version, Architecture order) on older
            # ones; parse line-wise and tolerate both.
            local meta_name="" meta_version="" meta_arch="" line="" key="" value="" bare_index=0
            while IFS= read -r line; do
                [ -n "$line" ] || continue
                case "$line" in
                    Package:* | Version:* | Architecture:*)
                        key="${line%%:*}"
                        value="${line#*:}"
                        value="${value# }"
                        value="${value%$'\r'}"
                        case "$key" in
                            Package) meta_name="$value" ;;
                            Version) meta_version="$value" ;;
                            Architecture) meta_arch="$value" ;;
                        esac
                        ;;
                    *)
                        bare_index=$((bare_index + 1))
                        case "$bare_index" in
                            1) meta_name="$line" ;;
                            2) meta_version="$line" ;;
                            3) meta_arch="$line" ;;
                        esac
                        ;;
                esac
            done <<< "$meta_out"
            if [ -z "$meta_name" ] || [ -z "$meta_version" ] || [ -z "$meta_arch" ]; then
                log_error "Prebuilt candidate $base rejected: unparseable dpkg-deb metadata"
                return 1
            fi
            if [ "$meta_name" != "libfprint-crfpmoc" ]; then
                log_error "Prebuilt candidate $base rejected: metadata Name '$meta_name' is not libfprint-crfpmoc"
                return 1
            fi
            if [ "$meta_arch" != "$base_arch" ]; then
                log_error "Prebuilt candidate $base rejected: metadata Architecture '$meta_arch' != expected '$base_arch'"
                return 1
            fi
            local meta_version_stripped="$meta_version"
            case "$meta_version" in
                *:*)
                    meta_version_stripped="${meta_version#*:}"
                    ;;
            esac
            if [ "$meta_version" != "$base_evra" ] && [ "$meta_version_stripped" != "$base_evra" ]; then
                log_error "Prebuilt candidate $base rejected: metadata Version '$meta_version' disagrees with filename version '$base_evra'"
                return 1
            fi
            CANDIDATE_NAME="$meta_name"
            CANDIDATE_EVRA="$meta_version"
            CANDIDATE_ARCH="$meta_arch"
            ;;
        rpm)
            case "$meta_out" in
                "" | *$'\n'*)
                    log_error "Prebuilt candidate $base rejected: unparseable rpm metadata"
                    return 1
                    ;;
            esac
            # Manual TSV split (not IFS read): tab is IFS whitespace, so an
            # IFS split would collapse an empty EPOCH field.
            local rpm_rest="$meta_out" meta_name="" meta_epoch="" meta_version="" meta_release="" meta_arch="" rpm_extra=""
            case "$rpm_rest" in
                *$'\t'*)
                    meta_name="${rpm_rest%%$'\t'*}"
                    rpm_rest="${rpm_rest#*$'\t'}"
                    case "$rpm_rest" in
                        *$'\t'*)
                            meta_epoch="${rpm_rest%%$'\t'*}"
                            rpm_rest="${rpm_rest#*$'\t'}"
                            case "$rpm_rest" in
                                *$'\t'*)
                                    meta_version="${rpm_rest%%$'\t'*}"
                                    rpm_rest="${rpm_rest#*$'\t'}"
                                    case "$rpm_rest" in
                                        *$'\t'*)
                                            meta_release="${rpm_rest%%$'\t'*}"
                                            meta_arch="${rpm_rest#*$'\t'}"
                                            case "$meta_arch" in
                                                *$'\t'*) rpm_extra="1" ;;
                                            esac
                                            ;;
                                        *)
                                            log_error "Prebuilt candidate $base rejected: unparseable rpm metadata"
                                            return 1
                                            ;;
                                    esac
                                    ;;
                                *)
                                    log_error "Prebuilt candidate $base rejected: unparseable rpm metadata"
                                    return 1
                                    ;;
                            esac
                            ;;
                        *)
                            log_error "Prebuilt candidate $base rejected: unparseable rpm metadata"
                            return 1
                            ;;
                    esac
                    ;;
                *)
                    log_error "Prebuilt candidate $base rejected: unparseable rpm metadata"
                    return 1
                    ;;
            esac
            if [ -n "$rpm_extra" ] || [ -z "$meta_version" ] || [ -z "$meta_release" ] || [ -z "$meta_arch" ]; then
                log_error "Prebuilt candidate $base rejected: unparseable rpm metadata"
                return 1
            fi
            if [ "$meta_name" != "libfprint-crfpmoc" ]; then
                log_error "Prebuilt candidate $base rejected: metadata Name '$meta_name' is not libfprint-crfpmoc"
                return 1
            fi
            if [ "$meta_arch" != "$base_arch" ]; then
                log_error "Prebuilt candidate $base rejected: metadata ARCH '$meta_arch' != expected '$base_arch'"
                return 1
            fi
            local base_verrel="${base_evra%.x86_64}" meta_verrel="${meta_version}-${meta_release}"
            if [ "$meta_verrel" != "$base_verrel" ]; then
                log_error "Prebuilt candidate $base rejected: metadata VERSION-RELEASE '$meta_verrel' disagrees with filename VERSION-RELEASE '$base_verrel'"
                return 1
            fi
            case "$meta_epoch" in
                "(none)" | "" | "0") meta_epoch="" ;;
            esac
            if [ -n "$meta_epoch" ]; then
                CANDIDATE_EVRA="${meta_epoch}:${meta_verrel}.${meta_arch}"
            else
                CANDIDATE_EVRA="${meta_verrel}.${meta_arch}"
            fi
            CANDIDATE_NAME="$meta_name"
            CANDIDATE_ARCH="$meta_arch"
            ;;
        arch)
            # pacman -Qip prints padded "Key : value" lines; parse them
            # tolerating spaces before the colon and require Name, Version
            # and Architecture exactly once each. There is NO filename
            # fallback for the architecture (R2-P3/R72-05): a renamed
            # x86_64 filename is not architecture proof.
            local meta_name="" meta_version="" meta_arch=""
            local meta_name_count=0 meta_version_count=0 meta_arch_count=0
            local meta_line="" meta_key="" meta_value=""
            while IFS= read -r meta_line; do
                meta_line="${meta_line%$'\r'}"
                [ -n "$meta_line" ] || continue
                case "$meta_line" in
                    *:*)
                        meta_key="${meta_line%%:*}"
                        meta_value="${meta_line#*:}"
                        while [ "$meta_key" != "${meta_key#[[:space:]]}" ]; do meta_key="${meta_key#[[:space:]]}"; done
                        while [ "$meta_key" != "${meta_key%[[:space:]]}" ]; do meta_key="${meta_key%[[:space:]]}"; done
                        while [ "$meta_value" != "${meta_value#[[:space:]]}" ]; do meta_value="${meta_value#[[:space:]]}"; done
                        while [ "$meta_value" != "${meta_value%[[:space:]]}" ]; do meta_value="${meta_value%[[:space:]]}"; done
                        case "$meta_key" in
                            Name)
                                meta_name_count=$((meta_name_count + 1))
                                meta_name="$meta_value"
                                ;;
                            Version)
                                meta_version_count=$((meta_version_count + 1))
                                meta_version="$meta_value"
                                ;;
                            Architecture)
                                meta_arch_count=$((meta_arch_count + 1))
                                meta_arch="$meta_value"
                                ;;
                        esac
                        ;;
                esac
            done <<< "$meta_out"
            if [ "$meta_name_count" -ne 1 ] || [ "$meta_version_count" -ne 1 ] || [ "$meta_arch_count" -ne 1 ] \
                || [ -z "$meta_name" ] || [ -z "$meta_version" ] || [ -z "$meta_arch" ]; then
                log_error "Prebuilt candidate $base rejected: unparseable pacman -Qip metadata"
                return 1
            fi
            if [ "$meta_name" != "libfprint-crfpmoc" ]; then
                log_error "Prebuilt candidate $base rejected: metadata Name '$meta_name' is not libfprint-crfpmoc"
                return 1
            fi
            if [ "$meta_arch" != "$base_arch" ]; then
                log_error "Prebuilt candidate $base rejected: metadata Architecture '$meta_arch' != expected '$base_arch'"
                return 1
            fi
            local meta_version_stripped="$meta_version"
            case "$meta_version" in
                *:*)
                    meta_version_stripped="${meta_version#*:}"
                    ;;
            esac
            if [ "$meta_version" != "$base_evra" ] && [ "$meta_version_stripped" != "$base_evra" ]; then
                log_error "Prebuilt candidate $base rejected: metadata version '$meta_version' disagrees with filename version '$base_evra'"
                return 1
            fi
            CANDIDATE_NAME="$meta_name"
            CANDIDATE_EVRA="$meta_version"
            CANDIDATE_ARCH="$meta_arch"
            ;;
    esac
    log_info "Prebuilt candidate metadata verified: $CANDIDATE_NAME $CANDIDATE_EVRA ($CANDIDATE_ARCH) for $base"
    return 0
}

verify_prebuilt_package_installed() {
    # $1 = pkg_type (deb|rpm|arch), $2 = candidate package file. Reimplemented
    # on the structured query helper: success requires a present-healthy
    # record whose EVRA and architecture exactly equal the
    # metadata-derived candidate identity
    # (candidate_expected_identity; filename-derived only in DRY_RUN) —
    # no trailing-junk wildcard. Epochs compare as part of the full
    # EVRA string (deb Version, rpm epoch prefix, pacman version token).
    # The caller in try_install_prebuilt_package additionally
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
        log_error "Prebuilt postcondition failed: libfprint-crfpmoc is ${PREBUILT_QUERY_CLASS} (absent), expected version $expected_evra (candidate $base)"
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
    if [ "$PREBUILT_QUERY_ARCH" != "$expected_arch" ]; then
        log_error "Prebuilt postcondition failed: installed libfprint-crfpmoc architecture '${PREBUILT_QUERY_ARCH}' != candidate architecture '$expected_arch' (candidate $base)"
        return 1
    fi
    return 0
}

cleanup_failed_prebuilt_package() {
    # Snapshot-gated cleanup after an rc-2 failure (#60, R72-01/R72-04).
    # $1 (optional) = pkg_type; defaults to the snapshot type, then to the
    # distro family. Returns:
    #   0  verified removal (Debian configuration files may remain)
    #   1  still present/dirty after an attempted removal
    #   2  preserved/no-remove: snapshot present-healthy/dirty unchanged, or
    #      snapshot absent-clean and already absent-clean (no spurious rm)
    #   3  unknown: query error, no decidable snapshot, a present snapshot
    #      whose state changed, no removal command for the family, or a
    #      state not demonstrably still the recorded failed-candidate
    #      state (pre-candidate snapshot not absent-clean, or the fresh
    #      query differs from the recorded post state)
    #   4  removal command failed (rc recorded in PREBUILT_CLEANUP_REMOVE_RC)
    #      yet the final query verifies removal (binaries gone),
    #      but the wider transaction/database health is NOT proven, so the
    #      reporter demands manual inspection (R72-04 tail) — never rc 0.
    # A removal is attempted ONLY when the snapshot was absent-clean and the
    # current state is not absent-clean (i.e. only a partial package this
    # candidate just introduced); the pre-candidate snapshot P must also
    # have been absent-clean and the fresh state must still equal the
    # recorded failed-candidate state F, or no removal is attempted
    # (R72-15 defense in depth). A failed removal command is never
    # downgraded to verified absence: rc 0 requires remove_rc == 0 AND a
    # final cleanup query confirming absence (rc 1). Called from a tested
    # context, so every rc is captured explicitly rather than relying on
    # errexit.
    local pkg_type="${1:-${PREBUILT_SNAP_PKG_TYPE:-}}"
    PREBUILT_CLEANUP_REMOVE_RC=""
    # Clear the guarded-removal outcome flags so an rc 3 returned
    # before the guarded helper runs is never mislabeled by the
    # reporter below from a stale earlier call (the helper resets
    # and sets them itself when it does run).
    _FP_REMOVE_PLAN_REJECTED=0
    _FP_REMOVE_TTY_REFUSED=0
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
    # Apply the same evidence standard before and after removal. A
    # nonstandard absence-like row cannot justify even a no-op claim,
    # regardless of its broader classification at snapshot time.
    local post_rc=0
    query_prebuilt_package_state "$pkg_type" cleanup || post_rc=$?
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
        local already_state="${post_class} (absent)"
        [ "$post_class" != config-files-only ] || already_state="removed (configuration files remain)"
        log_info "Cleanup skipped: libfprint-crfpmoc is already ${already_state}; no removal necessary"
        return 2
    fi
    if [ "$post_rc" -eq 2 ]; then
        log_error "Cleanup skipped: libfprint-crfpmoc state query is unknown; no removal will be attempted, so the recorded failed-candidate state cannot be verified unchanged — manual recovery required, no automatic removal"
        return 3
    fi
    # R72-15 Layer B (defense in depth, inside the I-absent branch and
    # after the preserved/already-absent returns above): remove only a
    # partial package the CANDIDATE transaction demonstrably introduced.
    # The dependency transaction must not have introduced it (P was
    # absent-clean), and the fresh state must still be exactly the
    # recorded failed-candidate state F.
    if [ "${PREBUILT_PRECAND_TAKEN:-0}" != "1" ] || [ "${PREBUILT_PRECAND_CLASS:-}" != "absent-clean" ]; then
        log_error "Cleanup skipped: libfprint-crfpmoc pre-candidate snapshot was not absent-clean (taken=${PREBUILT_PRECAND_TAKEN:-0}, class=${PREBUILT_PRECAND_CLASS:-unknown} ${PREBUILT_PRECAND_EVRA:-}); the partial state is not demonstrably candidate-introduced, so no removal will be attempted — manual recovery required, no automatic removal"
        return 3
    fi
    if [ -z "${PREBUILT_POST_CLASS:-}" ] || [ "$PREBUILT_POST_CLASS" = "unknown" ] || [ "$PREBUILT_POST_CLASS" != "$post_class" ] || [ "${PREBUILT_POST_EVRA:-}" != "$post_evra" ] || [ "${PREBUILT_POST_ARCH:-}" != "$post_arch" ]; then
        log_error "Cleanup skipped: libfprint-crfpmoc state ${post_class} ${post_evra} ${post_arch} changed from the recorded failed-candidate state (${PREBUILT_POST_CLASS:-unknown} ${PREBUILT_POST_EVRA:-} ${PREBUILT_POST_ARCH:-}); no removal will be attempted — manual recovery required, no automatic removal"
        return 3
    fi
    # Stage-4c transaction-plan gate (same helper as the owned
    # uninstall path): a rejected/unknown plan removes nothing and
    # maps to cleanup rc 3 (manual guidance via the reporter); a
    # clean plan runs the real remove and the final-query mapping
    # below decides, exactly as before. R73-05 TTY binding applies
    # uniformly here too: apt/dnf/zypper execute interactively (no
    # -y, stdin inherited), a non-TTY stdin refuses with the manual
    # command (guarded rc 1 -> cleanup rc 3 below), and a prompt
    # decline surfaces as guarded rc 2 -> final-query mapping.
    local remove_rc=0 guarded_rc=0
    _fp_guarded_remove_package cleanup || guarded_rc=$?
    case "$guarded_rc" in
        0) remove_rc=0 ;;
        2) remove_rc="$_FP_REMOVE_RC" ;;
        *) return 3 ;;
    esac
    PREBUILT_CLEANUP_REMOVE_RC="$remove_rc"
    local final_rc=0
    query_prebuilt_package_state "$pkg_type" cleanup || final_rc=$?
    if [ "$final_rc" -eq 1 ]; then
        if [ "$PREBUILT_QUERY_CLASS" = config-files-only ]; then
            log_info "Debian reports libfprint-crfpmoc binaries removed. Configuration files remain."
        fi
        if [ "$remove_rc" -ne 0 ]; then
            log_error "Cleanup removal command failed (rc=$remove_rc), but libfprint-crfpmoc is $PREBUILT_QUERY_CLASS by query; wider package transaction/database health is NOT proven — manual inspection required"
            return 4
        fi
        if [ "$PREBUILT_QUERY_CLASS" = absent-clean ]; then
            log_info "Cleanup removed the partially installed libfprint-crfpmoc; its absence verified"
        fi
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
    local removal_result="the package has been removed and its absence verified"
    local query_result="libfprint-crfpmoc is ${PREBUILT_QUERY_CLASS:-unknown} by query"
    if [ "${PREBUILT_QUERY_CLASS:-}" = config-files-only ]; then
        removal_result="the binaries were removed, but configuration files remain"
        query_result="dpkg reports that $removal_result"
    fi
    case "$cleanup_rc" in
        0)
            log_error "Prebuilt install left libfprint-crfpmoc partially mutated (rc=2) and $removal_result. Refusing to fall back to a source build automatically — re-run with --source explicitly if you want Plan A."
            ;;
        2)
            if [ "${PREBUILT_SNAP_CLASS:-}" = "absent-clean" ]; then
                local already_state="${PREBUILT_QUERY_CLASS:-absent-clean} (absent)"
                [ "${PREBUILT_QUERY_CLASS:-}" != config-files-only ] || already_state="removed (configuration files remain)"
                log_error "Prebuilt install left libfprint-crfpmoc partially mutated (rc=2); the package was already ${already_state} at cleanup time, so no removal was attempted because there was nothing to remove — but the candidate transaction was attempted and wider package-manager transaction health is unproven. Refusing to fall back automatically; inspect the package-manager state manually before any --source re-run."
            else
                log_error "Prebuilt install failed (rc=2); previous libfprint-crfpmoc state (${PREBUILT_SNAP_CLASS:-unknown} ${PREBUILT_SNAP_EVRA:-unknown}) preserved intact and no removal was attempted, candidate not installed. Fix the candidate or remove the previous package manually before re-running with --source explicitly."
            fi
            ;;
        1)
            log_error "Prebuilt install left libfprint-crfpmoc partially mutated (rc=2) and cleanup removal was attempted but the package is still present/dirty; a clean package state could not be verified. Inspect the libfprint-crfpmoc package state manually before retrying (or remove it with your package manager)."
            ;;
        3)
            # A guarded-helper refusal (plan rejected, or the TTY gate
            # refusing automated removal) is distinguished from a
            # generic package-manager failure: the helper already
            # logged the exact manual command, referenced here rather
            # than repeating a misleading generic failure.
            if [ "${_FP_REMOVE_TTY_REFUSED:-0}" = "1" ]; then
                log_error "Prebuilt install left libfprint-crfpmoc partially mutated (rc=2) and the cleanup outcome is unknown (guarded removal refused: stdin is not a terminal, so no automated removal ran — the exact manual command was already logged by the guarded removal helper above; run that command manually, then inspect the package state); no clean state was verified. Inspect the libfprint-crfpmoc package state manually before retrying."
            elif [ "${_FP_REMOVE_PLAN_REJECTED:-0}" = "1" ]; then
                log_error "Prebuilt install left libfprint-crfpmoc partially mutated (rc=2) and the cleanup outcome is unknown (guarded removal refused: transaction plan rejected or unparseable, so no packages were removed — the exact manual command was already logged by the guarded removal helper above; remove manually using that command if desired); no clean state was verified. Inspect the libfprint-crfpmoc package state manually before retrying."
            else
                log_error "Prebuilt install left libfprint-crfpmoc partially mutated (rc=2) and the cleanup outcome is unknown (package-manager operation failed); no clean state was verified. Inspect the libfprint-crfpmoc package state manually before retrying (or remove it with your package manager)."
            fi
            ;;
        4)
            log_error "Prebuilt install left libfprint-crfpmoc partially mutated (rc=2); the removal command failed (rc=${PREBUILT_CLEANUP_REMOVE_RC:-unknown}) but $query_result. Wider package transaction/database health NOT proven — inspect/repair manually before any --source re-run. Not safe to retry automatically on this query result alone."
            ;;
        *)
            log_error "Prebuilt install left libfprint-crfpmoc partially mutated (rc=2) and cleanup returned unexpected rc=$cleanup_rc. Inspect the libfprint-crfpmoc package state manually before retrying."
            ;;
    esac
    return 0
}

log_prebuilt_rc3_guidance() {
    # Logs honest rc-3 guidance from the snapshot/post globals propagated
    # out of try_install_prebuilt_package. The recorded failure cause is
    # checked FIRST (R2-P2): a failed dependency transaction and an
    # unknown pre-candidate snapshot must never be described as a
    # preserved state, even when the single-package post query happens to
    # equal the snapshot, because other packages may have mutated and
    # health is unproven; an attempted transaction ending absent-clean is
    # likewise never a safe fallback. Otherwise "preserved unchanged" is
    # claimed ONLY when the post state provably equals the snapshot; a
    # changed post state says the previous version is NOT intact, and an
    # unknown post state says so. Always returns 0 (callers return 1).
    local snap_class="${PREBUILT_SNAP_CLASS:-unknown}" snap_evra="${PREBUILT_SNAP_EVRA:-}" snap_arch="${PREBUILT_SNAP_ARCH:-}"
    local post_class="${PREBUILT_POST_CLASS:-unknown}" post_evra="${PREBUILT_POST_EVRA:-}" post_arch="${PREBUILT_POST_ARCH:-}"
    case "${PREBUILT_FAILURE_CAUSE:-}" in
        download-dir-failed)
            log_error "Remote prebuilt install stopped (rc=3). No download, package transaction, source fallback or PAM configuration was attempted. Check temporary directory permissions and free space before retrying. The seed ownership record, udev rules and sleep hook may remain. The installer may also have created the plugdev group or added the user to it. If abandoning installation, run ./install-fingerprint.sh --uninstall from the fingerprint directory to roll back tracked changes."
            return 0
            ;;
        dep-failed)
            log_error "Prebuilt install failed (rc=3); runtime dependency installation failed (snapshot ${snap_class} ${snap_evra}, current state is ${post_class} ${post_evra}); the dependency transaction may have partially mutated other packages; health unproven, so no preserved state is claimed. Refusing candidate install, source fallback and PAM; inspect the package state manually before retrying."
            return 0
            ;;
        precand-unknown)
            log_error "Prebuilt install failed (rc=3); the pre-candidate snapshot is unknown (precand-unknown; snapshot ${snap_class} ${snap_evra}, current state is ${post_class} ${post_evra}); the dependency transaction may have partially mutated other packages; health unproven, so no preserved state is claimed and the candidate transaction was never attempted. Refusing candidate install, source fallback and PAM; inspect the package state manually before retrying."
            return 0
            ;;
        revoke-failed)
            log_error "Prebuilt install failed (rc=3); ownership continuity for libfprint-crfpmoc could not be proven and its stale package-ownership record could not be revoked before the candidate transaction (revoke-failed; snapshot ${snap_class} ${snap_evra}, current state is ${post_class} ${post_evra}); the ownership record is intact and the candidate transaction was never attempted, so the package state is exactly the pre-candidate snapshot. Refusing candidate install, source fallback and PAM; fix the manifest write access/corruption and retry, or inspect the manifest and package state manually before retrying."
            return 0
            ;;
        attempted-absent)
            if [ "$snap_class" != "absent-clean" ]; then
                log_error "Prebuilt install failed (rc=3); the candidate transaction was attempted but libfprint-crfpmoc is now absent-clean (snapshot ${snap_class} ${snap_evra}, current state is absent-clean ${post_evra}) — previous version is NOT intact and wider package-manager transaction health is unproven. Refusing source fallback or PAM; inspect the package-manager state manually before retrying."
            else
                log_error "Prebuilt install failed (rc=3); the candidate transaction was attempted but libfprint-crfpmoc is now absent-clean (snapshot ${snap_class} ${snap_evra}, current state is absent-clean ${post_evra}); wider package-manager transaction health is unproven. Refusing source fallback or PAM; inspect the package-manager state manually before retrying."
            fi
            return 0
            ;;
    esac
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
        # Accepted residual (R2-P2): the non-x86_64 gate keeps its plain
        # rc 1 (no candidate exists for this architecture at all, and no
        # package state was queried or mutated).
        log_warn "Architecture '$arch_name' is not x86_64; skipping prebuilt package."
        return 1
    fi

    local pkg_file=""
    local pkg_type=""
    CANDIDATE_NAME=""
    CANDIDATE_EVRA=""
    CANDIDATE_ARCH=""
    PREBUILT_SNAP_TAKEN=0
    PREBUILT_PRECAND_CLASS="unknown"
    PREBUILT_PRECAND_EVRA=""
    PREBUILT_PRECAND_ARCH=""
    PREBUILT_PRECAND_TAKEN=0
    PREBUILT_POST_DPKG_CLASS=""
    PREBUILT_POST_DPKG_EVRA=""
    PREBUILT_POST_DPKG_ARCH=""
    PREBUILT_ATTEMPTED=0
    PREBUILT_FAILURE_CAUSE=""

    # Search the project first. A newer file in the invoking directory
    # must never outrank a valid project package.
    local search_dirs=("$SCRIPT_DIR/packages" "$SCRIPT_DIR/packaging/output" "$ROOT_DIR/packages")
    local local_pattern="" local_label=""
    case "$DISTRO_FAMILY" in
        debian)
            pkg_type="deb"
            local_pattern="libfprint-crfpmoc_*_amd64.deb"
            local_label="Debian"
            ;;
        fedora | suse)
            pkg_type="rpm"
            local_pattern="libfprint-crfpmoc-*.x86_64.rpm"
            local_label="RPM"
            ;;
        arch)
            pkg_type="arch"
            local_pattern="libfprint-crfpmoc-*-x86_64.pkg.tar.*"
            local_label="Arch"
            ;;
    esac
    local local_matches_seen=0
    local local_sort_flags=r
    if LC_ALL=C sort -V --version > /dev/null 2>&1; then
        local_sort_flags=Vr
    fi
    if [ -n "$pkg_type" ]; then
        local local_match=""
        while IFS= read -r -d '' local_match; do
            local_match="${local_match#*/*/}"
            [ -f "$local_match" ] || continue
            local_matches_seen=1
            if [ "${DRY_RUN:-0}" = "1" ] || validate_prebuilt_candidate_metadata "$pkg_type" "$local_match"; then
                pkg_file="$local_match"
                break
            fi
            log_error "Rejected invalid local prebuilt candidate $local_match; trying the next match"
        done < <(
            # Prefix each path with its priority and basename. Slash cannot
            # occur in the basename. Stable sorting keeps directory order
            # on ties, and NUL records preserve even embedded newlines.
            {
                local priority path_match
                for priority in 0 1; do
                    if [ "$priority" = 1 ]; then
                        search_dirs=("$PWD")
                    fi
                    find "${search_dirs[@]}" -maxdepth 1 -name "$local_pattern" -print0 2> /dev/null \
                        | while IFS= read -r -d '' path_match; do
                            printf '%s/%s/%s\0' "$priority" "${path_match##*/}" "$path_match"
                        done
                done
            } | LC_ALL=C sort -z -s -t/ -k1,1n -k2,2"$local_sort_flags"
        )
    fi
    if [ -n "$pkg_file" ]; then
        log_info "Found local $local_label package: $pkg_file"
    fi
    # Local matches existed but none validated: query-only disposition
    # (snapshot now, still pre-mutation) instead of falling through to a
    # download. No dependency install and no manager call happen here.
    if [ -z "$pkg_file" ] && [ "$local_matches_seen" -eq 1 ]; then
        local invalid_rc=0
        invalid_prebuilt_candidate_disposition "$pkg_type" "$local_pattern" || invalid_rc=$?
        return "$invalid_rc"
    fi

    # 2. If no local package found, try downloading from GitHub Releases
    if [ -z "$pkg_file" ]; then
        # Re-validate RELEASE_* (may have been overridden via CLI args).
        # Accepted residuals (R2-P2): bad RELEASE_* values and an
        # unsupported distro family below keep their plain rc 1 (config
        # error / no package format exists; nothing was queried/mutated).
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
                    "libfprint-crfpmoc_${PKG_BASE}-3_amd64.deb"
                    "libfprint-crfpmoc_${PKG_BASE}-2_amd64.deb"
                    "libfprint-crfpmoc_${PKG_BASE}-1_amd64.deb"
                )
                pkg_type="deb"
                ;;
            fedora | suse)
                remote_candidates=(
                    "libfprint-crfpmoc-${PKG_BASE}-3.fc42.x86_64.rpm"
                    "libfprint-crfpmoc-${PKG_BASE}-3.x86_64.rpm"
                    "libfprint-crfpmoc-${PKG_BASE}-2.fc42.x86_64.rpm"
                    "libfprint-crfpmoc-${PKG_BASE}-2.x86_64.rpm"
                    "libfprint-crfpmoc-${PKG_BASE}-1.fc42.x86_64.rpm"
                    "libfprint-crfpmoc-${PKG_BASE}-1.x86_64.rpm"
                )
                pkg_type="rpm"
                ;;
            arch)
                remote_candidates=(
                    "libfprint-crfpmoc-${PKG_BASE}-3-x86_64.pkg.tar.zst"
                    "libfprint-crfpmoc-${PKG_BASE}-2-x86_64.pkg.tar.zst"
                    "libfprint-crfpmoc-${PKG_BASE}-1-x86_64.pkg.tar.zst"
                )
                pkg_type="arch"
                ;;
            *)
                # Accepted residual (R2-P2): unsupported family, plain rc 1.
                log_info "No official prebuilt package format for distro family '$DISTRO_FAMILY'."
                return 1
                ;;
        esac

        local tmp_download_dir
        # The caller captures our rc, so errexit cannot protect this path.
        # Never construct /<package> or arm cleanup without a private tree.
        if ! tmp_download_dir="$(mktemp -d -t crfpmoc-pkg-XXXXXX)" \
            || [ ! -d "$tmp_download_dir" ] || [ -L "$tmp_download_dir" ]; then
            PREBUILT_FAILURE_CAUSE="download-dir-failed"
            log_error "Failed to create a secure temporary download directory for the prebuilt package (rc=3)"
            return 3
        fi
        # Temp-dir cleanup (FRESH-04): RETURN cleans up as the function
        # unwinds; EXIT cleans up only; INT/TERM clean up and exit with
        # the conventional 128+signal codes (130/143) instead of being
        # swallowed as a plain function return the caller might misread.
        trap 'rm -rf "${tmp_download_dir:-}"; trap - RETURN; trap - EXIT; trap - INT; trap - TERM' RETURN
        trap 'rm -rf "${tmp_download_dir:-}"; trap - EXIT; trap - INT; trap - TERM' EXIT
        trap 'rm -rf "${tmp_download_dir:-}"; trap - RETURN; trap - EXIT; trap - INT; trap - TERM; exit 130' INT
        trap 'rm -rf "${tmp_download_dir:-}"; trap - RETURN; trap - EXIT; trap - INT; trap - TERM; exit 143' TERM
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
            # Candidates are tried in the existing preference order. A
            # downloaded candidate whose METADATA is invalid is removed
            # and the next candidate is tried (Phase 3); only when no
            # downloaded candidate validates does the query-only
            # disposition run (after the download attempts, before any
            # mutation). A pure download failure (404/network for every
            # candidate) runs the SAME shared disposition (R72-10): only
            # a proven absent-clean snapshot may fall back (rc 1); a
            # present package is preserved (rc 3) and an unknown snapshot
            # fails closed (rc 3), instead of overlaying an existing
            # package-managed provider with a source build.
            local downloaded=0
            local downloaded_invalid=0
            local candidate=""
            for candidate in "${remote_candidates[@]}"; do
                remote_filename="$candidate"
                tmp_target="${tmp_download_dir}/${remote_filename}"
                download_url="${release_base_url}/${remote_filename}"
                log_info "Downloading prebuilt package: $remote_filename ..."
                downloaded=0
                if command -v curl > /dev/null 2>&1; then
                    if curl -sSL -f -o "$tmp_target" "$download_url" 2> /dev/null && [ -s "$tmp_target" ]; then
                        downloaded=1
                    fi
                elif command -v wget > /dev/null 2>&1; then
                    if wget -q -O "$tmp_target" "$download_url" 2> /dev/null && [ -s "$tmp_target" ]; then
                        downloaded=1
                    fi
                fi
                if [ "$downloaded" != "1" ]; then
                    rm -f "$tmp_target"
                    continue
                fi
                if validate_prebuilt_candidate_metadata "$pkg_type" "$tmp_target"; then
                    log_success "Downloaded prebuilt package: $remote_filename"
                    pkg_file="$tmp_target"
                    break
                fi
                log_error "Downloaded prebuilt candidate $remote_filename rejected on metadata validation; removing it and trying the next candidate"
                downloaded_invalid=1
                rm -f "$tmp_target"
            done

            if [ -z "$pkg_file" ]; then
                if [ "$downloaded_invalid" -eq 1 ]; then
                    local invalid_rc=0
                    invalid_prebuilt_candidate_disposition "$pkg_type" "$tmp_target" || invalid_rc=$?
                    return "$invalid_rc"
                fi
                log_info "Prebuilt package not available from GitHub Releases (HTTP 404 or network unavailable)."
                rm -rf "$tmp_download_dir"
                local download_rc=0
                no_candidate_prebuilt_disposition "$pkg_type" "No prebuilt candidate available (GitHub Releases download)" || download_rc=$?
                return "$download_rc"
            fi
        fi
    fi

    # Snapshot the package-manager state before ANY manager mutation
    # (runtime deps below, then the candidate install). The snapshot is
    # taken lazily via ensure_prebuilt_snapshot: an invalid-candidate
    # disposition may already have taken it (query-only, pre-mutation),
    # otherwise it is taken here, immediately before the dependency
    # install, once the candidate and its pkg_type are known —
    # searching/downloading/validating above performs no manager
    # mutation, so this is still strictly pre-mutation, and a missing
    # candidate keeps its rc-1 (not-available) meaning (those paths
    # return before any snapshot). An unknown snapshot fails closed
    # with rc 3 before anything is mutated.
    local snap_status=0
    ensure_prebuilt_snapshot "$pkg_type" || snap_status=$?
    if [ "$snap_status" -ne 0 ] || [ "$PREBUILT_SNAP_CLASS" = "unknown" ]; then
        PREBUILT_FAILURE_CAUSE="snapshot-unknown"
        PREBUILT_POST_CLASS="$PREBUILT_SNAP_CLASS"
        PREBUILT_POST_EVRA="$PREBUILT_SNAP_EVRA"
        PREBUILT_POST_ARCH="$PREBUILT_SNAP_ARCH"
        log_error "Prebuilt package state snapshot before installation is unknown for libfprint-crfpmoc (query rc=$snap_status); refusing to mutate the package state (rc=3)"
        return 3
    fi
    log_info "Prebuilt package snapshot before installation: ${PREBUILT_SNAP_CLASS} ${PREBUILT_SNAP_EVRA} ${PREBUILT_SNAP_ARCH}"
    # R73-01: capture pre-transaction packages[] ownership now (read-only
    # probes, DRY_RUN-safe), beside the initial snapshot I and before any
    # mutation (runtime deps below). Row 2 uses them for identity
    # CONTINUITY (see the row-2 comment): an already-owned package may
    # refresh its recorded identity on a verified candidate install only
    # when the live package at I and at P still equals the recorded
    # identity; a not-owned pre-existing package must never gain
    # ownership merely by being reinstalled/upgraded, and a stale record
    # whose continuity cannot be proven is revoked outright BEFORE the
    # candidate transaction once P is known (row C below; it would
    # otherwise block the uninstall finalize forever while granting no
    # delete right — and could match the candidate identity again).
    # Corrupt (2) is not ownership and stays fail-safe: record nothing,
    # delete nothing (warn-only in row 2, no pre-revoke attempt).
    local pkg_owned_rc=0 old_identity_out="" old_identity_rc=0
    local old_recorded_evra="" old_recorded_arch="" old_identity_full=0
    manifest_has_package "libfprint-crfpmoc" "fingerprint" || pkg_owned_rc=$?
    old_identity_out="$(manifest_package_identity "libfprint-crfpmoc" "fingerprint")" || old_identity_rc=$?
    if [ "$old_identity_rc" -eq 0 ]; then
        old_recorded_evra="${old_identity_out%%$'\t'*}"
        old_recorded_arch="${old_identity_out#*$'\t'}"
        if [ -n "$old_recorded_evra" ] && [ -n "$old_recorded_arch" ]; then
            old_identity_full=1
        fi
    fi

    # 3. Install runtime dependencies. Explicit rc capture: this function
    # runs in an errexit-suppressed context at the call site, so a bare
    # install_packages call would let execution continue into the package
    # install after a dependency failure (#60). ANY dependency failure is
    # rc 3 unconditionally (R72-06, conservative by design: apt/dnf/
    # zypper/pacman have no separable pre-mutation step, and the source
    # fallback would re-run the same failing dependency transaction). A
    # post-dependency re-query is recorded into the POST globals for
    # guidance text ONLY — an absent or unchanged single-package state
    # never proves the wider transaction left other packages untouched,
    # so the cause is dep-failed and rc-3 guidance must not claim a
    # preserved state (see log_prebuilt_rc3_guidance).
    log_info "Installing runtime dependencies for $DISTRO_FAMILY..."
    read -r -a runtime_deps <<< "$(get_fingerprint_runtime_deps)"
    local deps_rc=0
    install_packages "${runtime_deps[@]}" || deps_rc=$?
    if [ "$deps_rc" -ne 0 ]; then
        query_prebuilt_package_state "$pkg_type" || true
        PREBUILT_POST_CLASS="$PREBUILT_QUERY_CLASS"
        PREBUILT_POST_EVRA="$PREBUILT_QUERY_EVRA"
        PREBUILT_POST_ARCH="$PREBUILT_QUERY_ARCH"
        PREBUILT_FAILURE_CAUSE="dep-failed"
        log_error "Prebuilt install aborted for $DISTRO_FAMILY: runtime dependency installation failed (snapshot ${PREBUILT_SNAP_CLASS} ${PREBUILT_SNAP_EVRA}, post-dependency ${PREBUILT_POST_CLASS} ${PREBUILT_POST_EVRA}); refusing candidate install, source fallback and PAM (rc=3)"
        return 3
    fi

    # 4. Install native package. Dry-run honesty (NEW-6): a DRY_RUN
    # preview only logs what WOULD happen and returns 0 as a preview —
    # it must never read as an install that already happened.
    if [ "${DRY_RUN:-0}" = "1" ]; then
        log_dryrun "Would install prebuilt package ($pkg_type): ${pkg_file##*/} and would verify the installed libfprint-crfpmoc identity"
    else
        # 4a. Pre-candidate snapshot P (R2-P2/R72-05): a fresh query AFTER
        # the dependency transaction succeeds and immediately before the
        # candidate transaction, inside this non-dry section (the DRY_RUN
        # preview branch above never reaches it). The dependency
        # transaction itself may have introduced/changed the custom
        # provider; P is the baseline candidate-applied evidence compares
        # against, while I remains the recorded baseline (rc2 cleanup
        # additionally requires P absent-clean + identity revalidation
        # in the cleanup fn). An unknown P fails closed BEFORE the
        # manager is invoked (cause precand-unknown, POST := P result);
        # ATTEMPTED is set immediately before the manager case so an
        # unsuccessful attempted transaction can never be rc 1.
        local precand_rc=0
        take_pre_candidate_snapshot "$pkg_type" || precand_rc=$?
        if [ "$precand_rc" -eq 2 ] || [ "$PREBUILT_PRECAND_CLASS" = "unknown" ] || [ "${PREBUILT_PRECAND_TAKEN:-0}" != "1" ]; then
            PREBUILT_POST_CLASS="$PREBUILT_PRECAND_CLASS"
            PREBUILT_POST_EVRA="$PREBUILT_PRECAND_EVRA"
            PREBUILT_POST_ARCH="$PREBUILT_PRECAND_ARCH"
            PREBUILT_FAILURE_CAUSE="precand-unknown"
            log_error "Failed to install $pkg_type package $pkg_file: pre-candidate snapshot is unknown after runtime dependencies (precand-unknown; query rc=$precand_rc, snapshot ${PREBUILT_SNAP_CLASS} ${PREBUILT_SNAP_EVRA}, pre-candidate ${PREBUILT_PRECAND_CLASS} ${PREBUILT_PRECAND_EVRA}); refusing to attempt the candidate transaction (rc=3)"
            return 3
        fi
        # R73-01 (re-review 3): ownership continuity is decidable NOW
        # that P is known, and BEFORE any candidate transaction can make
        # a stale identity match again. The classification below uses
        # exactly the post-success Row 2 predicates, computed ONCE here
        # (pkg_ownership_row) and reused there — never re-derived:
        #   A  I absent-clean && P absent-clean (P taken)
        #   Corrupt  pkg_owned_rc==2 || old_identity_rc==2
        #   B  old full identity && I present==old && P present==old
        #   C  old_identity_rc==0 && !A && !B (continuity unproven)
        #   D  otherwise (no old record, package pre-existed)
        # Row C durably revokes the stale record BEFORE the candidate
        # runs: the old post-success-only removal was warn-only on
        # writer failure, so a failed removal left the V1 record alive
        # while the successful candidate made F==V1 again, and a later
        # uninstall would have removed a package whose continuity this
        # very install had already disproven. If the revoke cannot be
        # persisted, refuse the candidate mutation outright (rc 3
        # revoke-failed, POST := P mirroring precand-unknown above:
        # deps already ran, so the rc-1 no-mutation contract would be
        # false here). Rows A/B/D keep their post-success timing.
        # Corrupt keeps warn-only post-success handling with NO
        # pre-revoke attempt: a corrupt probe (rc 2) cannot establish
        # that a removable record exists at all, uninstall already
        # fail-closes while the manifest is corrupt, and a full-body
        # corrupt manifest already failed earlier at seed recording.
        local pkg_live_is_old=0 pkg_row_c_revoked=0 pkg_ownership_row="D"
        case "$PREBUILT_SNAP_CLASS" in present-healthy | present-dirty) ;; *) pkg_live_is_old=-1 ;; esac
        if [ "$pkg_live_is_old" -eq 0 ] && { [ "$PREBUILT_SNAP_EVRA" != "$old_recorded_evra" ] || [ "$PREBUILT_SNAP_ARCH" != "$old_recorded_arch" ]; }; then
            pkg_live_is_old=-1
        fi
        case "$PREBUILT_PRECAND_CLASS" in present-healthy | present-dirty) ;; *) pkg_live_is_old=-1 ;; esac
        if [ "$pkg_live_is_old" -eq 0 ] && { [ "$PREBUILT_PRECAND_EVRA" != "$old_recorded_evra" ] || [ "$PREBUILT_PRECAND_ARCH" != "$old_recorded_arch" ]; }; then
            pkg_live_is_old=-1
        fi
        if [ "$PREBUILT_SNAP_CLASS" = "absent-clean" ] \
            && [ "$PREBUILT_PRECAND_CLASS" = "absent-clean" ] \
            && [ "${PREBUILT_PRECAND_TAKEN:-0}" = "1" ]; then
            pkg_ownership_row="A"
        elif [ "$pkg_owned_rc" -eq 2 ] || [ "$old_identity_rc" -eq 2 ]; then
            pkg_ownership_row="corrupt"
        elif [ "$old_identity_rc" -eq 0 ]; then
            if [ "$old_identity_full" -eq 1 ] && [ "$pkg_live_is_old" -eq 0 ]; then
                pkg_ownership_row="B"
            else
                pkg_ownership_row="C"
            fi
        fi
        if [ "$pkg_ownership_row" = "C" ]; then
            if manifest_remove_package "libfprint-crfpmoc" "fingerprint"; then
                pkg_row_c_revoked=1
                log_warn "Prebuilt candidate not yet installed, but ownership continuity for libfprint-crfpmoc could not be proven (recorded identity '${old_recorded_evra:-}'/'${old_recorded_arch:-}', initial snapshot ${PREBUILT_SNAP_CLASS} ${PREBUILT_SNAP_EVRA}, pre-candidate ${PREBUILT_PRECAND_CLASS} ${PREBUILT_PRECAND_EVRA}); the stale package-ownership record was revoked before the candidate transaction, so the package stays installed with no automatic-removal right (remove it manually via your package manager if desired)."
            else
                PREBUILT_POST_CLASS="$PREBUILT_PRECAND_CLASS"
                PREBUILT_POST_EVRA="$PREBUILT_PRECAND_EVRA"
                PREBUILT_POST_ARCH="$PREBUILT_PRECAND_ARCH"
                PREBUILT_FAILURE_CAUSE="revoke-failed"
                log_error "Failed to install $pkg_type package $pkg_file: ownership continuity for libfprint-crfpmoc could not be proven (recorded identity '${old_recorded_evra:-}'/'${old_recorded_arch:-}', initial snapshot ${PREBUILT_SNAP_CLASS} ${PREBUILT_SNAP_EVRA}, pre-candidate ${PREBUILT_PRECAND_CLASS} ${PREBUILT_PRECAND_EVRA}) and its stale package-ownership record could not be revoked before the candidate transaction (revoke-failed); refusing to attempt the candidate transaction while that record is intact (rc=3). Fix the manifest write access/corruption and retry; no candidate transaction was attempted and the package state is exactly the pre-candidate snapshot."
                return 3
            fi
        fi
        PREBUILT_ATTEMPTED=1
        log_info "Installing package ($pkg_type): $pkg_file..."
        # Capture every manager rc explicitly, run the verified
        # postcondition, re-query the post state, then classify by
        # snapshot/post/desired comparison (see the contract above
        # verify_prebuilt_package_installed). Success (fall through to
        # rc 0) requires manager_final_ok AND verify_ok AND the post state
        # at the desired identity; a failed manager is never masked by a
        # pre-existing matching package (R72-05).
        local manager_final_ok=0 dpkg_rc=0 apt_rc=0 rpm_rc=0 arch_rc=0 postdpkg_rc=0
        case "$pkg_type" in
            deb)
                sudo dpkg -i "$pkg_file" || dpkg_rc=$?
                if [ "$dpkg_rc" -ne 0 ]; then
                    # Post-dpkg observation D (R2-P2/R72-05): query the
                    # immediate post-dpkg state BEFORE apt repair, so a
                    # genuine apt repair (D differs from P, candidate
                    # bytes already unpacked by dpkg) is distinguishable
                    # from an apt no-op over a package the dependency
                    # transaction (or a pre-existing install) supplied.
                    # A failed observation query records class unknown
                    # with empty identity. No query runs when dpkg
                    # succeeds (dpkg rc 0 is itself applied evidence).
                    query_prebuilt_package_state "$pkg_type" || postdpkg_rc=$?
                    PREBUILT_POST_DPKG_CLASS="$PREBUILT_QUERY_CLASS"
                    PREBUILT_POST_DPKG_EVRA="$PREBUILT_QUERY_EVRA"
                    PREBUILT_POST_DPKG_ARCH="$PREBUILT_QUERY_ARCH"
                    if [ "$postdpkg_rc" -eq 2 ]; then
                        PREBUILT_POST_DPKG_CLASS="unknown"
                        PREBUILT_POST_DPKG_EVRA=""
                        PREBUILT_POST_DPKG_ARCH=""
                    fi
                    log_info "dpkg -i failed (rc=$dpkg_rc); attempting dependency repair with apt-get install -f (repair success alone is NOT install proof — the postcondition below decides)..."
                    sudo env DEBIAN_FRONTEND=noninteractive apt-get install -f -y || apt_rc=$?
                    if [ "$apt_rc" -ne 0 ]; then
                        log_warn "apt-get install -f repair also failed (rc=$apt_rc)"
                    fi
                fi
                # Explicit final-ok assignment: dpkg success alone counts;
                # otherwise only a successful apt repair (which ran only
                # because dpkg failed) counts. The verify/classification
                # below (manager_final_ok + verify_ok + applied evidence)
                # decides success; only its row 2 records packages[]
                # ownership (#55) — recording here would claim ownership
                # for installs the classification later rejects.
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
        if [ "$expected_ok" -eq 1 ] && [ "$post_class" = "present-healthy" ] && [ "$post_evra" = "$expected_evra" ] && [ "$post_arch" = "$expected_arch" ]; then
            post_is_desired=1
        fi
        # Triple (class+evra+arch) comparisons against the pre-candidate
        # snapshot P and, for deb with a failed dpkg, the post-dpkg
        # observation D. P was decidable (unknown fails pre-manager), so
        # an unknown D compares unequal to P by class alone; the applied
        # rule below nevertheless requires a decidable D (postdpkg_rc).
        local post_is_precand=0 postdpkg_is_precand=0
        if [ "$post_class" = "$PREBUILT_PRECAND_CLASS" ] && [ "$post_evra" = "$PREBUILT_PRECAND_EVRA" ] && [ "$post_arch" = "$PREBUILT_PRECAND_ARCH" ]; then
            post_is_precand=1
        fi
        if [ "$pkg_type" = "deb" ] && [ "$dpkg_rc" -ne 0 ] && [ "$PREBUILT_POST_DPKG_CLASS" = "$PREBUILT_PRECAND_CLASS" ] && [ "$PREBUILT_POST_DPKG_EVRA" = "$PREBUILT_PRECAND_EVRA" ] && [ "$PREBUILT_POST_DPKG_ARCH" = "$PREBUILT_PRECAND_ARCH" ]; then
            postdpkg_is_precand=1
        fi
        # R72-05: D is the exact candidate only when dpkg left a
        # present (healthy or dirty) package at the expected EVRA/arch.
        # An absent, unknown, or different-identity D proves dpkg did
        # not unpack candidate bytes, whatever apt does afterwards.
        local postdpkg_is_candidate=0
        if [ "$expected_ok" -eq 1 ] && { [ "$PREBUILT_POST_DPKG_CLASS" = "present-healthy" ] || [ "$PREBUILT_POST_DPKG_CLASS" = "present-dirty" ]; } && [ "$PREBUILT_POST_DPKG_EVRA" = "$expected_evra" ] && [ "$PREBUILT_POST_DPKG_ARCH" = "$expected_arch" ]; then
            postdpkg_is_candidate=1
        fi

        # Provenance guard (R2-P2/R72-05): rc 0 must mean the CANDIDATE
        # transaction applied candidate bytes, not merely that the
        # recorded version matches a package the dependency transaction
        # (or a pre-existing install) supplied. Applied evidence compares
        # against the PRE-CANDIDATE snapshot P (taken after deps), not
        # the initial snapshot I:
        #   deb: dpkg rc 0 (always applies candidate bytes, incl.
        #        same-EVR reinstall), OR apt_rc 0 with a decidable
        #        post-dpkg observation D that differs from P, is itself
        #        the exact candidate (present-healthy/dirty at the
        #        expected EVRA/arch, so dpkg unpacked candidate bytes),
        #        and a final state at the desired identity (genuine apt
        #        repair of dpkg-unpacked candidate bytes). An unknown
        #        D, or a D that is absent or a different identity, is
        #        never applied evidence (R72-05).
        #   rpm: final state differs from P (dnf/zypper already-installed
        #        skips and dependency-supplied packages compare equal).
        #   arch: pacman -U rc 0 (pacman -U reinstalls the same version
        #        by design, so rc 0 itself is the applied evidence).
        local manager_applied=0
        case "$pkg_type" in
            deb)
                if [ "$dpkg_rc" -eq 0 ]; then
                    manager_applied=1
                elif [ "$apt_rc" -eq 0 ] && [ "$postdpkg_rc" -ne 2 ] && [ "$postdpkg_is_precand" -eq 0 ] && [ "$postdpkg_is_candidate" -eq 1 ] && [ "$post_is_desired" -eq 1 ]; then
                    manager_applied=1
                fi
                ;;
            rpm)
                if [ "$post_is_precand" -eq 0 ]; then
                    manager_applied=1
                fi
                ;;
            arch)
                if [ "$arch_rc" -eq 0 ]; then
                    manager_applied=1
                # (packages[] ownership is recorded only in the row-2
                # classification success branch below, #55.)
                fi
                ;;
        esac

        # Classification (first match wins; M = manager_final_ok,
        # I = initial snapshot, P = pre-candidate snapshot, D = deb
        # post-dpkg observation, F = final post state; rows 0 (deps) and
        # 0b (precand-unknown) are handled before the manager runs):
        #   1 F unknown (post query rc 2)                    -> rc 3
        #   2 M && verify_ok && F==desired && applied       -> rc 0 (+manifest)
        #   3 F==desired && (!M || !applied)                -> rc 3 identity-not-applied
        #   4 F==desired && !verify_ok                      -> rc 3 flap
        #   5 ATTEMPTED && F absent-clean                   -> rc 3 attempted-absent (direct, no cleanup)
        #   6 F==P && F!=desired && I present && F==I       -> rc 3 preserved
        #   7 F==P && F!=desired && !(I present && F==I)    -> rc 3 changed-by-deps
        #   8 I present && F!=I && F not absent-clean       -> rc 3 changed (manual)
        #   9 I absent-clean && P not absent-clean && F!=P &&
        #     F not absent-clean && F!=desired              -> rc 3 dep-introduced-changed (manual)
        #  10 I absent-clean && P absent-clean && F!=I && F!=P &&
        #     F not absent-clean && F!=desired              -> rc 2 cleanup-eligible
        #  11 else                                           -> rc 3 manual
        # Classification NEVER returns rc 1 (see the contract above).
        # R73-06: deb config-files-only is not absent-clean for any row;
        # an unchanged config remnant lands in row 6/11 (rc 3 preserved/
        # manual) and a post-attempt config remnant from a clean slate
        # lands in row 10 (rc 2, cleanup then no-ops on the fresh query).
        if [ "$post_rc" -eq 2 ]; then
            log_error "Failed to install $pkg_type package $pkg_file: post-install libfprint-crfpmoc state query is unknown (snapshot ${PREBUILT_SNAP_CLASS} ${PREBUILT_SNAP_EVRA}); refusing to claim success (rc=3)"
            return 3
        elif [ "$manager_final_ok" -eq 1 ] && [ "$verify_ok" -eq 1 ] && [ "$post_is_desired" -eq 1 ] && [ "$manager_applied" -eq 1 ]; then
            # Real packages[] ownership (#55), replacing the old
            # "package:libfprint-crfpmoc" pseudo-record that
            # manifest_add_entry used to silently discard.
            # R73-01 acquisition + continuity gate (F==desired is the
            # row precondition; I = initial snapshot beside which the
            # old record probe was taken, P = pre-candidate snapshot):
            #   A New acquisition: I AND P both absent-clean (P taken)
            #     => the candidate introduced the package; record it
            #     via manifest_add_package(F), regardless of any stale
            #     record (the writer refreshes a matched entry).
            #   B Continuity refresh: the old record carries a FULL
            #     identity and I present with evra/arch == old AND P
            #     present == old => ownership continuity is proven;
            #     refresh the record to F via the same writer.
            #   C Continuity unproven: an old record exists but A/B do
            #     not hold (legacy/partial old identity, I!=old, P!=old)
            #     => the record was already REVOKED before the candidate
            #     transaction (see the pre-candidate classification above;
            #     a failed revoke refuses the transaction with rc 3, so
            #     this branch never retries a doomed removal): removal
            #     reaches the stable no-record fixed point and the
            #     candidate stays installed with no delete right;
            #     warn-only, install and PAM still succeed (rc 0).
            #   D No old record and I/P present => the pre-existing
            #     package gains NO delete right: warn-only, as before.
            #   Corrupt old identity (probe rc2): warn-only — record
            #     nothing, delete nothing (a corrupt manifest is left
            #     exactly as found for manual recovery; no pre-revoke
            #     was attempted either — see above).
            # The A/B/C/D/corrupt classification is pkg_ownership_row,
            # computed once before the candidate transaction with these
            # same predicates and reused here unchanged.
            # Recording failures on the A/B paths are likewise
            # warn-only: the classification already proved the candidate
            # bytes were applied, so PAM must not be denied over a
            # manifest write.
            if [ "${pkg_ownership_row:-D}" = "A" ]; then
                # A: new acquisition (candidate introduced the package).
                # An add failure leaving a stale record that happens to
                # match F is legitimate, not a continuity wash: I and P
                # both absent-clean proved THIS lifecycle introduced the
                # instance, so the delete right matches provenance.
                if ! manifest_add_package "libfprint-crfpmoc" "fingerprint" "$post_evra" "$post_arch"; then
                    log_warn "Prebuilt package installed and verified, but recording its package ownership in the manifest failed; uninstall will leave this package in place."
                fi
            elif [ "${pkg_ownership_row:-D}" = "corrupt" ]; then
                log_warn "Prebuilt package installed and verified, but the existing libfprint-crfpmoc package-ownership record could not be read (corrupt manifest?); no ownership record was added or removed, so uninstall will leave this package in place (inspect/repair the manifest manually if desired)."
            elif [ "${pkg_ownership_row:-D}" = "B" ]; then
                # B: proven continuity — refresh the record to F. An add
                # failure leaves the OLD record untouched, which is safe:
                # uninstall removes only on an exact live==old match, and
                # B proved I==P==old, so a still-old package carries
                # proven continuity while any different live identity
                # fails closed (retain, zero removal).
                if ! manifest_add_package "libfprint-crfpmoc" "fingerprint" "$post_evra" "$post_arch"; then
                    log_warn "Prebuilt package installed and verified, but recording its package ownership in the manifest failed; uninstall will leave this package in place."
                fi
            elif [ "${pkg_ownership_row:-D}" = "C" ]; then
                # C: continuity unproven — the stale record was revoked
                # before the candidate transaction and warned about
                # there (pkg_row_c_revoked); do NOT call
                # manifest_remove_package a second time here.
                if [ "${pkg_row_c_revoked:-0}" -ne 1 ]; then
                    # Defensive fallback only (unreachable on the
                    # non-dry flow above, where C is pre-revoked or the
                    # function already returned rc 3): keep the old
                    # warn-only removal attempt rather than silently
                    # retaining a disproven record.
                    if manifest_remove_package "libfprint-crfpmoc" "fingerprint"; then
                        log_warn "Prebuilt package installed and verified, but ownership continuity for libfprint-crfpmoc could not be proven (recorded identity '${old_recorded_evra:-}'/'${old_recorded_arch:-}', initial snapshot ${PREBUILT_SNAP_CLASS} ${PREBUILT_SNAP_EVRA}, pre-candidate ${PREBUILT_PRECAND_CLASS} ${PREBUILT_PRECAND_EVRA}); the stale package-ownership record was removed and the package stays installed with no automatic-removal right (remove it manually via your package manager if desired)."
                    else
                        log_warn "Prebuilt package installed and verified, but ownership continuity for libfprint-crfpmoc could not be proven (recorded identity '${old_recorded_evra:-}'/'${old_recorded_arch:-}', initial snapshot ${PREBUILT_SNAP_CLASS} ${PREBUILT_SNAP_EVRA}, pre-candidate ${PREBUILT_PRECAND_CLASS} ${PREBUILT_PRECAND_EVRA}) and its stale package-ownership record could not be removed; the package stays installed and uninstall will leave it in place (remove it and the stale record manually if desired)."
                    fi
                fi
            else
                # D: no record, package pre-existed — no delete right.
                log_warn "Prebuilt package installed and verified, but libfprint-crfpmoc was already present before the candidate transaction (initial snapshot ${PREBUILT_SNAP_CLASS} ${PREBUILT_SNAP_EVRA}, pre-candidate ${PREBUILT_PRECAND_CLASS} ${PREBUILT_PRECAND_EVRA}); no package-ownership record was added, so uninstall will leave this package in place (remove it manually via your package manager if desired)."
            fi
        elif [ "$post_is_desired" -eq 1 ] && { [ "$manager_final_ok" -ne 1 ] || [ "$manager_applied" -ne 1 ]; }; then
            log_error "Failed to install $pkg_type package $pkg_file: libfprint-crfpmoc already recorded at desired version $expected_evra but candidate not confirmed installed (the attempted transaction does not prove candidate bytes were applied — manager success may reflect a pre-existing or dependency-transaction package, and for deb an unknown post-dpkg observation or a post-dpkg state that is not the exact candidate proves nothing either); not claiming success (rc=3)"
            return 3
        elif [ "$post_is_desired" -eq 1 ] && [ "$verify_ok" -ne 1 ]; then
            # Query-flap guard: the postcondition read failed transiently
            # but the post-install query shows the desired healthy
            # package. Reads are inconsistent — fail closed with rc 3 so
            # the snapshot/rc2 branches (and cleanup) can never remove a
            # genuinely installed desired package.
            log_error "Failed to install $pkg_type package $pkg_file: inconsistent libfprint-crfpmoc package-state reads (postcondition failed but post-install query shows desired version $expected_evra); refusing to claim success or remove the package (rc=3)"
            return 3
        elif [ "${PREBUILT_ATTEMPTED:-0}" -eq 1 ] && [ "$post_class" = "absent-clean" ]; then
            # Row 5: the candidate transaction WAS attempted (dpkg/apt,
            # dnf/zypper or pacman -U ran) and the final state is
            # absent-clean. Final absence alone proves nothing about the
            # wider transaction (conflicts replaced/removed, maintainer
            # scripts ran, repair may have removed other packages), so
            # this is a direct rc 3 with manual-inspection guidance —
            # never rc 1, and no cleanup call (already absent; a removal
            # would only pretend health was restored).
            PREBUILT_FAILURE_CAUSE="attempted-absent"
            log_error "Failed to install $pkg_type package $pkg_file: the candidate transaction was attempted but libfprint-crfpmoc is now absent-clean (snapshot ${PREBUILT_SNAP_CLASS} ${PREBUILT_SNAP_EVRA}, pre-candidate ${PREBUILT_PRECAND_CLASS} ${PREBUILT_PRECAND_EVRA}, post ${post_class} ${post_evra}); wider package-manager transaction health is unproven — refusing source fallback or PAM, inspect the package-manager state manually before retrying (rc=3)"
            return 3
        elif [ "$post_is_precand" -eq 1 ] && [ "$post_is_desired" -ne 1 ] && [ "$PREBUILT_SNAP_CLASS" != "absent-clean" ] && [ "$post_is_snapshot" -eq 1 ]; then
            case "$PREBUILT_SNAP_CLASS" in
                present-healthy)
                    log_error "Failed to install $pkg_type package $pkg_file: previous libfprint-crfpmoc version $PREBUILT_SNAP_EVRA preserved intact (unchanged healthy snapshot); candidate not installed and no removal will be attempted (rc=3)"
                    return 3
                    ;;
                present-dirty)
                    log_error "Failed to install $pkg_type package $pkg_file: previous libfprint-crfpmoc state ($PREBUILT_SNAP_EVRA) preserved unchanged (dirty snapshot); candidate not installed and no removal will be attempted (rc=3)"
                    return 3
                    ;;
                *)
                    log_error "Failed to install $pkg_type package $pkg_file: package state unchanged from snapshot ${PREBUILT_SNAP_CLASS}; refusing to claim success (rc=3)"
                    return 3
                    ;;
            esac
        elif [ "$post_is_precand" -eq 1 ] && [ "$post_is_desired" -ne 1 ]; then
            if [ "$PREBUILT_SNAP_CLASS" != "absent-clean" ]; then
                log_error "Failed to install $pkg_type package $pkg_file: libfprint-crfpmoc was ${PREBUILT_SNAP_CLASS} ${PREBUILT_SNAP_EVRA} initially but the runtime dependency transaction changed it before the candidate attempt (pre-candidate ${PREBUILT_PRECAND_CLASS} ${PREBUILT_PRECAND_EVRA}) and the candidate left that state unchanged (post ${post_class} ${post_evra}) — previous version is NOT intact; manual recovery required, no automatic removal (rc=3)"
            else
                log_error "Failed to install $pkg_type package $pkg_file: libfprint-crfpmoc was absent-clean initially but the runtime dependency transaction introduced ${PREBUILT_PRECAND_CLASS} ${PREBUILT_PRECAND_EVRA} before the candidate attempt and the candidate left that state unchanged (post ${post_class} ${post_evra}); manual recovery required, no automatic removal (rc=3)"
            fi
            return 3
        elif [ "$PREBUILT_SNAP_CLASS" != "absent-clean" ] && [ "$post_is_snapshot" -ne 1 ] && [ "$post_class" != "absent-clean" ]; then
            log_error "Failed to install $pkg_type package $pkg_file: libfprint-crfpmoc state changed from snapshot (${PREBUILT_SNAP_CLASS} $PREBUILT_SNAP_EVRA) to ${post_class} ${post_evra}; manual recovery required, no automatic removal (rc=3)"
            return 3
        elif [ "$PREBUILT_SNAP_CLASS" = "absent-clean" ] && [ "$PREBUILT_PRECAND_CLASS" != "absent-clean" ] && [ "$post_is_precand" -ne 1 ] && [ "$post_class" != "absent-clean" ] && [ "$post_is_desired" -ne 1 ]; then
            # Row 9 (R72-15 Layer A): the dependency transaction
            # introduced a package (P not absent-clean) and the
            # candidate transaction changed it again, so the partial
            # state is NOT demonstrably candidate-introduced and must
            # never be removed by the snapshot-gated cleanup (which
            # requires I and P both absent-clean and, at cleanup
            # time, a fresh query still equal to the recorded
            # failed outcome F). An unknown P already
            # failed closed with rc 3 before the manager ran.
            log_error "Failed to install $pkg_type package $pkg_file: libfprint-crfpmoc was absent-clean initially but the runtime dependency transaction introduced ${PREBUILT_PRECAND_CLASS} ${PREBUILT_PRECAND_EVRA} before the candidate attempt and the candidate transaction changed it (post ${post_class} ${post_evra}); the partial state is not demonstrably candidate-introduced — manual recovery required, no automatic removal (rc=3)"
            return 3
        elif [ "$PREBUILT_SNAP_CLASS" = "absent-clean" ] && [ "$PREBUILT_PRECAND_CLASS" = "absent-clean" ] && [ "$post_is_snapshot" -ne 1 ] && [ "$post_is_precand" -ne 1 ] && [ "$post_class" != "absent-clean" ] && [ "$post_is_desired" -ne 1 ]; then
            log_error "Failed to install $pkg_type package $pkg_file: libfprint-crfpmoc is not recorded installed at the candidate version and a new partial state was introduced (post ${post_class} ${post_evra} differs from both absent-clean snapshots); partial mutation (rc=2)"
            return 2
        else
            log_error "Failed to install $pkg_type package $pkg_file: libfprint-crfpmoc state could not be classified safely (snapshot ${PREBUILT_SNAP_CLASS} ${PREBUILT_SNAP_EVRA}, pre-candidate ${PREBUILT_PRECAND_CLASS} ${PREBUILT_PRECAND_EVRA}, post ${post_class} ${post_evra}); manual recovery required, no automatic removal or fallback (rc=3)"
            return 3
        fi

        if [ -n "${tmp_download_dir:-}" ] && [ -d "$tmp_download_dir" ]; then
            rm -rf "$tmp_download_dir"
        fi
    fi

    return 0
}

# --- #56 /usr/local conflict handling (Phase 2, R72-02/03/07/08) ----------
# Global (current-shell) enumeration: callers reset by calling
# enumerate_local_libfprint_conflicts, which rebuilds
# LOCAL_LIBFPRINT_CONFLICTS in the CURRENT shell. No process substitution,
# pipeline or other subshell may carry this data: a newline-delimited
# protocol loses path identity for filenames containing newline bytes
# (R72-07), so paths travel as Bash array elements only.
LOCAL_LIBFPRINT_CONFLICTS=()
CONFLICT_PARENT_REAL=""
CONFLICT_PARENT_ERROR=""
CONFLICT_VALIDATION_REASON=""
CONFLICT_IDENTITY=""
CONFLICT_CONTENT_IDENTITY=""
LOCAL_CONFLICT_DRY_PREVIEW_LOGGED=0
FP_SOURCE_TEMP_DIR=""

# Restore-or-clean the mktemp build tree recorded in FP_SOURCE_TEMP_DIR.
# Installed as a RETURN trap by install_fp_from_source only when it created
# the tree itself (is_temp_dir=1); clears itself so it cannot refire for a
# caller function, and is a no-op after the success-path rm (idempotent).
_install_fp_source_temp_cleanup() {
    trap - RETURN
    if [ -n "${FP_SOURCE_TEMP_DIR:-}" ] && [ -d "$FP_SOURCE_TEMP_DIR" ]; then
        case "$(basename -- "$FP_SOURCE_TEMP_DIR")" in
            crfpmoc-build-*)
                rm -rf -- "$FP_SOURCE_TEMP_DIR"
                ;;
            *)
                log_warn "Refusing to remove unexpected temporary build path '$FP_SOURCE_TEMP_DIR' (not a crfpmoc-build-* mktemp dir)"
                ;;
        esac
    fi
    FP_SOURCE_TEMP_DIR=""
    return 0
}

# Populate LOCAL_LIBFPRINT_CONFLICTS in discovery order with the
# pre-existing /usr/local libfprint artifacts a source install would
# conflict with (#56): libraries + soname symlinks, pkgconfig,
# GIR/typelib, and the headers directory in multiarch and flat layouts.
# An unmatched glob stays literal
# and is filtered out by the existence test; a dangling symlink still
# counts (-e or -L). Candidates are NOT filtered for control characters
# here: preflight must see (and refuse) them, never silently drop or
# split them.
enumerate_local_libfprint_conflicts() {
    LOCAL_LIBFPRINT_CONFLICTS=()
    local candidate
    for candidate in \
        /usr/local/lib/*/libfprint-2.so* \
        /usr/local/lib/libfprint-2.so* \
        /usr/local/lib64/libfprint-2.so* \
        /usr/local/lib/*/pkgconfig/libfprint-2.pc \
        /usr/local/lib/pkgconfig/libfprint-2.pc \
        /usr/local/lib64/pkgconfig/libfprint-2.pc \
        /usr/local/lib/*/girepository-1.0/FPrint-2.0.typelib \
        /usr/local/lib/girepository-1.0/FPrint-2.0.typelib \
        /usr/local/lib64/girepository-1.0/FPrint-2.0.typelib \
        /usr/local/share/gir-1.0/FPrint-2.0.gir \
        /usr/local/include/libfprint-2; do
        if [ ! -e "$candidate" ] && [ ! -L "$candidate" ]; then
            continue
        fi
        case "$candidate" in
            /usr/local/*) ;;
            *) continue ;;
        esac
        # Keep every spelling for validation, including bind mounts.
        LOCAL_LIBFPRINT_CONFLICTS+=("$candidate")
    done
    return 0
}

# Canonical parent containment: resolve ONLY the dirname with
# `realpath -e` (the leaf itself is never resolved for this check, so a
# leaf symlink is judged by the leaf policy below, not here). Fail closed
# when realpath is missing/fails or the result is not a directory.
# Sets CONFLICT_PARENT_REAL / CONFLICT_PARENT_ERROR. The literal
# /usr/local prefix is required (R72-03): the test harness rewrites it
# into its sandbox, and a symlinked intermediate directory escaping
# /usr/local must make the real parent fall outside it.
canonical_conflict_parent() {
    # $1 = candidate path
    local candidate="$1" parent_dir="" real_parent=""
    CONFLICT_PARENT_REAL=""
    CONFLICT_PARENT_ERROR=""
    if ! command -v realpath > /dev/null 2>&1; then
        CONFLICT_PARENT_ERROR="realpath is unavailable"
        return 1
    fi
    parent_dir="$(dirname -- "$candidate")"
    # A symlink target may end in a newline even when the input path
    # does not. Command substitution would silently merge distinct parents.
    if ! IFS= read -r -d '' real_parent < <(realpath -e -z -- "$parent_dir" 2> /dev/null); then
        CONFLICT_PARENT_ERROR="realpath -e failed for parent $parent_dir"
        return 1
    fi
    if [[ "$real_parent" == *[[:cntrl:]]* ]]; then
        CONFLICT_PARENT_ERROR="canonical parent contains control characters"
        return 1
    fi
    if [ ! -d "$real_parent" ]; then
        CONFLICT_PARENT_ERROR="canonical parent is not a directory: $real_parent"
        return 1
    fi
    CONFLICT_PARENT_REAL="$real_parent"
    case "$real_parent" in
        /usr/local | /usr/local/*)
            return 0
            ;;
        *)
            CONFLICT_PARENT_ERROR="canonical parent $real_parent escapes /usr/local"
            return 1
            ;;
    esac
}

# Leaf-symlink policy: $1 (already `realpath -m`-resolved) must lie under
# the rollback allowed prefixes (literal prefix or fnmatch glob). This
# installer policy is deliberately stricter than lib rollback, which
# now treats a final-component link by its parent and restores the link
# entry itself, so it would restore even a link resolving outside the
# prefixes. The installer instead refuses rather than `rm -rf` a link
# whose target it did not audit — refuse it up front (R72-03 leaf case).
conflict_leaf_within_allowed_prefixes() {
    local resolved="$1" prefix=""
    local allowed_prefixes="${CROS_ENABLEMENT_ALLOWED_PREFIXES:-/etc/ /usr/ /lib/ /lib64/ /opt/ /var/lib/fprint/}"
    # Word splitting of the space-separated prefix list is intentional.
    # shellcheck disable=SC2086
    for prefix in $allowed_prefixes; do
        case "$resolved" in
            "$prefix"*)
                return 0
                ;;
        esac
        # Glob-style prefixes (rollback uses fnmatch): unquoted pattern.
        # shellcheck disable=SC2254
        case "$resolved" in
            $prefix)
                return 0
                ;;
        esac
    done
    return 1
}

# TOCTOU identity (R72-12): GNU stat without -L reports the leaf's OWN
# inode/type (a symlink's identity is the link itself, never followed),
# so swapping the file, or replacing a symlink with a regular file /
# vice versa - changes this string. The leaf line is
# dev:inode:modehex:size:mtime (the sole stat format for the leaf,
# shared by capture and revalidation through this one helper).
# Content is included so a same-size, same-inode in-place rewrite is
# also detected: a regular file appends its sha256, a symlink appends
# the sha256 of its readlink target string, and a directory appends a
# recursive manifest (one line per entry: quoted relpath, type,
# modehex, size, mtime, content hash / link-target hash / "-").
# Honesty note: hashes and the manifest detect changes between the
# capture point and the final check. The final check and the
# subsequent `sudo rm` are separate pathname operations - no
# atomicity is claimed against a writer (or a parent swap) racing in
# the remaining window; canonical-parent containment is the mitigation
# for the parent-swap part of that window, not a proof of atomicity.
# Every failure (stat/hash/find/sort, a special top-level type, an
# unknown descendant type) fails closed: the caller aborts before
# removing that candidate. Sets CONFLICT_IDENTITY.
#
# capture_conflict_identity_content is the content-only variant used
# for the torn-backup-copy compare (regular: "file:<sha256>", symlink:
# "link:<hash>", directory: sorted "<rel>\t<type>\t<hash>" lines with
# no stat fields). It sets CONFLICT_CONTENT_IDENTITY. Both entry
# points share _capture_conflict_identity_mode so formats cannot drift.
_conflict_identity_file_sha256() {
    # $1 = regular file path. Print the hex digest only; rc 1 on failure.
    local path="$1" out="" hex=""
    if ! command -v sha256sum > /dev/null 2>&1; then
        return 1
    fi
    if ! out="$(sha256sum -- "$path" 2> /dev/null)"; then
        return 1
    fi
    # GNU sha256sum prepends a backslash when the filename needs quoting.
    case "$out" in
        \\*) out="${out#\\}" ;;
    esac
    hex="${out%% *}"
    [ -n "$hex" ] || return 1
    printf '%s' "$hex"
}

_conflict_identity_link_sha256() {
    # $1 = symlink path. Print the sha256 of the readlink target string
    # (the link is never followed); rc 1 on any failure.
    local path="$1" target="" out="" hex=""
    if ! command -v sha256sum > /dev/null 2>&1; then
        return 1
    fi
    if ! target="$(readlink -- "$path" 2> /dev/null)"; then
        return 1
    fi
    if ! out="$(printf '%s' "$target" | sha256sum 2> /dev/null)"; then
        return 1
    fi
    hex="${out%% *}"
    [ -n "$hex" ] || return 1
    printf '%s' "$hex"
}

_capture_conflict_identity_mode() {
    # $1 = candidate path, $2 = full|content. Branch order -L, -f, -d
    # mirrors validate_local_libfprint_conflict. Rc 1 on any failure or
    # on a special (non-regular/non-symlink/non-directory) candidate.
    local candidate="$1" mode="$2"
    local leaf="" hex="" result="" manifest="" line=""
    local entry="" rel="" quoted_rel="" entry_type="" entry_hash=""
    local entry_mode="" entry_size="" entry_mtime="" entry_stat="" prefix=""
    local -a entries=()
    local find_list="" find_sorted=""
    CONFLICT_IDENTITY=""
    CONFLICT_CONTENT_IDENTITY=""
    # Normalize a trailing slash so find output prefixes strip cleanly.
    while [ "${#candidate}" -gt 1 ]; do
        case "$candidate" in
            */) candidate="${candidate%/}" ;;
            *) break ;;
        esac
    done
    # Single leaf stat format, computed once here for full mode and
    # reused by every branch below (capture and revalidation alike).
    if [ "$mode" = "full" ]; then
        if ! leaf="$(stat -c '%d:%i:%f:%s:%y' -- "$candidate" 2> /dev/null)" || [ -z "$leaf" ]; then
            return 1
        fi
    fi
    if [ -L "$candidate" ]; then
        if ! hex="$(_conflict_identity_link_sha256 "$candidate")" || [ -z "$hex" ]; then
            return 1
        fi
        if [ "$mode" = "full" ]; then
            result="${leaf}"$'\n'"link:${hex}"
        else
            result="link:${hex}"
        fi
    elif [ -f "$candidate" ]; then
        if ! hex="$(_conflict_identity_file_sha256 "$candidate")" || [ -z "$hex" ]; then
            return 1
        fi
        if [ "$mode" = "full" ]; then
            result="${leaf}"$'\n'"sha256:${hex}"
        else
            result="file:${hex}"
        fi
    elif [ -d "$candidate" ]; then
        if ! find_list="$(mktemp 2> /dev/null)" || [ -z "$find_list" ]; then
            return 1
        fi
        if ! find_sorted="$(mktemp 2> /dev/null)" || [ -z "$find_sorted" ]; then
            rm -f -- "$find_list"
            return 1
        fi
        if ! find "$candidate" -print0 > "$find_list" 2> /dev/null; then
            rm -f -- "$find_list" "$find_sorted"
            return 1
        fi
        if ! LC_ALL=C sort -z -- "$find_list" > "$find_sorted"; then
            rm -f -- "$find_list" "$find_sorted"
            return 1
        fi
        mapfile -d '' entries < "$find_sorted"
        rm -f -- "$find_list" "$find_sorted"
        if [ "${#entries[@]}" -eq 0 ]; then
            return 1
        fi
        prefix="${candidate}/"
        for entry in "${entries[@]}"; do
            if [ "$entry" = "$candidate" ]; then
                rel="."
            else
                rel="${entry#"$prefix"}"
                if [ "$rel" = "$entry" ]; then
                    return 1
                fi
            fi
            if ! quoted_rel="$(printf '%q' "$rel")"; then
                return 1
            fi
            entry_type=""
            entry_hash=""
            if [ -L "$entry" ]; then
                entry_type="l"
                if ! entry_hash="$(_conflict_identity_link_sha256 "$entry")" || [ -z "$entry_hash" ]; then
                    return 1
                fi
            elif [ -d "$entry" ]; then
                entry_type="d"
                entry_hash="-"
            elif [ -f "$entry" ]; then
                entry_type="f"
                if ! entry_hash="$(_conflict_identity_file_sha256 "$entry")" || [ -z "$entry_hash" ]; then
                    return 1
                fi
            else
                return 1
            fi
            if [ "$mode" = "full" ]; then
                if ! entry_stat="$(stat -c '%f %s %y' -- "$entry" 2> /dev/null)" || [ -z "$entry_stat" ]; then
                    return 1
                fi
                read -r entry_mode entry_size entry_mtime <<< "$entry_stat"
                if [ -z "${entry_mode:-}" ] || [ -z "${entry_size:-}" ] || [ -z "${entry_mtime:-}" ]; then
                    return 1
                fi
                line="$(printf '%s\t%s\t%s\t%s\t%s\t%s' "$quoted_rel" "$entry_type" "$entry_mode" "$entry_size" "$entry_mtime" "$entry_hash")"
            else
                line="$(printf '%s\t%s\t%s' "$quoted_rel" "$entry_type" "$entry_hash")"
            fi
            if [ -n "$manifest" ]; then
                manifest="${manifest}"$'\n'"${line}"
            else
                manifest="$line"
            fi
        done
        [ -n "$manifest" ] || return 1
        if [ "$mode" = "full" ]; then
            result="${leaf}"$'\n'"${manifest}"
        else
            result="$manifest"
        fi
    else
        return 1
    fi
    [ -n "$result" ] || return 1
    if [ "$mode" = "full" ]; then
        CONFLICT_IDENTITY="$result"
    else
        CONFLICT_CONTENT_IDENTITY="$result"
    fi
    return 0
}

capture_conflict_identity() {
    # $1 = candidate path. Sets CONFLICT_IDENTITY (full mode).
    _capture_conflict_identity_mode "$1" full
}

capture_conflict_identity_content() {
    # $1 = candidate path. Sets CONFLICT_CONTENT_IDENTITY (content-only).
    _capture_conflict_identity_mode "$1" content
}

# R72-13 mount-boundary check for one candidate ($1). Refuses (rc 1,
# CONFLICT_VALIDATION_REASON set) if any mountinfo mountpoint is the
# candidate itself (exit 4: any root/device/bind -- `rm -rf` on a
# mountpoint root deletes its contents before EBUSY) or lies strictly
# inside it (exit 3: nested mountpoint). Ancestor and unrelated
# mountpoints are allowed. Symlink candidates return 0 at once: rm
# unlinks the link itself and never traverses its target. Fails
# closed (rc 1) when python3/realpath is unavailable, realpath fails,
# mountinfo is unreadable (exit 2) or malformed/empty (exit 5). The
# mountinfo path is the literal /proc/self/mountinfo; there is no
# environment override. Applies to file and directory candidates.
conflict_mount_boundary_check() {
    # $1 = candidate path
    local candidate="$1" candidate_real="" mountinfo_file="" mount_rc=0 kind="candidate"
    CONFLICT_VALIDATION_REASON=""
    if [ -L "$candidate" ]; then
        return 0
    fi
    if [ -d "$candidate" ]; then
        kind="directory"
    fi
    if ! command -v python3 > /dev/null 2>&1; then
        log_error "Cannot verify mount boundaries for $kind $candidate (python3 unavailable); refusing to remove it"
        CONFLICT_VALIDATION_REASON="python3 unavailable to verify mount boundaries for $kind $candidate; refusing to remove it"
        return 1
    fi
    if ! command -v realpath > /dev/null 2>&1; then
        CONFLICT_VALIDATION_REASON="realpath is unavailable to verify mount boundaries for $kind $candidate; refusing to remove it"
        return 1
    fi
    if ! candidate_real="$(realpath -- "$candidate" 2> /dev/null)" || [ -z "$candidate_real" ]; then
        CONFLICT_VALIDATION_REASON="cannot resolve $kind $candidate (realpath failed) to verify mount boundaries; refusing to remove it"
        return 1
    fi
    mountinfo_file="/proc/self/mountinfo"
    python3 - "$mountinfo_file" "$candidate_real" << 'PY' || mount_rc=$?
import os, re, sys
mountinfo, candidate = sys.argv[1:3]
def decode(value):
    return re.sub(r"\\([0-7]{3})", lambda m: chr(int(m.group(1), 8)), value)
try:
    fh = open(mountinfo)
except Exception:
    sys.exit(2)
candidate_norm = os.path.normpath(candidate)
inside_prefix = candidate_norm.rstrip("/") + "/"
line_count = 0
with fh:
    for raw in fh:
        line_count += 1
        line = raw.strip()
        fields = line.split()
        if "-" not in fields:
            sys.exit(5)
        sep = fields.index("-")
        if sep < 5:
            sys.exit(5)
        mountpoint = os.path.normpath(decode(fields[4]))
        if mountpoint == candidate_norm:
            sys.exit(4)
        if mountpoint.startswith(inside_prefix):
            sys.exit(3)
# An empty mountinfo is malformed: refuse rather than allow.
if line_count == 0:
    sys.exit(5)
sys.exit(0)
PY
    case "$mount_rc" in
        0) ;;
        3)
            CONFLICT_VALIDATION_REASON="$kind $candidate contains a nested mountpoint (mountinfo mount boundary); refusing to remove it"
            return 1
            ;;
        4)
            CONFLICT_VALIDATION_REASON="$kind $candidate is itself a mountpoint (mountinfo mount boundary); refusing to remove it"
            return 1
            ;;
        5)
            CONFLICT_VALIDATION_REASON="malformed mountinfo while verifying mount boundaries for $kind $candidate; refusing to remove it"
            return 1
            ;;
        2)
            CONFLICT_VALIDATION_REASON="cannot read mountinfo ($mountinfo_file) to verify mount boundaries for $kind $candidate; refusing to remove it"
            return 1
            ;;
        *)
            CONFLICT_VALIDATION_REASON="mount boundary check for $kind $candidate failed (mountinfo helper exited $mount_rc); refusing to remove it"
            return 1
            ;;
    esac
    return 0
}

# Read-only validation of one enumerated candidate. On failure sets
# CONFLICT_VALIDATION_REASON and returns 1. Checks, in order: absolute
# under literal /usr/local, lexists, no newline/CR/control bytes,
# special-file allowlist (regular|symlink|directory only), directory
# descendant checks (any descendant st_dev != top dir st_dev, any
# descendant that is not a regular file/directory/symlink), the
# mount-boundary check (any mountpoint at-or-inside a file or
# directory candidate refused regardless of root/device/bind;
# symlinks exempt — R72-13), canonical parent containment, and the
# leaf-symlink allowed-prefix policy. Performs no writes.
validate_local_libfprint_conflict() {
    # $1 = candidate path
    local candidate="$1" top_dev="" desc_dev="" desc_devs="" resolved_link=""
    local unsupported_desc="" unsupported_first=""
    CONFLICT_VALIDATION_REASON=""
    case "$candidate" in
        /usr/local/*) ;;
        *)
            CONFLICT_VALIDATION_REASON="candidate is not an absolute path under /usr/local: $candidate"
            return 1
            ;;
    esac
    if [ ! -e "$candidate" ] && [ ! -L "$candidate" ]; then
        CONFLICT_VALIDATION_REASON="candidate no longer exists: $candidate"
        return 1
    fi
    # [[ == *[[:cntrl:]]* ]] covers newline, CR, tab and other control
    # bytes without a subshell; such a path must be refused before any
    # mutation rather than risk manifest/backup path invention (R72-07).
    if [[ "$candidate" == *[[:cntrl:]]* ]]; then
        CONFLICT_VALIDATION_REASON="candidate path contains newline/CR/control characters: $candidate"
        return 1
    fi
    if [ -L "$candidate" ]; then
        :
    elif [ -f "$candidate" ]; then
        if ! conflict_mount_boundary_check "$candidate"; then
            return 1
        fi
    elif [ -d "$candidate" ]; then
        if ! top_dev="$(stat -c '%d' -- "$candidate" 2> /dev/null)" || [ -z "$top_dev" ]; then
            CONFLICT_VALIDATION_REASON="cannot stat directory device for $candidate; refusing to remove it"
            return 1
        fi
        if ! desc_devs="$(find "$candidate" -printf '%D\n' 2> /dev/null)"; then
            CONFLICT_VALIDATION_REASON="cannot inspect descendants of directory $candidate; refusing to remove it"
            return 1
        fi
        while IFS= read -r desc_dev; do
            if [ -z "$desc_dev" ]; then
                continue
            fi
            if [ "$desc_dev" != "$top_dev" ]; then
                CONFLICT_VALIDATION_REASON="directory $candidate contains a descendant on a different device (mount crossing); refusing to remove it"
                return 1
            fi
        done <<< "$desc_devs"
        # R72-13 descendant type walk (no -L: symlinked directories are
        # not descended, and a symlink descendant is, by itself, an
        # allowed type). Any descendant that is neither a regular
        # file, directory nor symlink (FIFO, socket, device, ...) makes
        # backup/removal unsafe; a find failure (e.g. an unreadable
        # subdirectory) refuses fail-closed, consistent with the
        # st_dev walk above.
        if ! unsupported_desc="$(find "$candidate" ! -type f ! -type d ! -type l -print 2> /dev/null)"; then
            CONFLICT_VALIDATION_REASON="cannot inspect descendants of directory $candidate; refusing to remove it"
            return 1
        fi
        if [ -n "$unsupported_desc" ]; then
            IFS= read -r unsupported_first <<< "$unsupported_desc" || unsupported_first=""
            CONFLICT_VALIDATION_REASON="directory $candidate contains an unsupported descendant special file: $unsupported_first; refusing to remove it"
            return 1
        fi
        # R72-13 mount-boundary check (see conflict_mount_boundary_check).
        if ! conflict_mount_boundary_check "$candidate"; then
            return 1
        fi
    else
        CONFLICT_VALIDATION_REASON="candidate is a special file (only regular file, symlink or directory may be removed): $candidate"
        return 1
    fi
    if ! canonical_conflict_parent "$candidate"; then
        CONFLICT_VALIDATION_REASON="canonical parent containment failed for $candidate: $CONFLICT_PARENT_ERROR"
        return 1
    fi
    if [ -L "$candidate" ]; then
        if ! command -v realpath > /dev/null 2>&1; then
            CONFLICT_VALIDATION_REASON="realpath is unavailable to resolve leaf symlink $candidate"
            return 1
        fi
        if ! resolved_link="$(realpath -m -- "$candidate" 2> /dev/null)" || [ -z "$resolved_link" ]; then
            CONFLICT_VALIDATION_REASON="cannot resolve leaf symlink $candidate (realpath -m failed)"
            return 1
        fi
        if ! conflict_leaf_within_allowed_prefixes "$resolved_link"; then
            CONFLICT_VALIDATION_REASON="leaf symlink $candidate resolves outside rollback allowed prefixes (to $resolved_link); remove it manually"
            return 1
        fi
    fi
    return 0
}

# Read-only /usr/local conflict preflight (R72-08): enumeration +
# per-candidate validation + (only when --clean-local-libfprint was
# given) the tracked-restorability guard. Zero writes (the guard's
# manifest load and python are read-only). Verdicts:
#   validation failure                    -> refuse (always)
#   conflicts and no opt-in               -> refuse
#   conflicts + opt-in + unrestorable     -> refuse
#   no conflicts / opt-in + restorable    -> proceed (rc 0)
# In DRY_RUN it instead logs a would-refuse / would-back-up-and-remove /
# would-refuse-invalid preview per conflict and returns 0. Call sites:
# top of install_fp_from_source (before build deps), _install_fp_body
# before udev for explicit --source, and authoritatively late in
# install_fp_from_source after `ninja -C build` but BEFORE
# backup_meson_install_plan creates any plan records (R72-08), so a
# late refusal leaves no new plan records. Residual: a conflict
# created during the plan backup itself, after that late validation,
# is not enumerated (the snapshot is taken at validation); in auto
# fallback the prebuilt attempt and udev have already run by the time
# the source preflight fires; explicit-source refusal is early.
preflight_local_libfprint_conflicts() {
    enumerate_local_libfprint_conflicts
    local -a valid_conflicts=() valid_parents=()
    local -a invalid_conflicts=()
    local -a invalid_reasons=()
    local conflict_path="" idx=0
    if [ "${#LOCAL_LIBFPRINT_CONFLICTS[@]}" -eq 0 ]; then
        return 0
    fi
    for conflict_path in "${LOCAL_LIBFPRINT_CONFLICTS[@]}"; do
        if ! validate_local_libfprint_conflict "$conflict_path"; then
            invalid_conflicts+=("$conflict_path")
            invalid_reasons+=("$CONFLICT_VALIDATION_REASON")
            continue
        fi
        # Match the manifest's scope_key: canonical parent + literal
        # basename. A bind mount can share the parent inode but expose a
        # different mounted child, and has a separate rollback scope.
        for idx in "${!valid_conflicts[@]}"; do
            [ "${valid_conflicts[$idx]##*/}" = "${conflict_path##*/}" ] || continue
            if [ "${valid_parents[$idx]}" = "$CONFLICT_PARENT_REAL" ]; then
                continue 2
            fi
            if [ "${valid_parents[$idx]}" -ef "$CONFLICT_PARENT_REAL" ]; then
                invalid_conflicts+=("$conflict_path")
                invalid_reasons+=("same parent directory as ${valid_conflicts[$idx]} under a different canonical path")
                continue 2
            fi
        done
        valid_conflicts+=("$conflict_path")
        valid_parents+=("$CONFLICT_PARENT_REAL")
    done
    if [ "${#invalid_conflicts[@]}" -gt 0 ]; then
        idx=0
        for conflict_path in "${invalid_conflicts[@]}"; do
            if [ "${DRY_RUN:-0}" = "1" ]; then
                if [ "$LOCAL_CONFLICT_DRY_PREVIEW_LOGGED" != "1" ]; then
                    log_dryrun "would-refuse-invalid: conflict $conflict_path (${invalid_reasons[$idx]})"
                fi
            else
                log_error "Refusing to install from source: invalid /usr/local libfprint conflict $conflict_path (${invalid_reasons[$idx]}); remove it manually and re-run"
            fi
            idx=$((idx + 1))
        done
        # Non-dry: refuse here. Dry-run: fall through so the valid set
        # gets its own would-refuse / would-back-up-and-remove verdict
        # below — a mixed preview must show BOTH sets (R2-03b).
        if [ "${DRY_RUN:-0}" != "1" ]; then
            return 1
        fi
    fi
    LOCAL_LIBFPRINT_CONFLICTS=()
    if [ "${#valid_conflicts[@]}" -gt 0 ]; then
        LOCAL_LIBFPRINT_CONFLICTS=("${valid_conflicts[@]}")
    fi
    if [ "${CLEAN_LOCAL_LIBFPRINT}" != "1" ]; then
        if [ "${DRY_RUN:-0}" = "1" ]; then
            if [ "$LOCAL_CONFLICT_DRY_PREVIEW_LOGGED" != "1" ]; then
                for conflict_path in "${valid_conflicts[@]}"; do
                    log_dryrun "would-refuse: conflict $conflict_path (no --clean-local-libfprint; a real source install would refuse)"
                done
                LOCAL_CONFLICT_DRY_PREVIEW_LOGGED=1
            fi
            return 0
        fi
        log_error "Refusing to install from source: conflicting libfprint artifacts already exist under /usr/local (outside the /usr install plan; they may be a manually installed libfprint):"
        for conflict_path in "${valid_conflicts[@]}"; do
            log_error "  conflict: $conflict_path"
        done
        # NOT side-effect-free overall: this check deleted nothing and ran
        # no install, but earlier steps may already have run (udev in
        # auto mode, prebuilt deps, and at the late call site the
        # build). In explicit --source mode this refusal is raised
        # before udev/deps/plan records (R72-08); the late call site
        # raises it before backup_meson_install_plan, so no plan
        # records have been created by this source attempt either.
        log_error "Nothing was deleted and no install was run by this refusal, but earlier steps (udev/dependencies/build in auto-fallback and late-validation cases) may already have run — this refusal is not a guarantee of a side-effect-free run. Re-run with --clean-local-libfprint to back up each untracked conflict and remove these /usr/local artifacts (already-tracked artifacts reuse their original first-wins backup; uninstall/rollback restores from it), or remove them manually and re-run."
        return 1
    fi
    # Opt-in: every already-tracked conflict must prove a restorable
    # original backup (first-wins would otherwise reuse a missing one).
    local guard_failed=0
    local -a guard_ok_conflicts=()
    for conflict_path in "${valid_conflicts[@]}"; do
        if tracked_conflict_has_unusable_bound_backup "$conflict_path"; then
            guard_failed=1
            if [ "${DRY_RUN:-0}" = "1" ]; then
                if [ "$LOCAL_CONFLICT_DRY_PREVIEW_LOGGED" != "1" ]; then
                    log_dryrun "would-refuse-invalid: tracked conflict $conflict_path is not restorable (manifest-bound backup is missing or unusable; a real install would refuse to remove it)"
                fi
            else
                log_error "Refusing to remove already-tracked conflict $conflict_path: its manifest record cannot prove a restorable original backup (manifest-bound backup is missing or unusable, legacy backup missing/ambiguous, was_existing is not true, or the target is tracked only under another component); removal would be unrecoverable (restore the bound backup, or remove the artifact manually)"
            fi
        else
            guard_ok_conflicts+=("$conflict_path")
        fi
    done
    if [ "$guard_failed" -ne 0 ]; then
        if [ "${DRY_RUN:-0}" = "1" ]; then
            # Mixed dry preview: restorable valid conflicts still get
            # their would-back-up-and-remove verdict (R2-03b).
            if [ "$LOCAL_CONFLICT_DRY_PREVIEW_LOGGED" != "1" ]; then
                for conflict_path in "${guard_ok_conflicts[@]}"; do
                    log_dryrun "would-back-up-and-remove: conflict $conflict_path"
                done
                LOCAL_CONFLICT_DRY_PREVIEW_LOGGED=1
            fi
            return 0
        fi
        log_error "Refusing to remove /usr/local libfprint conflict(s): an already-tracked conflict has no provably restorable original backup; nothing was removed by this check"
        return 1
    fi
    if [ "${DRY_RUN:-0}" = "1" ]; then
        if [ "$LOCAL_CONFLICT_DRY_PREVIEW_LOGGED" != "1" ]; then
            for conflict_path in "${valid_conflicts[@]}"; do
                log_dryrun "would-back-up-and-remove: conflict $conflict_path"
            done
            LOCAL_CONFLICT_DRY_PREVIEW_LOGGED=1
        fi
        return 0
    fi
    return 0
}

# Tracked-restorability guard for #56 opt-in removals (R72-02), a
# PR72-local hybrid delegate over lib/backup.sh's canonical predicates
# (no embedded mirror to drift from rollback). Returns 0 when $1 must
# be refused, 1 when removal may proceed.
# backup_file_manifest_aware is component-blind first-wins: ANY record
# for the target makes it a no-op, while a fingerprint rollback only
# restores fingerprint records. Hence the two-step delegate:
#   - manifest_target_state probes cross-component grouping (records
#     grouped by canonical scope key across ANY component) plus the
#     rollback canonical/protected/scope predicate: untracked ->
#     usable (the backup loop tracks it); restorable -> fall through
#     to the resolver overlay below; duplicate/unrestorable/corrupt/
#     error (and any token/rc mismatch) -> REFUSE.
#   - manifest_resolve_backup_path "$target" "fingerprint" overlays
#     fingerprint-ownership and was_existing-is-true: only rc 0 with a
#     non-empty resolved backup path proves a fingerprint-owned
#     restorable original; anything else -> REFUSE.
# Probe+overlay together therefore REFUSE a mixed other-component +
# fingerprint duplicate group, a was_existing=false fingerprint
# record, and an other-component-only record: under the current lib
# rollback those are respectively retained (duplicate group),
# deleted (was_false), and skipped (other component) — none restores
# the conflict from a fingerprint-owned original, so removing it
# would be unrecoverable through fingerprint rollback.
#   - invalid manifest JSON / parse failure      -> REFUSE (manifest_load
#     validator gate in the wrapper preamble below, then the probe)
tracked_conflict_has_unusable_bound_backup() {
    # $1 = target. Wrapper preamble (fail closed): empty backup base,
    # manifest-load failure, and missing python3 refuse; a missing
    # manifest file or a freshly created empty one proceeds.
    local target="$1"
    # shellcheck disable=SC2154 # BACKUP_BASE_DIR/MANIFEST_FILE are defined in lib/backup.sh
    if [ -z "${BACKUP_BASE_DIR:-}" ]; then
        log_error "Cannot verify the tracked backup for $target (backup base directory is unset/empty); refusing to remove it"
        return 0
    fi
    # shellcheck disable=SC2154 # MANIFEST_FILE is defined in lib/backup.sh
    if [ ! -e "$MANIFEST_FILE" ] && [ ! -L "$MANIFEST_FILE" ]; then
        return 1
    fi
    if ! command -v python3 > /dev/null 2>&1; then
        log_error "Cannot verify the tracked backup for $target (python3 unavailable); refusing to remove it"
        return 0
    fi
    # Read-only validator gate (lib/backup.sh): a corrupt manifest can
    # never be mistaken for "untracked".
    if ! manifest_load; then
        log_error "Cannot verify the tracked backup for $target (manifest is invalid/corrupt); refusing to remove it"
        return 0
    fi
    # shellcheck disable=SC2154 # MANIFEST_CREATED is set by manifest_load in lib/backup.sh
    if [ "${MANIFEST_CREATED:-0}" = "1" ]; then
        return 1
    fi
    # Probe: cross-component grouping + canonical predicate (lib).
    local probe_rc=0 probe_state=""
    probe_state="$(manifest_target_state "$target")" || probe_rc=$?
    if [ "$probe_rc" -eq 1 ] && [ "$probe_state" = "untracked" ]; then
        return 1
    elif [ "$probe_rc" -eq 0 ] && [ "$probe_state" = "restorable" ]; then
        : # fall through to the fingerprint-ownership overlay below
    elif [ "$probe_rc" -eq 2 ] && { [ "$probe_state" = "corrupt" ] || [ "$probe_state" = "error" ]; }; then
        log_error "Cannot verify the tracked backup for $target (manifest_target_state rc=2 token=$probe_state: corrupt manifest or backup-lookup error); refusing to remove it"
        return 0
    elif [ "$probe_rc" -eq 3 ] && { [ "$probe_state" = "duplicate" ] || [ "$probe_state" = "unrestorable" ]; }; then
        log_error "Cannot verify the tracked backup for $target (manifest_target_state rc=3 token=$probe_state: duplicate or unrestorable record); refusing to remove it"
        return 0
    else
        log_error "Cannot verify the tracked backup for $target (manifest_target_state rc=$probe_rc token=${probe_state:-none} does not match the expected token for that rc); refusing to remove it"
        return 0
    fi
    # Overlay: fingerprint ownership + was_existing true (lib resolver).
    local resolved_rc=0 resolved_backup=""
    resolved_backup="$(manifest_resolve_backup_path "$target" "fingerprint")" || resolved_rc=$?
    if [ "$resolved_rc" -eq 0 ] && [ -n "$resolved_backup" ]; then
        return 1
    fi
    log_error "Cannot verify a fingerprint-owned restorable original backup for $target (manifest_resolve_backup_path rc=$resolved_rc: no fingerprint-owned restorable backup resolved — the record may be other-component-owned, duplicated, was_existing-not-true, or its bound/legacy backup missing or ambiguous); refusing to remove it"
    return 0
}

# Verified conflict backup (R72-14): backup_file_manifest_aware publishes
# the manifest record inside the lib call, before the caller can compare
# the fresh copy against the source — a torn copy or hash failure then
# left the rejected backup bound as the first-wins restorable original
# (retry skipped verification; rollback restored the rejected bytes over
# the live file). This helper owns publication ordering instead:
#   $1 = conflict target, $2 = canonical parent captured in the backup
#   loop just before this call (identity/mount captures stay in the loop).
# DRY_RUN delegates to backup_file_manifest_aware for parity (lib dry
# path: no lock, helpers are no-op loggers). Otherwise the tracked-
# restorability guard above refuses first, then the non-absolute-target
# refusal (pre-lock, mirroring lib's bind refusal); then, under
# manifest_lock:
# restorable-probe keep-branch returns 0 with BACKUP_FILE_LAST_PATH=""
# and ZERO writes (pre-existing first-wins original byte-identical);
# untracked targets are backup_file-copied, the captured copy verified
# (canonical parent vs $2, then backup/source content equality) still
# UNDER THE LOCK, and only then manifest_add_entry publishes the record.
# Any bind/verification/publish failure orphan-removes the just-created
# copy (lib-private _remove_created_backup_orphan — same precedent as
# the installer's _meson_plan_journal_recover delegation in the recovery
# gate above) while no record exists for it, then refuses. Lock
# discipline: manifest_lock is taken once, manifest_unlock runs exactly
# once on every exit path after a successful lock (the guard-refusal,
# non-absolute-target, dry-run and lock-failure paths return
# before/without unlocking);
# nested depth (operation lock held by the caller) is handled by lib's
# depth counter. Returns 0 only on keep or verified publication.
_backup_conflict_verified() {
    local target="$1" captured_parent="$2"
    local probe_rc=0 probe_state="" created="" backup_content="" source_content=""
    if [ "${DRY_RUN:-0}" = "1" ]; then
        local aware_rc=0
        BACKUP_FILE_LAST_PATH=""
        backup_file_manifest_aware "$target" "fingerprint" || aware_rc=$?
        return "$aware_rc"
    fi
    if tracked_conflict_has_unusable_bound_backup "$target"; then
        return 1
    fi
    # Mirror lib's non-absolute-TARGET bind refusal
    # (_backup_file_manifest_aware_body in lib/backup.sh): standalone
    # callers fail closed here, before any lock/backup/record. DRY_RUN
    # is exempt above, for parity with lib's dry path.
    case "$target" in
        /*) ;;
        *)
            log_error "conflicting artifact path $target is not absolute; refusing to remove any /usr/local artifact or run 'ninja install'"
            return 1
            ;;
    esac
    manifest_lock || return 1
    BACKUP_FILE_LAST_PATH=""
    probe_state="$(manifest_target_state "$target")" || probe_rc=$?
    if [ "$probe_rc" -eq 0 ] && [ "$probe_state" = "restorable" ]; then
        BACKUP_FILE_LAST_PATH=""
        manifest_unlock
        return 0
    elif [ "$probe_rc" -eq 1 ] && [ "$probe_state" = "untracked" ]; then
        :
    else
        log_error "Cannot back up conflicting artifact $target safely (manifest_target_state rc=$probe_rc token=${probe_state:-none} does not match the expected restorable/untracked token for that rc); refusing to remove any /usr/local artifact or run 'ninja install'"
        manifest_unlock
        return 1
    fi
    BACKUP_FILE_LAST_PATH=""
    if ! backup_file "$target"; then
        manifest_unlock
        return 1
    fi
    created="$BACKUP_FILE_LAST_PATH"
    # Bind derivation mirrors lib's _backup_file_manifest_aware_body /
    # meson staging, diverged on empty: the conflict identity was just
    # captured in the loop, so an existing artifact whose backup_file
    # captured nothing must refuse here rather than publish a
    # was_existing=false record for it.
    if [ -z "$created" ]; then
        log_error "Backup of conflicting artifact $target produced no backup path (the conflict was captured before backup, so a captured copy is required); refusing to remove any /usr/local artifact or run 'ninja install'"
        manifest_unlock
        return 1
    fi
    if [[ "$created" != /* ]]; then
        _remove_created_backup_orphan "$created" "$target"
        log_error "Backup of conflicting artifact $target produced a non-absolute backup path ($created); refusing to remove any /usr/local artifact or run 'ninja install'"
        manifest_unlock
        return 1
    fi
    if ! canonical_conflict_parent "$target"; then
        _remove_created_backup_orphan "$created" "$target"
        log_error "TOCTOU abort: canonical parent of conflicting artifact $target changed or escapes /usr/local after backup ($CONFLICT_PARENT_ERROR); refusing to remove it or run 'ninja install'"
        manifest_unlock
        return 1
    fi
    if [ "$CONFLICT_PARENT_REAL" != "$captured_parent" ]; then
        _remove_created_backup_orphan "$created" "$target"
        log_error "TOCTOU abort: canonical parent of conflicting artifact $target changed since backup ($captured_parent -> $CONFLICT_PARENT_REAL); refusing to remove it or run 'ninja install'"
        manifest_unlock
        return 1
    fi
    if ! capture_conflict_identity_content "$created"; then
        _remove_created_backup_orphan "$created" "$target"
        log_error "TOCTOU abort: cannot hash backup copy of conflicting artifact $target; refusing to remove any /usr/local artifact or run 'ninja install'"
        manifest_unlock
        return 1
    fi
    backup_content="$CONFLICT_CONTENT_IDENTITY"
    if ! capture_conflict_identity_content "$target"; then
        _remove_created_backup_orphan "$created" "$target"
        log_error "TOCTOU abort: cannot hash conflicting artifact $target after backup; refusing to remove any /usr/local artifact or run 'ninja install'"
        manifest_unlock
        return 1
    fi
    source_content="$CONFLICT_CONTENT_IDENTITY"
    if [ "$backup_content" != "$source_content" ]; then
        _remove_created_backup_orphan "$created" "$target"
        log_error "backup copy does not match captured source (TOCTOU abort): backup copy of conflicting artifact $target differs from its current source content; refusing to remove any /usr/local artifact or run 'ninja install'"
        manifest_unlock
        return 1
    fi
    if ! manifest_add_entry "$target" "fingerprint" "1" "$created"; then
        _remove_created_backup_orphan "$created" "$target"
        log_error "Manifest write failed for $target: its backup is NOT claimed in the manifest; refusing to remove any /usr/local artifact or run 'ninja install'"
        manifest_unlock
        return 1
    fi
    BACKUP_FILE_LAST_PATH="$created"
    manifest_unlock
    return 0
}

# Best-effort discard of a STAGED (never attempted) meson plan on a
# pre-ninja failure exit (R72-08): abort deletes only the
# journal-listed staged /usr backups and clears the journal; conflict
# backups already recorded in the manifest remain restorable. A failed
# abort leaves the staged journal for recovery (which drops staged
# journals without touching destinations) — warn, never mask the
# original failure exit.
_abort_staged_meson_plan() { backup_meson_install_plan_abort || log_warn "Staged meson plan abort failed; staged journal retained (recovery drops staged journals; conflict backups remain restorable)"; }

install_fp_from_source() {
    log_section "Compiling crfpmoc libfprint from Source (Plan A)"

    # 0. Read-only #56 preflight BEFORE any build-dep/dep or plan mutation
    # (R72-08). In DRY_RUN this logs the would-refuse /
    # would-back-up-and-remove preview and returns 0. Errexit hardening
    # (FRESH-01): this function is invoked in a tested context at its call
    # sites, which suppresses errexit throughout, so every step below
    # checks its rc explicitly instead of relying on set -e.
    if ! preflight_local_libfprint_conflicts; then
        log_error "Source install refused by the /usr/local libfprint conflict preflight (see above); no build dependencies were installed by this check"
        return 1
    fi

    # 1. Install build dependencies
    log_step 1 4 "Installing compilation tools and dependencies for $DISTRO_FAMILY..."
    read -r -a build_deps <<< "$(get_fingerprint_build_deps)"
    if ! install_packages "${build_deps[@]}"; then
        log_error "Failed to install build dependencies for $DISTRO_FAMILY; refusing to build crfpmoc libfprint from source"
        return 1
    fi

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
            if ! crfpmoc_dir="$(mktemp -d -t crfpmoc-build-XXXXXX 2> /dev/null)"; then
                log_error "Failed to create a secure temporary build directory for the crfpmoc libfprint clone; refusing to continue"
                return 1
            fi
            is_temp_dir=1
            FP_SOURCE_TEMP_DIR="$crfpmoc_dir"
            # FRESH-05: remove the recorded mktemp tree on ANY return from
            # this function (clone/fetch/checkout/build failures included).
            # The trap handler clears itself, is idempotent with the
            # success-path rm below, and this function owns no other
            # RETURN trap (the prebuilt download trap is in try_*).
            trap _install_fp_source_temp_cleanup RETURN
            log_info "Cloning crfpmoc libfprint (pinned 3v1n0/libfprint feature/crfpmoc @ 5644259) into secure directory: $crfpmoc_dir..."
            if ! git clone --depth 1 --branch feature/crfpmoc --single-branch https://gitlab.freedesktop.org/3v1n0/libfprint.git "$crfpmoc_dir"; then
                log_error "Failed to clone 3v1n0/libfprint (feature/crfpmoc) into $crfpmoc_dir; refusing to continue"
                return 1
            fi
            git -C "$crfpmoc_dir" fetch --depth 1 origin 56442591a5c302a906289f30988fb50fc3d82ed6 || {
                log_error "Failed to fetch pinned commit 56442591a5c302a906289f30988fb50fc3d82ed6 of 3v1n0/libfprint (feature/crfpmoc)."
                log_info "The pinned commit may have been rewritten upstream; verify against https://gitlab.freedesktop.org/3v1n0/libfprint."
                # return, not exit: keep the operation wrapper's unlock path.
                return 1
            }
            if ! git -C "$crfpmoc_dir" checkout --detach FETCH_HEAD; then
                log_error "Failed to check out pinned commit 56442591a5c302a906289f30988fb50fc3d82ed6 of 3v1n0/libfprint (feature/crfpmoc); refusing to continue"
                return 1
            fi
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
            if ! sed -i "s|'drivers/crfpmoc/crfpmoc-ec-transfer.c',|'drivers/crfpmoc/crfpmoc-ec-transfer.c',\n        'drivers/crfpmoc/crfpmoc-proto.c',|" "$meson_build"; then
                log_error "Failed to patch $meson_build to add crfpmoc-proto.c; refusing to build with an incomplete driver source list"
                return 1
            fi
        fi
    fi

    # 3. Build & Install libfprint
    log_step 3 4 "Building and installing libfprint with crfpmoc driver..."
    local meson_libdir="${LIBDIR#/usr/}"
    [ -z "$meson_libdir" ] && meson_libdir="lib"

    if [ "${DRY_RUN:-0}" = "1" ]; then
        # Dry-run preview only: meson install-plan validation is NOT
        # performed here (it requires a configured build tree).
        # The read-only conflict preview (would-refuse /
        # would-back-up-and-remove / would-refuse-invalid per conflict)
        # already ran at the preflight above; this branch is log-only.
        log_dryrun "meson setup build --prefix=/usr --libdir=$meson_libdir in $crfpmoc_dir"
        log_dryrun "ninja -C build && sudo ninja -C build install"
    else
        if ! cd "$crfpmoc_dir"; then
            log_error "Failed to enter crfpmoc build tree $crfpmoc_dir; refusing to continue"
            return 1
        fi
        if [ ! -f "build/build.ninja" ]; then
            if ! rm -rf build; then
                log_error "Failed to remove the stale meson build directory in $crfpmoc_dir; refusing to continue"
                return 1
            fi
            if ! meson setup build --prefix=/usr --libdir="$meson_libdir" \
                -Ddrivers=default -Dintrospection=true \
                -Dgtk-examples=false -Ddoc=false; then
                log_error "meson setup failed in $crfpmoc_dir; refusing to continue"
                return 1
            fi
        else
            if ! meson setup build --reconfigure --prefix=/usr --libdir="$meson_libdir" \
                -Ddrivers=default -Dintrospection=true \
                -Dgtk-examples=false -Ddoc=false; then
                log_error "meson setup (reconfigure) failed in $crfpmoc_dir; refusing to continue"
                return 1
            fi
        fi

        if ! ninja -C build; then
            log_error "ninja build failed in $crfpmoc_dir/build; refusing to back up, remove conflicts or install"
            return 1
        fi

        # #56 authoritative late re-validation BEFORE
        # backup_meson_install_plan stages any backups (staging writes
        # zero manifest records) (R72-08 reorder). Ordering: the early
        # preflight (top of this function, and in _install_fp_body for
        # explicit --source) refuses PRE-EXISTING conflicts before any
        # plan records exist; a conflict appearing DURING the build is
        # caught here, before staging, so a late refusal leaves no
        # staged journal/backups and no new plan records, and the new
        # conflict itself stays untouched (not backed up, removed, or
        # installed over) when this refusal fires. The plan is still
        # validated and staged below, before any conflict
        # backup/removal, so an invalid plan still blocks conflict
        # backup/removal. Residual window: the after-staging
        # re-validation below now catches a conflict created during
        # plan staging itself; the residual window is a conflict
        # created after that re-validation — the same accepted
        # check-to-use class as elsewhere.
        # Pre-existing /usr/local artifacts are outside the /usr plan
        # and may be a manually installed libfprint. Without the
        # explicit --clean-local-libfprint opt-in preflight refuses (it
        # normally already refused at the top of this function, before
        # deps).
        if ! preflight_local_libfprint_conflicts; then
            log_error "Source install refused by the late /usr/local libfprint conflict re-validation (see above); refusing to back up/remove conflicts or run 'ninja install'"
            return 1
        fi
        local -a local_conflicts=()
        if [ "${#LOCAL_LIBFPRINT_CONFLICTS[@]}" -gt 0 ]; then
            local_conflicts=("${LOCAL_LIBFPRINT_CONFLICTS[@]}")
        fi

        # Stage -> cleanup -> mark attempted immediately before install
        # -> commit (journal-backed): stage backups for the untracked
        # destinations ninja install will write (libraries with soname
        # symlinks, pkgconfig, GIR/typelib, headers, metainfo, udev
        # rules) from meson's install plan, so uninstall can restore or
        # remove all of them — not just libfprint-2.so*.
        # backup_meson_install_plan validates the plan, stages backups
        # with ZERO manifest writes and journals the stage as STAGED.
        # The journal stays staged (inert: the recovery gate ignores
        # staged entries and drops them without touching destinations)
        # through the /usr/local cleanup below; every failure exit
        # between staging and ninja aborts the staged plan
        # (_abort_staged_meson_plan) so a never-attempted install never
        # leaves an attempted journal that recovery would treat as
        # authoritative (R72-08). Abort deletes only the journal-listed
        # staged /usr backups; conflict backups already recorded in the
        # manifest remain restorable. backup_meson_install_plan_validate_staged
        # revalidates every staged pre-state immediately before the mark
        # below (R72-17); any change since staging refuses and aborts
        # the staged plan. backup_meson_install_plan_mark_attempted
        # is called immediately before `sudo ninja -C build install`
        # below; immediately after ninja (any rc) this caller
        # classify-records the live outcomes into the journal --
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

        # Re-validation after staging (non-dry only; this branch never
        # runs in DRY_RUN, and dry-run staging writes no journal):
        # a conflict created DURING plan staging itself (after the
        # late preflight above took the local_conflicts snapshot) must
        # refuse here, before any cleanup touches it. Re-run the
        # preflight and compare elementwise against the snapshot in
        # both directions (pre-cleanup shrinkage is NOT expected).
        local revalidate_failed=0
        if ! preflight_local_libfprint_conflicts; then
            revalidate_failed=1
        elif [ "${#LOCAL_LIBFPRINT_CONFLICTS[@]}" -ne "${#local_conflicts[@]}" ]; then
            revalidate_failed=1
        else
            local revalidate_index=0 revalidate_path=""
            while [ "$revalidate_index" -lt "${#local_conflicts[@]}" ]; do
                revalidate_path="${local_conflicts[$revalidate_index]}"
                if [ "${LOCAL_LIBFPRINT_CONFLICTS[$revalidate_index]}" != "$revalidate_path" ]; then
                    revalidate_failed=1
                    break
                fi
                revalidate_index=$((revalidate_index + 1))
            done
        fi
        if [ "$revalidate_failed" -ne 0 ]; then
            log_error "conflict list changed during staging; refusing to back up/remove conflicts or run 'ninja install' (staged meson plan aborted; the changed conflict was not backed up, removed, or installed over)"
            _abort_staged_meson_plan
            return 1
        fi

        # Overlap check after staging (non-dry, conflicts non-empty):
        # a staged plan destination that exactly matches a conflict
        # path (canonical realpath(dirname)+basename, mirroring the
        # staging canonicalization in lib/backup.sh) must refuse
        # before cleanup: cleanup would remove a destination ninja is
        # about to write while its staged backup was already taken.
        # Journal-based only: intentional-skip destinations are absent
        # from the journal and are safe. Parse failure refuses too.
        if [ "${#local_conflicts[@]}" -gt 0 ]; then
            local overlap_rc=0
            python3 -c '
import json, os, sys

def canon(p):
    return os.path.join(os.path.realpath(os.path.dirname(p) or "/"), os.path.basename(p))

try:
    with open(sys.argv[1], "r") as f:
        data = json.load(f)
    if not isinstance(data, dict):
        raise ValueError("journal shape invalid")
    entries = data["entries"]
    if not isinstance(entries, list):
        raise ValueError("journal shape invalid")
    targets = set()
    for entry in entries:
        t = entry.get("target") if isinstance(entry, dict) else None
        if not isinstance(t, str) or not t:
            raise ValueError("journal entry target invalid")
        targets.add(canon(t))
except Exception as e:
    print("meson journal overlap parse error: %s" % e, file=sys.stderr)
    sys.exit(2)
for conflict in sys.argv[2:]:
    if canon(conflict) in targets:
        print("conflict overlaps staged meson destination: %s" % conflict, file=sys.stderr)
        sys.exit(1)
sys.exit(0)
' "$BACKUP_BASE_DIR/.meson-plan-journal.json" "${local_conflicts[@]}" || overlap_rc=$?
            if [ "$overlap_rc" -eq 2 ]; then
                log_error "Could not parse staged meson install plan journal at $BACKUP_BASE_DIR/.meson-plan-journal.json for the conflict overlap check; refusing to back up/remove conflicts or run 'ninja install'"
                _abort_staged_meson_plan
                return 1
            elif [ "$overlap_rc" -ne 0 ]; then
                log_error "A /usr/local libfprint conflict overlaps a staged meson install plan destination; refusing to back up/remove conflicts or run 'ninja install'"
                _abort_staged_meson_plan
                return 1
            fi
        fi

        # With the opt-in: capture each conflict's TOCTOU identity +
        # canonical parent at backup time, back up ALL conflicts first
        # via _backup_conflict_verified (regular files, symlinks via
        # cp -a, headers directory; rollback restores all three),
        # re-run the restorability guard, then revalidate identity +
        # parent immediately before each removal. The helper publishes
        # the manifest record only after a fresh copy's content identity
        # matches the source's current content identity under the lock
        # (torn-copy detection: a writer tearing the copy mid-cp, or
        # changing the source after cp, aborts there unpublished).
        # Already-tracked conflicts are NOT re-backed-up (first-wins
        # original backup; the resulting stale-content delta is PR1
        # first-wins semantics) and skip that compare. Honesty note:
        # identity/content hashes detect changes between capture and
        # the final check; the final check and `sudo rm` are separate
        # pathname operations, so no atomicity is claimed against a
        # writer or parent swap in the remaining window - canonical
        # containment is the mitigation. Any backup/removal/identity
        # failure aborts before `ninja install`; already-removed
        # conflicts stay backed up for rollback.
        local conflict_path=""
        if [ "${#local_conflicts[@]}" -gt 0 ]; then
            log_warn "--clean-local-libfprint given: backing up each untracked conflict (already-tracked artifacts reuse their first-wins backup) and removing ${#local_conflicts[@]} conflicting /usr/local libfprint artifact(s) (rollback can restore them)"
            local -a conflict_identities=()
            local -a conflict_parents=()
            local captured_identity="" captured_parent="" conflict_index=0
            for conflict_path in "${local_conflicts[@]}"; do
                if ! capture_conflict_identity "$conflict_path"; then
                    log_error "Cannot stat conflicting artifact $conflict_path before backup (TOCTOU identity unavailable); refusing to remove any /usr/local artifact or run 'ninja install'"
                    _abort_staged_meson_plan
                    return 1
                fi
                captured_identity="$CONFLICT_IDENTITY"
                if ! canonical_conflict_parent "$conflict_path"; then
                    log_error "Canonical parent containment failed for conflicting artifact $conflict_path before backup ($CONFLICT_PARENT_ERROR); refusing to remove any /usr/local artifact or run 'ninja install'"
                    _abort_staged_meson_plan
                    return 1
                fi
                captured_parent="$CONFLICT_PARENT_REAL"
                if ! conflict_mount_boundary_check "$conflict_path"; then
                    log_error "Mount boundary refusal for conflicting artifact $conflict_path before backup ($CONFLICT_VALIDATION_REASON); refusing to remove any /usr/local artifact or run 'ninja install'"
                    _abort_staged_meson_plan
                    return 1
                fi
                conflict_identities+=("$captured_identity")
                conflict_parents+=("$captured_parent")
                # Verified backup (R72-14): the helper resets
                # BACKUP_FILE_LAST_PATH itself (load-bearing: lib's
                # restorable-keep returns before any reset, so a stale
                # value from a previous candidate or meson staging must
                # never be mistaken for a fresh copy of this one),
                # keeps restorable first-wins originals unpublished-
                # free (empty LAST_PATH, zero writes), and publishes a
                # fresh copy's record only after canonical-parent and
                # content verification under the lock. Any helper
                # failure aborts the staged plan (P3 invariant: every
                # pre-ninja exit aborts) before any removal.
                if ! _backup_conflict_verified "$conflict_path" "$captured_parent"; then
                    log_error "Backup of conflicting artifact $conflict_path failed; refusing to remove any /usr/local artifact or run 'ninja install'"
                    _abort_staged_meson_plan
                    return 1
                fi
            done
            # Re-run the restorability guard after the backup loop (the
            # backups just written must themselves prove restorable)
            # before ANY removal starts.
            for conflict_path in "${local_conflicts[@]}"; do
                if tracked_conflict_has_unusable_bound_backup "$conflict_path"; then
                    log_error "Refusing to remove already-tracked conflict $conflict_path: its manifest-bound backup is missing or unusable, so removal would be unrecoverable (restore the bound backup, or remove the artifact manually)"
                    _abort_staged_meson_plan
                    return 1
                fi
            done
            # Removal loop: canonical parent FIRST (parent-swap
            # precedence), then exact full-identity compare. The check
            # and the `sudo rm` below are separate pathname operations:
            # this detects changes since capture but claims no
            # atomicity against a writer/parent swap in the remaining
            # window (see the capture helper's honesty note).
            conflict_index=0
            for conflict_path in "${local_conflicts[@]}"; do
                if ! canonical_conflict_parent "$conflict_path"; then
                    log_error "TOCTOU abort: canonical parent of conflicting artifact $conflict_path changed or escapes /usr/local before removal ($CONFLICT_PARENT_ERROR); refusing to remove it or run 'ninja install'"
                    _abort_staged_meson_plan
                    return 1
                fi
                if [ "$CONFLICT_PARENT_REAL" != "${conflict_parents[$conflict_index]}" ]; then
                    log_error "TOCTOU abort: canonical parent of conflicting artifact $conflict_path changed since backup (${conflict_parents[$conflict_index]} -> $CONFLICT_PARENT_REAL); refusing to remove it or run 'ninja install'"
                    _abort_staged_meson_plan
                    return 1
                fi
                if ! capture_conflict_identity "$conflict_path"; then
                    log_error "TOCTOU abort: cannot stat conflicting artifact $conflict_path before removal; refusing to remove it or run 'ninja install'"
                    _abort_staged_meson_plan
                    return 1
                fi
                if [ "$CONFLICT_IDENTITY" != "${conflict_identities[$conflict_index]}" ]; then
                    log_error "TOCTOU abort: conflicting artifact $conflict_path changed since backup (identity mismatch: ${conflict_identities[$conflict_index]} -> $CONFLICT_IDENTITY); refusing to remove it or run 'ninja install'"
                    _abort_staged_meson_plan
                    return 1
                fi
                if ! conflict_mount_boundary_check "$conflict_path"; then
                    log_error "Mount boundary refusal for conflicting artifact $conflict_path before removal ($CONFLICT_VALIDATION_REASON); refusing to remove it or run 'ninja install'"
                    _abort_staged_meson_plan
                    return 1
                fi
                if ! sudo rm -rf -- "$conflict_path"; then
                    log_error "Failed to remove conflicting artifact $conflict_path (a backup is recorded for it; rollback can restore it); refusing to run 'ninja install'"
                    _abort_staged_meson_plan
                    return 1
                fi
                conflict_index=$((conflict_index + 1))
            done
        fi

        # Second revalidation after cleanup, immediately before marking
        # attempted: re-enumerate conflicts and require the set to be EMPTY
        # (R72-16). Snapshot membership is not sufficient: a conflict
        # removed earlier in the removal loop and recreated at the same
        # pathname while later artifacts were still being removed would
        # otherwise pass, leaving a /usr/local artifact shadowing the /usr
        # library about to be installed. ANY remaining conflict -- snapshot
        # pathname or new -- refuses here. It is NOT deleted: it appeared
        # outside the verified backup/removal sequence, so its bytes are not
        # the backed-up bytes; it is left intact for manual removal + re-run.
        enumerate_local_libfprint_conflicts
        if [ "${#LOCAL_LIBFPRINT_CONFLICTS[@]}" -gt 0 ]; then
            local post_cleanup_conflict=""
            for post_cleanup_conflict in "${LOCAL_LIBFPRINT_CONFLICTS[@]}"; do
                log_error "  conflict: $post_cleanup_conflict"
            done
            log_error "conflict(s) remain under /usr/local after cleanup; refusing to run 'ninja install' with a /usr/local libfprint conflict still present (staged meson plan aborted; conflict backups already recorded remain restorable; remaining conflict(s) left intact -- remove them manually and re-run)"
            _abort_staged_meson_plan
            return 1
        fi

        # Staged-destination revalidation immediately before marking
        # attempted (R72-17): every staged dest must still match its
        # pre snapshot (and staged backup identity); any intervening
        # external change refuses BEFORE attempted, so the staged
        # abort below can never claim an independent file.
        local validate_rc=0
        backup_meson_install_plan_validate_staged || validate_rc=$?
        if [ "$validate_rc" -eq 2 ]; then
            log_error "could not validate staged meson destinations since staging; refusing to run 'ninja install' (staged meson plan aborted; independent files untouched; already-recorded conflict backups remain restorable)"
            _abort_staged_meson_plan
            return 1
        elif [ "$validate_rc" -ne 0 ]; then
            log_error "staged meson destinations changed since staging; refusing to run 'ninja install' (staged meson plan aborted; independent files untouched; already-recorded conflict backups remain restorable)"
            _abort_staged_meson_plan
            return 1
        fi

        # Mark attempted immediately before the privileged install:
        # from here on recovery classifies deployed vs untouched
        # destinations instead of dropping the stage. Any failure
        # before this point aborted the staged plan above, so no
        # attempted journal exists for an install that never ran. On
        # mark failure, best-effort abort and never reach ninja.
        if ! backup_meson_install_plan_mark_attempted; then
            log_error "Could not mark staged meson install plan as attempted; refusing to run privileged 'ninja install' (best-effort abort of the staged plan follows; the staged journal at $BACKUP_BASE_DIR/.meson-plan-journal.json and staged backups are retained only if that abort fails)"
            _abort_staged_meson_plan
            return 1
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

        # Clean up temporary build tree if generated (the RETURN trap
        # installed at mktemp time is idempotent with this rm).
        if [ "$is_temp_dir" = "1" ] && [ -d "$crfpmoc_dir" ]; then
            rm -rf "$crfpmoc_dir"
            FP_SOURCE_TEMP_DIR=""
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

    # Explicit --source: run the read-only #56 preflight BEFORE udev
    # setup, so a default/guard refusal happens before udev rules, build
    # deps or meson-plan records (R72-08). Auto fallback residual: the
    # prebuilt attempt (and udev below) has already run by the time the
    # source preflight inside install_fp_from_source fires — that path
    # cannot be retroactively side-effect-free and says so in its log,
    # although its late re-validation now also runs before any
    # meson-plan records are created.
    if [ "$INSTALL_MODE" = "source" ]; then
        if ! preflight_local_libfprint_conflicts; then
            log_error "Explicit source install refused before udev/dependency/plan setup by the /usr/local libfprint conflict preflight (see above)"
            return 1
        fi
    fi

    # Record the encryption-seed ownership before udev trigger, package
    # deployment and the fprintd restart below (first driver/device use):
    # afterwards the driver may create _FP_SEED_PATH at first open.
    if ! _fp_record_seed_ownership; then
        log_error "Fingerprint seed ownership recording failed; refusing to continue"
        return 1
    fi

    # Configure udev & sleep hook first (explicit rc capture: wrapping the
    # call suppresses errexit inside it, so its mutating steps are checked
    # explicitly — see configure_udev_and_sleep_hook).
    if ! configure_udev_and_sleep_hook; then
        log_error "udev/sleep-hook configuration failed; refusing to continue"
        return 1
    fi

    # Select installation path (Hybrid A+C). The prebuilt rc is captured
    # explicitly (`|| rc=$?`): try_install_prebuilt_package runs in an
    # errexit-suppressed context, and its rc contract (see the contract
    # above try_install_prebuilt_package) decides what may happen next —
    # rc 0 only reaches the success log and PAM setup below; rc 1 is
    # a no-mutation disposition (proven absent-clean snapshot for an
    # invalid candidate / download unavailable, or a plain
    # pre-transaction environment refusal before any package operation,
    # before any snapshot exists — e.g. non-x86_64 architecture,
    # invalid RELEASE_REPO/RELEASE_TAG, or unsupported distro family)
    # that may fall back to source; rc 2 is a newly introduced partial
    # mutation whose snapshot-gated cleanup runs before failing; rc 3 is
    # the fail-closed stop (dep failure, precand/snapshot/final unknown,
    # attempted transaction ending absent-clean, identity-not-applied,
    # preserved or changed state) that must never be removed, fallen back
    # from, or PAM-configured on top of (#60, R2-P2).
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
        if ! install_fp_from_source; then
            log_error "Source build/install failed; refusing to configure PAM"
            return 1
        fi
        installed_ok=1
    else
        # "auto" (Hybrid): try prebuilt package first, fallback to source
        try_install_prebuilt_package || prebuilt_rc=$?
        if [ "$prebuilt_rc" -eq 0 ]; then
            if [ "${DRY_RUN:-0}" = "1" ]; then
                # Dry-run honesty (NEW-6): a preview rc 0 is not an
                # install; never print the Plan C success banner.
                log_dryrun "Would install prebuilt package (Plan C preview); no package was installed"
            elif [ "${CLEAN_LOCAL_LIBFPRINT}" = "1" ]; then
                log_warn "--clean-local-libfprint had no effect: the prebuilt package installed successfully, so no source-conflict cleanup was needed"
                log_success "Prebuilt package installed successfully! (Plan C)"
            else
                log_success "Prebuilt package installed successfully! (Plan C)"
            fi
            installed_ok=1
        elif [ "$prebuilt_rc" -eq 2 ]; then
            # New partial mutation: attempt snapshot-gated cleanup, then
            # fail with outcome-specific instructions instead of silently
            # starting a source build on top of dirty package-manager
            # state. Cleanup only ever removes a package this candidate
            # introduced (I and P both absent-clean and the fresh
            # cleanup-time query still equal to the recorded failed
            # outcome F, revalidated before any removal); a
            # dep-introduced, changed or unknown state stops at rc 3
            # for manual recovery, and a pre-existing package is
            # preserved by construction (it returns rc 3, not rc 2).
            report_failed_prebuilt_cleanup
            return 1
        elif [ "$prebuilt_rc" -eq 3 ]; then
            log_prebuilt_rc3_guidance
            return 1
        elif [ "$prebuilt_rc" -eq 1 ]; then
            log_info "No prebuilt package available or download failed; falling back to source compilation (Plan A)..."
            if ! install_fp_from_source; then
                log_error "Source build/install failed after prebuilt fallback; refusing to configure PAM"
                return 1
            fi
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

    # R73-02 Stage 4 discriminator: capture seed presence IMMEDIATELY
    # BEFORE configure_service_and_pam (whose fprintd restart is the
    # first post-deployment driver use). Absent here + a completed
    # configure below with verified activation (restart + fprintd-list
    # both ok) upgrades the Phase-1 intent to created evidence; absent
    # but unverified retains the intent; present here means the seed
    # appeared before the new driver ran and must never be upgraded on
    # this lifecycle's say-so.
    local seed_seen_before_pam=0
    if [ -e "$_FP_SEED_PATH" ] || [ -L "$_FP_SEED_PATH" ]; then
        seed_seen_before_pam=1
    fi

    # Configure PAM & restart fprintd service. Explicit rc capture
    # (tested context suppresses errexit): a daemon-reload or PAM
    # failure must not fall through to the success banner below.
    _FP_ACTIVATION_VERIFIED=0
    if ! configure_service_and_pam; then
        log_error "fprintd service/PAM configuration failed; refusing to claim a successful fingerprint setup"
        return 1
    fi

    # Phase-2 seed completion (R73-02 Stage 4), between the PAM success
    # above and the success/dry-run banner below: upgrade the intent
    # only on discriminator 0 with verified activation (see
    # _fp_complete_seed_ownership). A write failure fails the install
    # rc1 with the intent record retained, so uninstall keeps the seed
    # meanwhile and a retry can complete it.
    if ! _fp_complete_seed_ownership "$seed_seen_before_pam" "$_FP_ACTIVATION_VERIFIED"; then
        log_error "Fingerprint seed ownership completion failed; retry install to complete seed ownership; uninstall will keep the seed meanwhile"
        return 1
    fi

    local real_user
    real_user="$(get_real_user)"
    if [ "${DRY_RUN:-0}" = "1" ]; then
        # Dry-run honesty (R3-01): a preview must not print the success
        # banner or imperative enrol/verify instructions.
        log_dryrun "Dry-run preview complete; no fingerprint setup was performed"
    elif [ "$_FP_ACTIVATION_VERIFIED" != "1" ]; then
        log_warn "Fingerprint activation unverified. Driver installation and PAM configuration finished. Resolve the fprintd errors above before enrollment."
    else
        log_section "Fingerprint setup completed successfully! 🎉"
        echo "To enroll your fingerprint, run:"
        echo "    fprintd-enroll \"$real_user\""
        echo "To verify enrollment, run:"
        echo "    fprintd-verify \"$real_user\""
    fi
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

# Flag applicability (direct installer): --clean-local-libfprint only has
# an effect on a source install (--source/--build, or auto fallback). Warn
# and reset it for check/uninstall actions and prebuilt-only installs so a
# stray flag can never imply cleanup happened. (setup.sh warns similarly.)
if [ "${CLEAN_LOCAL_LIBFPRINT}" = "1" ] && { [ "$ACTION" = "check" ] || [ "$ACTION" = "uninstall" ] || [ "$INSTALL_MODE" = "prebuilt" ]; }; then
    log_warn "--clean-local-libfprint only applies to a source install (--source/--build or auto source fallback); ignoring it for ACTION=$ACTION INSTALL_MODE=$INSTALL_MODE"
    CLEAN_LOCAL_LIBFPRINT=0
fi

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
