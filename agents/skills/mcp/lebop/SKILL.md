---
name: lebop-mcp
description: "Full Linear control plane via lebop MCP tools (compact 3, core 17, or full 104 profiles on local stdio or Cloudflare HTTP): workspace explore/fetch, batched get_issue, multi-field/patch/bulk updates, comments, relations, attachments, projects, initiatives, status updates, docs, milestones, cycles, labels, views, plans, pull/diff/push, reviewed publish, lint, and raw_graphql. MCP only."
---

# lebop-mcp

Complete guide for **lebop MCP** (local stdio or Cloudflare `LebopWorkspaceDO` Streamable HTTP) exposing **104** domain tools across `compact` (3), `core` (17), and `full` (104) profiles. Tool text is always **compact JSON** (`schema_version: 2`).

**Transport, local-FS & Cloudflare cache differences:**
- All **104** domain MCP tools run on local stdio MCP, including local-FS tools (`plan_validate`/`plan_lint`/`plan_apply`/`plan_diff`/`plan_pull` with `dir`, `pull_project`, `push_changes`, `lint_files`, `cache_gc`, `list_workspaces`, `set_default_workspace`, `set_workspace_default_team`).
- **Local stdio vs Cloudflare DO behavior:**
  - `pull_project` writes `~/.lebop/cache` on local stdio and returns project + issue JSON on Cloudflare DO (without hydrating `lebop_entities`), whereas `pull_issues` returns JSON without writing disk cache on local stdio and hydrates `lebop_entities` on Cloudflare DO.
  - `cache_status` requires `cached_issues` inline on local stdio (auto-hydrated from SQLite only on Cloudflare DO).
  - `publish_linear_changes` requires `changes` inline on local stdio alongside `review_id`, `content_hash`, and `confirm: true` (auto-hydrated from `lebop_reviews` only on Cloudflare DO).
- On remote Cloudflare Streamable HTTP MCP, prefer stateless tools (`lint_text`, `review_linear_changes`, `publish_linear_changes`, `update_issue` + `description_patch`, `plan_validate`/`plan_lint` with `files`, `diff_issue` with `local_description`, `diff_project` with `local_content`) over local-disk `dir`/`paths` tools.
- Cloudflare cache hits include `"source": "do_sqlite_mirror"` (issues) or `"source": "do_sqlite_cache"` (metadata). Pass `fresh: true` only when a forced live GraphQL read is needed — note `fresh: true` on non-issue metadata tools is **Cloudflare-only** (local stdio only accepts `fresh` on `get_issue` and `list_issues`).

**Identity:** Linear personal API key configured on the server/worker. Not an app-agent host. If lebop MCP tools are unavailable in this host, stop and report that. Do not invent HTTP clients or shell commands — this is the **MCP** medium only.

## Profiles

| Profile | Tools | When |
|---------|-------|------|
| **`compact`** | **3** (`lebop_catalog`, `lebop_schema`, `lebop_call`) | Minimal-context subagents; progressive discovery & typed dispatch over all **104** MCP tools |
| **`core`** (default) | **17** | Day-to-day research, batched reads, multi-field/patch writes, pull, reviewed publish, `raw_graphql` |
| **`full`** | **104** | Direct schemas for all 104 domain MCP tools |

### Compact tools (3)

`lebop_catalog` (optional `domain`), `lebop_schema` (`op`), `lebop_call` (`op`, `arguments`) — `op` accepts either dot-names (`issues.get`) or MCP tool names (`get_issue`) for any of the **104** tools.

### Core tools (17)

`explore_linear_workspace`, `fetch_linear_workspace`, `get_issue`, `list_issues`, `update_issue`, `create_issue`, `list_comments`, `add_comment`, `list_projects`, `get_project`, `search_linear`, `list_issue_history`, `pull_issues`, `cache_status`, `review_linear_changes`, `publish_linear_changes`, `raw_graphql`

### Extended tools added in `full` (87 more → 104 total)

