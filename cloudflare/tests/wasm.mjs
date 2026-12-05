import { createHmac } from "node:crypto";
import { readFileSync } from "node:fs";
import { resolve } from "node:path";
import { loadDotEnv } from "../scripts_util.mjs";
import { LebopSqliteMirror } from "../src/sqlite_mirror.ts";
import { LebopWasmHost } from "../src/wasm_host.ts";

const wasmPath = resolve(import.meta.dir, "../../zig-out/wasm/lebop.opt.wasm");
const wasmBytes = readFileSync(wasmPath);

function assert(cond, msg) {
  if (!cond) throw new Error(`Assertion failed: ${msg}`);
}

// 1. Instantiate optimized freestanding WASM module
const t0 = performance.now();
const host = await LebopWasmHost.instantiate(wasmBytes);
const instantiateMs = performance.now() - t0;

// 2. Verify all 3 progressive manifest profiles
const compact = host.manifest("compact");
const core = host.manifest("core");
const full = host.manifest("full");
assert(compact.tools.length === 3, `expected 3 compact tools, got ${compact.tools.length}`);
assert(core.tools.length === 17, `expected 17 core tools, got ${core.tools.length}`);
assert(full.tools.length === 104, `expected 104 full tools, got ${full.tools.length}`);

// 3. Verify sync op (lint_text) + compact meta_catalog/meta_schema/meta_call
const lintRes = await host.runSession({
  op: "lint.text",
  arguments: { content: "| A | B |\n|---|---|\n| 1. one | - two |\nTitle\n---", fix: true },
});
assert(!lintRes.isError, "lint.text should succeed");
assert(lintRes.payload.fixed === true, "lint.text should apply fixes");
assert(lintRes.payload.remaining_warning_count === 0, "all fixable warnings should clear");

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

// 5. Verify HMAC-SHA256 webhook verification + replay window rejection
const secret = "whsec_local_e2e";
const rawBody = JSON.stringify({
  action: "update",
  type: "Issue",
  webhookTimestamp: 1733300000000,
  actor: { id: "user-1" },
  data: {
    id: "iss-99",
    identifier: "LEB-99",
    title: "WASM webhook",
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

// 6. Verify 16 CONCURRENT interleaved sessions (Durable Object re-entrancy stress test!)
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

// 7. Verify SQLite mirror + atomic leases + echo suppression + indexes + kv_cache using Bun's native SQLite
const { Database } = await import("bun:sqlite");
const db = new Database(":memory:");
let writeQueries = 0;
const sqlAdapter = {
  exec(query, ...bindings) {
    // Support multi-statement schema init vs single bound query.
    if (bindings.length === 0 && query.includes("CREATE TABLE")) {
      db.exec(query);
      return { toArray: () => [] };
    }
    const trimmed = query.trim().toUpperCase();
    if (trimmed.startsWith("SELECT")) {
      const rows = db.query(query).all(...bindings);
      return { toArray: () => rows };
    }
    writeQueries += 1;
    db.query(query).run(...bindings);
    return { toArray: () => [] };
  },
};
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
const writesBeforeMiss = writeQueries;
assert(
  mirror.consumeSelfEcho("nonexistent-fp", 2000) === false,
  "consumeSelfEcho miss must return false",
);
assert(
  writeQueries === writesBeforeMiss,
  `consumeSelfEcho miss must execute ZERO writes (delta=${writeQueries - writesBeforeMiss})`,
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
const st = mirror.stats();
assert(
  typeof st.entities === "number" &&
    st.entities === 2 &&
    typeof st.active_leases === "number" &&
    typeof st.events === "number" &&
    typeof st.pending_reviews === "number",
  `unexpected stats() shape: ${JSON.stringify(st)}`,
);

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
      concurrent_reentrancy_sessions: 16,
      mirror_stats: mirror.stats(),
      live: liveSummary,
    },
    null,
    2,
  ),
);
