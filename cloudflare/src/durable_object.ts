import { DurableObject } from "cloudflare:workers";
import lebopWasmModule from "../wasm/lebop.wasm";
import {
  type EntityUpsertRow,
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
    workspaceOverride?: string,
  ): Promise<WebhookIngestResult & { suppressed_echo?: boolean }>;
  handleMcpJsonRpc(
    bodyText: string,
    policy?: CallerPolicy,
    defaultProfile?: "compact" | "core" | "full",
    requestHeaders?: Headers,
  ): Promise<{ status: number; body: string; protocolEra?: "legacy" | "modern_2026" }>;
  stats(): { entities: number; active_leases: number; events: number; pending_reviews: number };
  wasmInstantiations?(): number;
}

// --- Module-scope singletons & caches (shared across all DOs in the isolate) ---

const FALLBACK_SERVER_VERSION = "0.2.2";
const MCP_MODERN_PROTOCOL_VERSION = "2026-07-28";
const MCP_LEGACY_DEFAULT_VERSION = "2025-11-25";
const MCP_SUPPORTED_MODERN_VERSIONS = [MCP_MODERN_PROTOCOL_VERSION] as const;
const MCP_SUPPORTED_LEGACY_VERSIONS = [
  "2025-11-25",
  "2025-06-18",
  "2025-03-26",
  "2024-11-05",
] as const;
const MCP_SUPPORTED_ALL_VERSIONS = [
  ...MCP_SUPPORTED_MODERN_VERSIONS,
  ...MCP_SUPPORTED_LEGACY_VERSIONS,
] as const;
const MCP_DISCOVERY_TTL_MS = 3_600_000;
const MCP_SERVER_INSTRUCTIONS =
  "Linear control plane for agents. Start with explore_linear_workspace or list_issues; use compact profile meta-tools (lebop_catalog, lebop_schema, lebop_call) for progressive discovery.";
const MCP_MODERN_INIT_REJECT_MSG = `Method not found: initialize is not used in MCP ${MCP_MODERN_PROTOCOL_VERSION}; supported versions: ${MCP_SUPPORTED_ALL_VERSIONS.join(", ")}`;
const MCP_BATCH_MODERN_ERR = `Invalid Request: batch requests are not supported in MCP ${MCP_MODERN_PROTOCOL_VERSION}`;
const MCP_CORS_ALLOW_HEADERS =
  "Content-Type, Authorization, MCP-Protocol-Version, Mcp-Method, Mcp-Name, Mcp-Session-Id, X-Lebop-Mode, X-Lebop-Profile, X-Lebop-Workspace";

const BASE64_SENTINEL_PREFIX = "=?base64?";
const BASE64_SENTINEL_SUFFIX = "?=";
const BASE64_RE = /^[A-Za-z0-9+/]*={0,2}$/;
const VISIBLE_ASCII_RE = /^[\x21-\x7e]+$/;
const JSON_CONTENT_TYPE_RE = /^application\/([a-z0-9.+-]+\+)?json\b/i;

const DEFAULT_CONTENT_MAX_BYTES = 65_536;
const METADATA_CACHE_TTL_MS = 300_000;
const RATE_LIMIT_WRITE_INTERVAL_MS = 30_000;
const MAX_RATE_LIMIT_DELAY_MS = 60_000;
const DEFAULT_429_COOLDOWN_MS = 5_000;
const MAX_REQUEST_BODY_BYTES = 4 * 1024 * 1024; // 4 MiB
const MAX_MCP_BATCH = 20;
const MAX_MCP_BATCH_CONCURRENCY = 4;
const SAFE_ISSUE_IDENT_RE = /^[A-Za-z0-9_]+-\d+$/;

const textEncoder = new TextEncoder();
const textDecoder = new TextDecoder();
const utf8FatalDecoder = new TextDecoder("utf-8", { fatal: true });

const MAX_WASM_MEMORY_BYTES = 32 * 1024 * 1024;

interface OpRegistry {
  toolToOp: Map<string, string>;
  readOnlyOps: Set<string>;
  localOnlyOps: Set<string>;
}

const manifestCache = new Map<string, Record<string, unknown>>();
let cachedServerVersion: string | null = null;
let cachedOpRegistry: OpRegistry | null = null;

let cachedWsSecretsRaw: string | null = null;
let cachedWsSecretsMap: Record<string, WorkspaceCredentialEntry> | null = null;

let cachedExpectedAuthRaw: string | null = null;
let cachedExpectedAuthDigest: Promise<Uint8Array> | null = null;

function createHostManager(): {
  getHost: () => Promise<LebopWasmHost>;
  resetHost: () => void;
  getInstantiationCount: () => number;
} {
  let hostPromise: Promise<LebopWasmHost> | null = null;
  let instantiationCount = 0;
  const resetHost = () => {
    hostPromise = null;
  };
  const getHost = async (): Promise<LebopWasmHost> => {
    while (hostPromise) {
      const prev = hostPromise;
      try {
        const existing = await prev;
        if (!existing.isPoisoned() && existing.memoryBytes() <= MAX_WASM_MEMORY_BYTES) {
          return existing;
        }
      } catch {
        // Re-instantiate below if this promise is still current.
      }
      if (hostPromise === prev) {
        hostPromise = null;
      }
    }
    instantiationCount += 1;
    const created = LebopWasmHost.instantiate(lebopWasmModule).catch((err) => {
      if (hostPromise === created) {
        hostPromise = null;
      }
      throw err;
    });
    hostPromise = created;
    return created;
  };
  return { getHost, resetHost, getInstantiationCount: () => instantiationCount };
}

async function loadCachedManifest(
  profile: "compact" | "core" | "full",
  getHost: () => Promise<LebopWasmHost>,
): Promise<Record<string, unknown>> {
  let cached = manifestCache.get(profile);
  if (!cached) {
    const host = await getHost();
    cached = host.manifest(profile);
    manifestCache.set(profile, cached);
  }
  return cached;
}

async function getServerVersion(getHost: () => Promise<LebopWasmHost>): Promise<string> {
  if (cachedServerVersion) return cachedServerVersion;
  for (const existing of manifestCache.values()) {
    if (typeof existing.version === "string" && existing.version.length > 0) {
      cachedServerVersion = existing.version;
      return cachedServerVersion;
    }
  }
  const manifest = await loadCachedManifest("compact", getHost);
  cachedServerVersion =
    typeof manifest.version === "string" && manifest.version.length > 0
      ? manifest.version
      : FALLBACK_SERVER_VERSION;
  return cachedServerVersion;
}

async function getOpRegistry(getHost: () => Promise<LebopWasmHost>): Promise<OpRegistry> {
  if (cachedOpRegistry) return cachedOpRegistry;
  const full = await loadCachedManifest("full", getHost);
  const toolToOp = new Map<string, string>();
  const rawAliases = full.op_aliases;
  if (isPlainObject(rawAliases)) {
    for (const [alias, canonical] of Object.entries(rawAliases)) {
      if (typeof canonical === "string" && canonical.length > 0) {
        toolToOp.set(alias, canonical);
      }
    }
  }

  const readOnlyOps = new Set<string>(["meta.catalog", "meta.schema"]);
  const localOnlyOps = new Set<string>(["meta.catalog", "meta.schema"]);
  const tools = Array.isArray(full.tools) ? full.tools : [];
  for (const t of tools) {
    const rec = t as {
      name?: string;
      annotations?: { readOnlyHint?: boolean; openWorldHint?: boolean };
    };
    if (!rec.name) continue;
    const canonical = toolToOp.get(rec.name) ?? rec.name;
    if (
      canonical !== "meta.call" &&
      rec.name !== "lebop_call" &&
      rec.annotations?.readOnlyHint === true
    ) {
      readOnlyOps.add(canonical);
    }
    if (rec.annotations?.openWorldHint === false) {
      localOnlyOps.add(canonical);
    }
  }

  cachedOpRegistry = { toolToOp, readOnlyOps, localOnlyOps };
  return cachedOpRegistry;
}

function resolveCanonicalOp(name: string, toolToOp: Map<string, string>): string {
  return toolToOp.get(name) ?? name;
}

export function parseWorkspaceSecrets(
  raw: string,
): Record<string, WorkspaceCredentialEntry> | null {
  if (raw === cachedWsSecretsRaw) return cachedWsSecretsMap;
  cachedWsSecretsRaw = raw;
  try {
    cachedWsSecretsMap = JSON.parse(raw) as Record<string, WorkspaceCredentialEntry>;
  } catch {
    cachedWsSecretsMap = null;
  }
  return cachedWsSecretsMap;
}

