const std = @import("std");
const version = @import("version.zig");
const json_util = @import("json_util.zig");
const ops = @import("ops.zig");
const session = @import("session.zig");

pub const ProtocolEra = enum {
    auto,
    legacy,
    modern_2026,
};

pub const MetaProtocolVersion = union(enum) {
    absent,
    invalid_type,
    present: []const u8,
};

pub const META_PROTOCOL_VERSION_KEY: []const u8 = "io.modelcontextprotocol/protocolVersion";
pub const META_SERVER_INFO_KEY: []const u8 = "io.modelcontextprotocol/serverInfo";

const JSONRPC_PREFIX: []const u8 = "{\"jsonrpc\":\"2.0\",\"id\":";

const DISCOVER_INSTRUCTIONS: []const u8 =
    "Linear control plane for agents. Start with explore_linear_workspace or list_issues; use compact profile meta-tools (lebop_catalog, lebop_schema, lebop_call) for progressive discovery.";

fn assertSafeJsonLiteral(comptime s: []const u8) void {
    comptime {
        for (s) |c| {
            if (c < 0x20 or c > 0x7e or c == '"' or c == '\\') {
                @compileError("comptime JSON literal requires escaping: " ++ s);
            }
        }
    }
}

fn comptimeJoin(comptime items: []const []const u8, comptime sep: []const u8) []const u8 {
    comptime {
        var out: []const u8 = "";
        for (items, 0..) |item, i| {
            if (i > 0) out = out ++ sep;
            out = out ++ item;
        }
        return out;
    }
}

fn comptimeJsonStrArray(comptime items: []const []const u8) []const u8 {
    comptime {
        var out: []const u8 = "[";
        for (items, 0..) |item, i| {
            assertSafeJsonLiteral(item);
            if (i > 0) out = out ++ ",";
            out = out ++ "\"" ++ item ++ "\"";
        }
        return out ++ "]";
    }
}

fn comptimeUintStr(comptime n: u64) []const u8 {
    comptime {
        if (n == 0) return "0";
        var v = n;
        var out: []const u8 = "";
        while (v > 0) : (v /= 10) {
            const d: [1]u8 = .{@intCast('0' + (v % 10))};
            out = &d ++ out;
        }
        return out;
    }
}

comptime {
    assertSafeJsonLiteral(version.VERSION);
    assertSafeJsonLiteral(version.MCP_MODERN_PROTOCOL_VERSION);
    assertSafeJsonLiteral(META_SERVER_INFO_KEY);
    assertSafeJsonLiteral(DISCOVER_INSTRUCTIONS);
}

const SUPPORTED_ALL_JSON_ARRAY: []const u8 = comptimeJsonStrArray(version.SUPPORTED_ALL_VERSIONS);
const DISCOVERY_TTL_MS_STR: []const u8 = comptimeUintStr(version.DEFAULT_DISCOVERY_TTL_MS);

const MODERN_INIT_REJECT_MSG: []const u8 =
    "Method not found: initialize is not used in MCP " ++
    version.MCP_MODERN_PROTOCOL_VERSION ++
    "; supported versions: " ++
    comptimeJoin(version.SUPPORTED_ALL_VERSIONS, ", ");

const DISCOVER_RESULT_HEAD: []const u8 =
    ",\"result\":{\"resultType\":\"complete\",\"supportedVersions\":";
const DISCOVER_RESULT_TAIL: []const u8 =
    ",\"capabilities\":{\"tools\":{}},\"_meta\":{\"" ++
    META_SERVER_INFO_KEY ++
    "\":{\"name\":\"lebop\",\"version\":\"" ++
    version.VERSION ++
    "\"}},\"instructions\":\"" ++
    DISCOVER_INSTRUCTIONS ++
    "\",\"ttlMs\":" ++
    DISCOVERY_TTL_MS_STR ++
    ",\"cacheScope\":\"private\"}}";

const INIT_RESULT_MID: []const u8 = ",\"result\":{\"protocolVersion\":\"";
const INIT_RESULT_TAIL: []const u8 =
    "\",\"capabilities\":{\"tools\":{}},\"serverInfo\":{\"name\":\"lebop\",\"version\":\"" ++
    version.VERSION ++
    "\"}}}";

const TOOLS_LIST_MODERN_PREFIX: []const u8 =
    ",\"result\":{\"resultType\":\"complete\",\"ttlMs\":" ++
    DISCOVERY_TTL_MS_STR ++
    ",\"cacheScope\":\"private\",\"tools\":";
