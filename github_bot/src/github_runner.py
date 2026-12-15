# SPDX-License-Identifier: MIT
# SPDX-FileCopyrightText: 2026 Samson <https://github.com/samson1357924>
"""GitHub Actions entry point and REST API dispatcher for HP Pro c640 Linux AI Bot."""

from __future__ import annotations

import argparse
import json
import os
import re
import shlex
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


def _is_allowed_api_url(parsed: urllib.parse.ParseResult) -> bool:
    """True only for https://api.github.com URLs with no userinfo and port None/443."""
    try:
        scheme = parsed.scheme.lower()
        hostname = parsed.hostname
        username = parsed.username
        password = parsed.password
        port = parsed.port
    except ValueError:
        return False
    if (
        scheme != "https"
        or hostname != "api.github.com"
        or username is not None
        or password is not None
    ):
        return False
    return port in (None, 443)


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
        # Absolute URLs are used verbatim (e.g. Link: rel="next" pagination),
        # but only when they target api.github.com over https with no userinfo:
        # a hostile Link header must never redirect the bot's token elsewhere.
        # Detection goes through urlparse's (lowercased) scheme so an uppercase
        # "HTTPS://" endpoint is treated as absolute, never mangled onto base_url.
        parsed_endpoint = urllib.parse.urlparse(endpoint)
        if parsed_endpoint.scheme.lower() in ("http", "https"):
            if not _is_allowed_api_url(parsed_endpoint):
                raise ValueError(
                    f"Refusing absolute API URL {endpoint!r}: only https://api.github.com URLs without userinfo are allowed"
                )
            url = endpoint
        else:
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

    def _reconstruct_pr_files_next_url(self, url: str, pr_number: int) -> str:
        """Validate a ``next`` Link and rebuild it as a relative endpoint.

        Real GitHub pagination Links use the numeric route
        (``/repositories/{id}/pulls/{n}/files``), never the verbatim
        ``/repos/{owner}/{repo}/...`` path, so the Link is never followed
        verbatim: it must point back at this PR's files endpoint on
        api.github.com (either path form), and only the allowlisted
        ``page`` / ``per_page`` / ``cursor`` query params survive (unknown
        params and the fragment are dropped, a duplicated allowlisted param
        aborts). Returns a deterministic relative endpoint
        (``pulls/{n}/files?per_page=…&page=…[&cursor=…]``) to request via
        this client's ``base_url``.
        """
        try:
            parsed = urllib.parse.urlparse(url)
        except ValueError as exc:
            raise RuntimeError(
                f"Refusing to follow PR files pagination URL {url!r}: malformed URL ({exc})"
            ) from exc
        if not _is_allowed_api_url(parsed):
            raise RuntimeError(
                f"Refusing to follow PR files pagination URL {url!r}: "
                f"expected an https://api.github.com URL without userinfo on port 443"
            )
        expected_paths = (
            rf"/repos/{re.escape(self.repo)}/pulls/{re.escape(str(pr_number))}/files"
            rf"|/repositories/[0-9]+/pulls/{re.escape(str(pr_number))}/files"
        )
        if not re.fullmatch(expected_paths, parsed.path):
            raise RuntimeError(
                f"Refusing to follow PR files pagination URL {url!r}: "
                f"expected path /repos/{self.repo}/pulls/{pr_number}/files "
                f"or /repositories/<id>/pulls/{pr_number}/files"
            )
        allowed = {"page", "per_page", "cursor"}
        params: dict[str, str] = {}
        for key, value in urllib.parse.parse_qsl(parsed.query, keep_blank_values=True):
            if key not in allowed:
                continue
            if key in params:
                raise RuntimeError(
                    f"Refusing to follow PR files pagination URL {url!r}: duplicate {key!r} parameter"
                )
            params[key] = value
        page_text = params.get("page")
        if page_text is None or not re.fullmatch(r"[0-9]+", page_text):
            raise RuntimeError(
                f"Refusing to follow PR files pagination URL {url!r}: invalid page parameter {page_text!r}"
            )
        page = int(page_text)
        if not 1 <= page <= 31:
            raise RuntimeError(
                f"Refusing to follow PR files pagination URL {url!r}: page {page} out of range 1..31"
            )
        per_page_text = params.get("per_page", "100")
        if not re.fullmatch(r"[0-9]+", per_page_text):
            raise RuntimeError(
                f"Refusing to follow PR files pagination URL {url!r}: invalid per_page parameter {per_page_text!r}"
            )
        per_page = int(per_page_text)
        if not 1 <= per_page <= 100:
            raise RuntimeError(
                f"Refusing to follow PR files pagination URL {url!r}: per_page {per_page} out of range 1..100"
            )
        cursor = params.get("cursor")
        if cursor is not None and not re.fullmatch(r"[A-Za-z0-9_\-.=]{1,512}", cursor):
            raise RuntimeError(
                f"Refusing to follow PR files pagination URL {url!r}: invalid cursor parameter"
            )
        endpoint = f"pulls/{pr_number}/files?per_page={per_page}&page={page}"
        if cursor:
            endpoint += f"&cursor={urllib.parse.quote(cursor, safe='')}"
        return endpoint

    def get_pr_files(self, pr_number: int) -> list[str]:
        """Return every changed filename, following pagination to exhaustion.

        GitHub's default page is only 30 files, so a single request silently
        truncates larger PRs. Request ``per_page=100`` and, when the server
        sends a ``Link: rel="next"`` header, reconstruct a validated relative
        endpoint from it (never followed verbatim: real Links use the numeric
        ``/repositories/{id}/…`` route) so a non-conforming server honouring
        only 30/page cannot truncate the list. Without a Link header, fall
        back to the short-page stop used
        by ``get_issue_comments``. Fail closed (raise, never return a
        partial list) on a non-list page, a malformed entry (non-dict item
        or missing/non-string/empty ``filename``), a duplicate filename
        across pages, a request error mid-pagination, or a still-paginated
        response beyond the 30-page cap: exactly 30 full pages are accepted
        only when the 31st probe page comes back empty with no ``next``.
        """
        filenames: list[str] = []
        seen: set[str] = set()
        endpoint: str = f"pulls/{pr_number}/files?per_page=100&page=1"
        page = 1
        while page <= 31:
            batch, headers = self._request(endpoint, return_headers=True)
            if not isinstance(batch, list):
                raise RuntimeError(f"Incomplete PR file list: non-list response on page {page}")
            for item in batch:
                if not isinstance(item, dict):
                    raise RuntimeError(f"Incomplete PR file list: non-object entry on page {page}: {item!r}")
                filename = item.get("filename")
                if not isinstance(filename, str) or not filename:
                    raise RuntimeError(f"Incomplete PR file list: malformed filename on page {page}: {filename!r}")
                if filename in seen:
                    raise RuntimeError(f"Incomplete PR file list: duplicate filename {filename!r} on page {page}")
                seen.add(filename)
                filenames.append(filename)
            next_url = _next_link_from_headers(headers)
            if page == 31:
                # Probe page past the 30-page (3000-file) cap: only an empty
                # page with no next link proves the list was exactly complete.
                if not batch and not next_url:
                    break
                raise RuntimeError("Incomplete PR file list: reached 30-page cap with a full final page")
            if next_url:
                # Follow a validated next Link even after an empty batch: an
                # empty intermediate page must not silently truncate the list.
                # The Link is reconstructed as a relative endpoint, never
                # requested verbatim.
                endpoint = self._reconstruct_pr_files_next_url(next_url, pr_number)
                page += 1
                continue
            if not batch:
                break
            if len(batch) < 100:
                break
            endpoint = f"pulls/{pr_number}/files?per_page=100&page={page + 1}"
            page += 1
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
        expected_base_sha: str | None = None,
        expected_head_sha: str | None = None,
    ) -> None:
        """Find existing *bot* comments with the matching marker and update them in-place.

        A comment is a candidate only when its first non-empty line, stripped,
        exactly equals the stripped marker. Author identity is strict: if
        ``_resolve_bot_login()`` returns a login, only that login is accepted;
        otherwise only ``github-actions`` / ``github-actions[bot]``.

        Freshness checks are both-or-neither: when both ``expected_base_sha``
        and ``expected_head_sha`` are given (review/explain publish path),
        re-fetch PR metadata at entry and again immediately before each
        PATCH (duplicate candidates are re-checked one by one) and before
        the POST, skipping the publish entirely if either SHA moved (or a
        re-check fails): a stale verdict must never overwrite the sticky
        comment for a newer head. Stopping mid-loop leaves earlier
        duplicates already updated and later ones stale — preferable to
        completing the loop against a moved head. Exactly one SHA supplied
        is a caller bug: warn and publish nothing. Neither SHA keeps the
        legacy unchecked publish (triage / non-PR explain paths), and the
        re-check short-circuits to True without any API call.

        These checks are best-effort freshness checks only: the REST read
        and the PATCH/POST write are separate non-atomic requests (GitHub
        offers no conditional write here), so a push landing in the final
        gap between the last re-check and the write can still race.
        """
        has_base = bool(expected_base_sha)
        has_head = bool(expected_head_sha)
        if has_base != has_head:
            print(
                f"[GitHubAPI Warning] Skipping sticky publish on #{issue_number}: "
                "expected_base_sha and expected_head_sha must be supplied together "
                f"(base={expected_base_sha or 'none'}, head={expected_head_sha or 'none'})",
                file=sys.stderr,
            )
            return

        def _pair_still_matches() -> bool:
            if not has_base:
                return True
            try:
                current = self.get_pr(issue_number)
            except Exception as exc:
                print(
                    f"[GitHubAPI Warning] Skipping sticky publish on #{issue_number}: "
                    f"could not re-check PR base/head SHAs before publish: {exc}",
                    file=sys.stderr,
                )
                return False
            if not isinstance(current, dict):
                print(
                    f"[GitHubAPI Warning] Skipping sticky publish on #{issue_number}: "
                    "PR metadata re-check did not return an object",
                    file=sys.stderr,
                )
                return False
            current_base_sha, current_head_sha, _, _ = _pr_shas(current)
            if current_base_sha != expected_base_sha or current_head_sha != expected_head_sha:
                print(
                    f"[GitHubAPI Warning] Skipping sticky publish on #{issue_number}: "
                    f"PR base/head moved since review (reviewed base {expected_base_sha}, head {expected_head_sha}; "
                    f"current base {current_base_sha or 'unknown'}, head {current_head_sha or 'unknown'})",
                    file=sys.stderr,
                )
                return False
            return True

        if not _pair_still_matches():
            return
        comments = self.get_issue_comments(issue_number) or []
        bot_login = self._resolve_bot_login()
        marker_norm = (marker or "").strip()
        resolved = bool(bot_login)
        candidate_ids: list[Any] = []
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
                candidate_ids.append(cid)

        if candidate_ids:
            for cid in candidate_ids:
                # Re-check immediately before EACH PATCH: a head/base move
                # mid-loop stops the remaining updates (earlier duplicates
                # already patched stay updated, later ones stay stale).
                if not _pair_still_matches():
                    return
                print(f"Updating existing bot comment #{cid} with marker {marker}")
                self._request(f"issues/comments/{cid}", method="PATCH", data={"body": body})
            return

        if not _pair_still_matches():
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
    """Reject refs that could be parsed as git options/specs or smuggle separators.

    Beyond the basics (leading ``-``, ``..``, ``:``, whitespace/control), this
    rejects revspec syntax (``~ ^ ? * [ \\``), reflog syntax (``@{``), empty
    components (``//``, leading ``/``/``.``, trailing ``/``), lock-file refs
    (``.lock`` suffix) and the bare ``@`` shorthand, so a validated ref is a
    plain refname and can be safely suffixed with ``^{commit}`` before use.
    """
    if not ref:
        return
    if (
        ref.startswith("-")
        or ref.startswith("/")
        or ref.startswith(".")
        or ref.endswith("/")
        or ref.endswith(".lock")
        or ref == "@"
        or ".." in ref
        or "//" in ref
        or "@{" in ref
        or ":" in ref
        or any(char in "~^?*[\\" or char.isspace() or ord(char) < 32 or ord(char) == 127 for char in ref)
    ):
        raise RuntimeError(f"Invalid pinned {label} ref {ref!r}; aborting review without publish")


