#!/usr/bin/env bun
/**
 * Configure `lebop` MCP server entries in Antigravity's `mcp_config.json`
 * without ever echoing secret tokens to stdout.
 *
 * Usage:
 *   bun cloudflare/sync-agy-mcp.mjs --dry-run
 *   bun cloudflare/sync-agy-mcp.mjs --apply --option 1 --workspace lebop-playground
 *   bun cloudflare/sync-agy-mcp.mjs --apply --option both --profile core
 */
import { existsSync, mkdirSync, readFileSync, writeFileSync } from "node:fs";
import { homedir } from "node:os";
import { dirname, resolve } from "node:path";
import { loadDotEnv, resolveCfAccess } from "./scripts_util.mjs";

const rootDir = resolve(import.meta.dir, "..");
const args = process.argv.slice(2);
const apply = args.includes("--apply");

function getFlag(name, fallback) {
  const idx = args.indexOf(name);
  return idx >= 0 && idx + 1 < args.length ? args[idx + 1] : fallback;
}

const option = getFlag("--option", "both"); // "1" | "2" | "both"
const profile = getFlag("--profile", "core"); // "core" | "compact" | "full"

const dotEnv = loadDotEnv(resolve(rootDir, ".env.local"));
const workspace = getFlag(
  "--workspace",
  process.env.LEBOP_LIVE_WORKSPACE || dotEnv.LEBOP_LIVE_WORKSPACE || "lebop-playground",
);
const secondWorkspace = process.env.LEBOP_2ND_WORKSPACE || dotEnv.LEBOP_2ND_WORKSPACE || "";
const workerUrl = getFlag(
  "--worker-url",
  process.env.LEBOP_WORKER_URL || dotEnv.LEBOP_WORKER_URL || "https://<your-worker>.workers.dev",
).replace(/\/$/, "");
const remoteToken = dotEnv.LEBOP_REMOTE_TOKEN || "";
const cfAccess = resolveCfAccess(dotEnv);
const cfAccessClientId = cfAccess.clientId;
const cfAccessClientSecret = cfAccess.clientSecret;
const localKey =
  secondWorkspace && workspace === secondWorkspace
    ? dotEnv.LEBOP_2ND_SANDBOX_TOKEN || ""
    : dotEnv.LINEAR_API_KEY || dotEnv.LEBOP_SANDBOX_TOKEN || "";

const binPath = resolve(rootDir, "zig-out/bin/lebop");
const mcpUrl = profile === "core" ? `${workerUrl}/mcp` : `${workerUrl}/mcp?profile=${profile}`;

function buildEntries(redact) {
  const entries = {};
  if (option === "1" || option === "both") {
    const cfHeaders = {
      Authorization: `Bearer ${redact ? "<LEBOP_REMOTE_TOKEN from .env.local>" : remoteToken}`,
      "X-Lebop-Workspace": workspace,
    };
    if (cfAccessClientId && cfAccessClientSecret) {
      cfHeaders["CF-Access-Client-Id"] = redact
        ? "<CF_ACCESS_CLIENT_ID from .env.local>"
        : cfAccessClientId;
      cfHeaders["CF-Access-Client-Secret"] = redact
        ? "<CF_ACCESS_CLIENT_SECRET from .env.local>"
        : cfAccessClientSecret;
    }
    entries["lebop-cf"] = {
      url: mcpUrl,
      headers: cfHeaders,
    };
  }
  if (option === "2" || option === "both") {
    entries["lebop-local"] = {
      command: binPath,
      args: ["mcp", "--profile", profile, "--workspace", workspace],
      env: {
        LINEAR_API_KEY: redact ? "<LINEAR_API_KEY from .env.local>" : localKey,
      },
    };
  }
  return entries;
}

const targets = [
  resolve(homedir(), ".gemini/config/mcp_config.json"),
  resolve(homedir(), ".gemini/antigravity/mcp_config.json"),
];

if (!apply) {
  console.log(
    JSON.stringify(
      {
        mode: "dry-run",
        targets,
        entries_preview: { mcpServers: buildEntries(true) },
        hint: "Re-run with --apply to write safely into existing Antigravity mcp_config.json files (secrets read directly from .env.local, never printed).",
      },
      null,
      2,
    ),
  );
  process.exit(0);
}

const liveEntries = buildEntries(false);
if ((option === "1" || option === "both") && (!remoteToken || workerUrl.includes("<your-worker>"))) {
  console.error("LEBOP_REMOTE_TOKEN and LEBOP_WORKER_URL (or --worker-url) are required in .env.local");
  process.exit(1);
}
if ((option === "2" || option === "both") && !localKey) {
  console.error(`Linear API key for workspace '${workspace}' is missing in .env.local`);
  process.exit(1);
}

const updated = [];
for (const target of targets) {
  // Always write ~/.gemini/config/mcp_config.json; also update ~/.gemini/antigravity/mcp_config.json if that dir exists.
  const dir = dirname(target);
  const isPrimary = target.endsWith(".gemini/config/mcp_config.json");
  if (!isPrimary && !existsSync(dir)) continue;

  mkdirSync(dir, { recursive: true });
  let existing = {};
  if (existsSync(target)) {
    const raw = readFileSync(target, "utf8").trim();
    if (raw.length > 0) existing = JSON.parse(raw);
  }
  const merged = {
    ...existing,
    mcpServers: {
      ...(existing.mcpServers || {}),
      ...liveEntries,
    },
  };
  writeFileSync(target, `${JSON.stringify(merged, null, 2)}\n`, { mode: 0o600 });
  updated.push(target);
}

console.log(
  JSON.stringify(
    {
      ok: true,
      updated_files: updated,
      registered_servers: Object.keys(liveEntries),
      workspace,
      profile,
    },
    null,
    2,
  ),
);
