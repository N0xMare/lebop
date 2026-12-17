# lebop — Product Specification

The authoritative public product contract for **lebop v0.2.2** — a zero-dependency Zig (`0.17.1`, `std`-only) agentic Linear control plane compiling from one pure Sans-IO core into a native static CLI + Dual-Era stdio MCP binary, embeddable Zig libraries (`lebop_core` and `lebop`), and a 9-symbol `wasm32-freestanding` module for Cloudflare Workers & Durable Objects (`LebopWorkspaceDO`).

If anything here disagrees with the code, **the code wins** — open a PR updating this spec. For internal module layout and binary/Wasm engineering budgets, see [`docs/v2-architecture.md`](v2-architecture.md).

---

## 1. Product Identity & Scope

`lebop` is built for **external coding harnesses** (agent TUIs, multi-agent orchestrators, IDE MCP hosts) and engineers operating Linear at scale.

- **Identity:** Linear **Personal API Key (PAK)** first (`lebop auth login`). `lebop` is not a Linear OAuth `actor=app` host and does not emit Agent Activities; `agent-session list|view` provides read-only inspection of sessions created by other tools.
- **Zero-dependency native runtime:** single static binary (~887 KiB on macOS arm64; ~887 KiB–1.03 MiB across macOS and Linux static PIE targets; ~2.3 ms cold start, ~2.0 MiB RSS).
- **Unified 108-op registry (`src/core/ops.zig`):**
  - **104** full domain MCP tools (**103/103** exact `v0.1.1` drop-in names + `list_users`)
  - **3** compact progressive-discovery meta-tools (`lebop_catalog`, `lebop_schema`, `lebop_call`)
  - **1** CLI-only domain op (`notifications`)
  - Total: **108 registered ops** (**105** CLI-facing domain ops + **3** compact meta ops).
- **Deliberately out of scope:** interactive human-only ergonomics (branch creation / `issue start`, PR wrappers, browser-open shortcuts — pair with `@schpet/linear-cli` if wanted), team create/delete/autolinks (UI-managed), automatic cache-format migrations (clear cache and re-pull), watch/autopush daemons, and conflict auto-merging after stale refusal.

---

## 2. Installation, Auth & Configuration

### 2.1 Installation
- **Prebuilt static binary (macOS & Linux, arm64 & x64):**
  ```sh
  curl -fsSL https://raw.githubusercontent.com/N0xMare/lebop/main/scripts/install.sh | bash
  ```
  Verifies SHA-256 against `SHA256SUMS` and installs to `~/.local/bin/lebop` (override with `LEBOP_INSTALL_DIR` or pin `LEBOP_VERSION=v0.2.2`).
- **From source (Zig 0.17.1 only):** `zig build -Doptimize=small` produces `zig-out/bin/lebop` and `zig-out/wasm/lebop.wasm` (`zig build wasm-opt` adds Binaryen `-Oz` optimization).

### 2.2 Auth Storage (`~/.lebop/auth.json`) & Header Rules
- Credentials persist in `~/.lebop/auth.json` (**schema v2**, atomic temp-file + `rename`, mode **`0600`**), keyed by Linear organization `urlKey` slug with a `default` workspace pointer:
  ```json
  {
    "version": 2,
    "default": "acme",
    "workspaces": {
      "acme": {
        "token": "lin_api_..."
      }
    }
  }
  ```
- **Login & management:** `lebop auth login --token-env LINEAR_API_KEY` (or `--token`, with optional `--no-default` / `--no-verify`) validates against Linear `viewer` + `organization` before persisting. `auth status` never prints raw secrets; `auth list`, `auth switch <slug>`, and `auth whoami` manage and inspect workspace entries.
- **Authorization header rule (`src/core/graphql.zig`):** tokens starting with `lin_api_` send raw `Authorization: <token>`; all other tokens send `Authorization: Bearer <token>` (preserving OAuth bearer compatibility).
- **Workspace & token resolution precedence:**
  1. Explicit `--workspace <slug>` flag (or per-call MCP `workspace` argument)
  2. `LEBOP_WORKSPACE` environment variable
  3. `auth.json` `default` slug (or the sole workspace entry if only one exists)
  4. Env fallback (`LINEAR_API_KEY` or `LEBOP_SANDBOX_TOKEN`, paired with `LEBOP_WORKSPACE` / `LEBOP_LIVE_WORKSPACE`) when no `auth.json` entry matches (designed for CI/sandbox execution).
- On HTTP `401`, `lebop` fails cleanly with `auth_error` and never silently re-authenticates.

### 2.3 Optional User Config (`~/.lebop/config.yaml`)
Optional strict-YAML config edited via comment-preserving line-level patching (`lebop config set-team <workspace> <TEAM>` / MCP `set_workspace_default_team`). Currently `config.yaml` persists `workspace_team_defaults`:

```yaml
workspace_team_defaults:
  acme: ENG
  acme-staging: STG
```