def _assert_event_matches_pinned(
    event_base_sha: str,
    event_head_sha: str,
    pinned_base_sha: str,
    pinned_head_sha: str,
) -> None:
    """Abort when event-carried SHAs disagree with the pinned snapshot pair."""
    if not (event_base_sha or event_head_sha):
        return
    if not (pinned_base_sha or pinned_head_sha):
        return
    if event_base_sha and pinned_base_sha and event_base_sha != pinned_base_sha:
        raise RuntimeError(
            f"Event base SHA {event_base_sha} does not match pinned base SHA {pinned_base_sha}; aborting review without publish"
        )
    if event_head_sha and pinned_head_sha and event_head_sha != pinned_head_sha:
        raise RuntimeError(
            f"Event head SHA {event_head_sha} does not match pinned head SHA {pinned_head_sha}; aborting review without publish"
        )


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
    if bool(base_ref) != bool(head_ref):
        raise RuntimeError(
            "Incomplete pinned refs: both REVIEW_BASE_REF and REVIEW_HEAD_REF must be set; aborting review without publish"
        )
    if bool(base_sha) != bool(head_sha):
        raise RuntimeError(
            "Incomplete pinned SHAs: both REVIEW_BASE_SHA and REVIEW_HEAD_SHA must be set; aborting review without publish"
        )
    return base_ref, head_ref, base_sha, head_sha


