---
description: Pull Linear issues or a whole project into local ~/.lebop cache for inspection, diffing, and push (CLI)
argument-hint: <ID...> | --project <project-uuid>
---

**CLI only.** If `lebop` is missing, stop and report.

```sh
lebop pull $ARGUMENTS
```

Pulls one or more issue identifiers (`TEAM-101 TEAM-102` or range `TEAM-101..TEAM-105`), or `--project <project-uuid>` for an entire project and its issues, into `~/.lebop/cache/<workspace>/`.

Inspect local modifications with `lebop status` and unified Myers diffs against live remote with `lebop diff <ID>` (or `lebop diff --project <project-uuid>`), then apply changes via `/lebop-push` (`lebop push --dry-run` → `lebop push`), `lebop set <ID> ...`, or `/lebop-publish`. Prune old clean cache entries with `lebop cache gc --dry-run`.
