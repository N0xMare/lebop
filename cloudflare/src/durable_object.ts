import { DurableObject } from "cloudflare:workers";
// @ts-ignore Wrangler CompiledWasm module (see wrangler.jsonc rules)
import lebopWasmModule from "../wasm/lebop.wasm";
import {
  type LeaseResult,
  LebopSqliteMirror,
  type MirrorEventRow,
  type SqlStorageLike,
  UUID_RE,
} from "./sqlite_mirror";
import { LebopWasmHost, type SessionRunResult, type WebhookIngestResult } from "./wasm_host";

export interface WorkspaceCredentialEntry {
  api_key?: string;
  webhook_secret?: string;
}

export interface LebopEnv {
  LINEAR_API_KEY?: string;
  LINEAR_WEBHOOK_SECRET?: string;
  /** Optional JSON map `{ "<workspace-slug>": { "api_key": "...", "webhook_secret": "..." } }` for multi-workspace DOs. */
  LINEAR_WORKSPACE_SECRETS_JSON?: string;
  LEBOP_REMOTE_TOKEN?: string;
  LEBOP_DEFAULT_WORKSPACE?: string;
  LEBOP_WORKSPACE?: DurableObjectNamespace<LebopWorkspaceDO>;
}

export interface CallerPolicy {
  read_only?: boolean;
  allowed_ops?: string[];
  surface?: "rpc" | "mcp";
}

export interface LebopRuntime {
  setWorkspace?(workspaceSlug: string): void;
  listTools(
    profile?: "compact" | "core" | "full",
    policy?: CallerPolicy,
  ): Promise<Record<string, unknown>>;
  invoke(
    op: string,
    args?: Record<string, unknown>,
    policy?: CallerPolicy,
  ): Promise<SessionRunResult>;
  claimLease(entityId: string, holderId: string, ttlMs?: number): LeaseResult;
  releaseLease(entityId: string, holderId: string): boolean;
  drainEvents(sinceSeq?: number, limit?: number): MirrorEventRow[];
  ingestWebhook(
    headers: Headers,
    rawBody: string,
  ): Promise<WebhookIngestResult & { suppressed_echo?: boolean }>;
  handleMcpJsonRpc(
    bodyText: string,
    policy?: CallerPolicy,
    defaultProfile?: "compact" | "core" | "full",
  ): Promise<{ status: number; body: string }>;
  stats(): { entities: number; active_leases: number; events: number; pending_reviews: number };
}

// --- Module-scope singletons & caches (shared across all DOs in the isolate) ---

const DEFAULT_CONTENT_MAX_BYTES = 65_536;
const METADATA_CACHE_TTL_MS = 300_000;
const RATE_LIMIT_WRITE_INTERVAL_MS = 30_000;
const SAFE_ISSUE_IDENT_RE = /^[A-Za-z][A-Za-z0-9]*-\d+$/;

const textEncoder = new TextEncoder();
const textDecoder = new TextDecoder();

const MAX_WASM_MEMORY_BYTES = 32 * 1024 * 1024;

const manifestCache = new Map<string, Record<string, unknown>>();
let cachedServerVersion: string | null = null;
let readOnlyToolSet: Set<string> | null = null;

let cachedWsSecretsRaw: string | null = null;
let cachedWsSecretsMap: Record<string, WorkspaceCredentialEntry> | null = null;

let cachedExpectedAuthRaw: string | null = null;
let cachedExpectedAuthDigest: Promise<Uint8Array> | null = null;

function createHostManager(): {
  getHost: () => Promise<LebopWasmHost>;
  resetHost: () => void;
} {
  let hostPromise: Promise<LebopWasmHost> | null = null;
  const resetHost = () => {
    hostPromise = null;
  };
  const getHost = async (): Promise<LebopWasmHost> => {
    if (hostPromise) {
      try {
        const existing = await hostPromise;
        if (!existing.isPoisoned() && existing.memoryBytes() <= MAX_WASM_MEMORY_BYTES) {
          return existing;
        }
      } catch {
        // Re-instantiate below.
      }
      hostPromise = null;
    }
    hostPromise = LebopWasmHost.instantiate(lebopWasmModule).catch((err) => {
      hostPromise = null;
      throw err;
    });
    return hostPromise;
  };
  return { getHost, resetHost };
}

async function loadCachedManifest(
  profile: "compact" | "core" | "full",
  getHost?: () => Promise<LebopWasmHost>,
): Promise<Record<string, unknown>> {
  let cached = manifestCache.get(profile);
  if (!cached) {
    const host = getHost ? await getHost() : await LebopWasmHost.instantiate(lebopWasmModule);
    cached = host.manifest(profile);
    manifestCache.set(profile, cached);
  }
  return cached;
}

async function getServerVersion(): Promise<string> {
  if (cachedServerVersion) return cachedServerVersion;
  const manifest = await loadCachedManifest("compact");
  cachedServerVersion =
    typeof manifest.version === "string" && manifest.version.length > 0
      ? manifest.version
      : "0.2.0";
  return cachedServerVersion;
}

async function getReadOnlyToolSet(): Promise<Set<string>> {
  if (readOnlyToolSet) return readOnlyToolSet;
  const full = await loadCachedManifest("full");
  const tools = Array.isArray(full.tools) ? full.tools : [];
  const set = new Set<string>();
  for (const t of tools) {
    const rec = t as { name?: string; annotations?: { readOnlyHint?: boolean } };
    if (
      rec.name &&
      rec.name !== "lebop_call" &&
      rec.name !== "meta.call" &&
      rec.annotations?.readOnlyHint === true
    ) {
      set.add(rec.name);
    }
  }
  readOnlyToolSet = set;
  return set;
}

function parseWorkspaceSecrets(raw: string): Record<string, WorkspaceCredentialEntry> | null {
  if (raw === cachedWsSecretsRaw) return cachedWsSecretsMap;
  cachedWsSecretsRaw = raw;
  try {
    cachedWsSecretsMap = JSON.parse(raw) as Record<string, WorkspaceCredentialEntry>;
  } catch {
    cachedWsSecretsMap = null;
  }
  return cachedWsSecretsMap;
}

function getExpectedAuthDigest(expected: string): Promise<Uint8Array> {
  if (cachedExpectedAuthRaw !== expected || !cachedExpectedAuthDigest) {
    cachedExpectedAuthRaw = expected;
    cachedExpectedAuthDigest = crypto.subtle
      .digest("SHA-256", textEncoder.encode(expected))
      .then((buf) => new Uint8Array(buf))
      .catch((err) => {
        cachedExpectedAuthDigest = null;
        throw err;
      });
  }
  return cachedExpectedAuthDigest;
}

async function timingSafeVerifyBearer(authHeader: string, token: string): Promise<boolean> {
  const expected = `Bearer ${token}`;
  const [actualBuf, expectedBytes] = await Promise.all([
    crypto.subtle.digest("SHA-256", textEncoder.encode(authHeader)),
    getExpectedAuthDigest(expected),
  ]);
  const actualBytes = new Uint8Array(actualBuf);
  let diff = 0;
  for (let i = 0; i < actualBytes.length; i++) {
    diff |= (actualBytes[i] ?? 0) ^ (expectedBytes[i] ?? 0);
  }
  return diff === 0;
}