def _git_rev_parse(ref: str) -> str:
    if not ref:
        raise RuntimeError("Invalid pinned ref '': empty ref cannot be resolved; aborting review without publish")
    _validate_pinned_ref(ref, "ref")
    return subprocess.check_output(["git", "rev-parse", "--verify", f"{ref}^{{commit}}"], text=True, errors="replace").strip()


def _resolve_pinned_sha(ref: str, expected_sha: str, label: str) -> str:
    """Resolve ``ref`` exactly once; abort if it differs from ``expected_sha``.

    Single choke point for pinned-ref resolution: callers that already
    resolved a ref for provenance must diff the returned SHA instead of
    re-resolving the ref (a moving ref must not change what is reviewed
    after the provenance pair was captured). When ``expected_sha`` is
    present the resolved SHA must equal it.
    """
    try:
        actual = _git_rev_parse(ref)
    except Exception as exc:
        raise RuntimeError(f"Unable to resolve pinned {label} ref {ref} with git rev-parse: {exc}") from exc
    if expected_sha and actual != expected_sha:
        raise RuntimeError(f"Pinned {label} ref {ref} resolved to {actual}, expected {expected_sha}; aborting review without publish")
    return actual


def _verify_pinned_ref(ref: str, expected_sha: str, label: str) -> str:
    """Abort if a pinned ref no longer resolves to the workflow-verified SHA.

    Returns the resolved SHA (``""`` when no expected SHA was supplied, in
    which legacy case no resolution happens at all).
    """
    if not expected_sha:
        return ""
    return _resolve_pinned_sha(ref, expected_sha, label)


