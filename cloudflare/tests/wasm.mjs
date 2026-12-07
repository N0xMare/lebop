import { createHash, createHmac } from "node:crypto";
import { readFileSync } from "node:fs";
import { resolve } from "node:path";
import { loadDotEnv } from "../scripts_util.mjs";
import { LebopSqliteMirror } from "../src/sqlite_mirror.ts";
import { LebopWasmHost } from "../src/wasm_host.ts";

const wasmPath = process.env.LEBOP_WASM_PATH
  ? resolve(process.env.LEBOP_WASM_PATH)
  : resolve(import.meta.dir, "../../zig-out/wasm/lebop.opt.wasm");
const wasmBytes = readFileSync(wasmPath);

function assert(cond, msg) {
  if (!cond) throw new Error(`Assertion failed: ${msg}`);
}

function sha256(text) {
  return createHash("sha256").update(text).digest("hex");
}

function createBunSqlAdapter(db, counters = { writes: 0 }) {
  return {
    exec(query, ...bindings) {
      if (bindings.length === 0 && query.includes("CREATE TABLE")) {
        db.exec(query);
        return { toArray: () => [] };
      }
      const trimmed = query.trim().toUpperCase();
      if (trimmed.startsWith("SELECT")) {
        const rows = db.query(query).all(...bindings);
        return { toArray: () => rows };
      }
      counters.writes += 1;
      db.query(query).run(...bindings);
      return { toArray: () => [] };
    },
  };
}

// 1. Instantiate optimized freestanding WASM module
const t0 = performance.now();
const host = await LebopWasmHost.instantiate(wasmBytes);
const instantiateMs = performance.now() - t0;

// 2. Verify all 3 progressive manifest profiles + canonical op_aliases from Zig
const compact = host.manifest("compact");
const core = host.manifest("core");
const full = host.manifest("full");
assert(compact.tools.length === 3, `expected 3 compact tools, got ${compact.tools.length}`);
assert(core.tools.length === 17, `expected 17 core tools, got ${core.tools.length}`);
assert(full.tools.length === 104, `expected 104 full tools, got ${full.tools.length}`);
assert(
  full.op_aliases?.list_projects === "projects.list" &&
    full.op_aliases?.get_viewer === "users.viewer" &&
    full.op_aliases?.create_relation === "relations.create" &&
    full.op_aliases?.validate_plan === "plan.validate" &&
    full.op_aliases?.soft_delete_project === "projects.delete" &&
    full.op_aliases?.soft_delete_document === "documents.delete" &&
    full.op_aliases?.list_workflow_states === "teams.workflow_states",
  `unexpected full.op_aliases: ${JSON.stringify({
    list_projects: full.op_aliases?.list_projects,
    get_viewer: full.op_aliases?.get_viewer,
    create_relation: full.op_aliases?.create_relation,
    validate_plan: full.op_aliases?.validate_plan,
  })}`,
);

// 3. Verify sync op (lint_text) + payloadRaw passthrough + compact meta_call
const lintRes = await host.runSession({
  op: "lint.text",
  arguments: { content: "| A | B |\n|---|---|\n| 1. one | - two |\nTitle\n---", fix: true },
});
assert(!lintRes.isError, "lint.text should succeed");
assert(lintRes.payload.fixed === true, "lint.text should apply fixes");
assert(lintRes.payload.remaining_warning_count === 0, "all fixable warnings should clear");
assert(
  typeof lintRes.payloadRaw === "string" &&
    JSON.parse(lintRes.payloadRaw).fixed === true,
  "runSession should expose payloadRaw for zero-reparse passthrough",
);

const metaCall = await host.runSession({
  op: "lebop_call",
  arguments: { op: "lint_text", arguments: { content: "hi\n---", fix: true } },
});
assert(
  !metaCall.isError && metaCall.payload.fixed === true,
  "lebop_call meta dispatch should succeed",
);

// 4. Verify strict unknown-key rejection & read_only policy gate
const badKey = await host.runSession({
  op: "issues.list",
  arguments: { bogus_field: 123 },
});
assert(
  badKey.isError && badKey.payload.error.code === "invalid_arguments",
  "unknown key must fail with invalid_arguments",
);

const roBlocked = await host.runSession({
  op: "issues.update",
  read_only: true,
  arguments: { identifier: "LEB-1", title: "nope" },
});
assert(
  roBlocked.isError && roBlocked.payload.error.code === "permission_error",
  "read_only policy must block mutations",
);

