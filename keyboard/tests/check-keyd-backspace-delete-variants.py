#!/usr/bin/env python3
# SPDX-License-Identifier: MIT
# SPDX-FileCopyrightText: 2026 Samson <https://github.com/samson1357924>
"""Drift guard for the two keyd backspace-delete config variants.

The installer deploys exactly one variant at a time to /etc/keyd/cros.conf:

  * search (default): keyboard/keyd/cros.conf maps
    `backspace = delete` under [meta:M] (Search+Backspace -> Delete).
  * alt: keyboard/keyd/cros-alt-backspace-delete.conf maps the same line
    under [alt:A] instead (Alt+Backspace -> Delete).

The ONLY permitted difference between the two files is that variant block.
This script proves it section-aware:

  1. each file has exactly one `backspace = delete` assignment (exactly one
     backspace assignment in total, RHS exactly 'delete'), under its own
     section (meta:M for search, alt:A for alt) and none elsewhere (not
     under the other section, [main], or before any header), and the
     section headers themselves are exact (search: [meta:M] x1, [alt:A] x0;
     alt: [meta:M] x1, [alt:A] x1) so a stray/duplicated header FAILs even
     though the normaliser drops the [alt:A] header entry;
  2. each variant comment block is present exactly once in its own file
     and absent from the other (missing/duplicated markers FAIL closed,
     rather than the normaliser silently masking drift);
  3. the two files are identical after removing exactly the variant entries
     by parsed identity (the single own-section `backspace = delete` entry,
     the [alt:A] header entry in the alt file, and the variant comment
     lines recognised by the phrase lists below), comparing the remaining
     ordered (section, rawline) sequences -- so moving a shared binding
     into another section FAILs even though its text is unchanged. The alt
     section in the alt file must contain ONLY that single binding
     (comments/blanks allowed).

Usage:
  python3 keyboard/tests/check-keyd-backspace-delete-variants.py
  python3 keyboard/tests/check-keyd-backspace-delete-variants.py --self-test

Exit codes: 0 = PASS, 1 = FAIL (including unreadable files).
"""
import argparse
import os
import re
import sys

SEARCH_PHRASES = (
    "Search (Meta layer) + Backspace -> forward Delete",
    "is unchanged (not remapped in [main])",
    "resolves overloadt2 as a hold, so this layer mapping applies",
)
ALT_META_PHRASES = (
    "deliberately does NOT map Search+Backspace",
    "Use the --backspace-delete=search variant",
)
ALT_BLOCK_PHRASES = (
    "Alt (leftalt layer) + Backspace -> forward Delete",
    'conventional Alt+Backspace "delete previous word"',
)
VARIANT_COMMENT_PHRASES = SEARCH_PHRASES + ALT_META_PHRASES + ALT_BLOCK_PHRASES

_HEADER_RE = re.compile(r"^\[([A-Za-z][A-Za-z0-9_-]*(:[A-Za-z0-9_-]+)?)\]$")


def _is_include(trimmed):
    return (
        trimmed == "include"
        or trimmed.startswith("include ")
        or trimmed.startswith("include\t")
    )


