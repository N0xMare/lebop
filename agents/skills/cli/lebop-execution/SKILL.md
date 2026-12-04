---
name: lebop-cli-execution
description: "CLI issue day-loop for Linear using lebop v0.2.0: notifications, list/search/views/batched show, multi-field/patch set with CAS and lint-fix, bulk updates, comments CRUD, relations, attachments, custom fields, agent sessions, pull/status/diff/push/cache gc/reviewed publish, archive/unarchive. Shell + lebop CLI only. Queue execution — not program-scale planning. Personal API key only."
---

# lebop-cli-execution

**One role (CLI):** execute on assigned or targeted Linear issues — inbox triage, queue discovery, batched reads, multi-field/surgical CAS/bulk edits, comments, relations, attachments, custom fields, pull/diff/push/publish, and archive/unarchive — using **lebop v0.2.0 CLI** (native `std`-only Zig binary, zero Bun/Node runtime deps).

Self-contained. **lebop CLI** only (shell). Machine/TOON output is default (`schema_version: 2`). Optional `--remote <url>` / `LEBOP_REMOTE_URL` routes API verbs transparently through a Cloudflare `LebopWorkspaceDO` (local cache verbs `pull`/`status`/`diff`/`push`/`cache gc` operate on the host filesystem). If `lebop` is missing from PATH, stop and report. Do not use non-CLI tool names here. For multi-project greenfield scoping, use a program-oriented CLI workflow (plan + projects + initiatives), not this day-loop.

## Kernel (always)

- **Confirmation:** `archive`, `unarchive`, `comment delete`, `unlink`, `attachment delete`, `push --force`, `publish apply`, and `raw --allow-mutation` require **`--yes`**.
- **Relations on `show`:** included by default; pass `--no-relations` to omit them, `--comments` to include comments.
- **Multi-workspace:** pin `--workspace <slug>` / `LEBOP_WORKSPACE` / `lebop auth switch <slug>` so API calls and `~/.lebop/cache/<workspace>/` target the right org.
- **Large bodies:** default **64 KiB** UTF-8 cap on `show`; use `--max-bytes <N>` to tune, `--content-file PATH` (writes host FS; never through a symlink) to export full markdown, or `--full-content` only when full wire body is needed. Never rewrite from truncated text.
- **CAS protection:** pass `--expected-updated-at <ISO>` with `--patch-old` / `--patch-new` and `--lint-fix` on `set`, preview and push cached edits with stale-guarded `push --dry-run` → `push` (checks remote `updatedAt`), or use `publish review` → `publish apply --yes` for hash-locked batches. Full `--description` without `--expected-updated-at` is last-write-wins.

## When to use

- Triage inbox notifications or inspect your queue / saved views / team issues
- Update title, workflow state, priority, estimate, due date, patch descriptions, or bulk-update up to 50 issues
- Manage comments, relations, URL attachments, custom fields, history, and agent sessions
- Pull issues/projects to local cache, diff against remote, push with CAS stale guard, prune cache, or apply hash-locked batches
- Create, archive, or unarchive individual ad-hoc issues

## Day loop

```text
1. Discover queue  → whoami / notifications / list / search / view issues / batched show / history / agent-session
2. Point & bulk    → multi-field set (+ --patch-old/--patch-new + CAS + --lint-fix) / bulk / comment / relations / attachment / custom-field
3. Diff & push     → pull → status / diff → push --dry-run → push (or publish review → publish apply --yes) / cache gc
4. Close out       → archive <ID> --yes / unarchive <ID> --yes when appropriate
```

## 1. Discover queue

```sh
lebop whoami                                                 # viewer email/name + active org
lebop auth whoami                                            # force fresh viewer + org check
lebop notifications --limit 25                               # Linear inbox notifications
lebop list --team ENG --assignee you@company.com --state-type started
lebop list --team ENG --project "Billing API v2" --label type:feature --fields identifier,title,state,priority
lebop list --team ENG --unassigned --priority 1 --limit 20
lebop search "metering" --team ENG --limit 15
lebop view list                                              # saved custom views
lebop view issues <view-uuid>                                # materialize issues matching a saved view
lebop show TEAM-101 TEAM-102 TEAM-103 --fields identifier,title,state,priority --max-bytes 8192
lebop show TEAM-101 --comments --content-file ./issue.md
lebop history TEAM-101 --limit 20
lebop agent-session list --limit 10                          # inspect recorded Linear agent sessions
lebop agent-session view <session-uuid>
```

- `list` is slim by default; pass `--fields full` or a comma-separated projection (`identifier,title,state,priority`).
- `--assignee` matches exact email (if `@` present) or display name — check `lebop whoami` or `lebop lookup user <email>` if unsure.
- Follow `next[]` / `next_cursor` / `has_more`.
- **Do not `pull` solely to read** — batched `show` is faster and touches no cache files.

## 2. Multi-field, surgical CAS & bulk mutations

Discover workflow state UUIDs once per team with `lebop states <TEAM>` (or resolve one directly with `lebop lookup state <TEAM> "<Name>"`; `lebop members <TEAM>` and `lebop lookup label "<Name>" --team <TEAM>` resolve members/labels).

