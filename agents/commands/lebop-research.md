---
description: Explore and fetch Linear workspace context (CLI)
argument-hint: <path> [--team KEY] [--query "..."] [--limit N]
---

**CLI only.** Machine output is default (`schema_version: 2`, TOON/JSON). If `lebop` is missing from PATH, stop and report.

1. Parse `$ARGUMENTS` into flags vs search text.
2. Explore collections: `lebop workspace explore /` or `lebop workspace explore /issues --team KEY --query "..." --limit 20`.
3. Fetch concrete items: `lebop workspace fetch /issues/<ID>` (or `/projects/<uuid>`, `/documents/<uuid>`), optionally adding `--max-bytes N` or `--full-content`.
4. Follow `next` cursors only as needed. Do not `pull` when read-only discovery suffices.
