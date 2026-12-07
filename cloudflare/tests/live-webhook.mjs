#!/usr/bin/env bun
/**
 * Full Live Cloudflare DO + Real Linear Webhook + Self-Echo + Leases + Streamable HTTP + Remote Stdio MCP E2E!
 * Zero mocks: creates a real scratch issue in the configured sandbox workspace, verifies Linear delivers a real
 * HMAC-signed webhook to `<LEBOP_WORKER_URL>/webhooks/linear`, verifies
 * DO SQLite mirror auto-updates, verifies self-echo suppression, tests lease contention, tests
 * `lebop mcp --remote` stdio-to-DO proxying, and archives the scratch issue in `finally`.
 */
import { spawn, spawnSync } from "node:child_process";
import { resolve } from "node:path";
import { loadDotEnv, resolveCfAccess } from "../scripts_util.mjs";

const rootDir = resolve(import.meta.dir, "../..");
const binPath = resolve(rootDir, "zig-out/bin/lebop");

function assert(cond, msg) {
  if (!cond) throw new Error(`Live Webhook/DO E2E failed: ${msg}`);
}

const dotEnv = loadDotEnv(resolve(rootDir, ".env.local"));
const workerUrl = (
  process.argv[2] ||
  process.env.LEBOP_WORKER_URL ||
  dotEnv.LEBOP_WORKER_URL ||
  ""
).replace(/\/$/, "");
assert(workerUrl, "worker URL required: pass as argv[2] or set LEBOP_WORKER_URL in .env.local");
const secondWorkspace = process.env.LEBOP_2ND_WORKSPACE || dotEnv.LEBOP_2ND_WORKSPACE || "";
const targetWorkspace =
  process.argv[3] || process.env.LEBOP_LIVE_WORKSPACE || dotEnv.LEBOP_LIVE_WORKSPACE || "lebop-playground";
const linearKey =
  secondWorkspace && targetWorkspace === secondWorkspace
    ? dotEnv.LEBOP_2ND_SANDBOX_TOKEN || ""
    : process.env.LINEAR_API_KEY || dotEnv.LINEAR_API_KEY || dotEnv.LEBOP_SANDBOX_TOKEN || "";
const remoteToken = process.env.LEBOP_REMOTE_TOKEN || dotEnv.LEBOP_REMOTE_TOKEN || "";
const cfAccess = resolveCfAccess(dotEnv);
const cfAccessClientId = cfAccess.clientId;
const cfAccessClientSecret = cfAccess.clientSecret;
assert(linearKey && remoteToken, "workspace token and LEBOP_REMOTE_TOKEN required in .env.local");

const authHeaders = {
  "Content-Type": "application/json",
  Authorization: `Bearer ${remoteToken}`,
  "X-Lebop-Workspace": targetWorkspace,
  ...cfAccess.headers,
};

function runDirectCli(args) {
  const r = spawnSync(binPath, args, {
    encoding: "utf8",
    timeout: 30_000,
    env: {
      ...process.env,
      LEBOP_HOME: "/tmp/lebop-webhook-e2e-empty",
      LINEAR_API_KEY: linearKey,
      LEBOP_SANDBOX_TOKEN: linearKey,
      LEBOP_REMOTE_URL: "",
      LEBOP_REMOTE_TOKEN: "",
    },
  });
  return { status: r.status, stdout: r.stdout ?? "", stderr: r.stderr ?? "" };
}

const teamList = runDirectCli(["teams", "--format", "json"]);
assert(teamList.status === 0, `direct CLI teams failed: ${teamList.stdout}`);
const team = JSON.parse(teamList.stdout).teams?.[0]?.key;
assert(team, "could not resolve team key for webhook workspace");

async function mcpPost(body, query = "", extraHeaders = {}) {
  const res = await fetch(`${workerUrl}/mcp${query}`, {
    method: "POST",
    headers: { ...authHeaders, ...extraHeaders },
    body: JSON.stringify(body),
  });
  const text = await res.text();
  return {
    status: res.status,
    headers: res.headers,
    json: text ? JSON.parse(text) : null,
  };
}

async function getEvents(since = 0) {
  const res = await fetch(`${workerUrl}/events?since=${since}&limit=100`, {
    headers: {
      Authorization: `Bearer ${remoteToken}`,
      "X-Lebop-Workspace": targetWorkspace,
      ...cfAccess.headers,
    },
  });
  assert(res.status === 200, `GET /events failed: ${res.status}`);
  return res.json();
}

