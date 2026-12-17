---
name: lebop-mcp-program
description: "MCP program planning for Linear with lebop (full 104 or compact 3 profile): research initiatives, projects, and views; validate, lint, diff, apply, and pull project+issue plans; manage projects, initiatives, status updates, docs, milestones, cycles, labels, and views. MCP tools only."
---

# lebop-mcp-program

**One role (MCP):** research program context, scope work, validate and realize **project + issue** graphs, and manage projects, initiatives, status updates, docs, milestones, cycles, labels, and saved views using **lebop MCP tools** (local stdio or Cloudflare `LebopWorkspaceDO` Streamable HTTP).

Self-contained. Tool text is **compact JSON** (`schema_version: 2`). Do not use shell commands or CLI flags in this skill.

**Transport, profiles & Cloudflare cache:**
- Use **`full`** (**104** tools) for direct schemas, or **`compact`** (**3** progressive-disclosure tools: `lebop_catalog`, `lebop_schema`, `lebop_call`) to access all **104** tools at minimal prompt cost. If on **`core`** (**17** tools) and program tools are absent, request `full` or `compact` and report.
- Local-FS tools (`plan_validate`/`plan_lint`/`plan_apply`/`plan_diff`/`plan_pull` with `dir`, `pull_project`, `lint_files`, `list_workspaces`, `set_default_workspace`, `set_workspace_default_team`) run natively on local stdio MCP. On remote Cloudflare Streamable HTTP MCP, prefer stateless tools (`plan_validate`/`plan_lint` with inline `files`, `lint_text`, `review_linear_changes`, `publish_linear_changes`, `create_project`, `create_issue`, `add_relation`, `update_issue` + `description_patch`) over local-disk `dir`/`paths` tools.
- Cloudflare cache hits include `"source": "do_sqlite_mirror"` (issues) or `"source": "do_sqlite_cache"` (metadata); pass `fresh: true` only when a forced live GraphQL read is needed (note `fresh: true` on non-issue metadata tools is **Cloudflare-only** — local stdio only accepts `fresh` on `get_issue` and `list_issues`).

## Kernel (always)

- **Confirmation:** pass **`confirm: true`** on `plan_apply` (when `dry_run` is false), `plan_pull`, `publish_linear_changes`, `archive_issue`, `unarchive_issue`, `soft_delete_project`, `soft_delete_project_update`, `archive_initiative`, `unarchive_initiative`, `soft_delete_initiative`, `initiative_remove_project`, `soft_delete_initiative_update`, `soft_delete_document`, `delete_milestone`, `archive_cycle`, `delete_label`, `delete_relation`, `delete_view`, and `raw_graphql` mutations (plus `allow_mutation: true`).
- **Multi-workspace:** pass `workspace` (org `urlKey`) per call when multi-ws; prefer host `LEBOP_WORKSPACE`. On local stdio, inspect/set defaults with `list_workspaces`, `set_default_workspace`, and `set_workspace_default_team`.
- **Large bodies:** **64 KiB** default UTF-8 cap on reads; tune with `max_bytes` or `full_content: true` only when needed. Never rewrite from truncated bodies.
- **Surgical updates:** prefer `description_patch: [{old, new}]` + `expected_updated_at` + `lint_fix: true` on `update_issue` (works identically on local stdio and remote Cloudflare Streamable HTTP MCP).
- **Shared plans:** **one first-applier** until `linear_id` writeback is committed to git.
- **Compose initiatives:** one plan = **one Linear project + issues** — there is **no** `_initiative.md` plan root; link projects into initiatives with first-class `initiative_*` tools.

## When to use

- Scope an initiative or multi-project epic through MCP tools
- Validate, lint, diff, apply, and refresh declarative project + issue plan files
- Realize and maintain initiatives, projects, status updates, milestones, documents, cycles, labels, saved views, issues, and issue relations
- Greenfield program work (not single-issue queue grinding)

## Atomic loop

