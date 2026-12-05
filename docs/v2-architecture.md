# lebop v2 Architecture — Zig `std`-Only Library, Native CLI/MCP & Cloudflare Durable Object WASM

**Status:** Live (`v0.2.0` pure-Zig cutover complete on Zig `0.17.1`, legacy TS/Bun removed)

---

## 1. Goals & Hard Budgets

`lebop` v2 is a **library-first, zero-third-party-dependency** Zig implementation of the agentic Linear control plane, compiling from one pure Sans-IO core into:

1. **`lebop_core` (Zig module)** — zero OS/network imports; compiles identically for native and `wasm32-freestanding`.
2. **`lebop` (native static binary)** — standalone CLI + stdio MCP server using Zig `std.http.Client` + `std.crypto.tls` + `std.Io` + `~/.lebop/` storage (with optional `--remote <url>` mode to route through `LebopWorkspaceDO`).
3. **`lebop.wasm` (`wasm32-freestanding`)** — embeddable Wasm module optimized with `-Doptimize=ReleaseSmall` + `wasm-opt -Oz` for Cloudflare Workers & Durable Objects.
4. **`@lebop/cloudflare` (`cloudflare/`)** — self-contained TypeScript Durable Object adapter (`LebopWorkspaceDO`) exposing Workers RPC, Streamable HTTP MCP, Linear webhook ingestion, hot DO SQLite mirror, atomic issue leases, and global rate-limit governance.

### CI Budgets & v0.2.0 Measurements

| Metric | Hard CI Budget | Measured (`v0.2.0`, 108 ops / 103-tool v0.1.1 parity) |
| :--- | :--- | :--- |
| Native binary (`ReleaseSmall`, stripped, no unwind tables) | < 1.2 MiB | ~925 KiB (darwin-arm64) / ~925 KiB–1.06 MiB across 4-target matrix (static PIE on Linux) |
| `lebop.opt.wasm` (`ReleaseSmall` + `wasm-opt -Oz`) | < 340 KiB raw / < 130 KiB gz | ~294 KiB raw / ~111 KiB gz (4 initial pages / 256 KiB linear memory) |
| Cold CLI startup (`lebop --version`) | < 5 ms | ~2.1 ms median |
| Steady MCP stdio RSS | < 10 MiB | ~2.0 MiB |
| External Zig dependencies | **0** (`std` only) | **0** (`std` only) |
| Deprecated Linear GraphQL fields used | **0** | **0** (verified via `zig build schema-check`) |

---

## 2. Package & Directory Layout

