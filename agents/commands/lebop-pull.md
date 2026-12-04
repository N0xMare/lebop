---
description: Pull Linear issues into local ~/.lebop cache for inspection and diffing (CLI)
argument-hint: <ID...>
---

**CLI only.** If `lebop` is missing, stop and report.

```sh
lebop pull $ARGUMENTS
```

Pulls one or more issue identifiers (`TEAM-101 TEAM-102`) into `~/.lebop/cache/<workspace>/issues/<ID>/description.md`.

Inspect local modifications with `lebop status` and unified Myers diffs against live remote with `lebop diff <ID>`, then apply updates via `lebop set <ID> ...` or `/lebop-publish`.