// 5. Verify HMAC-SHA256 webhook verification + replay window + canonical issue_shell with SHA-256 description_hash
const secret = "whsec_local_e2e";
const webhookDesc = "Canonical shell body with unicode café & quotes \"ok\"";
const rawBody = JSON.stringify({
  action: "update",
  type: "Issue",
  url: "https://linear.app/leb/issue/LEB-99/wasm-webhook",
  webhookTimestamp: 1733300000000,
  actor: { id: "user-1" },
  data: {
    id: "iss-99",
    identifier: "LEB-99",
    title: "WASM webhook",
    description: webhookDesc,
    priority: 2,
    state: { id: "st-1", name: "In Progress", type: "started" },
    labels: [{ name: "bug" }],
    updatedAt: "2026-12-04T12:00:00Z",
  },
});
const sig = createHmac("sha256", secret).update(rawBody).digest("hex");
const okHook = host.ingestWebhook({
  secret,
  signature: sig,
  raw_body: rawBody,
  now_ms: 1733300005000,
});
assert(
  okHook.ok &&
    okHook.verified &&
    okHook.identifier === "LEB-99" &&
    okHook.mirror_action === "upsert",
  "valid webhook failed",
);
assert(
  okHook.issue_shell?.description === webhookDesc &&
    okHook.issue_shell?.metadata?.identifier === "LEB-99" &&
    okHook.issue_shell?.metadata?._server?.description_hash === sha256(webhookDesc) &&
    okHook.issue_shell?.metadata?._server?.url === "https://linear.app/leb/issue/LEB-99/wasm-webhook",
  `canonical issue_shell mismatch: ${JSON.stringify(okHook.issue_shell)}`,
);

const badHook = host.ingestWebhook({
  secret,
  signature: "0".repeat(64),
  raw_body: rawBody,
  now_ms: 1733300005000,
});
assert(
  !badHook.ok && !badHook.verified && badHook.error_code === "invalid_signature",
  "bad sig should fail",
);

const staleHook = host.ingestWebhook({
  secret,
  signature: sig,
  raw_body: rawBody,
  now_ms: 1733300900000,
});
assert(!staleHook.ok && staleHook.error_code === "stale_timestamp", "stale timestamp should fail");

// 6. Verify 16 CONCURRENT interleaved sessions (4 pooled + 12 heap fallback — DO re-entrancy stress test!)
//    Each session runs 2 steps with randomized async fetch delays + retry on one session!
let attemptsForSession3 = 0;
const concurrentResults = await Promise.all(
  Array.from({ length: 16 }, (_, idx) =>
    host.runSession({
      op: "issues.get",
      token: "lin_api_mock",
      workspace: "lebop-playground",
      arguments: { identifier: `LEB-${idx + 1}`, include_relations: false },
      sleepImpl: async () => {},
      fetchImpl: async () => {
        await new Promise((r) => setTimeout(r, (16 - idx) * 2));
        if (idx === 3 && attemptsForSession3++ === 0) {
          return new Response("{}", { status: 429, headers: { "retry-after": "1" } });
        }
        return new Response(
          JSON.stringify({
            data: {
              a0: {
                id: `uuid-${idx + 1}`,
                identifier: `LEB-${idx + 1}`,
                title: `Concurrent Issue #${idx + 1}`,
                description: `Body for ${idx + 1}`,
                priority: 2,
                estimate: null,
                url: `https://linear.app/test/issue/LEB-${idx + 1}`,
                updatedAt: "2026-12-04T12:00:00Z",
                state: { id: "s1", name: "Todo", type: "unstarted" },
                assignee: null,
                project: null,
                projectMilestone: null,
                cycle: null,
                team: { id: "t1", key: "LEB" },
                parent: null,
                labels: { nodes: [] },
              },
            },
          }),
          {
            status: 200,
            headers: {
              "content-type": "application/json",
              "x-ratelimit-requests-remaining": String(1500 - idx),
            },
          },
        );
      },
    }),
  ),
);

for (let i = 0; i < 16; i++) {
  const r = concurrentResults[i];
  assert(!r.isError, `concurrent session ${i} errored: ${JSON.stringify(r.payload)}`);
  assert(
    r.payload.issue.metadata.identifier === `LEB-${i + 1}`,
    `memory aliasing detected on session ${i}: got ${r.payload.issue.metadata.identifier}`,
  );
}
assert(attemptsForSession3 === 2, "session 3 should have retried after 429");

// 6b. Verify raw-body fast path handles UTF-8 / quotes / backslashes AND network-error retry fallback cleanly
let netErrAttempts = 0;
const utf8Res = await host.runSession({
  op: "issues.get",
  token: "lin_api_mock",
  workspace: "lebop-playground",
  arguments: { identifier: "LEB-42", include_relations: false },
  sleepImpl: async () => {},
  fetchImpl: async () => {
    if (netErrAttempts++ === 0) {
      throw new Error("simulated transient ECONNRESET");
    }
    return new Response(
      JSON.stringify({
        data: {
          a0: {
            id: "uuid-42",
            identifier: "LEB-42",
            title: 'UTF-8 "café" \\ rocket 🚀',
            description: 'Line 1 "quoted" \\ backslash 日本語',
            priority: 1,
            estimate: null,
            url: "https://linear.app/test/issue/LEB-42",
            updatedAt: "2026-12-06T00:00:00Z",
            state: { id: "s1", name: "Todo", type: "unstarted" },
            assignee: null,
            project: null,
            projectMilestone: null,
            cycle: null,
            team: { id: "t1", key: "LEB" },
            parent: null,
            labels: { nodes: [] },
          },
        },
      }),
      { status: 200, headers: { "content-type": "application/json" } },
    );
  },
});
assert(
  !utf8Res.isError &&
    netErrAttempts === 2 &&
    utf8Res.payload.issue?.metadata?.title === 'UTF-8 "café" \\ rocket 🚀' &&
    utf8Res.payload.issue?.description === 'Line 1 "quoted" \\ backslash 日本語',
  `UTF-8 / network-error fallback check failed: ${JSON.stringify(utf8Res.payload)}`,
);

