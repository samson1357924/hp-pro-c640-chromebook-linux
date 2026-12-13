# SPDX-License-Identifier: MIT
# SPDX-FileCopyrightText: 2026 Samson <https://github.com/samson1357924>
"""GitHub Actions entry point and REST API dispatcher for HP Pro c640 Linux AI Bot."""

from __future__ import annotations

import argparse
import json
import os
import re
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

_NEXT_LINK_RE = re.compile(r'<([^>]+)>\s*;\s*rel="?next"?')


def _next_link_from_headers(headers: Any) -> str | None:
    """Extract the ``rel="next"`` URL from a Link header mapping, if present."""
    if not hasattr(headers, "get"):
        return None
    link_header = headers.get("Link") or headers.get("link") or ""
    match = _NEXT_LINK_RE.search(str(link_header))
    return match.group(1) if match else None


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
        return_headers: bool = False,
    ) -> Any:
        # Absolute URLs are used verbatim (e.g. Link: rel="next" pagination).
        url = endpoint if endpoint.startswith(("http://", "https://")) else f"{self.base_url}/{endpoint.lstrip('/')}"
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
                resp_headers = dict(resp.headers) if return_headers else None
                if raw_response:
                    decoded = resp_bytes.decode("utf-8", errors="replace")
                    return (decoded, resp_headers) if return_headers else decoded
                if not resp_bytes:
                    return (None, resp_headers) if return_headers else None
                parsed = json.loads(resp_bytes.decode("utf-8"))
                return (parsed, resp_headers) if return_headers else parsed
        except urllib.error.HTTPError as exc:
            detail = exc.read().decode("utf-8", errors="replace")
            print(f"[GitHubAPI Error] {method} {url} -> HTTP {exc.code}: {detail}", file=sys.stderr)
            raise

    def get_pr(self, pr_number: int) -> dict[str, Any]:
        return self._request(f"pulls/{pr_number}")

    def get_pr_diff(self, pr_number: int) -> str:
        return self._request(f"pulls/{pr_number}", headers={"Accept": "application/vnd.github.v3.diff"}, raw_response=True)

    def get_pr_files(self, pr_number: int) -> list[str]:
        """Return every changed filename, following pagination to exhaustion.

        GitHub's default page is only 30 files, so a single request silently
        truncates larger PRs. Request ``per_page=100`` and, when the server
        sends a ``Link: rel="next"`` header, follow that URL verbatim (so a
        non-conforming server honouring only 30/page cannot truncate the
        list). Without a Link header, fall back to the short-page stop used
        by ``get_issue_comments``. Fail closed (raise, never return a
        partial list) on a non-list page, a request error mid-pagination,
        or a still-paginated response at the 30-page cap.
        """
        filenames: list[str] = []
        endpoint: str = f"pulls/{pr_number}/files?per_page=100&page=1"
        page = 1
        while page <= 30:
            batch, headers = self._request(endpoint, return_headers=True)
            if not isinstance(batch, list):
                raise RuntimeError(f"Incomplete PR file list: non-list response on page {page}")
            for item in batch:
                if isinstance(item, dict) and item.get("filename"):
                    filenames.append(str(item["filename"]))
            next_url = _next_link_from_headers(headers)
            if next_url:
                if page == 30:
                    raise RuntimeError("Incomplete PR file list: reached 30-page cap with a full final page")
                endpoint = next_url
                page += 1
                continue
            if len(batch) < 100:
                break
            if page == 30:
                raise RuntimeError("Incomplete PR file list: reached 30-page cap with a full final page")
            page += 1
            endpoint = f"pulls/{pr_number}/files?per_page=100&page={page}"
        return filenames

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

    def publish_sticky_comment(
        self,
        issue_number: int,
        body: str,
        marker: str,
        *,
        expected_head_sha: str | None = None,
    ) -> None:
        """Find an existing *bot* comment with the matching marker and update it in-place.

        A comment is a candidate only when its first non-empty line, stripped,
        exactly equals the stripped marker. Author identity is strict: if
        ``_resolve_bot_login()`` returns a login, only that login is accepted;
        otherwise only ``github-actions`` / ``github-actions[bot]``.

        When ``expected_head_sha`` is given (review publish path), re-fetch
        the PR head at entry and again immediately before the PATCH/POST,
        skipping the publish entirely if the head moved (or a re-check
        fails): a stale verdict must never overwrite the sticky comment
        for a newer head.
        """

        def _head_still_matches() -> bool:
            if not expected_head_sha:
                return True
            try:
                current = self.get_pr(issue_number)
            except Exception as exc:
                print(
                    f"[GitHubAPI Warning] Skipping sticky publish on #{issue_number}: "
                    f"could not re-check PR head SHA before publish: {exc}",
                    file=sys.stderr,
                )
                return False
            _, current_head_sha, _, _ = _pr_shas(current if isinstance(current, dict) else {})
            if current_head_sha != expected_head_sha:
                print(
                    f"[GitHubAPI Warning] Skipping sticky publish on #{issue_number}: "
                    f"PR head moved since review (reviewed {expected_head_sha}, current {current_head_sha or 'unknown'})",
                    file=sys.stderr,
                )
                return False
            return True

        if not _head_still_matches():
            return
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
                if not _head_still_matches():
                    return
                print(f"Updating existing bot comment #{cid} with marker {marker}")
                self._request(f"issues/comments/{cid}", method="PATCH", data={"body": body})
                return

        if not _head_still_matches():
            return
        print(f"Publishing new comment on issue/PR #{issue_number}")
        self._request(f"issues/{issue_number}/comments", method="POST", data={"body": body})

    def add_issue_labels(self, issue_number: int, labels: list[str]) -> None:
        if not labels:
            return
        print(f"Applying suggested labels to issue #{issue_number}: {labels}")
        self._request(f"issues/{issue_number}/labels", method="POST", data={"labels": labels})