CLI team fallback currently uses command `--team` / positional team > global `--team` > `LEBOP_LIVE_TEAM` (for `new` and `project create`).

### 2.4 Environment Variables

| Variable | Effect |
| :--- | :--- |
| `LEBOP_HOME` | Override `~/.lebop` root (auth, config, cache, publish reviews) |
| `LEBOP_WORKSPACE` | Active workspace slug override |
| `LINEAR_API_KEY` / `LEBOP_SANDBOX_TOKEN` | Fallback API token when `auth.json` has no matching workspace |
| `LEBOP_LIVE_WORKSPACE` | Fallback workspace slug paired with env API token |
| `LEBOP_LIVE_TEAM` | Fallback default team key for CLI `new` / `project create` (and live sandbox E2E) |
| `LEBOP_CONFIG_PATH` / `LEBOP_CACHE_DIR` | Override config file path or cache root |
| `LEBOP_API_URL` / `LEBOP_ALLOW_CUSTOM_API_URL=1` | Custom GraphQL endpoint (non-localhost requires `=1`) |
| `LEBOP_MACHINE_FORMAT` | Force CLI output format (`toon` \| `json` \| `pretty` \| `auto`) |
| `LEBOP_HUMAN=1` | Human/maintainer indented output (`--human`) |
| `LEBOP_REMOTE_URL` / `LEBOP_REMOTE_TOKEN` | Default remote `LebopWorkspaceDO` URL and bearer token for `--remote` |
| `CF_ACCESS_CLIENT_ID` | Optional Cloudflare Access Service Auth client ID for `--remote` |
| `CF_ACCESS_CLIENT_SECRET_FILE` / `CF_ACCESS_CLIENT_SECRET` | Optional Cloudflare Access secret (prefer mode-`0600` file, bounded to 4 KiB) |

---

## 3. AXI Machine Output Contract

All dual-surface commands and MCP tools emit structured **`schema_version: 2`** envelopes:

- **Encoding rules:**
  - **CLI default (`auto`):** dense **TOON** for uniform tabular/list payloads; **compact JSON** for flat or deeply nested objects. Override via `--format toon|json|pretty`, `--pretty`, or `LEBOP_MACHINE_FORMAT=json` (`--json` is a legacy alias for `--format auto`; pass `--format json` or `LEBOP_MACHINE_FORMAT=json` to force compact JSON).
  - **`--human` (`LEBOP_HUMAN=1`):** indented human-readable output (maintainer/dev aid; agents should stay on machine output).
  - **MCP tool text:** **compact JSON** always (hosts reliably `JSON.parse`).
  - **Unified `raw` envelope:** both CLI `lebop raw` and MCP `raw_graphql` emit `{ schema_version: 2, ok: true, data, _meta? }` (pipe via `lebop raw '...' --format json | jq '.data'`).
- **Density controls:**
  - **`--fields`** (and MCP `fields`): `default` (slim projection), `full`, or comma-separated field list projected via comptime `FieldMask`.
  - **`--omit-nulls`**: omits null fields on non-tabular objects.
  - **`--actionable-next`**: limits `next[]` strictly to concrete continuations (pagination cursors, truncation recovery, pending `review_id`, error remediation).
- **Content size policy (64 KiB UTF-8 cap):**
  - Primary markdown bodies (issue descriptions, comments, project content, documents) default to **`65,536` bytes** (`DEFAULT_CONTENT_MAX_BYTES`), truncated cleanly at UTF-8 codepoint boundaries with truncation metadata (`description_truncated` / `content_truncated`, `description_original_bytes` / `content_original_bytes`, `description_limit_bytes` / `content_limit_bytes`, `body_source`, and optional `hint`).
  - Override per call with `--max-bytes N` / `max_bytes`, `--full-content` / `full_content: true`, or CLI `--content-file PATH` (writes full body to host disk; never writes through a symlink final path). Never rewrite a body from truncated output.
- **Pagination & telemetry:**
  - List and search endpoints expose `has_more` and `next_cursor`.
  - When Linear returns rate-limit headers, responses include an additive `_meta.linear_api` object (`request_count`, `workspaces`, `rate_limit.{requests,endpoint,complexity}`). `_meta.linear_api` is budget telemetry only — never a completeness indicator.
- **CLI exit codes:**
  - `0` — success (`--help` and `--version` exit `0`)
  - `1` — runtime, validation, CAS, auth, permission, rate-limit, or Linear API error (structured error envelope emitted on stdout in machine mode, stderr in `--human` mode)
  - `2` — CLI syntax / argument parsing error (unknown flag, missing flag value, bad usage)

---

## 4. Structured Error Taxonomy (`LebopError`)

Every failure across CLI, native MCP, embedded `Client`, and `LebopWorkspaceDO` uses a stable wire `code` (`src/core/errors.zig`), optional `hint`, optional per-field `issues[]` (`{ code, path[], message }`), and optional `details`:

| `code` | Meaning |
| :--- | :--- |
| `auth_error` | Missing/invalid PAK, expired bearer, HTTP 401, or invalid `LEBOP_REMOTE_TOKEN` |
| `config_error` | Malformed `~/.lebop/config.yaml`, unresolved workspace/team, or invalid custom API URL |
| `validation_error` | Semantic domain error (bad state/team/plan cycle, batch cap exceeded, lint strict block, step limit) |
| `invalid_arguments` | Strict schema rejection (`unrecognized_keys`, `invalid_type`, `too_small`, `too_big`) with `issues[]` paths |
| `cas_error` | `updatedAt` stale-guard mismatch, tampered `content_hash`, or already-applied `review_id` |
| `network_error` | Transport/TLS failure, timeout, or upstream 5xx after retries |
| `rate_limit_error` | Linear HTTP 429 / complexity exhaustion or `Retry-After` exceeding the 60s retry cap |
| `permission_error` | Linear HTTP 403 / `FORBIDDEN` / `INSUFFICIENT_PERMISSIONS`, or mutating op blocked by read-only policy |
| `not_found` | Unknown issue/project/entity, unknown MCP tool, or non-allowlisted workspace |
| `unknown` | Unclassified internal error |

---

## 5. Linear API & Behavioral Conventions

These verified Linear contracts are enforced directly in Zig (`src/core/`):

