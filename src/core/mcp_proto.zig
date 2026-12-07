const std = @import("std");
const version = @import("version.zig");
const json_util = @import("json_util.zig");
const ops = @import("ops.zig");
const session = @import("session.zig");

pub const McpDispatch = union(enum) {
    /// No response should be sent (JSON-RPC notification).
    none,
    /// Immediate JSON-RPC 2.0 response line (e.g., initialize, ping, tools/list, error).
    immediate: []u8,
    /// Tool execution requires stepping a `Session` through the host transport driver.
    run_session: struct {
        id_raw_json: []u8,
        session_req_json: []u8,
    },
};

/// Typed dispatch avoiding JSON re-serialization of `arguments` for native Zig hosts.
/// `run_session.start_req.args` borrows directly from the caller's parsed `std.json.Value`.
pub const TypedMcpDispatch = union(enum) {
    none,
    immediate: []u8,
    run_session: struct {
        id_raw_json: []u8,
        start_req: session.StartRequest,
    },
};

pub const McpContext = struct {
    profile: ops.Profile = .core,
    read_only_policy: bool = false,
    token: []const u8 = "",
    api_url: []const u8 = version.DEFAULT_LINEAR_API_URL,
    workspace: ?[]const u8 = null,
    now_ms: i64 = 0,
    rng_seed: u64 = 0,
};

/// Parse one incoming JSON-RPC 2.0 request line and either return an immediate response
/// or a `Session` start request for `tools/call`.
pub fn handleRequest(
    gpa: std.mem.Allocator,
    line: []const u8,
    ctx: McpContext,
) !McpDispatch {
    var parsed = json_util.parseValue(gpa, line) catch {
        return .{ .immediate = try formatJsonRpcError(gpa, "null", -32700, "Parse error") };
    };
    defer parsed.deinit();
    return handleParsedRequest(gpa, parsed.value, ctx);
}

/// Dispatch an already-parsed JSON-RPC 2.0 request value returning a typed `session.StartRequest`
/// directly (zero JSON re-serialization of `arguments`!).
pub fn handleParsedRequestTyped(
    gpa: std.mem.Allocator,
    val: std.json.Value,
    ctx: McpContext,
) !TypedMcpDispatch {
    if (val != .object) {
        return .{ .immediate = try formatJsonRpcError(gpa, "null", -32600, "Invalid Request") };
    }
    const obj = val.object;
    const method_val = obj.get("method") orelse {
        return .{ .immediate = try formatJsonRpcError(gpa, "null", -32600, "Missing method") };
    };
    if (method_val != .string) {
        return .{ .immediate = try formatJsonRpcError(gpa, "null", -32600, "Invalid method") };
    }
    const method = method_val.string;

    // Notifications omit `id` — return .none.
    const id_val = obj.get("id") orelse {
        return .none;
    };
    var id_raw: ?[]u8 = try json_util.writeValueAlloc(gpa, id_val, .{});
    defer if (id_raw) |buf| gpa.free(buf);
    const id_slice = id_raw.?;

    if (std.mem.eql(u8, method, "initialize")) {
        const requested_proto = json_util.getNestedStr(obj, "params", "protocolVersion") orelse version.MCP_PROTOCOL_VERSION;
        const negotiated = negotiateProtocol(requested_proto);
        var out: std.Io.Writer.Allocating = .init(gpa);
        errdefer out.deinit();
        var jw: std.json.Stringify = .{ .writer = &out.writer };
        var ow = json_util.ObjWriter.init(&jw);
        try jw.beginObject();
        try ow.kvStr("jsonrpc", "2.0");
        try ow.kvRaw("id", id_slice);
        try jw.objectField("result");
        try jw.beginObject();
        try ow.kvStr("protocolVersion", negotiated);
        try jw.objectField("capabilities");
        try jw.beginObject();
        try jw.objectField("tools");
        try jw.beginObject();
        try jw.endObject();
        try jw.endObject();
        try jw.objectField("serverInfo");
        try jw.beginObject();
        try ow.kvStr("name", "lebop");
        try ow.kvStr("version", version.VERSION);
        try jw.endObject();
        try jw.endObject();
        try jw.endObject();
        return .{ .immediate = try out.toOwnedSlice() };
    }

    if (std.mem.eql(u8, method, "ping")) {
        return .{ .immediate = try json_util.concatSlices(gpa, &.{ "{\"jsonrpc\":\"2.0\",\"id\":", id_slice, ",\"result\":{}}" }) };
    }

    if (std.mem.eql(u8, method, "tools/list")) {
        var out: std.Io.Writer.Allocating = .init(gpa);
        errdefer out.deinit();
        var jw: std.json.Stringify = .{ .writer = &out.writer };
        var ow = json_util.ObjWriter.init(&jw);
        try jw.beginObject();
        try ow.kvStr("jsonrpc", "2.0");
        try ow.kvRaw("id", id_slice);
        try jw.objectField("result");
        try jw.beginObject();
        try jw.objectField("tools");
        try ops.writeToolsArrayJson(ctx.profile, ctx.read_only_policy, &jw);
        try jw.endObject();
        try jw.endObject();
        return .{ .immediate = try out.toOwnedSlice() };
    }

    if (std.mem.eql(u8, method, "tools/call")) {
        const params = obj.get("params") orelse {
            const err_text = try json_util.errJson(gpa, .not_found, "missing params", null);
            defer gpa.free(err_text);
            return .{ .immediate = try wrapToolResult(gpa, id_slice, err_text, true) };
        };
        if (params != .object) {
            const err_text = try json_util.errJson(gpa, .not_found, "invalid params", null);
            defer gpa.free(err_text);
            return .{ .immediate = try wrapToolResult(gpa, id_slice, err_text, true) };
        }
        const name_val = params.object.get("name") orelse {
            const err_text = try json_util.errJson(gpa, .not_found, "missing tool name", null);
            defer gpa.free(err_text);
            return .{ .immediate = try wrapToolResult(gpa, id_slice, err_text, true) };
        };
        if (name_val != .string) {
            const err_text = try json_util.errJson(gpa, .not_found, "invalid tool name", null);
            defer gpa.free(err_text);
            return .{ .immediate = try wrapToolResult(gpa, id_slice, err_text, true) };
        }
        const tool_name = name_val.string;
        const spec = ops.findByOpOrTool(tool_name) orelse {
            const msg = try json_util.concatSlices(gpa, &.{ "Tool ", tool_name, " not found" });
            defer gpa.free(msg);
            const err_text = try json_util.errJson(gpa, .not_found, msg, null);
            defer gpa.free(err_text);
            return .{ .immediate = try wrapToolResult(gpa, id_slice, err_text, true) };
        };

        const args_val = params.object.get("arguments") orelse std.json.Value{ .object = .empty };
        const owned_id = id_raw.?;
        id_raw = null;
        return .{ .run_session = .{
            .id_raw_json = owned_id,
            .start_req = .{
                .op_name = spec.op_name,
                .args = args_val,
                .token = ctx.token,
                .workspace = ctx.workspace,
                .api_url = ctx.api_url,
                .surface = .mcp,
                .read_only_policy = ctx.read_only_policy,
                .now_ms = ctx.now_ms,
                .rng_seed = ctx.rng_seed,
            },
        } };
    }

    return .{ .immediate = try formatJsonRpcError(gpa, id_slice, -32601, "Method not found") };
}