def _git_diff_between_shas(base_sha: str, head_sha: str) -> tuple[str, list[str]]:
    """Local git diff between two already-resolved, validated SHAs.

    Both SHAs must be non-empty 40-hex commit IDs; the diff is taken
    between exactly those SHAs (``<base_sha>...<head_sha>``), so the pair
    a caller captured for provenance/reporting/publish is the pair that
    is actually diffed.
    """
    if not base_sha:
        raise RuntimeError("Invalid pinned base SHA '': empty SHA cannot be diffed; aborting review without publish")
    if not head_sha:
        raise RuntimeError("Invalid pinned head SHA '': empty SHA cannot be diffed; aborting review without publish")
    _validate_pinned_sha(base_sha, "base")
    _validate_pinned_sha(head_sha, "head")
    try:
        diff_range = f"{base_sha}...{head_sha}"
        diff_text = subprocess.check_output(["git", "diff", "--no-ext-diff", diff_range], text=True, errors="replace")
        changed_files = _flatten_file_names(
            subprocess.check_output(
                ["git", "diff", "--no-ext-diff", "--name-only", diff_range], text=True, errors="replace"
            ).splitlines()
        )
    except Exception as exc:
        raise RuntimeError(
            f"Unable to obtain the PR diff for review (base={base_sha}, head={head_sha}). "
            f"Refusing to publish a review without real diff content: {exc}"
        ) from exc
    return diff_text, changed_files