// 6c. Verify session arena pooling prevents linear memory growth across 200 sequential invocations
for (let i = 0; i < 25; i++) {
  await host.runSession({ op: "lint.text", arguments: { content: `warmup ${i}\n---`, fix: true } });
}
const memAfterWarmup = host.memoryBytes();
for (let i = 0; i < 200; i++) {
  const r = await host.runSession({
    op: "lint.text",
    arguments: { content: `pooled check ${i}\n---`, fix: true },
  });
  assert(!r.isError, `pooled session ${i} failed`);
}
assert(
  host.memoryBytes() === memAfterWarmup,
  `arena pooling should hold linear memory steady: warmup=${memAfterWarmup} after=${host.memoryBytes()}`,
);

// 7. Verify SQLite mirror + atomic leases + TTL clamping + echo suppression + indexes + kv_cache using Bun's native SQLite
const { Database } = await import("bun:sqlite");
const db = new Database(":memory:");
const writeCounter = { writes: 0 };
const sqlAdapter = createBunSqlAdapter(db, writeCounter);
const mirror = new LebopSqliteMirror(sqlAdapter, "lebop_");
const l1 = mirror.claimLease("LEB-99", "session-A", 60_000, 1000);
assert(l1.acquired === true, "session-A should acquire lease");
const l2 = mirror.claimLease("LEB-99", "session-B", 60_000, 2000);
assert(
  l2.acquired === false && l2.current_holder === "session-A",
  "session-B must be blocked by active lease",
);
assert(mirror.releaseLease("LEB-99", "session-B") === false, "non-holder cannot release lease");
assert(mirror.releaseLease("LEB-99", "session-A") === true, "holder should release lease");
const l3 = mirror.claimLease("LEB-99", "session-B", 60_000, 3000);
assert(l3.acquired === true, "session-B should acquire after release");

// Verify lease TTL clamping [1_000, 3_600_000]
const lMax = mirror.claimLease("TTL-MAX", "holder-1", 999_999_999_999, 10_000);
assert(
  lMax.acquired && lMax.expires_at === 10_000 + 3_600_000,
  `expected max lease TTL clamp to 3_600_000, got ${lMax.expires_at - 10_000}`,
);
const lMin = mirror.claimLease("TTL-MIN", "holder-1", -5, 10_000);
assert(
  lMin.acquired && lMin.expires_at === 10_000 + 1_000,
  `expected min lease TTL clamp to 1_000, got ${lMin.expires_at - 10_000}`,
);

// Verify case-insensitive indexed getIssue, UUID seek, resolveIssueUuid, and getIssuesBatch
const uuid1 = "00000000-0000-0000-0000-000000000001";
const uuid2 = "00000000-0000-0000-0000-000000000002";
mirror.upsertEntity({
  kind: "issue",
  id: uuid1,
  identifier: "leb-1",
  team_key: "leb",
  updated_at: "2026-12-04T12:00:00Z",
  json_payload: JSON.stringify({ metadata: { identifier: "LEB-1", title: "First" }, description: "Body 1" }),
});
mirror.upsertEntity({
  kind: "issue",
  id: uuid2,
  identifier: "LEB-2",
  team_key: "LEB",
  updated_at: "2026-12-04T12:01:00Z",
  json_payload: JSON.stringify({ metadata: { identifier: "LEB-2", title: "Second" }, description: "Body 2" }),
});
assert(mirror.getIssue("leb-1")?.metadata?.identifier === "LEB-1", "lowercase leb-1 must find LEB-1");
assert(mirror.getIssue(uuid1)?.metadata?.identifier === "LEB-1", "UUID PK seek must find LEB-1");
assert(mirror.resolveIssueUuid("leb-1") === uuid1, "resolveIssueUuid must resolve leb-1 to UUID");
const batchIssues = mirror.getIssuesBatch(["leb-1", uuid2]);
assert(
  batchIssues.size === 2 &&
    batchIssues.get("leb-1")?.metadata?.identifier === "LEB-1" &&
    batchIssues.get(uuid2)?.metadata?.identifier === "LEB-2",
  "getIssuesBatch must return all requested issues",
);
const planRows = db
  .query("EXPLAIN QUERY PLAN SELECT json_payload FROM lebop_entities WHERE kind = 'issue' AND identifier = ? LIMIT 1")
  .all("LEB-1");