async function getLatestEventSeq() {
  let cursor = 0;
  for (let page = 0; page < 100; page++) {
    const data = await getEvents(cursor);
    if (!Array.isArray(data.events) || data.events.length === 0) return cursor;
    cursor = data.events[data.events.length - 1].seq;
    if (data.events.length < 100) return cursor;
  }
  return cursor;
}

async function pollForEvent(sinceSeq, predicate, timeoutMs = 15_000) {
  const deadline = Date.now() + timeoutMs;
  let cursor = sinceSeq;
  while (Date.now() < deadline) {
    const data = await getEvents(cursor);
    if (Array.isArray(data.events) && data.events.length > 0) {
      const hit = data.events.find(predicate);
      const tailSeq = data.events[data.events.length - 1]?.seq ?? cursor;
      if (hit) return { hit, maxSeq: tailSeq };
      cursor = tailSeq;
      if (data.events.length === 100) continue;
    }
    await Bun.sleep(500);
  }
  return null;
}

// --- 1. MCP Streamable HTTP 2025-03-26 compliance ---
const getMcp = await fetch(`${workerUrl}/mcp`, {
  headers: { Authorization: `Bearer ${remoteToken}`, ...cfAccess.headers },
});
assert(getMcp.status === 405, `GET /mcp expected 405, got ${getMcp.status}`);
const delMcp = await fetch(`${workerUrl}/mcp`, {
  method: "DELETE",
  headers: { Authorization: `Bearer ${remoteToken}`, ...cfAccess.headers },
});
assert(delMcp.status === 204, `DELETE /mcp expected 204, got ${delMcp.status}`);

const initRes = await mcpPost({
  jsonrpc: "2.0",
  id: 1,
  method: "initialize",
  params: {
    protocolVersion: "2025-03-26",
    capabilities: {},
    clientInfo: { name: "cf-e2e", version: "1" },
  },
});
assert(
  initRes.status === 200 && initRes.json?.result?.protocolVersion === "2025-03-26",
  `init 2025-03-26 failed: ${JSON.stringify(initRes.json)}`,
);
const sessionId = initRes.headers.get("mcp-session-id");
assert(sessionId && sessionId.length > 0, "missing Mcp-Session-Id response header");

const notifRes = await mcpPost({ jsonrpc: "2.0", method: "notifications/initialized" }, "", {
  "Mcp-Session-Id": sessionId,
});
assert(
  notifRes.status === 202 && notifRes.json === null,
  `notification expected 202 empty, got ${notifRes.status}`,
);

const batchRes = await mcpPost([
  { jsonrpc: "2.0", id: 10, method: "ping" },
  { jsonrpc: "2.0", id: 11, method: "tools/list", params: { profile: "compact" } },
]);
assert(
  Array.isArray(batchRes.json) &&
    batchRes.json.length === 2 &&
    batchRes.json[1].result.tools.length === 3,
  "JSON-RPC batch failed",
);

// --- 2. Invalid webhook HMAC rejected (401) ---
const badHook = await fetch(`${workerUrl}/webhooks/linear`, {
  method: "POST",
  headers: { "Content-Type": "application/json", "Linear-Signature": "0".repeat(64) },
  body: JSON.stringify({ action: "update", type: "Issue", data: { id: "fake" } }),
});
assert(badHook.status === 401, `bad webhook expected 401, got ${badHook.status}`);

// --- 3. Real Live Linear Webhook -> DO SQLite mirror hydration & update + Self-Echo suppression ---
let lastSeq = await getLatestEventSeq();

let scratchId = null;
let scratchUuid = null;
let createWebhookMs = null;
let updateWebhookMs = null;
let selfEchoSuppressed = false;
let leaseContentionVerified = false;
let remoteStdioMcpVerified = false;