const VALID_WORKSPACE_SLUG_RE = /^[a-zA-Z0-9_-]{1,64}$/;

/** Fail-closed workspace allowlist checked at the stateless Worker edge before `idFromName()`. */
export function isAllowedWorkspace(env: LebopEnv, slug: string): boolean {
  if (!VALID_WORKSPACE_SLUG_RE.test(slug)) return false;
  const def = env.LEBOP_DEFAULT_WORKSPACE || "default";
  if (slug === def) return true;
  if (env.LINEAR_WORKSPACE_SECRETS_JSON) {
    const map = parseWorkspaceSecrets(env.LINEAR_WORKSPACE_SECRETS_JSON);
    if (map && Object.hasOwn(map, slug)) return true;
  }
  return false;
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

export async function timingSafeVerifyBearer(authHeader: string, token: string): Promise<boolean> {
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

// --- Domain metadata cache & invalidation maps (strictly keyed by canonical Zig `op_name`) ---

const CACHEABLE_METADATA_OPS: Record<string, string> = {
  "teams.list": "teams",
  "teams.get": "teams",
  "teams.workflow_states": "workflow_states",
  "projects.list": "projects",
  "projects.get": "projects",
  "labels.list": "labels",
  "documents.get": "documents",
};

const MUTATION_CACHE_INVALIDATIONS: Record<string, string[]> = {
  "projects.create": ["projects", "teams"],
  "projects.update": ["projects", "teams"],
  "projects.delete": ["projects", "teams"],
  "labels.create": ["labels", "teams"],
  "labels.update": ["labels", "teams"],
  "labels.delete": ["labels", "teams"],
  "documents.create": ["documents"],
  "documents.update": ["documents"],
  "documents.delete": ["documents"],
  "publish.apply": ["projects", "labels", "documents", "workflow_states", "teams"],
  "plan.apply": ["projects", "labels", "documents", "teams"],
};

const WEBHOOK_CACHE_INVALIDATIONS: Record<string, string[]> = {
  project: ["projects", "teams"],
  project_update: ["projects"],
  issue_label: ["labels", "teams"],
  document: ["documents"],
};

// --- Shared pure helpers ---

function isPlainObject(v: unknown): v is Record<string, unknown> {
  return v !== null && typeof v === "object" && !Array.isArray(v);
}

export function errorPayload(
  code: string,
  message: string,
  hint?: string,
): Record<string, unknown> {
  return {
    schema_version: 2,
    ok: false,
    error: hint ? { code, message, hint } : { code, message },
  };
}

export function authErrorResponse(message: string): Response {
  return Response.json(errorPayload("auth_error", message), {
    status: 401,
    headers: { "WWW-Authenticate": "Bearer" },
  });
}

function bodyTooLargeResponse(): Response {
  return Response.json(errorPayload("validation_error", "request body exceeds 4 MiB limit"), {
    status: 413,
  });
}

export function mcpOptionsResponse(): Response {
  return new Response(null, {
    status: 204,
    headers: {
      Allow: "POST, DELETE, OPTIONS",
      "Access-Control-Allow-Methods": "POST, DELETE, OPTIONS",
      "Access-Control-Allow-Headers": MCP_CORS_ALLOW_HEADERS,
    },
  });
}

type McpProtocolEra = "legacy" | "modern_2026";
type McpJsonRpcResponse = { status: number; body: string; protocolEra?: McpProtocolEra };

function jsonRpcErrorObj(
  id: unknown,
  code: number,
  message: string,
  data?: Record<string, unknown>,
): Record<string, unknown> {
  return { jsonrpc: "2.0", id, error: data ? { code, message, data } : { code, message } };
}

function jsonRpcErrorResponse(
  status: number,
  id: unknown,
  code: number,
  message: string,
  protocolEra: McpProtocolEra,
  data?: Record<string, unknown>,
): McpJsonRpcResponse {
  return { status, body: JSON.stringify(jsonRpcErrorObj(id, code, message, data)), protocolEra };
}

function isSupportedModernVersion(v: string): boolean {
  return (MCP_SUPPORTED_MODERN_VERSIONS as readonly string[]).includes(v);
}

function isSupportedLegacyVersion(v: string): boolean {
  return (MCP_SUPPORTED_LEGACY_VERSIONS as readonly string[]).includes(v);
}

function isSupportedAllVersion(v: string): boolean {
  return (MCP_SUPPORTED_ALL_VERSIONS as readonly string[]).includes(v);
}

export function decodeMcpHeaderValue(raw: string): { ok: true; value: string } | { ok: false } {
  for (let i = 0; i < raw.length; i++) {
    const code = raw.charCodeAt(i);
    if (code < 0x20 || code >= 0x7f) return { ok: false };
  }
  if (raw.startsWith(" ") || raw.endsWith(" ")) return { ok: false };
  if (
    raw.length >= BASE64_SENTINEL_PREFIX.length + BASE64_SENTINEL_SUFFIX.length &&
    raw.startsWith(BASE64_SENTINEL_PREFIX) &&
    raw.endsWith(BASE64_SENTINEL_SUFFIX)
  ) {
    const inner = raw.slice(BASE64_SENTINEL_PREFIX.length, -BASE64_SENTINEL_SUFFIX.length);
    if (inner.length === 0 || inner.length % 4 !== 0 || !BASE64_RE.test(inner)) {
      return { ok: false };
    }
    try {
      const binary = atob(inner);
      if (btoa(binary) !== inner) return { ok: false };
      const bytes = new Uint8Array(binary.length);
      for (let i = 0; i < binary.length; i++) bytes[i] = binary.charCodeAt(i);
      return { ok: true, value: utf8FatalDecoder.decode(bytes) };
    } catch {
      return { ok: false };
    }
  }
  return { ok: true, value: raw };
}

function unsupportedVersionResponse(id: unknown, requested: string): McpJsonRpcResponse {
  return jsonRpcErrorResponse(400, id, -32022, "Unsupported protocol version", "modern_2026", {
    requested,
    supported: [...MCP_SUPPORTED_ALL_VERSIONS],
  });
}

function headerMismatchResponse(id: unknown, message: string): McpJsonRpcResponse {
  return jsonRpcErrorResponse(400, id, -32020, `Header mismatch: ${message}`, "modern_2026");
}

function extractMetaProtocolVersion(
  msg: Record<string, unknown>,
): { ok: true; version: string | null } | { ok: false } {
  if (!isPlainObject(msg.params)) return { ok: true, version: null };
  const meta = msg.params._meta;
  if (!isPlainObject(meta) || !Object.hasOwn(meta, "io.modelcontextprotocol/protocolVersion")) {
    return { ok: true, version: null };
  }
  const raw = meta["io.modelcontextprotocol/protocolVersion"];
  return typeof raw === "string" ? { ok: true, version: raw } : { ok: false };
}

function extractMcpTargetName(method: string, params: unknown): string | null {
  if (!isPlainObject(params)) return null;
  const raw = method === "resources/read" ? params.uri : params.name;
  return typeof raw === "string" && raw.length > 0 ? raw : null;
}

function validateMethodField(msg: Record<string, unknown>): string | null {
  if (!Object.hasOwn(msg, "method") || msg.method === undefined) return "Missing method";
  return typeof msg.method === "string" ? null : "Invalid method";
}

function resolveProtocolVersions(
  id: unknown,
  msg: Record<string, unknown>,
  headerProto: string | null,
): { ok: true; metaProto: string | null } | { ok: false; response: McpJsonRpcResponse } {
  const metaRes = extractMetaProtocolVersion(msg);
  if (!metaRes.ok) {
    return {
      ok: false,
      response: jsonRpcErrorResponse(
        400,
        id,
        -32602,
        "Invalid params: _meta['io.modelcontextprotocol/protocolVersion'] must be a string",
        "modern_2026",
      ),
    };
  }
  const metaProto = metaRes.version;
  if (headerProto !== null && metaProto !== null && headerProto !== metaProto) {
    return {
      ok: false,
      response: headerMismatchResponse(
        id,
        `MCP-Protocol-Version header '${headerProto}' does not match body _meta '${metaProto}'`,
      ),
    };
  }
  if (headerProto !== null && !isSupportedAllVersion(headerProto)) {
    return { ok: false, response: unsupportedVersionResponse(id, headerProto) };
  }
  if (metaProto !== null && !isSupportedModernVersion(metaProto)) {
    return { ok: false, response: unsupportedVersionResponse(id, metaProto) };
  }
  return { ok: true, metaProto };
}

function validateMcpHeaders(opts: {
  errId: unknown;
  method: string;
  params: unknown;
  headerProto: string | null;
  headerMethod: string | null;
  headerName: string | null;
  requireModernHeaders: boolean;
  isNotification: boolean;
}): McpJsonRpcResponse | null {
  const { errId, method, params, headerProto, headerMethod, headerName, requireModernHeaders, isNotification } =
    opts;
  if (requireModernHeaders) {
    if (headerProto === null) {
      return headerMismatchResponse(errId, "missing required MCP-Protocol-Version header");
    }
    if (headerMethod === null) {
      return headerMismatchResponse(errId, "missing required Mcp-Method header");
    }
  }
  if (headerMethod !== null) {
    const decodedMethod = decodeMcpHeaderValue(headerMethod);
    if (!decodedMethod.ok) {
      return headerMismatchResponse(errId, "invalid Mcp-Method header encoding");
    }
    if (decodedMethod.value !== method) {
      return headerMismatchResponse(
        errId,
        `Mcp-Method header '${decodedMethod.value}' does not match body method '${method}'`,
      );
    }
  }

  const hasTargetMethod =
    !isNotification &&
    (method === "tools/call" || method === "prompts/get" || method === "resources/read");
  if (!hasTargetMethod) {
    if (headerName === null) return null;
    const decoded = decodeMcpHeaderValue(headerName);
    if (!decoded.ok) return headerMismatchResponse(errId, "invalid Mcp-Name header encoding");
    return headerMismatchResponse(
      errId,
      `Mcp-Name header '${decoded.value}' is not valid for method '${method}'`,
    );
  }

  const bodyTarget = extractMcpTargetName(method, params);
  if (headerName === null) {
    return requireModernHeaders && bodyTarget !== null
      ? headerMismatchResponse(errId, "missing required Mcp-Name header")
      : null;
  }
  const decoded = decodeMcpHeaderValue(headerName);
  if (!decoded.ok) return headerMismatchResponse(errId, "invalid Mcp-Name header encoding");
  if (bodyTarget === null) {
    return headerMismatchResponse(
      errId,
      `Mcp-Name header '${decoded.value}' provided without matching body value`,
    );
  }
  if (decoded.value !== bodyTarget) {
    return headerMismatchResponse(
      errId,
      `Mcp-Name header '${decoded.value}' does not match body value '${bodyTarget}'`,
    );
  }
  return null;
}

function isSafeIssueIdentifier(s: string): boolean {
  return s.length > 0 && s.length <= 64 && SAFE_ISSUE_IDENT_RE.test(s);
}

function toMirrorIssueRow(
  issueObj: Record<string, unknown> | undefined,
): EntityUpsertRow | null {
  const srv = (issueObj?.metadata as { _server?: Record<string, unknown> } | undefined)?._server;
  if (!srv || typeof srv.id !== "string" || srv.id.length === 0) return null;
  const ident = typeof srv.identifier === "string" ? srv.identifier : null;
  const teamKey = ident?.includes("-") ? ident.split("-")[0] : null;
  return {
    kind: "issue",
    id: srv.id,
    identifier: ident,
    team_key: teamKey,
    updated_at: typeof srv.updated_at === "string" ? srv.updated_at : null,
    json_payload: JSON.stringify(issueObj),
  };
}

function upsertMirrorIssue(
  mirror: LebopSqliteMirror,
  issueObj: Record<string, unknown> | undefined,
  nowMs?: number,
): void {
  const row = toMirrorIssueRow(issueObj);
  if (!row) return;
  if (nowMs !== undefined) row.nowMs = nowMs;
  mirror.upsertEntity(row);
}

function isContentTruncated(obj: Record<string, unknown>): boolean {
  const content = obj.content as { description_truncated?: unknown } | undefined;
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

function applyMirrorIssueContent(
  cached: Record<string, unknown>,
  fullContent: boolean,
  maxBytes?: number,
): { issue: Record<string, unknown>; content: Record<string, unknown> } {
  const descRaw = typeof cached.description === "string" ? cached.description : "";
  const applied = applyContentPolicy(descRaw, fullContent, maxBytes);
  const content = buildContentMeta(applied);
  return { issue: { ...cached, description: applied.value, content }, content };
}

/** Project a cached issue shell into the compact tabular row matching Zig `writeProjectedIssueRow`. */
function projectMirrorIssue(
  cached: Record<string, unknown>,
  fieldsCsv: string | undefined,
  fullContent: boolean,
  maxBytes?: number,
): Record<string, unknown> {
  const meta = isPlainObject(cached.metadata) ? cached.metadata : {};
  const srv = isPlainObject(meta._server) ? meta._server : {};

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
    if (UUID_RE.test(s) || isSafeIssueIdentifier(s)) {
      return UUID_RE.test(s) ? s : s.toUpperCase();
    }
    s = `/${s}`;
  }
  const trimmed = s.replace(/\/+$/, "");
  if (!trimmed.startsWith("/issues/")) return null;
  const candidate = trimmed.slice("/issues/".length);
  if (!candidate || candidate.includes("/")) return null;
  if (UUID_RE.test(candidate)) return candidate;
  if (isSafeIssueIdentifier(candidate)) return candidate.toUpperCase();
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

// --- Cross-request DO rate-limit governor helpers (persisted in `lebop_rate_limits`) ---

interface WorkspaceRateLimitState {
  requests_remaining: number | null;
  requests_reset_ms: number | null;
  complexity_remaining: number | null;
  complexity_reset_ms: number | null;
  cooldown_until_ms: number;
  writtenAt: number;
  lastWrittenRemaining: number | null;
  lastWrittenCooldownUntil: number;
}

function readFiniteNumber(v: unknown): number | null {
  return typeof v === "number" && Number.isFinite(v) ? v : null;
}

function parseGovernorState(
  raw: Record<string, unknown> | null,
  updatedAt: number,
): WorkspaceRateLimitState {
  if (!raw) {
    return {
      requests_remaining: null,
      requests_reset_ms: null,
      complexity_remaining: null,
      complexity_reset_ms: null,
      cooldown_until_ms: 0,
      writtenAt: 0,
      lastWrittenRemaining: null,
      lastWrittenCooldownUntil: 0,
    };
  }
  const rl = isPlainObject(raw.rate_limit) ? raw.rate_limit : null;
  const reqWin = rl && isPlainObject(rl.requests) ? rl.requests : null;
  const cmpWin = rl && isPlainObject(rl.complexity) ? rl.complexity : null;
  const requestsRemaining =
    readFiniteNumber(raw.requests_remaining) ?? readFiniteNumber(reqWin?.remaining);
  const cooldownUntilMs = Math.max(0, readFiniteNumber(raw.cooldown_until_ms) ?? 0);
  return {
    requests_remaining: requestsRemaining,
    requests_reset_ms:
      readFiniteNumber(raw.requests_reset_ms) ?? readFiniteNumber(reqWin?.reset_epoch_ms),
    complexity_remaining:
      readFiniteNumber(raw.complexity_remaining) ?? readFiniteNumber(cmpWin?.remaining),
    complexity_reset_ms:
      readFiniteNumber(raw.complexity_reset_ms) ?? readFiniteNumber(cmpWin?.reset_epoch_ms),
    cooldown_until_ms: cooldownUntilMs,
    writtenAt: updatedAt,
    lastWrittenRemaining: requestsRemaining,
    lastWrittenCooldownUntil: cooldownUntilMs,
  };
}

function updateGovernorFromMeta(gov: WorkspaceRateLimitState, meta: unknown): void {
  if (!isPlainObject(meta) || !isPlainObject(meta.rate_limit)) return;
  const rl = meta.rate_limit;
  if (isPlainObject(rl.requests)) {
    const rem = readFiniteNumber(rl.requests.remaining);
    const rst = readFiniteNumber(rl.requests.reset_epoch_ms);
    if (rem !== null) gov.requests_remaining = rem;
    if (rst !== null) gov.requests_reset_ms = rst;
  }
  if (isPlainObject(rl.complexity)) {
    const rem = readFiniteNumber(rl.complexity.remaining);
    const rst = readFiniteNumber(rl.complexity.reset_epoch_ms);
    if (rem !== null) gov.complexity_remaining = rem;
    if (rst !== null) gov.complexity_reset_ms = rst;
  }
}

function computePreFlightDelayMs(gov: WorkspaceRateLimitState, nowMs: number): number {
  let waitMs =
    gov.cooldown_until_ms > nowMs
      ? Math.min(gov.cooldown_until_ms - nowMs, MAX_RATE_LIMIT_DELAY_MS)
      : 0;
  for (const [rem, rst] of [
    [gov.requests_remaining, gov.requests_reset_ms],
    [gov.complexity_remaining, gov.complexity_reset_ms],
  ] as const) {
    if (rem !== null && rem <= 1 && rst !== null && rst > nowMs) {
      const diff = rst - nowMs;
      if (diff <= MAX_RATE_LIMIT_DELAY_MS) waitMs = Math.max(waitMs, diff);
    }
  }
  return Math.max(0, Math.min(Math.floor(waitMs), MAX_RATE_LIMIT_DELAY_MS));
}

function serializeGovernorState(
  gov: WorkspaceRateLimitState,
  meta?: unknown,
): Record<string, unknown> {
  return {
    ...(isPlainObject(meta) ? meta : {}),
    requests_remaining: gov.requests_remaining,
    requests_reset_ms: gov.requests_reset_ms,
    complexity_remaining: gov.complexity_remaining,
    complexity_reset_ms: gov.complexity_reset_ms,
    cooldown_until_ms: gov.cooldown_until_ms,
  };
}

async function mapWithConcurrency<T, R>(
  items: T[],
  limit: number,
  fn: (item: T, index: number) => Promise<R>,
): Promise<R[]> {
  const results = new Array<R>(items.length);
  let nextIndex = 0;
  const workerCount = Math.min(Math.max(1, limit), items.length);
  const workers = Array.from({ length: workerCount }, async () => {
    while (true) {
      const idx = nextIndex++;
      if (idx >= items.length) return;
      results[idx] = await fn(items[idx]!, idx);
    }
  });
  await Promise.all(workers);
  return results;
}

export async function readBoundedText(
  request: Request,
  maxBytes = MAX_REQUEST_BODY_BYTES,
): Promise<{ ok: true; text: string } | { ok: false; status: 413 }> {
  const clHeader = request.headers.get("Content-Length");
  if (clHeader !== null) {
    const cl = Number(clHeader);
    if (Number.isFinite(cl) && cl > maxBytes) {
      return { ok: false, status: 413 };
    }
  }
  if (!request.body) {
    return { ok: true, text: "" };
  }
  const reader = request.body.getReader();
  const chunks: Uint8Array[] = [];
  let total = 0;
  try {
    while (true) {
      const { done, value } = await reader.read();
      if (done) break;
      if (!value) continue;
      total += value.byteLength;
      if (total > maxBytes) {
        await reader.cancel().catch(() => {});
        return { ok: false, status: 413 };
      }
      chunks.push(value);
    }
  } finally {
    reader.releaseLock();
  }
  if (chunks.length === 0) return { ok: true, text: "" };
  if (chunks.length === 1) {
    return { ok: true, text: textDecoder.decode(chunks[0]) };
  }
  const merged = new Uint8Array(total);
  let offset = 0;
  for (const chunk of chunks) {
    merged.set(chunk, offset);
    offset += chunk.byteLength;
  }
  return { ok: true, text: textDecoder.decode(merged) };
}

async function readBoundedJsonObject(
  request: Request,
): Promise<{ ok: true; obj: Record<string, unknown> } | { ok: false; response: Response }> {
  const bodyRes = await readBoundedText(request);
  if (!bodyRes.ok) return { ok: false, response: bodyTooLargeResponse() };
  let parsed: unknown;
  try {
    parsed = JSON.parse(bodyRes.text);
  } catch {
    return {
      ok: false,
      response: Response.json(errorPayload("validation_error", "invalid JSON request body"), {
        status: 400,
      }),
    };
  }
  if (!isPlainObject(parsed)) {
    return {
      ok: false,
      response: Response.json(
        errorPayload("validation_error", "request body must be a JSON object"),
        { status: 400 },
      ),
    };
  }
  return { ok: true, obj: parsed };
}

function isOpAllowed(
  opName: string,
  allowedOps: string[],
  toolToOp: Map<string, string> | null,
): boolean {
  const canonical = toolToOp ? resolveCanonicalOp(opName, toolToOp) : opName;
  return allowedOps.some(
    (entry) => entry === opName || (toolToOp ? resolveCanonicalOp(entry, toolToOp) === canonical : false),
  );
}

/**
 * Composable DO-compatible runtime (`createLebopRuntime`).
 * Can either power a dedicated `LebopWorkspaceDO` (recommended for multi-session setups)
 * or be mounted directly inside a single-tenant personal DO via `tablePrefix`.
 */
export function createLebopRuntime(
  sql: SqlStorageLike,
  env: LebopEnv,
  opts: {
    workspaceSlug?: string;
    tablePrefix?: string;
    mirror?: LebopSqliteMirror;
    transactionSync?: <T>(fn: () => T) => T;
    fetchImpl?: typeof fetch;
    sleepImpl?: (ms: number) => Promise<void>;
    nowImpl?: () => number;
  } = {},
): LebopRuntime {
  const mirror = opts.mirror ?? new LebopSqliteMirror(sql, opts.tablePrefix ?? "lebop_");
  const { getHost, resetHost, getInstantiationCount } = createHostManager();
  let workspace = opts.workspaceSlug ?? env.LEBOP_DEFAULT_WORKSPACE ?? "default";
  const rateLimitGovernors = new Map<string, WorkspaceRateLimitState>();
  const nowImpl = opts.nowImpl ?? (() => Date.now());
  const sleepImpl =
    opts.sleepImpl ?? ((ms: number) => new Promise<void>((r) => setTimeout(r, ms)));
  const runInTransaction = <T>(fn: () => T): T =>
    opts.transactionSync ? opts.transactionSync(fn) : fn();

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

  const getGovernorState = (ws: string): WorkspaceRateLimitState => {
    let gov = rateLimitGovernors.get(ws);
    if (!gov) {
      const persisted = mirror.getRateLimit(ws);
      gov = parseGovernorState(persisted?.state ?? null, persisted?.updated_at ?? 0);
      rateLimitGovernors.set(ws, gov);
    }
    return gov;
  };

  const persistRateLimit = (
    ws: string,
    gov: WorkspaceRateLimitState,
    meta: unknown,
    now: number,
    force = false,
  ): void => {
    const remaining = gov.requests_remaining;
    const shouldWrite =
      force ||
      gov.writtenAt === 0 ||
      now - gov.writtenAt >= RATE_LIMIT_WRITE_INTERVAL_MS ||
      (remaining !== null && remaining <= 100) ||
      (gov.complexity_remaining !== null && gov.complexity_remaining <= 100) ||
      gov.cooldown_until_ms !== gov.lastWrittenCooldownUntil ||
      (remaining !== null &&
        gov.lastWrittenRemaining !== null &&
        Math.abs(gov.lastWrittenRemaining - remaining) >= 50);
    if (!shouldWrite) return;
    gov.writtenAt = now;
    gov.lastWrittenRemaining = remaining;
    gov.lastWrittenCooldownUntil = gov.cooldown_until_ms;
    mirror.recordRateLimit(ws, serializeGovernorState(gov, meta), now);
  };

  const recordCooldown = (ws: string, delayMs: number, now: number): void => {
    const bounded = Math.max(0, Math.min(Math.floor(delayMs), MAX_RATE_LIMIT_DELAY_MS));
    if (bounded <= 0) return;
    const gov = getGovernorState(ws);
    const until = now + bounded;
    if (until > gov.cooldown_until_ms) {
      gov.cooldown_until_ms = until;
      persistRateLimit(ws, gov, undefined, now, true);
    }
  };

  const enforceAllowlist = (
    op: string,
    args: Record<string, unknown>,
    toolToOp: Map<string, string>,
    policy?: CallerPolicy,
  ): SessionRunResult | null => {
    if (!policy?.allowed_ops || policy.allowed_ops.length === 0) return null;
    const effectiveOp =
      resolveCanonicalOp(op, toolToOp) === "meta.call" && typeof args.op === "string"
        ? args.op
        : op;
    if (!isOpAllowed(effectiveOp, policy.allowed_ops, toolToOp)) {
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

  const recordFp = async (entityId: string, key: string, ttlMs: number, now: number) => {
    mirror.recordMutationFingerprint(entityId, await sha256Hex(key), ttlMs, now);
  };

  const upsertMirrorIssueRows = (items: unknown[], skipTruncated: boolean, now: number): void => {
    const rows: EntityUpsertRow[] = [];
    for (const raw of items) {
      if (!isPlainObject(raw) || (skipTruncated && isContentTruncated(raw))) continue;
      const row = toMirrorIssueRow(raw);
      if (row) rows.push(row);
    }
    if (rows.length > 0) {
      runInTransaction(() => mirror.upsertEntities(rows, now));
    }
  };

  return {
    setWorkspace(workspaceSlug: string) {
      if (workspaceSlug) workspace = workspaceSlug;
    },

    wasmInstantiations() {
      return getInstantiationCount();
    },

    async listTools(profile = "core", policy) {
      const manifest = await loadCachedManifest(profile, getHost);
      if (!policy?.read_only && !policy?.allowed_ops) return manifest;
      const opReg = policy.allowed_ops ? await getOpRegistry(getHost) : null;
      const tools = Array.isArray(manifest.tools) ? manifest.tools : [];
      const filtered = tools.filter((t) => {
        const rec = t as { name?: string; annotations?: { readOnlyHint?: boolean } };
        if (policy.read_only && rec.annotations?.readOnlyHint !== true) return false;
        if (
          policy.allowed_ops &&
          rec.name &&
          !isOpAllowed(rec.name, policy.allowed_ops, opReg?.toolToOp ?? null)
        ) {
          return false;
        }
        return true;
      });
      return { ...manifest, tools: filtered };
    },

    async invoke(rawOp, rawArgs = {}, policy) {
      const opRegistry = await getOpRegistry(getHost);
      const blocked = enforceAllowlist(rawOp, rawArgs, opRegistry.toolToOp, policy);
      if (blocked) return blocked;

      // Unwrap valid `lebop_call` / `meta.call` calls so `--profile compact` gets full DO SQLite mirror,
      // metadata TTL caching, `publish.review`/`publish.apply` persistence, UUID pre-resolution,
      // mirror invalidation, and self-echo fingerprinting parity.
      let op = rawOp;
      let canonicalOp = resolveCanonicalOp(rawOp, opRegistry.toolToOp);
      let args: Record<string, unknown> = rawArgs;
      if (canonicalOp === "meta.call") {
        const outerKeysValid = Object.keys(rawArgs).every(
          (k) => k === "op" || k === "arguments" || k === "workspace",
        );
        const innerOp = rawArgs.op;
        const innerArgs = rawArgs.arguments;
        const innerArgsValid = innerArgs === undefined || isPlainObject(innerArgs);
        const innerCanonical =
          typeof innerOp === "string" && innerOp.length > 0
            ? resolveCanonicalOp(innerOp, opRegistry.toolToOp)
            : "";
        if (
          outerKeysValid &&
          typeof innerOp === "string" &&
          innerOp.length > 0 &&
          innerCanonical !== "meta.call" &&
          innerArgsValid
        ) {
          op = innerOp;
          canonicalOp = innerCanonical;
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
        canonicalOp === "issues.get" &&
        !args.include_comments &&
        !args.include_relations
      ) {
        if (
          typeof args.identifier === "string" &&
          args.identifier.length > 0 &&
          args.identifiers === undefined
        ) {
          const cached = mirror.getIssue(args.identifier);
          if (cached && (!fullContent || !isContentTruncated(cached))) {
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
            const applied = applyMirrorIssueContent(cached, fullContent, maxBytes);
            return {
              isError: false,
              payload: { schema_version: 2, source: "do_sqlite_mirror", ...applied },
            };
          }
        } else if (
          args.identifier === undefined &&
          Array.isArray(args.identifiers) &&
          args.identifiers.length > 0 &&
          args.identifiers.length <= 50
        ) {
          const reqIds = args.identifiers.filter(
            (id): id is string => typeof id === "string" && id.length > 0,
          );
          if (reqIds.length === args.identifiers.length) {
            const batchMap = mirror.getIssuesBatch(reqIds);
            const allHit = reqIds.every((id) => {
              const hit = batchMap.get(id);
              return hit !== undefined && (!fullContent || !isContentTruncated(hit));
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

      // 2. Hot DO SQLite mirror path for `workspace.fetch` on `/issues/<id>` or bare `TEAM-NN`.
      if (
        !fresh &&
        sameWorkspace &&
        canonicalOp === "workspace.fetch" &&
        typeof args.path === "string"
      ) {
        const issueId = normalizeIssueFetchPath(args.path);
        if (issueId) {
          const cached = mirror.getIssue(issueId);
          if (cached && (!fullContent || !isContentTruncated(cached))) {
            const meta = isPlainObject(cached.metadata) ? cached.metadata : {};
            const ident =
              typeof meta.identifier === "string" && meta.identifier.length > 0
                ? meta.identifier
                : issueId;
            const applied = applyMirrorIssueContent(cached, fullContent, maxBytes);
            return {
              isError: false,
              payload: {
                schema_version: 2,
                source: "do_sqlite_mirror",
                path: `/issues/${ident}`,
                kind: "issue",
                identifier: ident,
                ...applied,
              },
            };
          }
        }
      }

      // 3. Slow-changing metadata TTL cache (5 min) keyed by `${effectiveWs}:${canonicalOp}:${stableArgsKey}`.
      const metaCacheTag = CACHEABLE_METADATA_OPS[canonicalOp];
      const metaCacheKey = metaCacheTag
        ? `${effectiveWs}:${canonicalOp}:${stableArgsKey(args)}`
        : null;
      if (metaCacheKey && !fresh) {
        const cachedPayload = mirror.getCache(metaCacheKey, nowImpl());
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
        (metaCacheTag !== undefined || canonicalOp === "workspace.fetch")
      ) {
        delete effectiveArgs.fresh;
      }

      // Auto-hydrate `cache.status` from hot DO SQLite mirror when caller omits `cached_issues`.
      if (canonicalOp === "cache.status" && effectiveArgs.cached_issues === undefined) {
        effectiveArgs.cached_issues = mirror.listMirrorSnapshots();
      }

      // Auto-hydrate `publish.apply` changes from DO SQLite `lebop_reviews` when caller passes `review_id` only.
      if (!policy?.read_only && canonicalOp === "publish.apply") {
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
        if (canonicalOp === "comments.add" || canonicalOp === "attachments.link_url") {
          const ident = effectiveArgs.identifier;
          if (typeof ident === "string" && ident.length > 0 && !UUID_RE.test(ident)) {
            const uuid = mirror.resolveIssueUuid(ident);
            if (uuid) effectiveArgs.identifier = uuid;
          }
        } else if (canonicalOp === "issues.bulk_update") {
          if (Array.isArray(effectiveArgs.identifiers)) {
            effectiveArgs.identifiers = effectiveArgs.identifiers.map((item) => {
              if (typeof item === "string" && item.length > 0 && !UUID_RE.test(item)) {
                return mirror.resolveIssueUuid(item) ?? item;
              }
              return item;
            });
          }
        } else if (canonicalOp === "relations.create") {
          for (const key of ["identifier", "target", "issue_id", "related_issue_id"] as const) {
            const val = effectiveArgs[key];
            if (typeof val === "string" && val.length > 0 && !UUID_RE.test(val)) {
              const uuid = mirror.resolveIssueUuid(val);
              if (uuid) effectiveArgs[key] = uuid;
            }
          }
        }
      }

      // 4. Cross-request DO rate governor pre-flight pacing (hydrated from `lebop_rate_limits`).
      if (!opRegistry.localOnlyOps.has(canonicalOp)) {
        const gov = getGovernorState(effectiveWs);
        const preDelay = computePreFlightDelayMs(gov, nowImpl());
        if (preDelay > 0) {
          await sleepImpl(preDelay);
        }
      }

      const host = await getHost();
      const creds = resolveCreds(effectiveWs);
      const sessionSleepImpl = async (ms: number): Promise<void> => {
        const bounded = Math.max(1, Math.min(Math.floor(ms), MAX_RATE_LIMIT_DELAY_MS));
        recordCooldown(effectiveWs, bounded, nowImpl());
        await sleepImpl(bounded);
      };

      let res: SessionRunResult;
      try {
        res = await host.runSession({
          op,
          arguments: effectiveArgs,
          token: creds.apiKey,
          workspace: effectiveWs,
          surface: policy?.surface ?? "rpc",
          read_only: policy?.read_only ?? false,
          fetchImpl: opts.fetchImpl,
          sleepImpl: sessionSleepImpl,
        });
      } catch (err) {
        if (host.isPoisoned()) resetHost();
        throw err;
      }

      // Record rate-limit telemetry / cooldowns, write-through mirror/metadata caches, reviews, and self-echo fingerprints.
      if (res.isError) {
        const errCode = (res.payload.error as { code?: unknown } | undefined)?.code;
        if (errCode === "rate_limit_error" || errCode === "rate_limited") {
          recordCooldown(effectiveWs, DEFAULT_429_COOLDOWN_MS, nowImpl());
        }
      } else {
        const now = nowImpl();
        const meta = (res.payload._meta as { linear_api?: unknown } | undefined)?.linear_api;
        if (meta) {
          const gov = getGovernorState(effectiveWs);
          updateGovernorFromMeta(gov, meta);
          persistRateLimit(effectiveWs, gov, meta, now);
        }

        if (metaCacheTag && metaCacheKey) {
          mirror.setCache(metaCacheKey, metaCacheTag, res.payload, METADATA_CACHE_TTL_MS, now);
        }

        if (canonicalOp === "issues.get") {
          if (sameWorkspace && !isContentTruncated(res.payload)) {
            upsertMirrorIssue(mirror, res.payload.issue as Record<string, unknown> | undefined, now);
            if (Array.isArray(res.payload.issues)) {
              upsertMirrorIssueRows(res.payload.issues, false, now);
            }
          }
        } else if (canonicalOp === "workspace.fetch") {
          if (
            sameWorkspace &&
            res.payload.kind === "issue" &&
            !isContentTruncated(res.payload)
          ) {
            upsertMirrorIssue(mirror, res.payload.issue as Record<string, unknown> | undefined, now);
          }
        } else if (canonicalOp === "pull.issues") {
          if (
            sameWorkspace &&
            args.full_content !== false &&
            args.max_bytes === undefined &&
            !isContentTruncated(res.payload) &&
            Array.isArray(res.payload.issues)
          ) {
            upsertMirrorIssueRows(res.payload.issues, true, now);
          }
        } else if (canonicalOp === "issues.update") {
          const issueObj = res.payload.issue as Record<string, unknown> | undefined;
          if (issueObj && typeof issueObj.id === "string") {
            mirror.removeEntity("issue", issueObj.id);
            const updatedAt = typeof issueObj.updatedAt === "string" ? issueObj.updatedAt : "";
            await recordFp(issueObj.id, `issue|update|${issueObj.id}|${updatedAt}`, 120_000, now);
          }
        } else if (canonicalOp === "issues.bulk_update") {
          for (const raw of Array.isArray(res.payload.issues) ? res.payload.issues : []) {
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
        } else if (canonicalOp === "issues.create") {
          const issueObj = res.payload.issue as Record<string, unknown> | undefined;
          if (issueObj && typeof issueObj.id === "string") {
            const updatedAt = typeof issueObj.updatedAt === "string" ? issueObj.updatedAt : "";
            await recordFp(issueObj.id, `issue|create|${issueObj.id}|${updatedAt}`, 120_000, now);
            await recordFp(issueObj.id, `issue|create|${issueObj.id}`, 30_000, now);
          }
        } else if (canonicalOp === "issues.archive") {
          const id = typeof res.payload.id === "string" ? res.payload.id : "";
          if (id) {
            mirror.removeEntity("issue", id);
            await recordFp(id, `issue|remove|${id}`, 30_000, now);
            await recordFp(id, `issue|archive|${id}`, 30_000, now);
          }
        } else if (canonicalOp === "comments.add") {
          const commentObj = res.payload.comment as Record<string, unknown> | undefined;
          if (commentObj && typeof commentObj.id === "string") {
            const updatedAt =
              typeof commentObj.updated_at === "string"
                ? commentObj.updated_at
                : typeof commentObj.created_at === "string"
                  ? commentObj.created_at
                  : "";
            await recordFp(
              commentObj.id,
              `comment|create|${commentObj.id}|${updatedAt}`,
              120_000,
              now,
            );
            await recordFp(commentObj.id, `comment|create|${commentObj.id}`, 30_000, now);
          }
        } else if (canonicalOp === "publish.review") {
          const rid = typeof res.payload.review_id === "string" ? res.payload.review_id : "";
          const chash =
            typeof res.payload.content_hash === "string" ? res.payload.content_hash : "";
          if (rid && chash && res.payload.changes !== undefined) {
            mirror.saveReview(rid, chash, JSON.stringify(res.payload.changes), now);
          }
        } else if (canonicalOp === "publish.apply") {
          const rid = typeof res.payload.review_id === "string" ? res.payload.review_id : "";
          if (rid) mirror.markReviewApplied(rid, now);
          const resultsArr = Array.isArray(res.payload.results) ? res.payload.results : [];
          for (const item of resultsArr) {
            const rec = item as { identifier?: unknown };
            if (typeof rec.identifier === "string" && rec.identifier.length > 0) {
              mirror.removeEntityByIdentifier("issue", rec.identifier);
            }
          }
        }

        // Invalidate affected metadata cache tags on local mutations (and clear cache on raw GraphQL mutations).
        if (canonicalOp === "raw.graphql" && args.allow_mutation === true) {
          mirror.clearCache();
        } else {
          const tagsToInvalidate = MUTATION_CACHE_INVALIDATIONS[canonicalOp];
          if (tagsToInvalidate) {
            for (const tag of tagsToInvalidate) mirror.invalidateCacheTag(tag);
          }
        }
      }

      return res;
    },

    claimLease(entityId, holderId, ttlMs) {
      return mirror.claimLease(entityId, holderId, ttlMs, nowImpl());
    },

    releaseLease(entityId, holderId) {
      return mirror.releaseLease(entityId, holderId);
    },

    drainEvents(sinceSeq, limit) {
      return mirror.drainEvents(sinceSeq, limit);
    },

    async ingestWebhook(headers, rawBody, workspaceOverride) {
      const ws = workspaceOverride || headers.get("X-Lebop-Workspace") || workspace;
      const secret = resolveCreds(ws).webhookSecret;
      const signature = headers.get("Linear-Signature") ?? "";
      const deliveryId = headers.get("Linear-Delivery") ?? undefined;
      const eventHeader = headers.get("Linear-Event") ?? undefined;
      const now = nowImpl();

      const host = await getHost();
      let parsed: WebhookIngestResult;
      try {
        parsed = host.ingestWebhook({
          secret,
          signature,
          raw_body: rawBody,
          delivery_id: deliveryId,
          event_header: eventHeader,
          now_ms: now,
        });
      } catch (err) {
        if (host.isPoisoned()) resetHost();
        throw err;
      }

      if (!parsed.ok || !parsed.verified) return parsed;
      if (ws) workspace = ws;

      // Self-echo suppression for agent-authored mutations (exact timestamp match + unique create/archive fallback).
      if (parsed.fingerprint && mirror.consumeSelfEcho(parsed.fingerprint, now)) {
        return { ...parsed, suppressed_echo: true };
      }
      if (parsed.kind && parsed.entity_id) {
        if (parsed.action === "create" || parsed.action === "remove") {
          const fallbackFp = await sha256Hex(`${parsed.kind}|${parsed.action}|${parsed.entity_id}`);
          if (mirror.consumeSelfEcho(fallbackFp, now)) {
            return { ...parsed, suppressed_echo: true };
          }
        } else if (
          parsed.kind === "issue" &&
          parsed.action === "update" &&
          parsed.data &&
          (parsed.data as Record<string, unknown>).archivedAt
        ) {
          const archiveFp = await sha256Hex(`issue|archive|${parsed.entity_id}`);
          if (mirror.consumeSelfEcho(archiveFp, now)) {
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
            // Consume canonical `issue_shell` emitted directly by Zig `webhook.zig` (single source of truth).
            const normalizedPayload =
              parsed.kind === "issue" ? (parsed.issue_shell ?? null) : dataRec;
            if (normalizedPayload) {
              mirror.upsertEntity({
                kind: parsed.kind,
                id: parsed.entity_id,
                identifier: parsed.identifier ?? null,
                team_key: parsed.team_key ?? null,
                updated_at: parsed.updated_at ?? null,
                json_payload: JSON.stringify(normalizedPayload),
                nowMs: now,
              });
            }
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
          now,
        );
      }

      return parsed;
    },

    async handleMcpJsonRpc(bodyText, policy, defaultProfile = "core", requestHeaders) {
      const rawProto = requestHeaders?.get("MCP-Protocol-Version") ?? null;
      const headerProto = rawProto === null ? null : rawProto.trim();
      const headerMethod = requestHeaders?.get("Mcp-Method") ?? null;
      const headerName = requestHeaders?.get("Mcp-Name") ?? null;
      const eraFromProto: McpProtocolEra =
        headerProto === MCP_MODERN_PROTOCOL_VERSION ? "modern_2026" : "legacy";

      let parsed: unknown;
      try {
        parsed = JSON.parse(bodyText);
      } catch {
        return jsonRpcErrorResponse(400, null, -32700, "Parse error", eraFromProto);
      }

      const dispatchOne = async (
        msg: Record<string, unknown>,
        isModern: boolean,
      ): Promise<{
        status: number;
        reply: Record<string, unknown> | null;
        protocolEra: McpProtocolEra;
      }> => {
        const hasId = Object.hasOwn(msg, "id") && msg.id !== undefined;
        const id = msg.id ?? null;
        const method = typeof msg.method === "string" ? msg.method : "";
        const era: McpProtocolEra = isModern ? "modern_2026" : "legacy";

        // JSON-RPC notifications omit `id` -> no response payload (202 Accepted).
        if (!hasId) return { status: 202, reply: null, protocolEra: era };

        if (method === "server/discover") {
          const serverVersion = await getServerVersion(getHost);
          return {
            status: 200,
            reply: {
              jsonrpc: "2.0",
              id,
              result: {
                resultType: "complete",
                supportedVersions: [...MCP_SUPPORTED_ALL_VERSIONS],
                capabilities: { tools: {} },
                _meta: {
                  "io.modelcontextprotocol/serverInfo": { name: "lebop", version: serverVersion },
                },
                instructions: MCP_SERVER_INSTRUCTIONS,
                ttlMs: MCP_DISCOVERY_TTL_MS,
                cacheScope: "private",
              },
            },
            protocolEra: "modern_2026",
          };
        }

        if (method === "initialize") {
          if (isModern) {
            return {
              status: requestHeaders !== undefined ? 404 : 200,
              reply: jsonRpcErrorObj(id, -32601, MCP_MODERN_INIT_REJECT_MSG),
              protocolEra: "modern_2026",
            };
          }
          const params = isPlainObject(msg.params) ? msg.params : {};
          const reqProto =
            typeof params.protocolVersion === "string"
              ? params.protocolVersion
              : MCP_LEGACY_DEFAULT_VERSION;
          const protocolVersion = isSupportedLegacyVersion(reqProto)
            ? reqProto
            : MCP_LEGACY_DEFAULT_VERSION;
          const serverVersion = await getServerVersion(getHost);
          return {
            status: 200,
            reply: {
              jsonrpc: "2.0",
              id,
              result: {
                protocolVersion,
                capabilities: { tools: {} },
                serverInfo: { name: "lebop", version: serverVersion },
              },
            },
            protocolEra: "legacy",
          };
        }

        if (method === "ping") {
          return {
            status: 200,
            reply: { jsonrpc: "2.0", id, result: isModern ? { resultType: "complete" } : {} },
            protocolEra: era,
          };
        }

        if (method === "tools/list") {
          const params = isPlainObject(msg.params) ? msg.params : {};
          const reqProfile =
            params.profile === "compact" || params.profile === "core" || params.profile === "full"
              ? params.profile
              : defaultProfile;
          const manifest = await this.listTools(reqProfile, policy);
          return {
            status: 200,
            reply: {
              jsonrpc: "2.0",
              id,
              result: isModern
                ? {
                    resultType: "complete",
                    ttlMs: MCP_DISCOVERY_TTL_MS,
                    cacheScope: "private",
                    tools: manifest.tools,
                  }
                : { tools: manifest.tools },
            },
            protocolEra: era,
          };
        }

        if (method === "tools/call") {
          const toolCallError = (code: string, message: string) => ({
            status: 200,
            reply: {
              jsonrpc: "2.0",
              id,
              result: {
                ...(isModern ? { resultType: "complete" } : {}),
                content: [{ type: "text", text: JSON.stringify(errorPayload(code, message)) }],
                isError: true,
              },
            },
            protocolEra: era,
          });
          if (!Object.hasOwn(msg, "params") || msg.params === undefined) {
            return toolCallError("not_found", "missing params");
          }
          if (!isPlainObject(msg.params)) {
            return toolCallError("not_found", "invalid params");
          }
          const params = msg.params;
          if (!Object.hasOwn(params, "name") || params.name === undefined) {
            return toolCallError("not_found", "missing tool name");
          }
          if (typeof params.name !== "string") {
            return toolCallError("not_found", "invalid tool name");
          }
          if (
            Object.hasOwn(params, "arguments") &&
            params.arguments !== undefined &&
            !isPlainObject(params.arguments)
          ) {
            return toolCallError("invalid_arguments", "Expected arguments to be a JSON object");
          }
          const toolArgs = (params.arguments as Record<string, unknown> | undefined) ?? {};
          const res = await this.invoke(params.name, toolArgs, { ...policy, surface: "mcp" });
          // Zero-reparse passthrough when `payloadRaw` was emitted directly by Wasm without local rewrite.
          const text = res.payloadRaw ?? JSON.stringify(res.payload);
          return {
            status: 200,
            reply: {
              jsonrpc: "2.0",
              id,
              result: {
                ...(isModern ? { resultType: "complete" } : {}),
                content: [{ type: "text", text }],
                ...(res.isError ? { isError: true } : {}),
              },
            },
            protocolEra: era,
          };
        }

        return {
          status: isModern && requestHeaders !== undefined ? 404 : 200,
          reply: jsonRpcErrorObj(id, -32601, "Method not found"),
          protocolEra: era,
        };
      };

      if (Array.isArray(parsed)) {
        if (headerProto !== null && !isSupportedAllVersion(headerProto)) {
          return unsupportedVersionResponse(null, headerProto);
        }
        if (headerProto === MCP_MODERN_PROTOCOL_VERSION) {
          return jsonRpcErrorResponse(400, null, -32600, MCP_BATCH_MODERN_ERR, "modern_2026");
        }
        if (headerMethod !== null || headerName !== null) {
          return headerMismatchResponse(
            null,
            "Mcp-Method and Mcp-Name headers are not valid for JSON-RPC batch requests",
          );
        }
        if (parsed.length === 0) {
          return jsonRpcErrorResponse(400, null, -32600, "Invalid Request: empty batch", "legacy");
        }
        if (parsed.length > MAX_MCP_BATCH) {
          return jsonRpcErrorResponse(
            400,
            null,
            -32600,
            `Invalid Request: batch size ${parsed.length} exceeds limit of ${MAX_MCP_BATCH}`,
            "legacy",
          );
        }

        for (const item of parsed) {
          if (!isPlainObject(item)) continue;
          const verRes = resolveProtocolVersions(item.id ?? null, item, headerProto);
          if (!verRes.ok) return verRes.response;
          if (verRes.metaProto !== null || item.method === "server/discover") {
            return jsonRpcErrorResponse(400, null, -32600, MCP_BATCH_MODERN_ERR, "modern_2026");
          }
        }

        let canParallelize = true;
        if (policy?.read_only !== true) {
          let needsToolLookup = false;
          for (const item of parsed) {
            if (!isPlainObject(item) || typeof item.method !== "string") continue;
            if (!Object.hasOwn(item, "id") || item.id === undefined) continue;
            if (
              item.method === "ping" ||
              item.method === "initialize" ||
              item.method === "tools/list"
            ) {
              continue;
            }
            if (item.method === "tools/call") {
              needsToolLookup = true;
            } else {
              canParallelize = false;
              break;
            }
          }
          if (canParallelize && needsToolLookup) {
            const opReg = await getOpRegistry(getHost);
            for (const item of parsed) {
              if (
                !isPlainObject(item) ||
                !Object.hasOwn(item, "id") ||
                item.id === undefined ||
                item.method !== "tools/call"
              ) {
                continue;
              }
              const name =
                isPlainObject(item.params) && typeof item.params.name === "string"
                  ? item.params.name
                  : "";
              if (!opReg.readOnlyOps.has(resolveCanonicalOp(name, opReg.toolToOp))) {
                canParallelize = false;
                break;
              }
            }
          }
        }

        const dispatchBatchItem = async (item: unknown): Promise<Record<string, unknown> | null> => {
          if (!isPlainObject(item)) return jsonRpcErrorObj(null, -32600, "Invalid Request");
          const methodErr = validateMethodField(item);
          if (methodErr) return jsonRpcErrorObj(item.id ?? null, -32600, methodErr);
          return (await dispatchOne(item, false)).reply;
        };

        const rawReplies = canParallelize
          ? await mapWithConcurrency(parsed, MAX_MCP_BATCH_CONCURRENCY, dispatchBatchItem)
          : await (async () => {
              const out: Array<Record<string, unknown> | null> = [];
              for (const item of parsed) out.push(await dispatchBatchItem(item));
              return out;
            })();
        const replies = rawReplies.filter((r): r is Record<string, unknown> => r !== null);
        if (replies.length === 0) return { status: 202, body: "", protocolEra: "legacy" };
        return { status: 200, body: JSON.stringify(replies), protocolEra: "legacy" };
      }

      if (!isPlainObject(parsed)) {
        if (headerProto !== null && !isSupportedAllVersion(headerProto)) {
          return unsupportedVersionResponse(null, headerProto);
        }
        return jsonRpcErrorResponse(400, null, -32600, "Invalid Request", eraFromProto);
      }

      const msg = parsed;
      const hasId = Object.hasOwn(msg, "id") && msg.id !== undefined;
      const id = msg.id ?? null;

      // Match Zig `mcp_proto.zig`: validate presence and string type of `method` before notification check.
      const methodErr = validateMethodField(msg);
      if (methodErr) {
        if (headerProto !== null && !isSupportedAllVersion(headerProto)) {
          return unsupportedVersionResponse(id, headerProto);
        }
        return jsonRpcErrorResponse(400, id, -32600, methodErr, eraFromProto);
      }
      const method = msg.method as string;

      const verRes = resolveProtocolVersions(id, msg, headerProto);
      if (!verRes.ok) return verRes.response;
      const metaProto = verRes.metaProto;

      const isModern =
        headerProto === MCP_MODERN_PROTOCOL_VERSION ||
        metaProto !== null ||
        method === "server/discover";

      // Unified SEP-2243 HTTP header validation covering both requests and notifications.
      const headerErr = validateMcpHeaders({
        errId: hasId ? id : null,
        method,
        params: msg.params,
        headerProto,
        headerMethod,
        headerName,
        requireModernHeaders: isModern && requestHeaders !== undefined,
        isNotification: !hasId,
      });
      if (headerErr) return headerErr;
      if (!hasId) {
        return { status: 202, body: "", protocolEra: isModern ? "modern_2026" : "legacy" };
      }

      const dispatched = await dispatchOne(msg, isModern);
      if (!dispatched.reply) {
        return { status: 202, body: "", protocolEra: dispatched.protocolEra };
      }
      return {
        status: dispatched.status,
        body: JSON.stringify(dispatched.reply),
        protocolEra: dispatched.protocolEra,
      };
    },

    stats() {
      return mirror.stats(nowImpl());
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

  private getRuntime(ws?: string | null, bindWorkspace = true): LebopRuntime {
    const resolved = ws || this.boundWorkspace || this.env.LEBOP_DEFAULT_WORKSPACE || "default";
    if (!this.mirror) {
      this.mirror = new LebopSqliteMirror(
        this.ctx.storage.sql as unknown as SqlStorageLike,
        "lebop_",
      );
    }
    if (!this.runtime) {
      if (bindWorkspace) this.boundWorkspace = resolved;
      const storage = this.ctx.storage;
      const transactionSync =
        typeof storage.transactionSync === "function"
          ? <T>(fn: () => T): T => storage.transactionSync(fn)
          : undefined;
      this.runtime = createLebopRuntime(
        this.ctx.storage.sql as unknown as SqlStorageLike,
        this.env,
        {
          workspaceSlug: resolved,
          mirror: this.mirror,
          transactionSync,
        },
      );
    } else if (bindWorkspace && (ws || !this.boundWorkspace) && resolved !== this.boundWorkspace) {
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
    if (url.pathname === "/mcp" && request.method === "OPTIONS") {
      return mcpOptionsResponse();
    }

    const reqWs = request.headers.get("X-Lebop-Workspace") ?? url.searchParams.get("workspace");

    if (url.pathname === "/webhooks/linear" && request.method === "POST") {
      const bodyRes = await readBoundedText(request);
      if (!bodyRes.ok) return bodyTooLargeResponse();
      const webhookWs =
        reqWs || this.boundWorkspace || this.env.LEBOP_DEFAULT_WORKSPACE || "default";
      const runtime = this.getRuntime(null, false);
      const result = await runtime.ingestWebhook(request.headers, bodyRes.text, webhookWs);
      if (result.verified) {
        this.boundWorkspace = webhookWs;
        runtime.setWorkspace?.(webhookWs);
      }
      return Response.json(result, { status: result.verified ? 200 : 401 });
    }

    // Protect `/health` (DO stats), `/mcp`, `/rpc`, `/events`, `/leases` with `LEBOP_REMOTE_TOKEN` (fail closed if unset).
    if (!this.env.LEBOP_REMOTE_TOKEN) {
      return authErrorResponse("LEBOP_REMOTE_TOKEN is not configured");
    }
    const auth = request.headers.get("Authorization") ?? "";
    if (!(await timingSafeVerifyBearer(auth, this.env.LEBOP_REMOTE_TOKEN))) {
      return authErrorResponse("invalid remote bearer token");
    }

    const runtime = this.getRuntime(reqWs);

    if (url.pathname === "/health") {
      return Response.json({
        ok: true,
        service: "lebop-workspace-do",
        workspace: this.boundWorkspace,
        wasm_instantiations: runtime.wasmInstantiations?.() ?? 0,
        stats: runtime.stats(),
      });
    }

    if (url.pathname === "/mcp") {
      if (request.method === "DELETE") {
        if (request.headers.get("MCP-Protocol-Version")?.trim() === MCP_MODERN_PROTOCOL_VERSION) {
          return new Response(null, { status: 405, headers: { Allow: "POST, OPTIONS" } });
        }
        return new Response(null, { status: 204 });
      }
      if (request.method !== "POST") {
        // MCP Streamable HTTP: 405 on GET (no server-initiated SSE stream) & unsupported verbs.
        return new Response(null, { status: 405, headers: { Allow: "POST, DELETE, OPTIONS" } });
      }
      const contentType = request.headers.get("Content-Type");
      if (contentType !== null && !JSON_CONTENT_TYPE_RE.test(contentType.trim())) {
        return Response.json(
          errorPayload("validation_error", "Content-Type must be application/json"),
          { status: 415 },
        );
      }
      const bodyRes = await readBoundedText(request);
      if (!bodyRes.ok) return bodyTooLargeResponse();
      const readOnly = request.headers.get("X-Lebop-Mode") === "read_only";
      const profRaw =
        url.searchParams.get("profile") ?? request.headers.get("X-Lebop-Profile") ?? "core";
      const profile = profRaw === "compact" || profRaw === "full" ? profRaw : "core";
      const out = await runtime.handleMcpJsonRpc(
        bodyRes.text,
        { read_only: readOnly },
        profile,
        request.headers,
      );
      const headers: Record<string, string> = {};
      if (out.protocolEra !== "modern_2026") {
        const rawSid = request.headers.get("Mcp-Session-Id");
        const validIncomingSid = rawSid !== null && VISIBLE_ASCII_RE.test(rawSid);
        if (out.status < 400 || validIncomingSid) {
          headers["Mcp-Session-Id"] = validIncomingSid ? rawSid : crypto.randomUUID();
          headers["Access-Control-Expose-Headers"] = "Mcp-Session-Id";
        }
      }
      if (out.body.length > 0) headers["Content-Type"] = "application/json";
      return new Response(out.body.length > 0 ? out.body : null, { status: out.status, headers });
    }

    if (url.pathname === "/rpc" && request.method === "POST") {
      const jsonRes = await readBoundedJsonObject(request);
      if (!jsonRes.ok) return jsonRes.response;
      const reqBody = jsonRes.obj;
      if (reqBody.arguments !== undefined && !isPlainObject(reqBody.arguments)) {
        return Response.json(errorPayload("validation_error", "arguments must be a JSON object"), {
          status: 400,
        });
      }
      const res = await runtime.invoke(
        String(reqBody.op ?? ""),
        (reqBody.arguments as Record<string, unknown> | undefined) ?? {},
        { read_only: reqBody.read_only === true },
      );
      if (res.payloadRaw !== undefined) {
        return new Response(res.payloadRaw, {
          status: res.isError ? 400 : 200,
          headers: { "Content-Type": "application/json" },
        });
      }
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
      const jsonRes = await readBoundedJsonObject(request);
      if (!jsonRes.ok) return jsonRes.response;
      const body = jsonRes.obj;
      const entityId = String(body.entity_id ?? "");
      const holderId = String(body.holder_id ?? "");
      if (!entityId || !holderId) {
        return Response.json(
          errorPayload("validation_error", "entity_id and holder_id are required"),
          { status: 400 },
        );
      }
      if (body.action === "release") {
        return Response.json({ ok: true, released: runtime.releaseLease(entityId, holderId) });
      }
      if (
        body.ttl_ms !== undefined &&
        (typeof body.ttl_ms !== "number" || !Number.isFinite(body.ttl_ms))
      ) {
        return Response.json(
          errorPayload("validation_error", "ttl_ms must be a finite number"),
          { status: 400 },
        );
      }
      return Response.json({
        ok: true,
        lease: runtime.claimLease(entityId, holderId, body.ttl_ms as number | undefined),
      });
    }

    return Response.json({ error: "not_found" }, { status: 404 });
  }
}

async function sha256Hex(input: string): Promise<string> {
  const digest = await crypto.subtle.digest("SHA-256", textEncoder.encode(input));
  return Array.from(new Uint8Array(digest), (b) => b.toString(16).padStart(2, "0")).join("");
}