// --- Domain metadata cache & invalidation maps ---

const CACHEABLE_METADATA_OPS: Record<string, { canonical: string; tag: string }> = {
  "teams.list": { canonical: "teams.list", tag: "teams" },
  list_teams: { canonical: "teams.list", tag: "teams" },
  "teams.get": { canonical: "teams.get", tag: "teams" },
  get_team: { canonical: "teams.get", tag: "teams" },
  "teams.workflow_states": { canonical: "teams.workflow_states", tag: "workflow_states" },
  "workflow_states.list": { canonical: "teams.workflow_states", tag: "workflow_states" },
  list_workflow_states: { canonical: "teams.workflow_states", tag: "workflow_states" },
  "projects.list": { canonical: "projects.list", tag: "projects" },
  list_projects: { canonical: "projects.list", tag: "projects" },
  "projects.get": { canonical: "projects.get", tag: "projects" },
  get_project: { canonical: "projects.get", tag: "projects" },
  "labels.list": { canonical: "labels.list", tag: "labels" },
  list_labels: { canonical: "labels.list", tag: "labels" },
  "documents.get": { canonical: "documents.get", tag: "documents" },
  get_document: { canonical: "documents.get", tag: "documents" },
};

const MUTATION_CACHE_INVALIDATIONS: Record<string, string[]> = {
  "projects.create": ["projects", "teams"],
  create_project: ["projects", "teams"],
  "projects.update": ["projects", "teams"],
  update_project: ["projects", "teams"],
  "projects.delete": ["projects", "teams"],
  soft_delete_project: ["projects", "teams"],
  delete_project: ["projects", "teams"],
  "labels.create": ["labels", "teams"],
  create_label: ["labels", "teams"],
  "labels.update": ["labels", "teams"],
  update_label: ["labels", "teams"],
  "labels.delete": ["labels", "teams"],
  delete_label: ["labels", "teams"],
  "documents.create": ["documents"],
  create_document: ["documents"],
  "documents.update": ["documents"],
  update_document: ["documents"],
  "documents.delete": ["documents"],
  soft_delete_document: ["documents"],
  delete_document: ["documents"],
  "publish.apply": ["projects", "labels", "documents", "workflow_states", "teams"],
  publish_linear_changes: ["projects", "labels", "documents", "workflow_states", "teams"],
  "plan.apply": ["projects", "labels", "documents", "teams"],
  plan_apply: ["projects", "labels", "documents", "teams"],
};

const WEBHOOK_CACHE_INVALIDATIONS: Record<string, string[]> = {
  project: ["projects", "teams"],
  project_update: ["projects"],
  issue_label: ["labels", "teams"],
  document: ["documents"],
};

// --- Shared pure helpers ---

function errorPayload(code: string, message: string, hint?: string): Record<string, unknown> {
  return {
    schema_version: 2,
    ok: false,
    error: hint ? { code, message, hint } : { code, message },
  };
}

function upsertMirrorIssue(
  mirror: LebopSqliteMirror,
  issueObj: Record<string, unknown> | undefined,
): void {
  const srv = (issueObj?.metadata as { _server?: Record<string, unknown> } | undefined)?._server;
  if (!srv || typeof srv.id !== "string" || srv.id.length === 0) return;
  const ident = typeof srv.identifier === "string" ? srv.identifier : null;
  const teamKey = ident?.includes("-") ? ident.split("-")[0] : null;
  mirror.upsertEntity({
    kind: "issue",
    id: srv.id,
    identifier: ident,
    team_key: teamKey,
    updated_at: typeof srv.updated_at === "string" ? srv.updated_at : null,
    json_payload: JSON.stringify(issueObj),
  });
}

function isResponseTruncated(payload: Record<string, unknown>): boolean {
  const content = payload.content as { description_truncated?: unknown } | undefined;
  return content?.description_truncated === true;
}

function isCachedIssueTruncated(cached: Record<string, unknown>): boolean {
  const content = cached.content as { description_truncated?: unknown } | undefined;
  return content?.description_truncated === true;
}

interface AppliedContent {
  value: string;
  truncated: boolean;
  original_bytes: number;
  limit_bytes: number;
  body_source: "wire" | "truncated_wire";
}

function applyContentPolicy(
  text: string,
  fullContent: boolean,
  maxBytes?: number,
): AppliedContent {
  const limit =
    typeof maxBytes === "number" && Number.isFinite(maxBytes) && maxBytes > 0
      ? Math.floor(maxBytes)
      : DEFAULT_CONTENT_MAX_BYTES;
  const bytes = textEncoder.encode(text);
  const orig = bytes.length;
  if (fullContent || orig <= limit) {
    return {
      value: text,
      truncated: false,
      original_bytes: orig,
      limit_bytes: limit,
      body_source: "wire",
    };
  }

  let end = limit;
  // Back up past UTF-8 continuation bytes (10xxxxxx) to keep valid UTF-8 codepoint boundary.
  while (end > 0 && (bytes[end]! & 0xc0) === 0x80) {
    end -= 1;
  }
  const windowStart = end > 512 ? end - 512 : 0;
  for (let i = end - 1; i >= windowStart; i--) {
    if (bytes[i] === 0x0a) {
      if (i > 0) end = i;
      break;
    }
  }
  return {
    value: textDecoder.decode(bytes.subarray(0, end)),
    truncated: true,
    original_bytes: orig,
    limit_bytes: limit,
    body_source: "truncated_wire",
  };
}

function buildContentMeta(applied: AppliedContent): Record<string, unknown> {
  return {
    description_truncated: applied.truncated,
    description_original_bytes: applied.original_bytes,
    description_limit_bytes: applied.limit_bytes,
    body_source: applied.body_source,
    ...(applied.truncated
      ? {
          hint: "description truncated for agent token budget; pass --full-content / full_content=true or higher --max-bytes before editing.",
        }
      : {}),
  };
}

