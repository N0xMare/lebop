---
description: Preview then push locally modified ~/.lebop cache descriptions to Linear with CAS stale guard (CLI)
argument-hint: [ID...] [--dry-run] [--lint-fix]
---

**CLI only.** If `lebop` is missing, stop and report.

Inspect cache freshness and unified Myers diffs first:

```sh
lebop status
lebop diff <ID>
```

**Dry-run** (preview modified issues without mutating Linear):

```sh
lebop push --dry-run $ARGUMENTS
```

**Push** (checks remote `updatedAt` CAS per issue before writing; add `--lint-fix` to auto-repair Linear renderer quirks):

```sh
lebop push $ARGUMENTS
```

- If a remote issue changed since `pull`, `push` refuses with a CAS conflict. Re-pull and merge rather than overriding; `--force --yes` bypasses the stale guard and must only be used after inspecting diffs and confirming explicitly.
- For single-turn surgical edits without local cache files, use `lebop set <ID> --patch-old "..." --patch-new "..." --expected-updated-at <iso> --lint-fix`. For hash-locked structured batches, use `/lebop-publish`.
