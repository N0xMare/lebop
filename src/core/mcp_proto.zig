const std = @import("std");
const version = @import("version.zig");
const errors = @import("errors.zig");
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

pub const McpContext = struct {
    profile: ops.Profile = .core,
    read_only_policy: bool = false,
    token: []const u8 = "",
    api_url: []const u8 = version.DEFAULT_LINEAR_API_URL,
    workspace: ?[]const u8 = null,
};

/// Parse one incoming JSON-RPC 2.0 request line and either return an immediate response
/// or a `Session` start request for `tools/call`.
pub fn handleRequest(
    gpa: std.mem.Allocator,
    line: []const u8,
    ctx: McpContext,
) !McpDispatch {
    var parsed = std.json.parseFromSlice(std.json.Value, gpa, line, .{}) catch {
        return .{ .immediate = try formatJsonRpcError(gpa, "null", -32700, "Parse error") };
    };
    defer parsed.deinit();

    if (parsed.value != .object) {
        return .{ .immediate = try formatJsonRpcError(gpa, "null", -32600, "Invalid Request") };
    }
    const obj = parsed.value.object;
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
    var id_buf: std.Io.Writer.Allocating = .init(gpa);
    defer id_buf.deinit();
    try std.json.Stringify.value(id_val, .{}, &id_buf.writer);
    const id_raw = id_buf.written();

    if (std.mem.eql(u8, method, "initialize")) {
        const requested_proto = blk: {
            if (obj.get("params")) |pv| {
                if (pv == .object) {
                    if (pv.object.get("protocolVersion")) |vv| {
                        if (vv == .string) break :blk vv.string;
                    }
                }
            }
            break :blk version.MCP_PROTOCOL_VERSION;
        };
        const negotiated = negotiateProtocol(requested_proto);
        var out: std.Io.Writer.Allocating = .init(gpa);
        errdefer out.deinit();
        var jw: std.json.Stringify = .{ .writer = &out.writer };
        try jw.beginObject();
        try jw.objectField("jsonrpc");
        try jw.write("2.0");
        try jw.objectField("id");
        try jw.beginWriteRaw();
        try jw.writer.writeAll(id_raw);
        jw.endWriteRaw();
        try jw.objectField("result");
        try jw.beginObject();
        try jw.objectField("protocolVersion");
        try jw.write(negotiated);
        try jw.objectField("capabilities");
        try jw.beginObject();
        try jw.objectField("tools");
        try jw.beginObject();
        try jw.endObject();
        try jw.endObject();
        try jw.objectField("serverInfo");
        try jw.beginObject();
        try jw.objectField("name");
        try jw.write("lebop");
        try jw.objectField("version");
        try jw.write(version.VERSION);
        try jw.endObject();
        try jw.endObject();
        try jw.endObject();
        return .{ .immediate = try out.toOwnedSlice() };
    }

    if (std.mem.eql(u8, method, "ping")) {
        return .{ .immediate = try std.fmt.allocPrint(gpa, "{{\"jsonrpc\":\"2.0\",\"id\":{s},\"result\":{{}}}}", .{id_raw}) };
    }

    if (std.mem.eql(u8, method, "tools/list")) {
        var out: std.Io.Writer.Allocating = .init(gpa);
        errdefer out.deinit();
        var jw: std.json.Stringify = .{ .writer = &out.writer };
        try jw.beginObject();
        try jw.objectField("jsonrpc");
        try jw.write("2.0");
        try jw.objectField("id");
        try jw.beginWriteRaw();
        try jw.writer.writeAll(id_raw);
        jw.endWriteRaw();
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
            const err_text = try formatToolNotFoundEnvelope(gpa, "missing params");
            defer gpa.free(err_text);
            return .{ .immediate = try wrapToolResult(gpa, id_raw, err_text, true) };
        };
        if (params != .object) {
            const err_text = try formatToolNotFoundEnvelope(gpa, "invalid params");
            defer gpa.free(err_text);
            return .{ .immediate = try wrapToolResult(gpa, id_raw, err_text, true) };
        }
        const name_val = params.object.get("name") orelse {
            const err_text = try formatToolNotFoundEnvelope(gpa, "missing tool name");
            defer gpa.free(err_text);
            return .{ .immediate = try wrapToolResult(gpa, id_raw, err_text, true) };
        };
        if (name_val != .string) {
            const err_text = try formatToolNotFoundEnvelope(gpa, "invalid tool name");
            defer gpa.free(err_text);
            return .{ .immediate = try wrapToolResult(gpa, id_raw, err_text, true) };
        }
        const tool_name = name_val.string;
        const spec = ops.findByOpOrTool(tool_name) orelse {
            const msg = try std.fmt.allocPrint(gpa, "Tool {s} not found", .{tool_name});
            defer gpa.free(msg);
            const err_text = try formatToolNotFoundEnvelope(gpa, msg);
            defer gpa.free(err_text);
            return .{ .immediate = try wrapToolResult(gpa, id_raw, err_text, true) };
        };

        const args_val = params.object.get("arguments") orelse std.json.Value{ .object = .empty };
        // Build Session start JSON.
        var req_out: std.Io.Writer.Allocating = .init(gpa);
        errdefer req_out.deinit();
        var rw: std.json.Stringify = .{ .writer = &req_out.writer };
        try rw.beginObject();
        try rw.objectField("op");
        try rw.write(spec.op_name);
        try rw.objectField("surface");
        try rw.write("mcp");
        try rw.objectField("read_only");
        try rw.write(ctx.read_only_policy);
        try rw.objectField("api_url");
        try rw.write(ctx.api_url);
        if (ctx.token.len > 0) {
            try rw.objectField("token");
            try rw.write(ctx.token);
        }
        if (ctx.workspace) |ws| {
            try rw.objectField("workspace");
            try rw.write(ws);
        }
        try rw.objectField("arguments");
        try rw.write(args_val);
        try rw.endObject();

        return .{ .run_session = .{
            .id_raw_json = try gpa.dupe(u8, id_raw),
            .session_req_json = try req_out.toOwnedSlice(),
        } };
    }

    return .{ .immediate = try formatJsonRpcError(gpa, id_raw, -32601, "Method not found") };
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
    try jw.beginObject();
    try jw.objectField("jsonrpc");
    try jw.write("2.0");
    try jw.objectField("id");
    try jw.beginWriteRaw();
    try jw.writer.writeAll(id_raw_json);
    jw.endWriteRaw();
    try jw.objectField("result");
    try jw.beginObject();
    try jw.objectField("content");
    try jw.beginArray();
    try jw.beginObject();
    try jw.objectField("type");
    try jw.write("text");
    try jw.objectField("text");
    try jw.write(text_payload);
    try jw.endObject();
    try jw.endArray();
    if (is_error) {
        try jw.objectField("isError");
        try jw.write(true);
    }
    try jw.endObject();
    try jw.endObject();
    return out.toOwnedSlice();
}

