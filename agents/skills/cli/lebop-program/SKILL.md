---
name: lebop-cli-program
description: "CLI program role for Linear using lebop v0.2.0: research initiatives/projects, scope work, author project+issue plans, plan validate/apply, create/update projects, docs, milestones, and raw GraphQL compose for initiative mutations/updates. Shell + lebop CLI only. Personal API key only."
---

# lebop-cli-program

**One role (CLI):** research program context, scope work, realize **project + issue** graphs, manage projects/docs/milestones/labels, and compose initiatives — using **lebop v0.2.0 CLI** (native `std`-only Zig binary, zero Bun/Node runtime deps).

This skill is self-contained. Use only the **lebop CLI** (shell). Machine/TOON output is default (`schema_version: 2`). Optional `--remote <url>` / `LEBOP_REMOTE_URL` routes all verbs identically through a Cloudflare `LebopWorkspaceDO`. If `lebop` is missing from PATH, stop and report. Do not use non-CLI tool names here.

## Kernel (always)

- **Confirmation:** `plan apply`, `publish apply`, `archive`, `label delete`, `unlink`, and `raw --allow-mutation` require **`--yes`**.
- **Multi-workspace:** pin `--workspace <slug>` / `LEBOP_WORKSPACE` / `lebop auth switch <slug>` consistently across every step; configure team defaults via `lebop config set-team <ws> <team>`.
- **Large bodies:** default **64 KiB** UTF-8 cap on reads; tune with `--max-bytes <N>`, export with `--content-file PATH`, or `--full-content` only when full wire text is required. Never rewrite from truncated bodies.
- **Shared plans:** **one first-applier** per plan directory until `linear_id` writeback is committed to git (parallel apply without shared ids creates duplicate Linear issues).
- **Compose initiatives:** one plan directory = **one Linear project + issues**. There is **no** `_initiative.md` plan root.

## When to use

- Scope an initiative or multi-project epic
- Author, validate, and apply a declarative project + issue graph into Linear
- Create or update projects, milestones, project docs, and team/workspace labels
- Greenfield program work (not single-issue queue grinding)

## Atomic loop

```text
1. Research   → workspace explore / fetch, initiatives, projects, team view, docs, milestones
2. Scope      → projects, issues, parents, relations, labels, milestones, docs
3. Author     → plan dir(s): _project.md + issue *.md
4. Validate   → plan validate <dir> → lint <file> --fix → optional publish review --plan <dir>
5. Realize    → plan apply <dir> --yes (writes linear_id back) + milestones/docs/labels
6. Compose    → raw --allow-mutation --yes for initiative create/attach or status updates if needed
7. Collab     → commit linear_id writeback to git before teammates touch the plan
```

## 1. Research

```sh
lebop teams
lebop team view ENG
lebop workspace explore /initiatives
lebop initiative view <initiative-uuid>
lebop workspace explore /projects --team ENG --query "Billing"
lebop project view <project-uuid>
lebop workspace fetch /projects/<project-uuid>
lebop docs --project-id <project-uuid>
lebop milestones --project-id <project-uuid>
lebop labels --team ENG
lebop cycles --team ENG --active
```

- Do not `pull` for research-only.
- Follow `has_more` / `next_cursor` on paginated lists. `_meta.linear_api` is budget telemetry, not completeness.
- `workspace explore` accepts `--team` on `/projects` and `/issues`.

## 2. Scope (before writing markdown)

| Decision | Notes |
|----------|--------|
| Initiative | Reuse existing (`initiatives` / `initiative view <uuid>`) or compose new via `raw` |
| Projects | One plan dir per Linear project; use team **KEY** (not UUID) |
| Issues | Titles, `parent:` slug, integer `priority` (`0..4`), `estimate`, `labels`, `state` |
| Relations | YAML snake_case lists (`blocks`, `blocked_by`, `related`); one Linear record per pair |
| Artifacts | Milestones (`milestone create`), specs (`doc create`), labels (`label create`) |

Prefer fewer, well-linked issues. Reuse existing entities discovered in research.

## 3. Author plan dirs

```text
plans/<project-slug>/
  _project.md
  epic.md
  design.md
  impl.md
```

**`_project.md`:**

```markdown
---
name: Billing API v2
team: ENG
---

# Project scope and architecture notes
```

