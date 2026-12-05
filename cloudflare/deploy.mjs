#!/usr/bin/env bun
/**
 * Deploy `lebop-workspace` (LebopWorkspaceDO) to Cloudflare Workers and sync
 * non-empty secrets from `../.env.local` via stdin (`wrangler secret put`).
 * Never prints secret values.
 */
import { copyFileSync, existsSync, mkdirSync } from "node:fs";
import { resolve } from "node:path";
import { loadDotEnv } from "./scripts_util.mjs";

const rootDir = resolve(import.meta.dir, "..");
const cfDir = import.meta.dir;
const secretsOnly = process.argv.includes("--secrets-only");

const dotEnv = loadDotEnv(resolve(rootDir, ".env.local"));
const accountId = process.env.CLOUDFLARE_ACCOUNT_ID || dotEnv.CLOUDFLARE_ACCOUNT_ID || "";
const apiToken = process.env.CLOUDFLARE_API_TOKEN || dotEnv.CLOUDFLARE_API_TOKEN || "";

if (!accountId || !apiToken) {
  console.error("Missing CLOUDFLARE_ACCOUNT_ID or CLOUDFLARE_API_TOKEN in .env.local");
  process.exit(1);
}

const wranglerBin = resolve(cfDir, "node_modules/.bin/wrangler");
const childEnv = {
  ...process.env,
  CLOUDFLARE_ACCOUNT_ID: accountId,
  CLOUDFLARE_API_TOKEN: apiToken,
  WRANGLER_LOG_PATH: "/tmp/lebop-wrangler.log",
};

if (!secretsOnly) {
  const optWasm = resolve(rootDir, "zig-out/wasm/lebop.opt.wasm");
  const rawWasm = resolve(rootDir, "zig-out/wasm/lebop.wasm");
  const wasmSrc = existsSync(optWasm) ? optWasm : rawWasm;
  const wasmDstDir = resolve(cfDir, "wasm");
  const wasmDst = resolve(wasmDstDir, "lebop.wasm");
  if (existsSync(wasmSrc)) {
    mkdirSync(wasmDstDir, { recursive: true });
    copyFileSync(wasmSrc, wasmDst);
  } else if (!existsSync(wasmDst)) {
    console.error("Missing zig-out/wasm/lebop.opt.wasm — run `zig build wasm-opt` first");
    process.exit(1);
  }

  const dep = Bun.spawnSync([wranglerBin, "deploy"], {
    cwd: cfDir,
    env: childEnv,
    stdout: "inherit",
    stderr: "inherit",
  });
  if (dep.exitCode !== 0) process.exit(dep.exitCode);
}

const linearKey = dotEnv.LINEAR_API_KEY || dotEnv.LEBOP_SANDBOX_TOKEN || "";
const secondLinearKey = dotEnv.LEBOP_2ND_SANDBOX_TOKEN || "";
const remoteToken = dotEnv.LEBOP_REMOTE_TOKEN || "";
const webhookSecret = dotEnv.LINEAR_WEBHOOK_SECRET || "";
const secondWebhookSecret = dotEnv.LEBOP_2ND_WEBHOOK_SECRET || "";

// Build optional per-workspace credentials map so one Cloudflare Worker cleanly hosts
// isolated `LebopWorkspaceDO` instances for multiple Linear workspaces.
const wsMap = {};
if (linearKey) {
  wsMap[dotEnv.LEBOP_LIVE_WORKSPACE || "lebop-playground"] = {
    api_key: linearKey,
    ...(webhookSecret ? { webhook_secret: webhookSecret } : {}),
  };
}
const secondWorkspace = process.env.LEBOP_2ND_WORKSPACE || dotEnv.LEBOP_2ND_WORKSPACE || "";
if (secondLinearKey && secondWorkspace) {
  wsMap[secondWorkspace] = {
    api_key: secondLinearKey,
    ...(secondWebhookSecret || webhookSecret
      ? { webhook_secret: secondWebhookSecret || webhookSecret }
      : {}),
  };
}
const wsSecretsJson = Object.keys(wsMap).length > 0 ? JSON.stringify(wsMap) : "";

const secretsToSync = [
  ["LINEAR_API_KEY", linearKey],
  ["LEBOP_REMOTE_TOKEN", remoteToken],
  ["LINEAR_WEBHOOK_SECRET", webhookSecret || secondWebhookSecret],
  ["LINEAR_WORKSPACE_SECRETS_JSON", wsSecretsJson],
].filter(([, v]) => v.length > 0);

for (const [name, value] of secretsToSync) {
  const proc = Bun.spawnSync([wranglerBin, "secret", "put", name], {
    cwd: cfDir,
    env: childEnv,
    stdin: new TextEncoder().encode(value),
    stdout: "pipe",
    stderr: "pipe",
  });
  if (proc.exitCode !== 0) {
    console.error(`Failed to sync secret ${name}:`, new TextDecoder().decode(proc.stderr));
    process.exit(proc.exitCode);
  }
  console.log(`Synced Worker secret: ${name}`);
}