def _pr_shas(pr_data: dict[str, Any]) -> tuple[str, str, str, str]:
    """Extract (base_sha, head_sha, base_ref, head_ref) from PR metadata, tolerating gaps."""
    base = pr_data.get("base") if isinstance(pr_data, dict) else None
    head = pr_data.get("head") if isinstance(pr_data, dict) else None
    if not isinstance(base, dict):
        base = {}
    if not isinstance(head, dict):
        head = {}
    return (
        str(base.get("sha") or ""),
        str(head.get("sha") or ""),
        str(base.get("ref") or ""),
        str(head.get("ref") or ""),
    )


_PINNED_SHA_RE = re.compile(r"^[0-9a-f]{40}$")


def _validate_pinned_ref(ref: str, label: str) -> None:
    """Reject refs that could be parsed as git options or smuggle separators."""
    if not ref:
        return
    if (
        ref.startswith("-")
        or ".." in ref
        or ":" in ref
        or any(char.isspace() or ord(char) < 32 or ord(char) == 127 for char in ref)
    ):
        raise RuntimeError(f"Invalid pinned {label} ref {ref!r}; aborting review without publish")


def _validate_pinned_sha(sha: str, label: str) -> None:
    if sha and not _PINNED_SHA_RE.match(sha):
        raise RuntimeError(f"Invalid pinned {label} SHA {sha!r}: expected 40 lowercase hex chars; aborting review without publish")


def _pinned_refs_from_env() -> tuple[str, str, str, str]:
    """Read + validate workflow-pinned refs/SHAs: (base_ref, head_ref, base_sha, head_sha).

    Single choke point for both the review and explain pinned paths: a
    malformed ref (option-like, whitespace/`..`/`:`/control chars) or a
    non-40-hex SHA aborts before any git/API call is made.
    """
    base_ref = os.environ.get("REVIEW_BASE_REF", "").strip()
    head_ref = os.environ.get("REVIEW_HEAD_REF", "").strip()
    base_sha = os.environ.get("REVIEW_BASE_SHA", "").strip()
    head_sha = os.environ.get("REVIEW_HEAD_SHA", "").strip()
    _validate_pinned_ref(base_ref, "base")
    _validate_pinned_ref(head_ref, "head")
    _validate_pinned_sha(base_sha, "base")
    _validate_pinned_sha(head_sha, "head")
    return base_ref, head_ref, base_sha, head_sha


def _git_rev_parse(ref: str) -> str:
    return subprocess.check_output(["git", "rev-parse", ref], text=True, errors="replace").strip()


def _verify_pinned_ref(ref: str, expected_sha: str, label: str) -> None:
    """Abort if a pinned ref no longer resolves to the workflow-verified SHA."""
    if not expected_sha:
        return
    try:
        actual = _git_rev_parse(ref)
    except Exception as exc:
        raise RuntimeError(f"Unable to resolve pinned {label} ref {ref} with git rev-parse: {exc}") from exc
    if actual != expected_sha:
        raise RuntimeError(f"Pinned {label} ref {ref} resolved to {actual}, expected {expected_sha}; aborting review without publish")


