<!-- markdownlint-disable MD060 -->

# HP Pro c640 Chromebook Linux GitHub AI Bot

Production multi-agent GitHub review and issue triage bot for
**HP Pro c640 Chromebook (Google Dratini / Hatch platform) Linux Enablement**.

---

## 🌟 Key Features

1. **🔒 Secure Execution Boundary (`pull_request_target`)**:
   - Executes trusted bot code from the default branch (`main` / `master`).
   - Fetches immutable PR commits into isolated refs
     (`refs/c640-bot/review-base`, `refs/c640-bot/review-head`) with SHA validation.
   - Untrusted fork code is never checked out or executed; fork PR diffs are fetched through the
     GitHub API and only reviewed when opened by a trusted author (OWNER / MEMBER / COLLABORATOR).

2. **⚡ Multi-Provider LLM Engine**:
   - Native integration with **opencode2api proxy**
     (OpenAI-compatible, `OPENCODE2API_BASE_URL1` primary) and
     **CPA** (`responses` API).
   - Reads `CPA_BASE_URL`, `CPA_API_KEY`, `OPENCODE2API_BASE_URL1`,
     `OPENCODE2API_BASE_URL`, `OPENCODE2API_BASE_URL2`, and
     `OPENCODE2API_API_KEY` from repository secrets
     (`OPENCODE_API_KEY` is deprecated).
   - Automatic live model discovery from `/models` endpoints with
     semantic version sorting (e.g. Gemini 3.8 > 3.7 > 3.6).
   - Virtual aliases (`gemini-latest-flash-high`,
     `opencode/muse-spark-latest`) automatically resolve to the
     highest verified active model release.
   - Automatic retry on token truncation with doubled token budgets.

3. **🔍 Deterministic Rule Pre-Scanner**:
   - AST/regex detection of dangerous `rm -rf` without variable checks in shell scripts.
   - Strict `90-chromebook-keyboard.hwdb` single-space indentation verification.
   - udev `==` comparison rule verification.
   - ChromeOS EC `GUINT32_TO_LE()` little-endian wrapper checks in `crfpmoc` C driver code.

4. **📋 Multi-Agent PR Review Pipeline**:
   - `hardware_driver`: C driver, ALSA UCM2, udev, hwdb, EC fan/battery limits.
   - `script_safety`: ShellCheck, root/user separation (`get_real_user`), backup manifest tracking.
   - `docs_public`: Bilingual sync between `README.md` and `README.zh-TW.md`, REUSE/SPDX licensing, MarkdownLint.
   - `explainer_agent`: Plain-language maintainer summary.
   - Approval requires a complete report from every mandatory reviewer and a nonempty,
     untruncated diff with both commit IDs. Binary content and submodule pointer
     (gitlink) changes remain unreviewed and prevent approval. A scanner blocker
     or an explicit `NEEDS_CHANGES` takes precedence over
     incomplete coverage, even when the negative report lacks approval fields.
   - Responses API JSON may omit status for legacy providers. An explicit status must be
     `completed` for approval. Streaming Responses require a `response.completed` event
     or a completed response status. A bare `[DONE]` or disconnected stream cannot establish
     success. A complete fallback may supply approval, while explicit negative verdicts stand.
   - For API reviews, the runner checks the base and head before and after fetching the
     files and diff. It reconciles paths, change counts, available patch edits and metadata
     for changes without hunks. These checks cannot detect a ref that moves away and back
     between requests. The runner checks both commit IDs again before publishing.

5. **🎯 Decision-First Issue Triage (0–100 Quality Scoring)**:
   - Structured checklist with required sections (`CLASSIFICATION`, `ACTIONABILITY`, `ROOT_CAUSE_HYPOTHESES`,
     `QUALITY_BREAKDOWN`, `MISSING_INFO`).
   - Audio Dummy Output, `/dev/cros_fp` permissions, HWDB DMI mismatch, and S0ix Modern Standby playbooks.
   - Automated label application from allowlisted tags.
   - Sticky comments: updates existing bot comments in-place without timeline spam.

---

## 🚀 Slash Commands

In issue and PR comment threads:

- `/review`: Triggers a fresh multi-agent PR review or issue investigation.
- `/triage`: Runs the issue triage agent to compute quality score and missing-info checklist.
- `/explain`: Generates a non-jargon plain-language summary for maintainers.

---

## 🧪 Local Testing

Run all unit tests locally:

```bash
python3 -m unittest discover -s github_bot/tests -v
```

Dry-run review on local git diff:

```bash
python3 github_bot/src/github_runner.py --mode=review --dry-run
```

Dry-run issue triage on local issue text:

```bash
ISSUE_TITLE="[Bug]: No sound after installing Ubuntu 24.04" \
ISSUE_BODY="Sound card shows Dummy Output in settings. aplay -l shows card 0 sofrt5682." \
python3 github_bot/src/github_runner.py --mode=triage --dry-run
```

---

## 🤖 Dynamic Model Discovery & Virtual Aliases

The bot automatically discovers active models via provider `/models` endpoints.
Virtual aliases resolve dynamically to the newest available release:

| Virtual Alias | Target Provider | Pattern / Family | Static Fallback |
|---|---|---|---|
| `gemini-latest-flash-high` | CPA | `gemini-*-flash-high` | `gemini-3.8-flash-high` |
| `opencode/muse-spark-latest` | opencode2api proxy | `opencode/muse-spark-*` | `opencode/muse-spark-1.3-contributor-free` |

- **Version Precedence**: Higher semantic versions always precede older
  releases (e.g. 3.8 before 3.7 before 3.6, and 1.3 before 1.2).
- **Per-Role Fallback Chains**: Roles can define specialized fallback
  sequences, ensuring immediate cross-provider redundancy.

---

## Environment Interface

The runner reads everything from the environment (no CLI overrides for
secrets or target selectors):

| Variable | Used for | Required |
|---|---|---|
| `GITHUB_TOKEN` | GitHub REST API auth (comments, labels, PR metadata) | in CI |
| `GITHUB_REPOSITORY` | Repo slug (`owner/repo`) for API calls | in CI |
| `GITHUB_EVENT_PATH` | JSON event payload from the Actions trigger | in CI |
| `PR_NUMBER` / `ISSUE_NUMBER` | Target selector for slash-command dispatches | in CI |
| `REVIEW_BASE_REF` / `REVIEW_HEAD_REF` | Pinned refs for the local git diff range in same-repo reviews; both-or-neither (without refs the runner uses the API snapshot, or the local fallback without a token) | in CI (same-repo); local |
| `REVIEW_BASE_SHA` / `REVIEW_HEAD_SHA` | Workflow-verified SHAs the pinned refs must resolve to (without refs, the API snapshot or locally resolved commits must match them); both-or-neither. The pinned/resolved pair is recorded in the report and, on the pinned/API publish path, passed as the publish pair-check (`expected_base_sha`/`expected_head_sha`) | in CI (same-repo); local |
| `CPA_BASE_URL`, `CPA_API_KEY` | CPA LLM provider (secrets) | for CPA |
| `OPENCODE2API_BASE_URL1`, `OPENCODE2API_BASE_URL`, `OPENCODE2API_BASE_URL2`, `OPENCODE2API_API_KEY` | opencode2api proxy LLM provider (secrets, BASE_URL1 primary) | for opencode |
| `.env` | Any of the above; auto-loaded from the repo root or `github_bot/` | optional |

Provider/model definitions live in `github_bot/config/LLM_config.example.json`
(copy it to `LLM_config.json`; `${VAR}` placeholders are interpolated from the
environment). The bot resolves its own identity via `GET /user` with `GITHUB_TOKEN` when
possible. Sticky comments are updated in place only when the existing comment's
first line exactly matches the report marker and its author is the resolved
identity (or, when identity resolution fails for the installation-token
`GITHUB_TOKEN`, a trusted GitHub Actions bot login such as
`github-actions` / `github-actions[bot]`). Comment search paginates up to 10
pages of 100 comments; if the search is incomplete (non-list response or the
10-page cap is hit with a full final page) the bot refuses to post a new
comment and raises an error instead of risking a duplicate.
