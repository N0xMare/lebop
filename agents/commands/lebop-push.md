---
description: Inspect local cache status/diff and publish reviewed updates to Linear (CLI)
argument-hint: [ISSUE-ID]
---

**CLI only.** If `lebop` is missing, stop and report.

```sh
lebop status
lebop diff $ARGUMENTS
```

Then either:
- Patch a single issue with optimistic CAS + inline lint-fix:
  `lebop set <ID> --patch-old "..." --patch-new "..." --expected-updated-at <iso> --lint-fix`
- Or run a hash-locked batch publish:
  `lebop publish review --changes-file <changes.json>` → `lebop publish apply --review-id <id> --hash <hash> --yes`
