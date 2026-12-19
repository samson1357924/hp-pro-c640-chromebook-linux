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
from git_diff_paths import _choose, b_paths, decode_c_quoted_token, parse_diff_header_candidates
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


_PR_FILE_STATUSES = frozenset({"added", "removed", "modified", "renamed", "copied", "changed", "unchanged"})


def _normalize_pr_file_entry(item: Any) -> dict[str, Any]:
    """Validate one PR-files API entry and return its normalized dict.

    Fail closed (RuntimeError) on: non-dict entry; missing/non-string/empty
    ``filename``; non-string ``status`` or a status outside the known set;
    ``additions``/``deletions``/``changes`` absent, not exactly ``int``
    (bool rejected), negative, or with ``changes != additions + deletions``;
    a non-string non-None ``patch`` (absent/None normalizes to None); a
    present ``previous_filename`` that is not a non-empty string different
    from ``filename``; and a renamed/copied entry with no
    ``previous_filename``. The normalized dict omits ``previous_filename``
    when absent so re-validation is idempotent.
    """
    if not isinstance(item, dict):
        raise RuntimeError(f"Incomplete PR file list: non-object entry: {item!r}")
    filename = item.get("filename")
    if not isinstance(filename, str) or not filename:
        raise RuntimeError(f"Incomplete PR file list: malformed filename: {filename!r}")
    status = item.get("status")
    if not isinstance(status, str) or status not in _PR_FILE_STATUSES:
        raise RuntimeError(f"Incomplete PR file entry for {filename!r}: invalid status {status!r}")
    counts: dict[str, int] = {}
    for key in ("additions", "deletions", "changes"):
        value = item.get(key)
        if type(value) is not int or value < 0:
            raise RuntimeError(f"Incomplete PR file entry for {filename!r}: invalid {key} {value!r}")
        counts[key] = value
    if counts["changes"] != counts["additions"] + counts["deletions"]:
        raise RuntimeError(
            f"Incomplete PR file entry for {filename!r}: changes {counts['changes']} != "
            f"additions+deletions {counts['additions'] + counts['deletions']}"
        )
    patch = item.get("patch")
    if patch is not None and not isinstance(patch, str):
        raise RuntimeError(f"Incomplete PR file entry for {filename!r}: invalid patch {patch!r}")
    previous_present = "previous_filename" in item
    previous_filename = item.get("previous_filename")
    if previous_present and (not isinstance(previous_filename, str) or not previous_filename or previous_filename == filename):
        raise RuntimeError(f"Incomplete PR file entry for {filename!r}: invalid previous_filename {previous_filename!r}")
    if status in ("renamed", "copied") and not previous_present:
        raise RuntimeError(f"Incomplete PR file entry for {filename!r}: {status} entry without previous_filename")
    normalized: dict[str, Any] = {
        "filename": filename,
        "status": status,
        "additions": counts["additions"],
        "deletions": counts["deletions"],
        "changes": counts["changes"],
        "patch": patch,
    }
    if previous_present:
        normalized["previous_filename"] = previous_filename
    return normalized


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

    def _fetch_pr_file_items(self, pr_number: int) -> list[dict[str, Any]]:
        """Fetch every raw PR-files entry, following pagination to exhaustion.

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
        items: list[dict[str, Any]] = []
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
                items.append(item)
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
        return items

    def get_pr_files(self, pr_number: int) -> list[str]:
        """Return every changed filename (filename-only validation, unchanged)."""
        return [item["filename"] for item in self._fetch_pr_file_items(pr_number)]

    def get_pr_file_entries(self, pr_number: int) -> list[dict[str, Any]]:
        """Return every changed file as a normalized, fully validated entry.

        Shares ``_fetch_pr_file_items`` pagination/filename/duplicate
        validation with ``get_pr_files``, then additionally validates each
        entry's status/additions/deletions/changes/patch/previous_filename
        (see ``_normalize_pr_file_entry``), failing closed on any violation.
        """
        return [_normalize_pr_file_entry(item) for item in self._fetch_pr_file_items(pr_number)]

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
    if sha and not _PINNED_SHA_RE.fullmatch(sha):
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


def _git_path_token(token: str) -> str:
    """Decode a complete Git path, preserving significant whitespace."""
    if len(token) >= 2 and token[0] == token[-1] == '"':
        return decode_c_quoted_token(token[1:-1])
    return token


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
        # Keep gitlink changes visible in both the patch and file list even
        # when diff.ignoreSubmodules or submodule.<name>.ignore hides them.
        # Short format exposes the pointer instead of a log or nested diff.
        diff_text = subprocess.check_output(
            ["git", "diff", "--no-ext-diff", "--submodule=short", "--ignore-submodules=none", diff_range], text=True, errors="replace"
        )
        names = subprocess.check_output(
            ["git", "diff", "--no-ext-diff", "--submodule=short", "--ignore-submodules=none", "--name-only", diff_range],
            text=True,
            errors="replace",
        )
        changed_files = [_git_path_token(name) for name in names.split("\n") if name]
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


# Shared diff-header decoding (single implementation in git_diff_paths);
# the alias keeps the historical private name importable by existing tests.
_decode_c_quoted_path = decode_c_quoted_token


def _diff_b_paths(diff_text: str, changed_files: list[str] | None = None) -> list[str]:
    """Extract b-side paths from ``diff --git`` headers (delegates to the shared decoder).

    ``changed_files`` is the ground-truth fetched file list, when known: it
    disambiguates unquoted headers whose a/b split is otherwise ambiguous.
    """
    return b_paths(diff_text, changed_files)


_DIFF_EXTENDED_HEADER_PREFIXES = (
    "index ",
    "old mode ",
    "new mode ",
    "deleted file mode",
    "new file mode",
    "similarity index",
    "dissimilarity index",
    "rename from ",
    "rename to ",
    "copy from ",
    "copy to ",
    "--- ",
    "+++ ",
)
_NO_NEWLINE = r"\ No newline at end of file"
_HUNK_HEADER_RE = re.compile(r"^@@ -(\d+)(?:,(\d+))? \+(\d+)(?:,(\d+))? @@")


def _split_diff_lines(text: str) -> list[str]:
    """Split on ``\\n`` only (never splitlines), stripping one trailing CR per line.

    The empty artifact after a final trailing newline is not a body line
    (a real trailing empty context line survives as its own ``""``), so it
    is dropped: otherwise it could masquerade as a bare-empty context line
    and mask a hunk truncated exactly at EOF.
    """
    lines = [line[:-1] if line.endswith("\r") else line for line in text.split("\n")]
    if text.endswith("\n") and lines and lines[-1] == "":
        lines.pop()
    return lines


_DiffEdit = tuple[int, int, str, bool]  # old cursor, new cursor, signed line, missing LF
_ContextLines = dict[tuple[int, int], tuple[str, bool]]  # (old, new) -> (text, missing LF)


def _parse_diff_hunks(lines: list[str], label: str) -> tuple[int, int, list[_DiffEdit], _ContextLines]:
    """Return counts, ordered edits and context keyed by both line positions.

    Compare actual edits, independent of context width, hunk grouping,
    function names, omitted unit counts or the patch's transport newline.
    A Git missing-newline annotation changes the preceding line itself.
    A zero-length range names the preceding line, so its cursor starts
    one line later than its header position.

    Outside a hunk: extended/file headers, blank lines and ``\\ No newline``
    lines are allowed, and ``@@`` starts a hunk. Inside an incomplete hunk
    the first character decides: space/empty = context (both sides), ``+`` =
    addition, ``-`` = deletion, ``\\`` = neither; anything else, a count
    going negative, content after a completed hunk, or running out of lines
    mid-hunk raises RuntimeError.
    """
    additions = 0
    deletions = 0
    edits: list[_DiffEdit] = []
    context: _ContextLines = {}
    old_pos = new_pos = 0
    old_rem = 0
    new_rem = 0
    in_hunk = False
    for i, line in enumerate(lines):
        if in_hunk:
            missing_lf = i + 1 < len(lines) and lines[i + 1] == _NO_NEWLINE
            if line.startswith(("+", "-")):
                edits.append((old_pos, new_pos, line, missing_lf))
            if line == "" or line.startswith(" "):
                if old_rem <= 0 or new_rem <= 0:
                    raise RuntimeError(f"Diff body for {label} overruns hunk header at context line {line!r}")
                # Both bare and space-prefixed blank context normalize to "".
                position = (old_pos, new_pos)
                value = (line[1:], missing_lf)
                if position in context and context[position] != value:
                    raise RuntimeError(f"Diff body for {label} has conflicting context at {position}")
                context[position] = value
                old_rem -= 1
                new_rem -= 1
                old_pos += 1
                new_pos += 1
            elif line.startswith("+"):
                if new_rem <= 0:
                    raise RuntimeError(f"Diff body for {label} overruns hunk header at added line {line!r}")
                new_pos += 1
                new_rem -= 1
                additions += 1
            elif line.startswith("-"):
                if old_rem <= 0:
                    raise RuntimeError(f"Diff body for {label} overruns hunk header at deleted line {line!r}")
                old_pos += 1
                old_rem -= 1
                deletions += 1
            elif line == _NO_NEWLINE:
                pass
            else:
                raise RuntimeError(f"Diff body for {label} has invalid line inside hunk {line!r}")
            if old_rem == 0 and new_rem == 0:
                in_hunk = False
            continue
        match = _HUNK_HEADER_RE.match(line)
        if match:
            old_rem = int(match.group(2)) if match.group(2) is not None else 1
            new_rem = int(match.group(4)) if match.group(4) is not None else 1
            old_pos = int(match.group(1)) + (old_rem == 0)
            new_pos = int(match.group(3)) + (new_rem == 0)
            in_hunk = not (old_rem == 0 and new_rem == 0)
            continue
        if line in ("", _NO_NEWLINE) or line.startswith(_DIFF_EXTENDED_HEADER_PREFIXES):
            continue
        raise RuntimeError(f"Diff body for {label} has unexpected line outside hunk {line!r}")
    if in_hunk:
        raise RuntimeError(f"Diff body for {label} ends mid-hunk (truncated hunk: {old_rem} old / {new_rem} new lines missing)")
    return additions, deletions, edits, context


_MODE_HEADER_RE = re.compile(r"(old mode|new mode|new file mode|deleted file mode) (100644|100755|120000|160000)")
_PATH_HEADER_RE = re.compile(r"(rename from|rename to|copy from|copy to) (.+)")


def _binary_paths_match(line: str, old: str, new: str) -> bool:
    """A filename may itself contain ' and ', so try each separator."""
    if not line.startswith("Binary files ") or not line.endswith(" differ"):
        return False
    paths = line[len("Binary files ") : -len(" differ")]
    return any(
        _git_path_token(paths[:sep.start(1)]) == old and _git_path_token(paths[sep.end(1):]) == new
        for sep in re.finditer(r"(?=( and ))", paths)
    )


def _validate_binary_payload(lines: list[str], label: str) -> None:
    """Check Git's literal/delta record framing only. The payload remains opaque."""
    blocks = "\n".join(lines).rstrip("\n").split("\n\n")
    if len(blocks) > 2:
        raise RuntimeError(f"Binary diff for {label} has extra records")
    for block in blocks:
        header, *data = block.split("\n")
        if not re.fullmatch(r"(literal|delta) [0-9]+", header) or not data:
            raise RuntimeError(f"Binary diff for {label} has an incomplete record")
        for line in data:
            # The first letter encodes 1..52 bytes. Each four bytes (or
            # partial group) are represented by five base85 characters.
            count = "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz".find(line[:1]) + 1
            if not count or len(line) != 1 + 5 * ((count + 3) // 4) or not re.fullmatch(r"[A-Za-z0-9!#$%&()*+;<=>?@^_`{|}~-]+", line):
                raise RuntimeError(f"Binary diff for {label} has an invalid payload line")


def _validate_hunkless_change(lines: list[str], entry: dict[str, Any]) -> None:
    """Require status-specific evidence even when the API reports zero edits."""
    filename = entry["filename"]
    status = entry["status"]
    source = entry["previous_filename"] if status in ("renamed", "copied") else filename
    modes: dict[str, str] = {}
    paths: dict[str, str] = {}
    binary = False
    similarity = None
    for i, line in enumerate(lines):
        if not line or re.fullmatch(r"index [0-9a-f]+\.\.[0-9a-f]+(?: [0-7]{6})?", line):
            continue
        if status in ("renamed", "copied") and similarity is None and re.fullmatch(r"similarity index (?:100|[0-9]{1,2})%", line):
            similarity = line
            continue
        if line == "GIT binary patch":
            _validate_binary_payload(lines[i + 1 :], repr(filename))
            binary = True
            break
        if line.startswith("Binary files "):
            old = "/dev/null" if status == "added" else f"a/{source}"
            new = "/dev/null" if status == "removed" else f"b/{filename}"
            if not _binary_paths_match(line, old, new) or any(lines[i + 1 :]):
                raise RuntimeError(f"Binary diff for {filename!r} does not match file metadata")
            binary = True
            break
        mode = _MODE_HEADER_RE.fullmatch(line)
        if mode and mode[1] not in modes:
            modes[mode[1]] = mode[2]
            continue
        path = _PATH_HEADER_RE.fullmatch(line)
        if path and path[1] not in paths:
            paths[path[1]] = _git_path_token(path[2])
            continue
        raise RuntimeError(f"Hunk-less diff section for {filename!r} has unexpected line {line!r}")

    if not binary and similarity not in (None, "similarity index 100%"):
        raise RuntimeError(f"Hunk-less diff for {filename!r} reports a content change with no edits")
    if binary and entry["patch"] not in (None, ""):
        raise RuntimeError(f"Binary diff section for {filename!r} but entry carries a patch")
    mode_change = modes.keys() == {"old mode", "new mode"} and modes["old mode"] != modes["new mode"]
    if status in ("renamed", "copied"):
        operation = "rename" if status == "renamed" else "copy"
        if paths == {f"{operation} from": source, f"{operation} to": filename} and (not modes or mode_change):
            return
    elif not paths:
        if status in ("added", "removed"):
            expected = "new file mode" if status == "added" else "deleted file mode"
            if modes.keys() == {expected} or (binary and not modes):
                return
        elif status in ("modified", "changed") and (mode_change or (binary and not modes)):
            return
    raise RuntimeError(f"Hunk-less diff for {filename!r} lacks consistent {status} metadata")


def _validate_diff_bodies(diff_text: str, entries: list[dict[str, Any]]) -> None:
    """Cross-check every diff section body and API patch against its file entry.

    Sections (split on ``\\n``) are mapped to entries by the shared decoder's
    chosen b-path with the entry filenames as ground truth (the caller has
    already proven header/entry multisets equal, so this is a bijection;
    anything else raises). Binary sections and no-hunk sections require
    0/0 counts and structural evidence matching the status and paths.
    Hunk sections are parsed by ``_parse_diff_hunks`` and their (+,-) totals
    must equal the entry's additions/deletions. The entry ``patch`` (when
    present, including ``""``) must describe the same edits at the same
    positions and agree on any shared context. When ``patch`` is absent (``None``) the cross-check is
    skipped entirely: GitHub omits the per-file ``patch``
    field for large files even when additions/deletions are nonzero, while
    the main diff body here is complete and already hunk/count-verified
    against the entry totals above (and hunk-less sections with nonzero
    counts still raise via those main-body rules), so that verification is
    sufficient. Both paths must match the same header candidate. Any
    failure raises RuntimeError.
    """
    normalized = [_normalize_pr_file_entry(entry) for entry in entries]
    entry_by_name: dict[str, dict[str, Any]] = {}
    for entry in normalized:
        if entry["filename"] in entry_by_name:
            raise RuntimeError(f"PR file list has duplicate filename {entry['filename']!r}")
        entry_by_name[entry["filename"]] = entry
    known_files = set(entry_by_name)

    sections: list[tuple[str, list[str]]] = []
    preamble: list[str] = []
    for line in _split_diff_lines(diff_text or ""):
        if line.startswith("diff --git "):
            sections.append((line, []))
        elif sections:
            sections[-1][1].append(line)
        else:
            preamble.append(line)
    if any(line.strip() for line in preamble):
        raise RuntimeError(f"Diff body has content before the first diff header: {preamble!r}")
    if len(sections) != len(normalized):
        raise RuntimeError(f"Diff has {len(sections)} sections but {len(normalized)} file entries")

    seen_names: set[str] = set()
    for header_line, body_lines in sections:
        candidates = parse_diff_header_candidates(header_line)
        chosen = _choose(candidates, known_files)
        if chosen is None:
            raise RuntimeError(f"Diff header has no usable b-path: {header_line!r}")
        filename = chosen[1]
        entry = entry_by_name.get(filename)
        if entry is None:
            raise RuntimeError(f"Diff section for {filename!r} has no matching PR file entry")
        if filename in seen_names:
            raise RuntimeError(f"Diff has duplicate section for {filename!r}")
        seen_names.add(filename)
        label = repr(filename)

        if entry["status"] in ("renamed", "copied"):
            if chosen[0] != entry["previous_filename"]:
                raise RuntimeError(f"Diff section for {label} does not match previous_filename {entry['previous_filename']!r}")
        elif chosen[0] != filename:
            raise RuntimeError(f"Diff section for {label} has unexpected source {chosen[0]!r}")

        edits = []
        context: _ContextLines = {}
        if not any(_HUNK_HEADER_RE.match(line) for line in body_lines):
            if entry["changes"]:
                kind = "Binary" if any(line.startswith(("Binary files ", "GIT binary patch")) for line in body_lines) else "Hunk-less"
                raise RuntimeError(f"{kind} diff section for {label} but entry reports {entry['changes']} changes")
            _validate_hunkless_change(body_lines, entry)
        else:
            add_total, del_total, edits, context = _parse_diff_hunks(body_lines, label)
            if not edits:
                raise RuntimeError(f"Diff body for {label} contains no actual edits")
            if (add_total, del_total) != (entry["additions"], entry["deletions"]):
                raise RuntimeError(
                    f"Diff body for {label} totals +{add_total}/-{del_total} do not match "
                    f"entry additions={entry['additions']} deletions={entry['deletions']}"
                )

        # GitHub omits the per-file patch field for large files (absent ->
        # None) even with nonzero counts; the main diff body above was
        # already hunk/count-verified against the entry totals, so an
        # absent patch needs no cross-check. A present patch (including
        # "") is still strictly parsed and must match the entry totals.
        patch = entry.get("patch")
        if patch is not None:
            patch_add, patch_del, patch_edits, patch_context = _parse_diff_hunks(_split_diff_lines(patch), f"patch for {label}")
            if (patch_add, patch_del) != (entry["additions"], entry["deletions"]):
                raise RuntimeError(
                    f"Patch for {label} totals +{patch_add}/-{patch_del} do not match "
                    f"entry additions={entry['additions']} deletions={entry['deletions']}"
                )
            if edits != patch_edits:
                raise RuntimeError(f"Patch for {label} differs from the main diff in edit content or position")
            # GitHub may vary context widths or split hunks differently.
            # Compare only lines that both representations actually expose.
            for position, value in patch_context.items():
                if position in context and context[position] != value:
                    raise RuntimeError(f"Patch for {label} differs from the main diff in shared context at {position}")
    if seen_names != known_files:
        raise RuntimeError(f"Diff sections {sorted(seen_names, key=repr)} do not cover file entries {sorted(known_files, key=repr)}")


def _fetch_pinned_pr_diff(
    api_client: GitHubAPIClient,
    pr_number: int,
    *,
    include_files: bool = True,
    expected_base_sha: str = "",
    expected_head_sha: str = "",
) -> dict[str, Any]:
    """Fetch a PR diff bracketed by one stable base/head SHA pair (fork API fallback).

    The PR-number endpoints are mutable, so this is a bracketed validation
    window rather than an immutable snapshot guarantee: fetch metadata and
    pin + validate its base/head SHAs, fetch the (paginated) changed-file
    entries and the diff, then re-fetch metadata and abort if either SHA
    moved. Completeness evidence is the pair stability plus, when files are
    included, reconciliation of ``changed_files`` counts (before and after)
    against the fetched entries, of the fetched filenames against the
    diff's ``diff --git`` b-paths (multiset equality, so duplicate headers
    abort), and finally textual cross-validation of every diff section
    body and API ``patch`` against its entry (``_validate_diff_bodies``,
    run last so count/header abort reasons stay specific).
    Returns diff_text, changed_files, base_sha,
    head_sha and the pinned (first) metadata.

    The ``include_files=False`` path (explain) performs no file/body
    validation at all: there are no entries to cross-check against. The
    pinned-git path is likewise unchanged: it has no API metadata/entries,
    so there is nothing to validate bodies against.
    """
    metadata = api_client.get_pr(pr_number)
    if not isinstance(metadata, dict):
        raise RuntimeError(f"Cannot pin PR #{pr_number} review: PR metadata is not an object; refusing mutable review")
    base_sha, head_sha, _, _ = _pr_shas(metadata)
    if not base_sha or not head_sha:
        raise RuntimeError(f"Cannot pin PR #{pr_number} review: missing base/head SHA in API metadata; refusing mutable review")
    _validate_pinned_sha(base_sha, "base")
    _validate_pinned_sha(head_sha, "head")
    if (expected_base_sha or expected_head_sha) and (base_sha, head_sha) != (expected_base_sha, expected_head_sha):
        raise RuntimeError(f"PR #{pr_number} API snapshot does not match pinned base/head SHAs; aborting without publish")
    entries: list[dict[str, Any]] = []
    changed_files: list[str] = []
    if include_files:
        entries = [_normalize_pr_file_entry(entry) for entry in api_client.get_pr_file_entries(pr_number)]
        changed_files = [entry["filename"] for entry in entries]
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
        _validate_diff_bodies(diff_text or "", entries)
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
                        title = str(metadata.get("title") or "")
                        body = str(metadata.get("body") or "")
                        base_ref = meta_base_ref or base_ref
                        head_ref = meta_head_ref or head_ref
        elif api_client and pr_number:
            # Forks / no pinned refs: pin the API fallback to one metadata
            # snapshot and abort if base/head moves before the re-fetch.
            # The snapshot wins for title/body/refs; event SHAs that disagree
            # with the pinned pair abort before anything is adopted.
            pinned = _fetch_pinned_pr_diff(
                api_client, pr_number, expected_base_sha=expected_base_sha, expected_head_sha=expected_head_sha
            )
            pinned_base_sha = str(pinned["base_sha"])
            pinned_head_sha = str(pinned["head_sha"])
            _assert_event_matches_pinned(event_base_sha, event_head_sha, pinned_base_sha, pinned_head_sha)
            diff_text = pinned["diff_text"]
            changed_files = pinned["changed_files"]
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
                            title = str(metadata.get("title") or "")
                            body = str(metadata.get("body") or "")
            elif api_client and issue_number and is_pr:
                # No pinned refs (fork): pin via one metadata fetch + re-check,
                # then include the pinned SHAs in the explanation report.
                # The pinned snapshot wins for title/body.
                pinned = _fetch_pinned_pr_diff(
                    api_client, int(issue_number), include_files=False,
                    expected_base_sha=expected_base_sha, expected_head_sha=expected_head_sha,
                )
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
