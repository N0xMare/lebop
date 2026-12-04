# Agent integrations for lebop

Agent-facing assets for **lebop v0.2.0** (native Zig `std`-only binary, zero Bun/Node runtime dependencies, plus Cloudflare `LebopWorkspaceDO` WASM runtime) with **100% drop-in `v0.1.1` 103-tool parity** (`compact`: 3, `core`: 17, `full`: 104 MCP tools = all 103 exact `v0.1.1` names + `list_users`, plus CLI-only `notifications`): **skills** (complete vertical playbooks) and **slash commands** (thin CLI entry points). Plain markdown — portable across agent platforms.

## Layout

```text
agents/
├── skills/
│   ├── cli/                          # shell + lebop CLI only
│   │   ├── lebop/SKILL.md            # install name: lebop-cli
│   │   ├── lebop-program/SKILL.md    # install name: lebop-cli-program
│   │   └── lebop-execution/SKILL.md  # install name: lebop-cli-execution
│   └── mcp/                          # lebop MCP tools only
│       ├── lebop/SKILL.md            # install name: lebop-mcp
│       ├── lebop-program/SKILL.md    # install name: lebop-mcp-program
│       └── lebop-execution/SKILL.md  # install name: lebop-mcp-execution
└── commands/                         # CLI slash entry points
    ├── lebop-research.md
    ├── lebop-pull.md
    ├── lebop-push.md
    ├── lebop-publish.md
    └── lebop-lint.md
```

## Six skills (medium × role)

| Install name | Medium | Role |
|--------------|--------|------|
| `lebop-cli` | CLI | Monolith control plane (full 105-op CLI parity incl. `notifications`) |
| `lebop-cli-program` | CLI | Program: research → scope → `plan validate\|lint\|diff\|apply\|pull` → projects, initiatives, updates, docs, milestones, views |
| `lebop-cli-execution` | CLI | Day-loop: `list`/`show`/`set`/`bulk`/`comment`/`relations`/`attachment`/`pull`/`diff`/`push`/`publish`/`archive`/`unarchive` |
| `lebop-mcp` | MCP | Monolith control plane (`compact` 3 / `core` 17 / `full` 104) |
| `lebop-mcp-program` | MCP | Program via tools (`full` or `compact` profile) |
| `lebop-mcp-execution` | MCP | Day-loop via tools (`core`, `full`, or `compact` profile) |

**Rules:**

- Each `SKILL.md` is **self-contained** (no `references/`, no cross-skill links).
- **CLI** skills teach shell `lebop …` only (including transparent `--remote` routing).
- **MCP** skills teach MCP tool names, JSON arguments, and profiles only.
- Boundary: can run shell + `lebop` → CLI skills; host exposes only MCP tools → MCP skills.

Frontmatter `name:` matches the install name. Bodies are plain markdown.

## MCP profiles (v0.2.0)

| Profile | Tools | Use when |
|---------|-------|----------|
| **`compact`** | **3** (`lebop_catalog`, `lebop_schema`, `lebop_call`) | Minimal-context subagents; progressive discovery & typed dispatch over all **104** MCP tools |
| **`core`** (default) | **17** | Day-to-day research, batched reads, multi-field/patch writes, pull, reviewed publish, `raw_graphql` |
| **`full`** | **104** | 100% drop-in `v0.1.1` 103-tool parity + `list_users`: full CRUD for issues/bulk/unarchive, comments, relations, attachments, projects/initiatives + status updates, docs, milestones, cycles, labels, saved views, agent sessions, custom fields, lookups, plans, cache/push/diff/gc, lint, local auth/config |

Local-FS tools (`plan_validate`/`plan_lint`/`plan_apply`/`plan_diff`/`plan_pull`, `push_changes`, `lint_files`, `cache_gc`, `list_workspaces`, `set_default_workspace`, `set_workspace_default_team`) work natively in both CLI and local stdio MCP (`lebop mcp`). On remote Cloudflare `LebopWorkspaceDO` Streamable HTTP MCP (`https://<worker>/mcp` or `?profile=compact`), prefer stateless tools (`lint_text`, `review_linear_changes`, `publish_linear_changes`, `update_issue` + `description_patch`, `plan_validate`/`plan_lint` with `files`, `diff_issue`/`diff_project` with inline text) over local-disk `dir`/`paths` tools. Add `--read-only` (stdio) or `X-Lebop-Mode: read_only` (HTTP) for read-only agents.

## Per-agent installation

### Claude Code

From a checkout that remains on disk:

```sh
./bin/install-claude
```

Symlinks each skill directory into `~/.claude/skills/<install-name>/` and each `agents/commands/lebop-*.md` into `~/.claude/commands/`. Re-run after `git pull`.

The release binary installer does **not** install these assets. CLI and MCP work without them; install assets when you want skills / slash commands.

### Antigravity (`~/.gemini/config/mcp_config.json`)

Register local stdio, remote Cloudflare Streamable HTTP, or both (point your agent at the matching `agents/skills/mcp/*/SKILL.md` or `agents/skills/cli/*/SKILL.md` file):

```json
{
  "mcpServers": {
    "lebop-local": {
      "command": "/Users/you/.local/bin/lebop",
      "args": ["mcp", "--profile", "core"],
      "env": {
        "LEBOP_WORKSPACE": "your-org-url-key"
      }
    },
    "lebop-cf": {
      "url": "https://your-lebop-worker.workers.dev/mcp?profile=compact",
      "headers": {
        "Authorization": "Bearer <LEBOP_REMOTE_TOKEN>",
        "X-Lebop-Workspace": "your-org-url-key"
      }
    }
  }
}
```

Use `"--profile", "compact"` (or `?profile=compact`) for minimal-context subagents, or `"--profile", "full"` (or `?profile=full`) when all 104 tools should be directly listed.

### Other agents (Claude Desktop, Cursor, custom MCP hosts)

Load **one** skill matching the medium + role of the task (do not stack all six by default).

Local stdio MCP host config:

```json
{
  "mcpServers": {
    "lebop": {
      "command": "/Users/you/.local/bin/lebop",
      "args": ["mcp", "--profile", "core"],
      "env": {
        "LEBOP_WORKSPACE": "your-org-url-key"
      }
    }
  }
}
```

To proxy a stdio-only MCP host through a remote Cloudflare `LebopWorkspaceDO`, pass `--remote`:

```json
{
  "mcpServers": {
    "lebop": {
      "command": "/Users/you/.local/bin/lebop",
      "args": ["mcp", "--profile", "compact", "--remote", "https://your-lebop-worker.workers.dev/mcp"],
      "env": {
        "LEBOP_REMOTE_TOKEN": "your-remote-token",
        "LEBOP_WORKSPACE": "your-org-url-key"
      }
    }
  }
}
```

Pin `LEBOP_WORKSPACE` so multi-workspace agents always hit the intended Linear org.
