#!/usr/bin/env bash
# SPDX-License-Identifier: MIT
# lib/pam.sh - Cross-Distro PAM Configuration for Fingerprint Authentication

if [ -n "${_LIB_PAM_SH_LOADED:-}" ]; then
    return 0
fi
_LIB_PAM_SH_LOADED=1

SCRIPT_DIR_PAM="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=lib/logger.sh
source "$SCRIPT_DIR_PAM/logger.sh"
# shellcheck source=lib/distro.sh
source "$SCRIPT_DIR_PAM/distro.sh"
# shellcheck source=lib/backup.sh
# configure_pam_fingerprint() uses run_manifest_operation(); the fingerprint
# installer already sources backup.sh first, but keep this header self-contained.
source "$SCRIPT_DIR_PAM/backup.sh"

# One canonical definition of the line WE add to sudo PAM. Install and
# uninstall must never disagree about what "our line" is. The two env seams
# let the sandboxed tests redirect /etc/pam.d into /tmp without ever touching
# the host's PAM files; production always uses the defaults.
_PAM_FP_SUDO_LINE='auth sufficient pam_fprintd.so max-tries=1 timeout=10'
# Phase A P2: the old sudo-specific ERE is GONE. sudo now uses the same AWK
# parser as common-* (`-v scope=sudo`), so continuation lines and comments are
# handled identically and a stale fp module can never hide from the verifier.
_PAM_SUDO_PATH="${CROS_ENABLEMENT_PAM_SUDO_PATH:-/etc/pam.d/sudo}"
_PAM_DIR="${CROS_ENABLEMENT_PAM_DIR:-/etc/pam.d}"

# Debian's common-* files AND the debconf libpam-runtime/profiles selection are
# both managed by pam-auth-update. Its diff_profiles() derives the enabled
# profile list from the CURRENT common-* content plus the saved module snapshots
# in /var/lib/pam, and a later `pam-auth-update --package` (PAM module/package
# upgrade, or an administrator rerun) persists that derived list back into
# debconf. Merely sed-deleting pam_fprintd.so would therefore permanently lose
# the user's fprintd selection on the next package maintenance (re-review #13
# finding #1). Strategy:
#  1. snapshot the original debconf selection (value AND its seen flag) and every
#     saved module file into a sidecar next to the manifest (first-wins, never
#     overwritten); legacy sidecars without seen metadata restore value only;
#  2. back up ALL existing common-* files (not just fp-containing ones), because
#     --package may rewrite every one of them; strip only the fp module lines;
#  3. run `pam-auth-update --package` ourselves so debconf + /var/lib/pam
#     converge to a stable "no fprintd" state (a later upgrade is a no-op);
#  4. on uninstall, after manifest rollback restores common-*/sudo bytes, write
#     the snapshotted selection back, restore the saved snapshots, run --package
#     again and verify the selection equals the snapshot before consuming it.
# Re-review #15 finding #2: `pam-auth-update --package` in step 4 REWRITES the
# files rollback just restored (umask 0022 + .pam-new rename: 0600 -> 0644,
# whitespace canonicalised, symlink -> regular file). Manifest-record consumption
# cannot prove their final state. A THIRD root:0700 snapshot next to the sidecar
# records every common-*/sudo target (bytes, mode, lstat owner, type, link target
# and ABSENCE) plus the live savedir's directory metadata. After ALL external
# tool calls it is idempotently re-applied, then verified byte-for-byte before
# all three halves are consumed together.
# We still NEVER call `pam-auth-update --remove`: that action deletes the
# debconf profile selection outright.
_PAM_COMMON_BASES=(common-auth common-account common-session common-session-noninteractive common-password)
_PAM_COMMON_FP_FOUND=0
# Re-review #17 re-review Phase A: "package convergence verified" is a distinct
# fact from "the live files still have no fp module and the same jump endpoints".
# A failing/absent tool is still only a warning (PAM-16/62) PROVIDED the
# postcondition can prove the jump endpoints did not drift; when it cannot, the
# install fails closed instead of claiming a future --package is a no-op.
# (P3: the old _PAM_FP_CONVERGENCE_VERIFIED write-only flag is gone; the
# postcondition below is the single authority that decides fail-closed.)
# Keyed non-fp rule descriptors captured BEFORE any mutation and compared again
# AFTER convergence by _pam_verify_installed_no_fprintd(). Phase A/#1 (re-review
# #19): these lines are now emitted by lib/pam_stack_model.py, which models a
# SEPARATE handler stack per PAM management group and expands @include. A
# descriptor token includes group/instance-id/control/argsfp/numeric-jump target,
# never a file-global module index. Phase C/#3 (re-review #19): argsfp is an
# INJECTIVE hex encoding of the complete, libpam-tokenised argument vector. Only
# continuation whitespace is collapsed; `=` whitespace and numeric leading
# zeroes are normalised in the bracketed CONTROL action ONLY, never in a module
# argument (libpam hands those bytes verbatim to the module). Every other byte
# is preserved. The baseline must remain a keyed
# MULTISET plus an ORDERED SUBSEQUENCE. Unlike Phase A it is now a ZERO-ADDITION
# gate: an external tool may not add ANY rule unless its exact model descriptor
# is explicitly allowlisted below (default empty).
_PAM_NONFP_BASELINE=""
_PAM_NONFP_EXPECTED=""
# rc/failure-kind scratch for _pam_nonfp_seq_contains(); see that function.
_PAM_NONFP_FAILURE_KIND=""
_PAM_NONFP_FAILURE_DETAIL=""
# Explicit addition allowlist (Phase C/#3). Each entry is one FULL P descriptor
# line emitted by the Phase A model (service/group/instance-id/raw-type/dash/
# control/path/argsfp/fp/landing/actions). Matching an entry is itself a Phase A
# model proof of that rule's identity, and the rest of the baseline must still
# pass the keyed multiset + ordered-subsequence proof. The seam exists ONLY so
# an operator/test can enumerate a known-benign generated rule; it is empty by
# default, so a newly added rule always fails closed.
_PAM_NONFP_ADDITION_ALLOWLIST="${CROS_ENABLEMENT_PAM_ADDITION_ALLOWLIST:-}"
# Built-in, narrow argsfp CONVERGENCE rewrite allowlist. A REAL
# `pam-auth-update --enable fprintd` profile adds `try_first_pass` to the
# pam_unix.so jump source; after that profile is disabled, the tool legally
# converges the arguments back to plain `nullok`. That one equivalence is the
# only args rewrite accepted here (try_first_pass is meaningful only while a
# front-end fingerprint module has already tried). Each entry keys the COMPLETE
# per-group P descriptor with BOTH argsfp slots redacted to the literal marker
# `<argsfp>`, plus the exact OLD and NEW hex values as separate literal strings.
# No glob/regex/substring matching is used anywhere in the lookup, so a
# different module, control, group, landing, action or old/new value stays a
# fail-closed T3 failure. Do NOT re-sample the baseline after convergence:
# that compares live state with itself and would disable the whole gate.
_PAM_NONFP_CONVERGENCE_SHAPES=()
_PAM_NONFP_CONVERGENCE_OLD=()
_PAM_NONFP_CONVERGENCE_NEW=()
_PAM_NONFP_CONVERGENCE_SHAPES+=("$(printf '%b' 'P\tcommon-auth\tauth\tcommon-auth|auth||pam_unix.so|[success=1 default=ignore]|<argsfp>|0\tauth\t0\t[success=1 default=ignore]\tpam_unix.so\t<argsfp>\t0\tcommon-auth|auth||pam_permit.so|required||0\tsuccess=1')")
_PAM_NONFP_CONVERGENCE_OLD+=('6e756c6c6f6b.7472795f66697273745f70617373')
_PAM_NONFP_CONVERGENCE_NEW+=('6e756c6c6f6b')
# The reverse-caller closure (#2) expands a shared common-auth rule into one
# descriptor PER upstream service: field 2 is the service, and the third
# component of each instance id is that service (occasionally with one safe
# suffix, e.g. service `su-l` uses instance path `su-l/su`). The real
# pam-auth-update convergence therefore also appears in this expanded form.
# Accept exactly one expanded shape: the service is a single safe token, the
# instance path must be that exact token or that token plus one safe suffix,
# the path must agree in BOTH instance ids, and EVERY other field stays literal.
# A service-mismatched, different-module, different-control or different-landing
# descriptor is still a fail-closed T3 failure.
_PAM_NONFP_CONVERGENCE_EXPANDED_SHAPES=()
_PAM_NONFP_CONVERGENCE_EXPANDED_OLD=()
_PAM_NONFP_CONVERGENCE_EXPANDED_NEW=()
_PAM_NONFP_CONVERGENCE_EXPANDED_SHAPES+=("$(printf '%b' 'P\t<service>\tauth\tcommon-auth|auth|<service-path>|pam_unix.so|[success=1 default=ignore]|<argsfp>|0\tauth\t0\t[success=1 default=ignore]\tpam_unix.so\t<argsfp>\t0\tcommon-auth|auth|<service-path>|pam_permit.so|required||0\tsuccess=1')")
_PAM_NONFP_CONVERGENCE_EXPANDED_OLD+=('6e756c6c6f6b.7472795f66697273745f70617373')
_PAM_NONFP_CONVERGENCE_EXPANDED_NEW+=('6e756c6c6f6b')
# Test seam only: a sandbox may wrap the helper to capture/manipulate mode
# calls; production always uses the bundled strict parser.
_PAM_MODEL_HELPER="${CROS_ENABLEMENT_PAM_MODEL_HELPER:-$SCRIPT_DIR_PAM/pam_stack_model.py}"
# Re-review #20 finding #1: EVERY model manifest carries this header as its
# first line. The Python consumer refuses any manifest without it, so a stale
# v1 records file (raw args, possible TAB) can never be silently reinterpreted
# as v2. Keep in sync with pam_stack_model.py's MANIFEST_SCHEMA.
_PAM_MODEL_SCHEMA='# pam-model-schema v2'
_PAM_SAVED_DIR="${CROS_ENABLEMENT_PAM_SAVED_DIR:-/var/lib/pam}"
_PAM_SEL_SIDECAR="${CROS_ENABLEMENT_PAM_SELECTION_FILE:-${MANIFEST_FILE%/*}/pam-selection}"
_PAM_SAVED_SNAPSHOT_DIR="${_PAM_SEL_SIDECAR}.saved"
_PAM_COMMON_SNAPSHOT_DIR="${_PAM_SEL_SIDECAR}.common"
# Fedora/SUSE first-wins baselines (#55): the authselect/pam-config state
# captured BEFORE this project first mutates it at configure time. The
# Fedora sidecar (format v2) records the authselect PROFILE plus the FULL
# enabled-feature list (`profile=<token>`, `features=<tokens...>`), exactly
# as real `authselect current` parses; restore diff-replays that list and
# verifies by re-reading (see _pam_restore_fedora_baseline). The file's
# EXISTENCE is the ownership proof that justifies touching the distro tool
# again at uninstall; with no baseline file the tool is never called on
# uninstall (nothing of ours to restore). Root-owned 0600 next to the
# manifest, like the Debian selection sidecar.
_PAM_FEDORA_BASELINE="${CROS_ENABLEMENT_PAM_FEDORA_BASELINE:-${MANIFEST_FILE%/*}/pam-fedora-baseline}"
_PAM_SUSE_BASELINE="${CROS_ENABLEMENT_PAM_SUSE_BASELINE:-${MANIFEST_FILE%/*}/pam-suse-baseline}"
_PAM_FEDORA_BASELINE_MAGIC='# cros-enablement: Fedora authselect baseline snapshot (first-wins; do not edit)'
_PAM_SUSE_BASELINE_MAGIC='# cros-enablement: SUSE pam-config baseline snapshot (first-wins; do not edit)'
_PAM_SEL_MAGIC='# cros-enablement: PAM profile selection snapshot (first-wins; do not edit)'
_PAM_COMMON_MAGIC='# cros-enablement: PAM common/sudo state snapshot (first-wins; do not edit)'
# Set ONLY after our own .common publish succeeds. Rollback must use THIS flag,
# never "the dir exists now": during staging a foreign installer may win the
# race, and its snapshot must survive even though our install fails (P2-3).
_PAM_COMMON_PUBLISHED=0
# Re-review #16 finding #4: a legacy .common predates the savedir entry-set
# manifest. Recomputed by _pam_verify_saved_entries_against_snapshot() in its
# OWN shell on EVERY verification (from _pam_common_snapshot_fields' output), so
# a stale legacy classification can never survive into a later verification —
# do not "simplify" this by relying on the parser to reset it (command
# substitution runs in a subshell).
_PAM_COMMON_ENTRIES_LEGACY=0
# Re-review #20 finding #4: the three first-wins halves above belong to
# UNINSTALL and are never re-snapshot/re-consumed by an install. Every install
# additionally gets ONE private transaction directory, created under the
# manifest directory (never a fixed /tmp path) BEFORE any managed-state write.
# It captures the pre-invocation state of debconf (raw value + seen), the saved
# profile directory (metadata + entry set + every file's bytes/sha) and all six
# managed common-*/sudo targets (bytes, metadata, dev:ino and the planned
# bytes). A failed operation rolls back to THIS state, not to the first-wins
# snapshot, so a later administrator edit is never silently discarded.
_PAM_TXN_DIR=""
# Per-target drift classification written by _pam_txn_classify(): skip,
# restore or conflict. Kept global so the handler can apply per-file decisions.
declare -A _PAM_TXN_CLASS=()
# R23-04: the FULL version record that justified each classification is kept
# beside the class. Restore consumes THIS record as its authorization; it never
# re-probes live to invent a fresh authority (which would let drift be
# "authorised" by itself). Parallel to _PAM_TXN_CLASS, reset with it.
declare -A _PAM_TXN_VERSION=()

# --- ONE PAM-aware rule parser for scan / strip / verify --------------------
# Re-review #17 finding #1 (and Phase A): Linux-PAM has NO quoting syntax. The
# first '#' comments out the REST OF THAT PHYSICAL LINE, so `auth required
# pam_unix.so nullok # pam_fprintd.so fallback` configures pam_unix, not
# fprintd. The module path is a separate field (absolute or relative); a
# substring in a module argument or in an inline comment is never a module. A
# rule may continue on the next physical line with a trailing '\', and bracketed
# controls contain whitespace (e.g. `[success=1 default=ignore]`). A single awk
# program parses all forms and is the ONLY source of truth for scan/strip/
# verify/sudo: no caller may reintroduce `grep pam_fprintd.so` or an unanchored
# `sed /.../d`.
#
# stdout records (tab separated). The awk parser is deliberately DUMB about
# control flow: it emits raw rule facts and the exact physical line ranges;
# per-management-group jump arithmetic lives in pam_stack_model.py (re-review
# #19 finding #1). A file-global module index is NEVER computed here.
# Re-review #20 finding #1: the tab envelope is VERSIONED. Every manifest
# produced by _pam_model_manifest starts with `# pam-model-schema v2`, and the
# only module-rule record in v2 is V2. Raw argument bytes are NEVER written
# into a tab-separated field: a literal TAB (or a TAB inside a bracketed
# argument) is legal PAM syntax and would shift fp/canon/argsfp in a consumer.
# Instead <hexargs> is `h` followed by the two-digit lowercase hex of every
# raw argument byte, so it can contain no TAB and its field boundary is
# unambiguous. The argsfp algorithm/values are UNCHANGED (the ce9e832 narrow
# try_first_pass allowlist keys on those exact hex strings).
#   V2 <type> <control> <path> <start> <filetag> <hexargs> <fp> <canon> <argsfp>
#                                                    raw parsed rule facts
#     <hexargs> h + hex(raw argument bytes) (`h` = zero arguments)
#     <argsfp> injective hex encoding of the libpam-tokenised argument vector
#              (Phase C/#3; empty for ZERO arguments, or when an unsupported
#              escape made the rule U)
#   R <start-line> <physical-line-count> <type> <basename>  removable fp
#   I <start> <kind> <target> <filetag> <scope>        include/substack entry
#     <scope> is `@` for @include/@substack (all groups), otherwise the raw
#     PAM type of a type-prefixed `auth include X` / `session substack X`
#     (only that management group's lines are introduced; man7 pam.conf(5)).
#   D <line>                                          blank/comment line
#   U <line> <reason>                                 uncertain syntax
# `fp=1` marks a removable fingerprint rule (R records point at its physical
# lines); `canon=1` marks the one sudo rule we are allowed to insert. The raw
# `-auth` prefix is preserved in <type> and every module argument is preserved
# in <args>, so two instances of the same path with different control/args are
# distinguishable. `-v scope=sudo` widens the fp module set to stale variants.
# `-v filetag=<name>` labels the rule's file so the model key cannot confuse
# two files with identical rules.
# rc 0 = parsed, 2 = unreadable/probe error, 3 = uncertain (U emitted).
# ANY unresolved include/substack topology or numeric-jump change caused by an
# fp removal is rejected by the Python model BEFORE any mutation.
_PAM_AWK_PARSER='
function trim(s) { sub(/^[ \t]+/, "", s); sub(/[ \t\r]+$/, "", s); return s }
function nocmt(s,   p) { p = index(s, "#"); if (p > 0) s = substr(s, 1, p - 1); return s }
function emitR(l, c, t, m) { printf "R\t%d\t%d\t%s\t%s\n", l, c, t, m }
function emitD(l) { printf "D\t%d\n", l }
function emitU(l, why) { printf "U\t%d\t%s\n", l, why }
# V2 transport encoding ONLY: hex-encode every raw argument byte with the same
# LC_ALL=C ordinal map argfp() uses. `h` prefix distinguishes the empty vector
# (`h`) and makes the token rejectable by a strict /^h[0-9a-f]*$/ validator.
# This does NOT change argsfp: argfp() still fingerprints the ORIGINAL raw
# bytes, so the ce9e832 allowlist values stay byte-identical.
function hexargs(s,   out, i) {
    out = "h"
    for (i = 1; i <= length(s); i++) out = out sprintf("%02x", ORD[substr(s, i, 1)])
    return out
}
function emitV2(t, c, p, l, f, a, fp, cn, afp) {
    printf "V2\t%s\t%s\t%s\t%d\t%s\t%s\t%d\t%d\t%s\n", t, c, p, l, f, hexargs(a), fp, cn, afp
}
# <scope>: `@` = group-agnostic @ directive; raw type = type-prefixed directive.
function emitI(l, k, target, f, s) { printf "I\t%d\t%s\t%s\t%s\t%s\n", l, k, target, f, s }
# Phase C/#3: injective argument-vector fingerprint.
#
# libpam has NO quoting syntax: whitespace separates module arguments and a
# bracketed `[...]` group is ONE token. libpam removes the OUTER `[]` and
# de-escapes the single escape it recognises INSIDE a bracket (`\]` -> `]`),
# then hands the remaining INNER BYTES to the module as ONE STRING. Whitespace
# around `=` and numeric leading zeroes are NOT libpam syntax there: they are
# string bytes the module parses itself. `[foo = 007 bar]` and `[foo=7 bar]`
# therefore have different argv and MUST have different fingerprints. The
# `=`-whitespace / leading-zero normalisation below (normact) applies ONLY to
# bracketed CONTROL actions, which libpam does tokenise.
#
# We tokenise the RAW argument bytes ourselves instead of reusing the
# whitespace-collapsing `fields[]` array. Outside a bracket EVERY backslash is
# a literal byte to libpam, so a token containing one cannot be fingerprinted
# without guessing: emit U and fail closed. Every retained byte is hex-encoded
# verbatim, so the fingerprint is injective. Callers must run awk with LC_ALL=C
# so each awk character is exactly one byte.
function normact(a,   v) {
    if (a ~ /=[0-9]+$/) {
        v = a; sub(/^.*=/, "", v); sub(/^0+/, "", v)
        if (v == "") v = "0"
        sub(/[0-9]+$/, v, a)
    }
    return a
}
function argfp(s, ln,   n, i, c, ch, tok, bracket, closed, nt, toks, out, j, k) {
    n = length(s); nt = 0; i = 1
    while (i <= n) {
        c = substr(s, i, 1)
        if (c == " " || c == "\t") { i++; continue }
        tok = ""
        bracket = (c == "[")
        if (bracket) {
            i++    # consume the opening '[': libpam drops it from the value
            closed = 0
            while (i <= n) {
                ch = substr(s, i, 1)
                if (ch == "\\") {
                    if (i >= n || substr(s, i + 1, 1) != "]") {
                        emitU(ln, "unsupported escape in PAM module arguments")
                        uncertain = 1
                        return ""
                    }
                    tok = tok "]"; i += 2; continue
                }
                if (ch == "]") { i++; closed = 1; break }   # consume ']' without including it
                tok = tok ch; i++
            }
            if (!closed) {
                emitU(ln, "unbalanced bracket in PAM module arguments")
                uncertain = 1
                return ""
            }
            if (tok == "") {
                # An empty inner value would collide with "zero arguments";
                # refuse to guess instead of producing a lossy fingerprint.
                emitU(ln, "empty bracket argument in PAM module arguments")
                uncertain = 1
                return ""
            }
        } else {
            while (i <= n) {
                ch = substr(s, i, 1)
                if (ch == " " || ch == "\t") break
                if (ch == "\\") {
                    # libpam does NOT recognise escapes outside brackets: the
                    # backslash is an ordinary byte. Two argv that differ only
                    # by a backslash must not collapse -> fail closed.
                    emitU(ln, "unsupported escape outside bracket in PAM module arguments")
                    uncertain = 1
                    return ""
                }
                tok = tok ch; i++
            }
        }
        toks[++nt] = tok
    }
    out = ""
    for (j = 1; j <= nt; j++) {
        if (j > 1) out = out "."
        for (k = 1; k <= length(toks[j]); k++) out = out sprintf("%02x", ORD[substr(toks[j], k, 1)])
    }
    return out
}
function isfp(b) {
    if (scope == "sudo")
        return (b == "pam_fprintd.so" || b == "rust_fp.so" || b ~ /^fp_pam[^[:space:]]*\.so$/)
    return (b == "pam_fprintd.so")
}
function removable(b, allowed) { return isfp(b) && !allowed }
BEGIN {
    uncertain = 0
    # One byte -> ordinal map (LC_ALL=C is forced by _pam_parse_file). Used by
    # argfp() to hex-encode every argument byte without lossy locale handling.
    for (ORD_i = 0; ORD_i < 256; ORD_i++) ORD[sprintf("%c", ORD_i)] = ORD_i
}
{
    start = FNR
    line = trim(nocmt($0))
    if (line == "") { emitD(start); next }
    bad = 0
    while (line ~ /\\$/) {
        sub(/\\$/, "", line)
        line = trim(line)
        if (getline <= 0) {
            emitU(start, "unterminated continuation")
            uncertain = 1; bad = 1; break
        }
        line = line " " trim(nocmt($0))
    }
    if (bad) next
    # man7 pam.conf: @include/@substack is a stack entry, NOT a fingerprint
    # module and NOT a generic handler for the Python model. Emit I records;
    # the per-group model expands includes and refuses unsupported topologies.
    if (substr(line, 1, 1) == "@") {
        directive = trim(substr(line, 2))
        split(directive, df, /[ \t]+/)
        dctl = df[1]
        if (dctl != "include" && dctl != "substack") {
            emitU(start, "unknown @ directive")
            uncertain = 1
            next
        }
        dtarget = trim(substr(directive, length(dctl) + 1))
        if (dtarget == "") {
            emitU(start, "empty @ include target")
            uncertain = 1
            next
        }
        # @include/@substack are group-agnostic: every management group sees
        # the included lines at this position.
        emitI(start, dctl, dtarget, filetag, "@")
        next
    }

    split(line, fields, /[ \t]+/)
    type = fields[1]
    btype = type; sub(/^-/, "", btype)   # man7 permits -auth/-session prefixes
    if (btype !~ /^(auth|account|password|session|session-noninteractive)$/) {
        emitU(start, "unknown or missing PAM type"); uncertain = 1; next
    }
    rest = trim(substr(line, length(type) + 1))
    if (rest == "") { emitU(start, "missing PAM control"); uncertain = 1; next }

    jumps = ""
    control = ""
    if (substr(rest, 1, 1) == "[") {
        cl = index(rest, "]")
        if (cl == 0) {
            emitU(start, "unbalanced bracket control"); uncertain = 1; next
        }
        br = substr(rest, 2, cl - 2)
        rest = trim(substr(rest, cl + 1))
        # Phase C/#3: the ONLY control normalisations libpam permits are
        # whitespace around `=` and leading zeroes of a numeric action value.
        # `[ success = 01 default = ignore ]` is the same control as
        # `[success=1 default=ignore]`; any other byte is preserved/validated.
        gsub(/[ \t]*=[ \t]*/, "=", br)
        nb = split(br, acts, /[ \t]+/)
        ncontrol = "["
        for (i = 1; i <= nb; i++) {
            if (acts[i] == "") continue
            acts[i] = normact(acts[i])
            if (acts[i] !~ /^[A-Za-z_][A-Za-z0-9_]*=(ignore|bad|die|ok|done|reset|end|[0-9]+)$/) {
                emitU(start, "uncertain bracket control action"); uncertain = 1; bad = 1; break
            }
            ncontrol = ncontrol (ncontrol == "[" ? "" : " ") acts[i]
            if (acts[i] ~ /=[0-9]+$/) {
                value = acts[i]; sub(/^.*=/, "", value)
                jumps = jumps " " value
            }
        }
        if (bad) next
        control = ncontrol "]"
    } else {
        split(rest, f2, /[ \t]+/)
        control = f2[1]
        if (control !~ /^(required|requisite|sufficient|optional|binding|substack|include|omit)$/) {
            emitU(start, "unknown PAM control"); uncertain = 1; next
        }
        rest = trim(substr(rest, length(control) + 1))
    }
    split(rest, mf, /[ \t]+/)
    path = mf[1]
    if (path == "" || index(path, "[") || index(path, "]") || index(path, "=")) {
        emitU(start, "missing or malformed module path"); uncertain = 1; next
    }
    base = path; sub(/^.*\//, "", base)
    count = FNR - start + 1
    # The canonical line WE insert into sudo is the intended single fp rule;
    # it is not "stale" and must survive the post-insert verification.
    allowed = (scope == "sudo" && project_line != "" && line == project_line) ? 1 : 0
    if (control == "include" || control == "substack") {
        # An include/substack is a stack edge, not a handler with a path. Keep
        # the raw type: `auth include X` introduces ONLY auth lines, while
        # `@include X` introduces the lines of every group (man7 pam.conf(5)).
        emitI(start, control, path, filetag, type)
        next
    }
    # Preserve ALL arguments, not just the module path. The awk parser never
    # guesses a jump landing; pam_stack_model.py does that per group.
    args = rest
    sub(/^[ \t]*[^ \t]+/, "", args)
    args = trim(args)
    emitV2(type, control, path, start, filetag, args, removable(base, allowed) ? 1 : 0, allowed, \
        argfp(args, start))
    if (removable(base, allowed)) emitR(start, count, type, base)
}
END {
    if (uncertain) exit 3
    exit 0
}
'
# rc 0 = symlink, 1 = not a symlink, 2 = probe error (never "no").
_pam_common_path_is_link() {
    local rc=0
    sudo test -L "$1" 2> /dev/null
    rc=$?
    case "$rc" in
        0 | 1) return "$rc" ;;
        *) return 2 ;;
    esac
}

# rc 0 = exists, 1 = absent (test -e also reports dangling symlinks as absent),
# 2 = probe error (never "absent").
_pam_common_path_exists() {
    local rc=0
    sudo test -e "$1" 2> /dev/null
    rc=$?
    case "$rc" in
        0 | 1) return "$rc" ;;
        *) return 2 ;;
    esac
}

# $1=path, $2=caller-owned output file, $3=scope (common|sudo),
# $4=filetag (defaults to the basename). rc 0=parsed, 2=unreadable, 3=uncertain.
# The redirect is into a mktemp file owned by the CALLER (never root), so a
# non-root installer can read the records back (PAM-19/41 precedent).
_pam_parse_file() {
    local rc=0 scope="${3:-common}" tag="${4:-$(basename -- "$1")}" project="${5:-}"
    # The snapshot buffer is caller-owned; `sudo test -r` checks the REAL uid
    # (which cannot read a 0600 non-root buffer once escalated), so prefer the
    # local probe and only escalate for root-only PAM files (PAM-19).
    [ -r "$1" ] || sudo test -r "$1" 2> /dev/null || return 2
    # LC_ALL=C is set by `env` as the COMMAND sudo runs, not as a sudo variable
    # assignment: the test sudo stub execs "$@" verbatim, so a `sudo LC_ALL=C
    # awk` would try to execute a file literally named "LC_ALL=C". Going
    # through env also keeps the byte-ordinal map deterministic when the awk
    # implementation (e.g. gawk) sanitises its inherited environment.
    # shellcheck disable=SC2024 # caller-owned buffer, not a root-owned redirect
    sudo env LC_ALL=C awk -v scope="$scope" -v filetag="$tag" -v project_line="$project" \
        "$_PAM_AWK_PARSER" "$1" > "$2" 2> /dev/null || rc=$?
    case "$rc" in
        0 | 3) return "$rc" ;;
        *) return 2 ;;
    esac
}

_pam_records_have_fp() {
    grep -q '^R' "$1"
}

# Human-readable U reasons for fail-closed logs: a bare "uncertain syntax"
# hides WHY (e.g. a jump landing that became END), which matters for audits.
_pam_records_uncertain_reasons() {
    awk -F '\t' '$1 == "U" { printf "line %s: %s; ", $2, $3 }' "$1"
}

# Phase C/#3: an exact model descriptor must be explicitly allowlisted before
# an ADDITIONAL non-fp rule may appear. The allowlist is empty by default, so
# "an external tool may add a rule" (Phase A) is no longer true: convergence
# now has a ZERO-ADDITION postcondition. Matching a full P descriptor is the
# Phase A model proof of that rule's identity (group/instance/control/argsfp/
# landing are all part of it); the surviving baseline must still pass the
# multiset + ordered-subsequence proof below.
_pam_nonfp_addition_allowed() {
    local key="$1"
    [ -n "$key" ] || return 1
    # LITERAL whole-line match. A `case ... in *$key*)` pattern (or any other
    # glob/regex interpretation of $key) lets a crafted descriptor containing
    # `*` match a DIFFERENT allowlisted rule and fail open. -Fxq with `--`
    # also keeps a key beginning with `-` from being read as an option.
    grep -Fxq -- "$key" <<< "$_PAM_NONFP_ADDITION_ALLOWLIST"
}

# $1=one full P descriptor, $2=replacement argsfp. Emit the descriptor with
# BOTH argsfp slots (field 6 of the `|`-joined instance id and tab field 9)
# set to $2; every other byte is untouched. A malformed descriptor returns 1
# so a shape key can never be built from an untrusted/partial line.
# Re-review #20 finding #1: validate the WHOLE descriptor shape, not just the
# instance-id split. A short/extra tab field, a non-boolean dash/fp flag or a
# non-hex/mismatched argsfp is untrusted input and must fail closed instead of
# being rewritten into a plausible-looking shape key.
_pam_nonfp_descriptor_with_argsfp() {
    awk -F '\t' -v afp="$2" '
        BEGIN {
            OFS = "\t"
            afp_re = "^(([0-9a-f][0-9a-f])+(\\.([0-9a-f][0-9a-f])+)*)?$"
        }
        {
            if ($1 != "P" || NF != 12 || split($4, p, "|") != 7) exit 1
            if ($9 !~ afp_re || p[6] !~ afp_re || p[6] != $9) exit 1
            if ($6 !~ /^[01]$/ || $10 !~ /^[01]$/) exit 1
            if (p[1] == "" || p[2] == "" || p[4] == "" || p[5] == "" || p[7] == "") exit 1
            p[6] = afp
            key = p[1]
            for (i = 2; i <= 7; i++) key = key "|" p[i]
            $4 = key
            $9 = afp
            print
        }
    ' <<< "$1"
}

# Expanded-service variant of the shape key above: redact BOTH argsfp slots,
# the field-2 service token and the instance-path token. The path must be the
# exact service or that service plus one safe suffix, and must agree in BOTH
# instance ids; any disagreement or malformed field fails closed.
_pam_nonfp_descriptor_expanded_shape() {
    awk -F '\t' -v afp="$2" '
        BEGIN {
            OFS = "\t"
            afp_re = "^(([0-9a-f][0-9a-f])+(\\.([0-9a-f][0-9a-f])+)*)?$"
            svc_re = "^[A-Za-z0-9._-]+$"
        }
        {
            if ($1 != "P" || NF != 12 || split($4, p, "|") != 7 \
                || split($11, q, "|") != 7) exit 1
            if ($9 !~ afp_re || p[6] !~ afp_re || p[6] != $9) exit 1
            if ($6 !~ /^[01]$/ || $10 !~ /^[01]$/) exit 1
            svc = $2
            path = p[3]
            if (svc !~ svc_re || path != q[3]) exit 1
            if (path != svc) {
                # A service may use one safe suffix in the instance path,
                # e.g. `su-l` publishes `su-l/su`. Require the exact service
                # prefix followed by a single slash and one safe token; a
                # different service or a multi-component path fails closed.
                if (substr(path, 1, length(svc) + 1) != svc "/") exit 1
                if (substr(path, length(svc) + 2) !~ svc_re) exit 1
            }
            if (p[1] == "" || p[2] == "" || p[4] == "" || p[5] == "" \
                || p[7] == "" || q[1] == "" || q[2] == "" || q[4] == "" \
                || q[5] == "" || q[7] == "") exit 1
            p[3] = "<service-path>"
            q[3] = "<service-path>"
            p[6] = afp
            $2 = "<service>"
            $4 = p[1]
            for (i = 2; i <= 7; i++) $4 = $4 "|" p[i]
            $9 = afp
            $11 = q[1]
            for (i = 2; i <= 7; i++) $11 = $11 "|" q[i]
            print
        }
    ' <<< "$1"
}

# $1=one expected P descriptor. If it matches a built-in convergence entry
_pam_nonfp_apply_known_convergence() {
    local line="$1" shape afp candidate i
    shape="$(_pam_nonfp_descriptor_with_argsfp "$line" '<argsfp>')" || {
        printf '%s\n' "$line"
        return 0
    }
    [ -n "$shape" ] || {
        printf '%s\n' "$line"
        return 0
    }
    afp="$(awk -F '\t' '
        BEGIN { afp_re = "^(([0-9a-f][0-9a-f])+(\\.([0-9a-f][0-9a-f])+)*)?$" }
        $1 == "P" && NF == 12 && $9 ~ afp_re { print $9 }
    ' <<< "$line")"
    [ -n "$afp" ] || {
        printf '%s\n' "$line"
        return 0
    }
    # The model derives both slots from the same rule; if they disagree this is
    # not a descriptor we may rewrite.
    candidate="$(_pam_nonfp_descriptor_with_argsfp "$line" "$afp")" || {
        printf '%s\n' "$line"
        return 0
    }
    [ "$candidate" = "$line" ] || {
        printf '%s\n' "$line"
        return 0
    }
    for i in "${!_PAM_NONFP_CONVERGENCE_SHAPES[@]}"; do
        # Quoted [ = ] is literal string equality: no glob, no regex and no
        # substring match. A near-miss key cannot hit this entry.
        if [ "$shape" = "${_PAM_NONFP_CONVERGENCE_SHAPES[i]}" ] \
            && [ "$afp" = "${_PAM_NONFP_CONVERGENCE_OLD[i]}" ]; then
            _pam_nonfp_descriptor_with_argsfp "$line" "${_PAM_NONFP_CONVERGENCE_NEW[i]}"
            return 0
        fi
    done
    # Reverse-caller closure expands one shared rule into one descriptor per
    # upstream service. The same real-tool convergence then appears with a
    # service token in field 2 and a service path (service, optionally with one
    # safe suffix such as su-l/su) in the third instance-id component.
    expanded_shape="$(_pam_nonfp_descriptor_expanded_shape "$line" '<argsfp>')" || {
        printf '%s\n' "$line"
        return 0
    }
    [ -n "$expanded_shape" ] || {
        printf '%s\n' "$line"
        return 0
    }
    for i in "${!_PAM_NONFP_CONVERGENCE_EXPANDED_SHAPES[@]}"; do
        if [ "$expanded_shape" = "${_PAM_NONFP_CONVERGENCE_EXPANDED_SHAPES[i]}" ] \
            && [ "$afp" = "${_PAM_NONFP_CONVERGENCE_EXPANDED_OLD[i]}" ]; then
            # Rewrite only the argsfp slots; keep the original service and
            # every other byte of the descriptor untouched.
            _pam_nonfp_descriptor_with_argsfp "$line" "${_PAM_NONFP_CONVERGENCE_EXPANDED_NEW[i]}"
            return 0
        fi
    done
    printf '%s\n' "$line"
}

# $1=newline-separated expected descriptors, $2=live descriptors.
# Keys are the FULL Phase A per-group P descriptors, including group, unique
# instance id, control, argsfp and numeric-jump landing.
# Checks, in this order (so an added rule that also shifts a landing is still
# reported as the pre-existing "jump endpoint changed" failure):
#   1. every baseline key is still present (keyed multiset, via comm);
#   2. NO new key appears unless it is explicitly allowlisted;
#   3. the baseline remains an ordered SUBSEQUENCE (monotonic cursor).
# rc 0 = proof passed. rc 1 = a baseline key is gone OR an unexpected addition
# appeared (see _PAM_NONFP_FAILURE_KIND). rc 2 = pure reorder.
_pam_nonfp_seq_contains() {
    local expected="$1" actual="$2" e a missing extra token found
    local line rewritten effective="" oldfp newfp
    local -a ea=() aa=()
    _PAM_NONFP_FAILURE_KIND=""
    _PAM_NONFP_FAILURE_DETAIL=""
    # Apply ONLY the built-in known convergence rewrite to the EXPECTED key set
    # before the multiset / zero-addition / ordered-subsequence proof. Every
    # other byte must still match exactly; the operator-supplied ADDITION
    # allowlist below is untouched and still governs NEW keys only.
    while IFS= read -r line; do
        [ -n "$line" ] || continue
        rewritten="$(_pam_nonfp_apply_known_convergence "$line")"
        if [ "$rewritten" != "$line" ]; then
            # The helper runs in a command substitution (subshell), so derive
            # the audit values in THIS shell from the two descriptors instead
            # of relying on a global the helper cannot write back.
            oldfp="$(awk -F '\t' '
                BEGIN { afp_re = "^(([0-9a-f][0-9a-f])+(\\.([0-9a-f][0-9a-f])+)*)?$" }
                $1 == "P" && NF == 12 && $9 ~ afp_re { print $9 }
            ' <<< "$line")"
            newfp="$(awk -F '\t' '
                BEGIN { afp_re = "^(([0-9a-f][0-9a-f])+(\\.([0-9a-f][0-9a-f])+)*)?$" }
                $1 == "P" && NF == 12 && $9 ~ afp_re { print $9 }
            ' <<< "$rewritten")"
            log_info "known convergence arg rewrite accepted for non-fp PAM rule ($oldfp -> $newfp); try_first_pass was only meaningful behind the removed fingerprint module."
        fi
        effective+="$rewritten"$'\n'
    done <<< "$expected"
    expected="$effective"
    e="$(_pam_tmp_file)" || return 2
    a="$(_pam_tmp_file)" || return 2
    printf '%s\n' "$expected" | grep -v '^$' | LC_ALL=C sort > "$e"
    printf '%s\n' "$actual" | grep -v '^$' | LC_ALL=C sort > "$a"
    missing="$(comm -23 "$e" "$a")"
    extra="$(comm -13 "$e" "$a")"
    rm -f -- "$e" "$a"
    if [ -n "$missing" ]; then
        _PAM_NONFP_FAILURE_KIND="missing"
        _PAM_NONFP_FAILURE_DETAIL="$(printf '%s\n' "$missing" | head -n 1)"
        return 1
    fi
    while IFS= read -r token; do
        [ -n "$token" ] || continue
        if ! _pam_nonfp_addition_allowed "$token"; then
            _PAM_NONFP_FAILURE_KIND="addition"
            _PAM_NONFP_FAILURE_DETAIL="$token"
            return 1
        fi
    done <<< "$extra"
    token=""
    while IFS= read -r token; do
        [ -n "$token" ] || continue
        ea+=("$token")
    done <<< "$expected"
    while IFS= read -r token; do
        [ -n "$token" ] || continue
        aa+=("$token")
    done <<< "$actual"
    # Monotonic cursor: a baseline token may only match an actual slot at or
    # AFTER the cursor, and a successful match advances the cursor. The old
    # used[] array allowed arbitrary pairwise matches, so [A,B] accepted
    # [B,A] and a pure swap of two non-fp rules was silently approved.
    local i cursor=0
    for token in "${ea[@]}"; do
        found=0
        for ((i = cursor; i < ${#aa[@]}; i++)); do
            if [ "${aa[i]}" = "$token" ]; then
                cursor=$((i + 1))
                found=1
                break
            fi
        done
        if [ "$found" -eq 1 ]; then continue; fi
        _PAM_NONFP_FAILURE_KIND="order"
        _PAM_NONFP_FAILURE_DETAIL="$token"
        return 2
    done
    return 0
}

# --- per-management-group model glue (re-review #19 finding #1) -------------
# The awk parser emits raw V/I/R facts only. These helpers build a manifest of
# parsed service files (plus their @include closure) and hand it to the Python
# model. All buffers are caller-owned; no live PAM file is read by Python.
_pam_model_workdir() {
    # Use the SAME mktemp template shape as _pam_tmp_file(): PAM-29 pins that
    # every temp request is made through the private TMPDIR seam, and the
    # fault-injection stub inspects the first argument.
    local path
    path="$(_pam_tmp_file)" || return 1
    rm -f -- "$path" || return 1
    mkdir -- "$path" || return 1
    printf '%s\n' "$path"
}

# Depth cap for the resolved @include closure. MUST match MAX_INCLUDE_DEPTH in
# lib/pam_stack_model.py: if the shell expands fewer levels than the model can
# represent, a deep include is left as an opaque boundary and a later rewrite
# of that deep rule is invisible to T3's zero-addition/argsfp gate (fail open).
_PAM_MODEL_MAX_INCLUDE_DEPTH=12

# $1=work dir, $2=manifest output, rest: "<records-file>|<filetag>" specs.
# Parses @include targets from the same PAM dir up to _PAM_MODEL_MAX_INCLUDE_DEPTH.
# An include target that is genuinely unavailable becomes an opaque boundary
# which the model refuses to jump into instead of guessing a landing. An
# include target that EXISTS but cannot be resolved within the depth cap is a
# DIFFERENT case: it is unsupported and fails closed (rc 1), never an opaque
# boundary -- otherwise depth-limited rules would be silently unmodelled.
_pam_model_manifest() {
    local work="$1" manifest="$2" spec rec tag line kind start target
    local target_file target_rec exists=0 depth=0
    shift 2
    printf '%s\n' "$_PAM_MODEL_SCHEMA" > "$manifest" || return 1
    local -a queue=() next=()
    for spec in "$@"; do
        rec="${spec%%|*}"
        tag="${spec#*|}"
        printf '%s\t%s\n' "$tag" "$rec" >> "$manifest" || return 1
        queue+=("$rec|$tag")
    done
    # Round N resolves level-N files (the roots are level 0). Processing the
    # level-MAX round is required so that an include coming OUT of the deepest
    # representable file is detected rather than silently left unresolved.
    while [ "$depth" -le "$_PAM_MODEL_MAX_INCLUDE_DEPTH" ] && [ "${#queue[@]}" -gt 0 ]; do
        next=()
        for spec in "${queue[@]}"; do
            rec="${spec%%|*}"
            tag="${spec#*|}"
            # I <start> <kind> <target> <filetag> <scope>; the model reads the
            # final field to decide which management groups this applies to.
            while IFS=$'\t' read -r kind start _ target _; do
                [ "$kind" = "I" ] || continue
                case "$target" in
                    '' | */* | *..*)
                        log_error "Unsupported PAM include target '$target' in $tag; refusing to modify PAM configuration."
                        return 1
                        ;;
                esac
                # A cycle is detected by the Python model via its include path.
                grep -qF -- "$target"$'\t' "$manifest" && continue
                target_file="$_PAM_DIR/$target"
                [ -f "$target_file" ] || continue
                if [ "$depth" -eq "$_PAM_MODEL_MAX_INCLUDE_DEPTH" ]; then
                    log_error "PAM include '$target' in $tag exceeds the modelled depth of $_PAM_MODEL_MAX_INCLUDE_DEPTH; refusing to modify PAM configuration."
                    return 1
                fi
                target_rec="$work/rec.$target.$depth"
                _pam_parse_file "$target_file" "$target_rec" common "$target" || {
                    log_error "Could not parse included PAM file $target_file; refusing to modify PAM configuration."
                    rm -f -- "$target_rec"
                    return 1
                }
                printf '%s\t%s\n' "$target" "$target_rec" >> "$manifest" || return 1
                next+=("$target_rec|$target")
            done < "$rec"
        done
        if [ "${#next[@]}" -gt 0 ]; then queue=("${next[@]}"); else queue=(); fi
        depth=$((depth + 1))
    done
    # Belt and braces: never hand the model a manifest whose closure is still
    # open because of the depth cap.
    if [ "${#queue[@]}" -gt 0 ]; then
        log_error "PAM include closure is still unresolved after $_PAM_MODEL_MAX_INCLUDE_DEPTH levels; refusing to modify PAM configuration."
        return 1
    fi
    return 0
}

# $1=manifest, $2=output, $3=optional --nonfp
_pam_model_descriptors() {
    local nonfp="${3:-}"
    python3 "$_PAM_MODEL_HELPER" descriptors "$1" $nonfp > "$2"
}

# $1=records file, stdout=planned records. The FILTER lives in the same Python
# parser that consumes the manifest (re-review #20 finding #1): shell must not
# hard-code a V field position when a raw TAB could once have shifted it.
# plan mode validates EVERY record strictly and fails closed (rc 2) on a
# malformed V2/I/R/U/D row, so no unvalidated record reaches the proof.
_pam_model_plan() {
    python3 "$_PAM_MODEL_HELPER" plan "$1"
}

# $1=pre manifest, $2=post manifest, $3=label, $4=optional canonical line.
_pam_model_prove() {
    local pre="$1" post="$2" label="$3" canonical="${4:-}" rc=0 reason=""
    if [ -n "$canonical" ]; then
        reason="$(python3 "$_PAM_MODEL_HELPER" prove --canonical "$canonical" "$pre" "$post" 2>&1)" || rc=$?
    else
        reason="$(python3 "$_PAM_MODEL_HELPER" prove "$pre" "$post" 2>&1)" || rc=$?
    fi
    if [ "$rc" -ne 0 ]; then
        log_error "PAM stack transformation is not provably safe for $label (rc $rc): $reason"
        return 1
    fi
    return 0
}

# --- re-review #20 finding #2: affected-service dependency graph ------------
# The old preflight followed ONLY forward include edges from the five common-*
# files.  An upstream service that includes a modified common-* file was never
# modelled, so a numeric jump crossing into the changed child and an fp rule
# reachable only through a custom include were invisible.  We now enumerate all
# service files AND symlink service entries (including hidden ones referenced
# by an include), derive reverse caller edges from the same I records, close
# over roots (common-* + sudo) in BOTH directions, and prove the WHOLE affected
# set in one batched transformation proof BEFORE any mutation.
_PAM_MODEL_AFFECTED_HEADER='# pam-model-affected'
_PAM_MODEL_OPAQUE_HEADER='# pam-model-opaque-includes'
_PAM_GRAPH_WORK=""

# Managed roots (common-* and sudo) keep their historical symlink policy: a
# symlinked common-* without an active module is backed up/restored as a link,
# and one WITH an active module is refused explicitly by _pam_graph_add_root.
_pam_graph_is_managed_tag() { # $1=tag
    local tag="$1" base
    for base in "${_PAM_COMMON_BASES[@]}"; do
        [ "$tag" = "$base" ] && return 0
    done
    [ "$tag" = sudo ] && return 0
    return 1
}

# rc 0 = safe service entry, 1 = unsafe (logged).  A symlink service entry that
# resolves outside the PAM dir must be rejected here: -type f enumeration used
# to skip it, so its reverse-caller include edge and numeric jump were absent
# from the graph and the install silently changed its landing (P1).
_pam_graph_entry_ok() { # $1=tag $2=find type (f|l)
    local tag="$1" kind="$2" path resolved root
    _pam_graph_is_managed_tag "$tag" && return 0
    [ "$kind" = l ] || return 0
    path="$_PAM_DIR/$tag"
    resolved="$(readlink -m -- "$path" 2> /dev/null)" || resolved=""
    [ -n "$resolved" ] || {
        log_error "Could not resolve the PAM service symlink '$tag'; failing closed."
        return 1
    }
    root="$(cd -- "$_PAM_DIR" && pwd -P)" || {
        log_error "Could not resolve the PAM directory; failing closed."
        return 1
    }
    case "$resolved" in
        "$root"/*) return 0 ;;
        *)
            log_error "PAM service symlink '$tag' is a symlink escaping the PAM directory; refusing to modify PAM configuration."
            return 1
            ;;
    esac
}

# rc 0 = safe include target, 1 = unsafe (logged).  Absolute paths, parent
# components and symlinks resolving outside the PAM dir are refused instead of
# being treated as opaque boundaries.
_pam_graph_include_target_ok() {
    local target="$1" src="$2" path resolved root
    case "$target" in
        '' | */* | *..*)
            log_error "Unsupported PAM include target '$target' in $src; refusing to modify PAM configuration."
            return 1
            ;;
    esac
    # Unmanaged include targets that are symlinks escaping the PAM dir are
    # never accepted; managed roots keep _pam_graph_add_root's legacy policy.
    _pam_graph_is_managed_tag "$target" && return 0
    path="$_PAM_DIR/$target"
    if [ -L "$path" ]; then
        resolved="$(readlink -m -- "$path" 2> /dev/null)" || resolved=""
        [ -n "$resolved" ] || {
            log_error "Could not resolve the PAM include symlink '$target' in $src; failing closed."
            return 1
        }
        root="$(cd -- "$_PAM_DIR" && pwd -P)" || return 1
        case "$resolved" in
            "$root"/*) ;;
            *)
                log_error "PAM include '$target' in $src is a symlink escaping the PAM directory; refusing to modify PAM configuration."
                return 1
                ;;
        esac
    fi
    return 0
}

# Append forward include edges from one parsed records file.  I records carry
# the scope in their final field; both @include and type-prefixed directives
# are dependencies, so a caller is affected even when its own group does not
# expand the changed lines.
_pam_graph_add_edges() { # $1=records $2=source tag $3=edges output
    local records="$1" src="$2" edges="$3" kind start _etype target tag scope
    while IFS=$'\t' read -r kind start _etype target tag scope; do
        [ "$kind" = "I" ] || continue
        _pam_graph_include_target_ok "$target" "$src" || return 1
        printf '%s\t%s\n' "$src" "$target" >> "$edges" || return 1
    done < "$records"
    return 0
}

_pam_graph_add_root() { # $1=work $2=file $3=tag
    local work="$1" file="$2" tag="$3" rec="$1/parsed.$3" rc=0 is_link=0
    if [ ! -e "$file" ] && [ ! -L "$file" ]; then
        return 0
    fi
    # A regular root inside the PAM dir was already parsed by the enumeration.
    grep -qxF -- "$tag" "$work/services" && return 0
    _pam_common_path_is_link "$file" || is_link=$?
    case "$is_link" in
        0 | 1) ;;
        *)
            log_error "Could not probe whether $file is a symlink; failing closed."
            return 1
            ;;
    esac
    # A dangling root symlink carries no active module and is tracked/restored
    # as a link by the snapshot layer (PAM-52); it has no records to model.
    if [ "$is_link" -eq 0 ] && [ ! -e "$file" ]; then
        return 0
    fi
    _pam_parse_file "$file" "$rec" common "$tag" || rc=$?
    case "$rc" in
        0) ;;
        3)
            log_error "Uncertain PAM rule syntax in $file ($(_pam_records_uncertain_reasons "$rec")); refusing to modify PAM configuration."
            return 1
            ;;
        *)
            log_error "Could not read $file through sudo while building the PAM dependency graph; failing closed."
            return 1
            ;;
    esac
    # Keep the historical, explicit symlink+active-fp refusal (PAM-58): it is
    # not a topology gap but a file we cannot strip without replacing the link.
    if [ "$is_link" -eq 0 ] && _pam_records_have_fp "$rec"; then
        log_error "Symlinked $file contains an active pam_fprintd.so module line; refusing to install because it cannot be stripped without replacing the link (the GDM claim race would remain)."
        return 1
    fi
    _pam_graph_add_edges "$rec" "$tag" "$work/edges" || return 1
    return 0
}

_pam_graph_file_for_tag() {
    case "$1" in
        sudo) printf '%s\n' "$_PAM_SUDO_PATH" ;;
        *) printf '%s\n' "$_PAM_DIR/$1" ;;
    esac
}

# --- re-review #23 finding #1: symlink alias -> managed root identity --------
# A symlink service entry whose normalized realpath IS a managed root is not an
# independent service: an atomic replace of that root changes what the alias
# reads.  The identity lives in a SEPARATE map ($work/aliases:
# ``aliasTag<TAB>managedTag``); it is NEVER written to $work/edges and NEVER
# expanded as a PAM include.  The alias keeps its own filetag and its own
# records; only those records must be re-planned like the root's records.
#
# Fail closed on ANY ambiguity BEFORE the first mutation: duplicate realpaths
# among managed roots, unresolved/ELOOP symlinks, escapes from the PAM dir,
# hard links (same dev:ino as a root), aliases to sudo, byte differences and
# parsed-record differences.  The alias file itself is never rewritten.

# $1=work, $2=alias tag, $3=managed root tag
_pam_graph_alias_matches_root() {
    local work="$1" tag="$2" root="$3"
    local path rootpath alias_rec="$work/alias.check.$2" root_rec="$work/alias.root.$2"
    path="$_PAM_DIR/$tag"
    rootpath="$(_pam_graph_file_for_tag "$root")"
    sudo cmp -s -- "$path" "$rootpath" || {
        log_error "PAM alias '$tag' bytes differ from managed root '$root'; refusing to plan it as an alias; failing closed."
        return 1
    }
    # Parse the alias with the ROOT's filetag: identical bytes must then yield
    # byte-identical records.  This is the fail-closed parsed-record check; the
    # alias's own records (with its own filetag) stay in $work/parsed.$tag.
    _pam_parse_file "$path" "$alias_rec" common "$root" || {
        log_error "Could not parse PAM alias '$tag' under the managed root identity; failing closed."
        return 1
    }
    _pam_parse_file "$rootpath" "$root_rec" common "$root" || {
        log_error "Could not parse managed PAM root '$root' for alias validation; failing closed."
        return 1
    }
    cmp -s -- "$alias_rec" "$root_rec" || {
        log_error "PAM alias '$tag' parsed records differ from managed root '$root'; failing closed."
        return 1
    }
    return 0
}

# $1=work; writes $work/aliases (alias<TAB>managedTag), sort -u
_pam_graph_aliases() {
    local work="$1" name kind path real rootpath rootreal roots_dir tag devino
    local -A root_by_real=()
    local -A root_devino=()
    : > "$work/aliases" || return 1
    roots_dir="$(cd -- "$_PAM_DIR" && pwd -P)" || {
        log_error "Could not resolve the PAM directory while building the alias identity map; failing closed."
        return 1
    }
    for tag in "${_PAM_COMMON_BASES[@]}" sudo; do
        rootpath="$(_pam_graph_file_for_tag "$tag")"
        [ -e "$rootpath" ] || [ -L "$rootpath" ] || continue
        # A dangling root symlink has no active module and keeps its historical
        # backup/restore policy (PAM-52/44): there is no identity to alias.
        [ -e "$rootpath" ] || continue
        real="$(readlink -m -- "$rootpath" 2> /dev/null)" || real=""
        [ -n "$real" ] || {
            log_error "Could not resolve managed PAM root '$tag'; failing closed."
            return 1
        }
        if [ -n "${root_by_real["$real"]:-}" ]; then
            log_error "Managed PAM roots '${root_by_real["$real"]}' and '$tag' resolve to the same path '$real'; alias identity is ambiguous; failing closed."
            return 1
        fi
        root_by_real["$real"]="$tag"
        devino="$(sudo stat -L -c '%d %i' -- "$rootpath" 2> /dev/null)" || {
            log_error "Could not stat managed PAM root '$tag'; failing closed."
            return 1
        }
        [ -n "$devino" ] || {
            log_error "Empty dev:inode for managed PAM root '$tag'; failing closed."
            return 1
        }
        root_devino["$tag"]="$devino"
    done
    # A regular file sharing an inode with a managed root cannot be represented
    # by a realpath alias: an in-place write would reach both names.  Refuse it.
    while IFS=$'\t' read -r name kind; do
        [ -n "$name" ] && [ "$kind" = "f" ] || continue
        path="$_PAM_DIR/$name"
        devino="$(sudo stat -L -c '%d %i' -- "$path" 2> /dev/null)" || continue
        [ -n "$devino" ] || continue
        for tag in "${!root_devino[@]}"; do
            [ "$name" = "$tag" ] && continue
            if [ "$devino" = "${root_devino["$tag"]}" ]; then
                log_error "PAM service '$name' is a hard link to managed root '$tag'; refusing to model its identity; failing closed."
                return 1
            fi
        done
    done < "$work/entries"
    while IFS=$'\t' read -r name kind; do
        [ -n "$name" ] && [ "$kind" = "l" ] || continue
        _pam_graph_is_managed_tag "$name" && continue
        path="$_PAM_DIR/$name"
        [ -e "$path" ] || continue # dangling links are refused by _pam_graph_entry_ok
        resolved="$(readlink -m -- "$path" 2> /dev/null)" || resolved=""
        [ -n "$resolved" ] || {
            log_error "Could not resolve PAM service symlink '$name' (loop or unreadable target); failing closed."
            return 1
        }
        case "$resolved" in
            "$roots_dir"/*) ;;
            *)
                log_error "PAM alias '$name' resolves outside the PAM directory; failing closed."
                return 1
                ;;
        esac
        tag="${root_by_real["$resolved"]:-}"
        [ -n "$tag" ] || continue
        if [ "$tag" = sudo ]; then
            log_error "PAM alias '$name' resolves to the managed sudo target; refusing to alias the canonical insertion; failing closed."
            return 1
        fi
        _pam_graph_alias_matches_root "$work" "$name" "$tag" || return 1
        printf '%s\t%s\n' "$name" "$tag" >> "$work/aliases" || return 1
    done < "$work/entries"
    sort -u -o "$work/aliases" -- "$work/aliases" || return 1
    return 0
}

# Re-derive the FROZEN alias identity against LIVE files during verification.
# The preflight map is authoritative: a moved/broken/replaced alias must fail
# closed instead of silently dropping out of the proven affected set.
# $1=work, $2=frozen aliases file
_pam_graph_verify_aliases() {
    local work="$1" frozen="$2" tag root path rootpath real rootreal roots_dir
    : > "$work/aliases" || return 1
    [ -f "$frozen" ] || return 0
    roots_dir="$(cd -- "$_PAM_DIR" && pwd -P)" || {
        log_error "Could not resolve the PAM directory while verifying aliases; failing closed."
        return 1
    }
    while IFS=$'\t' read -r tag root; do
        [ -n "$tag" ] && [ -n "$root" ] || continue
        path="$_PAM_DIR/$tag"
        rootpath="$(_pam_graph_file_for_tag "$root")"
        sudo test -L "$path" 2> /dev/null || {
            log_error "Frozen PAM alias '$tag' is no longer a symlink; failing closed."
            return 1
        }
        real="$(readlink -m -- "$path" 2> /dev/null)" || real=""
        rootreal="$(readlink -m -- "$rootpath" 2> /dev/null)" || rootreal=""
        [ -n "$real" ] && [ "$real" = "$rootreal" ] || {
            log_error "Frozen PAM alias '$tag' no longer resolves to managed root '$root'; failing closed."
            return 1
        }
        case "$real" in
            "$roots_dir"/*) ;;
            *)
                log_error "Frozen PAM alias '$tag' escapes the PAM directory; failing closed."
                return 1
                ;;
        esac
        _pam_graph_alias_matches_root "$work" "$tag" "$root" || return 1
        printf '%s\t%s\n' "$tag" "$root" >> "$work/aliases" || return 1
    done < "$frozen"
    return 0
}

# Parse ONE service entry into the graph. The tag is the directory entry name,
# so a symlink alias gets its OWN records (and therefore its own affected-set
# membership and fp verdict) instead of being treated as an opaque boundary.
_pam_graph_parse_service() { # $1=work $2=tag
    local work="$1" tag="$2" rc=0
    local rec="$work/parsed.$2"
    _pam_parse_file "$_PAM_DIR/$tag" "$rec" common "$tag" || rc=$?
    case "$rc" in
        0) ;;
        3)
            log_error "Uncertain PAM rule syntax in service $tag ($(_pam_records_uncertain_reasons "$rec")); refusing to modify PAM configuration."
            return 1
            ;;
        *)
            log_error "Could not read PAM service file $_PAM_DIR/$tag; failing closed."
            return 1
            ;;
    esac
    printf '%s\n' "$tag" >> "$work/services" || return 1
    _pam_graph_add_edges "$rec" "$tag" "$work/edges" || return 1
    return 0
}

# Enumerate and parse EVERY service entry in the PAM dir: regular files,
# symlinks (including ones pointing outside, which fail closed) and ALL hidden
# files/symlinks. A hidden service that merely INCLUDES common-auth is still a
# reverse caller: its numeric jump can change when the child is modified, even
# when nobody includes it. Discovering hidden files only via I records leaves
# that jump unmodelled (fail-open). Unreadable files and U records are
# fail-closed; enumeration errors are never downgraded to "no services".
_pam_graph_collect() { # $1=work
    local work="$1" name kind target added=0 base
    : > "$work/services" || return 1
    : > "$work/entries" || return 1
    # shellcheck disable=SC2024 # caller-owned buffer, not a root-owned redirect
    if ! sudo find "$_PAM_DIR" -mindepth 1 -maxdepth 1 \( -type f -o -type l \) \
        -printf '%f\t%y\n' > "$work/entries" 2> "$work/enum.err"; then
        log_error "Could not enumerate PAM service files in $_PAM_DIR ($(tr '\n' ' ' < "$work/enum.err")); failing closed."
        return 1
    fi
    cut -f1 -- "$work/entries" | sort -u > "$work/entry.tags" || return 1
    : > "$work/edges" || return 1
    while IFS=$'\t' read -r name kind; do
        [ -n "$name" ] || continue
        _pam_graph_entry_ok "$name" "$kind" || return 1
        # Hidden entries are parsed like any other service: they can be
        # reverse callers with numeric jumps even when NO I record names them.
        # Managed roots keep their symlink policy in _pam_graph_add_root.
        _pam_graph_is_managed_tag "$name" && continue
        _pam_graph_parse_service "$work" "$name" || return 1
    done < "$work/entries"
    for base in "${_PAM_COMMON_BASES[@]}"; do
        _pam_graph_add_root "$work" "$_PAM_DIR/$base" "$base" || return 1
    done
    _pam_graph_add_root "$work" "$_PAM_SUDO_PATH" sudo || return 1
    # Fixed point: any include target that EXISTS in the PAM dir but was not
    # seeded (a hidden service file or a hidden symlink) must be parsed and
    # added, never silently dropped as an opaque boundary.
    while :; do
        added=0
        cp -- "$work/edges" "$work/edges.scan" || return 1
        while IFS=$'\t' read -r _src target; do
            [ -n "$target" ] || continue
            [ -f "$work/parsed.$target" ] && continue
            _pam_graph_is_managed_tag "$target" && continue
            grep -qxF -- "$target" "$work/entry.tags" || continue
            kind="$(awk -F '\t' -v t="$target" '$1 == t {print $2; exit}' "$work/entries")"
            _pam_graph_entry_ok "$target" "$kind" || return 1
            _pam_graph_parse_service "$work" "$target" || return 1
            added=1
        done < "$work/edges.scan"
        [ "$added" -eq 0 ] && break
    done
    sort -u -o "$work/edges" -- "$work/edges" || return 1
    # Fail-closed identity map BEFORE any mutation. Alias relations are kept
    # separate from the include-edge file and never expanded as includes.
    _pam_graph_aliases "$work" || return 1
    return 0
}

_pam_graph_roots() { # $1=work; roots = common-*, sudo and symlink aliases of them
    local work="$1" base tag
    : > "$work/roots" || return 1
    for base in "${_PAM_COMMON_BASES[@]}"; do
        [ -e "$_PAM_DIR/$base" ] || [ -L "$_PAM_DIR/$base" ] || continue
        printf '%s\n' "$base" >> "$work/roots" || return 1
    done
    if [ -e "$_PAM_SUDO_PATH" ] || [ -L "$_PAM_SUDO_PATH" ]; then
        printf 'sudo\n' >> "$work/roots" || return 1
    fi
    # An alias IS the managed root's bytes under another name, so it is a root
    # for the closure too: callers that include the alias must join the
    # affected set (the existing reverse closure then still applies).
    [ -f "$work/aliases" ] || return 0
    while IFS=$'\t' read -r tag _root; do
        [ -n "$tag" ] || continue
        [ -e "$_PAM_DIR/$tag" ] || [ -L "$_PAM_DIR/$tag" ] || continue
        printf '%s\n' "$tag" >> "$work/roots" || return 1
    done < "$work/aliases"
    return 0
}

_pam_graph_affected() { # $1=work; reverse callers + forward closure
    local work="$1" tag file
    [ -s "$work/roots" ] || {
        : > "$work/affected"
        return 0
    }
    if ! python3 "$_PAM_MODEL_HELPER" closure "$work/roots" "$work/edges" \
        "$_PAM_MODEL_MAX_INCLUDE_DEPTH" > "$work/affected.raw" 2> "$work/closure.err"; then
        log_error "Could not prove the PAM include dependency closure: $(tr '\n' ' ' < "$work/closure.err")"
        return 1
    fi
    : > "$work/affected" || return 1
    while IFS= read -r tag; do
        [ -n "$tag" ] || continue
        [ -f "$work/parsed.$tag" ] && {
            printf '%s\n' "$tag" >> "$work/affected" || return 1
            continue
        }
        # An include target with NO service file is an absent opaque boundary,
        # not a manifest entry; a jump into it is still refused by the model.
        # A managed root that is a dangling symlink carries no active module
        # and keeps its historical backup/restore policy (PAM-52/44).
        file="$(_pam_graph_file_for_tag "$tag")"
        if [ ! -e "$file" ] && [ ! -L "$file" ]; then
            continue
        fi
        if _pam_graph_is_managed_tag "$tag" && [ -L "$file" ] && [ ! -e "$file" ]; then
            continue
        fi
        # The service EXISTS in the PAM dir but has no parsed records: never
        # drop it as opaque, because that would hide nested fp rules and the
        # reverse-caller numeric jumps that are about to move.
        log_error "PAM include target '$tag' exists in the PAM directory but could not be added to the affected service set; refusing to modify PAM configuration."
        return 1
    done < "$work/affected.raw"
    return 0
}

# Scope of finding #2's fp-presence invariant: managed roots (common-* + sudo)
# and the files they include, FORWARD only. A reverse caller's own profile is
# not ours to edit and is NOT an "unauthorised custom include" merely because
# it appears in the reverse closure. Every forward target must nevertheless be
# part of the modelled affected set, otherwise it could hide an fp rule in an
# unproven service and we refuse before any write.
_pam_graph_fp_scope() { # $1=work $2=out $3=affected tags
    local work="$1" out="$2" affected="$3" tag file
    if ! python3 "$_PAM_MODEL_HELPER" forward "$work/roots" "$work/edges" \
        "$_PAM_MODEL_MAX_INCLUDE_DEPTH" > "$work/fp.scope.raw" 2> "$work/fp.scope.err"; then
        log_error "Could not prove the forward fingerprint-presence closure: $(tr '\n' ' ' < "$work/fp.scope.err")"
        return 1
    fi
    sort -u -o "$work/fp.scope.raw" -- "$work/fp.scope.raw" || return 1
    sort -u -- "$affected" > "$work/affected.sorted" || return 1
    while IFS= read -r tag; do
        [ -n "$tag" ] || continue
        grep -qxF -- "$tag" "$work/affected.sorted" && continue
        # An absent include target is an opaque boundary, not a manifest
        # entry; it cannot carry an fp rule. A managed dangling symlink keeps
        # its historical backup/restore policy (PAM-52/44). Anything that
        # EXISTS but is unmodelled would hide fp rules, so fail closed.
        file="$(_pam_graph_file_for_tag "$tag")"
        if [ ! -e "$file" ] && [ ! -L "$file" ]; then
            continue
        fi
        if _pam_graph_is_managed_tag "$tag" && [ -L "$file" ] && [ ! -e "$file" ]; then
            continue
        fi
        log_error "PAM service '$tag' is reachable from a managed root but is missing from the affected service set; refusing to modify PAM configuration."
        return 1
    done < "$work/fp.scope.raw"
    awk 'NR == FNR { keep[$0] = 1; next } $0 in keep' \
        "$work/fp.scope.raw" "$affected" > "$out" || return 1
    return 0
}

# Both layers use the SAME tag list and the SAME header.  Python refuses a
# manifest whose affected header disagrees with its filetags.
_pam_graph_write_manifest() { # $1=work $2=out $3=tags $4=records prefix $5=opaque tag
    local work="$1" out="$2" tags="$3" prefix="$4" opaque="${5:-}" tag
    {
        printf '%s\n' "$_PAM_MODEL_SCHEMA"
        if [ -s "$tags" ]; then
            printf '%s' "$_PAM_MODEL_AFFECTED_HEADER"
            while IFS= read -r tag; do
                [ -n "$tag" ] || continue
                printf '\t%s' "$tag"
            done < "$tags"
            printf '\n'
        fi
        if [ -n "$opaque" ]; then
            printf '%s\t%s\n' "$_PAM_MODEL_OPAQUE_HEADER" "$opaque"
        fi
        while IFS= read -r tag; do
            [ -n "$tag" ] || continue
            printf '%s\t%s\n' "$tag" "$prefix.$tag"
        done < "$tags"
    } > "$out" || return 1
    return 0
}

# The complete sudo strip+insert plan, derived from the PRE-MUTATION bytes.
# This is the same transformation _pam_sudo_plan_and_verify later publishes;
# staging it here is what lets one global proof cover common removals AND the
# sudo insertion before any file changes.
_pam_graph_plan_sudo() { # $1=work $2=anchor $3=canonical $4=file
    local work="$1" anchor="$2" canonical="$3" file="$4"
    local original="$work/sudo.original" stripped="$work/sudo.stripped"
    local planned="$work/sudo.planned" records="$work/pre.rec.sudo"
    local planned_records="$work/post.rec.sudo" rc=0 count=0 has_fp=0
    local kind start count_sed needs_mutation=1
    local -a sed_expr=()

    # shellcheck disable=SC2024 # caller-owned buffer, not a root-owned redirect
    sudo cat -- "$file" > "$original" 2> /dev/null || {
        log_error "Could not snapshot $file for the global PAM proof; failing closed."
        return 1
    }
    rc=0
    _pam_parse_file "$original" "$records" sudo sudo "$canonical" || rc=$?
    if [ "$rc" -ne 0 ]; then
        log_error "Uncertain PAM rule syntax in $file (unreadable or uncertain); refusing to modify it."
        return 1
    fi
    count="$(grep -cFx -- "$canonical" "$original" 2> /dev/null || true)"
    [ -n "$count" ] || count=0
    while IFS=$'\t' read -r kind start count_sed _ _; do
        [ "$kind" = "R" ] || continue
        has_fp=1
        if [ "$count_sed" = "1" ]; then
            sed_expr+=(-e "${start}d")
        else
            sed_expr+=(-e "${start},$((start + count_sed - 1))d")
        fi
    done < "$records"
    if [ "$count" -gt 1 ]; then
        log_error "Refusing to modify $file: the canonical sudo rule appears $count times (expected at most one)."
        return 1
    fi
    if [ "$count" -eq 1 ]; then
        log_info "pam_fprintd already configured in $file."
    fi
    if [ "$count" -eq 1 ] && [ "$has_fp" -eq 1 ]; then
        log_error "Post-install verification failed: an active fingerprint module remains in $file (canonical line cannot mask a stale rule); refusing to claim fingerprint authentication."
        return 1
    fi
    if [ "$count" -eq 1 ] && [ "$has_fp" -eq 0 ]; then
        needs_mutation=0
        cp -- "$original" "$planned" || return 1
    else
        if ! grep -qE "$anchor" "$original"; then
            log_error "Refusing to modify $file: the sudo '$anchor' anchor is missing (fail closed)."
            return 1
        fi
        if [ "${#sed_expr[@]}" -gt 0 ]; then
            sed "${sed_expr[@]}" "$original" > "$stripped" || return 1
        else
            cp -- "$original" "$stripped" || return 1
        fi
        sed "0,/$anchor/s//$canonical\n&/" "$stripped" > "$planned" || return 1
    fi
    rc=0
    _pam_parse_file "$planned" "$planned_records" sudo sudo "$canonical" || rc=$?
    if [ "$rc" -ne 0 ]; then
        log_error "Uncertain syntax in the planned sudo stack for $file; refusing to modify PAM configuration."
        return 1
    fi
    printf '%s\n' "$needs_mutation" > "$work/sudo.needs-mutation" || return 1
    return 0
}

# One batched, mutation-free proof of the WHOLE proposed change.  It replaces
# the old per-common-file planned proofs: a parent jump crossing into a changed
# child or a joint change in two common files is now covered in one pass.
_pam_graph_prepare() { # $1=work $2=anchor $3=canonical
    local work="$1" anchor="$2" canonical="$3" tag
    _pam_graph_collect "$work" || return 1
    _pam_graph_roots "$work" || return 1
    _pam_graph_affected "$work" || return 1

    while IFS= read -r tag; do
        [ -n "$tag" ] || continue
        cp -- "$work/parsed.$tag" "$work/pre.rec.$tag" || return 1
    done < "$work/affected"
    for tag in "${_PAM_COMMON_BASES[@]}"; do
        [ -f "$work/pre.rec.$tag" ] || continue
        _pam_model_plan "$work/pre.rec.$tag" > "$work/post.rec.$tag" 2> "$work/plan.err" || {
            log_error "Could not plan the removal of fingerprint rules from $tag: $(tr '\n' ' ' < "$work/plan.err")"
            return 1
        }
    done
    # R23-01: an alias reads the managed root's bytes, so the planned removal
    # MUST be propagated to its records too.  _pam_model_plan keeps the alias's
    # own filetag; the alias symlink itself is never written.
    while IFS=$'\t' read -r tag _root; do
        [ -n "$tag" ] || continue
        [ -f "$work/pre.rec.$tag" ] || continue
        [ -f "$work/post.rec.$tag" ] && continue
        _pam_model_plan "$work/pre.rec.$tag" > "$work/post.rec.$tag" 2> "$work/plan.err" || {
            log_error "Could not plan the fingerprint removal from PAM alias $tag: $(tr '\n' ' ' < "$work/plan.err")"
            return 1
        }
    done < "$work/aliases"
    if [ -f "$work/pre.rec.sudo" ]; then
        _pam_graph_plan_sudo "$work" "$anchor" "$canonical" "$_PAM_SUDO_PATH" || return 1
    fi
    # Ordinary reverse callers keep their OWN rules: only the alias's bytes
    # follow the managed root, so only aliases get a re-planned post record.
    while IFS= read -r tag; do
        [ -f "$work/post.rec.$tag" ] || cp -- "$work/pre.rec.$tag" "$work/post.rec.$tag" || return 1
    done < "$work/affected"

    local opaque="" proof_canonical=""
    grep -qxF sudo "$work/affected" && opaque="sudo"
    # A host with no sudo service has no insertion to prove: requiring the
    # canonical rule there would be a false rejection (PAM-44).
    [ -f "$work/sudo.planned" ] && proof_canonical="$canonical"
    _pam_graph_write_manifest "$work" "$work/pre.manifest" "$work/affected" \
        "$work/pre.rec" "$opaque" || return 1
    _pam_graph_write_manifest "$work" "$work/post.manifest" "$work/affected" \
        "$work/post.rec" "$opaque" || return 1
    if ! _pam_model_prove "$work/pre.manifest" "$work/post.manifest" \
        "all affected PAM services (planned common removals + sudo insertion)" \
        "$proof_canonical"; then
        log_error "Removing fingerprint rules from common-* and inserting the sudo rule would change a per-management-group stack or its numeric jump target across the affected service closure; refusing to modify PAM configuration."
        return 1
    fi

    # Independent fp-presence invariant: never prove absence with --nonfp.
    # Scope it to managed roots and THEIR forward include closure; the full
    # affected set (with reverse callers) is still covered by the batched
    # proof above, but a reverse caller's own pam_fprintd.so rule is not a
    # custom include of the managed roots and is not ours to edit.
    _pam_graph_fp_scope "$work" "$work/fp.affected" "$work/affected" || return 1
    local fp_opaque=""
    grep -qxF sudo "$work/fp.affected" && fp_opaque="sudo"
    _pam_graph_write_manifest "$work" "$work/fp.pre.manifest" "$work/fp.affected" \
        "$work/pre.rec" "$fp_opaque" || return 1
    if ! python3 "$_PAM_MODEL_HELPER" fp-presence "$work/fp.pre.manifest" \
        > "$work/fp.descriptors" 2> "$work/fp.err"; then
        log_error "Could not prove fingerprint-module presence across the managed PAM closure: $(tr '\n' ' ' < "$work/fp.err")"
        return 1
    fi
    _pam_fp_presence_decision "$work/fp.descriptors" "$work/aliases" || return 1

    if ! _pam_model_descriptors "$work/pre.manifest" "$work/descriptors.raw" --nonfp; then
        log_error "Unsupported PAM stack topology in the affected service closure; refusing to modify PAM configuration."
        return 1
    fi
    # T3 governs the Debian common-* convergence only.  The sudo canonical
    # insertion IS expected to add one descriptor, so it must not be part of
    # the "no additions" baseline (it is still covered by the global proof).
    awk -F '\t' '$2 != "sudo"' "$work/descriptors.raw" > "$work/descriptors" || return 1
    _PAM_NONFP_BASELINE="$(cat -- "$work/descriptors")"
    _PAM_GRAPH_WORK="$work"
    return 0
}

_pam_graph_work_release() {
    if [ -n "$_PAM_GRAPH_WORK" ]; then
        rm -rf -- "$_PAM_GRAPH_WORK"
    fi
    _PAM_GRAPH_WORK=""
    return 0
}

# Parse the live common-* set and emit per-group descriptors. Used both by the
# pre-mutation preflight and by the post-convergence verifier, so they can
# never disagree about what a stack handler is.
_pam_model_scan_common() { # $1=work dir, $2=manifest, $3=descriptors output
    local work="$1" manifest="$2" out="$3" base file rec exists=0
    local -a specs=()
    for base in "${_PAM_COMMON_BASES[@]}"; do
        file="$_PAM_DIR/$base"
        exists=0
        _pam_common_path_exists "$file" || exists=$?
        case "$exists" in
            2)
                log_error "Could not probe $file while modelling the PAM stack; failing closed."
                return 1
                ;;
            1) continue ;;
        esac
        rec="$work/rec.$base"
        _pam_parse_file "$file" "$rec" common "$base" || {
            log_error "Could not parse $file for the PAM stack model; failing closed."
            return 1
        }
        specs+=("$rec|$base")
    done
    _pam_model_manifest "$work" "$manifest" "${specs[@]}" || return 1
    _pam_model_descriptors "$manifest" "$out" --nonfp || {
        log_error "Unsupported PAM stack topology in common-* files; refusing to modify PAM configuration."
        return 1
    }
    return 0
}

# Interpret the INDEPENDENT fp-presence invariant over the FORWARD closure of
# managed roots.  _PAM_COMMON_FP_FOUND is set only by descriptors that really
# carry fp=1; a descriptor filtered out by --nonfp can never be used to claim
# absence.  An fp rule in a custom file that a managed root INCLUDES is not
# ours to edit: refuse the whole claim instead of silently leaving it in place.
# A reverse caller's own profile is deliberately outside this manifest.
_pam_fp_presence_decision() { # $1=fp descriptors file, $2=alias identity map
    local descriptors="$1" aliases="${2:-}" p service rest base alias _root is_common
    _PAM_COMMON_FP_FOUND=0
    while IFS=$'\t' read -r p service rest; do
        [ "$p" = "P" ] || continue
        [ "$service" = "sudo" ] && continue
        is_common=0
        for base in "${_PAM_COMMON_BASES[@]}"; do
            [ "$service" = "$base" ] && is_common=1
        done
        # An alias of a managed root IS that root's bytes under another name;
        # its fp rule is ours to strip. It is not an unauthorised custom
        # included service (PAM-121 aliases to UNMANAGED files still are).
        if [ "$is_common" -eq 0 ] && [ -n "$aliases" ] && [ -f "$aliases" ]; then
            while IFS=$'\t' read -r alias _root; do
                [ "$service" = "$alias" ] && {
                    is_common=1
                    break
                }
            done < "$aliases"
        fi
        if [ "$is_common" -eq 1 ]; then
            _PAM_COMMON_FP_FOUND=1
        else
            log_error "A fingerprint rule exists only in the unauthorised custom included service '$service'; refusing to silently edit it or claim sudo-only fingerprint authentication."
            return 1
        fi
    done < "$descriptors"
    return 0
}

# Preflight for the GDM claim race AND the affected-service dependency closure.
# MUST run at the very top of the Debian branch, before any snapshot publication,
# backup, sed, tool call or sudo change.  `preflight` builds the whole affected
# graph from pre-mutation bytes, runs ONE batched planned proof (common removals
# + sudo insertion) and freezes the non-fp baseline.  `verify` (the default)
# re-derives the same closure from the LIVE files for the installed-state
# postcondition and recovery, using the affected set declared by the preflight
# manifest header so both layers agree.
_pam_common_fp_scan() { # $1=preflight|verify (default verify), $2=work for preflight
    local mode="${1:-verify}" work="${2:-}" fresh="" tag file rc=0
    _PAM_COMMON_FP_FOUND=0
    _PAM_NONFP_BASELINE=""
    if [ "$mode" = "preflight" ]; then
        [ -n "$work" ] || {
            log_error "No PAM graph work buffer for the mutation preflight; failing closed."
            return 1
        }
        _pam_graph_prepare "$work" '^@include common-auth$' "$_PAM_FP_SUDO_LINE" || return 1
        return 0
    fi

    fresh="$(_pam_model_workdir)" || {
        log_error "Could not allocate the PAM stack verification buffer; failing closed."
        return 1
    }
    if [ -n "$_PAM_GRAPH_WORK" ] && [ -f "$_PAM_GRAPH_WORK/pre.manifest" ]; then
        if ! python3 "$_PAM_MODEL_HELPER" affected "$_PAM_GRAPH_WORK/pre.manifest" \
            > "$fresh/affected" 2> "$fresh/affected.err"; then
            log_error "Could not read the affected-service manifest header: $(tr '\n' ' ' < "$fresh/affected.err")"
            rm -rf -- "$fresh"
            return 1
        fi
        # R23-01: reuse the FROZEN alias identities, but re-derive them against
        # LIVE files. A changed alias must fail closed, never silently leave
        # the affected set that the preflight manifest declared.
        if [ -f "$_PAM_GRAPH_WORK/aliases" ]; then
            if ! _pam_graph_verify_aliases "$fresh" "$_PAM_GRAPH_WORK/aliases"; then
                rm -rf -- "$fresh"
                return 1
            fi
        else
            : > "$fresh/aliases" || {
                rm -rf -- "$fresh"
                return 1
            }
        fi
    else
        _pam_graph_collect "$fresh" || {
            rm -rf -- "$fresh"
            return 1
        }
        _pam_graph_roots "$fresh" || {
            rm -rf -- "$fresh"
            return 1
        }
        _pam_graph_affected "$fresh" || {
            rm -rf -- "$fresh"
            return 1
        }
    fi
    : > "$fresh/edges" || {
        rm -rf -- "$fresh"
        return 1
    }
    while IFS= read -r tag; do
        [ -n "$tag" ] || continue
        file="$(_pam_graph_file_for_tag "$tag")"
        if [ ! -e "$file" ] && [ ! -L "$file" ]; then
            log_error "A service in the affected PAM closure ($tag) disappeared before verification; failing closed."
            rm -rf -- "$fresh"
            return 1
        fi
        rc=0
        _pam_parse_file "$file" "$fresh/live.rec.$tag" common "$tag" || rc=$?
        case "$rc" in
            0) ;;
            3)
                log_error "Uncertain PAM rule syntax in $file ($(_pam_records_uncertain_reasons "$fresh/live.rec.$tag")); refusing to claim sudo-only fingerprint."
                rm -rf -- "$fresh"
                return 1
                ;;
            *)
                log_error "Could not read $file through sudo while verifying the PAM closure; failing closed."
                rm -rf -- "$fresh"
                return 1
                ;;
        esac
        _pam_graph_add_edges "$fresh/live.rec.$tag" "$tag" "$fresh/edges" || {
            rm -rf -- "$fresh"
            return 1
        }
    done < "$fresh/affected"

    local opaque=""
    grep -qxF sudo "$fresh/affected" && opaque="sudo"
    if ! _pam_graph_write_manifest "$fresh" "$fresh/live.manifest" "$fresh/affected" \
        "$fresh/live.rec" "$opaque"; then
        rm -rf -- "$fresh"
        return 1
    fi
    # Same forward-only fp scope as the preflight. A reverse caller's own fp
    # profile must not turn an otherwise verified install into a false refusal.
    _pam_graph_roots "$fresh" || {
        rm -rf -- "$fresh"
        return 1
    }
    _pam_graph_fp_scope "$fresh" "$fresh/fp.affected" "$fresh/affected" || {
        rm -rf -- "$fresh"
        return 1
    }
    local fp_opaque=""
    grep -qxF sudo "$fresh/fp.affected" && fp_opaque="sudo"
    if ! _pam_graph_write_manifest "$fresh" "$fresh/fp.live.manifest" \
        "$fresh/fp.affected" "$fresh/live.rec" "$fp_opaque"; then
        rm -rf -- "$fresh"
        return 1
    fi
    if ! python3 "$_PAM_MODEL_HELPER" fp-presence "$fresh/fp.live.manifest" \
        > "$fresh/fp.descriptors" 2> "$fresh/fp.err"; then
        log_error "Could not verify fingerprint-module presence across the managed PAM closure: $(tr '\n' ' ' < "$fresh/fp.err")"
        rm -rf -- "$fresh"
        return 1
    fi
    if ! _pam_fp_presence_decision "$fresh/fp.descriptors" "$fresh/aliases"; then
        rm -rf -- "$fresh"
        return 1
    fi
    if ! _pam_model_descriptors "$fresh/live.manifest" "$fresh/descriptors.raw" --nonfp; then
        log_error "Unsupported PAM stack topology in the affected service closure; refusing to claim sudo-only fingerprint."
        rm -rf -- "$fresh"
        return 1
    fi
    awk -F '\t' '$2 != "sudo"' "$fresh/descriptors.raw" > "$fresh/descriptors" || {
        rm -rf -- "$fresh"
        return 1
    }
    _PAM_NONFP_BASELINE="$(cat -- "$fresh/descriptors")"
    rm -rf -- "$fresh"
    return 0
}

_pam_backup_common_files() {
    local base file
    for base in "${_PAM_COMMON_BASES[@]}"; do
        file="$_PAM_DIR/$base"
        # A dangling symlink is still an original target: use the same
        # lstat-style existence test as backup_file()/manifest (PAM-52).
        [ -e "$file" ] || [ -L "$file" ] || continue
        # Every common-* can be rewritten by --package, so every existing one
        # must be rollback-tracked byte-for-byte, not only those with fp lines.
        # fp detection is the preflight's job (and must precede ANY backup).
        backup_file_manifest_aware "$file" "fingerprint" || return $?
    done
    return 0
}

# --- debconf selection / seen-flag helpers ----------------------------------
#
# re-review P1 #2: debconf-show prints "* libpam-runtime/profiles: ..." when the
# question is SEEN and "  libpam-runtime/profiles: ..." when it is unseen. The
# old parser only accepted the latter, so a non-empty seen=true selection was
# read as an empty string, snapshotted as empty, and never restored on uninstall.
#
# Prefer debconf-communicate: its protocol carries BOTH a status and the value,
# so "question absent" / "tool failed" cannot be confused with a legal empty
# value. Keep a PREFIX-AWARE debconf-show fallback for the VALUE on hosts
# without it; the seen flag is NOT available through that fallback (it cannot
# be written back without the protocol tool), so such snapshots stay LEGACY:
# value only, no FSET on restore.
#
# Contract of _pam_read_selection / _pam_read_selection_seen:
#   rc 0 -> value on stdout (the SELECTION may legitimately be empty)
#   rc 1 -> the key/field was unreadable; NEVER report an empty string with rc 0
_pam_debconf_query() {
    # Each argument is one debconf-communicate command. A REAL tool exits with
    # the NUMERIC STATUS OF THE LAST command: GET of a missing key prints
    # "10 ..." and exits 10. Callers MUST check this process rc AND parse the
    # reply's status token. The optional `timeout` only bounds a hung tool; it
    # does not change the sudo invocation (passwordless sudo still applies).
    if command -v timeout > /dev/null 2>&1; then
        printf '%s\n' "$@" | timeout 5 sudo debconf-communicate libpam-runtime 2> /dev/null
    else
        printf '%s\n' "$@" | sudo debconf-communicate libpam-runtime 2> /dev/null
    fi
}

_pam_debconf_reply_value() {
    # $1 = one "<status> <value>" reply line. Print the value ONLY for status 0.
    local line="$1" status value
    status="${line%% *}"
    [ "$status" = "0" ] || return 1
    value=""
    [ "$line" = "$status" ] || value="${line#* }"
    value="${value%$'\r'}"
    printf '%s' "$value"
}

_pam_read_selection() {
    local reply last value rc=0
    if command -v debconf-communicate > /dev/null 2>&1; then
        reply="$(_pam_debconf_query 'GET libpam-runtime/profiles')" || rc=$?
        # The PROCESS rc is the last command's status on the real tool, so a
        # non-zero rc is a hard failure (absent key / tool error) — NEVER a
        # cue to fall back to debconf-show.
        [ "$rc" -eq 0 ] || return 1
        if [ -n "$reply" ]; then
            last="$(printf '%s\n' "$reply" | tail -n 1)"
            if value="$(_pam_debconf_reply_value "$last")"; then
                printf '%s' "$value"
                return 0
            fi
            # The final reply line carries a NON-ZERO protocol status: the
            # question is absent. No fallback: debconf-show cannot distinguish
            # "absent" from a legal empty value.
            return 1
        fi
        # No protocol line at all is unusable too (a legal answer is at least
        # "0 "), and the tool IS present: still no fallback.
        return 1
    fi
    # Fallback ONLY when debconf-communicate is genuinely unavailable.
    # Accept BOTH prefixes. A missing line is a hard failure, not an empty value
    # (the "V:" marker keeps an empty value distinguishable).
    reply="$(sudo debconf-show libpam-runtime 2> /dev/null \
        | awk '/^(  |\* )libpam-runtime\/profiles:[[:space:]]*/ {
                  sub(/^(  |\* )libpam-runtime\/profiles:[[:space:]]*/, "")
                  print "V:" $0
              }' | tail -n 1)"
    [ -n "$reply" ] || return 1
    printf '%s' "${reply#V:}"
}

_pam_read_selection_seen() {
    local reply last value rc=0
    if command -v debconf-communicate > /dev/null 2>&1; then
        reply="$(_pam_debconf_query 'FGET libpam-runtime/profiles seen')" || rc=$?
        # Same rule as _pam_read_selection: the process rc IS the last
        # command's status on a real tool. Never hide a failure with a fallback.
        [ "$rc" -eq 0 ] || return 1
        if [ -n "$reply" ]; then
            last="$(printf '%s\n' "$reply" | tail -n 1)"
            if value="$(_pam_debconf_reply_value "$last")"; then
                case "$value" in
                    true | false)
                        printf '%s' "$value"
                        return 0
                        ;;
                esac
            fi
            # A status-bearing reply means the seen field/question is absent.
            return 1
        fi
        return 1
    fi
    # debconf-show's '* ' / '  ' display prefix is NOT a restorable seen flag:
    # writing it back needs FSET/debconf-communicate, which is absent here.
    # Report "unavailable" so the snapshot stays LEGACY (value only, no FSET)
    # instead of recording a flag the product could never put back.
    return 1
}

_pam_set_selection_seen() {
    # $1 = true|false. Check BOTH the process rc (last command's status on a
    # real tool) and the reply's protocol status — same contract as the readers.
    local reply last status rc=0
    command -v debconf-communicate > /dev/null 2>&1 || return 1
    reply="$(_pam_debconf_query "FSET libpam-runtime/profiles seen $1")" || rc=$?
    [ "$rc" -eq 0 ] || return 1
    [ -n "$reply" ] || return 1
    last="$(printf '%s\n' "$reply" | tail -n 1)"
    status="${last%% *}"
    [ "$status" = "0" ]
}

_PAM_SAVED_SNAPSHOT_STAGE="${_PAM_SAVED_SNAPSHOT_DIR}.stage.$$"

# Filled by _pam_verify_sidecar_content(); consumed by the snapshot/restore
# transaction so "read it back and compare" never re-parses the file ad hoc.
_PAM_VERIFY_VALUE=""
_PAM_VERIFY_SEEN=""
_PAM_VERIFY_SAVED=""
# 1 only when BOTH optional metadata lines are absent (a genuine legacy
# sidecar). seen-without-saved is truncation, never legacy.
_PAM_VERIFY_LEGACY=0

# A caller-writable (TMPDIR) file for NUL-separated path lists and read-back
# buffers. `while ... < <(sudo find ...)` throws away find's rc, so every
# enumeration is materialised here and the rc is checked BEFORE the loop runs.
# Files created this way are never published; only root-created files are.
_pam_tmp_file() {
    mktemp "${TMPDIR:-/tmp}/cros-pam-snapshot.XXXXXX"
}

# Existence probe for root-owned 0700 snapshot dirs. Privileged ONLY for a
# non-root caller: a root caller uses the shell's own test, so a restricted
# sudo stub that does not implement `test` cannot fake "snapshot present".
# $1=d|e|f|l, $2=path. stat/sha256sum/readlink/cat always go through sudo.
_pam_fs_probe() {
    if [ "$(id -u)" -eq 0 ]; then
        case "$1" in
            d) [ -d "$2" ] ;;
            e) [ -e "$2" ] || [ -L "$2" ] ;;
            f) [ -f "$2" ] ;;
            l) [ -L "$2" ] ;;
            *) return 2 ;;
        esac
    else
        case "$1" in
            d) sudo test -d "$2" 2> /dev/null ;;
            e) sudo test -e "$2" 2> /dev/null || sudo test -L "$2" 2> /dev/null ;;
            f) sudo test -f "$2" 2> /dev/null ;;
            l) sudo test -L "$2" 2> /dev/null ;;
            *) return 2 ;;
        esac
    fi
}

_pam_enumerate_saved_files() {
    # $1=directory. Echoes the temp file path only on a SUCCESSFUL sudo find.
    local list
    list="$(_pam_tmp_file)" || return 1
    # Intentionally redirect into a caller-owned (mktemp, 0600) file: this is a
    # privilege boundary, not an accidental root-owned write. Using sudo tee
    # would leave $list root-owned and break non-root uninstall readability
    # (PAM-19/41).
    # shellcheck disable=SC2024
    if ! sudo find "$1" -maxdepth 1 -type f -print0 > "$list" 2> /dev/null; then
        rm -f -- "$list"
        return 1
    fi
    printf '%s\n' "$list"
}

# Full savedir ENTRY SET (not just regular files): NUL-separated, sorted
# "name\t type" records, where type is find's %y (f/l/d/p/b/c/s). Two-phase like
# _pam_enumerate_saved_files(): materialise `sudo find` into a CALLER-OWNED
# buffer, CHECK find's rc, then sort there. A pipeline into `sort -z` would throw
# away find's rc, and a root-owned redirect would break non-root read-back.
# $2=1 tolerates a genuinely absent directory (empty set) but never a find
# failure on an EXISTING directory.
_pam_enumerate_saved_entries() {
    local dir="$1" allow_absent="${2:-0}" raw sorted
    raw="$(_pam_tmp_file)" || return 1
    sorted="$(_pam_tmp_file)" || {
        rm -f -- "$raw"
        return 1
    }
    # shellcheck disable=SC2024 # caller-owned buffer, not a root-owned redirect
    if ! sudo find "$dir" -mindepth 1 -maxdepth 1 -printf '%f\t%y\0' > "$raw" 2> /dev/null; then
        if [ "$allow_absent" -eq 1 ] && ! _pam_fs_probe d "$dir"; then
            : > "$sorted"
            rm -f -- "$raw"
            printf '%s\n' "$sorted"
            return 0
        fi
        rm -f -- "$raw" "$sorted"
        return 1
    fi
    if ! LC_ALL=C sort -z -- "$raw" > "$sorted" 2> /dev/null; then
        rm -f -- "$raw" "$sorted"
        return 1
    fi
    rm -f -- "$raw"
    printf '%s\n' "$sorted"
}

# Count NUL-terminated records (a filename may legitimately contain a newline).
_pam_count_nul_records() {
    tr -cd '\0' < "$1" | wc -c | awk '{print $1}'
}

_pam_snapshot_cleanup_stage() {
    # Stage data is ours and temporary, but a failed cleanup is logged rather
    # than silently swallowed (review P3).
    sudo rm -rf -- "$_PAM_SAVED_SNAPSHOT_STAGE" 2> /dev/null \
        || log_error "Could not clean the saved PAM profile staging directory $_PAM_SAVED_SNAPSHOT_STAGE."
    return 0
}

# Remove a root-owned temp file, reporting (never silently swallowing) a
# failure. Leftover temp files cannot invalidate the published snapshot, so
# callers continue; the important removals are checked at their call sites.
_pam_remove_temp_file() {
    if ! sudo rm -f -- "$1" 2> /dev/null; then
        log_error "Could not remove temporary file $1."
    fi
    return 0
}

# Count NUL-separated paths without relying on grep's "no match" rc.
_pam_count_enumerated_files() {
    tr '\0' '\n' < "$1" | awk 'NF { n++ } END { print n + 0 }'
}

# Snapshot every saved module file into a per-PID staging directory. Nothing is
# published here: the caller publishes the COMPLETE staging directory with one
# rename only after the selection sidecar is ready, so neither half of the
# snapshot can ever be observed half written. Every read/copy goes through sudo
# so a non-root caller with passwordless sudo can snapshot a root-only
# /var/lib/pam (a plain user glob would silently match nothing).
_pam_stage_saved_dir() {
    local f base rc=0 list entry_list nonregular
    [ -d "$_PAM_SAVED_DIR" ] || return 0
    _pam_snapshot_cleanup_stage
    if ! sudo install -d -m 700 -- "$_PAM_SAVED_SNAPSHOT_STAGE"; then
        log_error "Could not create the saved PAM profile snapshot staging directory."
        return 1
    fi
    # Finding #4 symmetry: below we copy ONLY -type f. Silently ignoring a
    # symlink/dir/fifo would make the entry-set manifest and .saved disagree, so
    # refuse to snapshot a directory we cannot represent completely.
    entry_list="$(_pam_enumerate_saved_entries "$_PAM_SAVED_DIR" 1)" || {
        log_error "Could not enumerate $_PAM_SAVED_DIR; refusing to snapshot an incomplete saved profile set."
        _pam_snapshot_cleanup_stage
        return 1
    }
    # NUL-delimited records: a filename may itself contain a tab or newline,
    # so tr/awk -F '\t' could misread `x<TAB>f` as type f. With RS="\0" the
    # record is exact; the type is the FINAL character (`name\t<type>`), so
    # substr(length) is safe even when the name contains tabs or newlines.
    nonregular="$(awk 'BEGIN { RS="\0" } { t=substr($0, length($0)); n += (t!="f") } END { print n+0 }' "$entry_list")"
    rm -f -- "$entry_list"
    if [ "$nonregular" -ne 0 ]; then
        log_error "$_PAM_SAVED_DIR contains $nonregular non-regular saved profile entry/entries; refusing to snapshot only a subset."
        _pam_snapshot_cleanup_stage
        return 1
    fi
    list="$(_pam_enumerate_saved_files "$_PAM_SAVED_DIR")" || {
        log_error "Could not enumerate $_PAM_SAVED_DIR; refusing to snapshot an incomplete saved profile set."
        _pam_snapshot_cleanup_stage
        return 1
    }
    while IFS= read -r -d '' f; do
        base="${f##*/}"
        if ! sudo cp -a -- "$f" "$_PAM_SAVED_SNAPSHOT_STAGE/$base" \
            || ! sudo cmp -s -- "$f" "$_PAM_SAVED_SNAPSHOT_STAGE/$base"; then
            log_error "Could not snapshot the saved PAM profile file '$f'."
            rc=1
        fi
    done < "$list"
    rm -f -- "$list"
    if [ "$rc" -ne 0 ]; then
        _pam_snapshot_cleanup_stage
        return 1
    fi
    return 0
}

_pam_publish_saved_dir() {
    # A single rename publishes the staging dir. The installer holds the
    # manifest lock for its whole operation, so sidecar + .saved are published
    # as one atomic unit with respect to any other installer. A pre-existing
    # .saved here is NOT a harmless first-wins race: we only get here after
    # winning the sidecar, so it would make the two halves inconsistent. It is
    # preserved byte-for-byte (it may be the only surviving original copy);
    # ONLY our own staging directory is removed.
    [ -d "$_PAM_SAVED_SNAPSHOT_STAGE" ] || return 1
    if [ -e "$_PAM_SAVED_SNAPSHOT_DIR" ]; then
        log_error "$_PAM_SAVED_SNAPSHOT_DIR already exists (orphaned snapshot); preserving it and refusing to publish an inconsistent saved profile snapshot."
        _pam_snapshot_cleanup_stage
        return 1
    fi
    if ! sudo mv -- "$_PAM_SAVED_SNAPSHOT_STAGE" "$_PAM_SAVED_SNAPSHOT_DIR"; then
        log_error "Could not publish the saved PAM profile snapshot."
        _pam_snapshot_cleanup_stage
        return 1
    fi
    return 0
}

# True when .saved is absent OR contains no regular files. Enumeration failure
# is NOT "empty": callers must fail closed on an unreadable snapshot.
_pam_saved_snapshot_is_empty() {
    # 0 = empty/absent, 1 = has files, 2 = unreadable (never treated as empty).
    local list count
    [ -d "$_PAM_SAVED_SNAPSHOT_DIR" ] || return 0
    list="$(_pam_enumerate_saved_files "$_PAM_SAVED_SNAPSHOT_DIR")" || return 2
    count="$(_pam_count_enumerated_files "$list")"
    rm -f -- "$list"
    [ "$count" -eq 0 ] && return 0
    return 1
}

# Read-back helpers. The snapshot is only complete when the metadata line,
# readable files and (for a complete snapshot) byte-identical copies all agree.
_pam_saved_snapshot_readable() {
    local f rc=0 list count
    _pam_fs_probe d "$_PAM_SAVED_SNAPSHOT_DIR" || return 1
    list="$(_pam_enumerate_saved_files "$_PAM_SAVED_SNAPSHOT_DIR")" || return 1
    count="$(_pam_count_enumerated_files "$list")"
    if [ "$count" -eq 0 ]; then
        log_error "$_PAM_SAVED_SNAPSHOT_DIR is empty; an empty saved snapshot cannot satisfy saved-snapshot=complete."
        rc=1
    fi
    while IFS= read -r -d '' f; do
        sudo cat -- "$f" > /dev/null 2>&1 || rc=1
    done < "$list"
    rm -f -- "$list"
    return "$rc"
}

# Bidirectional comparison: snapshot -> live catches missing/changed live files,
# live -> snapshot catches EXTRA live files that --package could later use to
# derive a selection we never snapshotted.
_pam_saved_snapshot_matches_live() {
    local f base rc=0 list live_list count
    _pam_fs_probe d "$_PAM_SAVED_SNAPSHOT_DIR" || return 1
    list="$(_pam_enumerate_saved_files "$_PAM_SAVED_SNAPSHOT_DIR")" || return 1
    live_list="$(_pam_enumerate_saved_files "$_PAM_SAVED_DIR")" || {
        rm -f -- "$list"
        return 1
    }
    count="$(_pam_count_enumerated_files "$list")"
    if [ "$count" -eq 0 ]; then
        log_error "$_PAM_SAVED_SNAPSHOT_DIR is empty; refusing to accept an empty saved snapshot."
        rc=1
    fi
    while IFS= read -r -d '' f; do
        base="${f##*/}"
        if ! sudo test -f "$_PAM_SAVED_DIR/$base" \
            || ! sudo cmp -s -- "$f" "$_PAM_SAVED_DIR/$base"; then
            log_error "Saved PAM profile '$base' is not byte-identical to its snapshot."
            rc=1
        fi
    done < "$list"
    while IFS= read -r -d '' f; do
        base="${f##*/}"
        # The snapshot dir is root:0700: a non-root caller cannot stat it, so
        # the existence probe must be privileged just like find/cmp above.
        if ! sudo test -f "$_PAM_SAVED_SNAPSHOT_DIR/$base" 2> /dev/null; then
            log_error "Live saved PAM profile '$base' has no counterpart in $_PAM_SAVED_SNAPSHOT_DIR."
            rc=1
        fi
    done < "$live_list"
    rm -f -- "$list" "$live_list"
    return "$rc"
}

_pam_sidecar_fields() {
    local tmp awk_rc
    [ -f "$_PAM_SEL_SIDECAR" ] || return 1
    tmp="$(_pam_tmp_file)" || return 1
    # Intentionally redirect into a caller-owned (mktemp, 0600) file: this is a
    # privilege boundary, not an accidental root-owned write. Using sudo tee
    # would leave $tmp root-owned and break non-root uninstall readability
    # (PAM-19/41).
    # shellcheck disable=SC2024
    if ! sudo cat -- "$_PAM_SEL_SIDECAR" > "$tmp" 2> /dev/null; then
        rm -f -- "$tmp"
        return 1
    fi
    # Emit prefixed lines so even an EMPTY data line survives command
    # substitution's trailing-newline stripping.
    awk -v magic="$_PAM_SEL_MAGIC" '
        BEGIN { magic_n=0; seen_n=0; saved_n=0; data_n=0; other=0; bad=0 }
        {
            if ($0 == magic) { magic_n++; if (NR != 1) other=1; next }
            if ($0 ~ /^# cros-enablement: selection-seen=(true|false)$/) {
                seen_n++; seen=$0; sub(/^.*=/, "", seen); next
            }
            if ($0 ~ /^# cros-enablement: saved-snapshot=(complete|absent)$/) {
                saved_n++; saved=$0; sub(/^.*=/, "", saved); next
            }
            if ($0 ~ /^#/) { other=1; next }
            data_n++; data=$0
        }
        END {
            if (data_n == 1 && data != "" &&
                data !~ /^[[:space:]]*[[:alnum:]_.:@+\/-]+([[:space:]]*,[[:space:]]*[[:alnum:]_.:@+\/-]+)*[[:space:]]*$/) bad=1
            if (data_n == 1 && data ~ /^[[:space:]]*$/) data=""
            print "MAGIC=" magic_n
            print "SEEN_N=" seen_n
            print "SAVED_N=" saved_n
            print "DATA_N=" data_n
            print "OTHER=" other
            print "BAD=" bad
            print "VALUE=" data
            print "SEEN=" seen
            print "SAVED=" saved
        }
    ' "$tmp"
    awk_rc=$?
    if ! rm -f -- "$tmp"; then
        log_error "Could not remove the temporary sidecar read-back buffer."
        return 1
    fi
    return "$awk_rc"
}

# $1=1 verifies a CALLER-OWNED buffer materialised from the private txn via
# _pam_txn_read: the world-readable gate applies only to the PUBLISHED sidecar
# (uninstall may be non-root), never to a root-only txn record (R23-05).
_pam_verify_sidecar_content() {
    local caller_buffer="${1:-0}" fields line
    local magic_n="" seen_n="" saved_n="" data_n="" other="" bad=""
    local value="" seen="" saved="" mode
    # Always reset classification state: a previous failed verification must
    # never leave a stale "legacy" flag behind (review P3).
    _PAM_VERIFY_LEGACY=0
    if [ "$caller_buffer" -eq 1 ]; then
        _pam_fs_probe f "$_PAM_SEL_SIDECAR" || {
            log_error "PAM transaction selection buffer $_PAM_SEL_SIDECAR is missing."
            return 1
        }
    else
        if [ -L "$_PAM_SEL_SIDECAR" ]; then
            log_error "PAM selection sidecar $_PAM_SEL_SIDECAR is a symlink; refusing to treat it as a valid snapshot."
            return 1
        fi
        [ -f "$_PAM_SEL_SIDECAR" ] || {
            log_error "PAM selection sidecar $_PAM_SEL_SIDECAR is missing."
            return 1
        }
        # The uninstaller may be a non-root caller with passwordless sudo: a
        # root-only 0600 sidecar could never be read back by that caller.
        [ -r "$_PAM_SEL_SIDECAR" ] && cat -- "$_PAM_SEL_SIDECAR" > /dev/null 2>&1 || {
            log_error "PAM selection sidecar $_PAM_SEL_SIDECAR is not readable by this caller."
            return 1
        }
        mode="$(stat -c '%a' -- "$_PAM_SEL_SIDECAR" 2> /dev/null || echo 000)"
        if ! (((8#$mode & 044) != 0)) 2> /dev/null; then
            log_error "PAM selection sidecar $_PAM_SEL_SIDECAR is not world-readable (mode $mode)."
            return 1
        fi
    fi
    fields="$(_pam_sidecar_fields)" || {
        log_error "Could not read PAM selection sidecar $_PAM_SEL_SIDECAR back through sudo."
        return 1
    }
    while IFS= read -r line; do
        case "$line" in
            MAGIC=*) magic_n="${line#MAGIC=}" ;;
            SEEN_N=*) seen_n="${line#SEEN_N=}" ;;
            SAVED_N=*) saved_n="${line#SAVED_N=}" ;;
            DATA_N=*) data_n="${line#DATA_N=}" ;;
            OTHER=*) other="${line#OTHER=}" ;;
            BAD=*) bad="${line#BAD=}" ;;
            VALUE=*) value="${line#VALUE=}" ;;
            SEEN=*) seen="${line#SEEN=}" ;;
            SAVED=*) saved="${line#SAVED=}" ;;
        esac
    done <<< "$fields"
    # Default every counter numerically so a truncated awk result can never be
    # compared as a string or silently classified as "legacy".
    magic_n="${magic_n:-0}"
    seen_n="${seen_n:-0}"
    saved_n="${saved_n:-0}"
    data_n="${data_n:-0}"
    other="${other:-1}"
    bad="${bad:-1}"
    if [ "$magic_n" -ne 1 ] || [ "$data_n" -ne 1 ] || [ "$other" -ne 0 ] \
        || [ "$bad" -ne 0 ] || [ "$seen_n" -gt 1 ] || [ "$saved_n" -gt 1 ]; then
        log_error "PAM selection sidecar $_PAM_SEL_SIDECAR is partial/corrupt; refusing to treat it as a valid snapshot."
        return 1
    fi
    # P2-1: legacy means NO optional metadata at all. A sidecar carrying seen
    # but lacking saved-snapshot was truncated/corrupted, not written by an
    # older installer, so it must never take the best-effort path.
    if [ "$saved_n" -eq 0 ] && [ "$seen_n" -ne 0 ]; then
        log_error "PAM selection sidecar $_PAM_SEL_SIDECAR has seen metadata but no saved-snapshot metadata; refusing to classify a truncated sidecar as legacy."
        return 1
    fi
    if [ "$saved_n" -eq 0 ] && [ "$seen_n" -eq 0 ]; then
        _PAM_VERIFY_LEGACY=1
    else
        _PAM_VERIFY_LEGACY=0
    fi
    _PAM_VERIFY_VALUE="$value"
    _PAM_VERIFY_SEEN="$seen"
    _PAM_VERIFY_SAVED="$saved"
    return 0
}

# --- common-*/sudo original state snapshot (third, root:0700 half) -----------
#
# Layout of $_PAM_COMMON_SNAPSHOT_DIR:
#   state           root:0600; magic, four savedir-* lines, six target rows
#   files/<base>    verbatim copy of each regular-file target (never a symlink)
#
# A target row is TAB separated:
#   base, absolute path, present(0|1), type(file|link|absent),
#   mode(octal|-), owner(uid:gid|-), link target(-), sha256(-)
# For a regular file sha256 is over its bytes; for a symlink it is over the
# readlink() output, which also works for DANGLING links. Every read goes
# through sudo (non-root uninstall must see root-only live files/dirs), while
# the buffer we parse stays caller-owned via _pam_tmp_file() (no root-owned
# redirect target).
_pam_common_snapshot_fields() {
    # $1 = snapshot dir (defaults to the published one). Prints validated
    # savedir-* metadata lines followed by validated target rows.
    local dir="${1:-$_PAM_COMMON_SNAPSHOT_DIR}" tmp rc fields
    # A legacy .common has no savedir-entries line; warn-only, never a parse
    # failure (PAM-25/41/48 compatibility). New publishes always have exactly
    # one. Callers run this in a command substitution (subshell), so the legacy
    # classification is derived from OUR OUTPUT by the verifier in its own shell.
    _pam_fs_probe d "$dir" || return 1
    tmp="$(_pam_tmp_file)" || return 1
    # shellcheck disable=SC2024 # caller-owned buffer: sudo tee would make the read-back file root-owned
    if ! _pam_snapshot_read "$dir/state" > "$tmp" 2> /dev/null; then
        rm -f -- "$tmp"
        return 1
    fi
    fields="$(awk -v magic="$_PAM_COMMON_MAGIC" -v expected="$((${#_PAM_COMMON_BASES[@]} + 1))" '
        BEGIN { magic_n=0; other=0; bad=0; rows=0; entries_n=0; entries_bad=0 }
        $0 == magic { magic_n++; next }
        /^# cros-enablement: savedir-path=\// { saved_path++; print; next }
        /^# cros-enablement: savedir-present=[01]$/ { saved_present++; print; next }
        /^# cros-enablement: savedir-mode=([0-7]+|-)$/ { saved_mode++; print; next }
        /^# cros-enablement: savedir-owner=[0-9]+:[0-9]+$/ || /^# cros-enablement: savedir-owner=-$/ {
            saved_owner++; print; next
        }
        /^# cros-enablement: savedir-entries=/ {
            entries_n++
            e=$0; sub(/^# cros-enablement: savedir-entries=/, "", e)
            if (split(e, ep, ":") != 3) entries_bad=1
            else {
                if (ep[1] !~ /^(absent|empty|nonempty)$/ || ep[2] !~ /^[0-9]+$/) entries_bad=1
                else if (ep[1] == "absent" && (ep[2] != "0" || ep[3] != "-")) entries_bad=1
                else if (ep[1] == "empty" && ep[2] != "0") entries_bad=1
                else if (ep[1] == "nonempty" && ep[2] == "0") entries_bad=1
                if (ep[3] != "-" && (length(ep[3]) != 64 || ep[3] !~ /^[0-9a-f]+$/)) entries_bad=1
            }
            print; next
        }
        /^#/ { other=1; next }
        {
            n = split($0, f, "\t")
            if (n != 8 || f[1] !~ /^[A-Za-z0-9-]+$/ || f[2] !~ /^\// || f[3] !~ /^[01]$/) {
                bad=1; next
            }
            if (seen[f[1]]++) bad=1
            if (f[3] == "0") {
                if (f[4] != "absent" || f[5] != "-" || f[6] != "-" || f[7] != "-" || f[8] != "-") bad=1
            } else if (f[4] == "file") {
                if (f[5] !~ /^[0-7]+$/ || length(f[5]) < 3 || length(f[5]) > 4 \
                    || f[6] !~ /^[0-9]+:[0-9]+$/ || f[7] != "-" \
                    || length(f[8]) != 64 || f[8] !~ /^[0-9a-f]+$/) bad=1
            } else if (f[4] == "link") {
                if (f[5] !~ /^[0-7]+$/ || length(f[5]) < 3 || length(f[5]) > 4 \
                    || f[6] !~ /^[0-9]+:[0-9]+$/ || f[7] == "" \
                    || length(f[8]) != 64 || f[8] !~ /^[0-9a-f]+$/) bad=1
            } else bad=1
            rows++
            print
        }
        END {
            if (magic_n != 1 || other || bad || rows != expected \
                || saved_path != 1 || saved_present != 1 || saved_mode != 1 || saved_owner != 1 \
                || entries_n > 1 || entries_bad) exit 1
        }
    ' "$tmp")"
    rc=$?
    rm -f -- "$tmp"
    [ "$rc" -eq 0 ] || return "$rc"
    printf '%s\n' "$fields"
    return 0
}

_pam_common_normalized_hash() {
    # Whitespace-insensitive but ORDER-SENSITIVE digest. The real
    # pam-auth-update may canonicalise spacing when it rewrites common-*; that
    # is NOT an admin edit and stays equivalent (PAM-43 control). An added,
    # removed or REORDERED MODULE line IS an admin edit: sorting the lines here
    # would erase exactly that ordering information, so keep the file order and
    # fail closed instead of silently overwriting it (PAM-17/PAM-53).
    local path="$1"
    if ! _pam_fs_probe f "$path"; then
        printf '%s\n' '-'
        return 0
    fi
    sudo cat -- "$path" 2> /dev/null \
        | awk '{ $1 = $1; if (NF) print }' \
        | sha256sum | awk '{print $1}'
}

_pam_probe_common_target() {
    # $1=absolute path -> present, type, mode, owner, link target, sha256.
    # type=unsupported is a fail-closed signal (directory / special file).
    local path="$1" present=0 type=absent mode="-" owner="-" link="-" sha="-"
    if _pam_fs_probe l "$path"; then
        present=1
        type='link'
        link="$(sudo readlink -- "$path")" || return 1
        sha="$(printf '%s' "$link" | sha256sum | awk '{print $1}')"
    elif _pam_fs_probe e "$path"; then
        if _pam_fs_probe d "$path" || ! _pam_fs_probe f "$path"; then
            printf '1\tunsupported\t-\t-\t-\t-\n'
            return 0
        fi
        present=1
        type='file'
        sha="$(sudo sha256sum -- "$path" | awk '{print $1}')"
    fi
    if [ "$present" -eq 1 ]; then
        mode="$(sudo stat -c '%a' -- "$path")" || return 1
        owner="$(sudo stat -c '%u:%g' -- "$path")" || return 1
    fi
    printf '%s\t%s\t%s\t%s\t%s\t%s\n' "$present" "$type" "$mode" "$owner" "$link" "$sha"
}

_pam_common_snapshot_row() {
    # $1=base $2=absolute path $3=files dir. Copies regular-file bytes and
    # prints the eight-field state row on stdout.
    local base="$1" path="$2" files="$3" probe present type mode owner link sha
    probe="$(_pam_probe_common_target "$path")" || return 1
    IFS=$'\t' read -r present type mode owner link sha <<< "$probe"
    case "$type" in
        unsupported)
            log_error "Unsupported PAM target at $path (directory or special file); refusing to snapshot it."
            return 1
            ;;
        file)
            if ! sudo cp -a -- "$path" "$files/$base" \
                || ! sudo cmp -s -- "$path" "$files/$base"; then
                log_error "Could not snapshot $path byte-for-byte into the common state snapshot."
                return 1
            fi
            ;;
    esac
    printf '%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\n' \
        "$base" "$path" "$present" "$type" "$mode" "$owner" "$link" "$sha"
}

_pam_common_cleanup_stage() {
    # $1=stage dir; ours, but report (never silently swallow) cleanup failures.
    if ! sudo rm -rf -- "$1" 2> /dev/null; then
        log_error "Could not clean the PAM common-state staging directory $1."
    fi
    return 0
}

_pam_common_snapshot_readable() {
    # $1=snapshot dir (published or staged). Read back the state file AND every
    # copied byte so a half-published/truncated snapshot can never be accepted.
    local dir="${1:-$_PAM_COMMON_SNAPSHOT_DIR}" fields line base path present type mode owner link sha
    local saved_present saved_mode saved_owner sum entries_line entries_class entries_count entries_sha
    fields="$(_pam_common_snapshot_fields "$dir")" || {
        log_error "$dir has a missing/corrupt PAM common-state manifest; failing closed."
        return 1
    }
    saved_present="$(printf '%s\n' "$fields" | sed -n 's/^# cros-enablement: savedir-present=//p')"
    saved_mode="$(printf '%s\n' "$fields" | sed -n 's/^# cros-enablement: savedir-mode=//p')"
    saved_owner="$(printf '%s\n' "$fields" | sed -n 's/^# cros-enablement: savedir-owner=//p')"
    entries_line="$(printf '%s\n' "$fields" | sed -n 's/^# cros-enablement: savedir-entries=//p')"
    # Legacy .common has neither line nor file; new snapshots must carry a
    # complete, checksum-matching entry-set manifest (no live comparison here:
    # this same reader is called AFTER external tools on restore).
    if [ -n "$entries_line" ]; then
        IFS=: read -r entries_class entries_count entries_sha <<< "$entries_line"
        if ! _pam_fs_probe f "$dir/savedir.entries"; then
            log_error "$dir/savedir.entries is missing; refusing an incomplete PAM common-state snapshot."
            return 1
        fi
        if [ "$entries_sha" != "-" ]; then
            sum="$(sudo sha256sum -- "$dir/savedir.entries" | awk '{print $1}')" || return 1
            if [ "$sum" != "$entries_sha" ]; then
                log_error "$dir/savedir.entries does not match its recorded checksum; refusing an incomplete snapshot."
                return 1
            fi
        fi
    fi
    case "$saved_present" in
        0) [ "$saved_mode" = "-" ] && [ "$saved_owner" = "-" ] || return 1 ;;
        1)
            case "$saved_mode" in
                [0-7] | [0-7][0-7] | [0-7][0-7][0-7] | [0-7][0-7][0-7][0-7]) ;;
                *)
                    log_error "Invalid savedir mode in $dir/state."
                    return 1
                    ;;
            esac
            case "$saved_owner" in
                *:*) ;;
                *)
                    log_error "Invalid savedir owner in $dir/state."
                    return 1
                    ;;
            esac
            ;;
        *)
            log_error "Invalid savedir presence in $dir/state."
            return 1
            ;;
    esac
    while IFS=$'\t' read -r base path present type mode owner link sha; do
        case "$base" in \#*) continue ;; esac
        [ "$type" = "file" ] || continue
        # The staged/published dir is root:0700: a non-root caller must probe
        # through sudo or every copy would look "missing" (PAM-19).
        if ! _pam_fs_probe f "$dir/files/$base"; then
            log_error "$dir/files/$base is missing; refusing an incomplete PAM common-state snapshot."
            return 1
        fi
        sum="$(sudo sha256sum -- "$dir/files/$base" | awk '{print $1}')" || return 1
        [ "$sum" = "$sha" ] || {
            log_error "$dir/files/$base does not match its recorded checksum; refusing an incomplete snapshot."
            return 1
        }
    done <<< "$fields"
    return 0
}

_pam_snapshot_common_state() {
    # Publish the third half AFTER sidecar + .saved. First-wins: an existing
    # .common is validated and never overwritten.
    local stage="${_PAM_COMMON_SNAPSHOT_DIR}.stage.$$" tmp="" base file
    local saved_present=1 saved_mode="-" saved_owner="-" rc=0
    local entries_list="" entries_class="absent" entries_count=0 entries_sha="-"
    _PAM_COMMON_PUBLISHED=0
    if _pam_fs_probe e "$_PAM_COMMON_SNAPSHOT_DIR"; then
        log_error "Orphaned $_PAM_COMMON_SNAPSHOT_DIR has no sidecar published by this invocation; preserving it."
        return 1
    fi
    _pam_common_cleanup_stage "$stage"
    # Create the STAGE itself root:0700 before /files. A bare
    # `install -d -m 700 -- "$stage/files"` leaves the implicitly created
    # parent at the caller's umask (0755 under CI's umask 0022); the published
    # .common would then be 0755 despite the CI check and the docs (the
    # .saved half already installs its stage explicitly at 0700).
    if ! sudo install -d -m 700 -- "$stage" \
        || ! sudo install -d -m 700 -- "$stage/files"; then
        log_error "Could not create the PAM common-state staging directory."
        return 1
    fi
    tmp="$(_pam_tmp_file)" || {
        _pam_common_cleanup_stage "$stage"
        return 1
    }
    if _pam_fs_probe d "$_PAM_SAVED_DIR"; then
        saved_present=1
        saved_mode="$(sudo stat -c '%a' -- "$_PAM_SAVED_DIR")" || rc=1
        saved_owner="$(sudo stat -c '%u:%g' -- "$_PAM_SAVED_DIR")" || rc=1
    else
        saved_present=0
    fi
    # Two-phase, fully privileged enumeration of ALL savedir entries. The class
    # and count must agree with savedir-present/count or nothing is published.
    entries_list="$(_pam_enumerate_saved_entries "$_PAM_SAVED_DIR" 1)" || {
        log_error "Could not enumerate the $_PAM_SAVED_DIR entry set; refusing to snapshot an incomplete saved profile directory."
        rc=1
    }
    # The directory probe above is the AUTHORITATIVE savedir state. An absent
    # directory yields a valid, zero-record buffer from allow_absent=1; that is
    # an ABSENT entry set, never an EMPTY one (which means "directory exists
    # but holds no profiles"). Keep the empty manifest file so the reader can
    # still verify it, but record absent:0:- so the 0:absent case below and the
    # final savedir entry-set check agree with the published filesystem state.
    if [ "$saved_present" -eq 0 ]; then
        entries_class="absent"
        entries_count=0
        entries_sha="-"
    elif [ -n "$entries_list" ]; then
        entries_count="$(_pam_count_nul_records "$entries_list")"
        entries_sha="$(sha256sum -- "$entries_list" | awk '{print $1}')"
        if [ "$entries_count" -eq 0 ]; then
            entries_class="empty"
        else
            entries_class="nonempty"
        fi
    fi
    if [ -n "$entries_list" ]; then
        if ! sudo install -m 600 -- "$entries_list" "$stage/savedir.entries"; then
            log_error "Could not install the savedir entry-set manifest into the common snapshot."
            rc=1
        fi
    fi
    case "$saved_present:$entries_class" in
        0:absent | 1:empty | 1:nonempty) ;;
        *)
            log_error "Inconsistent savedir snapshot: present=$saved_present but entry set is $entries_class/$entries_count; refusing to publish."
            rc=1
            ;;
    esac
    {
        printf '%s\n' "$_PAM_COMMON_MAGIC"
        printf '# cros-enablement: savedir-path=%s\n' "$_PAM_SAVED_DIR"
        printf '# cros-enablement: savedir-present=%s\n' "$saved_present"
        printf '# cros-enablement: savedir-mode=%s\n' "$saved_mode"
        printf '# cros-enablement: savedir-owner=%s\n' "$saved_owner"
        printf '# cros-enablement: savedir-entries=%s:%s:%s\n' "$entries_class" "$entries_count" "$entries_sha"
        for base in "${_PAM_COMMON_BASES[@]}"; do
            _pam_common_snapshot_row "$base" "$_PAM_DIR/$base" "$stage/files" || printf 'SNAPSHOT_ROW_FAILED\n'
        done
        _pam_common_snapshot_row sudo "$_PAM_SUDO_PATH" "$stage/files" || printf 'SNAPSHOT_ROW_FAILED\n'
    } >> "$tmp"
    # A row helper's failure is observable as an invalid extra line; never
    # publish a snapshot built from partial metadata.
    if [ "$rc" -ne 0 ] || grep -qF 'SNAPSHOT_ROW_FAILED' "$tmp" \
        || ! sudo install -m 600 -- "$tmp" "$stage/state" \
        || ! _pam_common_snapshot_readable "$stage"; then
        log_error "Could not build a complete PAM common/sudo state snapshot; refusing to publish it."
        rm -f -- "$tmp" "$entries_list"
        _pam_common_cleanup_stage "$stage"
        return 1
    fi
    rm -f -- "$tmp" "$entries_list"
    if _pam_fs_probe e "$_PAM_COMMON_SNAPSHOT_DIR"; then
        log_error "$_PAM_COMMON_SNAPSHOT_DIR appeared while staging; preserving it and refusing to publish."
        _pam_common_cleanup_stage "$stage"
        return 1
    fi
    # -T refuses a destination that appeared between the probe above and this
    # rename: a plain `mv dir dir` would nest OUR stage INSIDE the foreign
    # snapshot and even report success (P2-3 first-wins race).
    if ! sudo mv -T -- "$stage" "$_PAM_COMMON_SNAPSHOT_DIR"; then
        log_error "Could not publish the PAM common/sudo state snapshot."
        _pam_common_cleanup_stage "$stage"
        return 1
    fi
    _PAM_COMMON_PUBLISHED=1
    _pam_common_snapshot_readable || {
        log_error "Published PAM common/sudo state snapshot failed its read-back; refusing to continue."
        return 1
    }
    return 0
}

_pam_check_existing_common_snapshot() {
    # Called when an EXISTING sidecar won first-wins. A legacy sidecar predates
    # .common: degrade explicitly instead of claiming byte/metadata guarantees.
    if _pam_fs_probe e "$_PAM_COMMON_SNAPSHOT_DIR"; then
        _pam_common_snapshot_readable || return 1
        return 0
    fi
    if [ "${_PAM_VERIFY_LEGACY:-0}" -eq 1 ]; then
        log_warn "Legacy PAM snapshot has no $_PAM_COMMON_SNAPSHOT_DIR; common-*/sudo byte and metadata guarantees are unavailable for this install (best effort only)."
        return 0
    fi
    log_error "PAM sidecar carries metadata but $_PAM_COMMON_SNAPSHOT_DIR is missing; refusing a truncated three-half snapshot."
    return 1
}

# First-wins gate for an EXISTING sidecar. Invalid/partial metadata is never
# mistaken for "another installer published a complete snapshot". Legacy
# sidecars without saved-snapshot metadata stay compatible on a best-effort
# basis (they may predate the metadata line entirely).
_pam_validate_existing_snapshot() {
    local empty_rc=0 live_list count
    _pam_verify_sidecar_content || return 1
    case "$_PAM_VERIFY_SAVED" in
        complete)
            if [ ! -d "$_PAM_SAVED_SNAPSHOT_DIR" ] || ! _pam_saved_snapshot_readable; then
                log_error "Sidecar says saved-snapshot=complete but $_PAM_SAVED_SNAPSHOT_DIR is missing/unreadable; failing closed."
                return 1
            fi
            ;;
        absent)
            if [ -e "$_PAM_SAVED_SNAPSHOT_DIR" ]; then
                log_error "Sidecar says saved-snapshot=absent but $_PAM_SAVED_SNAPSHOT_DIR exists; failing closed."
                return 1
            fi
            ;;
        *)
            if [ "$_PAM_VERIFY_LEGACY" -ne 1 ]; then
                log_error "PAM sidecar has unrecognised saved-snapshot state '$_PAM_VERIFY_SAVED'; failing closed."
                return 1
            fi
            log_info "Legacy PAM sidecar without any optional metadata; using best-effort compatibility."
            if [ -d "$_PAM_SAVED_SNAPSHOT_DIR" ]; then
                empty_rc=0
                _pam_saved_snapshot_is_empty || empty_rc=$?
                case "$empty_rc" in
                    0)
                        # The previous release published an EMPTY .saved when
                        # /var/lib/pam existed but held no profiles. There are
                        # no original bytes to preserve; treat it as absent
                        # (never delete it - it may matter for manual recovery).
                        log_info "Legacy $_PAM_SAVED_SNAPSHOT_DIR is empty; treating it as saved-snapshot=absent."
                        ;;
                    1)
                        _pam_saved_snapshot_readable || {
                            log_error "Legacy saved PAM profile snapshot is unreadable; failing closed."
                            return 1
                        }
                        ;;
                    *)
                        log_error "Could not inspect legacy $_PAM_SAVED_SNAPSHOT_DIR; failing closed."
                        return 1
                        ;;
                esac
            else
                # Re-review #15 finding #3: NEVER re-snapshot the LIVE savedir to
                # repair a missing legacy .saved. install's --package may already
                # have changed those files, so a copy made now would silently
                # bless modified bytes as "original". Only an ABSENT/empty live
                # savedir can honestly be classified as saved-snapshot=absent;
                # a populated one needs manual recovery (PAM-41 empty case stays
                # compatible). Reviewer P2-1: a missing savedir makes sudo find
                # return 1, which must NOT become an install hard failure - the
                # old `[ -d ] || return 0` probe allowed that upgrade path. Only
                # an EXISTING but unreadable savedir fails closed.
                if ! _pam_fs_probe d "$_PAM_SAVED_DIR"; then
                    log_info "Legacy PAM sidecar has no .saved and $_PAM_SAVED_DIR does not exist; treating it as saved-snapshot=absent."
                else
                    live_list="$(_pam_enumerate_saved_files "$_PAM_SAVED_DIR")" || {
                        log_error "Could not inspect $_PAM_SAVED_DIR for the missing legacy saved snapshot; failing closed."
                        return 1
                    }
                    count="$(_pam_count_enumerated_files "$live_list")"
                    rm -f -- "$live_list"
                    if [ "$count" -gt 0 ]; then
                        log_error "Legacy PAM sidecar has no .saved while $_PAM_SAVED_DIR holds profile files (possibly modified by --package); refusing to re-snapshot live state - manual recovery required."
                        return 1
                    fi
                    log_info "Legacy PAM sidecar has no .saved and $_PAM_SAVED_DIR is empty; treating it as saved-snapshot=absent."
                fi
            fi
            ;;
    esac
    return 0
}

# Remove everything WE just published after a failed read-back. The sidecar is
# ours because this invocation won the hard-link race; .saved is ours ONLY when
# $1=1. An orphaned .saved from a previous crash/admin action is the sole copy
# of the original bytes and must NEVER be destroyed here (review P1-2).
_pam_rollback_own_snapshot() {
    local published_saved="${1:-0}" published_common="${2:-0}"
    sudo rm -f -- "$_PAM_SEL_SIDECAR" 2> /dev/null \
        || log_error "Could not remove the sidecar published by this invocation."
    if [ "$published_saved" -eq 1 ]; then
        sudo rm -rf -- "$_PAM_SAVED_SNAPSHOT_DIR" 2> /dev/null \
            || log_error "Could not remove the saved snapshot published by this invocation."
    fi
    if [ "$published_common" -eq 1 ]; then
        sudo rm -rf -- "$_PAM_COMMON_SNAPSHOT_DIR" 2> /dev/null \
            || log_error "Could not remove the common state snapshot published by this invocation."
    fi
    _pam_snapshot_cleanup_stage
}

_pam_snapshot_selection() {
    # A complete transaction: either BOTH halves of the snapshot are published
    # and verified, or nothing is published and this function returns non-zero.
    # Any failure is a hard gate failure for the Debian installer.
    local sel="" sel_rc=0 seen="" seen_line="" saved_line="" saved_state="absent"
    local tmp="" won=0 staged=0 published_saved=0 published_common=0 list count
    if [ -e "$_PAM_SEL_SIDECAR" ]; then
        log_info "Keeping the existing PAM selection snapshot at $_PAM_SEL_SIDECAR (first-wins)."
        _pam_validate_existing_snapshot || return 1
        _pam_check_existing_common_snapshot || return 1
        return 0
    fi
    # P1-2: a .saved without a sidecar may be the ONLY surviving original copy
    # (crash between publishes, a P1-1 consume failure, or an admin deleting
    # the sidecar). Never delete or overwrite it; fail closed and preserve it.
    if [ -e "$_PAM_SAVED_SNAPSHOT_DIR" ]; then
        log_error "Orphaned saved PAM profile snapshot $_PAM_SAVED_SNAPSHOT_DIR has no selection sidecar; preserving it and refusing to publish a new snapshot."
        return 1
    fi
    # Same rule for the third half: an orphaned .common is the only surviving
    # copy of the ORIGINAL common-*/sudo bytes/metadata (which the tool has
    # already rewritten), so it must never be replaced or removed here.
    if _pam_fs_probe e "$_PAM_COMMON_SNAPSHOT_DIR"; then
        log_error "Orphaned PAM common-state snapshot $_PAM_COMMON_SNAPSHOT_DIR has no selection sidecar; preserving it and refusing to publish a new snapshot."
        return 1
    fi
    # rc 0 + empty stdout is a LEGAL empty selection. rc 1 means the key is
    # absent / unreadable and must never be snapshotted as a successful empty.
    sel="$(_pam_read_selection)" || sel_rc=$?
    if [ "$sel_rc" -ne 0 ]; then
        log_error "Could not read debconf libpam-runtime/profiles (key absent or tool failure); refusing to snapshot an unreadable selection."
        return 1
    fi
    # P2-2: "tool genuinely unavailable" is the ONLY case allowed to produce
    # a legacy (value-only) snapshot. If debconf-communicate exists but FGET
    # fails, returns a non-true/false value or times out, that is a hard failure
    # of the same severity as a failed GET - never downgrade it to legacy.
    if command -v debconf-communicate > /dev/null 2>&1; then
        if ! seen="$(_pam_read_selection_seen)"; then
            log_error "debconf-communicate is available but reading the seen flag failed; refusing to snapshot a partial selection."
            return 1
        fi
        seen_line="# cros-enablement: selection-seen=$seen"
    else
        log_warn "debconf-communicate is unavailable; the snapshot restores the value only (legacy behaviour)."
    fi
    # Record whether /var/lib/pam existed at all, so restore can distinguish
    # "there was nothing to snapshot" from "the snapshot failed".
    if [ -d "$_PAM_SAVED_DIR" ]; then
        if ! _pam_stage_saved_dir; then
            log_error "Could not snapshot every saved PAM profile file; refusing to continue."
            return 1
        fi
        list="$(_pam_enumerate_saved_files "$_PAM_SAVED_SNAPSHOT_STAGE")" || {
            log_error "Could not enumerate the staged saved profile snapshot; refusing to continue."
            _pam_snapshot_cleanup_stage
            return 1
        }
        count="$(_pam_count_enumerated_files "$list")"
        rm -f -- "$list"
        if [ "$count" -eq 0 ]; then
            # An empty savedir holds no original bytes; recording "complete"
            # would demand a non-empty .saved that cannot exist (P2-3).
            log_info "$_PAM_SAVED_DIR is empty; recording saved-snapshot=absent."
            saved_state="absent"
            _pam_snapshot_cleanup_stage
        else
            saved_state="complete"
            staged=1
        fi
    else
        log_info "No saved PAM profile directory at $_PAM_SAVED_DIR; recording saved-snapshot=absent."
    fi
    saved_line="# cros-enablement: saved-snapshot=$saved_state"

    tmp="${_PAM_SEL_SIDECAR}.tmp.$$"
    _pam_remove_temp_file "$tmp"
    if ! {
        printf '%s\n' "$_PAM_SEL_MAGIC"
        [ -z "$seen_line" ] || printf '%s\n' "$seen_line"
        printf '%s\n' "$saved_line"
        printf '%s\n' "$sel"
    } | sudo tee "$tmp" > /dev/null; then
        log_error "Could not write the PAM selection snapshot; refusing to continue."
        _pam_remove_temp_file "$tmp"
        if [ "$staged" -eq 1 ]; then _pam_snapshot_cleanup_stage; fi
        return 1
    fi
    # tee inherits the caller's umask (077 under passwordless sudo), which would
    # leave a 0600 root-owned sidecar that a NON-ROOT uninstall cannot read.
    if ! sudo chmod 0644 -- "$tmp"; then
        log_error "Could not chmod the PAM selection snapshot; refusing to continue (a non-root uninstall could not read it)."
        _pam_remove_temp_file "$tmp"
        if [ "$staged" -eq 1 ]; then _pam_snapshot_cleanup_stage; fi
        return 1
    fi

    # Hard-link publish. On a genuine race the existing sidecar must still be
    # proven COMPLETE before we are allowed to report success (first-wins).
    # WITH -T: a symlink-to-dir/real-dir dest fails EEXIST (→ winner
    # validation below) instead of plain ln depositing $tmp inside it and
    # reporting a bogus win with no sidecar published.
    if sudo ln -T -- "$tmp" "$_PAM_SEL_SIDECAR" 2> /dev/null; then
        won=1
    fi
    _pam_remove_temp_file "$tmp"
    if [ "$won" -eq 0 ]; then
        if [ "$staged" -eq 1 ]; then _pam_snapshot_cleanup_stage; fi
        if [ -e "$_PAM_SEL_SIDECAR" ]; then
            log_info "Another installer published $_PAM_SEL_SIDECAR first; validating its snapshot."
            _pam_validate_existing_snapshot || return 1
            _pam_check_existing_common_snapshot || return 1
            return 0
        fi
        log_error "Could not publish the PAM selection snapshot; refusing to continue."
        return 1
    fi

    if [ "$saved_state" = "complete" ]; then
        if ! _pam_publish_saved_dir; then
            log_error "Could not publish the saved PAM profile snapshot; refusing to continue."
            # An existing .saved is an orphan, NOT ours: flag 0 preserves it.
            _pam_rollback_own_snapshot 0
            return 1
        fi
        published_saved=1
    else
        # No live savedir: a .saved here would contradict our metadata. Never
        # delete it (it may be an orphan's only copy) - fail closed instead.
        if [ -e "$_PAM_SAVED_SNAPSHOT_DIR" ]; then
            log_error "$_PAM_SAVED_SNAPSHOT_DIR appeared while recording saved-snapshot=absent; preserving it and refusing to continue."
            _pam_rollback_own_snapshot 0
            return 1
        fi
        _pam_snapshot_cleanup_stage
    fi

    # Third half: the ORIGINAL common-*/sudo state must be captured before any
    # sed/--package mutation. If it cannot be built and verified, unwind all
    # three halves published by THIS invocation (orphans are never touched).
    if ! _pam_snapshot_common_state; then
        log_error "Could not publish the PAM common/sudo state snapshot; refusing to continue."
        # P2-3: existence is NOT ownership. If a foreign installer published
        # .common before our mv (or our mv lost the race), it is its ONLY copy:
        # _PAM_COMMON_PUBLISHED stays 0 and rollback preserves it byte-for-byte.
        _pam_rollback_own_snapshot "$published_saved" "$_PAM_COMMON_PUBLISHED"
        return 1
    fi
    published_common=1

    # Read back all THREE published halves before allowing any common-* /
    # debconf mutation. A failure unwinds our own publication.
    if ! _pam_verify_sidecar_content \
        || [ "$_PAM_VERIFY_VALUE" != "$sel" ] \
        || [ "$_PAM_VERIFY_SEEN" != "$seen" ] \
        || [ "$_PAM_VERIFY_SAVED" != "$saved_state" ]; then
        log_error "PAM selection snapshot failed its read-back verification; refusing to continue."
        _pam_rollback_own_snapshot "$published_saved" "$published_common"
        return 1
    fi
    if [ "$saved_state" = "complete" ] \
        && { ! _pam_saved_snapshot_readable || ! _pam_saved_snapshot_matches_live; }; then
        log_error "Saved PAM profile snapshot failed its read-back verification; refusing to continue."
        _pam_rollback_own_snapshot "$published_saved" "$published_common"
        return 1
    fi
    if ! _pam_common_snapshot_readable; then
        log_error "PAM common/sudo state snapshot failed its read-back verification; refusing to continue."
        _pam_rollback_own_snapshot "$published_saved" "$published_common"
        return 1
    fi
    log_info "Snapshotted the PAM profile selection to $_PAM_SEL_SIDECAR (saved-snapshot=$saved_state; common-state=complete)."
    return 0
}

_pam_selection_from_sidecar() {
    [ -f "$_PAM_SEL_SIDECAR" ] || return 1
    # All '# ...' lines are metadata (magic + optional seen flag), never data.
    sed '/^#/d' "$_PAM_SEL_SIDECAR" | tail -n 1
}

# Optional metadata added to new sidecars. A legacy sidecar has no such line:
# in that case restore the VALUE only and leave the live seen flag untouched.
_pam_selection_seen_from_sidecar() {
    [ -f "$_PAM_SEL_SIDECAR" ] || return 1
    local v
    v="$(sed -n 's/^# cros-enablement: selection-seen=\(true\|false\)$/\1/p' \
        "$_PAM_SEL_SIDECAR" | tail -n 1)"
    case "$v" in
        true | false)
            printf '%s' "$v"
            return 0
            ;;
        *) return 1 ;;
    esac
}

# pam-auth-update persists the debconf multiselect in canonical "a, b, c"
# order. An administrator's raw value may use a different order/spacing, which
# the tool canonicalizes on the next --package. Accept a whitespace-insensitive
# set match too, but NEVER accept a different set: a mismatch keeps the sidecar
# and returns 1 (fail closed).
_pam_selection_set() {
    tr ',' '\n' \
        | sed -e 's/^[[:space:]]*//' -e 's/[[:space:]]*$//' \
        | awk 'NF' | sort
}
_pam_selection_equal() {
    local e a
    [ "$1" = "$2" ] && return 0
    e="$(printf '%s\n' "$1" | _pam_selection_set)"
    a="$(printf '%s\n' "$2" | _pam_selection_set)"
    [ -n "$e" ] && [ "$e" = "$a" ]
}

# Re-review #20 finding #5: the operation txn records the EXACT debconf raw
# value. A reordered (but set-equivalent) value is a drift, not a restored
# value: _pam_selection_equal's canonicalisation belongs to the legacy
# uninstall path only, never to a handler that promised byte-exact restore.
_pam_selection_equal_exact() {
    [ "$1" = "$2" ]
}

_pam_restore_savedir_metadata() {
    # Restore the LIVE savedir's own mode/owner/presence from .common. Called
    # both before copying saved files back and again after all external tool
    # calls (so a tool that chmods the directory cannot go unnoticed).
    local fields line path present mode owner saved_path rc=0
    fields="$(_pam_common_snapshot_fields)" || {
        log_error "Could not read the PAM common-state manifest for the savedir metadata restore."
        return 1
    }
    while IFS=$'\t' read -r line; do
        case "$line" in
            \#\ cros-enablement:\ savedir-path=*) saved_path="${line#*=}" ;;
            \#\ cros-enablement:\ savedir-present=*) present="${line#*=}" ;;
            \#\ cros-enablement:\ savedir-mode=*) mode="${line#*=}" ;;
            \#\ cros-enablement:\ savedir-owner=*) owner="${line#*=}" ;;
        esac
    done <<< "$fields"
    if [ "$saved_path" != "$_PAM_SAVED_DIR" ]; then
        log_error "Saved PAM profile directory changed from '$saved_path' to '$_PAM_SAVED_DIR'; refusing to restore into a different location."
        return 1
    fi
    if [ "$present" = "1" ]; then
        if _pam_fs_probe d "$_PAM_SAVED_DIR" && ! _pam_fs_probe l "$_PAM_SAVED_DIR"; then
            :
        elif ! sudo install -d -m "$mode" -- "$_PAM_SAVED_DIR"; then
            log_error "Could not recreate $_PAM_SAVED_DIR with its original mode."
            return 1
        fi
        # chown first: changing ownership can clear setuid/setgid bits.
        if ! sudo chown "$owner" -- "$_PAM_SAVED_DIR" \
            || ! sudo chmod "$mode" -- "$_PAM_SAVED_DIR"; then
            log_error "Could not restore the original mode/owner of $_PAM_SAVED_DIR."
            return 1
        fi
    elif [ "$present" = "0" ]; then
        if _pam_fs_probe d "$_PAM_SAVED_DIR" && ! _pam_fs_probe l "$_PAM_SAVED_DIR"; then
            if ! sudo rmdir -- "$_PAM_SAVED_DIR" 2> /dev/null; then
                log_error "$_PAM_SAVED_DIR was originally absent but is now a non-empty directory; refusing to delete live state - manual recovery required."
                return 1
            fi
        fi
    else
        log_error "Invalid savedir presence in the PAM common-state manifest."
        return 1
    fi
    return "$rc"
}

_pam_restore_saved_dir_snapshot() {
    local f base rc=0 list meta="" meta_path="$_PAM_SAVED_SNAPSHOT_DIR/saved.meta"
    local row row_mode row_owner
    _pam_fs_probe d "$_PAM_SAVED_SNAPSHOT_DIR" || return 0
    # An operation txn records each saved file's ORIGINAL mode/owner alongside
    # its bytes (the copies are root:0600 and read via _pam_txn_read). Restore
    # them too, so a later classification never mistakes our own metadata
    # change for an administrator's edit. In a txn the meta record lives at
    # the txn ROOT, not beside the bytes in txn/saved (published .saved keeps
    # the historical layout). R23-05 made this mandatory: a 0600 copy copied
    # back without its original mode would look like administrator drift.
    if [ -n "$_PAM_TXN_DIR" ] && [ "$_PAM_SAVED_SNAPSHOT_DIR" = "$_PAM_TXN_DIR/saved" ] \
        && _pam_fs_probe f "$_PAM_TXN_DIR/saved.meta"; then
        meta_path="$_PAM_TXN_DIR/saved.meta"
    fi
    if _pam_fs_probe f "$meta_path"; then
        meta="$(_pam_tmp_file)" || return 1
        # shellcheck disable=SC2024 # caller-owned buffer, not a root-owned redirect
        if ! _pam_snapshot_read "$meta_path" > "$meta" 2> /dev/null; then
            rm -f -- "$meta"
            return 1
        fi
    fi
    # Restore the directory's ORIGINAL mode/owner before writing into it; the
    # old unconditional `install -d -m 755` silently destroyed a root:0700
    # savedir (finding #3). Legacy snapshots have no .common: keep the old
    # fallback and say so explicitly.
    if _pam_fs_probe e "$_PAM_COMMON_SNAPSHOT_DIR"; then
        _pam_restore_savedir_metadata || return 1
    else
        log_warn "No PAM common-state snapshot; $_PAM_SAVED_DIR directory metadata is restored on a best-effort basis only."
        if [ ! -d "$_PAM_SAVED_DIR" ]; then
            if ! sudo install -d -m 755 -- "$_PAM_SAVED_DIR"; then
                log_error "Could not recreate $_PAM_SAVED_DIR for the saved PAM profile restore."
                return 1
            fi
        fi
    fi
    # The snapshot dir is root:0700. A plain user glob matches nothing for a
    # non-root caller (rc 0, no warning), leaving /var/lib/pam permanently
    # inconsistent with common-*. Enumerate, copy AND verify every file through
    # sudo; never delete the snapshot (it may be the only surviving copy).
    list="$(_pam_enumerate_saved_files "$_PAM_SAVED_SNAPSHOT_DIR")" || {
        log_error "Could not enumerate the saved PAM profile snapshot."
        return 1
    }
    while IFS= read -r -d '' f; do
        base="${f##*/}"
        if ! sudo cp -a -- "$f" "$_PAM_SAVED_DIR/$base" \
            || ! sudo cmp -s -- "$f" "$_PAM_SAVED_DIR/$base"; then
            log_error "Could not restore saved PAM profile '$base' byte-for-byte from its snapshot."
            rc=1
            continue
        fi
        if [ -n "$meta" ]; then
            row="$(awk -F '\t' -v b="$base" '$1 == b { print $2 "\t" $3; exit }' "$meta")"
            IFS=$'\t' read -r row_mode row_owner <<< "$row"
            case "$row_mode" in
                [0-7]*)
                    case "$row_owner" in
                        *:*)
                            if ! sudo chown "$row_owner" -- "$_PAM_SAVED_DIR/$base" \
                                || ! sudo chmod "$row_mode" -- "$_PAM_SAVED_DIR/$base"; then
                                log_error "Could not restore the original mode/owner of saved PAM profile '$base'."
                                rc=1
                            fi
                            ;;
                        *)
                            log_error "Invalid saved profile owner in the transaction metadata for '$base'."
                            rc=1
                            ;;
                    esac
                    ;;
                '')
                    log_error "Saved PAM profile '$base' has no mode/owner row in the transaction metadata."
                    rc=1
                    ;;
                *)
                    log_error "Invalid saved profile mode in the transaction metadata for '$base'."
                    rc=1
                    ;;
            esac
        fi
    done < "$list"
    rm -f -- "$list"
    [ -n "$meta" ] && rm -f -- "$meta"
    return "$rc"
}

# rc 0 = converged, 1 = tool failed, 2 = tool unavailable. A non-zero rc is
# reported by the caller as a WARNING but never fails the install: the
# first-wins snapshot is kept so uninstall can converge later (PAM-16).
_pam_converge_profiles() {
    # Every invocation starts unproven: a failed/absent tool or a failed sample
    # may never inherit authorship from an earlier successful convergence.
    _pam_txn_set_author unproven || return 1
    if ! command -v pam-auth-update > /dev/null 2>&1; then
        log_warn "pam-auth-update is unavailable; keeping the selection snapshot for uninstall convergence."
        _pam_txn_converge_seam unavailable || :
        return 2
    fi
    if ! sudo pam-auth-update --package; then
        log_warn "pam-auth-update --package failed; keeping the selection snapshot for uninstall convergence."
        _pam_txn_converge_seam failed || :
        return 1
    fi
    # The tool returned successfully. OUR sample of the resulting state is the
    # product-owned witness; no variable is exported and no marker is expected.
    if ! _pam_txn_prove_convergence; then
        log_error "PAM convergence output could not be witnessed; its authorship stays unproven and rollback will fail closed."
        _pam_txn_converge_seam sample-failed || :
        return 1
    fi
    if ! _pam_txn_converge_seam proven; then
        log_error "PAM convergence post-sample probe failed; its output stays unproven."
        _pam_txn_set_author unproven || :
        return 1
    fi
    log_info "pam-auth-update --package converged the debconf selection and saved profiles (no fprintd)."
    return 0
}

_pam_keep_retry_data() {
    log_error "PAM snapshot restore FAILED; keeping $_PAM_SEL_SIDECAR, $_PAM_SAVED_SNAPSHOT_DIR and $_PAM_COMMON_SNAPSHOT_DIR (if present) intact for retry."
}

# Rebuild the EXACT sidecar from the values still held in variables after a
# partially failed consume. Reproducing from parts (rather than from a `$(cat)`
# variable) preserves the legal EMPTY data line and all metadata verbatim.
_pam_rebuild_sidecar() {
    local value="$1" seen="$2" has_seen="$3" saved_state="$4" is_legacy="${5:-0}"
    local tmp="${_PAM_SEL_SIDECAR}.rebuild.$$"
    if ! sudo rm -f -- "$tmp" 2> /dev/null; then
        log_error "Could not clear the sidecar rebuild temp file $tmp."
        return 1
    fi
    if ! {
        printf '%s\n' "$_PAM_SEL_MAGIC"
        if [ "$is_legacy" -eq 0 ]; then
            if [ "$has_seen" -eq 1 ]; then
                printf '# cros-enablement: selection-seen=%s\n' "$seen"
            fi
            printf '# cros-enablement: saved-snapshot=%s\n' "$saved_state"
        fi
        printf '%s\n' "$value"
    } | sudo tee "$tmp" > /dev/null; then
        log_error "Could not write the rebuilt PAM selection sidecar."
        _pam_remove_temp_file "$tmp"
        return 1
    fi
    if ! sudo chmod 0644 -- "$tmp"; then
        log_error "Could not chmod the rebuilt PAM selection sidecar."
        _pam_remove_temp_file "$tmp"
        return 1
    fi
    # WITH -T for the same reason as the snapshot publish: the dest is
    # expected absent (the consume path rm -f'd it), so EEXIST semantics are
    # unchanged for a genuine winner, while a symlink-to-dir/real-dir plant
    # fails closed here instead of depositing $tmp inside it (the read-back
    # below would also catch it, but leaving a stray hardlink behind).
    if ! sudo ln -T -- "$tmp" "$_PAM_SEL_SIDECAR" 2> /dev/null; then
        log_error "Could not publish the rebuilt PAM selection sidecar."
        _pam_remove_temp_file "$tmp"
        return 1
    fi
    _pam_remove_temp_file "$tmp"
    if ! _pam_verify_sidecar_content; then
        log_error "Rebuilt PAM selection sidecar failed read-back parsing."
        return 1
    fi
    if [ "$_PAM_VERIFY_VALUE" != "$value" ]; then
        log_error "Rebuilt PAM selection sidecar lost its value."
        return 1
    fi
    if [ "$is_legacy" -eq 1 ]; then
        if [ "$_PAM_VERIFY_LEGACY" -ne 1 ]; then
            log_error "Rebuilt legacy PAM sidecar no longer parses as legacy."
            return 1
        fi
    elif { [ "$has_seen" -eq 1 ] && [ "$_PAM_VERIFY_SEEN" != "$seen" ]; } \
        || [ "$_PAM_VERIFY_SAVED" != "$saved_state" ]; then
        log_error "Rebuilt PAM selection sidecar lost its metadata."
        return 1
    fi
    return 0
}

# Consume the snapshot with a recoverable order. We remove the sidecar FIRST
# while .saved is still the only original copy; if .saved removal then fails,
# the sidecar is rebuilt from the values still in memory. For the first two
# halves, every exit has BOTH halves present (retryable) or BOTH gone (success)
# (review P1-1). EXCEPTION: the third (.common) half is consumed AFTER .saved;
# if that final removal fails the saved bytes are gone and CANNOT be rebuilt
# from memory, so the rebuilt sidecar is forensics only and MANUAL recovery is
# REQUIRED -- never claim the three halves stay retryable (final review P2).
_pam_consume_snapshot() {
    local value="$1" seen="$2" has_seen="$3" saved_state="$4" is_legacy="${5:-0}"
    if ! sudo rm -f -- "$_PAM_SEL_SIDECAR" \
        || [ -e "$_PAM_SEL_SIDECAR" ]; then
        log_error "Could not remove $_PAM_SEL_SIDECAR; both halves are kept intact for retry."
        _pam_keep_retry_data
        return 1
    fi
    if ! sudo rm -rf -- "$_PAM_SAVED_SNAPSHOT_DIR" \
        || [ -e "$_PAM_SAVED_SNAPSHOT_DIR" ]; then
        log_error "Could not remove $_PAM_SAVED_SNAPSHOT_DIR; rebuilding the sidecar so both halves stay retryable."
        if _pam_rebuild_sidecar "$value" "$seen" "$has_seen" "$saved_state" "$is_legacy"; then
            _pam_keep_retry_data
        else
            log_error "CRITICAL: could not rebuild the PAM selection sidecar; the original bytes remain at $_PAM_SAVED_SNAPSHOT_DIR but manual recovery is REQUIRED."
        fi
        return 1
    fi
    # Third half LAST: .saved is already gone here, so a failure is NOT
    # retryable -- rebuilding the sidecar cannot recreate the consumed saved
    # bytes (a retry would fail closed on saved-snapshot=complete). Keep the
    # rebuilt sidecar for forensics and say so explicitly (final review P2).
    if _pam_fs_probe e "$_PAM_COMMON_SNAPSHOT_DIR"; then
        if ! sudo rm -rf -- "$_PAM_COMMON_SNAPSHOT_DIR" \
            || _pam_fs_probe e "$_PAM_COMMON_SNAPSHOT_DIR"; then
            log_error "Could not remove $_PAM_COMMON_SNAPSHOT_DIR; .saved was already consumed and cannot be rebuilt, so this state is NOT retryable."
            if _pam_rebuild_sidecar "$value" "$seen" "$has_seen" "$saved_state" "$is_legacy"; then
                log_error "CRITICAL: PAM snapshot consume failed at the third half; the rebuilt sidecar and original common/sudo state remain at $_PAM_COMMON_SNAPSHOT_DIR but manual recovery is REQUIRED."
            else
                log_error "CRITICAL: could not rebuild the PAM selection sidecar; the original common/sudo state remains at $_PAM_COMMON_SNAPSHOT_DIR but manual recovery is REQUIRED."
            fi
            return 1
        fi
    fi
    return 0
}

# Re-apply the ORIGINAL common-*/sudo state AFTER every external tool call.
# This is deliberately idempotent: stage -> verify -> atomic mv -T (regular file
# and symlink), rm -f (was absent). A directory at any target is a hard failure -
# rm -rf would destroy live state. No sed is used here (PAM-7).
# $1=force (0 normal uninstall, 1 failed-transaction recovery). Force ONLY
# skips the "external semantic change" refusal: the snapshot is the sole
# authority and an admin/tool-added line must be discarded. All HARD failures
# (probe errors, directories at a target, stage/install/mv failures, post-read
# mismatch, entry-set divergence) stay fatal in both modes.
_pam_restore_common_state_from_snapshot() {
    local force="${1:-0}"
    local fields base path present type mode owner link sha stage probe live
    local live_norm snap_norm restore_version rc=0 entries_rc=0
    local classified_version=""
    local conv_row="" conv_present="" conv_type="" conv_mode="" conv_owner=""
    local conv_link="" conv_sha="" conv_absent=0 lp="" lt=""
    local absent_version="" snap_version="" conv_tmp=""
    fields="$(_pam_common_snapshot_fields)" || {
        log_error "Could not read $_PAM_COMMON_SNAPSHOT_DIR/state for the final common/sudo restore."
        return 1
    }
    while IFS=$'\t' read -r base path present type mode owner link sha; do
        case "$base" in \#*) continue ;; esac
        # R23-03: the post-convergence record is the ONLY authority for a
        # transaction-owned absence. Read it from the per-operation txn (never
        # from the retained uninstall snapshot); a legacy/uninstall caller has
        # no such record and keeps the historical behaviour below.
        conv_row=""
        conv_present="" conv_type="" conv_mode="" conv_owner="" conv_link="" conv_sha=""
        conv_absent=0
        if [ -n "$_PAM_TXN_DIR" ] && _pam_fs_probe f "$_PAM_TXN_DIR/converged.targets"; then
            conv_tmp="$(_pam_tmp_file)" || {
                rc=1
                continue
            }
            if _pam_txn_read converged.targets > "$conv_tmp" 2> /dev/null; then
                conv_row="$(awk -F '\t' -v b="$base" '$1 == b { print; exit }' \
                    "$conv_tmp")"
            else
                log_error "Could not read the transaction's converged target record for $path; failing closed."
                # Do not fall through to the rm/publish branches with an empty
                # conv_row: the drift guards must not be skipped on a read error.
                rc=1
                continue
            fi
            rm -f -- "$conv_tmp"
            if [ -n "$conv_row" ]; then
                IFS=$'\t' read -r _ conv_present conv_type conv_mode conv_owner \
                    conv_link conv_sha <<< "$conv_row"
                if [ "$conv_present" = 0 ] && [ "$conv_type" = absent ] \
                    && [ "$conv_mode" = - ] && [ "$conv_owner" = - ] \
                    && [ "$conv_link" = - ] && [ "$conv_sha" = - ]; then
                    conv_absent=1
                fi
            fi
        fi
        if _pam_fs_probe d "$path" && ! _pam_fs_probe l "$path"; then
            log_error "Refusing to restore PAM target $path: a directory occupies it (manual recovery required)."
            rc=1
            continue
        fi
        case "$type" in
            absent)
                # Keep the historical rm -f path, but when a converged record
                # exists it must still prove THIS absence: never delete an
                # unrelated file that appeared at an originally absent target.
                if [ -n "$conv_row" ] && [ "$conv_absent" -ne 1 ]; then
                    log_error "Refusing to remove $path: the converged transaction record no longer proves its absence."
                    rc=1
                    continue
                fi
                if [ "$conv_absent" -eq 1 ]; then
                    probe="$(_pam_probe_common_target "$path")" || {
                        log_error "Could not probe PAM target $path before removing a converged absence."
                        rc=1
                        continue
                    }
                    IFS=$'\t' read -r lp lt _ <<< "$probe"
                    if [ "$lp" != 0 ] || [ "$lt" != absent ]; then
                        log_error "Refusing to remove $path: live state ($probe) no longer matches the converged absent record."
                        rc=1
                        continue
                    fi
                fi
                if ! sudo rm -f -- "$path" || _pam_fs_probe e "$path" || _pam_fs_probe l "$path"; then
                    log_error "Could not remove PAM target $path recorded as originally absent."
                    rc=1
                fi
                ;;
            link)
                # Finding #4: an already-identical link is NOT recreated (no
                # needless unlink window). When it must be rebuilt, stage the
                # link IN THE SAME DIRECTORY and chown -h the LINK ITSELF (a
                # plain chown would follow it and change the target's owner),
                # then rename with -T: without -T, mv follows a symlink-to-dir
                # destination and deposits the stage INSIDE that directory.
                probe="$(_pam_probe_common_target "$path")" || {
                    log_error "Could not probe PAM symlink $path for idempotent restore."
                    rc=1
                    continue
                }
                live="$(printf '%s' "$probe" | cut -f2-)"
                if [ "$live" = "$(printf '%s\t%s\t%s\t%s\t%s' "$type" "$mode" "$owner" "$link" "$sha")" ]; then
                    continue
                fi
                stage="${path}.cros-common-restore.$$"
                sudo rm -f -- "$stage" 2> /dev/null
                if ! sudo ln -sfn -- "$link" "$stage" \
                    || ! sudo chown -h -- "$owner" "$stage" \
                    || ! sudo mv -T -f -- "$stage" "$path"; then
                    log_error "Could not restore PAM symlink $path -> $link with its original owner."
                    sudo rm -f -- "$stage" 2> /dev/null
                    rc=1
                fi
                ;;
            file)
                # R23-03: snapshot=file + converged=present:0/type=absent +
                # classifier=restore is the ONLY licence to recreate a missing
                # original. The classified (absent) version is carried into the
                # create helper; force=1 cannot skip its drift checks. An
                # arbitrary absent target is never authority to overwrite.
                if [ "$conv_absent" -eq 1 ] && [ -n "$_PAM_TXN_DIR" ] \
                    && [ "${_PAM_TXN_CLASS[$base]:-}" = restore ]; then
                    probe="$(_pam_probe_common_target "$path")" || {
                        log_error "Could not probe $path before recreating a converged absence."
                        rc=1
                        continue
                    }
                    IFS=$'\t' read -r lp lt _ <<< "$probe"
                    if [ "$lp" != 0 ] || [ "$lt" != absent ]; then
                        log_error "PAM absent-target restore conflict: $path is no longer absent ($probe); forced recovery cannot bypass this drift check."
                        rc=1
                        continue
                    fi
                    absent_version="$(_pam_publish_expected_absent_version "$path")" || {
                        rc=1
                        continue
                    }
                    snap_version="$(printf '%s\t%s\t%s\t%s\t%s' "$type" "$mode" "$owner" "$link" "$sha")"
                    if ! _pam_atomic_create_absent_proven_bytes \
                        "$_PAM_COMMON_SNAPSHOT_DIR/files/$base" "$path" \
                        "$absent_version" "$snap_version" \
                        "${path}.cros-common-restore.XXXXXX"; then
                        log_error "Could not recreate absent PAM file $path from the transaction snapshot."
                        rc=1
                    fi
                    continue
                fi
                # A LIVE regular file is already authorised by the classifier's
                # version decision; the publisher below only re-reads it as a
                # drift gate, never as a new ownership decision.
                # Re-applying over an ADMIN's semantic edit would destroy data
                # that is not ours. A tool rewriting whitespace/mode is benign
                # (its normalised line sequence is unchanged) and IS repaired here.
                live_norm="$(_pam_common_normalized_hash "$path")"
                snap_norm="$(_pam_common_normalized_hash "$_PAM_COMMON_SNAPSHOT_DIR/files/$base")"
                if [ "$live_norm" != "$snap_norm" ]; then
                    if [ "$force" -eq 1 ]; then
                        log_warn "Forced recovery: discarding the external content change in $path; the common/sudo snapshot is the sole authority."
                    else
                        log_error "External content change detected in $path since the snapshot (added/removed/reordered MODULE line); refusing to overwrite it - manual recovery required."
                        rc=1
                        continue
                    fi
                fi
                # re-review #20 finding #5: restore uses the SAME one-shot
                # publisher as the sudo plan, fed by the txn snapshot bytes.
                # R23-04: the authorization is the version RECORDED AT
                # CLASSIFICATION, not a fresh probe made here. Re-probing live
                # would turn an administrator's post-classification edit into
                # its own authorization and let force silently overwrite it.
                # The publisher's final re-read still fails closed on drift;
                # force=1 never bypasses that gate.
                classified_version="${_PAM_TXN_VERSION[$base]:-}"
                if [ -n "$_PAM_TXN_DIR" ] && [ -n "$classified_version" ] \
                    && [ "$classified_version" != "-" ]; then
                    restore_version="$classified_version"
                else
                    # No per-operation classification exists (normal uninstall
                    # or a legacy txn): the historical live probe is the only
                    # available version, and the publisher still re-reads it.
                    restore_version="$(_pam_publish_version "$path")" || {
                        rc=1
                        continue
                    }
                fi
                if ! _pam_atomic_publish_proven_bytes \
                    "$_PAM_COMMON_SNAPSHOT_DIR/files/$base" "$path" "$restore_version" \
                    "${path}.cros-common-restore.XXXXXX" "$mode:$owner" "$base"; then
                    log_error "Could not atomically restore PAM file $path from the common-state snapshot."
                    rc=1
                fi
                ;;
            *)
                log_error "Unsupported PAM target type '$type' for $path in the common-state snapshot."
                rc=1
                ;;
        esac
    done <<< "$fields"
    if ! _pam_restore_savedir_metadata; then
        rc=1
    fi
    if [ "$rc" -ne 0 ]; then
        return 1
    fi
    # Independent post-restore read-back (the authoritative final verification
    # below repeats it after selection/seen checks).
    while IFS=$'\t' read -r base path present type mode owner link sha; do
        case "$base" in \#*) continue ;; esac
        probe="$(_pam_probe_common_target "$path")" || {
            rc=1
            continue
        }
        live="$(printf '%s' "$probe" | cut -f2-)"
        if [ "$live" != "$(printf '%s\t%s\t%s\t%s\t%s' "$type" "$mode" "$owner" "$link" "$sha")" ]; then
            log_error "Post-restore read-back of $path does not match its original snapshot ($live)."
            rc=1
        fi
    done <<< "$fields"
    # Fail early on an entry-set divergence (a tool-added file/symlink/dir in a
    # formerly empty savedir would otherwise only be caught by the final gate).
    _pam_verify_saved_entries_against_snapshot || entries_rc=$?
    case "$entries_rc" in
        0 | 2) ;;
        *)
            log_error "Post-restore savedir entry-set verification failed; keeping the snapshot for retry."
            rc=1
            ;;
    esac
    [ "$rc" -eq 0 ] || return 1
    log_info "PAM common/sudo state re-applied from $_PAM_COMMON_SNAPSHOT_DIR after all external tool calls."
    return 0
}

# Finding #4: compare the LIVE savedir entry set with .common/savedir.entries.
# rc 0 = identical, 1 = mismatch/unreadable (FAIL CLOSED), 2 = legacy .common
# with no entry-set manifest (WARN only, no byte guarantee).
# Entries are NUL-separated, LC_ALL=C sorted "name\t type" records produced by
# `sudo find -mindepth 1 -maxdepth 1 -printf '%f\t%y\0'`; the type byte covers
# regular files, symlinks, directories, FIFOs and devices alike.
_pam_verify_saved_entries_against_snapshot() {
    local fields entries_line="" cls count sha snap_buf live_buf sum snap_count
    fields="$(_pam_common_snapshot_fields)" || {
        log_error "Could not read $_PAM_COMMON_SNAPSHOT_DIR/state for savedir entry-set verification."
        return 1
    }
    # This function runs in the caller's shell (unlike _pam_common_snapshot_fields
    # above, which is captured in a subshell), so the legacy classification is
    # recorded HERE. A legacy sidecar (PAM-25/41/48) degrades the entry-set check
    # as well: its old .saved half may have been repaired/removed by hand.
    if [ -n "$(printf '%s\n' "$fields" | sed -n 's/^# cros-enablement: savedir-entries=//p')" ]; then
        _PAM_COMMON_ENTRIES_LEGACY=0
    else
        _PAM_COMMON_ENTRIES_LEGACY=1
    fi
    if [ "$_PAM_COMMON_ENTRIES_LEGACY" -eq 1 ] || [ "${_PAM_VERIFY_LEGACY:-0}" -eq 1 ]; then
        log_warn "Legacy PAM snapshot has no savedir entry-set manifest; entry-set verification is unavailable (best effort only)."
        return 2
    fi
    entries_line="$(printf '%s\n' "$fields" | sed -n 's/^# cros-enablement: savedir-entries=//p')"
    IFS=: read -r cls count sha <<< "$entries_line"
    case "$cls" in
        absent | empty | nonempty) ;;
        *)
            log_error "Invalid savedir entry-set class '$cls' in $_PAM_COMMON_SNAPSHOT_DIR/state."
            return 1
            ;;
    esac
    case "$count" in
        '' | *[!0-9]*)
            log_error "Invalid savedir entry-set count '$count' in $_PAM_COMMON_SNAPSHOT_DIR/state."
            return 1
            ;;
    esac
    if ! _pam_fs_probe f "$_PAM_COMMON_SNAPSHOT_DIR/savedir.entries"; then
        log_error "$_PAM_COMMON_SNAPSHOT_DIR/savedir.entries is missing; refusing to verify the savedir entry set."
        return 1
    fi
    snap_buf="$(_pam_tmp_file)" || return 1
    # shellcheck disable=SC2024 # caller-owned buffer, not a root-owned redirect
    if ! _pam_snapshot_read "$_PAM_COMMON_SNAPSHOT_DIR/savedir.entries" > "$snap_buf" 2> /dev/null; then
        log_error "Could not read $_PAM_COMMON_SNAPSHOT_DIR/savedir.entries back through the sudo snapshot reader."
        rm -f -- "$snap_buf"
        return 1
    fi
    sum="$(sha256sum -- "$snap_buf" | awk '{print $1}')"
    if [ "$sha" != "-" ] && [ "$sum" != "$sha" ]; then
        log_error "$_PAM_COMMON_SNAPSHOT_DIR/savedir.entries is corrupt (checksum mismatch)."
        rm -f -- "$snap_buf"
        return 1
    fi
    snap_count="$(_pam_count_nul_records "$snap_buf")"
    case "$cls:$snap_count" in
        absent:0 | empty:0 | nonempty:[1-9]*) ;;
        *)
            log_error "Savedir entry-set manifest disagrees with $_PAM_COMMON_SNAPSHOT_DIR/state ($cls/$count vs $snap_count records)."
            rm -f -- "$snap_buf"
            return 1
            ;;
    esac
    if [ "$snap_count" -ne "$count" ]; then
        log_error "Savedir entry-set manifest disagrees with $_PAM_COMMON_SNAPSHOT_DIR/state ($cls/$count vs $snap_count records)."
        rm -f -- "$snap_buf"
        return 1
    fi
    live_buf="$(_pam_enumerate_saved_entries "$_PAM_SAVED_DIR" 1)" || {
        log_error "Could not enumerate the live $_PAM_SAVED_DIR entry set; failing closed."
        rm -f -- "$snap_buf"
        return 1
    }
    if ! cmp -s -- "$snap_buf" "$live_buf"; then
        log_error "Final savedir entry-set mismatch: live entries differ from $_PAM_COMMON_SNAPSHOT_DIR/savedir.entries (new/removed file, directory, symlink or special entry)."
        rm -f -- "$snap_buf" "$live_buf"
        return 1
    fi
    rm -f -- "$snap_buf" "$live_buf"
    return 0
}

# Final authority for common-*/sudo and the savedir directory itself.
# rc 0 = strict verification passed, 1 = mismatch/failure, 2 = no .common
# (legacy degradation; callers must WARN and must NOT claim byte guarantees).
_pam_verify_common_targets_against_snapshot() {
    local fields base path present type mode owner link sha probe live mode_live owner_live
    local link_live sha_live type_live present_live rc=0 entries_rc=0
    local saved_path saved_present saved_mode saved_owner line
    if ! _pam_fs_probe e "$_PAM_COMMON_SNAPSHOT_DIR"; then
        log_warn "No PAM common-state snapshot ($_PAM_COMMON_SNAPSHOT_DIR); final common-*/sudo byte/metadata verification is unavailable (legacy best effort)."
        return 2
    fi
    fields="$(_pam_common_snapshot_fields)" || {
        log_error "Could not read $_PAM_COMMON_SNAPSHOT_DIR/state for final verification."
        return 1
    }
    while IFS=$'\t' read -r base path present type mode owner link sha; do
        case "$base" in \#*) continue ;; esac
        probe="$(_pam_probe_common_target "$path")" || {
            rc=1
            continue
        }
        IFS=$'\t' read -r present_live type_live mode_live owner_live link_live sha_live <<< "$probe"
        if [ "$type_live" != "$type" ] || [ "$present_live" != "$present" ]; then
            log_error "Final PAM state mismatch for $base ($path): expected $present/$type, got $present_live/$type_live."
            rc=1
            continue
        fi
        if [ "$type" = "absent" ]; then
            continue
        fi
        if [ "$mode_live" != "$mode" ] || [ "$owner_live" != "$owner" ] \
            || [ "$link_live" != "$link" ] || [ "$sha_live" != "$sha" ]; then
            log_error "Final PAM state mismatch for $base ($path): expected mode=$mode owner=$owner link=$link sha=$sha, got mode=$mode_live owner=$owner_live link=$link_live sha=$sha_live."
            rc=1
        fi
    done <<< "$fields"
    saved_path=""
    while IFS=$'\t' read -r line; do
        case "$line" in
            \#\ cros-enablement:\ savedir-path=*) saved_path="${line#*=}" ;;
            \#\ cros-enablement:\ savedir-present=*) saved_present="${line#*=}" ;;
            \#\ cros-enablement:\ savedir-mode=*) saved_mode="${line#*=}" ;;
            \#\ cros-enablement:\ savedir-owner=*) saved_owner="${line#*=}" ;;
        esac
    done <<< "$fields"
    if [ "$saved_path" != "$_PAM_SAVED_DIR" ]; then
        log_error "Final savedir path mismatch: snapshot '$saved_path', live '$_PAM_SAVED_DIR'."
        rc=1
    fi
    if [ "$saved_present" = "1" ]; then
        if ! _pam_fs_probe d "$_PAM_SAVED_DIR" || _pam_fs_probe l "$_PAM_SAVED_DIR"; then
            log_error "Final savedir state mismatch: originally a directory, now absent or a symlink."
            rc=1
        else
            [ "$(sudo stat -c '%a' -- "$_PAM_SAVED_DIR")" = "$saved_mode" ] \
                || {
                    log_error "Final savedir mode mismatch (expected $saved_mode)."
                    rc=1
                }
            [ "$(sudo stat -c '%u:%g' -- "$_PAM_SAVED_DIR")" = "$saved_owner" ] \
                || {
                    log_error "Final savedir owner mismatch (expected $saved_owner)."
                    rc=1
                }
        fi
    elif [ "$saved_present" = "0" ]; then
        if _pam_fs_probe e "$_PAM_SAVED_DIR" || _pam_fs_probe l "$_PAM_SAVED_DIR"; then
            log_error "Final savedir state mismatch: originally absent but still present."
            rc=1
        fi
    fi
    # Entry set (including non-regular entries) is part of the final authority.
    # rc 2 only means LEGACY .common: warn in the helper, keep rc 0 here.
    _pam_verify_saved_entries_against_snapshot || entries_rc=$?
    case "$entries_rc" in
        0 | 2) ;;
        *) rc=1 ;;
    esac
    [ "$rc" -eq 0 ] || return 1
    log_info "Verified final common-*/sudo state (bytes, mode, owner, type, link target, absence), savedir metadata and entry set against $_PAM_COMMON_SNAPSHOT_DIR."
    return 0
}

# --- per-invocation operation transaction (re-review #20 finding #4) --------
# The first-wins halves above stay IMMUTABLE for uninstall. This transaction is
# a separate, private directory created under MANIFEST_DIR with sudo mktemp -d.
# Its `state` file deliberately uses the SAME strict format as .common/state,
# so the already-proven snapshot readers/verifiers can be pointed at it by the
# rollback handler without duplicating their byte/metadata/entry-set checks.
# Extra evidence (dev:ino, planned bytes, observed bytes, raw debconf selection,
# post-convergence state) lives in sibling files, never in `state`, so adding a
# field cannot weaken the strict .common parser.
_pam_txn_release() {
    if [ -n "$_PAM_TXN_DIR" ]; then
        sudo rm -rf -- "$_PAM_TXN_DIR" 2> /dev/null \
            || log_error "Could not remove the PAM operation transaction directory $_PAM_TXN_DIR."
        _PAM_TXN_DIR=""
    fi
    _PAM_TXN_CLASS=()
    _PAM_TXN_VERSION=()
    return 0
}

_pam_txn_sha() {
    sudo sha256sum -- "$1" 2> /dev/null | awk '{print $1}'
}

# dev:ino evidence for a txn target. Python os.stat is used instead of
# `stat -c %d:%i` on purpose: the strip drift-guard test seam hooks that exact
# stat invocation, and a transaction snapshot must never itself create a drift.
_pam_txn_devino() {
    sudo python3 -c 'import os,sys; st=os.stat(sys.argv[1]); print("%d:%d" % (st.st_dev, st.st_ino))' "$1"
}

# --- one-shot atomic publication of proven PAM bytes (re-review #20 #5) ------
# The version record binds EVERY property a publish may not silently change:
# exact bytes (sha256), dev:ino, mode, uid:gid and link target. A symlink (or
# any non-regular file) is refused: an atomic replace must never follow a link
# swapped in after the plan was proved.
#
# STUB_PAM_PUBLISH_LOG is a test-only OBSERVATION seam that counts publication
# operations. Historical mocks counted two in-place `sed -i` calls; the safety
# property is "one proven publication", not the historical tool invocation.
# CROS_ENABLEMENT_PAM_PUBLISH_HOOK is a test-only, deterministic drift probe
# that runs BEFORE the first re-read. R23-04 adds a DISTINCT seam,
# CROS_ENABLEMENT_PAM_COMMIT_HOOK, which runs AFTER staging/chmod/chown but
# BEFORE the SECOND (final) re-read; it is the only seam that exercises the
# stage-ready-to-commit window. CROS_ENABLEMENT_PAM_POST_PUBLISH_HOOK runs
# after the publisher's own read-back so a caller-side readback failure can be
# injected. Production never sets any of them.
#
# HONEST LIMIT: `mv -T` is atomic for readers (no half-written file) but it is
# NOT a compare-and-swap. A non-cooperating editor can still write between the
# final re-read and the rename. What this function implements is a final
# re-read plus fail-closed refusal, NOT linearizable CAS against an arbitrary
# concurrent writer.
_pam_publish_version() { # $1=file -> TAB record: dev:ino mode owner link sha
    local path="$1" probe="" present="" type="" mode="" owner="" link="" sha="" devino=""
    probe="$(_pam_probe_common_target "$path")" || return 1
    IFS=$'\t' read -r present type mode owner link sha <<< "$probe"
    case "$type" in
        file) ;;
        *)
            log_error "Refusing to publish $path: expected a regular file, got '$type' (symlink/special files fail closed)."
            return 1
            ;;
    esac
    devino="$(_pam_txn_devino "$path")" || return 1
    printf '%s\t%s\t%s\t%s\t%s\n' "$devino" "$mode" "$owner" "$link" "$sha"
}

_pam_atomic_publish_proven_bytes() { # $1=proven $2=live $3=version [$4=mktemp template] [$5=mode:owner] [$6=txn base]
    local src="$1" file="$2" want="$3" template="${4:-}" target_meta="${5:-}" base="${6:-}"
    local live="" probe="" sha="" dir="" stage=""
    local mode="" owner="" missing="" label="" rc=0 acl_tools=1 label_tools=1
    local post_mode="" post_owner="" post_link="" post_sha=""
    if [ -z "$src" ] || [ -z "$file" ] || [ -z "$want" ] || ! _pam_fs_probe f "$src"; then
        log_error "PAM atomic publish: missing proven bytes or version record for $file."
        return 1
    fi
    if [ -n "${STUB_PAM_PUBLISH_LOG:-}" ] \
        && ! printf '%s\t%s\n' "$file" "$src" >> "$STUB_PAM_PUBLISH_LOG"; then
        log_warn "PAM atomic publish: could not record the publication observation for $file."
    fi
    if [ -n "${CROS_ENABLEMENT_PAM_PUBLISH_HOOK:-}" ] \
        && [ -f "$CROS_ENABLEMENT_PAM_PUBLISH_HOOK" ] \
        && ! sudo bash "$CROS_ENABLEMENT_PAM_PUBLISH_HOOK" "$file"; then
        log_error "PAM atomic publish: the pre-commit drift probe failed for $file."
        return 1
    fi
    # Re-read AND re-stat immediately before commit. Drift => ZERO writes; a
    # concurrent editor's bytes are never overwritten by a stale proven plan.
    live="$(_pam_publish_version "$file")" || {
        log_error "Could not re-stat $file before the atomic publish; refusing to write."
        return 1
    }
    if [ "$live" != "$want" ]; then
        log_error "$file changed since its plan was proven (bytes/dev:ino/mode/owner/link target); refusing to publish, no write attempted."
        return 1
    fi
    # The proven bytes may live in a root-only txn/snapshot buffer (PAM-19/49).
    sha="$(sudo sha256sum -- "$src" | awk '{print $1}')" || {
        log_error "Could not checksum the proven PAM bytes for $file."
        return 1
    }
    IFS=$'\t' read -r _ mode owner _ _ <<< "$want"
    # Restore overrides the LIVE metadata with the transaction snapshot's
    # mode/owner; the version record itself still describes the live pre-state
    # used for the drift gate (a tool may have rewritten mode 0600 -> 0644).
    if [ -n "$target_meta" ]; then
        IFS=: read -r mode owner <<< "$target_meta"
    fi
    dir="${file%/*}"
    [ "$dir" = "$file" ] && dir="."
    [ -n "$template" ] || template="${dir%/}/.cros-pam-publish.XXXXXX"
    # Same directory => rename is atomic on the same filesystem. This staging
    # file is the ONLY mutation point: a reader sees old or fully proven bytes,
    # never the unproven strip-only intermediate. Restore passes its historical
    # `${path}.cros-common-restore.XXXXXX` template so existing fault-injection
    # seams keep targeting the same operation.
    stage="$(sudo mktemp "$template")" || {
        log_error "Could not create a same-directory publication stage for $file."
        return 1
    }
    if ! sudo cp -- "$src" "$stage" || ! sudo cmp -s -- "$src" "$stage"; then
        log_error "Could not write the proven bytes to the publication stage for $file; no commit attempted."
        rc=1
    fi
    # ACL / MAC label are best effort: a minimal host (or CI container) without
    # the tools keeps the mode/owner-preserving publication and only warns.
    # They are applied BEFORE chmod/chown because setfacl also rewrites the
    # permission bits from the source; the snapshot's mode/owner stay final.
    if [ "$rc" -eq 0 ]; then
        command -v getfacl > /dev/null 2>&1 && command -v setfacl > /dev/null 2>&1 || acl_tools=0
        command -v getfattr > /dev/null 2>&1 && command -v setfattr > /dev/null 2>&1 || label_tools=0
        if [ "$acl_tools" -eq 0 ] || [ "$label_tools" -eq 0 ]; then
            [ "$acl_tools" -eq 0 ] && missing="ACL"
            if [ "$label_tools" -eq 0 ]; then
                [ -z "$missing" ] && missing="SELinux label" || missing="$missing, SELinux label"
            fi
            log_warn "PAM atomic publish: optional metadata tools unavailable ($missing) for $file; mode/owner are preserved, continuing."
        else
            if ! sudo getfacl -p -- "$file" 2> /dev/null \
                | sudo setfacl --set-file=- -- "$stage" 2> /dev/null; then
                log_warn "PAM atomic publish: could not copy the ACL of $file; continuing (best effort)."
            fi
            label="$(sudo getfattr -n security.selinux --only-values -- "$file" 2> /dev/null)" || label=""
            if [ -n "$label" ] && ! sudo setfattr -n security.selinux -v "$label" -- "$stage" 2> /dev/null; then
                log_warn "PAM atomic publish: could not copy the SELinux label of $file; continuing (best effort)."
            fi
        fi
    fi
    if [ "$rc" -eq 0 ] && ! sudo chmod "$mode" -- "$stage"; then
        log_error "Could not set mode $mode on the publication stage for $file."
        rc=1
    fi
    if [ "$rc" -eq 0 ] && ! sudo chown "$owner" -- "$stage"; then
        log_error "Could not set owner $owner on the publication stage for $file."
        rc=1
    fi
    # R23-04: the SECOND re-read. Staging, ACL/label copy, chmod and chown all
    # took time since the first gate; an administrator may have replaced the
    # live target in that window. The distinct test seam sits BEFORE this
    # re-read so the fault-injection is falsifiable. Drift => ZERO live writes:
    # no mv, our stage is removed by the common cleanup below.
    if [ "$rc" -eq 0 ] && [ -n "${CROS_ENABLEMENT_PAM_COMMIT_HOOK:-}" ] \
        && [ -f "$CROS_ENABLEMENT_PAM_COMMIT_HOOK" ] \
        && ! sudo bash "$CROS_ENABLEMENT_PAM_COMMIT_HOOK" "$file" "$stage"; then
        log_error "PAM atomic publish: the stage-ready-to-commit drift probe failed for $file."
        rc=1
    fi
    if [ "$rc" -eq 0 ]; then
        live="$(_pam_publish_version "$file")" || {
            log_error "Could not re-stat $file immediately before the atomic publish commit; refusing to write."
            rc=1
        }
        if [ "$rc" -eq 0 ] && [ "$live" != "$want" ]; then
            log_error "$file changed between staging and the final re-read (bytes/dev:ino/mode/owner/link target); refusing to publish, no commit attempted (final re-read + fail closed, not a CAS)."
            rc=1
        fi
    fi
    if [ "$rc" -eq 0 ] && ! sudo mv -T -f -- "$stage" "$file"; then
        log_error "Could not commit the atomic PAM publication to $file."
        rc=1
    fi
    if [ "$rc" -eq 0 ]; then
        stage=""
        if ! sudo cmp -s -- "$src" "$file"; then
            log_error "PAM atomic publish: read-back of $file differs from the proven bytes ($sha)."
            rc=1
        else
            probe="$(_pam_publish_version "$file")" || rc=1
            if [ "$rc" -eq 0 ]; then
                IFS=$'\t' read -r _ post_mode post_owner post_link post_sha <<< "$probe"
                if [ "$post_mode" != "$mode" ] || [ "$post_owner" != "$owner" ] \
                    || [ "$post_link" != "-" ] || [ "$post_sha" != "$sha" ]; then
                    log_error "PAM atomic publish: post-commit metadata/read-back of $file disagrees with the proven version."
                    rc=1
                fi
            fi
        fi
    fi
    # R23-04: ONLY a publish that passed its own byte/metadata read-back records
    # ownership evidence: the ACTUAL post-mv live dev:ino plus the staged bytes
    # sha (already proved equal to $sha above). A verification failure AFTER
    # this point must never copy arbitrary live bytes into the txn.
    if [ "$rc" -eq 0 ] && [ -n "$base" ]; then
        _pam_txn_note_published "$base" "$probe" \
            || log_warn "Could not record the published version of $file in the operation transaction."
    fi
    # Test-only interleaving: an administrator edit AFTER our read-back but
    # BEFORE the caller's own verification. Production never arms this seam.
    if [ "$rc" -eq 0 ] && [ -n "${CROS_ENABLEMENT_PAM_POST_PUBLISH_HOOK:-}" ] \
        && [ -f "$CROS_ENABLEMENT_PAM_POST_PUBLISH_HOOK" ] \
        && ! sudo bash "$CROS_ENABLEMENT_PAM_POST_PUBLISH_HOOK" "$file"; then
        log_error "PAM atomic publish: the post-publish drift probe failed for $file."
        rc=1
    fi
    if [ -n "$stage" ]; then
        sudo rm -f -- "$stage" 2> /dev/null || log_warn "Could not clean the PAM publication stage $stage."
    fi
    return "$rc"
}

# R23-03: a transaction-owned removal can leave a target ABSENT even though the
# snapshot says it was originally a regular file. The normal publisher refuses
# absent targets, so restore needs a SEPARATE, strictly narrower protocol.
# The version record below occupies the same five fields as
# _pam_publish_version, but claims NO bytes, inode or metadata: "absent" in the
# dev:ino slot and '-' everywhere else. It is the authorization captured from
# the CLASSIFIED live absence, never a licence to overwrite a later writer.
_pam_publish_expected_absent_version() { # $1=path -> absent - - - -
    local path="$1" probe="" present="" type="" mode="" owner="" link="" sha=""
    probe="$(_pam_probe_common_target "$path")" || return 1
    IFS=$'\t' read -r present type mode owner link sha <<< "$probe"
    if [ "$present" != "0" ] || [ "$type" != "absent" ]; then
        log_error "Refusing to authorise an absent-target create for $path: live state is $probe."
        return 1
    fi
    printf 'absent\t-\t-\t-\t-\n'
}

# Compare-and-CREATE for a proven snapshot whose live target is expected absent.
# $1=proven bytes (txn snapshot), $2=live target,
# $3=version from _pam_publish_expected_absent_version (the CLASSIFIED absence),
# $4=snapshot version (type<TAB>mode<TAB>owner<TAB>link<TAB>sha),
# $5=optional same-directory mktemp template. Metadata comes ONLY from $4: a
# competing editor's mode/owner is never inherited or used as authorization.
#
# Protocol: prove absence -> stage bytes/metadata in the SAME directory -> test
# hooks (only when explicitly armed by a test) -> FINAL absence re-read after
# staging -> atomic `sudo ln -T --` WITHOUT -f (with -T, link(2) sees the final
# component and fails EEXIST even when the target became a symlink to a
# directory) -> full read-back of bytes/mode/owner/type/link against the
# snapshot. The stage is unlinked unconditionally after that, and every failing
# path removes only our stage, never a competitor's file. force=1 is
# deliberately NOT an argument: no drift check may be bypassed.
#
# Scope limit: the live target is absent by definition, so there is no file to
# copy an ACL or MAC label from, and the transaction state row records only
# type/mode/owner/link/sha. Unlike the normal publisher, this path therefore
# restores bytes and mode/owner/type/link but NOT ACL or SELinux labels. We do
# not guess labels from a sibling file or the txn directory: applying a wrong
# label would be worse than leaving the documented gap.
_pam_atomic_create_absent_proven_bytes() {
    local src="$1" file="$2" want="$3" snap="$4" template="${5:-}"
    local dir="" stage="" sha="" live="" probe=""
    local snap_type="" snap_mode="" snap_owner="" snap_link="" snap_sha=""
    local post_mode="" post_owner="" post_link="" post_sha="" rc=0
    if [ -z "$src" ] || [ -z "$file" ] || [ -z "$want" ] || [ -z "$snap" ] \
        || ! _pam_fs_probe f "$src"; then
        log_error "PAM absent-target create: missing proven bytes or version record for $file."
        return 1
    fi
    IFS=$'\t' read -r snap_type snap_mode snap_owner snap_link snap_sha <<< "$snap"
    if [ "$snap_type" != file ] || [ "$snap_link" != "-" ]; then
        log_error "PAM absent-target create: the snapshot version of $file is not a regular file."
        return 1
    fi
    live="$(_pam_publish_expected_absent_version "$file")" || return 1
    if [ "$live" != "$want" ]; then
        log_error "PAM absent-target create conflict: $file changed before staging; refusing to write."
        return 1
    fi
    sha="$(sudo sha256sum -- "$src" | awk '{print $1}')" || {
        log_error "PAM absent-target create: could not checksum the snapshot bytes for $file."
        return 1
    }
    if [ "$sha" != "$snap_sha" ]; then
        log_error "PAM absent-target create: snapshot bytes of $file disagree with the recorded sha256."
        return 1
    fi
    dir="${file%/*}"
    [ "$dir" = "$file" ] && dir="."
    [ -n "$template" ] || template="${dir%/}/.cros-pam-absent-create.XXXXXX"
    stage="$(sudo mktemp "$template")" || {
        log_error "PAM absent-target create: could not stage a same-directory temp file for $file."
        return 1
    }
    if ! sudo cp -- "$src" "$stage" || ! sudo cmp -s -- "$src" "$stage" \
        || ! sudo chmod "$snap_mode" -- "$stage" \
        || ! sudo chown "$snap_owner" -- "$stage"; then
        log_error "PAM absent-target create: could not stage the proven bytes/metadata for $file; no create attempted."
        rc=1
    fi
    # Test-only deterministic interleavings; production never sets these.
    if [ "$rc" -eq 0 ] && [ -n "${CROS_ENABLEMENT_PAM_ABSENT_STAGE_HOOK:-}" ] \
        && [ -f "$CROS_ENABLEMENT_PAM_ABSENT_STAGE_HOOK" ] \
        && ! sudo bash "$CROS_ENABLEMENT_PAM_ABSENT_STAGE_HOOK" "$file" "$stage"; then
        log_error "PAM absent-target create: the post-stage drift probe failed for $file."
        rc=1
    fi
    # FINAL absence re-read AFTER staging and BEFORE the commit. This is the
    # gate that a "just ln -f" mutation removes: it turns a race into an
    # explicit conflict instead of relying only on EEXIST at commit time.
    if [ "$rc" -eq 0 ]; then
        live="$(_pam_publish_expected_absent_version "$file")" || {
            log_error "PAM absent-target create conflict: $file reappeared before commit; refusing to overwrite it (no create attempted)."
            rc=1
        }
        if [ "$rc" -eq 0 ] && [ "$live" != "$want" ]; then
            log_error "PAM absent-target create conflict: $file reappeared before commit; refusing to overwrite it (no create attempted)."
            rc=1
        fi
    fi
    if [ "$rc" -eq 0 ] && [ -n "${CROS_ENABLEMENT_PAM_ABSENT_COMMIT_HOOK:-}" ] \
        && [ -f "$CROS_ENABLEMENT_PAM_ABSENT_COMMIT_HOOK" ] \
        && ! sudo bash "$CROS_ENABLEMENT_PAM_ABSENT_COMMIT_HOOK" "$file" "$stage"; then
        log_error "PAM absent-target create: the pre-create drift probe failed for $file."
        rc=1
    fi
    # No -f and WITH -T: link(2) atomically fails with EEXIST if a competitor
    # won the race after the final re-read, including a symlink to a directory
    # (without -T, ln follows it and deposits the stage INSIDE that directory).
    # A hard link to the same-directory stage publishes fully staged
    # bytes/metadata in one operation; ln does not consume its source, so the
    # explicit unlink below removes the extra link, leaving the target intact.
    if [ "$rc" -eq 0 ] && ! sudo ln -T -- "$stage" "$file" 2> /dev/null; then
        log_error "PAM absent-target create conflict: $file was recreated before the atomic create (link(2) EEXIST); preserving the competitor's bytes."
        rc=1
    fi
    if [ "$rc" -eq 0 ]; then
        if ! sudo cmp -s -- "$src" "$file"; then
            log_error "PAM absent-target create: read-back bytes of $file differ from the proven snapshot."
            rc=1
        else
            probe="$(_pam_publish_version "$file")" || rc=1
            if [ "$rc" -eq 0 ]; then
                IFS=$'\t' read -r _ post_mode post_owner post_link post_sha <<< "$probe"
                if [ "$post_mode" != "$snap_mode" ] || [ "$post_owner" != "$snap_owner" ] \
                    || [ "$post_link" != "-" ] || [ "$post_sha" != "$snap_sha" ]; then
                    log_error "PAM absent-target create: post-create metadata/read-back of $file disagrees with the snapshot."
                    rc=1
                fi
            fi
        fi
    fi
    # Remove OUR stage on every exit: after a successful create it is a second
    # hard link to the restored inode (ln does not consume its source), and on
    # failure it must not survive either. $stage is deliberately NOT cleared on
    # success so this one cleanup path covers both; a competitor's file is
    # never touched here.
    if [ -n "$stage" ]; then
        sudo rm -f -- "$stage" 2> /dev/null || log_warn "Could not clean the PAM absent-create stage $stage."
    fi
    return "$rc"
}

# V2 records are compared by IDENTITY, not by physical line number: planning
# removes lines, so a re-parse of the planned bytes is renumbered while the
# model's post records keep the pre-op numbering. Dropping only field 4 keeps
# type/control/path/filetag/hexargs/fp/canon/argsfp under strict comparison.
_pam_txn_records_identity() {
    awk -F '\t' '$1 == "V2" {
        printf "%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\n", $1, $2, $3, $4, $6, $7, $8, $9, $10
    }' "$1"
}

# $1=caller-owned source, $2=path inside the txn dir, $3=mode (default 600).
# R23-05: the txn may hold bytes that were root-only (0700/0600) in the live
# PAM dir or savedir. Keep EVERY record 0600 and root-owned; a non-root caller
# reads back only through _pam_txn_read (sudo), never by opening the txn.
_pam_txn_install() {
    sudo install -m "${3:-600}" -- "$1" "$_PAM_TXN_DIR/$2"
}

# R23-04: the ONLY reader for transaction records. A non-root installer must
# not open root-owned txn files directly: Stage 5 tightens the txn directory to
# 0700 and its records to 0600. Every caller MUST check the return code; an
# unreadable existing record is a conflict, never an empty "no match".
_pam_txn_read() { # $1=txn-relative OR absolute path INSIDE the txn -> stdout
    [ -n "$_PAM_TXN_DIR" ] || return 1
    case "$1" in
        "$_PAM_TXN_DIR"/*) sudo cat -- "$1" ;;
        /*) return 1 ;; # never read arbitrary host paths through this helper
        *) sudo cat -- "$_PAM_TXN_DIR/$1" ;;
    esac
}

# Snapshot readers are called with BOTH the private txn dir and the published
# first-wins halves. Anything inside the active txn MUST go through _pam_txn_read
# so a non-root caller never opens a root:0700 dir directly; published halves
# keep their own privileged reader.
_pam_snapshot_read() { # $1=absolute snapshot record path -> stdout
    [ -n "$1" ] || return 1
    if [ -n "$_PAM_TXN_DIR" ]; then
        case "$1" in
            "$_PAM_TXN_DIR"/*)
                _pam_txn_read "$1"
                return $?
                ;;
        esac
    fi
    sudo cat -- "$1"
}

# Command-substitution form with a REAL return code (a bare `sudo cat | sed`
# would hide read failures behind the pipe's last command).
_pam_txn_read_content() { # $1=record -> content; rc 1 on read failure
    local tmp="" rc=0
    tmp="$(_pam_tmp_file)" || return 1
    if ! _pam_txn_read "$1" > "$tmp" 2> /dev/null; then
        rc=1
    else
        cat -- "$tmp" || rc=1
    fi
    rm -f -- "$tmp"
    return "$rc"
}

# Re-review #20 finding #1: Fedora/Arch/SUSE never use debconf's
# libpam-runtime key (and usually lack the tools). The transaction records
# `none` there instead of making a raw selection read a hard gate; Debian
# keeps the complete raw-value+seen snapshot. A txn with no marker (created
# before this fix) is treated as Debian, i.e. fail closed.
_pam_txn_debconf_mode() {
    local mode="-"
    [ -n "$_PAM_TXN_DIR" ] || return 1
    if _pam_fs_probe f "$_PAM_TXN_DIR/debconf.mode"; then
        mode="$(_pam_txn_read debconf.mode 2> /dev/null)" || return 1
    fi
    case "$mode" in
        full | none)
            printf '%s\n' "$mode"
            return 0
            ;;
        *) return 1 ;;
    esac
}

# R73-07: per-invocation distro-tool domain of the transaction. Fedora records
# `distro.mode=fedora` plus `distro.state` (the pre-invocation authselect
# profile+features, baseline file format); SUSE records `distro.mode=suse`
# plus `distro.state` (pre-invocation pam-config feature+options, v2 format).
# Debian/Arch/unknown record only their mode marker (Debian's managed state
# is already debconf+savedir); a missing tool records `absent-tool`. A txn
# with NO distro.mode predates this domain (legacy): callers treat it as
# "no distro state" (skip), never as a failure.
_pam_txn_distro_mode() { # -> stdout mode; rc 2 = absent (legacy), rc 1 = invalid
    local tmp="" crc=0 mode=""
    tmp="$(_pam_tmp_file)" || return 1
    _pam_txn_copy_record distro.mode "$tmp" || crc=$?
    if [ "$crc" -eq 2 ]; then
        rm -f -- "$tmp"
        return 2
    fi
    if [ "$crc" -ne 0 ]; then
        rm -f -- "$tmp"
        return 1
    fi
    mode="$(cat -- "$tmp")"
    rm -f -- "$tmp"
    case "$mode" in
        fedora | suse | debian | none | absent-tool)
            printf '%s\n' "$mode"
            return 0
            ;;
        *) return 1 ;;
    esac
}

# Canonical distro state from a txn record ($1=distro.state|distro.observed,
# $2=mode) -> stdout: fedora "profile<TAB>features", suse
# "feature<TAB>opts". rc 2 = record absent, rc 1 = unreadable/malformed.
_pam_txn_distro_state_canonical() {
    local rec="${1:-}" mode="${2:-}" tmp="" crc=0 profile="" features="" state=""
    tmp="$(_pam_tmp_file)" || return 1
    _pam_txn_copy_record "$rec" "$tmp" || crc=$?
    if [ "$crc" -eq 2 ]; then
        rm -f -- "$tmp"
        return 2
    fi
    if [ "$crc" -ne 0 ]; then
        rm -f -- "$tmp"
        return 1
    fi
    case "$mode" in
        fedora)
            profile="$(_pam_fedora_baseline_profile "$tmp")" || {
                rm -f -- "$tmp"
                return 1
            }
            features="$(_pam_fedora_baseline_features "$tmp")" || {
                rm -f -- "$tmp"
                return 1
            }
            rm -f -- "$tmp"
            printf '%s\t%s\n' "$profile" "$features"
            ;;
        suse)
            state="$(_pam_suse_baseline_state "$tmp")" || {
                rm -f -- "$tmp"
                return 1
            }
            rm -f -- "$tmp"
            printf '%s\t%s\n' \
                "$(_pam_suse_state_feature "$state")" \
                "$(_pam_suse_state_options "$state")"
            ;;
        *)
            rm -f -- "$tmp"
            return 1
            ;;
    esac
}

# Live canonical distro state for a txn mode ($1=fedora|suse); rc 1 unreadable.
_pam_distro_live_canonical() {
    local state=""
    case "${1:-}" in
        fedora) _pam_read_authselect_current ;;
        suse)
            state="$(_pam_read_suse_fprintd_state)" || return 1
            printf '%s\t%s\n' \
                "$(_pam_suse_state_feature "$state")" \
                "$(_pam_suse_state_options "$state")"
            ;;
        *) return 1 ;;
    esac
}

# Canonical-state equality: Fedora feature lists compare as SETS (the tool
# may reorder; ordering carries no meaning), SUSE compares exactly
# (feature + option order both matter).
_pam_distro_states_equal() { # $1=mode $2=a $3=b
    case "${1:-}" in
        fedora)
            [ "${2%%$'\t'*}" = "${3%%$'\t'*}" ] \
                && _pam_feature_sets_equal "${2#*$'\t'}" "${3#*$'\t'}"
            ;;
        suse) [ "${2:-}" = "${3:-}" ] ;;
        *) return 1 ;;
    esac
}

# The state THIS invocation's configure mutation is expected to produce
# from pre ($1=mode, $2=pre canonical): fedora = pre minus with-fingerprint,
# suse = disabled.
_pam_distro_expected_target() {
    local mode="${1:-}" pre="${2:-}" profile="" features="" tok="" out=""
    local -a _toks=()
    case "$mode" in
        fedora)
            profile="${pre%%$'\t'*}"
            features="${pre#*$'\t'}"
            read -r -a _toks <<< "$features"
            for tok in "${_toks[@]}"; do
                [ "$tok" = "with-fingerprint" ] && continue
                if [ -n "$out" ]; then out="$out $tok"; else out="$tok"; fi
            done
            printf '%s\t%s\n' "$profile" "$out"
            ;;
        suse) printf '%s\t\n' "disabled" ;;
        *) return 1 ;;
    esac
}

# After a successful distro mutation, sample the live state ourselves, prove
# it equals the expected target, and record it as `distro.observed` (the
# ownership witness classification may later authorize a restore from, the
# same trust model as the Debian converged.version sample). Modes without
# distro state are a no-op. rc 1 on any mismatch/unreadable record.
_pam_txn_observe_distro_after_mutation() {
    local mode="" crc=0 live="" pre="" expected="" tmp=""
    mode="$(_pam_txn_distro_mode)" || crc=$?
    case "$crc" in
        0) ;;
        2) return 0 ;; # legacy txn: no distro domain to observe
        *) return 1 ;;
    esac
    case "$mode" in
        fedora | suse) ;;
        *) return 0 ;;
    esac
    pre="$(_pam_txn_distro_state_canonical distro.state "$mode")" || return 1
    live="$(_pam_distro_live_canonical "$mode")" || return 1
    expected="$(_pam_distro_expected_target "$mode" "$pre")" || return 1
    if ! _pam_distro_states_equal "$mode" "$live" "$expected"; then
        log_error "Post-mutation distro state ($mode) does not match the expected target (live=${live}, expected=${expected})."
        return 1
    fi
    tmp="$(_pam_tmp_file)" || return 1
    case "$mode" in
        fedora)
            printf '%s\nprofile=%s\nfeatures=%s' "$_PAM_FEDORA_BASELINE_MAGIC" \
                "${live%%$'\t'*}" "${live#*$'\t'}" > "$tmp" || {
                rm -f -- "$tmp"
                return 1
            }
            ;;
        suse)
            printf '%s\nfprintd=%s\noptions=%s' "$_PAM_SUSE_BASELINE_MAGIC" \
                "$(_pam_suse_state_feature "$live")" \
                "$(_pam_suse_state_options "$live")" > "$tmp" || {
                rm -f -- "$tmp"
                return 1
            }
            ;;
    esac
    if ! _pam_txn_install "$tmp" "distro.observed" 600; then
        rm -f -- "$tmp"
        return 1
    fi
    rm -f -- "$tmp"
    return 0
}

# Replay the txn's pre-invocation distro state. Used ONLY by the operation
# rollback handler: no _pam_rollback_complete gate (manifest records may
# legitimately survive a failed install) and no baseline consumption.
_pam_txn_restore_distro_pre() {
    local mode="" crc=0 pre="" rc=0
    mode="$(_pam_txn_distro_mode)" || crc=$?
    case "$crc" in
        2) return 0 ;;
        0) ;;
        *) return 1 ;;
    esac
    case "$mode" in
        fedora)
            pre="$(_pam_txn_distro_state_canonical distro.state fedora)" || return 1
            _pam_replay_fedora_state "${pre%%$'\t'*}" "${pre#*$'\t'}" \
                "keeping the transaction for manual recovery" || rc=$?
            ;;
        suse)
            pre="$(_pam_txn_distro_state_canonical distro.state suse)" || return 1
            _pam_replay_suse_state \
                "$(_pam_suse_state_feature "$pre")" \
                "$(_pam_suse_state_options "$pre")" || rc=$?
            ;;
        *) return 0 ;;
    esac
    if [ "$rc" -ne 0 ]; then
        log_error "PAM operation rollback: distro replay to the pre-invocation $mode state failed (rc=$rc)."
        return 1
    fi
    return 0
}

# Final handler verification: live distro state must equal the txn pre-state.
_pam_txn_distro_matches_pre() {
    local mode="" crc=0 pre="" live=""
    mode="$(_pam_txn_distro_mode)" || crc=$?
    case "$crc" in
        2) return 0 ;;
        0) ;;
        *) return 1 ;;
    esac
    case "$mode" in
        fedora | suse) ;;
        *) return 0 ;;
    esac
    pre="$(_pam_txn_distro_state_canonical distro.state "$mode")" || return 1
    live="$(_pam_distro_live_canonical "$mode")" || return 1
    if ! _pam_distro_states_equal "$mode" "$live" "$pre"; then
        log_error "Final distro verification failed: live $mode state differs from the transaction pre-state."
        return 1
    fi
    return 0
}

# Copy an OPTIONAL txn record into a caller-owned buffer through the sudo read
# path. rc 0 = copied, 2 = genuinely absent, 1 = READ FAILURE (caller must fail
# closed: an empty buffer must never look like "no owned value").
_pam_txn_copy_record() { # $1=record $2=dest
    [ -n "$_PAM_TXN_DIR" ] || return 1
    _pam_fs_probe f "$_PAM_TXN_DIR/$1" || return 2
    _pam_txn_read "$1" > "$2" 2> /dev/null || return 1
    return 0
}

# Append one "base<TAB>sha" row to a txn record. The read/modify/write happens
# in a caller-owned buffer because a non-root installer cannot write directly
# into the root-owned transaction directory.
_pam_txn_add_sha_row() { # $1=record $2=base $3=sha
    local record="$1" base="$2" sha="$3" tmp cur rc
    [ -n "$_PAM_TXN_DIR" ] || return 1
    tmp="$(_pam_tmp_file)" || return 1
    cur="$(_pam_tmp_file)" || {
        rm -f -- "$tmp"
        return 1
    }
    : > "$tmp" || {
        rm -f -- "$tmp" "$cur"
        return 1
    }
    _pam_txn_copy_record "$record" "$cur"
    rc=$?
    if [ "$rc" -eq 1 ]; then
        log_error "Could not read the PAM transaction record $record; failing closed."
        rm -f -- "$tmp" "$cur"
        return 1
    fi
    if [ "$rc" -eq 0 ]; then
        awk -F '\t' -v b="$base" '$1 != b' "$cur" > "$tmp" || {
            rm -f -- "$tmp" "$cur"
            return 1
        }
    fi
    rm -f -- "$cur"
    printf '%s\t%s\n' "$base" "$sha" >> "$tmp" || {
        rm -f -- "$tmp"
        return 1
    }
    if ! _pam_txn_install "$tmp" "$record" 600; then
        rm -f -- "$tmp"
        return 1
    fi
    rm -f -- "$tmp"
    return 0
}

# --- R23-04 ownership records ------------------------------------------------
# Replace (not append) one base's row in a tab-separated txn record. Every
# write goes through a caller-owned buffer because a non-root installer cannot
# write into the root-owned txn directory.
_pam_txn_set_row() { # $1=record $2=base $3...=fields
    local record="$1" base="$2" tmp="" cur="" line="$2" field rc
    shift 2
    for field in "$@"; do line="$line"$'\t'"$field"; done
    [ -n "$_PAM_TXN_DIR" ] || return 1
    tmp="$(_pam_tmp_file)" || return 1
    cur="$(_pam_tmp_file)" || {
        rm -f -- "$tmp"
        return 1
    }
    : > "$tmp" || {
        rm -f -- "$tmp" "$cur"
        return 1
    }
    _pam_txn_copy_record "$record" "$cur"
    rc=$?
    if [ "$rc" -eq 1 ]; then
        log_error "Could not read the PAM transaction record $record; failing closed."
        rm -f -- "$tmp" "$cur"
        return 1
    fi
    if [ "$rc" -eq 0 ]; then
        awk -F '\t' -v b="$base" '$1 != b' "$cur" > "$tmp" || {
            rm -f -- "$tmp" "$cur"
            return 1
        }
    fi
    rm -f -- "$cur"
    printf '%s\n' "$line" >> "$tmp" || {
        rm -f -- "$tmp"
        return 1
    }
    if ! _pam_txn_install "$tmp" "$record" 600; then
        rm -f -- "$tmp"
        return 1
    fi
    rm -f -- "$tmp"
    return 0
}

_pam_txn_drop_row() { # $1=record $2=base
    local record="$1" base="$2" tmp cur rc
    [ -n "$_PAM_TXN_DIR" ] || return 1
    tmp="$(_pam_tmp_file)" || return 1
    cur="$(_pam_tmp_file)" || {
        rm -f -- "$tmp"
        return 1
    }
    _pam_txn_copy_record "$record" "$cur"
    rc=$?
    if [ "$rc" -eq 1 ]; then
        log_error "Could not read the PAM transaction record $record; failing closed."
        rm -f -- "$tmp" "$cur"
        return 1
    fi
    if [ "$rc" -eq 2 ]; then
        rm -f -- "$tmp" "$cur"
        return 0
    fi
    awk -F '\t' -v b="$base" '$1 != b' "$cur" > "$tmp" || {
        rm -f -- "$tmp" "$cur"
        return 1
    }
    rm -f -- "$cur"
    if ! _pam_txn_install "$tmp" "$record" 600; then
        rm -f -- "$tmp"
        return 1
    fi
    rm -f -- "$tmp"
    return 0
}

# A successful publish records the ACTUAL write result: the live dev:ino after
# mv and the sha of the staged bytes (already proved byte-identical by the
# publisher). This is the only ownership evidence a post-publish verification
# failure may rely on; live bytes are NEVER re-sampled as "our write".
_pam_txn_note_published() { # $1=base $2=publish version (dev:ino mode owner link sha)
    local base="$1" version="$2" devino="" mode="" owner="" link="" sha=""
    [ -n "$_PAM_TXN_DIR" ] || return 0
    _pam_fs_probe f "$_PAM_TXN_DIR/state" || return 0
    IFS=$'\t' read -r devino mode owner link sha <<< "$version"
    case "$devino" in
        '' | -) return 1 ;;
    esac
    _pam_txn_set_row published.version "$base" \
        "$devino" 1 file "$mode" "$owner" "$link" "$sha" ok
}

# Common writer for the observed ownership record. The bytes come from a
# caller-owned buffer; the metadata/dev:ino come from the LIVE file at the
# moment of the mutation (never from a later re-read).
_pam_txn_write_observed() { # $1=base $2=bytes $3=sha $4=devino $5=mode $6=owner $7=link $8=status
    local base="$1" bytes="$2" sha="$3" devino="$4" mode="$5" owner="$6" link="$7" status="$8"
    _pam_txn_install "$bytes" "observed/$base" 600 || return 1
    _pam_txn_add_sha_row observed.sha "$base" "$sha" || return 1
    _pam_txn_set_row observed.version "$base" \
        "$devino" 1 file "$mode" "$owner" "$link" "$sha" "$status"
}

# Record ownership of bytes WE produced from a caller-owned expected buffer and
# the live dev:ino we wrote through. Used after a successful sed strip: it
# binds the intended bytes, not an arbitrary later re-read of live state.
_pam_txn_observe_between() { # $1=base $2=caller-owned expected bytes $3=live file
    local base="$1" expected="$2" file="$3" sha="" devino="" probe=""
    local mode="-" owner="-" link="-"
    [ -n "$_PAM_TXN_DIR" ] || return 0
    _pam_fs_probe f "$_PAM_TXN_DIR/state" || return 0
    [ -f "$expected" ] || return 1
    sha="$(sha256sum -- "$expected" | awk '{print $1}')" || return 1
    devino="$(_pam_txn_devino "$file")" || return 1
    probe="$(_pam_probe_common_target "$file")" || return 1
    IFS=$'\t' read -r _ _ mode owner link _ <<< "$probe"
    _pam_txn_write_observed "$base" "$expected" "$sha" "$devino" \
        "$mode" "$owner" "$link" ok
}

# Corrupted-sed fallback. The exact post-mutation live bytes are claimed as
# ours ONLY when they are a pure deletion-only subsequence of the caller-owned
# EXPECTED bytes (same lines, same order, no added/changed/reordered line) and
# the target's mode/owner/link still match the probe taken immediately before
# the mutation. Anything else is marked failed: arbitrary live bytes are never
# re-labelled as transaction-owned and cannot justify a later force restore.
_pam_txn_observe() { # $1=base $2=expected $3=live file $4=pre-mutation probe
    local base="$1" expected="$2" file="$3" pre="$4" tmp="" sha="" devino=""
    local probe="" mode="-" owner="-" link="" pre_mode="" pre_owner="" pre_link=""
    [ -n "$_PAM_TXN_DIR" ] || return 0
    _pam_fs_probe f "$_PAM_TXN_DIR/state" || return 0
    [ -f "$expected" ] || return 1
    tmp="$(_pam_tmp_file)" || return 1
    # shellcheck disable=SC2024 # caller-owned buffer, not a root-owned redirect
    if ! sudo cat -- "$file" > "$tmp" 2> /dev/null; then
        rm -f -- "$tmp"
        return 1
    fi
    probe="$(_pam_probe_common_target "$file")" || {
        rm -f -- "$tmp"
        return 1
    }
    IFS=$'\t' read -r _ _ mode owner link _ <<< "$probe"
    IFS=$'\t' read -r _ _ pre_mode pre_owner pre_link _ <<< "$pre"
    if [ "$mode" != "$pre_mode" ] || [ "$owner" != "$pre_owner" ] \
        || [ "$link" != "$pre_link" ] \
        || ! awk 'NR == FNR { e[++ne] = $0; next }
            {
                if (j >= ne) { bad = 1; exit }
                while (j < ne && e[j + 1] != $0) j++
                if (j < ne && e[j + 1] == $0) j++
                else { bad = 1; exit }
            }
            END { if (bad) exit 1 }' "$expected" "$tmp"; then
        rm -f -- "$tmp"
        log_error "Post-sed PAM bytes are not a pure deletion of the expected bytes (or metadata changed); refusing to claim ownership of $file."
        _pam_txn_note_failed_write "$base" || :
        return 1
    fi
    sha="$(sha256sum -- "$tmp" | awk '{print $1}')"
    devino="$(_pam_txn_devino "$file")" || {
        rm -f -- "$tmp"
        return 1
    }
    _pam_txn_write_observed "$base" "$tmp" "$sha" "$devino" \
        "$mode" "$owner" "$link" ok
    rm -f -- "$tmp"
    return 0
}

# A write OCCURRED but its verification failed. Do NOT copy arbitrary live
# bytes into observed.sha: that would let a same-mode/owner administrator edit
# after our write be re-labelled as transaction-owned and silently reverted.
# Ownership, if any, comes from published.version (the actual successful write)
# or from an observed.version already recorded at the moment of mutation.
_pam_txn_note_failed_write() { # $1=base
    local base="$1"
    [ -n "$_PAM_TXN_DIR" ] || return 0
    sudo rm -f -- "$_PAM_TXN_DIR/observed/$base" 2> /dev/null
    _pam_txn_drop_row observed.sha "$base" || return 1
    _pam_txn_set_row observed.version "$base" - - - - - - - failed
}

# --- full version records for classification (R23-04) ------------------------
# Seven fields: dev:ino present type mode owner link sha. A '-' dev:ino means
# "unbound" (absent/link, or an older ownership record that cannot bind an
# inode) and is a wildcard ONLY there. A product-owned converged.version record
# carries a REAL dev:ino and is compared strictly; a replacement (even with
# byte-identical content) is a conflict. Every other field is compared exactly,
# so "sha alone" can never decide.
_pam_txn_live_version() { # $1=path -> 7-field version record
    local path="$1" probe="" present="" type="" mode="" owner="" link="" sha="" devino="-"
    probe="$(_pam_probe_common_target "$path")" || return 1
    IFS=$'\t' read -r present type mode owner link sha <<< "$probe"
    if [ "$type" = file ]; then
        devino="$(_pam_txn_devino "$path")" || return 1
    fi
    printf '%s\t%s\t%s\t%s\t%s\t%s\t%s\n' \
        "$devino" "$present" "$type" "$mode" "$owner" "$link" "$sha"
}

_pam_txn_version_equal() { # $1=record a $2=record b
    local a="$1" b="$2" i
    local -a av=() bv=()
    IFS=$'\t' read -r -a av <<< "$a"
    IFS=$'\t' read -r -a bv <<< "$b"
    [ "${#av[@]}" -eq 7 ] && [ "${#bv[@]}" -eq 7 ] || return 1
    if [ "${av[0]}" != "-" ] && [ "${bv[0]}" != "-" ] \
        && [ "${av[0]}" != "${bv[0]}" ]; then
        return 1
    fi
    for i in 1 2 3 4 5 6; do
        [ "${av[$i]}" = "${bv[$i]}" ] || return 1
    done
    return 0
}

_pam_txn_publish_version_from_record() { # $1=7-field record -> publisher's 5 fields or '-'
    local rec="$1" devino="" present="" type="" mode="" owner="" link="" sha=""
    IFS=$'\t' read -r devino present type mode owner link sha <<< "$rec"
    if [ "$present" != 1 ] || [ "$type" != file ] || [ "$devino" = "-" ]; then
        printf '%s\n' "-"
        return 0
    fi
    printf '%s\t%s\t%s\t%s\t%s\n' "$devino" "$mode" "$owner" "$link" "$sha"
}

# --- product-owned convergence authorship proof (R23-04) ---------------------
# There is NO nonce and NO tool cooperation. The trust boundary is OUR OWN
# successful `sudo pam-auth-update --package` invocation followed immediately
# by OUR OWN sample of the resulting targets: a full version record per target
# (dev:ino, present, type, mode, owner, link, sha) is written before anything
# else can classify it. Real sudo env_reset strips environment variables and
# real pam-auth-update ignores them, so a nonce echo can never work in
# production. HONEST LIMIT: an editor landing between the tool's return and
# this immediate sample is indistinguishable from tool output without tool
# cooperation; that window is documented, not claimed to be closed.
_pam_txn_set_author() { # $1=proven|unproven $2=record (default converged.author)
    local value="$1" record="${2:-converged.author}" tmp
    [ -n "$_PAM_TXN_DIR" ] || return 0
    tmp="$(_pam_tmp_file)" || return 1
    printf '%s\n' "$value" > "$tmp" || {
        rm -f -- "$tmp"
        return 1
    }
    # A status record, not a capability: 0600 like the other ownership records.
    if ! _pam_txn_install "$tmp" "$record" 600; then
        rm -f -- "$tmp"
        return 1
    fi
    rm -f -- "$tmp"
    return 0
}

# Read one author record into a caller-owned buffer and print proven|unproven.
# A MISSING record is unproven (legacy txn); an UNREADABLE record is a hard
# failure because an empty buffer must never look like a valid witness (R24-01).
_pam_txn_author_from_record() { # $1=record $2=caller-owned buffer
    local rc=0 value=""
    _pam_txn_copy_record "$1" "$2" || rc=$?
    case "$rc" in
        0)
            IFS=$'\r\n' read -r value < "$2" || value=""
            [ "$value" = proven ] && value=proven || value=unproven
            ;;
        2) value=unproven ;;
        *) return 1 ;;
    esac
    printf '%s\n' "$value"
}

# Render the live debconf selection + seen flag in the EXACT sidecar format
# used by converged/selection. Called before proven is published (the window
# probe) and again after the record step (the reread), so a byte-for-byte
# difference proves an edit landed in the prove -> record window (R24-01).
_pam_txn_selection_record() { # $1=caller-owned destination file
    local dest="$1" mode="" sel="" seen="" seen_line="" sel_rc=0
    mode="$(_pam_txn_debconf_mode)" || return 1
    [ "$mode" = full ] || return 2
    sel="$(_pam_read_selection)" || sel_rc=$?
    [ "$sel_rc" -eq 0 ] || return 1
    if command -v debconf-communicate > /dev/null 2>&1; then
        seen="$(_pam_read_selection_seen)" || return 1
        seen_line="# cros-enablement: selection-seen=$seen"
    fi
    {
        printf '%s\n' "$_PAM_SEL_MAGIC"
        [ -z "$seen_line" ] || printf '%s\n' "$seen_line"
        printf '%s\n' '# cros-enablement: saved-snapshot=complete'
        printf '%s\n' "$sel"
    } > "$dest" || return 1
}

# Sample the live savedir metadata, entry set and per-file byte hashes into a
# txn-relative descriptor directory. The probe descriptor and the recorded
# converged descriptor use identical formats so _pam_txn_saved_matches_snapshot
# can compare either one against live state (R24-01). Byte copies are NOT part
# of the descriptor: saved.sha binds the live bytes by hash.
_pam_txn_sample_saved_descriptor() { # $1=txn-relative destination directory
    local dest="$1" saved_present=0 mode="-" owner="-" entries=""
    local base f list rc=0 sha_tmp="" meta_tmp="" f_mode="" f_owner=""
    [ -n "$_PAM_TXN_DIR" ] || return 1
    if ! sudo install -d -m 700 -- "$_PAM_TXN_DIR/$dest"; then
        return 1
    fi
    if _pam_fs_probe d "$_PAM_SAVED_DIR"; then
        saved_present=1
        mode="$(sudo stat -c '%a' -- "$_PAM_SAVED_DIR")" || rc=1
        owner="$(sudo stat -c '%u:%g' -- "$_PAM_SAVED_DIR")" || rc=1
        entries="$(_pam_enumerate_saved_entries "$_PAM_SAVED_DIR" 1)" || rc=1
    else
        entries="$(_pam_tmp_file)" || rc=1
        : > "$entries" 2> /dev/null || rc=1
    fi
    if [ "$rc" -ne 0 ]; then
        rm -f -- "$entries"
        return 1
    fi
    # The entry set is persisted verbatim as savedir.entries and compared
    # byte-for-byte against live state, so no redundant entry-set hash is
    # needed in the probe descriptor (R24-01).
    if ! _pam_txn_install "$entries" "$dest/savedir.entries"; then
        rm -f -- "$entries"
        return 1
    fi
    rm -f -- "$entries"
    sha_tmp="$(_pam_tmp_file)" || return 1
    meta_tmp="$(_pam_tmp_file)" || {
        rm -f -- "$sha_tmp"
        return 1
    }
    : > "$sha_tmp" || {
        rm -f -- "$sha_tmp" "$meta_tmp"
        return 1
    }
    : > "$meta_tmp" || {
        rm -f -- "$sha_tmp" "$meta_tmp"
        return 1
    }
    if [ "$saved_present" -eq 1 ]; then
        list="$(_pam_enumerate_saved_files "$_PAM_SAVED_DIR")" || {
            rm -f -- "$sha_tmp" "$meta_tmp"
            return 1
        }
    else
        list="$(_pam_tmp_file)" || {
            rm -f -- "$sha_tmp" "$meta_tmp"
            return 1
        }
        : > "$list" || {
            rm -f -- "$sha_tmp" "$meta_tmp" "$list"
            return 1
        }
    fi
    {
        printf '# cros-enablement: savedir-present=%s\n' "$saved_present"
        printf '# cros-enablement: savedir-mode=%s\n' "$mode"
        printf '# cros-enablement: savedir-owner=%s\n' "$owner"
    } >> "$meta_tmp"
    while IFS= read -r -d '' f; do
        base="${f##*/}"
        printf '%s\t%s\n' "$base" "$(_pam_txn_sha "$f")" >> "$sha_tmp"
        f_mode="$(sudo stat -c '%a' -- "$f")" || rc=1
        f_owner="$(sudo stat -c '%u:%g' -- "$f")" || rc=1
        printf '%s\t%s\t%s\n' "$base" "$f_mode" "$f_owner" >> "$meta_tmp"
    done < "$list"
    rm -f -- "$list"
    if [ "$rc" -ne 0 ] || ! _pam_txn_install "$sha_tmp" "$dest/saved.sha" \
        || ! _pam_txn_install "$meta_tmp" "$dest/saved.meta"; then
        rm -f -- "$sha_tmp" "$meta_tmp"
        return 1
    fi
    rm -f -- "$sha_tmp" "$meta_tmp"
    return 0
}

_pam_txn_prove_convergence() {
    local base="" path="" version="" tmp="" probe_tmp="" mode="" rc=0
    [ -n "$_PAM_TXN_DIR" ] || return 1
    tmp="$(_pam_tmp_file)" || {
        _pam_txn_set_author unproven || :
        return 1
    }
    : > "$tmp" || {
        rm -f -- "$tmp"
        _pam_txn_set_author unproven || :
        return 1
    }
    for base in "${_PAM_COMMON_BASES[@]}" sudo; do
        if [ "$base" = sudo ]; then
            path="$_PAM_SUDO_PATH"
        else
            path="$_PAM_DIR/$base"
        fi
        version="$(_pam_txn_live_version "$path")" || {
            rc=1
            break
        }
        printf '%s\t%s\n' "$base" "$version" >> "$tmp" || {
            rc=1
            break
        }
    done
    if [ "$rc" -ne 0 ] || ! _pam_txn_install "$tmp" "converged.version" 600; then
        log_error "Could not sample the full post-convergence PAM version records; convergence stays unproven."
        rm -f -- "$tmp"
        _pam_txn_set_author unproven || :
        return 1
    fi
    rm -f -- "$tmp"

    # R24-01: the global proven status is published only AFTER every domain
    # has a pre-window probe on disk. _pam_txn_record_convergence() rereads
    # each domain and compares it with these probes; only then does it set that
    # domain's own author witness. Classification gates every converged branch
    # on BOTH the global author and its domain witness, so an edit landing in
    # the prove -> record window can never be blessed as this txn's product.
    mode="$(_pam_txn_debconf_mode)" || {
        _pam_txn_set_author unproven || :
        return 1
    }
    if [ "$mode" = full ]; then
        probe_tmp="$(_pam_tmp_file)" || {
            _pam_txn_set_author unproven || :
            return 1
        }
        if ! _pam_txn_selection_record "$probe_tmp" \
            || ! _pam_txn_install "$probe_tmp" "converged.probe.selection" 600; then
            log_error "Could not probe the post-convergence debconf selection; convergence stays unproven."
            rm -f -- "$probe_tmp"
            _pam_txn_set_author unproven || :
            return 1
        fi
        rm -f -- "$probe_tmp"
    fi
    if ! _pam_txn_sample_saved_descriptor converged.probe; then
        log_error "Could not probe the post-convergence saved profiles; convergence stays unproven."
        _pam_txn_set_author unproven || :
        return 1
    fi
    _pam_txn_set_author proven || return 1
    return 0
}

# Test-only deterministic seam AFTER every convergence outcome and BEFORE any
# classification. $1=txn dir, $2=sampled common-auth path, $3=outcome
# (unavailable|failed|sample-failed|proven). Production never sets it. It lets
# tests inject an edit after the product sample, force an unproven status, or
# observe the record of a FAILED tool independently.
_pam_txn_converge_seam() { # $1=outcome
    [ -n "${CROS_ENABLEMENT_PAM_CONVERGE_HOOK:-}" ] || return 0
    [ -f "$CROS_ENABLEMENT_PAM_CONVERGE_HOOK" ] || return 0
    sudo bash "$CROS_ENABLEMENT_PAM_CONVERGE_HOOK" \
        "$_PAM_TXN_DIR" "$_PAM_DIR/common-auth" "$1"
}

# Copy the live debconf selection and saved profile directory into the txn as
# the SECOND transaction-owned state (after our own --package call). This lets
# the handler distinguish "our convergence changed it" from a concurrent edit
# without pre-computing what a distro tool will derive on the live host.
_pam_txn_record_convergence() {
    local dir="$_PAM_TXN_DIR/converged" tmp="" sel_rc=0 seen="" seen_line=""
    local saved_present=0 mode="-" owner="-" entries="" cls="absent" count=0 sha="-"
    local base f list rc=0 sha_tmp="" meta_tmp="" path present type link probe=""
    local debconf_mode="" sel_sha="-" f_mode="" f_owner=""
    local check_tmp="" probe_tmp="" reread_tmp="" author_tmp="" check_rc=0 probe_rc=0
    local global_author=""
    local sel_author=unproven saved_author=unproven targets_author=unproven
    local ver_tmp="" tgt_tmp="" ver_rc=0 tgt_rc=0 window_rc=0
    local ver_row="" tgt_row="" ver_fields="" tgt_fields="" live="" ver_devino=""
    [ -n "$dir" ] || return 1
    debconf_mode="$(_pam_txn_debconf_mode)" || return 1
    if ! sudo install -d -m 700 -- "$dir/saved"; then
        return 1
    fi
    tmp="$(_pam_tmp_file)" || return 1
    if [ "$debconf_mode" = "full" ]; then
        sel="$(_pam_read_selection)" || sel_rc=$?
        if [ "$sel_rc" -ne 0 ]; then
            rm -f -- "$tmp"
            return 1
        fi
        if command -v debconf-communicate > /dev/null 2>&1; then
            if ! seen="$(_pam_read_selection_seen)"; then
                log_error "Could not record the debconf seen flag after PAM convergence."
                rm -f -- "$tmp"
                return 1
            fi
            seen_line="# cros-enablement: selection-seen=$seen"
        fi
        {
            printf '%s\n' "$_PAM_SEL_MAGIC"
            [ -z "$seen_line" ] || printf '%s\n' "$seen_line"
            printf '%s\n' '# cros-enablement: saved-snapshot=complete'
            printf '%s\n' "$sel"
        } > "$tmp"
        if ! _pam_txn_install "$tmp" "converged/selection" 600; then
            rm -f -- "$tmp"
            return 1
        fi
        sel_sha="$(_pam_txn_sha "$dir/selection")"

        # R24-01: the recorded selection is product-owned ONLY if it is
        # byte-identical to the probe taken before proven was published AND to
        # a fresh reread now. A change in the prove -> record window is external
        # and must not inherit authorship from the global status.
        check_tmp="$(_pam_tmp_file)" || {
            rm -f -- "$tmp"
            return 1
        }
        probe_tmp="$(_pam_tmp_file)" || {
            rm -f -- "$tmp" "$check_tmp"
            return 1
        }
        reread_tmp="$(_pam_tmp_file)" || {
            rm -f -- "$tmp" "$check_tmp" "$probe_tmp"
            return 1
        }
        author_tmp="$(_pam_tmp_file)" || {
            rm -f -- "$tmp" "$check_tmp" "$probe_tmp" "$reread_tmp"
            return 1
        }
        global_author="$(_pam_txn_author_from_record converged.author "$author_tmp")" || {
            log_error "Could not read the global convergence author record; failing closed."
            rm -f -- "$tmp" "$check_tmp" "$probe_tmp" "$reread_tmp" "$author_tmp"
            return 1
        }
        check_rc=0
        probe_rc=0
        _pam_txn_copy_record converged/selection "$check_tmp" || check_rc=$?
        _pam_txn_copy_record converged.probe.selection "$probe_tmp" || probe_rc=$?
        if ! _pam_txn_selection_record "$reread_tmp"; then
            probe_rc=1
        fi
        # A proven global status REQUIRES its pre-window probe to exist: this
        # code publishes proven only after every probe is on disk. A missing
        # probe there is an anomaly, not a legacy txn - never let it degrade
        # silently into "unproven"; fail closed instead.
        if [ "$probe_rc" -eq 2 ] && [ "$global_author" = proven ]; then
            log_error "The post-convergence debconf probe is missing even though convergence was proven; failing closed."
            rm -f -- "$tmp" "$check_tmp" "$probe_tmp" "$reread_tmp" "$author_tmp"
            return 1
        fi
        if [ "$check_rc" -eq 1 ] || [ "$probe_rc" -eq 1 ]; then
            rm -f -- "$tmp" "$check_tmp" "$probe_tmp" "$reread_tmp" "$author_tmp"
            return 1
        fi
        if [ "$check_rc" -eq 0 ] && [ "$probe_rc" -eq 0 ] \
            && cmp -s -- "$check_tmp" "$probe_tmp" \
            && cmp -s -- "$check_tmp" "$reread_tmp"; then
            sel_author=proven
        fi
        rm -f -- "$check_tmp" "$probe_tmp" "$reread_tmp" "$author_tmp"
        if ! _pam_txn_set_author "$sel_author" "converged/selection.author"; then
            rm -f -- "$tmp"
            return 1
        fi
    fi
    rm -f -- "$tmp"
    if _pam_fs_probe d "$_PAM_SAVED_DIR"; then
        saved_present=1
        mode="$(sudo stat -c '%a' -- "$_PAM_SAVED_DIR")" || rc=1
        owner="$(sudo stat -c '%u:%g' -- "$_PAM_SAVED_DIR")" || rc=1
        entries="$(_pam_enumerate_saved_entries "$_PAM_SAVED_DIR" 1)" || rc=1
    else
        entries="$(_pam_tmp_file)" || rc=1
        : > "$entries" 2> /dev/null || rc=1
    fi
    if [ "$rc" -ne 0 ]; then
        return 1
    fi
    count="$(_pam_count_nul_records "$entries")"
    if [ "$count" -gt 0 ]; then cls=nonempty; else cls=empty; fi
    if [ "$saved_present" -eq 0 ]; then cls=absent; fi
    sha="$(sha256sum -- "$entries" | awk '{print $1}')"
    if ! _pam_txn_install "$entries" "converged/savedir.entries"; then
        rm -f -- "$entries"
        return 1
    fi
    rm -f -- "$entries"
    sha_tmp="$(_pam_tmp_file)" || return 1
    meta_tmp="$(_pam_tmp_file)" || {
        rm -f -- "$sha_tmp"
        return 1
    }
    : > "$sha_tmp" || {
        rm -f -- "$sha_tmp" "$meta_tmp"
        return 1
    }
    : > "$meta_tmp" || {
        rm -f -- "$sha_tmp" "$meta_tmp"
        return 1
    }
    list=""
    if [ "$saved_present" -eq 1 ]; then
        list="$(_pam_enumerate_saved_files "$_PAM_SAVED_DIR")" || {
            rm -f -- "$sha_tmp" "$meta_tmp"
            return 1
        }
    else
        list="$(_pam_tmp_file)" || {
            rm -f -- "$sha_tmp" "$meta_tmp"
            return 1
        }
        : > "$list" || {
            rm -f -- "$sha_tmp" "$meta_tmp" "$list"
            return 1
        }
    fi
    {
        printf '# cros-enablement: savedir-present=%s\n' "$saved_present"
        printf '# cros-enablement: savedir-mode=%s\n' "$mode"
        printf '# cros-enablement: savedir-owner=%s\n' "$owner"
    } >> "$meta_tmp"
    while IFS= read -r -d '' f; do
        base="${f##*/}"
        if ! sudo cp -a -- "$f" "$dir/saved/$base" \
            || ! sudo cmp -s -- "$f" "$dir/saved/$base" \
            || ! sudo chmod 0600 -- "$dir/saved/$base"; then
            rc=1
            continue
        fi
        printf '%s\t%s\n' "$base" "$(_pam_txn_sha "$dir/saved/$base")" >> "$sha_tmp"
        f_mode="$(sudo stat -c '%a' -- "$f")" || rc=1
        f_owner="$(sudo stat -c '%u:%g' -- "$f")" || rc=1
        printf '%s\t%s\t%s\n' "$base" "$f_mode" "$f_owner" >> "$meta_tmp"
    done < "$list"
    rm -f -- "$list"
    if [ "$rc" -ne 0 ] || ! _pam_txn_install "$sha_tmp" "converged/saved.sha" \
        || ! _pam_txn_install "$meta_tmp" "converged/saved.meta"; then
        rm -f -- "$sha_tmp" "$meta_tmp"
        return 1
    fi
    rm -f -- "$sha_tmp" "$meta_tmp"
    tmp="$(_pam_tmp_file)" || return 1
    {
        printf '# cros-enablement: savedir-present=%s\n' "$saved_present"
        printf '# cros-enablement: savedir-mode=%s\n' "$mode"
        printf '# cros-enablement: savedir-owner=%s\n' "$owner"
        printf '# cros-enablement: savedir-entries=%s:%s:%s\n' "$cls" "$count" "$sha"
        printf '# converged-selection-sha=%s\n' "$sel_sha"
        printf '# converged-entries-sha=%s\n' "$sha"
    } > "$tmp"
    if ! _pam_txn_install "$tmp" "converged.meta"; then
        rm -f -- "$tmp"
        return 1
    fi
    rm -f -- "$tmp"

    # R24-01: saved profiles are owned by this txn only when BOTH the probe
    # taken before proven was published and this freshly recorded descriptor
    # still match the live savedir. The second comparison is the reread half
    # of the witness, so an edit during either window stays external.
    saved_author=unproven
    if _pam_fs_probe f "$_PAM_TXN_DIR/converged.probe/saved.meta" \
        && _pam_txn_saved_matches_snapshot "$_PAM_TXN_DIR/converged.probe" \
        && _pam_txn_saved_matches_snapshot "$dir"; then
        saved_author=proven
    fi
    if ! _pam_txn_set_author "$saved_author" "converged/saved.author"; then
        return 1
    fi

    # Our own --package call can also rewrite common-*/sudo (and a test tool
    # can inject a rule there). Record the exact post-convergence target state
    # so T3 failures after convergence are classified as transaction-owned,
    # not as an external concurrent edit.
    # Create the parent explicitly: install -d with a nested target leaves any
    # implicit parent at the caller's umask (0755 in CI), which would expose
    # the converged byte copies despite the 0700 leaf.
    if ! sudo install -d -m 700 -- "$dir/converged" \
        || ! sudo install -d -m 700 -- "$dir/converged/files"; then
        return 1
    fi
    tmp="$(_pam_tmp_file)" || return 1
    : > "$tmp" || {
        rm -f -- "$tmp"
        return 1
    }
    for base in "${_PAM_COMMON_BASES[@]}" sudo; do
        if [ "$base" = sudo ]; then
            path="$_PAM_SUDO_PATH"
        else
            path="$_PAM_DIR/$base"
        fi
        probe="$(_pam_probe_common_target "$path")" || {
            rm -f -- "$tmp"
            return 1
        }
        IFS=$'\t' read -r present type mode owner link sha <<< "$probe"
        if [ "$type" = "file" ]; then
            if ! sudo cp -a -- "$path" "$dir/converged/files/$base" \
                || ! sudo chmod 0600 -- "$dir/converged/files/$base" \
                || [ "$(_pam_txn_sha "$dir/converged/files/$base")" != "$sha" ]; then
                log_error "Could not record the post-convergence state of $path."
                rm -f -- "$tmp"
                return 1
            fi
        fi
        printf '%s\t%s\t%s\t%s\t%s\t%s\t%s\n' \
            "$base" "$present" "$type" "$mode" "$owner" "$link" "$sha" >> "$tmp"
    done
    if ! _pam_txn_install "$tmp" "converged.targets"; then
        rm -f -- "$tmp"
        return 1
    fi
    rm -f -- "$tmp"

    # R24-01: the target witness needs all three checks: the pre-window probe
    # (converged.version), the record just written (converged.targets), and a
    # fresh live reread. Strict dev:ino comparison is retained; any mismatch
    # leaves the target domain unproven even though the global author is proven.
    targets_author=unproven
    ver_tmp="$(_pam_tmp_file)" || return 1
    tgt_tmp="$(_pam_tmp_file)" || {
        rm -f -- "$ver_tmp"
        return 1
    }
    ver_rc=0
    tgt_rc=0
    _pam_txn_copy_record converged.version "$ver_tmp" || ver_rc=$?
    _pam_txn_copy_record converged.targets "$tgt_tmp" || tgt_rc=$?
    if [ "$ver_rc" -eq 1 ] || [ "$tgt_rc" -eq 1 ]; then
        rm -f -- "$ver_tmp" "$tgt_tmp"
        return 1
    fi
    if [ "$ver_rc" -eq 0 ] && [ "$tgt_rc" -eq 0 ]; then
        window_rc=0
        for base in "${_PAM_COMMON_BASES[@]}" sudo; do
            if [ "$base" = sudo ]; then
                path="$_PAM_SUDO_PATH"
            else
                path="$_PAM_DIR/$base"
            fi
            ver_row="$(awk -F '\t' -v b="$base" '$1 == b { print; exit }' "$ver_tmp")"
            tgt_row="$(awk -F '\t' -v b="$base" '$1 == b { print; exit }' "$tgt_tmp")"
            if [ -z "$ver_row" ] || [ -z "$tgt_row" ]; then
                window_rc=1
                break
            fi
            ver_fields="${ver_row#*$'\t'}"
            tgt_fields="${tgt_row#*$'\t'}"
            # converged.targets stores six fields (no dev:ino); bind it to the
            # probe's inode so _pam_txn_version_equal can compare strictly.
            ver_devino="${ver_fields%%$'\t'*}"
            if [ -z "$ver_devino" ]; then
                window_rc=1
                break
            fi
            tgt_fields="$ver_devino"$'\t'"$tgt_fields"
            if ! _pam_txn_version_equal "$ver_fields" "$tgt_fields"; then
                window_rc=1
                break
            fi
            live="$(_pam_txn_live_version "$path")" || {
                window_rc=1
                break
            }
            if ! _pam_txn_version_equal "$live" "$tgt_fields"; then
                window_rc=1
                break
            fi
        done
        [ "$window_rc" -eq 0 ] && targets_author=proven
    fi
    rm -f -- "$ver_tmp" "$tgt_tmp"
    if ! _pam_txn_set_author "$targets_author" "converged/targets.author"; then
        return 1
    fi
    return 0
}

# Replace a target's planned bytes with a plan completed after txn begin (the
# non-Debian sudo path plans locally, after its own distro anchor dispatch).
_pam_txn_set_planned() { # $1=base $2=caller-owned planned file
    local base="$1" src="$2" sha
    [ -n "$_PAM_TXN_DIR" ] || return 0
    sha="$(sha256sum -- "$src" | awk '{print $1}')"
    _pam_txn_install "$src" "planned/$base" || return 1
    _pam_txn_add_sha_row planned.sha "$base" "$sha" || return 1
    return 0
}

# Snapshot EVERYTHING the operation may touch. This runs after the global
# preflight (which already proved the whole plan in temp buffers) and before
# the first managed-state write. Any failure here unwinds the txn and leaves
# zero managed-state writes.
_pam_txn_begin() {
    local dir="" base path tmp="" entries_list="" saved_list="" f
    local saved_present=0 saved_mode="-" saved_owner="-"
    local entries_class="absent" entries_count=0 entries_sha="-"
    local sel="" sel_rc=0 seen="" seen_line="" debconf_mode=full
    local probe present type mode owner link sha devino planned_sha="-"
    local planned_tmp="" rec_tmp="" saved_sha_tmp="" saved_meta_tmp="" devino_tmp="" sha_tmp=""
    local f_mode="" f_owner="" txn_base="" rc=0 _author_record=""
    local distro_mode="" distro_state="" distro_opts=""
    local -a sed_expr=()

    [ -z "$_PAM_TXN_DIR" ] || {
        log_error "A PAM operation transaction is already active; refusing to overwrite it."
        return 1
    }
    # The sidecar lives in the same root-controlled manifest directory as the
    # install manifest; deriving the txn parent from it keeps non-root/test
    # seams in their own sandbox instead of falling back to a fixed /tmp path.
    txn_base="${_PAM_SEL_SIDECAR%/*}"
    [ "$txn_base" = "$_PAM_SEL_SIDECAR" ] && txn_base="$MANIFEST_DIR"
    [ -n "$txn_base" ] || txn_base="$MANIFEST_DIR"
    dir="$(sudo mktemp -d "${txn_base%/}/.pam-txn.XXXXXX")" || {
        log_error "Could not create the per-invocation PAM transaction directory under $txn_base."
        return 1
    }
    _PAM_TXN_DIR="$dir"
    # R23-05: mktemp -d is already 0700; re-assert it explicitly so a future
    # umask/CHANGE cannot widen the txn. Every child is root:0700 too: the
    # manifest parent stays traversable only as far as non-root state files
    # require, but nothing INSIDE the txn is world-readable or traversable.
    if ! sudo chmod 0700 -- "$dir" \
        || ! sudo install -d -m 700 -- "$dir/files" "$dir/planned" "$dir/observed" \
            "$dir/saved" "$dir/converged"; then
        log_error "Could not initialise the PAM operation transaction directories."
        _pam_txn_release
        return 1
    fi
    # R23-04: no nonce/tool capability exists. Authorship is established later
    # by OUR OWN sample immediately after a successful --package call; until
    # then, and after any failed/absent tool, convergence stays unproven.
    _pam_txn_set_author unproven || {
        _pam_txn_release
        return 1
    }
    # R24-01: each domain starts with its OWN unproven witness. Only a full
    # probe -> record -> reread cycle in the install path may promote one.
    for _author_record in converged/targets.author converged/selection.author \
        converged/saved.author; do
        _pam_txn_set_author unproven "$_author_record" || {
            _pam_txn_release
            return 1
        }
    done

    # Debconf is a Debian-only managed state. Fedora/Arch/SUSE call sites do
    # not use the libpam-runtime key and often lack the tools: a raw value read
    # must never gate their sudo operation (re-review #20 finding #1).
    case "${DISTRO_FAMILY:-}" in
        debian) debconf_mode=full ;;
        *) debconf_mode=none ;;
    esac
    tmp="$(_pam_tmp_file)" || {
        _pam_txn_release
        return 1
    }
    printf '%s\n' "$debconf_mode" > "$tmp" || {
        rm -f -- "$tmp"
        _pam_txn_release
        return 1
    }
    if ! _pam_txn_install "$tmp" "debconf.mode" 600; then
        log_error "Could not record the debconf mode in the operation transaction."
        rm -f -- "$tmp"
        _pam_txn_release
        return 1
    fi
    if [ "$debconf_mode" = "full" ]; then
        sel="$(_pam_read_selection)" || sel_rc=$?
        if [ "$sel_rc" -ne 0 ]; then
            log_error "Could not snapshot the debconf selection for the operation transaction."
            rm -f -- "$tmp"
            _pam_txn_release
            return 1
        fi
        if command -v debconf-communicate > /dev/null 2>&1; then
            if ! seen="$(_pam_read_selection_seen)"; then
                log_error "Could not snapshot the debconf seen flag for the operation transaction."
                rm -f -- "$tmp"
                _pam_txn_release
                return 1
            fi
            seen_line="# cros-enablement: selection-seen=$seen"
        fi
        {
            printf '%s\n' "$_PAM_SEL_MAGIC"
            [ -z "$seen_line" ] || printf '%s\n' "$seen_line"
            printf '%s\n' "# cros-enablement: saved-snapshot=complete"
            printf '%s\n' "$sel"
        } > "$tmp"
        if ! _pam_txn_install "$tmp" "selection" 600; then
            log_error "Could not store the debconf selection in the operation transaction."
            rm -f -- "$tmp"
            _pam_txn_release
            return 1
        fi
    else
        log_info "No debconf state in this operation transaction (non-Debian family '${DISTRO_FAMILY:-unset}'); sudo/savedir rollback is unaffected."
    fi
    rm -f -- "$tmp"

    # R73-07: snapshot THIS invocation's distro-tool state BEFORE any mutation
    # (configure calls _pam_txn_begin before baseline capture and before the
    # authselect/pam-config mutation). A failed/unreplayable read fails the
    # begin with zero distro mutation. Debian/Arch need no distro record
    # beyond the mode marker (their managed state is already captured above).
    case "${DISTRO_FAMILY:-}" in
        fedora)
            if command -v authselect > /dev/null 2>&1; then
                distro_mode=fedora
                distro_state="$(_pam_read_authselect_current)" || {
                    log_error "Could not snapshot the authselect state for the operation transaction."
                    _pam_txn_release
                    return 1
                }
                printf '%s\nprofile=%s\nfeatures=%s' "$_PAM_FEDORA_BASELINE_MAGIC" \
                    "${distro_state%%$'\t'*}" "${distro_state#*$'\t'}" > "$tmp" || {
                    rm -f -- "$tmp"
                    _pam_txn_release
                    return 1
                }
                if ! _pam_txn_install "$tmp" "distro.state" 600; then
                    log_error "Could not store the authselect state in the operation transaction."
                    rm -f -- "$tmp"
                    _pam_txn_release
                    return 1
                fi
            else
                distro_mode=absent-tool
            fi
            ;;
        suse)
            if command -v pam-config > /dev/null 2>&1; then
                distro_mode=suse
                distro_state="$(_pam_read_suse_fprintd_state)" || {
                    log_error "Could not snapshot the pam-config fprintd state for the operation transaction."
                    _pam_txn_release
                    return 1
                }
                distro_opts="$(_pam_suse_state_options "$distro_state")"
                if ! _pam_suse_options_valid "$distro_opts" \
                    || ! _pam_suse_options_replayable "$distro_opts"; then
                    log_error "Could not snapshot the pam-config fprintd state for the operation transaction (options are not replayable)."
                    _pam_txn_release
                    return 1
                fi
                printf '%s\nfprintd=%s\noptions=%s' "$_PAM_SUSE_BASELINE_MAGIC" \
                    "$(_pam_suse_state_feature "$distro_state")" "$distro_opts" > "$tmp" || {
                    rm -f -- "$tmp"
                    _pam_txn_release
                    return 1
                }
                if ! _pam_txn_install "$tmp" "distro.state" 600; then
                    log_error "Could not store the pam-config fprintd state in the operation transaction."
                    rm -f -- "$tmp"
                    _pam_txn_release
                    return 1
                fi
            else
                distro_mode=absent-tool
            fi
            ;;
        debian) distro_mode=debian ;;
        *) distro_mode=none ;;
    esac
    printf '%s\n' "$distro_mode" > "$tmp" || {
        rm -f -- "$tmp"
        _pam_txn_release
        return 1
    }
    if ! _pam_txn_install "$tmp" "distro.mode" 600; then
        log_error "Could not record the distro mode in the operation transaction."
        rm -f -- "$tmp"
        _pam_txn_release
        return 1
    fi
    rm -f -- "$tmp"

    if _pam_fs_probe d "$_PAM_SAVED_DIR"; then
        saved_present=1
        saved_mode="$(sudo stat -c '%a' -- "$_PAM_SAVED_DIR")" || rc=1
        saved_owner="$(sudo stat -c '%u:%g' -- "$_PAM_SAVED_DIR")" || rc=1
        entries_list="$(_pam_enumerate_saved_entries "$_PAM_SAVED_DIR" 1)" || rc=1
    else
        entries_list="$(_pam_tmp_file)" || rc=1
        : > "$entries_list" 2> /dev/null || rc=1
    fi
    if [ "$rc" -ne 0 ]; then
        log_error "Could not snapshot the saved PAM profile directory metadata/entry set."
        rm -f -- "$entries_list"
        _pam_txn_release
        return 1
    fi
    entries_count="$(_pam_count_nul_records "$entries_list")"
    entries_sha="$(sha256sum -- "$entries_list" | awk '{print $1}')"
    if [ "$saved_present" -eq 0 ]; then
        entries_class="absent"
        # Strict .common parser requires absent:0:- (no checksum of an empty
        # synthetic buffer, which would look like a real entry-set manifest).
        entries_sha="-"
    elif [ "$entries_count" -eq 0 ]; then
        entries_class="empty"
    else
        entries_class="nonempty"
    fi
    if ! _pam_txn_install "$entries_list" "savedir.entries"; then
        rm -f -- "$entries_list"
        _pam_txn_release
        return 1
    fi
    if [ "$saved_present" -eq 1 ]; then
        saved_list="$(_pam_enumerate_saved_files "$_PAM_SAVED_DIR")" || {
            rm -f -- "$entries_list"
            _pam_txn_release
            return 1
        }
    else
        # An absent savedir is a legal, fully represented state: an empty NUL
        # record buffer, never a failed find that aborts the whole operation.
        saved_list="$(_pam_tmp_file)" || {
            rm -f -- "$entries_list"
            _pam_txn_release
            return 1
        }
        : > "$saved_list" || {
            rm -f -- "$entries_list" "$saved_list"
            _pam_txn_release
            return 1
        }
    fi
    saved_sha_tmp="$(_pam_tmp_file)" || {
        rm -f -- "$entries_list" "$saved_list"
        _pam_txn_release
        return 1
    }
    saved_meta_tmp="$(_pam_tmp_file)" || {
        rm -f -- "$entries_list" "$saved_list" "$saved_sha_tmp"
        _pam_txn_release
        return 1
    }
    : > "$saved_sha_tmp" || rc=1
    : > "$saved_meta_tmp" || rc=1
    printf '# cros-enablement: savedir-present=%s\n' "$saved_present" >> "$saved_meta_tmp"
    printf '# cros-enablement: savedir-mode=%s\n' "$saved_mode" >> "$saved_meta_tmp"
    printf '# cros-enablement: savedir-owner=%s\n' "$saved_owner" >> "$saved_meta_tmp"
    while IFS= read -r -d '' f; do
        base="${f##*/}"
        if ! sudo cp -a -- "$f" "$dir/saved/$base" \
            || ! sudo cmp -s -- "$f" "$dir/saved/$base" \
            || ! sudo chmod 0600 -- "$dir/saved/$base"; then
            log_error "Could not snapshot saved PAM profile '$base' into the operation transaction."
            rc=1
            continue
        fi
        printf '%s\t%s\n' "$base" "$(_pam_txn_sha "$dir/saved/$base")" >> "$saved_sha_tmp"
        f_mode="$(sudo stat -c '%a' -- "$f")" || rc=1
        f_owner="$(sudo stat -c '%u:%g' -- "$f")" || rc=1
        printf '%s\t%s\t%s\n' "$base" "$f_mode" "$f_owner" >> "$saved_meta_tmp"
    done < "$saved_list"
    if [ "$saved_present" -eq 1 ] && [ "$entries_count" -gt 0 ] \
        && [ "$(wc -l < "$saved_sha_tmp")" -ne "$entries_count" ]; then
        log_error "Saved PAM profile snapshot is incomplete (entry set disagrees with copied files)."
        rc=1
    fi
    rm -f -- "$entries_list" "$saved_list"
    if [ "$rc" -ne 0 ] || ! _pam_txn_install "$saved_sha_tmp" "saved.sha" \
        || ! _pam_txn_install "$saved_meta_tmp" "saved.meta"; then
        rm -f -- "$saved_sha_tmp" "$saved_meta_tmp"
        _pam_txn_release
        return 1
    fi
    rm -f -- "$saved_sha_tmp" "$saved_meta_tmp"

    tmp="$(_pam_tmp_file)" || {
        _pam_txn_release
        return 1
    }
    planned_tmp="$(_pam_tmp_file)" || {
        rm -f -- "$tmp"
        _pam_txn_release
        return 1
    }
    rec_tmp="$(_pam_tmp_file)" || {
        rm -f -- "$tmp" "$planned_tmp"
        _pam_txn_release
        return 1
    }
    devino_tmp="$(_pam_tmp_file)" || {
        rm -f -- "$tmp" "$planned_tmp" "$rec_tmp"
        _pam_txn_release
        return 1
    }
    sha_tmp="$(_pam_tmp_file)" || {
        rm -f -- "$tmp" "$planned_tmp" "$rec_tmp" "$devino_tmp"
        _pam_txn_release
        return 1
    }
    : > "$tmp" || rc=1
    : > "$devino_tmp" || rc=1
    : > "$sha_tmp" || rc=1
    _pam_txn_install "$sha_tmp" "planned.sha" || rc=1
    printf '%s\n' "$_PAM_COMMON_MAGIC" >> "$tmp"
    printf '# cros-enablement: savedir-path=%s\n' "$_PAM_SAVED_DIR" >> "$tmp"
    printf '# cros-enablement: savedir-present=%s\n' "$saved_present" >> "$tmp"
    printf '# cros-enablement: savedir-mode=%s\n' "$saved_mode" >> "$tmp"
    printf '# cros-enablement: savedir-owner=%s\n' "$saved_owner" >> "$tmp"
    printf '# cros-enablement: savedir-entries=%s:%s:%s\n' \
        "$entries_class" "$entries_count" "$entries_sha" >> "$tmp"

    for base in "${_PAM_COMMON_BASES[@]}" sudo; do
        if [ "$base" = sudo ]; then
            path="$_PAM_SUDO_PATH"
        else
            path="$_PAM_DIR/$base"
        fi
        probe="$(_pam_probe_common_target "$path")" || {
            rc=1
            continue
        }
        IFS=$'\t' read -r present type mode owner link sha <<< "$probe"
        case "$type" in
            unsupported)
                log_error "Unsupported PAM target $path in the operation transaction (directory or special file)."
                rc=1
                continue
                ;;
            file)
                if ! sudo cp -a -- "$path" "$dir/files/$base" \
                    || ! sudo cmp -s -- "$path" "$dir/files/$base" \
                    || ! sudo chmod 0600 -- "$dir/files/$base"; then
                    log_error "Could not snapshot $path for the operation transaction."
                    rc=1
                    continue
                fi
                devino="$(_pam_txn_devino "$path")" || {
                    rc=1
                    continue
                }
                planned_sha="$(_pam_txn_sha "$dir/files/$base")"
                # R23-05: derive the plan from a CALLER-OWNED copy. The txn
                # files are root:0600 inside a root:0700 directory, so a
                # non-root installer cannot sed/cp them directly. rec_tmp is
                # reused afterwards as the parse-output buffer, so bytes are
                # copied EXACTLY (no command-substitution newline trimming).
                if ! _pam_txn_copy_record "files/$base" "$rec_tmp"; then
                    log_error "Could not read the transaction's $base snapshot for plan derivation."
                    rc=1
                    continue
                fi
                if [ "$base" = sudo ] && [ -n "$_PAM_GRAPH_WORK" ] \
                    && [ -f "$_PAM_GRAPH_WORK/sudo.planned" ]; then
                    # The staged sudo plan includes the canonical INSERT as well
                    # as any strip; deriving it from R records alone would drop
                    # the inserted line and produce a false plan mismatch.
                    cp -- "$_PAM_GRAPH_WORK/sudo.planned" "$planned_tmp" || {
                        rc=1
                        continue
                    }
                    if ! _pam_parse_file "$planned_tmp" "$rec_tmp" sudo sudo "$_PAM_FP_SUDO_LINE" \
                        || ! cmp -s <(_pam_txn_records_identity "$rec_tmp") \
                            <(_pam_txn_records_identity "$_PAM_GRAPH_WORK/post.rec.sudo"); then
                        log_error "Planned sudo bytes disagree with the pre-mutation model plan."
                        rc=1
                        continue
                    fi
                    if ! _pam_txn_install "$planned_tmp" "planned/$base"; then
                        rc=1
                        continue
                    fi
                    planned_sha="$(sha256sum -- "$planned_tmp" | awk '{print $1}')"
                elif [ -n "$_PAM_GRAPH_WORK" ] \
                    && [ -f "$_PAM_GRAPH_WORK/pre.rec.$base" ] \
                    && [ -f "$_PAM_GRAPH_WORK/post.rec.$base" ]; then
                    sed_expr=()
                    while IFS=$'\t' read -r kind start count_sed _ _; do
                        [ "$kind" = "R" ] || continue
                        if [ "$count_sed" = "1" ]; then
                            sed_expr+=(-e "${start}d")
                        else
                            sed_expr+=(-e "${start},$((start + count_sed - 1))d")
                        fi
                    done < "$_PAM_GRAPH_WORK/pre.rec.$base"
                    if [ "${#sed_expr[@]}" -gt 0 ]; then
                        sed "${sed_expr[@]}" "$rec_tmp" > "$planned_tmp" || {
                            rc=1
                            continue
                        }
                    else
                        cp -- "$rec_tmp" "$planned_tmp" || {
                            rc=1
                            continue
                        }
                    fi
                    if ! _pam_parse_file "$planned_tmp" "$rec_tmp" common "$base" \
                        || ! cmp -s <(_pam_txn_records_identity "$rec_tmp") \
                            <(_pam_txn_records_identity "$_PAM_GRAPH_WORK/post.rec.$base"); then
                        log_error "Planned bytes for $path disagree with the pre-mutation model plan."
                        rc=1
                        continue
                    fi
                    if ! _pam_txn_install "$planned_tmp" "planned/$base"; then
                        rc=1
                        continue
                    fi
                    planned_sha="$(sha256sum -- "$planned_tmp" | awk '{print $1}')"
                else
                    cp -- "$rec_tmp" "$planned_tmp" || {
                        rc=1
                        continue
                    }
                    if ! _pam_txn_install "$planned_tmp" "planned/$base"; then
                        rc=1
                        continue
                    fi
                fi
                ;;
            link | absent)
                devino="-"
                planned_sha="-"
                ;;
        esac
        printf '%s\t%s\n' "$base" "$devino" >> "$devino_tmp"
        _pam_txn_add_sha_row planned.sha "$base" "$planned_sha" || rc=1
        printf '%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\n' \
            "$base" "$path" "$present" "$type" "$mode" "$owner" "$link" "$sha" >> "$tmp"
    done
    if [ "$rc" -ne 0 ] || ! _pam_txn_install "$devino_tmp" "devino" \
        || ! _pam_txn_install "$tmp" "state"; then
        log_error "Could not build a complete PAM operation transaction snapshot."
        rm -f -- "$tmp" "$planned_tmp" "$rec_tmp" "$devino_tmp" "$sha_tmp"
        _pam_txn_release
        return 1
    fi
    rm -f -- "$tmp" "$planned_tmp" "$rec_tmp" "$devino_tmp" "$sha_tmp"
    if ! _pam_txn_validate; then
        log_error "The new PAM operation transaction failed its read-back; refusing to mutate."
        _pam_txn_release
        return 1
    fi
    log_info "PAM operation transaction captured at $_PAM_TXN_DIR (debconf=$debconf_mode, saved profiles and all six common-*/sudo targets)."
    return 0
}

# Validate the txn IN ITS OWN right: strict .common state, every copied byte,
# every planned/observed/dev:ino record and the raw debconf selection sidecar.
_pam_txn_validate() {
    local dir="$_PAM_TXN_DIR" fields="" base path sha="" rows=0
    local saved_sel="$_PAM_SEL_SIDECAR" debconf_mode=""
    local rc=0 dev_ok=0 plan_ok=0
    local dev_tmp="" plan_tmp="" saved_tmp="" sel_tmp=""
    [ -n "$dir" ] || return 1
    debconf_mode="$(_pam_txn_debconf_mode)" || {
        log_error "PAM operation transaction has an invalid debconf mode marker; failing closed."
        return 1
    }
    if ! _pam_fs_probe d "$dir" || ! _pam_common_snapshot_readable "$dir"; then
        log_error "PAM operation transaction state is missing or incomplete; failing closed."
        return 1
    fi
    fields="$(_pam_common_snapshot_fields "$dir")" || return 1
    # Stage 5 tightens txn files to 0600: read every record through sudo into
    # caller-owned buffers. An unreadable EXISTING record is a hard failure.
    dev_tmp="$(_pam_tmp_file)" || return 1
    plan_tmp="$(_pam_tmp_file)" || {
        rm -f -- "$dev_tmp"
        return 1
    }
    saved_tmp="$(_pam_tmp_file)" || {
        rm -f -- "$dev_tmp" "$plan_tmp"
        return 1
    }
    if _pam_fs_probe f "$dir/devino"; then
        if _pam_txn_read devino > "$dev_tmp" 2> /dev/null; then dev_ok=1; else rc=1; fi
    fi
    if _pam_fs_probe f "$dir/planned.sha"; then
        if _pam_txn_read planned.sha > "$plan_tmp" 2> /dev/null; then plan_ok=1; else rc=1; fi
    fi
    while IFS=$'\t' read -r base path _; do
        case "$base" in \#*) continue ;; esac
        rows=$((rows + 1))
        [ "$dev_ok" -eq 1 ] || {
            rc=1
            continue
        }
        grep -qF "$base"$'\t' "$dev_tmp" || rc=1
        [ "$plan_ok" -eq 1 ] || {
            rc=1
            continue
        }
        sha="$(grep -F "$base"$'\t' "$plan_tmp" | cut -f2)"
        case "$sha" in
            '' | -) ;;
            *)
                [ "$(_pam_txn_sha "$dir/planned/$base")" = "$sha" ] || rc=1
                ;;
        esac
    done <<< "$fields"
    [ "$rows" -eq $((${#_PAM_COMMON_BASES[@]} + 1)) ] || rc=1
    # The debconf sidecar copy must parse under the SAME strict reader as the
    # uninstall snapshot. R23-05: the txn record is root:0600, so materialise it
    # through the sudo-backed reader into a CALLER-OWNED buffer and verify that;
    # never point the strict (uninstall-oriented, world-readable) reader at the
    # private txn path itself.
    if [ "$debconf_mode" = "full" ]; then
        sel_tmp="$(_pam_tmp_file)" || {
            rm -f -- "$dev_tmp" "$plan_tmp" "$saved_tmp"
            return 1
        }
        if ! _pam_txn_read selection > "$sel_tmp" 2> /dev/null; then
            log_error "PAM operation transaction has an unreadable debconf selection record; failing closed."
            rc=1
        else
            _PAM_SEL_SIDECAR="$sel_tmp"
            if ! _pam_verify_sidecar_content 1; then
                log_error "PAM operation transaction has an unreadable/corrupt debconf selection record."
                rc=1
            fi
            _PAM_SEL_SIDECAR="$saved_sel"
        fi
        rm -f -- "$sel_tmp"
    fi
    # R73-07: distro records, when the txn carries the domain at all, must
    # parse under the same strict readers as the first-wins baselines. A
    # legacy txn (no distro.mode) is tolerated as "no distro state", but a
    # present-but-invalid record (or a state record under a stateless mode)
    # fails closed.
    local distro_mode="" distro_crc=0 distro_state=""
    distro_mode="$(_pam_txn_distro_mode)" || distro_crc=$?
    case "$distro_crc" in
        0)
            case "$distro_mode" in
                fedora | suse)
                    if ! _pam_txn_distro_state_canonical distro.state "$distro_mode" > /dev/null; then
                        log_error "PAM operation transaction has an unreadable/corrupt distro.state record."
                        rc=1
                    fi
                    _pam_txn_distro_state_canonical distro.observed "$distro_mode" > /dev/null 2>&1
                    distro_crc=$?
                    if [ "$distro_crc" -eq 1 ]; then
                        log_error "PAM operation transaction has an unreadable/corrupt distro.observed record."
                        rc=1
                    fi
                    if [ "$distro_mode" = "suse" ]; then
                        distro_state="$(_pam_txn_distro_state_canonical distro.state suse 2> /dev/null)" || distro_state=""
                        if [ -n "$distro_state" ] \
                            && ! _pam_suse_options_replayable "$(_pam_suse_state_options "$distro_state")"; then
                            log_error "PAM operation transaction distro.state options are not replayable."
                            rc=1
                        fi
                    fi
                    ;;
                *)
                    if _pam_fs_probe f "$dir/distro.state" || _pam_fs_probe f "$dir/distro.observed"; then
                        log_error "PAM operation transaction carries distro state records under stateless mode '$distro_mode'."
                        rc=1
                    fi
                    ;;
            esac
            ;;
        2)
            if _pam_fs_probe f "$dir/distro.state" || _pam_fs_probe f "$dir/distro.observed"; then
                log_error "PAM operation transaction carries distro state records without a distro.mode marker."
                rc=1
            fi
            ;;
        *)
            log_error "PAM operation transaction has an invalid distro mode marker; failing closed."
            rc=1
            ;;
    esac
    [ "$rc" -eq 0 ] || {
        rm -f -- "$dev_tmp" "$plan_tmp" "$saved_tmp" "$sel_tmp"
        return 1
    }
    # Every saved profile copy must match its recorded sha (independent of the
    # .common entry-set check performed by _pam_common_snapshot_readable).
    _pam_fs_probe f "$dir/saved.sha" || rc=1
    _pam_fs_probe f "$dir/saved.meta" || rc=1
    if _pam_fs_probe f "$dir/saved.sha"; then
        if _pam_txn_read saved.sha > "$saved_tmp" 2> /dev/null; then
            while IFS=$'\t' read -r base sha; do
                [ -n "$base" ] || continue
                [ "$(_pam_txn_sha "$dir/saved/$base")" = "$sha" ] || rc=1
            done < "$saved_tmp"
        else
            rc=1
        fi
    fi
    rm -f -- "$dev_tmp" "$plan_tmp" "$saved_tmp"
    return "$rc"
}

# Classify LIVE state against the txn. rc 0 = every managed item is either
# untouched (skip) or a transaction-owned post-mutation value (restore);
# rc 1 = at least one item matches neither => external concurrent edit.
# Only used by the handler's POST-tool re-classification. A real --package may
# legitimately DISABLE a profile (remove lines/tokens) when it runs on restored
# pre-op state after an early failure that never recorded convergence. Such a
# removal is transaction-owned; an external editor ADDS values or changes
# metadata, which stays a conflict. $1=selection|saved|target, $2=target base.
_pam_txn_post_tool_removal_only() {
    local kind="$1" base="${2:-}" pre="" live="" row="" mode="" owner="" present=""
    local a="" b="" f="" list="" rec="" live_mode="" live_owner="" rc=0 sort_u=1
    local path="" type="" link="" sha="" probe="" lp="" lt="" lm="" lo="" ll=""
    local pre_seen="" live_seen="" sel_record="" meta_record="" state_record=""
    [ -n "$_PAM_TXN_DIR" ] || return 1
    case "$kind" in
        selection)
            sel_record="$(_pam_txn_read_content selection)" || return 1
            pre="$(printf '%s\n' "$sel_record" | sed '/^#/d' | tail -n 1)" || return 1
            live="$(_pam_read_selection 2> /dev/null)" || return 1
            # The seen flag is NOT tool-removable either: an FSET during the
            # handler's tool call is an administrator edit, even when the raw
            # value only LOST tokens. A legacy txn with no seen record has no
            # oracle, so it stays value-only (same rule as _pam_txn_classify).
            if printf '%s\n' "$sel_record" \
                | grep -q '^# cros-enablement: selection-seen='; then
                pre_seen="$(printf '%s\n' "$sel_record" \
                    | sed -n 's/^# cros-enablement: selection-seen=\(true\|false\)$/\1/p' | tail -n 1)"
                case "$pre_seen" in
                    true | false) ;;
                    *) return 1 ;;
                esac
                live_seen="$(_pam_read_selection_seen 2> /dev/null)" || return 1
                [ "$live_seen" = "$pre_seen" ] || return 1
            fi
            awk -v p="$pre" -v l="$live" 'BEGIN {
                n = split(p, pa, ","); for (i = 1; i <= n; i++) {
                    gsub(/^[ \t]+|[ \t]+$/, "", pa[i]); ok[pa[i]] = 1
                }
                m = split(l, la, ","); for (i = 1; i <= m; i++) {
                    gsub(/^[ \t]+|[ \t]+$/, "", la[i])
                    if (la[i] != "" && !(la[i] in ok)) exit 1
                }
                exit 0
            }'
            return $?
            ;;
        saved)
            # ANY added line is external drift, including a comment the tool
            # would never generate. Compare every line (not just non-comment,
            # non-blank lines) as a multiset: only a pure subset of the recorded
            # lines may be credited to the tool's own profile removal.
            # Line order is deliberately not significant here: pam-auth-update
            # regenerates profiles from the enabled profile set and may reorder
            # existing lines. The final restore still writes the exact recorded
            # bytes and verifies them byte-for-byte, so this concession only
            # decides whether an edit is ours or external.
            sort_u=0
            # Metadata is never tool-removable: chmod/chown during the tool
            # call is an administrator edit (re-review #20 finding #4).
            meta_record="$(_pam_txn_read_content saved.meta)" || return 1
            present="$(printf '%s\n' "$meta_record" \
                | sed -n 's/^# cros-enablement: savedir-present=//p' | tail -n 1)"
            mode="$(printf '%s\n' "$meta_record" \
                | sed -n 's/^# cros-enablement: savedir-mode=//p' | tail -n 1)"
            owner="$(printf '%s\n' "$meta_record" \
                | sed -n 's/^# cros-enablement: savedir-owner=//p' | tail -n 1)"
            case "$present" in
                0)
                    if _pam_fs_probe d "$_PAM_SAVED_DIR" && ! _pam_fs_probe l "$_PAM_SAVED_DIR"; then
                        return 1
                    fi
                    return 0
                    ;;
                1)
                    live_mode="$(sudo stat -c '%a' -- "$_PAM_SAVED_DIR")" || return 1
                    live_owner="$(sudo stat -c '%u:%g' -- "$_PAM_SAVED_DIR")" || return 1
                    [ "$live_mode" = "$mode" ] && [ "$live_owner" = "$owner" ] || return 1
                    ;;
                *) return 1 ;;
            esac
            a="$(_pam_tmp_file)" || return 1
            b="$(_pam_tmp_file)" || {
                rm -f -- "$a"
                return 1
            }
            rec="$(_pam_tmp_file)" || {
                rm -f -- "$a" "$b"
                return 1
            }
            : > "$a" || rc=1
            : > "$b" || rc=1
            # R23-05: the txn copies are root:0600 inside a root:0700 dir. Only
            # _pam_txn_read may open them; copy the EXACT bytes into a
            # caller-owned buffer first (no command substitution, so trailing
            # newlines survive), then apply the unchanged line-multiset test.
            list="$(_pam_enumerate_saved_files "$_PAM_TXN_DIR/saved")" || rc=1
            if [ "$rc" -eq 0 ]; then
                while IFS= read -r -d '' f; do
                    base="${f##*/}"
                    if ! _pam_txn_copy_record "saved/$base" "$rec"; then
                        rc=1
                        break
                    fi
                    awk '{ print }' "$rec" >> "$a" || {
                        rc=1
                        break
                    }
                done < "$list"
                rm -f -- "$list"
            fi
            # The live profile can be root:0600 too: a non-root caller must
            # never open it directly. Materialise it through sudo into our own
            # buffer, then compare the SAME bytes as above.
            list="$(_pam_enumerate_saved_files "$_PAM_SAVED_DIR")" || rc=1
            if [ "$rc" -eq 0 ]; then
                while IFS= read -r -d '' f; do
                    # shellcheck disable=SC2024 # caller-owned buffer, not a root-owned redirect
                    if ! sudo cat -- "$f" > "$rec" 2> /dev/null; then
                        rc=1
                        break
                    fi
                    awk '{ print }' "$rec" >> "$b" || {
                        rc=1
                        break
                    }
                done < "$list"
                rm -f -- "$list"
            fi
            rm -f -- "$rec"
            # Per-file mode/owner must be unchanged (no external chown/chmod).
            while IFS=$'\t' read -r f mode owner; do
                [ -n "$f" ] || continue
                live_mode="$(sudo stat -c '%a' -- "$_PAM_SAVED_DIR/$f")" || rc=1
                live_owner="$(sudo stat -c '%u:%g' -- "$_PAM_SAVED_DIR/$f")" || rc=1
                [ "$live_mode" = "$mode" ] && [ "$live_owner" = "$owner" ] || rc=1
            done < <(printf '%s\n' "$meta_record" | grep -v '^#')
            ;;
        target)
            state_record="$(_pam_txn_read_content state)" || return 1
            row="$(printf '%s\n' "$state_record" \
                | awk -F '\t' -v b="$base" '$1 == b { print; exit }')"
            [ -n "$row" ] || return 1
            IFS=$'\t' read -r _ path present type mode owner link sha <<< "$row"
            probe="$(_pam_probe_common_target "$path")" || return 1
            IFS=$'\t' read -r lp lt lm lo ll _ <<< "$probe"
            if [ "$lp" != "$present" ] || [ "$lt" != "$type" ] || [ "$lm" != "$mode" ] \
                || [ "$lo" != "$owner" ] || [ "$ll" != "$link" ]; then
                return 1
            fi
            [ "$type" = file ] || return 0
            # A2-2/PAM-EX1: use the SAME full-line multiset rule as the saved
            # branch. ANY added line — a comment or a duplicate module rule —
            # is external drift, so only a pure subset of the recorded lines
            # may be credited to our own tool's removal.
            sort_u=0
            a="$(_pam_tmp_file)" || return 1
            b="$(_pam_tmp_file)" || {
                rm -f -- "$a"
                return 1
            }
            rec="$(_pam_tmp_file)" || {
                rm -f -- "$a" "$b"
                return 1
            }
            : > "$a" || rc=1
            : > "$b" || rc=1
            # The txn copy is root:0600 inside a root:0700 dir: copy the EXACT
            # bytes into a caller-owned buffer before applying the line test.
            if ! _pam_txn_copy_record "files/$base" "$rec"; then
                rc=1
            else
                awk '{ print }' "$rec" >> "$a" || rc=1
            fi
            # A2-1/R24-02: the live common-* target can be root:0600 too.
            # Materialise it through sudo into a caller-owned buffer and awk
            # THAT buffer; a read failure is a conflict, never a success.
            # shellcheck disable=SC2024 # caller-owned buffer, not a root-owned redirect
            if ! sudo cat -- "$path" > "$rec" 2> /dev/null; then
                rc=1
            else
                awk '{ print }' "$rec" >> "$b" || rc=1
            fi
            rm -f -- "$rec"
            ;;
        *) return 1 ;;
    esac
    if [ "$rc" -ne 0 ]; then
        rm -f -- "$a" "$b"
        return 1
    fi
    if [ "$sort_u" -eq 1 ]; then
        LC_ALL=C sort -u -- "$a" > "$a.sorted" || rc=1
        LC_ALL=C sort -u -- "$b" > "$b.sorted" || rc=1
    else
        LC_ALL=C sort -- "$a" > "$a.sorted" || rc=1
        LC_ALL=C sort -- "$b" > "$b.sorted" || rc=1
    fi
    if [ "$rc" -ne 0 ]; then
        # A2/Fix 3: a failed sort used to `return 1` here, leaking all four
        # caller-owned temp files. Clean up on every early exit in this path.
        rm -f -- "$a" "$b" "$a.sorted" "$b.sorted"
        return 1
    fi
    # P3/blank-line drift: `comm -23` emits an EMPTY line when live has one
    # more blank line than the recorded set. `grep -q .` cannot see an empty
    # line, so a blank-line-only external edit was misclassified as a
    # tool-owned removal and silently reverted. `grep -q ''` matches ANY line
    # (blank included) and still returns 1 on truly empty input, so equal
    # multisets keep their existing clean result.
    if LC_ALL=C comm -23 "$b.sorted" "$a.sorted" | grep -q ''; then
        rm -f -- "$a" "$b" "$a.sorted" "$b.sorted"
        return 1
    fi
    rm -f -- "$a" "$b" "$a.sorted" "$b.sorted"
    return 0
}

_pam_txn_classify() { # $1=1 allows transaction-tool-owned removals (post-tool only)
    local allow_removals="${1:-0}"
    local dir="$_PAM_TXN_DIR" fields="" base path
    local live="" snapshot="" published="" observed="" converged="" version="-"
    local devino="" present="" type="" mode="" owner="" link="" sha="" snap_devino=""
    local pub_row="" obs_row="" conv_row="" author="unproven" conv_devino=""
    local pub_devino="" pub_present="" pub_type="" pub_mode="" pub_owner="" pub_link="" pub_sha="" pub_status=""
    local obs_present="" obs_type="" obs_mode="" obs_owner="" obs_link="" obs_sha="" obs_status=""
    local conv_present="" conv_type="" conv_mode="" conv_owner="" conv_link="" conv_sha=""
    local sel_live="" seen_live="" sel_snap="" seen_snap="" sel_conv="" seen_conv=""
    local rc=0 debconf_mode="" read_rc=0 rec_tmp="" cur_tmp=""
    local sel_tmp="" sel_buf_ok=0
    local targets_author="unproven" selection_author="unproven" saved_author="unproven"
    local saved_sel="$_PAM_SEL_SIDECAR"

    _PAM_TXN_CLASS=()
    _PAM_TXN_VERSION=()
    debconf_mode="$(_pam_txn_debconf_mode)" || return 1
    fields="$(_pam_common_snapshot_fields "$dir")" || return 1
    rec_tmp="$(_pam_tmp_file)" || return 1
    cur_tmp="$(_pam_tmp_file)" || {
        rm -f -- "$rec_tmp"
        return 1
    }
    # R23-05: selection comparisons use a CALLER-OWNED copy of the root:0600
    # txn record, never a direct read of the private txn path. A non-Debian txn
    # has NO selection record at all: that is a legal state, not a read failure.
    if [ "$debconf_mode" = "full" ]; then
        sel_tmp="$(_pam_tmp_file)" || {
            rm -f -- "$rec_tmp" "$cur_tmp"
            return 1
        }
        if _pam_txn_read selection > "$sel_tmp" 2> /dev/null; then
            sel_buf_ok=1
        else
            rc=1
        fi
    fi
    # Convergence output is owned ONLY when OUR OWN successful tool call was
    # followed by OUR OWN sample (converged.author=proven) AND the domain in
    # question completed its own probe -> reread -> compare cycle. No nonce and
    # no tool cooperation are involved. A proven status with an unreadable or
    # unbound record is invalid evidence and fails closed (R24-01).
    author="$(_pam_txn_author_from_record converged.author "$rec_tmp")" || {
        author=unproven
        rc=1
    }
    targets_author="$(_pam_txn_author_from_record converged/targets.author "$rec_tmp")" || {
        targets_author=unproven
        rc=1
    }
    saved_author="$(_pam_txn_author_from_record converged/saved.author "$rec_tmp")" || {
        saved_author=unproven
        rc=1
    }
    if [ "$debconf_mode" = full ]; then
        selection_author="$(_pam_txn_author_from_record converged/selection.author "$rec_tmp")" || {
            selection_author=unproven
            rc=1
        }
    fi
    while IFS=$'\t' read -r base path present type mode owner link sha; do
        case "$base" in \#*) continue ;; esac
        live="$(_pam_txn_live_version "$path")" || {
            _PAM_TXN_CLASS[$base]=conflict
            _PAM_TXN_VERSION[$base]="-"
            rc=1
            continue
        }
        snap_devino="-"
        _pam_txn_copy_record devino "$cur_tmp"
        read_rc=$?
        case "$read_rc" in
            0)
                snap_devino="$(grep -F "$base"$'\t' "$cur_tmp" | tail -n 1 | cut -f2)"
                [ -n "$snap_devino" ] || snap_devino="-"
                ;;
            2) : ;; # legacy txn without dev:ino evidence keeps the wildcard
            *) rc=1 ;;
        esac
        snapshot="$(printf '%s\t%s\t%s\t%s\t%s\t%s\t%s' \
            "$snap_devino" "$present" "$type" "$mode" "$owner" "$link" "$sha")"
        # Priority 2: a SUCCESSFUL publish's actual write result (live dev:ino
        # plus staged sha), recorded at commit time — never re-sampled later.
        published=""
        pub_row=""
        _pam_txn_copy_record published.version "$cur_tmp"
        read_rc=$?
        case "$read_rc" in
            0) pub_row="$(awk -F '\t' -v b="$base" '$1 == b { print; exit }' "$cur_tmp")" ;;
            2) : ;;
            *) rc=1 ;;
        esac
        if [ -n "$pub_row" ]; then
            IFS=$'\t' read -r _ pub_devino pub_present pub_type pub_mode \
                pub_owner pub_link pub_sha pub_status <<< "$pub_row"
            if [ "$pub_status" = ok ]; then
                published="$(printf '%s\t%s\t%s\t%s\t%s\t%s\t%s' \
                    "$pub_devino" "$pub_present" "$pub_type" "$pub_mode" \
                    "$pub_owner" "$pub_link" "$pub_sha")"
            fi
        fi
        # Priority 3: ownership observed AT the moment of our mutation. A
        # note-failed-write row has status 'failed' and grants no ownership.
        observed=""
        obs_row=""
        _pam_txn_copy_record observed.version "$cur_tmp"
        read_rc=$?
        case "$read_rc" in
            0) obs_row="$(awk -F '\t' -v b="$base" '$1 == b { print; exit }' "$cur_tmp")" ;;
            2) : ;;
            *) rc=1 ;;
        esac
        if [ -n "$obs_row" ]; then
            IFS=$'\t' read -r _ _ obs_present obs_type obs_mode \
                obs_owner obs_link obs_sha obs_status <<< "$obs_row"
            if [ "$obs_status" = ok ]; then
                # The dev:ino is retained in observed.version as evidence of
                # the inode we wrote, but a later sed-based convergence tool may
                # legitimately replace that inode while keeping these exact
                # bytes/metadata. Only the OTHER six fields are ownership-
                # binding here; published.version and converged.version (our
                # own commit/sample) keep their STRICT dev:ino comparison.
                observed="$(printf '%s\t%s\t%s\t%s\t%s\t%s\t%s' \
                    - "$obs_present" "$obs_type" "$obs_mode" \
                    "$obs_owner" "$obs_link" "$obs_sha")"
            fi
        fi
        # Priority 4: PROVEN product-owned convergence only. converged.version
        # is sampled by US immediately after our own successful tool call and
        # carries a real dev:ino: a replacement OR an in-place change after that
        # sample is a conflict with the txn retained. R24-01: the target-domain
        # witness must also be proven, so an edit in the prove -> record window
        # cannot inherit authorship from the global status. An author=proven
        # record that cannot be read or has an unbound dev:ino is invalid.
        converged=""
        conv_row=""
        if [ "$author" = proven ] && [ "$targets_author" = proven ]; then
            _pam_txn_copy_record converged.version "$cur_tmp"
            read_rc=$?
            case "$read_rc" in
                0) conv_row="$(awk -F '\t' -v b="$base" '$1 == b { print; exit }' "$cur_tmp")" ;;
                *) rc=1 ;;
            esac
            if [ -n "$conv_row" ]; then
                IFS=$'\t' read -r _ conv_devino conv_present conv_type \
                    conv_mode conv_owner conv_link conv_sha <<< "$conv_row"
                if [ "$conv_present" = 1 ] && [ "$conv_type" = file ] \
                    && { [ -z "$conv_devino" ] || [ "$conv_devino" = "-" ]; }; then
                    # A PRESENT regular file sampled by us MUST carry its inode:
                    # an unbound record cannot prove which file we witnessed.
                    rc=1
                else
                    # Absent/link samples have no inode to bind; every other
                    # field is still compared exactly by _pam_txn_version_equal.
                    converged="$(printf '%s\t%s\t%s\t%s\t%s\t%s\t%s' \
                        "$conv_devino" "$conv_present" "$conv_type" \
                        "$conv_mode" "$conv_owner" "$conv_link" "$conv_sha")"
                fi
            fi
        fi
        if _pam_txn_version_equal "$live" "$snapshot"; then
            _PAM_TXN_CLASS[$base]=skip
            version="$snapshot"
        elif [ -n "$published" ] && _pam_txn_version_equal "$live" "$published"; then
            _PAM_TXN_CLASS[$base]=restore
            version="$published"
        elif [ -n "$observed" ] && _pam_txn_version_equal "$live" "$observed"; then
            _PAM_TXN_CLASS[$base]=restore
            version="$observed"
        elif [ -n "$converged" ] && _pam_txn_version_equal "$live" "$converged"; then
            _PAM_TXN_CLASS[$base]=restore
            version="$live"
        elif [ "$allow_removals" -eq 1 ] \
            && _pam_txn_post_tool_removal_only target "$base"; then
            # The handler's own --package disabled a profile: removals only.
            _PAM_TXN_CLASS[$base]=restore
            version="$live"
        else
            _PAM_TXN_CLASS[$base]=conflict
            version="-"
            log_error "PAM operation rollback conflict: $path matches neither the pre-operation snapshot nor a transaction-owned post-mutation version record ($live)."
            rc=1
        fi
        _PAM_TXN_VERSION[$base]="$(_pam_txn_publish_version_from_record "$version")"
    done <<< "$fields"

    # Selection: pre-op value, post-convergence value, or anything else. A
    # non-Debian txn recorded NO debconf state at all: there is no oracle, so
    # an absent key/tool must never become a spurious conflict (finding #1).
    if [ "$debconf_mode" = "none" ]; then
        _PAM_TXN_CLASS[selection]=skip
    else
        sel_live="$(_pam_read_selection 2> /dev/null)" || sel_live="UNREADABLE"
        seen_live="$(_pam_read_selection_seen 2> /dev/null)" || seen_live="-"
        if [ "$sel_buf_ok" -eq 1 ]; then
            _PAM_SEL_SIDECAR="$sel_tmp"
            sel_snap="$(_pam_selection_from_sidecar 2> /dev/null)" || sel_snap="UNREADABLE"
            seen_snap="$(_pam_selection_seen_from_sidecar 2> /dev/null)" || seen_snap="-"
            _PAM_SEL_SIDECAR="$saved_sel"
        else
            sel_snap="UNREADABLE"
            seen_snap="-"
        fi
        _pam_txn_copy_record selection "$cur_tmp"
        read_rc=$?
        if [ "$read_rc" -eq 1 ]; then
            rc=1
            seen_snap="-"
        elif [ "$read_rc" -eq 0 ] \
            && [ "$(grep -c '^# cros-enablement: selection-seen=' "$cur_tmp" || true)" -eq 0 ]; then
            seen_snap="-"
        fi
        if [ "$seen_snap" = "-" ]; then
            # Legacy host without debconf-communicate: the txn has NO seen record,
            # so only the raw value can be a drift oracle (never a false conflict
            # caused by a flag the product could never have snapshotted).
            seen_live="-"
        fi
        if [ "$sel_live" = "$sel_snap" ] && [ "$seen_live" = "$seen_snap" ]; then
            _PAM_TXN_CLASS[selection]=skip
        elif [ "$allow_removals" -eq 1 ] \
            && _pam_txn_post_tool_removal_only selection; then
            _PAM_TXN_CLASS[selection]=restore
        elif [ "$author" = proven ] && [ "$selection_author" = proven ]; then
            _pam_txn_copy_record converged/selection "$cur_tmp"
            read_rc=$?
            if [ "$read_rc" -eq 1 ]; then
                rc=1
                sel_conv="UNREADABLE"
                seen_conv="-"
            elif [ "$read_rc" -eq 2 ]; then
                sel_conv="UNREADABLE"
                seen_conv="-"
            else
                sel_conv="$(sed '/^#/d' "$cur_tmp" | tail -n 1)"
                seen_conv="$(sed -n 's/^# cros-enablement: selection-seen=\(true\|false\)$/\1/p' \
                    "$cur_tmp" | tail -n 1)"
            fi
            [ -n "$seen_conv" ] || seen_conv="-"
            if [ "$sel_live" = "$sel_conv" ] && [ "$seen_live" = "$seen_conv" ]; then
                _PAM_TXN_CLASS[selection]=restore
            else
                _PAM_TXN_CLASS[selection]=conflict
                log_error "PAM operation rollback conflict: the live debconf selection/seen flag matches neither the pre-op nor the post-convergence transaction state."
                rc=1
            fi
        else
            _PAM_TXN_CLASS[selection]=conflict
            log_error "PAM operation rollback conflict: the live debconf selection changed outside this transaction."
            rc=1
        fi
        _PAM_SEL_SIDECAR="$saved_sel"
    fi

    # Savedir: compare QUIETLY against the pre-op copy first, then the
    # post-convergence copy our own tool produced. Anything else is external.
    if _pam_txn_saved_matches_snapshot "$dir"; then
        _PAM_TXN_CLASS[saved]=skip
    elif [ "$author" = proven ] && [ "$saved_author" = proven ] \
        && _pam_fs_probe f "$dir/converged/saved.sha" \
        && _pam_txn_saved_matches_snapshot "$dir/converged"; then
        _PAM_TXN_CLASS[saved]=restore
    elif [ "$allow_removals" -eq 1 ] \
        && _pam_txn_post_tool_removal_only saved; then
        _PAM_TXN_CLASS[saved]=restore
    else
        _PAM_TXN_CLASS[saved]=conflict
        log_error "PAM operation rollback conflict: live saved profiles match neither the pre-op nor the post-convergence transaction bytes/entry set."
        rc=1
    fi

    # Distro domain (R73-07): the live authselect/pam-config state must be
    # the pre-op state (skip), this invocation's expected/observed mutation
    # (restore), or it is external drift (conflict). Legacy txns and
    # stateless modes have no distro state to classify.
    _PAM_TXN_CLASS[distro]=skip
    local _distro_mode="" _distro_crc=0 _distro_pre="" _distro_live=""
    local _distro_expected="" _distro_observed=""
    _distro_mode="$(_pam_txn_distro_mode)" || _distro_crc=$?
    case "$_distro_crc" in
        0) ;;
        2) _distro_mode="" ;;
        *)
            _PAM_TXN_CLASS[distro]=conflict
            log_error "PAM operation rollback conflict: the transaction distro.mode marker is invalid."
            rc=1
            ;;
    esac
    case "$_distro_mode" in
        fedora | suse)
            _distro_pre="$(_pam_txn_distro_state_canonical distro.state "$_distro_mode" 2> /dev/null)" || _distro_pre="UNREADABLE"
            _distro_live="$(_pam_distro_live_canonical "$_distro_mode" 2> /dev/null)" || _distro_live="UNREADABLE"
            _distro_expected="$(_pam_distro_expected_target "$_distro_mode" "$_distro_pre" 2> /dev/null)" || _distro_expected="UNREADABLE"
            _distro_observed="$(_pam_txn_distro_state_canonical distro.observed "$_distro_mode" 2> /dev/null)" || _distro_observed=""
            if _pam_distro_states_equal "$_distro_mode" "$_distro_live" "$_distro_pre"; then
                _PAM_TXN_CLASS[distro]=skip
            elif _pam_distro_states_equal "$_distro_mode" "$_distro_live" "$_distro_expected" \
                || { [ -n "$_distro_observed" ] \
                    && _pam_distro_states_equal "$_distro_mode" "$_distro_live" "$_distro_observed"; }; then
                _PAM_TXN_CLASS[distro]=restore
            else
                _PAM_TXN_CLASS[distro]=conflict
                log_error "PAM operation rollback conflict: live $DISTRO_FAMILY state matches neither the pre-op transaction state nor this invocation's expected/observed mutation."
                rc=1
            fi
            ;;
    esac
    rm -f -- "$rec_tmp" "$cur_tmp" "$sel_tmp"
    return "$rc"
}

# Quiet, independent comparison of the LIVE savedir against one transaction
# copy. Used by classification only: an expected post-convergence difference is
# not an ERROR and must not be logged as a conflict before the third state is
# even considered.
_pam_txn_saved_matches_snapshot() { # $1=txn dir (or txn/converged)
    local d="$1" snap="" live="" rc=0
    snap="$(_pam_tmp_file)" || return 1
    # shellcheck disable=SC2024 # caller-owned buffer, not a root-owned redirect
    if ! _pam_txn_read "$d/savedir.entries" > "$snap" 2> /dev/null; then
        rm -f -- "$snap"
        return 1
    fi
    live="$(_pam_enumerate_saved_entries "$_PAM_SAVED_DIR" 1)" || {
        rm -f -- "$snap"
        return 1
    }
    if ! cmp -s -- "$snap" "$live"; then rc=1; fi
    rm -f -- "$snap" "$live"
    [ "$rc" -eq 0 ] || return 1
    _pam_txn_saved_matches_dir "$d"
}

# Compare live savedir with a recorded transaction-owned copy (used for the
# post-convergence state, which is captured after our own tool call).
_pam_txn_saved_matches_dir() { # $1=dir containing saved/, savedir.entries, saved.sha and saved.meta
    local d="$1" f base sha list rc=0
    local meta_present="-" meta_mode="-" meta_owner="-" row live_mode live_owner
    local meta_record="" sha_record=""
    meta_record="$(_pam_txn_read_content "$d/saved.meta")" || return 1
    sha_record="$(_pam_txn_read_content "$d/saved.sha")" || return 1
    _pam_fs_probe f "$d/savedir.entries" || return 1
    while IFS=$'\t' read -r row; do
        case "$row" in
            \#\ cros-enablement:\ savedir-present=*) meta_present="${row#*=}" ;;
            \#\ cros-enablement:\ savedir-mode=*) meta_mode="${row#*=}" ;;
            \#\ cros-enablement:\ savedir-owner=*) meta_owner="${row#*=}" ;;
        esac
    done <<< "$meta_record"
    case "$meta_present" in
        0 | 1) ;;
        *) return 1 ;;
    esac
    # The savedir DIRECTORY is managed state too: an administrator chmod/chown
    # must be a conflict, never silently reverted (re-review #20 finding #4).
    if [ "$meta_present" = "0" ]; then
        [ "$meta_mode" = "-" ] && [ "$meta_owner" = "-" ] || return 1
        if _pam_fs_probe d "$_PAM_SAVED_DIR" && ! _pam_fs_probe l "$_PAM_SAVED_DIR"; then
            rc=1
        fi
    else
        case "$meta_mode" in
            [0-7]*) ;;
            *) return 1 ;;
        esac
        case "$meta_owner" in
            *:*) ;;
            *) return 1 ;;
        esac
        if ! _pam_fs_probe d "$_PAM_SAVED_DIR" || _pam_fs_probe l "$_PAM_SAVED_DIR"; then
            rc=1
        else
            live_mode="$(sudo stat -c '%a' -- "$_PAM_SAVED_DIR")" || return 1
            live_owner="$(sudo stat -c '%u:%g' -- "$_PAM_SAVED_DIR")" || return 1
            [ "$live_mode" = "$meta_mode" ] && [ "$live_owner" = "$meta_owner" ] || rc=1
        fi
    fi
    # The converged copy may legitimately carry tool-owned metadata: it is
    # compared against ITS OWN recorded values above, never against pre-op.
    list="$(_pam_enumerate_saved_files "$_PAM_SAVED_DIR")" || {
        [ "$meta_present" = "0" ] && return "$rc"
        return 1
    }
    while IFS= read -r -d '' f; do
        base="${f##*/}"
        sha="$(printf '%s\n' "$sha_record" | grep -F "$base"$'\t' | cut -f2)"
        [ -n "$sha" ] || {
            rc=1
            continue
        }
        [ "$(_pam_txn_sha "$f")" = "$sha" ] || rc=1
        row="$(printf '%s\n' "$meta_record" \
            | awk -F '\t' -v b="$base" '$1 == b { print $2 "\t" $3; exit }')"
        IFS=$'\t' read -r meta_mode meta_owner <<< "$row"
        case "$meta_mode" in
            [0-7]*)
                case "$meta_owner" in
                    *:*)
                        live_mode="$(sudo stat -c '%a' -- "$f")" || return 1
                        live_owner="$(sudo stat -c '%u:%g' -- "$f")" || return 1
                        [ "$live_mode" = "$meta_mode" ] && [ "$live_owner" = "$meta_owner" ] || rc=1
                        ;;
                    *) rc=1 ;;
                esac
                ;;
            *) rc=1 ;;
        esac
    done < "$list"
    rm -f -- "$list"
    # The recorded entry set must cover exactly the live set (no extra files).
    while IFS=$'\t' read -r base sha; do
        [ -n "$base" ] || continue
        # A2-3/PAM-EX2: a non-root caller cannot stat a root:0700 savedir.
        # Probe the same path through sudo as every other live-side check.
        _pam_fs_probe f "$_PAM_SAVED_DIR/$base" || rc=1
    done <<< "$sha_record"
    return "$rc"
}

# rc 0 = the txn recorded NO saved bytes (absent:0 or empty:0); rc 1 = it
# recorded a non-empty byte set; rc 2 = invalid/unreadable (fail closed).
_pam_txn_saved_bytes_state() { # $1=txn dir
    local dir="$1" fields line cls count sha
    fields="$(_pam_common_snapshot_fields "$dir")" || return 2
    line="$(printf '%s\n' "$fields" | sed -n 's/^# cros-enablement: savedir-entries=//p')"
    [ -n "$line" ] || return 2
    IFS=: read -r cls count sha <<< "$line"
    case "$cls" in
        absent)
            [ "$count" = "0" ] && [ "$sha" = "-" ] || return 2
            return 0
            ;;
        empty)
            [ "$count" = "0" ] || return 2
            return 0
            ;;
        nonempty)
            [ "$count" -gt 0 ] || return 2
            return 1
            ;;
        *) return 2 ;;
    esac
}

# The no-saved-bytes counterpart of _pam_saved_snapshot_matches_live: the
# pre-op entry set was absent/empty, so final verification must prove the LIVE
# set is still empty instead of rejecting an empty snapshot (finding #3).
_pam_txn_saved_empty_matches_live() {
    local snap live rc=0
    _pam_fs_probe f "$_PAM_TXN_DIR/savedir.entries" || return 1
    snap="$(_pam_tmp_file)" || return 1
    # shellcheck disable=SC2024 # caller-owned buffer, not a root-owned redirect
    if ! _pam_txn_read savedir.entries > "$snap" 2> /dev/null; then
        rm -f -- "$snap"
        return 1
    fi
    live="$(_pam_enumerate_saved_entries "$_PAM_SAVED_DIR" 1)" || {
        rm -f -- "$snap"
        return 1
    }
    if ! cmp -s -- "$snap" "$live"; then
        log_error "Final savedir entry-set verification failed: the transaction recorded no saved profiles but live has entries."
        rc=1
    fi
    rm -f -- "$snap" "$live"
    return "$rc"
}

# Final verification of EVERY saved profile's mode/owner. Classification
# checks these earlier, but a mutation can still arrive after the last
# classification (e.g. during the common-*/sudo restore). Byte comparison and
# the savedir DIRECTORY metadata check cannot see it, so the handler must
# re-read the transaction's per-file saved.meta here before releasing the txn.
_pam_txn_verify_saved_file_metadata() {
    local base mode owner live_mode live_owner rc=0 meta_record=""
    meta_record="$(_pam_txn_read_content saved.meta)" || {
        log_error "Final saved profile metadata verification failed: the transaction's saved.meta is unreadable."
        return 1
    }
    while IFS=$'\t' read -r base mode owner; do
        case "$base" in
            '' | \#*) continue ;;
        esac
        case "$mode" in
            [0-7]*) ;;
            *)
                log_error "Final saved profile metadata verification failed: invalid mode '$mode' for '$base'."
                rc=1
                continue
                ;;
        esac
        case "$owner" in
            *:*) ;;
            *)
                log_error "Final saved profile metadata verification failed: invalid owner '$owner' for '$base'."
                rc=1
                continue
                ;;
        esac
        if ! _pam_fs_probe f "$_PAM_SAVED_DIR/$base"; then
            log_error "Final saved profile metadata verification failed: '$base' is missing from $_PAM_SAVED_DIR."
            rc=1
            continue
        fi
        live_mode="$(sudo stat -c '%a' -- "$_PAM_SAVED_DIR/$base")" || {
            rc=1
            continue
        }
        live_owner="$(sudo stat -c '%u:%g' -- "$_PAM_SAVED_DIR/$base")" || {
            rc=1
            continue
        }
        if [ "$live_mode" != "$mode" ] || [ "$live_owner" != "$owner" ]; then
            log_error "Final saved profile metadata verification failed for '$base': expected mode=$mode owner=$owner, got mode=$live_mode owner=$live_owner."
            rc=1
        fi
    done < <(printf '%s\n' "$meta_record" | grep -v '^#')
    return "$rc"
}

# Write the raw debconf value and (when recorded) the seen flag from the CURRENT
# _PAM_SEL_SIDECAR (the txn copy while the handler runs). Called both before and
# after --package: the tool legitimately rewrites the selection, so only a
# post-tool reassertion can satisfy the final value+seen verification.
_pam_txn_write_selection_from_record() {
    local sel="" seen="" restore_seen=0
    sel="$(_pam_selection_from_sidecar)" || return 1
    if [ "$(grep -c '^# cros-enablement: selection-seen=' "$_PAM_SEL_SIDECAR" 2> /dev/null || true)" -gt 0 ]; then
        seen="$(_pam_selection_seen_from_sidecar)" || return 1
        restore_seen=1
    fi
    if command -v debconf-set-selections > /dev/null 2>&1; then
        printf 'libpam-runtime libpam-runtime/profiles multiselect %s\n' "$sel" \
            | sudo debconf-set-selections || return 1
    else
        log_warn "debconf-set-selections is unavailable during operation rollback; verifying the live selection instead."
    fi
    if [ "$restore_seen" -eq 1 ]; then
        _pam_set_selection_seen "$seen" || return 1
    fi
    return 0
}

# THE single entry point for every post-mutation failure. It validates the
# txn, refuses to overwrite external drift, restores in the proven order and
# clears ONLY the txn on success. The first-wins uninstall snapshot is never
# consumed, re-snapshotted or overwritten here.
_pam_rollback_operation_txn() {
    local reason="${1:-unspecified failure}" rc=0 verify_rc=0 sel="" seen="" restore_seen=0
    local verify_seen=0
    local saved_common="$_PAM_COMMON_SNAPSHOT_DIR" saved_saved="$_PAM_SAVED_SNAPSHOT_DIR"
    local saved_sel="$_PAM_SEL_SIDECAR" saved_legacy="${_PAM_VERIFY_LEGACY:-0}"
    local base class="" need_apply=0 current="" current_seen=""
    local debconf_mode="" conflict_after_tool=0 saved_state_rc=0 sel_tmp=""
    if [ -z "$_PAM_TXN_DIR" ]; then
        log_info "PAM operation rollback: no active transaction ($reason); nothing to undo."
        return 0
    fi
    log_warn "PAM operation rollback ($reason): restoring this invocation's pre-mutation state; the uninstall snapshot is retained."
    if ! _pam_txn_validate; then
        log_error "CRITICAL: PAM operation transaction is invalid; no rollback writes were attempted and manual recovery is required."
        return 1
    fi
    debconf_mode="$(_pam_txn_debconf_mode)" || {
        log_error "CRITICAL: could not read the transaction's debconf mode; manual recovery is required."
        return 1
    }
    _PAM_VERIFY_LEGACY=0
    _PAM_COMMON_ENTRIES_LEGACY=0
    if ! _pam_txn_classify; then
        log_error "CRITICAL: PAM operation rollback conflict requiring manual recovery; live state and both snapshots were preserved (txn at $_PAM_TXN_DIR)."
        return 1
    fi
    for base in "${_PAM_COMMON_BASES[@]}" sudo selection saved distro; do
        log_info "PAM operation rollback class: $base=${_PAM_TXN_CLASS[$base]:-restore}"
    done
    # Redirect the proven snapshot helpers to the txn copies for the rest of
    # this handler; restore every global before returning.
    _PAM_COMMON_SNAPSHOT_DIR="$_PAM_TXN_DIR"
    _PAM_SAVED_SNAPSHOT_DIR="$_PAM_TXN_DIR/saved"
    # R23-05: the txn selection is root:0600 inside a root:0700 directory.
    # Materialise it through the sudo-backed reader into a caller-owned buffer;
    # every downstream reader then sees a normal file it owns, while a direct
    # non-root open of the txn path would fail (and must fail).
    if [ "$debconf_mode" = "full" ]; then
        sel_tmp="$(_pam_tmp_file)" || {
            log_error "CRITICAL: could not buffer the transaction's debconf selection; manual recovery is required."
            _PAM_COMMON_SNAPSHOT_DIR="$saved_common"
            _PAM_SAVED_SNAPSHOT_DIR="$saved_saved"
            return 1
        }
        if ! _pam_txn_read selection > "$sel_tmp" 2> /dev/null; then
            log_error "CRITICAL: could not read the transaction's debconf selection through sudo; manual recovery is required."
            rm -f -- "$sel_tmp"
            _PAM_COMMON_SNAPSHOT_DIR="$saved_common"
            _PAM_SAVED_SNAPSHOT_DIR="$saved_saved"
            return 1
        fi
        _PAM_SEL_SIDECAR="$sel_tmp"
    fi
    _PAM_VERIFY_LEGACY=0
    _PAM_COMMON_ENTRIES_LEGACY=0

    # 1. debconf raw value and seen flag. Non-Debian transactions recorded no
    # debconf state, so there is nothing to write or verify there.
    if [ "$debconf_mode" = "full" ]; then
        sel="$(_pam_selection_from_sidecar)" || rc=1
        if [ "$(grep -c '^# cros-enablement: selection-seen=' "$_PAM_SEL_SIDECAR" 2> /dev/null || true)" -gt 0 ]; then
            seen="$(_pam_selection_seen_from_sidecar)" || rc=1
            restore_seen=1
            verify_seen=1
        fi
        if [ "$rc" -eq 0 ]; then
            _pam_txn_write_selection_from_record || rc=1
        fi
    fi

    # 2. saved profile bytes and directory metadata, from the txn copies.
    if [ "$rc" -eq 0 ] && [ "${_PAM_TXN_CLASS[saved]:-restore}" != skip ]; then
        _pam_restore_saved_dir_snapshot || rc=1
    fi

    # 3. Let the external tool converge with the restored selection. A failed
    # tool stays a warning as long as the final verification proves the state.
    if [ "$rc" -eq 0 ]; then
        _pam_converge_profiles || log_warn "PAM convergence tool failed during operation rollback; the final state is verified below."
        # Re-review #20 finding #2: the initial classification is NOT valid
        # after an external tool call. Re-classify BEFORE any further write:
        # a value that appeared during the tool call is external drift and
        # must never be force-restored. On conflict we leave live state and
        # BOTH snapshots intact (the txn is kept for manual recovery).
        if ! _pam_txn_classify 1; then
            log_error "CRITICAL: PAM operation rollback conflict detected after the external tool call; no forced restore was attempted, live state and both snapshots were preserved (txn at $_PAM_TXN_DIR)."
            conflict_after_tool=1
            rc=1
        fi
        if [ "$rc" -eq 0 ]; then
            # The tool re-derives the selection from the (still un-restored)
            # common-* files and may rewrite saved profiles too. Reassert both
            # transaction copies AFTER the tool so the final verification is
            # an independent proof, not an assumption that --package was a no-op.
            if [ "$debconf_mode" = "full" ]; then
                _pam_txn_write_selection_from_record || rc=1
            fi
            # Always re-apply: even a "no-op" --package can canonicalise saved
            # profile bytes, so a pre-tool skip is NOT a post-tool guarantee.
            if [ "$rc" -eq 0 ]; then
                _pam_restore_saved_dir_snapshot || rc=1
            fi
            if [ "$rc" -eq 0 ] && ! _pam_txn_classify; then
                log_error "CRITICAL: PAM operation rollback conflict after re-applying the transaction-owned state; live state and both snapshots were preserved (txn at $_PAM_TXN_DIR)."
                conflict_after_tool=1
                rc=1
            fi
        fi
    fi

    # 3b. Distro-tool state (R73-07): replay THIS invocation's pre-op
    # authselect/pam-config state when classification authorized it. No
    # _pam_rollback_complete gate and no baseline consumption: the
    # first-wins uninstall snapshot stays untouched either way.
    if [ "$rc" -eq 0 ] && [ "${_PAM_TXN_CLASS[distro]:-skip}" = "restore" ]; then
        _pam_txn_restore_distro_pre || rc=1
    fi

    # 4. Re-apply common-*/sudo bytes AFTER the tool. The helper is idempotent;
    # skipped targets are already byte-identical to the pre-op snapshot, so a
    # single pass re-establishes all six managed targets without discarding
    # anything outside the classified transaction-owned values.
    if [ "$rc" -eq 0 ]; then
        for base in "${_PAM_COMMON_BASES[@]}" sudo; do
            class="${_PAM_TXN_CLASS[$base]:-restore}"
            [ "$class" = skip ] || need_apply=1
        done
        if [ "$need_apply" -eq 1 ]; then
            # R23-04 test-only interleaving: drift that lands AFTER the final
            # classification but BEFORE restore must be rejected by the
            # publisher's final re-read. force=1 never bypasses that gate.
            if [ -n "${CROS_ENABLEMENT_PAM_RESTORE_HOOK:-}" ] \
                && [ -f "$CROS_ENABLEMENT_PAM_RESTORE_HOOK" ] \
                && ! sudo bash "$CROS_ENABLEMENT_PAM_RESTORE_HOOK"; then
                log_error "PAM operation rollback: the classified-to-restore drift probe failed; refusing to restore."
                rc=1
            fi
            if [ "$rc" -eq 0 ]; then
                _pam_restore_common_state_from_snapshot 1 || rc=1
            fi
        fi
    fi

    # 5. Full verification: common-*/sudo bytes+metadata+entry set, EVERY saved
    # file's sha256 AND mode/owner, and the debconf raw value+seen flag. An
    # absent/empty saved byte set takes the no-saved-bytes path (finding #3);
    # a recorded raw debconf value is compared BYTE-EXACT, not as a
    # canonicalised set (finding #5).
    if [ "$rc" -eq 0 ]; then
        _pam_verify_common_targets_against_snapshot || verify_rc=$?
        [ "$verify_rc" -eq 0 ] || rc=1
        if _pam_txn_saved_bytes_state "$_PAM_TXN_DIR"; then
            saved_state_rc=0
        else
            saved_state_rc=$?
        fi
        case "$saved_state_rc" in
            0) _pam_txn_saved_empty_matches_live || rc=1 ;;
            1) _pam_saved_snapshot_matches_live || rc=1 ;;
            *)
                log_error "Final savedir verification failed: the transaction's saved-byte state is invalid."
                rc=1
                ;;
        esac
        # Bytes and directory metadata alone cannot prove per-file mode/owner;
        # re-read the txn's saved.meta AFTER every tool/restore call.
        _pam_txn_verify_saved_file_metadata || rc=1
        if [ "$debconf_mode" = "full" ]; then
            current="$(_pam_read_selection 2> /dev/null)" || rc=1
            if ! _pam_selection_equal_exact "$sel" "$current"; then
                log_error "PAM raw debconf value verification failed: restored bytes differ from the transaction's pre-op raw value."
                rc=1
            fi
            if [ "$restore_seen" -eq 1 ]; then
                current_seen="$(_pam_read_selection_seen 2> /dev/null)" || current_seen="UNREADABLE"
                [ "$current_seen" = "$seen" ] || rc=1
            fi
        fi
        # R73-07: the live distro-tool state must be back at the txn pre-state
        # before the transaction may be released.
        if [ "$rc" -eq 0 ]; then
            _pam_txn_distro_matches_pre || rc=1
        fi
    fi

    _PAM_COMMON_SNAPSHOT_DIR="$saved_common"
    _PAM_SAVED_SNAPSHOT_DIR="$saved_saved"
    _PAM_SEL_SIDECAR="$saved_sel"
    _PAM_VERIFY_LEGACY="$saved_legacy"
    if [ -n "$sel_tmp" ]; then
        rm -f -- "$sel_tmp"
    fi
    if [ "$rc" -ne 0 ]; then
        if [ "$conflict_after_tool" -eq 1 ]; then
            log_error "CRITICAL: PAM operation rollback aborted on external drift after the tool call; manual recovery is required."
        else
            log_error "CRITICAL: PAM operation rollback restore/verification failed; the uninstall snapshot is still intact but manual recovery is required."
        fi
        return 1
    fi
    # Only the per-invocation txn is consumed. Kept on conflict above.
    _pam_txn_release
    if [ "$debconf_mode" = "full" ]; then
        if [ "$verify_seen" -eq 1 ]; then
            log_success "PAM operation rollback complete ($reason): debconf value/seen, saved profiles and common-*/sudo were restored and byte-verified; uninstall snapshot kept."
        else
            log_success "PAM operation rollback complete ($reason): debconf value (seen verification unavailable for this snapshot), saved profiles and common-*/sudo were restored and byte-verified; uninstall snapshot kept."
        fi
    else
        log_success "PAM operation rollback complete ($reason): saved profiles and common-*/sudo were restored and byte-verified (no debconf state in this transaction); uninstall snapshot kept."
    fi
    return 0
}

# Compatibility wrapper for callers outside the install body (uninstall /
# external recovery). Installs MUST use _pam_rollback_operation_txn directly:
# this wrapper never resets or consumes the first-wins uninstall snapshots and
# delegates to the per-invocation txn when one is active.
_pam_recover_failed_pam_transaction() {
    local verify_rc=0 scan_rc=0
    if [ -n "$_PAM_TXN_DIR" ]; then
        _pam_rollback_operation_txn "compatibility wrapper"
        return $?
    fi
    if ! _pam_fs_probe d "$_PAM_COMMON_SNAPSHOT_DIR" \
        || ! _pam_common_snapshot_readable "$_PAM_COMMON_SNAPSHOT_DIR"; then
        log_error "CRITICAL: neither an operation transaction nor the common/sudo snapshot is available; manual recovery required."
        return 1
    fi
    log_warn "PAM compatibility recovery: no active operation transaction; verifying the retained first-wins common-*/sudo snapshot without overwriting it."
    _pam_verify_common_targets_against_snapshot || verify_rc=$?
    if [ "$verify_rc" -ne 0 ]; then
        log_error "CRITICAL: the retained common/sudo snapshot does not match live state (rc $verify_rc); manual recovery required."
        return 1
    fi
    _pam_common_fp_scan || scan_rc=$?
    if [ "$scan_rc" -ne 0 ]; then
        log_error "CRITICAL: post-recovery PAM rule scan failed (rc $scan_rc); manual recovery required."
        return 1
    fi
    log_info "PAM compatibility recovery verified the retained first-wins state; snapshot kept for uninstall."
    return 0
}

_pam_restore_debian_selection() { # $1=consume (default 1; 0 = retain snapshot for deferred consume)
    local consume="${1:-1}"
    local snapshot="" seen="" restore_seen=0 current="" current_seen="" current_rc=0
    local tool_failed=0 is_legacy=0 empty_rc=0 has_common=0 common_rc=0
    # Defensive second gate: even if a caller forgot the disable-side check,
    # touching debconf/savedir while manifest records survive would diverge
    # from common-* and make a later --package refuse to reconcile.
    if ! _pam_rollback_complete; then
        log_error "Rollback is incomplete; refusing to restore the PAM selection."
        _pam_keep_retry_data
        return 1
    fi
    if [ ! -f "$_PAM_SEL_SIDECAR" ]; then
        # P2: an orphaned .saved without its sidecar cannot identify which
        # selection/profile set it belongs to. This is NOT "nothing to do".
        if [ -e "$_PAM_SAVED_SNAPSHOT_DIR" ] || _pam_fs_probe e "$_PAM_COMMON_SNAPSHOT_DIR"; then
            log_error "Orphaned PAM snapshot half ($_PAM_SAVED_SNAPSHOT_DIR / $_PAM_COMMON_SNAPSHOT_DIR) has no selection sidecar; restore is impossible and requires manual recovery."
            return 1
        fi
        log_info "No PAM selection snapshot at $_PAM_SEL_SIDECAR; nothing to restore."
        return 0
    fi
    if ! _pam_verify_sidecar_content; then
        _pam_keep_retry_data
        return 1
    fi
    # The third half is strict whenever it exists. A genuine LEGACY sidecar
    # predates it: degrade openly instead of silently claiming byte guarantees.
    if _pam_fs_probe e "$_PAM_COMMON_SNAPSHOT_DIR"; then
        if ! _pam_common_snapshot_readable; then
            log_error "PAM common/sudo state snapshot is missing/corrupt; refusing to consume the selection snapshot."
            _pam_keep_retry_data
            return 1
        fi
        has_common=1
    elif [ "$_PAM_VERIFY_LEGACY" -eq 1 ]; then
        log_warn "Legacy PAM snapshot has no $_PAM_COMMON_SNAPSHOT_DIR; uninstall falls back to manifest bytes only (no final mode/owner/type guarantee)."
    else
        log_error "PAM sidecar carries metadata but $_PAM_COMMON_SNAPSHOT_DIR is missing; refusing a truncated three-half restore."
        _pam_keep_retry_data
        return 1
    fi
    case "$_PAM_VERIFY_SAVED" in
        complete)
            if [ ! -d "$_PAM_SAVED_SNAPSHOT_DIR" ]; then
                log_error "Sidecar requires $_PAM_SAVED_SNAPSHOT_DIR but it is missing; failing closed."
                _pam_keep_retry_data
                return 1
            fi
            ;;
        absent)
            if [ -e "$_PAM_SAVED_SNAPSHOT_DIR" ]; then
                log_error "Sidecar says saved-snapshot=absent but $_PAM_SAVED_SNAPSHOT_DIR exists; failing closed."
                _pam_keep_retry_data
                return 1
            fi
            ;;
        *)
            # A genuine LEGACY sidecar from the previous release has neither
            # optional metadata line but DID publish .saved. Infer the state
            # from the filesystem so upgrades can still be uninstalled. A
            # seen-without-saved (truncated) sidecar was already rejected by
            # _pam_verify_sidecar_content and can never reach this branch.
            if [ "$_PAM_VERIFY_LEGACY" -ne 1 ]; then
                log_error "PAM sidecar has no usable saved-snapshot state '$_PAM_VERIFY_SAVED'; failing closed."
                _pam_keep_retry_data
                return 1
            fi
            is_legacy=1
            if [ -d "$_PAM_SAVED_SNAPSHOT_DIR" ]; then
                empty_rc=0
                _pam_saved_snapshot_is_empty || empty_rc=$?
                case "$empty_rc" in
                    0)
                        _PAM_VERIFY_SAVED="absent"
                        log_info "Legacy PAM sidecar has an empty $_PAM_SAVED_SNAPSHOT_DIR; inferring saved-snapshot=absent (best-effort)."
                        ;;
                    1)
                        _PAM_VERIFY_SAVED="complete"
                        log_info "Legacy PAM sidecar has no saved metadata; inferring saved-snapshot=complete from $_PAM_SAVED_SNAPSHOT_DIR (best-effort)."
                        ;;
                    *)
                        log_error "Could not inspect legacy $_PAM_SAVED_SNAPSHOT_DIR; failing closed."
                        _pam_keep_retry_data
                        return 1
                        ;;
                esac
            else
                _PAM_VERIFY_SAVED="absent"
                log_info "Legacy PAM sidecar has no saved metadata and no $_PAM_SAVED_SNAPSHOT_DIR; inferring saved-snapshot=absent (best-effort)."
            fi
            ;;
    esac
    # Restore the saved module files first; a failure here is fatal and never
    # discards the only surviving copy of the original bytes.
    if ! _pam_restore_saved_dir_snapshot; then
        _pam_keep_retry_data
        return 1
    fi
    if ! snapshot="$(_pam_selection_from_sidecar)"; then
        log_error "Could not read the selection sidecar $_PAM_SEL_SIDECAR."
        _pam_keep_retry_data
        return 1
    fi
    # An EMPTY value is legal and must be restored too (it may clear a value the
    # tool derived during install); only an unreadable source is a hard error.
    if seen="$(_pam_selection_seen_from_sidecar)"; then
        restore_seen=1
    fi

    # A missing/failing tool is NOT success by itself: keep going, read the
    # live state back and consume the snapshot ONLY if every managed state is
    # provably identical to what we snapshotted (PAM-16/17 policy).
    if ! command -v debconf-set-selections > /dev/null 2>&1; then
        log_warn "debconf-set-selections is unavailable; verifying the live selection before consuming the snapshot."
        tool_failed=1
    elif ! printf 'libpam-runtime libpam-runtime/profiles multiselect %s\n' "$snapshot" \
        | sudo debconf-set-selections; then
        log_warn "debconf-set-selections failed; verifying the live selection before consuming the snapshot."
        tool_failed=1
    fi
    if ! command -v pam-auth-update > /dev/null 2>&1; then
        log_warn "pam-auth-update is unavailable during restore; verifying all managed state before consuming the snapshot."
        tool_failed=1
    elif ! sudo pam-auth-update --package; then
        log_warn "pam-auth-update --package failed during restore; verifying all managed state before consuming the snapshot."
        tool_failed=1
    fi
    # debconf-set-selections / --package mark the question seen. Re-apply the
    # snapshotted flag AFTER the last tool call so it cannot be overwritten.
    # Legacy sidecars have no seen metadata: skip this entirely (backward compat).
    if [ "$restore_seen" -eq 1 ] && ! _pam_set_selection_seen "$seen"; then
        log_error "Could not restore the debconf seen flag ('$seen')."
        _pam_keep_retry_data
        return 1
    fi
    # FINDING #2: every external PAM tool call is now DONE. Only now may we
    # re-apply the original common-*/sudo state; doing this before --package
    # would let the tool rewrite it again and still pass a record-only check.
    log_info "PAM external tool calls complete; re-applying the original common/sudo state."
    if [ "$has_common" -eq 1 ] \
        && ! _pam_restore_common_state_from_snapshot; then
        _pam_keep_retry_data
        return 1
    fi
    current="$(_pam_read_selection)" || current_rc=$?
    if [ "$current_rc" -ne 0 ]; then
        log_error "Could not read the debconf selection after restore."
        _pam_keep_retry_data
        return 1
    fi
    if [ "$restore_seen" -eq 1 ]; then
        current_seen="$(_pam_read_selection_seen)" || current_seen="UNREADABLE"
    fi

    # (a)/(d) rollback complete again after the tool calls; (e) final common-*/
    # sudo bytes/metadata/type/absence; (b) every saved module byte-identical;
    # (c) debconf value AND seen equal the snapshot. Manifest consumption is
    # checked but is NEVER used as a proxy for final file state.
    log_info "Verifying final PAM state before consuming the snapshot..."
    if ! _pam_rollback_complete; then
        _pam_keep_retry_data
        return 1
    fi
    _pam_verify_common_targets_against_snapshot || common_rc=$?
    if [ "$common_rc" -ne 0 ] && [ "$common_rc" -ne 2 ]; then
        _pam_keep_retry_data
        return 1
    fi
    # Use the (possibly inferred) state, not mere directory existence: a
    # legacy empty .saved is treated as "absent" and must not block restore.
    # New sidecars with saved-snapshot=complete keep the strict check.
    if [ "$_PAM_VERIFY_SAVED" = "complete" ] && ! _pam_saved_snapshot_matches_live; then
        _pam_keep_retry_data
        return 1
    fi
    if ! _pam_selection_equal "$snapshot" "$current" \
        || { [ "$restore_seen" -eq 1 ] && [ "$current_seen" != "$seen" ]; }; then
        log_error "PAM selection restore verification failed: expected '$snapshot' (seen=$seen), got '$current' (seen=$current_seen)."
        _pam_keep_retry_data
        return 1
    fi
    # Deferred consume (R73-05b): live state is restored and verified, but the
    # snapshot stays until the caller finishes the surrounding uninstall
    # (e.g. package removal) and finalizes via _pam_finalize_debian_selection.
    if [ "$consume" != "1" ]; then
        if [ "$tool_failed" -eq 1 ]; then
            log_info "A PAM tool failed during restore, but every managed state was verified identical; snapshot retained for deferred consume."
        else
            log_info "Original PAM profile selection restored; snapshot retained for deferred consume."
        fi
        return 0
    fi
    if [ "$tool_failed" -eq 1 ]; then
        log_info "A PAM tool failed during restore, but every managed state was verified identical; consuming the snapshot."
    fi
    if ! _pam_consume_snapshot "$snapshot" "$seen" "$restore_seen" "$_PAM_VERIFY_SAVED" "$is_legacy"; then
        return 1
    fi
    log_success "Original PAM profile selection restored; snapshot consumed."
    return 0
}

# Deferred-consume state (R73-05b): filled by the verify-only helpers below
# so the finalize step can consume without re-deriving restore-phase values.
# _PAM_FINALIZE_PENDING=1 only when a matched snapshot exists and verified.
_PAM_FINALIZE_PENDING=0
_PAM_FINALIZE_SNAPSHOT=""
_PAM_FINALIZE_SEEN=""
_PAM_FINALIZE_RESTORE_SEEN=0
_PAM_FINALIZE_SAVED_STATE=""
_PAM_FINALIZE_LEGACY=0
_PAM_FINALIZE_PROFILE=""
_PAM_FINALIZE_FEATURES=""
_PAM_FINALIZE_FEATURE=""
_PAM_FINALIZE_OPTS=""

# Verify-only counterpart of _pam_restore_debian_selection's checks: NO distro
# tool call and NO mutation — re-read the retained sidecar/snapshot (incl. the
# legacy saved-state inference) and prove the live selection, seen flag,
# saved dir and common-*/sudo state still equal it exactly. rc 0 = verified
# (or no snapshot pending at all); rc 1 = any mismatch/inconclusive state,
# snapshot retained. On verified-pending, the _PAM_FINALIZE_* globals above
# hold the exact _pam_consume_snapshot arguments.
_pam_verify_debian_selection_restored() {
    local snapshot="" seen="" restore_seen=0 current="" current_seen="" current_rc=0
    local is_legacy=0 empty_rc=0 common_rc=0
    _PAM_FINALIZE_PENDING=0
    _PAM_FINALIZE_SNAPSHOT=""
    _PAM_FINALIZE_SEEN=""
    _PAM_FINALIZE_RESTORE_SEEN=0
    _PAM_FINALIZE_SAVED_STATE=""
    _PAM_FINALIZE_LEGACY=0
    if ! _pam_rollback_complete; then
        log_error "Rollback is incomplete; refusing to verify the restored PAM selection."
        _pam_keep_retry_data
        return 1
    fi
    if [ ! -f "$_PAM_SEL_SIDECAR" ]; then
        if [ -e "$_PAM_SAVED_SNAPSHOT_DIR" ] || _pam_fs_probe e "$_PAM_COMMON_SNAPSHOT_DIR"; then
            log_error "Orphaned PAM snapshot half ($_PAM_SAVED_SNAPSHOT_DIR / $_PAM_COMMON_SNAPSHOT_DIR) has no selection sidecar; verification is impossible and requires manual recovery."
            return 1
        fi
        log_info "No PAM selection snapshot at $_PAM_SEL_SIDECAR; nothing to verify."
        return 0
    fi
    if ! _pam_verify_sidecar_content; then
        _pam_keep_retry_data
        return 1
    fi
    if _pam_fs_probe e "$_PAM_COMMON_SNAPSHOT_DIR"; then
        if ! _pam_common_snapshot_readable; then
            log_error "PAM common/sudo state snapshot is missing/corrupt; refusing to verify the restored PAM selection."
            _pam_keep_retry_data
            return 1
        fi
    elif [ "$_PAM_VERIFY_LEGACY" -eq 1 ]; then
        log_warn "Legacy PAM snapshot has no $_PAM_COMMON_SNAPSHOT_DIR; uninstall falls back to manifest bytes only (no final mode/owner/type guarantee)."
    else
        log_error "PAM sidecar carries metadata but $_PAM_COMMON_SNAPSHOT_DIR is missing; refusing a truncated three-half verification."
        _pam_keep_retry_data
        return 1
    fi
    case "$_PAM_VERIFY_SAVED" in
        complete)
            if [ ! -d "$_PAM_SAVED_SNAPSHOT_DIR" ]; then
                log_error "Sidecar requires $_PAM_SAVED_SNAPSHOT_DIR but it is missing; failing closed."
                _pam_keep_retry_data
                return 1
            fi
            ;;
        absent)
            if [ -e "$_PAM_SAVED_SNAPSHOT_DIR" ]; then
                log_error "Sidecar says saved-snapshot=absent but $_PAM_SAVED_SNAPSHOT_DIR exists; failing closed."
                _pam_keep_retry_data
                return 1
            fi
            ;;
        *)
            if [ "$_PAM_VERIFY_LEGACY" -ne 1 ]; then
                log_error "PAM sidecar has no usable saved-snapshot state '$_PAM_VERIFY_SAVED'; failing closed."
                _pam_keep_retry_data
                return 1
            fi
            is_legacy=1
            if [ -d "$_PAM_SAVED_SNAPSHOT_DIR" ]; then
                empty_rc=0
                _pam_saved_snapshot_is_empty || empty_rc=$?
                case "$empty_rc" in
                    0)
                        _PAM_VERIFY_SAVED="absent"
                        log_info "Legacy PAM sidecar has an empty $_PAM_SAVED_SNAPSHOT_DIR; inferring saved-snapshot=absent (best-effort)."
                        ;;
                    1)
                        _PAM_VERIFY_SAVED="complete"
                        log_info "Legacy PAM sidecar has no saved metadata; inferring saved-snapshot=complete from $_PAM_SAVED_SNAPSHOT_DIR (best-effort)."
                        ;;
                    *)
                        log_error "Could not inspect legacy $_PAM_SAVED_SNAPSHOT_DIR; failing closed."
                        _pam_keep_retry_data
                        return 1
                        ;;
                esac
            else
                _PAM_VERIFY_SAVED="absent"
                log_info "Legacy PAM sidecar has no saved metadata and no $_PAM_SAVED_SNAPSHOT_DIR; inferring saved-snapshot=absent (best-effort)."
            fi
            ;;
    esac
    if ! snapshot="$(_pam_selection_from_sidecar)"; then
        log_error "Could not read the selection sidecar $_PAM_SEL_SIDECAR."
        _pam_keep_retry_data
        return 1
    fi
    if seen="$(_pam_selection_seen_from_sidecar)"; then
        restore_seen=1
    fi
    current="$(_pam_read_selection)" || current_rc=$?
    if [ "$current_rc" -ne 0 ]; then
        log_error "Could not read the debconf selection after restore."
        _pam_keep_retry_data
        return 1
    fi
    if [ "$restore_seen" -eq 1 ]; then
        current_seen="$(_pam_read_selection_seen)" || current_seen="UNREADABLE"
    fi
    log_info "Verifying final PAM state before consuming the snapshot..."
    if ! _pam_rollback_complete; then
        _pam_keep_retry_data
        return 1
    fi
    _pam_verify_common_targets_against_snapshot || common_rc=$?
    if [ "$common_rc" -ne 0 ] && [ "$common_rc" -ne 2 ]; then
        _pam_keep_retry_data
        return 1
    fi
    if [ "$_PAM_VERIFY_SAVED" = "complete" ] && ! _pam_saved_snapshot_matches_live; then
        _pam_keep_retry_data
        return 1
    fi
    if ! _pam_selection_equal "$snapshot" "$current" \
        || { [ "$restore_seen" -eq 1 ] && [ "$current_seen" != "$seen" ]; }; then
        log_error "PAM selection restore verification failed: expected '$snapshot' (seen=$seen), got '$current' (seen=$current_seen)."
        _pam_keep_retry_data
        return 1
    fi
    _PAM_FINALIZE_PENDING=1
    _PAM_FINALIZE_SNAPSHOT="$snapshot"
    _PAM_FINALIZE_SEEN="$seen"
    _PAM_FINALIZE_RESTORE_SEEN="$restore_seen"
    _PAM_FINALIZE_SAVED_STATE="$_PAM_VERIFY_SAVED"
    _PAM_FINALIZE_LEGACY="$is_legacy"
    return 0
}

# Deferred-consume finalization for Debian: re-verify the live state against
# the retained snapshot, then consume it. No snapshot pending -> rc 0 no-op.
_pam_finalize_debian_selection() {
    _PAM_FINALIZE_PENDING=0
    _pam_verify_debian_selection_restored || return 1
    [ "$_PAM_FINALIZE_PENDING" = "1" ] || return 0
    if ! _pam_consume_snapshot "$_PAM_FINALIZE_SNAPSHOT" "$_PAM_FINALIZE_SEEN" \
        "$_PAM_FINALIZE_RESTORE_SEEN" "$_PAM_FINALIZE_SAVED_STATE" "$_PAM_FINALIZE_LEGACY"; then
        return 1
    fi
    log_success "Original PAM profile selection restored; snapshot consumed."
    return 0
}

# --- inode-bound, O_NOFOLLOW restore -----------------------------------------
# `sudo tee "$file" < snapshot` follows a symlink swapped in after the snapshot
# and would write to an unexpected target (Phase A P2). Capture dev:inode with
# the snapshot and write through O_WRONLY|O_NOFOLLOW only after fstat confirms
# the same inode; a swapped file is left untouched and reported.
_pam_restore_bytes() { # $1=file, $2=snapshot, $3=dev:inode captured at snapshot
    local rc=0
    sudo python3 - "$1" "$2" "$3" << 'PY' || rc=$?
import os
import sys

path, snapshot, want = sys.argv[1:4]
fd = os.open(path, os.O_WRONLY | os.O_NOFOLLOW)
try:
    st = os.fstat(fd)
    if "%d:%d" % (st.st_dev, st.st_ino) != want:
        sys.stderr.write("restore: inode changed; refusing to write\n")
        sys.exit(2)
    with open(snapshot, "rb") as handle:
        data = handle.read()
    os.ftruncate(fd, 0)
    os.lseek(fd, 0, os.SEEK_SET)
    view = memoryview(data)
    while view:
        written = os.write(fd, view)
        view = view[written:]
    os.fsync(fd)
finally:
    os.close(fd)
PY
    return "$rc"
}

# --- ONE strip routine for common-* AND sudo ---------------------------------
# Phase A P2: the sudo half used a second, ERE-based matcher that silently
# mis-handled continuation lines. Both halves now use _PAM_AWK_PARSER and its
# exact physical line numbers. One `sed -i -e ...` call per file (PAM-2/8).
#
# T2 (byte-exact non-fp preservation) is no longer a tautology: the snapshot is
# taken FIRST, the R line numbers come from parsing THAT snapshot, and the live
# file is byte-compared with the snapshot (and re-parsed) BEFORE sed. After sed,
# the live bytes must equal "snapshot minus exactly the R lines"; any mutation
# (including an injected extra deletion) restores the original bytes via the
# inode-bound writer and fails closed.
# $1=file $2=scope(common|sudo) $3=filetag $4=label $5=no-op-sed-when-no-fp
_pam_strip_fp_lines() {
    local file="$1" scope="$2" tag="$3" label="$4" noop_sed="${5:-0}"
    local records="" original="" expected="" actual="" live_snap="" live_records=""
    local kind start count rc=0 is_link=0 strip_devino="" pre_probe=""
    local model_work="" model_pre="" model_post="" planned_records="" canonical=""
    local -a sed_args=() sed_expr=()
    _PAM_STRIP_HAD_FP=0
    records="$(_pam_tmp_file)" || {
        log_error "Could not allocate a PAM parse buffer; refusing to strip $label."
        return 1
    }
    original="$(_pam_tmp_file)" || original=""
    if [ -z "$original" ]; then
        log_error "Could not allocate the PAM snapshot buffer; refusing to strip $label."
        rm -f -- "$records"
        return 1
    fi
    # Snapshot FIRST: the deletion line numbers must come from these bytes.
    # shellcheck disable=SC2024 # caller-owned buffer, not a root-owned redirect
    if ! sudo cat -- "$file" > "$original" 2> /dev/null; then
        log_error "Could not snapshot $label before stripping; refusing to continue."
        rm -f -- "$records" "$original"
        return 1
    fi
    # Keep the historical `stat -c %d:%i` probe after the snapshot: the T2
    # fault-injection seam mutates the live file at exactly this point, and the
    # byte-compare below must reject that drift. The txn's own dev:ino evidence
    # uses os.stat so snapshotting itself NEVER triggers the seam.
    strip_devino="$(sudo stat -c '%d:%i' -- "$file" 2> /dev/null)" || {
        log_error "Could not stat $label after snapshotting; refusing to continue."
        rm -f -- "$records" "$original"
        return 1
    }
    [ -n "$strip_devino" ] || {
        log_error "Could not stat $label after snapshotting; refusing to continue."
        rm -f -- "$records" "$original"
        return 1
    }
    _pam_parse_file "$original" "$records" "$scope" "$tag" \
        "$([ "$scope" = sudo ] && printf '%s' "$_PAM_FP_SUDO_LINE")" || rc=$?
    case "$rc" in
        0) ;;
        3)
            log_error "Uncertain PAM rule syntax in $label (snapshot); refusing to strip fingerprint modules."
            rm -f -- "$records" "$original"
            return 1
            ;;
        *)
            log_error "Could not parse the $label snapshot; refusing to strip fingerprint modules."
            rm -f -- "$records" "$original"
            return 1
            ;;
    esac
    if ! _pam_records_have_fp "$records"; then
        if [ "$noop_sed" = "1" ]; then
            # Preserve PAM-2's one-delete + one-insert sed budget even when no
            # stale fp rule exists: a line number past EOF deletes nothing.
            sudo sed -i -e '/^$/!b' "$file" || {
                log_error "Could not run the no-op strip sed on $label."
                rm -f -- "$records" "$original"
                return 1
            }
        fi
        rm -f -- "$records" "$original"
        return 0
    fi
    _PAM_STRIP_HAD_FP=1
    _pam_common_path_is_link "$file" || is_link=$?
    if [ "$is_link" -eq 2 ] || [ "$is_link" -eq 0 ]; then
        log_error "Refusing to sed $label (symlink or probe error); original bytes are rollback-tracked and the file must be edited manually."
        rm -f -- "$records" "$original"
        return 1
    fi
    expected="$(_pam_tmp_file)" || expected=""
    actual="$(_pam_tmp_file)" || actual=""
    live_snap="$(_pam_tmp_file)" || live_snap=""
    live_records="$(_pam_tmp_file)" || live_records=""
    if [ -z "$expected" ] || [ -z "$actual" ] || [ -z "$live_snap" ] || [ -z "$live_records" ]; then
        log_error "Could not allocate PAM byte-preservation buffers for $label; refusing to strip."
        rm -f -- "$records" "$original" "$expected" "$actual" "$live_snap" "$live_records"
        return 1
    fi
    # Drift guard BEFORE sed: parse→snapshot is only meaningful if the live
    # bytes are still exactly the snapshot the R line numbers came from.
    # shellcheck disable=SC2024 # caller-owned buffer, not a root-owned redirect
    if ! sudo cat -- "$file" > "$live_snap" 2> /dev/null || ! cmp -s "$original" "$live_snap"; then
        log_error "$label changed between PAM parse and snapshot; authentication control flow unverified, refusing to strip."
        rm -f -- "$records" "$original" "$expected" "$actual" "$live_snap" "$live_records"
        return 1
    fi
    # Metadata authority for the post-mutation ownership fallback: probed
    # before sed, so an external chmod/chown in the mutation window cannot be
    # relabelled as our write. (Uses no `stat -c %d:%i`, so it never trips the
    # T2 byte-drift seam.)
    pre_probe="$(_pam_probe_common_target "$file")" || {
        log_error "Could not probe $label before stripping; refusing to mutate it."
        rm -f -- "$records" "$original" "$expected" "$actual" "$live_snap" "$live_records"
        return 1
    }
    rc=0
    _pam_parse_file "$file" "$live_records" "$scope" "$tag" \
        "$([ "$scope" = sudo ] && printf '%s' "$_PAM_FP_SUDO_LINE")" || rc=$?
    if [ "$rc" -ne 0 ] || ! cmp -s "$records" "$live_records"; then
        log_error "$label parse drifted from its snapshot; refusing to strip."
        rm -f -- "$records" "$original" "$expected" "$actual" "$live_snap" "$live_records"
        return 1
    fi
    # Build the expected bytes from the SNAPSHOT's exact physical line numbers,
    # using the SAME sed expressions as the real mutation. awk would append a
    # trailing newline to a file that had none and create a false T2 failure.
    sed_args=(-i)
    sed_expr=()
    while IFS=$'\t' read -r kind start count _ _; do
        [ "$kind" = "R" ] || continue
        if [ "$count" = "1" ]; then
            sed_args+=(-e "${start}d")
            sed_expr+=(-e "${start}d")
        else
            sed_args+=(-e "${start},$((start + count - 1))d")
            sed_expr+=(-e "${start},$((start + count - 1))d")
        fi
    done < "$records"
    sed "${sed_expr[@]}" "$original" > "$expected" || {
        log_error "Could not build the expected non-fingerprint bytes for $label."
        rm -f -- "$records" "$original" "$expected" "$actual" "$live_snap" "$live_records"
        return 1
    }
    # Finding #1: prove the PLANNED bytes are a safe transformation BEFORE
    # touching the live file. The awk parser only supplies raw facts; the
    # Python model checks per-group handler stacks, include expansion and jump
    # targets. A bad plan leaves zero sed mutations.
    model_work="$(_pam_model_workdir)" || {
        log_error "Could not allocate the PAM stack model buffer for $label."
        rm -f -- "$records" "$original" "$expected" "$actual" "$live_snap" "$live_records"
        return 1
    }
    model_pre="$model_work/pre.manifest"
    model_post="$model_work/post.manifest"
    planned_records="$model_work/planned.records"
    if [ "$scope" = sudo ]; then canonical="$_PAM_FP_SUDO_LINE"; fi
    if ! _pam_model_manifest "$model_work" "$model_pre" "$records|$tag" \
        || ! _pam_parse_file "$expected" "$planned_records" "$scope" "$tag" "$canonical" \
        || ! _pam_model_manifest "$model_work" "$model_post" "$planned_records|$tag"; then
        log_error "Could not model the planned PAM transformation for $label; refusing to strip."
        rm -rf -- "$model_work"
        rm -f -- "$records" "$original" "$expected" "$actual" "$live_snap" "$live_records"
        return 1
    fi
    if ! _pam_model_prove "$model_pre" "$model_post" "$label"; then
        rm -rf -- "$model_work"
        rm -f -- "$records" "$original" "$expected" "$actual" "$live_snap" "$live_records"
        return 1
    fi
    if ! sudo sed "${sed_args[@]}" "$file"; then
        log_error "Could not strip fingerprint modules from $label; the operation rollback handler will restore this invocation's pre-mutation state."
        rm -rf -- "$model_work"
        rm -f -- "$records" "$original" "$expected" "$actual" "$live_snap" "$live_records"
        return 1
    fi
    # R23-04: bind ownership to CALLER-OWNED expected bytes plus the live
    # dev:ino at the moment of the write, never to a later arbitrary re-read.
    # A corrupted sed (extra DELETIONS) is still our write and stays owned, but
    # only when the live bytes are a deletion-only subsequence of the expected
    # bytes and metadata is unchanged; any added/changed line marks the write
    # FAILED instead of claiming arbitrary live bytes as ours.
    if sudo cmp -s -- "$expected" "$file"; then
        _pam_txn_observe_between "$tag" "$expected" "$file" \
            || log_warn "Could not record the post-strip expected bytes of $label in the operation transaction."
    else
        _pam_txn_observe "$tag" "$expected" "$file" "$pre_probe" \
            || log_warn "Could not record a deletion-only post-strip ownership record for $label in the operation transaction."
    fi
    rc=0
    _pam_parse_file "$file" "$records" "$scope" "$tag" \
        "$([ "$scope" = sudo ] && printf '%s' "$_PAM_FP_SUDO_LINE")" || rc=$?
    if [ "$rc" -ne 0 ] || _pam_records_have_fp "$records"; then
        log_error "Post-strip parse of $label is uncertain or still has an active fingerprint module; the operation rollback handler restores this invocation's pre-mutation bytes."
        rm -rf -- "$model_work"
        rm -f -- "$records" "$original" "$expected" "$actual" "$live_snap" "$live_records"
        return 1
    fi
    if ! _pam_model_manifest "$model_work" "$model_post" "$records|$tag" \
        || ! _pam_model_prove "$model_pre" "$model_post" "$label (live)"; then
        log_error "Post-strip PAM stack model verification failed for $label; the operation rollback handler restores this invocation's pre-mutation bytes."
        rm -rf -- "$model_work"
        rm -f -- "$records" "$original" "$expected" "$actual" "$live_snap" "$live_records"
        return 1
    fi
    # shellcheck disable=SC2024 # caller-owned buffer, not a root-owned redirect
    if ! sudo cat -- "$file" > "$actual" 2> /dev/null || ! cmp -s "$expected" "$actual"; then
        log_error "Non-fingerprint PAM bytes changed while stripping $label; the operation rollback handler restores this invocation's pre-mutation bytes."
        rm -rf -- "$model_work"
        rm -f -- "$records" "$original" "$expected" "$actual" "$live_snap" "$live_records"
        return 1
    fi
    rm -rf -- "$model_work"
    rm -f -- "$records" "$original" "$expected" "$actual" "$live_snap" "$live_records"
    log_info "Removed fingerprint module line(s) from $label; original bytes are tracked for rollback and non-fp bytes verified byte-identical."
    return 0
}

# Debian common-* wrapper: no sed at all when there is nothing to strip.
_pam_strip_fprintd_from_common_files() {
    local base file exists=0
    for base in "${_PAM_COMMON_BASES[@]}"; do
        file="$_PAM_DIR/$base"
        exists=0
        _pam_common_path_exists "$file" || exists=$?
        case "$exists" in
            2)
                log_error "Could not probe $file while stripping; failing closed."
                return 1
                ;;
            1) continue ;;
        esac
        _pam_strip_fp_lines "$file" common "$base" "$file" 0 || return $?
    done
    return 0
}

# Post-insert sudo assertion (all distros, not just Debian): re-parse through
# the SAME parser to prove no stale fp module survived the one delete sed, and
# model the sudo/auth stack so an unresolved include/substack topology is never
# silently claimed safe. The canonical project line must appear EXACTLY once
# (PAM-90/97): "already configured" is not an excuse to skip verification.
_pam_verify_sudo_no_fp() { # $1=sudo PAM file
    local file="$1" records rc=0 work="" manifest="" desc="" count="" raw=""
    local argsfp_note=""
    records="$(_pam_tmp_file)" || return 1
    raw="$(_pam_tmp_file)" || {
        rm -f -- "$records"
        return 1
    }
    _pam_parse_file "$file" "$records" sudo sudo "$_PAM_FP_SUDO_LINE" || rc=$?
    if [ "$rc" -ne 0 ] || _pam_records_have_fp "$records"; then
        log_error "Post-install verification failed: an active fingerprint module remains in $file (or its syntax is uncertain); refusing to claim fingerprint authentication."
        rm -f -- "$records" "$raw"
        return 1
    fi
    # A2-4/PAM-EX3: never count through the CALLER's privilege. The live sudo
    # file may be root:0600, so materialise the very bytes the parser just read
    # via sudo into a caller-owned buffer and count there. A read/count error
    # is a postcondition failure, NOT a zero-count "no canonical line".
    # shellcheck disable=SC2024 # caller-owned buffer, not a root-owned redirect
    if ! sudo cat -- "$file" > "$raw" 2> /dev/null; then
        log_error "Post-install verification failed: could not read $file through sudo; refusing to claim fingerprint authentication."
        rm -f -- "$records" "$raw"
        return 1
    fi
    # grep -c exits 1 for ZERO matches (a legitimate count of "0"), so the rc
    # alone cannot distinguish that from a read error: validate the COUNT.
    if ! count="$(grep -cFx -- "$_PAM_FP_SUDO_LINE" "$raw" 2> /dev/null)"; then
        [ "$count" = "0" ] || count=""
    fi
    case "$count" in
        '' | *[!0-9]*)
            log_error "Post-install verification failed: could not count the canonical sudo fingerprint line in $file; refusing to claim fingerprint authentication."
            rm -f -- "$records" "$raw"
            return 1
            ;;
        *) : ;; # numeric count (0 is valid; the ==1 assertion is below)
    esac
    rm -f -- "$raw"
    if [ "$count" != "1" ]; then
        # Phase C/#3: name an argsfp mismatch when a pam_fprintd.so rule is
        # still present but its arguments differ from the canonical vector.
        argsfp_note="$(awk -F '\t' '$1 == "V2" && $4 == "pam_fprintd.so" && $9 != "1" {
            printf " (a pam_fprintd.so rule with argsfp %s is present)", $10
        }' "$records" 2> /dev/null)"
        log_error "Post-install verification failed: the canonical sudo fingerprint line appears $count times in $file (expected exactly 1)$argsfp_note; refusing to claim fingerprint authentication."
        rm -f -- "$records"
        return 1
    fi
    work="$(_pam_model_workdir)" || {
        log_error "Could not allocate the sudo PAM stack model buffer; refusing to claim success."
        rm -f -- "$records"
        return 1
    }
    manifest="$work/manifest"
    desc="$work/descriptors"
    if ! _pam_model_manifest "$work" "$manifest" "$records|sudo" \
        || ! _pam_model_descriptors "$manifest" "$desc"; then
        log_error "Post-install verification failed: unsupported sudo PAM stack topology in $file."
        rm -rf -- "$work"
        rm -f -- "$records"
        return 1
    fi
    rm -rf -- "$work"
    rm -f -- "$records"
    log_info "Verified sudo PAM has no stale fingerprint module, exactly the canonical project line, and a modelable stack."
    return 0
}

# Finding #1 / PAM-96: ONE preflight for the WHOLE sudo transformation
# (stale-fp strip + canonical insert), before any live sed or backup. The
# caller only chooses the distro anchor; every safety decision is here.
# $1=anchor regex (sed address form, no slashes); $2=human label.
_pam_sudo_plan_and_verify() {
    local anchor="$1" label="$2"
    local file="$_PAM_SUDO_PATH" canonical="$_PAM_FP_SUDO_LINE"
    local original="" stripped="" planned="" records="" live_records="" planned_records=""
    local work="" pre_manifest="" post_manifest="" live_manifest="" local_pre=""
    local rc=0 count=0 has_fp=0 needs_mutation=1 kind start count_sed
    local preplanned=0 plan_version="" version_sha="" captured_sha=""
    local -a sed_args=() sed_expr=()

    if [ ! -f "$file" ]; then
        log_warn "$file not found; sudo fingerprint not configured."
        return 0
    fi
    original="$(_pam_tmp_file)" || return 1
    stripped="$(_pam_tmp_file)" || {
        rm -f -- "$original"
        return 1
    }
    planned="$(_pam_tmp_file)" || {
        rm -f -- "$original" "$stripped"
        return 1
    }
    records="$(_pam_tmp_file)" || {
        rm -f -- "$original" "$stripped" "$planned"
        return 1
    }
    live_records="$(_pam_tmp_file)" || {
        rm -f -- "$original" "$stripped" "$planned" "$records"
        return 1
    }
    work="$(_pam_model_workdir)" || {
        log_error "Could not allocate the sudo PAM model buffer; refusing to modify $file."
        rm -f -- "$original" "$stripped" "$planned" "$records" "$live_records"
        return 1
    }
    pre_manifest="$work/pre.manifest"
    post_manifest="$work/post.manifest"
    live_manifest="$work/live.manifest"
    planned_records="$work/planned.records"

    # Re-review #20 finding #2: the Debian global preflight already proved the
    # strip+insert from the PRE-MUTATION affected manifest.  Consume that exact
    # plan and manifest instead of re-planning against common-* files that our
    # direct strip has already changed; a drift guard rejects a stale plan.
    if [ -n "$_PAM_GRAPH_WORK" ] && [ -f "$_PAM_GRAPH_WORK/sudo.planned" ]; then
        preplanned=1
        # shellcheck disable=SC2024 # caller-owned buffer, not a root-owned redirect
        if ! sudo cat -- "$file" > "$live_records" 2> /dev/null \
            || ! cmp -s "$_PAM_GRAPH_WORK/sudo.original" "$live_records"; then
            log_error "$file changed after the global PAM proof; refusing to publish a stale sudo plan."
            rm -rf -- "$work"
            rm -f -- "$original" "$stripped" "$planned" "$records" "$live_records"
            return 1
        fi
        cp -- "$_PAM_GRAPH_WORK/sudo.original" "$original" || return 1
        cp -- "$_PAM_GRAPH_WORK/sudo.planned" "$planned" || return 1
        cp -- "$_PAM_GRAPH_WORK/pre.rec.sudo" "$records" || return 1
        cp -- "$_PAM_GRAPH_WORK/post.rec.sudo" "$planned_records" || return 1
        pre_manifest="$_PAM_GRAPH_WORK/pre.manifest"
        post_manifest="$_PAM_GRAPH_WORK/post.manifest"
        needs_mutation="$(cat -- "$_PAM_GRAPH_WORK/sudo.needs-mutation")" || return 1
        count="$(grep -cFx -- "$canonical" "$original" 2> /dev/null || true)"
        [ -n "$count" ] || count=0
        sed_args=(-i)
        sed_expr=()
        while IFS=$'\t' read -r kind start count_sed _ _; do
            [ "$kind" = "R" ] || continue
            has_fp=1
            if [ "$count_sed" = "1" ]; then
                sed_args+=(-e "${start}d")
                sed_expr+=(-e "${start}d")
            else
                sed_args+=(-e "${start},$((start + count_sed - 1))d")
                sed_expr+=(-e "${start},$((start + count_sed - 1))d")
            fi
        done < "$records"
    fi

    if [ "$preplanned" -eq 0 ]; then
        # shellcheck disable=SC2024 # caller-owned buffer, not a root-owned redirect
        if ! sudo cat -- "$file" > "$original" 2> /dev/null; then
            log_error "Could not snapshot $file before the sudo transformation; failing closed."
            rm -rf -- "$work"
            rm -f -- "$original" "$stripped" "$planned" "$records" "$live_records"
            return 1
        fi
        _pam_parse_file "$original" "$records" sudo sudo "$canonical" || rc=$?
        if [ "$rc" -ne 0 ]; then
            log_error "Uncertain PAM rule syntax in $file (unreadable or uncertain); refusing to modify it."
            rm -rf -- "$work"
            rm -f -- "$original" "$stripped" "$planned" "$records" "$live_records"
            return 1
        fi
        count="$(grep -cFx -- "$canonical" "$original" 2> /dev/null || true)"
        [ -n "$count" ] || count=0
        if [ "$count" -gt 1 ]; then
            log_error "Refusing to modify $file: the canonical sudo rule appears $count times (expected at most one)."
            rm -rf -- "$work"
            rm -f -- "$original" "$stripped" "$planned" "$records" "$live_records"
            return 1
        fi

        # Plan the FULL transformation in caller-owned buffers. No live write yet.
        sed_args=(-i)
        sed_expr=()
        while IFS=$'\t' read -r kind start count_sed _ _; do
            [ "$kind" = "R" ] || continue
            has_fp=1
            if [ "$count_sed" = "1" ]; then
                sed_args+=(-e "${start}d")
                sed_expr+=(-e "${start}d")
            else
                sed_args+=(-e "${start},$((start + count_sed - 1))d")
                sed_expr+=(-e "${start},$((start + count_sed - 1))d")
            fi
        done < "$records"
        if [ "$count" -eq 1 ]; then
            log_info "pam_fprintd already configured in $file."
        fi
        if [ "$count" -eq 1 ] && [ "$has_fp" -eq 1 ]; then
            # PAM-90/97: a canonical line must NOT mask a second, real fp module.
            log_error "Post-install verification failed: an active fingerprint module remains in $file (canonical line cannot mask a stale rule); refusing to claim fingerprint authentication."
            rm -rf -- "$work"
            rm -f -- "$original" "$stripped" "$planned" "$records" "$live_records"
            return 1
        fi
        if [ "$count" -eq 1 ] && [ "$has_fp" -eq 0 ]; then
            # Already configured (PAM-90/97): still model the live stack and prove
            # no additional stale fp rule survived; no insertion or sed is needed.
            needs_mutation=0
            cp -- "$original" "$planned" || {
                log_error "Could not stage the unchanged sudo plan."
                rm -rf -- "$work"
                rm -f -- "$original" "$stripped" "$planned" "$records" "$live_records"
                return 1
            }
        else
            # The anchor is a sed BRE address (callers pass `[[:space:]]\+`),
            # so the probe MUST use BRE too: grep -E would read `\+` as a
            # literal '+' and reject every non-Debian system-auth stack.
            if ! grep -q -- "$anchor" "$original"; then
                log_error "Refusing to modify $file: the sudo '$label' anchor is missing (fail closed)."
                rm -rf -- "$work"
                rm -f -- "$original" "$stripped" "$planned" "$records" "$live_records"
                return 1
            fi
            if [ "${#sed_expr[@]}" -gt 0 ]; then
                sed "${sed_expr[@]}" "$original" > "$stripped" || {
                    log_error "Could not stage the sudo strip plan."
                    rm -rf -- "$work"
                    rm -f -- "$original" "$stripped" "$planned" "$records" "$live_records"
                    return 1
                }
            else
                cp -- "$original" "$stripped" || {
                    log_error "Could not stage the sudo strip plan."
                    rm -rf -- "$work"
                    rm -f -- "$original" "$stripped" "$planned" "$records" "$live_records"
                    return 1
                }
            fi
            sed "0,/$anchor/s//$canonical\n&/" "$stripped" > "$planned" || {
                log_error "Could not stage the sudo insert plan."
                rm -rf -- "$work"
                rm -f -- "$original" "$stripped" "$planned" "$records" "$live_records"
                return 1
            }
        fi
    fi

    # Bind the plan to the EXACT live bytes/metadata we just proved. The
    # publisher re-reads this version immediately before its single commit:
    # any byte, dev:ino, mode, owner or link-target drift then means ZERO
    # writes and a hand-off to the operation rollback handler.
    plan_version="$(_pam_publish_version "$file")" || {
        log_error "Could not capture the live sudo version for the atomic publish of $file; refusing to modify it."
        rm -rf -- "$work"
        rm -f -- "$original" "$stripped" "$planned" "$records" "$live_records"
        return 1
    }
    version_sha="$(sha256sum -- "$original" | awk '{print $1}')" || {
        log_error "Could not checksum the sudo plan source for $file; refusing to modify it."
        rm -rf -- "$work"
        rm -f -- "$original" "$stripped" "$planned" "$records" "$live_records"
        return 1
    }
    IFS=$'\t' read -r _ _ _ _ captured_sha <<< "$plan_version"
    if [ "$version_sha" != "$captured_sha" ]; then
        log_error "$file changed between the sudo snapshot and the atomic-publish version capture; refusing to publish a stale plan."
        rm -rf -- "$work"
        rm -f -- "$original" "$stripped" "$planned" "$records" "$live_records"
        return 1
    fi

    # The preplanned path re-proves the SAME pre-mutation manifests; the local
    # path still builds them here.  No common-* file is consulted in either.
    # The local path must also PARSE the planned bytes into records: the
    # preplanned path copies its records from the Debian global proof, but a
    # non-Debian caller has no such file and the model manifest would otherwise
    # point at a nonexistent record (the old non-Debian fail-closed surprise).
    if [ "$preplanned" -eq 0 ]; then
        rc=0
        _pam_parse_file "$planned" "$planned_records" sudo sudo "$canonical" || rc=$?
        if [ "$rc" -ne 0 ]; then
            log_error "Could not parse the planned sudo PAM file for the model proof."
            rm -rf -- "$work"
            rm -f -- "$original" "$stripped" "$planned" "$records" "$live_records"
            return 1
        fi
    fi
    if [ "$preplanned" -eq 0 ] \
        && { ! _pam_model_manifest "$work" "$pre_manifest" "$records|sudo" \
            || ! _pam_model_manifest "$work" "$post_manifest" "$planned_records|sudo"; }; then
        log_error "sudo strip+insert transformation cannot be proven safe for $file; no sed mutation was performed."
        rm -rf -- "$work"
        rm -f -- "$original" "$stripped" "$planned" "$records" "$live_records"
        return 1
    fi
    # The preplanned path already proved these EXACT pre-mutation manifests in
    # the batched preflight; re-running it here would only move an identical
    # proof to a later (already mutated) point in time.
    if [ "$preplanned" -eq 0 ] \
        && ! _pam_model_prove "$pre_manifest" "$post_manifest" "$file (planned sudo)" "$canonical"; then
        log_error "sudo strip+insert transformation cannot be proven safe for $file; no sed mutation was performed."
        rm -rf -- "$work"
        rm -f -- "$original" "$stripped" "$planned" "$records" "$live_records"
        return 1
    fi
    if ! _pam_verify_sudo_no_fp "$planned" || [ "$(grep -cFx -- "$canonical" "$planned")" != "1" ]; then
        log_error "The planned sudo PAM file does not verify."
        rm -rf -- "$work"
        rm -f -- "$original" "$stripped" "$planned" "$records" "$live_records"
        return 1
    fi

    # Only now may we publish. re-review #20 finding #5: the FULLY PROVEN
    # planned bytes are committed with ONE same-directory atomic replace; no
    # unproven strip-only intermediate is ever visible to a concurrent sudo.
    # A canonical-only file needs_mutation=0 and performs ZERO publications.
    if [ "$needs_mutation" -eq 1 ]; then
        backup_file_manifest_aware "$file" "fingerprint" || {
            log_error "Could not track $file for rollback; refusing to modify it."
            rm -rf -- "$work"
            rm -f -- "$original" "$stripped" "$planned" "$records" "$live_records"
            return 1
        }
        # A non-Debian caller plans locally; publish that proven plan into the
        # txn BEFORE touching the live file (the Debian plan was staged at begin).
        if [ "$preplanned" -eq 0 ] && ! _pam_txn_set_planned sudo "$planned"; then
            log_error "Could not record the proven sudo plan in the operation transaction; refusing to modify $file."
            rm -rf -- "$work"
            rm -f -- "$original" "$stripped" "$planned" "$records" "$live_records"
            return 1
        fi
        if ! _pam_atomic_publish_proven_bytes "$planned" "$file" "$plan_version" "" "" sudo; then
            log_error "Could not publish the proven sudo plan to $file; the operation rollback handler will restore this invocation's pre-mutation state."
            rm -rf -- "$work"
            rm -f -- "$original" "$stripped" "$planned" "$records" "$live_records"
            return 1
        fi
        # R23-04: the publisher itself recorded published.version from its
        # post-mv read-back (live dev:ino + staged sha). NEVER re-observe live
        # here: that would copy a concurrent administrator's bytes into the
        # txn as "our write" if a later verification happens to fail.
    fi
    # Live bytes must be byte-identical to the proven plan (T2).
    # shellcheck disable=SC2024 # caller-owned buffer, not a root-owned redirect
    if ! sudo cat -- "$file" > "$live_records" 2> /dev/null || ! cmp -s "$planned" "$live_records"; then
        log_error "Live sudo PAM bytes differ from the proven plan for $file; the operation rollback handler will restore this invocation's pre-mutation state."
        _pam_txn_note_failed_write sudo || :
        rm -rf -- "$work"
        rm -f -- "$original" "$stripped" "$planned" "$records" "$live_records"
        return 1
    fi
    rc=0
    _pam_parse_file "$file" "$records" sudo sudo "$canonical" || rc=$?
    # The global pre-mutation manifest covers every affected service; the live
    # sudo check is deliberately sudo-only so post-convergence args rewrites in
    # common-* stay governed by T3's explicit allowlist, not by this local proof.
    if [ "$preplanned" -eq 1 ]; then
        # Both sides are sudo-only and built from RECORDS, never from the live
        # common-* files (which the direct strip/convergence already changed).
        local_pre="$work/live.pre.manifest"
        printf '%s\n' "$_PAM_MODEL_SCHEMA" > "$local_pre" || return 1
        printf 'sudo\t%s\n' "$_PAM_GRAPH_WORK/pre.rec.sudo" >> "$local_pre" || return 1
        printf '%s\n' "$_PAM_MODEL_SCHEMA" > "$live_manifest" || return 1
        printf 'sudo\t%s\n' "$records" >> "$live_manifest" || return 1
    else
        local_pre="$pre_manifest"
        _pam_model_manifest "$work" "$live_manifest" "$records|sudo" || return 1
    fi
    if [ "$rc" -ne 0 ] \
        || ! _pam_model_prove "$local_pre" "$live_manifest" "$file (live sudo)" "$canonical" \
        || ! _pam_verify_sudo_no_fp "$file"; then
        log_error "Post-mutation sudo PAM verification failed for $file; the operation rollback handler will restore this invocation's pre-mutation state."
        _pam_txn_note_failed_write sudo || :
        rm -rf -- "$work"
        rm -f -- "$original" "$stripped" "$planned" "$records" "$live_records"
        return 1
    fi
    rm -rf -- "$work"
    rm -f -- "$original" "$stripped" "$planned" "$records" "$live_records"
    log_success "sudo fingerprint PAM configured; strip+insert transformation proven safe and verified byte-exact."
    return 0
}

# Thin wrapper for ALL four mutation-capable distros: plan+prove+atomic publish,
# and on ANY failure route through the single committed operation rollback
# handler. No caller may return without first invoking the handler. NixOS and
# the unimplemented default never reach this wrapper (no mutation at all).
_pam_configure_sudo_checked() { # $1=anchor regex $2=label $3=reason
    local anchor="$1" label="$2" reason="${3:-sudo plan/publish failure}" rc=0
    _pam_sudo_plan_and_verify "$anchor" "$label" || rc=$?
    if [ "$rc" -ne 0 ]; then
        _pam_rollback_operation_txn "$reason" || rc=1
        return "$rc"
    fi
    return 0
}

# Installed-state postcondition (after sudo setup and --package convergence):
# reuse the SAME parser as preflight. The authoritative transformation proof is
# lib/pam_stack_model.py's per-management-group descriptor model (service/group/
# instance-id/control/args/numeric-jump-target, with @include expanded per
# group); the T3 check below is a keyed MULTISET + ordered SUBSEQUENCE of the
# per-group P descriptors emitted by that model (service/group/instance-id/
# control/argsfp/numeric-jump-target), not of the raw awk V records. A removed/
# changed non-fp rule can no longer hide behind another rule with the same
# type:basename, and stale control flow fails the claim. Phase C/#3 adds a
# ZERO-ADDITION gate: any new descriptor must be explicitly allowlisted. Only
# bracket CONTROL `=` whitespace, numeric leading zeroes and continuation
# whitespace are normalised; every module-argument byte is covered by argsfp.
# The sole exception is the BUILT-IN exact-shape argsfp convergence rewrite
# above (pam_unix `nullok.try_first_pass` -> `nullok` after the fprintd profile
# is disabled), which is logged explicitly; any other args/control/path/group/
# order/addition change still fails closed. Mode and debconf selection changes
# remain irrelevant.
_pam_verify_installed_no_fprintd() {
    local scan_rc=0 seq_rc=0
    _pam_common_fp_scan || scan_rc=$?
    if [ "$scan_rc" -ne 0 ] || [ "$_PAM_COMMON_FP_FOUND" -ne 0 ]; then
        log_error "Post-install verification failed: an active pam_fprintd.so module remains in a Debian common-* PAM file (or could not be ruled out); refusing to claim sudo-only fingerprint."
        return 1
    fi
    _pam_nonfp_seq_contains "$_PAM_NONFP_EXPECTED" "$_PAM_NONFP_BASELINE" || seq_rc=$?
    if [ "$seq_rc" -ne 0 ]; then
        case "$_PAM_NONFP_FAILURE_KIND" in
            addition)
                log_error "Post-install verification failed: unexpected convergence addition of a non-fp PAM rule ($_PAM_NONFP_FAILURE_DETAIL); refusing to claim sudo-only fingerprint."
                ;;
            order)
                log_error "Post-install verification failed: non-fp rule order changed during convergence (a baseline PAM rule is no longer an ordered subsequence); refusing to claim sudo-only fingerprint."
                ;;
            *)
                log_error "Post-install verification failed: a non-fprintd PAM rule or a numeric jump endpoint changed during convergence (authentication control flow unverified / stale jump counts); refusing to claim sudo-only fingerprint."
                ;;
        esac
        return 1
    fi
    log_info "Verified no active pam_fprintd.so module remains in Debian common-* PAM files and every non-fp rule + jump endpoint is unchanged (sudo-only fingerprint)."
    return 0
}

# --- Fedora/SUSE first-wins baselines (#55) ---------------------------------
# At configure time the CURRENT distro-tool feature state is captured
# before this project mutates it, into a root-owned 0600 first-wins file
# next to the manifest (published with a hardlink, so a concurrent
# installer can never overwrite the original state — the same pattern as
# the Debian selection sidecar). A capture failure fails closed BEFORE
# any mutation, mirroring the Debian snapshot gate. At uninstall the
# baseline is restored ONLY when the file exists (proof we changed the
# tool state) AND _pam_rollback_complete passes, and is consumed only
# after a successful restore; with no baseline the distro tool is not
# called at all.

_pam_read_baseline_file() { # $1=file -> stdout; caller runs as root, so a
    # plain read works; fall back to sudo cat for an unprivileged caller.
    # Regular-file gate FIRST (the same `[ -f ] && [ ! -L ]` idiom used
    # elsewhere in this repository): a plain cat would follow a symlink to
    # attacker-chosen bytes and would block forever opening a FIFO. A
    # symlink/FIFO/non-regular baseline is a parse failure for every caller
    # (capture-existing check, restore), so they all fail closed/retain.
    if [ ! -f "$1" ] || [ -L "$1" ]; then
        return 1
    fi
    if [ -r "$1" ]; then
        cat -- "$1"
    else
        sudo cat -- "$1"
    fi
}

# Best-effort durability for a published (or validated race-winner)
# baseline, mirroring the manifest writers' dir fsync (lib/backup.sh):
# fsync the file and its parent directory in ONE python3 invocation.
# A failure only warns and never fails the publish: baseline existence in
# the page cache plus the atomic hardlink publish is the mutation-safety
# invariant, so fsync must not gate it. Always returns 0.
_pam_fsync_baseline_file() { # $1=file $2=parent-dir
    if ! sudo python3 -c '# cros-pam-baseline-fsync
import os, sys
fd = os.open(sys.argv[1], os.O_RDONLY|os.O_NONBLOCK)
try:
    os.fsync(fd)
finally:
    os.close(fd)
dfd = os.open(sys.argv[2], os.O_RDONLY)
try:
    os.fsync(dfd)
finally:
    os.close(dfd)' "$1" "$2" 2> /dev/null; then
        log_warn "Could not fsync PAM baseline $1 and its directory; continuing (the published baseline is already visible and the hardlink publish was atomic)."
    fi
    return 0
}

_pam_publish_baseline_file() { # $1=dest $2=content (multiline, no trailing NL) $3=validator-fn
    local dest="$1" content="$2" validator="${3:-}" tmp="" dir=""
    dir="$(dirname "$dest")"
    sudo mkdir -p "$dir" || return 1
    # Unpredictable same-directory temp via mktemp (O_EXCL, mode 0600,
    # root-owned under sudo): the old "${dest}.tmp.$$" name let a planted
    # symlink redirect the following `sudo tee` into a victim file.
    tmp="$(sudo mktemp "${dest}.tmp.XXXXXX")" || {
        log_error "Could not create PAM baseline temp file for $dest"
        return 1
    }
    printf '%s\n' "$content" | sudo tee "$tmp" > /dev/null || {
        log_error "Could not write PAM baseline temp file $tmp"
        sudo rm -f -- "$tmp"
        return 1
    }
    sudo chmod 0600 "$tmp" || {
        log_error "Could not set mode 0600 on PAM baseline temp file $tmp"
        sudo rm -f -- "$tmp"
        return 1
    }
    # WITH -T: a dest that is a symlink to a directory (or a real directory)
    # fails EEXIST here and falls into the validator branch below, instead
    # of plain ln rc0-without-publishing (depositing $tmp INSIDE that dir
    # and reporting a bogus win while $dest stays unpublished).
    if sudo ln -T -- "$tmp" "$dest" 2> /dev/null; then
        sudo rm -f -- "$tmp"
        _pam_fsync_baseline_file "$dest" "$dir"
        return 0
    fi
    sudo rm -f -- "$tmp"
    if [ -e "$dest" ] || [ -L "$dest" ]; then
        # Race lost (EEXIST): first-wins holds ONLY for a baseline the SAME
        # parser/validator the caller uses accepts. An empty/garbage/symlink
        # winner from a non-cooperative writer must fail closed here, before
        # the caller mutates anything (mirrors the Debian sidecar publisher,
        # which validates the race winner before reporting success).
        if [ -n "$validator" ] && "$validator" "$dest" > /dev/null 2>&1; then
            log_info "Another installer published $dest first; keeping the first-wins PAM baseline."
            _pam_fsync_baseline_file "$dest" "$dir"
            return 0
        fi
        log_error "Another installer published $dest first, but it is not a valid PAM baseline; refusing to continue."
        return 1
    fi
    log_error "Could not publish PAM baseline $dest"
    return 1
}

_pam_baseline_field() { # $1=file $2=magic $3=key -> stdout value; rc 1 malformed
    local file="$1" magic="$2" key="$3" content="" first="" line="" value="" found=0
    content="$(_pam_read_baseline_file "$file")" || return 1
    [ -n "$content" ] || return 1
    # First line must be the exact magic marker.
    first="${content%%$'\n'*}"
    [ "$first" = "$magic" ] || return 1
    while IFS= read -r line || [ -n "$line" ]; do
        case "$line" in
            "$key="*)
                # Duplicate key: malformed sidecar, fail closed (the
                # writers only ever emit each key once).
                [ "$found" -eq 0 ] || return 1
                value="${line#"$key="}"
                found=1
                ;;
        esac
    done <<< "$content"
    [ "$found" -eq 1 ] || return 1
    printf '%s\n' "$value"
    return 0
}

_pam_fedora_baseline_profile() { # $1=file -> stdout profile token
    local value=""
    value="$(_pam_baseline_field "$1" "$_PAM_FEDORA_BASELINE_MAGIC" "profile")" || return 1
    _pam_valid_baseline_token "$value" || return 1
    printf '%s\n' "$value"
}

# Baseline profile/feature tokens are anchored plain tokens only: letters,
# digits and _ @ + . / - (custom authselect profiles look like
# "custom/name", the stock one "@system-default"). Empty, leading-dash
# (option injection into `authselect select`), ".." components and any
# other metacharacter are malformed and fail closed.
_pam_valid_baseline_token() {
    # "none" is rejected in ANY case: a hypothetical rc0/no-profile output
    # form must fail closed at capture, never publish a bogus baseline
    # profile. [Nn][Oo][Nn][Ee] covers every casing without a subshell.
    case "${1:-}" in
        "" | [Nn][Oo][Nn][Ee] | -* | *".."* | *[!A-Za-z0-9_@+./-]*) return 1 ;;
    esac
    # A token made ONLY of dots/slashes (".", "/", "./", "//", ...) names
    # no profile/feature either; require at least one other character.
    case "${1:-}" in
        *[!./]*) return 0 ;;
        *) return 1 ;;
    esac
}

_pam_token_list_contains() { # $1=space-separated list $2=token
    local -a _items=()
    local _item=""
    read -r -a _items <<< "${1:-}"
    for _item in "${_items[@]}"; do
        [ "$_item" = "$2" ] && return 0
    done
    return 1
}

_pam_feature_sets_equal() { # $1 $2 = space-separated feature lists (set equality)
    local -a _a=() _b=()
    local _t=""
    read -r -a _a <<< "${1:-}"
    read -r -a _b <<< "${2:-}"
    for _t in "${_a[@]}"; do
        _pam_token_list_contains "${2:-}" "$_t" || return 1
    done
    for _t in "${_b[@]}"; do
        _pam_token_list_contains "${1:-}" "$_t" || return 1
    done
    return 0
}

# Parse the REAL `authselect current` output contract (upstream authselect):
#   Profile ID: <profile>
#   Enabled features:
#     - <feature>
#     - <feature>
# Prints "<profile>\t<space-separated features>" on stdout. rc 1 when the
# tool fails — notably when NO profile is selected, where `authselect
# current` exits non-zero — or when the output does not match that
# contract. Callers treat rc 1 as "cannot capture/restore safely".
_pam_read_authselect_current() {
    local out="" rc=0 profile="" features="" in_features=0 seen_profile=0 line="" trimmed="" rest="" fname=""
    out="$(LC_ALL=C authselect current 2> /dev/null)" || rc=$?
    if [ "$rc" -ne 0 ] || [ -z "$out" ]; then
        return 1
    fi
    while IFS= read -r line || [ -n "$line" ]; do
        trimmed="${line#"${line%%[![:space:]]*}"}"
        case "$trimmed" in
            "Profile ID:"*)
                # Exactly one Profile ID line: a duplicate means the tool
                # output does not match the real contract, so fail closed
                # instead of silently taking the last one.
                [ "$seen_profile" -eq 0 ] || return 1
                seen_profile=1
                rest="${trimmed#*:}"
                rest="${rest#"${rest%%[![:space:]]*}"}"
                read -r profile _ <<< "$rest"
                ;;
            "Enabled features:"*) in_features=1 ;;
            "- "*)
                [ "$in_features" -eq 1 ] || continue
                rest="${trimmed#- }"
                rest="${rest#"${rest%%[![:space:]]*}"}"
                read -r fname _ <<< "$rest"
                [ -n "$fname" ] || return 1
                _pam_valid_baseline_token "$fname" || return 1
                # authselect emits features as a SET: a duplicate `-` line
                # cannot occur in legitimate output, so reject it as
                # malformed instead of silently deduplicating.
                if _pam_token_list_contains "$features" "$fname"; then
                    return 1
                fi
                if [ -z "$features" ]; then
                    features="$fname"
                else
                    features="$features $fname"
                fi
                ;;
            *)
                # Any other non-empty line ends the features section, so a
                # later stray `-` line is never collected as a feature.
                [ -z "$trimmed" ] || in_features=0
                ;;
        esac
    done <<< "$out"
    _pam_valid_baseline_token "$profile" || return 1
    printf '%s\t%s\n' "$profile" "$features"
    return 0
}

_pam_fedora_baseline_features() { # $1=file -> stdout space-separated feature list (may be empty)
    local value="" token="" dup_token=""
    local -a _tokens=() _seen=()
    value="$(_pam_baseline_field "$1" "$_PAM_FEDORA_BASELINE_MAGIC" "features")" || return 1
    read -r -a _tokens <<< "$value"
    for token in "${_tokens[@]}"; do
        _pam_valid_baseline_token "$token" || return 1
        for dup_token in "${_seen[@]}"; do
            [ "$dup_token" != "$token" ] || return 1
        done
        _seen+=("$token")
    done
    printf '%s\n' "$value"
    return 0
}

_pam_suse_baseline_feature() { # $1=file -> stdout enabled|disabled
    local value=""
    value="$(_pam_baseline_field "$1" "$_PAM_SUSE_BASELINE_MAGIC" "fprintd")" || return 1
    case "$value" in
        enabled | disabled) printf '%s\n' "$value" ;;
        *) return 1 ;;
    esac
}

# Whole-baseline validators passed to _pam_publish_baseline_file: the race
# winner is accepted (first-wins) only when the caller's OWN parsers accept
# it. The parsers go through _pam_read_baseline_file, so a symlink/FIFO/
# non-regular winner fails here too.
_pam_fedora_baseline_valid() { # $1=file
    _pam_fedora_baseline_profile "$1" > /dev/null 2>&1 \
        && _pam_fedora_baseline_features "$1" > /dev/null 2>&1
}

# R73-08: SUSE fprintd module-option tokens (printed after `auth:` by
# `pam-config -q --fprintd`): bare words or key=value, key starting with a
# letter, value a plain token, no duplicates. Anything else is
# inconclusive/malformed and fails closed.
_pam_suse_option_token_valid() {
    local tok="${1:-}" key="" val=""
    [ -n "$tok" ] || return 1
    case "$tok" in
        *=*)
            key="${tok%%=*}"
            val="${tok#*=}"
            ;;
        *) key="$tok" ;;
    esac
    case "$key" in
        "" | [!A-Za-z]* | *[!A-Za-z0-9_]*) return 1 ;;
    esac
    if [ "$tok" != "$key" ]; then
        case "$val" in
            "" | -* | *[!A-Za-z0-9_@%+:.,/-]*) return 1 ;;
        esac
    fi
    return 0
}

_pam_suse_options_valid() { # $1=space-separated opts (may be empty)
    local tok="" dup=""
    local -a _toks=() _seen=()
    read -r -a _toks <<< "${1:-}"
    for tok in "${_toks[@]}"; do
        _pam_suse_option_token_valid "$tok" || return 1
        for dup in "${_seen[@]}"; do
            [ "$dup" != "$tok" ] || return 1
        done
        _seen+=("$tok")
    done
    return 0
}

# Canonicalize a token list: single-space joined, printed order preserved.
_pam_suse_options_canonical() {
    local tok="" out=""
    local -a _toks=()
    read -r -a _toks <<< "${1:-}"
    for tok in "${_toks[@]}"; do
        if [ -n "$out" ]; then out="$out $tok"; else out="$tok"; fi
    done
    printf '%s\n' "$out"
}

# The ONLY fprintd option pam-config can replay today (its supported-module
# list exposes --fprintd and --fprintd-debug): anything else is unstorable
# and must fail closed BEFORE any pam-config mutation (capture) or before
# touching pam-config at all (restore).
_pam_suse_option_flag() { # $1=token -> stdout CLI flag; rc 1 unstorable
    case "${1:-}" in
        debug) printf '%s\n' "--fprintd-debug" ;;
        *) return 1 ;;
    esac
}

_pam_suse_options_replayable() { # $1=space-separated opts (may be empty)
    local tok=""
    local -a _toks=()
    read -r -a _toks <<< "${1:-}"
    for tok in "${_toks[@]}"; do
        _pam_suse_option_flag "$tok" > /dev/null || return 1
    done
    return 0
}

# Canonical SUSE state strings are "feature<TAB>opts" (opts may be empty).
# Bare "enabled"/"disabled" (no TAB) parse as empty opts.
_pam_suse_state_feature() { # $1=state -> stdout feature
    printf '%s\n' "${1%%$'\t'*}"
}

_pam_suse_state_options() { # $1=state -> stdout opts (may be empty)
    case "${1:-}" in
        *$'\t'*) printf '%s\n' "${1#*$'\t'}" ;;
        *) printf '\n' ;;
    esac
}

_pam_suse_state_canonical() { # $1=state -> stdout "feature<TAB>opts"
    local feature="" opts=""
    feature="$(_pam_suse_state_feature "${1:-}")"
    opts="$(_pam_suse_state_options "${1:-}")"
    printf '%s\t%s\n' "$feature" "$opts"
}

_pam_suse_baseline_options() { # $1=file -> stdout opts; rc 1 malformed
    # Baseline v2 always carries an `options=` line (empty iff disabled).
    # A v1 file (no options line, written before R73-08) reads as empty
    # opts for compat and is NEVER upgraded in place (first-wins).
    local file="$1" content="" line="" value="" found=0
    content="$(_pam_read_baseline_file "$file")" || return 1
    [ -n "$content" ] || return 1
    while IFS= read -r line || [ -n "$line" ]; do
        case "$line" in
            options=*)
                [ "$found" -eq 0 ] || return 1
                value="${line#options=}"
                found=1
                ;;
        esac
    done <<< "$content"
    [ "$found" -eq 1 ] || {
        printf '\n'
        return 0
    }
    _pam_suse_options_valid "$value" || return 1
    printf '%s\n' "$(_pam_suse_options_canonical "$value")"
}

_pam_suse_baseline_state() { # $1=file -> stdout "feature<TAB>opts"; rc 1 malformed
    local feature="" opts=""
    feature="$(_pam_suse_baseline_feature "$1")" || return 1
    opts="$(_pam_suse_baseline_options "$1")" || return 1
    if [ "$feature" = "disabled" ] && [ -n "$opts" ]; then
        return 1
    fi
    printf '%s\t%s\n' "$feature" "$opts"
}

_pam_suse_baseline_valid() { # $1=file
    local state="" opts=""
    state="$(_pam_suse_baseline_state "$1")" || return 1
    opts="$(_pam_suse_state_options "$state")"
    _pam_suse_options_replayable "$opts"
}

# Read the live pam-config fprintd state -> stdout canonical
# "disabled<TAB>" / "enabled<TAB><opts>"; rc 1 on any inconclusive output.
# Real upstream contract (pam-module.c def_print_module_type): with the
# tool present the query rc is 0 either way; ENABLED prints exactly one
# config line — `auth:` optionally followed by space-separated module
# args, e.g. `auth: debug` — and DISABLED prints NOTHING. Accept ONLY
# those two forms (plus the token grammar above); anything else (extra
# lines, garbage, `auth` without the colon) is inconclusive, fail closed.
_pam_read_suse_fprintd_state() {
    local out="" rc=0 raw_opts="" opts=""
    out="$(pam-config -q --fprintd 2> /dev/null)" || rc=$?
    [ "$rc" -eq 0 ] || return 1
    if [ -z "$out" ]; then
        printf '%s\t\n' "disabled"
        return 0
    fi
    case "$out" in
        *$'\n'*) return 1 ;;
    esac
    if ! printf '%s\n' "$out" | LC_ALL=C grep -Eq '^auth:([[:space:]]+[^[:space:]].*)?$'; then
        return 1
    fi
    raw_opts="${out#auth:}"
    opts="$(_pam_suse_options_canonical "$raw_opts")"
    _pam_suse_options_valid "$opts" || return 1
    printf '%s\t%s\n' "enabled" "$opts"
}

# Capture the CURRENT authselect state (profile + FULL enabled-feature
# list) before this project mutates anything. Sidecar format v2:
#   <magic>
#   profile=<token>
#   features=<space-separated feature tokens, possibly empty>
# When no profile is selected `authselect current` fails and configure
# fails closed here, before any mutation (documented behaviour: without a
# parseable current state there is no baseline to restore to).
_pam_capture_fedora_baseline() {
    local dest="$_PAM_FEDORA_BASELINE" parsed="" profile="" features="" content=""
    if [ -e "$dest" ] || [ -L "$dest" ]; then
        if _pam_fedora_baseline_profile "$dest" > /dev/null 2>&1 \
            && _pam_fedora_baseline_features "$dest" > /dev/null 2>&1; then
            log_info "Keeping the existing Fedora authselect baseline at $dest (first-wins)."
            _pam_fsync_baseline_file "$dest" "$(dirname "$dest")"
            return 0
        fi
        log_error "Existing Fedora authselect baseline $dest is malformed (not a valid PAM baseline); refusing to change authselect state."
        return 1
    fi
    if ! command -v authselect > /dev/null 2>&1; then
        log_error "authselect not found; cannot capture the Fedora PAM baseline, refusing to change authselect state."
        return 1
    fi
    if ! parsed="$(_pam_read_authselect_current)"; then
        log_error "Failed to capture the Fedora authselect baseline ('authselect current' failed or has no parseable profile — e.g. no profile selected); refusing to change authselect state."
        return 1
    fi
    profile="${parsed%%$'\t'*}"
    features="${parsed#*$'\t'}"
    content="$(printf '%s\nprofile=%s\nfeatures=%s' "$_PAM_FEDORA_BASELINE_MAGIC" "$profile" "$features")"
    _pam_publish_baseline_file "$dest" "$content" _pam_fedora_baseline_valid || return 1
    log_info "Captured Fedora authselect baseline (profile=$profile features=${features:-none}) to $dest."
    return 0
}

_pam_capture_suse_baseline() {
    # Format v2 (R73-08): <magic> + fprintd=<enabled|disabled> +
    # options=<space-separated module options, empty iff disabled>.
    local dest="$_PAM_SUSE_BASELINE" feature="" opts="" state="" content=""
    if [ -e "$dest" ] || [ -L "$dest" ]; then
        if _pam_suse_baseline_valid "$dest"; then
            log_info "Keeping the existing SUSE pam-config baseline at $dest (first-wins)."
            _pam_fsync_baseline_file "$dest" "$(dirname "$dest")"
            return 0
        fi
        log_error "Existing SUSE pam-config baseline $dest is malformed (not a valid PAM baseline); refusing to change pam-config state."
        return 1
    fi
    if ! command -v pam-config > /dev/null 2>&1; then
        log_error "pam-config not found; cannot capture the SUSE PAM baseline, refusing to change pam-config state."
        return 1
    fi
    # Strict reader (see _pam_read_suse_fprintd_state): ONLY empty output
    # (disabled) or exactly one `auth:` line (enabled) is a verdict;
    # anything else — including a valid-looking line plus garbage — fails
    # closed here, before any mutation. Options pam-config cannot replay
    # (anything but `debug` today) are likewise unstorable: fail closed
    # BEFORE publishing a baseline or removing anything.
    if ! state="$(_pam_read_suse_fprintd_state)"; then
        log_error "Could not determine the pam-config fprintd state from 'pam-config -q --fprintd' output (expected empty output or a single 'auth:' line); refusing to change pam-config state."
        return 1
    fi
    feature="$(_pam_suse_state_feature "$state")"
    opts="$(_pam_suse_state_options "$state")"
    if ! _pam_suse_options_replayable "$opts"; then
        log_error "SUSE pam-config fprintd options '${opts}' cannot be replayed via supported pam-config options; refusing to change pam-config state."
        return 1
    fi
    content="$(printf '%s\nfprintd=%s\noptions=%s' "$_PAM_SUSE_BASELINE_MAGIC" "$feature" "$opts")"
    _pam_publish_baseline_file "$dest" "$content" _pam_suse_baseline_valid || return 1
    log_info "Captured SUSE pam-config baseline (fprintd=$feature options=${opts:-none}) to $dest."
    return 0
}

# Diff-replay: read the CURRENT profile+features, select the target
# profile ONLY when it differs (a bare select would clobber the feature
# set), then enable every target feature that is missing and disable every
# currently-enabled feature that is not in the target. The result is
# verified by re-reading `authselect current` and comparing profile +
# feature SETS. rc 0=applied+verified, 1=apply/read/select failure,
# 2=verify-read failure, 3=verify mismatch. $3 is the caller's retention
# phrase for logs. Consuming any snapshot stays with the caller (baseline
# wrapper consumes its sidecar; the txn rollback consumes nothing).
_pam_replay_fedora_state() { # $1=profile $2=features $3=retain-phrase
    local profile="${1:-}" features="${2:-}" retain="${3:-keeping state for retry}"
    local parsed="" cur_profile="" cur_features="" feature=""
    local -a _want=() _have=()
    _pam_valid_baseline_token "$profile" || return 1
    if ! command -v authselect > /dev/null 2>&1; then
        log_error "authselect is unavailable; cannot replay the authselect state, $retain."
        return 1
    fi
    if ! parsed="$(_pam_read_authselect_current)"; then
        log_error "Cannot read the current authselect state ('authselect current' failed/unparseable); $retain."
        return 1
    fi
    cur_profile="${parsed%%$'\t'*}"
    cur_features="${parsed#*$'\t'}"
    if [ "$cur_profile" != "$profile" ]; then
        if ! sudo authselect select "$profile" 2> /dev/null; then
            log_error "Failed to restore authselect profile '$profile'; $retain."
            return 1
        fi
        # select resets the feature set to the profile's defaults: re-read
        # before computing the diff, never replay against the stale list.
        if ! parsed="$(_pam_read_authselect_current)"; then
            log_error "Cannot re-read the authselect state after selecting '$profile'; $retain."
            return 1
        fi
        cur_profile="${parsed%%$'\t'*}"
        cur_features="${parsed#*$'\t'}"
        # The select rc0 is not proof: the re-read must show the target
        # profile before ANY enable/disable-feature toggle replays against
        # a profile we did not intend to restore.
        if [ "$cur_profile" != "$profile" ]; then
            log_error "Authselect select did not switch to the baseline profile '$profile' (live profile=$cur_profile); $retain."
            return 1
        fi
    fi
    read -r -a _want <<< "$features"
    read -r -a _have <<< "$cur_features"
    for feature in "${_want[@]}"; do
        if ! _pam_token_list_contains "$cur_features" "$feature"; then
            if ! sudo authselect enable-feature "$feature" 2> /dev/null; then
                log_error "Failed to re-enable authselect feature '$feature'; $retain."
                return 1
            fi
        fi
    done
    for feature in "${_have[@]}"; do
        if ! _pam_token_list_contains "$features" "$feature"; then
            if ! sudo authselect disable-feature "$feature" 2> /dev/null; then
                log_error "Failed to disable authselect feature '$feature' (not in the target set); $retain."
                return 1
            fi
        fi
    done
    if ! sudo authselect apply-changes 2> /dev/null; then
        log_error "authselect apply-changes failed while restoring the state; $retain."
        return 1
    fi
    # Verification re-read: live profile + feature set must equal the
    # target before any caller may consume its snapshot.
    if ! parsed="$(_pam_read_authselect_current)"; then
        log_error "Cannot verify the restored authselect state ('authselect current' failed after apply-changes); $retain."
        return 2
    fi
    cur_profile="${parsed%%$'\t'*}"
    cur_features="${parsed#*$'\t'}"
    if [ "$cur_profile" != "$profile" ] || ! _pam_feature_sets_equal "$features" "$cur_features"; then
        log_error "Authselect restore verification failed (live profile=$cur_profile features=${cur_features:-none}, target profile=$profile features=${features:-none}); $retain."
        return 3
    fi
    return 0
}

_pam_restore_fedora_baseline() { # $1=consume (default 1; 0 = retain snapshot for deferred consume)
    local consume="${1:-1}"
    local dest="$_PAM_FEDORA_BASELINE" probe_rc=0 profile="" features="" rc=0
    if [ ! -e "$dest" ] && [ ! -L "$dest" ]; then
        log_info "No Fedora authselect baseline snapshot at $dest; leaving authselect configuration untouched (this project recorded no authselect change)."
        return 0
    fi
    _pam_rollback_complete || probe_rc=$?
    if [ "$probe_rc" -ne 0 ]; then
        log_error "Rollback is incomplete (rc=$probe_rc); refusing to restore the Fedora authselect baseline and keeping it for retry."
        return "$probe_rc"
    fi
    profile="$(_pam_fedora_baseline_profile "$dest")" || {
        log_error "Fedora authselect baseline $dest is malformed; refusing to touch authselect and keeping it for manual recovery."
        return 1
    }
    features="$(_pam_fedora_baseline_features "$dest")" || {
        log_error "Fedora authselect baseline $dest is malformed; refusing to touch authselect and keeping it for manual recovery."
        return 1
    }
    if ! command -v authselect > /dev/null 2>&1; then
        log_error "authselect is unavailable; cannot restore the Fedora baseline, keeping $dest for retry."
        return 1
    fi
    _pam_replay_fedora_state "$profile" "$features" "keeping $dest for retry" || rc=$?
    [ "$rc" -eq 0 ] || return 1
    # Deferred consume (R73-05b): state is replayed and verified by the replay
    # helper, but the baseline stays until the caller finalizes.
    if [ "$consume" != "1" ]; then
        log_info "Restored Fedora authselect baseline (profile=$profile features=${features:-none}); snapshot $dest retained for deferred consume."
        return 0
    fi
    _pam_consume_fedora_baseline "$dest" || return 1
    log_info "Restored Fedora authselect baseline (profile=$profile features=${features:-none})."
    return 0
}

_pam_consume_fedora_baseline() { # $1=baseline path
    local dest="$1" rc=0
    sudo rm -f -- "$dest" || rc=$?
    if [ "$rc" -ne 0 ] || [ -e "$dest" ] || [ -L "$dest" ]; then
        log_error "Could not consume the Fedora authselect baseline $dest; keeping it for retry."
        return 1
    fi
    return 0
}

# Verify-only counterpart of the Fedora baseline restore: NO mutating tool
# call — re-read `authselect current` and prove profile + feature SETS still
# equal the retained baseline. rc 0 = verified (or no baseline pending);
# otherwise rc 1 (2 = rollback probe untrustworthy), baseline retained. On
# verified-pending, _PAM_FINALIZE_PROFILE/_FEATURES hold the baseline values.
_pam_verify_fedora_baseline_restored() {
    local dest="$_PAM_FEDORA_BASELINE" probe_rc=0 profile="" features="" parsed="" cur_profile="" cur_features=""
    _PAM_FINALIZE_PENDING=0
    _PAM_FINALIZE_PROFILE=""
    _PAM_FINALIZE_FEATURES=""
    if [ ! -e "$dest" ] && [ ! -L "$dest" ]; then
        log_info "No Fedora authselect baseline snapshot at $dest; nothing to verify."
        return 0
    fi
    _pam_rollback_complete || probe_rc=$?
    if [ "$probe_rc" -ne 0 ]; then
        log_error "Rollback is incomplete (rc=$probe_rc); refusing to verify the Fedora authselect baseline and keeping it for retry."
        return "$probe_rc"
    fi
    profile="$(_pam_fedora_baseline_profile "$dest")" || {
        log_error "Fedora authselect baseline $dest is malformed; refusing to verify the restored state and keeping it for manual recovery."
        return 1
    }
    features="$(_pam_fedora_baseline_features "$dest")" || {
        log_error "Fedora authselect baseline $dest is malformed; refusing to verify the restored state and keeping it for manual recovery."
        return 1
    }
    if ! command -v authselect > /dev/null 2>&1; then
        log_error "authselect is unavailable; cannot verify the restored Fedora baseline, keeping $dest for retry."
        return 1
    fi
    if ! parsed="$(_pam_read_authselect_current)"; then
        log_error "Cannot verify the restored Fedora authselect state ('authselect current' failed/unparseable); keeping $dest for retry."
        return 1
    fi
    cur_profile="${parsed%%$'\t'*}"
    cur_features="${parsed#*$'\t'}"
    if [ "$cur_profile" != "$profile" ] || ! _pam_feature_sets_equal "$features" "$cur_features"; then
        log_error "Authselect restore verification failed (live profile=$cur_profile features=${cur_features:-none}, target profile=$profile features=${features:-none}); keeping $dest for retry."
        return 1
    fi
    _PAM_FINALIZE_PENDING=1
    _PAM_FINALIZE_PROFILE="$profile"
    _PAM_FINALIZE_FEATURES="$features"
    return 0
}

# Deferred-consume finalization for Fedora: re-verify, then consume. No
# baseline pending -> rc 0 no-op.
_pam_finalize_fedora_baseline() {
    local dest="$_PAM_FEDORA_BASELINE" rc=0
    _PAM_FINALIZE_PENDING=0
    _pam_verify_fedora_baseline_restored || rc=$?
    [ "$rc" -eq 0 ] || return "$rc"
    [ "$_PAM_FINALIZE_PENDING" = "1" ] || return 0
    _pam_consume_fedora_baseline "$dest" || return 1
    log_info "Restored Fedora authselect baseline (profile=$_PAM_FINALIZE_PROFILE features=${_PAM_FINALIZE_FEATURES:-none})."
    return 0
}

# Replay one canonical SUSE state (feature + exact opts) through pam-config
# and verify by re-querying. rc 0 = applied+verified, 1 = apply failed (or
# bad/unreplayable input, before any tool call), 2 = verify inconclusive,
# 3 = verify mismatch. On rc 3 _PAM_SUSE_REPLAY_LIVE holds the canonical
# live state for the caller's log. Shared by the uninstall baseline restore
# and the per-invocation txn rollback (R73-07); neither consumes anything
# here — consumption/retention stays with the caller.
_PAM_SUSE_REPLAY_LIVE=""
_pam_replay_suse_state() { # $1=feature $2=opts
    local feature="${1:-}" opts="${2:-}" tok="" flag="" current="" rc=0
    local -a _flags=() _toks=()
    _PAM_SUSE_REPLAY_LIVE=""
    case "$feature" in
        enabled | disabled) ;;
        *) return 1 ;;
    esac
    read -r -a _toks <<< "$opts"
    for tok in "${_toks[@]}"; do
        flag="$(_pam_suse_option_flag "$tok")" || return 1
        _flags+=("$flag")
    done
    if ! command -v pam-config > /dev/null 2>&1; then
        log_error "pam-config is unavailable; cannot replay the SUSE pam-config state."
        return 1
    fi
    if [ "$feature" = "enabled" ]; then
        if ! sudo pam-config -a --fprintd "${_flags[@]}" 2> /dev/null; then
            return 1
        fi
    else
        if ! sudo pam-config -d --fprintd 2> /dev/null; then
            return 1
        fi
    fi
    # Verify-before-consume (mirrors the Fedora restore): the -a/-d rc0 is
    # not proof the tool applied the change. Re-query through the SAME
    # strict parser capture uses and compare feature AND options exactly;
    # a mismatch or an inconclusive query retains the caller's snapshot.
    if ! current="$(_pam_read_suse_fprintd_state)"; then
        return 2
    fi
    current="$(_pam_suse_state_canonical "$current")"
    _PAM_SUSE_REPLAY_LIVE="$current"
    if [ "$(_pam_suse_state_feature "$current")" != "$feature" ] \
        || [ "$(_pam_suse_state_options "$current")" != "$opts" ]; then
        return 3
    fi
    return 0
}

_pam_restore_suse_baseline() { # $1=consume (default 1; 0 = retain snapshot for deferred consume)
    local consume="${1:-1}"
    local dest="$_PAM_SUSE_BASELINE" probe_rc=0 feature="" opts="" state="" rc=0
    if [ ! -e "$dest" ] && [ ! -L "$dest" ]; then
        log_info "No SUSE pam-config baseline snapshot at $dest; leaving pam-config configuration untouched (this project recorded no pam-config change)."
        return 0
    fi
    _pam_rollback_complete || probe_rc=$?
    if [ "$probe_rc" -ne 0 ]; then
        log_error "Rollback is incomplete (rc=$probe_rc); refusing to restore the SUSE pam-config baseline and keeping it for retry."
        return "$probe_rc"
    fi
    state="$(_pam_suse_baseline_state "$dest")" || {
        log_error "SUSE pam-config baseline $dest is malformed; refusing to touch pam-config and keeping it for manual recovery."
        return 1
    }
    feature="$(_pam_suse_state_feature "$state")"
    opts="$(_pam_suse_state_options "$state")"
    if ! _pam_suse_options_replayable "$opts"; then
        log_error "SUSE pam-config baseline $dest is malformed; refusing to touch pam-config and keeping it for manual recovery."
        return 1
    fi
    # Final-fix (Fix 4): a v1 baseline (no options= line, written before
    # options recording existed) replays as bare enabled/disabled with
    # empty options — warn so the loss is visible: a pre-upgrade debug
    # option cannot be recovered from such a file. Restore path only
    # (the shared baseline parser and txn replay stay silent).
    local _baseline_content=""
    _baseline_content="$(_pam_read_baseline_file "$dest" 2> /dev/null || true)"
    case "$_baseline_content" in
        *$'\noptions='* | options=*) ;;
        *)
            log_warn "Legacy SUSE pam-config v1 baseline at $dest has no options= line; replaying without recorded options (a pre-upgrade debug option cannot be recovered)."
            ;;
    esac
    if ! command -v pam-config > /dev/null 2>&1; then
        log_error "pam-config is unavailable; cannot restore the SUSE baseline, keeping $dest for retry."
        return 1
    fi
    _pam_replay_suse_state "$feature" "$opts" || rc=$?
    case "$rc" in
        0) ;;
        1)
            if [ "$feature" = "enabled" ]; then
                log_error "Failed to re-enable pam-config fprintd from the baseline; keeping $dest for retry."
            else
                log_error "Failed to re-disable pam-config fprintd from the baseline; keeping $dest for retry."
            fi
            return 1
            ;;
        2)
            log_error "Cannot verify the restored SUSE pam-config state ('pam-config -q --fprintd' failed/unparseable after restore); keeping $dest for retry."
            return 1
            ;;
        *)
            log_error "SUSE pam-config restore verification failed (live fprintd=$(_pam_suse_state_feature "${_PAM_SUSE_REPLAY_LIVE:-unknown}") options=$(_pam_suse_state_options "${_PAM_SUSE_REPLAY_LIVE:-}"), baseline fprintd=$feature options=${opts:-none}); keeping $dest for retry."
            return 1
            ;;
    esac
    # Deferred consume (R73-05b): state is replayed and verified above, but
    # the baseline stays until the caller finalizes.
    if [ "$consume" != "1" ]; then
        log_info "Restored SUSE pam-config baseline (fprintd=$feature options=${opts:-none}); snapshot $dest retained for deferred consume."
        return 0
    fi
    _pam_consume_suse_baseline "$dest" || return 1
    log_info "Restored SUSE pam-config baseline (fprintd=$feature options=${opts:-none})."
    return 0
}

_pam_consume_suse_baseline() { # $1=baseline path
    local dest="$1" rc=0
    sudo rm -f -- "$dest" || rc=$?
    if [ "$rc" -ne 0 ] || [ -e "$dest" ] || [ -L "$dest" ]; then
        log_error "Could not consume the SUSE pam-config baseline $dest; keeping it for retry."
        return 1
    fi
    return 0
}

# Verify-only counterpart of the SUSE baseline restore: NO mutating tool
# call — re-query `pam-config -q --fprintd` and prove feature AND options
# still equal the retained baseline exactly. rc 0 = verified (or no baseline
# pending); otherwise rc 1 (2 = rollback probe untrustworthy), baseline
# retained. On verified-pending, _PAM_FINALIZE_FEATURE/_OPTS hold the values.
_pam_verify_suse_baseline_restored() {
    local dest="$_PAM_SUSE_BASELINE" probe_rc=0 feature="" opts="" state="" current=""
    _PAM_FINALIZE_PENDING=0
    _PAM_FINALIZE_FEATURE=""
    _PAM_FINALIZE_OPTS=""
    if [ ! -e "$dest" ] && [ ! -L "$dest" ]; then
        log_info "No SUSE pam-config baseline snapshot at $dest; nothing to verify."
        return 0
    fi
    _pam_rollback_complete || probe_rc=$?
    if [ "$probe_rc" -ne 0 ]; then
        log_error "Rollback is incomplete (rc=$probe_rc); refusing to verify the SUSE pam-config baseline and keeping it for retry."
        return "$probe_rc"
    fi
    state="$(_pam_suse_baseline_state "$dest")" || {
        log_error "SUSE pam-config baseline $dest is malformed; refusing to verify the restored state and keeping it for manual recovery."
        return 1
    }
    feature="$(_pam_suse_state_feature "$state")"
    opts="$(_pam_suse_state_options "$state")"
    if ! _pam_suse_options_replayable "$opts"; then
        log_error "SUSE pam-config baseline $dest is malformed; refusing to verify the restored state and keeping it for manual recovery."
        return 1
    fi
    if ! command -v pam-config > /dev/null 2>&1; then
        log_error "pam-config is unavailable; cannot verify the restored SUSE baseline, keeping $dest for retry."
        return 1
    fi
    if ! current="$(_pam_read_suse_fprintd_state)"; then
        log_error "Cannot verify the restored SUSE pam-config state ('pam-config -q --fprintd' failed/unparseable); keeping $dest for retry."
        return 1
    fi
    current="$(_pam_suse_state_canonical "$current")"
    if [ "$(_pam_suse_state_feature "$current")" != "$feature" ] \
        || [ "$(_pam_suse_state_options "$current")" != "$opts" ]; then
        log_error "SUSE pam-config restore verification failed (live fprintd=$(_pam_suse_state_feature "$current") options=$(_pam_suse_state_options "$current"), baseline fprintd=$feature options=${opts:-none}); keeping $dest for retry."
        return 1
    fi
    _PAM_FINALIZE_PENDING=1
    _PAM_FINALIZE_FEATURE="$feature"
    _PAM_FINALIZE_OPTS="$opts"
    return 0
}

# Deferred-consume finalization for SUSE: re-verify, then consume. No
# baseline pending -> rc 0 no-op.
_pam_finalize_suse_baseline() {
    local dest="$_PAM_SUSE_BASELINE" rc=0
    _PAM_FINALIZE_PENDING=0
    _pam_verify_suse_baseline_restored || rc=$?
    [ "$rc" -eq 0 ] || return "$rc"
    [ "$_PAM_FINALIZE_PENDING" = "1" ] || return 0
    _pam_consume_suse_baseline "$dest" || return 1
    log_info "Restored SUSE pam-config baseline (fprintd=$_PAM_FINALIZE_FEATURE options=${_PAM_FINALIZE_OPTS:-none})."
    return 0
}

_configure_pam_fingerprint_body() {
    log_info "Configuring PAM for fingerprint authentication on $DISTRO_FAMILY ($DISTRO_ID)..."

    if [ "${DRY_RUN:-0}" = "1" ]; then
        log_dryrun "PAM configuration skipped in dry-run mode."
        return 0
    fi

    local sudo_pam="$_PAM_SUDO_PATH"
    local converge_rc=0 graph_work=""

    case "$DISTRO_FAMILY" in
        debian)
            # Fail-closed preflight FIRST: before the first-wins snapshot,
            # backup, sed, tool call or sudo change. This now builds the whole
            # affected-service dependency graph (reverse callers included),
            # runs ONE batched planned proof of common removals + sudo insertion
            # and freezes the non-fp baseline. An unreadable service, U record,
            # escaping include/symlink, cycle, depth cap or incomplete graph
            # aborts here with ZERO writes.
            graph_work="$(_pam_model_workdir)" || return 1
            if ! _pam_common_fp_scan preflight "$graph_work"; then
                rm -rf -- "$graph_work"
                _PAM_GRAPH_WORK=""
                return 1
            fi
            # Freeze the pre-mutation non-fp rule sequence for the T3
            # postcondition. Only the fp lines may disappear from it.
            _PAM_NONFP_EXPECTED="$_PAM_NONFP_BASELINE"
            # IMPORTANT: do NOT use `pam-auth-update --enable fprintd` here.
            # That profile injects pam_fprintd into /etc/pam.d/common-auth,
            # which is included by gdm-password. On unlock GDM forks the
            # gdm-password worker and the gdm-fingerprint worker concurrently;
            # both would Claim the single fprintd device, the loser gets
            # "Device was already claimed" and the lock screen shows no
            # fingerprint prompt (GNOME/gdm#1071, fprintd#214).
            # Fix: keep fprintd OUT of common-auth and enable it ONLY for sudo.
            # Snapshot the debconf selection + saved profiles FIRST as a MANDATORY
            # gate: no backup, sed or converge may run until both halves are
            # published and verified. Then track every existing common-* file so
            # rollback restores ORIGINAL bytes.
            _pam_snapshot_selection || {
                _pam_graph_work_release
                return 1
            }
            # The per-invocation transaction is created AFTER the global proof
            # and the immutable first-wins publication, but before ANY managed
            # mutation (backup records, sed, tool call or sudo publish).
            _pam_txn_begin || {
                _pam_graph_work_release
                return 1
            }
            _pam_backup_common_files || {
                _pam_txn_release
                _pam_graph_work_release
                return 1
            }
            if [ "$_PAM_COMMON_FP_FOUND" -eq 1 ]; then
                # Direct sed removes the fp lines immediately (closing the GDM
                # race) without ever using `--remove`, which deletes the
                # debconf profile selection outright.
                _pam_strip_fprintd_from_common_files || {
                    _pam_rollback_operation_txn "common-* strip failure"
                    _pam_graph_work_release
                    return 1
                }
                log_info "fprintd removed from common-* via direct line removal; original bytes are rollback-tracked."
            else
                log_info "No pam_fprintd line in Debian common-* PAM files; nothing to strip."
            fi
            log_info "Immediate state check: no active pam_fprintd.so module remains in Debian common-* PAM files before convergence (convergence NOT verified yet)."
            # Converge debconf + /var/lib/pam to the no-fprintd state NOW. The
            # snapshot above is the only authority for restoring the original
            # selection. A missing/failing tool is only a warning (rc 2/1):
            # keep the snapshot and let uninstall converge (PAM-16/62). We must
            # NOT claim a later package-triggered --package is a no-op unless
            # THIS call actually succeeded (re-review #17 finding #1).
            converge_rc=0
            _pam_converge_profiles || converge_rc=$?
            # Record the transaction-owned post-convergence debconf/savedir
            # state immediately, before sudo/T3 can fail. The rollback drift
            # test then needs no guess about what the distro tool derives.
            if ! _pam_txn_record_convergence; then
                _pam_rollback_operation_txn "could not record PAM convergence state"
                _pam_graph_work_release
                return 1
            fi
            if [ "$converge_rc" -eq 0 ]; then
                log_info "PAM profile convergence verified (rc 0)."
            else
                # Phase A P2: no false safety claim. The final postcondition
                # re-parses the live files and compares keyed rules AND numeric
                # jump endpoints with the pre-strip baseline; if that cannot be
                # proven the install fails closed regardless of this rc.
                log_warn "PAM profile convergence returned rc $converge_rc; NOT verified: authentication control flow unverified / stale jump counts are not assumed safe. Install only continues if the explicit postcondition re-proves every jump endpoint; snapshot halves stay for uninstall."
            fi

            # Finding #1 / PAM-96 and #5: one strip+insert preflight for sudo,
            # then ONE atomic publication of the fully proven bytes. The wrapper
            # routes every failure to the operation handler; the first-wins
            # uninstall snapshot stays untouched.
            if ! _pam_configure_sudo_checked '^@include common-auth$' '@include common-auth'; then
                _pam_graph_work_release
                return 1
            fi
            # Final installed-state postcondition: prove the actual common-*
            # files have no active fprintd module, not merely that our sed
            # returned 0. On failure do NOT consume any snapshot half and make
            # the install return non-zero.
            if ! _pam_verify_installed_no_fprintd; then
                # T3 failed AFTER convergence and after the direct strip, so
                # common-*, debconf, saved profiles and sudo may all be
                # mutated. One handler restores exactly this invocation's
                # pre-mutation state and keeps the uninstall snapshot.
                _pam_rollback_operation_txn "installed-state postcondition (T3) failure"
                _pam_graph_work_release
                return 1
            fi
            _pam_txn_release
            _pam_graph_work_release
            ;;
        fedora)
            # NOTE: authselect's with-fingerprint profile injects
            # pam_fprintd into system-auth, which gdm-password also includes
            # — the same GDM unlock claim race as on Debian (GNOME/gdm#1071,
            # fprintd#214). Keep pam_fprintd OUT of system-auth and enable it
            # ONLY for sudo. /etc/pam.d/sudo is not managed by authselect, so
            # this survives `authselect apply-changes`.
            # R73-07 ordering: strict preflight read -> per-invocation txn
            # snapshot (incl. distro state) -> first-wins baseline capture
            # (#55) -> distro mutation -> observe/verify -> sudo. Every
            # failure after the txn routes through the ONE operation handler,
            # which now also restores this invocation's pre-op authselect
            # state (the first-wins baseline is never consumed by it).
            if command -v authselect > /dev/null 2>&1; then
                if ! _pam_read_authselect_current > /dev/null 2>&1; then
                    log_error "Cannot read the current authselect state ('authselect current' failed/unparseable); refusing to change authselect state."
                    return 1
                fi
            fi
            _pam_txn_begin || return 1
            if command -v authselect > /dev/null 2>&1; then
                if ! _pam_capture_fedora_baseline; then
                    _pam_rollback_operation_txn "Fedora baseline capture failure"
                    return 1
                fi
                log_info "Reverting any with-fingerprint profile to avoid the GDM unlock claim race..."
                if ! sudo authselect disable-feature with-fingerprint 2> /dev/null; then
                    log_error "authselect disable-feature with-fingerprint failed; refusing to continue (baseline kept for retry)."
                    _pam_rollback_operation_txn "authselect disable-feature failure"
                    return 1
                fi
                if ! sudo authselect apply-changes 2> /dev/null; then
                    log_error "authselect apply-changes failed; refusing to continue (baseline kept for retry)."
                    _pam_rollback_operation_txn "authselect apply-changes failure"
                    return 1
                fi
                if ! _pam_txn_observe_distro_after_mutation; then
                    _pam_rollback_operation_txn "authselect post-mutation verification failure"
                    return 1
                fi
            fi
            _pam_configure_sudo_checked '^auth[[:space:]]\+include[[:space:]]\+system-auth' 'auth include system-auth' || return 1
            _pam_txn_release
            ;;
        suse)
            # Do NOT use `pam-config -a --fprintd` — it injects pam_fprintd into
            # common-auth/system-auth which gdm-password includes, causing the
            # GDM unlock claim race (GNOME/gdm#1071). Enable ONLY for sudo.
            # R73-07 ordering as Fedora: strict preflight (incl. options
            # replayability, R73-08) -> txn snapshot -> first-wins baseline
            # (#55) -> `pam-config -d` -> observe/verify -> sudo; every
            # post-txn failure routes through the operation handler.
            if command -v pam-config > /dev/null 2>&1; then
                local _suse_preflight_state=""
                if _suse_preflight_state="$(_pam_read_suse_fprintd_state)" \
                    && _pam_suse_options_replayable "$(_pam_suse_state_options "$_suse_preflight_state")"; then
                    :
                else
                    log_error "Could not determine the pam-config fprintd state from 'pam-config -q --fprintd' output (expected empty output or a single 'auth:' line with replayable options); refusing to change pam-config state."
                    return 1
                fi
            fi
            _pam_txn_begin || return 1
            if command -v pam-config > /dev/null 2>&1; then
                if ! _pam_capture_suse_baseline; then
                    _pam_rollback_operation_txn "SUSE baseline capture failure"
                    return 1
                fi
                log_info "Removing fprintd from common-auth/system-auth to avoid GDM claim race..."
                if ! sudo pam-config -d --fprintd 2> /dev/null; then
                    log_error "pam-config -d --fprintd failed; refusing to continue (baseline kept for retry)."
                    _pam_rollback_operation_txn "pam-config -d failure"
                    return 1
                fi
                if ! _pam_txn_observe_distro_after_mutation; then
                    _pam_rollback_operation_txn "pam-config post-mutation verification failure"
                    return 1
                fi
            fi
            _pam_configure_sudo_checked '^auth[[:space:]]\+include[[:space:]]\+system-auth' 'auth include system-auth' || return 1
            _pam_txn_release
            ;;
        arch)
            _pam_txn_begin || return 1
            # Do NOT add pam_fprintd to /etc/pam.d/system-auth: gdm-password
            # includes system-auth and would race the dedicated
            # gdm-fingerprint PAM worker for the single fprintd device Claim
            # on unlock (GNOME/gdm#1071). Enable fingerprint for sudo only.
            _pam_configure_sudo_checked '^auth[[:space:]]\+include[[:space:]]\+system-auth' 'auth include system-auth' || return 1
            _pam_txn_release
            ;;
        nixos)
            log_info "For NixOS, set 'services.fprintd.enable = true;' with the crfpmoc-enabled libfprint override and 'security.pam.services.sudo.fprintAuth = true;' (see docs/distros/nixos.md)."
            ;;
        *)
            log_warn "Automatic PAM configuration not implemented for $DISTRO_FAMILY. Please check distribution documentation."
            ;;
    esac
}

# Read-only post-rollback check. The manifest is the ONLY authority on whether
# we backed up this sudo PAM file: if a record survived, rollback did NOT
# restore it. Uninstall must never run sed here — deleting a pre-existing line
# would destroy the user's original configuration and make a failed rollback
# even worse. rc 2 (corrupt manifest) is also warn-only, never a mutation.
_pam_sudo_post_rollback_check() {
    local sudo_pam="$_PAM_SUDO_PATH"
    local rc=0
    manifest_has_target "$sudo_pam" || rc=$?
    case "$rc" in
        0)
            log_warn "Manifest still records $sudo_pam: rollback did not restore it. Uninstall did NOT modify this file; remove the project line manually if needed."
            ;;
        1) ;; # record consumed by a successful rollback, or we never touched it
        2)
            log_warn "Manifest at $MANIFEST_FILE is corrupt/invalid; cannot confirm rollback of $sudo_pam. Uninstall did NOT modify this file."
            ;;
    esac
}

# A surviving record for ANY file rollback was supposed to restore means
# rollback is not complete: touching debconf / /var/lib/pam now would diverge
# from common-* and make a later --package refuse to reconcile ("Local
# modifications ... not updating", rc 0). manifest_has_target is read-only and
# lock-free, so probing sudo plus every common-* is safe here.
# 0=all records consumed, 1=a record survived, 2=manifest untrustworthy.
_pam_rollback_complete() {
    local base path rc=0
    manifest_has_target "$_PAM_SUDO_PATH" || rc=$?
    case "$rc" in
        0)
            log_warn "Manifest still records $_PAM_SUDO_PATH: rollback is incomplete, leaving the PAM selection snapshot for retry."
            return 1
            ;;
        2)
            log_warn "Manifest at $MANIFEST_FILE is corrupt/invalid; leaving the PAM selection snapshot for retry."
            return 2
            ;;
    esac
    for base in "${_PAM_COMMON_BASES[@]}"; do
        path="$_PAM_DIR/$base"
        # FINDING #3: NEVER skip the manifest probe because the live file is
        # missing. "Originally present, currently gone, restore failed" leaves
        # a surviving record - exactly the case a live-file check hides.
        rc=0
        manifest_has_target "$path" || rc=$?
        case "$rc" in
            0)
                log_warn "Manifest still records $path: rollback is incomplete, leaving the PAM selection snapshot for retry."
                return 1
                ;;
            2)
                log_warn "Manifest at $MANIFEST_FILE is corrupt/invalid; leaving the PAM selection snapshot for retry."
                return 2
                ;;
        esac
    done
    return 0
}

# --- Pending-snapshot kind vs distro family (R73-10) -------------------------
# A pending PAM restore snapshot is only actionable by the family that owns
# its kind: debian sidecar halves -> debian, Fedora baseline -> fedora, SUSE
# baseline -> suse. arch/nixos/unknown have NO actionable kind. Dispatching
# only the current family (the old behaviour) reported rc 0 while a
# wrong-family snapshot stranded forever, so both disable phases preflight
# the mismatch set and fail closed BEFORE any rollback probe or tool call.
# Judge pending state from this library's own seam variables only (pam.sh
# must source standalone; never call the fingerprint installer's probe).
_pam_pending_paths_for_kind() { # $1=debian|fedora|suse -> stdout, one path per line
    local kind="$1" path=""
    local -a _paths=()
    case "$kind" in
        debian) _paths=("$_PAM_SEL_SIDECAR" "$_PAM_SAVED_SNAPSHOT_DIR" "$_PAM_COMMON_SNAPSHOT_DIR") ;;
        fedora) _paths=("$_PAM_FEDORA_BASELINE") ;;
        suse) _paths=("$_PAM_SUSE_BASELINE") ;;
        *) return 0 ;;
    esac
    for path in "${_paths[@]}"; do
        if [ -e "$path" ] || [ -L "$path" ]; then
            printf '%s\n' "$path"
        fi
    done
}

# Prints every pending snapshot path whose kind the CURRENT family cannot
# restore or consume, one per line. rc 0 = at least one mismatch, 1 = none.
_pam_pending_mismatch_paths() {
    local actionable="" kind="" path="" found=0
    case "${DISTRO_FAMILY:-}" in
        debian) actionable="debian" ;;
        fedora) actionable="fedora" ;;
        suse) actionable="suse" ;;
    esac
    for kind in debian fedora suse; do
        [ "$kind" = "$actionable" ] && continue
        while IFS= read -r path; do
            [ -n "$path" ] || continue
            printf '%s\n' "$path"
            found=1
        done < <(_pam_pending_paths_for_kind "$kind")
    done
    [ "$found" -eq 1 ]
}

# Fail-closed gate shared by the restore and finalize phases: any
# non-actionable pending snapshot (including a wrong-family one alongside a
# matched one) blocks EVERYTHING — rc 1, all snapshots retained, zero distro
# tool calls. rc 0 = no mismatch, proceed.
_pam_pending_mismatch_preflight() {
    local mismatch="" matched="" actionable="" path="" pending=""
    mismatch="$(_pam_pending_mismatch_paths)" || true
    [ -n "$mismatch" ] || return 0
    while IFS= read -r path; do
        [ -n "$path" ] || continue
        pending="${pending:+$pending, }$path"
    done <<< "$mismatch"
    case "${DISTRO_FAMILY:-}" in
        debian) actionable="debian" ;;
        fedora) actionable="fedora" ;;
        suse) actionable="suse" ;;
    esac
    if [ -n "$actionable" ]; then
        while IFS= read -r path; do
            [ -n "$path" ] || continue
            matched="${matched:+$matched, }$path"
        done < <(_pam_pending_paths_for_kind "$actionable")
    fi
    case "${DISTRO_FAMILY:-}" in
        debian | fedora | suse | arch | nixos)
            log_error "A PAM restore snapshot is pending for a different distro family than '${DISTRO_FAMILY:-}' ($pending) and cannot be restored automatically — manual recovery required: restore the PAM state from the snapshot(s) manually (see docs/UNINSTALL.md), then remove the snapshot(s), or re-run the uninstall under the matching distro family; the snapshot(s) are retained and no PAM state was changed.${matched:+ Matched-kind snapshot(s) also retained: $matched.}"
            ;;
        *)
            log_error "Unknown distro family '${DISTRO_FAMILY:-}'; a PAM restore snapshot is pending ($pending) and cannot be restored automatically — manual recovery required: restore the PAM state from the snapshot(s) manually (see docs/UNINSTALL.md), then remove the snapshot(s), or re-run the uninstall under the matching distro family; the snapshot(s) are retained for retry and no PAM state was changed."
            ;;
    esac
    return 1
}

# Restore phase (R73-05b): replay the matched snapshot into live PAM state
# and verify it there, but do NOT consume the snapshot. The caller finalizes
# (verify + consume) only after the surrounding uninstall steps that could
# re-mutate PAM (package operations) have finished successfully. Neither
# phase calls _pam_sudo_post_rollback_check: the compat wrapper below does,
# exactly once, as before.
disable_pam_fingerprint_restore() {
    local rc=0 probe_rc=0
    log_info "Disabling PAM fingerprint authentication on $DISTRO_FAMILY ($DISTRO_ID)..."

    if [ "${DRY_RUN:-0}" = "1" ]; then
        log_dryrun "PAM rollback skipped in dry-run mode."
        return 0
    fi

    if ! _pam_pending_mismatch_preflight; then
        return 1
    fi

    case "$DISTRO_FAMILY" in
        debian)
            # common-*/sudo are restored by manifest rollback; this function
            # never seds them. The debconf profile selection and /var/lib/pam
            # are outside the manifest, so they are restored from the first-wins
            # sidecar snapshot and converged with --package ONLY after rollback
            # is confirmed complete (a surviving sudo record means "retry").
            _pam_rollback_complete || probe_rc=$?
            case "$probe_rc" in
                0) _pam_restore_debian_selection 0 || rc=$? ;;
                # FINDING #3: propagate the probe rc (including rc 2 for a
                # corrupt manifest) instead of warning and returning success.
                *) rc="$probe_rc" ;; # warning logged by _pam_rollback_complete
            esac
            ;;
        fedora)
            log_info "sudo PAM is restored by manifest rollback; $_PAM_SUDO_PATH is not edited."
            # Restore the first-wins authselect baseline captured at
            # configure time (#55) — only when that baseline exists (proof
            # we changed it) and rollback is complete; otherwise authselect
            # is not called at all. Tool failures fold into rc.
            _pam_restore_fedora_baseline 0 || rc=$?
            ;;
        suse)
            log_info "sudo PAM is restored by manifest rollback; $_PAM_SUDO_PATH is not edited."
            # Restore the first-wins pam-config baseline (#55), gated like
            # Fedora above; with no baseline pam-config is never called.
            _pam_restore_suse_baseline 0 || rc=$?
            ;;
        arch)
            log_info "sudo PAM is restored by manifest rollback; $_PAM_SUDO_PATH is not edited."
            log_info "Please revert any manual PAM fprintd entries from /etc/pam.d/system-auth if needed."
            ;;
        nixos)
            log_info "Revert the services.fprintd / PAM options in configuration.nix if needed."
            ;;
        *)
            log_info "Please revert any manual PAM fprintd entries from /etc/pam.d/system-auth if needed."
            ;;
    esac
    return "$rc"
}

# Finalize phase (R73-05b): re-verify the live state against the retained
# matched snapshot (no tool mutation) and consume it only on exact match.
# No matched snapshot pending -> rc 0 no-op. Mismatched-kind snapshots were
# already refused by the preflight above.
disable_pam_fingerprint_finalize() {
    local rc=0
    log_info "Finalizing PAM fingerprint removal on $DISTRO_FAMILY ($DISTRO_ID)..."

    if [ "${DRY_RUN:-0}" = "1" ]; then
        log_dryrun "PAM rollback finalization skipped in dry-run mode."
        return 0
    fi

    if ! _pam_pending_mismatch_preflight; then
        return 1
    fi

    case "$DISTRO_FAMILY" in
        debian) _pam_finalize_debian_selection || rc=$? ;;
        fedora) _pam_finalize_fedora_baseline || rc=$? ;;
        suse) _pam_finalize_suse_baseline || rc=$? ;;
        arch | nixos | *) ;;
    esac
    return "$rc"
}

# Compat wrapper: restore (deferred consume) then finalize, i.e. exactly the
# pre-split behavior for standalone callers. The fingerprint uninstaller
# drives the two phases separately so consumption can wait until package
# operations have finished.
disable_pam_fingerprint() {
    local rc=0
    if [ "${DRY_RUN:-0}" = "1" ]; then
        log_dryrun "PAM rollback skipped in dry-run mode."
        return 0
    fi
    disable_pam_fingerprint_restore || rc=$?
    if [ "$rc" -eq 0 ]; then
        disable_pam_fingerprint_finalize || rc=$?
    fi
    # One check for every distro: silent when the record was consumed, explicit
    # warning when rollback failed or the manifest cannot be trusted. It stays
    # read-only and is ALWAYS called, but its own rc never masks the real rc.
    _pam_sudo_post_rollback_check
    return "$rc"
}

# PAM backup/record -> sed mutation is one operation; DRY_RUN is handled by the
# wrapper before taking the lock (the body also keeps its own early return).
configure_pam_fingerprint() {
    run_manifest_operation _configure_pam_fingerprint_body "$@"
}
