#!/usr/bin/env python3
# SPDX-License-Identifier: MIT
# SPDX-FileCopyrightText: 2026 Samson <https://github.com/samson1357924>
"""Per-management-group PAM handler stack model and transformation proof.

Finding #1 (PR #39 re-review #19): a PAM file is NOT one global handler
sequence.  Linux-PAM builds a separate stack for each management group
(auth/account/password/session) and a numeric jump ``success=N`` counts handlers
inside that group's expanded stack.  The old awk ``nmod``/``kept`` arithmetic
mixed the groups and keyed a landing by ``type:path``, so a mixed auth/account
file could change the *real* authentication decision while the postcondition
claimed the landing was unchanged.

This helper consumes the *raw rule facts* emitted by lib/pam.sh's awk parser
(V/I records; no global landing arithmetic). A group-agnostic `@include` is
expanded for every group; a type-prefixed `auth include X` / `session substack
X` is expanded only for its own group (man7 pam.conf(5)). It treats
unresolvable include/substack topologies as unsupported, and proves that
a planned edit only removes fingerprint rules (and optionally inserts exactly
one canonical sudo rule).  It never touches live PAM files and never sources
lib/pam.sh.

Manifest lines (tab separated): a mandatory first line
``# pam-model-schema v2``, an OPTIONAL second line
``# pam-model-affected\\t<tag>...`` (shell and Python must agree on the exact
affected service set), followed by ``<filetag>\\t<records-file>``.  Every
listed file is a service; records files contain V2/I/R/U/D rows (re-review #20
finding #1: raw arguments travel hex-encoded in a V2 record, so a literal PAM
TAB cannot shift a field boundary).  ``plan RECORDS`` emits the same records
minus R and fp V2 rows using this single strict parser, so the shell filter
and the consumer cannot disagree.  ``fp-presence MANIFEST`` is the independent
fp invariant over the forward scope of managed roots (it never filters with
--nonfp).
``closure ROOTS EDGES CAP`` computes the reverse/forward service dependency
closure and fails closed on cycles or an excessive include depth;
``forward ROOTS EDGES CAP`` computes the forward-only closure used to scope the
fingerprint-presence invariant to managed roots and the files they include.
Exit codes:
0 = safe/match, 1 = unsafe transformation, 2 = unsupported topology/input,
3 = usage error.
"""

import re
import sys
from dataclasses import dataclass, field, replace
from typing import Dict, List, Optional, Sequence, Tuple

TYPES = {
    "auth",
    "account",
    "password",
    "session",
    "session-noninteractive",
    "-auth",
    "-account",
    "-password",
    "-session",
    "-session-noninteractive",
}
NUMERIC_ACTION = re.compile(r"^[A-Za-z_][A-Za-z0-9_]*=([0-9]+)$")
# Re-review #20 finding #1: the tab envelope is versioned. The shell writes
# this header as the FIRST line of every manifest and only ever emits V2
# records with hex-encoded arguments. A v1 records file (raw TAB-containing
# args in a tab-separated field) is untrusted input and must be rejected, not
# silently reinterpreted with a shifted field layout.
MANIFEST_SCHEMA = "# pam-model-schema v2"
# Re-review #20 finding #2: the shell enumerates the affected services and the
# Python consumer proves them.  The header is the ONLY contract between the two
# layers: if the declared set differs from the manifest's filetags, fail closed
# instead of silently proving a smaller closure.
AFFECTED_HEADER = "# pam-model-affected"
# The sudo service is proven as a LOCAL rule change: its canonical insertion
# precedes `@include common-auth`, and expanding that include would falsely
# shift libpam's numeric jump arithmetic inside the included file.  The header
# declares such services so shell and Python use the same boundary policy.
OPAQUE_HEADER = "# pam-model-opaque-includes"
V2_FIELDS = 10
I_FIELDS = 6
R_FIELDS = 5
D_FIELDS = 2
UINT_RE = re.compile(r"^[0-9]+$")
HEX_ARGS_RE = re.compile(r"^h[0-9a-f]*$")
ARGSFP_RE = re.compile(r"^(?:[0-9a-f]+(?:\.[0-9a-f]+)*)?$")
BRACKET_ACTION_RE = re.compile(
    r"^[A-Za-z_][A-Za-z0-9_]*=(?:ignore|bad|die|ok|done|reset|end|[0-9]+)$"
)
SIMPLE_CONTROLS = frozenset(
    ("required", "requisite", "sufficient", "optional", "binding", "substack", "include", "omit")
)
# MUST match _PAM_MODEL_MAX_INCLUDE_DEPTH in lib/pam.sh. The shell builder is
# authoritative about which targets exist in the PAM dir: it resolves every
# reachable include up to this depth and fails closed on an existing target it
# cannot resolve within the cap. Here a manifest entry expanded past the cap is
# likewise unsupported, so neither layer may silently leave a deep rule
# unmodelled (T3's zero-addition/argsfp gate would then be fail-open).
MAX_INCLUDE_DEPTH = 12