/** Project a cached issue shell into the compact tabular row matching Zig `writeProjectedIssueRow`. */
function projectMirrorIssue(
  cached: Record<string, unknown>,
  fieldsCsv: string | undefined,
  fullContent: boolean,
  maxBytes?: number,
): Record<string, unknown> {
  const meta = (
    cached.metadata && typeof cached.metadata === "object" ? cached.metadata : {}
  ) as Record<string, unknown>;
  const srv = (meta._server && typeof meta._server === "object" ? meta._server : {}) as Record<
    string,
    unknown
  >;

  const trimmedCsv = fieldsCsv?.trim();
  const isFull = trimmedCsv === "full" || trimmedCsv === "all";
  const isDefault = trimmedCsv === undefined || trimmedCsv === "" || trimmedCsv === "default";
  const wanted = trimmedCsv
    ? new Set(
        trimmedCsv
          .split(",")
          .map((s) => s.trim())
          .filter(Boolean),
      )
    : null;

  const row: Record<string, unknown> = {
    identifier:
      typeof meta.identifier === "string"
        ? meta.identifier
        : typeof srv.identifier === "string"
          ? srv.identifier
          : "",
    title: typeof meta.title === "string" ? meta.title : "",
    state:
      typeof meta.state === "string"
        ? meta.state
        : typeof srv.state_name === "string"
          ? srv.state_name
          : "",
  };

  if (isFull || wanted?.has("state_type")) {
    row.state_type = typeof srv.state_type === "string" ? srv.state_type : "";
  }
  if (isFull || wanted?.has("priority")) {
    row.priority =
      typeof meta.priority === "number"
        ? meta.priority
        : typeof srv.priority === "number"
          ? srv.priority
          : 0;
  }
  if (isDefault || isFull || wanted?.has("assignee")) {
    row.assignee =
      typeof srv.assignee_name === "string" && srv.assignee_name.length > 0
        ? srv.assignee_name
        : (meta.assignee ?? null);
  }
  if (isFull || wanted?.has("updated_at")) {
    row.updated_at = typeof srv.updated_at === "string" ? srv.updated_at : "";
  }
  if (isFull || wanted?.has("due_date")) {
    row.due_date = typeof meta.due_date === "string" ? meta.due_date : null;
  }
  if (isFull || wanted?.has("url")) {
    row.url = typeof srv.url === "string" ? srv.url : "";
  }
  if (wanted) {
    for (const extra of ["labels", "project", "estimate", "milestone", "cycle", "parent"]) {
      if (wanted.has(extra) && Object.hasOwn(meta, extra)) {
        row[extra] = meta[extra];
      }
    }
  }
  if (wanted?.has("description")) {
    const desc = typeof cached.description === "string" ? cached.description : "";
    const applied = applyContentPolicy(desc, fullContent, maxBytes);
    row.description = applied.value;
  }

  return row;
}

function normalizeIssueFetchPath(rawPath: string): string | null {
  let s = rawPath.trim();
  if (!s || s === "." || s === "/" || s === "linear:" || s === "linear://") return null;
  if (s.startsWith("linear://workspace/current")) {
    s = s.slice("linear://workspace/current".length);
  } else if (s.startsWith("linear://")) {
    s = s.slice("linear://".length);
  } else if (s.startsWith("linear:")) {
    s = s.slice("linear:".length);
  }
  if (!s) return null;
  if (!s.startsWith("/")) {
    if (UUID_RE.test(s) || SAFE_ISSUE_IDENT_RE.test(s)) {
      return UUID_RE.test(s) ? s : s.toUpperCase();
    }
    s = `/${s}`;
  }
  const trimmed = s.replace(/\/+$/, "");
  if (!trimmed.startsWith("/issues/")) return null;
  const candidate = trimmed.slice("/issues/".length);
  if (!candidate || candidate.includes("/")) return null;
  if (UUID_RE.test(candidate)) return candidate;
  if (SAFE_ISSUE_IDENT_RE.test(candidate)) return candidate.toUpperCase();
  return null;
}

function canonicalizeValue(val: unknown): unknown {
  if (Array.isArray(val)) return val.map(canonicalizeValue);
  if (val && typeof val === "object") {
    const out: Record<string, unknown> = {};
    for (const key of Object.keys(val as Record<string, unknown>).sort()) {
      const v = (val as Record<string, unknown>)[key];
      if (v !== undefined) out[key] = canonicalizeValue(v);
    }
    return out;
  }
  return val;
}

function stableArgsKey(args: Record<string, unknown>): string {
  const filtered: Record<string, unknown> = {};
  for (const key of Object.keys(args).sort()) {
    if (key === "fresh" || key === "workspace") continue;
    const v = args[key];
    if (v !== undefined) filtered[key] = canonicalizeValue(v);
  }
  return JSON.stringify(filtered);
}

function extractRateLimitRemaining(meta: unknown): number | null {
  if (!meta || typeof meta !== "object") return null;
  const rl = (meta as { rate_limit?: { requests?: { remaining?: unknown } } }).rate_limit;
  const rem = rl?.requests?.remaining;
  return typeof rem === "number" ? rem : null;
}

/**
 * Composable DO-compatible runtime (`createLebopRuntime`).
 * Can either power a dedicated `LebopWorkspaceDO` (recommended for multi-session setups)
 * or be mounted directly inside a single-tenant personal DO via `tablePrefix`.
 */
