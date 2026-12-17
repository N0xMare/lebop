---
name: lebop-mcp-execution
description: "MCP issue day-loop for Linear with lebop (core 17, compact 3, or full 104 profile): queue triage, views, batched get_issue, multi-field/patch CAS updates with lint_fix, bulk updates, comments, relations, attachments, pull/diff/push, reviewed publish, and archive/unarchive. MCP tools only; queue execution."
---

# lebop-mcp-execution

**One role (MCP):** execute on assigned or targeted Linear issues — queue triage, saved views, batched reads, multi-field/surgical CAS/bulk edits, comments, relations, attachments, history, pull/diff/push/reviewed publish, and archive/unarchive — using **lebop MCP tools** (local stdio or Cloudflare `LebopWorkspaceDO` Streamable HTTP).

Self-contained. Tool text is **compact JSON** (`schema_version: 2`). Do not use shell commands or CLI flags in this skill.

**Transport, profiles & Cloudflare cache differences:**
- **`core`** (**17** tools, default) covers discovery, batched reads, multi-field/patch updates, comments, history, pull, cache status, and reviewed publish. **`compact`** (**3** progressive-disclosure tools: `lebop_catalog`, `lebop_schema`, `lebop_call`) provides minimal-context access to all **104** tools. **`full`** (**104** tools) directly exposes all execution tools.
- **Local stdio vs Cloudflare DO behavior:**
  - Local-FS tools (`pull_project`, `push_changes`, `cache_gc`, `lint_files`, `diff_issue`/`diff_project` reading local cache, `list_workspaces`, `set_default_workspace`, `set_workspace_default_team`) run natively on local stdio MCP.
  - `pull_project` writes `~/.lebop/cache` on local stdio and returns project + issue JSON on Cloudflare DO (without hydrating `lebop_entities`), whereas `pull_issues` returns JSON without writing disk cache on local stdio and hydrates `lebop_entities` on Cloudflare DO.
  - `cache_status` requires `cached_issues` inline on local stdio (auto-hydrated from SQLite only on Cloudflare DO).
  - `publish_linear_changes` requires `changes` inline on local stdio alongside `review_id`, `content_hash`, and `confirm: true` (auto-hydrated from `lebop_reviews` only on Cloudflare DO).
- On remote Cloudflare Streamable HTTP MCP, prefer stateless tools (`update_issue` + `description_patch`, `review_linear_changes`, `publish_linear_changes`, `lint_text`, `diff_issue` with `local_description`, `diff_project` with `local_content`) over local-disk `dir`/`paths` tools.
- Cloudflare cache hits include `"source": "do_sqlite_mirror"` (issues) or `"source": "do_sqlite_cache"` (metadata); pass `fresh: true` only when a forced live GraphQL read is needed (note `fresh: true` on non-issue metadata tools is **Cloudflare-only** — local stdio only accepts `fresh` on `get_issue` and `list_issues`).

## Kernel (always)

- **Relations & comments on `get_issue`:** omitted by default; pass `include_relations: true` / `include_comments: true` when needed. Supports batched `identifiers: [...]`, `fields` projection, per-call `max_bytes`, and `fresh: true`.
- **Surgical CAS edits:** prefer `description_patch: [{old, new}]` + `expected_updated_at` + `lint_fix: true` on `update_issue` (works identically on local stdio and remote Cloudflare MCP), stale-guarded `push_changes` (`dry_run: true` first, local stdio), or `review_linear_changes` → `publish_linear_changes`. Do not pass both `description` and `description_patch` together.
- **Explicit confirmation:** pass **`confirm: true`** on `publish_linear_changes`, `archive_issue`, `unarchive_issue`, `delete_comment`, `delete_relation`, `delete_attachment`, `push_changes` (when `force: true`), and `raw_graphql` mutations (which also require `allow_mutation: true`).
- **Strict schema validation:** unknown keys fail with `invalid_arguments` (`unrecognized_keys`). On `compact`, check `lebop_schema` before `lebop_call` when unsure.
- **Multi-workspace:** pass `workspace` (org `urlKey`) per call when multi-ws; prefer host `LEBOP_WORKSPACE`.
- **Large bodies:** **64 KiB** default UTF-8 cap on `get_issue`; tune with `max_bytes` or pass `full_content: true` only when full wire text is required. Never rewrite from truncated text.

## Tools used in this role