assert(
  JSON.stringify(planRows).includes("lebop_entities_ident_idx"),
  `expected indexed seek on lebop_entities_ident_idx, got ${JSON.stringify(planRows)}`,
);

// Verify read-first consumeSelfEcho (ZERO writes on miss!) + match suppression + expiry
const writesBeforeMiss = writeCounter.writes;
assert(
  mirror.consumeSelfEcho("nonexistent-fp", 2000) === false,
  "consumeSelfEcho miss must return false",
);
assert(
  writeCounter.writes === writesBeforeMiss,
  `consumeSelfEcho miss must execute ZERO writes (delta=${writeCounter.writes - writesBeforeMiss})`,
);
mirror.recordMutationFingerprint("iss-99", okHook.fingerprint, 60_000, 1000);
assert(
  mirror.consumeSelfEcho(okHook.fingerprint, 2000) === true,
  "echo suppression should consume matching fingerprint",
);
assert(
  mirror.consumeSelfEcho(okHook.fingerprint, 2000) === false,
  "consumed fingerprint should not fire twice",
);
mirror.recordMutationFingerprint("iss-exp", "expired-fp", 500, 1000);
assert(
  mirror.consumeSelfEcho("expired-fp", 2000) === false,
  "expired fingerprint must return false",
);

// Verify kv_cache TTL, tag invalidation, and clearCache()
mirror.setCache("ws:teams.list:{}", "teams", { teams: [{ key: "LEB" }] }, 300_000, 10_000);
mirror.setCache("ws:labels.list:{}", "labels", { labels: [] }, 300_000, 10_000);
assert(mirror.getCache("ws:teams.list:{}", 20_000)?.teams?.length === 1, "kv_cache hit failed");
assert(mirror.getCache("ws:teams.list:{}", 400_000) === null, "kv_cache expired read must return null");
mirror.invalidateCacheTag("teams");
assert(mirror.getCache("ws:teams.list:{}", 20_000) === null, "invalidateCacheTag must clear tag");
assert(mirror.getCache("ws:labels.list:{}", 20_000) !== null, "other cache tags should survive");
mirror.clearCache();
assert(mirror.getCache("ws:labels.list:{}", 20_000) === null, "clearCache must clear all tags");

// Verify >100-item chunked getIssuesBatch (stays safely under DO SQLite's 100-variable bind limit!)
const bulkDb = new Database(":memory:");
const bulkSql = {
  exec(query, ...bindings) {
    if (bindings.length > 100) {
      throw new Error(`Exceeded DO SQLite 100-variable bind limit: ${bindings.length}`);
    }
    if (bindings.length === 0 && query.includes("CREATE TABLE")) {
      bulkDb.exec(query);
      return { toArray: () => [] };
    }
    if (query.trim().toUpperCase().startsWith("SELECT")) {
      return { toArray: () => bulkDb.query(query).all(...bindings) };
    }
    bulkDb.query(query).run(...bindings);
    return { toArray: () => [] };
  },
};
const bulkMirror = new LebopSqliteMirror(bulkSql, "lebop_");
const bulkIds = [];
for (let i = 1; i <= 125; i++) {
  const uid = `00000000-0000-4000-8000-${String(i).padStart(12, "0")}`;
  const ident = `LEB-${i}`;
  bulkMirror.upsertEntity({
    kind: "issue",
    id: uid,
    identifier: ident,
    team_key: "LEB",
    updated_at: "2026-12-04T12:00:00Z",
    json_payload: JSON.stringify({ metadata: { identifier: ident, title: `Bulk ${i}` }, description: "" }),
  });
  bulkIds.push(i % 2 === 0 ? uid.toUpperCase() : ident.toLowerCase());
}
const bulkHits = bulkMirror.getIssuesBatch(bulkIds);
assert(bulkHits.size === 125, `expected 125 chunked batch hits, got ${bulkHits.size}`);

// Verify Wasm host health telemetry + deeply nested JSON doesn't trap or poison Wasm host
assert(!host.isPoisoned() && host.memoryBytes() >= 256 * 1024, "host health telemetry invalid");
let deepObj = { leaf: 1 };
for (let d = 0; d < 75; d++) deepObj = { next: deepObj };
const deepRes = await host.runSession({
  op: "raw.graphql",
  token: "lin_api_x",
  arguments: { query: "query { viewer { id } }", variables: deepObj },
});
assert(
  deepRes.isError && !host.isPoisoned(),
  `deeply nested JSON should error cleanly without poisoning Wasm: ${JSON.stringify(deepRes)}`,
);

// Verify single-query stats() shape
const st = mirror.stats(10_500);
assert(
  typeof st.entities === "number" &&
    st.entities === 2 &&
    typeof st.active_leases === "number" &&
    typeof st.events === "number" &&
    typeof st.pending_reviews === "number",
  `unexpected stats() shape: ${JSON.stringify(st)}`,
);