export function createLebopRuntime(
  sql: SqlStorageLike,
  env: LebopEnv,
  opts: { workspaceSlug?: string; tablePrefix?: string; mirror?: LebopSqliteMirror } = {},
): LebopRuntime {
  const mirror = opts.mirror ?? new LebopSqliteMirror(sql, opts.tablePrefix ?? "lebop_");
  const { getHost, resetHost } = createHostManager();
  let workspace = opts.workspaceSlug ?? env.LEBOP_DEFAULT_WORKSPACE ?? "default";
  const rateLimitWriteState = new Map<string, { writtenAt: number; remaining: number | null }>();

  const resolveCreds = (ws: string): { apiKey: string; webhookSecret: string } => {
    if (env.LINEAR_WORKSPACE_SECRETS_JSON) {
      const map = parseWorkspaceSecrets(env.LINEAR_WORKSPACE_SECRETS_JSON);
      const entry = map?.[ws];
      if (entry) {
        return {
          apiKey: entry.api_key || env.LINEAR_API_KEY || "",
          webhookSecret: entry.webhook_secret || env.LINEAR_WEBHOOK_SECRET || "",
        };
      }
    }
    return {
      apiKey: env.LINEAR_API_KEY ?? "",
      webhookSecret: env.LINEAR_WEBHOOK_SECRET ?? "",
    };
  };

  const maybeRecordRateLimit = (ws: string, meta: unknown): void => {
    if (!meta) return;
    const now = Date.now();
    const remaining = extractRateLimitRemaining(meta);
    const prev = rateLimitWriteState.get(ws);
    const shouldWrite =
      !prev ||
      now - prev.writtenAt >= RATE_LIMIT_WRITE_INTERVAL_MS ||
      (remaining !== null && remaining < 100) ||
      (remaining !== null && prev.remaining !== null && Math.abs(prev.remaining - remaining) >= 50);
    if (!shouldWrite) return;
    rateLimitWriteState.set(ws, { writtenAt: now, remaining });
    mirror.recordRateLimit(ws, meta, now);
  };

  const enforceAllowlist = (
    op: string,
    args: Record<string, unknown>,
    policy?: CallerPolicy,
  ): SessionRunResult | null => {
    if (!policy?.allowed_ops || policy.allowed_ops.length === 0) return null;
    const effectiveOp =
      (op === "lebop_call" || op === "meta.call") && typeof args.op === "string" ? args.op : op;
    if (!policy.allowed_ops.includes(effectiveOp)) {
      return {
        isError: true,
        payload: errorPayload(
          "permission_error",
          `operation ${effectiveOp} is not in caller allowlist`,
        ),
      };
    }
    return null;
  };

  return {
    setWorkspace(workspaceSlug: string) {
      if (workspaceSlug) workspace = workspaceSlug;
    },

    async listTools(profile = "core", policy) {
      const manifest = await loadCachedManifest(profile, getHost);
      if (!policy?.read_only && !policy?.allowed_ops) return manifest;
      const tools = Array.isArray(manifest.tools) ? manifest.tools : [];
      const filtered = tools.filter((t) => {
        const rec = t as { name?: string; annotations?: { readOnlyHint?: boolean } };
        if (policy.read_only && rec.annotations?.readOnlyHint !== true) return false;
        if (policy.allowed_ops && rec.name && !policy.allowed_ops.includes(rec.name)) return false;
        return true;
      });
      return { ...manifest, tools: filtered };
    },

    async invoke(rawOp, rawArgs = {}, policy) {
      const blocked = enforceAllowlist(rawOp, rawArgs, policy);
      if (blocked) return blocked;

      // Unwrap valid `lebop_call` / `meta.call` calls so `--profile compact` gets full DO SQLite mirror,
      // metadata TTL caching, `publish.review`/`publish.apply` persistence, UUID pre-resolution,
      // mirror invalidation, and self-echo fingerprinting parity.
      let op = rawOp;
      let args: Record<string, unknown> = rawArgs;
      if (rawOp === "lebop_call" || rawOp === "meta.call") {
        const outerKeysValid = Object.keys(rawArgs).every(
          (k) => k === "op" || k === "arguments" || k === "workspace",
        );
        const innerOp = rawArgs.op;
        const innerArgs = rawArgs.arguments;
        const innerArgsValid =
          innerArgs === undefined ||
          (innerArgs !== null && typeof innerArgs === "object" && !Array.isArray(innerArgs));
        if (
          outerKeysValid &&
          typeof innerOp === "string" &&
          innerOp.length > 0 &&
          innerOp !== "meta.call" &&
          innerOp !== "lebop_call" &&
          innerArgsValid
        ) {
          op = innerOp;
          args = {
            ...(typeof rawArgs.workspace === "string" && rawArgs.workspace.length > 0
              ? { workspace: rawArgs.workspace }
              : {}),
            ...((innerArgs as Record<string, unknown> | undefined) ?? {}),
          };
        }
      }

      const fresh = args.fresh === true;
      const argWorkspace = typeof args.workspace === "string" ? args.workspace : "";
      const sameWorkspace = !argWorkspace || argWorkspace === workspace;
      const effectiveWs = argWorkspace.length > 0 ? argWorkspace : workspace;
      const fullContent = args.full_content === true;
      const maxBytes =
        typeof args.max_bytes === "number" && args.max_bytes > 0 ? args.max_bytes : undefined;
      const fieldsCsv = typeof args.fields === "string" ? args.fields : undefined;

      // 1. Hot DO SQLite mirror path for single & batched `issues.get` (supports `fields` + `max_bytes` / 64 KiB cap).
      if (
        !fresh &&
        sameWorkspace &&
        (op === "issues.get" || op === "get_issue") &&
        !args.include_comments &&
        !args.include_relations
      ) {
        if (
          typeof args.identifier === "string" &&
          args.identifier.length > 0 &&
          args.identifiers === undefined
        ) {
          const cached = mirror.getIssue(args.identifier);
          if (cached && (!fullContent || !isCachedIssueTruncated(cached))) {
            const descRaw = typeof cached.description === "string" ? cached.description : "";
            const applied = applyContentPolicy(descRaw, fullContent, maxBytes);
            if (fieldsCsv !== undefined) {
              return {
                isError: false,
                payload: {
                  schema_version: 2,
                  source: "do_sqlite_mirror",
                  issue: projectMirrorIssue(cached, fieldsCsv, fullContent, maxBytes),
                },
              };
            }
            const contentMeta = buildContentMeta(applied);
            return {
              isError: false,
              payload: {
                schema_version: 2,
                source: "do_sqlite_mirror",
                issue: {
                  ...cached,
                  description: applied.value,
                  content: contentMeta,
                },
                content: contentMeta,
              },
            };
          }
        } else if (
          args.identifier === undefined &&
          Array.isArray(args.identifiers) &&
          args.identifiers.length > 0
        ) {
          const reqIds = args.identifiers.filter(
            (id): id is string => typeof id === "string" && id.length > 0,
          );
          if (reqIds.length === args.identifiers.length) {
            const batchMap = mirror.getIssuesBatch(reqIds);
            const allHit = reqIds.every((id) => {
              const hit = batchMap.get(id);
              return hit !== undefined && (!fullContent || !isCachedIssueTruncated(hit));
            });
            if (allHit) {
              const rows = reqIds.map((id) =>
                projectMirrorIssue(batchMap.get(id)!, fieldsCsv, fullContent, maxBytes),
              );
              return {
                isError: false,
                payload: {
                  schema_version: 2,
                  source: "do_sqlite_mirror",
                  issues: rows,
                  count: rows.length,
                },
              };
            }
          }
        }
      }

      // 2. Hot DO SQLite mirror path for `workspace.fetch` / `fetch_linear_workspace` on `/issues/<id>` or bare `TEAM-NN`.
      if (
        !fresh &&
        sameWorkspace &&
        (op === "workspace.fetch" || op === "fetch_linear_workspace") &&
        typeof args.path === "string"
      ) {
        const issueId = normalizeIssueFetchPath(args.path);
        if (issueId) {
          const cached = mirror.getIssue(issueId);
          if (cached && (!fullContent || !isCachedIssueTruncated(cached))) {
            const meta = (
              cached.metadata && typeof cached.metadata === "object" ? cached.metadata : {}
            ) as Record<string, unknown>;
            const ident =
              typeof meta.identifier === "string" && meta.identifier.length > 0
                ? meta.identifier
                : issueId;
            const descRaw = typeof cached.description === "string" ? cached.description : "";
            const applied = applyContentPolicy(descRaw, fullContent, maxBytes);
            const contentMeta = buildContentMeta(applied);
            return {
              isError: false,
              payload: {
                schema_version: 2,
                source: "do_sqlite_mirror",
                path: `/issues/${ident}`,
                kind: "issue",
                identifier: ident,
                issue: {
                  ...cached,
                  description: applied.value,
                  content: contentMeta,
                },
                content: contentMeta,
              },
            };
          }
        }
      }

      // 3. Slow-changing metadata TTL cache (5 min) keyed by `${effectiveWs}:${canonical}:${stableArgsKey}`.
      const metaCacheSpec = CACHEABLE_METADATA_OPS[op];
      const metaCacheKey = metaCacheSpec
        ? `${effectiveWs}:${metaCacheSpec.canonical}:${stableArgsKey(args)}`
        : null;
      if (metaCacheKey && !fresh) {
        const cachedPayload = mirror.getCache(metaCacheKey);
        if (cachedPayload) {
          return {
            isError: false,
            payload: {
              ...cachedPayload,
              source: "do_sqlite_cache",
            },
          };
        }
      }

      const effectiveArgs: Record<string, unknown> = { ...args };

      // Strip DO-only `fresh` flag on ops whose Zig schema does not declare `fresh` (strict key validation).
      if (
        typeof effectiveArgs.fresh === "boolean" &&
        (metaCacheSpec !== undefined ||
          op === "workspace.fetch" ||
          op === "fetch_linear_workspace")
      ) {
        delete effectiveArgs.fresh;
      }

      // Auto-hydrate `cache.status` from hot DO SQLite mirror when caller omits `cached_issues`.
      if (
        (op === "cache.status" || op === "cache_status") &&
        effectiveArgs.cached_issues === undefined
      ) {
        effectiveArgs.cached_issues = mirror.listMirrorSnapshots();
      }

      // Auto-hydrate `publish.apply` changes from DO SQLite `lebop_reviews` when caller passes `review_id` only.
      if (!policy?.read_only && (op === "publish.apply" || op === "publish_linear_changes")) {
        const rid = typeof effectiveArgs.review_id === "string" ? effectiveArgs.review_id : "";
        if (rid) {
          const saved = mirror.getReview(rid);
          if (saved) {
            if (saved.status === "applied") {
              return {
                isError: true,
                payload: errorPayload(
                  "cas_error",
                  `review ${rid} was already applied`,
                  "create a new review via review_linear_changes for subsequent edits",
                ),
              };
            }
            if (effectiveArgs.changes === undefined) {
              effectiveArgs.changes = JSON.parse(saved.changes_json);
            }
          }
        }
      }

      // DO-side identifier -> UUID pre-resolution (skips Stage 1 RESOLVE_ISSUE_ID_QUERY -> 1 RTT instead of 2!).
      if (sameWorkspace) {
        if (
          op === "comments.add" ||
          op === "add_comment" ||
          op === "attachments.link_url" ||
          op === "link_url_to_issue"
        ) {
          const ident = effectiveArgs.identifier;
          if (typeof ident === "string" && ident.length > 0 && !UUID_RE.test(ident)) {
            const uuid = mirror.resolveIssueUuid(ident);
            if (uuid) effectiveArgs.identifier = uuid;
          }
        } else if (op === "issues.bulk_update" || op === "bulk_update_issues") {
          if (Array.isArray(effectiveArgs.identifiers)) {
            effectiveArgs.identifiers = effectiveArgs.identifiers.map((item) => {
              if (typeof item === "string" && item.length > 0 && !UUID_RE.test(item)) {
                return mirror.resolveIssueUuid(item) ?? item;
              }
              return item;
            });
          }
        } else if (op === "relations.create" || op === "add_relation") {
          for (const key of ["identifier", "target", "issue_id", "related_issue_id"] as const) {
            const val = effectiveArgs[key];
            if (typeof val === "string" && val.length > 0 && !UUID_RE.test(val)) {
              const uuid = mirror.resolveIssueUuid(val);
              if (uuid) effectiveArgs[key] = uuid;
            }
          }
        }
      }

      const host = await getHost();
      const creds = resolveCreds(effectiveWs);
      let res: SessionRunResult;
      try {
        res = await host.runSession({
          op,
          arguments: effectiveArgs,
          token: creds.apiKey,
          workspace: effectiveWs,
          surface: policy?.surface ?? "rpc",
          read_only: policy?.read_only ?? false,
        });
      } catch (err) {
        if (host.isPoisoned()) resetHost();
        throw err;
      }

      // Record throttled rate-limit telemetry, write-through mirror/metadata caches, reviews, and self-echo fingerprints.
      if (!res.isError) {
        const meta = (res.payload._meta as { linear_api?: unknown } | undefined)?.linear_api;
        if (meta) maybeRecordRateLimit(effectiveWs, meta);

        if (metaCacheSpec && metaCacheKey) {
          mirror.setCache(metaCacheKey, metaCacheSpec.tag, res.payload, METADATA_CACHE_TTL_MS);
        }

        if (op === "issues.get" || op === "get_issue") {
          if (sameWorkspace && !isResponseTruncated(res.payload)) {
            upsertMirrorIssue(mirror, res.payload.issue as Record<string, unknown> | undefined);
            if (Array.isArray(res.payload.issues)) {
              for (const raw of res.payload.issues) {
                upsertMirrorIssue(mirror, raw as Record<string, unknown> | undefined);
              }
            }
          }
        } else if (op === "workspace.fetch" || op === "fetch_linear_workspace") {
          if (
            sameWorkspace &&
            res.payload.kind === "issue" &&
            !isResponseTruncated(res.payload)
          ) {
            upsertMirrorIssue(mirror, res.payload.issue as Record<string, unknown> | undefined);
          }
        } else if (op === "pull.issues" || op === "pull_issues") {
          if (
            sameWorkspace &&
            args.full_content !== false &&
            args.max_bytes === undefined &&
            !isResponseTruncated(res.payload)
          ) {
            const issuesArr = Array.isArray(res.payload.issues) ? res.payload.issues : [];
            for (const raw of issuesArr) {
              const rec = raw as Record<string, unknown> | undefined;
              if (rec && !isCachedIssueTruncated(rec)) {
                upsertMirrorIssue(mirror, rec);
              }
            }
          }
        } else if (op === "issues.update" || op === "update_issue") {
          const issueObj = res.payload.issue as Record<string, unknown> | undefined;
          if (issueObj && typeof issueObj.id === "string") {
            mirror.removeEntity("issue", issueObj.id);
            const updatedAt = typeof issueObj.updatedAt === "string" ? issueObj.updatedAt : "";
            const fp = await sha256Hex(`issue|update|${issueObj.id}|${updatedAt}`);
            mirror.recordMutationFingerprint(issueObj.id, fp);
          }
        } else if (op === "issues.bulk_update" || op === "bulk_update_issues") {
          const issuesArr = Array.isArray(res.payload.issues) ? res.payload.issues : [];
          for (const raw of issuesArr) {
            const rec = raw as { id?: unknown };
            if (typeof rec?.id === "string" && rec.id.length > 0) {
              mirror.removeEntity("issue", rec.id);
            }
          }
          if (Array.isArray(args.identifiers)) {
            for (const item of args.identifiers) {
              if (typeof item === "string" && item.length > 0) {
                if (UUID_RE.test(item)) mirror.removeEntity("issue", item);
                else mirror.removeEntityByIdentifier("issue", item);
              }
            }
          }
        } else if (op === "issues.create" || op === "create_issue") {
          const issueObj = res.payload.issue as Record<string, unknown> | undefined;
          if (issueObj && typeof issueObj.id === "string") {
            const updatedAt = typeof issueObj.updatedAt === "string" ? issueObj.updatedAt : "";
            const fpExact = await sha256Hex(`issue|create|${issueObj.id}|${updatedAt}`);
            const fpId = await sha256Hex(`issue|create|${issueObj.id}`);
            mirror.recordMutationFingerprint(issueObj.id, fpExact);
            mirror.recordMutationFingerprint(issueObj.id, fpId, 30_000);
          }
        } else if (op === "issues.archive" || op === "archive_issue") {
          const id = typeof res.payload.id === "string" ? res.payload.id : "";
          if (id) {
            mirror.removeEntity("issue", id);
            mirror.recordMutationFingerprint(id, await sha256Hex(`issue|remove|${id}`), 30_000);
            mirror.recordMutationFingerprint(id, await sha256Hex(`issue|archive|${id}`), 30_000);
          }
        } else if (op === "comments.add" || op === "add_comment") {
          const commentObj = res.payload.comment as Record<string, unknown> | undefined;
          if (commentObj && typeof commentObj.id === "string") {
            const updatedAt =
              typeof commentObj.updated_at === "string"
                ? commentObj.updated_at
                : typeof commentObj.created_at === "string"
                  ? commentObj.created_at
                  : "";
            mirror.recordMutationFingerprint(
              commentObj.id,
              await sha256Hex(`comment|create|${commentObj.id}|${updatedAt}`),
            );
            mirror.recordMutationFingerprint(
              commentObj.id,
              await sha256Hex(`comment|create|${commentObj.id}`),
              30_000,
            );
          }
        } else if (op === "publish.review" || op === "review_linear_changes") {
          const rid = typeof res.payload.review_id === "string" ? res.payload.review_id : "";
          const chash =
            typeof res.payload.content_hash === "string" ? res.payload.content_hash : "";
          if (rid && chash && res.payload.changes !== undefined) {
            mirror.saveReview(rid, chash, JSON.stringify(res.payload.changes));
          }
        } else if (op === "publish.apply" || op === "publish_linear_changes") {
          const rid = typeof res.payload.review_id === "string" ? res.payload.review_id : "";
          if (rid) mirror.markReviewApplied(rid);
          const resultsArr = Array.isArray(res.payload.results) ? res.payload.results : [];
          for (const item of resultsArr) {
            const rec = item as { identifier?: unknown };
            if (typeof rec.identifier === "string" && rec.identifier.length > 0) {
              mirror.removeEntityByIdentifier("issue", rec.identifier);
            }
          }
        }

        // Invalidate affected metadata cache tags on local mutations (and clear cache on raw GraphQL mutations).
        if ((op === "raw.graphql" || op === "raw_graphql") && args.allow_mutation === true) {
          mirror.clearCache();
        } else {
          const tagsToInvalidate = MUTATION_CACHE_INVALIDATIONS[op];
          if (tagsToInvalidate) {
            for (const tag of tagsToInvalidate) mirror.invalidateCacheTag(tag);
          }
        }
      }

      return res;
    },

    claimLease(entityId, holderId, ttlMs) {
      return mirror.claimLease(entityId, holderId, ttlMs);
    },

    releaseLease(entityId, holderId) {
      return mirror.releaseLease(entityId, holderId);
    },

    drainEvents(sinceSeq, limit) {
      return mirror.drainEvents(sinceSeq, limit);
    },

    async ingestWebhook(headers, rawBody) {
      const wsHeader = headers.get("X-Lebop-Workspace");
      if (wsHeader) workspace = wsHeader;
      const secret = resolveCreds(workspace).webhookSecret;
      const signature = headers.get("Linear-Signature") ?? "";
      const deliveryId = headers.get("Linear-Delivery") ?? undefined;
      const eventHeader = headers.get("Linear-Event") ?? undefined;

      const host = await getHost();
      let parsed: WebhookIngestResult;
      try {
        parsed = host.ingestWebhook({
          secret,
          signature,
          raw_body: rawBody,
          delivery_id: deliveryId,
          event_header: eventHeader,
          now_ms: Date.now(),
        });
      } catch (err) {
        if (host.isPoisoned()) resetHost();
        throw err;
      }

      if (!parsed.ok || !parsed.verified) return parsed;

      // Self-echo suppression for agent-authored mutations (exact timestamp match + unique create/archive fallback).
      if (parsed.fingerprint && mirror.consumeSelfEcho(parsed.fingerprint)) {
        return { ...parsed, suppressed_echo: true };
      }
      if (parsed.kind && parsed.entity_id) {
        if (parsed.action === "create" || parsed.action === "remove") {
          const fallbackFp = await sha256Hex(`${parsed.kind}|${parsed.action}|${parsed.entity_id}`);
          if (mirror.consumeSelfEcho(fallbackFp)) {
            return { ...parsed, suppressed_echo: true };
          }
        } else if (
          parsed.kind === "issue" &&
          parsed.action === "update" &&
          parsed.data &&
          (parsed.data as Record<string, unknown>).archivedAt
        ) {
          const archiveFp = await sha256Hex(`issue|archive|${parsed.entity_id}`);
          if (mirror.consumeSelfEcho(archiveFp)) {
            mirror.removeEntity("issue", parsed.entity_id);
            return { ...parsed, suppressed_echo: true };
          }
        }
      }

      if (parsed.kind && parsed.entity_id) {
        const dataRec = (parsed.data ?? null) as Record<string, unknown> | null;
        if (parsed.mirror_action === "upsert" && dataRec) {
          if (parsed.kind === "issue" && dataRec.archivedAt) {
            mirror.removeEntity("issue", parsed.entity_id);
          } else {
            const normalizedPayload =
              parsed.kind === "issue" ? normalizeWebhookIssueShell(dataRec) : dataRec;
            mirror.upsertEntity({
              kind: parsed.kind,
              id: parsed.entity_id,
              identifier: parsed.identifier ?? null,
              team_key: parsed.team_key ?? null,
              updated_at: parsed.updated_at ?? null,
              json_payload: JSON.stringify(normalizedPayload),
            });
          }
        } else if (parsed.mirror_action === "remove") {
          mirror.removeEntity(parsed.kind, parsed.entity_id);
        }
      }

      // Invalidate metadata TTL cache tags affected by external webhook updates.
      if (parsed.kind) {
        const webhookTags = WEBHOOK_CACHE_INVALIDATIONS[parsed.kind];
        if (webhookTags) {
          for (const tag of webhookTags) mirror.invalidateCacheTag(tag);
        }
      }

      if (parsed.kind && parsed.kind !== "unknown") {
        mirror.appendEvent(
          `${parsed.kind}.${parsed.action ?? "event"}`,
          parsed.entity_id ?? null,
          parsed.identifier ?? null,
          parsed,
        );
      }

      return parsed;
    },

    async handleMcpJsonRpc(bodyText, policy, defaultProfile = "core") {
      let parsed: unknown;
      try {
        parsed = JSON.parse(bodyText);
      } catch {
        return {
          status: 400,
          body: JSON.stringify({
            jsonrpc: "2.0",
            id: null,
            error: { code: -32700, message: "Parse error" },
          }),
        };
      }

      const dispatchOne = async (
        msg: Record<string, unknown>,
      ): Promise<Record<string, unknown> | null> => {
        const hasId = Object.hasOwn(msg, "id") && msg.id !== undefined;
        const id = msg.id ?? null;
        const method = String(msg.method ?? "");

        // JSON-RPC notifications omit `id` -> no response payload (202 Accepted).
        if (!hasId) return null;

        if (method === "initialize") {
          const params = (msg.params ?? {}) as { protocolVersion?: string };
          const supported = ["2024-11-05", "2025-03-26", "2025-06-18"];
          const reqProto = params.protocolVersion ?? "2025-03-26";
          const protocolVersion = supported.includes(reqProto) ? reqProto : "2025-03-26";
          const serverVersion = await getServerVersion();
          return {
            jsonrpc: "2.0",
            id,
            result: {
              protocolVersion,
              capabilities: { tools: {} },
              serverInfo: { name: "lebop", version: serverVersion },
            },
          };
        }
        if (method === "ping") {
          return { jsonrpc: "2.0", id, result: {} };
        }
        if (method === "tools/list") {
          const params = (msg.params ?? {}) as { profile?: "compact" | "core" | "full" };
          const manifest = await this.listTools(params.profile ?? defaultProfile, policy);
          return { jsonrpc: "2.0", id, result: { tools: manifest.tools } };
        }
        if (method === "tools/call") {
          const params = (msg.params ?? {}) as {
            name?: string;
            arguments?: Record<string, unknown>;
          };
          const res = await this.invoke(String(params.name ?? ""), params.arguments ?? {}, {
            ...policy,
            surface: "mcp",
          });
          return {
            jsonrpc: "2.0",
            id,
            result: {
              content: [{ type: "text", text: JSON.stringify(res.payload) }],
              ...(res.isError ? { isError: true } : {}),
            },
          };
        }
        return { jsonrpc: "2.0", id, error: { code: -32601, message: "Method not found" } };
      };

      if (Array.isArray(parsed)) {
        const validItems = parsed.filter(
          (item): item is Record<string, unknown> =>
            Boolean(item) && typeof item === "object" && !Array.isArray(item),
        );

        let canParallelize = true;
        if (policy?.read_only !== true) {
          let needsToolLookup = false;
          for (const item of validItems) {
            const hasId = Object.hasOwn(item, "id") && item.id !== undefined;
            if (!hasId) continue;
            const method = String(item.method ?? "");
            if (method === "ping" || method === "initialize" || method === "tools/list") continue;
            if (method === "tools/call") {
              needsToolLookup = true;
            } else {
              canParallelize = false;
              break;
            }
          }
          if (canParallelize && needsToolLookup) {
            const roTools = await getReadOnlyToolSet();
            for (const item of validItems) {
              const hasId = Object.hasOwn(item, "id") && item.id !== undefined;
              if (!hasId || String(item.method ?? "") !== "tools/call") continue;
              const name = String((item.params as { name?: unknown } | undefined)?.name ?? "");
              if (!roTools.has(name)) {
                canParallelize = false;
                break;
              }
            }
          }
        }

        let replies: Record<string, unknown>[];
        if (canParallelize) {
          const rawReplies = await Promise.all(validItems.map(dispatchOne));
          replies = rawReplies.filter((r): r is Record<string, unknown> => r !== null);
        } else {
          replies = [];
          for (const item of validItems) {
            const r = await dispatchOne(item);
            if (r) replies.push(r);
          }
        }

        if (replies.length === 0) return { status: 202, body: "" };
        return { status: 200, body: JSON.stringify(replies) };
      }

      if (!parsed || typeof parsed !== "object") {
        return {
          status: 400,
          body: JSON.stringify({
            jsonrpc: "2.0",
            id: null,
            error: { code: -32600, message: "Invalid Request" },
          }),
        };
      }

      const reply = await dispatchOne(parsed as Record<string, unknown>);
      if (!reply) return { status: 202, body: "" };
      return { status: 200, body: JSON.stringify(reply) };
    },

    stats() {
      return mirror.stats();
    },
  };
}

