---
name: lebop-cli
description: "Full Linear control plane via the lebop CLI (shell): workspace explore/fetch, batched reads, multi-field/patch/bulk issue writes, comments, relations, attachments, projects, initiatives, status updates, docs, milestones, cycles, labels, views, notifications, declarative plans, cache pull/diff/push, reviewed publish, markdown lint, and raw GraphQL. Use when lebop is on PATH. CLI only; Personal API Key."
---

# lebop-cli

Complete guide for the **lebop CLI** (shell) covering all CLI domain verbs and compact meta commands (`help`, `schema-op`, `call`). Machine/TOON output (`schema_version: 2`) is the default.

**Identity:** Linear personal API key (`lebop auth login --token-env LINEAR_API_KEY`). Not an app-agent/webhook host.

If `lebop` is missing from PATH, stop and report that. Do not invent alternate products or switch to non-CLI tool names — this is the **CLI** medium only.

## Discover before inventing flags

| Step | Command |
|------|---------|
| Orient / catalog | `lebop` or `lebop help` (local dense TOON catalog, zero network) |
| One command | `lebop help <cmd>` or `lebop <cmd> --help` |
| Auth & config | `lebop auth status` / `lebop auth list` / `lebop whoami` / `lebop auth whoami` |

Machine/TOON is the **default** (`schema_version: 2`). Use `--format json` or `LEBOP_MACHINE_FORMAT=json` for compact JSON, `--pretty` / `--human` for pretty JSON, `--omit-nulls` to drop null fields, and `--actionable-next` for actionable-only `next[]`. Follow **`next[]`**, `has_more`, and `next_cursor` where present.

## Auth, config & remote routing

```sh
lebop auth login --token-env LINEAR_API_KEY      # verifies viewer & saves ~/.lebop/auth.json (0600)
lebop auth status                                 # inspect active workspace without printing tokens
lebop auth list                                   # list configured local workspace slugs
lebop auth whoami                                 # force fresh viewer + org check against Linear
lebop auth switch <workspace-slug>                # change default workspace in ~/.lebop/auth.json
lebop config set-team <workspace-slug> <TEAM>     # comment-preserving patch to ~/.lebop/config.yaml
```

**Optional Cloudflare DO remote mode:** pass `--remote https://<your-lebop-host>/rpc` (with `--remote-token <tok>`) or set `LEBOP_REMOTE_URL` / `LEBOP_REMOTE_TOKEN` to route CLI verbs transparently through a Cloudflare `LebopWorkspaceDO` (if behind Cloudflare Access, also set `CF_ACCESS_CLIENT_ID` and `CF_ACCESS_CLIENT_SECRET_FILE` or `CF_ACCESS_CLIENT_SECRET`). Local-disk commands (`plan validate|lint|diff|apply|pull`, `push`, `cache gc`, `auth`, `config`) operate on the local host filesystem.

## Kernel (always)

- **Relations on `show`:** included by default; pass `--no-relations` to omit them, `--comments` to include comments.
- **`--content-file PATH`** writes the full description to the **host filesystem** (not pure read-only). Prefer project dir or `/tmp`; never write through a symlink final path.
- **Guarded body edits:** prefer surgical `set <ID> --patch-old … --patch-new … --expected-updated-at <ISO> --lint-fix` (1 CAS-guarded mutation), stale-guarded `push --dry-run` → `push [--lint-fix]` (checks remote `updatedAt` CAS), or reviewed batch publish (`publish review` → `publish apply --yes`) over unguarded full `--description` overwrites.
- **Explicit confirmation:** destructive, restore, overwrite, and batch-apply commands require **`--yes`** (`archive`, `unarchive`, `comment delete`, `unlink`, `attachment delete`, `project soft-delete`, `project-update soft-delete`, `initiative archive|unarchive|soft-delete|remove-project`, `initiative-update soft-delete`, `doc soft-delete`, `milestone delete`, `cycle archive`, `label delete`, `view delete`, `plan apply` without `--dry-run`, `plan pull`, `publish apply`, `push --force`, and `raw --allow-mutation --yes`).
- **Multi-workspace:** pin `--workspace <slug>` / `LEBOP_WORKSPACE` / `lebop auth switch <slug>` so API calls and `~/.lebop/cache/<workspace>/` never mix orgs.
- **Large text:** default **64 KiB** UTF-8 cap on issue/project/document reads. Tune per-call with `--max-bytes <N>`, export with `--content-file PATH`, or pass `--full-content` only when full wire text is required. Never rewrite from a truncated body.
- **Shared plans:** **one first-applier** until `linear_id` writeback is committed to git — parallel apply without shared ids creates **duplicate Linear issues**.
- **Prefer first-class verbs** over `lebop raw`.

