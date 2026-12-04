---
name: lebop-mcp-execution
description: "MCP issue day-loop for Linear using lebop v0.2.0: list/search/batched get_issue, multi-field/patch update_issue with CAS and lint_fix, comments, history, pull_issues, cache_status, reviewed publish, relations, archive. lebop MCP tools only (core or compact profile). Queue execution — not program-scale planning. Personal API key only."
---

# lebop-mcp-execution

**One role (MCP):** execute on assigned or targeted Linear issues — queue triage, batched reads, multi-field and surgical CAS edits, comments, history, relations, reviewed batch publish, and archive — using **lebop v0.2.0 MCP tools** (native `std`-only Zig binary or Cloudflare `LebopWorkspaceDO` WASM runtime, zero Bun/Node runtime deps).

Self-contained. Tool text is **compact JSON** (`schema_version: 2`). Do not use CLI shell commands or flags in this skill.

**Transport, profiles & hot mirror:**
- The same MCP tools work identically over local stdio (`lebop mcp`) and remote Streamable HTTP (`https://<worker>/mcp` or `?profile=compact`).
- **`core`** (17 tools, default) covers discovery, batched reads, multi-field/patch updates, comments, history, pull, cache status, and reviewed publish. **`compact`** (3 progressive-disclosure tools: `lebop_catalog`, `lebop_schema`, `lebop_call`) provides minimal-context access to all 39 operations. **`full`** (39 tools) directly exposes `archive_issue`, `create_relation`, `delete_relation`, `get_team`, `get_viewer`, and `lint_text`.
- When responses include `"source": "do_sqlite_mirror"`, reads came from the hot Cloudflare DO cache; pass `fresh: true` only when a forced live Linear GraphQL read is needed.

## Kernel (always)

- **Relations & comments on `get_issue`:** omitted by default; pass `include_relations: true` / `include_comments: true` when needed. Supports batched `identifiers: [...]`, `fields` projection, per-call `max_bytes`, and `fresh: true`.
- **Surgical CAS edits:** prefer `description_patch: [{old, new}]` + `expected_updated_at` + `lint_fix: true` on `update_issue` (works identically on local stdio and remote Cloudflare MCP). Do not pass both `description` and `description_patch` together.
- **Explicit confirmation:** pass **`confirm: true`** on `publish_linear_changes`, `archive_issue`, `delete_relation`, and `raw_graphql` mutations (which also require `allow_mutation: true`).
- **Strict schema validation:** unknown keys fail with `invalid_arguments` (`unrecognized_keys`). On `compact`, check `lebop_schema` before `lebop_call` when unsure.
- **Multi-workspace:** pass `workspace` (org `urlKey`) per call when multi-ws; prefer host `LEBOP_WORKSPACE`.
- **Large bodies:** **64 KiB** default UTF-8 cap on `get_issue`; tune with `max_bytes` or pass `full_content: true` only when full wire text is required. Never rewrite from truncated text.

## Core tools used in this role

`list_issues`, `search_linear`, `get_issue`, `create_issue`, `update_issue`, `list_comments`, `add_comment`, `pull_issues`, `cache_status`, `review_linear_changes`, `publish_linear_changes`, `list_issue_history`, `explore_linear_workspace`, `fetch_linear_workspace`, `raw_graphql` (last resort)

Extended execution tools (`full` profile, or via `lebop_call` on `compact`): `get_viewer`, `get_team`, `archive_issue`, `create_relation`, `delete_relation`, `lint_text`.

## When to use

- Inspect your queue or filter team/project issues
- Update title, state, priority, estimate, due date, or patch descriptions safely in 1 call
- Comment, inspect history, link/unlink relations
- Stage and apply reviewed multi-issue batches
- Create or archive individual ad-hoc issues

## Day loop

```text
1. Discover queue  → list_issues / search_linear / batched get_issue / list_issue_history
2. Point & patch   → update_issue (+ description_patch + expected_updated_at + lint_fix) / add_comment / create_relation
3. Batch publish   → pull_issues / cache_status → review_linear_changes → publish_linear_changes (confirm: true)
4. Close out       → archive_issue (confirm: true) when appropriate
```

## 1. Discover queue