def _parse_config(text):
    r"""Parse config text into ordered entries under the conservative contract.

    Conservative parsing contract shared by both Python parsers in this
    repository: trim space/tab from both ends of each line; a blank line is
    OK and a full-line comment is a trimmed line starting with '#'; any other
    '#' on a line is malformed (inline comments are unsupported); a header
    line is a trimmed line starting with '[' and must match exactly
    '^\[[A-Za-z][A-Za-z0-9_-]*(:[A-Za-z0-9_-]+)?\]$' (no spaces inside, no
    trailing junk); any other non-blank, non-comment line is a binding/entry
    line belonging to the current section (empty before the first header); its
    key is the trimmed text before the first '=', if any; collect every
    'backspace' assignment per section in order -- more than one in a section
    is a conflict (keyd is last-wins, so an earlier 'delete' is not effective);
    an 'include' line or an '[aliases]' header is unsupported and yields
    unknown/FAIL closed, never followed and never silently ignored.

    Returns a dict with ordered 'entries' (one per line; header entries carry
    the section they open, other entries the section in effect), 'header_counts'
    (valid headers only, by name as written inside the brackets),
    'backspace_assignments' ([(section, rhs_trimmed, lineno)] in order, for
    every line whose key is exactly 'backspace'), and 'failures': malformed /
    include / [aliases] / per-section-conflict messages naming the line.
    Malformed lines never silently re-section the following lines.
    """
    entries = []
    header_counts = {}
    assignments = []
    failures = []
    section = ""
    for lineno, raw in enumerate(text.splitlines(), 1):
        trimmed = raw.strip(" \t")
        entry = {
            "lineno": lineno,
            "kind": None,
            "section": section,
            "raw": raw,
            "trimmed": trimmed,
            "name": None,
            "key": None,
            "rhs": None,
        }
        if trimmed == "":
            entry["kind"] = "blank"
            entries.append(entry)
            continue
        if trimmed.startswith("#"):
            entry["kind"] = "comment"
            entries.append(entry)
            continue
        if "#" in trimmed:
            failures.append(
                f"line {lineno}: inline '#' is malformed under the conservative "
                f"parsing contract (full-line comments only): {trimmed!r}"
            )
            entry["kind"] = "malformed"
            entries.append(entry)
            continue
        if _is_include(trimmed):
            failures.append(
                f"line {lineno}: 'include' is unsupported and is never followed "
                f"(unknown/FAIL closed): {trimmed!r}"
            )
            entry["kind"] = "malformed"
            entries.append(entry)
            continue
        if trimmed.startswith("["):
            match = _HEADER_RE.match(trimmed)
            if match is None:
                failures.append(
                    f"line {lineno}: malformed section header (must match "
                    f"'{_HEADER_RE.pattern}' exactly, no spaces or trailing "
                    f"junk): {trimmed!r}"
                )
                entry["kind"] = "malformed"
                entries.append(entry)
                continue
            name = match.group(1)
            section = name
            entry["kind"] = "header"
            entry["section"] = name
            entry["name"] = name
            header_counts[name] = header_counts.get(name, 0) + 1
            entries.append(entry)
            if name == "aliases":
                failures.append(
                    f"line {lineno}: '[aliases]' header is unsupported "
                    f"(unknown/FAIL closed): {trimmed!r}"
                )
            continue
        entry["kind"] = "binding"
        if "=" in trimmed:
            key, rhs = (part.strip(" \t") for part in trimmed.split("=", 1))
            entry["key"] = key
            entry["rhs"] = rhs
            if key == "backspace":
                assignments.append((section, rhs, lineno))
        entries.append(entry)

    by_section = {}
    for sec, rhs, lineno in assignments:
        by_section.setdefault(sec, []).append((rhs, lineno))
    for sec, lst in by_section.items():
        if len(lst) > 1:
            failures.append(
                f"conflicting backspace assignments in section {sec!r}: {lst} "
                "(more than one 'backspace' assignment in a section is a "
                "conflict; keyd is last-wins, so an earlier 'delete' is not "
                "effective)"
            )
    return {
        "entries": entries,
        "header_counts": header_counts,
        "backspace_assignments": assignments,
        "failures": failures,
    }


def _decode_config_bytes(data):
    """Strict UTF-8 decode of a config file's bytes.

    Raises UnicodeDecodeError on non-UTF-8 input so callers can FAIL
    closed instead of crashing (or silently masking bad bytes).
    """
    return data.decode("utf-8")


def _normalised_entries(parsed, own_section, drop_alt_header):
    """Section-aware normalised (section, rawline) sequence for a parsed file.

    Removal is by parsed identity only: the entry for the single backspace
    assignment when it is exactly (own_section, RHS 'delete'), the first
    [alt:A] header entry when drop_alt_header, and variant-phrase full-line
    comments. Blank runs collapse to one ("", "") sentinel (leading blanks
    dropped, trailing blanks stripped); every non-blank remaining binding/
    header entry keeps the section it belongs to, so a binding moved across
    a header changes its tuple even when its text is unchanged. Full-line
    comments carry an empty section: they have no keyd semantics, and the
    trailing comments after the alt block legitimately sit under [alt:A]
    in the alt file but under [meta:M] in the search file (their text is
    still compared).
    """
    variant_binding_lineno = None
    assignments = parsed["backspace_assignments"]
    if len(assignments) == 1:
        sec, rhs, lineno = assignments[0]
        if sec == own_section and rhs == "delete":
            variant_binding_lineno = lineno
    alt_header_lineno = None
    if drop_alt_header:
        for entry in parsed["entries"]:
            if entry["kind"] == "header" and entry["name"] == "alt:A":
                alt_header_lineno = entry["lineno"]
                break
    out = []
    for entry in parsed["entries"]:
        if entry["lineno"] == variant_binding_lineno:
            continue
        if entry["lineno"] == alt_header_lineno:
            continue
        if entry["kind"] == "comment" and any(
            phrase in entry["trimmed"] for phrase in VARIANT_COMMENT_PHRASES
        ):
            continue
        if entry["kind"] == "blank":
            if out and out[-1] != ("", ""):
                out.append(("", ""))
            continue
        section = "" if entry["kind"] == "comment" else entry["section"]
        out.append((section, entry["raw"]))
    while out and out[-1] == ("", ""):
        out.pop()
    return out


