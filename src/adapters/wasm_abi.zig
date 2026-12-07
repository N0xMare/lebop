const std = @import("std");
const core = @import("lebop_core");

const alloc = std.heap.wasm_allocator;

const SESSION_POOL_CAP: usize = 4;
const SESSION_POOL_RETAIN_LIMIT: usize = 256 * 1024;

const SessionSlot = struct {
    in_use: bool = false,
    session: ?*core.session.Session = null,
    arena: std.heap.ArenaAllocator = std.heap.ArenaAllocator.init(alloc),
};

var session_pool: [SESSION_POOL_CAP]SessionSlot = @splat(.{});

fn packSlice(slice: []const u8) u64 {
    const ptr_u32: u32 = @intCast(@intFromPtr(slice.ptr));
    const len_u32: u32 = @intCast(slice.len);
    return (@as(u64, ptr_u32) << 32) | @as(u64, len_u32);
}

/// Allocate host-managed UTF-8 buffer inside Wasm linear memory.
export fn lebop_alloc(len: usize) ?[*]u8 {
    if (len == 0) return null;
    const slice = alloc.alloc(u8, len) catch return null;
    return slice.ptr;
}

/// Free host-managed buffer allocated via `lebop_alloc` or returned by
/// `lebop_manifest` / `lebop_ingest_webhook` / `lebop_ingest_webhook_raw`.
export fn lebop_free(ptr: ?[*]u8, len: usize) void {
    const p = ptr orelse return;
    if (len == 0) return;
    alloc.free(p[0..len]);
}

/// Return MCP/Plak tool manifest JSON for `profile` (`compact` | `core` | `full`).
/// For `full`, also includes canonical `op_aliases` derived directly from `core.ops.ALL_OPS`.
/// Caller frees returned slice via `lebop_free`.
export fn lebop_manifest(profile_ptr: ?[*]const u8, profile_len: usize) u64 {
    const profile_str: ?[]const u8 = if (profile_ptr != null and profile_len > 0)
        profile_ptr.?[0..profile_len]
    else
        null;
    const profile = core.ops.Profile.parse(profile_str) orelse .core;

    var arena_impl = std.heap.ArenaAllocator.init(alloc);
    defer arena_impl.deinit();
    const arena = arena_impl.allocator();

    var out: std.Io.Writer.Allocating = .init(arena);
    var jw: std.json.Stringify = .{ .writer = &out.writer };
    var ow = core.json_util.ObjWriter.init(&jw);
    jw.beginObject() catch return 0;
    ow.kvUsize("schema_version", core.version.SCHEMA_VERSION) catch return 0;
    ow.kvStr("version", core.version.VERSION) catch return 0;
    ow.kvStr("profile", @tagName(profile)) catch return 0;
    jw.objectField("tools") catch return 0;
    core.ops.writeToolsArrayJson(profile, false, &jw) catch return 0;
    if (profile == .full) {
        jw.objectField("op_aliases") catch return 0;
        jw.beginObject() catch return 0;
        for (&core.ops.ALL_OPS) |*op| {
            ow.kvStr(op.op_name, op.op_name) catch return 0;
            if (op.mcp_tool.len > 0 and !std.mem.eql(u8, op.mcp_tool, op.op_name)) {
                ow.kvStr(op.mcp_tool, op.op_name) catch return 0;
            }
        }
        inline for (.{ "get_viewer", "create_relation", "validate_plan" }) |alias| {
            if (core.ops.findByOpOrTool(alias)) |op| {
                ow.kvStr(alias, op.op_name) catch return 0;
            }
        }
        jw.endObject() catch return 0;
    }
    jw.endObject() catch return 0;

    const bytes = alloc.dupe(u8, out.written()) catch return 0;
    return packSlice(bytes);
}

/// Create an isolated, per-invocation `Session` backed by a pooled `ArenaAllocator`
/// (reusing up to `SESSION_POOL_CAP` pre-heated 256 KiB arenas to eliminate `BrkAllocator`
/// slab fragmentation, falling back to heap `Session.create` when all slots are in flight).
/// Returns an opaque non-zero handle (`u32` pointer in wasm32) or 0 on allocation failure.
export fn lebop_session_start(req_ptr: ?[*]const u8, req_len: usize) u32 {
    const slice: []const u8 = if (req_ptr != null and req_len > 0) req_ptr.?[0..req_len] else "{}";

    for (&session_pool) |*slot| {
        if (!slot.in_use) {
            slot.in_use = true;
            const sess = core.session.Session.create(slot.arena.allocator(), slice) catch {
                slot.session = null;
                slot.in_use = false;
                _ = slot.arena.reset(.{ .retain_with_limit = SESSION_POOL_RETAIN_LIMIT });
                return 0;
            };
            slot.session = sess;
            const handle: u32 = @intCast(@intFromPtr(sess));
            std.debug.assert(handle != 0);
            return handle;
        }
    }

    const sess = core.session.Session.create(alloc, slice) catch return 0;
    const handle: u32 = @intCast(@intFromPtr(sess));
    std.debug.assert(handle != 0);
    return handle;
}

/// Advance the session FSM with optional host HTTP/sleep reply JSON.
/// Returned Effect JSON slice is owned by the session arena (valid until `lebop_session_destroy`).
export fn lebop_session_step(handle: u32, reply_ptr: ?[*]const u8, reply_len: usize) u64 {
    if (handle == 0) return 0;
    const sess: *core.session.Session = @ptrFromInt(handle);
    const reply: []const u8 = if (reply_ptr != null and reply_len > 0) reply_ptr.?[0..reply_len] else "";
    const effect = sess.step(reply) catch return 0;
    return packSlice(effect);
}