- `list_issues` with `team` (or `all_teams: true`), `state`, `state_type` (`triage` | `backlog` | `unstarted` | `started` | `completed` | `canceled`), `project` / `project_id`, `assignee` (exact email or display name — check `get_viewer` on `full`/`compact` if unsure), `unassigned`, `label`, `priority` (`0..4`), `search`, `fields` (`default` | `full` | comma list), `limit`, `cursor`, `fresh`.
- `search_linear` (`query`, optional `team`, `limit`) for free-text search.
- `get_issue` with `identifier` or batched `identifiers: ["TEAM-101", "TEAM-102"]`, `fields`, `max_bytes`, `include_relations`, `include_comments`, `fresh`.
- `list_issue_history` (`identifier`, optional `since`, `limit`, `cursor`) for audit context.
- Follow `has_more` / `next_cursor` / `next` stubs. Do **not** call `pull_issues` solely to read.

## 2. Multi-field & surgical CAS mutations

- Discover workflow `state_id` UUIDs via `get_team` (`full` or `compact` `lebop_call`).
- `update_issue` updates multiple fields in 1 mutation:
  - `identifier` (required)
  - `title`, `priority` (`0` none, `1` urgent, `2` high, `3` medium, `4` low), `estimate`, `state_id`, `due_date` (`YYYY-MM-DD`)
  - `description_patch: [{old, new, replace_all?}]` (preferred over full `description`)
  - `expected_updated_at` (ISO `updatedAt` CAS preflight guard)
  - `lint_fix: true` (auto-applies safe Linear renderer fixes `L001`/`L002`/`L006`)
- `add_comment` (`identifier`, `body`, optional `parent_id`, `lint_fix: true`) and `list_comments`.
- Issue relations (`full` or `compact` `lebop_call`): `create_relation` (`identifier`, `target`, `type`: `blocks` | `blocked_by` | `related` | `duplicate`) and `delete_relation` (`id`, `confirm: true`).

## 3. Pull, cache status & reviewed batch publish

1. `pull_issues` (`identifiers`, supports `TEAM-1..TEAM-5` ranges) to hydrate full metadata, descriptions, comments, and relations (also populates the hot DO SQLite mirror on remote).
2. `cache_status` (auto-hydrated from the DO SQLite mirror when `cached_issues` is omitted, or pass `cached_issues: [{identifier, updated_at, local_modified?}]`) to detect remote staleness/conflicts.
3. `review_linear_changes` with `changes: [{op: "update"|"create"|"comment"|"archive", identifier?, …, expected_updated_at?}]` — returns `review_id`, SHA-256 `content_hash`, Myers unified diffs, CAS conflict count, and lint warnings.
4. `publish_linear_changes` with `review_id`, `content_hash`, `confirm: true` (plus `changes` when not auto-hydrated from a saved DO review).

| Rule | Detail |
|------|--------|
| Tamper / drift guard | `publish_linear_changes` rejects mismatched `content_hash` or re-applied `review_id` with `cas_error` |
| Remote conflicts | Resolve `conflict_count > 0` from `review_linear_changes` before publishing |
| Renderer checks | Run `lint_text` (`fix: true`) or pass `lint_fix: true` on write tools |

## 4. Create / archive (ad-hoc)

- `create_issue` (`team`, `title`, optional `description`, `state` / `state_id`, `priority` `0..4`, `estimate`, `project` / `project_id`, `labels`, `due_date`, `parent_id`, `lint_fix: true`) for ad-hoc singles.
- `archive_issue` (`identifier`, `confirm: true`, on `full` or `compact` `lebop_call`).
- Unarchiving an issue or invoking mutations outside the 39 first-class tools uses `raw_graphql` with `allow_mutation: true` and `confirm: true`.

## Hazards

- Full `description` on `update_issue` without `expected_updated_at` is last-write-wins — prefer `description_patch` + `expected_updated_at`.
- One relation record per issue pair in Linear; `duplicate` relations may cancel issues as Duplicate.
- Markdown renderer: blank line before `---` (`L006`); no `N.` / `-` / `*` starting table cells (`L001`/`L002`).
- Never invent CLI shell invocations in this medium.

## Anti-patterns

- Calling `pull_issues` just to update one field (`update_issue` does it in 1 call)
- Replacing an entire multi-kilobyte `description` when `description_patch` suffices
- Rewriting from truncated `get_issue` output
- Inventing non-existent tool names instead of checking `lebop_catalog` / host tool schemas or using `raw_graphql`
- Guessing `state_id` UUIDs instead of reading `get_team`

## Done checklist

- [ ] Target issue(s) verified (`list_issues` / `get_issue` evidence)
- [ ] Multi-field `update_issue` (`description_patch` + `expected_updated_at` + `lint_fix`) or reviewed publish used appropriately
- [ ] Outcome summarized with issue identifiers (`TEAM-###`)
