# lebop v2 Architecture — Zig `std`-Only Library, Native CLI/MCP & Cloudflare Durable Object WASM

**Status:** Live (`v0.2.2` pure-Zig runtime on Zig `0.17.1`, TigerStyle hardened, Dual-Era MCP `2026-07-28` + `2025-11-25`, Cloudflare edge hardened)

---

## 1. Goals & Hard Budgets

`lebop` v2 is a **library-first, zero-third-party-dependency** Zig implementation of the agentic Linear control plane, compiling from one pure Sans-IO core into:

1. **`lebop_core` (Zig module, `src/core/root.zig`)** — zero OS/network imports; compiles identically for native targets and `wasm32-freestanding`.
2. **`lebop` / `lebop_native` (Zig module, `src/adapters/native.zig`)** — batteries-included native embedding facade (`Client`, `ClientConfig`, `InvokeOptions`, `http.NativeDriver`, `fs.Store`, `local_ops`) requiring zero `std.process.Environ.Map` or global environment access.
3. **`lebop` (native static binary, `src/bin/main.zig`)** — standalone CLI + Dual-Era stdio MCP server using Zig `std.http.Client` + `std.crypto.tls` + `std.Io` + `~/.lebop/` storage (with optional `--remote <url>` mode to route through `LebopWorkspaceDO`, including Cloudflare Access Service Auth headers).
4. **`lebop.wasm` (`wasm32-freestanding`, `src/adapters/wasm_abi.zig`)** — embeddable 9-symbol Wasm module optimized with `-Doptimize=ReleaseSmall` + `wasm-opt -Oz --one-caller-inline-max-function-size=200` for Cloudflare Workers & Durable Objects.
5. **`@lebop/cloudflare` (`cloudflare/`)** — self-contained TypeScript Durable Object adapter (`LebopWorkspaceDO`) exposing Workers RPC, Dual-Era Streamable HTTP MCP, Linear webhook ingestion, hot DO SQLite mirror, atomic issue leases, global rate-limit governance, and stateless edge hardening.

### CI Budgets & v0.2.2 Measurements

| Metric | Hard CI Budget | Measured (`v0.2.2`, 108 ops / 104 MCP tools + 3 compact + `notifications`) |
| :--- | :--- | :--- |
| Native binary (`ReleaseSmall`, stripped, no unwind tables, no `zstd`) | < 1.2 MiB | **~887 KiB** (`darwin-arm64`) / **~887 KiB–1.03 MiB** across 4-target matrix (`darwin-{arm64,x64}`, `linux-{x64,arm64}` static PIE) |
| `lebop.opt.wasm` (`ReleaseSmall` + `wasm-opt -Oz`) | < 340 KiB raw / < 130 KiB gz | **~298 KiB** raw / **~113 KiB** gz (4 initial pages / 256 KiB linear memory; max function `13.7 KiB`) |
| Cold CLI startup (`lebop --version`) | < 5 ms | ~2.3 ms median |
| Steady MCP stdio RSS | < 10 MiB | ~2.0 MiB |
| External Zig dependencies | **0** (`std` only) | **0** (`std` only) |
| Deprecated Linear GraphQL fields used | **0** | **0** (verified via `zig build schema-check`) |

---

## 2. Package & Directory Layout

