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

const port = Number(process.env.LEBOP_WORKERD_PORT || 8791);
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
  const text = await res.text();
  return { status: res.status, headers: res.headers, json: text ? JSON.parse(text) : null };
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

  // A. Auth guard check on /mcp and /rpc (must reject missing bearer token with 401 + WWW-Authenticate: Bearer)
  const unauthMcp = await fetch(`${baseUrl}/mcp`, {
    method: "POST",
    headers: { "Content-Type": "application/json" },
    body: JSON.stringify({ jsonrpc: "2.0", id: 1, method: "ping" }),
  });
  assert(
    unauthMcp.status === 401 && unauthMcp.headers.get("WWW-Authenticate") === "Bearer",
    `expected 401 WWW-Authenticate: Bearer on unauth /mcp, got ${unauthMcp.status} www=${unauthMcp.headers.get("WWW-Authenticate")}`,
  );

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

  // D. Dual-Era Streamable HTTP MCP (`2026-07-28` + `2025-11-25` + SEP-2243) through workerd -> lebop.wasm!
  // D0a. CORS preflight `OPTIONS /mcp` includes `MCP-Protocol-Version`, `Mcp-Method`, `Mcp-Name`.
  const corsRes = await fetch(`${baseUrl}/mcp`, { method: "OPTIONS" });
  const corsAllowHeaders = corsRes.headers.get("Access-Control-Allow-Headers") ?? "";
  assert(
    corsRes.status === 204 &&
      corsAllowHeaders.includes("MCP-Protocol-Version") &&
      corsAllowHeaders.includes("Mcp-Method") &&
      corsAllowHeaders.includes("Mcp-Name"),
    `OPTIONS /mcp missing SEP-2243 CORS headers: status=${corsRes.status} headers=${corsAllowHeaders}`,
  );

  // D0b. Legacy `initialize` (`2025-11-25` & unknown version fallback -> `2025-11-25` + `Mcp-Session-Id`)
  //      and legacy `tools/list` (omits `resultType`).
  const mcpInit2025 = await mcpCall({
    jsonrpc: "2.0",
    id: 1,
    method: "initialize",
    params: { protocolVersion: "2025-11-25" },
  });
  assert(
    mcpInit2025.status === 200 &&
      mcpInit2025.json.result?.protocolVersion === "2025-11-25" &&
      Boolean(mcpInit2025.headers.get("Mcp-Session-Id")) &&
      mcpInit2025.json.result?.serverInfo?.name === "lebop" &&
      typeof mcpInit2025.json.result?.serverInfo?.version === "string" &&
      mcpInit2025.json.result.serverInfo.version.length > 0,
    `legacy 2025-11-25 initialize mismatch: ${JSON.stringify(mcpInit2025.json)}`,
  );

  const mcpInitFallback = await mcpCall({
    jsonrpc: "2.0",
    id: 101,
    method: "initialize",
    params: { protocolVersion: "1999-01-01" },
  });
  assert(
    mcpInitFallback.status === 200 &&
      mcpInitFallback.json.result?.protocolVersion === "2025-11-25" &&
      Boolean(mcpInitFallback.headers.get("Mcp-Session-Id")),
    `legacy unknown-version initialize must default to 2025-11-25: ${JSON.stringify(mcpInitFallback.json)}`,
  );

  const mcpLegacyTools = await mcpCall({ jsonrpc: "2.0", id: 102, method: "tools/list" });
  assert(
    mcpLegacyTools.status === 200 &&
      Boolean(mcpLegacyTools.headers.get("Mcp-Session-Id")) &&
      Array.isArray(mcpLegacyTools.json.result?.tools) &&
      mcpLegacyTools.json.result.resultType === undefined,
    `legacy tools/list must omit resultType: ${JSON.stringify(mcpLegacyTools.json)}`,
  );

  // D0c. Modern `2026-07-28` `server/discover` (stateless, NO `Mcp-Session-Id`, exact DiscoverResult).
  const mcpDiscover = await mcpCall(
    {
      jsonrpc: "2.0",
      id: 200,
      method: "server/discover",
      params: { _meta: { "io.modelcontextprotocol/protocolVersion": "2026-07-28" } },
    },
    {
      "MCP-Protocol-Version": "2026-07-28",
      "Mcp-Method": "server/discover",
    },
  );
  assert(
    mcpDiscover.status === 200 &&
      !mcpDiscover.headers.has("Mcp-Session-Id") &&
      mcpDiscover.json.result?.resultType === "complete" &&
      JSON.stringify(mcpDiscover.json.result?.supportedVersions) ===
        JSON.stringify(["2026-07-28", "2025-11-25", "2025-06-18", "2025-03-26", "2024-11-05"]) &&
      typeof mcpDiscover.json.result?.capabilities?.tools === "object" &&
      mcpDiscover.json.result?._meta?.["io.modelcontextprotocol/serverInfo"]?.name === "lebop" &&
      typeof mcpDiscover.json.result?._meta?.["io.modelcontextprotocol/serverInfo"]?.version ===
        "string" &&
      typeof mcpDiscover.json.result?.instructions === "string" &&
      mcpDiscover.json.result.instructions.length > 0 &&
      mcpDiscover.json.result?.ttlMs === 3_600_000 &&
      mcpDiscover.json.result?.cacheScope === "private",
    `2026-07-28 server/discover mismatch: status=${mcpDiscover.status} session=${mcpDiscover.headers.get("Mcp-Session-Id")} body=${JSON.stringify(mcpDiscover.json)}`,
  );

  // D0d. Modern `2026-07-28` stateless `tools/list` (no initialize, NO `Mcp-Session-Id`).
  const mcpModernList = await mcpCall(
    {
      jsonrpc: "2.0",
      id: 201,
      method: "tools/list",
      params: { _meta: { "io.modelcontextprotocol/protocolVersion": "2026-07-28" } },
    },
    {
      "MCP-Protocol-Version": "2026-07-28",
      "Mcp-Method": "tools/list",
    },
  );
  assert(
    mcpModernList.status === 200 &&
      !mcpModernList.headers.has("Mcp-Session-Id") &&
      mcpModernList.json.result?.resultType === "complete" &&
      mcpModernList.json.result?.ttlMs === 3_600_000 &&
      mcpModernList.json.result?.cacheScope === "private" &&
      Array.isArray(mcpModernList.json.result?.tools) &&
      mcpModernList.json.result.tools.length === 17,
    `2026-07-28 tools/list mismatch: status=${mcpModernList.status} body=${JSON.stringify(mcpModernList.json)}`,
  );

  // D0e. Modern `2026-07-28` stateless `tools/call` (plain `Mcp-Name` AND Base64 sentinel `=?base64?Z2V0X2lzc3Vl?=`).
  const mcpModernCall = await mcpCall(
    {
      jsonrpc: "2.0",
      id: 202,
      method: "tools/call",
      params: {
        name: "get_issue",
        arguments: { identifier: "LEB-9999" },
        _meta: { "io.modelcontextprotocol/protocolVersion": "2026-07-28" },
      },
    },
    {
      "MCP-Protocol-Version": "2026-07-28",
      "Mcp-Method": "tools/call",
      "Mcp-Name": "get_issue",
    },
  );
  assert(
    mcpModernCall.status === 200 &&
      !mcpModernCall.headers.has("Mcp-Session-Id") &&
      mcpModernCall.json.result?.resultType === "complete" &&
      JSON.parse(mcpModernCall.json.result?.content?.[0]?.text ?? "{}").source ===
        "do_sqlite_mirror",
    `2026-07-28 tools/call mismatch: status=${mcpModernCall.status} body=${JSON.stringify(mcpModernCall.json)}`,
  );

  const mcpModernCallB64 = await mcpCall(
    {
      jsonrpc: "2.0",
      id: 203,
      method: "tools/call",
      params: {
        name: "get_issue",
        arguments: { identifier: "LEB-9999" },
        _meta: { "io.modelcontextprotocol/protocolVersion": "2026-07-28" },
      },
    },
    {
      "MCP-Protocol-Version": "2026-07-28",
      "Mcp-Method": "tools/call",
      "Mcp-Name": "=?base64?Z2V0X2lzc3Vl?=",
    },
  );
  assert(
    mcpModernCallB64.status === 200 &&
      !mcpModernCallB64.headers.has("Mcp-Session-Id") &&
      mcpModernCallB64.json.result?.resultType === "complete" &&
      JSON.parse(mcpModernCallB64.json.result?.content?.[0]?.text ?? "{}").source ===
        "do_sqlite_mirror",
    `2026-07-28 base64 Mcp-Name tools/call mismatch: status=${mcpModernCallB64.status} body=${JSON.stringify(mcpModernCallB64.json)}`,
  );

  // D0f. Unsupported protocol version -> HTTP 400 + JSON-RPC -32022 with `data.requested` & `data.supported`.
  const mcpUnsupported = await mcpCall(
    {
      jsonrpc: "2.0",
      id: 204,
      method: "server/discover",
      params: { _meta: { "io.modelcontextprotocol/protocolVersion": "2099-01-01" } },
    },
    {
      "MCP-Protocol-Version": "2099-01-01",
      "Mcp-Method": "server/discover",
    },
  );
  assert(
    mcpUnsupported.status === 400 &&
      !mcpUnsupported.headers.has("Mcp-Session-Id") &&
      mcpUnsupported.json.error?.code === -32022 &&
      mcpUnsupported.json.error?.data?.requested === "2099-01-01" &&
      Array.isArray(mcpUnsupported.json.error?.data?.supported) &&
      mcpUnsupported.json.error.data.supported.includes("2026-07-28"),
    `expected 400 -32022 on unsupported version, got ${mcpUnsupported.status} ${JSON.stringify(mcpUnsupported.json)}`,
  );

  // D0g. SEP-2243 `HeaderMismatch` rejections -> HTTP 400 + JSON-RPC -32020.
  const mcpMissingMethod = await mcpCall(
    {
      jsonrpc: "2.0",
      id: 205,
      method: "tools/list",
      params: { _meta: { "io.modelcontextprotocol/protocolVersion": "2026-07-28" } },
    },
    {
      "MCP-Protocol-Version": "2026-07-28",
    },
  );
  assert(
    mcpMissingMethod.status === 400 && mcpMissingMethod.json.error?.code === -32020,
    `expected 400 -32020 on missing Mcp-Method, got ${mcpMissingMethod.status} ${JSON.stringify(mcpMissingMethod.json)}`,
  );

  const mcpMethodMismatch = await mcpCall(
    {
      jsonrpc: "2.0",
      id: 206,
      method: "tools/call",
      params: { name: "get_issue", arguments: { identifier: "LEB-9999" } },
    },
    {
      "MCP-Protocol-Version": "2026-07-28",
      "Mcp-Method": "tools/list",
      "Mcp-Name": "get_issue",
    },
  );
  assert(
    mcpMethodMismatch.status === 400 && mcpMethodMismatch.json.error?.code === -32020,
    `expected 400 -32020 on mismatched Mcp-Method, got ${mcpMethodMismatch.status} ${JSON.stringify(mcpMethodMismatch.json)}`,
  );

  const mcpNameMismatch = await mcpCall(
    {
      jsonrpc: "2.0",
      id: 207,
      method: "tools/call",
      params: { name: "get_issue", arguments: { identifier: "LEB-9999" } },
    },
    {
      "MCP-Protocol-Version": "2026-07-28",
      "Mcp-Method": "tools/call",
      "Mcp-Name": "wrong_tool",
    },
  );
  assert(
    mcpNameMismatch.status === 400 && mcpNameMismatch.json.error?.code === -32020,
    `expected 400 -32020 on mismatched Mcp-Name, got ${mcpNameMismatch.status} ${JSON.stringify(mcpNameMismatch.json)}`,
  );

  const mcpProtoMetaMismatch = await mcpCall(
    {
      jsonrpc: "2.0",
      id: 208,
      method: "server/discover",
      params: { _meta: { "io.modelcontextprotocol/protocolVersion": "2025-11-25" } },
    },
    {
      "MCP-Protocol-Version": "2026-07-28",
      "Mcp-Method": "server/discover",
    },
  );
  assert(
    mcpProtoMetaMismatch.status === 400 && mcpProtoMetaMismatch.json.error?.code === -32020,
    `expected 400 -32020 on MCP-Protocol-Version vs _meta mismatch, got ${mcpProtoMetaMismatch.status} ${JSON.stringify(mcpProtoMetaMismatch.json)}`,
  );

  // D0h. Unknown RPC method & `initialize` under MCP 2026-07-28 -> HTTP 404 + JSON-RPC -32601.
  const mcpModernInit = await mcpCall(
    {
      jsonrpc: "2.0",
      id: 209,
      method: "initialize",
      params: { protocolVersion: "2026-07-28" },
    },
    {
      "MCP-Protocol-Version": "2026-07-28",
      "Mcp-Method": "initialize",
    },
  );
  assert(
    mcpModernInit.status === 404 &&
      !mcpModernInit.headers.has("Mcp-Session-Id") &&
      mcpModernInit.json.error?.code === -32601,
    `expected 404 -32601 on initialize under 2026-07-28, got ${mcpModernInit.status} ${JSON.stringify(mcpModernInit.json)}`,
  );

  const mcpModernUnknown = await mcpCall(
    {
      jsonrpc: "2.0",
      id: 210,
      method: "prompts/list",
    },
    {
      "MCP-Protocol-Version": "2026-07-28",
      "Mcp-Method": "prompts/list",
    },
  );
  assert(
    mcpModernUnknown.status === 404 &&
      !mcpModernUnknown.headers.has("Mcp-Session-Id") &&
      mcpModernUnknown.json.error?.code === -32601,
    `expected 404 -32601 on unknown method under 2026-07-28, got ${mcpModernUnknown.status} ${JSON.stringify(mcpModernUnknown.json)}`,
  );

  // D0i. JSON-RPC batch array under MCP 2026-07-28 -> HTTP 400 + JSON-RPC -32600.
  const mcpModernBatch = await mcpCall(
    [{ jsonrpc: "2.0", id: 211, method: "ping" }],
    {
      "MCP-Protocol-Version": "2026-07-28",
    },
  );
  assert(
    mcpModernBatch.status === 400 &&
      !mcpModernBatch.headers.has("Mcp-Session-Id") &&
      mcpModernBatch.json.error?.code === -32600,
    `expected 400 -32600 on batch under 2026-07-28, got ${mcpModernBatch.status} ${JSON.stringify(mcpModernBatch.json)}`,
  );

  // D0j. Base64-encoded Mcp-Method (`tools/list`), spoofed Mcp-Name on ping -> 400 -32020, missing method -> 400 -32600.
  const mcpB64Method = await mcpCall(
    {
      jsonrpc: "2.0",
      id: 212,
      method: "tools/list",
      params: { profile: "compact" },
    },
    {
      "MCP-Protocol-Version": "2026-07-28",
      "Mcp-Method": "=?base64?dG9vbHMvbGlzdA==?=",
    },
  );
  assert(
    mcpB64Method.status === 200 &&
      !mcpB64Method.headers.has("Mcp-Session-Id") &&
      mcpB64Method.json.result?.resultType === "complete" &&
      mcpB64Method.json.result?.tools?.length === 3,
    `Base64 Mcp-Method failed: ${mcpB64Method.status} ${JSON.stringify(mcpB64Method.json)}`,
  );

  const mcpSpoofedName = await mcpCall(
    { jsonrpc: "2.0", id: 213, method: "ping" },
    {
      "MCP-Protocol-Version": "2026-07-28",
      "Mcp-Method": "ping",
      "Mcp-Name": "spoofed_tool",
    },
  );
  assert(
    mcpSpoofedName.status === 400 && mcpSpoofedName.json.error?.code === -32020,
    `expected 400 -32020 on unexpected Mcp-Name for ping, got ${mcpSpoofedName.status} ${JSON.stringify(mcpSpoofedName.json)}`,
  );

  const mcpMissingBodyMethod = await mcpCall({ jsonrpc: "2.0" });
  assert(
    mcpMissingBodyMethod.status === 400 &&
      mcpMissingBodyMethod.json.error?.code === -32600 &&
      !mcpMissingBodyMethod.headers.has("Mcp-Session-Id"),
    `expected 400 -32600 (no minted Mcp-Session-Id) on missing method, got ${mcpMissingBodyMethod.status} ${JSON.stringify(mcpMissingBodyMethod.json)}`,
  );

  // D0k. Modern 2026-07-28 notifications missing Mcp-Method or MCP-Protocol-Version -> 400 -32020;
  //      empty MCP-Protocol-Version header -> 400 -32022; non-canonical Base64 Mcp-Name -> 400 -32020.
  const mcpNotifNoMethod = await mcpCall(
    { jsonrpc: "2.0", method: "notifications/initialized" },
    { "MCP-Protocol-Version": "2026-07-28" },
  );
  assert(
    mcpNotifNoMethod.status === 400 && mcpNotifNoMethod.json.error?.code === -32020,
    `expected 400 -32020 on modern notification missing Mcp-Method, got ${mcpNotifNoMethod.status} ${JSON.stringify(mcpNotifNoMethod.json)}`,
  );

  const mcpNotifNoProto = await mcpCall(
    {
      jsonrpc: "2.0",
      method: "notifications/initialized",
      params: { _meta: { "io.modelcontextprotocol/protocolVersion": "2026-07-28" } },
    },
    { "Mcp-Method": "notifications/initialized" },
  );
  assert(
    mcpNotifNoProto.status === 400 && mcpNotifNoProto.json.error?.code === -32020,
    `expected 400 -32020 on modern notification missing MCP-Protocol-Version, got ${mcpNotifNoProto.status} ${JSON.stringify(mcpNotifNoProto.json)}`,
  );

  const mcpEmptyProto = await mcpCall(
    { jsonrpc: "2.0", id: 214, method: "ping" },
    { "MCP-Protocol-Version": "" },
  );
  assert(
    mcpEmptyProto.status === 400 && mcpEmptyProto.json.error?.code === -32022,
    `expected 400 -32022 on empty MCP-Protocol-Version header, got ${mcpEmptyProto.status} ${JSON.stringify(mcpEmptyProto.json)}`,
  );

  const mcpBadB64Pad = await mcpCall(
    {
      jsonrpc: "2.0",
      id: 215,
      method: "tools/call",
      params: { name: "café", arguments: {} },
    },
    {
      "MCP-Protocol-Version": "2026-07-28",
      "Mcp-Method": "tools/call",
      "Mcp-Name": "=?base64?Y2Fmw6l=?=",
    },
  );
  assert(
    mcpBadB64Pad.status === 400 && mcpBadB64Pad.json.error?.code === -32020,
    `expected 400 -32020 on non-canonical base64 pad bits, got ${mcpBadB64Pad.status} ${JSON.stringify(mcpBadB64Pad.json)}`,
  );

  const mcpEmptyB64 = await mcpCall(
    {
      jsonrpc: "2.0",
      id: 216,
      method: "tools/call",
      params: { name: "get_issue", arguments: {} },
    },
    {
      "MCP-Protocol-Version": "2026-07-28",
      "Mcp-Method": "tools/call",
      "Mcp-Name": "=?base64??=",
    },
  );
  assert(
    mcpEmptyB64.status === 400 && mcpEmptyB64.json.error?.code === -32020,
    `expected 400 -32020 on empty base64 sentinel, got ${mcpEmptyB64.status} ${JSON.stringify(mcpEmptyB64.json)}`,
  );

  // D0l. Legacy batch hardening (Mcp-Method/Mcp-Name -> 400 -32020; [1, null] -> two -32600;
  //      missing/non-string method -> -32600; server/discover in batch -> 400 -32600)
  const batchMethodHdr = await mcpCall(
    [{ jsonrpc: "2.0", id: 220, method: "ping" }],
    { "Mcp-Method": "ping" },
  );
  assert(
    batchMethodHdr.status === 400 && batchMethodHdr.json.error?.code === -32020,
    `expected 400 -32020 on batch with Mcp-Method, got ${batchMethodHdr.status} ${JSON.stringify(batchMethodHdr.json)}`,
  );

  const batchNonObj = await mcpCall([1, null]);
  assert(
    batchNonObj.status === 200 &&
      Array.isArray(batchNonObj.json) &&
      batchNonObj.json.length === 2 &&
      batchNonObj.json[0].error?.code === -32600 &&
      batchNonObj.json[1].error?.code === -32600,
    `expected two -32600 errors for [1, null] batch, got ${batchNonObj.status} ${JSON.stringify(batchNonObj.json)}`,
  );

  const batchBadMethods = await mcpCall([
    { jsonrpc: "2.0" },
    { jsonrpc: "2.0", id: 221, method: 123 },
  ]);
  assert(
    batchBadMethods.status === 200 &&
      Array.isArray(batchBadMethods.json) &&
      batchBadMethods.json.length === 2 &&
      batchBadMethods.json[0].error?.code === -32600 &&
      batchBadMethods.json[1].error?.code === -32600,
    `expected two -32600 errors for missing/non-string methods in batch, got ${batchBadMethods.status} ${JSON.stringify(batchBadMethods.json)}`,
  );

  const batchDiscover = await mcpCall([{ jsonrpc: "2.0", id: 222, method: "server/discover" }]);
  assert(
    batchDiscover.status === 400 &&
      !batchDiscover.headers.has("Mcp-Session-Id") &&
      batchDiscover.json.error?.code === -32600,
    `expected 400 -32600 on server/discover in batch, got ${batchDiscover.status} ${JSON.stringify(batchDiscover.json)}`,
  );

  // D0m. Strict tools/call validation & 2026-07-28 isError + resultType: "complete" (unknown tool, bad params/args, read_only)
  const tcBadArgs = await mcpCall(
    {
      jsonrpc: "2.0",
      id: 230,
      method: "tools/call",
      params: { name: "get_issue", arguments: "not-an-object" },
    },
    {
      "MCP-Protocol-Version": "2026-07-28",
      "Mcp-Method": "tools/call",
      "Mcp-Name": "get_issue",
    },
  );
  assert(
    tcBadArgs.status === 200 &&
      !tcBadArgs.headers.has("Mcp-Session-Id") &&
      tcBadArgs.json.result?.resultType === "complete" &&
      tcBadArgs.json.result?.isError === true &&
      JSON.parse(tcBadArgs.json.result?.content?.[0]?.text ?? "{}").error?.code ===
        "invalid_arguments",
    `expected invalid_arguments on string tools/call arguments, got ${JSON.stringify(tcBadArgs.json)}`,
  );

  const tcMissingParams = await mcpCall(
    { jsonrpc: "2.0", id: 231, method: "tools/call" },
    { "MCP-Protocol-Version": "2026-07-28", "Mcp-Method": "tools/call" },
  );
  assert(
    tcMissingParams.status === 200 &&
      !tcMissingParams.headers.has("Mcp-Session-Id") &&
      tcMissingParams.json.result?.resultType === "complete" &&
      tcMissingParams.json.result?.isError === true &&
      JSON.parse(tcMissingParams.json.result?.content?.[0]?.text ?? "{}").error?.code === "not_found",
    `expected not_found on missing tools/call params, got ${JSON.stringify(tcMissingParams.json)}`,
  );

  const tcUnknownModern = await mcpCall(
    {
      jsonrpc: "2.0",
      id: 232,
      method: "tools/call",
      params: { name: "unknown_tool_xyz", arguments: {} },
    },
    {
      "MCP-Protocol-Version": "2026-07-28",
      "Mcp-Method": "tools/call",
      "Mcp-Name": "unknown_tool_xyz",
    },
  );
  assert(
    tcUnknownModern.status === 200 &&
      !tcUnknownModern.headers.has("Mcp-Session-Id") &&
      tcUnknownModern.json.result?.resultType === "complete" &&
      tcUnknownModern.json.result?.isError === true,
    `expected 2026-07-28 unknown tool isError + resultType:complete, got ${JSON.stringify(tcUnknownModern.json)}`,
  );

  // D0n. HTTP semantics on /mcp: GET/PUT -> 405 (Allow includes OPTIONS), DELETE (legacy 204 vs 2026-07-28 405),
  //      Content-Type: text/plain -> 415, Mcp-Session-Id echo + empty-header regeneration.
  const getMcpRes = await fetch(`${baseUrl}/mcp`, {
    method: "GET",
    headers: { Authorization: `Bearer ${localRemoteToken}` },
  });
  assert(
    getMcpRes.status === 405 && (getMcpRes.headers.get("Allow") ?? "").includes("OPTIONS"),
    `GET /mcp expected 405 with OPTIONS in Allow, got ${getMcpRes.status} Allow=${getMcpRes.headers.get("Allow")}`,
  );

  const putMcpRes = await fetch(`${baseUrl}/mcp`, {
    method: "PUT",
    headers: { Authorization: `Bearer ${localRemoteToken}` },
  });
  assert(
    putMcpRes.status === 405 && (putMcpRes.headers.get("Allow") ?? "").includes("OPTIONS"),
    `PUT /mcp expected 405 with OPTIONS in Allow, got ${putMcpRes.status} Allow=${putMcpRes.headers.get("Allow")}`,
  );

  const delLegacyRes = await fetch(`${baseUrl}/mcp`, {
    method: "DELETE",
    headers: { Authorization: `Bearer ${localRemoteToken}` },
  });
  assert(delLegacyRes.status === 204, `legacy DELETE /mcp expected 204, got ${delLegacyRes.status}`);

  const delModernRes = await fetch(`${baseUrl}/mcp`, {
    method: "DELETE",
    headers: {
      Authorization: `Bearer ${localRemoteToken}`,
      "MCP-Protocol-Version": "2026-07-28",
    },
  });
  assert(
    delModernRes.status === 405 && delModernRes.headers.get("Allow") === "POST, OPTIONS",
    `2026-07-28 DELETE /mcp expected 405 Allow: POST, OPTIONS, got ${delModernRes.status} Allow=${delModernRes.headers.get("Allow")}`,
  );

  const badCtRes = await fetch(`${baseUrl}/mcp`, {
    method: "POST",
    headers: {
      Authorization: `Bearer ${localRemoteToken}`,
      "Content-Type": "text/plain",
    },
    body: JSON.stringify({ jsonrpc: "2.0", id: 240, method: "ping" }),
  });
  assert(badCtRes.status === 415, `POST /mcp text/plain expected 415, got ${badCtRes.status}`);

  const sidEchoRes = await mcpCall(
    { jsonrpc: "2.0", id: 241, method: "ping" },
    { "Mcp-Session-Id": "workerd-sess-echo-1" },
  );
  assert(
    sidEchoRes.status === 200 &&
      sidEchoRes.headers.get("Mcp-Session-Id") === "workerd-sess-echo-1" &&
      sidEchoRes.headers.get("Access-Control-Expose-Headers") === "Mcp-Session-Id",
    `legacy Mcp-Session-Id echo failed: sid=${sidEchoRes.headers.get("Mcp-Session-Id")} expose=${sidEchoRes.headers.get("Access-Control-Expose-Headers")}`,
  );

  const sidEmptyRes = await mcpCall(
    { jsonrpc: "2.0", id: 242, method: "ping" },
    { "Mcp-Session-Id": "" },
  );
  assert(
    sidEmptyRes.status === 200 &&
      Boolean(sidEmptyRes.headers.get("Mcp-Session-Id")) &&
      sidEmptyRes.headers.get("Access-Control-Expose-Headers") === "Mcp-Session-Id",
    `empty Mcp-Session-Id must regenerate valid UUID: sid=${sidEmptyRes.headers.get("Mcp-Session-Id")}`,
  );

  // Legacy 2024-11-05 handshake still works cleanly.
  const mcpInit = await mcpCall({
    jsonrpc: "2.0",
    id: 1,
    method: "initialize",
    params: { protocolVersion: "2024-11-05" },
  });
  assert(mcpInit.status === 200, "MCP init failed");
  assert(
    mcpInit.json.result.protocolVersion === "2024-11-05" &&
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

  // E. Enforce X-Lebop-Mode: read_only header on Streamable HTTP MCP (legacy AND 2026-07-28)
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

  const mcpRoModern = await mcpCall(
    {
      jsonrpc: "2.0",
      id: 233,
      method: "tools/call",
      params: { name: "update_issue", arguments: { identifier: "LEB-1", title: "blocked" } },
    },
    {
      "X-Lebop-Mode": "read_only",
      "MCP-Protocol-Version": "2026-07-28",
      "Mcp-Method": "tools/call",
      "Mcp-Name": "update_issue",
    },
  );
  const mcpRoModernPayload = JSON.parse(mcpRoModern.json.result.content[0].text);
  assert(
    mcpRoModern.status === 200 &&
      !mcpRoModern.headers.has("Mcp-Session-Id") &&
      mcpRoModern.json.result?.resultType === "complete" &&
      mcpRoModern.json.result?.isError === true &&
      mcpRoModernPayload.error?.code === "permission_error",
    `2026-07-28 read_only MCP guard failed: ${JSON.stringify(mcpRoModern.json)}`,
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

  // F3. Native stdio MCP `--remote` proxy forwarding a `2026-07-28` `server/discover` + `tools/call` sequence
  //     (verifies `mcp_stdio.zig` mirrors `MCP-Protocol-Version`, `Mcp-Method`, `Mcp-Name` automatically to workerd!).
  const modernRemoteMcp = spawnSync(
    binPath,
    ["mcp", "--remote", `${baseUrl}/mcp`, "--remote-token", localRemoteToken],
    {
      input: [
        JSON.stringify({
          jsonrpc: "2.0",
          id: 1,
          method: "server/discover",
          params: { _meta: { "io.modelcontextprotocol/protocolVersion": "2026-07-28" } },
        }),
        JSON.stringify({
          jsonrpc: "2.0",
          id: 2,
          method: "tools/call",
          params: {
            name: "get_issue",
            arguments: { identifier: "LEB-9999" },
            _meta: { "io.modelcontextprotocol/protocolVersion": "2026-07-28" },
          },
        }),
      ].join("\n") + "\n",
      encoding: "utf8",
      timeout: 20_000,
    },
  );
  assert(
    modernRemoteMcp.status === 0,
    `native 2026-07-28 remote stdio MCP proxy failed: ${modernRemoteMcp.stdout} ${modernRemoteMcp.stderr}`,
  );
  const modernProxyLines = modernRemoteMcp.stdout
    .trim()
    .split("\n")
    .filter((l) => l.trim().length > 0)
    .map((l) => JSON.parse(l));
  assert(
    modernProxyLines.length === 2 &&
      modernProxyLines[0].result?.resultType === "complete" &&
      modernProxyLines[0].result?.supportedVersions?.includes("2026-07-28") &&
      modernProxyLines[0].result?._meta?.["io.modelcontextprotocol/serverInfo"]?.name === "lebop" &&
      modernProxyLines[1].result?.resultType === "complete" &&
      JSON.parse(modernProxyLines[1].result?.content?.[0]?.text ?? "{}").source === "do_sqlite_mirror",
    `2026-07-28 remote stdio MCP proxy mismatch: ${modernRemoteMcp.stdout}`,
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
        dual_era_mcp_2026_and_sep_2243_verified: true,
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