def _git_diff_between_refs(base_ref: str, head_ref: str) -> tuple[str, list[str]]:
    """Local git diff between two refs (the pinned same-repo review path)."""
    try:
        diff_text = subprocess.check_output(["git", "diff", f"{base_ref}...{head_ref}"], text=True, errors="replace")
        changed_files = _flatten_file_names(
            subprocess.check_output(["git", "diff", "--name-only", f"{base_ref}...{head_ref}"], text=True, errors="replace").splitlines()
        )
    except Exception as exc:
        raise RuntimeError(
            f"Unable to obtain the PR diff for review (base={base_ref}, head={head_ref}). "
            f"Refusing to publish a review without real diff content: {exc}"
        ) from exc
    return diff_text, changed_files


def _fetch_pinned_pr_diff(
    api_client: GitHubAPIClient,
    pr_number: int,
    *,
    include_files: bool = True,
) -> dict[str, Any]:
    """Fetch a PR diff pinned to one base/head SHA pair (fork API fallback).

    Fetch metadata once and pin its base/head SHAs, fetch the (paginated)
    changed-file list and the diff, then re-fetch metadata and abort if
    either SHA moved, so a push mid-review cannot mix diffs across heads.
    Returns diff_text, changed_files, base_sha, head_sha and the pinned
    metadata.
    """
    metadata = api_client.get_pr(pr_number)
    if not isinstance(metadata, dict):
        raise RuntimeError(f"Cannot pin PR #{pr_number} review: PR metadata is not an object; refusing mutable review")
    base_sha, head_sha, _, _ = _pr_shas(metadata)
    if not base_sha or not head_sha:
        raise RuntimeError(f"Cannot pin PR #{pr_number} review: missing base/head SHA in API metadata; refusing mutable review")
    changed_files = api_client.get_pr_files(pr_number) if include_files else []
    diff_text = api_client.get_pr_diff(pr_number)
    metadata_after = api_client.get_pr(pr_number)
    if not isinstance(metadata_after, dict):
        raise RuntimeError(f"Cannot pin PR #{pr_number} review: PR metadata re-fetch is not an object; refusing mutable review")
    base_sha_after, head_sha_after, _, _ = _pr_shas(metadata_after)
    if base_sha_after != base_sha or head_sha_after != head_sha:
        raise RuntimeError(
            f"PR #{pr_number} moved during review fetch "
            f"(base {base_sha} -> {base_sha_after or 'unknown'}, head {head_sha} -> {head_sha_after or 'unknown'}); "
            f"aborting review without publish"
        )
    return {
        "diff_text": diff_text or "",
        "changed_files": changed_files or [],
        "base_sha": base_sha,
        "head_sha": head_sha,
        "metadata": metadata,
    }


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

        diff_text = ""
        changed_files: list[str] = []
        title = pr_data.get("title", "") or ""
        body = pr_data.get("body", "") or ""
        event_base_sha, event_head_sha, event_base_ref, event_head_ref = _pr_shas(pr_data if isinstance(pr_data, dict) else {})
        base_ref = event_base_ref or "main"
        head_ref = event_head_ref or "head"
        pinned_base_sha = ""
        pinned_head_sha = ""

        pinned_base_ref, pinned_head_ref, expected_base_sha, expected_head_sha = _pinned_refs_from_env()
        if bool(pinned_base_ref) != bool(pinned_head_ref):
            raise RuntimeError(
                "Incomplete pinned review refs: both REVIEW_BASE_REF and REVIEW_HEAD_REF must be set; aborting review without publish"
            )

        if pinned_base_ref and pinned_head_ref:
            # Same-repo PRs (incl. comment-triggered): the workflow fetched
            # immutable refs and exported their verified SHAs. Prefer the
            # local git diff between those refs even when an API client is
            # available, and abort if a ref no longer resolves to the
            # expected SHA. The live API is only used best-effort below to
            # fill in title/body for comment-triggered runs.
            _verify_pinned_ref(pinned_base_ref, expected_base_sha, "base")
            _verify_pinned_ref(pinned_head_ref, expected_head_sha, "head")
            diff_text, changed_files = _git_diff_between_refs(pinned_base_ref, pinned_head_ref)
            pinned_base_sha = expected_base_sha
            pinned_head_sha = expected_head_sha
            if not pinned_base_sha or not pinned_head_sha:
                try:
                    if not pinned_base_sha:
                        pinned_base_sha = _git_rev_parse(pinned_base_ref)
                    if not pinned_head_sha:
                        pinned_head_sha = _git_rev_parse(pinned_head_ref)
                except Exception as exc:
                    raise RuntimeError(f"Unable to resolve pinned review ref SHAs for provenance: {exc}") from exc
            if api_client and pr_number and not title:
                try:
                    metadata = api_client.get_pr(pr_number)
                except Exception as exc:
                    print(f"[GitHubAPI Warning] Could not fetch PR #{pr_number} metadata: {exc}", file=sys.stderr)
                    metadata = None
                if isinstance(metadata, dict):
                    title = str(metadata.get("title") or title)
                    body = str(metadata.get("body") or body)
                    _, _, meta_base_ref, meta_head_ref = _pr_shas(metadata)
                    if not event_base_ref:
                        base_ref = meta_base_ref or base_ref
                    if not event_head_ref:
                        head_ref = meta_head_ref or head_ref
        elif api_client and pr_number:
            # Forks / no pinned refs: pin the API fallback to one metadata
            # snapshot and abort if base/head moves before the re-fetch.
            pinned = _fetch_pinned_pr_diff(api_client, pr_number)
            diff_text = pinned["diff_text"]
            changed_files = _flatten_file_names(pinned["changed_files"])
            pinned_base_sha = str(pinned["base_sha"])
            pinned_head_sha = str(pinned["head_sha"])
            metadata = pinned["metadata"] if isinstance(pinned["metadata"], dict) else {}
            if not title:
                title = str(metadata.get("title") or "")
            if not body:
                body = str(metadata.get("body") or "")
            _, _, meta_base_ref, meta_head_ref = _pr_shas(metadata)
            if not event_base_ref:
                base_ref = meta_base_ref or base_ref
            if not event_head_ref:
                head_ref = meta_head_ref or head_ref
        else:
            # Local / dry-run fallback to a git diff (no API client).
            diff_text, changed_files = _git_diff_between_refs(
                os.environ.get("REVIEW_BASE_REF") or "origin/main",
                os.environ.get("REVIEW_HEAD_REF") or "HEAD",
            )
            pinned_base_sha = expected_base_sha or event_base_sha
            pinned_head_sha = expected_head_sha or event_head_sha

        ctx = ReviewContext(
            pr_number=pr_number,
            base_ref=base_ref,
            head_ref=head_ref,
            diff_text=diff_text,
            changed_files=changed_files,
            title=title,
            body=body,
            base_sha=pinned_base_sha,
            head_sha=pinned_head_sha,
        )

        print(f"Running Multi-Agent PR Review on PR #{pr_number}...")
        report = orchestrator.run_pr_review(ctx)

        if args.dry_run or not api_client or not pr_number:
            print("\n=== DRY RUN / LOCAL OUTPUT ===\n")
            print(report)
        else:
            marker = orchestrator.config.get("commentMarker", "<!-- C640_LINUX_AI_REVIEW_REPORT -->")
            api_client.publish_sticky_comment(
                pr_number,
                report,
                marker,
                expected_head_sha=pinned_head_sha or None,
            )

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
            explained_head_sha = ""
            pinned_base_ref, pinned_head_ref, expected_base_sha, expected_head_sha = _pinned_refs_from_env()
            if is_pr and bool(pinned_base_ref) != bool(pinned_head_ref):
                raise RuntimeError(
                    "Incomplete pinned explain refs: both REVIEW_BASE_REF and REVIEW_HEAD_REF must be set; aborting without publish"
                )
            if is_pr and pinned_base_ref and pinned_head_ref:
                # Same pinning as review: verified refs win over the live API.
                _verify_pinned_ref(pinned_base_ref, expected_base_sha, "base")
                _verify_pinned_ref(pinned_head_ref, expected_head_sha, "head")
                diff_or_context, _ = _git_diff_between_refs(pinned_base_ref, pinned_head_ref)
                explained_head_sha = expected_head_sha
                if not explained_head_sha:
                    try:
                        explained_head_sha = _git_rev_parse(pinned_head_ref)
                    except Exception as exc:
                        raise RuntimeError(f"Unable to resolve pinned explain head ref SHA for provenance: {exc}") from exc
            elif api_client and issue_number and is_pr:
                # No pinned refs (fork): pin via one metadata fetch + re-check,
                # then include the pinned head SHA in the explanation report.
                pinned = _fetch_pinned_pr_diff(api_client, int(issue_number), include_files=False)
                diff_or_context = pinned["diff_text"]
                explained_head_sha = str(pinned["head_sha"])
            summary = orchestrator.run_explanation(title, body, diff_or_context, head_sha=explained_head_sha)
            if args.dry_run or not api_client or not issue_number:
                print(summary)
            else:
                marker = orchestrator.config.get("commandMarker", "<!-- C640_LINUX_AI_COMMAND_REPORT -->")
                api_client.publish_sticky_comment(
                    issue_number,
                    summary,
                    marker,
                    expected_head_sha=explained_head_sha or None,
                )

    return 0


if __name__ == "__main__":
    sys.exit(main())