/// Dispatch an already-parsed JSON-RPC 2.0 request value (backward-compatible JSON `session_req_json` wrapper).
pub fn handleParsedRequest(
    gpa: std.mem.Allocator,
    val: std.json.Value,
    ctx: McpContext,
) !McpDispatch {
    const typed = try handleParsedRequestTyped(gpa, val, ctx);
    return switch (typed) {
        .none => .none,
        .immediate => |buf| .{ .immediate = buf },
        .run_session => |job| blk: {
            errdefer gpa.free(job.id_raw_json);
            var req_out: std.Io.Writer.Allocating = .init(gpa);
            errdefer req_out.deinit();
            var rw: std.json.Stringify = .{ .writer = &req_out.writer };
            var row = json_util.ObjWriter.init(&rw);
            try rw.beginObject();
            try row.kvStr("op", job.start_req.op_name);
            try row.kvStr("surface", "mcp");
            try row.kvBool("read_only", job.start_req.read_only_policy);
            try row.kvStr("api_url", job.start_req.api_url);
            if (job.start_req.token.len > 0) try row.kvStr("token", job.start_req.token);
            try row.kvOptStr("workspace", job.start_req.workspace);
            try row.kvVal("arguments", job.start_req.args);
            try rw.endObject();
            break :blk .{ .run_session = .{
                .id_raw_json = job.id_raw_json,
                .session_req_json = try req_out.toOwnedSlice(),
            } };
        },
    };
}

/// Wrap a terminal `Session` payload (compact JSON string) into an MCP JSON-RPC `tools/call` result.
pub fn wrapToolResult(
    gpa: std.mem.Allocator,
    id_raw_json: []const u8,
    text_payload: []const u8,
    is_error: bool,
) ![]u8 {
    var out: std.Io.Writer.Allocating = .init(gpa);
    errdefer out.deinit();
    var jw: std.json.Stringify = .{ .writer = &out.writer };
    var ow = json_util.ObjWriter.init(&jw);
    try jw.beginObject();
    try ow.kvStr("jsonrpc", "2.0");
    try ow.kvRaw("id", id_raw_json);
    try jw.objectField("result");
    try jw.beginObject();
    try jw.objectField("content");
    try jw.beginArray();
    try jw.beginObject();
    try ow.kvStr("type", "text");
    try ow.kvStr("text", text_payload);
    try jw.endObject();
    try jw.endArray();
    if (is_error) try ow.kvBool("isError", true);
    try jw.endObject();
    try jw.endObject();
    return out.toOwnedSlice();
}

