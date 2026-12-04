# Agent integrations for lebop

Agent-facing assets for **lebop v0.2.0** (native Zig `std`-only binary, zero Bun/Node runtime dependencies, plus Cloudflare `LebopWorkspaceDO` WASM runtime): **skills** (complete vertical playbooks) and **slash commands** (thin CLI entry points). Plain markdown — portable across agent platforms.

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
| `lebop-cli` | CLI | Monolith control plane |
| `lebop-cli-program` | CLI | Program: research → scope → plan validate/apply → PM entities |
| `lebop-cli-execution` | CLI | Day-loop: list/show/set/comment/link/pull/diff/publish/archive |
| `lebop-mcp` | MCP | Monolith control plane (`compact` / `core` / `full`) |
| `lebop-mcp-program` | MCP | Program via tools (`full` or `compact` profile) |
| `lebop-mcp-execution` | MCP | Day-loop via tools (`core` or `compact` profile) |

**Rules:**

- Each `SKILL.md` is **self-contained** (no `references/`, no cross-skill links).
- **CLI** skills teach shell `lebop …` only (including transparent `--remote` routing).
- **MCP** skills teach MCP tool names, JSON arguments, and profiles only.
- Boundary: can run shell + `lebop` → CLI skills; host exposes only MCP tools → MCP skills.

Frontmatter `name:` matches the install name. Bodies are plain markdown.

## MCP profiles (v0.2.0)

| Profile | Tools | Use when |
|---------|-------|----------|
| **`compact`** | **3** (`lebop_catalog`, `lebop_schema`, `lebop_call`) | Minimal-context subagents; progressive discovery over all 39 operations |
| **`core`** (default) | **17** | Day-to-day research, batched reads, multi-field/patch writes, pull, reviewed publish, `raw_graphql` |
| **`full`** | **39** | Direct access to teams, users, cycles, labels, milestones, documents, initiatives, relations, projects, plan validation, lint |

The same tools work identically over local stdio (`lebop mcp`) and remote Cloudflare `LebopWorkspaceDO` Streamable HTTP (`https://<worker>/mcp` or `?profile=compact`). Add `--read-only` (stdio) or `X-Lebop-Mode: read_only` (HTTP) for read-only agents.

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

Use `"--profile", "compact"` (or `?profile=compact`) for minimal-context subagents, or `"--profile", "full"` (or `?profile=full`) when program/PM tools should be directly listed.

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