def check_pair(search_text, alt_text):
    """Return a list of failure messages; empty means the pair is sound."""
    failures = []

    for label, text, own, other in (
        ("search variant", search_text, SEARCH_PHRASES,
         ALT_META_PHRASES + ALT_BLOCK_PHRASES),
        ("alt variant", alt_text, ALT_META_PHRASES + ALT_BLOCK_PHRASES,
         SEARCH_PHRASES),
    ):
        for phrase in own:
            count = text.count(phrase)
            if count != 1:
                failures.append(
                    f"{label}: variant marker {phrase!r} appears {count} time(s), expected exactly 1"
                )
        for phrase in other:
            count = text.count(phrase)
            if count != 0:
                failures.append(
                    f"{label}: foreign variant marker {phrase!r} appears {count} time(s), expected 0"
                )

    parsed_by_label = {}
    for label, text, own_section in (
        ("search variant", search_text, "meta:M"),
        ("alt variant", alt_text, "alt:A"),
    ):
        parsed = _parse_config(text)
        parsed_by_label[label] = (parsed, own_section)
        for failure in parsed["failures"]:
            failures.append(f"{label}: {failure}")

    # Header counts are gated explicitly: the normaliser drops the [alt:A]
    # header entry, so without this a stray/duplicated header would pass.
    search_headers = parsed_by_label["search variant"][0]["header_counts"]
    alt_headers = parsed_by_label["alt variant"][0]["header_counts"]
    if search_headers.get("meta:M", 0) != 1 or search_headers.get("alt:A", 0) != 0:
        failures.append(
            "search variant: expected [meta:M] header x1 and [alt:A] header x0, "
            f"got {search_headers}"
        )
    if alt_headers.get("meta:M", 0) != 1 or alt_headers.get("alt:A", 0) != 1:
        failures.append(
            "alt variant: expected [meta:M] header x1 and [alt:A] header x1, "
            f"got {alt_headers}"
        )

    for label, (parsed, own_section) in parsed_by_label.items():
        assignments = parsed["backspace_assignments"]
        if len(assignments) != 1:
            failures.append(
                f"{label}: expected exactly one backspace assignment in total, "
                f"under [{own_section}] with RHS exactly 'delete', got "
                f"{len(assignments)} assignment(s) {assignments}"
            )
        else:
            sec, rhs, lineno = assignments[0]
            if rhs != "delete":
                failures.append(
                    f"{label}: backspace assignment at line {lineno} under "
                    f"{sec!r} has RHS {rhs!r}, expected exactly 'delete'"
                )
            if sec != own_section:
                failures.append(
                    f"{label}: backspace assignment at line {lineno} is under "
                    f"{sec!r}, expected its own section {own_section!r} and "
                    "none elsewhere (including [main] or before any header)"
                )

    # The alt section may contain ONLY the single variant binding.
    alt_parsed = parsed_by_label["alt variant"][0]
    alt_bindings = [
        (entry["key"], entry["rhs"], entry["lineno"])
        for entry in alt_parsed["entries"]
        if entry["kind"] == "binding" and entry["section"] == "alt:A"
    ]
    if not (
        len(alt_bindings) == 1
        and alt_bindings[0][0] == "backspace"
        and alt_bindings[0][1] == "delete"
    ):
        failures.append(
            "alt variant: [alt:A] section must contain ONLY the single "
            f"'backspace = delete' binding (comments/blanks allowed), got {alt_bindings}"
        )

    search_norm = _normalised_entries(
        parsed_by_label["search variant"][0], "meta:M", False
    )
    alt_norm = _normalised_entries(alt_parsed, "alt:A", True)
    if search_norm != alt_norm:
        detail = "normalised files differ"
        for idx, (left, right) in enumerate(zip(search_norm, alt_norm)):
            if left != right:
                detail = f"first difference at normalised line {idx + 1}: {left!r} != {right!r}"
                break
        else:
            detail = (
                f"normalised line counts differ: search={len(search_norm)} alt={len(alt_norm)}"
            )
        failures.append(f"variants drifted apart outside the variant block ({detail})")

    return failures


