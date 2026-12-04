---
name: lebop-mcp-program
description: "MCP program role for Linear using lebop v0.2.0: research initiatives/projects, scope work, validate virtual project+issue plans, create/update projects, docs, milestones, relations, reviewed publish, and raw_graphql compose for initiative mutations/updates. lebop MCP tools only (full or compact profile). Personal API key only."
---

# lebop-mcp-program

**One role (MCP):** research program context, scope work, validate and realize **project + issue** graphs, manage projects/docs/milestones/labels, and compose initiatives — using **lebop v0.2.0 MCP tools** (native `std`-only Zig binary or Cloudflare `LebopWorkspaceDO` WASM runtime, zero Bun/Node runtime deps).

Self-contained. Tool text is **compact JSON** (`schema_version: 2`). Do not use CLI shell commands or flags in this skill.

**Transport, profiles & hot mirror:**
- The same MCP tools work identically over local stdio (`lebop mcp`) and remote Streamable HTTP (`https://<worker>/mcp` or `?profile=compact`).
- Use **`full`** (39 tools) for direct access to program tools (`validate_plan`, `lint_text`, `create_project`, `update_project`, `list_initiatives`, `get_initiative`, `create_document`, `create_milestone`, `create_relation`, `list_teams`, `get_team`), or **`compact`** (3 progressive-disclosure tools: `lebop_catalog`, `lebop_schema`, `lebop_call`) which invokes all 39 operations via `lebop_call`. If on **`core`** (17 tools) and program tools are absent, request `full` or `compact` (or use `raw_graphql` only if explicitly appropriate) and report.
- When responses include `"source": "do_sqlite_mirror"`, reads came from the hot Cloudflare DO cache; pass `fresh: true` only when a forced live Linear GraphQL read is needed.

## Kernel (always)

- **Confirmation:** pass **`confirm: true`** on `publish_linear_changes`, `archive_issue`, `delete_label`, `delete_relation`, and `raw_graphql` mutations (plus `allow_mutation: true`).
- **Multi-workspace:** pass `workspace` (org `urlKey`) per call when multi-ws; prefer host `LEBOP_WORKSPACE`.
- **Large bodies:** **64 KiB** default UTF-8 cap on reads; tune with `max_bytes` or `full_content: true` only when needed. Never rewrite from truncated bodies.
- **Surgical updates:** prefer `description_patch: [{old, new}]` + `expected_updated_at` + `lint_fix: true` on `update_issue` (works everywhere, including remote Cloudflare MCP where local `content_file` is unavailable).
- **Shared plans:** **one first-applier** until `linear_id` writeback is committed to git.
- **Compose initiatives:** one plan = **one Linear project + issues** — there is **no** `_initiative.md` plan root.

## When to use

- Scope an initiative or multi-project epic through MCP tools
- Validate and lint declarative project + issue plan files
- Realize projects, milestones, documents, labels, issues, and issue relations
- Greenfield program work (not single-issue queue grinding)

## Atomic loop

```text
1. Research   → explore_linear_workspace / fetch_linear_workspace, list_initiatives, list_projects, get_team
2. Scope      → projects, issues, parents, relations, labels, milestones, docs
3. Author     → plan files: _project.md + issue *.md
4. Validate   → validate_plan → lint_text (fix: true) → optional review_linear_changes (plan_files)
5. Realize    → create_project → review_linear_changes + publish_linear_changes (or create_issue in topo order)
                → create_relation, create_milestone, create_document, create_label
6. Compose    → raw_graphql (allow_mutation: true, confirm: true) for initiative create/attach or status updates
7. Collab     → record linear_id writeback in plan files and commit before teammates re-apply
```

## 1. Research

- `list_teams` and `get_team` (`team: "<KEY>"`) for workflow state UUIDs, labels, and team projects.
- `explore_linear_workspace` (`path`: `/`, `/initiatives`, `/projects`, `/documents`, `/cycles`; optional `team` on `/projects` and `/issues`, `query`, `limit`, `cursor`).
- `fetch_linear_workspace` on concrete paths (`/projects/<uuid>`, `/documents/<uuid>`, `/issues/<ID>`).
- `list_initiatives` / `get_initiative`, `list_projects` / `get_project`, `list_documents` / `get_document`, `list_milestones`, `list_labels`, `list_cycles`.
- Do not call `pull_issues` for research-only. Follow `has_more` / `next_cursor`; `_meta.linear_api` is budget telemetry.

## 2. Scope

