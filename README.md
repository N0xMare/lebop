# lebop

[![ci](https://github.com/N0xMare/lebop/actions/workflows/ci.yml/badge.svg)](https://github.com/N0xMare/lebop/actions/workflows/ci.yml)
[![release](https://img.shields.io/github/v/release/N0xMare/lebop?include_prereleases&sort=semver)](https://github.com/N0xMare/lebop/releases/latest)
[![license: MIT](https://img.shields.io/badge/license-MIT-blue.svg)](LICENSE)
[![zig](https://img.shields.io/badge/zig-0.17.1-f7a41d)](https://ziglang.org)

**Agentic Linear control plane — zero-dependency Zig core, native CLI + MCP server, and embeddable Cloudflare Durable Object Wasm module.**

One `std`-only Zig Sans-IO core compiles to:

1. **`lebop`** — a single **~887 KiB** static native binary on macOS arm64 (**~887 KiB–1.03 MiB** across macOS & Linux static PIE targets; ~2.3 ms cold start, ~2.0 MiB RSS) serving both the agent-first CLI and Dual-Era stdio MCP server (**108 registered ops**: `compact` 3 / `core` 17 / `full` 104 domain MCP tools = **100% drop-in `v0.1.1` 103-tool parity** + `list_users`, plus CLI-only `notifications`), plus embeddable Zig modules (`lebop_core` Sans-IO / `lebop` native `Client`), with optional `--remote <url>` routing to Cloudflare.
2. **`lebop.wasm`** — a **~298 KiB** raw / **~113 KiB** gzip (`wasm-opt -Oz`, 256 KiB initial linear memory, 9-symbol ABI with 4-slot arena pool and zero-escape raw-body fast paths) `wasm32-freestanding` module embedded in [`cloudflare/`](cloudflare/) (`LebopWorkspaceDO`) for Dual-Era Streamable HTTP MCP, Linear webhooks, hot DO SQLite mirror, atomic issue leases, and global rate-limit governance.

Auth uses a Linear **Personal API Key** (Settings → API in Linear). Machine output (`schema_version: 2`, TOON default for tabular payloads / compact JSON for flat payloads) is the default for agents.

**Architecture & references:**
- [`docs/v2-architecture.md`](docs/v2-architecture.md) — pure-Zig Sans-IO core, 9-symbol Wasm ABI, and `LebopWorkspaceDO` design
- [`cloudflare/README.md`](cloudflare/README.md) — Cloudflare Worker & Durable Object deployment, Streamable HTTP MCP, webhooks, and tests
- [`agents/README.md`](agents/README.md) — isolated CLI and MCP agent skills + slash commands
- [`docs/spec.md`](docs/spec.md) — product contract, Linear API conventions, and lint rules

---

## Quick start

### Prebuilt native binary (macOS / Linux, arm64 / x64)

```sh
curl -fsSL https://raw.githubusercontent.com/N0xMare/lebop/main/scripts/install.sh | bash
```

Installs a single static binary (SHA-256 verified) to `~/.local/bin/lebop` (or `/usr/local/bin/lebop`). Override with `LEBOP_INSTALL_DIR=...` or pin `LEBOP_VERSION=v0.2.2`.

### Build from source (Zig 0.17.1, zero external Zig dependencies)

```sh
git clone https://github.com/N0xMare/lebop && cd lebop
zig build -Doptimize=small
install -m 0755 zig-out/bin/lebop ~/.local/bin/lebop
```

### Authenticate & try it

```sh
# Store a Linear Personal API Key in ~/.lebop/auth.json (mode 0600, verified via viewer query):
lebop auth login --token-env LINEAR_API_KEY
# or pass directly:
lebop auth login --token lin_api_...

# Inspect auth & default workspace (never prints tokens):
lebop auth status

# Try it:
lebop teams
lebop list --team ENG --limit 10
lebop show ENG-101 --fields identifier,title,state,priority
```

Multi-workspace isolation: pass `--workspace <slug>` or `LEBOP_WORKSPACE=<slug>` (or `lebop auth switch <slug>`). Local cache (`~/.lebop/cache/<workspace>/issues/<ID>/`) is workspace-scoped, while `~/.lebop/publish-reviews/` stores global review snapshots by `review_id`.

---

## Mental model & core commands

Examples below use a fictional team key **`TEAM`** and issue IDs like **`TEAM-101`**. Run `lebop help` or `lebop <cmd> --help` for comptime-generated schema help.

### Discover & read

```sh
lebop workspace explore /
lebop workspace explore /projects --team TEAM --query "Billing"
lebop workspace fetch /issues/TEAM-101
lebop teams
lebop team TEAM
lebop projects --team TEAM --limit 20
lebop list --team TEAM --state "In Progress" --limit 20
lebop search "metering" --limit 10
lebop show TEAM-101 TEAM-102 --fields identifier,title,state,priority
lebop show TEAM-101 --max-bytes 16384
lebop show TEAM-101 --format json          # compact JSON instead of auto/TOON
lebop show TEAM-101 --human                # indented pretty output for humans
```

- **Agent-default output** is machine format (`schema_version: 2`): `auto` emits dense TOON for tabular payloads and compact JSON for flat payloads. Override with `--format toon|json|pretty` or `LEBOP_MACHINE_FORMAT=json`.
- **Content policy**: descriptions default to a 64 KiB UTF-8 cap; override per call with `--max-bytes N` or `--full-content`.

### Create, update & surgical patching

```sh
# Create an issue (priority: 0 none .. 1 urgent, 2 high, 3 medium, 4 low):
lebop new --team TEAM --title "Add usage metering" --priority 2 --state Backlog \
          --description "Meter request volume per tenant." --lint-fix

# Fast single-call multi-field update (1 mutation):
lebop set TEAM-101 --title "Add usage metering v2" --priority 1 --estimate 3 --state-id <state-uuid>

# Surgical search/replace on a long description (optional CAS guard + inline lint-fix):
lebop set TEAM-101 --patch-old "v1 draft" --patch-new "v2 spec" \
          --expected-updated-at 2026-12-04T12:00:00.000Z --lint-fix

# Comments, relations, archive:
lebop comment add TEAM-101 --body "LGTM"
lebop comment list TEAM-101
lebop link TEAM-101 --blocks TEAM-102
lebop archive TEAM-101 --yes
```

### Pull, diff, lint, plan & reviewed publish

```sh
# Pull issues into ~/.lebop/cache/<workspace>/issues/<ID>/:
lebop pull TEAM-101 TEAM-102
lebop pull --project <project-uuid>
lebop status
lebop diff TEAM-101                         # Myers unified diff: local cache vs live remote
lebop push --dry-run                        # preview stale-guarded cache push
lebop push                                  # push modified cache entries (updatedAt CAS; --force --yes to bypass)
lebop cache gc --dry-run                    # prune clean stale cache entries

# Linear renderer markdown lint (CLI/MCP runs L001-L006; R001/R002 repo hooks live in lebop_core):
lebop lint path/to/doc.md --fix             # prints fixed_content (L001/L002/L006) + post-fix diagnostics to stdout
lebop lint --files path/to/doc.md --fix     # rewrites files in place + returns post-fix diagnostics

# Declarative project + issue directory plan:
lebop plan validate plans/billing-api-v2
lebop plan lint plans/billing-api-v2 --fix
lebop plan apply plans/billing-api-v2 --dry-run
lebop plan apply plans/billing-api-v2 --yes # creates project + topo-sorted issues + relations; writes linear_id back
lebop plan diff plans/billing-api-v2
lebop plan pull plans/billing-api-v2 --yes

# Two-step hash-locked batch publish (for structured change sets):
lebop publish review --changes-file changes.json
lebop publish apply --review-id <id> --hash <content_hash> --yes
```

### Extended domains & raw GraphQL escape hatch

```sh
lebop whoami
lebop users --limit 20
lebop states --team TEAM
lebop members TEAM
lebop lookup state TEAM "In Progress"
lebop cycles --team TEAM
lebop labels --team TEAM
lebop milestones --project-id <project-id>
lebop docs --limit 20
lebop initiatives --limit 20
lebop project-update list --project-id <project-id>
lebop initiative-update list --initiative-id <initiative-id>
lebop view list
lebop attachment list TEAM-101
lebop agent-session list
lebop notifications
lebop history TEAM-101

# Raw GraphQL (mutations require --allow-mutation --yes):
lebop raw 'query { viewer { id email } }'
```

---

## MCP server (Dual-Era native stdio & Cloudflare Streamable HTTP)

`lebop` implements **Dual-Era MCP** across native stdio and Cloudflare Streamable HTTP — full stateless **`2026-07-28`** tools-only support (`server/discover`, `resultType`, `ttlMs`/`cacheScope`, `-32022`, SEP-2243 HTTP headers with `-32020`, `404` on unknown methods) with complete backward compatibility for **`2025-11-25`**, `2025-06-18`, `2025-03-26`, and `2024-11-05`.

All **108 registered ops** expose **100% drop-in `v0.1.1` MCP tool parity** (**104** full domain MCP tools = 103/103 exact `v0.1.1` names + `list_users`, **3** compact meta-tools, plus CLI-only `notifications`) across three progressive profiles:

| Profile | Tools | Best for |
| :--- | :---: | :--- |
| `compact` | **3** (`lebop_catalog`, `lebop_schema`, `lebop_call`) | Token-tight multi-tool agents (~300 tokens base prompt; invokes all 104 domain tools) |
| `core` *(default)* | **17** | Coding/planning day-loop (workspace explore/fetch, issues, comments, projects, search, history, pull/cache/publish, raw GraphQL) |
| `full` | **104** | Complete surface (103/103 `v0.1.1` tools + `list_users`: full CRUD on issues, comments, relations, attachments, projects/updates, initiatives/updates, docs, milestones, cycles, labels, views, agent sessions, lookups, plan/cache/auth/lint) |

### Native stdio MCP (`lebop mcp`)

Configure your MCP host (Claude Desktop, Cursor, Antigravity, etc.) with an absolute binary path:

```json
{
  "mcpServers": {
    "lebop": {
      "command": "/Users/you/.local/bin/lebop",
      "args": ["mcp", "--profile", "core"],
      "env": {
        "LEBOP_WORKSPACE": "acme"
      }
    }
  }
}
```

Pass `--read-only` to reject all mutating operations, or `--remote https://<your-lebop-host>/mcp` (with `LEBOP_REMOTE_TOKEN`, and optional `CF_ACCESS_CLIENT_ID` / `CF_ACCESS_CLIENT_SECRET_FILE` when behind Cloudflare Access) to bridge stdio hosts to a live Cloudflare `LebopWorkspaceDO` with automatic SEP-2243 header mirroring.

### Cloudflare Workers / Durable Objects (`cloudflare/`)

[`cloudflare/`](cloudflare/) is a self-contained TypeScript adapter that embeds `lebop.wasm` inside a SQLite-backed Durable Object (`LebopWorkspaceDO`):

- **Dual-Era Streamable HTTP MCP** (`POST /mcp`, stateless `2026-07-28` + backward-compatible `2025-11-25`..`2024-11-05`, SEP-2243 HTTP headers, fail-closed edge bearer auth via `LEBOP_REMOTE_TOKEN` + workspace allowlist)
- **Linear Webhooks** (`POST /webhooks/linear`, edge 64-hex signature & 4 MiB body guards + HMAC-SHA256 verification inside Wasm via `lebop_ingest_webhook_raw`, auto-routed by allowlisted workspace slug)
- **Hot DO SQLite Mirror** (`lebop_entities`) with sub-millisecond reads, canonical Zig `issue_shell` hydration, self-echo suppression (`lebop_recent_mutations`), and `fresh: true` bypass
- **Atomic Work Leases** (`claimLease` with re-entrant renewal & clamped TTL / `releaseLease`), global rate governor (`lebop_rate_limits`), & normalized event log (`drainEvents`) for multi-agent orchestration
- **Edge Hardening** (`preview_urls: false`, minimal unauthenticated `GET /health` liveness probe, optional opaque wildcard Workers Route & Cloudflare Access Service Auth)

```sh
# Build optimized Wasm and deploy Cloudflare Worker:
zig build wasm-opt
cp zig-out/wasm/lebop.opt.wasm cloudflare/wasm/lebop.wasm
cd cloudflare && bun install && bun run deploy
```

See [`cloudflare/README.md`](cloudflare/README.md) for secrets setup, wrangler configuration, and live verification scripts.

---

## Agent skills & slash commands (`agents/`)

`lebop` ships **six self-contained skills** separated strictly by medium (CLI vs MCP) plus five CLI slash commands:

| Install name | Path | Role |
| :--- | :--- | :--- |
| `lebop-cli` | [`agents/skills/cli/lebop/SKILL.md`](agents/skills/cli/lebop/SKILL.md) | CLI full control plane |
| `lebop-cli-program` | [`agents/skills/cli/lebop-program/SKILL.md`](agents/skills/cli/lebop-program/SKILL.md) | CLI program planning, initiatives & publish |
| `lebop-cli-execution` | [`agents/skills/cli/lebop-execution/SKILL.md`](agents/skills/cli/lebop-execution/SKILL.md) | CLI issue execution loop |
| `lebop-mcp` | [`agents/skills/mcp/lebop/SKILL.md`](agents/skills/mcp/lebop/SKILL.md) | MCP full control plane (native stdio or Cloudflare HTTP) |
| `lebop-mcp-program` | [`agents/skills/mcp/lebop-program/SKILL.md`](agents/skills/mcp/lebop-program/SKILL.md) | MCP program planning (prefer `full` profile) |
| `lebop-mcp-execution` | [`agents/skills/mcp/lebop-execution/SKILL.md`](agents/skills/mcp/lebop-execution/SKILL.md) | MCP issue execution loop (`core` or `compact`) |
| Slash commands | `agents/commands/lebop-*.md` | `/lebop-research`, `/lebop-pull`, `/lebop-push`, `/lebop-publish`, `/lebop-lint` |

Install into `~/.claude/` via `./bin/install-claude`. See [`agents/README.md`](agents/README.md).

---

## Repository layout

```text
build.zig / build.zig.zon      # Root Zig 0.17.1 build & package manifest (0 external deps)
src/
├── core/                      # Pure Sans-IO library (`lebop_core`; 0 OS/net imports — native + wasm32; incl. dst_test.zig)
├── adapters/                  # Native `lebop` module (`native.zig`, `local_ops.zig`, HTTP/TLS, ~/.lebop FS) + 9-symbol wasm32 ABI
└── bin/                       # Native CLI + Dual-Era stdio MCP server + remote proxy
tests/
├── e2e.zig                    # Pure-Zig black-box E2E harness (offline + --live sandbox)
├── embed_smoke.zig            # Downstream Zig consumer embedding smoke test (`lebop_core` + `lebop`)
└── schema_check.zig           # Pure-Zig Linear GraphQL introspection & @linear/sdk SDL deprecation auditor
cloudflare/                    # Isolated Cloudflare Workers + Durable Object Wasm pack
├── src/                       # wasm_host.ts, sqlite_mirror.ts, durable_object.ts, index.ts
└── tests/                     # wasm.mjs, workerd.mjs, live-cf.mjs, live-webhook.mjs
agents/                        # 6 isolated agent skills (CLI/MCP) + 5 slash commands
scripts/install.sh             # POSIX SHA-256-verifying release binary installer
bin/install-claude             # POSIX symlink installer for Claude Code skills & commands
docs/                          # Architecture & product specification
```

---

## Development & testing

Root requires **only Zig 0.17.1** (optional `binaryen` `wasm-opt` for smallest Wasm):

```sh
zig fmt --check build.zig build.zig.zon src tests
zig build test --summary all           # Core, adapter & CLI unit tests
zig build -Doptimize=small             # ReleaseSmall stripped native binary
zig build wasm-opt                     # wasm32-freestanding + wasm-opt -Oz
zig build e2e -Doptimize=small         # Pure-Zig offline black-box CLI + MCP + perf/size E2E

# Live E2E against a dedicated sandbox workspace (requires LEBOP_SANDBOX_TOKEN):
zig build e2e -Doptimize=small -- --live

# Audit all GraphQL queries/mutations/inputs against Linear (0 deprecated fields):
zig build schema-check                  # Live Linear production GraphQL introspection
zig build schema-check -- --fetch-sdl   # Official linear/linear @linear/sdk schema.graphql SDL
```

Cloudflare pack tests (isolated inside `cloudflare/`):

```sh
cd cloudflare
bun run typecheck       # TypeScript strict typecheck (`tsc --noEmit`)
bun run test:wasm       # Raw 9-symbol Wasm ABI + 16-session concurrent re-entrancy
bun run test:workerd    # Local workerd Durable Object SQLite mirror, leases, webhooks, Dual-Era MCP
bun run test:live       # Deployed Cloudflare Worker live E2E
bun run test:webhook    # Deployed Worker live Linear webhook round-trip
```

See [`CONTRIBUTING.md`](CONTRIBUTING.md) for conventions and release checks.

---

## License

MIT — see [`LICENSE`](LICENSE). Contributions welcome; see [`CONTRIBUTING.md`](CONTRIBUTING.md).
