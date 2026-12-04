import { spawn, spawnSync } from "node:child_process";
import { createHmac, randomBytes } from "node:crypto";
import {
  copyFileSync,
  existsSync,
  mkdirSync,
  readFileSync,
  unlinkSync,
  writeFileSync,
} from "node:fs";
import { resolve } from "node:path";

const cfDir = resolve(import.meta.dir, "..");
const rootDir = resolve(cfDir, "..");
const binPath = resolve(rootDir, "zig-out/bin/lebop");
const optWasmSrc = resolve(rootDir, "zig-out/wasm/lebop.opt.wasm");
const rawWasmSrc = resolve(rootDir, "zig-out/wasm/lebop.wasm");
const wasmDestDir = resolve(cfDir, "wasm");
const wasmDest = resolve(wasmDestDir, "lebop.wasm");

function assert(cond, msg) {
  if (!cond) throw new Error(`workerd E2E assertion failed: ${msg}`);
}

function readEnvLocal() {
  const p = resolve(rootDir, ".env.local");
  if (!existsSync(p)) return {};
  const map = {};
  for (const raw of readFileSync(p, "utf8").split("\n")) {
    const line = raw.trim();
    if (!line || line.startsWith("#")) continue;
    const eq = line.indexOf("=");
    if (eq !== -1) map[line.slice(0, eq).trim()] = line.slice(eq + 1).trim();
  }
  return map;
}

// 1. Copy compiled WASM into cloudflare/wasm/lebop.wasm for Wrangler bundling.
mkdirSync(wasmDestDir, { recursive: true });
copyFileSync(existsSync(optWasmSrc) ? optWasmSrc : rawWasmSrc, wasmDest);

// 2. Write ephemeral gitignored .dev.vars with sandbox Linear token + local random test secrets.
const envLocal = readEnvLocal();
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
const wranglerBin = resolve(cfDir, "node_modules/.bin/wrangler");
const child = spawn(
  wranglerBin,
  ["dev", "--port", String(port), "--ip", "127.0.0.1", "--show-interactive-dev-session=false"],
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

try {
  const health = await waitForHealth();
  assert(
    health.ok === true && health.service === "lebop-workspace-do",
    `unexpected health: ${JSON.stringify(health)}`,
  );

  // A. Auth guard check on /mcp and /rpc (must reject missing bearer token with 401)
  const unauthMcp = await fetch(`${baseUrl}/mcp`, {
    method: "POST",
    headers: { "Content-Type": "application/json" },
    body: JSON.stringify({ jsonrpc: "2.0", id: 1, method: "ping" }),
  });
  assert(unauthMcp.status === 401, `expected 401 on unauth /mcp, got ${unauthMcp.status}`);

  // B. Webhook HMAC-SHA256 verification (invalid -> 401, valid -> 200 + updates DO SQLite mirror!)
  const webhookPayload = JSON.stringify({
    action: "update",
    type: "Issue",
    webhookTimestamp: Date.now(),
    actor: { id: "human-1" },
    data: {
      id: "wh-uuid-1",
      identifier: "LEB-9999",
      title: "Webhook-synced DO Mirror Issue",
      description: "Synced directly into Durable Object SQLite via HMAC-verified Zig WASM",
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
  assert(
    okHookJson.ok === true && okHookJson.verified === true && okHookJson.identifier === "LEB-9999",
    `unexpected webhook result: ${JSON.stringify(okHookJson)}`,
  );

  // C. Verify hot DO SQLite mirror read (<5ms, zero Linear network call!) for LEB-9999
  const tMirror0 = performance.now();
  const mirrorResp = await fetch(`${baseUrl}/rpc`, {
    method: "POST",
    headers: { "Content-Type": "application/json", Authorization: `Bearer ${localRemoteToken}` },
    body: JSON.stringify({ op: "issues.get", arguments: { identifier: "LEB-9999" } }),
  });
  const mirrorMs = Number((performance.now() - tMirror0).toFixed(2));
  assert(mirrorResp.status === 200, `mirror read failed: ${mirrorResp.status}`);
  const mirrorJson = await mirrorResp.json();
  assert(
    mirrorJson.source === "do_sqlite_mirror" &&
      mirrorJson.issue?.metadata?.identifier === "LEB-9999",
    `expected do_sqlite_mirror hit, got ${JSON.stringify(mirrorJson)}`,
  );

  // D. Live Streamable HTTP MCP through workerd -> lebop.wasm -> Linear API!
  const mcpInit = await fetch(`${baseUrl}/mcp`, {
    method: "POST",
    headers: { "Content-Type": "application/json", Authorization: `Bearer ${localRemoteToken}` },
    body: JSON.stringify({
      jsonrpc: "2.0",
      id: 1,
      method: "initialize",
      params: { protocolVersion: "2024-11-05" },
    }),
  });
  assert(mcpInit.status === 200, "MCP init failed");
  const mcpInitJson = await mcpInit.json();
  assert(mcpInitJson.result.serverInfo.name === "lebop", "MCP serverInfo mismatch");

  const mcpTeams = await fetch(`${baseUrl}/mcp`, {
    method: "POST",
    headers: { "Content-Type": "application/json", Authorization: `Bearer ${localRemoteToken}` },
    body: JSON.stringify({
      jsonrpc: "2.0",
      id: 2,
      method: "tools/call",
      params: { name: "list_teams", arguments: {} },
    }),
  });
  const mcpTeamsJson = await mcpTeams.json();
  const teamsPayload = JSON.parse(mcpTeamsJson.result.content[0].text);
  assert(
    !mcpTeamsJson.result.isError && teamsPayload.teams.length > 0,
    `workerd live MCP list_teams failed: ${JSON.stringify(mcpTeamsJson)}`,
  );

  // E. Enforce X-Lebop-Mode: read_only header on Streamable HTTP MCP
  const mcpRo = await fetch(`${baseUrl}/mcp`, {
    method: "POST",
    headers: {
      "Content-Type": "application/json",
      Authorization: `Bearer ${localRemoteToken}`,
      "X-Lebop-Mode": "read_only",
    },
    body: JSON.stringify({
      jsonrpc: "2.0",
      id: 3,
      method: "tools/call",
      params: { name: "update_issue", arguments: { identifier: "LEB-1", title: "blocked" } },
    }),
  });
  const mcpRoJson = await mcpRo.json();
  const mcpRoPayload = JSON.parse(mcpRoJson.result.content[0].text);
  assert(
    mcpRoJson.result.isError === true && mcpRoPayload.error.code === "permission_error",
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

  const finalHealth = await (await fetch(`${baseUrl}/health`)).json();

  console.log(
    JSON.stringify(
      {
        ok: true,
        workerd_do_healthy: true,
        webhook_hmac_verified: true,
        do_sqlite_mirror_read_ms: mirrorMs,
        workerd_live_mcp_teams: teamsPayload.teams.length,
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
}