## Depth ladder (go deeper only as needed)

| Level | Use for | Typical verbs |
|-------|---------|---------------|
| **L0** | Orient, auth, lookups | `lebop`, `help`, `auth status\|list\|whoami`, `whoami`, `teams`, `team view`, `states`, `members`, `lookup label\|state\|user` |
| **L1** | Find + batched read + write | `list`, `search`, `show`, `set`, `bulk`, `comment`, `new`, `archive`/`unarchive`, `relations`/`link`/`unlink`, `attachment` |
| **L2** | Research + cache/diff/push + reviewed publish + plans | `workspace explore`→`fetch`, `pull` (issues / `--project`), `status`, `diff` (issue / `--project`), `push`, `cache gc`, `publish review`→`apply`, `plan validate\|lint\|diff\|apply\|pull` |
| **L3** | Full PM surface + observability + escape hatch | `projects`/`project`/`project-update`, `initiatives`/`initiative`/`initiative-update`, `docs`/`doc`, `milestones`/`milestone`, `cycles`/`cycle`, `labels`/`label`, `view`, `agent-session`, `notifications`, `users`, `history`, `lint`, `raw` |

Do not `pull` for research-only. Do not jump to L3 until L1/L2 cannot answer the goal.

## Object + verb chooser

| Goal | Verb |
|------|------|
| Auth / workspaces / default team | `auth status\|list\|whoami\|login\|switch`, `config set-team <ws> <team>`, `whoami` |
| Workspace research | `workspace explore [PATH]` → `workspace fetch <PATH>` |
| Teams / states / members / users | `teams`, `team view <KEY>`, `states [<KEY>]`, `members <KEY>`, `users` |
| Exact name / email lookups | `lookup label <name> [--team K]`, `lookup state <KEY> <name>`, `lookup user <email>` |
| Inbox notifications | `notifications [--limit N] [--cursor …]` |
| Filter & search issues | `list` (slim default; `--fields full` or comma list), `search "<query>" [--team K] [--limit N]` |
| Read one or many issues | `show <ID1> [ID2…] [--fields …] [--max-bytes N] [--comments] [--no-relations] [--content-file PATH]` |
| Multi-field / patched / bulk update | `set <ID> [--title …] [--priority 0..4] [--estimate N] [--state-id UUID] [--due-date YYYY-MM-DD] [--patch-old … --patch-new …] [--expected-updated-at ISO] [--lint-fix]`, `bulk <ID1> [ID2…] [--priority …] [--state-id …] [--assignee-id …] [--project-id …] [--cycle-id …]` |
| Create / archive / unarchive issue | `new --team <KEY> --title "…" […]`, `archive <ID> --yes`, `unarchive <ID> --yes` |
| Comments | `comment list <ID>`, `comment add <ID> --body "…" [--parent-id UUID] [--lint-fix]`, `comment update <UUID> --body "…" [--lint-fix]`, `comment delete <UUID> --yes` |
| Issue relations | `relations <ID>`, `relations update <REL-UUID> --type blocks\|related\|duplicate`, `link <ID> --blocks\|--blocked-by\|--related\|--duplicate <TARGET>`, `unlink <REL-UUID> --yes` |
| Attachments | `attachment list <ID>`, `attachment link <ID> --url <URL> [--title "…"]`, `attachment update <UUID> --title "…" [--subtitle "…"]`, `attachment delete <UUID> --yes` |
| Cache / diff / push / GC | `pull <ID…>` / `pull --project <UUID>`, `status`, `diff <ID>` / `diff --project <UUID>`, `push [ID…] [--dry-run] [--lint-fix]`, `cache gc [--max-age-days N] [--dry-run]` |
| Reviewed hash-locked batch | `publish review [--changes-file f.json] [--plan dir]`, `publish apply --review-id … --hash … --yes` |
| Declarative project plan | `plan validate <dir>`, `plan lint <dir> [--fix]`, `plan diff <dir>`, `plan apply <dir> [--dry-run] [--yes]`, `plan pull <dir> --yes` |
| Projects & status updates | `projects`, `project view\|create\|update\|soft-delete`, `project-update list\|create\|update\|soft-delete` |
| Initiatives & status updates | `initiatives`, `initiative view\|create\|update\|archive\|unarchive\|soft-delete\|add-project\|remove-project`, `initiative-update list\|create\|update\|soft-delete` |
| Documents | `docs`, `doc view <UUID>`, `doc create --title "…" […]`, `doc update <UUID> […]`, `doc soft-delete <UUID> --yes` |
| Milestones | `milestones`, `milestone view <UUID>`, `milestone create …`, `milestone update <UUID> …`, `milestone delete <UUID> --yes` |
| Cycles & labels | `cycles`, `cycle view\|update\|archive`, `labels`, `label create\|update\|delete` |
| Saved views | `view list`, `view show <UUID>`, `view issues <UUID>`, `view create\|update\|delete` |
| Agent sessions & custom fields | `agent-session list\|view <UUID>` (`custom-field list\|get\|set` are currently stubbed — return `validation_error`, unsupported by Linear's public GraphQL API; do not call) |
| Issue audit history | `history <ID> [--since ISO] [--limit N]` |
| Markdown renderer lint | `lint <file> [--fix]` / `lint --text "…" [--fix]` (prints `fixed_content`), `lint --files <paths…> --fix` (edits in place) |
| GraphQL escape hatch | `raw '<query>'` (mutations require `--allow-mutation --yes`) |

## Workflows

### Research only

```sh
lebop workspace explore /
lebop workspace explore /projects --team ENG --query "Billing"
lebop workspace fetch /projects/<uuid>
lebop workspace fetch TEAM-101 --max-bytes 16384
lebop notifications --limit 20
```

- Explore roots: `/`, `/teams`, `/projects`, `/issues`, `/initiatives`, `/documents`, `/cycles`.
- Fetch targets: `/issues/<ID>` (or bare `TEAM-101`), `/projects/<uuid>`, `/documents/<uuid>`.
- `--team` narrows `/projects` and `/issues`. Follow `has_more` / `next_cursor`; `_meta.linear_api` is budget telemetry, not completeness.

### Batched read + projection

```sh
lebop show TEAM-101 TEAM-102 TEAM-103 --fields identifier,title,state,priority --max-bytes 8192
lebop show TEAM-101 --comments --content-file ./issue.md
```

Multiple IDs execute in one aliased GraphQL query and emit tabular TOON.

### Multi-field, surgical CAS & bulk write

```sh
# Discover workflow state UUIDs once per team (or resolve one directly):
lebop states ENG
lebop lookup state ENG "In Progress"

# Single-turn multi-field update with surgical patch, CAS guard, and auto-lint:
lebop set TEAM-101 \
  --state-id <state-uuid> \
  --priority 2 \
  --estimate 3 \
  --due-date 2026-09-01 \
  --patch-old "Status: draft" \
  --patch-new "Status: ready" \
  --expected-updated-at 2026-08-01T12:00:00.000Z \
  --lint-fix

# Uniform bulk update (up to 50 issues in one mutation):
lebop bulk TEAM-101 TEAM-102 TEAM-103 --state-id <state-uuid> --priority 2

# Comments, relations & attachments:
lebop comment add TEAM-101 --body "Ready for review." --lint-fix
lebop comment update <comment-uuid> --body "Updated note." --lint-fix
lebop comment delete <comment-uuid> --yes
lebop relations TEAM-101
lebop link TEAM-101 --blocks TEAM-102
lebop relations update <relation-uuid> --type related
lebop unlink <relation-uuid> --yes
lebop attachment link TEAM-101 --url "https://example.com/pr/42" --title "PR #42"
```

Priority integers: `0` none, `1` urgent, `2` high, `3` medium, `4` low. Do not pass both `--description` and `--patch-old`/`--patch-new` in the same call.

### Pull, diff, push & reviewed publish

```sh
lebop pull TEAM-101..TEAM-105                     # hydrates ~/.lebop/cache/<ws>/issues/<ID>/
lebop pull --project <project-uuid>               # hydrates a whole project + its issues
lebop status                                      # checks live updatedAt vs local cache snapshots
lebop diff TEAM-101                               # Myers unified diff: remote vs local description.md
lebop diff --project <project-uuid>               # Myers unified diff: remote vs local project content
lebop push --dry-run                              # preview modified cached descriptions
lebop push --lint-fix                             # CAS-guarded push (refuses if remote updatedAt moved)
lebop cache gc --max-age-days 30 --dry-run        # preview pruning clean stale cache entries

# Hash-locked structured batch publish:
lebop publish review --changes-file staged.json   # Myers diffs + CAS conflicts + lint + review_id/content_hash
lebop publish apply --review-id <id> --hash <sha256> --yes
```

`push` checks remote `updatedAt` CAS per issue (`--force --yes` bypasses only after inspecting diffs and confirming explicitly) and does not rewrite local `_server` snapshots (re-pull after `push` before further cache edits). `publish review` saves the reviewed batch under `~/.lebop/publish-reviews/<review_id>.json`; `publish apply` refuses if `content_hash` does not match or `--yes` is omitted.

### Declarative project plan

```text
plans/<name>/
  _project.md      # required: name, team (KEY); optional: linear_id (writeback)
  epic.md          # required: title; optional: slug, state, priority (0..4), estimate, labels, parent, blocks/blocked_by/related, linear_id
  impl.md
```

```sh
lebop plan validate plans/<name>
lebop plan lint plans/<name> --fix
lebop plan apply plans/<name> --dry-run
lebop plan apply plans/<name> --yes
lebop plan diff plans/<name>
lebop plan pull plans/<name> --yes
```

- `plan validate` parses frontmatter, verifies refs, computes Kahn topological parent order, detects cycles, and counts lint warnings.
- `plan lint <dir> --fix` repairs Linear markdown renderer quirks across every file in the plan directory in place.
- `plan apply <dir> --yes` creates/reuses the project, creates issues in topological order (parents before children) with auto-lint, wires `blocks` / `blocked_by` / `related` links, and writes `linear_id` back to markdown frontmatter. Preview first with `--dry-run`.
- `plan diff <dir>` compares local plan files (with `linear_id`) against live Linear; `plan pull <dir> --yes` refreshes local plan bodies from live Linear while preserving frontmatter.
- One plan dir = **one Linear project + issues** — there is no `_initiative.md` plan root. Commit `linear_id` writeback immediately for shared plans.

### Create / archive / unarchive ad-hoc

```sh
lebop new --team ENG --title "Add usage metering" --project "Billing API v2" --state Backlog --priority 2 --estimate 3 --label type:feature --lint-fix
lebop archive TEAM-101 --yes
lebop unarchive TEAM-101 --yes
```

## Linear renderer quirks (lint)

- Setext H2: always leave a blank line before `---` (text immediately above `---` becomes an H2). (`L006`)
- Table cells starting with `N.` / `-` / `*` break Linear markdown tables. (`L001`/`L002`)
- Check explicitly with `lebop lint <file> --fix` or `lebop lint --text "…" --fix` (prints `fixed_content`), `lebop lint --files <paths…> --fix` or `lebop plan lint <dir> --fix` (rewrites in place), or pass `--lint-fix` inline on `set`, `new`, `push`, `comment add|update`, `doc create|update`, `project-update create|update`, and `initiative-update create|update`.

## Escape hatch (`raw`)

First-class CLI verbs cover standard Linear domains; reserve `lebop raw` strictly for niche Linear GraphQL fields or mutations outside them:

```sh
lebop raw 'query { viewer { id email } }'
lebop raw 'mutation { ... }' --allow-mutation --yes
```