- **Core (17):** `list_issues`, `search_linear`, `get_issue`, `create_issue`, `update_issue`, `list_comments`, `add_comment`, `pull_issues`, `cache_status`, `review_linear_changes`, `publish_linear_changes`, `list_issue_history`, `explore_linear_workspace`, `fetch_linear_workspace`, `list_projects`, `get_project`, `raw_graphql` (last resort)
- **Extended execution tools (`full` profile, or via `lebop_call` on `compact`):** `whoami`, `refresh_whoami`, `get_team`, `list_workflow_states`, `list_team_members`, `lookup_state_by_name`, `lookup_label_by_name`, `lookup_user_by_email`, `bulk_update_issues`, `archive_issue`, `unarchive_issue`, `update_comment`, `delete_comment`, `list_relations`, `add_relation`, `update_relations`, `delete_relation`, `list_attachments`, `link_url_to_issue`, `update_attachment`, `delete_attachment`, `pull_project`, `diff_issue`, `diff_project`, `push_changes`, `cache_gc`, `lint_text`, `lint_files`, `list_views`, `materialize_view`, `list_agent_sessions`, `get_agent_session` *(note: `list_custom_fields`, `get_issue_custom_fields`, and `set_issue_custom_field` are currently stubbed — return `validation_error`, unsupported by Linear's public GraphQL API; do not call)*

## When to use

- Inspect your queue, saved views, or filter team/project issues
- Update title, state, priority, estimate, due date, patch descriptions safely in 1 call, or bulk-update up to 50 issues
- Manage comments, relations, URL attachments, history, and agent sessions
- Pull/diff/push cached descriptions (local stdio) or stage and apply hash-locked multi-issue batches (everywhere)
- Create, archive, or unarchive individual ad-hoc issues

## Day loop

```text
1. Discover queue  → whoami / list_issues / search_linear / materialize_view / batched get_issue / list_issue_history / list_agent_sessions
2. Point & bulk    → update_issue (+ description_patch + expected_updated_at + lint_fix) / bulk_update_issues / comments / relations / attachments
3. Sync & publish  → pull_issues / pull_project / cache_status / diff_issue → push_changes (local stdio) or review_linear_changes → publish_linear_changes (confirm: true)
4. Close out       → archive_issue (confirm: true) / unarchive_issue (confirm: true) when appropriate
```

## 1. Discover queue

- `whoami` (or `refresh_whoami` for a forced fresh check) to confirm viewer email/name and org.
- `list_issues` with `team` (or `all_teams: true`), `state`, `state_type` (`triage` | `backlog` | `unstarted` | `started` | `completed` | `canceled`), `project` / `project_id`, `assignee` (exact email or display name — resolve via `lookup_user_by_email` if unsure), `unassigned`, `label`, `priority` (`0..4`), `search`, `fields` (`default` | `full` | comma list), `limit`, `cursor`, `fresh`.
- `search_linear` (`query`, optional `team`, `limit`) for free-text search.
- `list_views` and `materialize_view` (`id`, optional `limit`, `cursor`) to execute saved Linear views.
- `get_issue` with `identifier` or batched `identifiers: ["TEAM-101", "TEAM-102"]`, `fields`, `max_bytes`, `include_relations`, `include_comments`, `fresh`.
- `list_issue_history` (`identifier`, optional `since`, `limit`, `cursor`) for audit context; `list_agent_sessions` / `get_agent_session` to inspect recorded Linear agent sessions.
- Follow `has_more` / `next_cursor` / `next` stubs. Do **not** call `pull_issues` or `pull_project` solely to read.

## 2. Multi-field, surgical CAS & bulk mutations

- Discover workflow `state_id` UUIDs via `list_workflow_states`, `lookup_state_by_name`, or `get_team`.
- `update_issue` updates multiple fields in 1 mutation:
  - `identifier` (required)
  - `title`, `priority` (`0` none, `1` urgent, `2` high, `3` medium, `4` low), `estimate`, `state_id`, `due_date` (`YYYY-MM-DD`)
  - `description_patch: [{old, new, replace_all?}]` (preferred over full `description`)
  - `expected_updated_at` (ISO `updatedAt` CAS preflight guard)
  - `lint_fix: true` (auto-applies safe Linear renderer fixes `L001`/`L002`/`L006`)
- `bulk_update_issues` applies uniform `priority`, `estimate`, `state_id`, `assignee_id`, `project_id`, `cycle_id`, or `due_date` across 1..50 `identifiers` in one mutation.
- **Comments:** `list_comments`, `add_comment` (`parent_id`, `lint_fix: true`), `update_comment` (`id`, `body`, `lint_fix: true`), `delete_comment` (`id`, `confirm: true`).
- **Relations:** `list_relations`, `add_relation` (`identifier`, `target`, `type`: `blocks` | `blocked_by` | `related` | `duplicate`), `update_relations` (`id`, `type`: `blocks` | `related` | `duplicate`), `delete_relation` (`id`, `confirm: true`).
- **Attachments:** `list_attachments`, `link_url_to_issue` (`identifier`, `url`, optional `title`), `update_attachment` (`id`, `title`, optional `subtitle`), `delete_attachment` (`id`, `confirm: true`). *(Custom field tools `*_custom_field*` are currently stubbed with `validation_error` — unsupported by Linear's public GraphQL API.)*

## 3. Pull, diff, cache push & reviewed batch publish

1. `pull_issues` (`identifiers`, supports `TEAM-1..TEAM-5` ranges) or `pull_project` (`project_id`) to fetch full metadata, descriptions, comments, and relations (`pull_project` writes `~/.lebop/cache` on local stdio and returns raw JSON on Cloudflare DO; `pull_issues` returns JSON without writing disk cache on local stdio and hydrates `lebop_entities` on Cloudflare DO).
2. `cache_status` (requires `cached_issues` inline on local stdio; auto-hydrated from SQLite only on Cloudflare DO) and `diff_issue` / `diff_project` (pass inline `local_description` / `local_content` on remote HTTP).
3. **Local stdio cache push:** preview with `push_changes` (`dry_run: true`, optional `identifiers`), then push with `push_changes` (`lint_fix: true`; checks remote `updatedAt` CAS per issue — never pass `force: true` + `confirm: true` without inspecting diffs and confirming explicitly; does not rewrite local `_server` snapshots). Prune old clean cache entries with `cache_gc` (`dry_run: true` first).
4. **Reviewed batch publish (works everywhere including remote HTTP):** `review_linear_changes` with `changes: [{op: "update"|"create"|"comment"|"archive", identifier?, …, expected_updated_at?}]` → `publish_linear_changes` with `review_id`, `content_hash`, `confirm: true` (plus `changes` inline on local stdio — auto-hydrated from `lebop_reviews` only on Cloudflare DO).

| Rule | Detail |
|------|--------|
| Tamper / drift guard | `publish_linear_changes` rejects mismatched `content_hash` with `cas_error` everywhere (Cloudflare DO `lebop_reviews` also rejects replay of an already-applied `review_id`) |
| Remote conflicts | Resolve `conflict_count > 0` from `review_linear_changes` (or CAS failure on `push_changes`) before mutating |
| Renderer checks | Run `lint_text` (`fix: true`), `lint_files` (local stdio), or pass `lint_fix: true` on write tools |

## 4. Create / archive / unarchive (ad-hoc)

- `create_issue` (`team`, `title`, optional `description`, `state` / `state_id`, `priority` `0..4`, `estimate`, `project` / `project_id`, `labels`, `due_date`, `parent_id`, `lint_fix: true`) for ad-hoc singles.
- `archive_issue` (`identifier`, `confirm: true`) and `unarchive_issue` (`identifier`, `confirm: true`).
- Reserve `raw_graphql` (`allow_mutation: true` and `confirm: true` for mutations) strictly for niche Linear GraphQL fields outside the 104-tool surface.

## Hazards

- Full `description` on `update_issue` without `expected_updated_at` is last-write-wins — prefer `description_patch` + `expected_updated_at`.
- One relation record per issue pair in Linear; `duplicate` relations may cancel issues as Duplicate.
- Markdown renderer: blank line before `---` (`L006`); no `N.` / `-` / `*` starting table cells (`L001`/`L002`).
- Never invent shell invocations or CLI flags in this medium.

## Anti-patterns

- Calling `pull_issues` just to update one field (`update_issue` or `bulk_update_issues` does it in 1 call)
- Replacing an entire multi-kilobyte `description` when `description_patch` suffices
- Calling local-disk `push_changes`/`cache_gc`/`lint_files` on remote Cloudflare Streamable HTTP MCP instead of stateless tools
- Rewriting from truncated `get_issue` output
- Inventing non-existent tool names instead of checking `lebop_catalog` / `lebop_schema`
- Guessing `state_id` UUIDs instead of reading `list_workflow_states`, `lookup_state_by_name`, or `get_team`

## Done checklist

- [ ] Target issue(s) verified (`list_issues` / `get_issue` evidence)
- [ ] Multi-field `update_issue` (`description_patch` + `expected_updated_at` + `lint_fix`), `bulk_update_issues`, stale-guarded `push_changes`, or reviewed `publish_linear_changes` used appropriately
- [ ] Outcome summarized with issue identifiers (`TEAM-###`)
