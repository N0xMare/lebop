#!/usr/bin/env bun
/**
 * Live End-to-End verification against the deployed Cloudflare Worker (`LebopWorkspaceDO`).
 * Verifies:
 *  1. GET /health
 *  2. Unauthorized POST /mcp rejected with 401 auth_error
 *  3. Authorized POST /mcp initialize + tools/list (exact 17 Core tools) + ?profile=compact (exact 3 Compact tools)
 *  4. Live explore_linear_workspace + list_issues + get_issue (1st call live GraphQL -> 2nd call DO SQLite mirror hit!)
 *  5. X-Lebop-Mode: read_only blocks create_issue with permission_error
 *  6. review_linear_changes persisted in DO SQLite lebop_reviews + tampered publish_linear_changes rejected with cas_error
 *  7. Native Zig CLI `--remote https://<worker>/rpc` round-trip!
 */
import { spawnSync } from "node:child_process";
import { resolve } from "node:path";
import { loadDotEnv, resolveCfAccess } from "../scripts_util.mjs";

const rootDir = resolve(import.meta.dir, "../..");
const binPath = resolve(rootDir, "zig-out/bin/lebop");

function assert(cond, msg) {
  if (!cond) throw new Error(`Live CF E2E failed: ${msg}`);
}

const dotEnv = loadDotEnv(resolve(rootDir, ".env.local"));
const workerUrl = (
  process.argv[2] ||
  process.env.LEBOP_WORKER_URL ||
  dotEnv.LEBOP_WORKER_URL ||
  ""
).replace(/\/$/, "");
assert(workerUrl, "worker URL required: pass as argv[2] or set LEBOP_WORKER_URL in .env.local");
const remoteToken = process.env.LEBOP_REMOTE_TOKEN || dotEnv.LEBOP_REMOTE_TOKEN || "";
const cfAccess = resolveCfAccess(dotEnv);
const cfAccessClientId = cfAccess.clientId;
const cfAccessClientSecret = cfAccess.clientSecret;
const team = process.env.LEBOP_LIVE_TEAM || dotEnv.LEBOP_LIVE_TEAM || "LEB";
assert(remoteToken, "LEBOP_REMOTE_TOKEN missing from .env.local");

const cfAccessHeaders = cfAccess.headers;

const authHeaders = {
  "Content-Type": "application/json",
  Authorization: `Bearer ${remoteToken}`,
  ...cfAccessHeaders,
};

async function mcpPost(payload, query = "", extraHeaders = {}) {
  const t0 = performance.now();
  const res = await fetch(`${workerUrl}/mcp${query}`, {
    method: "POST",
    headers: { ...authHeaders, ...extraHeaders },
    body: JSON.stringify(payload),
  });
  const ms = Number((performance.now() - t0).toFixed(2));
  const json = await res.json();
  return { status: res.status, json, ms };
}

// 1. Health check (unauth stays minimal with no DO stats leak; auth returns full DO stats)
const unauthHealthRes = await fetch(`${workerUrl}/health`, { headers: cfAccessHeaders });
assert(unauthHealthRes.status === 200, `unauth health HTTP ${unauthHealthRes.status}`);
const unauthHealth = await unauthHealthRes.json();
assert(
  unauthHealth.ok === true &&
    unauthHealth.service === "lebop-workspace" &&
    unauthHealth.stats === undefined,
  `unauth health must not leak DO stats: ${JSON.stringify(unauthHealth)}`,
);

const healthRes = await fetch(`${workerUrl}/health`, {
  headers: { Authorization: `Bearer ${remoteToken}`, ...cfAccessHeaders },
});
assert(healthRes.status === 200, `auth health HTTP ${healthRes.status}`);
const health = await healthRes.json();
assert(
  health.ok === true && health.service === "lebop-workspace-do",
  `unexpected auth health: ${JSON.stringify(health)}`,
);

// 2. Auth gate (missing token -> 401)
const unauth = await fetch(`${workerUrl}/mcp`, {
  method: "POST",
  headers: { "Content-Type": "application/json", ...cfAccessHeaders },
  body: JSON.stringify({ jsonrpc: "2.0", id: 1, method: "ping" }),
});
assert(unauth.status === 401, `expected 401 without token, got ${unauth.status}`);

// 3. MCP initialize + tools/list (core=17, compact=3)
const init = await mcpPost({
  jsonrpc: "2.0",
  id: 1,
  method: "initialize",
  params: { protocolVersion: "2024-11-05" },
});
assert(
  init.status === 200 && init.json.result?.serverInfo?.name === "lebop",
  `init failed: ${JSON.stringify(init.json)}`,
);

const coreList = await mcpPost({ jsonrpc: "2.0", id: 2, method: "tools/list" });
assert(
  coreList.status === 200 && coreList.json.result?.tools?.length === 17,
  `expected 17 core tools, got ${coreList.json.result?.tools?.length}`,
);

const compactList = await mcpPost(
  { jsonrpc: "2.0", id: 3, method: "tools/list" },
  "?profile=compact",
);
assert(
  compactList.status === 200 && compactList.json.result?.tools?.length === 3,
  `expected 3 compact tools, got ${compactList.json.result?.tools?.length}`,
);

// 4. Live explore + list_issues + get_issue (live -> DO SQLite mirror hit!)
const exp = await mcpPost({
  jsonrpc: "2.0",
  id: 4,
  method: "tools/call",
  params: { name: "explore_linear_workspace", arguments: { path: "/" } },
});
const expBody = JSON.parse(exp.json.result.content[0].text);
assert(
  !exp.json.result.isError && expBody.count === 6,
  `explore / failed: ${JSON.stringify(expBody)}`,
);

