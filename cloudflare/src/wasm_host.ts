/**
 * Thin TypeScript host bridge for `lebop.wasm` (`wasm32-freestanding`).
 *
 * Bridges the 7 exported C-ABI symbols:
 *   lebop_alloc, lebop_free, lebop_manifest,
 *   lebop_session_start, lebop_session_step, lebop_session_destroy,
 *   lebop_ingest_webhook
 *
 * Safe for concurrent Durable Object requests: each `runSession` call gets an
 * isolated Zig `ArenaAllocator` handle destroyed deterministically in `finally`.
 */

export interface LebopWasmExports {
  memory: WebAssembly.Memory;
  lebop_alloc(len: number): number;
  lebop_free(ptr: number, len: number): void;
  lebop_manifest(ptr: number, len: number): bigint;
  lebop_session_start(ptr: number, len: number): number;
  lebop_session_step(handle: number, replyPtr: number, replyLen: number): bigint;
  lebop_session_destroy(handle: number): void;
  lebop_ingest_webhook(ptr: number, len: number): bigint;
}

export interface HttpEffectRequest {
  id: number;
  method: string;
  url: string;
  headers: Array<{ name: string; value: string }>;
  body?: string;
}

export type SessionEffect =
  | { kind: "done"; payload: Record<string, unknown> }
  | { kind: "error"; payload: Record<string, unknown> }
  | { kind: "sleep"; duration_ms: number }
  | { kind: "http_batch"; requests: HttpEffectRequest[] };

export interface SessionRunOptions {
  op: string;
  arguments: Record<string, unknown>;
  token?: string;
  workspace?: string;
  api_url?: string;
  surface?: "cli" | "mcp" | "rpc";
  read_only?: boolean;
  omit_nulls?: boolean;
  actionable_next_only?: boolean;
  fetchImpl?: typeof fetch;
  sleepImpl?: (ms: number) => Promise<void>;
}

export interface SessionRunResult {
  isError: boolean;
  payload: Record<string, unknown>;
}

export interface WebhookIngestResult {
  ok: boolean;
  verified: boolean;
  error_code?: string;
  kind?: string;
  action?: string;
  mirror_action?: "upsert" | "remove" | "ignore";
  delivery_id?: string;
  entity_id?: string;
  identifier?: string;
  team_key?: string;
  updated_at?: string;
  actor_id?: string;
  webhook_timestamp?: number;
  fingerprint?: string;
  data?: Record<string, unknown>;
}

const encoder = new TextEncoder();
const decoder = new TextDecoder();

function unpackSlice(packed: bigint): { ptr: number; len: number } {
  const ptr = Number((packed >> 32n) & 0xffffffffn);
  const len = Number(packed & 0xffffffffn);
  return { ptr, len };
}

export class LebopWasmHost {
  private readonly exports: LebopWasmExports;
  private poisoned = false;

  private constructor(exports: LebopWasmExports) {
    this.exports = exports;
  }

  isPoisoned(): boolean {
    return this.poisoned;
  }

  memoryBytes(): number {
    return this.exports.memory.buffer.byteLength;
  }

  static async instantiate(
    moduleOrBytes: WebAssembly.Module | BufferSource,
  ): Promise<LebopWasmHost> {
    let instance: WebAssembly.Instance;
    if (moduleOrBytes instanceof WebAssembly.Module) {
      instance = await WebAssembly.instantiate(moduleOrBytes, {});
    } else {
      const res = (await WebAssembly.instantiate(moduleOrBytes, {})) as unknown as
        | WebAssembly.Instance
        | { instance: WebAssembly.Instance };
      instance = "instance" in res ? res.instance : res;
    }
    return new LebopWasmHost(instance.exports as unknown as LebopWasmExports);
  }

  private writeBytes(bytes: Uint8Array): { ptr: number; len: number } {
    if (bytes.length === 0) return { ptr: 0, len: 0 };
    const ptr = this.exports.lebop_alloc(bytes.length);
    if (ptr === 0) throw new Error(`lebop_alloc(${bytes.length}) failed (OOM)`);
    new Uint8Array(this.exports.memory.buffer, ptr, bytes.length).set(bytes);
    return { ptr, len: bytes.length };
  }

  private freeBytes(slice: { ptr: number; len: number }): void {
    if (slice.ptr !== 0 && slice.len > 0) {
      this.exports.lebop_free(slice.ptr, slice.len);
    }
  }

  private readString(slice: { ptr: number; len: number }): string {
    if (slice.ptr === 0 || slice.len === 0) return "";
    // TextDecoder.decode reads synchronously before any subsequent Wasm call can grow memory.
    return decoder.decode(new Uint8Array(this.exports.memory.buffer, slice.ptr, slice.len));
  }

