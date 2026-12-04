# `@lebop/cloudflare` — Durable Object Capability Pack for `lebop`

Thin Cloudflare Workers & Durable Objects adapter wrapping Zig `lebop.wasm` (`wasm32-freestanding`, ~70 KiB gzip).

## Exports
- **`LebopWorkspaceDO`** — dedicated per-workspace Durable Object (keyed by `workspace_slug`) exposing:
  - **Workers RPC:** `listTools(profile, policy)`, `invoke(op, args, policy)`, `claimLease(...)`, `releaseLease(...)`, `drainEvents(sinceSeq)`, `getStats()`
  - **HTTP:** `POST /mcp` (Streamable HTTP MCP), `POST /rpc` (for native CLI `--remote`), `POST /webhooks/linear` (HMAC-SHA256 verified inside `lebop.wasm`), `GET /health`
- **`createLebopRuntime(sql, env, { tablePrefix })`** — composable helper for mounting `lebop` directly inside a single-tenant personal DO with prefixed `lebop_*` SQLite tables.

## Bundling Into a `plak` Worker

```ts
// In your plak Worker entrypoint:
export { LebopWorkspaceDO } from "./lebop/durable_object";

// Inside PlakSessionDO / PlakLineDO:
const linear = env.LEBOP_WORKSPACE.get(env.LEBOP_WORKSPACE.idFromName("acme"));
const lease = await linear.claimLease("ENG-101", sessionId, 300_000);
const res = await linear.invoke("issues.get", { identifier: "ENG-101" }, { read_only: true });
```

## Build & Local Verification

```sh
# 1. Build native binary + optimized freestanding WASM from repo root:
zig build -Doptimize=small
zig build wasm-opt

# 2. Run standalone WASM + 16-session DO re-entrancy + SQLite mirror tests:
bun bindings/cloudflare/test-wasm.mjs --live

# 3. Run full local Cloudflare workerd DO E2E (webhooks + mirror + live MCP + native CLI --remote):
bun bindings/cloudflare/test-workerd.mjs
```

## Production Deploy (Tier 3)

```sh
cd bindings/cloudflare
wrangler secret put LINEAR_API_KEY
wrangler secret put LEBOP_REMOTE_TOKEN
wrangler deploy
# After deploy, create a Linear workspace webhook pointing at:
#   https://<worker>.<subdomain>.workers.dev/webhooks/linear
# Then upload the signing secret:
wrangler secret put LINEAR_WEBHOOK_SECRET
```