```text
build.zig                         # Root Zig 0.17.1 build: lebop_core, native lebop, lebop.wasm, test, e2e, schema-check
build.zig.zon                     # Zero-dependency Zig package manifest (v0.2.0)
src/
├── core/                         # Pure Sans-IO core (0 OS/net imports — compiles native + wasm32)
│   ├── root.zig                  # Public core barrel
│   ├── version.zig               # Version ("0.2.0") + SCHEMA_VERSION = 2
│   ├── errors.zig                # LebopError taxonomy (auth/config/validation/invalid_arguments/cas/network/rate_limit/not_found/permission)
│   ├── json_util.zig             # Zero-float/zero-Dragonbox JSON parser, raw number serializer, non-generic ObjWriter & accessors
│   ├── toon.zig                  # Agent TOON serializer + auto depth/tabular format selector
│   ├── content_size.zig          # UTF-8 byte-cap truncation & content policy (default 64 KiB + per-call max_bytes)
│   ├── rate_limit.zig            # Linear x-ratelimit-* header parser + exponential backoff / retry FSM
│   ├── graphql.zig               # Comptime GraphQL minifier, POST builder, response/error mapper, auth header (PAK vs Bearer)
│   ├── lint.zig                  # Linear renderer rules L001-L006 + repo rules R001 + PikeVM R002 (O(N) streaming fix pass)
│   ├── patch.zig                 # Deterministic search/replace body patching + auto-lint option
│   ├── diff.zig                  # Pure Myers unified diff engine (windowed trace snapshots)
│   ├── plan.zig                  # Declarative markdown plan parser, validator & topo-sort
│   ├── yaml.zig                  # Zero-dep strict YAML subset parser & line-preserving patcher
│   ├── regex.zig                 # Linear-time PikeVM regex engine (reusable Matcher, ReDoS-safe)
│   ├── webhook.zig               # Pure HMAC-SHA256 verification (Linear-Signature + timestamp) + mirror/event normalization
│   ├── ports.zig                 # Step/Effect FSM contract (HttpRequest, HttpResponse, Effect, Store ops)
│   ├── ops.zig                   # Comptime Operation registry (108 ops: compact 3 / core 17 / full 104 + CLI notifications; packed FieldSpec & StaticStringMap lookup)
│   ├── ops_parity_specs.zig      # Comptime specs for full v0.1.1 parity domain operations
│   ├── ops_workspace.zig         # Workspace explore/fetch & plan validation formatters
│   ├── ops_projects.zig          # Project list/get/create/update formatters (zero-deprecation statusId resolution)
│   ├── ops_social.zig            # Comments, history & search formatters
│   ├── ops_domain.zig            # Unified declarative table-driven domain op handlers (84 ops across teams, users, cycles, labels, milestones, docs, initiatives, relations, attachments, views, sessions, lookups)
│   ├── session.zig               # Per-invocation Session engine (ArenaAllocator-owned FSM driving multi-step & 1-RTT ops)
│   └── mcp_proto.zig             # Transport-agnostic JSON-RPC 2.0 MCP router (compact / core / full profiles + strict validator)
├── adapters/
│   ├── native.zig                # Native adapters barrel
│   ├── native_http.zig           # std.http.Client + std.crypto.tls + remote RPC/MCP HTTP bridge (reusable decompress buffer + fast terminal-effect slicing)
│   ├── native_fs.zig             # ~/.lebop/ auth.json v2 + config + cache + publish reviews + atomic writes
│   └── wasm_abi.zig              # 7-symbol wasm32-freestanding ABI (per-handle ArenaAllocator, DO re-entrancy safe)
└── bin/
    ├── main.zig                  # CLI + `lebop mcp` + optional `--remote` entrypoint
    ├── cli.zig                   # Comptime-driven CLI dispatcher, dense TOON help, per-command --help, multi-field `set`
    ├── cli_flags.zig             # Declarative FlagParser & comptime CMD_TABLE covering all CLI verbs & subcommands
    ├── local_ops.zig             # Native local-FS / batched `plan.*` / `cache.push` / auth / config executor shared by CLI & MCP
    └── mcp_stdio.zig             # Single-parse stdio MCP loop (cached tools/list + auth cache) + remote HTTP proxy
tests/
├── test_util.zig                 # Shared `.env.local` loader for pure-Zig integration suites
├── e2e.zig                       # Pure-Zig black-box E2E harness (offline CLI/MCP/size/perf + --live sandbox)
└── schema_check.zig              # Pure-Zig Linear GraphQL introspection & @linear/sdk SDL deprecation auditor
cloudflare/
├── wrangler.jsonc                # Single Worker exporting LebopWorkspaceDO (SQLite migrations)
├── package.json                  # Wrangler + deploy/test scripts (isolated from Zig root)
├── scripts_util.mjs              # Shared `.env.local` loader for deploy & test scripts
├── deploy.mjs                    # Automated deploy + secret sync helper
├── sync-agy-mcp.mjs              # Local Antigravity MCP config helper
├── src/
│   ├── wasm_host.ts              # Instantiates lebop.wasm, drives Step/Effect loop via fetch() + setTimeout(), handles trap/memory recycling
│   ├── sqlite_mirror.ts          # DO SQLite tables (`lebop_*`, incl. `lebop_kv_cache`), indexed mirror queries, echo dedupe, atomic leases
│   ├── durable_object.ts         # Composable `createLebopRuntime` + `LebopWorkspaceDO` (Workers RPC, MCP HTTP, Webhooks, parallel read-only batches)
│   └── index.ts                  # Worker router (`/webhooks/linear`, `/mcp`, `/rpc`, `/health`)
└── tests/
    ├── wasm.mjs                  # Raw Wasm ABI + concurrent re-entrancy test
    ├── workerd.mjs               # Local workerd Durable Object suite
    ├── live-cf.mjs               # Deployed Worker E2E suite
    └── live-webhook.mjs          # Deployed Worker live Linear webhook round-trip
```

---

## 3. Core Architecture Contracts

### 3.1 Explicit Effect / Step Machine (`core/ports.zig` & `core/session.zig`)

Every operation executes inside a heap-owned `Session` with its **own `std.heap.ArenaAllocator`**. Nothing in `core/` calls sockets, timers, or POSIX APIs directly.