try {
  const marker = `wh-e2e-${Date.now()}`;
  const tCreate = performance.now();
  const created = runDirectCli([
    "new",
    "--team",
    team,
    "--title",
    `[${marker}] Webhook Create`,
    "--description",
    "Initial body before webhook test",
    "--format",
    "json",
  ]);
  assert(created.status === 0, `direct CLI new failed: ${created.stdout} ${created.stderr}`);
  const createdObj = JSON.parse(created.stdout);
  scratchId = createdObj.issue?.identifier;
  scratchUuid = createdObj.issue?.id;
  assert(scratchId && scratchUuid, `missing issue id/identifier: ${created.stdout}`);

  // Wait for real Linear `issue.create` webhook delivery to Cloudflare Worker!
  const createEv = await pollForEvent(
    lastSeq,
    (e) => e.identifier === scratchId && e.event_type === "issue.create",
    15_000,
  );
  assert(
    createEv !== null,
    `did not receive live Linear issue.create webhook for ${scratchId} within 15s`,
  );
  createWebhookMs = Number((performance.now() - tCreate).toFixed(0));
  lastSeq = createEv.maxSeq;

  // Read straight from DO SQLite mirror (ZERO GraphQL calls — populated purely by live Linear webhook!)
  const mirrorAfterCreate = await mcpPost({
    jsonrpc: "2.0",
    id: 20,
    method: "tools/call",
    params: { name: "get_issue", arguments: { identifier: scratchId } },
  });
  const m1 = JSON.parse(mirrorAfterCreate.json.result.content[0].text);
  assert(
    m1.source === "do_sqlite_mirror" &&
      m1.issue?.metadata?.identifier === scratchId &&
      m1.issue?.metadata?.title === `[${marker}] Webhook Create`,
    `mirror after create webhook mismatch: ${JSON.stringify(m1)}`,
  );

  // External update via direct CLI -> live Linear `issue.update` webhook -> mirror auto-refreshes!
  const tUpd = performance.now();
  const updatedTitle = `[${marker}] Webhook Updated Externally`;
  const upd = runDirectCli(["set", scratchId, "--title", updatedTitle, "--format", "json"]);
  assert(upd.status === 0, `direct CLI set failed: ${upd.stdout}`);

  const updEv = await pollForEvent(
    lastSeq,
    (e) => e.identifier === scratchId && e.event_type === "issue.update",
    15_000,
  );
  assert(
    updEv !== null,
    `did not receive live Linear issue.update webhook for ${scratchId} within 15s`,
  );
  updateWebhookMs = Number((performance.now() - tUpd).toFixed(0));
  lastSeq = updEv.maxSeq;

  const mirrorAfterUpd = await mcpPost({
    jsonrpc: "2.0",
    id: 21,
    method: "tools/call",
    params: { name: "get_issue", arguments: { identifier: scratchId } },
  });
  const m2 = JSON.parse(mirrorAfterUpd.json.result.content[0].text);
  assert(
    m2.source === "do_sqlite_mirror" && m2.issue?.metadata?.title === updatedTitle,
    `mirror after update webhook mismatch: ${JSON.stringify(m2)}`,
  );

  // Self-echo suppression: mutate THROUGH LebopWorkspaceDO -> Linear echoes webhook -> DO suppresses event!
  const doMut = await mcpPost({
    jsonrpc: "2.0",
    id: 22,
    method: "tools/call",
    params: { name: "update_issue", arguments: { identifier: scratchId, priority: 1 } },
  });
  const doMutBody = JSON.parse(doMut.json.result.content[0].text);
  assert(
    !doMut.json.result.isError && doMutBody.success === true,
    `DO update_issue failed: ${JSON.stringify(doMutBody)}`,
  );
  const doMutUpdatedAt = doMutBody.issue?.updatedAt;

  // Give Linear 4s to deliver its echo webhook and confirm it did NOT emit an unsuppressed event for doMutUpdatedAt!
  await Bun.sleep(4000);
  const afterEcho = await getEvents(lastSeq);
  const leakedEcho = afterEcho.events.find((e) => {
    if (e.identifier !== scratchId || e.event_type !== "issue.update") return false;
    try {
      const p = JSON.parse(e.payload_json);
      return p.updated_at === doMutUpdatedAt;
    } catch {
      return false;
    }
  });
  assert(!leakedEcho, `self-echo was NOT suppressed! leaked event: ${JSON.stringify(leakedEcho)}`);
  selfEchoSuppressed = true;

  // --- 4. Atomic DO SQLite lease contention ---
  const l1 = await (
    await fetch(`${workerUrl}/leases`, {
      method: "POST",
      headers: authHeaders,
      body: JSON.stringify({
        action: "claim",
        entity_id: scratchId,
        holder_id: "session-A",
        ttl_ms: 60_000,
      }),
    })
  ).json();
  assert(l1.lease?.acquired === true, `session-A lease failed: ${JSON.stringify(l1)}`);

  const l2 = await (
    await fetch(`${workerUrl}/leases`, {
      method: "POST",
      headers: authHeaders,
      body: JSON.stringify({
        action: "claim",
        entity_id: scratchId,
        holder_id: "session-B",
        ttl_ms: 60_000,
      }),
    })
  ).json();
  assert(
    l2.lease?.acquired === false && l2.lease?.current_holder === "session-A",
    `session-B should be blocked: ${JSON.stringify(l2)}`,
  );

  const rel = await (
    await fetch(`${workerUrl}/leases`, {
      method: "POST",
      headers: authHeaders,
      body: JSON.stringify({ action: "release", entity_id: scratchId, holder_id: "session-A" }),
    })
  ).json();
  assert(rel.released === true, `session-A release failed: ${JSON.stringify(rel)}`);

  const l3 = await (
    await fetch(`${workerUrl}/leases`, {
      method: "POST",
      headers: authHeaders,
      body: JSON.stringify({
        action: "claim",
        entity_id: scratchId,
        holder_id: "session-B",
        ttl_ms: 60_000,
      }),
    })
  ).json();
  assert(l3.lease?.acquired === true, `session-B takeover failed: ${JSON.stringify(l3)}`);
  await fetch(`${workerUrl}/leases`, {
    method: "POST",
    headers: authHeaders,
    body: JSON.stringify({ action: "release", entity_id: scratchId, holder_id: "session-B" }),
  });
  leaseContentionVerified = true;

  // --- 5. Native Zig `lebop --remote <worker>/mcp mcp --profile compact` stdio proxy ---
  const stdioReplies = await new Promise((resolvePromise, reject) => {
    const child = spawn(binPath, ["--remote", `${workerUrl}/mcp`, "mcp", "--profile", "compact"], {
      stdio: ["pipe", "pipe", "pipe"],
      env: {
        ...process.env,
        LEBOP_REMOTE_TOKEN: remoteToken,
        CF_ACCESS_CLIENT_ID: cfAccessClientId,
        CF_ACCESS_CLIENT_SECRET: cfAccessClientSecret,
        LINEAR_API_KEY: "",
        LEBOP_SANDBOX_TOKEN: "",
      },
    });
    let buf = "";
    let err = "";
    const out = [];
    const timer = setTimeout(() => {
      child.kill("SIGTERM");
      reject(new Error(`remote stdio MCP timed out; stderr=${err}`));
    }, 20_000);
    child.stderr.on("data", (d) => (err += d.toString()));
    child.stdout.on("data", (d) => {
      buf += d.toString();
      while (true) {
        const nl = buf.indexOf("\n");
        if (nl === -1) break;
        const line = buf.slice(0, nl).trim();
        buf = buf.slice(nl + 1);
        if (line) out.push(JSON.parse(line));
      }
      if (out.length >= 3) child.stdin.end();
    });
    child.on("exit", (code) => {
      clearTimeout(timer);
      if (code !== 0) reject(new Error(`remote stdio MCP exit ${code}; stderr=${err}`));
      else resolvePromise(out);
    });
    const reqs = [
      { jsonrpc: "2.0", id: 1, method: "initialize", params: { protocolVersion: "2025-03-26" } },
      { jsonrpc: "2.0", method: "notifications/initialized" },
      { jsonrpc: "2.0", id: 2, method: "tools/list" },
      {
        jsonrpc: "2.0",
        id: 3,
        method: "tools/call",
        params: { name: "lebop_catalog", arguments: { domain: "issues" } },
      },
    ];
    for (const r of reqs) child.stdin.write(`${JSON.stringify(r)}\n`);
  });
  assert(stdioReplies[0].result?.protocolVersion === "2025-03-26", "remote stdio init mismatch");
  assert(stdioReplies[1].result?.tools?.length === 3, "remote stdio compact tools mismatch");
  assert(!stdioReplies[2].result?.isError, "remote stdio lebop_catalog error");
  remoteStdioMcpVerified = true;
} finally {
  if (scratchId) {
    const arch = runDirectCli(["archive", scratchId, "--yes", "--format", "json"]);
    assert(arch.status === 0, `cleanup archive failed for ${scratchId}: ${arch.stdout}`);
  }
}

console.log(
  JSON.stringify(
    {
      ok: true,
      worker_url: workerUrl,
      streamable_http_2025_03_26_compliant: true,
      invalid_webhook_hmac_401: true,
      live_linear_create_webhook_ms: createWebhookMs,
      live_linear_update_webhook_ms: updateWebhookMs,
      mirror_hydrated_from_live_webhook: true,
      self_echo_suppressed: selfEchoSuppressed,
      lease_contention_verified: leaseContentionVerified,
      remote_stdio_mcp_proxy_verified: remoteStdioMcpVerified,
      scratch_issue_archived_cleanly: scratchId,
    },
    null,
    2,
  ),
);
