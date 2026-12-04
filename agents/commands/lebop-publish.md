---
description: Review then apply structured change-set updates via hash-locked publish workflow (CLI)
argument-hint: review --changes-file <file.json> | apply --review-id <id> --hash <hash> --yes
---

**CLI only.** If `lebop` is missing, stop and report.

**Review** (validate + lint + compute `review_id` and `content_hash`):

```sh
lebop publish review --changes-file <changes.json>
```

**Apply** only the exact reviewed hash:

```sh
lebop publish apply --review-id <review_id> --hash <content_hash> --yes
```

Apply refuses with `cas_error` if the reviewed `content_hash` does not match. For declarative markdown plan directories (`_project.md` + `*.md`), use `lebop plan validate <dir>` → `lebop plan lint <dir> --fix` → `lebop plan apply <dir> --dry-run` → `lebop plan apply <dir> --yes` (with `lebop plan diff <dir>` and `lebop plan pull <dir> --yes` to sync drift).
