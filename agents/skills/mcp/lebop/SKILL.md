---
name: lebop-mcp
description: "Linear workspace research and writes via lebop v0.2.0 MCP tools (no shell required). Compact (3), core (17), and full (39) profiles across local stdio and Cloudflare DO Streamable HTTP: explore/fetch, batched get_issue, multi-field/patch update_issue, pull, reviewed publish, plans, lint, raw_graphql. Personal API key only; MCP medium only."
---

# lebop-mcp

Complete guide for **lebop v0.2.0 MCP** (native `std`-only Zig binary and Cloudflare `LebopWorkspaceDO` WASM runtime — zero Bun/Node runtime dependencies). Tool text is always **compact JSON** (`schema_version: 2`).

**Transport & hot mirror:** The same MCP tools work identically over local stdio (`lebop mcp`) and remote Streamable HTTP (`https://<worker>/mcp` or `?profile=compact`). When responses include `"source": "do_sqlite_mirror"`, reads came from the hot Cloudflare DO cache; pass `fresh: true` only when a forced live Linear GraphQL read is needed.

**Identity:** Linear personal API key configured on the server/worker. Not an app-agent host. If lebop MCP tools are unavailable in this host, stop and report that. Do not invent HTTP clients or CLI shell commands — this is the **MCP** medium only.

## Profiles

| Profile | Tools | When |
|---------|-------|------|
| **`compact`** | **3** (`lebop_catalog`, `lebop_schema`, `lebop_call`) | Minimal-context subagents; progressive discovery & typed dispatch over all 39 operations |
| **`core`** (default) | **17** | Day-to-day research, batched reads, multi-field/patch writes, pull, reviewed publish, `raw_graphql` |
| **`full`** | **39** | Direct schemas for teams, users, cycles, labels, milestones, documents, initiatives, relations, projects, plan validation, lint |

### Compact tools (3)

`lebop_catalog` (optional `domain`), `lebop_schema` (`op`), `lebop_call` (`op`, `arguments`) — `op` accepts either dot-names (`issues.get`) or MCP tool names (`get_issue`) for any of the 39 operations.

### Core tools (17)

`explore_linear_workspace`, `fetch_linear_workspace`, `get_issue`, `list_issues`, `update_issue`, `create_issue`, `list_comments`, `add_comment`, `list_projects`, `get_project`, `search_linear`, `list_issue_history`, `pull_issues`, `cache_status`, `review_linear_changes`, `publish_linear_changes`, `raw_graphql`

### Extended tools added in `full` (22 more → 39 total)

- **Teams / users:** `list_teams`, `get_team`, `get_viewer`, `list_users`
- **Issues / relations:** `archive_issue`, `create_relation`, `delete_relation`
- **Projects / initiatives:** `create_project`, `update_project`, `list_initiatives`, `get_initiative`
- **Docs / milestones / cycles / labels:** `list_documents`, `get_document`, `create_document`, `list_milestones`, `create_milestone`, `list_cycles`, `list_labels`, `create_label`, `delete_label`
- **Plan / lint:** `validate_plan`, `lint_text`

## Kernel (always)

- **Relations & comments on `get_issue`:** omitted by default; pass `include_relations: true` / `include_comments: true` when needed. Supports batched `identifiers: [...]`, `fields` projection, per-call `max_bytes`, and `fresh: true`.
- **Surgical guarded edits:** prefer `description_patch: [{old, new}]` + `expected_updated_at` + `lint_fix: true` on `update_issue` (works identically on local stdio and remote Cloudflare MCP). Do not pass both `description` and `description_patch` together.
- **Explicit confirmation:** pass **`confirm: true`** on `publish_linear_changes`, `archive_issue`, `delete_label`, `delete_relation`, and `raw_graphql` mutations (which also require `allow_mutation: true`).
- **Strict schema validation:** unknown keys return `invalid_arguments` (`unrecognized_keys`). On `compact`, inspect `lebop_schema` before calling `lebop_call` if unsure of field names.
- **Multi-workspace:** pass `workspace` (org `urlKey`) per call when multi-ws; prefer pinning `LEBOP_WORKSPACE` (or worker workspace route) in host config.
- **Large text:** primary bodies default to **64 KiB** UTF-8. Tune with `max_bytes` or pass `full_content: true` only when full wire text is required; never rewrite from a truncated body.
- **Shared plans:** **one first-applier** until `linear_id` writeback is committed — parallel creation without shared ids produces duplicate Linear issues.
- **Prefer first-class tools** over `raw_graphql`. Follow `next` stubs and `next_cursor`.

## Depth ladder

| Level | Use for | Typical tools |
|-------|---------|---------------|
| **L0** | Orient / discover | `lebop_catalog` + `lebop_schema` (on `compact`), or host tool list |
| **L1** | Find + batched read + multi-field/patch write | `list_issues`, `search_linear`, `get_issue`, `update_issue`, `add_comment`, `create_issue` |
| **L2** | Research + pull/status + reviewed batch publish | `explore_linear_workspace`→`fetch_linear_workspace`, `pull_issues`, `cache_status`, `review_linear_changes`→`publish_linear_changes` |
| **L3** | Extended PM (`full` or `compact` `lebop_call`) + escape hatch | `get_team`, `create_project`, `update_project`, `list_initiatives`, `get_initiative`, `create_document`, `create_milestone`, `create_relation`, `validate_plan`, `lint_text`, `raw_graphql` |

Do not call `pull_issues` for research-only.