/**
 * Dedicated per-workspace Durable Object exposing Workers RPC + Streamable HTTP MCP + Webhooks.
 * Keyed by `workspace_slug` (`env.LEBOP_WORKSPACE.getByName("lebop-playground")`).
 */
export class LebopWorkspaceDO extends DurableObject<LebopEnv> {
  private mirror: LebopSqliteMirror | null = null;
  private runtime: LebopRuntime | null = null;
  private boundWorkspace: string | null = null;

  constructor(ctx: DurableObjectState, env: LebopEnv) {
    super(ctx, env);
  }

  private getRuntime(ws?: string | null): LebopRuntime {
    const resolved = ws || this.boundWorkspace || this.env.LEBOP_DEFAULT_WORKSPACE || "default";
    if (!this.mirror) {
      this.mirror = new LebopSqliteMirror(
        this.ctx.storage.sql as unknown as SqlStorageLike,
        "lebop_",
      );
    }
    if (!this.runtime) {
      this.boundWorkspace = resolved;
      this.runtime = createLebopRuntime(
        this.ctx.storage.sql as unknown as SqlStorageLike,
        this.env,
        {
          workspaceSlug: resolved,
          mirror: this.mirror,
        },
      );
    } else if (ws && ws !== this.boundWorkspace) {
      this.boundWorkspace = resolved;
      this.runtime.setWorkspace?.(resolved);
    }
    return this.runtime;
  }

