# `@lebop/cloudflare` — Durable Object Capability Pack for `lebop` (`v0.2.2`)

Self-contained Cloudflare Workers & Durable Objects adapter wrapping Zig `lebop.wasm` (`wasm32-freestanding`, ~113 KiB gzip / 256 KiB initial memory for all 108 ops, zero runtime npm dependencies).

## Exports
- **`LebopWorkspaceDO`** — dedicated per-workspace Durable Object (keyed by `workspace_slug`) exposing:
  - **Workers RPC:** `listTools(profile, policy)`, `invoke(op, args, policy)`, `claimLease(...)`, `releaseLease(...)`, `drainEvents(sinceSeq)`, `getStats()`
  - **HTTP:**
    - `POST /mcp` (Dual-Era Streamable HTTP MCP: stateless `2026-07-28` tools-only with `server/discover` & SEP-2243 `MCP-Protocol-Version`/`Mcp-Method`/`Mcp-Name` header validation + full `2025-11-25` / `2025-06-18` / `2025-03-26` / `2024-11-05` backward compatibility; supports `?profile=compact|core|full` and `X-Lebop-Mode: read_only`)
    - `POST /rpc` (for native Zig CLI `--remote https://<worker>/rpc`)
    - `POST /webhooks/linear` (HMAC-SHA256 verified inside `lebop.wasm`, auto-routed by workspace slug)
    - `GET /events`, `POST /leases`, `GET /health`
- **`createLebopRuntime(sql, env, { tablePrefix })`** — composable helper for mounting `lebop` directly inside a single-tenant personal DO with prefixed `lebop_*` SQLite tables.

## Bundling Into a Worker (e.g. `plak`)

```ts
export { LebopWorkspaceDO } from "./lebop/durable_object";

// Inside a session Durable Object (<1ms Workers RPC):
const linear = env.LEBOP_WORKSPACE.get(env.LEBOP_WORKSPACE.idFromName("acme"));
const lease = await linear.claimLease("ENG-101", sessionId, 300_000);
const res = await linear.invoke("issues.get", { identifier: "ENG-101" }, { read_only: true });
```

## Build & Local Verification

```sh
# 1. Build native binary + optimized freestanding WASM from repo root:
zig build -Doptimize=small
zig build wasm-opt
cp zig-out/wasm/lebop.opt.wasm cloudflare/wasm/lebop.wasm

# 2. Typecheck & run Cloudflare test suites (from cloudflare/):
cd cloudflare
bun install
bun run typecheck          # Strict TypeScript check (`tsc --noEmit` against @cloudflare/workers-types@^5)
bun run test:wasm          # WASM ABI + 16-session re-entrancy + DO SQLite mirror/leases + Dual-Era MCP 2026-07-28
bun run test:workerd       # Local wrangler dev (workerd) DO + Dual-Era MCP/SEP-2243 + HMAC webhook + native --remote CLI
```

## Deploy & Live E2E

```sh
cd cloudflare
bun run deploy             # Deploys Worker (preview_urls=false) + syncs non-empty secrets from ../.env.local
bun run deploy:secrets     # Sync secrets only (after updating LINEAR_WEBHOOK_SECRET)
bun run test:live          # Live deployed Worker MCP + DO SQLite mirror + --remote CLI
bun run test:webhook       # Live Linear webhook delivery + self-echo suppression + leases
bun run sync-mcp -- --apply --option both --workspace lebop-playground --profile core
```

## Production Edge Hardening (Opaque Wildcard Route + Cloudflare Access)

- `wrangler.jsonc` ships with `"preview_urls": false`, stateless edge bearer auth + workspace allowlist, and a minimal unauthenticated `/health` probe (`{ ok: true, service: "lebop-workspace" }`, zero DO wake/stats leak).
- To move off `*.workers.dev` without publishing per-subdomain Certificate Transparency entries, create a proxied `AAAA 100::` record for an opaque subdomain on your zone (e.g. `<random>.example.com`) and set in `.env.local` (never committed):
  - `LEBOP_WORKER_ROUTE=<random>.example.com/*`
  - `LEBOP_ZONE_NAME=example.com`
  - `LEBOP_DISABLE_WORKERS_DEV=1` *(enable after updating Linear webhook URLs)*
  - `CF_ACCESS_CLIENT_ID=...` and `CF_ACCESS_CLIENT_SECRET_FILE=/path/to/0600-secret` *(optional Cloudflare Access Service Auth on `/*`, with a Bypass policy strictly on `/webhooks/linear`)*
- Other Cloudflare Workers in your account can bind `lebop-workspace` via a **Service Binding** so `/mcp` traffic never crosses the public internet.