## Goal → tool chooser

| Goal | Tool(s) |
|------|---------|
| Progressive discovery (`compact`) | `lebop_catalog` → `lebop_schema` → `lebop_call` |
| Workspace research | `explore_linear_workspace` → `fetch_linear_workspace` |
| Filter issues | `list_issues` (slim default; `fields: "full"` or comma list; optional `fresh: true`) |
| Search issues | `search_linear` |
| Read one or many issues | `get_issue` (`identifier` or batched `identifiers`, `fields`, `max_bytes`, `include_relations`, `include_comments`, `fresh`) |
| Multi-field / patched update | `update_issue` (`title`, `description_patch`, `description`, `priority` `0..4`, `estimate`, `state_id`, `due_date`, `expected_updated_at`, `lint_fix`) |
| Comments | `list_comments`, `add_comment` (`lint_fix: true`) |
| Create / archive issue | `create_issue` (`lint_fix: true`), `archive_issue` (`confirm: true`, `full`/`compact`) |
| Relations | `create_relation`, `delete_relation` (`confirm: true`, `full`/`compact`) |
| Pull & freshness check | `pull_issues` (supports `TEAM-1..TEAM-5`), `cache_status` |
| Reviewed batch publish | `review_linear_changes` → `publish_linear_changes` (`review_id`, `content_hash`, `confirm: true`) |
| Projects | `list_projects`, `get_project` (`core`); `create_project`, `update_project` (`full`/`compact`) |
| Initiatives (read) | `list_initiatives`, `get_initiative` (`full`/`compact`) |
| Docs / milestones / cycles / labels | `list_documents`/`get_document`/`create_document`, `list_milestones`/`create_milestone`, `list_cycles`, `list_labels`/`create_label`/`delete_label` (`full`/`compact`) |
| Teams / users / history | `list_teams`, `get_team`, `get_viewer`, `list_users` (`full`/`compact`); `list_issue_history` (`core`) |
| Declarative plan & lint | `validate_plan`, `lint_text` (`full`/`compact`) |
| Escape hatch | `raw_graphql` (mutations require `allow_mutation: true` and `confirm: true`) |

## Workflows

### Progressive discovery (`compact` profile)

1. `lebop_catalog` with optional `domain` (`issues`, `projects`, `teams`, `relations`, `plan`, `lint`, `raw`, …).
2. `lebop_schema` with `op` (e.g. `update_issue` or `issues.update`) to inspect exact fields and safety hints.
3. `lebop_call` with `op` and schema-validated `arguments`.

### Research only

1. `explore_linear_workspace` with `path` (`/`, `/teams`, `/projects`, `/issues`, `/initiatives`, `/documents`, `/cycles`), optional `team` (`/projects` and `/issues`), `query`, `limit`, `cursor`.
2. `fetch_linear_workspace` with a fetchable `path` (`/issues/TEAM-101` or bare `TEAM-101`, `/projects/<uuid>`, `/documents/<uuid>`) and optional `max_bytes` / `full_content`.

### Multi-field & surgical CAS update

- Discover workflow `state_id` UUIDs via `get_team` (`full` or `compact` `lebop_call`).
- Call `update_issue` with `identifier` and all fields to change in one call, using `description_patch: [{old, new, replace_all?}]`, `expected_updated_at`, and `lint_fix: true`.
- Priority integers: `0` none, `1` urgent, `2` high, `3` medium, `4` low.

### Reviewed batch publish

1. Optionally call `pull_issues` (hydrates hot DO mirror on remote) and `cache_status` (auto-hydrated on DO when `cached_issues` is omitted) to inspect remote `updatedAt` freshness.
2. Call `review_linear_changes` with `changes: [{op: "update"|"create"|"comment"|"archive", identifier?, …, expected_updated_at?}]` (and/or `plan_files: [{name, content}]`) to compute Myers unified diffs, CAS conflicts, lint warnings, `review_id`, and SHA-256 `content_hash`.
3. Call `publish_linear_changes` with `review_id`, `content_hash`, `confirm: true` (and `changes` if not auto-hydrated from saved DO review).

### Declarative plan validation (`full` or `compact`)

- Pass virtual `files: [{name, content}]` (`_project.md` with `name` + `team` KEY; issue `*.md` with `title` + optional `slug`, `state`, `priority` `0..4`, `estimate`, `labels`, `parent`, `blocks`/`blocked_by`/`related`, `linear_id`) to `validate_plan` (checks frontmatter, refs, Kahn topological parent order, cycles, and lint count).
- Repair markdown renderer quirks with `lint_text` (`fix: true`). One plan = one project + issues (no `_initiative.md` plan root).

## Hazards & escape hatch

- `content_hash` mismatch or already-applied `review_id` returns `cas_error`; re-run `review_linear_changes` for subsequent edits.
- Linear stores one relation record per issue pair (last write wins); `duplicate` relations may cancel issues as Duplicate.
- Renderer quirks: leave a blank line before `---` (`L006`); never start table cells with `N.` / `-` / `*` (`L001`/`L002`). Pass `lint_fix: true` or run `lint_text`.
- **Escape hatch (`raw_graphql`):** Anything outside the 39 first-class tools — unarchiving issues, creating/attaching initiatives, project/initiative status updates, soft-deleting projects/documents/initiatives, custom fields/views, notifications, or reading agent sessions — runs via `raw_graphql` (pass `allow_mutation: true` and `confirm: true` for mutations).