// 7b. Direct DO Runtime unit verification (cold-start single Wasm instantiation, canonical issue_shell
//     mirror write-through, manifest-derived alias resolution, persistent rate-limit governor hydration &
//     pre-flight cooldown, chunked pull.issues transactionSync, and oversized MCP batch guard!)
const compiledWasmModule = new WebAssembly.Module(wasmBytes);
Bun.plugin({
  name: "lebop-test-cf-stubs",
  setup(build) {
    build.onLoad({ filter: /.*/, namespace: "cloudflare" }, () => ({
      contents:
        "export class DurableObject { constructor(ctx, env) { this.ctx = ctx; this.env = env; } }",
      loader: "js",
    }));
    build.onResolve({ filter: /lebop\.wasm$/ }, () => ({
      path: "lebop-wasm-stub",
      namespace: "wasm-stub",
    }));
    build.onLoad({ filter: /.*/, namespace: "wasm-stub" }, () => ({
      exports: { default: compiledWasmModule },
      loader: "object",
    }));
  },
});

const { createLebopRuntime } = await import("../src/durable_object.ts");

const rtDb = new Database(":memory:");
const rtSql = createBunSqlAdapter(rtDb);
const rtEnv = {
  LINEAR_API_KEY: "lin_api_mock",
  LINEAR_WEBHOOK_SECRET: secret,
  LEBOP_DEFAULT_WORKSPACE: "acme",
};

let fakeNow = 1_733_300_005_000;
const sleeps = [];
let mockFetchCount = 0;
let lastFetchBody = "";
let mockRateHeaders = {
  "content-type": "application/json",
  "x-ratelimit-requests-remaining": "1",
  "x-ratelimit-requests-reset": String(fakeNow + 4_000),
};
let txCalls = 0;

const mockFetch = async (_url, init) => {
  mockFetchCount += 1;
  lastFetchBody = String(init?.body ?? "");
  if (lastFetchBody.includes("viewer")) {
    return new Response(
      JSON.stringify({
        data: {
          viewer: { id: "u-1", name: "Ada", email: "ada@example.com", admin: true, active: true },
          organization: { id: "o-1", name: "Acme", urlKey: "acme" },
        },
      }),
      { status: 200, headers: mockRateHeaders },
    );
  }
  if (lastFetchBody.includes("projects(")) {
    return new Response(
      JSON.stringify({
        data: {
          teams: {
            nodes: [
              {
                id: "t-1",
                key: "LEB",
                projects: {
                  nodes: [{ id: "p-1", name: "Core", state: "started", progress: 0.5 }],
                  pageInfo: { hasNextPage: false, endCursor: null },
                },
              },
            ],
          },
        },
      }),
      { status: 200, headers: mockRateHeaders },
    );
  }
  if (lastFetchBody.includes("issueRelationCreate")) {
    return new Response(
      JSON.stringify({
        data: {
          issueRelationCreate: {
            success: true,
            issueRelation: { id: "rel-1", type: "blocks" },
          },
        },
      }),
      { status: 200, headers: { "content-type": "application/json" } },
    );
  }
  if (lastFetchBody.includes("a0:issue") && lastFetchBody.includes("a1:issue")) {
    return new Response(
      JSON.stringify({
        data: {
          a0: {
            id: "10000000-0000-4000-8000-000000000001",
            identifier: "LEB-101",
            title: "Pull A",
            description: "Desc A",
            priority: 2,
            estimate: null,
            url: "https://linear.app/acme/issue/LEB-101",
            updatedAt: "2026-12-06T00:00:00Z",
            state: { id: "s1", name: "Todo", type: "unstarted" },
            assignee: null,
            project: null,
            projectMilestone: null,
            cycle: null,
            team: { id: "t1", key: "LEB" },
            parent: null,
            labels: { nodes: [] },
          },
          a1: {
            id: "10000000-0000-4000-8000-000000000002",
            identifier: "LEB-102",
            title: "Pull B",
            description: "Desc B",
            priority: 3,
            estimate: null,
            url: "https://linear.app/acme/issue/LEB-102",
            updatedAt: "2026-12-06T00:00:00Z",
            state: { id: "s2", name: "In Progress", type: "started" },
            assignee: null,
            project: null,
            projectMilestone: null,
            cycle: null,
            team: { id: "t1", key: "LEB" },
            parent: null,
            labels: { nodes: [] },
          },
        },
      }),
      { status: 200, headers: { "content-type": "application/json" } },
    );
  }
  return new Response(JSON.stringify({ data: {} }), {
    status: 200,
    headers: { "content-type": "application/json" },
  });
};

// Spy on LebopWasmHost.instantiate to prove cold-start instantiates Wasm EXACTLY ONCE!
const origInstantiate = LebopWasmHost.instantiate;
let globalInstantiateCalls = 0;
LebopWasmHost.instantiate = async (...args) => {
  globalInstantiateCalls += 1;
  return origInstantiate.apply(LebopWasmHost, args);
};