class Unsupported(Exception):
    """Raised when the topology or syntax cannot be proven safe."""


def _norm_group(raw_type: str) -> str:
    bare = raw_type[1:] if raw_type.startswith("-") else raw_type
    # Synthetic severity used by the Debian-style test fixtures; libpam's real
    # service files use plain `session` here.  Map it to the session group, but
    # keep the raw type in the descriptor so a change is still visible.
    return "session" if bare == "session-noninteractive" else bare


def _argsfp_canonical(args: Sequence[str]) -> str:
    """Injective hex encoding of an already-tokenised argument vector.

    The authoritative argsfp is produced by lib/pam.sh's awk parser from the
    RAW argument bytes (only libpam-insignificant normalisations applied) and
    travels in the V record.  This helper exists for the synthetic canonical
    rule supplied on the command line, whose tokens come from split() and
    therefore need no further normalisation.  Hex-encoding every byte (with a
    `.` token separator, which is not a hex digit) is one-to-one.
    """
    return ".".join(
        token.encode("utf-8", "surrogateescape").hex() for token in args
    )


def _tokenize_args(raw: str) -> Tuple[str, ...]:
    """Python twin of lib/pam.sh's awk argfp() tokenizer (transport validation).

    ``raw`` is the V2 hex field decoded BYTE-for-BYTE (latin-1), so each Python
    character is exactly one awk/LC_ALL=C byte. Space and TAB separate tokens;
    a bracketed group is ONE token with its outer brackets removed and its one
    recognised escape (``\\]`` -> ``]``) de-escaped. Anything the awk parser
    would have turned into a U record is rejected here instead of being
    guessed at.
    """
    tokens: List[str] = []
    i = 0
    n = len(raw)
    while i < n:
        ch = raw[i]
        if ch == " " or ch == "\t":
            i += 1
            continue
        chars: List[str] = []
        if ch == "[":
            i += 1
            closed = False
            while i < n:
                ch = raw[i]
                if ch == "\\":
                    if i + 1 >= n or raw[i + 1] != "]":
                        raise Unsupported("unsupported escape in V2 module args")
                    chars.append("]")
                    i += 2
                    continue
                if ch == "]":
                    i += 1
                    closed = True
                    break
                chars.append(ch)
                i += 1
            if not closed:
                raise Unsupported("unbalanced bracket in V2 module args")
            if not chars:
                raise Unsupported("empty bracket argument in V2 module args")
        else:
            while i < n and raw[i] != " " and raw[i] != "\t":
                ch = raw[i]
                if ch == "\\":
                    raise Unsupported("unsupported escape outside bracket in V2 module args")
                chars.append(ch)
                i += 1
        tokens.append("".join(chars))
    return tuple(tokens)


def _argsfp_from_tokens(tokens: Sequence[str]) -> str:
    """Byte-exact twin of awk argfp()'s hex join, for V2 cross-checking."""
    return ".".join(token.encode("latin-1").hex() for token in tokens)


@dataclass
class Rule:
    filetag: str
    group: str
    raw_type: str
    kind: str  # module | include | substack | boundary
    control: str
    path: str
    args: Tuple[str, ...]
    start: int
    fp: bool
    canon: bool
    include_path: Tuple[str, ...] = ()
    dup_index: int = 0
    # Phase C/#3: injective hex fingerprint of the full argument vector, read
    # verbatim from the awk V record.  Distinct from `args` (kept for duplicate
    # instance numbering and diagnostics).
    argsfp: str = ""

    @property
    def dash(self) -> int:
        return 1 if self.raw_type.startswith("-") else 0

    @property
    def instance_id(self) -> str:
        return "{}|{}|{}|{}|{}|{}|{}".format(
            self.filetag,
            self.group,
            "/".join(self.include_path),
            self.path,
            self.control,
            self.argsfp,
            self.dup_index,
        )

    def tokens(self) -> Tuple[str, ...]:
        return (
            self.instance_id,
            self.raw_type,
            str(self.dash),
            self.control,
            self.path,
            self.argsfp,
        )


@dataclass
class Handler:
    rule: Rule
    frame: Tuple[str, ...]


@dataclass
class Descriptor:
    service: str
    group: str
    rule: Rule
    targets: Tuple[str, ...]
    actions: Tuple[str, ...]
    unsupported: bool = False

    def tokens(self) -> Tuple[str, ...]:
        return (
            self.service,
            self.group,
            *self.rule.tokens(),
            "|".join(self.targets),
            "|".join(self.actions),
        )

    def render(self) -> str:
        return "\t".join(
            (
                "P",
                self.service,
                self.group,
                self.rule.instance_id,
                self.rule.raw_type,
                str(self.rule.dash),
                self.rule.control,
                self.rule.path,
                self.rule.argsfp,
                "1" if self.rule.fp else "0",
                "|".join(self.targets),
                "|".join(self.actions),
            )
        )