def _git_diff_between_refs(base_ref: str, head_ref: str) -> tuple[str, list[str]]:
    """Local git diff between two refs (compat wrapper; prefer the SHAs variant).

    Prefer ``_git_diff_between_shas`` when the caller already resolved the
    refs (e.g. for provenance): re-resolving refs here could observe a
    moved ref and silently diff a different pair than was reported. This
    wrapper is standalone-safe because each ref is resolved exactly once,
    here, and the diff is taken between those resolved SHAs: a ref that
    moves between resolution and diff therefore cannot silently change
    what is reviewed, and no ref string ever reaches ``git diff`` unresolved.
    """
    _validate_pinned_ref(base_ref, "base")
    _validate_pinned_ref(head_ref, "head")
    try:
        base_sha = _git_rev_parse(base_ref)
        head_sha = _git_rev_parse(head_ref)
    except Exception as exc:
        raise RuntimeError(
            f"Unable to obtain the PR diff for review (base={base_ref}, head={head_ref}). "
            f"Refusing to publish a review without real diff content: {exc}"
        ) from exc
    return _git_diff_between_shas(base_sha, head_sha)


def _pinned_changed_files_count(metadata: dict[str, Any], pr_number: int, label: str) -> int:
    count = metadata.get("changed_files") if isinstance(metadata, dict) else None
    if isinstance(count, bool) or not isinstance(count, int) or count < 0:
        raise RuntimeError(
            f"Cannot pin PR #{pr_number} review: {label} changed_files count {count!r} "
            "is not a non-negative integer; refusing mutable review"
        )
    return count


_GIT_QUOTED_RE = re.compile(r'"((?:\\.|[^"\\])*)"')