  // --- Workers RPC methods (called by PlakSessionDO / PlakLineDO at <1ms) ---

  async listTools(profile: "compact" | "core" | "full" = "core", policy?: CallerPolicy) {
    return this.getRuntime().listTools(profile, policy);
  }

  async invoke(op: string, args: Record<string, unknown> = {}, policy?: CallerPolicy) {
    const ws = typeof args.workspace === "string" ? args.workspace : null;
    return this.getRuntime(ws).invoke(op, args, policy);
  }

  claimLease(entityId: string, holderId: string, ttlMs?: number) {
    return this.getRuntime().claimLease(entityId, holderId, ttlMs);
  }

  releaseLease(entityId: string, holderId: string) {
    return this.getRuntime().releaseLease(entityId, holderId);
  }

  drainEvents(sinceSeq?: number, limit?: number) {
    return this.getRuntime().drainEvents(sinceSeq, limit);
  }

  getStats() {
    return this.getRuntime().stats();
  }

  // --- HTTP endpoints (Webhooks, Streamable HTTP MCP, Remote CLI `--remote`, Events/Leases) ---

  async fetch(request: Request): Promise<Response> {
    const url = new URL(request.url);
    const reqWs = request.headers.get("X-Lebop-Workspace") ?? url.searchParams.get("workspace");
    const runtime = this.getRuntime(reqWs);

    if (url.pathname === "/health") {
      return Response.json({
        ok: true,
        service: "lebop-workspace-do",
        workspace: this.boundWorkspace,
        stats: runtime.stats(),
      });
    }

    if (url.pathname === "/webhooks/linear" && request.method === "POST") {
      const rawBody = await request.text();
      const result = await runtime.ingestWebhook(request.headers, rawBody);
      return Response.json(result, { status: result.verified ? 200 : 401 });
    }

    if (url.pathname === "/mcp" && request.method === "OPTIONS") {
      return new Response(null, {
        status: 204,
        headers: {
          Allow: "POST, DELETE, OPTIONS",
          "Access-Control-Allow-Methods": "POST, DELETE, OPTIONS",
          "Access-Control-Allow-Headers":
            "Content-Type, Authorization, Mcp-Session-Id, X-Lebop-Mode, X-Lebop-Profile, X-Lebop-Workspace",
        },
      });
    }

    // Protect `/mcp`, `/rpc`, `/events`, `/leases` with `LEBOP_REMOTE_TOKEN` (fail closed if unset).
    if (!this.env.LEBOP_REMOTE_TOKEN) {
      return Response.json(
        errorPayload("auth_error", "LEBOP_REMOTE_TOKEN is not configured"),
        { status: 401 },
      );
    }
    {
      const auth = request.headers.get("Authorization") ?? "";
      if (!(await timingSafeVerifyBearer(auth, this.env.LEBOP_REMOTE_TOKEN))) {
        return Response.json(errorPayload("auth_error", "invalid remote bearer token"), {
          status: 401,
        });
      }
    }

    if (url.pathname === "/mcp") {
      if (request.method === "GET") {
        // MCP Streamable HTTP 2025-03-26: 405 signals no server-initiated SSE stream on GET.
        return new Response(null, { status: 405, headers: { Allow: "POST, DELETE" } });
      }
      if (request.method === "DELETE") {
        return new Response(null, { status: 204 });
      }
      if (request.method === "POST") {
        const readOnly = request.headers.get("X-Lebop-Mode") === "read_only";
        const profRaw =
          url.searchParams.get("profile") ?? request.headers.get("X-Lebop-Profile") ?? "core";
        const profile = profRaw === "compact" || profRaw === "full" ? profRaw : "core";
        const reqText = await request.text();
        const out = await runtime.handleMcpJsonRpc(reqText, { read_only: readOnly }, profile);
        const sessionId = request.headers.get("Mcp-Session-Id") ?? crypto.randomUUID();
        const headers: Record<string, string> = { "Mcp-Session-Id": sessionId };
        if (out.body.length > 0) headers["Content-Type"] = "application/json";
        return new Response(out.body.length > 0 ? out.body : null, {
          status: out.status,
          headers,
        });
      }
    }

    if (url.pathname === "/rpc" && request.method === "POST") {
      const reqBody = (await request.json()) as {
        op?: string;
        arguments?: Record<string, unknown>;
        read_only?: boolean;
      };
      const res = await runtime.invoke(String(reqBody.op ?? ""), reqBody.arguments ?? {}, {
        read_only: reqBody.read_only === true,
      });
      return Response.json(res.payload, { status: res.isError ? 400 : 200 });
    }

    if (url.pathname === "/events" && request.method === "GET") {
      const since = Number(url.searchParams.get("since") ?? "0") || 0;
      const limit = Math.max(1, Math.min(Number(url.searchParams.get("limit") ?? "50") || 50, 200));
      return Response.json({
        ok: true,
        workspace: this.boundWorkspace,
        events: runtime.drainEvents(since, limit),
        stats: runtime.stats(),
      });
    }

    if (url.pathname === "/leases" && request.method === "POST") {
      const body = (await request.json()) as {
        action?: "claim" | "release";
        entity_id?: string;
        holder_id?: string;
        ttl_ms?: number;
      };
      const entityId = String(body.entity_id ?? "");
      const holderId = String(body.holder_id ?? "");
      if (!entityId || !holderId) {
        return Response.json(
          { ok: false, error: "entity_id and holder_id are required" },
          { status: 400 },
        );
      }
      if (body.action === "release") {
        return Response.json({ ok: true, released: runtime.releaseLease(entityId, holderId) });
      }
      return Response.json({
        ok: true,
        lease: runtime.claimLease(entityId, holderId, body.ttl_ms),
      });
    }

    return Response.json({ error: "not_found" }, { status: 404 });
  }
}