@dataclass
class FileRules:
    filetag: str
    modules: List[Rule] = field(default_factory=list)
    # line, kind, target, scope-group (None = `@`, group-agnostic)
    includes: List[Tuple[int, str, str, Optional[str]]] = field(default_factory=list)
    uncertain: List[str] = field(default_factory=list)


def _read_manifest_entries(
    path: str,
) -> Tuple[List[Tuple[str, str]], Optional[List[str]], frozenset]:
    entries: List[Tuple[str, str]] = []
    affected: Optional[List[str]] = None
    opaque_names: Optional[List[str]] = None
    with open(path, "r", encoding="utf-8", errors="surrogateescape") as handle:
        header = handle.readline().rstrip("\n")
        if header != MANIFEST_SCHEMA:
            raise Unsupported(
                "missing or wrong PAM model schema header {!r} (expected {!r})".format(
                    header, MANIFEST_SCHEMA
                )
            )
        for line in handle:
            line = line.rstrip("\n")
            if line.startswith(AFFECTED_HEADER + "\t"):
                if affected is not None:
                    raise Unsupported("duplicate affected-services header in model manifest")
                affected = line.split("\t")[1:]
                if not affected or any(not tag for tag in affected):
                    raise Unsupported("malformed affected-services header in model manifest")
                if len(affected) != len(set(affected)):
                    raise Unsupported("affected-services header contains duplicates")
                continue
            if line.startswith(OPAQUE_HEADER + "\t"):
                if opaque_names is not None:
                    raise Unsupported("duplicate opaque-includes header in model manifest")
                opaque_names = [name for name in line.split("\t")[1:] if name]
                if not opaque_names or len(opaque_names) != len(set(opaque_names)):
                    raise Unsupported("malformed opaque-includes header in model manifest")
                continue
            if not line or line.startswith("#"):
                raise Unsupported("unexpected header/comment in model manifest: {!r}".format(line))
            fields = line.split("\t")
            if len(fields) != 2 or not fields[0] or not fields[1]:
                raise Unsupported("malformed model manifest line: {!r}".format(line))
            entries.append((fields[0], fields[1]))
    # Hand-built manifests in the unit tests carry only the schema header; the
    # affected header is optional there.  Production manifests always carry it,
    # and a mismatch with the actual filetags is never ignored.
    opaque: frozenset = frozenset()
    if opaque_names is not None:
        actual = {tag for tag, _ in entries}
        if not set(opaque_names) <= actual:
            raise Unsupported(
                "opaque-includes header names services absent from the manifest: {}".format(
                    sorted(set(opaque_names) - actual)
                )
            )
        opaque = frozenset(opaque_names)
    if affected is not None:
        declared = set(affected)
        actual = {tag for tag, _ in entries}
        if declared != actual:
            raise Unsupported(
                "affected-services header disagrees with manifest filetags: {} vs {}".format(
                    sorted(declared), sorted(actual)
                )
            )
    # An empty manifest (header only) is legitimate: a host/sandbox with none
    # of the managed service files present has no stack to prove, and adds no
    # risk.
    return entries, affected, opaque


def _read_manifest(path: str) -> List[Tuple[str, str]]:
    return _read_manifest_entries(path)[0]


def _affected_from_manifest(path: str) -> List[str]:
    """Return the declared affected set; fail closed if the header is absent."""
    _entries, affected, _opaque = _read_manifest_entries(path)
    if affected is None:
        raise Unsupported("manifest has no affected-services header")
    return affected


