# `@lebop/cloudflare` — Durable Object Capability Pack for `lebop`

Self-contained Cloudflare Workers & Durable Objects adapter wrapping Zig `lebop.wasm` (`wasm32-freestanding`, ~111 KiB gzip / 256 KiB initial memory for all 108 ops, zero runtime npm dependencies).

## Exports
- **`LebopWorkspaceDO`** — dedicated per-workspace Durable Object (keyed by `workspace_slug`) exposing:
  - **Workers RPC:** `listTools(profile, policy)`, `invoke(op, args, policy)`, `claimLease(...)`, `releaseLease(...)`, `drainEvents(sinceSeq)`, `getStats()`
  - **HTTP:**
    - `POST /mcp` (Streamable HTTP MCP `2025-03-26`, supports `?profile=compact|core|full` and `X-Lebop-Mode: read_only`)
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

# 2. Run Cloudflare test suites (from cloudflare/):
cd cloudflare
bun install
bun run test:wasm          # WASM ABI + 16-session re-entrancy + DO SQLite mirror/leases
bun run test:workerd       # Local wrangler dev (workerd) DO + HMAC webhook + native --remote CLI
```

## Deploy & Live E2E

```sh
cd cloudflare
bun run deploy             # Deploys Worker + syncs non-empty secrets from ../.env.local
bun run deploy:secrets     # Sync secrets only (after updating LINEAR_WEBHOOK_SECRET)
bun run test:live          # Live deployed Worker MCP + DO SQLite mirror + --remote CLI
bun run test:webhook       # Live Linear webhook delivery + self-echo suppression + leases
bun run sync-mcp -- --apply --option both --workspace lebop-playground --profile core
```
