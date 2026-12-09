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

  1. each file has exactly one `backspace = delete`, under its own section
     (meta:M for search, alt:A for alt) and none under the other, and the
     section headers themselves are exact (search: [meta:M] x1, [alt:A] x0;
     alt: [meta:M] x1, [alt:A] x1) so a stray/duplicated header FAILs even
     though the normaliser drops [alt:A] lines;
  2. each variant comment block is present exactly once in its own file
     and absent from the other (missing/duplicated markers FAIL closed,
     rather than the normaliser silently masking drift);
  3. the two files are identical after removing exactly the variant lines
     (the `backspace = delete` line, the [alt:A] header, and the variant
     comment lines recognised by the phrase lists below).

Usage:
  python3 keyboard/tests/check-keyd-backspace-delete-variants.py
  python3 keyboard/tests/check-keyd-backspace-delete-variants.py --self-test

Exit codes: 0 = PASS, 1 = FAIL (including unreadable files).
"""
import argparse
import os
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


def _normalised(line):
    return "".join(line.split())


def _without_comment(line):
    """Line with any trailing `#...` comment stripped (then trimmed).

    Matches keyd's own comment handling (and the installer's --check awk
    helper) for recognising headers/mappings such as
    `backspace = delete # note` or `[alt:A] # note`; a full-line comment
    reduces to "" and never matches. Config values here contain no '#',
    so the first '#' always starts the comment.
    """
    return line.split("#", 1)[0].strip()


def _decode_config_bytes(data):
    """Strict UTF-8 decode of a config file's bytes.

    Raises UnicodeDecodeError on non-UTF-8 input so callers can FAIL
    closed instead of crashing (or silently masking bad bytes).
    """
    return data.decode("utf-8")


def parse_backspace_delete_counts(text):
    """Map section name (inside [...]) -> `backspace = delete` line count."""
    counts = {}
    section = ""
    for raw in text.splitlines():
        line = _without_comment(raw)
        if line.startswith("[") and line.endswith("]"):
            section = line[1:-1].strip()
            counts.setdefault(section, 0)
        elif _normalised(line) == "backspace=delete":
            counts[section] = counts.get(section, 0) + 1
    return counts


def parse_section_header_counts(text):
    """Map section name (inside [...]) -> header line count in `text`."""
    counts = {}
    for raw in text.splitlines():
        line = _without_comment(raw)
        if line.startswith("[") and line.endswith("]"):
            name = line[1:-1].strip()
            counts[name] = counts.get(name, 0) + 1
    return counts


def normalise_variant_lines(text):
    """Drop exactly the variant lines, then collapse blank-line runs.

    Removed: `backspace = delete` (any spacing), the `[alt:A]` header, and
    comment lines containing any known variant phrase. Blank runs collapse
    to one blank line because the alt block leaves an extra separator blank
    where the search block has none.
    """
    out = []
    for raw in text.splitlines():
        stripped = raw.strip()
        code = _without_comment(raw)
        if _normalised(code) == "backspace=delete":
            continue
        if _normalised(code) == "[alt:A]":
            continue
        if stripped.startswith("#") and any(
            phrase in stripped for phrase in VARIANT_COMMENT_PHRASES
        ):
            continue
        if stripped == "":
            if out and out[-1].strip() != "":
                out.append("")
            continue
        out.append(raw)
    while out and out[-1].strip() == "":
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

    # Header counts are gated explicitly: the normaliser drops every
    # [alt:A] line, so without this a stray/duplicated header would pass.
    search_headers = parse_section_header_counts(search_text)
    alt_headers = parse_section_header_counts(alt_text)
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

    search_counts = parse_backspace_delete_counts(search_text)
    alt_counts = parse_backspace_delete_counts(alt_text)
    if search_counts.get("meta:M", 0) != 1 or search_counts.get("alt:A", 0) != 0:
        failures.append(
            "search variant: expected exactly one `backspace = delete` under "
            f"[meta:M] and none under [alt:A], got {search_counts}"
        )
    if alt_counts.get("alt:A", 0) != 1 or alt_counts.get("meta:M", 0) != 0:
        failures.append(
            "alt variant: expected exactly one `backspace = delete` under "
            f"[alt:A] and none under [meta:M], got {alt_counts}"
        )
    for label, counts in (("search variant", search_counts), ("alt variant", alt_counts)):
        total = sum(counts.values())
        if total != 1:
            failures.append(
                f"{label}: expected exactly one `backspace = delete` in total, got {total} ({counts})"
            )

    search_norm = normalise_variant_lines(search_text)
    alt_norm = normalise_variant_lines(alt_text)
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
        ("trailing comments on mapping and header pass",
         search.replace("backspace = delete\n", "backspace = delete # forward Delete\n"),
         alt.replace("[alt:A]\n", "[alt:A] # alt layer\n")
            .replace("backspace = delete\n", "backspace = delete # fwd\n"),
         True),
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