```text
build.zig                         # Root Zig 0.17.1 build: lebop_core, lebop_native, lebop, native exe, lebop.wasm, wasm-opt, test, e2e, schema-check
build.zig.zon                     # Zero-dependency Zig package manifest (v0.2.2)
src/
├── core/                         # Pure Sans-IO core (`lebop_core`; 0 OS/net imports — compiles native + wasm32)
│   ├── root.zig                  # Curated public core barrel
│   ├── version.zig               # Version ("0.2.2"), SCHEMA_VERSION = 2, Dual-Era MCP protocol versions
│   ├── errors.zig                # LebopError taxonomy (auth/config/validation/invalid_arguments/cas/network/rate_limit/permission/not_found/unknown)
│   ├── json_util.zig             # Zero-float/zero-Dragonbox JSON parser (MAX_DEPTH=64), raw number serializer, non-generic ObjWriter & clamping accessors
│   ├── toon.zig                  # Agent TOON serializer (MAX_DEPTH=64) + auto depth/tabular format selector
│   ├── content_size.zig          # UTF-8 byte-cap truncation & content policy (default 64 KiB + per-call max_bytes)
│   ├── rate_limit.zig            # Linear x-ratelimit-* parser (inline 64B endpoint buf), overflow-safe Retry-After + SplitMix64 jitter, pure Sans-IO Governor
│   ├── graphql.zig               # Comptime GraphQL minifier, POST builder, response/error mapper, auth header (PAK vs Bearer)
│   ├── lint.zig                  # Linear renderer rules L001-L006 + repo rules R001 + PikeVM R002 (O(N) streaming fix pass)
│   ├── patch.zig                 # Deterministic search/replace body patching + auto-lint option
│   ├── diff.zig                  # Bounded pure Myers unified diff engine (i32, d=512, <=1 MiB peak)
│   ├── plan.zig                  # Declarative markdown plan parser, validator & Kahn topo-sort
│   ├── yaml.zig                  # Zero-dep strict YAML subset parser (MAX_DEPTH=64) & line-preserving patcher
│   ├── regex.zig                 # Linear-time PikeVM regex engine (MAX_DEPTH=64, reusable Matcher, ReDoS-safe)
│   ├── webhook.zig               # Pure HMAC-SHA256 verification (Linear-Signature + 5m replay window), typed ingestWebhook + canonical issue_shell (SHA-256 description_hash)
│   ├── ports.zig                 # Typed Step/Effect FSM contract (Effect, StepInput, HttpRequest, HttpResponse, MAX_SESSION_STEPS=64, MAX_BATCH_SIZE=50)
│   ├── ops.zig                   # Comptime Operation registry (108 ops: compact 3 / core 17 / full 104 + CLI notifications; packed FieldSpec, u8 OP_INDEX_MAP, StaticStringMap)
│   ├── ops_parity_specs.zig      # Comptime specs for full v0.1.1 parity domain operations
│   ├── ops_workspace.zig         # Workspace explore/fetch & plan validation formatters
│   ├── ops_projects.zig          # Project list/get/create/update formatters (zero-deprecation statusId resolution)
│   ├── ops_social.zig            # Comments, history & search formatters
│   ├── ops_domain.zig            # Unified comptime O(1) DISPATCH_TABLE (47 table-driven ops) + custom handlers across extended Linear domains
│   ├── session.zig               # Per-invocation Session engine (ArenaAllocator-owned FSM; createTyped/stepTyped + JSON Step ABI, FieldMask projection)
│   ├── mcp_proto.zig             # Transport-agnostic Dual-Era MCP router (2026-07-28 + 2025-11-25..2024-11-05, SEP-2243 validation, handleParsedRequestTyped)
│   └── dst_test.zig              # VOPR-style deterministic simulation test (DST) suite across retries, Governor, webhooks, YAML/regex/diff/TOON bounds
├── adapters/                     # Native & Wasm host adapters
│   ├── native.zig                # Top-level `lebop` & `lebop_native` module root (`Client`, `ClientConfig`, `InvokeOptions`, `core`, `http`, `fs`, `local_ops`)
│   ├── native_http.zig           # std.http.Client + TLS 1.3 (gzip/deflate only — zstd stripped), MAX_HTTP_BODY_BYTES=16 MiB, Governor, CF Access headers, remote RPC/MCP bridge
│   ├── native_fs.zig             # Decoupled `Store` (`fromEnviron` / `initExplicit`), ~/.lebop/ auth.json v2 (0600), config.yaml, stat+SHA-256 cache, publish reviews, atomic writes
│   ├── local_ops.zig             # Lifted Store-based local-FS / batched `plan.*` / `cache.push` / auth / config executor shared by CLI, stdio MCP & embedded `Client`
│   └── wasm_abi.zig              # 9-symbol wasm32-freestanding ABI (4-slot pre-heated ArenaAllocator pool + raw-body fast paths, DO re-entrancy safe)
└── bin/
    ├── main.zig                  # Native binary entrypoint
    ├── cli.zig                   # Comptime-driven CLI dispatcher, dense TOON help, per-command --help, multi-field `set`, CF Access env loading
    ├── cli_flags.zig             # Declarative FlagParser & comptime CMD_TABLE covering all CLI verbs & subcommands
    └── mcp_stdio.zig             # Single-parse Dual-Era stdio MCP loop (cached tools/list, typed dispatch) + remote HTTP proxy with SEP-2243 header mirroring
tests/
├── test_util.zig                 # Shared `.env.local` loader for pure-Zig integration suites
├── embed_smoke.zig               # Downstream Zig consumer embedding smoke test (imports ONLY `lebop_core` + `lebop`)
├── e2e.zig                       # Pure-Zig black-box E2E harness (offline CLI/MCP/size/perf + --live multi-workspace sandbox)
└── schema_check.zig              # Pure-Zig Linear GraphQL introspection & @linear/sdk SDL deprecation auditor
cloudflare/
├── wrangler.jsonc                # Single Worker exporting LebopWorkspaceDO (SQLite migrations, preview_urls: false)
├── package.json                  # Wrangler 4.175+, @cloudflare/workers-types v5, TypeScript typecheck (`bun run typecheck`) + deploy/test scripts
├── scripts_util.mjs              # Shared `.env.local` + CF Access secret-file loader for deploy & test scripts
├── deploy.mjs                    # Automated deploy (wildcard route / custom domain / disable workers.dev) + secret sync helper
├── sync-agy-mcp.mjs              # Local Antigravity MCP config helper (incl. optional CF Access headers)
├── src/
│   ├── wasm_host.ts              # Instantiates lebop.wasm once per isolate, drives 9-symbol Step/Effect + raw-body fast paths, handles trap/memory (>32 MiB) recycling
│   ├── sqlite_mirror.ts          # DO SQLite tables (`lebop_*`), indexed mirror queries, chunked transactionSync upserts, echo dedupe, clamped atomic leases, TTL pruning
│   ├── durable_object.ts         # Composable `createLebopRuntime` + `LebopWorkspaceDO` (Workers RPC, Dual-Era MCP HTTP, Webhooks, cross-request Governor, parallel batches)
│   └── index.ts                  # Fail-closed stateless edge router (bearer auth, 64-hex sig, 4 MiB cap, workspace allowlist, minimal /health)
└── tests/
    ├── wasm.mjs                  # Raw 9-symbol Wasm ABI + 16-session concurrent re-entrancy + canonical issue_shell test
    ├── workerd.mjs               # Local workerd Durable Object suite (mirror, leases, webhooks, Dual-Era MCP, edge auth/allowlist)
    ├── live-cf.mjs               # Deployed Worker live E2E suite (incl. CF Access headers)
    └── live-webhook.mjs          # Deployed Worker live Linear webhook round-trip
```

