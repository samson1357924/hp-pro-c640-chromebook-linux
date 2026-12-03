# SPDX-License-Identifier: MIT
# SPDX-FileCopyrightText: 2026 Samson <https://github.com/samson1357924>
"""GitHub Actions entry point and REST API dispatcher for HP Pro c640 Linux AI Bot."""

from __future__ import annotations

import argparse
import json
import os
import subprocess
import sys
import urllib.error
import urllib.parse
import urllib.request
from pathlib import Path
from typing import Any

from agent_orchestrator import (
    AgentOrchestrator,
    IssueContext,
    ReviewContext,
)
from llm_client import LLMClient

BOT_DIR = Path(__file__).resolve().parents[1]


class GitHubAPIClient:
    """Lightweight GitHub REST API client using standard library."""

    def __init__(self, repo: str, token: str) -> None:
        self.repo = repo
        self.token = token
        self.base_url = f"https://api.github.com/repos/{repo}"
        self._bot_login: str | None = None

    def _resolve_bot_login(self) -> str | None:
        """Login of the token owner (the bot account posting comments in CI).

        GITHUB_ACTOR is the workflow *triggerer*, not the comment author
        (comments are posted by e.g. github-actions[bot]), so we resolve the
        real identity from the token. Returns None if resolution fails (for example
        for the installation-token ``GITHUB_TOKEN`` used in CI). Sticky updates
        use the resolved login when available for exact author matching; when
        resolution fails they fall back to trusted GitHub Actions bot logins.
        """
        if self._bot_login is not None:
            return self._bot_login
        try:
            req = urllib.request.Request(
                "https://api.github.com/user",
                headers={
                    "Authorization": f"token {self.token}",
                    "Accept": "application/vnd.github.v3+json",
                    "User-Agent": "hp-pro-c640-linux-ai-bot/1.0",
                },
                method="GET",
            )
            with urllib.request.urlopen(req, timeout=30) as resp:
                me = json.loads(resp.read().decode("utf-8"))
            self._bot_login = (me or {}).get("login")
        except Exception as exc:
            print(f"[GitHubAPI Warning] Could not resolve token identity; bot-author fallbacks will be used: {exc}", file=sys.stderr)
        return self._bot_login

    def _request(
        self,
        endpoint: str,
        *,
        method: str = "GET",
        data: dict[str, Any] | None = None,
        headers: dict[str, str] | None = None,
        raw_response: bool = False,
    ) -> Any:
        url = f"{self.base_url}/{endpoint.lstrip('/')}"
        req_headers = {
            "Authorization": f"token {self.token}",
            "Accept": "application/vnd.github.v3+json",
            "User-Agent": "hp-pro-c640-linux-ai-bot/1.0",
        }
        if headers:
            req_headers.update(headers)

        req_data = json.dumps(data).encode("utf-8") if data is not None else None
        req = urllib.request.Request(url, data=req_data, headers=req_headers, method=method)

        try:
            with urllib.request.urlopen(req, timeout=30) as resp:
                resp_bytes = resp.read()
                if raw_response:
                    return resp_bytes.decode("utf-8", errors="replace")
                if not resp_bytes:
                    return None
                return json.loads(resp_bytes.decode("utf-8"))
        except urllib.error.HTTPError as exc:
            detail = exc.read().decode("utf-8", errors="replace")
            print(f"[GitHubAPI Error] {method} {url} -> HTTP {exc.code}: {detail}", file=sys.stderr)
            raise

    def get_pr(self, pr_number: int) -> dict[str, Any]:
        return self._request(f"pulls/{pr_number}")

    def get_pr_diff(self, pr_number: int) -> str:
        return self._request(f"pulls/{pr_number}", headers={"Accept": "application/vnd.github.v3.diff"}, raw_response=True)

    def get_pr_files(self, pr_number: int) -> list[str]:
        data = self._request(f"pulls/{pr_number}/files") or []
        return [f.get("filename", "") for f in data if isinstance(f, dict) and f.get("filename")]

    def get_issue_comments(self, issue_number: int) -> list[dict[str, Any]]:
        comments: list[dict[str, Any]] = []
        page = 1
        while page <= 10:
            batch = self._request(
                f"issues/{issue_number}/comments?per_page=100&page={page}"
            )
            if not isinstance(batch, list):
                raise RuntimeError(
                    f"Incomplete issue comment search: non-list response on page {page}"
                )
            if not batch:
                break
            for item in batch:
                if isinstance(item, dict):
                    comments.append(item)
            if len(batch) < 100:
                break
            if page == 10:
                raise RuntimeError(
                    "Incomplete issue comment search: reached 10-page cap with a full final page"
                )
            page += 1
        return comments

    def publish_sticky_comment(self, issue_number: int, body: str, marker: str) -> None:
        """Find an existing *bot* comment with the matching marker and update it in-place.

        A comment is a candidate only when its first non-empty line, stripped,
        exactly equals the stripped marker. Author identity is strict: if
        ``_resolve_bot_login()`` returns a login, only that login is accepted;
        otherwise only ``github-actions`` / ``github-actions[bot]``.
        """
        comments = self.get_issue_comments(issue_number) or []
        bot_login = self._resolve_bot_login()
        marker_norm = (marker or "").strip()
        resolved = bool(bot_login)
        for c in comments:
            if not isinstance(c, dict):
                continue
            c_body = c.get("body", "") or ""
            first_line = None
            for line in str(c_body).splitlines():
                if line.strip():
                    first_line = line.strip()
                    break
            if not marker_norm or first_line != marker_norm:
                continue
            user = c.get("user")
            if not isinstance(user, dict):
                user = {}
            c_author = user.get("login", "") or ""
            if resolved:
                if c_author != bot_login:
                    continue
            else:
                if c_author not in {"github-actions", "github-actions[bot]"}:
                    continue
            cid = c.get("id")
            if cid:
                print(f"Updating existing bot comment #{cid} with marker {marker}")
                self._request(f"issues/comments/{cid}", method="PATCH", data={"body": body})
                return

        print(f"Publishing new comment on issue/PR #{issue_number}")
        self._request(f"issues/{issue_number}/comments", method="POST", data={"body": body})

    def add_issue_labels(self, issue_number: int, labels: list[str]) -> None:
        if not labels:
            return
        print(f"Applying suggested labels to issue #{issue_number}: {labels}")
        self._request(f"issues/{issue_number}/labels", method="POST", data={"labels": labels})


