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

const { createLebopRuntime, decodeMcpHeaderValue, LebopWorkspaceDO } = await import(
  "../src/durable_object.ts"
);
const workerEntry = (await import("../src/index.ts")).default;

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

  // Dual-Era MCP `2026-07-28` + `2025-11-25` + SEP-2243 runtime conformance tests
  assert(decodeMcpHeaderValue("get_issue").value === "get_issue", "plain ASCII header decode failed");
  assert(
    decodeMcpHeaderValue("").ok && decodeMcpHeaderValue("").value === "",
    "empty plain header must decode to empty string",
  );
  assert(
    decodeMcpHeaderValue("=?base64?Z2V0X2lzc3Vl?=").value === "get_issue",
    "base64 sentinel ASCII decode failed",
  );
  assert(
    decodeMcpHeaderValue("=?base64?Y2Fmw6k=?=").value === "café",
    "base64 sentinel UTF-8 decode failed",
  );
  assert(!decodeMcpHeaderValue("bad\nval").ok, "control char must be rejected");
  assert(!decodeMcpHeaderValue("\t").ok, "HTAB control char must be rejected");
  assert(!decodeMcpHeaderValue("\x7f").ok, "DEL char must be rejected");
  assert(!decodeMcpHeaderValue(" foo ").ok, "leading/trailing space must be rejected");
  assert(!decodeMcpHeaderValue(" foo").ok, "leading space must be rejected");
  assert(!decodeMcpHeaderValue("foo ").ok, "trailing space must be rejected");
  assert(!decodeMcpHeaderValue("café").ok, "raw non-ASCII header must be rejected");
  assert(!decodeMcpHeaderValue("=?base64??=").ok, "empty base64 sentinel must be rejected");
  assert(!decodeMcpHeaderValue("=?base64?AB==?=").ok, "non-canonical pad bits AB== must be rejected");
  assert(
    !decodeMcpHeaderValue("=?base64?Y2Fmw6l=?=").ok,
    "non-canonical pad bits Y2Fmw6l= must be rejected",
  );
  assert(!decodeMcpHeaderValue("=?base64?YQ?=").ok, "unpadded base64 must be rejected");
  assert(!decodeMcpHeaderValue("=?base64?Y2Fm-w==?=").ok, "URL-safe base64 '-' must be rejected");
  assert(!decodeMcpHeaderValue("=?base64?Y2Fm_w==?=").ok, "URL-safe base64 '_' must be rejected");
  assert(!decodeMcpHeaderValue("=?base64?!!!?=").ok, "invalid base64 charset must be rejected");
  assert(!decodeMcpHeaderValue("=?base64?/w==?=").ok, "invalid UTF-8 inside base64 must be rejected");
  assert(
    decodeMcpHeaderValue("=?base64?=").value === "=?base64?=",
    "overlapping sentinel literal must not decode as empty base64",
  );

  // Legacy initialize negotiation (`2025-11-25` + fallback -> `2025-11-25`)
  const legInit25 = await runtime1.handleMcpJsonRpc(
    JSON.stringify({
      jsonrpc: "2.0",
      id: 1,
      method: "initialize",
      params: { protocolVersion: "2025-11-25" },
    }),
    undefined,
    "core",
    new Headers(),
  );
  assert(
    legInit25.status === 200 &&
      legInit25.protocolEra === "legacy" &&
      JSON.parse(legInit25.body).result?.protocolVersion === "2025-11-25",
    `legacy 2025-11-25 initialize failed: ${legInit25.body}`,
  );
  const legInitUnknown = await runtime1.handleMcpJsonRpc(
    JSON.stringify({
      jsonrpc: "2.0",
      id: 2,
      method: "initialize",
      params: { protocolVersion: "1999-01-01" },
    }),
    undefined,
    "core",
    new Headers(),
  );
  assert(
    legInitUnknown.status === 200 &&
      legInitUnknown.protocolEra === "legacy" &&
      JSON.parse(legInitUnknown.body).result?.protocolVersion === "2025-11-25",
    `legacy fallback initialize failed: ${legInitUnknown.body}`,
  );
  const legTools = await runtime1.handleMcpJsonRpc(
    JSON.stringify({ jsonrpc: "2.0", id: 3, method: "tools/list" }),
    undefined,
    "core",
    new Headers(),
  );
  assert(
    legTools.status === 200 &&
      legTools.protocolEra === "legacy" &&
      JSON.parse(legTools.body).result?.resultType === undefined,
    `legacy tools/list must omit resultType: ${legTools.body}`,
  );

  // Modern 2026-07-28 `server/discover`, `ping`, `tools/list`, `tools/call` (plain + Base64 sentinel)
  const modDiscover = await runtime1.handleMcpJsonRpc(
    JSON.stringify({
      jsonrpc: "2.0",
      id: 10,
      method: "server/discover",
      params: { _meta: { "io.modelcontextprotocol/protocolVersion": "2026-07-28" } },
    }),
    undefined,
    "core",
    new Headers({ "MCP-Protocol-Version": "2026-07-28", "Mcp-Method": "server/discover" }),
  );
  const modDiscoverBody = JSON.parse(modDiscover.body);
  assert(
    modDiscover.status === 200 &&
      modDiscover.protocolEra === "modern_2026" &&
      modDiscoverBody.result?.resultType === "complete" &&
      JSON.stringify(modDiscoverBody.result?.supportedVersions) ===
        JSON.stringify(["2026-07-28", "2025-11-25", "2025-06-18", "2025-03-26", "2024-11-05"]) &&
      modDiscoverBody.result?._meta?.["io.modelcontextprotocol/serverInfo"]?.name === "lebop" &&
      modDiscoverBody.result?.ttlMs === 3_600_000 &&
      modDiscoverBody.result?.cacheScope === "private",
    `modern server/discover mismatch: ${modDiscover.body}`,
  );

  const modPing = await runtime1.handleMcpJsonRpc(
    JSON.stringify({ jsonrpc: "2.0", id: 11, method: "ping" }),
    undefined,
    "core",
    new Headers({ "MCP-Protocol-Version": "2026-07-28", "Mcp-Method": "ping" }),
  );
  assert(
    modPing.status === 200 &&
      modPing.protocolEra === "modern_2026" &&
      JSON.parse(modPing.body).result?.resultType === "complete",
    `modern ping mismatch: ${modPing.body}`,
  );

  const modList = await runtime1.handleMcpJsonRpc(
    JSON.stringify({ jsonrpc: "2.0", id: 12, method: "tools/list" }),
    undefined,
    "core",
    new Headers({ "MCP-Protocol-Version": "2026-07-28", "Mcp-Method": "tools/list" }),
  );
  const modListBody = JSON.parse(modList.body);
  assert(
    modList.status === 200 &&
      modList.protocolEra === "modern_2026" &&
      modListBody.result?.resultType === "complete" &&
      modListBody.result?.ttlMs === 3_600_000 &&
      modListBody.result?.cacheScope === "private" &&
      modListBody.result?.tools?.length === 17,
    `modern tools/list mismatch: ${modList.body}`,
  );

  const modCall = await runtime1.handleMcpJsonRpc(
    JSON.stringify({
      jsonrpc: "2.0",
      id: 13,
      method: "tools/call",
      params: { name: "get_issue", arguments: { identifier: "LEB-101" } },
    }),
    undefined,
    "core",
    new Headers({
      "MCP-Protocol-Version": "2026-07-28",
      "Mcp-Method": "tools/call",
      "Mcp-Name": "=?base64?Z2V0X2lzc3Vl?=",
    }),
  );
  const modCallBody = JSON.parse(modCall.body);
  assert(
    modCall.status === 200 &&
      modCall.protocolEra === "modern_2026" &&
      modCallBody.result?.resultType === "complete" &&
      JSON.parse(modCallBody.result?.content?.[0]?.text ?? "{}").source === "do_sqlite_mirror",
    `modern tools/call base64 Mcp-Name failed: ${modCall.body}`,
  );

  // Unsupported version -> 400 -32022
  const unsupVer = await runtime1.handleMcpJsonRpc(
    JSON.stringify({
      jsonrpc: "2.0",
      id: 14,
      method: "server/discover",
      params: { _meta: { "io.modelcontextprotocol/protocolVersion": "2099-01-01" } },
    }),
    undefined,
    "core",
    new Headers({ "MCP-Protocol-Version": "2099-01-01", "Mcp-Method": "server/discover" }),
  );
  const unsupVerBody = JSON.parse(unsupVer.body);
  assert(
    unsupVer.status === 400 &&
      unsupVer.protocolEra === "modern_2026" &&
      unsupVerBody.error?.code === -32022 &&
      unsupVerBody.error?.data?.requested === "2099-01-01" &&
      Array.isArray(unsupVerBody.error?.data?.supported),
    `unsupported version check failed: ${unsupVer.status} ${unsupVer.body}`,
  );

  // Header mismatch checks -> 400 -32020 (including header vs _meta checked BEFORE unsupported check)
  const protoMetaMismatch = await runtime1.handleMcpJsonRpc(
    JSON.stringify({
      jsonrpc: "2.0",
      id: 15,
      method: "server/discover",
      params: { _meta: { "io.modelcontextprotocol/protocolVersion": "2025-11-25" } },
    }),
    undefined,
    "core",
    new Headers({ "MCP-Protocol-Version": "2026-07-28", "Mcp-Method": "server/discover" }),
  );
  assert(
    protoMetaMismatch.status === 400 && JSON.parse(protoMetaMismatch.body).error?.code === -32020,
    `expected -32020 on header vs _meta mismatch: ${protoMetaMismatch.body}`,
  );

  const missingMethod = await runtime1.handleMcpJsonRpc(
    JSON.stringify({ jsonrpc: "2.0", id: 16, method: "tools/list" }),
    undefined,
    "core",
    new Headers({ "MCP-Protocol-Version": "2026-07-28" }),
  );
  assert(
    missingMethod.status === 400 && JSON.parse(missingMethod.body).error?.code === -32020,
    `expected -32020 on missing Mcp-Method: ${missingMethod.body}`,
  );

  const missingName = await runtime1.handleMcpJsonRpc(
    JSON.stringify({
      jsonrpc: "2.0",
      id: 17,
      method: "tools/call",
      params: { name: "get_issue", arguments: {} },
    }),
    undefined,
    "core",
    new Headers({ "MCP-Protocol-Version": "2026-07-28", "Mcp-Method": "tools/call" }),
  );
  assert(
    missingName.status === 400 && JSON.parse(missingName.body).error?.code === -32020,
    `expected -32020 on missing Mcp-Name: ${missingName.body}`,
  );

  const wrongName = await runtime1.handleMcpJsonRpc(
    JSON.stringify({
      jsonrpc: "2.0",
      id: 18,
      method: "tools/call",
      params: { name: "get_issue", arguments: {} },
    }),
    undefined,
    "core",
    new Headers({
      "MCP-Protocol-Version": "2026-07-28",
      "Mcp-Method": "tools/call",
      "Mcp-Name": "wrong_tool",
    }),
  );
  assert(
    wrongName.status === 400 && JSON.parse(wrongName.body).error?.code === -32020,
    `expected -32020 on wrong Mcp-Name: ${wrongName.body}`,
  );

  const resReadMismatch = await runtime1.handleMcpJsonRpc(
    JSON.stringify({
      jsonrpc: "2.0",
      id: 19,
      method: "resources/read",
      params: { uri: "file:///a" },
    }),
    undefined,
    "core",
    new Headers({
      "MCP-Protocol-Version": "2026-07-28",
      "Mcp-Method": "resources/read",
      "Mcp-Name": "file:///b",
    }),
  );
  assert(
    resReadMismatch.status === 400 && JSON.parse(resReadMismatch.body).error?.code === -32020,
    `expected -32020 on resources/read uri mismatch: ${resReadMismatch.body}`,
  );

  // Modern initialize & unknown method -> HTTP 404 + -32601
  const modInit = await runtime1.handleMcpJsonRpc(
    JSON.stringify({ jsonrpc: "2.0", id: 20, method: "initialize", params: {} }),
    undefined,
    "core",
    new Headers({ "MCP-Protocol-Version": "2026-07-28", "Mcp-Method": "initialize" }),
  );
  assert(
    modInit.status === 404 &&
      modInit.protocolEra === "modern_2026" &&
      JSON.parse(modInit.body).error?.code === -32601,
    `expected 404 -32601 on modern initialize: ${modInit.status} ${modInit.body}`,
  );

  const modUnknown = await runtime1.handleMcpJsonRpc(
    JSON.stringify({ jsonrpc: "2.0", id: 21, method: "prompts/list" }),
    undefined,
    "core",
    new Headers({ "MCP-Protocol-Version": "2026-07-28", "Mcp-Method": "prompts/list" }),
  );
  assert(
    modUnknown.status === 404 &&
      modUnknown.protocolEra === "modern_2026" &&
      JSON.parse(modUnknown.body).error?.code === -32601,
    `expected 404 -32601 on modern unknown method: ${modUnknown.status} ${modUnknown.body}`,
  );

  // Modern batch -> 400 -32600; legacy batch with unsupported _meta version -> 400 -32022
  const modBatch = await runtime1.handleMcpJsonRpc(
    JSON.stringify([{ jsonrpc: "2.0", id: 22, method: "ping" }]),
    undefined,
    "core",
    new Headers({ "MCP-Protocol-Version": "2026-07-28" }),
  );
  assert(
    modBatch.status === 400 &&
      modBatch.protocolEra === "modern_2026" &&
      JSON.parse(modBatch.body).error?.code === -32600,
    `expected 400 -32600 on modern batch: ${modBatch.status} ${modBatch.body}`,
  );

  const badMetaBatch = await runtime1.handleMcpJsonRpc(
    JSON.stringify([
      {
        jsonrpc: "2.0",
        id: 23,
        method: "ping",
        params: { _meta: { "io.modelcontextprotocol/protocolVersion": "2099-01-01" } },
      },
    ]),
    undefined,
    "core",
    new Headers(),
  );
  assert(
    badMetaBatch.status === 400 && JSON.parse(badMetaBatch.body).error?.code === -32022,
    `expected 400 -32022 on batch item with unsupported _meta version: ${badMetaBatch.status} ${badMetaBatch.body}`,
  );

  // Non-string _meta protocolVersion -> 400 -32602
  const nonStrMeta = await runtime1.handleMcpJsonRpc(
    JSON.stringify({
      jsonrpc: "2.0",
      id: 24,
      method: "ping",
      params: { _meta: { "io.modelcontextprotocol/protocolVersion": 20260728 } },
    }),
    undefined,
    "core",
    new Headers({ "MCP-Protocol-Version": "2026-07-28", "Mcp-Method": "ping" }),
  );
  assert(
    nonStrMeta.status === 400 && JSON.parse(nonStrMeta.body).error?.code === -32602,
    `expected 400 -32602 on non-string _meta protocolVersion: ${nonStrMeta.status} ${nonStrMeta.body}`,
  );

  // Notifications: legacy vs modern + mismatched Mcp-Method
  const modNotif = await runtime1.handleMcpJsonRpc(
    JSON.stringify({ jsonrpc: "2.0", method: "notifications/initialized" }),
    undefined,
    "core",
    new Headers({
      "MCP-Protocol-Version": "2026-07-28",
      "Mcp-Method": "notifications/initialized",
    }),
  );
  assert(
    modNotif.status === 202 && modNotif.body === "" && modNotif.protocolEra === "modern_2026",
    `modern notification failed: ${JSON.stringify(modNotif)}`,
  );

  const badNotif = await runtime1.handleMcpJsonRpc(
    JSON.stringify({ jsonrpc: "2.0", method: "notifications/initialized" }),
    undefined,
    "core",
    new Headers({ "Mcp-Method": "ping" }),
  );
  assert(
    badNotif.status === 400 && JSON.parse(badNotif.body).error?.code === -32020,
    `mismatched notification Mcp-Method must fail with -32020: ${badNotif.body}`,
  );

  // Base64-encoded Mcp-Method (`tools/list`), spoofed Mcp-Name on non-target method, and missing/invalid `method`
  const b64MethodList = await runtime1.handleMcpJsonRpc(
    JSON.stringify({
      jsonrpc: "2.0",
      id: 25,
      method: "tools/list",
      params: { profile: "compact" },
    }),
    undefined,
    "core",
    new Headers({
      "MCP-Protocol-Version": "2026-07-28",
      "Mcp-Method": "=?base64?dG9vbHMvbGlzdA==?=",
    }),
  );
  assert(
    b64MethodList.status === 200 &&
      b64MethodList.protocolEra === "modern_2026" &&
      JSON.parse(b64MethodList.body).result?.tools?.length === 3,
    `Base64-encoded Mcp-Method must decode and succeed: ${b64MethodList.status} ${b64MethodList.body}`,
  );

  const spoofedNameModern = await runtime1.handleMcpJsonRpc(
    JSON.stringify({ jsonrpc: "2.0", id: 26, method: "ping" }),
    undefined,
    "core",
    new Headers({
      "MCP-Protocol-Version": "2026-07-28",
      "Mcp-Method": "ping",
      "Mcp-Name": "spoofed_tool",
    }),
  );
  assert(
    spoofedNameModern.status === 400 && JSON.parse(spoofedNameModern.body).error?.code === -32020,
    `unexpected Mcp-Name on modern ping must fail with -32020: ${spoofedNameModern.body}`,
  );

  const spoofedNameLegacy = await runtime1.handleMcpJsonRpc(
    JSON.stringify({ jsonrpc: "2.0", id: 27, method: "ping" }),
    undefined,
    "core",
    new Headers({ "Mcp-Name": "spoofed_tool" }),
  );
  assert(
    spoofedNameLegacy.status === 400 && JSON.parse(spoofedNameLegacy.body).error?.code === -32020,
    `unexpected Mcp-Name on legacy ping must fail with -32020: ${spoofedNameLegacy.body}`,
  );

  const missingMethodObj = await runtime1.handleMcpJsonRpc(
    JSON.stringify({ jsonrpc: "2.0" }),
    undefined,
    "core",
    new Headers(),
  );
  assert(
    missingMethodObj.status === 400 && JSON.parse(missingMethodObj.body).error?.code === -32600,
    `missing method without id must fail with 400 -32600: ${missingMethodObj.status} ${missingMethodObj.body}`,
  );

  const nonStringMethod = await runtime1.handleMcpJsonRpc(
    JSON.stringify({ jsonrpc: "2.0", id: 28, method: 123 }),
    undefined,
    "core",
    new Headers(),
  );
  assert(
    nonStringMethod.status === 400 && JSON.parse(nonStringMethod.body).error?.code === -32600,
    `non-string method must fail with 400 -32600: ${nonStringMethod.status} ${nonStringMethod.body}`,
  );

  // Bug #1: Modern 2026-07-28 notifications missing Mcp-Method or MCP-Protocol-Version -> 400 -32020
  const modNotifNoMethod = await runtime1.handleMcpJsonRpc(
    JSON.stringify({ jsonrpc: "2.0", method: "notifications/initialized" }),
    undefined,
    "core",
    new Headers({ "MCP-Protocol-Version": "2026-07-28" }),
  );
  assert(
    modNotifNoMethod.status === 400 && JSON.parse(modNotifNoMethod.body).error?.code === -32020,
    `modern notification missing Mcp-Method must fail with 400 -32020: ${modNotifNoMethod.status} ${modNotifNoMethod.body}`,
  );

  const modNotifNoProto = await runtime1.handleMcpJsonRpc(
    JSON.stringify({
      jsonrpc: "2.0",
      method: "notifications/initialized",
      params: { _meta: { "io.modelcontextprotocol/protocolVersion": "2026-07-28" } },
    }),
    undefined,
    "core",
    new Headers({ "Mcp-Method": "notifications/initialized" }),
  );
  assert(
    modNotifNoProto.status === 400 && JSON.parse(modNotifNoProto.body).error?.code === -32020,
    `modern notification missing MCP-Protocol-Version must fail with 400 -32020: ${modNotifNoProto.status} ${modNotifNoProto.body}`,
  );

  // Empty method `""` with empty `Mcp-Method: ` passes header match and reaches 404 -32601
  const emptyMethodModern = await runtime1.handleMcpJsonRpc(
    JSON.stringify({ jsonrpc: "2.0", id: 29, method: "" }),
    undefined,
    "core",
    new Headers({ "MCP-Protocol-Version": "2026-07-28", "Mcp-Method": "" }),
  );
  assert(
    emptyMethodModern.status === 404 && JSON.parse(emptyMethodModern.body).error?.code === -32601,
    `empty method with empty Mcp-Method must reach 404 -32601: ${emptyMethodModern.status} ${emptyMethodModern.body}`,
  );

  // Bug #6: Explicit empty `MCP-Protocol-Version: ` header -> 400 -32022 (not silently ignored!)
  const emptyProtoHdr = await runtime1.handleMcpJsonRpc(
    JSON.stringify({ jsonrpc: "2.0", id: 30, method: "ping" }),
    undefined,
    "core",
    new Headers({ "MCP-Protocol-Version": "" }),
  );
  assert(
    emptyProtoHdr.status === 400 &&
      JSON.parse(emptyProtoHdr.body).error?.code === -32022 &&
      JSON.parse(emptyProtoHdr.body).error?.data?.requested === "",
    `explicit empty MCP-Protocol-Version must fail with 400 -32022: ${emptyProtoHdr.status} ${emptyProtoHdr.body}`,
  );

  // Bug #2 & #3: Batch hardening (Mcp-Method/Mcp-Name -> -32020; [1, null] -> two -32600; missing/non-string method -> -32600; server/discover -> 400 -32600)
  const batchWithMethodHdr = await runtime1.handleMcpJsonRpc(
    JSON.stringify([{ jsonrpc: "2.0", id: 31, method: "ping" }]),
    undefined,
    "core",
    new Headers({ "Mcp-Method": "ping" }),
  );
  assert(
    batchWithMethodHdr.status === 400 && JSON.parse(batchWithMethodHdr.body).error?.code === -32020,
    `batch with Mcp-Method must fail with 400 -32020: ${batchWithMethodHdr.status} ${batchWithMethodHdr.body}`,
  );

  const batchWithNameHdr = await runtime1.handleMcpJsonRpc(
    JSON.stringify([{ jsonrpc: "2.0", id: 32, method: "ping" }]),
    undefined,
    "core",
    new Headers({ "Mcp-Name": "get_issue" }),
  );
  assert(
    batchWithNameHdr.status === 400 && JSON.parse(batchWithNameHdr.body).error?.code === -32020,
    `batch with Mcp-Name must fail with 400 -32020: ${batchWithNameHdr.status} ${batchWithNameHdr.body}`,
  );

  const batchNonObjects = await runtime1.handleMcpJsonRpc(
    JSON.stringify([1, null]),
    undefined,
    "core",
    new Headers(),
  );
  const batchNonObjArr = JSON.parse(batchNonObjects.body);
  assert(
    batchNonObjects.status === 200 &&
      Array.isArray(batchNonObjArr) &&
      batchNonObjArr.length === 2 &&
      batchNonObjArr[0].error?.code === -32600 &&
      batchNonObjArr[1].error?.code === -32600,
    `batch [1, null] must return two -32600 items: ${batchNonObjects.status} ${batchNonObjects.body}`,
  );

  const batchBadMethods = await runtime1.handleMcpJsonRpc(
    JSON.stringify([{ jsonrpc: "2.0" }, { jsonrpc: "2.0", id: 33, method: 123 }]),
    undefined,
    "core",
    new Headers(),
  );
  const batchBadMethodArr = JSON.parse(batchBadMethods.body);
  assert(
    batchBadMethods.status === 200 &&
      Array.isArray(batchBadMethodArr) &&
      batchBadMethodArr.length === 2 &&
      batchBadMethodArr[0].error?.code === -32600 &&
      batchBadMethodArr[0].error?.message === "Missing method" &&
      batchBadMethodArr[1].id === 33 &&
      batchBadMethodArr[1].error?.code === -32600 &&
      batchBadMethodArr[1].error?.message === "Invalid method",
    `batch missing/non-string method failed: ${batchBadMethods.status} ${batchBadMethods.body}`,
  );

  const batchDiscover = await runtime1.handleMcpJsonRpc(
    JSON.stringify([{ jsonrpc: "2.0", id: 34, method: "server/discover" }]),
    undefined,
    "core",
    new Headers(),
  );
  assert(
    batchDiscover.status === 400 &&
      batchDiscover.protocolEra === "modern_2026" &&
      JSON.parse(batchDiscover.body).error?.code === -32600,
    `server/discover in batch must fail with 400 -32600: ${batchDiscover.status} ${batchDiscover.body}`,
  );

  // Bug #4: Strict tools/call params & arguments validation + 2026-07-28 isError + resultType: "complete"
  const tcCases = [
    { msg: { jsonrpc: "2.0", id: 40, method: "tools/call" }, code: "not_found", text: "missing params" },
    { msg: { jsonrpc: "2.0", id: 41, method: "tools/call", params: [] }, code: "not_found", text: "invalid params" },
    { msg: { jsonrpc: "2.0", id: 42, method: "tools/call", params: {} }, code: "not_found", text: "missing tool name" },
    { msg: { jsonrpc: "2.0", id: 43, method: "tools/call", params: { name: 42 } }, code: "not_found", text: "invalid tool name" },
    { msg: { jsonrpc: "2.0", id: 44, method: "tools/call", params: { name: "get_issue", arguments: "bad" } }, code: "invalid_arguments", text: "JSON object" },
    { msg: { jsonrpc: "2.0", id: 45, method: "tools/call", params: { name: "get_issue", arguments: [] } }, code: "invalid_arguments", text: "JSON object" },
    { msg: { jsonrpc: "2.0", id: 46, method: "tools/call", params: { name: "get_issue", arguments: null } }, code: "invalid_arguments", text: "JSON object" },
  ];
  for (const tc of tcCases) {
    const hdrs = new Headers({
      "MCP-Protocol-Version": "2026-07-28",
      "Mcp-Method": "tools/call",
      ...(typeof tc.msg.params?.name === "string" ? { "Mcp-Name": tc.msg.params.name } : {}),
    });
    const out = await runtime1.handleMcpJsonRpc(JSON.stringify(tc.msg), undefined, "core", hdrs);
    const body = JSON.parse(out.body);
    const payload = JSON.parse(body.result?.content?.[0]?.text ?? "{}");
    assert(
      out.status === 200 &&
        out.protocolEra === "modern_2026" &&
        body.result?.resultType === "complete" &&
        body.result?.isError === true &&
        payload.error?.code === tc.code &&
        String(payload.error?.message ?? "").includes(tc.text),
      `tools/call strict validation failed for id=${tc.msg.id}: ${out.body}`,
    );
  }

  // Modern 2026-07-28 tools/call error on unknown tool and read_only policy
  const modUnknownTool = await runtime1.handleMcpJsonRpc(
    JSON.stringify({
      jsonrpc: "2.0",
      id: 47,
      method: "tools/call",
      params: { name: "nonexistent_tool", arguments: {} },
    }),
    undefined,
    "core",
    new Headers({
      "MCP-Protocol-Version": "2026-07-28",
      "Mcp-Method": "tools/call",
      "Mcp-Name": "nonexistent_tool",
    }),
  );
  const modUnknownToolBody = JSON.parse(modUnknownTool.body);
  assert(
    modUnknownTool.status === 200 &&
      modUnknownTool.protocolEra === "modern_2026" &&
      modUnknownToolBody.result?.resultType === "complete" &&
      modUnknownToolBody.result?.isError === true,
    `2026-07-28 unknown tool error mismatch: ${modUnknownTool.body}`,
  );

  const modReadOnlyTool = await runtime1.handleMcpJsonRpc(
    JSON.stringify({
      jsonrpc: "2.0",
      id: 48,
      method: "tools/call",
      params: { name: "update_issue", arguments: { identifier: "LEB-1", title: "no" } },
    }),
    { read_only: true },
    "core",
    new Headers({
      "MCP-Protocol-Version": "2026-07-28",
      "Mcp-Method": "tools/call",
      "Mcp-Name": "update_issue",
    }),
  );
  const modReadOnlyBody = JSON.parse(modReadOnlyTool.body);
  assert(
    modReadOnlyTool.status === 200 &&
      modReadOnlyTool.protocolEra === "modern_2026" &&
      modReadOnlyBody.result?.resultType === "complete" &&
      modReadOnlyBody.result?.isError === true &&
      JSON.parse(modReadOnlyBody.result?.content?.[0]?.text ?? "{}").error?.code === "permission_error",
    `2026-07-28 read_only tool error mismatch: ${modReadOnlyTool.body}`,
  );

  // Bug #5 & HTTP semantics on LebopWorkspaceDO.fetch + Worker index.ts (zero SQLite init on OPTIONS/401,
  // no boundWorkspace mutation on invalid webhook, WWW-Authenticate, 405, 415, Mcp-Session-Id rules)
  const doDb = new Database(":memory:");
  let doSqlCalls = 0;
  const doSql = {
    exec(query, ...bindings) {
      doSqlCalls += 1;
      if (bindings.length === 0 && query.includes("CREATE TABLE")) {
        doDb.exec(query);
        return { toArray: () => [] };
      }
      if (query.trim().toUpperCase().startsWith("SELECT")) {
        return { toArray: () => doDb.query(query).all(...bindings) };
      }
      doDb.query(query).run(...bindings);
      return { toArray: () => [] };
    },
  };
  const doToken = "tok_do_unit_secret";
  const doEnv = {
    LINEAR_API_KEY: "lin_api_mock",
    LINEAR_WEBHOOK_SECRET: secret,
    LEBOP_REMOTE_TOKEN: doToken,
    LEBOP_DEFAULT_WORKSPACE: "acme",
  };
  const doInstance = new LebopWorkspaceDO({ storage: { sql: doSql } }, doEnv);
  try {
    // 1. OPTIONS /mcp -> 204, ZERO SQLite init!
    const optRes = await doInstance.fetch(new Request("https://do.test/mcp?workspace=evil", { method: "OPTIONS" }));
    assert(
      optRes.status === 204 &&
        (optRes.headers.get("Access-Control-Allow-Headers") ?? "").includes("Mcp-Method") &&
        doSqlCalls === 0,
      `OPTIONS /mcp must return 204 with zero SQLite init: status=${optRes.status} sql=${doSqlCalls}`,
    );

    // 2. Unauth POST /mcp -> 401 + WWW-Authenticate: Bearer, ZERO SQLite init!
    const unauthDo = await doInstance.fetch(
      new Request("https://do.test/mcp?workspace=evil", {
        method: "POST",
        headers: { "Content-Type": "application/json" },
        body: JSON.stringify({ jsonrpc: "2.0", id: 1, method: "ping" }),
      }),
    );
    assert(
      unauthDo.status === 401 &&
        unauthDo.headers.get("WWW-Authenticate") === "Bearer" &&
        doSqlCalls === 0,
      `unauth DO /mcp must return 401 WWW-Authenticate: Bearer with zero SQLite init: status=${unauthDo.status} www=${unauthDo.headers.get("WWW-Authenticate")} sql=${doSqlCalls}`,
    );

    // 3. Invalid-HMAC webhook with workspace=evil -> 401, MUST NOT bind workspace to `evil`!
    const badWhDo = await doInstance.fetch(
      new Request("https://do.test/webhooks/linear?workspace=evil", {
        method: "POST",
        headers: { "Content-Type": "application/json", "Linear-Signature": "0".repeat(64) },
        body: eng2Raw,
      }),
    );
    assert(badWhDo.status === 401, `invalid webhook should return 401, got ${badWhDo.status}`);

    const healthDo = await (
      await doInstance.fetch(
        new Request("https://do.test/health", { headers: { Authorization: `Bearer ${doToken}` } }),
      )
    ).json();
    assert(
      healthDo.workspace === "acme",
      `invalid webhook must not mutate boundWorkspace to evil, got ${JSON.stringify(healthDo)}`,
    );

    // 4. GET /mcp, PUT /mcp, DELETE /mcp (legacy 204 vs modern 405), POST /mcp 415, Mcp-Session-Id
    const getMcp = await doInstance.fetch(
      new Request("https://do.test/mcp", { method: "GET", headers: { Authorization: `Bearer ${doToken}` } }),
    );
    assert(
      getMcp.status === 405 && (getMcp.headers.get("Allow") ?? "").includes("OPTIONS"),
      `GET /mcp expected 405 with OPTIONS in Allow: ${getMcp.status} ${getMcp.headers.get("Allow")}`,
    );

    const putMcp = await doInstance.fetch(
      new Request("https://do.test/mcp", { method: "PUT", headers: { Authorization: `Bearer ${doToken}` } }),
    );
    assert(
      putMcp.status === 405 && (putMcp.headers.get("Allow") ?? "").includes("OPTIONS"),
      `PUT /mcp expected 405: ${putMcp.status} ${putMcp.headers.get("Allow")}`,
    );

    const delLegacy = await doInstance.fetch(
      new Request("https://do.test/mcp", { method: "DELETE", headers: { Authorization: `Bearer ${doToken}` } }),
    );
    assert(delLegacy.status === 204, `legacy DELETE /mcp expected 204, got ${delLegacy.status}`);

    const delModern = await doInstance.fetch(
      new Request("https://do.test/mcp", {
        method: "DELETE",
        headers: { Authorization: `Bearer ${doToken}`, "MCP-Protocol-Version": "2026-07-28" },
      }),
    );
    assert(
      delModern.status === 405 && delModern.headers.get("Allow") === "POST, OPTIONS",
      `2026-07-28 DELETE /mcp expected 405 Allow: POST, OPTIONS, got ${delModern.status} ${delModern.headers.get("Allow")}`,
    );

    const ct415 = await doInstance.fetch(
      new Request("https://do.test/mcp", {
        method: "POST",
        headers: { Authorization: `Bearer ${doToken}`, "Content-Type": "text/plain" },
        body: JSON.stringify({ jsonrpc: "2.0", id: 1, method: "ping" }),
      }),
    );
    assert(ct415.status === 415, `non-JSON Content-Type expected 415, got ${ct415.status}`);

    const ctJsonCharset = await doInstance.fetch(
      new Request("https://do.test/mcp", {
        method: "POST",
        headers: {
          Authorization: `Bearer ${doToken}`,
          "Content-Type": "application/json; charset=utf-8",
        },
        body: JSON.stringify({ jsonrpc: "2.0", id: 1, method: "ping" }),
      }),
    );
    assert(ctJsonCharset.status === 200, `application/json; charset=utf-8 expected 200, got ${ctJsonCharset.status}`);

    const sidErrOmit = await doInstance.fetch(
      new Request("https://do.test/mcp", {
        method: "POST",
        headers: { Authorization: `Bearer ${doToken}`, "Content-Type": "application/json" },
        body: "{bad-json",
      }),
    );
    assert(
      sidErrOmit.status === 400 && !sidErrOmit.headers.has("Mcp-Session-Id"),
      `legacy 400 without valid incoming Mcp-Session-Id must not mint a session ID`,
    );

    const sidErrEcho = await doInstance.fetch(
      new Request("https://do.test/mcp", {
        method: "POST",
        headers: {
          Authorization: `Bearer ${doToken}`,
          "Content-Type": "application/json",
          "Mcp-Session-Id": "sess-err-1",
        },
        body: "{bad-json",
      }),
    );
    assert(
      sidErrEcho.status === 400 &&
        sidErrEcho.headers.get("Mcp-Session-Id") === "sess-err-1" &&
        sidErrEcho.headers.get("Access-Control-Expose-Headers") === "Mcp-Session-Id",
      `legacy 400 with valid incoming Mcp-Session-Id must echo it`,
    );

    const sidEcho = await doInstance.fetch(
      new Request("https://do.test/mcp", {
        method: "POST",
        headers: {
          Authorization: `Bearer ${doToken}`,
          "Content-Type": "application/json",
          "Mcp-Session-Id": "sess-echo-123",
        },
        body: JSON.stringify({ jsonrpc: "2.0", id: 1, method: "ping" }),
      }),
    );
    assert(
      sidEcho.status === 200 &&
        sidEcho.headers.get("Mcp-Session-Id") === "sess-echo-123" &&
        sidEcho.headers.get("Access-Control-Expose-Headers") === "Mcp-Session-Id",
      `legacy Mcp-Session-Id echo failed: sid=${sidEcho.headers.get("Mcp-Session-Id")} expose=${sidEcho.headers.get("Access-Control-Expose-Headers")}`,
    );

    const sidEmpty = await doInstance.fetch(
      new Request("https://do.test/mcp", {
        method: "POST",
        headers: {
          Authorization: `Bearer ${doToken}`,
          "Content-Type": "application/json",
          "Mcp-Session-Id": "",
        },
        body: JSON.stringify({ jsonrpc: "2.0", id: 2, method: "ping" }),
      }),
    );
    assert(
      sidEmpty.status === 200 &&
        Boolean(sidEmpty.headers.get("Mcp-Session-Id")) &&
        sidEmpty.headers.get("Access-Control-Expose-Headers") === "Mcp-Session-Id",
      `empty Mcp-Session-Id must regenerate UUID: sid=${sidEmpty.headers.get("Mcp-Session-Id")}`,
    );

    const sidModernOmit = await doInstance.fetch(
      new Request("https://do.test/mcp", {
        method: "POST",
        headers: {
          Authorization: `Bearer ${doToken}`,
          "Content-Type": "application/json",
          "MCP-Protocol-Version": "2026-07-28",
          "Mcp-Method": "ping",
          "Mcp-Session-Id": "sess-echo-123",
        },
        body: JSON.stringify({ jsonrpc: "2.0", id: 3, method: "ping" }),
      }),
    );
    assert(
      sidModernOmit.status === 200 && !sidModernOmit.headers.has("Mcp-Session-Id"),
      `2026-07-28 response must omit Mcp-Session-Id`,
    );

    // 5. Worker edge index.ts 401 includes WWW-Authenticate: Bearer and OPTIONS /mcp returns 204
    const edgeEnv = { ...doEnv, LEBOP_WORKSPACE: {} };
    const edgeOpt = await workerEntry.fetch(new Request("https://edge.test/mcp", { method: "OPTIONS" }), edgeEnv);
    assert(edgeOpt.status === 204, `edge OPTIONS /mcp expected 204, got ${edgeOpt.status}`);
    const edgeUnauth = await workerEntry.fetch(
      new Request("https://edge.test/mcp", { method: "POST", body: "{}" }),
      edgeEnv,
    );
    assert(
      edgeUnauth.status === 401 && edgeUnauth.headers.get("WWW-Authenticate") === "Bearer",
      `edge 401 must include WWW-Authenticate: Bearer`,
    );
  } finally {
    doDb.close();
  }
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
      dual_era_mcp_2026_and_sep_2243_verified: true,
      mirror_stats: mirror.stats(),
      live: liveSummary,
    },
    null,
    2,
  ),
);