const TOOLS_LIST_LEGACY_PREFIX: []const u8 = ",\"result\":{\"tools\":";

const UNSUPPORTED_PROTO_PREFIX: []const u8 =
    ",\"error\":{\"code\":-32022,\"message\":\"Unsupported protocol version\",\"data\":{\"requested\":";

pub const McpDispatch = union(enum) {
    /// No response should be sent (JSON-RPC notification).
    none,
    /// Immediate JSON-RPC 2.0 response line (e.g., initialize, server/discover, ping, tools/list, error).
    immediate: []u8,
    /// Tool execution requires stepping a `Session` through the host transport driver.
    run_session: struct {
        id_raw_json: []u8,
        session_req_json: []u8,
        is_modern: bool = false,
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
        is_modern: bool = false,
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
    era: ProtocolEra = .auto,
};

/// Validate a JSON-RPC 2.0 request `id` value (`string | number | null`).
/// Rejects `.object`, `.array`, `.bool`, and `.float` in O(1) before serialization.
pub fn isValidJsonRpcId(v: std.json.Value) bool {
    return switch (v) {
        .string, .integer, .number_string, .null => true,
        .object, .array, .bool, .float => false,
    };
}

/// Inspect `params._meta["io.modelcontextprotocol/protocolVersion"]` in a single traversal.
pub fn inspectMetaProtocolVersion(obj: std.json.ObjectMap) MetaProtocolVersion {
    const meta = json_util.getNestedObj(obj, "params", "_meta") orelse return .absent;
    const v = meta.get(META_PROTOCOL_VERSION_KEY) orelse return .absent;
    return if (v == .string) .{ .present = v.string } else .invalid_type;
}

/// Comptime-constant `tools/list` JSON-RPC result prefix shared by `mcp_proto` and `mcp_stdio`.
pub fn toolsListResultPrefix(is_modern: bool) []const u8 {
    return if (is_modern) TOOLS_LIST_MODERN_PREFIX else TOOLS_LIST_LEGACY_PREFIX;
}

pub fn isSupportedModernVersion(v: []const u8) bool {
    for (version.SUPPORTED_MODERN_VERSIONS) |s| {
        if (std.mem.eql(u8, v, s)) return true;
    }
    return false;
}

pub fn isSupportedLegacyVersion(v: []const u8) bool {
    for (version.SUPPORTED_LEGACY_VERSIONS) |s| {
        if (std.mem.eql(u8, v, s)) return true;
    }
    return false;
}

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
pub noinline fn handleParsedRequestTyped(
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
    if (!isValidJsonRpcId(id_val)) {
        return .{ .immediate = try formatJsonRpcError(gpa, "null", -32600, "Invalid Request") };
    }
    var id_raw: ?[]u8 = try json_util.writeValueAlloc(gpa, id_val, .{});
    defer if (id_raw) |buf| gpa.free(buf);
    const id_slice = id_raw.?;

    const is_discover = std.mem.eql(u8, method, "server/discover");
    const effective_era: ProtocolEra = switch (inspectMetaProtocolVersion(obj)) {
        .invalid_type => return .{ .immediate = try formatJsonRpcError(gpa, id_slice, -32602, "Invalid params") },
        .present => |mp| blk: {
            if (!isSupportedModernVersion(mp)) {
                return .{ .immediate = try formatUnsupportedProtocolVersionError(gpa, id_slice, mp) };
            }
            break :blk .modern_2026;
        },
        .absent => if (is_discover or ctx.era == .modern_2026) .modern_2026 else .legacy,
    };
    const is_modern = effective_era == .modern_2026;

    if (is_discover) {
        return .{ .immediate = try json_util.concatSlices(gpa, &.{
            JSONRPC_PREFIX,
            id_slice,
            DISCOVER_RESULT_HEAD,
            SUPPORTED_ALL_JSON_ARRAY,
            DISCOVER_RESULT_TAIL,
        }) };
    }

    if (std.mem.eql(u8, method, "initialize")) {
        if (is_modern) {
            return .{ .immediate = try formatJsonRpcError(gpa, id_slice, -32601, MODERN_INIT_REJECT_MSG) };
        }
        const requested_proto = json_util.getNestedStr(obj, "params", "protocolVersion") orelse version.MCP_PROTOCOL_VERSION;
        const negotiated = negotiateProtocol(requested_proto);
        return .{ .immediate = try json_util.concatSlices(gpa, &.{
            JSONRPC_PREFIX,
            id_slice,
            INIT_RESULT_MID,
            negotiated,
            INIT_RESULT_TAIL,
        }) };
    }

    if (std.mem.eql(u8, method, "ping")) {
        const tail = if (is_modern) ",\"result\":{\"resultType\":\"complete\"}}" else ",\"result\":{}}";
        return .{ .immediate = try json_util.concatSlices(gpa, &.{ JSONRPC_PREFIX, id_slice, tail }) };
    }

    if (std.mem.eql(u8, method, "tools/list")) {
        var out: std.Io.Writer.Allocating = .init(gpa);
        errdefer out.deinit();
        try out.writer.writeAll(JSONRPC_PREFIX);
        try out.writer.writeAll(id_slice);
        try out.writer.writeAll(toolsListResultPrefix(is_modern));
        var jw: std.json.Stringify = .{ .writer = &out.writer };
        try ops.writeToolsArrayJson(ctx.profile, ctx.read_only_policy, &jw);
        try out.writer.writeAll("}}");
        return .{ .immediate = try out.toOwnedSlice() };
    }

    if (std.mem.eql(u8, method, "tools/call")) {
        const params = obj.get("params") orelse {
            return .{ .immediate = try toolNotFoundResult(gpa, id_slice, "missing params", is_modern) };
        };
        if (params != .object) {
            return .{ .immediate = try toolNotFoundResult(gpa, id_slice, "invalid params", is_modern) };
        }
        const name_val = params.object.get("name") orelse {
            return .{ .immediate = try toolNotFoundResult(gpa, id_slice, "missing tool name", is_modern) };
        };
        if (name_val != .string) {
            return .{ .immediate = try toolNotFoundResult(gpa, id_slice, "invalid tool name", is_modern) };
        }
        const tool_name = name_val.string;
        const spec = ops.findByOpOrTool(tool_name) orelse {
            const msg = try json_util.concatSlices(gpa, &.{ "Tool ", tool_name, " not found" });
            defer gpa.free(msg);
            return .{ .immediate = try toolNotFoundResult(gpa, id_slice, msg, is_modern) };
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
            .is_modern = is_modern,
        } };
    }

    return .{ .immediate = try formatJsonRpcError(gpa, id_slice, -32601, "Method not found") };
}

