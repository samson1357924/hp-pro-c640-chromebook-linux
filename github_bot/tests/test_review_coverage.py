# SPDX-License-Identifier: MIT
# SPDX-FileCopyrightText: 2026 Samson <https://github.com/samson1357924>
"""Regression tests for path identity and review coverage reporting."""

from __future__ import annotations

import sys
import unittest
from pathlib import Path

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

    def test_changed_filenames_escape_cr_and_lf_in_prompt(self) -> None:
        diff = "diff --git a/docs/x.md b/docs/x.md\n@@ -0,0 +1 @@\n+text\n"
        orch, stub = _make_stub_orchestrator(_approve_replies_for_pipeline())
        orch.run_pr_review(_review_context(diff, changed_files=["line\nbreak\r.md"]))
        payload = stub.call_model.call_args_list[0].args[1][1]["content"]
        self.assertIn("line\\nbreak\\r.md", payload)
        self.assertNotIn("line\nbreak\r.md", payload)


if __name__ == "__main__":
    unittest.main()
