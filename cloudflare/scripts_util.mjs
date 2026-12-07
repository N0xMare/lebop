import { existsSync, readFileSync } from "node:fs";

/**
 * Parse a `.env` file into a plain key->value map:
 * - trims surrounding whitespace on keys and values
 * - strips matching surrounding single or double quotes
 * - respects existing non-empty `process.env` overrides without mutating `process.env`
 */
export function loadDotEnv(envPath) {
  const env = {};
  if (envPath && existsSync(envPath)) {
    const text = readFileSync(envPath, "utf8");
    for (const raw of text.split(/\r?\n/)) {
      const line = raw.trim();
      if (!line || line.startsWith("#")) continue;
      const eq = line.indexOf("=");
      if (eq <= 0) continue;
      const key = line.slice(0, eq).trim();
      if (!key) continue;
      let val = line.slice(eq + 1).trim();
      if (
        val.length >= 2 &&
        ((val.startsWith('"') && val.endsWith('"')) || (val.startsWith("'") && val.endsWith("'")))
      ) {
        val = val.slice(1, -1);
      }
      env[key] = val;
    }
  }
  for (const [key, val] of Object.entries(process.env)) {
    if (val !== undefined && val !== "") {
      env[key] = val;
    }
  }
  return env;
}

/**
 * Resolve optional Cloudflare Access Service Auth credentials from env / `.env.local`.
 * Supports raw `CF_ACCESS_CLIENT_SECRET` or file-backed `CF_ACCESS_CLIENT_SECRET_FILE` (0600 file).
 */
export function resolveCfAccess(dotEnv = {}) {
  const clientId = (process.env.CF_ACCESS_CLIENT_ID || dotEnv.CF_ACCESS_CLIENT_ID || "").trim();
  let clientSecret = (
    process.env.CF_ACCESS_CLIENT_SECRET ||
    dotEnv.CF_ACCESS_CLIENT_SECRET ||
    ""
  ).trim();
  const secretFile = (
    process.env.CF_ACCESS_CLIENT_SECRET_FILE ||
    dotEnv.CF_ACCESS_CLIENT_SECRET_FILE ||
    ""
  ).trim();
  if (!clientSecret && secretFile && existsSync(secretFile)) {
    clientSecret = readFileSync(secretFile, "utf8").trim();
  }
  const headers =
    clientId && clientSecret
      ? {
          "CF-Access-Client-Id": clientId,
          "CF-Access-Client-Secret": clientSecret,
        }
      : {};
  return { clientId, clientSecret, secretFile, headers };
}
