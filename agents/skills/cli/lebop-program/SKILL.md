---
name: lebop-cli-program
description: "CLI program role for Linear using lebop v0.2.0: research initiatives/projects/views, scope work, author project+issue plans, plan validate/lint/diff/apply/pull, first-class project & initiative CRUD + add/remove project + status updates, docs/milestones/cycles/labels CRUD, saved views, raw GraphQL escape hatch. Shell + lebop CLI only. Personal API key only."
---

# lebop-cli-program

**One role (CLI):** research program context, scope work, realize **project + issue** graphs, manage projects, initiatives, status updates, docs, milestones, cycles, labels, and saved views — using **lebop v0.2.0 CLI** (native `std`-only Zig binary, zero Bun/Node runtime deps).

This skill is self-contained. Use only the **lebop CLI** (shell). Machine/TOON output is default (`schema_version: 2`). Optional `--remote <url>` / `LEBOP_REMOTE_URL` routes API verbs identically through a Cloudflare `LebopWorkspaceDO` (local plan/cache verbs operate on the host filesystem). If `lebop` is missing from PATH, stop and report. Do not use non-CLI tool names here.

## Kernel (always)

- **Confirmation:** `plan apply` (without `--dry-run`), `plan pull`, `publish apply`, `archive`, `unarchive`, `project soft-delete`, `project-update soft-delete`, `initiative archive|unarchive|soft-delete|remove-project`, `initiative-update soft-delete`, `doc soft-delete`, `milestone delete`, `cycle archive`, `label delete`, `view delete`, `unlink`, and `raw --allow-mutation` require **`--yes`**.
- **Multi-workspace:** pin `--workspace <slug>` / `LEBOP_WORKSPACE` / `lebop auth switch <slug>` consistently across every step; configure team defaults via `lebop config set-team <ws> <team>`.
- **Large bodies:** default **64 KiB** UTF-8 cap on reads; tune with `--max-bytes <N>`, export with `--content-file PATH`, or `--full-content` only when full wire text is required. Never rewrite from truncated bodies.
- **Shared plans:** **one first-applier** per plan directory until `linear_id` writeback is committed to git (parallel apply without shared ids creates duplicate Linear issues).
- **Compose initiatives:** one plan directory = **one Linear project + issues**. There is **no** `_initiative.md` plan root; link projects into initiatives with first-class `initiative` verbs.

## When to use

- Scope an initiative or multi-project epic
- Author, validate, lint, diff, apply, and refresh declarative project + issue graphs in Linear
- Create, update, link, report status on, or clean up initiatives, projects, milestones, project docs, cycles, labels, and saved views
- Greenfield program work (not single-issue queue grinding)

## Atomic loop

```text
1. Research   → workspace explore / fetch, initiatives, projects, team view, states, members, docs, milestones, view list
2. Scope      → initiatives, projects, issues, parents, relations, labels, milestones, docs, views
3. Author     → plan dir(s): _project.md + issue *.md
4. Validate   → plan validate <dir> → plan lint <dir> --fix → plan apply <dir> --dry-run (or publish review --plan <dir>)
5. Realize    → plan apply <dir> --yes (writes linear_id back) + milestones/docs/labels/views
6. Compose    → initiative create|update|add-project + project-update / initiative-update create
7. Collab     → commit linear_id writeback to git; track drift with plan diff / plan pull --yes
```

## 1. Research

```sh
lebop teams
lebop team view ENG
lebop states ENG
lebop members ENG
lebop lookup label "area:billing" --team ENG
lebop lookup state ENG "Backlog"
lebop lookup user lead@company.com
lebop workspace explore /initiatives
lebop initiative view <initiative-uuid>
lebop initiative-update list <initiative-uuid>
lebop workspace explore /projects --team ENG --query "Billing"
lebop project view <project-uuid>
lebop project-update list <project-uuid>
lebop workspace fetch /projects/<project-uuid>
lebop docs --project-id <project-uuid>
lebop milestones --project-id <project-uuid>
lebop labels --team ENG
lebop cycles --team ENG --active
lebop view list
```

- Do not `pull` for research-only.
- Follow `has_more` / `next_cursor` on paginated lists. `_meta.linear_api` is budget telemetry, not completeness.
- `workspace explore` accepts `--team` on `/projects` and `/issues`.

## 2. Scope (before writing markdown)

| Decision | Notes |
|----------|--------|
| Initiative | Reuse existing (`initiatives` / `initiative view <uuid>`) or create/update with `initiative create\|update` and link via `initiative add-project` |
| Projects | One plan dir per Linear project; use team **KEY** (not UUID) |
| Issues | Titles, `parent:` slug, integer `priority` (`0..4`), `estimate`, `labels`, `state` |
| Relations | YAML snake_case lists (`blocks`, `blocked_by`, `related`); one Linear record per pair |
| Artifacts | Milestones (`milestone create\|update`), specs (`doc create\|update`), labels (`label create\|update`), saved views (`view create\|update`), updates (`project-update`/`initiative-update`) |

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

## 4. Validate, lint & dry-run

```sh
lebop plan validate plans/<project-slug>
lebop plan lint plans/<project-slug> --fix
lebop plan apply plans/<project-slug> --dry-run
lebop publish review --plan plans/<project-slug>
```

- `plan validate` checks required frontmatter, slug uniqueness, ref resolution, parent cycles (Kahn topological order), and counts markdown lint warnings across all files.
- `plan lint <dir> --fix` applies safe Linear renderer fixes across all markdown files in the plan directory in place (`L006` blank line before `---`; `L001`/`L002` table cells starting with `N.` / `-` / `*`).
- `plan apply <dir> --dry-run` previews project create/reuse and topological issue creation order without mutating Linear.