noinline fn toolNotFoundResult(
    gpa: std.mem.Allocator,
    id_slice: []const u8,
    msg: []const u8,
    is_modern: bool,
) ![]u8 {
    const err_text = try json_util.errJson(gpa, .not_found, msg, null);
    defer gpa.free(err_text);
    return wrapToolResultForEra(gpa, id_slice, err_text, true, is_modern);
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
                .is_modern = job.is_modern,
            } };
        },
    };
}

/// Wrap a terminal `Session` payload (compact JSON string) into an MCP JSON-RPC `tools/call` result
/// for either legacy (`2025-11-25` and earlier) or modern (`2026-07-28`) protocol era.
pub noinline fn wrapToolResultForEra(
    gpa: std.mem.Allocator,
    id_raw_json: []const u8,
    text_payload: []const u8,
    is_error: bool,
    is_modern: bool,
) ![]u8 {
    var out: std.Io.Writer.Allocating = .init(gpa);
    errdefer out.deinit();
    try out.writer.writeAll(JSONRPC_PREFIX);
    try out.writer.writeAll(id_raw_json);
    try out.writer.writeAll(if (is_modern) ",\"result\":{\"resultType\":\"complete\"," else ",\"result\":{");
    try out.writer.writeAll("\"content\":[{\"type\":\"text\",\"text\":");
    try std.json.Stringify.encodeJsonString(text_payload, .{}, &out.writer);
    try out.writer.writeAll(if (is_error) "}],\"isError\":true}}" else "}]}}");
    return out.toOwnedSlice();
}

/// Wrap a terminal `Session` payload (compact JSON string) into a legacy MCP JSON-RPC `tools/call` result.
pub fn wrapToolResult(
    gpa: std.mem.Allocator,
    id_raw_json: []const u8,
    text_payload: []const u8,
    is_error: bool,
) ![]u8 {
    return wrapToolResultForEra(gpa, id_raw_json, text_payload, is_error, false);
}

pub noinline fn formatJsonRpcError(gpa: std.mem.Allocator, id_raw: []const u8, code: i32, msg: []const u8) ![]u8 {
    var code_buf: [24]u8 = undefined;
    const code_str = json_util.fmtIntBuf(&code_buf, code);
    const quoted_msg = try json_util.jsonQuote(gpa, msg);
    defer gpa.free(quoted_msg);
    return json_util.concatSlices(gpa, &.{
        JSONRPC_PREFIX,
        id_raw,
        ",\"error\":{\"code\":",
        code_str,
        ",\"message\":",
        quoted_msg,
        "}}",
    });
}