def _closure(roots_path: str, edges_path: str, cap_text: str) -> List[str]:
    """Closed set of services reachable from roots in either edge direction.

    `edges` lines are ``src\\ttarget`` forward include edges.  Reverse edges are
    derived from the same lines, so an upstream service that includes a file
    about to be changed is always in the proof.  A cycle or a forward chain
    longer than the shared depth cap is unsupported, never an opaque boundary.
    """
    if not UINT_RE.match(cap_text):
        raise Unsupported("malformed include depth cap")
    cap = int(cap_text)
    edges: Dict[str, List[str]] = {}
    reverse: Dict[str, List[str]] = {}
    with open(edges_path, "r", encoding="utf-8", errors="surrogateescape") as handle:
        for line in handle:
            line = line.rstrip("\n")
            if not line:
                continue
            fields = line.split("\t")
            if len(fields) != 2 or not fields[0] or not fields[1]:
                raise Unsupported("malformed dependency edge: {!r}".format(line))
            src, target = fields
            edges.setdefault(src, []).append(target)
            reverse.setdefault(target, []).append(src)
    with open(roots_path, "r", encoding="utf-8", errors="surrogateescape") as handle:
        roots = [line.rstrip("\n") for line in handle if line.strip()]
    if not roots:
        return []
    affected = set(roots)
    queue = list(roots)
    while queue:
        node = queue.pop()
        for caller in reverse.get(node, []):
            if caller not in affected:
                affected.add(caller)
                queue.append(caller)
    seen: Dict[str, int] = {}
    work = [(node, 0, (node,)) for node in sorted(affected)]
    while work:
        node, depth, path = work.pop(0)
        if node in seen and seen[node] <= depth:
            continue
        seen[node] = depth
        if depth > cap:
            raise Unsupported("PAM include graph exceeds depth limit")
        for target in edges.get(node, []):
            if target in path:
                raise Unsupported(
                    "PAM include cycle: {}".format(" -> ".join(path + (target,)))
                )
            if target not in seen or seen[target] < depth + 1:
                work.append((target, depth + 1, path + (target,)))
    return sorted(seen)


def _forward_closure(roots_path: str, edges_path: str, cap_text: str) -> List[str]:
    """Services reachable from roots by following include edges FORWARD only.

    This is the scope of the independent fingerprint-presence invariant: only
    managed roots (common-* plus the sudo target) and the files THEY include
    are ours to strip.  A service that merely includes a managed file is a
    reverse caller: its OWN rules (including its own pam_fprintd.so line) are
    not authorised for us to edit, so it must not be reported as an
    "unauthorised custom included service".  The edges, cycle guard and depth
    cap are the same as _closure(); only the traversal direction differs.
    """
    if not UINT_RE.match(cap_text):
        raise Unsupported("malformed include depth cap")
    cap = int(cap_text)
    edges: Dict[str, List[str]] = {}
    with open(edges_path, "r", encoding="utf-8", errors="surrogateescape") as handle:
        for line in handle:
            line = line.rstrip("\n")
            if not line:
                continue
            fields = line.split("\t")
            if len(fields) != 2 or not fields[0] or not fields[1]:
                raise Unsupported("malformed dependency edge: {!r}".format(line))
            edges.setdefault(fields[0], []).append(fields[1])
    with open(roots_path, "r", encoding="utf-8", errors="surrogateescape") as handle:
        roots = [line.rstrip("\n") for line in handle if line.strip()]
    if not roots:
        return []
    seen: Dict[str, int] = {}
    work = [(node, 0, (node,)) for node in sorted(set(roots))]
    while work:
        node, depth, path = work.pop(0)
        if node in seen and seen[node] <= depth:
            continue
        seen[node] = depth
        if depth > cap:
            raise Unsupported("PAM include graph exceeds depth limit")
        for target in edges.get(node, []):
            if target in path:
                raise Unsupported(
                    "PAM include cycle: {}".format(" -> ".join(path + (target,)))
                )
            if target not in seen or seen[target] < depth + 1:
                work.append((target, depth + 1, path + (target,)))
    return sorted(seen)


def _parse_v2(fields: Sequence[str], path: str) -> Rule:
    """Validate ONE V2 record and cross-check its argsfp against its args.

    Field count is EXACT (a raw TAB in v1 args produced 11 fields and silently
    shifted fp/canon/argsfp in the old consumer). Every scalar token has a
    strict shape, and the hex-encoded raw argument bytes are re-tokenised with
    the same rules as the awk argfp() so a forged/mismatched argsfp cannot
    survive into a descriptor identity.
    """
    if len(fields) != V2_FIELDS:
        raise Unsupported(
            "malformed V2 record (expected {} fields, got {}) in {}".format(
                V2_FIELDS, len(fields), path
            )
        )
    raw_type, control, module_path, start, tag, hex_args, fp_s, canon_s, argsfp_s = fields[1:10]
    if _norm_group(raw_type) not in TYPES:
        raise Unsupported("unknown PAM type {!r} in {}".format(raw_type, path))
    if not tag or not module_path or any(c in module_path for c in "[]=\t"):
        raise Unsupported("malformed V2 module path/tag in {}".format(path))
    if not control:
        raise Unsupported("empty V2 control in {}".format(path))
    if control.startswith("["):
        if not control.endswith("]") or "[" in control[1:-1]:
            raise Unsupported("malformed V2 bracket control in {}".format(path))
        for action in control[1:-1].split():
            if not BRACKET_ACTION_RE.match(action):
                raise Unsupported("uncertain V2 bracket control action in {}".format(path))
    elif control not in SIMPLE_CONTROLS:
        raise Unsupported("unknown V2 control {!r} in {}".format(control, path))
    if not UINT_RE.match(start) or int(start) < 1:
        raise Unsupported("malformed V2 line number in {}".format(path))
    if fp_s not in ("0", "1") or canon_s not in ("0", "1"):
        raise Unsupported("malformed V2 boolean in {}".format(path))
    if not HEX_ARGS_RE.match(hex_args):
        raise Unsupported("malformed V2 hex args token in {}".format(path))
    if not ARGSFP_RE.match(argsfp_s):
        raise Unsupported("malformed V2 argsfp token in {}".format(path))
    if argsfp_s:
        for token in argsfp_s.split("."):
            if len(token) < 2 or len(token) % 2:
                raise Unsupported("malformed V2 argsfp hex token in {}".format(path))
    raw = bytes.fromhex(hex_args[1:]).decode("latin-1")
    tokens = _tokenize_args(raw)
    computed = _argsfp_from_tokens(tokens)
    if computed != argsfp_s:
        raise Unsupported(
            "V2 argsfp mismatch in {}: record has {!r}, decoded args imply {!r}".format(
                path, argsfp_s, computed
            )
        )
    return Rule(
        filetag=tag,
        group=_norm_group(raw_type),
        raw_type=raw_type,
        kind="module",
        control=control,
        path=module_path,
        args=tokens,
        start=int(start),
        fp=fp_s == "1",
        canon=canon_s == "1",
        argsfp=argsfp_s,
    )