  private callJsonExport<T>(
    inputText: string,
    fn: (ptr: number, len: number) => bigint,
    label: string,
  ): T {
    if (this.poisoned) throw new WebAssembly.RuntimeError("lebop Wasm instance is poisoned");
    const input = this.writeBytes(encoder.encode(inputText));
    try {
      const packed = fn(input.ptr, input.len);
      if (packed === 0n) throw new Error(`${label} returned null`);
      const out = unpackSlice(packed);
      try {
        return JSON.parse(this.readString(out)) as T;
      } finally {
        if (!this.poisoned) this.freeBytes(out);
      }
    } catch (err) {
      if (err instanceof WebAssembly.RuntimeError) {
        this.poisoned = true;
      }
      throw err;
    } finally {
      if (!this.poisoned) this.freeBytes(input);
    }
  }

  manifest(profile: "compact" | "core" | "full" = "core"): Record<string, unknown> {
    return this.callJsonExport<Record<string, unknown>>(
      profile,
      (ptr, len) => this.exports.lebop_manifest(ptr, len),
      "lebop_manifest",
    );
  }

  ingestWebhook(req: {
    secret: string;
    signature: string;
    raw_body: string;
    delivery_id?: string;
    event_header?: string;
    now_ms?: number;
  }): WebhookIngestResult {
    return this.callJsonExport<WebhookIngestResult>(
      JSON.stringify(req),
      (ptr, len) => this.exports.lebop_ingest_webhook(ptr, len),
      "lebop_ingest_webhook",
    );
  }

  async runSession(opts: SessionRunOptions): Promise<SessionRunResult> {
    if (this.poisoned) throw new WebAssembly.RuntimeError("lebop Wasm instance is poisoned");
    const fetchFn = opts.fetchImpl ?? fetch;
    const sleepFn = opts.sleepImpl ?? ((ms: number) => new Promise<void>((r) => setTimeout(r, ms)));

    const startPayload = JSON.stringify({
      op: opts.op,
      arguments: opts.arguments,
      token: opts.token,
      workspace: opts.workspace,
      api_url: opts.api_url,
      surface: opts.surface ?? "rpc",
      read_only: opts.read_only ?? false,
      omit_nulls: opts.omit_nulls ?? false,
      actionable_next_only: opts.actionable_next_only ?? false,
    });

    const startSlice = this.writeBytes(encoder.encode(startPayload));
    let handle = 0;
    try {
      handle = this.exports.lebop_session_start(startSlice.ptr, startSlice.len);
    } catch (err) {
      if (err instanceof WebAssembly.RuntimeError) this.poisoned = true;
      throw err;
    } finally {
      if (!this.poisoned) this.freeBytes(startSlice);
    }
    if (handle === 0) throw new Error("lebop_session_start failed");

    try {
      let hostReply = "";
      for (let guard = 0; guard < 64; guard++) {
        const replySlice =
          hostReply.length > 0 ? this.writeBytes(encoder.encode(hostReply)) : { ptr: 0, len: 0 };
        let effectText = "";
        try {
          const packed = this.exports.lebop_session_step(handle, replySlice.ptr, replySlice.len);
          if (packed === 0n) throw new Error("lebop_session_step returned null");
          // Effect slice lives in the Session's arena; read immediately (do NOT lebop_free).
          effectText = this.readString(unpackSlice(packed));
        } catch (err) {
          if (err instanceof WebAssembly.RuntimeError) this.poisoned = true;
          throw err;
        } finally {
          if (!this.poisoned) this.freeBytes(replySlice);
        }

        const effect = JSON.parse(effectText) as SessionEffect;
        if (effect.kind === "done") return { isError: false, payload: effect.payload };
        if (effect.kind === "error") return { isError: true, payload: effect.payload };

        if (effect.kind === "sleep") {
          await sleepFn(Math.max(1, Math.min(effect.duration_ms, 60_000)));
          hostReply = "";
          continue;
        }

        if (effect.kind === "http_batch") {
          const responses = await Promise.all(
            effect.requests.map(async (req) => {
              try {
                const headers = new Headers();
                for (const h of req.headers) headers.set(h.name, h.value);
                const res = await fetchFn(req.url, {
                  method: req.method,
                  headers,
                  body: req.body,
                });
                const captured: Array<{ name: string; value: string }> = [];
                res.headers.forEach((value, name) => {
                  if (
                    name.startsWith("x-ratelimit-") ||
                    name === "x-complexity" ||
                    name === "retry-after" ||
                    name === "content-type"
                  ) {
                    captured.push({ name, value });
                  }
                });
                const body = await res.text();
                return { id: req.id, status: res.status, headers: captured, body };
              } catch (err) {
                return {
                  id: req.id,
                  status: 0,
                  headers: [],
                  body: "",
                  network_error: err instanceof Error ? err.message : String(err),
                };
              }
            }),
          );
          hostReply = JSON.stringify({ responses });
          continue;
        }

        throw new Error(`Unexpected effect kind from lebop.wasm`);
      }
      throw new Error("lebop session exceeded maximum step budget");
    } finally {
      if (!this.poisoned) {
        try {
          this.exports.lebop_session_destroy(handle);
        } catch (err) {
          if (err instanceof WebAssembly.RuntimeError) this.poisoned = true;
        }
      }
    }
  }
}
