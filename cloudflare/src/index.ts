import type { LebopEnv } from "./durable_object";

export type { CallerPolicy, LebopEnv, LebopRuntime } from "./durable_object";
export { createLebopRuntime, LebopWorkspaceDO } from "./durable_object";

export default {
  async fetch(request: Request, env: LebopEnv): Promise<Response> {
    if (!env.LEBOP_WORKSPACE) {
      return Response.json(
        { error: "LEBOP_WORKSPACE Durable Object binding missing" },
        { status: 500 },
      );
    }
    const url = new URL(request.url);
    let workspace =
      request.headers.get("X-Lebop-Workspace") ?? url.searchParams.get("workspace") ?? null;

    // Auto-route Linear webhooks by workspace slug extracted from `url` / `data.url`
    // (e.g. `https://linear.app/<workspace-slug>/...`) when `?workspace=` is not explicit.
    let forwardedRequest = request;
    if (!workspace && url.pathname === "/webhooks/linear" && request.method === "POST") {
      const rawBody = await request.text();
      workspace = extractLinearWebhookWorkspace(rawBody);
      const headers = new Headers(request.headers);
      headers.set("X-Lebop-Workspace", workspace ?? env.LEBOP_DEFAULT_WORKSPACE ?? "default");
      forwardedRequest = new Request(request.url, {
        method: request.method,
        headers,
        body: rawBody,
      });
    } else {
      const resolved = workspace ?? env.LEBOP_DEFAULT_WORKSPACE ?? "default";
      workspace = resolved;
      if (!request.headers.has("X-Lebop-Workspace")) {
        const headers = new Headers(request.headers);
        headers.set("X-Lebop-Workspace", resolved);
        forwardedRequest = new Request(request, { headers });
      }
    }

    const effectiveWorkspace = workspace ?? env.LEBOP_DEFAULT_WORKSPACE ?? "default";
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