def _parse_record(fields: Sequence[str], path: str):
    """Validate one record; return (kind, payload, keep_in_plan).

    This is the SINGLE parser used by both the descriptor consumer and the
    planned-record filter, so shell and Python can never disagree about what a
    V2 field means.
    """
    kind = fields[0]
    if kind == "V2":
        rule = _parse_v2(fields, path)
        return kind, rule, not rule.fp
    if kind == "I":
        # I <start> <kind> <target> <filetag> <scope>
        if len(fields) != I_FIELDS:
            raise Unsupported("malformed I record in {}".format(path))
        if fields[2] not in ("include", "substack"):
            raise Unsupported("unknown I kind in {}".format(path))
        if not fields[3] or not fields[4]:
            raise Unsupported("empty I target/tag in {}".format(path))
        if not UINT_RE.match(fields[1]):
            raise Unsupported("malformed I line number in {}".format(path))
        scope = fields[5]
        group = None if scope in ("", "@") else _norm_group(scope)
        if group is not None and group not in TYPES:
            raise Unsupported("unknown PAM include scope {}".format(scope))
        return kind, (int(fields[1]), fields[2], fields[3], group, fields[4]), True
    if kind == "R":
        if len(fields) != R_FIELDS or not UINT_RE.match(fields[1]) or not UINT_RE.match(fields[2]):
            raise Unsupported("malformed R record in {}".format(path))
        return kind, None, False  # sed line ranges are the awk parser's business
    if kind == "D":
        if len(fields) != D_FIELDS:
            raise Unsupported("malformed D record in {}".format(path))
        return kind, None, True
    if kind == "U":
        if len(fields) < 3:
            raise Unsupported("malformed U record in {}".format(path))
        return kind, "\t".join(fields[1:]), True
    raise Unsupported("unknown record {!r} in {}".format(kind, path))


def _read_file(path: str) -> FileRules:
    info = FileRules(filetag="")
    with open(path, "r", encoding="utf-8", errors="surrogateescape") as handle:
        for line in handle:
            kind, payload, _keep = _parse_record(line.rstrip("\n").split("\t"), path)
            if kind == "V2":
                rule = payload
                info.filetag = rule.filetag
                info.modules.append(rule)
            elif kind == "I":
                info.includes.append(payload[:4])
                info.filetag = payload[4]
            elif kind == "U":
                info.uncertain.append(payload)
    if info.uncertain:
        raise Unsupported("uncertain PAM syntax: {}".format("; ".join(info.uncertain)))
    return info


def _plan_file(path: str) -> List[str]:
    """Emit records minus R and fp V2 rows, using the SAME strict parser."""
    planned: List[str] = []
    with open(path, "r", encoding="utf-8", errors="surrogateescape") as handle:
        for line in handle:
            kind, payload, keep = _parse_record(line.rstrip("\n").split("\t"), path)
            if kind == "U":
                raise Unsupported("uncertain PAM syntax: {}".format(payload))
            if keep:
                planned.append(line)
    return planned