const list = await mcpPost({
  jsonrpc: "2.0",
  id: 5,
  method: "tools/call",
  params: { name: "list_issues", arguments: { team, limit: 3 } },
});
const listBody = JSON.parse(list.json.result.content[0].text);
assert(
  !list.json.result.isError && Array.isArray(listBody.issues),
  `list_issues failed: ${JSON.stringify(listBody)}`,
);

let liveGetMs = null;
let mirrorHitMs = null;
let mirrorSource = null;
if (listBody.issues.length > 0) {
  const firstId = listBody.issues[0].identifier;
  // Force fresh read first to populate DO SQLite mirror
  const g1 = await mcpPost({
    jsonrpc: "2.0",
    id: 6,
    method: "tools/call",
    params: { name: "get_issue", arguments: { identifier: firstId, fresh: true } },
  });
  assert(!g1.json.result.isError, `fresh get_issue failed: ${JSON.stringify(g1.json)}`);
  liveGetMs = g1.ms;

  // Second read hits DO SQLite mirror directly without hitting api.linear.app!
  const g2 = await mcpPost({
    jsonrpc: "2.0",
    id: 7,
    method: "tools/call",
    params: { name: "get_issue", arguments: { identifier: firstId } },
  });
  const g2Body = JSON.parse(g2.json.result.content[0].text);
  assert(
    !g2.json.result.isError && g2Body.source === "do_sqlite_mirror",
    `expected do_sqlite_mirror hit, got: ${JSON.stringify(g2Body)}`,
  );
  mirrorHitMs = g2.ms;
  mirrorSource = g2Body.source;
}

// 5. Read-only mode gate blocks mutations
const roBlocked = await mcpPost(
  {
    jsonrpc: "2.0",
    id: 8,
    method: "tools/call",
    params: { name: "create_issue", arguments: { team, title: "Should block" } },
  },
  "",
  { "X-Lebop-Mode": "read_only" },
);
const roBody = JSON.parse(roBlocked.json.result.content[0].text);
assert(
  roBlocked.json.result.isError === true && roBody.error?.code === "permission_error",
  `read_only gate failed: ${JSON.stringify(roBody)}`,
);

// 6. DO SQLite lebop_reviews persistence + cas_error guard on tampered hash
const rev = await mcpPost({
  jsonrpc: "2.0",
  id: 9,
  method: "tools/call",
  params: {
    name: "review_linear_changes",
    arguments: {
      changes: [
        {
          op: "update",
          identifier: listBody.issues[0]?.identifier || `${team}-1`,
          title: "Dry-run review only",
        },
      ],
    },
  },
});
const revBody = JSON.parse(rev.json.result.content[0].text);
assert(
  !rev.json.result.isError && revBody.review_id?.startsWith("pub_"),
  `review failed: ${JSON.stringify(revBody)}`,
);

const badApply = await mcpPost({
  jsonrpc: "2.0",
  id: 10,
  method: "tools/call",
  params: {
    name: "publish_linear_changes",
    arguments: { review_id: revBody.review_id, content_hash: "0000000000000000", confirm: true },
  },
});
const badApplyBody = JSON.parse(badApply.json.result.content[0].text);
assert(
  badApply.json.result.isError === true && badApplyBody.error?.code === "cas_error",
  `expected cas_error on tampered hash, got ${JSON.stringify(badApplyBody)}`,
);

// 7. Native Zig CLI `--remote https://<worker>/rpc` round-trip!
const tCli0 = performance.now();
const cliRemote = spawnSync(
  binPath,
  ["--remote", `${workerUrl}/rpc`, "list", "--team", team, "--limit", "2", "--format", "json"],
  {
    encoding: "utf8",
    timeout: 20_000,
    env: {
      ...process.env,
      LEBOP_REMOTE_TOKEN: remoteToken,
      CF_ACCESS_CLIENT_ID: cfAccessClientId,
      CF_ACCESS_CLIENT_SECRET: cfAccessClientSecret,
      LINEAR_API_KEY: "",
      LEBOP_SANDBOX_TOKEN: "",
    },
  },
);
const cliRemoteMs = Number((performance.now() - tCli0).toFixed(2));
assert(cliRemote.status === 0, `CLI --remote failed: ${cliRemote.stdout} ${cliRemote.stderr}`);
const cliRemoteObj = JSON.parse(cliRemote.stdout);
assert(
  cliRemoteObj.schema_version === 2 && Array.isArray(cliRemoteObj.issues),
  `CLI --remote unexpected payload: ${cliRemote.stdout}`,
);

// Re-check DO stats after test (authenticated)
const healthAfter = await (
  await fetch(`${workerUrl}/health`, {
    headers: { Authorization: `Bearer ${remoteToken}`, ...cfAccessHeaders },
  })
).json();

console.log(
  JSON.stringify(
    {
      ok: true,
      worker_url: workerUrl,
      core_tools_count: coreList.json.result.tools.length,
      compact_tools_count: compactList.json.result.tools.length,
      auth_401_verified: true,
      read_only_gate_verified: true,
      reviews_sqlite_cas_guard_verified: true,
      live_graphql_get_ms: liveGetMs,
      do_sqlite_mirror_hit_ms: mirrorHitMs,
      mirror_source: mirrorSource,
      native_cli_remote_rpc_ms: cliRemoteMs,
      do_stats: healthAfter.stats,
    },
    null,
    2,
  ),
);
