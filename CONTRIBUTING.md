# Contributing to lebop

Thanks for your interest in lebop. Here is how the project is structured and verified.

## Toolchain & local development

The root project is **100% pure Zig (`0.17.1`, `std`-only)** with zero external Zig dependencies (`build.zig.zon`) and zero Node/Bun files at root.

```sh
# Format check (enforced in CI):
zig fmt --check build.zig build.zig.zon src tests

# All Zig unit tests (core + native adapters + CLI):
zig build test --summary all

# ReleaseSmall stripped native binary (zig-out/bin/lebop):
zig build -Doptimize=small

# Freestanding Wasm build (plus optional wasm-opt -Oz via binaryen):
zig build wasm
zig build wasm-opt

# Pure-Zig black-box E2E (CLI + MCP stdio + size + startup latency):
zig build e2e -Doptimize=small
# Pure-Zig Linear GraphQL schema & deprecation auditor (live introspection or official SDK SDL):
zig build schema-check
zig build schema-check -- --fetch-sdl
```

In automated environments, `.agents/setup` installs pinned **Zig 0.17.1** and **actionlint**. Repeated runs are idempotent.

If you have `actionlint` and `shellcheck` installed locally, validate workflows and shell scripts before opening a PR:

```sh
actionlint .github/workflows/*.yml
shellcheck scripts/install.sh bin/install-claude
```

### Cloudflare Workers / Durable Objects pack (`cloudflare/`)

The optional Cloudflare adapter lives completely isolated inside [`cloudflare/`](cloudflare/) with its own `package.json`, `bun.lock`, and `wrangler.jsonc`. If your changes touch `src/core/`, `src/adapters/wasm_abi.zig`, or `cloudflare/`:

```sh
zig build wasm-opt
cp zig-out/wasm/lebop.opt.wasm cloudflare/wasm/lebop.wasm
cd cloudflare
bun install --frozen-lockfile
bun run typecheck
bun run test:wasm
bun run test:workerd
./node_modules/.bin/wrangler deploy --dry-run
```

## Project architecture

- **`src/core/`** — **Pure Sans-IO library (`lebop_core`)**. Zero OS, filesystem, or network imports; compiles identically for native and `wasm32-freestanding`.
  - `ops.zig` is the single comptime source of truth for all operations (`ALL_OPS`): CLI verbs, MCP tool names, `compact`/`core`/`full` profiles, safety flags, strict field validation, and comptime JSON Schema generation.
  - `session.zig` & `ports.zig` implement the arena-owned Step/Effect state machine (`http_batch`, `sleep`, `done`, `error`) so native (`std.http.Client`) and Cloudflare Workers (`Promise.all(fetch)`) execute identical logic without JSPI.
  - `json_util.zig`, `toon.zig`, `content_size.zig`, `graphql.zig`, `rate_limit.zig`, `lint.zig`, `patch.zig`, `plan.zig`, `diff.zig`, `yaml.zig`, `regex.zig`, `webhook.zig`, `mcp_proto.zig`, and domain handlers (`ops_workspace.zig`, `ops_projects.zig`, `ops_social.zig`, `ops_domain.zig`, `ops_parity_specs.zig`).
- **`src/adapters/`** — Platform I/O shells & native embedding module (`lebop` / `lebop_native`):
  - `native.zig` (top-level `lebop` & `lebop_native` embedding facade: `Client`, `ClientConfig`, `InvokeOptions`)
  - `native_http.zig` (`std.http.Client` + TLS + remote RPC/MCP HTTP helpers + Cloudflare Access headers)
  - `native_fs.zig` (`~/.lebop/auth.json`, `config.yaml`, workspace-scoped cache, publish reviews, plan writeback)
  - `local_ops.zig` (shared `Store`-based local-FS executor for `plan.*`, `cache.push`, `auth`, `config`)
  - `wasm_abi.zig` (9-symbol `wasm32-freestanding` export surface with 4-slot `ArenaAllocator` pool and zero-escape raw-body fast paths)
- **`src/bin/`** — Native binary entrypoint (`main.zig`, comptime-help `cli.zig`, declarative flag router `cli_flags.zig`, Dual-Era `mcp_stdio.zig` with optional `--remote` proxy).
- **`tests/e2e.zig`** — Pure-Zig black-box E2E harness invoked via `zig build e2e [-- --bin <path>] [-- --live]` (sharing `.env.local` loading via `tests/test_util.zig`).
- **`tests/schema_check.zig`** — Pure-Zig Linear GraphQL introspection & official `@linear/sdk` `schema.graphql` deprecation auditor invoked via `zig build schema-check [-- --fetch-sdl | --sdl <path>]` (also runs weekly in `.github/workflows/canary.yml`).
- **`cloudflare/`** — Self-contained TypeScript adapter (`LebopWorkspaceDO`) wrapping `lebop.wasm` with DO SQLite mirror, metadata TTL cache, webhooks, Streamable HTTP MCP, and atomic leases.

See [`docs/v2-architecture.md`](docs/v2-architecture.md) for architectural contracts and hard budgets.

## Hard CI budgets

Keep these budgets green when adding operations or code:

- Native `ReleaseSmall` stripped binary: **< 1.2 MiB**
- `lebop.opt.wasm` (`ReleaseSmall` + `wasm-opt -Oz`): **< 340 KiB** raw / **< 130 KiB** gzip
- Cold CLI startup (`lebop --version`): **< 5 ms** median
- External Zig dependencies: **0** (`std` only)
- Deprecated Linear GraphQL fields used: **0** (enforced by `zig build schema-check`)

## Agent skills (`agents/skills/`)

Six isolated verticals: `cli/{lebop,lebop-program,lebop-execution}` and `mcp/{lebop,lebop-program,lebop-execution}` → install names `lebop-cli*`, `lebop-mcp*`.

Rules:
- **Complete `SKILL.md` only** — no `references/` trees or cross-skill links.
- **Medium purity** — CLI skills teach shell only; MCP skills teach tools only (both native stdio and Cloudflare Streamable HTTP share the same MCP tool surface).
- Frontmatter `name:` must match the install map in `bin/install-claude` (checked in CI).

## Testing against Linear (sandbox only)

**Live integration tests must run against a dedicated sandbox workspace/team** — never modify production Linear workspaces during development.

```sh
# Native pure-Zig live E2E (creates and cleans up scratch entities):
LEBOP_SANDBOX_TOKEN=lin_api_... zig build e2e -Doptimize=small -- --live

# Optional Cloudflare live worker + live Linear webhook verification:
cd cloudflare
bun run test:live
bun run test:webhook
```

Store local developer tokens only in gitignored `.env.local`; never commit tokens or print secret values in logs or tests.

## Commits & PRs

- Use present-tense subject lines with a scope prefix: `feat:`, `fix:`, `docs:`, `refactor:`, `test:`, `chore:`.
- Include a brief "why" in the commit body when behavior or contracts change.
- Bias toward clean, focused commits with passing `zig fmt --check`, `zig build test`, and `zig build e2e -Doptimize=small`.
- Never `--force` push or rewrite published history without coordination.

## Reporting bugs

Open an issue with:

1. `lebop --version` and OS/architecture (`uname -sm`)
2. The exact command or MCP tool call (with secrets redacted)
3. Actual output vs expected output
4. If applicable, `lebop auth status` output (never includes secrets)

For security-sensitive bugs (token handling, webhook signature verification, etc.), open a private GitHub Security Advisory at `https://github.com/N0xMare/lebop/security/advisories/new`.
