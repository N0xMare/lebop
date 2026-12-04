const std = @import("std");
const core = @import("lebop_core");

const alloc = std.heap.wasm_allocator;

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

/// Free host-managed buffer allocated via `lebop_alloc` or returned by `lebop_manifest` / `lebop_ingest_webhook`.
export fn lebop_free(ptr: ?[*]u8, len: usize) void {
    const p = ptr orelse return;
    if (len == 0) return;
    alloc.free(p[0..len]);
}

/// Return MCP/Plak tool manifest JSON for `profile` (`compact` | `core` | `full`).
/// Caller frees returned slice via `lebop_free`.
export fn lebop_manifest(profile_ptr: ?[*]const u8, profile_len: usize) u64 {
    const profile_str: ?[]const u8 = if (profile_ptr != null and profile_len > 0)
        profile_ptr.?[0..profile_len]
    else
        null;
    const profile = core.ops.Profile.parse(profile_str) orelse .core;

    var out: std.Io.Writer.Allocating = .init(alloc);
    var ok = false;
    defer if (!ok) out.deinit();
    var jw: std.json.Stringify = .{ .writer = &out.writer };
    jw.beginObject() catch return 0;
    jw.objectField("schema_version") catch return 0;
    jw.write(core.version.SCHEMA_VERSION) catch return 0;
    jw.objectField("version") catch return 0;
    jw.write(core.version.VERSION) catch return 0;
    jw.objectField("profile") catch return 0;
    jw.write(@tagName(profile)) catch return 0;
    jw.objectField("tools") catch return 0;
    core.ops.writeToolsArrayJson(profile, false, &jw) catch return 0;
    jw.endObject() catch return 0;

    const bytes = out.toOwnedSlice() catch return 0;
    ok = true;
    return packSlice(bytes);
}

/// Create an isolated, per-invocation `Session` owning its own `ArenaAllocator`.
/// Returns an opaque non-zero handle (`u32` pointer in wasm32) or 0 on allocation failure.
export fn lebop_session_start(req_ptr: ?[*]const u8, req_len: usize) u32 {
    const slice: []const u8 = if (req_ptr != null and req_len > 0) req_ptr.?[0..req_len] else "{}";
    const sess = core.session.Session.create(alloc, slice) catch return 0;
    return @intCast(@intFromPtr(sess));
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

/// Destroy a session handle and reclaim its entire `ArenaAllocator`.
export fn lebop_session_destroy(handle: u32) void {
    if (handle == 0) return;
    const sess: *core.session.Session = @ptrFromInt(handle);
    sess.destroy();
}

/// Pure sync webhook verification + normalization (HMAC-SHA256 + replay window + mirror action).
/// Input JSON: `{"secret","signature","delivery_id?","event_header?","now_ms?","raw_body"}`.
/// Caller frees returned slice via `lebop_free`.
export fn lebop_ingest_webhook(req_ptr: ?[*]const u8, req_len: usize) u64 {
    if (req_ptr == null or req_len == 0) return 0;
    const raw = req_ptr.?[0..req_len];

    var parsed = std.json.parseFromSlice(std.json.Value, alloc, raw, .{}) catch return 0;
    defer parsed.deinit();
    if (parsed.value != .object) return 0;
    const obj = parsed.value.object;

    const secret = getStr(obj, "secret") orelse "";
    const sig = getStr(obj, "signature") orelse "";
    const body = getStr(obj, "raw_body") orelse "";
    const delivery_id = getStr(obj, "delivery_id");
    const event_header = getStr(obj, "event_header");
    const now_ms: ?i64 = blk: {
        const v = obj.get("now_ms") orelse break :blk null;
        break :blk switch (v) {
            .integer => |n| n,
            .float => |f| @intFromFloat(f),
            else => null,
        };
    };

    const res = core.webhook.ingestWebhookJson(alloc, .{
        .secret = secret,
        .signature = sig,
        .delivery_id = delivery_id,
        .event_header = event_header,
        .now_ms = now_ms,
        .raw_body = body,
    }) catch return 0;
    return packSlice(res);
}

fn getStr(obj: std.json.ObjectMap, key: []const u8) ?[]const u8 {
    const v = obj.get(key) orelse return null;
    return switch (v) {
        .string => |s| s,
        else => null,
    };
}