---

## 3. Core Architecture Contracts

### 3.1 Explicit Effect / Step Machine (`core/ports.zig` & `core/session.zig`)

Every operation executes inside a heap-owned `Session` with its **own `std.heap.ArenaAllocator`**, capped at `MAX_SESSION_STEPS = 64` and `MAX_BATCH_SIZE = 50`. Nothing in `core/` calls sockets, timers, clocks, or POSIX APIs directly.

Two interfaces drive the exact same FSM:
- **Typed Zig-native API (`Session.createTyped` + `Session.stepTyped`)** — accepts `ports.StepInput` (`.start`, `.slept`, `.http_responses`) and returns typed `ports.Effect` (`.http_batch`, `.sleep_ms`, `.done`, `.err`) with narrow error sets and **zero Zig-to-Zig JSON serialization** of HTTP requests/responses. Used by `NativeDriver`, `lebop.Client`, `mcp_stdio`, and `dst_test.zig`.
- **JSON / Raw-body Step ABI (`lebop_session_start` / `lebop_session_step` / `lebop_session_step_http`)** — used across the Wasm linear-memory boundary.

```text
Host loop:
  start Session (typed StartRequest or JSON)
  repeat (bounded by MAX_SESSION_STEPS = 64):
    effect = step(input)
    match effect:
      http_batch -> execute reqs in parallel (Promise.all(fetch) on CF; NativeDriver on native)
      sleep_ms   -> sleep duration_ms (setTimeout on CF; io.sleep on native)
      done       -> return terminal payload (schema_version: 2 envelope)
      err        -> return structured error envelope
  finally:
    destroy Session   // O(1) arena teardown (or return to 4-slot Wasm arena pool)
```