```sh
# Multi-field update + surgical description patch + CAS guard + auto-lint in 1 mutation:
lebop set TEAM-101 \
  --title "Meter API usage per tenant" \
  --state-id <state-uuid> \
  --priority 2 \
  --estimate 3 \
  --due-date 2026-09-01 \
  --patch-old "- [ ] Draft spec" \
  --patch-new "- [x] Draft spec" \
  --expected-updated-at 2026-08-01T12:00:00.000Z \
  --lint-fix

# Uniform bulk update across up to 50 issues in one mutation:
lebop bulk TEAM-101 TEAM-102 TEAM-103 --state-id <state-uuid> --priority 2 --assignee-id <user-uuid>

# Comments:
lebop comment list TEAM-101
lebop comment add TEAM-101 --body "LGTM — ready to ship." --lint-fix
lebop comment update <comment-uuid> --body "Clarified rollout plan." --lint-fix
lebop comment delete <comment-uuid> --yes

# Relations:
lebop relations TEAM-101
lebop link TEAM-101 --blocks TEAM-102
lebop link TEAM-101 --blocked-by TEAM-100
lebop link TEAM-101 --related TEAM-103
lebop relations update <relation-uuid> --type related
lebop unlink <relation-uuid> --yes

# Attachments & custom fields:
lebop attachment list TEAM-101
lebop attachment link TEAM-101 --url "https://example.com/pr/42" --title "PR #42"
lebop attachment update <attachment-uuid> --title "PR #42 (merged)" --subtitle "main"
lebop attachment delete <attachment-uuid> --yes
lebop custom-field list
lebop custom-field get TEAM-101
lebop custom-field set TEAM-101 "<field>" "<value>"
```

- Priority integers: `0` none, `1` urgent, `2` high, `3` medium, `4` low.
- `--patch-old` / `--patch-new` cannot be combined with full `--description` in the same call.
- `link` kinds: `--blocks`, `--blocked-by`, `--related`, `--duplicate` (duplicate may cancel as Duplicate in Linear; Linear stores one relation record per issue pair).

## 3. Pull, diff, push & reviewed batch publish

```sh
lebop pull TEAM-101..TEAM-105                     # hydrates ~/.lebop/cache/<ws>/issues/<ID>/ (description.md + metadata.json)
lebop pull --project <project-uuid>               # hydrates a project + all its issues into cache
lebop status                                      # compares local cache snapshots against live Linear updatedAt
lebop diff TEAM-101                               # Myers unified diff: remote vs local description.md
lebop diff --project <project-uuid>               # Myers unified diff: remote vs local project content
lebop push --dry-run                              # preview modified cached descriptions without mutating Linear
lebop push TEAM-101 --lint-fix                    # CAS-guarded push (checks remote updatedAt before writing)
lebop cache gc --max-age-days 30 --dry-run        # preview pruning clean cache entries older than 30 days

# Or hash-locked structured batch publish:
lebop publish review --changes-file changes.json  # Myers diffs + CAS conflicts + lint + review_id & content_hash
lebop publish apply --review-id <id> --hash <sha256> --yes
```

| Rule | Detail |
|------|--------|
| Local cache layout | `~/.lebop/cache/<workspace>/issues/<ID>/description.md` and `metadata.json` |
| Stale-guarded `push` | Always run `push --dry-run` first; `push` checks remote `updatedAt` CAS per issue (`--force --yes` bypasses only when explicitly confirmed) |
| Staged changes format | JSON array of `{op: "update"\|"create"\|"comment"\|"archive", identifier?, …, expected_updated_at?}` |
| Integrity & CAS guard | `publish apply` verifies `review_id` + SHA-256 `content_hash` + `--yes`; re-run `publish review` if inputs changed |
| Stale remote | `status`, `push`, and `publish review` flag `updatedAt` conflicts before mutating |

## 4. Create / archive / unarchive (ad-hoc)

```sh
lebop new --team ENG --title "Fix webhook timeout" --project "Billing API v2" --state Backlog --priority 2 --estimate 2 --label bug --lint-fix
lebop archive TEAM-101 --yes
lebop unarchive TEAM-101 --yes
```

Prefer plan directories (`plan validate` / `plan lint --fix` / `plan apply --dry-run` → `plan apply --yes`) when creating a whole project graph, not repeated `new`. Reserve `lebop raw '<doc>'` (`--allow-mutation --yes` for mutations) strictly for niche Linear GraphQL fields outside the standard verbs.

## Renderer quirks (when editing markdown)

- Blank line before `---` (text directly above `---` becomes a setext H2). (`L006`)
- Table cells must not start with `N.` / `-` / `*`. (`L001`/`L002`)
- Check explicitly with `lebop lint <file> --fix` or `lebop lint --text "…" --fix`, or pass `--lint-fix` inline on `set`, `new`, `push`, and `comment add|update`.

## Anti-patterns

- Pulling a whole range just to update one field (`set` or `bulk` does it in 1 turn)
- Full `--description` overwrite when `--patch-old`/`--patch-new` + `--expected-updated-at` suffices
- Skipping `push --dry-run` or passing `push --force --yes` without inspecting `diff`
- Rewriting from truncated `show` output
- Inventing non-existent CLI verbs instead of checking `lebop help`
- Guessing workflow `state_id` UUIDs instead of reading `lebop states <TEAM>` or `lebop lookup state <TEAM> "<Name>"`

## Done checklist

- [ ] Target issue(s) verified (`list` / `show` evidence)
- [ ] Multi-field `set` (with `--patch-old`/`--patch-new`, `--expected-updated-at`, `--lint-fix`), `bulk`, stale-guarded `push`, or reviewed `publish` used appropriately
- [ ] Output summarized with Linear identifiers (`TEAM-###`)
