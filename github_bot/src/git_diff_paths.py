# SPDX-License-Identifier: MIT
# SPDX-FileCopyrightText: 2026 Samson <https://github.com/samson1357924>
"""Shared ``diff --git`` header path decoding for the runner and orchestrator.

Git C-quotes paths containing non-ASCII/control/quote characters (octal
escapes for raw UTF-8 bytes) and may emit mixed headers such as a quoted
a-side with a bare b-side (a rename from a non-ASCII name to a plain one).
Both callers need exactly the same candidate semantics, so the decoder
lives here once: candidates are preference-ordered, the b-side is never
empty, and no space is ever stripped (filenames may begin/end with spaces,
and a quoted-a/bare-b remainder is taken verbatim after one separator).
"""

from __future__ import annotations

import re

_GIT_QUOTED_TOKEN_RE = re.compile(r'"((?:\\.|[^"\\])*)"')


def decode_c_quoted_token(content: str) -> str:
    """Decode the inside of a git C-style quoted path token to a str.

    Octal escapes (``\\303``) become raw bytes and simple escapes (``\\"``,
    ``\\\\``, ``\\t``, ``\\n`` ...) their characters; the resulting byte
    string is then UTF-8 decoded with errors="replace", matching how git
    quotes non-ASCII paths (and keeping lone surrogates from raising).
    """
    raw = bytearray()
    i = 0
    simple_escapes = {'"': b'"', "\\": b"\\", "a": b"\a", "b": b"\b", "f": b"\f", "n": b"\n", "r": b"\r", "t": b"\t", "v": b"\v"}
    while i < len(content):
        char = content[i]
        if char != "\\" or i + 1 >= len(content):
            raw.extend(char.encode("utf-8", errors="replace"))
            i += 1
            continue
        nxt = content[i + 1]
        if nxt in simple_escapes:
            raw.extend(simple_escapes[nxt])
            i += 2
        elif nxt in "01234567":
            j = i + 1
            while j < len(content) and j < i + 4 and content[j] in "01234567":
                j += 1
            raw.append(int(content[i + 1 : j], 8) & 0xFF)
            i = j
        else:
            raw.extend(nxt.encode("utf-8", errors="replace"))
            i += 2
    return raw.decode("utf-8", errors="replace")


def _bare_candidates(rest: str) -> list[tuple[str | None, str]]:
    """Candidates at every `` b/`` occurrence of a bare header remainder.

    The a-side is ``rest[2:idx]`` when the remainder starts ``a/`` (never
    stripped: filenames may start/end with a space), else None. Empty
    b-sides are dropped; a lone ``b/...`` remainder yields ``(None, ...)``.
    """
    candidates: list[tuple[str | None, str]] = []
    start = 0
    while True:
        idx = rest.find(" b/", start)
        if idx == -1:
            break
        b_path = rest[idx + 3 :]
        if b_path:
            a_path = rest[2:idx] if rest.startswith("a/") else None
            candidates.append((a_path, b_path))
        start = idx + 1
    if not candidates and rest.startswith("b/") and rest[2:]:
        candidates.append((None, rest[2:]))
    return candidates