```text
1. Research   → explore_linear_workspace / fetch_linear_workspace, list_initiatives, list_projects, get_team, list_workflow_states, list_views
2. Scope      → initiatives, projects, issues, parents, relations, labels, milestones, docs, views
3. Author     → plan files: _project.md + issue *.md
4. Validate   → plan_validate → plan_lint (fix: true) / lint_text → plan_apply (dry_run: true) or review_linear_changes
5. Realize    → local stdio: plan_apply (confirm: true) | remote HTTP: create_project → publish_linear_changes / create_issue → add_relation
                + create_milestone, create_document, create_label, create_view
6. Compose    → create_initiative / update_initiative / initiative_add_project + create_project_update / create_initiative_update
7. Collab     → record/commit linear_id writeback; track drift with plan_diff / plan_pull (confirm: true)
```

## 1. Research

- `list_teams`, `get_team` (`team: "<KEY>"`), `list_workflow_states`, `list_team_members`, `list_users`, `lookup_label_by_name`, `lookup_state_by_name`, `lookup_user_by_email`.
- `explore_linear_workspace` (`path`: `/`, `/initiatives`, `/projects`, `/documents`, `/cycles`; optional `team` on `/projects` and `/issues`, `query`, `limit`, `cursor`).
- `fetch_linear_workspace` on concrete paths (`/projects/<uuid>`, `/documents/<uuid>`, `/issues/<ID>`).
- `list_initiatives` / `get_initiative` / `list_initiative_updates`, `list_projects` / `get_project` / `list_project_updates`, `list_documents` / `get_document`, `list_milestones` / `get_milestone`, `list_labels`, `list_cycles` / `get_cycle`, `list_views` / `get_view`.
- Do not call `pull_issues` or `pull_project` for research-only. Follow `has_more` / `next_cursor`; `_meta.linear_api` is budget telemetry.

## 2. Scope

| Decision | Notes |
|----------|--------|
| Initiative | Reuse existing (`list_initiatives` / `get_initiative`) or create/update with `create_initiative` / `update_initiative` and attach via `initiative_add_project` |
| Projects | One plan dir per Linear project; team **KEY** (not UUID) |
| Issues | Titles, `parent:` slug, integer `priority` (`0..4`), `estimate`, `labels`, `state` |
| Relations | YAML snake_case lists (`blocks`, `blocked_by`, `related`); one Linear record per pair |
| Artifacts | Milestones (`create_milestone`/`update_milestone`), specs (`create_document`/`update_document`), labels (`create_label`/`update_label`), saved views (`create_view`/`update_view`), updates (`create_project_update`/`create_initiative_update`) |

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

1. Call `plan_validate` with local `dir` (on local stdio) or virtual `files: [{name, content}]` (works everywhere, including remote HTTP) to check required frontmatter, slug uniqueness, ref resolution, parent cycles (returns `topo_order`), and markdown lint warning count.
2. Call `plan_lint` (`dir` or `files`, `fix: true`) or `lint_text` (`content`, `fix: true`) to repair Linear renderer quirks before applying.
3. On local stdio, preview creation actions with `plan_apply` (`dir`, `dry_run: true`). On remote HTTP (or for audited staged batches), pass `plan_files` to `review_linear_changes`.

## 5. Realize & manage PM entities

- **Local stdio (full plan directory):** call `plan_apply` (`dir`, `confirm: true`) to create/reuse the project, create un-applied issues in `topo_order` with auto-lint, wire relations, and write `linear_id` back to frontmatter. Track drift later with `plan_diff` (`dir`) and refresh from live Linear with `plan_pull` (`dir`, `confirm: true`).
- **Remote Cloudflare Streamable HTTP (stateless):**
  1. `create_project` (`team`, `name`, optional `description`, `content`, `state`, `start_date`, `target_date`) or `update_project`.
  2. Create issues in `topo_order` (parents before children) via `review_linear_changes` → `publish_linear_changes` (`confirm: true`; pass `changes` inline on local stdio — auto-hydrated from `lebop_reviews` only on Cloudflare DO), or `create_issue` (`parent_id`, `project_id`, `lint_fix: true`) when child creation needs the parent UUID returned from parent creation.
  3. Wire dependencies with `add_relation` (`identifier`, `target`, `type`: `blocks` | `blocked_by` | `related` | `duplicate`).
  4. Record returned project UUID and issue identifiers as `linear_id:` in `_project.md` and each issue `*.md` file.