fn formatToolNotFoundEnvelope(gpa: std.mem.Allocator, msg: []const u8) ![]u8 {
    var out: std.Io.Writer.Allocating = .init(gpa);
    errdefer out.deinit();
    var jw: std.json.Stringify = .{ .writer = &out.writer };
    try jw.beginObject();
    try jw.objectField("schema_version");
    try jw.write(version.SCHEMA_VERSION);
    try jw.objectField("ok");
    try jw.write(false);
    try jw.objectField("error");
    try errors.writeErrorObjectJson(errors.make(.not_found, msg, null), &jw);
    try jw.endObject();
    return out.toOwnedSlice();
}

fn formatJsonRpcError(gpa: std.mem.Allocator, id_raw: []const u8, code: i32, msg: []const u8) ![]u8 {
    var out: std.Io.Writer.Allocating = .init(gpa);
    errdefer out.deinit();
    var jw: std.json.Stringify = .{ .writer = &out.writer };
    try jw.beginObject();
    try jw.objectField("jsonrpc");
    try jw.write("2.0");
    try jw.objectField("id");
    try jw.beginWriteRaw();
    try jw.writer.writeAll(id_raw);
    jw.endWriteRaw();
    try jw.objectField("error");
    try jw.beginObject();
    try jw.objectField("code");
    try jw.write(code);
    try jw.objectField("message");
    try jw.write(msg);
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
}