def _fixture_search():
    return (
        "[ids]\n"
        "0001:0001\n"
        "\n"
        "[main]\n"
        "leftmeta = overloadt2(meta, capslock, 200)\n"
        "\n"
        "[meta:M]\n"
        "volumeup = f10\n"
        "# Search (Meta layer) + Backspace -> forward Delete. Plain Backspace alone\n"
        "# is unchanged (not remapped in [main]); pressing it while Search is down\n"
        "# resolves overloadt2 as a hold, so this layer mapping applies.\n"
        "backspace = delete\n"
        "\n"
        "# GNOME Wayland note\n"
    )


def _fixture_alt():
    return (
        "[ids]\n"
        "0001:0001\n"
        "\n"
        "[main]\n"
        "leftmeta = overloadt2(meta, capslock, 200)\n"
        "\n"
        "[meta:M]\n"
        "volumeup = f10\n"
        "# NOTE: this variant deliberately does NOT map Search+Backspace to Delete.\n"
        "# Use the --backspace-delete=search variant (cros.conf) for that.\n"
        "\n"
        "# Alt (leftalt layer) + Backspace -> forward Delete. NOTE: this replaces the\n"
        '# conventional Alt+Backspace "delete previous word" (readline/shell) behaviour.\n'
        "[alt:A]\n"
        "backspace = delete\n"
        "\n"
        "# GNOME Wayland note\n"
    )