try {
  const runtime1 = createLebopRuntime(rtSql, rtEnv, {
    workspaceSlug: "acme",
    transactionSync: (fn) => {
      txCalls += 1;
      return fn();
    },
    fetchImpl: mockFetch,
    sleepImpl: async (ms) => {
      sleeps.push(ms);
    },
    nowImpl: () => fakeNow,
  });

  // Cold-start sequence: MCP initialize + tools/list + parallel read-only batch + webhook + invoke!
  const initOut = await runtime1.handleMcpJsonRpc(
    JSON.stringify({ jsonrpc: "2.0", id: 1, method: "initialize", params: {} }),
  );
  assert(initOut.status === 200, "runtime1 MCP initialize failed");
  const batchOut = await runtime1.handleMcpJsonRpc(
    JSON.stringify([
      { jsonrpc: "2.0", id: 2, method: "ping" },
      {
        jsonrpc: "2.0",
        id: 3,
        method: "tools/call",
        params: { name: "validate_plan", arguments: { files: [] } },
      },
      {
        jsonrpc: "2.0",
        id: 4,
        method: "tools/call",
        params: { name: "lint_text", arguments: { content: "ok" } },
      },
    ]),
  );
  assert(batchOut.status === 200, "runtime1 read-only alias batch failed");

  // Oversized MCP batch (>20) rejected cleanly with -32600
  const oversized = await runtime1.handleMcpJsonRpc(
    JSON.stringify(Array.from({ length: 21 }, (_, i) => ({ jsonrpc: "2.0", id: i + 1, method: "ping" }))),
  );
  assert(
    oversized.status === 400 && JSON.parse(oversized.body).error?.code === -32600,
    `expected -32600 on 21-item MCP batch, got ${oversized.status} ${oversized.body}`,
  );

  // Webhook ingest stores canonical Zig `issue_shell` with `description_hash` (including digit/underscore team key ENG_2-77)
  const eng2Desc = "Webhook shell stored via Zig single source of truth";
  const eng2Raw = JSON.stringify({
    action: "update",
    type: "Issue",
    webhookTimestamp: fakeNow,
    actor: { id: "u-1" },
    data: {
      id: "20000000-0000-4000-8000-000000000077",
      identifier: "ENG_2-77",
      title: "Underscore team key",
      description: eng2Desc,
      priority: 1,
      state: { id: "st-1", name: "Todo", type: "unstarted" },
      updatedAt: "2026-12-06T00:00:00Z",
    },
  });
  const eng2Headers = new Headers({
    "Linear-Signature": createHmac("sha256", secret).update(eng2Raw).digest("hex"),
    "Linear-Event": "Issue",
    "Linear-Delivery": "deliv-eng2",
  });
  const eng2Hook = await runtime1.ingestWebhook(eng2Headers, eng2Raw);
  assert(
    eng2Hook.ok &&
      eng2Hook.issue_shell?.metadata?._server?.description_hash === sha256(eng2Desc),
    "runtime1 webhook should return canonical issue_shell with description_hash",
  );
  const eng2Fetch = await runtime1.invoke("workspace.fetch", { path: "/issues/ENG_2-77" });
  assert(
    !eng2Fetch.isError &&
      eng2Fetch.payload.source === "do_sqlite_mirror" &&
      eng2Fetch.payload.issue?.metadata?._server?.description_hash === sha256(eng2Desc),
    `workspace.fetch /issues/ENG_2-77 should hit mirror with description_hash: ${JSON.stringify(eng2Fetch.payload)}`,
  );

  // Assert EXACTLY ONE cold-start Wasm instantiation across initialize + batch + webhook + invoke!
  assert(
    globalInstantiateCalls === 1 && runtime1.wasmInstantiations() === 1,
    `expected exactly 1 cold-start Wasm instantiation, got global=${globalInstantiateCalls} runtime=${runtime1.wasmInstantiations()}`,
  );

  // Alias resolution via manifest: `list_projects` populates cache under canonical `projects.list`
  mockFetchCount = 0;
  const p1 = await runtime1.invoke("list_projects", { team: "LEB" });
  assert(!p1.isError && mockFetchCount === 1, "list_projects should hit mock Linear once");
  const p2 = await runtime1.invoke("projects.list", { team: "LEB" });
  assert(
    !p2.isError && p2.payload.source === "do_sqlite_cache" && mockFetchCount === 1,
    `projects.list should hit cache populated by list_projects: ${JSON.stringify(p2.payload)}`,
  );

  // Alias `get_viewer` resolves cleanly AND persists low remaining=1 + reset=+4000ms to `lebop_rate_limits`!
  const v1 = await runtime1.invoke("get_viewer", {});
  assert(!v1.isError && v1.payload.viewer?.email === "ada@example.com", "get_viewer alias failed");

  // Chunked batch `pull.issues` write-through inside `transactionSync`
  mockRateHeaders = { "content-type": "application/json" };
  const pullRes = await runtime1.invoke("pull.issues", {
    identifiers: ["LEB-101", "LEB-102"],
    include_comments: false,
    include_relations: false,
  });
  assert(
    !pullRes.isError && txCalls >= 1,
    `pull.issues should write through inside transactionSync: txCalls=${txCalls}`,
  );
  const hit101 = await runtime1.invoke("get_issue", { identifier: "LEB-101" });
  const hit102 = await runtime1.invoke("get_issue", { identifier: "LEB-102" });
  assert(
    hit101.payload.source === "do_sqlite_mirror" && hit102.payload.source === "do_sqlite_mirror",
    "pull.issues chunked upsertEntities should populate DO mirror",
  );

  // Alias `create_relation` resolves to `relations.create` and pre-resolves mirrored identifiers -> UUIDs (1 RTT!)
  const fetchesBeforeRel = mockFetchCount;
  const relRes = await runtime1.invoke("create_relation", {
    identifier: "LEB-101",
    target: "LEB-102",
    type: "blocks",
  });
  assert(
    !relRes.isError &&
      mockFetchCount === fetchesBeforeRel + 1 &&
      lastFetchBody.includes("10000000-0000-4000-8000-000000000001") &&
      lastFetchBody.includes("10000000-0000-4000-8000-000000000002"),
    `create_relation should pre-resolve mirrored UUIDs in 1 RTT (fetches=${mockFetchCount - fetchesBeforeRel})`,
  );

  // Persistent rate-limit governor hydration across DO hibernation/wake!
  // Runtime 2 starts fresh on the SAME SQLite DB (empty in-memory governor) -> MUST hydrate `remaining=1`
  // from `lebop_rate_limits` and sleep 4000ms BEFORE issuing upstream GraphQL call!
  sleeps.length = 0;
  const runtime2 = createLebopRuntime(rtSql, rtEnv, {
    workspaceSlug: "acme",
    fetchImpl: mockFetch,
    sleepImpl: async (ms) => {
      sleeps.push(ms);
    },
    nowImpl: () => fakeNow,
  });
  const v2 = await runtime2.invoke("get_viewer", {});
  assert(!v2.isError, "runtime2 get_viewer should succeed after pre-flight sleep");
  assert(
    sleeps.length === 1 && sleeps[0] === 4_000,
    `runtime2 should hydrate lebop_rate_limits and pre-flight sleep 4000ms, got ${JSON.stringify(sleeps)}`,
  );

  // Verify 429 cooldown persistence across wakes (bounded to <= 60_000ms)
  const rtMirror = new LebopSqliteMirror(rtSql, "lebop_");
  rtMirror.recordRateLimit("acme", { cooldown_until_ms: fakeNow + 120_000 }, fakeNow);
  sleeps.length = 0;
  const runtime3 = createLebopRuntime(rtSql, rtEnv, {
    workspaceSlug: "acme",
    fetchImpl: mockFetch,
    sleepImpl: async (ms) => {
      sleeps.push(ms);
    },
    nowImpl: () => fakeNow,
  });
  await runtime3.invoke("get_viewer", {});
  assert(
    sleeps.length === 1 && sleeps[0] === 60_000,
    `persisted cooldown should be capped at 60_000ms, got ${JSON.stringify(sleeps)}`,
  );

  // Regression: non-idempotent op hitting HTTP 429 returns Zig `rate_limit_error` and MUST
  // persist a cooldown into `lebop_rate_limits` that throttles the next DO wake!
  rtMirror.recordRateLimit("acme", { cooldown_until_ms: 0 }, fakeNow);
  sleeps.length = 0;
  const rateLimitedFetch = async () =>
    new Response(JSON.stringify({ errors: [{ message: "Rate limit exceeded" }] }), {
      status: 429,
      headers: { "Content-Type": "application/json" },
    });
  const runtime4 = createLebopRuntime(rtSql, rtEnv, {
    workspaceSlug: "acme",
    fetchImpl: rateLimitedFetch,
    sleepImpl: async (ms) => {
      sleeps.push(ms);
    },
    nowImpl: () => fakeNow,
  });
  const rlRes = await runtime4.invoke("comments.add", {
    identifier: "10000000-0000-4000-8000-000000000001",
    body: "trigger 429",
  });
  assert(
    rlRes.isError && rlRes.payload?.error?.code === "rate_limit_error",
    `expected rate_limit_error on 429 mutation, got ${JSON.stringify(rlRes.payload)}`,
  );
  sleeps.length = 0;
  const runtime5 = createLebopRuntime(rtSql, rtEnv, {
    workspaceSlug: "acme",
    fetchImpl: mockFetch,
    sleepImpl: async (ms) => {
      sleeps.push(ms);
    },
    nowImpl: () => fakeNow,
  });
  await runtime5.invoke("get_viewer", {});
  assert(
    sleeps.length === 1 && sleeps[0] === 5_000,
    `non-idempotent 429 must persist 5_000ms cooldown across wakes, got ${JSON.stringify(sleeps)}`,
  );

  // Parity: hot-mirror batched issues.get with 51 mirrored identifiers MUST fail closed (MAX_BATCH_SIZE = 50).
  const ids51 = Array.from({ length: 51 }, () => "LEB-101");
  const overBatchRes = await runtime1.invoke("issues.get", { identifiers: ids51 });
  assert(
    overBatchRes.isError && overBatchRes.payload?.error?.code === "validation_error",
    `>50 identifiers on mirror path must fail closed with validation_error, got ${JSON.stringify(overBatchRes.payload)}`,
  );

  // Regression on real wasm32 (usize = u32): max_bytes > 2^32 must fail closed cleanly (never trap/poison Wasm).
  const hugeMaxRes = await host.runSession({
    op: "issues.get",
    token: "lin_api_x",
    arguments: { identifier: "LEB-9", max_bytes: 5_000_000_000 },
  });
  assert(
    hugeMaxRes.isError &&
      !host.isPoisoned() &&
      hugeMaxRes.payload?.error?.code === "invalid_arguments",
    `wasm32 max_bytes > 2^32 should return invalid_arguments without trapping: ${JSON.stringify(hugeMaxRes.payload)}`,
  );
} finally {
  LebopWasmHost.instantiate = origInstantiate;
  rtDb.close();
}