def parse_event_payload() -> dict[str, Any]:
    event_path = os.environ.get("GITHUB_EVENT_PATH")
    if event_path and Path(event_path).is_file():
        try:
            return json.loads(Path(event_path).read_text(encoding="utf-8"))
        except Exception:
            pass
    return {}


def _comment_body_from_event(payload: dict[str, Any]) -> str:
    """Extract the comment body for issue_comment / review_comment events.

    The comment object lives at the event root for both event types.
    """
    comment = payload.get("comment") or {}
    if isinstance(comment, dict):
        return comment.get("body", "") or ""
    return ""


def _env_int(name: str, default: int = 0) -> int:
    """Read an integer environment variable without crashing on empty or malformed values."""
    try:
        return int(os.environ.get(name, "") or default)
    except ValueError:
        return default


def _flatten_file_names(files: list[str]) -> list[str]:
    """Make filenames safe to embed in a single-line prompt (no newline injection)."""
    return [f.replace("\r", "\\r").replace("\n", "\\n") for f in files]


def main(argv: list[str] | None = None) -> int:
    parser = argparse.ArgumentParser(description="HP Pro c640 Linux GitHub AI Bot Runner")
    parser.add_argument("--mode", choices=["review", "triage", "comment", "explain"], default="review", help="Execution mode")
    parser.add_argument("--dry-run", action="store_true", help="Print review/triage output to stdout without modifying GitHub")
    args = parser.parse_args(argv)

    event_payload = parse_event_payload()
    repo_slug = os.environ.get("GITHUB_REPOSITORY", event_payload.get("repository", {}).get("full_name", "samson1357924/hp-pro-c640-chromebook-linux"))
    gh_token = os.environ.get("GITHUB_TOKEN", "")

    # Initialize components
    llm_config_path = BOT_DIR / "config" / "LLM_config.example.json"
    llm_client = LLMClient(llm_config_path)
    orchestrator = AgentOrchestrator(BOT_DIR, llm_client)

    api_client = GitHubAPIClient(repo_slug, gh_token) if gh_token and not args.dry_run else None

    # Handle execution modes
    if args.mode == "review":
        pr_data = event_payload.get("pull_request") or {}
        if not pr_data:
            # issue_comment events carry the PR reference inside issue.pull_request
            issue_data = event_payload.get("issue") or {}
            if issue_data.get("pull_request"):
                pr_data = {"number": issue_data.get("number")}
        pr_number = pr_data.get("number") or _env_int("PR_NUMBER") or None

        # For comment-dispatched reviews, fetch full PR metadata through the API
        if api_client and pr_number and not pr_data.get("title"):
            try:
                pr_data = api_client.get_pr(pr_number)
            except Exception as exc:
                print(f"[GitHubAPI Warning] Could not fetch PR #{pr_number} metadata: {exc}", file=sys.stderr)

        diff_text = ""
        changed_files: list[str] = []
        title = pr_data.get("title", "")
        body = pr_data.get("body", "")
        base_ref = pr_data.get("base", {}).get("ref", "main")
        head_ref = pr_data.get("head", {}).get("ref", "head")

        if api_client and pr_number:
            diff_text = api_client.get_pr_diff(pr_number)
            changed_files = _flatten_file_names(api_client.get_pr_files(pr_number))
        else:
            # Fallback to local git diff
            base_sha = os.environ.get("REVIEW_BASE_REF", "origin/main")
            head_sha = os.environ.get("REVIEW_HEAD_REF", "HEAD")
            try:
                diff_text = subprocess.check_output(["git", "diff", f"{base_sha}...{head_sha}"], text=True, errors="replace")
                changed_files = _flatten_file_names(
                    subprocess.check_output(["git", "diff", "--name-only", f"{base_sha}...{head_sha}"], text=True, errors="replace").splitlines()
                )
            except Exception as exc:
                raise RuntimeError(
                    f"Unable to obtain the PR diff for review (base={base_sha}, head={head_sha}). "
                    f"Refusing to publish a review without real diff content: {exc}"
                ) from exc

        ctx = ReviewContext(
            pr_number=pr_number,
            base_ref=base_ref,
            head_ref=head_ref,
            diff_text=diff_text,
            changed_files=changed_files,
            title=title,
            body=body,
        )

        print(f"Running Multi-Agent PR Review on PR #{pr_number}...")
        report = orchestrator.run_pr_review(ctx)

        if args.dry_run or not api_client or not pr_number:
            print("\n=== DRY RUN / LOCAL OUTPUT ===\n")
            print(report)
        else:
            marker = orchestrator.config.get("commentMarker", "<!-- C640_LINUX_AI_REVIEW_REPORT -->")
            api_client.publish_sticky_comment(pr_number, report, marker)

    elif args.mode == "triage":
        issue_data = event_payload.get("issue") or {}
        issue_number = issue_data.get("number") or _env_int("ISSUE_NUMBER") or None
        title = issue_data.get("title", "")
        body = issue_data.get("body", "")
        author = issue_data.get("user", {}).get("login", "")

        comments: list[dict[str, Any]] = []
        if api_client and issue_number:
            comments = api_client.get_issue_comments(issue_number)

        ctx = IssueContext(
            issue_number=issue_number,
            title=title,
            body=body,
            comments=comments,
            author=author,
        )

        print(f"Running Issue Triage Agent on Issue #{issue_number}...")
        report, suggested_labels = orchestrator.run_issue_triage(ctx)

        if args.dry_run or not api_client or not issue_number:
            print("\n=== DRY RUN / LOCAL OUTPUT ===\n")
            print(report)
            print(f"\nSuggested Labels: {suggested_labels}")
        else:
            marker = orchestrator.config.get("triageMarker", "<!-- C640_LINUX_AI_TRIAGE_REPORT -->")
            api_client.publish_sticky_comment(issue_number, report, marker)
            if orchestrator.config.get("triage", {}).get("applySuggestedLabels", True) and suggested_labels:
                api_client.add_issue_labels(issue_number, suggested_labels)

    elif args.mode in {"comment", "explain"}:
        comment_body = _comment_body_from_event(event_payload)
        issue_data = event_payload.get("issue") or {}
        issue_number = issue_data.get("number") or _env_int("ISSUE_NUMBER") or None
        is_pr = bool(issue_data.get("pull_request"))

        if "/triage" in comment_body or (not is_pr and "/review" in comment_body):
            # Dispatch to triage
            return main(["--mode=triage"] + (["--dry-run"] if args.dry_run else []))
        elif is_pr and "/review" in comment_body:
            # Dispatch to review, carrying the PR number through the environment
            os.environ["PR_NUMBER"] = str(issue_number or "")
            return main(["--mode=review"] + (["--dry-run"] if args.dry_run else []))
        elif "/explain" in comment_body or args.mode == "explain":
            title = issue_data.get("title", "")
            body = issue_data.get("body", "")
            diff_or_context = ""
            if api_client and issue_number and is_pr:
                diff_or_context = api_client.get_pr_diff(issue_number)
            summary = orchestrator.run_explanation(title, body, diff_or_context)
            if args.dry_run or not api_client or not issue_number:
                print(summary)
            else:
                marker = orchestrator.config.get("commandMarker", "<!-- C640_LINUX_AI_COMMAND_REPORT -->")
                api_client.publish_sticky_comment(issue_number, summary, marker)

    return 0


if __name__ == "__main__":
    sys.exit(main())
