#!/usr/bin/env bun
/**
 * Deploy `lebop-workspace` (LebopWorkspaceDO) to Cloudflare Workers and sync
 * non-empty secrets from `../.env.local` via stdin (`wrangler secret put`).
 * Never prints secret values.
 */
import { copyFileSync, existsSync, mkdirSync, readFileSync, rmSync, writeFileSync } from "node:fs";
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

  const workerRoute = (process.env.LEBOP_WORKER_ROUTE || dotEnv.LEBOP_WORKER_ROUTE || "").trim();
  const zoneNameExplicit = (process.env.LEBOP_ZONE_NAME || dotEnv.LEBOP_ZONE_NAME || "").trim();
  const customDomain = (process.env.LEBOP_CUSTOM_DOMAIN || dotEnv.LEBOP_CUSTOM_DOMAIN || "").trim();
  const disableWorkersDevRaw = (
    process.env.LEBOP_DISABLE_WORKERS_DEV ||
    dotEnv.LEBOP_DISABLE_WORKERS_DEV ||
    ""
  )
    .trim()
    .toLowerCase();
  const disableWorkersDev = disableWorkersDevRaw === "1" || disableWorkersDevRaw === "true";

  let deployArgs = ["deploy"];
  const tempConfigPath = resolve(cfDir, "wrangler.deploy.jsonc");
  if (workerRoute || customDomain || disableWorkersDev) {
    const baseCfg = JSON.parse(readFileSync(resolve(cfDir, "wrangler.jsonc"), "utf8"));
    baseCfg.preview_urls = false;
    if (workerRoute) {
      // Wildcard Workers Route (e.g. `<opaque>.example.com/*` with proxied AAAA 100:: DNS record)
      // inherits zone Universal SSL with zero per-subdomain CT log entries.
      const routeHost = workerRoute.replace(/^https?:\/\//, "").split("/")[0];
      const parts = routeHost.split(".").filter(Boolean);
      const inferredZone = parts.length >= 2 ? parts.slice(-2).join(".") : "";
      const zoneName = zoneNameExplicit || inferredZone;
      if (!zoneName) {
        console.error(
          "LEBOP_ZONE_NAME is required when zone cannot be inferred from LEBOP_WORKER_ROUTE",
        );
        process.exit(1);
      }
      baseCfg.routes = [{ pattern: workerRoute, zone_name: zoneName }];
    } else if (customDomain) {
      baseCfg.routes = [{ pattern: customDomain, custom_domain: true }];
    }
    if (disableWorkersDev) {
      if (!workerRoute && !customDomain) {
        console.error(
          "LEBOP_DISABLE_WORKERS_DEV=1 requires LEBOP_WORKER_ROUTE or LEBOP_CUSTOM_DOMAIN so webhooks remain reachable",
        );
        process.exit(1);
      }
      baseCfg.workers_dev = false;
    }
    writeFileSync(tempConfigPath, `${JSON.stringify(baseCfg, null, 2)}\n`, { mode: 0o600 });
    deployArgs = ["deploy", "-c", tempConfigPath];
  }

  let dep;
  try {
    dep = Bun.spawnSync([wranglerBin, ...deployArgs], {
      cwd: cfDir,
      env: childEnv,
      stdout: "inherit",
      stderr: "inherit",
    });
  } finally {
    if (existsSync(tempConfigPath)) rmSync(tempConfigPath, { force: true });
  }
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