Required: `name`, `team` (KEY). Optional: `linear_id` (populated automatically on apply).

**Issue file:**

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
blocked_by:
  - web-ui
related:
  - ENG-250
---

# Issue body (optional)
```

Required: `title`. Filename stem = slug (`design.md` → `design`; override with `slug:`). Priority is an integer: `0` none, `1` urgent, `2` high, `3` medium, `4` low. Relation refs may be local slugs or external `TEAM-###` / UUIDs. Non-issue docs (`README.md`, `CHANGELOG.md`, `NOTES.md`) are skipped automatically.

## 4. Validate & lint

```sh
lebop plan validate plans/<project-slug>
lebop lint plans/<project-slug>/design.md --fix
lebop publish review --plan plans/<project-slug>
```

- `plan validate` checks required frontmatter, slug uniqueness, ref resolution, parent cycles (Kahn topological order), and counts markdown lint warnings across all files.
- Renderer quirks: blank line before `---` (`L006`); table cells must not start with `N.` / `-` / `*` (`L001`/`L002`).

## 5. Realize

```sh
lebop plan apply plans/<project-slug> --yes
```

- Validates first, creates (or reuses via `linear_id`) the project, creates un-applied issues in topological order (parents before children) with inline `lint_fix`, wires `blocks` / `blocked_by` / `related` links, and writes `linear_id` back into `_project.md` and each issue file.
- Re-running `plan apply` skips items that already have `linear_id`.

Direct PM entity verbs for follow-ups or standalone updates:

```sh
lebop project create --team ENG --name "Billing API v2" --state planned --start-date 2026-09-01 --target-date 2026-12-01
lebop project update <project-uuid> --state started --description "Updated summary"
lebop milestone create --project-id <project-uuid> --name "GA Launch" --target-date 2026-11-15
lebop doc create --title "Architecture RFC" --project-id <project-uuid> --content "# RFC…" --lint-fix
lebop label create "area:billing" --team ENG --color "#2563EB"
```

## 6. Initiative compose, status updates & PM cleanup (`raw` escape hatch)

`initiatives` and `initiative view <UUID>` are first-class read verbs. Operations not wrapped as first-class v0.2.0 verbs — creating initiatives, attaching projects to initiatives, posting project/initiative status updates, or soft-deleting projects/documents/initiatives — run through `lebop raw` with explicit opt-in:

```sh
# Example: attach a project to an initiative via Linear GraphQL
lebop raw 'mutation { initiativeToProjectCreate(input: { initiativeId: "<init-uuid>", projectId: "<proj-uuid>" }) { success } }' --allow-mutation --yes

# Example: post a project status update
lebop raw 'mutation { projectUpdateCreate(input: { projectId: "<proj-uuid>", body: "On track.", health: onTrack }) { success } }' --allow-mutation --yes
```

First-class cleanup verbs: `lebop archive <ID> --yes` (issues), `lebop label delete <UUID> --yes` (labels), `lebop unlink <REL-UUID> --yes` (relations).

## 7. Collaboration

| Rule | Why |
|------|-----|
| One first-applier per plan dir until writeback is in git | Parallel apply without shared `linear_id` creates duplicate Linear issues |
| Commit writeback immediately after `plan apply --yes` | Teammates need `linear_id` in frontmatter before re-applying |
| Consistent `--workspace` / `LEBOP_WORKSPACE` across every step | Prevents cross-org mistakes |

If duplicates were created by parallel apply: archive extra issues with `lebop archive <ID> --yes`, archive any duplicate project via `lebop raw` (`projectArchive`), and set plan `linear_id` fields to the keepers.

## Anti-patterns

- Inventing `_initiative.md` or multi-project plan roots
- Creating a whole designed graph with repeated `lebop new` instead of a plan dir
- Running `pull` for research-only dossiers (use `workspace explore` / `fetch` / `project view`)
- Rewriting descriptions from truncated output
- Skipping `plan validate` before `plan apply --yes`

## Done checklist

- [ ] Workspace/team context researched (`teams`, `team view`, `workspace explore`/`fetch`)
- [ ] Each project plan validated (`plan validate`) and applied (`plan apply … --yes`)
- [ ] Supporting milestones/docs/labels created if in scope
- [ ] Initiative membership / status updates composed via `raw --allow-mutation --yes` if requested
- [ ] `linear_id` writeback committed / handed off for multi-user plans