- **Direct PM entity tools (local stdio & remote HTTP):**
  - Projects: `create_project`, `update_project`, `pull_project`, `diff_project` (pass `local_content` on remote HTTP)
  - Milestones: `get_milestone`, `create_milestone`, `update_milestone`, `delete_milestone`
  - Documents: `get_document`, `create_document`, `update_document`, `soft_delete_document` (all writes support `lint_fix: true`)
  - Cycles: `get_cycle`, `update_cycle`, `archive_cycle`
  - Labels: `create_label`, `update_label`, `delete_label`
  - Saved views: `list_views`, `get_view`, `create_view`, `update_view`, `delete_view`, `materialize_view`

## 6. Initiative compose, status updates & PM cleanup

All initiative lifecycle, project-to-initiative linking, status update, and soft-delete tools are first-class:

- **Initiatives:** `create_initiative` (`name`, optional `description`, `content`, `status` `Planned|Active|Completed`, `target_date`, `owner_id`, `color`, `icon`), `update_initiative`, `initiative_add_project` (`initiative_id`, `project_id`), `initiative_remove_project` (`initiative_id`, `project_id`, `confirm: true`), `archive_initiative` (`confirm: true`), `unarchive_initiative` (`confirm: true`), `soft_delete_initiative` (`confirm: true`).
- **Status updates (`health`: `onTrack` | `atRisk` | `offTrack`, optional `lint_fix: true`):**
  - Project: `list_project_updates`, `create_project_update`, `update_project_update`, `soft_delete_project_update` (`confirm: true`).
  - Initiative: `list_initiative_updates`, `create_initiative_update`, `update_initiative_update`, `soft_delete_initiative_update` (`confirm: true`).
- **First-class cleanup (all require `confirm: true`):** `archive_issue`, `soft_delete_project`, `soft_delete_project_update`, `soft_delete_initiative`, `soft_delete_initiative_update`, `soft_delete_document`, `delete_milestone`, `archive_cycle`, `delete_label`, `delete_relation`, `delete_view`.
- Reserve `raw_graphql` (`allow_mutation: true` and `confirm: true` for mutations) strictly as a last-resort escape hatch for niche Linear GraphQL fields outside the 104-tool surface.

## 7. Collaboration

| Rule | Why |
|------|-----|
| One first-applier until `linear_id` writeback is in git | Duplicate Linear issues otherwise |
| Commit writeback immediately after realizing | Teammates need shared `linear_id`s |
| Consistent `workspace` per call | Avoids cross-org writes |
| Sync drift via `plan_diff` / `plan_pull` (`confirm: true`) | Keeps local plan files aligned on local stdio |
| Duplicate cleanup | `archive_issue` (`confirm: true`) on duplicate issues; `soft_delete_project` (`confirm: true`) on duplicate projects |

## Anti-patterns

- Inventing `_initiative.md` or multi-project plan roots
- Skipping `plan_validate` / `plan_lint` / `lint_text` before realizing a plan
- Dropping to `raw_graphql` when a first-class initiative, status-update, doc, milestone, cycle, label, or view tool exists
- Calling local-disk `dir`/`paths` tools on remote Cloudflare Streamable HTTP MCP instead of inline `files` / `lint_text` / stateless tools
- Calling `pull_issues` or `pull_project` for research dossiers
- Rewriting from truncated `get_*` output
- Inventing non-existent tool names instead of checking `lebop_catalog` / `lebop_schema`

## Done checklist

- [ ] Workspace/team context researched (`get_team`, `list_workflow_states`, `explore_linear_workspace`, `list_projects`)
- [ ] Plan files validated (`plan_validate`) and linted (`plan_lint` / `lint_text` / `lint_fix: true`)
- [ ] Project, issues (in topological order), relations, and supporting docs/milestones/labels/views realized
- [ ] Initiative membership (`initiative_add_project`) and status updates (`create_project_update` / `create_initiative_update`) applied if requested
- [ ] `linear_id` writeback recorded and handed off / committed for multi-user plans
