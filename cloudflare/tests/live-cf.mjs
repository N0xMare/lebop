#!/usr/bin/env bun
/**
 * Live End-to-End verification against the deployed Cloudflare Worker (`LebopWorkspaceDO`).
 * Verifies:
 *  1. GET /health (unauth minimal vs auth DO stats) & stateless edge workspace allowlist (404)
 *  2. Unauthorized POST /mcp rejected with 401 WWW-Authenticate: Bearer & OPTIONS /mcp CORS headers
 *  3. Authorized POST /mcp legacy initialize (2025-11-25 + Mcp-Session-Id, 2024-11-05) + tools/list (17 Core / 3 Compact)
 *     and modern MCP 2026-07-28 stateless server/discover + tools/list + tools/call (plain & Base64 Mcp-Name, no Mcp-Session-Id)
 *     plus live SEP-2243 error codes (400 -32020, 400 -32022, 404 -32601 on modern initialize)
 *  4. Live explore_linear_workspace + list_issues + get_issue (1st call live GraphQL -> 2nd call DO SQLite mirror hit!)
 *  5. X-Lebop-Mode: read_only blocks create_issue with permission_error
 *  6. review_linear_changes persisted in DO SQLite lebop_reviews + tampered publish_linear_changes rejected with cas_error
 *  7. Native Zig CLI `--remote https://<worker>/rpc` and `lebop mcp --remote https://<worker>/mcp` 2026-07-28 proxy round-trip!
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

async function readJsonSafe(res, label) {
  const text = await res.text();
  if (!text) return { text: "", json: null };
  try {
    return { text, json: JSON.parse(text) };
  } catch (err) {
    throw new Error(
      `Live CF E2E failed (${label}): HTTP ${res.status} non-JSON response (${text.slice(0, 200)}): ${err}`,
    );
  }
}

async function mcpPost(payload, query = "", extraHeaders = {}) {
  const t0 = performance.now();
  const res = await fetch(`${workerUrl}/mcp${query}`, {
    method: "POST",
    headers: { ...authHeaders, ...extraHeaders },
    body: JSON.stringify(payload),
  });
  const ms = Number((performance.now() - t0).toFixed(2));
  const { text, json } = await readJsonSafe(res, `POST /mcp${query}`);
  return { status: res.status, headers: res.headers, text, json, ms };
}

// 1. Health check (unauth stays minimal with no DO stats leak; auth returns full DO stats)
//    plus stateless edge workspace allowlist (`?workspace=spray-unknown-ws` -> 404).
const unauthHealthRes = await fetch(`${workerUrl}/health`, { headers: cfAccessHeaders });
assert(unauthHealthRes.status === 200, `unauth health HTTP ${unauthHealthRes.status}`);
const { json: unauthHealth } = await readJsonSafe(unauthHealthRes, "GET /health (unauth)");
assert(
  unauthHealth?.ok === true &&
    unauthHealth.service === "lebop-workspace" &&
    unauthHealth.stats === undefined,
  `unauth health must not leak DO stats: ${JSON.stringify(unauthHealth)}`,
);

const healthRes = await fetch(`${workerUrl}/health`, {
  headers: { Authorization: `Bearer ${remoteToken}`, ...cfAccessHeaders },
});
assert(healthRes.status === 200, `auth health HTTP ${healthRes.status}`);
const { json: health } = await readJsonSafe(healthRes, "GET /health (auth)");
assert(
  health?.ok === true && health.service === "lebop-workspace-do",
  `unexpected auth health: ${JSON.stringify(health)}`,
);

const unknownWsRes = await fetch(`${workerUrl}/health?workspace=spray-unknown-ws`, {
  headers: { Authorization: `Bearer ${remoteToken}`, ...cfAccessHeaders },
});
assert(
  unknownWsRes.status === 404,
  `expected 404 on unknown workspace allowlist probe, got ${unknownWsRes.status}`,
);

// 2. Auth gate (missing token -> 401 + WWW-Authenticate: Bearer) & OPTIONS /mcp CORS headers
const unauth = await fetch(`${workerUrl}/mcp`, {
  method: "POST",
  headers: { "Content-Type": "application/json", ...cfAccessHeaders },
  body: JSON.stringify({ jsonrpc: "2.0", id: 1, method: "ping" }),
});
assert(
  unauth.status === 401 && unauth.headers.get("WWW-Authenticate") === "Bearer",
  `expected 401 WWW-Authenticate: Bearer without token, got ${unauth.status} www=${unauth.headers.get("WWW-Authenticate")}`,
);

const corsRes = await fetch(`${workerUrl}/mcp`, {
  method: "OPTIONS",
  headers: cfAccessHeaders,
});
const corsAllowHeaders = corsRes.headers.get("Access-Control-Allow-Headers") ?? "";
assert(
  corsRes.status === 204 &&
    corsAllowHeaders.includes("MCP-Protocol-Version") &&
    corsAllowHeaders.includes("Mcp-Method") &&
    corsAllowHeaders.includes("Mcp-Name"),
  `OPTIONS /mcp missing SEP-2243 CORS headers: status=${corsRes.status} headers=${corsAllowHeaders}`,
);

// 3. MCP legacy initialize (2025-11-25 + Mcp-Session-Id, 2024-11-05) + tools/list (core=17, compact=3)
const init2025 = await mcpPost({
  jsonrpc: "2.0",
  id: 100,
  method: "initialize",
  params: { protocolVersion: "2025-11-25" },
});
assert(
  init2025.status === 200 &&
    init2025.json?.result?.protocolVersion === "2025-11-25" &&
    Boolean(init2025.headers.get("Mcp-Session-Id")) &&
    init2025.json.result?.serverInfo?.name === "lebop",
  `legacy 2025-11-25 init failed: status=${init2025.status} sid=${init2025.headers.get("Mcp-Session-Id")} ${JSON.stringify(init2025.json)}`,
);

const init = await mcpPost({
  jsonrpc: "2.0",
  id: 1,
  method: "initialize",
  params: { protocolVersion: "2024-11-05" },
});
assert(
  init.status === 200 &&
    init.json?.result?.serverInfo?.name === "lebop" &&
    Boolean(init.headers.get("Mcp-Session-Id")),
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

// 3b. Modern MCP 2026-07-28 stateless `server/discover` + `tools/list` (no initialize, no Mcp-Session-Id)
const modernDiscover = await mcpPost(
  {
    jsonrpc: "2.0",
    id: 101,
    method: "server/discover",
    params: { _meta: { "io.modelcontextprotocol/protocolVersion": "2026-07-28" } },
  },
  "",
  {
    "MCP-Protocol-Version": "2026-07-28",
    "Mcp-Method": "server/discover",
  },
);
assert(
  modernDiscover.status === 200 &&
    !modernDiscover.headers.has("Mcp-Session-Id") &&
    modernDiscover.json.result?.resultType === "complete" &&
    Array.isArray(modernDiscover.json.result?.supportedVersions) &&
    modernDiscover.json.result.supportedVersions.includes("2026-07-28") &&
    modernDiscover.json.result?._meta?.["io.modelcontextprotocol/serverInfo"]?.name === "lebop" &&
    modernDiscover.json.result?.ttlMs === 3_600_000 &&
    modernDiscover.json.result?.cacheScope === "private",
  `2026-07-28 server/discover failed: status=${modernDiscover.status} ${JSON.stringify(modernDiscover.json)}`,
);

const modernToolsList = await mcpPost(
  {
    jsonrpc: "2.0",
    id: 102,
    method: "tools/list",
    params: { _meta: { "io.modelcontextprotocol/protocolVersion": "2026-07-28" } },
  },
  "",
  {
    "MCP-Protocol-Version": "2026-07-28",
    "Mcp-Method": "tools/list",
  },
);
assert(
  modernToolsList.status === 200 &&
    !modernToolsList.headers.has("Mcp-Session-Id") &&
    modernToolsList.json.result?.resultType === "complete" &&
    modernToolsList.json.result?.ttlMs === 3_600_000 &&
    modernToolsList.json.result?.cacheScope === "private" &&
    modernToolsList.json.result?.tools?.length === 17,
  `2026-07-28 tools/list failed: status=${modernToolsList.status} ${JSON.stringify(modernToolsList.json)}`,
);

// 3c. Modern MCP 2026-07-28 `tools/call` (`explore_linear_workspace`, plain & Base64 `Mcp-Name`, no `Mcp-Session-Id`)
//     and live SEP-2243 error codes (`400 -32020`, `400 -32022`, `404 -32601` on modern `initialize`).
const modernExplorePlain = await mcpPost(
  {
    jsonrpc: "2.0",
    id: 103,
    method: "tools/call",
    params: {
      name: "explore_linear_workspace",
      arguments: { path: "/" },
      _meta: { "io.modelcontextprotocol/protocolVersion": "2026-07-28" },
    },
  },
  "",
  {
    "MCP-Protocol-Version": "2026-07-28",
    "Mcp-Method": "tools/call",
    "Mcp-Name": "explore_linear_workspace",
  },
);
const modernExplorePlainBody = JSON.parse(modernExplorePlain.json?.result?.content?.[0]?.text ?? "{}");
assert(
  modernExplorePlain.status === 200 &&
    !modernExplorePlain.headers.has("Mcp-Session-Id") &&
    modernExplorePlain.json?.result?.resultType === "complete" &&
    !modernExplorePlain.json.result.isError &&
    modernExplorePlainBody.count === 6,
  `2026-07-28 plain Mcp-Name tools/call failed: status=${modernExplorePlain.status} ${JSON.stringify(modernExplorePlain.json)}`,
);

const exploreB64Name = `=?base64?${Buffer.from("explore_linear_workspace", "utf8").toString("base64")}?=`;
const modernExploreB64 = await mcpPost(
  {
    jsonrpc: "2.0",
    id: 104,
    method: "tools/call",
    params: {
      name: "explore_linear_workspace",
      arguments: { path: "/" },
      _meta: { "io.modelcontextprotocol/protocolVersion": "2026-07-28" },
    },
  },
  "",
  {
    "MCP-Protocol-Version": "2026-07-28",
    "Mcp-Method": "tools/call",
    "Mcp-Name": exploreB64Name,
  },
);
const modernExploreB64Body = JSON.parse(modernExploreB64.json?.result?.content?.[0]?.text ?? "{}");
assert(
  modernExploreB64.status === 200 &&
    !modernExploreB64.headers.has("Mcp-Session-Id") &&
    modernExploreB64.json?.result?.resultType === "complete" &&
    !modernExploreB64.json.result.isError &&
    modernExploreB64Body.count === 6,
  `2026-07-28 Base64 Mcp-Name tools/call failed: status=${modernExploreB64.status} ${JSON.stringify(modernExploreB64.json)}`,
);

const liveHeaderMismatch = await mcpPost(
  { jsonrpc: "2.0", id: 105, method: "tools/list" },
  "",
  { "MCP-Protocol-Version": "2026-07-28" },
);
assert(
  liveHeaderMismatch.status === 400 &&
    !liveHeaderMismatch.headers.has("Mcp-Session-Id") &&
    liveHeaderMismatch.json?.error?.code === -32020,
  `expected 400 -32020 on missing Mcp-Method, got ${liveHeaderMismatch.status} ${JSON.stringify(liveHeaderMismatch.json)}`,
);

const liveUnsupportedVer = await mcpPost(
  { jsonrpc: "2.0", id: 106, method: "server/discover" },
  "",
  { "MCP-Protocol-Version": "2099-01-01", "Mcp-Method": "server/discover" },
);
assert(
  liveUnsupportedVer.status === 400 &&
    !liveUnsupportedVer.headers.has("Mcp-Session-Id") &&
    liveUnsupportedVer.json?.error?.code === -32022 &&
    liveUnsupportedVer.json.error?.data?.requested === "2099-01-01",
  `expected 400 -32022 on unsupported version, got ${liveUnsupportedVer.status} ${JSON.stringify(liveUnsupportedVer.json)}`,
);

const liveModernInitReject = await mcpPost(
  { jsonrpc: "2.0", id: 107, method: "initialize", params: { protocolVersion: "2026-07-28" } },
  "",
  { "MCP-Protocol-Version": "2026-07-28", "Mcp-Method": "initialize" },
);
assert(
  liveModernInitReject.status === 404 &&
    !liveModernInitReject.headers.has("Mcp-Session-Id") &&
    liveModernInitReject.json?.error?.code === -32601,
  `expected 404 -32601 on modern initialize, got ${liveModernInitReject.status} ${JSON.stringify(liveModernInitReject.json)}`,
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

// 7. Native Zig CLI `--remote https://<worker>/rpc` and `lebop mcp --remote https://<worker>/mcp` 2026-07-28 proxy smoke!
const remoteCliEnv = {
  ...process.env,
  LEBOP_REMOTE_TOKEN: remoteToken,
  CF_ACCESS_CLIENT_ID: cfAccessClientId,
  CF_ACCESS_CLIENT_SECRET: cfAccessClientSecret,
  LINEAR_API_KEY: "",
  LEBOP_SANDBOX_TOKEN: "",
};
const tCli0 = performance.now();
const cliRemote = spawnSync(
  binPath,
  ["--remote", `${workerUrl}/rpc`, "list", "--team", team, "--limit", "2", "--format", "json"],
  { encoding: "utf8", timeout: 20_000, env: remoteCliEnv },
);
const cliRemoteMs = Number((performance.now() - tCli0).toFixed(2));
assert(cliRemote.status === 0, `CLI --remote failed: ${cliRemote.stdout} ${cliRemote.stderr}`);
const cliRemoteObj = JSON.parse(cliRemote.stdout);
assert(
  cliRemoteObj.schema_version === 2 && Array.isArray(cliRemoteObj.issues),
  `CLI --remote unexpected payload: ${cliRemote.stdout}`,
);

const liveMcpProxy = spawnSync(binPath, ["mcp", "--remote", `${workerUrl}/mcp`], {
  input: `${[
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
        name: "explore_linear_workspace",
        arguments: { path: "/" },
        _meta: { "io.modelcontextprotocol/protocolVersion": "2026-07-28" },
      },
    }),
  ].join("\n")}\n`,
  encoding: "utf8",
  timeout: 20_000,
  env: remoteCliEnv,
});
assert(
  liveMcpProxy.status === 0,
  `live lebop mcp --remote 2026-07-28 proxy failed: ${liveMcpProxy.stdout} ${liveMcpProxy.stderr}`,
);
const liveProxyLines = liveMcpProxy.stdout
  .trim()
  .split("\n")
  .filter((l) => l.trim().length > 0)
  .map((l) => JSON.parse(l));
assert(
  liveProxyLines.length === 2 &&
    liveProxyLines[0].result?.resultType === "complete" &&
    liveProxyLines[0].result?.supportedVersions?.includes("2026-07-28") &&
    liveProxyLines[1].result?.resultType === "complete" &&
    JSON.parse(liveProxyLines[1].result?.content?.[0]?.text ?? "{}").count === 6,
  `live lebop mcp --remote 2026-07-28 proxy mismatch: ${liveMcpProxy.stdout}`,
);

// Re-check DO stats after test (authenticated)
const healthAfterRes = await fetch(`${workerUrl}/health`, {
  headers: { Authorization: `Bearer ${remoteToken}`, ...cfAccessHeaders },
});
assert(healthAfterRes.status === 200, `post-test auth health HTTP ${healthAfterRes.status}`);
const { json: healthAfter } = await readJsonSafe(healthAfterRes, "GET /health (post-test)");

console.log(
  JSON.stringify(
    {
      ok: true,
      worker_url: workerUrl,
      core_tools_count: coreList.json.result.tools.length,
      compact_tools_count: compactList.json.result.tools.length,
      cors_preflight_verified: true,
      edge_workspace_allowlist_verified: true,
      mcp_2025_legacy_session_verified: true,
      mcp_2026_discover_list_call_and_errors_verified: true,
      mcp_2026_cli_remote_proxy_verified: true,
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