def _number_handler_index(
    handlers: Sequence[Handler], src_index: int, n: int
) -> Tuple[str, bool]:
    """Resolve a numeric jump in a flat, include-expanded group stack.

    ``N=0`` is libpam's "ignore" (no jump), NOT a jump to the next handler.
    Returns the landing handler identity. A substack is one opaque handler in
    the parent stack, so a jump over it has a stable landing; only a jump over
    an unresolved include boundary has an unprovable landing.
    """
    if n == 0:
        return "ignore"
    target = src_index + n + 1
    # An UNRESOLVED include is a frame whose handler count we do not know, so
    # a jump across it has an unprovable landing. A substack is different:
    # libpam counts the whole substack as ONE handler in the parent's group
    # stack, whether or not we can see inside it. Jumping over it therefore
    # has a stable landing; any change INSIDE a managed substack child is
    # proved separately because that child is itself a manifest service.
    # Only require the full landing proof where the child we could not model
    # can actually move the landing.
    #
    # R23-01: this check MUST precede the END early return. A computed target
    # past the shortened handler list is NOT proof of libpam's END: the real
    # stack may contain arbitrarily many handlers inside an unresolved include
    # that this model sees as one boundary. Only the ``include:`` prefix is
    # refused; a fully expanded stack with no unresolved boundary still has a
    # provable END, and a ``substack:`` boundary stays one opaque handler.
    end = min(target, len(handlers) - 1)
    for handler in handlers[src_index + 1 : end + 1]:
        if handler.rule.kind == "boundary" and handler.rule.path.startswith("include:"):
            raise Unsupported("numeric jump crosses an unresolved include boundary")
    if target >= len(handlers):
        return "END"
    return handlers[target].rule.instance_id


def _numeric_actions(control: str) -> List[Tuple[str, int]]:
    actions = []
    if not control.startswith("["):
        return actions
    for token in control[1:-1].split():
        match = NUMERIC_ACTION.match(token)
        if match:
            actions.append((token, int(match.group(1))))
    return actions


def _assign_dup_indices(rules: Sequence[Rule]) -> None:
    seen: Dict[Tuple[str, str, str, Tuple[str, ...]], int] = {}
    for rule in rules:
        key = (rule.filetag, rule.group, rule.path, rule.args)
        index = seen.get(key, 0)
        rule.dup_index = index
        seen[key] = index + 1


def _expand(
    service: str,
    group: str,
    files: Dict[str, FileRules],
    include_path: Tuple[str, ...],
    depth: int,
    opaque: frozenset = frozenset(),
) -> List[Handler]:
    if depth > MAX_INCLUDE_DEPTH:
        raise Unsupported("PAM include graph exceeds depth limit")
    if service in include_path:
        raise Unsupported("PAM include cycle: {}".format(" -> ".join(include_path + (service,))))
    info = files.get(service)
    if info is None:
        # An include target that is not part of the modified closure stays an
        # opaque boundary: it is still ONE handler in the parent stack, and a
        # numeric jump into it is refused rather than guessed.
        boundary = Rule(
            filetag=service,
            group=group,
            raw_type=group,
            kind="boundary",
            control="-",
            path="include:" + service,
            args=(),
            start=0,
            fp=False,
            canon=False,
            include_path=include_path,
        )
        return [Handler(boundary, include_path)]
    handlers: List[Handler] = []
    for rule in info.modules:
        if rule.group != group:
            continue
        # Never mutate the shared parsed Rule: the same included file can be
        # expanded into several services/groups, and a shared instance_id would
        # collapse distinct instances (P2 aliasing).
        handlers.append(
            Handler(replace(rule, filetag=service, include_path=include_path), include_path)
        )
    # Includes are expanded at the position of the directive.  The awk parser
    # emits I records in file order; interpolate by start line so the expanded
    # handler order matches libpam's stack order.  man7 pam.conf(5): `@include`
    # is group-agnostic, while `auth include X` / `session substack X` introduce
    # ONLY that management group's lines.
    directives = sorted(info.includes, key=lambda item: item[0])
    if directives:
        expanded: List[Handler] = []
        # Rebuild order: walk original line positions, inserting inclusions in
        # place.  V records carry their own start line; I records carry theirs.
        markers = [(r.start, "module", r) for r in info.modules if r.group == group]
        for line, kind, target, scope in directives:
            if scope is not None and scope != group:
                continue
            # substack directives are single opaque boundaries in the parent
            # frame; a jump over one has a stable landing, while a jump over an
            # unresolved include boundary is refused by _number_handler_index.
            markers.append((line, kind, target))
        markers.sort(key=lambda item: item[0])
        for _line, what, payload in markers:
            if what == "module":
                module = replace(payload, filetag=service, include_path=include_path)
                expanded.append(Handler(module, include_path))
            elif what == "include":
                target = payload
                if not target or "/" in target or ".." in target:
                    raise Unsupported("unsupported PAM include target {!r}".format(target))
                if service in opaque:
                    # Declared by the shell header (sudo): one opaque handler,
                    # so inserting a rule before an @include cannot shift the
                    # jump arithmetic of rules inside that included file.
                    boundary = Rule(
                        filetag=service,
                        group=group,
                        raw_type=group,
                        kind="boundary",
                        control="-",
                        path="include:" + target,
                        args=(),
                        start=_line,
                        fp=False,
                        canon=False,
                        include_path=include_path,
                    )
                    expanded.append(Handler(boundary, include_path))
                    continue
                expanded.extend(
                    _expand(target, group, files, include_path + (service,), depth + 1, opaque)
                )
            else:
                boundary = Rule(
                    filetag=service,
                    group=group,
                    raw_type=group,
                    kind="boundary",
                    control="substack",
                    path="substack:" + payload,
                    args=(),
                    start=_line,
                    fp=False,
                    canon=False,
                    include_path=include_path,
                )
                expanded.append(Handler(boundary, include_path))
        handlers = expanded
    return handlers