## 5. Realize & manage PM entities

```sh
lebop plan apply plans/<project-slug> --yes
```

- Validates first, creates (or reuses via `linear_id`) the project, creates un-applied issues in topological order (parents before children) with inline `--lint-fix`, wires `blocks` / `blocked_by` / `related` links, and writes `linear_id` back into `_project.md` and each issue file.
- Re-running `plan apply --yes` skips items that already have `linear_id`.
- Track and refresh post-apply body drift with `lebop plan diff plans/<project-slug>` and `lebop plan pull plans/<project-slug> --yes` (overwrites local plan bodies from live Linear while preserving frontmatter).
- Pull/diff an entire existing project into local cache with `lebop pull --project <project-uuid>` and `lebop diff --project <project-uuid>`.

Direct PM entity verbs for follow-ups or standalone updates:

```sh
lebop project create --team ENG --name "Billing API v2" --state planned --start-date 2026-09-01 --target-date 2026-12-01
lebop project update <project-uuid> --state started --description "Updated summary"
lebop milestone create --project-id <project-uuid> --name "GA Launch" --target-date 2026-11-15
lebop milestone view <milestone-uuid>
lebop milestone update <milestone-uuid> --target-date 2026-12-01
lebop doc create --title "Architecture RFC" --project-id <project-uuid> --content "# RFC…" --lint-fix
lebop doc update <doc-uuid> --content "# RFC v2…" --lint-fix
lebop cycle view <cycle-uuid>
lebop cycle update <cycle-uuid> --name "Sprint 14"
lebop label create "area:billing" --team ENG --color "#2563EB"
lebop label update <label-uuid> --color "#1D4ED8"
lebop view create "Billing P1/P2" --shared --filter-json '{"priority":{"lte":2}}'
lebop view issues <view-uuid>
```

## 6. Initiative compose, status updates & PM cleanup

All initiative lifecycle, project-to-initiative linking, status update, and soft-delete verbs are first-class in v0.2.0:

```sh
# Initiatives & project membership:
lebop initiative create --name "H2 Monetization" --status Active --target-date 2026-12-31
lebop initiative update <init-uuid> --description "Usage billing + enterprise tiers"
lebop initiative add-project <init-uuid> <project-uuid>
lebop initiative remove-project <init-uuid> <project-uuid> --yes
lebop initiative archive <init-uuid> --yes
lebop initiative unarchive <init-uuid> --yes

# Project & initiative status updates (health: onTrack | atRisk | offTrack):
lebop project-update create <project-uuid> --body "Milestone 1 complete." --health onTrack --lint-fix
lebop project-update update <update-uuid> --health atRisk --body "Blocked on webhook quota." --lint-fix
lebop initiative-update create <init-uuid> --body "2 of 3 projects on track." --health onTrack --lint-fix
lebop initiative-update update <update-uuid> --body "All projects green." --health onTrack --lint-fix

# Cleanup (all destructive/trash verbs require --yes):
lebop archive <ID> --yes
lebop project soft-delete <project-uuid> --yes
lebop project-update soft-delete <update-uuid> --yes
lebop initiative soft-delete <init-uuid> --yes
lebop initiative-update soft-delete <update-uuid> --yes
lebop doc soft-delete <doc-uuid> --yes
lebop milestone delete <milestone-uuid> --yes
lebop cycle archive <cycle-uuid> --yes
lebop label delete <label-uuid> --yes
lebop view delete <view-uuid> --yes
lebop unlink <relation-uuid> --yes
```

Reserve `lebop raw '<doc>'` (adding `--allow-mutation --yes` for mutations) strictly as a last-resort escape hatch for niche Linear GraphQL fields outside the standard verbs.

## 7. Collaboration

| Rule | Why |
|------|-----|
| One first-applier per plan dir until writeback is in git | Parallel apply without shared `linear_id` creates duplicate Linear issues |
| Commit writeback immediately after `plan apply --yes` | Teammates need `linear_id` in frontmatter before re-applying |
| Consistent `--workspace` / `LEBOP_WORKSPACE` across every step | Prevents cross-org mistakes |
| Sync live edits back with `plan diff` / `plan pull --yes` | Keeps plan markdown aligned after Linear edits |

If duplicates were created by parallel apply: archive extra issues with `lebop archive <ID> --yes`, trash any duplicate project with `lebop project soft-delete <project-uuid> --yes`, and set plan `linear_id` fields to the keepers.

## Anti-patterns

- Inventing `_initiative.md` or multi-project plan roots
- Creating a whole designed graph with repeated `lebop new` instead of a plan dir
- Dropping to `lebop raw` when a first-class `initiative`, `project-update`, `initiative-update`, `doc`, `milestone`, `cycle`, `label`, or `view` verb exists
- Running `pull` for research-only dossiers (use `workspace explore` / `fetch` / `project view`)
- Rewriting descriptions from truncated output
- Skipping `plan validate` / `plan lint` / `plan apply --dry-run` before `plan apply --yes`

## Done checklist

- [ ] Workspace/team context researched (`teams`, `team view`, `states`, `workspace explore`/`fetch`)
- [ ] Each project plan validated (`plan validate`), linted (`plan lint --fix`), previewed (`plan apply --dry-run`), and applied (`plan apply … --yes`)
- [ ] Supporting milestones/docs/labels/views created or updated if in scope
- [ ] Initiative membership (`initiative add-project`) and status updates (`project-update` / `initiative-update`) applied if requested
- [ ] `linear_id` writeback committed / handed off for multi-user plans
