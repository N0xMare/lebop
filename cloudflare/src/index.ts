import {
  createLebopRuntime,
  errorPayload,
  isAllowedWorkspace,
  type LebopEnv,
  LebopWorkspaceDO,
  readBoundedText,
  timingSafeVerifyBearer,
} from "./durable_object";

export type { CallerPolicy, LebopEnv, LebopRuntime } from "./durable_object";
export { createLebopRuntime, LebopWorkspaceDO };

const HEX_SIG_RE = /^[0-9a-fA-F]{64}$/;

export default {
  async fetch(request: Request, env: LebopEnv): Promise<Response> {
    if (!env.LEBOP_WORKSPACE) {
      return Response.json(
        { error: "LEBOP_WORKSPACE Durable Object binding missing" },
        { status: 500 },
      );
    }
    const url = new URL(request.url);

    // Handle MCP CORS preflight at the stateless edge without waking a DO.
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

    const explicitWorkspace =
      request.headers.get("X-Lebop-Workspace") ?? url.searchParams.get("workspace") ?? null;

    // Public Linear webhook ingress: verified by HMAC-SHA256 inside `lebop.wasm`.
    // Reject missing/malformed signatures, >4 MiB bodies, and unknown workspaces at the edge
    // BEFORE calling `idFromName()` so unauthenticated traffic cannot spray/wake empty DOs.
    if (url.pathname === "/webhooks/linear" && request.method === "POST") {
      const sig = request.headers.get("Linear-Signature") ?? "";
      if (!HEX_SIG_RE.test(sig)) {
        return Response.json(
          { ok: false, verified: false, error_code: "invalid_signature" },
          { status: 401 },
        );
      }
      const bodyRes = await readBoundedText(request);
      if (!bodyRes.ok) {
        return Response.json(
          errorPayload("validation_error", "request body exceeds 4 MiB limit"),
          { status: 413 },
        );
      }
      const rawBody = bodyRes.text;
      const workspace =
        explicitWorkspace ??
        extractLinearWebhookWorkspace(rawBody) ??
        env.LEBOP_DEFAULT_WORKSPACE ??
        "default";
      if (!isAllowedWorkspace(env, workspace)) {
        return Response.json(errorPayload("not_found", "unknown workspace"), { status: 404 });
      }
      const headers = new Headers(request.headers);
      headers.set("X-Lebop-Workspace", workspace);
      const forwardedRequest = new Request(request.url, {
        method: request.method,
        headers,
        body: rawBody,
      });
      const stub = env.LEBOP_WORKSPACE.get(env.LEBOP_WORKSPACE.idFromName(workspace));
      return stub.fetch(forwardedRequest);
    }

    // Minimal stateless liveness probe for unauthenticated `GET /health` (zero DO wake, zero stats leak).
    // Authenticated `GET /health` forwards to the allowlisted DO and returns full stats.
    const authHeader = request.headers.get("Authorization") ?? "";
    const authed =
      Boolean(env.LEBOP_REMOTE_TOKEN) &&
      (await timingSafeVerifyBearer(authHeader, env.LEBOP_REMOTE_TOKEN!));

    if (url.pathname === "/health" && request.method === "GET" && !authed) {
      return Response.json({ ok: true, service: "lebop-workspace" });
    }

    // Fail closed at the stateless edge on all other routes BEFORE touching any DO.
    if (!env.LEBOP_REMOTE_TOKEN) {
      return Response.json(
        errorPayload("auth_error", "LEBOP_REMOTE_TOKEN is not configured"),
        { status: 401 },
      );
    }
    if (!authed) {
      return Response.json(errorPayload("auth_error", "invalid remote bearer token"), {
        status: 401,
      });
    }

    const effectiveWorkspace = explicitWorkspace ?? env.LEBOP_DEFAULT_WORKSPACE ?? "default";
    if (!isAllowedWorkspace(env, effectiveWorkspace)) {
      return Response.json(errorPayload("not_found", "unknown workspace"), { status: 404 });
    }

    let forwardedRequest = request;
    if (!request.headers.has("X-Lebop-Workspace")) {
      const headers = new Headers(request.headers);
      headers.set("X-Lebop-Workspace", effectiveWorkspace);
      forwardedRequest = new Request(request, { headers });
    }

    const stub = env.LEBOP_WORKSPACE.get(env.LEBOP_WORKSPACE.idFromName(effectiveWorkspace));
    return stub.fetch(forwardedRequest);
  },
};

function extractLinearWebhookWorkspace(rawBody: string): string | null {
  try {
    const parsed = JSON.parse(rawBody) as { url?: unknown; data?: { url?: unknown } };
    const candidate =
      typeof parsed?.url === "string"
        ? parsed.url
        : typeof parsed?.data?.url === "string"
          ? parsed.data.url
          : null;
    if (!candidate) return null;
    const m = /^https:\/\/linear\.app\/([a-zA-Z0-9_-]+)(?:\/|$)/.exec(candidate);
    return m?.[1] ?? null;
  } catch {
    return null;
  }
}