def _groups_for_service(
    service: str,
    files: Dict[str, FileRules],
    seen: Tuple[str, ...] = (),
    opaque: frozenset = frozenset(),
) -> set:
    """Management groups introduced by a service's own rules AND its includes.

    Re-review #20 finding #2: a parent whose only account/session rules come
    from `account include X` / `session include X` (or a group-agnostic
    `@include X` carrying those groups) must still get expanded descriptors for
    that group.  Typed directives contribute their own scope; `@include`
    contributes the groups discovered in the target, transitively.  Cycle guard
    is defensive: _expand() refuses cycles anyway.
    """
    if service in seen:
        return set()
    info = files.get(service)
    if info is None:
        return set()
    groups = {rule.group for rule in info.modules} | {"auth"}
    if service in opaque:
        return groups
    for _line, _kind, target, scope in info.includes:
        if scope is not None:
            groups.add(scope)
        elif target in files:
            groups |= _groups_for_service(target, files, seen + (service,), opaque)
    return groups


def _descriptors(manifest: str) -> Dict[Tuple[str, str], List[Descriptor]]:
    files: Dict[str, FileRules] = {}
    _entries, _affected, opaque = _read_manifest_entries(manifest)
    for tag, path in _entries:
        if tag in files:
            raise Unsupported("duplicate filetag {} in manifest".format(tag))
        files[tag] = _read_file(path)
    services = list(files)
    result: Dict[Tuple[str, str], List[Descriptor]] = {}
    for service in services:
        # Groups from own modules, include-record scopes and @include targets,
        # always including auth. Include/substack directives are markers inside
        # those groups, never standalone stack entries.
        groups = sorted(_groups_for_service(service, files, (), opaque))
        for group in groups:
            handlers = _expand(service, group, files, (), 0, opaque)
            # Assign dup indices over the full expansion so identical modules
            # from different include paths remain distinguishable.
            _assign_dup_indices([handler.rule for handler in handlers])
            # No blanket "numeric jump + substack" rejection: a substack is
            # one opaque frame in this group stack, so a numeric jump that
            # merely skips it has a stable landing. _number_handler_index()
            # still fails closed when a jump crosses an UNRESOLVED include,
            # and _prove() still compares each jump's landing identity before
            # and after the planned edit. A service's legitimate profile is
            # not an unmodelled boundary just because it has both a substack
            # and an unrelated jump.
            descriptors = []
            for index, handler in enumerate(handlers):
                rule = handler.rule
                actions = _numeric_actions(rule.control)
                targets = []
                for action, number in actions:
                    target_id = _number_handler_index(handlers, index, number)
                    if target_id.startswith("include:") or target_id.startswith("substack:"):
                        raise Unsupported("numeric jump into a boundary")
                    targets.append(target_id)
                descriptors.append(Descriptor(service, group, rule, tuple(targets), tuple(a for a, _ in actions)))
            result[(service, group)] = descriptors
    return result


def _fp_presence(manifest: str) -> List[str]:
    """Independent invariant: every fp descriptor in the managed forward scope.

    This deliberately does NOT use ``--nonfp`` descriptors: filtering fp rules
    out and then concluding "no fp" is not a proof of absence.  Every service
    named by the manifest (validated against the affected header) is expanded
    for all of its groups, and only rules with fp=1 are reported.  An empty
    result means "no reachable fp descriptor", not "not looked".
    """
    found = []
    for descriptors in _descriptors(manifest).values():
        for descriptor in descriptors:
            if descriptor.rule.fp:
                found.append(descriptor.render())
    return sorted(found)


def _canonical_match(rule: Rule, canonical: Sequence[str]) -> bool:
    return (
        rule.raw_type == canonical[0]
        and rule.control == canonical[1]
        and rule.path == canonical[2]
        and tuple(rule.args) == tuple(canonical[3:])
        and rule.argsfp == _argsfp_canonical(canonical[3:])
    )


