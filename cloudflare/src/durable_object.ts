import { DurableObject } from "cloudflare:workers";
import lebopWasmModule from "../wasm/lebop.wasm";
import {
  type LeaseResult,
  LebopSqliteMirror,
  type MirrorEventRow,
  type SqlStorageLike,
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

/**
 * Composable DO-compatible runtime (`createLebopRuntime`).
 * Can either power a dedicated `LebopWorkspaceDO` (recommended for multi-session setups)
 * or be mounted directly inside a single-tenant personal DO via `tablePrefix`.
 */
export function createLebopRuntime(
  sql: SqlStorageLike,
  env: LebopEnv,
  opts: { workspaceSlug?: string; tablePrefix?: string } = {},
): LebopRuntime {
  const mirror = new LebopSqliteMirror(sql, opts.tablePrefix ?? "lebop_");
  let workspace = opts.workspaceSlug ?? env.LEBOP_DEFAULT_WORKSPACE ?? "default";
  let hostPromise: Promise<LebopWasmHost> | null = null;

  const resolveCreds = (ws: string): { apiKey: string; webhookSecret: string } => {
    if (env.LINEAR_WORKSPACE_SECRETS_JSON) {
      try {
        const map = JSON.parse(env.LINEAR_WORKSPACE_SECRETS_JSON) as Record<
          string,
          WorkspaceCredentialEntry
        >;
        const entry = map[ws];
        if (entry) {
          return {
            apiKey: entry.api_key || env.LINEAR_API_KEY || "",
            webhookSecret: entry.webhook_secret || env.LINEAR_WEBHOOK_SECRET || "",
          };
        }
      } catch {
        // Fallback to default secrets on invalid JSON
      }
    }
    return {
      apiKey: env.LINEAR_API_KEY ?? "",
      webhookSecret: env.LINEAR_WEBHOOK_SECRET ?? "",
    };
  };

  const getHost = (): Promise<LebopWasmHost> => {
    if (!hostPromise) hostPromise = LebopWasmHost.instantiate(lebopWasmModule);
    return hostPromise;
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
        payload: {
          schema_version: 2,
          ok: false,
          error: {
            code: "permission_error",
            message: `operation ${effectiveOp} is not in caller allowlist`,
          },
        },
      };
    }
    return null;
  };

  return {
    async listTools(profile = "core", policy) {
      const host = await getHost();
      const manifest = host.manifest(profile);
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

    async invoke(op, args = {}, policy) {
      const blocked = enforceAllowlist(op, args, policy);
      if (blocked) return blocked;

      const fresh = args.fresh === true;
      const argWorkspace = typeof args.workspace === "string" ? args.workspace : "";
      const sameWorkspace = !argWorkspace || argWorkspace === workspace;
      // Fast hot-mirror path for single-issue reads when mirror is populated and `fresh` / projections / byte caps / cross-workspace are not requested.
      if (
        !fresh &&
        sameWorkspace &&
        (op === "issues.get" || op === "get_issue") &&
        typeof args.identifier === "string" &&
        !args.include_comments &&
        !args.include_relations &&
        args.fields === undefined &&
        args.max_bytes === undefined
      ) {
        const cached = mirror.getIssue(args.identifier);
        if (cached) {
          return {
            isError: false,
            payload: {
              schema_version: 2,
              source: "do_sqlite_mirror",
              issue: cached,
            },
          };
        }
      }

      const effectiveArgs: Record<string, unknown> = { ...args };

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
                payload: {
                  schema_version: 2,
                  ok: false,
                  error: {
                    code: "cas_error",
                    message: `review ${rid} was already applied`,
                    hint: "create a new review via review_linear_changes for subsequent edits",
                  },
                },
              };
            }
            if (effectiveArgs.changes === undefined) {
              effectiveArgs.changes = JSON.parse(saved.changes_json);
            }
          }
        }
      }

      const host = await getHost();
      const effectiveWs =
        typeof effectiveArgs.workspace === "string" && effectiveArgs.workspace.length > 0
          ? effectiveArgs.workspace
          : workspace;
      const creds = resolveCreds(effectiveWs);
      const res = await host.runSession({
        op,
        arguments: effectiveArgs,
        token: creds.apiKey,
        workspace: effectiveWs,
        surface: policy?.surface ?? "rpc",
        read_only: policy?.read_only ?? false,
      });

      // Record global rate-limit telemetry, write-through mirror cache, reviews, and self-echo fingerprints.
      if (!res.isError) {
        const meta = (res.payload._meta as { linear_api?: unknown } | undefined)?.linear_api;
        if (meta) mirror.recordRateLimit(workspace, meta);

        if (op === "issues.get" || op === "get_issue") {
          const issueObj = res.payload.issue as Record<string, unknown> | undefined;
          const srv = (issueObj?.metadata as { _server?: Record<string, unknown> } | undefined)
            ?._server;
          if (srv && typeof srv.id === "string") {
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
        } else if (op === "pull.issues" || op === "pull_issues") {
          const issuesArr = Array.isArray(res.payload.issues) ? res.payload.issues : [];
          for (const raw of issuesArr) {
            const issueObj = raw as Record<string, unknown>;
            const srv = (issueObj?.metadata as { _server?: Record<string, unknown> } | undefined)
              ?._server;
            if (srv && typeof srv.id === "string") {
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
          }
        } else if (op === "issues.update" || op === "update_issue") {
          const issueObj = res.payload.issue as Record<string, unknown> | undefined;
          if (issueObj && typeof issueObj.id === "string") {
            mirror.removeEntity("issue", issueObj.id);
            const updatedAt = typeof issueObj.updatedAt === "string" ? issueObj.updatedAt : "";
            const fp = await sha256Hex(`issue|update|${issueObj.id}|${updatedAt}`);
            mirror.recordMutationFingerprint(issueObj.id, fp);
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
      const parsed = host.ingestWebhook({
        secret,
        signature,
        raw_body: rawBody,
        delivery_id: deliveryId,
        event_header: eventHeader,
        now_ms: Date.now(),
      });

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
          return {
            jsonrpc: "2.0",
            id,
            result: {
              protocolVersion,
              capabilities: { tools: {} },
              serverInfo: { name: "lebop", version: "0.2.0" },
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
        const replies: Record<string, unknown>[] = [];
        for (const item of parsed) {
          if (item && typeof item === "object" && !Array.isArray(item)) {
            const r = await dispatchOne(item as Record<string, unknown>);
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
  private runtime: LebopRuntime | null = null;
  private boundWorkspace: string | null = null;

  constructor(ctx: DurableObjectState, env: LebopEnv) {
    super(ctx, env);
  }

  private getRuntime(ws?: string | null): LebopRuntime {
    const resolved = ws || this.boundWorkspace || this.env.LEBOP_DEFAULT_WORKSPACE || "default";
    if (!this.runtime || (ws && ws !== this.boundWorkspace)) {
      this.boundWorkspace = resolved;
      this.runtime = createLebopRuntime(
        this.ctx.storage.sql as unknown as SqlStorageLike,
        this.env,
        {
          workspaceSlug: resolved,
        },
      );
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
        {
          schema_version: 2,
          ok: false,
          error: { code: "auth_error", message: "LEBOP_REMOTE_TOKEN is not configured" },
        },
        { status: 401 },
      );
    }
    {
      const auth = request.headers.get("Authorization") ?? "";
      const expected = `Bearer ${this.env.LEBOP_REMOTE_TOKEN}`;
      if (!(await timingSafeEqualStrings(auth, expected))) {
        return Response.json(
          {
            schema_version: 2,
            ok: false,
            error: { code: "auth_error", message: "invalid remote bearer token" },
          },
          { status: 401 },
        );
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
        priority,
        updated_at: typeof data.updatedAt === "string" ? data.updatedAt : "",
      },
    },
    description: typeof data.description === "string" ? data.description : "",
  };
}

const textEncoder = new TextEncoder();

async function sha256Hex(input: string): Promise<string> {
  const digest = await crypto.subtle.digest("SHA-256", textEncoder.encode(input));
  return Array.from(new Uint8Array(digest), (b) => b.toString(16).padStart(2, "0")).join("");
}

async function timingSafeEqualStrings(a: string, b: string): Promise<boolean> {
  const [da, db] = await Promise.all([
    crypto.subtle.digest("SHA-256", textEncoder.encode(a)),
    crypto.subtle.digest("SHA-256", textEncoder.encode(b)),
  ]);
  const ba = new Uint8Array(da);
  const bb = new Uint8Array(db);
  let diff = 0;
  for (let i = 0; i < ba.length; i++) diff |= (ba[i] ?? 0) ^ (bb[i] ?? 0);
  return diff === 0;
}