noinline fn formatUnsupportedProtocolVersionError(gpa: std.mem.Allocator, id_raw: []const u8, requested: []const u8) ![]u8 {
    const quoted_req = try json_util.jsonQuote(gpa, requested);
    defer gpa.free(quoted_req);
    return json_util.concatSlices(gpa, &.{
        JSONRPC_PREFIX,
        id_raw,
        UNSUPPORTED_PROTO_PREFIX,
        quoted_req,
        ",\"supported\":",
        SUPPORTED_ALL_JSON_ARRAY,
        "}}}",
    });
}

fn negotiateProtocol(requested: []const u8) []const u8 {
    if (isSupportedLegacyVersion(requested)) return requested;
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

test "MCP 2026-07-28 server/discover, dual-era ping/tools/list/tools/call, negotiation, and error contracts" {
    const gpa = std.testing.allocator;

    // 1. server/discover emits exact 2026-07-28 DiscoverResult schema fields (both with modern _meta and in legacy era)
    {
        const d = try handleRequest(gpa,
            \\{"jsonrpc":"2.0","id":10,"method":"server/discover","params":{"_meta":{"io.modelcontextprotocol/protocolVersion":"2026-07-28"}}}
        , .{});
        defer gpa.free(d.immediate);
        var parsed = try json_util.parseValue(gpa, d.immediate);
        defer parsed.deinit();
        const res = json_util.getObj(parsed.value.object, "result").?;
        try std.testing.expectEqualStrings("complete", json_util.getStr(res, "resultType").?);
        try std.testing.expectEqual(@as(?i64, version.DEFAULT_DISCOVERY_TTL_MS), json_util.getInt(res, "ttlMs"));
        try std.testing.expectEqualStrings("private", json_util.getStr(res, "cacheScope").?);
        try std.testing.expectEqualStrings(DISCOVER_INSTRUCTIONS, json_util.getStr(res, "instructions").?);

        const sv = json_util.getArr(res, "supportedVersions").?;
        try std.testing.expectEqual(version.SUPPORTED_ALL_VERSIONS.len, sv.len);
        for (version.SUPPORTED_ALL_VERSIONS, sv) |expected, actual| {
            try std.testing.expectEqualStrings(expected, actual.string);
        }

        const caps = json_util.getObj(res, "capabilities").?;
        try std.testing.expect(json_util.getObj(caps, "tools") != null);

        const meta = json_util.getObj(res, "_meta").?;
        const sinfo = json_util.getObj(meta, META_SERVER_INFO_KEY).?;
        try std.testing.expectEqualStrings("lebop", json_util.getStr(sinfo, "name").?);
        try std.testing.expectEqualStrings(version.VERSION, json_util.getStr(sinfo, "version").?);

        // server/discover without _meta in .legacy era still emits modern DiscoverResult
        const d_leg = try handleRequest(gpa,
            \\{"jsonrpc":"2.0","id":11,"method":"server/discover"}
        , .{ .era = .legacy });
        defer gpa.free(d_leg.immediate);
        try std.testing.expect(std.mem.find(u8, d_leg.immediate, "\"resultType\":\"complete\"") != null);
        try std.testing.expect(std.mem.find(u8, d_leg.immediate, "\"supportedVersions\":[\"2026-07-28\"") != null);
    }

    // 2. initialize negotiates 2024-11-05, 2025-03-26, 2025-06-18, 2025-11-25, and falls back to 2025-11-25
    {
        const cases = [_]struct { req: []const u8, expected: []const u8 }{
            .{ .req = "{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"initialize\",\"params\":{\"protocolVersion\":\"2024-11-05\"}}", .expected = "2024-11-05" },
            .{ .req = "{\"jsonrpc\":\"2.0\",\"id\":2,\"method\":\"initialize\",\"params\":{\"protocolVersion\":\"2025-03-26\"}}", .expected = "2025-03-26" },
            .{ .req = "{\"jsonrpc\":\"2.0\",\"id\":3,\"method\":\"initialize\",\"params\":{\"protocolVersion\":\"2025-06-18\"}}", .expected = "2025-06-18" },
            .{ .req = "{\"jsonrpc\":\"2.0\",\"id\":4,\"method\":\"initialize\",\"params\":{\"protocolVersion\":\"2025-11-25\"}}", .expected = "2025-11-25" },
            .{ .req = "{\"jsonrpc\":\"2.0\",\"id\":5,\"method\":\"initialize\",\"params\":{\"protocolVersion\":\"2020-01-01\"}}", .expected = "2025-11-25" },
            .{ .req = "{\"jsonrpc\":\"2.0\",\"id\":6,\"method\":\"initialize\",\"params\":{}}", .expected = "2025-11-25" },
        };
        for (cases) |tc| {
            const d = try handleRequest(gpa, tc.req, .{});
            defer gpa.free(d.immediate);
            var parsed = try json_util.parseValue(gpa, d.immediate);
            defer parsed.deinit();
            const res = json_util.getObj(parsed.value.object, "result").?;
            try std.testing.expectEqualStrings(tc.expected, json_util.getStr(res, "protocolVersion").?);
            try std.testing.expect(res.get("resultType") == null);
        }
    }

    // 3. Modern vs Legacy ping
    {
        const p_leg = try handleRequest(gpa, "{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"ping\"}", .{ .era = .legacy });
        defer gpa.free(p_leg.immediate);
        try std.testing.expectEqualStrings("{\"jsonrpc\":\"2.0\",\"id\":1,\"result\":{}}", p_leg.immediate);

        const p_mod = try handleRequest(gpa, "{\"jsonrpc\":\"2.0\",\"id\":2,\"method\":\"ping\"}", .{ .era = .modern_2026 });
        defer gpa.free(p_mod.immediate);
        try std.testing.expectEqualStrings("{\"jsonrpc\":\"2.0\",\"id\":2,\"result\":{\"resultType\":\"complete\"}}", p_mod.immediate);
    }

    // 4. Modern vs Legacy tools/list
    {
        const tl_leg = try handleRequest(gpa, "{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"tools/list\"}", .{ .profile = .compact, .era = .legacy });
        defer gpa.free(tl_leg.immediate);
        try std.testing.expect(std.mem.find(u8, tl_leg.immediate, "\"resultType\"") == null);
        try std.testing.expect(std.mem.find(u8, tl_leg.immediate, "\"ttlMs\"") == null);

        const tl_mod = try handleRequest(gpa,
            \\{"jsonrpc":"2.0","id":2,"method":"tools/list","params":{"_meta":{"io.modelcontextprotocol/protocolVersion":"2026-07-28"}}}
        , .{ .profile = .compact });
        defer gpa.free(tl_mod.immediate);
        var parsed = try json_util.parseValue(gpa, tl_mod.immediate);
        defer parsed.deinit();
        const res = json_util.getObj(parsed.value.object, "result").?;
        try std.testing.expectEqualStrings("complete", json_util.getStr(res, "resultType").?);
        try std.testing.expectEqual(@as(?i64, version.DEFAULT_DISCOVERY_TTL_MS), json_util.getInt(res, "ttlMs"));
        try std.testing.expectEqualStrings("private", json_util.getStr(res, "cacheScope").?);
        try std.testing.expectEqual(@as(usize, 3), json_util.getArr(res, "tools").?.len);
    }

    // 5. Modern vs Legacy tools/call and wrapToolResultForEra
    {
        const tc_leg = try handleRequest(gpa,
            \\{"jsonrpc":"2.0","id":1,"method":"tools/call","params":{"name":"lint_text","arguments":{"content":"x"}}}
        , .{ .profile = .full, .era = .legacy });
        defer {
            gpa.free(tc_leg.run_session.id_raw_json);
            gpa.free(tc_leg.run_session.session_req_json);
        }
        try std.testing.expect(!tc_leg.run_session.is_modern);
        const wrapped_leg = try wrapToolResultForEra(gpa, tc_leg.run_session.id_raw_json, "{\"ok\":true}", false, tc_leg.run_session.is_modern);
        defer gpa.free(wrapped_leg);
        try std.testing.expect(std.mem.find(u8, wrapped_leg, "\"resultType\"") == null);

        const tc_mod = try handleRequest(gpa,
            \\{"jsonrpc":"2.0","id":2,"method":"tools/call","params":{"name":"lint_text","arguments":{"content":"x"},"_meta":{"io.modelcontextprotocol/protocolVersion":"2026-07-28"}}}
        , .{ .profile = .full });
        defer {
            gpa.free(tc_mod.run_session.id_raw_json);
            gpa.free(tc_mod.run_session.session_req_json);
        }
        try std.testing.expect(tc_mod.run_session.is_modern);
        const wrapped_mod = try wrapToolResultForEra(gpa, tc_mod.run_session.id_raw_json, "{\"ok\":true}", false, tc_mod.run_session.is_modern);
        defer gpa.free(wrapped_mod);
        try std.testing.expect(std.mem.find(u8, wrapped_mod, "\"resultType\":\"complete\"") != null);

        // Unknown tool in modern era also emits resultType: "complete" alongside isError: true
        const unk_mod = try handleRequest(gpa,
            \\{"jsonrpc":"2.0","id":3,"method":"tools/call","params":{"name":"does_not_exist","arguments":{}}}
        , .{ .era = .modern_2026 });
        defer gpa.free(unk_mod.immediate);
        try std.testing.expect(std.mem.find(u8, unk_mod.immediate, "\"resultType\":\"complete\"") != null);
        try std.testing.expect(std.mem.find(u8, unk_mod.immediate, "\"isError\":true") != null);
    }

    // 6. Unsupported modern _meta protocolVersion -> -32022 with data.requested and data.supported
    {
        const bad_ver = try handleRequest(gpa,
            \\{"jsonrpc":"2.0","id":99,"method":"tools/list","params":{"_meta":{"io.modelcontextprotocol/protocolVersion":"2099-01-01"}}}
        , .{});
        defer gpa.free(bad_ver.immediate);
        var parsed = try json_util.parseValue(gpa, bad_ver.immediate);
        defer parsed.deinit();
        const err_obj = json_util.getObj(parsed.value.object, "error").?;
        try std.testing.expectEqual(@as(?i64, -32022), json_util.getInt(err_obj, "code"));
        try std.testing.expectEqualStrings("Unsupported protocol version", json_util.getStr(err_obj, "message").?);
        const data = json_util.getObj(err_obj, "data").?;
        try std.testing.expectEqualStrings("2099-01-01", json_util.getStr(data, "requested").?);
        const sup = json_util.getArr(data, "supported").?;
        try std.testing.expectEqual(version.SUPPORTED_ALL_VERSIONS.len, sup.len);
        try std.testing.expectEqualStrings("2026-07-28", sup[0].string);
        try std.testing.expectEqualStrings("2025-11-25", sup[1].string);

        // Non-string _meta["io.modelcontextprotocol/protocolVersion"] -> -32602 Invalid params
        const bad_type = try handleRequest(gpa,
            \\{"jsonrpc":"2.0","id":100,"method":"tools/list","params":{"_meta":{"io.modelcontextprotocol/protocolVersion":12345}}}
        , .{});
        defer gpa.free(bad_type.immediate);
        var parsed_t = try json_util.parseValue(gpa, bad_type.immediate);
        defer parsed_t.deinit();
        const err_t = json_util.getObj(parsed_t.value.object, "error").?;
        try std.testing.expectEqual(@as(?i64, -32602), json_util.getInt(err_t, "code"));
    }

    // 7. initialize rejected in modern_2026 era (either via _meta or prior server/discover ctx.era) with -32601 naming supported versions
    {
        const init_mod_ctx = try handleRequest(gpa,
            \\{"jsonrpc":"2.0","id":7,"method":"initialize","params":{"protocolVersion":"2025-11-25"}}
        , .{ .era = .modern_2026 });
        defer gpa.free(init_mod_ctx.immediate);
        var p1 = try json_util.parseValue(gpa, init_mod_ctx.immediate);
        defer p1.deinit();
        const e1 = json_util.getObj(p1.value.object, "error").?;
        try std.testing.expectEqual(@as(?i64, -32601), json_util.getInt(e1, "code"));
        try std.testing.expectEqualStrings(MODERN_INIT_REJECT_MSG, json_util.getStr(e1, "message").?);

        const init_mod_meta = try handleRequest(gpa,
            \\{"jsonrpc":"2.0","id":8,"method":"initialize","params":{"_meta":{"io.modelcontextprotocol/protocolVersion":"2026-07-28"}}}
        , .{ .era = .auto });
        defer gpa.free(init_mod_meta.immediate);
        var p2 = try json_util.parseValue(gpa, init_mod_meta.immediate);
        defer p2.deinit();
        const e2 = json_util.getObj(p2.value.object, "error").?;
        try std.testing.expectEqual(@as(?i64, -32601), json_util.getInt(e2, "code"));
        try std.testing.expectEqualStrings(MODERN_INIT_REJECT_MSG, json_util.getStr(e2, "message").?);
    }
}

test "MCP _meta edge cases, initialize 2026 downgrade, typed modern dispatch, and invalid/nested JSON-RPC id guard" {
    const gpa = std.testing.allocator;

    // 1. Legacy version "2025-11-25" and empty "" in _meta -> -32022 Unsupported protocol version
    for ([_][]const u8{ "2025-11-25", "" }) |bad_ver| {
        const req = try json_util.concatSlices(gpa, &.{
            "{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"ping\",\"params\":{\"_meta\":{\"io.modelcontextprotocol/protocolVersion\":\"",
            bad_ver,
            "\"}}}",
        });
        defer gpa.free(req);
        const d = try handleRequest(gpa, req, .{});
        defer gpa.free(d.immediate);
        var p = try json_util.parseValue(gpa, d.immediate);
        defer p.deinit();
        const err_obj = json_util.getObj(p.value.object, "error").?;
        try std.testing.expectEqual(@as(?i64, -32022), json_util.getInt(err_obj, "code"));
        const data = json_util.getObj(err_obj, "data").?;
        try std.testing.expectEqualStrings(bad_ver, json_util.getStr(data, "requested").?);
    }

    // 2. Non-string _meta protocolVersion types (null, bool, array, object) -> -32602 Invalid params
    for ([_][]const u8{ "null", "true", "[\"2026-07-28\"]", "{\"v\":\"2026-07-28\"}" }) |bad_lit| {
        const req = try json_util.concatSlices(gpa, &.{
            "{\"jsonrpc\":\"2.0\",\"id\":2,\"method\":\"ping\",\"params\":{\"_meta\":{\"io.modelcontextprotocol/protocolVersion\":",
            bad_lit,
            "}}}",
        });
        defer gpa.free(req);
        const d = try handleRequest(gpa, req, .{});
        defer gpa.free(d.immediate);
        var p = try json_util.parseValue(gpa, d.immediate);
        defer p.deinit();
        const err_obj = json_util.getObj(p.value.object, "error").?;
        try std.testing.expectEqual(@as(?i64, -32602), json_util.getInt(err_obj, "code"));
    }

    // 3. Non-object params & non-object _meta treat _meta protocolVersion as .absent cleanly
    for ([_][]const u8{
        "{\"jsonrpc\":\"2.0\",\"id\":3,\"method\":\"ping\",\"params\":null}",
        "{\"jsonrpc\":\"2.0\",\"id\":3,\"method\":\"ping\",\"params\":[\"a\"]}",
        "{\"jsonrpc\":\"2.0\",\"id\":3,\"method\":\"ping\",\"params\":\"str\"}",
        "{\"jsonrpc\":\"2.0\",\"id\":3,\"method\":\"ping\",\"params\":{\"_meta\":null}}",
        "{\"jsonrpc\":\"2.0\",\"id\":3,\"method\":\"ping\",\"params\":{\"_meta\":[]}}",
        "{\"jsonrpc\":\"2.0\",\"id\":3,\"method\":\"ping\",\"params\":{\"_meta\":42}}",
    }) |req| {
        var p = try json_util.parseValue(gpa, req);
        defer p.deinit();
        try std.testing.expect(inspectMetaProtocolVersion(p.value.object) == .absent);
        const d = try handleParsedRequestTyped(gpa, p.value, .{});
        defer gpa.free(d.immediate);
        try std.testing.expectEqualStrings("{\"jsonrpc\":\"2.0\",\"id\":3,\"result\":{}}", d.immediate);
    }

    // 4. Legacy initialize requesting "2026-07-28" without _meta negotiates down to "2025-11-25"
    {
        const d = try handleRequest(gpa,
            \\{"jsonrpc":"2.0","id":4,"method":"initialize","params":{"protocolVersion":"2026-07-28"}}
        , .{});
        defer gpa.free(d.immediate);
        var p = try json_util.parseValue(gpa, d.immediate);
        defer p.deinit();
        const res = json_util.getObj(p.value.object, "result").?;
        try std.testing.expectEqualStrings("2025-11-25", json_util.getStr(res, "protocolVersion").?);
        try std.testing.expect(res.get("resultType") == null);
    }

    // 5. handleParsedRequestTyped sets is_modern == true for modern tools/call (via _meta and via ctx.era)
    {
        var p_meta = try json_util.parseValue(gpa,
            \\{"jsonrpc":"2.0","id":"m1","method":"tools/call","params":{"name":"lint_text","arguments":{"content":"x"},"_meta":{"io.modelcontextprotocol/protocolVersion":"2026-07-28"}}}
        );
        defer p_meta.deinit();
        const d_meta = try handleParsedRequestTyped(gpa, p_meta.value, .{ .profile = .full });
        defer gpa.free(d_meta.run_session.id_raw_json);
        try std.testing.expect(d_meta.run_session.is_modern);
        try std.testing.expectEqualStrings("\"m1\"", d_meta.run_session.id_raw_json);

        var p_ctx = try json_util.parseValue(gpa,
            \\{"jsonrpc":"2.0","id":null,"method":"tools/call","params":{"name":"lint_text","arguments":{"content":"x"}}}
        );
        defer p_ctx.deinit();
        const d_ctx = try handleParsedRequestTyped(gpa, p_ctx.value, .{ .profile = .full, .era = .modern_2026 });
        defer gpa.free(d_ctx.run_session.id_raw_json);
        try std.testing.expect(d_ctx.run_session.is_modern);
        try std.testing.expectEqualStrings("null", d_ctx.run_session.id_raw_json);
    }

    // 6. isValidJsonRpcId + invalid/deeply-nested JSON-RPC id returns -32600 with "id":null (never MaxDepthExceeded!)
    try std.testing.expect(isValidJsonRpcId(.{ .string = "abc" }));
    try std.testing.expect(isValidJsonRpcId(.{ .integer = 42 }));
    try std.testing.expect(isValidJsonRpcId(.{ .number_string = "99" }));
    try std.testing.expect(isValidJsonRpcId(.null));
    try std.testing.expect(!isValidJsonRpcId(.{ .bool = true }));
    try std.testing.expect(!isValidJsonRpcId(.{ .float = 1.5 }));
    try std.testing.expect(!isValidJsonRpcId(.{ .object = .empty }));
    try std.testing.expect(!isValidJsonRpcId(.{ .array = .init(gpa) }));

    for ([_][]const u8{
        "{\"jsonrpc\":\"2.0\",\"id\":{\"nested\":1},\"method\":\"ping\"}",
        "{\"jsonrpc\":\"2.0\",\"id\":[1,2],\"method\":\"tools/list\"}",
        "{\"jsonrpc\":\"2.0\",\"id\":true,\"method\":\"ping\"}",
    }) |bad_id_req| {
        const d = try handleRequest(gpa, bad_id_req, .{});
        defer gpa.free(d.immediate);
        try std.testing.expectEqualStrings(
            "{\"jsonrpc\":\"2.0\",\"id\":null,\"error\":{\"code\":-32600,\"message\":\"Invalid Request\"}}",
            d.immediate,
        );
    }

    // Deeply nested (> MAX_WRITE_DEPTH) object id must be rejected in O(1) as -32600 without hitting MaxDepthExceeded.
    {
        var arena_impl = std.heap.ArenaAllocator.init(gpa);
        defer arena_impl.deinit();
        const arena = arena_impl.allocator();
        var deep: std.json.Value = .{ .integer = 1 };
        for (0..json_util.MAX_WRITE_DEPTH + 10) |_| {
            var m: std.json.ObjectMap = .empty;
            try m.put(arena, "a", deep);
            deep = .{ .object = m };
        }
        var root: std.json.ObjectMap = .empty;
        try root.put(arena, "jsonrpc", .{ .string = "2.0" });
        try root.put(arena, "method", .{ .string = "ping" });
        try root.put(arena, "id", deep);
        const d = try handleParsedRequestTyped(gpa, .{ .object = root }, .{});
        defer gpa.free(d.immediate);
        try std.testing.expectEqualStrings(
            "{\"jsonrpc\":\"2.0\",\"id\":null,\"error\":{\"code\":-32600,\"message\":\"Invalid Request\"}}",
            d.immediate,
        );
    }

    // 7. tools/call invalid/missing params/name branches share toolNotFoundResult across both eras
    for ([_][]const u8{
        "{\"jsonrpc\":\"2.0\",\"id\":20,\"method\":\"tools/call\"}",
        "{\"jsonrpc\":\"2.0\",\"id\":21,\"method\":\"tools/call\",\"params\":[]}",
        "{\"jsonrpc\":\"2.0\",\"id\":22,\"method\":\"tools/call\",\"params\":{}}",
        "{\"jsonrpc\":\"2.0\",\"id\":23,\"method\":\"tools/call\",\"params\":{\"name\":123}}",
    }) |req| {
        const d = try handleRequest(gpa, req, .{ .era = .modern_2026 });
        defer gpa.free(d.immediate);
        try std.testing.expect(std.mem.find(u8, d.immediate, "\"resultType\":\"complete\"") != null);
        try std.testing.expect(std.mem.find(u8, d.immediate, "\"isError\":true") != null);
        try std.testing.expect(std.mem.find(u8, d.immediate, "not_found") != null);
    }
}