| Decision | Notes |
|----------|--------|
| Initiative | Reuse existing (`list_initiatives` / `get_initiative`) or compose via `raw_graphql` |
| Projects | One plan dir per Linear project; team **KEY** (not UUID) |
| Issues | Titles, `parent:` slug, integer `priority` (`0..4`), `estimate`, `labels`, `state` |
| Relations | YAML snake_case lists (`blocks`, `blocked_by`, `related`); one Linear record per pair |
| Artifacts | Milestones (`create_milestone`), specs (`create_document`), labels (`create_label`) |

Prefer fewer, well-linked issues. Reuse existing entities discovered in research.

## 3. Author plan files

```text
plans/<project-slug>/
  _project.md      # required: name, team (KEY); optional: linear_id
  epic.md          # required: title; optional: slug, state, priority (0..4), estimate, labels, parent, blocks/blocked_by/related, linear_id
  design.md
  impl.md
```

- Priority is an integer: `0` none, `1` urgent, `2` high, `3` medium, `4` low.
- Filename stem = slug (`design.md` → `design`; override with `slug:`). Non-issue files (`README.md`, `CHANGELOG.md`, `NOTES.md`) are skipped.
- Renderer quirks: blank line before `---` (`L006`); no `N.` / `-` / `*` starting table cells (`L001`/`L002`).

## 4. Validate & lint

1. Call `validate_plan` with virtual `files: [{name, content}]` to check required frontmatter, slug uniqueness, ref resolution, parent cycles (returns `topo_order`), and markdown lint warning count.
2. Call `lint_text` (`content`, `fix: true`) on any file with warnings to obtain `fixed_content` and remaining warnings.
3. Optionally pass `plan_files` to `review_linear_changes` alongside staged `changes` for an auditable pre-apply check.

## 5. Realize

1. Create or update the project: `create_project` (`team`, `name`, optional `description`, `content`, `state`, `start_date`, `target_date`) or `update_project`.
2. Create supporting metadata as needed: `create_label`, `create_milestone` (`project_id`, `name`, `target_date`), `create_document` (`title`, `content`, `project_id`, `lint_fix: true`).
3. Create issues in `topo_order` (parents before children):
   - For reviewed batches: `review_linear_changes` (`changes: [{op: "create", team, title, …}, …]`) → `publish_linear_changes` (`review_id`, `content_hash`, `confirm: true`).
   - For parent-child wiring where child creation needs the parent UUID returned from parent creation: `create_issue` (`team`, `title`, `project_id`, `parent_id`, `state`, `priority`, `estimate`, `labels`, `lint_fix: true`).
4. Wire dependencies with `create_relation` (`identifier`, `target`, `type`: `blocks` | `blocked_by` | `related` | `duplicate`).
5. Record returned project UUID and issue identifiers as `linear_id:` in `_project.md` and each issue `*.md` file.

## 6. Initiative compose, status updates & PM cleanup (`raw_graphql`)

`list_initiatives` and `get_initiative` are first-class tools. Operations outside the 39 first-class v0.2.0 tools — creating initiatives, attaching projects to initiatives (`initiativeToProjectCreate`), posting project/initiative status updates (`projectUpdateCreate` / `initiativeUpdateCreate`), or soft-deleting projects/documents/initiatives — run through `raw_graphql` with `allow_mutation: true` and `confirm: true`.

First-class cleanup tools (with `confirm: true`): `archive_issue`, `delete_label`, `delete_relation`.

## 7. Collaboration

| Rule | Why |
|------|-----|
| One first-applier until `linear_id` writeback is in git | Duplicate Linear issues otherwise |
| Commit writeback immediately after realizing | Teammates need shared `linear_id`s |
| Consistent `workspace` per call | Avoids cross-org writes |
| Duplicate cleanup | `archive_issue` (`confirm: true`) on duplicate issues; `raw_graphql` (`projectArchive`, `allow_mutation: true`, `confirm: true`) on duplicate projects |

## Anti-patterns

- Inventing `_initiative.md` or multi-project plan roots
- Skipping `validate_plan` / `lint_text` before realizing a plan
- Calling `pull_issues` for research dossiers
- Rewriting from truncated `get_*` output
- Inventing non-existent tool names instead of checking `lebop_catalog` / host tool schemas or using `raw_graphql`

## Done checklist

- [ ] Workspace/team context researched (`get_team`, `explore_linear_workspace`, `list_projects`)
- [ ] Plan files validated (`validate_plan`) and linted (`lint_text` / `lint_fix: true`)
- [ ] Project, issues (in topological order), relations, and supporting docs/milestones realized
- [ ] Initiative membership or status updates composed via `raw_graphql` if requested
- [ ] `linear_id` writeback recorded and handed off / committed for multi-user plans