**Why this contract:**
- **100% Cloudflare Workers & Durable Object safe** — zero dependence on JSPI compatibility flags; multiple concurrent DO requests interleave safely across `await fetch()` because every `handle` has an isolated `ArenaAllocator`.
- **Natural parallel fan-out** — `.http_batch` drives `Promise.all(fetch)` in Workers and persistent keep-alive HTTP/TLS on native from the exact same Zig state machine.
- **Deterministic simulation testing (`src/core/dst_test.zig`)** — VOPR-style seeded PRNG simulation drives `Session.createTyped`/`stepTyped`, `Governor`, `webhook`, `yaml`, `regex`, `toon`, and `diff` through synthetic 429s, Retry-After overflows, network failures, and adversarial depth/size inputs with zero wall-clock sleeps or sockets.

### 3.2 `wasm32-freestanding` 9-Symbol Export Surface (`adapters/wasm_abi.zig`)

Exactly **9 symbols** are exported via `export_symbol_names` (enabling aggressive dead-code stripping):

| Export | Signature | Purpose |
| :--- | :--- | :--- |
| `lebop_alloc` | `(len: usize) -> ?[*]u8` | Allocate UTF-8 slice in Wasm linear memory |
| `lebop_free` | `(ptr: [*]u8, len: usize) -> void` | Release host-allocated or non-session returned buffer |
| `lebop_manifest` | `(profile_ptr, profile_len) -> u64` | Returns `(ptr << 32) \| len` of comptime JSON tool catalog (`compact` / `core` / `full`; `full` includes canonical `op_aliases`) |
| `lebop_session_start` | `(req_ptr, req_len) -> u32` | Allocates isolated `Session` handle from the 4-slot arena pool (or heap fallback) |
| `lebop_session_step` | `(handle: u32, reply_ptr, reply_len) -> u64` | Advances FSM with JSON reply; returns `(ptr << 32) \| len` of Effect JSON |
| `lebop_session_step_http` | `(handle: u32, req_id: u32, status: u16, headers_ptr, headers_len, body_ptr, body_len) -> u64` | Zero-escape single-response HTTP fast path driving `Session.stepTyped` directly with raw UTF-8 body bytes |
| `lebop_session_destroy` | `(handle: u32) -> void` | Reclaims handle + arena (returns pooled slots capped to `256 KiB` retained capacity) |
| `lebop_ingest_webhook` | `(req_ptr, req_len) -> u64` | Pure sync HMAC-SHA256 verification + replay window + canonical `issue_shell` JSON (envelope input) |
| `lebop_ingest_webhook_raw` | `(meta_ptr, meta_len, body_ptr, body_len) -> u64` | Zero-escape webhook fast path accepting raw webhook body bytes directly alongside tiny metadata JSON |

**Wasm memory & codegen optimizations:**
- **4-slot `Session` arena pool (`SESSION_POOL_CAP = 4`, `SESSION_POOL_RETAIN_LIMIT = 256 KiB`):** reuses pre-heated arenas across sequential and concurrent DO requests, eliminating `BrkAllocator` slab fragmentation under load while falling back cleanly to heap allocation when >4 sessions are simultaneously in flight.
- **Zero-escape raw-body fast paths (`lebop_session_step_http`, `lebop_ingest_webhook_raw`):** pass raw HTTP and webhook body bytes directly into Wasm linear memory without JSON string-escaping large GraphQL/webhook payloads in JS.
- **Binaryen tuning (`zig build wasm-opt`):** runs `wasm-opt -Oz --converge --merge-similar-functions --one-caller-inline-max-function-size=200`, cutting maximum Wasm function size from `94.5 KiB` to `13.7 KiB` for faster V8/Liftoff compilation in Workers.