def parse_diff_header_candidates(header: str) -> list[tuple[str | None, str]]:
    """Return preference-ordered (a_path, b_path) candidates for a header.

    Accepts a full ``diff --git ...`` line or a scanner-loop chunk whose
    ``diff --git `` prefix was already consumed. Only trailing CR/LF are
    stripped, never spaces. Cases, in preference order:

    1. Both quoted: a second quoted token decoding to ``b/...`` gives the
       single candidate of the two decoded paths.
    2. Quoted-a / bare-b: the bare remainder after the quoted a-token
       (exactly one separator space, then ``b/``) is taken verbatim, so
       repeated/trailing spaces in the destination survive exactly.
    3. Bare-a / quoted-b: the quoted ``b/...`` token wins; the bare a-side
       is the text before it minus exactly one separator space (then a
       leading ``a/`` if present), followed by bare-split candidates.
    4. Both bare / fallback: bare-split candidates (see
       ``_bare_candidates``).

    The b-side is never empty and candidates are deduped.
    """
    rest = (header or "").rstrip("\r\n")
    if rest.startswith("diff --git "):
        rest = rest[len("diff --git ") :]

    matches = list(_GIT_QUOTED_TOKEN_RE.finditer(rest))
    decoded = [decode_c_quoted_token(match.group(1)) for match in matches]

    def _a_side(token: str) -> str:
        return token[2:] if token.startswith("a/") else token

    candidates: list[tuple[str | None, str]] = []
    if rest.startswith('"') and matches and matches[0].start() == 0:
        # Case 1: both quoted.
        if len(matches) >= 2 and decoded[1].startswith("b/") and decoded[1][2:]:
            candidates.append((_a_side(decoded[0]), decoded[1][2:]))
        # Case 2: quoted-a / bare-b, with no b/-quoted token anywhere.
        elif not any(token.startswith("b/") for token in decoded):
            remainder = rest[matches[0].end() :]
            if remainder.startswith(" b/") and remainder[3:]:
                candidates.append((_a_side(decoded[0]), remainder[3:]))

    if not candidates:
        # Case 3: bare-a / quoted-b (or a b-quoted token beyond the first).
        for match, token in zip(matches, decoded):
            if token.startswith("b/") and token[2:]:
                prefix = rest[: match.start()]
                if prefix.endswith(" "):
                    prefix = prefix[:-1]
                a_path = prefix[2:] if prefix.startswith("a/") else prefix
                candidates.append((a_path, token[2:]))
                candidates.extend(_bare_candidates(rest))
                break

    if not candidates:
        # Case 4: both bare / fallback.
        candidates.extend(_bare_candidates(rest))

    deduped: list[tuple[str | None, str]] = []
    seen: set[tuple[str | None, str]] = set()
    for candidate in candidates:
        if candidate[1] and candidate not in seen:
            seen.add(candidate)
            deduped.append(candidate)
    return deduped


def _choose(
    candidates: list[tuple[str | None, str]],
    known_files: set[str] | None,
) -> tuple[str | None, str] | None:
    """Choose one candidate, preferring ground truth then identical a/b paths.

    With ground truth (``known_files``): filter to b-sides in it, prefer an
    a == b candidate among those, else the first filtered; if none survive,
    fall through to preferring a == b overall, else the first candidate.
    Without ground truth: prefer a == b, else the first candidate.
    """
    usable = [(a_path, b_path) for a_path, b_path in candidates if b_path]
    if not usable:
        return None
    pool = usable
    if known_files is not None:
        in_known = [(a_path, b_path) for a_path, b_path in usable if b_path in known_files]
        if in_known:
            pool = in_known
    equal = [(a_path, b_path) for a_path, b_path in pool if a_path is not None and a_path == b_path]
    if equal:
        return equal[0]
    return pool[0]


def b_paths(diff_text: str, changed_files: list[str] | None = None) -> list[str]:
    """Extract b-side paths from every ``diff --git`` header in ``diff_text``.

    ``changed_files`` is ground-truth fetched file list, when known: it
    disambiguates unquoted headers whose a/b split is otherwise ambiguous.
    Trailing CR is handled per header; spaces are never stripped.
    """
    known_files = set(changed_files) if changed_files is not None else None
    paths: list[str] = []
    for line in diff_text.split("\n"):
        if not line.startswith("diff --git "):
            continue
        chosen = _choose(parse_diff_header_candidates(line), known_files)
        if chosen is not None:
            paths.append(chosen[1])
    return paths


def header_b_path(header_line: str, changed_files: list[str] | set[str] | None = None) -> str:
    """Chosen b-side path for one header (full line or prefix-consumed chunk).

    Falls back to ``"unknown"`` when the header yields no candidate (the
    scanner only needs a string to match on).
    """
    chosen = _choose(
        parse_diff_header_candidates(header_line),
        (changed_files if isinstance(changed_files, set) else set(changed_files))
        if changed_files is not None else None,
    )
    return chosen[1] if chosen is not None else "unknown"