- **Teams / users / lookups / local auth & config (13):** `list_teams`, `get_team`, `list_workflow_states`, `list_team_members`, `whoami`, `refresh_whoami`, `list_users`, `lookup_label_by_name`, `lookup_state_by_name`, `lookup_user_by_email`, `list_workspaces`, `set_default_workspace`, `set_workspace_default_team`
- **Issues / comments / relations / attachments (13):** `archive_issue`, `unarchive_issue`, `bulk_update_issues`, `update_comment`, `delete_comment`, `list_relations`, `add_relation`, `update_relations`, `delete_relation`, `list_attachments`, `link_url_to_issue`, `update_attachment`, `delete_attachment`
- **Projects & project updates (7):** `create_project`, `update_project`, `soft_delete_project`, `list_project_updates`, `create_project_update`, `update_project_update`, `soft_delete_project_update`
- **Initiatives & initiative updates (13):** `list_initiatives`, `get_initiative`, `create_initiative`, `update_initiative`, `archive_initiative`, `unarchive_initiative`, `soft_delete_initiative`, `initiative_add_project`, `initiative_remove_project`, `list_initiative_updates`, `create_initiative_update`, `update_initiative_update`, `soft_delete_initiative_update`
- **Docs / milestones / cycles / labels (18):** `list_documents`, `get_document`, `create_document`, `update_document`, `soft_delete_document`, `list_milestones`, `get_milestone`, `create_milestone`, `update_milestone`, `delete_milestone`, `list_cycles`, `get_cycle`, `update_cycle`, `archive_cycle`, `list_labels`, `create_label`, `update_label`, `delete_label`
- **Saved views / agent sessions / custom fields (11):** `list_views`, `get_view`, `create_view`, `update_view`, `delete_view`, `materialize_view`, `list_agent_sessions`, `get_agent_session`, `list_custom_fields` / `get_issue_custom_fields` / `set_issue_custom_field` *(stubbed — return `validation_error`, unsupported by Linear's public GraphQL API; do not call)*
- **Plans / sync / cache / diff / lint (12):** `plan_validate`, `plan_lint`, `plan_apply`, `plan_diff`, `plan_pull`, `pull_project`, `push_changes`, `diff_issue`, `diff_project`, `cache_gc`, `lint_text`, `lint_files`

## Kernel (always)

- **Relations & comments on `get_issue`:** omitted by default; pass `include_relations: true` / `include_comments: true` when needed. Supports batched `identifiers: [...]`, `fields` projection, per-call `max_bytes`, and `fresh: true`.
- **Surgical guarded edits:** prefer `description_patch: [{old, new}]` + `expected_updated_at` + `lint_fix: true` on `update_issue` (works identically on local stdio and remote Cloudflare MCP), stale-guarded `push_changes` (`dry_run: true` first, local stdio), or `review_linear_changes` → `publish_linear_changes`. Do not pass both `description` and `description_patch` together.
- **Explicit confirmation:** pass **`confirm: true`** on `publish_linear_changes`, `archive_issue`, `unarchive_issue`, `delete_comment`, `delete_relation`, `delete_attachment`, `soft_delete_project`, `soft_delete_project_update`, `archive_initiative`, `unarchive_initiative`, `soft_delete_initiative`, `initiative_remove_project`, `soft_delete_initiative_update`, `soft_delete_document`, `delete_milestone`, `archive_cycle`, `delete_label`, `delete_view`, `plan_apply` (when `dry_run` is false), `plan_pull`, `push_changes` (when `force: true`), and `raw_graphql` mutations (which also require `allow_mutation: true`).
- **Strict schema validation:** unknown keys return `invalid_arguments` (`unrecognized_keys`). On `compact`, inspect `lebop_schema` before calling `lebop_call` if unsure of field names.
- **Multi-workspace:** pass `workspace` (org `urlKey`) per call when multi-ws; prefer pinning `LEBOP_WORKSPACE` (or worker workspace route) in host config. On local stdio, manage defaults with `list_workspaces`, `set_default_workspace`, and `set_workspace_default_team`.
- **Large text:** primary bodies default to **64 KiB** UTF-8. Tune with `max_bytes` or pass `full_content: true` only when full wire text is required; never rewrite from a truncated body.
- **Shared plans:** **one first-applier** until `linear_id` writeback is committed — parallel creation without shared ids produces duplicate Linear issues.
- **Prefer first-class tools** over `raw_graphql`. Follow `next` stubs and `next_cursor`.

## Depth ladder

| Level | Use for | Typical tools |
|-------|---------|---------------|
| **L0** | Orient / discover / lookups | `lebop_catalog` + `lebop_schema` (on `compact`), `whoami`, `list_teams`, `get_team`, `list_workflow_states`, `list_team_members`, `lookup_*` |
| **L1** | Find + batched read + write | `list_issues`, `search_linear`, `get_issue`, `update_issue`, `bulk_update_issues`, `add_comment`/`update_comment`/`delete_comment`, `create_issue`, `archive_issue`/`unarchive_issue`, `list_relations`/`add_relation`/`update_relations`/`delete_relation`, `list_attachments`/`link_url_to_issue` |
| **L2** | Research + sync/diff/push + reviewed publish + plans | `explore_linear_workspace`→`fetch_linear_workspace`, `pull_issues`, `pull_project`, `cache_status`, `diff_issue`, `diff_project`, `push_changes`, `cache_gc`, `review_linear_changes`→`publish_linear_changes`, `plan_validate`/`plan_lint`/`plan_diff`/`plan_apply`/`plan_pull` |
| **L3** | Full PM surface + observability + escape hatch | `create_project`/`update_project`/`soft_delete_project`, `*_project_update`, `*_initiative*`, `*_document`, `*_milestone`, `*_cycle`, `*_label`, `*_view`/`materialize_view`, `*_agent_session*`, `lint_text`/`lint_files`, `raw_graphql` |

Do not call `pull_issues` or `pull_project` for research-only.

## Goal → tool chooser

| Goal | Tool(s) |
|------|---------|
| Progressive discovery (`compact`) | `lebop_catalog` → `lebop_schema` → `lebop_call` |
| Workspace research | `explore_linear_workspace` → `fetch_linear_workspace` |
| Auth / workspaces / team defaults | `whoami`, `refresh_whoami`; local stdio: `list_workspaces`, `set_default_workspace`, `set_workspace_default_team` |
| Teams / states / members / users / lookups | `list_teams`, `get_team`, `list_workflow_states`, `list_team_members`, `list_users`, `lookup_label_by_name`, `lookup_state_by_name`, `lookup_user_by_email` |
| Filter & search issues | `list_issues` (slim default; `fields: "full"` or comma list; optional `fresh: true`), `search_linear` |
| Read one or many issues | `get_issue` (`identifier` or batched `identifiers`, `fields`, `max_bytes`, `include_relations`, `include_comments`, `fresh`) |
| Multi-field / patched / bulk update | `update_issue` (`title`, `description_patch`, `description`, `priority` `0..4`, `estimate`, `state_id`, `due_date`, `expected_updated_at`, `lint_fix`), `bulk_update_issues` (1..50 issues) |
| Create / archive / unarchive issue | `create_issue` (`lint_fix: true`), `archive_issue` (`confirm: true`), `unarchive_issue` (`confirm: true`) |
| Comments | `list_comments`, `add_comment`, `update_comment`, `delete_comment` (`confirm: true`) |
| Relations | `list_relations`, `add_relation`, `update_relations`, `delete_relation` (`confirm: true`) |
| Attachments | `list_attachments`, `link_url_to_issue`, `update_attachment`, `delete_attachment` (`confirm: true`) |
| Pull, diff, cache push & GC | `pull_issues`, `pull_project`, `cache_status`, `diff_issue`, `diff_project`, `push_changes` (local stdio), `cache_gc` (local stdio) |
| Reviewed batch publish | `review_linear_changes` → `publish_linear_changes` (`review_id`, `content_hash`, `confirm: true`) |
| Declarative plans & lint | `plan_validate`, `plan_lint`, `plan_diff`, `plan_apply` (`dry_run: true` → `confirm: true`), `plan_pull` (`confirm: true`), `lint_text`, `lint_files` (local stdio) |
| Projects & status updates | `list_projects`, `get_project`, `create_project`, `update_project`, `soft_delete_project`; `list/create/update/soft_delete_project_update` |
| Initiatives & status updates | `list/get/create/update/archive/unarchive/soft_delete_initiative`, `initiative_add_project`, `initiative_remove_project`; `list/create/update/soft_delete_initiative_update` |
| Docs / milestones / cycles / labels | `list/get/create/update/soft_delete_document`, `list/get/create/update/delete_milestone`, `list/get/update/archive_cycle`, `list/create/update/delete_label` |
| Saved views / agent sessions / custom fields | `list/get/create/update/delete/materialize_view`, `list_agent_sessions`/`get_agent_session` (`*_custom_field*` are currently stubbed — return `validation_error`, unsupported by Linear's public GraphQL API) |
| Issue audit history | `list_issue_history` |
| Escape hatch | `raw_graphql` (mutations require `allow_mutation: true` and `confirm: true`) |

## Workflows

### Progressive discovery (`compact` profile)

1. `lebop_catalog` with optional `domain` (`issues`, `projects`, `initiatives`, `teams`, `lookups`, `relations`, `attachments`, `views`, `plan`, `cache`, `lint`, `raw`, …).
2. `lebop_schema` with `op` (e.g. `update_issue` or `issues.update`) to inspect exact fields and safety hints.
3. `lebop_call` with `op` and schema-validated `arguments`.

### Research only

1. `explore_linear_workspace` with `path` (`/`, `/teams`, `/projects`, `/issues`, `/initiatives`, `/documents`, `/cycles`), optional `team` (`/projects` and `/issues`), `query`, `limit`, `cursor`.
2. `fetch_linear_workspace` with a fetchable `path` (`/issues/TEAM-101` or bare `TEAM-101`, `/projects/<uuid>`, `/documents/<uuid>`) and optional `max_bytes` / `full_content`.

### Multi-field, surgical CAS & bulk updates

- Discover workflow `state_id` UUIDs via `list_workflow_states`, `lookup_state_by_name`, or `get_team`.
- Call `update_issue` with `identifier` and all fields to change in one call, using `description_patch: [{old, new, replace_all?}]`, `expected_updated_at`, and `lint_fix: true`.
- For uniform updates across up to 50 issues, use `bulk_update_issues` (`identifiers`, `priority`, `estimate`, `state_id`, `assignee_id`, `project_id`, `cycle_id`, `due_date`).
- Priority integers: `0` none, `1` urgent, `2` high, `3` medium, `4` low.

### Pull, diff, cache push & reviewed batch publish

1. Call `pull_issues` (supports `TEAM-1..TEAM-5`) or `pull_project` to fetch full entities (`pull_project` writes `~/.lebop/cache` on local stdio and returns raw JSON on Cloudflare DO; `pull_issues` returns JSON without writing disk cache on local stdio and hydrates `lebop_entities` on Cloudflare DO).
2. Call `cache_status` (pass `cached_issues` inline on local stdio; auto-hydrated from SQLite only on Cloudflare DO) and `diff_issue` / `diff_project` (pass inline `local_description` / `local_content` on remote HTTP).
3. On local stdio, preview cached description edits with `push_changes` (`dry_run: true`) then push with CAS stale guard (`push_changes`, optional `lint_fix: true`; does not rewrite local `_server` snapshots); prune stale clean cache entries with `cache_gc` (`dry_run: true` first).
4. Across both local stdio and remote Cloudflare HTTP, run reviewed batch publish: `review_linear_changes` (`changes: [{op: "update"|"create"|"comment"|"archive", …}]` and/or `plan_files`) → `publish_linear_changes` (`review_id`, `content_hash`, `confirm: true`, plus `changes` inline on local stdio — auto-hydrated from `lebop_reviews` only on Cloudflare DO).

### Declarative plans (`full` or `compact`)

- **Local stdio:** pass local `dir` to `plan_validate`, `plan_lint` (`fix: true`), `plan_diff`, `plan_apply` (`dry_run: true` then `confirm: true` — creates project + topo-sorted issues + relations and writes `linear_id` back to frontmatter), and `plan_pull` (`confirm: true`).
- **Remote Cloudflare Streamable HTTP:** pass inline virtual `files: [{name, content}]` to `plan_validate` and `plan_lint`, repair text with `lint_text` (`fix: true`), and realize via stateless tools (`create_project`, `review_linear_changes`→`publish_linear_changes` or `create_issue`, `add_relation`).
- One plan = one project + issues (no `_initiative.md` plan root).

## Hazards & escape hatch

- `content_hash` mismatch returns `cas_error` everywhere (and Cloudflare DO `lebop_reviews` also rejects replay of an already-applied `review_id` with `cas_error`); re-run `review_linear_changes` for subsequent edits.
- Linear stores one relation record per issue pair (last write wins); `duplicate` relations may cancel issues as Duplicate.
- Renderer quirks: leave a blank line before `---` (`L006`); never start table cells with `N.` / `-` / `*` (`L001`/`L002`). Pass `lint_fix: true` or run `lint_text` / `lint_files` / `plan_lint`.
- **Escape hatch (`raw_graphql`):** All 104 tools are first-class; reserve `raw_graphql` (`allow_mutation: true` and `confirm: true` for mutations) strictly for niche Linear GraphQL fields or mutations outside the 104-tool surface.