### 3.3 TigerStyle Hardening & Code-Size Engineering

- **Hard recursion & resource bounds:** `MAX_DEPTH = 64` across `yaml.zig`, `regex.zig`, `toon.zig`, and `json_util.zig`; `MAX_HTTP_BODY_BYTES = 16 MiB` on native HTTP reads; `MAX_SESSION_STEPS = 64`; fail-closed `MAX_BATCH_SIZE = 50` across `publish.review`, `issues.get`, `publish.apply`, and identifier range expansion; clamping `getPositiveUsize`.
- **Bounded Myers diff (`core/diff.zig`):** `i32` coordinates with `d = 512` max edit distance (`<= 1 MiB` peak memory).
- **Pure Sans-IO `Governor` (`core/rate_limit.zig`):** tracks Linear `x-ratelimit-requests-*`, `x-ratelimit-endpoint-*` (inline 64-byte endpoint name buffer avoiding dangling header slices), `x-ratelimit-complexity-*`, and `Retry-After` (overflow-safe `i64` checks rejecting waits >60s cap) with deterministic SplitMix64 seeded jitter (80%–120%) and JSON snapshot serialization shared with `LebopWorkspaceDO`'s `lebop_rate_limits` table.
- **Canonical webhook `issue_shell` (`core/webhook.zig`):** `ingestWebhookJson` emits the exact canonical issue mirror shell (including SHA-256 `description_hash`) inside Zig so `LebopWorkspaceDO` hydrates `lebop_entities` without duplicating schema normalization in TypeScript.
- **Binary size discipline:** stripped `std.compress.zstd` from native HTTP (`accept_encoding = "gzip, deflate"`, saving `-38.7 KiB`), replaced runtime JSON serialization on comptime-constant MCP responses and SIMD-unrolled Base64 with compact loops (keeping `darwin-arm64` at `~887 KiB` even with Dual-Era MCP + CF Access), eliminated `src/core` `std.fmt` monomorphizations, added comptime O(1) `ops_domain` `DISPATCH_TABLE`, `FieldMask` projection, and compact `u8` `OP_INDEX_MAP`.

### 3.4 Comptime Single-Source-of-Truth (`core/ops.zig`)

Each of the **108 registered ops** defines one comptime descriptor (`id`, `op_name`, `domain`, `cli_command`, `mcp_tool`, `in_core`, `in_compact`, `safety`, `fields`) which drives:
- Strict JSON decoding that rejects unrecognized keys with structured `invalid_arguments` + `issues[]` paths (exact `unrecognized_keys` parity).
- Comptime-generated MCP `inputSchema` JSON Schema (emitted into `.rodata`, zero startup allocation).
- Progressive discovery profiles:
  - `compact` (**3** meta-tools: `lebop_catalog`, `lebop_schema`, `lebop_call` — ~300 tokens base prompt cost)
  - `core` (**17** core coding/planning tools — default MCP profile)
  - `full` (**104** domain MCP tools = **103/103** exact `v0.1.1` parity + `list_users`; plus CLI-only `notifications` = **105** CLI-facing domain ops + **3** compact meta ops = **108** total registered ops)
- Safety gating (`read_only`, `destructive`, `idempotent`, `open_world`, `confirm_required`) enforced uniformly across CLI, native MCP, and `LebopWorkspaceDO`.

### 3.5 Dual-Era MCP Protocol (`core/mcp_proto.zig`, `bin/mcp_stdio.zig`, `cloudflare/src/durable_object.ts`)

