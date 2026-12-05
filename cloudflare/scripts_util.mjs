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
