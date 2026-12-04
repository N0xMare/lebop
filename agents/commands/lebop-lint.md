---
description: Lint markdown for Linear renderer quirks (CLI)
argument-hint: <file-path | --text "..."> [--fix]
---

**CLI only.** If `lebop` is missing, stop and report.

```sh
lebop lint $ARGUMENTS
```

Pass a file path or `--text "..."`. Add `--fix` to apply safe rewrites (L001/L002/L006) and return remaining diagnostics. To lint every markdown file in a declarative plan directory, run `lebop plan lint <dir> [--fix]`.

Rules catch table-cell list markers and setext H2 (`text` + `---` with no blank line).