Both native stdio MCP and Cloudflare Streamable HTTP MCP implement **Dual-Era MCP**:
- **`2026-07-28` (stateless tools-only):**
  - `server/discover` for single-call capability, supported-version, and server-info discovery (`DiscoverResult`), plus `tools/list` tool catalog responses, both with `resultType: "complete"`, `ttlMs`, and `cacheScope` caching hints.
  - `tools/call` responses include `resultType: "complete"`.
  - Unsupported protocol versions return JSON-RPC `-32022` (`UnsupportedProtocolVersionError`).
  - **SEP-2243 HTTP headers:** validates `MCP-Protocol-Version`, `Mcp-Method`, and `Mcp-Name` (supporting Base64 sentinel decoding) against the JSON-RPC envelope, returning `-32020` (`HeaderMismatch`) on mismatch.
  - Unknown methods return HTTP `404` on HTTP transport; `Mcp-Session-Id` is omitted on stateless `2026-07-28` responses.
  - `lebop mcp --remote` automatically mirrors SEP-2243 headers when bridging stdio hosts to a remote HTTP MCP server.
- **Legacy backward compatibility:** full stateful/legacy negotiation for **`2025-11-25`** (legacy default), **`2025-06-18`**, **`2025-03-26`**, and **`2024-11-05`**.

### 3.6 Auth & Parser Scopes
- **Personal API Key (PAK) first** — `core/graphql.zig` sends raw `Authorization: <token>` for `lin_api_` keys and `Authorization: Bearer <token>` for all other tokens. Native `~/.lebop/auth.json` uses schema v2 (`workspaces`, `default`, mode `0600`) with `LEBOP_WORKSPACE` / `LINEAR_API_KEY` / `LEBOP_SANDBOX_TOKEN` overrides.
- **YAML (`core/yaml.zig`):** strict documented subset (`MAX_DEPTH = 64`, block/flow mappings & sequences, quoted strings, block scalars `|`/`>`, scalars, comments — no anchors/aliases or multi-document streams) + surgical line-preserving patcher for `~/.lebop/config.yaml`.
- **Regex (`core/regex.zig` for `R002`):** linear-time PikeVM engine (`MAX_DEPTH = 64`, reusable `Matcher`, ReDoS-safe in Workers). `R001` uses plain prefix scanning with no regex.

---

## 4. AXI Upgrades Locked for v2

All 6 upgrades preserve `schema_version: 2`, TOON default encoding on CLI, and compact JSON on MCP:

1. **Multi-field CLI `set`** — single-call batch flags (`lebop set TEAM-101 --title ... --priority 1 --estimate 3 --state-id ... --due-date ... --patch-old ... --patch-new ... --lint-fix`) executing 1 mutation in 1 turn.
2. **Batched `show` / `get_issue` + universal `--fields` & `--max-bytes`** — `lebop show TEAM-101 TEAM-102 ...` runs 1 aliased GraphQL query (capped at `MAX_BATCH_SIZE = 50`) and emits tabular TOON; `--fields` projects minimal columns via `FieldMask`; `--max-bytes` overrides the 64 KiB body cap per call.
3. **Surgical `description_patch` edits** — deterministic `{ old, new, replace_all? }` replacements (+ optional `expected_updated_at` CAS) directly on `update_issue` / `set`.
4. **`compact` (3-tool) MCP/DO discovery profile** — `lebop_catalog`, `lebop_schema`, `lebop_call` alongside `core` (17) and `full` (104).
5. **Actionable-only `next[]` & `--omit-nulls`** — emit concrete continuations (cursors, truncation recovery, pending `review_id`, error hints).
6. **Inline `--lint-fix`** — optional mechanical application of safe Linear renderer rules (`L001`, `L002`, `L006`) before mutating.

---

## 5. `LebopWorkspaceDO` & Edge Hardening (`@lebop/cloudflare`)

Bundled as a composable runtime (`createLebopRuntime(sql, env, { tablePrefix: "lebop_" })`) wrapped by `export class LebopWorkspaceDO extends DurableObject`:

### SQLite Tables (prefixed `lebop_`)
- `lebop_entities(kind, id, identifier, team_key, updated_at, json_payload, synced_at)` — hot workspace mirror hydrated with canonical Zig `issue_shell` records via chunked `transactionSync` upserts
- `lebop_recent_mutations(entity_id, fingerprint, expires_at)` — self-echo suppression for Linear webhooks
- `lebop_leases(entity_id, holder_id, acquired_at, expires_at)` — atomic single-threaded SQLite work leases (re-entrant renewal for same holder; TTL clamped `1_000..3_600_000 ms`, default `300_000 ms`)
- `lebop_rate_limits(workspace, json_state, updated_at)` — active cross-request API budget governor persisted via `Governor` snapshots
- `lebop_reviews(review_id, content_hash, changes_json, status, created_at, applied_at)` — hash-locked reviewed publish store
- `lebop_kv_cache(cache_key, tag, json_payload, expires_at)` — 5-minute TTL cache for slow-changing workspace metadata (`teams`, `projects`, `labels`, `workflow_states`, `documents`), invalidated on local mutations & webhooks with periodic TTL pruning
- `lebop_events(seq, event_type, entity_id, identifier, payload_json, created_at)` — normalized webhook event log for agent wakeups (bounded to 5,000 rows)
- `lebop_meta(key, value)` — durable metadata key-value store (schema/migration bookkeeping)

### Stateless Edge Hardening (`cloudflare/src/index.ts` & `wrangler.jsonc`)
- **`preview_urls: false`** in `wrangler.jsonc` — prevents historical Worker versions from being exposed on `*.workers.dev` with live secrets.
- **Fail-closed stateless edge gate (`cloudflare/src/index.ts`, before `idFromName()`):**
  - `POST /webhooks/linear`: validates 64-hex `Linear-Signature`, enforces `4 MiB` body limit (`413`), resolves workspace slug, and enforces `isAllowedWorkspace` (`404` on unknown workspace) before waking any DO; full HMAC-SHA256 verification + 5-minute replay check runs inside Wasm (`lebop_ingest_webhook_raw`).
  - `POST /mcp`, `POST /rpc`, `/events`, `/leases`: enforces timing-safe bearer auth (`LEBOP_REMOTE_TOKEN`) and workspace allowlist (`isAllowedWorkspace`) at the stateless edge before touching any DO.
  - `GET /health`: unauthenticated requests return minimal `{ ok: true, service: "lebop-workspace" }` with zero DO wake and zero stats leak; authenticated requests forward to the allowlisted DO for full stats.
- **DO request boundary caps (`LebopWorkspaceDO`):** enforces `4 MiB` request body caps (`413` on overflow) on authenticated `/mcp`, `/rpc`, and `/leases`, plus `MAX_MCP_BATCH = 20` (concurrency 4) on `/mcp`.
- **Opaque wildcard Workers Route (`cloudflare/deploy.mjs`):** supports `LEBOP_WORKER_ROUTE` / `LEBOP_ZONE_NAME` (inheriting zone Universal SSL with zero per-subdomain Certificate Transparency entries), `LEBOP_CUSTOM_DOMAIN`, and `LEBOP_DISABLE_WORKERS_DEV=1`.
- **Cloudflare Access Service Auth client headers:** optional `CF_ACCESS_CLIENT_ID` + `CF_ACCESS_CLIENT_SECRET_FILE` / `CF_ACCESS_CLIENT_SECRET` (with an Access Bypass policy strictly on `/webhooks/linear`) supported across `cloudflare/scripts_util.mjs`, `cloudflare/sync-agy-mcp.mjs`, live Cloudflare test suites (`live-cf.mjs`, `live-webhook.mjs`), and native CLI/MCP (`--remote`).

### RPC & HTTP Endpoints
- **Workers RPC:** `listTools(profile, policy)`, `invoke(op, args, policy)`, `claimLease(...)`, `releaseLease(...)`, `drainEvents(sinceSeq)`, `getStats()`
- **HTTP:** `POST /mcp` (Dual-Era Streamable HTTP MCP), `POST /rpc` (remote CLI `--remote`), `POST /webhooks/linear`, `GET /events`, `POST /leases`, `GET /health`
- **Freshness model:** reads check the hot DO SQLite mirror by default when populated, with `fresh: true` forcing live GraphQL and automatic transparent fallback to live GraphQL when webhooks are not configured.
