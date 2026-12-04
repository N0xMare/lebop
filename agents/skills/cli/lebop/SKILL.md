---
name: lebop-cli
description: "Linear workspace research and writes via lebop v0.2.0 CLI (shell). Explore/fetch, batched show, multi-field/patch set, issues, projects, initiatives, plan validate/apply, pull/diff/publish, raw GraphQL escape hatch, optional remote Cloudflare DO routing. Use when lebop is on PATH. Personal API key only; CLI medium only."
---

# lebop-cli

Complete guide for **lebop v0.2.0 CLI** (native `std`-only Zig binary, zero Bun/Node runtime dependencies). Machine/TOON output is the agent default.

**Identity:** Linear personal API key (`lebop auth login --token-env LINEAR_API_KEY`). Not an app-agent/webhook host.

If `lebop` is missing from PATH, stop and report that. Do not invent alternate products or switch to non-CLI tool names — this is the **CLI** medium only.

## Discover before inventing flags

| Step | Command |
|------|---------|
| Orient / catalog | `lebop` or `lebop help` (local dense TOON catalog, zero network) |
| One command | `lebop help <cmd>` or `lebop <cmd> --help` |
| Auth & config | `lebop auth status` / `lebop auth list` / `lebop whoami` |

Machine/TOON is the **default** (`schema_version: 2`). Use `--format json` or `LEBOP_MACHINE_FORMAT=json` for compact JSON, `--pretty` / `--human` for pretty JSON, `--omit-nulls` to drop null fields, and `--actionable-next` for actionable-only `next[]`. Follow **`next[]`**, `has_more`, and `next_cursor` where present.

## Auth, config & remote routing

```sh
lebop auth login --token-env LINEAR_API_KEY      # verifies viewer & saves ~/.lebop/auth.json (0600)
lebop auth status                                 # inspect active workspace without printing tokens
lebop auth switch <workspace-slug>                # change default workspace in ~/.lebop/auth.json
lebop config set-team <workspace-slug> <TEAM>     # comment-preserving patch to ~/.lebop/config.yaml
```

**Optional Cloudflare DO remote mode:** pass `--remote https://<worker>/rpc` (with `--remote-token <tok>`) or set `LEBOP_REMOTE_URL` / `LEBOP_REMOTE_TOKEN` to route all identical CLI verbs transparently through a Cloudflare `LebopWorkspaceDO`.

## Kernel (always)

- **Relations on `show`:** included by default; pass `--no-relations` to omit them, `--comments` to include comments.
- **`--content-file PATH`** writes the full description to the **host filesystem** (not pure read-only). Prefer project dir or `/tmp`; never write through a symlink final path.
- **Guarded body edits:** prefer surgical `set <ID> --patch-old … --patch-new … --expected-updated-at <ISO> --lint-fix` (1 CAS-guarded mutation) or reviewed batch publish (`publish review` → `publish apply --yes`) over unguarded full `--description` overwrites.
- **Explicit confirmation:** destructive and batch-apply commands require **`--yes`** (`archive`, `label delete`, `unlink`, `plan apply`, `publish apply`, and `raw --allow-mutation --yes`).
- **Multi-workspace:** pin `--workspace <slug>` / `LEBOP_WORKSPACE` / `lebop auth switch <slug>` so API calls and `~/.lebop/cache/<workspace>/` never mix orgs.
- **Large text:** default **64 KiB** UTF-8 cap on issue/project/document reads. Tune per-call with `--max-bytes <N>`, export with `--content-file PATH`, or pass `--full-content` only when full wire text is required. Never rewrite from a truncated body.
- **Shared plans:** **one first-applier** until `linear_id` writeback is committed to git — parallel apply without shared ids creates **duplicate Linear issues**.
- **Prefer first-class verbs** over `lebop raw`.

## Depth ladder (go deeper only as needed)

| Level | Use for | Typical verbs |
|-------|---------|---------------|
| **L0** | Orient, auth, catalog | `lebop`, `help`, `auth status`, `whoami`, `teams`, `team view` |
| **L1** | Find + batched read + multi-field write | `list`, `search`, `show`, `set`, `comment`, `new`, `archive`, `link`/`unlink` |
| **L2** | Research + cache/diff + reviewed publish + plans | `workspace explore`→`fetch`, `pull`, `status`, `diff`, `publish review`→`apply`, `plan validate`→`apply` |
| **L3** | Extended PM surface + escape hatch | `projects`, `project`, `initiatives`, `initiative`, `docs`, `doc`, `milestones`, `milestone`, `cycles`, `labels`, `label`, `users`, `history`, `lint`, `raw` |

Do not `pull` for research-only. Do not jump to L3 until L1/L2 cannot answer the goal.

## Object + verb chooser