def _prove(pre_manifest: str, post_manifest: str, canonical: Optional[str]) -> int:
    pre = _descriptors(pre_manifest)
    post = _descriptors(post_manifest)
    canon_tokens = canonical.split() if canonical else []
    if canon_tokens:
        canon_total = sum(
            1
            for descriptors in post.values()
            for descriptor in descriptors
            if _canonical_match(descriptor.rule, canon_tokens)
        )
        if canon_total != 1:
            sys.stderr.write(
                "UNSAFE: canonical rule count {} (expected exactly 1)\n".format(canon_total)
            )
            return 1
    for key in sorted(set(pre) | set(post)):
        before = pre.get(key, [])
        after = post.get(key, [])
        before_by_id = {d.rule.instance_id: d for d in before}
        after_by_id = {d.rule.instance_id: d for d in after}
        removed = [d for d in before if d.rule.instance_id not in after_by_id]
        added = [d for d in after if d.rule.instance_id not in before_by_id]
        for gone in removed:
            if not gone.rule.fp:
                sys.stderr.write(
                    "UNSAFE {}/{}: removed non-fingerprint rule {}\n".format(
                        key[0], key[1], gone.rule.instance_id
                    )
                )
                return 1
        for fresh in added:
            if not canon_tokens or not _canonical_match(fresh.rule, canon_tokens):
                sys.stderr.write(
                    "UNSAFE {}/{}: unexpected added rule {}\n".format(
                        key[0], key[1], fresh.rule.instance_id
                    )
                )
                return 1
        cursor = 0
        for old in before:
            new = after_by_id.get(old.rule.instance_id)
            if new is None:
                continue
            found = False
            for index in range(cursor, len(after)):
                if after[index].rule.instance_id == old.rule.instance_id:
                    cursor = index + 1
                    found = True
                    break
            if not found:
                sys.stderr.write(
                    "UNSAFE {}/{}: rule order changed at {}\n".format(
                        key[0], key[1], old.rule.instance_id
                    )
                )
                return 1
            if old.tokens() != new.tokens():
                sys.stderr.write(
                    "UNSAFE {}/{}: rule descriptor changed: {} -> {}\n".format(
                        key[0], key[1], old.tokens(), new.tokens()
                    )
                )
                return 1
    return 0


def main(argv: Sequence[str]) -> int:
    if len(argv) < 2:
        sys.stderr.write(
            "usage: pam_stack_model.py descriptors [--nonfp] MANIFEST\n"
            "       pam_stack_model.py fp-presence MANIFEST\n"
            "       pam_stack_model.py affected MANIFEST\n"
            "       pam_stack_model.py closure ROOTS EDGES DEPTH_CAP\n"
            "       pam_stack_model.py forward ROOTS EDGES DEPTH_CAP\n"
            "       pam_stack_model.py prove [--canonical LINE] PRE POST\n"
            "       pam_stack_model.py plan RECORDS\n"
        )
        return 3
    mode = argv[1]
    args = list(argv[2:])
    canonical = None
    nonfp = False
    if "--canonical" in args:
        spot = args.index("--canonical")
        if spot + 1 >= len(args):
            return 3
        canonical = args[spot + 1]
        del args[spot : spot + 2]
    if "--nonfp" in args:
        nonfp = True
        args.remove("--nonfp")
    try:
        if mode == "descriptors" and len(args) == 1:
            for descriptors in _descriptors(args[0]).values():
                for descriptor in descriptors:
                    if not nonfp or not descriptor.rule.fp:
                        print(descriptor.render())
            return 0
        if mode == "prove" and len(args) == 2:
            return _prove(args[0], args[1], canonical)
        if mode == "fp-presence" and len(args) == 1 and not canonical and not nonfp:
            for line in _fp_presence(args[0]):
                print(line)
            return 0
        if mode == "affected" and len(args) == 1 and not canonical and not nonfp:
            for tag in _affected_from_manifest(args[0]):
                print(tag)
            return 0
        if mode == "closure" and len(args) == 3 and not canonical and not nonfp:
            for tag in _closure(args[0], args[1], args[2]):
                print(tag)
            return 0
        if mode == "forward" and len(args) == 3 and not canonical and not nonfp:
            for tag in _forward_closure(args[0], args[1], args[2]):
                print(tag)
            return 0
        if mode == "plan" and len(args) == 1 and not canonical and not nonfp:
            for line in _plan_file(args[0]):
                sys.stdout.write(line)
            return 0
    except Unsupported as exc:
        sys.stderr.write("UNSUPPORTED PAM topology: {}\n".format(exc))
        return 2
    except (OSError, ValueError) as exc:
        sys.stderr.write("UNSUPPORTED PAM input: {}\n".format(exc))
        return 2
    return 3


if __name__ == "__main__":
    sys.exit(main(sys.argv))