def _decode_c_quoted_path(content: str) -> str:
    """Decode the inside of a git C-style quoted path to a str.

    Octal escapes (``\\303``) become raw bytes and simple escapes (``\\"``,
    ``\\\\``, ``\\t``, ``\\n`` ...) their characters; the resulting byte
    string is then UTF-8 decoded, matching how git quotes non-ASCII paths.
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


def _diff_b_paths(diff_text: str, changed_files: list[str] | None = None) -> list[str]:
    """Extract b-side paths from ``diff --git`` headers (C-style quoted paths decoded).

    ``changed_files`` is the ground-truth fetched file list, when known: it
    disambiguates unquoted headers whose a/b split is otherwise ambiguous
    (see the unquoted branch below).
    """
    known_files = set(changed_files) if changed_files is not None else None
    paths: list[str] = []
    for line in diff_text.splitlines():
        if not line.startswith("diff --git "):
            continue
        # Never strip spaces: filenames may legitimately end with a space.
        # splitlines() already handles line endings; only drop a trailing CR.
        rest = line[len("diff --git ") :].removesuffix("\r")
        quoted_b_path = None
        for quoted in _GIT_QUOTED_RE.findall(rest):
            decoded = _decode_c_quoted_path(quoted)
            if decoded.startswith("b/"):
                quoted_b_path = decoded[2:]
                break
        if quoted_b_path is not None:
            paths.append(quoted_b_path)
            continue
        # Unquoted header: the ``a/<a-path> b/<b-path>`` split is ambiguous
        # when a path itself contains " b/" (e.g. a file named
        # "dir b/file.py"), so generate a candidate split at every " b/"
        # occurrence and disambiguate against the fetched changed-files
        # ground truth, falling back to the a-path == b-path invariant of
        # identical-path headers (and then to the first candidate).
        # Candidates are never stripped: filenames may legitimately start
        # with a space. (shlex alone would also merge apostrophe filenames
        # such as ``a'b.py`` into one token and drop the header.)
        if rest.startswith("a/"):
            candidates: list[tuple[str, str]] = []
            start = 0
            while True:
                idx = rest.find(" b/", start)
                if idx == -1:
                    break
                candidates.append((rest[2:idx], rest[idx + 3 :]))
                start = idx + 1
            candidates = [(a_cand, b_cand) for a_cand, b_cand in candidates if b_cand]
            chosen: tuple[str, str] | None = None
            if known_files is not None:
                in_known = [(a_cand, b_cand) for a_cand, b_cand in candidates if b_cand in known_files]
                if in_known:
                    equal = [(a_cand, b_cand) for a_cand, b_cand in in_known if a_cand == b_cand]
                    chosen = equal[0] if equal else in_known[0]
            if chosen is None and candidates:
                equal = [(a_cand, b_cand) for a_cand, b_cand in candidates if a_cand == b_cand]
                chosen = equal[0] if equal else candidates[0]
            if chosen is not None:
                paths.append(chosen[1])
                continue
        try:
            tokens = shlex.split(rest)
        except ValueError:
            tokens = rest.split()
        tokens = [t[1:-1] if len(t) >= 2 and t[0] == '"' and t[-1] == '"' else t for t in tokens]
        for idx, token in enumerate(tokens):
            if token.startswith("b/"):
                paths.append(" ".join(tokens[idx:])[2:])
                break
    return paths


def _fetch_pinned_pr_diff(
    api_client: GitHubAPIClient,
    pr_number: int,
    *,
    include_files: bool = True,
) -> dict[str, Any]:
    """Fetch a PR diff bracketed by one stable base/head SHA pair (fork API fallback).

    The PR-number endpoints are mutable, so this is a bracketed validation
    window rather than an immutable snapshot guarantee: fetch metadata and
    pin + validate its base/head SHAs, fetch the (paginated) changed-file
    list and the diff, then re-fetch metadata and abort if either SHA
    moved. Completeness evidence is the pair stability plus, when files are
    included, reconciliation of ``changed_files`` counts (before and after)
    against the fetched list and of the fetched list against the diff's
    ``diff --git`` b-paths (multiset equality, so duplicate headers abort).
    Returns diff_text, changed_files, base_sha,
    head_sha and the pinned (first) metadata.
    """
    metadata = api_client.get_pr(pr_number)
    if not isinstance(metadata, dict):
        raise RuntimeError(f"Cannot pin PR #{pr_number} review: PR metadata is not an object; refusing mutable review")
    base_sha, head_sha, _, _ = _pr_shas(metadata)
    if not base_sha or not head_sha:
        raise RuntimeError(f"Cannot pin PR #{pr_number} review: missing base/head SHA in API metadata; refusing mutable review")
    _validate_pinned_sha(base_sha, "base")
    _validate_pinned_sha(head_sha, "head")
    changed_files = api_client.get_pr_files(pr_number) if include_files else []
    diff_text = api_client.get_pr_diff(pr_number)
    metadata_after = api_client.get_pr(pr_number)
    if not isinstance(metadata_after, dict):
        raise RuntimeError(f"Cannot pin PR #{pr_number} review: PR metadata re-fetch is not an object; refusing mutable review")
    base_sha_after, head_sha_after, _, _ = _pr_shas(metadata_after)
    _validate_pinned_sha(base_sha_after, "base")
    _validate_pinned_sha(head_sha_after, "head")
    if base_sha_after != base_sha or head_sha_after != head_sha:
        raise RuntimeError(
            f"PR #{pr_number} moved during review fetch "
            f"(base {base_sha} -> {base_sha_after or 'unknown'}, head {head_sha} -> {head_sha_after or 'unknown'}); "
            f"aborting review without publish"
        )
    if include_files:
        count = _pinned_changed_files_count(metadata, pr_number, "initial metadata")
        if len(changed_files or []) != count:
            raise RuntimeError(
                f"PR #{pr_number} changed_files count {count} does not match fetched file list "
                f"of length {len(changed_files or [])}; aborting review without publish"
            )
        count_after = _pinned_changed_files_count(metadata_after, pr_number, "re-fetched metadata")
        if count_after != count:
            raise RuntimeError(
                f"PR #{pr_number} moved during review fetch "
                f"(changed_files {count} -> {count_after}); aborting review without publish"
            )
        diff_paths = _diff_b_paths(diff_text or "", changed_files)
        if sorted(diff_paths) != sorted(changed_files or []):
            raise RuntimeError(
                f"PR #{pr_number} diff headers do not match the fetched changed-file list "
                f"(diff b-paths {sorted(diff_paths, key=repr)} vs files {sorted(changed_files or [], key=repr)}); "
                "aborting review without publish"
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
            # expected SHA. Resolve the pinned SHAs (expected if present,
            # else resolved) before diff, and abort if event SHAs disagree
            # with the pinned pair before fetching/adopting anything else.
            # The live API is only used best-effort below to fill in
            # title/body for comment-triggered runs, and its metadata is
            # adopted only when its SHA pair equals the pinned pair.
            _assert_event_matches_pinned(event_base_sha, event_head_sha, expected_base_sha, expected_head_sha)
            # Resolve each pinned ref exactly once and diff that same pair:
            # the SHAs captured here are the provenance/publish pair below.
            if expected_base_sha:
                pinned_base_sha = _resolve_pinned_sha(pinned_base_ref, expected_base_sha, "base")
            else:
                try:
                    pinned_base_sha = _resolve_pinned_sha(pinned_base_ref, "", "base")
                except Exception as exc:
                    raise RuntimeError(f"Unable to resolve pinned review base ref SHA for provenance: {exc}") from exc
            if expected_head_sha:
                pinned_head_sha = _resolve_pinned_sha(pinned_head_ref, expected_head_sha, "head")
            else:
                try:
                    pinned_head_sha = _resolve_pinned_sha(pinned_head_ref, "", "head")
                except Exception as exc:
                    raise RuntimeError(f"Unable to resolve pinned review head ref SHA for provenance: {exc}") from exc
            _assert_event_matches_pinned(event_base_sha, event_head_sha, pinned_base_sha, pinned_head_sha)
            diff_text, changed_files = _git_diff_between_shas(pinned_base_sha, pinned_head_sha)
            if api_client and pr_number:
                try:
                    metadata = api_client.get_pr(pr_number)
                except Exception as exc:
                    print(f"[GitHubAPI Warning] Could not fetch PR #{pr_number} metadata: {exc}", file=sys.stderr)
                    metadata = None
                if isinstance(metadata, dict):
                    meta_base_sha, meta_head_sha, meta_base_ref, meta_head_ref = _pr_shas(metadata)
                    if meta_base_sha == pinned_base_sha and meta_head_sha == pinned_head_sha:
                        title = str(metadata.get("title") or title)
                        body = str(metadata.get("body") or body)
                        base_ref = meta_base_ref or base_ref
                        head_ref = meta_head_ref or head_ref
        elif api_client and pr_number:
            # Forks / no pinned refs: pin the API fallback to one metadata
            # snapshot and abort if base/head moves before the re-fetch.
            # The snapshot wins for title/body/refs; event SHAs that disagree
            # with the pinned pair abort before anything is adopted.
            pinned = _fetch_pinned_pr_diff(api_client, pr_number)
            pinned_base_sha = str(pinned["base_sha"])
            pinned_head_sha = str(pinned["head_sha"])
            _assert_event_matches_pinned(event_base_sha, event_head_sha, pinned_base_sha, pinned_head_sha)
            diff_text = pinned["diff_text"]
            changed_files = _flatten_file_names(pinned["changed_files"])
            metadata = pinned["metadata"] if isinstance(pinned["metadata"], dict) else {}
            title = str(metadata.get("title") or "")
            body = str(metadata.get("body") or "")
            _, _, meta_base_ref, meta_head_ref = _pr_shas(metadata)
            base_ref = meta_base_ref or base_ref
            head_ref = meta_head_ref or head_ref
        else:
            # Local / dry-run fallback to a git diff (no API client). Use the
            # already-validated pinned refs (or defaults), resolve both
            # before diff, and fail closed if any expected/event SHA differs
            # from what git actually resolves.
            local_base_ref = pinned_base_ref or "origin/main"
            local_head_ref = pinned_head_ref or "HEAD"
            try:
                resolved_base_sha = _git_rev_parse(local_base_ref)
                resolved_head_sha = _git_rev_parse(local_head_ref)
            except Exception as exc:
                raise RuntimeError(
                    f"Unable to obtain the PR diff for review (base={local_base_ref}, head={local_head_ref}). "
                    f"Refusing to publish a review without real diff content: {exc}"
                ) from exc
            for label, supplied, resolved in (
                ("base", expected_base_sha, resolved_base_sha),
                ("base", event_base_sha, resolved_base_sha),
                ("head", expected_head_sha, resolved_head_sha),
                ("head", event_head_sha, resolved_head_sha),
            ):
                if supplied and supplied != resolved:
                    raise RuntimeError(
                        f"Pinned/event {label} SHA {supplied} does not match locally resolved "
                        f"{resolved} for {local_base_ref if label == 'base' else local_head_ref}; "
                        "aborting review without publish"
                    )
            diff_text, changed_files = _git_diff_between_shas(resolved_base_sha, resolved_head_sha)
            pinned_base_sha = resolved_base_sha
            pinned_head_sha = resolved_head_sha
            base_ref = local_base_ref
            head_ref = local_head_ref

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
                expected_base_sha=pinned_base_sha or None,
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
            explained_base_sha = ""
            explained_head_sha = ""
            pinned_base_ref, pinned_head_ref, expected_base_sha, expected_head_sha = _pinned_refs_from_env()
            if is_pr and pinned_base_ref and pinned_head_ref:
                # Same pinning as review: verified refs win over the live API.
                # Resolve both pinned SHAs (expected if present, else resolved)
                # before diff; metadata is adopted only if its pair matches.
                # Resolve each pinned ref exactly once and diff that same pair.
                if expected_base_sha:
                    explained_base_sha = _resolve_pinned_sha(pinned_base_ref, expected_base_sha, "base")
                else:
                    try:
                        explained_base_sha = _resolve_pinned_sha(pinned_base_ref, "", "base")
                    except Exception as exc:
                        raise RuntimeError(f"Unable to resolve pinned explain base ref SHA for provenance: {exc}") from exc
                if expected_head_sha:
                    explained_head_sha = _resolve_pinned_sha(pinned_head_ref, expected_head_sha, "head")
                else:
                    try:
                        explained_head_sha = _resolve_pinned_sha(pinned_head_ref, "", "head")
                    except Exception as exc:
                        raise RuntimeError(f"Unable to resolve pinned explain head ref SHA for provenance: {exc}") from exc
                diff_or_context, _ = _git_diff_between_shas(explained_base_sha, explained_head_sha)
                if api_client and issue_number:
                    try:
                        metadata = api_client.get_pr(int(issue_number))
                    except Exception as exc:
                        print(f"[GitHubAPI Warning] Could not fetch PR #{issue_number} metadata: {exc}", file=sys.stderr)
                        metadata = None
                    if isinstance(metadata, dict):
                        meta_base_sha, meta_head_sha, _, _ = _pr_shas(metadata)
                        if meta_base_sha == explained_base_sha and meta_head_sha == explained_head_sha:
                            title = str(metadata.get("title") or title)
                            body = str(metadata.get("body") or body)
            elif api_client and issue_number and is_pr:
                # No pinned refs (fork): pin via one metadata fetch + re-check,
                # then include the pinned SHAs in the explanation report.
                # The pinned snapshot wins for title/body.
                pinned = _fetch_pinned_pr_diff(api_client, int(issue_number), include_files=False)
                diff_or_context = pinned["diff_text"]
                explained_base_sha = str(pinned["base_sha"])
                explained_head_sha = str(pinned["head_sha"])
                pinned_metadata = pinned["metadata"] if isinstance(pinned["metadata"], dict) else {}
                title = str(pinned_metadata.get("title") or "")
                body = str(pinned_metadata.get("body") or "")
            summary = orchestrator.run_explanation(
                title, body, diff_or_context, head_sha=explained_head_sha, base_sha=explained_base_sha
            )
            if args.dry_run or not api_client or not issue_number:
                print(summary)
            else:
                marker = orchestrator.config.get("commandMarker", "<!-- C640_LINUX_AI_COMMAND_REPORT -->")
                api_client.publish_sticky_comment(
                    issue_number,
                    summary,
                    marker,
                    expected_base_sha=explained_base_sha or None,
                    expected_head_sha=explained_head_sha or None,
                )

    return 0


if __name__ == "__main__":
    sys.exit(main())