/**
 * Normalize a Linear webhook `Issue` payload into the canonical lebop issue shell
 * (`{ metadata: { ..., _server: {...} }, description }`) so DO SQLite mirror reads
 * have identical structure whether populated via GraphQL or live Linear webhooks.
 */
function normalizeWebhookIssueShell(data: Record<string, unknown>): Record<string, unknown> {
  const stateObj = (data.state && typeof data.state === "object" ? data.state : {}) as Record<
    string,
    unknown
  >;
  const assigneeObj = (
    data.assignee && typeof data.assignee === "object" ? data.assignee : null
  ) as Record<string, unknown> | null;
  const projectObj = (
    data.project && typeof data.project === "object" ? data.project : null
  ) as Record<string, unknown> | null;
  const labelsRaw = Array.isArray(data.labels) ? data.labels : [];
  const labelNames = labelsRaw
    .map((l) => (l && typeof l === "object" ? (l as Record<string, unknown>).name : null))
    .filter((n): n is string => typeof n === "string");

  const identifier = typeof data.identifier === "string" ? data.identifier : "";
  const id = typeof data.id === "string" ? data.id : "";
  const priority = typeof data.priority === "number" ? data.priority : 0;

  return {
    metadata: {
      identifier,
      title: typeof data.title === "string" ? data.title : "",
      state: typeof stateObj.name === "string" ? stateObj.name : "",
      priority,
      estimate: typeof data.estimate === "number" ? data.estimate : null,
      labels: labelNames,
      assignee: assigneeObj
        ? typeof assigneeObj.email === "string"
          ? assigneeObj.email
          : typeof assigneeObj.name === "string"
            ? assigneeObj.name
            : null
        : null,
      due_date: typeof data.dueDate === "string" ? data.dueDate : null,
      project: projectObj && typeof projectObj.name === "string" ? projectObj.name : null,
      milestone: null,
      cycle: null,
      parent: null,
      _server: {
        id,
        identifier,
        url: typeof data.url === "string" ? data.url : "",
        state_id:
          typeof stateObj.id === "string"
            ? stateObj.id
            : typeof data.stateId === "string"
              ? data.stateId
              : "",
        state_name: typeof stateObj.name === "string" ? stateObj.name : "",
        state_type: typeof stateObj.type === "string" ? stateObj.type : "",
        ...(assigneeObj && typeof assigneeObj.name === "string"
          ? { assignee_name: assigneeObj.name }
          : {}),
        priority,
        updated_at: typeof data.updatedAt === "string" ? data.updatedAt : "",
      },
    },
    description: typeof data.description === "string" ? data.description : "",
  };
}

async function sha256Hex(input: string): Promise<string> {
  const digest = await crypto.subtle.digest("SHA-256", textEncoder.encode(input));
  return Array.from(new Uint8Array(digest), (b) => b.toString(16).padStart(2, "0")).join("");
}
