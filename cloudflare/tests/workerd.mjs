import { spawn, spawnSync } from "node:child_process";
import { createHash, createHmac, randomBytes } from "node:crypto";
import { copyFileSync, existsSync, mkdirSync, rmSync, unlinkSync, writeFileSync } from "node:fs";
import { tmpdir } from "node:os";
import { resolve } from "node:path";
import { loadDotEnv } from "../scripts_util.mjs";
import { LebopSqliteMirror } from "../src/sqlite_mirror.ts";

const cfDir = resolve(import.meta.dir, "..");
const rootDir = resolve(cfDir, "..");
const binPath = resolve(rootDir, "zig-out/bin/lebop");
const envWasmSrc = process.env.LEBOP_WASM_PATH ? resolve(process.env.LEBOP_WASM_PATH) : null;
const optWasmSrc = resolve(rootDir, "zig-out/wasm/lebop.opt.wasm");
const rawWasmSrc = resolve(rootDir, "zig-out/wasm/lebop.wasm");
const wasmDestDir = resolve(cfDir, "wasm");
const wasmDest = resolve(wasmDestDir, "lebop.wasm");

function assert(cond, msg) {
  if (!cond) throw new Error(`workerd E2E assertion failed: ${msg}`);
}

function sha256(text) {
  return createHash("sha256").update(text).digest("hex");
}

// 0. Fast SQLite unit assertions for LebopSqliteMirror (indexed getIssue, consumeSelfEcho, kv_cache, single-query stats)
{
  const { Database } = await import("bun:sqlite");
  const db = new Database(":memory:");
  let writeCount = 0;
  const sqlAdapter = {
    exec(query, ...bindings) {
      if (bindings.length === 0 && query.includes("CREATE TABLE")) {
        db.exec(query);
        return { toArray: () => [] };
      }
      if (query.trim().toUpperCase().startsWith("SELECT")) {
        return { toArray: () => db.query(query).all(...bindings) };
      }
      writeCount += 1;
      db.query(query).run(...bindings);
      return { toArray: () => [] };
    },
  };
  const mirror = new LebopSqliteMirror(sqlAdapter, "lebop_");
  const uuid1 = "11111111-1111-1111-1111-111111111111";
  mirror.upsertEntity({
    kind: "issue",
    id: uuid1,
    identifier: "leb-1",
    team_key: "leb",
    updated_at: "2026-12-04T12:00:00Z",
    json_payload: JSON.stringify({
      metadata: { identifier: "LEB-1", title: "Case-insensitive index test" },
      description: "Body",
    }),
  });
  const byLower = mirror.getIssue("leb-1");
  assert(byLower?.metadata?.identifier === "LEB-1", "leb-1 must resolve LEB-1 via indexed lookup");
  assert(mirror.getIssue(uuid1)?.metadata?.identifier === "LEB-1", "UUID PK lookup must resolve LEB-1");
  assert(mirror.resolveIssueUuid("leb-1") === uuid1, "resolveIssueUuid must find UUID for leb-1");

  const writesBeforeMiss = writeCount;
  assert(mirror.consumeSelfEcho("missing-fingerprint", 5_000) === false, "consumeSelfEcho miss must return false");
  assert(writeCount === writesBeforeMiss, "consumeSelfEcho miss must perform zero write queries");

  mirror.recordMutationFingerprint(uuid1, "matched-fp", 60_000, 5_000);
  assert(mirror.consumeSelfEcho("matched-fp", 6_000) === true, "consumeSelfEcho must suppress matching fingerprint");
  assert(mirror.consumeSelfEcho("matched-fp", 6_000) === false, "consumeSelfEcho must consume fingerprint once");

  mirror.setCache("ws:projects.list:{}", "projects", { projects: [] }, 300_000, 10_000);
  assert(mirror.getCache("ws:projects.list:{}", 20_000) !== null, "metadata cache must hit before expiry");
  mirror.invalidateCacheTag("projects");
  assert(mirror.getCache("ws:projects.list:{}", 20_000) === null, "invalidateCacheTag must evict tagged cache");

  const st = mirror.stats();
  assert(
    typeof st.entities === "number" &&
      st.entities === 1 &&
      typeof st.active_leases === "number" &&
      st.active_leases === 0 &&
      typeof st.events === "number" &&
      st.events === 0 &&
      typeof st.pending_reviews === "number" &&
      st.pending_reviews === 0,
    `stats() shape mismatch: ${JSON.stringify(st)}`,
  );

  // Lease TTL clamping & persistent rate-limit read/write round-trip
  const maxLease = mirror.claimLease("LEB-MAX", "h1", 999_999_999_999, 1_000);
  const minLease = mirror.claimLease("LEB-MIN", "h1", -5, 1_000);
  assert(maxLease.expires_at === 1_000 + 3_600_000, "max lease TTL should clamp to 3_600_000");
  assert(minLease.expires_at === 1_000 + 1_000, "min lease TTL should clamp to 1_000");
  mirror.recordRateLimit("acme", { requests_remaining: 1, requests_reset_ms: 9_000 }, 5_000);
  const rlRec = mirror.getRateLimit("acme");
  assert(
    rlRec?.state?.requests_remaining === 1 && rlRec.updated_at === 5_000,
    `getRateLimit mismatch: ${JSON.stringify(rlRec)}`,
  );
  db.close();
}

