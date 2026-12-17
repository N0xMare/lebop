---
description: Lint markdown for Linear renderer quirks (CLI)
argument-hint: <file-path | --files <paths...> | --text "..."> [--fix]
---

**CLI only.** If `lebop` is missing, stop and report.

```sh
lebop lint $ARGUMENTS
```

Pass a single file path, `--files <paths...>`, or `--text "..."`. With `--fix`, single-file (`lebop lint <file> --fix`) and `--text` print `fixed_content` (L001/L002/L006) plus remaining diagnostics to stdout, whereas `--files <paths...> --fix` rewrites files in place. To lint and fix every markdown file in a declarative plan directory in place, run `lebop plan lint <dir> [--fix]`.

Rules catch table-cell list markers and setext H2 (`text` + `---` with no blank line).
