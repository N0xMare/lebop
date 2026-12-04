---
name: lebop-cli-execution
description: "CLI issue day-loop for Linear using lebop v0.2.0: list/search/batched show, multi-field/patch set with CAS and lint-fix, comments, link/unlink, pull/status/diff/reviewed publish, archive. Shell + lebop CLI only. Queue execution — not program-scale planning. Personal API key only."
---

# lebop-cli-execution

**One role (CLI):** execute on assigned or targeted Linear issues — queue triage, batched reads, multi-field and surgical CAS edits, comments, relations, diff/publish, and archive — using **lebop v0.2.0 CLI** (native `std`-only Zig binary, zero Bun/Node runtime deps).

Self-contained. **lebop CLI** only (shell). Machine/TOON output is default (`schema_version: 2`). Optional `--remote <url>` / `LEBOP_REMOTE_URL` routes all identical CLI verbs transparently through a Cloudflare `LebopWorkspaceDO`. If `lebop` is missing from PATH, stop and report. Do not use non-CLI tool names here. For multi-project greenfield scoping, use a program-oriented CLI workflow (plan + projects), not this day-loop.

## Kernel (always)

- **Confirmation:** `archive`, `unlink`, `publish apply`, and `raw --allow-mutation` require **`--yes`**.
- **Relations on `show`:** included by default; pass `--no-relations` to omit them, `--comments` to include comments.
- **Multi-workspace:** pin `--workspace <slug>` / `LEBOP_WORKSPACE` / `lebop auth switch <slug>` so API calls and `~/.lebop/cache/<workspace>/` target the right org.
- **Large bodies:** default **64 KiB** UTF-8 cap on `show`; use `--max-bytes <N>` to tune, `--content-file PATH` (writes host FS; never through a symlink) to export full markdown, or `--full-content` only when full wire body is needed. Never rewrite from truncated text.
- **CAS protection:** pass `--expected-updated-at <ISO>` with `--patch-old` / `--patch-new` and `--lint-fix` on `set`, or use `publish review` → `publish apply --yes` for reviewed batches. Full `--description` without `--expected-updated-at` is last-write-wins.

## When to use

- Inspect your queue or filter team/project issues
- Update title, workflow state, priority, estimate, due date, or patch a description in one turn
- Comment, inspect history, link/unlink issue relations
- Pull, diff against remote, and apply reviewed batch changes
- Create or archive individual ad-hoc issues

## Day loop

```text
1. Discover queue  → whoami / list / search / batched show / history
2. Point & patch   → multi-field set (+ --patch-old/--patch-new + CAS + --lint-fix) / comment / link
3. Diff & publish  → pull → status / diff → publish review → publish apply --yes
4. Close out       → archive <ID> --yes when appropriate
```

## 1. Discover queue

```sh
lebop whoami                                                 # viewer email/name + active org
lebop list --team ENG --assignee you@company.com --state-type started
lebop list --team ENG --project "Billing API v2" --label type:feature --fields identifier,title,state,priority
lebop list --team ENG --unassigned --priority 1 --limit 20
lebop search "metering" --team ENG --limit 15
lebop show TEAM-101 TEAM-102 TEAM-103 --fields identifier,title,state,priority --max-bytes 8192
lebop show TEAM-101 --comments --content-file ./issue.md
lebop history TEAM-101 --limit 20
```

- `list` is slim by default; pass `--fields full` or a comma-separated projection (`identifier,title,state,priority`).
- `--assignee` matches exact email (if `@` present) or display name — check `lebop whoami` first if unsure.
- Follow `next[]` / `next_cursor` / `has_more`.
- **Do not `pull` solely to read** — batched `show` is faster and touches no cache files.

## 2. Multi-field & surgical CAS mutations

Discover workflow state UUIDs once per team with `lebop team view <TEAM>`.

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

# Comments & relations:
lebop comment list TEAM-101
lebop comment add TEAM-101 --body "LGTM — ready to ship." --lint-fix
lebop link TEAM-101 --blocks TEAM-102
lebop link TEAM-101 --blocked-by TEAM-100
lebop link TEAM-101 --related TEAM-103
lebop unlink <relation-uuid> --yes
```

- Priority integers: `0` none, `1` urgent, `2` high, `3` medium, `4` low.
- `--patch-old` / `--patch-new` cannot be combined with full `--description` in the same call.
- `link` kinds: `--blocks`, `--blocked-by`, `--related`, `--duplicate` (duplicate may cancel as Duplicate in Linear; Linear stores one relation record per issue pair).

## 3. Pull, diff & reviewed batch publish

```sh
lebop pull TEAM-101..TEAM-105                     # hydrates ~/.lebop/cache/<ws>/issues/<ID>/ (description.md + metadata.json)
lebop status                                      # compares local cache snapshots against live Linear updatedAt
lebop diff TEAM-101                               # Myers unified diff: remote vs local description.md
lebop publish review --changes-file changes.json  # Myers diffs + CAS conflicts + lint + review_id & content_hash
lebop publish apply --review-id <id> --hash <sha256> --yes
```

| Rule | Detail |
|------|--------|
| Local cache layout | `~/.lebop/cache/<workspace>/issues/<ID>/description.md` and `metadata.json` |
| Staged changes format | JSON array of `{op: "update"\|"create"\|"comment"\|"archive", identifier?, …, expected_updated_at?}` |
| Integrity & CAS guard | `publish apply` verifies `review_id` + SHA-256 `content_hash` + `--yes`; re-run `publish review` if inputs changed |
| Stale remote | `status` and `publish review` flag `updatedAt` conflicts before mutating |

## 4. Create / archive (ad-hoc)

```sh
lebop new --team ENG --title "Fix webhook timeout" --project "Billing API v2" --state Backlog --priority 2 --estimate 2 --label bug --lint-fix
lebop archive TEAM-101 --yes
```

Prefer plan directories (`plan validate` / `plan apply --yes`) when creating a whole project graph, not repeated `new`. If you ever need to unarchive an issue or run a mutation outside the 39 first-class verbs, use `lebop raw '<mutation>' --allow-mutation --yes`.

## Renderer quirks (when editing markdown)

- Blank line before `---` (text directly above `---` becomes a setext H2). (`L006`)
- Table cells must not start with `N.` / `-` / `*`. (`L001`/`L002`)
- Check explicitly with `lebop lint <file> --fix` or `lebop lint --text "…" --fix`, or pass `--lint-fix` inline on `set`, `new`, and `comment add`.

## Anti-patterns

- Pulling a whole range just to update one field (`set` does it in 1 turn)
- Full `--description` overwrite when `--patch-old`/`--patch-new` + `--expected-updated-at` suffices
- Rewriting from truncated `show` output
- Inventing non-existent CLI verbs instead of checking `lebop help` or using `raw`
- Guessing workflow `state_id` UUIDs instead of reading `lebop team view <TEAM>`

## Done checklist

- [ ] Target issue(s) verified (`list` / `show` evidence)
- [ ] Multi-field `set` (with `--patch-old`/`--patch-new`, `--expected-updated-at`, `--lint-fix`) or reviewed `publish` used appropriately
- [ ] Output summarized with Linear identifiers (`TEAM-###`)