// 1. Copy compiled WASM into cloudflare/wasm/lebop.wasm for Wrangler bundling.
mkdirSync(wasmDestDir, { recursive: true });
const wasmSource = envWasmSrc ?? (existsSync(optWasmSrc) ? optWasmSrc : rawWasmSrc);
if (wasmSource !== wasmDest) {
  copyFileSync(wasmSource, wasmDest);
}

// 2. Write ephemeral gitignored .dev.vars with sandbox Linear token + local random test secrets.
const envLocal = loadDotEnv(resolve(rootDir, ".env.local"));
const linearKey =
  process.env.LINEAR_API_KEY ||
  process.env.LEBOP_SANDBOX_TOKEN ||
  envLocal.LINEAR_API_KEY ||
  envLocal.LEBOP_SANDBOX_TOKEN;
const team = process.env.LEBOP_LIVE_TEAM || envLocal.LEBOP_LIVE_TEAM || "LEB";
assert(linearKey, "LINEAR_API_KEY or LEBOP_SANDBOX_TOKEN required in .env.local");

const localWebhookSecret = `whsec_local_${randomBytes(16).toString("hex")}`;
const localRemoteToken = `rtok_local_${randomBytes(16).toString("hex")}`;
const devVarsPath = resolve(cfDir, ".dev.vars");
writeFileSync(
  devVarsPath,
  `LINEAR_API_KEY=${linearKey}\nLINEAR_WEBHOOK_SECRET=${localWebhookSecret}\nLEBOP_REMOTE_TOKEN=${localRemoteToken}\n`,
  { mode: 0o600 },
);

const port = 8791;
const baseUrl = `http://127.0.0.1:${port}`;
const persistDir = resolve(tmpdir(), `lebop-workerd-test-${randomBytes(6).toString("hex")}`);
const wranglerBin = resolve(cfDir, "node_modules/.bin/wrangler");
const child = spawn(
  wranglerBin,
  [
    "dev",
    "--port",
    String(port),
    "--ip",
    "127.0.0.1",
    "--persist-to",
    persistDir,
    "--show-interactive-dev-session=false",
  ],
  {
    cwd: cfDir,
    stdio: ["ignore", "pipe", "pipe"],
    env: { ...process.env, WRANGLER_SEND_METRICS: "false" },
  },
);

let logs = "";
child.stdout.on("data", (d) => {
  logs += d.toString();
});
child.stderr.on("data", (d) => {
  logs += d.toString();
});

async function waitForHealth(timeoutMs = 25_000) {
  const start = Date.now();
  while (Date.now() - start < timeoutMs) {
    try {
      const r = await fetch(`${baseUrl}/health`);
      if (r.ok) return await r.json();
    } catch {
      // still booting
    }
    if (child.exitCode !== null) {
      throw new Error(`wrangler dev exited early (${child.exitCode}):\n${logs}`);
    }
    await new Promise((r) => setTimeout(r, 250));
  }
  throw new Error(`wrangler dev did not become healthy within ${timeoutMs}ms:\n${logs}`);
}

async function sendSignedWebhook(payloadObj, eventHeader, deliveryId) {
  const raw = JSON.stringify(payloadObj);
  const sig = createHmac("sha256", localWebhookSecret).update(raw).digest("hex");
  const res = await fetch(`${baseUrl}/webhooks/linear`, {
    method: "POST",
    headers: {
      "Content-Type": "application/json",
      "Linear-Signature": sig,
      "Linear-Event": eventHeader,
      "Linear-Delivery": deliveryId,
    },
    body: raw,
  });
  return { status: res.status, json: await res.json() };
}

async function rpcCall(op, args = {}) {
  const res = await fetch(`${baseUrl}/rpc`, {
    method: "POST",
    headers: { "Content-Type": "application/json", Authorization: `Bearer ${localRemoteToken}` },
    body: JSON.stringify({ op, arguments: args }),
  });
  return { status: res.status, json: await res.json() };
}

async function mcpCall(payload, extraHeaders = {}) {
  const res = await fetch(`${baseUrl}/mcp`, {
    method: "POST",
    headers: {
      "Content-Type": "application/json",
      Authorization: `Bearer ${localRemoteToken}`,
      ...extraHeaders,
    },
    body: JSON.stringify(payload),
  });
  return { status: res.status, json: await res.json() };
}