fn formatJsonRpcError(gpa: std.mem.Allocator, id_raw: []const u8, code: i32, msg: []const u8) ![]u8 {
    var out: std.Io.Writer.Allocating = .init(gpa);
    errdefer out.deinit();
    var jw: std.json.Stringify = .{ .writer = &out.writer };
    var ow = json_util.ObjWriter.init(&jw);
    try jw.beginObject();
    try ow.kvStr("jsonrpc", "2.0");
    try ow.kvRaw("id", id_raw);
    try jw.objectField("error");
    try jw.beginObject();
    try ow.kvInt("code", code);
    try ow.kvStr("message", msg);
    try jw.endObject();
    try jw.endObject();
    return out.toOwnedSlice();
}

fn negotiateProtocol(requested: []const u8) []const u8 {
    const supported = [_][]const u8{ "2024-11-05", "2025-03-26", "2025-06-18" };
    for (supported) |p| {
        if (std.mem.eql(u8, requested, p)) return p;
    }
    return version.MCP_PROTOCOL_VERSION;
}

test "MCP initialize, tools/list compact/core, and unknown-tool error contract" {
    const gpa = std.testing.allocator;

    // 1. initialize handshake
    const d1 = try handleRequest(gpa,
        \\{"jsonrpc":"2.0","id":1,"method":"initialize","params":{"protocolVersion":"2024-11-05","capabilities":{},"clientInfo":{"name":"test","version":"1"}}}
    , .{});
    defer gpa.free(d1.immediate);
    try std.testing.expect(std.mem.find(u8, d1.immediate, "\"protocolVersion\":\"2024-11-05\"") != null);
    try std.testing.expect(std.mem.find(u8, d1.immediate, "\"name\":\"lebop\"") != null);

    // 2. compact profile exposes 3 meta tools
    const d2 = try handleRequest(gpa,
        \\{"jsonrpc":"2.0","id":2,"method":"tools/list"}
    , .{ .profile = .compact });
    defer gpa.free(d2.immediate);
    try std.testing.expect(std.mem.find(u8, d2.immediate, "\"lebop_catalog\"") != null);
    try std.testing.expect(std.mem.find(u8, d2.immediate, "\"lebop_schema\"") != null);
    try std.testing.expect(std.mem.find(u8, d2.immediate, "\"lebop_call\"") != null);

    // 3. unknown tool returns isError: true with structured not_found envelope (never -32602)
    const d3 = try handleRequest(gpa,
        \\{"jsonrpc":"2.0","id":3,"method":"tools/call","params":{"name":"does_not_exist","arguments":{}}}
    , .{});
    defer gpa.free(d3.immediate);
    try std.testing.expect(std.mem.find(u8, d3.immediate, "\"isError\":true") != null);
    try std.testing.expect(std.mem.find(u8, d3.immediate, "not_found") != null);

    // 4. notification returns .none
    const d4 = try handleRequest(gpa,
        \\{"jsonrpc":"2.0","method":"notifications/initialized"}
    , .{});
    try std.testing.expect(d4 == .none);

    // 5. tools/call lint_text runs synchronously via Session
    const d5 = try handleRequest(gpa,
        \\{"jsonrpc":"2.0","id":5,"method":"tools/call","params":{"name":"lint_text","arguments":{"content":"hi\n---","fix":true}}}
    , .{ .profile = .full });
    defer {
        gpa.free(d5.run_session.id_raw_json);
        gpa.free(d5.run_session.session_req_json);
    }
    const sess = try session.Session.create(gpa, d5.run_session.session_req_json);
    defer sess.destroy();
    const eff = try sess.step("");
    try std.testing.expect(std.mem.find(u8, eff, "\"kind\":\"done\"") != null);

    // 6. handleParsedRequestTyped dispatches directly to Session.createTyped + stepTyped (zero args re-serialization)
    var parsed6 = try json_util.parseValue(gpa,
        \\{"jsonrpc":"2.0","id":6,"method":"tools/call","params":{"name":"lint_text","arguments":{"content":"hi\n---","fix":true}}}
    );
    defer parsed6.deinit();
    const d6 = try handleParsedRequestTyped(gpa, parsed6.value, .{ .profile = .full, .now_ms = 1234, .rng_seed = 77 });
    defer gpa.free(d6.run_session.id_raw_json);
    try std.testing.expectEqualStrings("6", d6.run_session.id_raw_json);
    try std.testing.expectEqual(@as(i64, 1234), d6.run_session.start_req.now_ms);
    try std.testing.expectEqual(@as(u64, 77), d6.run_session.start_req.rng_seed);
    const tsess = try session.Session.createTyped(gpa, d6.run_session.start_req);
    defer tsess.destroy();
    const teff = try tsess.stepTyped(.start);
    try std.testing.expect(teff == .done);
    try std.testing.expect(std.mem.find(u8, teff.done, "\"fixed\":true") != null);
}