```text
Host calls:
  handle = session_start(op_or_mcp_json)
  loop:
    effect_json = session_step(handle, host_reply_json)
    match effect.kind:
      "http_batch" -> host executes reqs in parallel (Promise.all(fetch) on CF; Io.Group on native)
      "sleep"      -> host sleeps duration_ms (setTimeout on CF; io.sleep on native)
      "done"       -> return effect.payload (schema_version: 2 envelope / MCP response)
      "error"      -> return structured error envelope
  finally:
    session_destroy(handle)   // O(1) arena teardown
```

**Why this contract:**
- **100% Cloudflare Workers & Durable Object safe** — zero dependence on JSPI compatibility flags; multiple concurrent DO requests interleave safely across `await fetch()` because every `handle` has an isolated `ArenaAllocator` backed by `std.heap.wasm_allocator`.
- **Natural parallel fan-out** — `.http_batch` drives `Promise.all(fetch)` in Workers and `std.Io.Group` on native from the exact same Zig state machine.
- **Deterministic zero-network unit tests** — tests drive `session_step` directly with synthetic HTTP responses and clock ticks.

### 3.2 `wasm32-freestanding` Export Surface (`adapters/wasm_abi.zig`)

Only **7 symbols** are exported via `export_symbol_names` (enabling dead-code stripping):

| Export | Signature | Purpose |
| :--- | :--- | :--- |
| `lebop_alloc` | `(len: usize) -> ?[*]u8` | Allocate UTF-8 slice in Wasm linear memory |
| `lebop_free` | `(ptr: [*]u8, len: usize) -> void` | Release host-allocated buffer |
| `lebop_manifest` | `(profile_ptr, profile_len) -> u64` | Returns `(ptr << 32) \| len` of comptime JSON tool catalog (`compact` / `core` / `full`) |
| `lebop_session_start` | `(req_ptr, req_len) -> u32` | Allocates isolated `Session` handle (op invocation or MCP JSON-RPC request) |
| `lebop_session_step` | `(handle: u32, reply_ptr, reply_len) -> u64` | Advances FSM; returns `(ptr << 32) \| len` of Effect JSON |
| `lebop_session_destroy` | `(handle: u32) -> void` | Destroys handle + its entire `ArenaAllocator` |
| `lebop_ingest_webhook` | `(req_ptr, req_len) -> u64` | Pure sync HMAC-SHA256 verification + mirror mutation & normalized `PlakEvent` JSON |

*(Note: packed `(ptr << 32) | len` return values live in the session arena or a returned `lebop_alloc` slice documented per call; host frees non-session buffers via `lebop_free`.)*

### 3.3 Comptime Single-Source-of-Truth (`core/ops.zig`)

Each operation defines one comptime descriptor (`id`, `domain`, `cli_command`, `mcp_tool`, `profile`, `safety`, `Input` struct) which drives:
- Strict JSON decoding that rejects unrecognized keys with structured `invalid_arguments` + `issues[]` paths (replacing Zod + `findStrippedKeys`)
- Comptime-generated MCP `inputSchema` JSON Schema (emitted into `.rodata`, zero startup allocation)
- Progressive discovery profiles:
  - `compact` (3 meta-tools: `lebop_catalog`, `lebop_schema`, `lebop_call` — ~300 tokens base prompt cost, ideal for `plakous-compose`)
  - `core` (17 core coding/planning tools — default MCP profile)
  - `full` (all 104 MCP tools — **103/103** exact `v0.1.1` parity + `list_users`, plus CLI-only `notifications`)
- Safety gating (`read_only`, `destructive`, `idempotent`, `confirm`) enforced generically by `LebopWorkspaceDO` without coupling `lebop` to `plak` subagent concepts.

### 3.4 Auth Model
- **Personal API Key (PAK) first** — no OAuth install flow or `actor=app` hosting in CLI.
- Universal 3-line auth header formatter in `core/graphql.zig`: `lin_api_` prefix sends raw `Authorization: <token>`, all other tokens send `Authorization: Bearer <token>` (preserves `@schpet/linear-cli` OAuth import compatibility and leaves the door open for a future Cloudflare-only `actor=app` add-on).
- Native `~/.lebop/auth.json` stays 100% compatible with schema v2 (`workspaces`, `default`) and `LEBOP_WORKSPACE` / `LEBOP_SANDBOX_TOKEN`.

