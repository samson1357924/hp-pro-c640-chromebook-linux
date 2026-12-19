# SPDX-License-Identifier: MIT
# SPDX-FileCopyrightText: 2026 Samson <https://github.com/samson1357924>
"""Regression tests for path identity and review coverage reporting."""

from __future__ import annotations

import sys
import unittest
from pathlib import Path
from unittest import mock

SRC_DIR = Path(__file__).resolve().parents[1] / "src"
if str(SRC_DIR) not in sys.path:
    sys.path.insert(0, str(SRC_DIR))

from agent_orchestrator import _diff_header_b_path  # noqa: E402
from test_bot import (  # noqa: E402
    _approve_replies_for_pipeline,
    _make_stub_orchestrator,
    _review_context,
)


class TestReviewCoverage(unittest.TestCase):
    def test_scanner_uses_reconciled_path_for_ambiguous_rename(self) -> None:
        header = "diff --git a/x b/y.c b/fingerprint/driver/evil.c"
        self.assertEqual(_diff_header_b_path(header, ["fingerprint/driver/evil.c"]), "fingerprint/driver/evil.c")
        diff = header + "\nindex 1..2 100644\n--- a/x b/y.c\n+++ b/fingerprint/driver/evil.c\n@@ -0,0 +1 @@\n+ec->cmd = 100;\n"
        orch, _ = _make_stub_orchestrator(_approve_replies_for_pipeline())
        report = orch.run_pr_review(_review_context(diff, changed_files=["fingerprint/driver/evil.c"]))
        self.assertIn("C640-EC-001", report)
        self.assertIn("fingerprint/driver/evil.c", report)

    def test_binary_file_is_visible_and_prevents_approval_in_mixed_diff(self) -> None:
        diff = (
            "diff --git a/docs/x.md b/docs/x.md\nindex 1..2 100644\n"
            "--- a/docs/x.md\n+++ b/docs/x.md\n@@ -0,0 +1 @@\n+text\n"
            "diff --git a/image.png b/image.png\nindex 1..2 100644\n"
            "Binary files a/image.png and b/image.png differ\n"
        )
        orch, _ = _make_stub_orchestrator(_approve_replies_for_pipeline())
        report = orch.run_pr_review(_review_context(diff, changed_files=["docs/x.md", "image.png"]))
        self.assertIn("INCOMPLETE", report)
        self.assertIn("OPAQUE / UNREVIEWED (image.png; cannot approve)", report)

    def test_opaque_coverage_does_not_override_negative_verdict(self) -> None:
        diff = "diff --git a/image.png b/image.png\nBinary files a/image.png and b/image.png differ\n"
        replies = [
            "### Review\n- **Verdict**: NEEDS_CHANGES\nA blocking concern.\n",
            *_approve_replies_for_pipeline()[1:],
        ]
        orch, _ = _make_stub_orchestrator(replies)
        report = orch.run_pr_review(_review_context(diff, changed_files=["image.png"]))
        self.assertIn("NEEDS CHANGES", report)
        self.assertIn("OPAQUE / UNREVIEWED (image.png; cannot approve)", report)

    def test_submodule_bump_is_opaque_and_prevents_approval(self) -> None:
        full_old = "1" * 40
        full_new = "2" * 40
        cases = {
            "real-git-bump": (
                "diff --git a/vendor/sub b/vendor/sub\n"
                f"index {full_old}..{full_new} 160000\n"
                "--- a/vendor/sub\n"
                "+++ b/vendor/sub\n"
                "@@ -1 +1 @@\n"
                f"-Subproject commit {full_old}\n"
                f"+Subproject commit {full_new}\n"
            ),
            "api-fixture-bump": (
                "diff --git a/vendor/sub b/vendor/sub\n"
                "--- a/vendor/sub\n"
                "+++ b/vendor/sub\n"
                "@@ -1 +1 @@\n"
                "-Subproject commit 1111111\n"
                "+Subproject commit 2222222\n"
            ),
            "added-submodule": (
                "diff --git a/vendor/sub b/vendor/sub\n"
                "new file mode 160000\n"
                f"index 0000000..{full_new[:7]}\n"
                "--- /dev/null\n"
                "+++ b/vendor/sub\n"
                "@@ -0,0 +1 @@\n"
                f"+Subproject commit {full_new}\n"
            ),
            "removed-submodule": (
                "diff --git a/vendor/sub b/vendor/sub\n"
                "deleted file mode 160000\n"
                f"index {full_old[:7]}..0000000\n"
                "--- a/vendor/sub\n"
                "+++ /dev/null\n"
                "@@ -1 +0,0 @@\n"
                f"-Subproject commit {full_old}\n"
            ),
        }
        for label, diff in cases.items():
            with self.subTest(case=label):
                orch, _ = _make_stub_orchestrator(_approve_replies_for_pipeline())
                report = orch.run_pr_review(_review_context(diff, changed_files=["vendor/sub"]))
                self.assertIn("INCOMPLETE", report)
                self.assertNotIn("✅ **APPROVED**", report)
                self.assertIn("OPAQUE / UNREVIEWED (vendor/sub; cannot approve)", report)

    def test_submodule_opaque_does_not_override_negative_verdict(self) -> None:
        full_old = "1" * 40
        full_new = "2" * 40
        diff = (
            "diff --git a/vendor/sub b/vendor/sub\n"
            f"index {full_old}..{full_new} 160000\n"
            "--- a/vendor/sub\n"
            "+++ b/vendor/sub\n"
            "@@ -1 +1 @@\n"
            f"-Subproject commit {full_old}\n"
            f"+Subproject commit {full_new}\n"
        )
        replies = [
            "### Review\n- **Verdict**: NEEDS_CHANGES\nA blocking concern.\n",
            *_approve_replies_for_pipeline()[1:],
        ]
        orch, _ = _make_stub_orchestrator(replies)
        report = orch.run_pr_review(_review_context(diff, changed_files=["vendor/sub"]))
        self.assertIn("❌ **NEEDS CHANGES**", report)
        self.assertNotIn("✅ **APPROVED**", report)
        self.assertIn("OPAQUE / UNREVIEWED (vendor/sub; cannot approve)", report)

    def test_submodule_log_bump_alone_is_opaque(self) -> None:
        # Real-git shapes (verified): --submodule=log bump is a preamble-only
        # "Submodule <path> a..b:" line with commit subjects indented under
        # it; --submodule=diff emits the same preamble line followed by the
        # submodule's inner diff, with no 160000 header in either format.
        cases = {
            "log-bump-alone": "Submodule vendor/sub 9224a1e..93da48a:\n  > c2\n",
            "diff-bump-preamble": (
                "Submodule vendor/sub 9224a1e..93da48a:\n"
                "diff --git a/vendor/sub/f.txt b/vendor/sub/f.txt\n"
                "index 1111111..2222222 100644\n"
                "--- a/vendor/sub/f.txt\n"
                "+++ b/vendor/sub/f.txt\n"
                "@@ -1 +1 @@\n"
                "-c1\n"
                "+c2\n"
            ),
        }
        for label, diff in cases.items():
            with self.subTest(case=label):
                orch, _ = _make_stub_orchestrator(_approve_replies_for_pipeline())
                report = orch.run_pr_review(_review_context(diff, changed_files=["vendor/sub"]))
                self.assertIn("INCOMPLETE", report)
                self.assertNotIn("✅ **APPROVED**", report)
                self.assertIn("OPAQUE / UNREVIEWED (vendor/sub; cannot approve)", report)

    def test_submodule_log_add_and_remove_shapes_are_opaque(self) -> None:
        # Real-git --submodule=log add/remove: the .gitmodules section comes
        # first, then a trailing column-0 Submodule line (no 160000 header).
        cases = {
            "added": (
                "diff --git a/.gitmodules b/.gitmodules\n"
                "new file mode 100644\n"
                "index 0000000..08eb445\n"
                "--- /dev/null\n"
                "+++ b/.gitmodules\n"
                "@@ -0,0 +1,3 @@\n"
                '+[submodule "vendor/sub"]\n'
                "+\tpath = vendor/sub\n"
                "+\turl = ../sub-src\n"
                "Submodule vendor/sub 0000000...9224a1e (new submodule)\n"
            ),
            "removed": (
                "diff --git a/.gitmodules b/.gitmodules\n"
                "index 08eb445..e69de29 100644\n"
                "--- a/.gitmodules\n"
                "+++ b/.gitmodules\n"
                "@@ -1,3 +0,0 @@\n"
                '-[submodule "vendor/sub"]\n'
                "-\tpath = vendor/sub\n"
                "-\turl = ../sub-src\n"
                "Submodule vendor/sub 93da48a...0000000 (submodule deleted)\n"
            ),
        }
        for label, diff in cases.items():
            with self.subTest(case=label):
                orch, _ = _make_stub_orchestrator(_approve_replies_for_pipeline())
                report = orch.run_pr_review(
                    _review_context(diff, changed_files=[".gitmodules", "vendor/sub"])
                )
                self.assertIn("INCOMPLETE", report)
                self.assertNotIn("✅ **APPROVED**", report)
                self.assertIn("OPAQUE / UNREVIEWED (vendor/sub; cannot approve)", report)

    def test_submodule_log_line_after_gitmodules_section_names_submodule(self) -> None:
        # Mixed shape: a modified-.gitmodules section, then the log bump line
        # falls into that section's lines. Coverage must name the grounded
        # submodule path, not .gitmodules (whose own diff is reviewable).
        diff = (
            "diff --git a/.gitmodules b/.gitmodules\n"
            "index 1111111..2222222 100644\n"
            "--- a/.gitmodules\n"
            "+++ b/.gitmodules\n"
            "@@ -1,3 +1,3 @@\n"
            ' [submodule "vendor/sub"]\n'
            " \tpath = vendor/sub\n"
            "-\turl = ../old\n"
            "+\turl = ../new\n"
            "Submodule vendor/sub 9224a1e..93da48a:\n"
            "  > c2\n"
        )
        orch, _ = _make_stub_orchestrator(_approve_replies_for_pipeline())
        report = orch.run_pr_review(_review_context(diff, changed_files=[".gitmodules", "vendor/sub"]))
        self.assertIn("INCOMPLETE", report)
        self.assertNotIn("✅ **APPROVED**", report)
        self.assertIn("OPAQUE / UNREVIEWED (vendor/sub; cannot approve)", report)
        self.assertNotIn("OPAQUE / UNREVIEWED (.gitmodules", report)

    def test_quoted_submodule_log_text_line_is_not_opaque(self) -> None:
        # Control: an added content line is +/-prefixed, so a quoted
        # "Submodule ..." text line in a regular file must not false-positive.
        diff = (
            "diff --git a/docs/guide.md b/docs/guide.md\n"
            "index 1111111..2222222 100644\n"
            "--- a/docs/guide.md\n"
            "+++ b/docs/guide.md\n"
            "@@ -1 +1,2 @@\n"
            " context\n"
            "+Submodule vendor/sub abc..def:\n"
        )
        orch, _ = _make_stub_orchestrator(_approve_replies_for_pipeline())
        report = orch.run_pr_review(_review_context(diff, changed_files=["docs/guide.md"]))
        self.assertIn("✅ **APPROVED**", report)
        self.assertNotIn("OPAQUE", report)

    def test_submodule_index_uppercase_hex_and_trailing_cr_is_opaque(self) -> None:
        # Hardened index match: A-F hex plus trailing whitespace/CR (from a
        # CRLF transport) must still flag 160000 with no Subproject lines.
        diff = (
            "diff --git a/vendor/sub b/vendor/sub\n"
            "index ABCDEF0..123ABCD 160000 \r\n"
            "--- a/vendor/sub\n"
            "+++ b/vendor/sub\n"
        )
        orch, _ = _make_stub_orchestrator(_approve_replies_for_pipeline())
        report = orch.run_pr_review(_review_context(diff, changed_files=["vendor/sub"]))
        self.assertIn("INCOMPLETE", report)
        self.assertNotIn("✅ **APPROVED**", report)
        self.assertIn("OPAQUE / UNREVIEWED (vendor/sub; cannot approve)", report)

    def test_runner_pins_submodule_short_in_git_diff_argv(self) -> None:
        import github_runner

        git_calls: list[list[str]] = []

        def fake_git(cmd, **kwargs):
            git_calls.append(list(cmd))
            return "docs/x.md\n" if "--name-only" in cmd else "diff\n"

        with mock.patch("github_runner.subprocess.check_output", side_effect=fake_git):
            github_runner._git_diff_between_shas("a" * 40, "b" * 40)

        diff_calls = [c for c in git_calls if c[:2] == ["git", "diff"]]
        self.assertEqual(len(diff_calls), 2)
        for cmd in diff_calls:
            self.assertIn("--submodule=short", cmd)
            self.assertIn("--ignore-submodules=none", cmd)

    def test_literal_subproject_text_line_is_not_opaque(self) -> None:
        diff = (
            "diff --git a/docs/guide.md b/docs/guide.md\n"
            "index 1111111..2222222 100644\n"
            "--- a/docs/guide.md\n"
            "+++ b/docs/guide.md\n"
            "@@ -1,2 +1,3 @@\n"
            " -Subproject commit cafef00dcafef00d quoted context\n"
            "+-Subproject commit deadbeefdeadbeef added quoted text\n"
            " trailing context\n"
        )
        orch, _ = _make_stub_orchestrator(_approve_replies_for_pipeline())
        report = orch.run_pr_review(_review_context(diff, changed_files=["docs/guide.md"]))
        self.assertIn("✅ **APPROVED**", report)
        self.assertNotIn("OPAQUE", report)

    def test_mode_only_change_is_not_opaque(self) -> None:
        cases = {
            "mode-only": (
                "diff --git a/scripts/run.sh b/scripts/run.sh\n"
                "old mode 100644\n"
                "new mode 100755\n",
                ["scripts/run.sh"],
            ),
            "rename-only-submodule": (
                "diff --git a/vendor/sub b/vendor/sub-renamed\n"
                "similarity index 100%\n"
                "rename from vendor/sub\n"
                "rename to vendor/sub-renamed\n",
                ["vendor/sub-renamed"],
            ),
        }
        for label, (diff, changed_files) in cases.items():
            with self.subTest(case=label):
                orch, _ = _make_stub_orchestrator(_approve_replies_for_pipeline())
                report = orch.run_pr_review(_review_context(diff, changed_files=changed_files))
                self.assertIn("✅ **APPROVED**", report)
                self.assertNotIn("OPAQUE", report)

    def test_changed_filenames_escape_cr_and_lf_in_prompt(self) -> None:
        diff = "diff --git a/docs/x.md b/docs/x.md\n@@ -0,0 +1 @@\n+text\n"
        orch, stub = _make_stub_orchestrator(_approve_replies_for_pipeline())
        orch.run_pr_review(_review_context(diff, changed_files=["line\nbreak\r.md"]))
        payload = stub.call_model.call_args_list[0].args[1][1]["content"]
        self.assertIn("line\\nbreak\\r.md", payload)
        self.assertNotIn("line\nbreak\r.md", payload)


if __name__ == "__main__":
    unittest.main()