/// Zero-escape single-response HTTP fast path driving `Session.stepTyped` directly with raw UTF-8 body bytes.
/// `headers_ptr` optionally carries compact JSON `[["name","value"],...]` (or `null`/0).
/// Returned Effect JSON slice is owned by the session arena (valid until `lebop_session_destroy`).
export fn lebop_session_step_http(
    handle: u32,
    req_id: u32,
    status: u16,
    headers_ptr: ?[*]const u8,
    headers_len: usize,
    body_ptr: ?[*]const u8,
    body_len: usize,
) u64 {
    if (handle == 0) return 0;
    const sess: *core.session.Session = @ptrFromInt(handle);
    const arena = sess.arena_impl.allocator();

    var parsed_headers: []const core.ports.Header = &.{};
    if (headers_ptr != null and headers_len > 0) {
        const hdr_json = headers_ptr.?[0..headers_len];
        if (core.json_util.parseValueLeaky(arena, hdr_json)) |val| {
            if (val == .array and val.array.items.len > 0) {
                var list: std.ArrayList(core.ports.Header) = .empty;
                for (val.array.items) |entry| {
                    if (entry == .array and entry.array.items.len >= 2) {
                        const n = entry.array.items[0];
                        const v = entry.array.items[1];
                        if (n == .string and v == .string) {
                            list.append(arena, .{ .name = n.string, .value = v.string }) catch return 0;
                        }
                    } else if (entry == .object) {
                        const n = core.json_util.getStr(entry.object, "name") orelse continue;
                        const v = core.json_util.getStr(entry.object, "value") orelse continue;
                        list.append(arena, .{ .name = n, .value = v }) catch return 0;
                    }
                }
                parsed_headers = list.items;
            }
        } else |err| switch (err) {
            error.OutOfMemory => return 0,
            else => {},
        }
    }

    const raw_body: []const u8 = if (body_ptr != null and body_len > 0)
        body_ptr.?[0..body_len]
    else
        "";

    const resp = [_]core.ports.HttpResponse{.{
        .id = req_id,
        .status = status,
        .headers = parsed_headers,
        .body = raw_body,
    }};
    const eff = sess.stepTyped(.{
        .http_responses = .{
            .responses = &resp,
            .now_ms = 0,
        },
    }) catch return 0;
    const effect_json = core.ports.writeEffectJson(arena, eff) catch return 0;
    return packSlice(effect_json);
}

/// Destroy a session handle and reclaim its arena (returning pooled slots to `session_pool`).
export fn lebop_session_destroy(handle: u32) void {
    if (handle == 0) return;
    const sess: *core.session.Session = @ptrFromInt(handle);

    for (&session_pool) |*slot| {
        if (slot.in_use and slot.session == sess) {
            slot.session = null;
            slot.in_use = false;
            _ = slot.arena.reset(.{ .retain_with_limit = SESSION_POOL_RETAIN_LIMIT });
            return;
        }
    }

    sess.destroy();
}

fn finishWebhookIngest(
    arena: std.mem.Allocator,
    obj: std.json.ObjectMap,
    raw_body: []const u8,
) u64 {
    const secret = core.json_util.getStr(obj, "secret") orelse "";
    const sig = core.json_util.getStr(obj, "signature") orelse "";
    const delivery_id = core.json_util.getStr(obj, "delivery_id");
    const event_header = core.json_util.getStr(obj, "event_header");
    const now_ms: ?i64 = if (obj.get("now_ms")) |v| core.json_util.parseEpochMs(v) else null;

    const res_arena = core.webhook.ingestWebhookJson(arena, .{
        .secret = secret,
        .signature = sig,
        .delivery_id = delivery_id,
        .event_header = event_header,
        .now_ms = now_ms,
        .raw_body = raw_body,
    }) catch return 0;

    const out = alloc.dupe(u8, res_arena) catch return 0;
    return packSlice(out);
}

/// Pure sync webhook verification + normalization (HMAC-SHA256 + replay window + canonical issue_shell).
/// Input JSON: `{"secret","signature","delivery_id?","event_header?","now_ms?","raw_body"}`.
/// Caller frees returned slice via `lebop_free`.
export fn lebop_ingest_webhook(req_ptr: ?[*]const u8, req_len: usize) u64 {
    if (req_ptr == null or req_len == 0) return 0;
    const raw = req_ptr.?[0..req_len];

    var arena_impl = std.heap.ArenaAllocator.init(alloc);
    defer arena_impl.deinit();
    const arena = arena_impl.allocator();

    const parsed = core.json_util.parseValueLeaky(arena, raw) catch return 0;
    if (parsed != .object) return 0;
    const obj = parsed.object;
    const body = core.json_util.getStr(obj, "raw_body") orelse "";

    return finishWebhookIngest(arena, obj, body);
}

/// Zero-escape webhook verification + normalization accepting raw webhook body bytes directly.
/// `meta_ptr` carries tiny JSON `{"secret","signature","delivery_id?","event_header?","now_ms?"}`.
/// Caller frees returned slice via `lebop_free`.
export fn lebop_ingest_webhook_raw(
    meta_ptr: ?[*]const u8,
    meta_len: usize,
    body_ptr: ?[*]const u8,
    body_len: usize,
) u64 {
    if (meta_ptr == null or meta_len == 0) return 0;
    const meta_raw = meta_ptr.?[0..meta_len];
    const body_raw: []const u8 = if (body_ptr != null and body_len > 0)
        body_ptr.?[0..body_len]
    else
        "";

    var arena_impl = std.heap.ArenaAllocator.init(alloc);
    defer arena_impl.deinit();
    const arena = arena_impl.allocator();

    const parsed = core.json_util.parseValueLeaky(arena, meta_raw) catch return 0;
    if (parsed != .object) return 0;

    return finishWebhookIngest(arena, parsed.object, body_raw);
}