| Goal | Verb |
|------|------|
| Auth / default team | `auth status\|list\|login\|switch`, `config set-team <ws> <team>`, `whoami` |
| Workspace research | `workspace explore [PATH]` → `workspace fetch <PATH>` |
| Teams / states / users | `teams`, `team view <KEY>`, `users` |
| Filter issues | `list` (slim default; `--fields full` or comma list to project) |
| Free-text search | `search "<query>" [--team K] [--limit N]` |
| Read one or many issues | `show <ID1> [ID2…] [--fields …] [--max-bytes N] [--comments] [--no-relations]` |
| Multi-field / patched update | `set <ID> [--title …] [--priority 0..4] [--estimate N] [--state-id UUID] [--due-date YYYY-MM-DD] [--patch-old … --patch-new …] [--expected-updated-at ISO] [--lint-fix]` |
| Comments | `comment list <ID>`, `comment add <ID> --body "…" [--parent-id UUID] [--lint-fix]` |
| Issue relations | `link <ID> --blocks\|--blocked-by\|--related\|--duplicate <TARGET>`, `unlink <REL-UUID> --yes` |
| Create / archive issue | `new --team <KEY> --title "…" […]`, `archive <ID> --yes` |
| Cache / diff / reviewed batch | `pull <ID…>`, `status`, `diff <ID>`, `publish review`, `publish apply --review-id … --hash … --yes` |
| Declarative project plan | `plan validate <dir>`, `plan apply <dir> --yes`, `publish review --plan <dir>` |
| Projects | `projects`, `project view <UUID>`, `project create --team <KEY> --name "…"`, `project update <UUID> …` |
| Initiatives (read) | `initiatives`, `initiative view <UUID>` |
| Documents | `docs`, `doc view <UUID>`, `doc create --title "…" [--project-id UUID \| --issue ID] [--lint-fix]` |
| Milestones / cycles / labels | `milestones`, `milestone create`, `cycles`, `labels`, `label create`, `label delete <UUID> --yes` |
| Issue audit history | `history <ID> [--since ISO] [--limit N]` |
| Markdown renderer lint | `lint <file> [--fix]` or `lint --text "…" [--fix]` |
| GraphQL escape hatch | `raw '<query>'` (mutations require `--allow-mutation --yes`) |

## Workflows

### Research only

```sh
lebop workspace explore /
lebop workspace explore /projects --team ENG --query "Billing"
lebop workspace fetch /projects/<uuid>
lebop workspace fetch TEAM-101 --max-bytes 16384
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

### Multi-field & surgical CAS write

```sh
# Discover workflow state UUIDs once per team:
lebop team view ENG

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

lebop comment add TEAM-101 --body "Ready for review." --lint-fix
lebop link TEAM-101 --blocks TEAM-102
lebop unlink <relation-uuid> --yes
```

Priority integers: `0` none, `1` urgent, `2` high, `3` medium, `4` low. Do not pass both `--description` and `--patch-old`/`--patch-new` in the same call.

### Pull, diff & reviewed publish

```sh
lebop pull TEAM-101..TEAM-105                     # hydrates ~/.lebop/cache/<ws>/issues/<ID>/
lebop status                                      # checks live updatedAt vs local cache snapshots
lebop diff TEAM-101                               # Myers unified diff: remote vs local description.md
lebop publish review --changes-file staged.json   # Myers diffs + CAS conflicts + lint + review_id/content_hash
lebop publish apply --review-id <id> --hash <sha256> --yes
```

`publish review` saves the reviewed batch under `~/.lebop/publish-reviews/<review_id>.json`. `publish apply` refuses if `content_hash` does not match or `--yes` is omitted.

### Declarative project plan

```text
plans/<name>/
  _project.md      # required: name, team (KEY); optional: linear_id (writeback)
  epic.md          # required: title; optional: slug, state, priority (0..4), estimate, labels, parent, blocks/blocked_by/related, linear_id
  impl.md
```

```sh
lebop plan validate plans/<name>
lebop publish review --plan plans/<name>
lebop plan apply plans/<name> --yes
```

- `plan validate` parses frontmatter, verifies refs, computes Kahn topological parent order, detects cycles, and counts lint warnings.
- `plan apply <dir> --yes` creates/reuses the project, creates issues in topological order (parents before children) with auto-lint, wires `blocks` / `blocked_by` / `related` links, and writes `linear_id` back to markdown frontmatter.
- One plan dir = **one Linear project + issues** — there is no `_initiative.md` plan root. Commit `linear_id` writeback immediately for shared plans.

### Create / archive ad-hoc

```sh
lebop new --team ENG --title "Add usage metering" --project "Billing API v2" --state Backlog --priority 2 --estimate 3 --label type:feature --lint-fix
lebop archive TEAM-101 --yes
```

## Linear renderer quirks (lint)

- Setext H2: always leave a blank line before `---` (text immediately above `---` becomes an H2). (`L006`)
- Table cells starting with `N.` / `-` / `*` break Linear markdown tables. (`L001`/`L002`)
- Check explicitly with `lebop lint <file> --fix` or `lebop lint --text "…" --fix`, or pass `--lint-fix` inline on `set`, `new`, `comment add`, and `doc create`.

## Escape hatch (`raw`)

First-class v0.2.0 verbs cover the core 39 operations. Anything outside that surface — unarchiving issues, creating/attaching initiatives, project/initiative status updates, soft-deleting projects/documents/initiatives, custom fields/views, notifications, or reading agent sessions — is accessible via `lebop raw`:

```sh
lebop raw 'query { viewer { id email } }'
lebop raw 'mutation { issueUnarchive(id: "<uuid>") { success } }' --allow-mutation --yes
```