### 3.5 Zero-Dep Parser Scopes (Phase 2)
- **YAML (`core/yaml.zig`):** Strict documented subset (block/flow mappings & sequences, quoted strings, block scalars `|`/`>`, scalars, comments — no anchors/aliases `&`/`*` or multi-document streams) + surgical line-preserving patcher for `~/.lebop/config.yaml`.
- **Regex (`core/regex.zig` for `R002`):** Linear-time PikeVM engine (`.`, `*`, `+`, `?`, `{m,n}`, `[...]`, `\d`, `\w`, `\s`, `\b`, `^`, `$`, `(...)` + `$1..$9` substitution — no lookarounds/backreferences; ReDoS-safe in Cloudflare Workers). `R001` uses plain prefix scanning with no regex.

---

## 4. AXI Upgrades Locked for v2

All 6 upgrades preserve `schema_version: 2`, TOON default encoding, and drop-in CLI/MCP wire parity:

1. **Multi-field CLI `set`** — single-call batch flags (`lebop set TEAM-101 --title ... --priority 1 --estimate 3 --state-id ... --due-date ... --patch-old ... --patch-new ... --lint-fix`) executing 1 mutation in 1 turn.
2. **Batched `show` / `get_issue` + universal `--fields` & `--max-bytes`** — `lebop show TEAM-101 TEAM-102 ...` runs 1 aliased GraphQL query and emits tabular TOON; `--fields` projects minimal columns; `--max-bytes` overrides the 64 KiB body cap per call.
3. **Surgical `description_patch` edits** — deterministic `{ old, new }` replacements (+ optional `expected_updated_at` CAS) directly on `update_issue` / `set` to avoid re-sending multi-kilobyte markdown bodies.
4. **`compact` (3-tool) MCP/DO discovery profile** — `lebop_catalog`, `lebop_schema`, `lebop_call` alongside `core` (17) and `full` (104).
5. **Actionable-only `next[]` & omit-null on non-tabular objects** — emit concrete continuations (cursors, truncation recovery, pending `review_id`, error hints) and keep generic stubs opt-in/compat-clean so agents stop burning tokens on dead keys.
6. **Inline `--lint-fix`** — optional mechanical application of safe Linear renderer rules (`L001`, `L002`, `L006`) before mutating.

---

## 5. `LebopWorkspaceDO` Contract (`@lebop/cloudflare`)

Bundled as a composable runtime (`createLebopRuntime(sql, env, { tablePrefix: "lebop_" })`) wrapped by `export class LebopWorkspaceDO extends DurableObject`:

### SQLite Tables (prefixed `lebop_`)
- `lebop_entities(kind, id, identifier, team_key, updated_at, json_payload, synced_at)` — hot workspace mirror (issues, projects, teams, comments, labels)
- `lebop_recent_mutations(entity_id, fingerprint, expires_at)` — self-echo suppression for Linear webhooks
- `lebop_leases(entity_id, holder_id, acquired_at, expires_at)` — atomic single-threaded SQLite work leases
- `lebop_rate_limits(workspace, json_state, updated_at)` — global per-workspace API budget governor
- `lebop_reviews(review_id, status, json_payload, created_at)` — reviewed publish store
- `lebop_kv_cache(cache_key, tag, json_payload, expires_at)` — 5-minute TTL cache for slow-changing workspace metadata (`teams`, `projects`, `labels`, `workflow_states`, `documents`), invalidated on local mutations & webhooks
- `lebop_events(seq, event_type, entity_id, payload_json, created_at)` — normalized webhook event log for Root Agent wakeups (bounded to 5,000 rows)

### RPC & HTTP Endpoints
- **Workers RPC:** `listTools(profile, policy)`, `invoke(op, args, policy)`, `claimLease(...)` (re-entrant renewal for same holder), `releaseLease(...)`, `drainEvents(sinceSeq)`
- **HTTP:** `POST /mcp` (Streamable HTTP MCP, bearer-protected via `LEBOP_REMOTE_TOKEN`), `POST /rpc` (remote CLI `--remote` transport), `POST /webhooks/linear` (HMAC-SHA256 verified via `lebop_ingest_webhook`), `GET /health`
- **Freshness model:** Reads check the hot DO SQLite mirror by default (when mirror is populated & within freshness policy), with `fresh: true` forcing live GraphQL and automatic transparent fallback to live GraphQL when webhooks are not yet configured.