try {
  const health = await waitForHealth();
  assert(
    health.ok === true &&
      health.service === "lebop-workspace" &&
      health.stats === undefined &&
      health.workspace === undefined,
    `unauthenticated /health must stay minimal without DO stats: ${JSON.stringify(health)}`,
  );

  const authHealthRes = await fetch(`${baseUrl}/health`, {
    headers: { Authorization: `Bearer ${localRemoteToken}` },
  });
  assert(authHealthRes.status === 200, `auth /health HTTP ${authHealthRes.status}`);
  const authHealth = await authHealthRes.json();
  assert(
    authHealth.ok === true &&
      authHealth.service === "lebop-workspace-do" &&
      authHealth.wasm_instantiations === 0,
    `unexpected auth health: ${JSON.stringify(authHealth)}`,
  );

  // Edge workspace allowlist: unknown workspace slugs must fail closed with 404 before waking any DO.
  const unknownWsAuth = await fetch(`${baseUrl}/health?workspace=spray-unknown-ws`, {
    headers: { Authorization: `Bearer ${localRemoteToken}` },
  });
  assert(
    unknownWsAuth.status === 404,
    `expected 404 on unknown workspace slug, got ${unknownWsAuth.status}`,
  );
  const unknownWsWebhook = await fetch(`${baseUrl}/webhooks/linear?workspace=spray-unknown-ws`, {
    method: "POST",
    headers: {
      "Content-Type": "application/json",
      "Linear-Signature": "0".repeat(64),
    },
    body: JSON.stringify({ action: "create", type: "Issue", data: { id: "x" } }),
  });
  assert(
    unknownWsWebhook.status === 404,
    `expected 404 on webhook unknown workspace slug, got ${unknownWsWebhook.status}`,
  );

  // A. Auth guard check on /mcp and /rpc (must reject missing bearer token with 401)
  const unauthMcp = await fetch(`${baseUrl}/mcp`, {
    method: "POST",
    headers: { "Content-Type": "application/json" },
    body: JSON.stringify({ jsonrpc: "2.0", id: 1, method: "ping" }),
  });
  assert(unauthMcp.status === 401, `expected 401 on unauth /mcp, got ${unauthMcp.status}`);

  // B. Webhook HMAC-SHA256 verification (invalid -> 401, valid -> 200 + updates DO SQLite mirror!)
  const longDesc =
    "Synced directly into Durable Object SQLite via HMAC-verified Zig WASM.\n" +
    "Line 2 with extra details for max_bytes truncation testing.\n" +
    "Line 3 padding to ensure length exceeds 64 bytes cleanly.";
  const webhookPayload = JSON.stringify({
    action: "update",
    type: "Issue",
    webhookTimestamp: Date.now(),
    actor: { id: "human-1" },
    data: {
      id: "99999999-9999-4999-8999-999999999999",
      identifier: "LEB-9999",
      title: "Webhook-synced DO Mirror Issue",
      description: longDesc,
      priority: 2,
      state: { id: "st-1", name: "Todo", type: "unstarted" },
      updatedAt: new Date().toISOString(),
      team: { key: team },
    },
  });
  const badSigResp = await fetch(`${baseUrl}/webhooks/linear`, {
    method: "POST",
    headers: { "Content-Type": "application/json", "Linear-Signature": "0".repeat(64) },
    body: webhookPayload,
  });
  assert(
    badSigResp.status === 401,
    `expected 401 on invalid webhook signature, got ${badSigResp.status}`,
  );

  const validSig = createHmac("sha256", localWebhookSecret).update(webhookPayload).digest("hex");
  const okHookResp = await fetch(`${baseUrl}/webhooks/linear`, {
    method: "POST",
    headers: {
      "Content-Type": "application/json",
      "Linear-Signature": validSig,
      "Linear-Event": "Issue",
      "Linear-Delivery": "deliv-workerd-1",
    },
    body: webhookPayload,
  });
  assert(okHookResp.status === 200, `expected 200 on valid webhook, got ${okHookResp.status}`);
  const okHookJson = await okHookResp.json();
  const expectedLongDescHash = sha256(longDesc);
  assert(
    okHookJson.ok === true &&
      okHookJson.verified === true &&
      okHookJson.identifier === "LEB-9999" &&
      !okHookJson.suppressed_echo &&
      okHookJson.issue_shell?.metadata?._server?.description_hash === expectedLongDescHash,
    `unexpected webhook result: ${JSON.stringify(okHookJson)}`,
  );

  // Populate a second mirrored issue (LEB-9998) for batched mirror lookup tests
  const hook2 = await sendSignedWebhook(
    {
      action: "update",
      type: "Issue",
      webhookTimestamp: Date.now(),
      actor: { id: "human-1" },
      data: {
        id: "88888888-8888-4888-8888-888888888888",
        identifier: "LEB-9998",
        title: "Second Webhook-synced DO Mirror Issue",
        description: "Short body for batch test",
        priority: 3,
        state: { id: "st-2", name: "In Progress", type: "started" },
        updatedAt: new Date().toISOString(),
        team: { key: team },
      },
    },
    "Issue",
    "deliv-workerd-2",
  );
  assert(hook2.status === 200 && hook2.json.verified === true, "second webhook failed");

  // Populate a third mirrored issue with underscore + digit team key (`ENG_2-77`) to verify Zig/TS identifier parity
  const hookEng2 = await sendSignedWebhook(
    {
      action: "update",
      type: "Issue",
      webhookTimestamp: Date.now(),
      actor: { id: "human-1" },
      data: {
        id: "77777777-7777-4777-8777-777777777779",
        identifier: "ENG_2-77",
        title: "Underscore/Digit Team Key Mirror Issue",
        description: "Matches graphql.zig isSafeIssueIdentifier",
        priority: 2,
        state: { id: "st-1", name: "Todo", type: "unstarted" },
        updatedAt: new Date().toISOString(),
        team: { key: "ENG_2" },
      },
    },
    "Issue",
    "deliv-workerd-eng2",
  );
  assert(hookEng2.status === 200 && hookEng2.json.verified === true, "ENG_2-77 webhook failed");

  // C. Verify hot DO SQLite mirror reads (<5ms, zero Linear network call!):
  //    - standard lookup (verifying canonical description_hash), case-insensitive lookup (`leb-9999`),
  //      fields projection, max_bytes cap, full_content override, batched `identifiers[]`,
  //      and `workspace.fetch /issues/leb-9999` + `/issues/ENG_2-77`!
  const tMirror0 = performance.now();
  const mirrorResp = await rpcCall("issues.get", { identifier: "LEB-9999" });
  const mirrorMs = Number((performance.now() - tMirror0).toFixed(2));
  assert(mirrorResp.status === 200, `mirror read failed: ${mirrorResp.status}`);
  assert(
    mirrorResp.json.source === "do_sqlite_mirror" &&
      mirrorResp.json.issue?.metadata?.identifier === "LEB-9999" &&
      mirrorResp.json.issue?.metadata?._server?.description_hash === expectedLongDescHash,
    `expected do_sqlite_mirror hit with canonical description_hash, got ${JSON.stringify(mirrorResp.json)}`,
  );

  const eng2FetchResp = await rpcCall("workspace.fetch", { path: "/issues/ENG_2-77" });
  assert(
    eng2FetchResp.status === 200 &&
      eng2FetchResp.json.source === "do_sqlite_mirror" &&
      eng2FetchResp.json.identifier === "ENG_2-77",
    `workspace.fetch /issues/ENG_2-77 should hit mirror: ${JSON.stringify(eng2FetchResp.json)}`,
  );

  // C1. Case-insensitive indexed lookup (`leb-9999` -> `LEB-9999`)
  const lowerResp = await rpcCall("issues.get", { identifier: "leb-9999" });
  assert(
    lowerResp.status === 200 &&
      lowerResp.json.source === "do_sqlite_mirror" &&
      lowerResp.json.issue?.metadata?.identifier === "LEB-9999",
    `case-insensitive mirror hit failed: ${JSON.stringify(lowerResp.json)}`,
  );

  // C2. `fields` projection from DO SQLite mirror
  const projResp = await rpcCall("issues.get", {
    identifier: "leb-9999",
    fields: "identifier,title,state,priority",
  });
  assert(
    projResp.status === 200 &&
      projResp.json.source === "do_sqlite_mirror" &&
      projResp.json.issue?.identifier === "LEB-9999" &&
      projResp.json.issue?.priority === 2 &&
      projResp.json.issue?.state === "Todo" &&
      projResp.json.issue?.metadata === undefined &&
      projResp.json.issue?.description === undefined,
    `mirror fields projection mismatch: ${JSON.stringify(projResp.json)}`,
  );

  // C3. `max_bytes` truncation cap & `full_content: true` override on mirror hit (plus `lebop_call` compact unwrap!)
  const truncResp = await rpcCall("issues.get", { identifier: "LEB-9999", max_bytes: 40 });
  assert(
    truncResp.status === 200 &&
      truncResp.json.source === "do_sqlite_mirror" &&
      truncResp.json.content?.description_truncated === true &&
      truncResp.json.content?.description_original_bytes === Buffer.byteLength(longDesc, "utf8") &&
      Buffer.byteLength(truncResp.json.issue?.description ?? "", "utf8") <= 40,
    `mirror max_bytes truncation failed: ${JSON.stringify(truncResp.json)}`,
  );

  const fullResp = await rpcCall("issues.get", {
    identifier: "LEB-9999",
    max_bytes: 40,
    full_content: true,
  });
  assert(
    fullResp.status === 200 &&
      fullResp.json.source === "do_sqlite_mirror" &&
      fullResp.json.content?.description_truncated === false &&
      fullResp.json.issue?.description === longDesc,
    `mirror full_content override failed: ${JSON.stringify(fullResp.json)}`,
  );

  // C3b. Compact `lebop_call` unwraps cleanly into DO SQLite mirror hot path + metadata cache + publish.review SQLite persistence!
  const compactMirrorResp = await rpcCall("lebop_call", {
    op: "issues.get",
    arguments: { identifier: "LEB-9999" },
  });
  assert(
    compactMirrorResp.status === 200 &&
      compactMirrorResp.json.source === "do_sqlite_mirror" &&
      compactMirrorResp.json.issue?.metadata?.identifier === "LEB-9999",
    `compact lebop_call mirror unwrap failed: ${JSON.stringify(compactMirrorResp.json)}`,
  );

  // Compact `lebop_call` publish.review persists into `lebop_reviews` so a subsequent `publish.apply` sees it (and CAS rejects bad hash!)
  const compactRev = await rpcCall("lebop_call", {
    op: "publish.review",
    arguments: {
      changes: [{ op: "create", team_id: "00000000-0000-0000-0000-000000000001", title: "Compact reviewed title" }],
    },
  });
  assert(
    compactRev.status === 200 &&
      typeof compactRev.json.review_id === "string" &&
      typeof compactRev.json.content_hash === "string",
    `compact lebop_call publish.review failed: ${JSON.stringify(compactRev.json)}`,
  );
  const compactBadApply = await rpcCall("lebop_call", {
    op: "publish.apply",
    arguments: {
      review_id: compactRev.json.review_id,
      content_hash: "0000badhash",
      confirm: true,
    },
  });
  assert(
    compactBadApply.json?.error?.code === "cas_error",
    `compact lebop_call publish.apply should hydrate saved review and reject bad hash with cas_error, got ${JSON.stringify(compactBadApply.json)}`,
  );

  // C4. Batched `identifiers[]` mirror hit
  const batchMirrorResp = await rpcCall("issues.get", {
    identifiers: ["leb-9999", "leb-9998"],
    fields: "identifier,title,state,priority",
  });
  assert(
    batchMirrorResp.status === 200 &&
      batchMirrorResp.json.source === "do_sqlite_mirror" &&
      batchMirrorResp.json.count === 2 &&
      batchMirrorResp.json.issues?.[0]?.identifier === "LEB-9999" &&
      batchMirrorResp.json.issues?.[1]?.identifier === "LEB-9998",
    `batched mirror hit failed: ${JSON.stringify(batchMirrorResp.json)}`,
  );

  // C5. `workspace.fetch` mirror hit for `/issues/leb-9999`
  const fetchMirrorResp = await rpcCall("workspace.fetch", { path: "/issues/leb-9999" });
  assert(
    fetchMirrorResp.status === 200 &&
      fetchMirrorResp.json.source === "do_sqlite_mirror" &&
      fetchMirrorResp.json.kind === "issue" &&
      fetchMirrorResp.json.identifier === "LEB-9999",
    `workspace.fetch mirror hit failed: ${JSON.stringify(fetchMirrorResp.json)}`,
  );

  // C6. `fresh: true` bypasses DO SQLite mirror (LEB-9999 is synthetic -> hits Linear -> not_found)
  const freshBypassResp = await rpcCall("issues.get", {
    identifier: "LEB-9999",
    fresh: true,
  });
  assert(
    freshBypassResp.json.source !== "do_sqlite_mirror" &&
      freshBypassResp.json.error?.code === "not_found",
    `expected fresh:true to bypass mirror and hit live Linear, got ${JSON.stringify(freshBypassResp.json)}`,
  );

  // D. Live Streamable HTTP MCP through workerd -> lebop.wasm -> Linear API + Metadata TTL cache!
  const mcpInit = await mcpCall({
    jsonrpc: "2.0",
    id: 1,
    method: "initialize",
    params: { protocolVersion: "2024-11-05" },
  });
  assert(mcpInit.status === 200, "MCP init failed");
  assert(
    mcpInit.json.result.serverInfo.name === "lebop" &&
      typeof mcpInit.json.result.serverInfo.version === "string" &&
      mcpInit.json.result.serverInfo.version.length > 0,
    `MCP serverInfo mismatch: ${JSON.stringify(mcpInit.json)}`,
  );

  // D1. Metadata TTL cache: 1st list_teams is live, 2nd is do_sqlite_cache, fresh:true bypasses cache!
  const mcpTeams1 = await mcpCall({
    jsonrpc: "2.0",
    id: 2,
    method: "tools/call",
    params: { name: "list_teams", arguments: {} },
  });
  const teamsPayload1 = JSON.parse(mcpTeams1.json.result.content[0].text);
  assert(
    !mcpTeams1.json.result.isError &&
      teamsPayload1.teams.length > 0 &&
      teamsPayload1.source !== "do_sqlite_cache",
    `workerd live MCP list_teams failed: ${JSON.stringify(mcpTeams1.json)}`,
  );

  const mcpTeams2 = await mcpCall({
    jsonrpc: "2.0",
    id: 20,
    method: "tools/call",
    params: { name: "list_teams", arguments: {} },
  });
  const teamsPayload2 = JSON.parse(mcpTeams2.json.result.content[0].text);
  assert(
    !mcpTeams2.json.result.isError &&
      teamsPayload2.source === "do_sqlite_cache" &&
      teamsPayload2.teams.length === teamsPayload1.teams.length,
    `expected list_teams metadata cache hit, got ${JSON.stringify(teamsPayload2)}`,
  );

  const mcpTeamsFresh = await rpcCall("teams.list", { fresh: true });
  assert(
    mcpTeamsFresh.status === 200 &&
      mcpTeamsFresh.json.source !== "do_sqlite_cache" &&
      Array.isArray(mcpTeamsFresh.json.teams) &&
      mcpTeamsFresh.json.teams.length > 0,
    `expected fresh:true on teams.list to bypass metadata cache, got ${JSON.stringify(mcpTeamsFresh.json)}`,
  );

  // D2. Metadata TTL cache + manifest-derived alias resolution + webhook invalidation
  //     (`list_projects` -> `projects.list` cache hit -> Project webhook -> live miss + `get_viewer` alias!)
  const proj1 = await rpcCall("list_projects", { team });
  assert(
    proj1.status === 200 && proj1.json.source !== "do_sqlite_cache",
    `1st list_projects failed: ${JSON.stringify(proj1.json)}`,
  );
  const proj2 = await rpcCall("projects.list", { team });
  assert(
    proj2.status === 200 && proj2.json.source === "do_sqlite_cache",
    `projects.list expected manifest-alias cache hit after list_projects, got ${JSON.stringify(proj2.json)}`,
  );
  const viewerAlias = await rpcCall("get_viewer", {});
  assert(
    viewerAlias.status === 200 && viewerAlias.json.ok === true && viewerAlias.json.viewer?.id,
    `get_viewer manifest alias failed: ${JSON.stringify(viewerAlias.json)}`,
  );
  const projWebhook = await sendSignedWebhook(
    {
      action: "update",
      type: "Project",
      webhookTimestamp: Date.now(),
      actor: { id: "human-1" },
      data: {
        id: "77777777-7777-4777-8777-777777777777",
        name: "Webhook Invalidated Project",
        updatedAt: new Date().toISOString(),
      },
    },
    "Project",
    "deliv-workerd-proj-1",
  );
  assert(projWebhook.status === 200 && projWebhook.json.verified === true, "project webhook failed");

  const proj3 = await rpcCall("projects.list", { team });
  assert(
    proj3.status === 200 && proj3.json.source !== "do_sqlite_cache",
    `expected Project webhook to invalidate projects metadata cache, got ${JSON.stringify(proj3.json)}`,
  );

  // D3. Parallel read-only JSON-RPC batch (preserves exact order)
  const batchRpc = await mcpCall([
    { jsonrpc: "2.0", id: 30, method: "ping" },
    { jsonrpc: "2.0", id: 31, method: "tools/list", params: { profile: "compact" } },
    {
      jsonrpc: "2.0",
      id: 32,
      method: "tools/call",
      params: { name: "get_issue", arguments: { identifier: "leb-9999" } },
    },
  ]);
  assert(
    batchRpc.status === 200 &&
      Array.isArray(batchRpc.json) &&
      batchRpc.json.length === 3 &&
      batchRpc.json[0].id === 30 &&
      batchRpc.json[1].id === 31 &&
      batchRpc.json[1].result.tools.length === 3 &&
      batchRpc.json[2].id === 32 &&
      JSON.parse(batchRpc.json[2].result.content[0].text).source === "do_sqlite_mirror",
    `parallel read-only batch failed: ${JSON.stringify(batchRpc.json)}`,
  );

  // E. Enforce X-Lebop-Mode: read_only header on Streamable HTTP MCP
  const mcpRo = await mcpCall(
    {
      jsonrpc: "2.0",
      id: 3,
      method: "tools/call",
      params: { name: "update_issue", arguments: { identifier: "LEB-1", title: "blocked" } },
    },
    { "X-Lebop-Mode": "read_only" },
  );
  const mcpRoPayload = JSON.parse(mcpRo.json.result.content[0].text);
  assert(
    mcpRo.json.result.isError === true && mcpRoPayload.error.code === "permission_error",
    "read_only MCP guard failed",
  );

  // F. FULL LOOP: Native Zig CLI `--remote` -> Cloudflare workerd LebopWorkspaceDO -> lebop.wasm -> live Linear + DO SQLite mirror!
  const remoteCliTeams = spawnSync(
    binPath,
    ["--remote", `${baseUrl}/rpc`, "--remote-token", localRemoteToken, "teams", "--format", "json"],
    { encoding: "utf8", timeout: 20_000 },
  );
  assert(
    remoteCliTeams.status === 0,
    `native CLI --remote teams failed: ${remoteCliTeams.stdout} ${remoteCliTeams.stderr}`,
  );
  const remoteTeamsObj = JSON.parse(remoteCliTeams.stdout);
  assert(
    Array.isArray(remoteTeamsObj.teams) && remoteTeamsObj.teams.length > 0,
    "native CLI --remote teams empty",
  );

  const remoteCliMirror = spawnSync(
    binPath,
    [
      "--remote",
      `${baseUrl}/rpc`,
      "--remote-token",
      localRemoteToken,
      "show",
      "LEB-9999",
      "--no-relations",
      "--format",
      "json",
    ],
    { encoding: "utf8", timeout: 20_000 },
  );
  assert(
    remoteCliMirror.status === 0,
    `native CLI --remote mirror show failed: ${remoteCliMirror.stdout}`,
  );
  const remoteMirrorObj = JSON.parse(remoteCliMirror.stdout);
  assert(
    remoteMirrorObj.source === "do_sqlite_mirror",
    `expected mirror hit from native --remote CLI, got ${remoteCliMirror.stdout}`,
  );

  // F2. Native stdio MCP `--profile compact --remote` proxy round-trip against workerd DO
  const compactRemoteMcp = spawnSync(
    binPath,
    ["mcp", "--profile", "compact", "--remote", `${baseUrl}/mcp`, "--remote-token", localRemoteToken],
    {
      input: [
        JSON.stringify({
          jsonrpc: "2.0",
          id: 1,
          method: "initialize",
          params: { protocolVersion: "2024-11-05" },
        }),
        JSON.stringify({ jsonrpc: "2.0", id: 2, method: "tools/list" }),
        JSON.stringify({
          jsonrpc: "2.0",
          id: 3,
          method: "tools/call",
          params: {
            name: "lebop_call",
            arguments: { op: "issues.get", arguments: { identifier: "LEB-9999" } },
          },
        }),
      ].join("\n") + "\n",
      encoding: "utf8",
      timeout: 20_000,
    },
  );
  assert(
    compactRemoteMcp.status === 0,
    `native compact remote stdio MCP proxy failed: ${compactRemoteMcp.stdout} ${compactRemoteMcp.stderr}`,
  );
  const compactProxyLines = compactRemoteMcp.stdout
    .trim()
    .split("\n")
    .filter((l) => l.trim().length > 0)
    .map((l) => JSON.parse(l));
  assert(
    compactProxyLines.length === 3 &&
      compactProxyLines[1].result?.tools?.length === 3 &&
      JSON.parse(compactProxyLines[2].result?.content?.[0]?.text ?? "{}").source === "do_sqlite_mirror",
    `compact remote stdio MCP proxy mismatch: ${compactRemoteMcp.stdout}`,
  );

  // G. TigerStyle HTTP boundary hardening (malformed JSON -> 400, oversized MCP batch -> -32600,
  //    oversized >4 MiB payload -> 413, lease TTL clamping [1_000, 3_600_000])
  const badRpcResp = await fetch(`${baseUrl}/rpc`, {
    method: "POST",
    headers: { "Content-Type": "application/json", Authorization: `Bearer ${localRemoteToken}` },
    body: "{malformed-json",
  });
  const badRpcJson = await badRpcResp.json();
  assert(
    badRpcResp.status === 400 && badRpcJson.error?.code === "validation_error",
    `expected 400 validation_error on malformed /rpc JSON, got ${badRpcResp.status} ${JSON.stringify(badRpcJson)}`,
  );

  const badLeaseResp = await fetch(`${baseUrl}/leases`, {
    method: "POST",
    headers: { "Content-Type": "application/json", Authorization: `Bearer ${localRemoteToken}` },
    body: "{malformed-json",
  });
  const badLeaseJson = await badLeaseResp.json();
  assert(
    badLeaseResp.status === 400 && badLeaseJson.error?.code === "validation_error",
    `expected 400 validation_error on malformed /leases JSON, got ${badLeaseResp.status} ${JSON.stringify(badLeaseJson)}`,
  );

  const oversizedBatch = await mcpCall(
    Array.from({ length: 21 }, (_, idx) => ({ jsonrpc: "2.0", id: idx + 1, method: "ping" })),
  );
  assert(
    oversizedBatch.status === 400 && oversizedBatch.json.error?.code === -32600,
    `expected 400 -32600 on 21-item MCP batch, got ${oversizedBatch.status} ${JSON.stringify(oversizedBatch.json)}`,
  );

  const hugeBodyResp = await fetch(`${baseUrl}/rpc`, {
    method: "POST",
    headers: { "Content-Type": "application/json", Authorization: `Bearer ${localRemoteToken}` },
    body: "x".repeat(4 * 1024 * 1024 + 128),
  });
  assert(
    hugeBodyResp.status === 413,
    `expected 413 on >4 MiB /rpc body, got ${hugeBodyResp.status}`,
  );

  const tLease0 = Date.now();
  const leaseMaxResp = await fetch(`${baseUrl}/leases`, {
    method: "POST",
    headers: { "Content-Type": "application/json", Authorization: `Bearer ${localRemoteToken}` },
    body: JSON.stringify({ entity_id: "LEASE-MAX", holder_id: "h1", ttl_ms: 999999999999 }),
  });
  const leaseMaxJson = await leaseMaxResp.json();
  const maxDelta = (leaseMaxJson.lease?.expires_at ?? 0) - tLease0;
  assert(
    leaseMaxResp.status === 200 &&
      leaseMaxJson.lease?.acquired === true &&
      maxDelta >= 3_590_000 &&
      maxDelta <= 3_605_000,
    `expected max lease TTL clamped to 3_600_000, got delta=${maxDelta} ${JSON.stringify(leaseMaxJson)}`,
  );

  const tLease1 = Date.now();
  const leaseMinResp = await fetch(`${baseUrl}/leases`, {
    method: "POST",
    headers: { "Content-Type": "application/json", Authorization: `Bearer ${localRemoteToken}` },
    body: JSON.stringify({ entity_id: "LEASE-MIN", holder_id: "h1", ttl_ms: -5 }),
  });
  const leaseMinJson = await leaseMinResp.json();
  const minDelta = (leaseMinJson.lease?.expires_at ?? 0) - tLease1;
  assert(
    leaseMinResp.status === 200 &&
      leaseMinJson.lease?.acquired === true &&
      minDelta >= 500 &&
      minDelta <= 5_000,
    `expected min lease TTL clamped to 1_000, got delta=${minDelta} ${JSON.stringify(leaseMinJson)}`,
  );

  const badTtlResp = await fetch(`${baseUrl}/leases`, {
    method: "POST",
    headers: { "Content-Type": "application/json", Authorization: `Bearer ${localRemoteToken}` },
    body: JSON.stringify({ entity_id: "LEASE-BAD", holder_id: "h1", ttl_ms: "forever" }),
  });
  assert(
    badTtlResp.status === 400,
    `expected 400 on non-number ttl_ms, got ${badTtlResp.status}`,
  );

  // H. Single-query DO stats() shape + single cold-start Wasm instantiation verification
  const finalHealth = await (
    await fetch(`${baseUrl}/health`, {
      headers: { Authorization: `Bearer ${localRemoteToken}` },
    })
  ).json();
  assert(
    finalHealth.wasm_instantiations === 1 &&
      typeof finalHealth.stats?.entities === "number" &&
      finalHealth.stats.entities >= 3 &&
      typeof finalHealth.stats?.active_leases === "number" &&
      typeof finalHealth.stats?.events === "number" &&
      finalHealth.stats.events >= 4 &&
      typeof finalHealth.stats?.pending_reviews === "number",
    `unexpected finalHealth shape or wasm_instantiations (${finalHealth.wasm_instantiations}): ${JSON.stringify(finalHealth)}`,
  );

  console.log(
    JSON.stringify(
      {
        ok: true,
        workerd_do_healthy: true,
        wasm_instantiations: finalHealth.wasm_instantiations,
        webhook_hmac_verified: true,
        canonical_issue_shell_verified: true,
        do_sqlite_mirror_read_ms: mirrorMs,
        case_insensitive_mirror_verified: true,
        mirror_fields_and_max_bytes_verified: true,
        mirror_batch_and_workspace_fetch_verified: true,
        fresh_bypass_verified: true,
        metadata_cache_and_webhook_invalidation_verified: true,
        manifest_alias_resolution_verified: true,
        parallel_readonly_batch_verified: true,
        boundary_hardening_verified: true,
        lease_ttl_clamping_verified: true,
        workerd_live_mcp_teams: teamsPayload1.teams.length,
        read_only_policy_enforced: true,
        native_cli_remote_roundtrip_passed: true,
        do_stats: finalHealth.stats,
      },
      null,
      2,
    ),
  );
} finally {
  child.kill("SIGTERM");
  try {
    unlinkSync(devVarsPath);
  } catch {
    // ignore
  }
  try {
    rmSync(persistDir, { recursive: true, force: true });
  } catch {
    // ignore
  }
}