- **Zero-deprecation GraphQL:** every query, mutation, and input type is audited by `zig build schema-check` (against live Linear introspection and `--fetch-sdl` against Linear's official GraphQL schema SDL) with **0 deprecated fields** (e.g., project status uses `statusId` resolution rather than deprecated state fields).
- **Priority scale:** integer `0` = none, `1` = urgent, `2` = high, `3` = medium, `4` = low.
- **Label replace semantics:** Linear's `issueUpdate.input.labelIds` **replaces** the entire label array (not additive — keep this in mind when calling `raw_graphql` mutations). `create_issue` and `plan apply` resolve label names to team `labelIds`.
- **Identifier batching & virtual fields:** `issue(id: "TEAM-101")` accepts either `TEAM-NN` or UUID, whereas `IssueFilter` has no `identifier` field. Multi-issue reads (`show TEAM-101 TEAM-102`, `get_issue` with `identifiers`, `pull`) use aliased GraphQL queries capped fail-closed at `MAX_BATCH_SIZE = 50`.
- **Single-call multi-field & surgical updates:** `set` / `update_issue` updates multiple fields in 1 mutation (`title`, `priority`, `estimate`, `state_id`, `due_date`, `description` or `description_patch: [{old, new, replace_all?}]`, `expected_updated_at`, `lint_fix`). `description` and `description_patch` are mutually exclusive.
- **Best-effort `updatedAt` CAS stale guards:** Linear exposes no atomic mutation-level `expectedUpdatedAt` precondition. Guarded writes (`push`, `plan apply`, `publish apply`, `update_issue` with `expected_updated_at`) preflight remote `updatedAt` immediately before mutating and abort with `cas_error` on drift. The guard is entity-level (any field edit bumps `updatedAt`); `--force --yes` / `force: true, confirm: true` is the explicit override.
- **Relations:** Linear's `issueRelationCreate` is idempotent on `(issueId, relatedIssueId, type)`, but Linear stores **at most one relation per issue pair** (last write wins). Creating a `duplicate` relation may auto-move issues to Linear's `Duplicate` canceled state. Relation deletion takes the relation UUID.
- **Entity lifecycle nuances:**
  - `issueArchive` accepts `TEAM-NN` directly in 1 RTT (no UUID pre-resolution required).
  - `project.description` is the short tagline (≤255 chars); `project.content` is the long-form markdown body.
  - `cycleCreate` is refused by Linear's API (cycles are generated from team settings); `cycle archive` unlinks issues and has no unarchive.
  - Single-record getters for archived `initiative` entities throw "Entity not found" in Linear — `initiatives.get` uses a filtered `includeArchived: true, first: 1` query (`milestones.get` uses direct `projectMilestone(id: $id)`).
  - Linear re-renders/normalizes markdown on every write; `push` does **not** rewrite local cache snapshots (re-pull after `push` to refresh local `_server` snapshots).
- **Explicit confirmation gate (`--yes` / `confirm: true`):** required on all destructive, restore, overwrite, force, and batch-apply operations (`archive`, `unarchive`, `comment delete`, `unlink`, `attachment delete`, `project|project-update|initiative|initiative-update|doc soft-delete`, `initiative archive|unarchive|remove-project`, `milestone|label|view delete`, `cycle archive`, `plan apply` without `--dry-run`, `plan pull`, `publish apply`, `push --force`). Raw GraphQL mutations additionally require `--allow-mutation --yes` (MCP: `allow_mutation: true, confirm: true`).
- **Transport density defaults:** CLI `show` includes relation summaries by default (`--no-relations` to omit) and omits comments (`--comments` to include); MCP `get_issue` omits both by default (`include_relations: true`, `include_comments: true`).
- **Retry & rate-limit governance (`src/core/rate_limit.zig`):** transient 5xx/network errors and HTTP 429 responses retry up to `DEFAULT_MAX_ATTEMPTS = 5` with exponential backoff (`200 ms` initial, `5,000 ms` max) and deterministic SplitMix64 jitter (`80%..120%`). Explicit `Retry-After` headers are honored up to `60,000 ms` (`DEFAULT_MAX_RATE_LIMIT_DELAY_MS`); waits exceeding 60s fail closed immediately with `rate_limit_error`. Across sessions, the pure Sans-IO `Governor` tracks `x-ratelimit-requests-*`, `x-ratelimit-complexity-*`, and 429 cooldowns to throttle pre-flight when remaining budget drops to `<= 1` inside the 60s reset window.

### 5.1 Complete 108-Op Surface Summary

| Domain | CLI verbs | MCP tools (`full` / `core`*) | Confirm (`--yes` / `confirm: true`) |
| :--- | :--- | :--- | :--- |
| **Workspace** | `workspace explore`, `workspace fetch` | `explore_linear_workspace`*, `fetch_linear_workspace`* | — |
| **Auth / Config** | `auth login\|status\|list\|switch\|whoami`, `whoami`, `config set-team` | `whoami`, `refresh_whoami`, `list_workspaces`, `set_default_workspace`, `set_workspace_default_team` | — |
| **Teams / Users / Lookups** | `teams`, `team view`, `states`, `members`, `users`, `lookup label\|state\|user` | `list_teams`, `get_team`, `list_workflow_states`, `list_team_members`, `list_users`, `lookup_label_by_name`, `lookup_state_by_name`, `lookup_user_by_email` | — |
| **Issues** | `list`, `search`, `show`, `new`, `set`, `bulk`, `archive`, `unarchive`, `history` | `list_issues`*, `search_linear`*, `get_issue`*, `create_issue`*, `update_issue`*, `bulk_update_issues`, `archive_issue`, `unarchive_issue`, `list_issue_history`* | `archive`, `unarchive` |
| **Comments** | `comment list\|add\|update\|delete` | `list_comments`*, `add_comment`*, `update_comment`, `delete_comment` | `delete` |
| **Relations** | `relations [update]`, `link`, `unlink` | `list_relations`, `add_relation`, `update_relations`, `delete_relation` | `unlink` / `delete_relation` |
| **Attachments** | `attachment list\|link\|update\|delete` | `list_attachments`, `link_url_to_issue`, `update_attachment`, `delete_attachment` | `delete` |
| **Projects & Updates** | `projects`, `project view\|create\|update\|soft-delete`, `project-update list\|create\|update\|soft-delete` | `list_projects`*, `get_project`*, `create_project`, `update_project`, `soft_delete_project`, `list\|create\|update\|soft_delete_project_update` | `soft-delete` |
| **Initiatives & Updates** | `initiatives`, `initiative view\|create\|update\|archive\|unarchive\|soft-delete\|add-project\|remove-project`, `initiative-update list\|create\|update\|soft-delete` | `list\|get\|create\|update\|archive\|unarchive\|soft_delete_initiative`, `initiative_add_project`, `initiative_remove_project`, `list\|create\|update\|soft_delete_initiative_update` | `archive`, `unarchive`, `soft-delete`, `remove-project` |
| **Docs / Milestones / Cycles / Labels** | `docs`, `doc view\|create\|update\|soft-delete`, `milestones`, `milestone view\|create\|update\|delete`, `cycles`, `cycle view\|update\|archive`, `labels`, `label create\|update\|delete` | `*_document`, `*_milestone`, `*_cycle`, `*_label` | `soft-delete`, `delete`, `archive` |
| **Views / Sessions / Custom Fields / Inbox** | `view list\|show\|issues\|create\|update\|delete`, `agent-session list\|view`, `custom-field list\|get\|set`, `notifications` *(CLI-only)* | `list\|get\|create\|update\|delete\|materialize_view`, `list\|get_agent_session`, `list_custom_fields`, `get_issue_custom_fields`, `set_issue_custom_field` | `view delete` |
| **Cache / Diff / Publish** | `pull [IDs \| --project]`, `status`, `diff [ID \| --project]`, `push`, `cache gc`, `publish review\|apply` | `pull_issues`*, `pull_project`, `cache_status`*, `diff_issue`, `diff_project`, `push_changes`, `cache_gc`, `review_linear_changes`*, `publish_linear_changes`* | `push --force`, `publish apply` |
| **Plans & Lint** | `plan validate\|lint\|apply\|diff\|pull`, `lint` | `plan_validate`, `plan_lint`, `plan_apply`, `plan_diff`, `plan_pull`, `lint_text`, `lint_files` | `plan apply` (non-dry-run), `plan pull` |
| **Meta & Escape Hatch** | `help`, `schema-op`, `call`, `raw` | `lebop_catalog`, `lebop_schema`, `lebop_call` (`compact` profile), `raw_graphql`* | `raw` mutations (`--allow-mutation --yes` / `allow_mutation + confirm`) |

*\*Included in the default `core` (17-tool) MCP profile.*

---

## 6. Markdown Lint Rules (`src/core/lint.zig`)

Linear's markdown renderer silently mutates specific constructs on write. `lebop lint` (`lint_text` / `lint_files`), `plan lint`, and inline `--lint-fix` (`lint_fix: true`) run an O(N) streaming scan and non-overlapping fix pass followed by a post-fix re-scan.

### Universal Linear Renderer Rules (always active)

| Rule | Condition | Severity | Safe Auto-Fix (`--fix` / `--lint-fix`) |
| :--- | :--- | :--- | :--- |
| `L001` | Markdown table cell begins with `\d+\.` (ordered-list marker) | `warn` | Rewrite `N. X` → `Row N — X` |
| `L002` | Markdown table cell begins with `- ` or `* ` (bullet marker) | `warn` | Rewrite to `• X` |
| `L003` | Code fence indented by 4+ leading spaces | `info` | — |
| `L005` | Bare URL inside inline backticks (`` `https://...` ``) | `info` | — |
| `L006` | Non-heading text directly above `---` (becomes setext H2 `## text`) | `warn` | Insert blank line before `---` |

### Repo-Scoped Rules (`lebop_core.lint.lintMarkdownWithContext` Zig Library Hooks)

`R001` and `R002` are exposed through `lebop_core.lint.lintMarkdownWithContext` via `RepoLintContext` for Zig library embedders (not yet loaded from `~/.lebop/config.yaml` by the CLI/MCP runtime):

| Rule | Condition | Engine | Auto-Fix |
| :--- | :--- | :--- | :--- |
| `R001` | Substring missing configured prefix (`path_rewrites`, where `to` ends with `from`, e.g., `{ from: "api/", to: "services/api/" }`) | Plain prefix scan (zero regex) | Apply configured prefix |
| `R002` | Custom pattern (`required_formats`, e.g., `{ pattern: '\bpr-(\d+)\b', suggest: '[#$1]', message: "Use [#N] form" }`) | Linear-time ReDoS-safe PikeVM (`src/core/regex.zig`, `MAX_DEPTH=64`) | Rewrite with `$1..$9` substitution |

---

## 7. Local Cache Loop, Declarative Plans & Reviewed Publish

### 7.1 Local Cache (`~/.lebop/cache/<workspace>/`)
- **Layout:**
  ```text
  ~/.lebop/cache/<workspace>/
  ├── issues/<TEAM-NN>/
  │   ├── description.md          # editable markdown body
  │   ├── metadata.json           # issue metadata + _server snapshot (updated_at, description_hash, description_size, description_mtime_ns)
  │   └── comments.json           # pulled issue comments (written when comments are pulled)
  └── projects/<project-uuid>/
      └── content.md              # editable project body (written by pull --project)
  ```
- **Atomicity & fast dirty detection:** all writes use temp-file + `rename`. `status` / `cache_status` uses an O(1) `stat` fast path (`description_size` + `description_mtime_ns`) with automatic SHA-256 fallback whenever file stats differ or are absent.
- **`metadata.json` snapshot shape:**
  ```json
  {
    "identifier": "TEAM-101",
    "title": "Add usage metering",
    "state": "In Progress",
    "priority": 2,
    "estimate": 3,
    "labels": ["area:billing"],
    "assignee": "eng@example.com",
    "_server": {
      "id": "<issue-uuid>",
      "identifier": "TEAM-101",
      "updated_at": "2026-12-06T00:00:00.000Z",
      "description_hash": "<sha256-hex>",
      "description_size": 1024,
      "description_mtime_ns": 1765000000000000000
    }
  }
  ```
- **Workflow:** `pull TEAM-101..TEAM-105` (or `pull --project <uuid>`) → edit local files → `status` → `diff TEAM-101` (bounded `i32` `d=512` Myers unified diff vs live Linear) → `push --dry-run` → `push [--lint-fix]` (CAS-guarded on remote `updatedAt`; `--force --yes` bypasses). Prune clean old entries safely with `cache gc [--max-age-days N] [--dry-run]`.

### 7.2 Declarative Project Plans (`plan validate|lint|apply|diff|pull`)
One plan directory models **one Linear project + its issues + parent/dependency graph** (there is no `_initiative.md` plan root; link projects into initiatives with first-class `initiative` verbs):

```text
plans/<project-slug>/
├── _project.md      # required: name, team (KEY); optional: linear_id
├── epic.md          # required: title; optional: slug, state, priority (0..4), estimate, labels, parent, blocks/blocked_by/related, linear_id
└── impl.md
```

Example `_project.md` and issue frontmatter:

```markdown
---
name: Billing API v2
team: ENG
---

# Project scope and architecture notes
```

```markdown
---
title: "Design usage metering API"
state: Backlog
priority: 2
estimate: 3
labels:
  - type:feature
parent: epic
blocks:
  - impl
related:
  - ENG-250
---

# Issue body markdown
```

- **Slug & refs:** filename stem is the slug (override with `slug:`). Non-issue files (`README.md`, `CHANGELOG.md`, `NOTES.md`) are ignored. `parent:` and snake_case relation lists (`blocks`, `blocked_by`, `related`) resolve local slugs or external `TEAM-NN` / UUID identifiers.
- **`plan validate <dir>`** (MCP also accepts virtual `files: [{name, content}]`): verifies frontmatter, slug uniqueness, ref resolution, parent acyclicity via Kahn topological sort (`topo_order`), and counts lint warnings.
- **`plan lint <dir> [--fix]`**: runs Linear renderer lint across every `.md` file in the plan directory.
- **`plan apply <dir> [--dry-run] --yes`**: idempotently creates/reuses the project, creates un-applied issues in topological parent-first order with inline lint-fix, wires relations, and writes `linear_id` back to frontmatter. Re-runs skip already-materialized items with `linear_id`.
- **`plan diff <dir>` / `plan pull <dir> --yes`**: diffs local plan files against live Linear or refreshes local bodies from live Linear while preserving frontmatter.
- **Shared-plan collaboration rule:** designate **one first-applier** per plan directory and commit `linear_id` writeback to git immediately before anyone else applies (parallel first-apply creates duplicate Linear issues).

### 7.3 Two-Step Hash-Locked Publish (`publish review` / `publish apply`)
For structured multi-entity batches (`{ op: "update"|"create"|"comment"|"archive", identifier?, ..., expected_updated_at? }` or `--plan <dir>`):
1. **`publish review` (`review_linear_changes`):** validates inputs (fail-closed above `MAX_BATCH_SIZE = 50`), computes Myers diffs, checks live remote `updatedAt` CAS conflicts, runs markdown lint, calculates SHA-256 `content_hash`, and stores the review record in `~/.lebop/publish-reviews/<review_id>.json` (or DO SQLite `lebop_reviews`).
2. **`publish apply` (`publish_linear_changes`):** requires `review_id`, exact SHA-256 `content_hash`, and `--yes` / `confirm: true`. Native CLI/MCP enforce exact SHA-256 `content_hash` verification (`cas_error` on mismatch); replay protection rejecting an already-applied `review_id` with `cas_error` is additionally enforced in Cloudflare `LebopWorkspaceDO` (`lebop_reviews`).

---

## 8. Dual-Era MCP Contract (`lebop mcp` & `POST /mcp`)

### 8.1 Protocol Versions & Wire Rules
`lebop` implements **Dual-Era MCP** identically on native stdio (`src/bin/mcp_stdio.zig`) and Cloudflare Streamable HTTP (`cloudflare/src/durable_object.ts`):

- **MCP `2026-07-28` (stateless tools-only):**
  - Supports `server/discover` for single-call capability, supported-version, and server-info discovery (`DiscoverResult`), plus `tools/list` tool catalog responses, both with `resultType: "complete"`, `ttlMs`, and `cacheScope` caching metadata.
  - Tool executions return `resultType: "complete"`.
  - Unsupported protocol versions return JSON-RPC error **`-32022`** (`UnsupportedProtocolVersionError`).
  - **SEP-2243 HTTP headers:** validates `MCP-Protocol-Version`, `Mcp-Method`, and `Mcp-Name` (with Base64 sentinel decoding) against the JSON-RPC body, returning **`-32020`** (`HeaderMismatch`) on mismatch.
  - Unknown methods return HTTP **`404`** on HTTP transport; stateless `2026-07-28` responses omit `Mcp-Session-Id`.
  - `lebop mcp --remote <url>` automatically mirrors SEP-2243 headers when proxying a stdio client to a remote HTTP endpoint.
- **Legacy backward compatibility:** full negotiation for **`2025-11-25`** (legacy default), **`2025-06-18`**, **`2025-03-26`**, and **`2024-11-05`**.
- **Strict validation & errors:** every tool schema sets `additionalProperties: false`; unknown keys fail with `invalid_arguments` (`unrecognized_keys`). Unknown tool names return `isError: true` wrapping a structured `not_found` JSON envelope.
- **Read-only mode:** `--read-only` (stdio) or `X-Lebop-Mode: read_only` (HTTP) hides and rejects all mutating ops (`permission_error`).

### 8.2 Progressive Discovery Profiles

| Profile | Tools | Surface |
| :--- | :---: | :--- |
| `compact` | **3** | `lebop_catalog`, `lebop_schema`, `lebop_call` — ~300-token base prompt; dispatches all **104** domain MCP tools by tool name or dot-op name |
| `core` *(default)* | **17** | `explore_linear_workspace`, `fetch_linear_workspace`, `get_issue`, `list_issues`, `update_issue`, `create_issue`, `list_comments`, `add_comment`, `list_projects`, `get_project`, `search_linear`, `list_issue_history`, `pull_issues`, `cache_status`, `review_linear_changes`, `publish_linear_changes`, `raw_graphql` |
| `full` | **104** | Complete domain parity (**103/103** exact `v0.1.1` tool names + `list_users`): full CRUD across issues/bulk/unarchive, comments, relations, attachments, projects/updates, initiatives/updates, documents, milestones, cycles, labels, saved views, agent sessions (read-only), custom fields, lookups, plans, cache/push/diff/gc, lint, local auth/config |

Local-FS tools (`plan_*` with `dir`, `push_changes`, `lint_files`, `cache_gc`, `list_workspaces`, `set_default_workspace`, `set_workspace_default_team`) run natively on CLI and local stdio MCP. On remote Cloudflare HTTP MCP, use stateless equivalents (`lint_text`, `review_linear_changes`, `publish_linear_changes`, `update_issue` + `description_patch`, `plan_validate`/`plan_lint` with `files`, `diff_issue`/`diff_project` with inline text).

---

## 9. Cloudflare `LebopWorkspaceDO` & `--remote` Routing

`cloudflare/` embeds `lebop.wasm` (9-symbol `wasm32-freestanding` ABI, 4-slot arena pool, zero-escape raw-body fast paths) inside a SQLite-backed Durable Object keyed by workspace slug:

- **Hot DO SQLite mirror (`lebop_entities`):** hydrated with canonical Zig `issue_shell` records (including SHA-256 `description_hash`) via chunked `transactionSync` upserts. Reads serve from the mirror by default (`"source": "do_sqlite_mirror"`) when populated, with `fresh: true` forcing live Linear GraphQL and automatic live fallback when unpopulated.
- **HMAC-SHA256 webhooks (`POST /webhooks/linear`):** edge validates 64-hex `Linear-Signature`, 4 MiB body limit, and allowlisted workspace before waking a DO; Wasm (`lebop_ingest_webhook_raw`) performs timing-safe HMAC-SHA256 verification and 5-minute replay-window enforcement.
- **Self-echo suppression (`lebop_recent_mutations`):** fingerprints mutations originating from the DO so returning Linear webhooks do not trigger redundant agent wakeups.
- **Atomic leases (`lebop_leases`) & event log (`lebop_events`):** `claimLease` (re-entrant renewal, TTL clamped `1,000..3,600,000 ms`, default `300,000 ms`), `releaseLease`, and `drainEvents` (bounded to 5,000 rows).
- **Global cross-request rate governor (`lebop_rate_limits`):** persists `Governor` quota windows and 429 cooldowns across concurrent requests; `lebop_kv_cache` caches slow-changing metadata (5m TTL) with mutation/webhook invalidation.
- **Edge security hardening:** `preview_urls: false` in `wrangler.jsonc`; fail-closed stateless edge bearer auth (`LEBOP_REMOTE_TOKEN`) and workspace allowlist before `idFromName()`; minimal unauthenticated `GET /health` (`{ ok: true, service: "lebop-workspace" }`, zero DO wake/stats leak); optional opaque wildcard Workers Route (`LEBOP_WORKER_ROUTE` / `LEBOP_ZONE_NAME`), `LEBOP_DISABLE_WORKERS_DEV=1`, and Cloudflare Access Service Auth (`CF_ACCESS_CLIENT_ID` / `CF_ACCESS_CLIENT_SECRET_FILE`, with Bypass strictly on `/webhooks/linear`).
- **Native `--remote` routing:** `lebop --remote https://<your-lebop-host>/rpc ...` (CLI) and `lebop mcp --remote https://<your-lebop-host>/mcp` (stdio MCP proxy) route transparently to `LebopWorkspaceDO` using `LEBOP_REMOTE_TOKEN` and optional `CF_ACCESS_*` headers.

---

## 10. Zig Embedding Library Surface

External Zig `0.17.1` projects can depend directly on `lebop` via `build.zig.zon` (zero transitive dependencies) and import two curated modules verified by `tests/embed_smoke.zig`:

- **`@import("lebop_core")` (`src/core/root.zig`) — pure Sans-IO core:**
  - `session.Session.createTyped` / `stepTyped` driving `ports.StepInput` → `ports.Effect` (`.http_batch`, `.sleep_ms`, `.done`, `.err`) with zero OS/network imports and zero Zig-to-Zig JSON IPC round-trips.
  - `rate_limit.Governor` (pure Sans-IO cross-session quota & backoff tracker with JSON snapshot persistence).
  - `webhook.ingestWebhook` / `ingestWebhookJson` (typed HMAC-SHA256 verification + canonical `issue_shell`).
  - `mcp_proto.handleParsedRequestTyped`, `ops`, `lint`, `plan`, `diff`, `patch`, `toon`, `yaml`, `regex`, `errors`.
- **`@import("lebop")` (`src/adapters/native.zig`) — native batteries-included client:**
  - `Client.init(gpa, io, ClientConfig)` / `Client.invoke(op, args, InvokeOptions)` / `Client.runSession(StartRequest)` — requires zero `std.process.Environ.Map` or global environment mutation.
  - `http.NativeDriver` (persistent keep-alive TLS 1.3 client with `Governor`, `MAX_HTTP_BODY_BYTES = 16 MiB`, gzip/deflate only).
  - `fs.Store.initExplicit(io, base_dir, ExplicitOpts)` and `local_ops` for embedded local-FS plan/cache execution.

---

## 11. Hard Safety Bounds & Verification Gates

- **Execution bounds:** `MAX_DEPTH = 64` (YAML/regex/TOON/JSON), `MAX_SESSION_STEPS = 64`, `MAX_BATCH_SIZE = 50`, Myers diff `d = 512` (`<= 1 MiB`), `Retry-After` max sleep `60,000 ms`, `MAX_HTTP_BODY_BYTES = 16 MiB` (native), `4 MiB` request body cap and `MAX_MCP_BATCH = 20` (concurrency 4) on `LebopWorkspaceDO`.
- **Automated verification (CI + Release):**
  - `actionlint .github/workflows/*.yml`, `shellcheck scripts/install.sh bin/install-claude`, and 4-file version parity (`src/core/version.zig`, `build.zig.zon`, `cloudflare/package.json`, `FALLBACK_SERVER_VERSION` in `cloudflare/src/durable_object.ts`)
  - `zig fmt --check build.zig build.zig.zon src tests` and agent skill frontmatter validation
  - `zig build test --summary all` (core unit tests, VOPR-style `src/core/dst_test.zig`, adapter/CLI tests, `tests/embed_smoke.zig`)
  - `zig build e2e -Doptimize=small` (offline CLI + Dual-Era MCP + size/perf budgets)
  - Hard size budgets (CI + Release): `< 1.2 MiB` across all 4 native targets; `< 340 KiB` raw / `< 130 KiB` gzip for `lebop.opt.wasm`
  - Cloudflare pack (CI + Release): `bun run typecheck` (`tsc --noEmit`), `bun run test:wasm`, and `wrangler deploy --dry-run`
  - Release-only gates: live multi-workspace Linear sandbox E2E (`zig build e2e -Doptimize=small -- --live` with `LEBOP_SANDBOX_TOKEN` and `LEBOP_2ND_SANDBOX_TOKEN`) and `scripts/install.sh` smoke testing
- **Local / scheduled live suites:**
  - Weekly canary (`.github/workflows/canary.yml`): `zig build schema-check` / `zig build schema-check -- --fetch-sdl` (zero deprecated Linear GraphQL fields) and live sandbox E2E
  - Local / live Cloudflare suites: `bun run test:workerd` (local `workerd` DO suite), `bun run test:live`, and `bun run test:webhook`

---

## 12. Agent Skills & Slash Commands (`agents/`)

`lebop` ships **six self-contained skills** strictly separated by medium (CLI vs MCP) plus five CLI slash commands (`agents/commands/lebop-{research,pull,push,publish,lint}.md`):

| Install name (`name:`) | Path | Medium & Role |
| :--- | :--- | :--- |
| `lebop-cli` | `agents/skills/cli/lebop/SKILL.md` | CLI monolith control plane (105 domain ops + 3 compact meta ops) |
| `lebop-cli-program` | `agents/skills/cli/lebop-program/SKILL.md` | CLI program planning, initiatives & declarative plans |
| `lebop-cli-execution` | `agents/skills/cli/lebop-execution/SKILL.md` | CLI issue day-loop & cache/publish execution |
| `lebop-mcp` | `agents/skills/mcp/lebop/SKILL.md` | MCP monolith control plane (`compact` 3 / `core` 17 / `full` 104) |
| `lebop-mcp-program` | `agents/skills/mcp/lebop-program/SKILL.md` | MCP program planning (`full` or `compact` profile) |
| `lebop-mcp-execution` | `agents/skills/mcp/lebop-execution/SKILL.md` | MCP issue day-loop (`core`, `compact`, or `full` profile) |

Frontmatter `name:` values are CI-enforced in `.github/workflows/ci.yml`. Install symlinks into `~/.claude/` via `./bin/install-claude`, or point any MCP/agent host at the matching `SKILL.md` (load one skill matching medium × role). See [`agents/README.md`](../agents/README.md).