// 8. Optional Live Linear Sandbox E2E through lebop.opt.wasm + host fetch() + SQLite mirror!
let liveSummary = { skipped: true };
if (process.argv.includes("--live")) {
  const envMap = loadDotEnv(resolve(import.meta.dir, "../../.env.local"));
  const token =
    process.env.LINEAR_API_KEY ||
    process.env.LEBOP_SANDBOX_TOKEN ||
    envMap.LINEAR_API_KEY ||
    envMap.LEBOP_SANDBOX_TOKEN;
  const team = process.env.LEBOP_LIVE_TEAM || envMap.LEBOP_LIVE_TEAM || "LEB";
  assert(token, "LINEAR_API_KEY or LEBOP_SANDBOX_TOKEN required for --live");

  const tLive0 = performance.now();
  const liveTeams = await host.runSession({
    op: "teams.list",
    token,
    workspace: "lebop-playground",
    arguments: {},
  });
  assert(
    !liveTeams.isError &&
      Array.isArray(liveTeams.payload.teams) &&
      liveTeams.payload.teams.length > 0,
    `WASM live teams failed: ${JSON.stringify(liveTeams.payload)}`,
  );

  const liveList = await host.runSession({
    op: "issues.list",
    token,
    workspace: "lebop-playground",
    arguments: { team, limit: 3 },
  });
  assert(
    !liveList.isError && Array.isArray(liveList.payload.issues),
    `WASM live list failed: ${JSON.stringify(liveList.payload)}`,
  );

  // Write-through first issue into SQLite mirror & verify <1ms mirror hit!
  let mirrorHitId = null;
  if (liveList.payload.issues.length > 0) {
    const id0 = liveList.payload.issues[0].identifier;
    const liveGet = await host.runSession({
      op: "issues.get",
      token,
      workspace: "lebop-playground",
      arguments: { identifier: id0, include_relations: false },
    });
    assert(
      !liveGet.isError && liveGet.payload.issue?.metadata?.identifier === id0,
      "WASM live get_issue failed",
    );
    const srv = liveGet.payload.issue.metadata._server;
    mirror.upsertEntity({
      kind: "issue",
      id: srv.id,
      identifier: srv.identifier,
      team_key: team,
      updated_at: srv.updated_at,
      json_payload: JSON.stringify(liveGet.payload.issue),
    });
    const mirrored = mirror.getIssue(id0);
    assert(mirrored?.metadata?.identifier === id0, "SQLite mirror round-trip failed");
    mirrorHitId = id0;
  }

  liveSummary = {
    skipped: false,
    teams_count: liveTeams.payload.teams.length,
    issues_listed: liveList.payload.issues.length,
    mirror_hit_id: mirrorHitId,
    total_ms: Number((performance.now() - tLive0).toFixed(2)),
    rate_limit_remaining:
      liveTeams.payload._meta?.linear_api?.rate_limit?.requests?.remaining ?? null,
  };
}

console.log(
  JSON.stringify(
    {
      ok: true,
      wasm_bytes: wasmBytes.length,
      instantiate_ms: Number(instantiateMs.toFixed(2)),
      raw_fast_path: host.hasRawFastPath(),
      concurrent_reentrancy_sessions: 16,
      arena_pool_memory_steady: true,
      cold_start_single_instantiation: true,
      persistent_rate_governor_verified: true,
      manifest_alias_resolution_verified: true,
      canonical_issue_shell_verified: true,
      mirror_stats: mirror.stats(),
      live: liveSummary,
    },
    null,
    2,
  ),
);