def run_self_test():
    """Synthetic in-memory fixtures proving the guard is sensitive."""
    search = _fixture_search()
    alt = _fixture_alt()
    # P2-1 counterexamples: the alt block (or just its header) moved before a
    # shared meta binding flips that binding's section to alt:A. Header
    # counts, backspace counts and marker counts all stay correct.
    alt_block_before_volumeup = alt.replace(
        "[alt:A]\nbackspace = delete\n", ""
    ).replace("volumeup = f10\n", "[alt:A]\nbackspace = delete\nvolumeup = f10\n")
    alt_header_before_volumeup = alt.replace("[alt:A]\n", "").replace(
        "volumeup = f10\n", "[alt:A]\nvolumeup = f10\n"
    )
    # The fixtures' first meta binding is volumeup; give both files a
    # shared `back = f1` first binding, then move the alt block before it.
    search_with_back = search.replace(
        "volumeup = f10\n", "back = f1\nvolumeup = f10\n"
    )
    alt_block_before_back = alt.replace(
        "volumeup = f10\n", "back = f1\nvolumeup = f10\n"
    ).replace("[alt:A]\nbackspace = delete\n", "").replace(
        "back = f1\n", "[alt:A]\nbackspace = delete\nback = f1\n"
    )
    search_delete_in_main = search.replace("backspace = delete\n", "").replace(
        "leftmeta = overloadt2(meta, capslock, 200)\n",
        "leftmeta = overloadt2(meta, capslock, 200)\nbackspace = delete\n",
    )
    search_dup_conflict = search.replace(
        "backspace = delete\n", "backspace = delete\nbackspace = backspace\n"
    )
    alt_dup_conflict = alt.replace(
        "backspace = delete\n", "backspace = delete\nbackspace = backspace\n"
    )
    cases = (
        ("good pair passes", search, alt, True),
        ("drifted copy fails", search, alt.replace("volumeup = f10", "volumeup = f11"), False),
        ("missing search mapping fails", search.replace("backspace = delete\n", ""), alt, False),
        ("missing alt marker fails", search,
         alt.replace(ALT_BLOCK_PHRASES[0], "Alt Backspace variant"), False),
        ("duplicated search mapping fails", search + "backspace = delete\n", alt, False),
        ("both mappings in alt file fails",
         search, alt.replace("volumeup = f10\n", "volumeup = f10\nbackspace = delete\n"), False),
        ("stray [alt:A] header in search fails", search + "\n[alt:A]\n", alt, False),
        ("duplicated [alt:A] header in alt fails", search, alt + "\n[alt:A]\n", False),
        ("trailing comments on mapping/header fail",
         search.replace("backspace = delete\n", "backspace = delete # forward Delete\n"),
         alt.replace("[alt:A]\n", "[alt:A] # alt layer\n")
            .replace("backspace = delete\n", "backspace = delete # fwd\n"),
         False),
        ("alt block moved before volumeup fails", search, alt_block_before_volumeup, False),
        ("alt header-only moved before volumeup fails", search, alt_header_before_volumeup, False),
        ("alt block moved before back fails", search_with_back, alt_block_before_back, False),
        ("backspace = delete garbage fails",
         search.replace("backspace = delete\n", "backspace = delete garbage\n"), alt, False),
        ("backspace = delete#x fails",
         search.replace("backspace = delete\n", "backspace = delete#x\n"), alt, False),
        ("[ meta:M ] header fails",
         search.replace("[meta:M]\n", "[ meta:M ]\n"), alt, False),
        ("[meta:M] junk header fails",
         search.replace("[meta:M]\n", "[meta:M] junk\n"), alt, False),
        ("[alt:A] # x header fails",
         search, alt.replace("[alt:A]\n", "[alt:A] # x\n"), False),
        ("conflicting duplicate backspace in search fails", search_dup_conflict, alt, False),
        ("symmetric conflicting duplicates in both files fail",
         search_dup_conflict, alt_dup_conflict, False),
        ("delete in [main] fails", search_delete_in_main, alt, False),
        ("include line fails", search + "include extra.conf\n", alt, False),
        ("[aliases] header fails", search + "\n[aliases]\nfoo = bar\n", alt, False),
    )
    failures = []
    for label, search_text, alt_text, want_ok in cases:
        got_failures = check_pair(search_text, alt_text)
        ok = (not got_failures) == want_ok
        print(f"  {'PASS' if ok else 'FAIL'}  {label}: failures={got_failures}")
        if not ok:
            failures.append(label)
    # Non-UTF-8 bytes must raise (caught as a clean FAIL in main), never be
    # silently decoded with replacement characters.
    try:
        _decode_config_bytes(b"\xff\xfe not utf-8")
    except UnicodeDecodeError:
        print("  PASS  non-UTF-8 config bytes raise UnicodeDecodeError")
    else:
        print("  FAIL  non-UTF-8 config bytes raise UnicodeDecodeError: no exception")
        failures.append("non-UTF-8 decode pin")
    if failures:
        print(f"SELF-TEST=FAIL ({', '.join(failures)})")
        return 1
    print(f"SELF-TEST=PASS ({len(cases)} cases)")
    return 0


def main(argv=None):
    parser = argparse.ArgumentParser(
        description="Drift guard for the keyd backspace-delete config variants."
    )
    parser.add_argument(
        "--self-test", action="store_true",
        help="run synthetic in-memory fixtures proving the guard works, and exit",
    )
    args = parser.parse_args(argv)
    if args.self_test:
        return run_self_test()

    keyd_dir = os.path.join(
        os.path.dirname(os.path.dirname(os.path.abspath(__file__))), "keyd"
    )
    search_path = os.path.join(keyd_dir, "cros.conf")
    alt_path = os.path.join(keyd_dir, "cros-alt-backspace-delete.conf")
    try:
        with open(search_path, "rb") as fh:
            search_text = _decode_config_bytes(fh.read())
        with open(alt_path, "rb") as fh:
            alt_text = _decode_config_bytes(fh.read())
    except (OSError, UnicodeDecodeError) as exc:
        print(f"FAIL: cannot read keyd variant config ({exc})")
        print("RESULT=FAIL")
        return 1

    failures = check_pair(search_text, alt_text)
    if failures:
        for failure in failures:
            print(f"FAIL: {failure}")
        print("RESULT=FAIL")
        return 1
    print("PASS: search variant maps backspace = delete exactly once under [meta:M]")
    print("PASS: alt variant maps backspace = delete exactly once under [alt:A]")
    print("PASS: variants are identical outside the variant block")
    print("RESULT=PASS")
    return 0


if __name__ == "__main__":
    sys.exit(main())
