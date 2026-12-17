const std = @import("std");
const core = @import("lebop_core");
const native = @import("lebop_native");
const local_ops = native.local_ops;

pub const RemoteMcpOpts = struct {
    url: []const u8,
    bearer_token: ?[]const u8 = null,
};

const AuthCache = struct {
    arena: std.heap.ArenaAllocator,
    by_workspace: std.StringHashMapUnmanaged(native.fs.ResolvedAuth) = .{},
    default_entry: ?native.fs.ResolvedAuth = null,

    fn init(gpa: std.mem.Allocator) AuthCache {
        return .{ .arena = std.heap.ArenaAllocator.init(gpa) };
    }

    fn deinit(self: *AuthCache) void {
        self.arena.deinit();
    }

    fn invalidate(self: *AuthCache) void {
        self.default_entry = null;
        self.by_workspace = .{};
        _ = self.arena.reset(.retain_capacity);
    }

    fn getOrResolve(
        self: *AuthCache,
        io: std.Io,
        env: *const std.process.Environ.Map,
        effective_ws: ?[]const u8,
    ) !native.fs.ResolvedAuth {
        const alloc = self.arena.allocator();
        if (effective_ws) |ws| {
            if (self.by_workspace.get(ws)) |cached| return cached;
            const ws_key = try alloc.dupe(u8, ws);
            const resolved = native.fs.resolveAuth(alloc, io, env, ws_key) catch native.fs.ResolvedAuth{
                .token = "",
                .workspace = ws_key,
                .api_url = core.version.DEFAULT_LINEAR_API_URL,
            };
            // Never cache missing/empty tokens so newly logged-in auth takes effect without restarting `lebop mcp`.
            if (resolved.token.len > 0) {
                try self.by_workspace.put(alloc, ws_key, resolved);
            }
            return resolved;
        }
        if (self.default_entry) |cached| return cached;
        const resolved = native.fs.resolveAuth(alloc, io, env, null) catch native.fs.ResolvedAuth{
            .token = "",
            .workspace = null,
            .api_url = core.version.DEFAULT_LINEAR_API_URL,
        };
        if (resolved.token.len > 0) {
            self.default_entry = resolved;
        }
        return resolved;
    }
};

/// Run newline-delimited JSON-RPC 2.0 MCP server over stdin/stdout.
/// Reuses one warm `NativeDriver` (HTTP keep-alive + TLS pool) across requests and
/// resets a dedicated per-request arena on every frame so RSS stays flat indefinitely.
/// When `remote` is provided, forwards JSON-RPC frames directly to a remote `LebopWorkspaceDO /mcp` endpoint.
pub fn runStdio(
    gpa: std.mem.Allocator,
    io: std.Io,
    env: *const std.process.Environ.Map,
    profile: core.ops.Profile,
    workspace_override: ?[]const u8,
    read_only: bool,
    remote: ?RemoteMcpOpts,
) !void {
    var driver = native.http.NativeDriver.init(gpa, io);
    defer driver.deinit();
    var cf_secret_arena = std.heap.ArenaAllocator.init(gpa);
    defer cf_secret_arena.deinit();
    driver.cf_access_client_id = env.get("CF_ACCESS_CLIENT_ID");
    driver.cf_access_client_secret = native.fs.resolveCfAccessSecret(cf_secret_arena.allocator(), io, env);

    var in_buf: [16 * 1024]u8 = undefined;
    var stdin_r = std.Io.File.stdin().readerStreaming(io, &in_buf);

    var out_buf: [16 * 1024]u8 = undefined;
    var stdout_w = std.Io.File.stdout().writerStreaming(io, &out_buf);

    var req_arena = std.heap.ArenaAllocator.init(gpa);
    defer req_arena.deinit();

    var auth_cache = AuthCache.init(gpa);
    defer auth_cache.deinit();

    // `profile` and `read_only` are immutable for the lifetime of `runStdio`, so cache the serialized tools array once.
    var cached_tools_json: ?[]u8 = null;
    defer if (cached_tools_json) |buf| gpa.free(buf);

    try runStdioLoop(
        gpa,
        io,
        env,
        profile,
        workspace_override,
        read_only,
        remote,
        &driver,
        &stdin_r.interface,
        &stdout_w.interface,
        &req_arena,
        &auth_cache,
        &cached_tools_json,
    );
}

noinline fn writeLine(w: *std.Io.Writer, line: []const u8) !void {
    try w.writeAll(line);
    try w.writeByte('\n');
    try w.flush();
}

noinline fn runStdioLoop(
    gpa: std.mem.Allocator,
    io: std.Io,
    env: *const std.process.Environ.Map,
    profile: core.ops.Profile,
    workspace_override: ?[]const u8,
    read_only: bool,
    remote: ?RemoteMcpOpts,
    driver: *native.http.NativeDriver,
    stdin_r: *std.Io.Reader,
    stdout_w: *std.Io.Writer,
    req_arena: *std.heap.ArenaAllocator,
    auth_cache: *AuthCache,
    cached_tools_json: *?[]u8,
) !void {
    var session_era: core.mcp_proto.ProtocolEra = .auto;

    while (true) {
        _ = req_arena.reset(.retain_capacity);
        const arena = req_arena.allocator();

        var line_out: std.Io.Writer.Allocating = .init(arena);
        const read_res = stdin_r.streamDelimiterLimit(&line_out.writer, '\n', .limited(8 * 1024 * 1024));
        const reached_eof = if (read_res) |_| blk: {
            if (stdin_r.seek < stdin_r.end) {
                stdin_r.toss(1);
                break :blk false;
            }
            break :blk true;
        } else |err| switch (err) {
            error.StreamTooLong => {
                // Drain remainder of oversized line cleanly before replying.
                _ = stdin_r.discardDelimiterInclusive('\n') catch {};
                const msg = try core.mcp_proto.formatJsonRpcError(arena, "null", -32600, "Request line exceeds 8 MiB limit");
                try writeLine(stdout_w, msg);
                continue;
            },
            error.ReadFailed, error.WriteFailed => break,
        };

        const trimmed = std.mem.trim(u8, line_out.written(), " \t\r\n");
        if (trimmed.len == 0) {
            if (reached_eof) break;
            continue;
        }

        // Parse each incoming JSON-RPC line ONCE (no double-parsing across workspace extraction, dispatch, and local-op routing).
        const parsed = core.json_util.parseValueLeaky(arena, trimmed) catch {
            const msg = try core.mcp_proto.formatJsonRpcError(arena, "null", -32700, "Parse error");
            try writeLine(stdout_w, msg);
            if (reached_eof) break;
            continue;
        };

        const req_obj: ?std.json.ObjectMap = if (parsed == .object) parsed.object else null;
        const method: ?[]const u8 = if (req_obj) |o| core.json_util.getStr(o, "method") else null;
        const id_val: ?std.json.Value = if (req_obj) |o| o.get("id") else null;
        const id_valid: bool = if (id_val) |iv| core.mcp_proto.isValidJsonRpcId(iv) else false;
        const meta_proto: core.mcp_proto.MetaProtocolVersion = if (req_obj) |o| core.mcp_proto.inspectMetaProtocolVersion(o) else .absent;

        // Latch session protocol era on first era-identifying request while `session_era == .auto`.
        session_era = nextSessionEra(session_era, method, id_valid, meta_proto);

        // Respect per-call `params.arguments.workspace`, CLI `--workspace`, or `LEBOP_WORKSPACE` env.
        const call_ws: ?[]const u8 = if (req_obj) |o| extractCallWorkspaceFromObj(o) else null;
        const effective_ws = call_ws orelse workspace_override orelse env.get("LEBOP_WORKSPACE");

        // Remote proxy mode: forward raw JSON-RPC frame straight to Cloudflare LebopWorkspaceDO `/mcp`.
        if (remote) |rem| {
            if (id_val != null and !id_valid) {
                const msg = try core.mcp_proto.formatJsonRpcError(arena, "null", -32600, "Invalid Request");
                try writeLine(stdout_w, msg);
                if (reached_eof) break;
                continue;
            }
            const req_id_raw: ?[]const u8 = if (id_val) |iv|
                try core.json_util.writeValueAlloc(arena, iv, .{})
            else if (method != null)
                null
            else
                "null";
            const meta_proto_str: ?[]const u8 = switch (meta_proto) {
                .present => |s| s,
                else => null,
            };
            const is_modern_remote = (meta_proto_str != null) or
                (method != null and std.mem.eql(u8, method.?, "server/discover")) or
                (session_era == .modern_2026);
            const mcp_meta: native.http.RemoteMcpMeta = if (is_modern_remote) .{
                .protocol_version = meta_proto_str orelse core.version.MCP_MODERN_PROTOCOL_VERSION,
                .method = method,
                .name = if (id_val != null and req_obj != null and method != null) extractRemoteMcpName(req_obj.?, method.?) else null,
            } else .{};
            if (try driver.postRemoteMcp(rem.url, rem.bearer_token, @tagName(profile), read_only, effective_ws, trimmed, req_id_raw, mcp_meta)) |reply| {
                defer gpa.free(reply);
                try writeLine(stdout_w, reply);
            }
            if (reached_eof) break;
            continue;
        }

        // Notifications (valid method with omitted `id`) produce no response and require no auth lookup.
        if (method != null and id_val == null) {
            if (reached_eof) break;
            continue;
        }

        // Fast-path `tools/list` from session-cached JSON tools array (streaming directly to stdout with zero copy).
        // Only take the fast-path when `id` is valid and `_meta` protocolVersion is absent or supported;
        // invalid `id` or unsupported/invalid `_meta` falls through to `handleParsedRequestTyped` (`-32600`/`-32022`/`-32602`).
        if (method) |m| {
            if (id_val) |iv| {
                if (id_valid and std.mem.eql(u8, m, "tools/list")) {
                    const meta_ok = switch (meta_proto) {
                        .absent => true,
                        .invalid_type => false,
                        .present => |mp| core.mcp_proto.isSupportedModernVersion(mp),
                    };
                    if (meta_ok) {
                        if (cached_tools_json.* == null) {
                            var tools_out: std.Io.Writer.Allocating = .init(gpa);
                            errdefer tools_out.deinit();
                            var jw: std.json.Stringify = .{ .writer = &tools_out.writer };
                            try core.ops.writeToolsArrayJson(profile, read_only, &jw);
                            cached_tools_json.* = try tools_out.toOwnedSlice();
                        }
                        const id_raw = try core.json_util.writeValueAlloc(arena, iv, .{});
                        const is_modern = (meta_proto == .present) or (session_era == .modern_2026);
                        try stdout_w.writeAll("{\"jsonrpc\":\"2.0\",\"id\":");
                        try stdout_w.writeAll(id_raw);
                        try stdout_w.writeAll(core.mcp_proto.toolsListResultPrefix(is_modern));
                        try stdout_w.writeAll(cached_tools_json.*.?);
                        try stdout_w.writeAll("}}\n");
                        try stdout_w.flush();
                        if (reached_eof) break;
                        continue;
                    }
                }
            }
        }

        // Skip `resolveAuth` entirely for `initialize`, `server/discover`, `ping`, unknown methods, and malformed requests;
        // only resolve (from persistent session cache) on `tools/call`.
        const is_tool_call = method != null and id_valid and std.mem.eql(u8, method.?, "tools/call");
        const auth: native.fs.ResolvedAuth = if (is_tool_call)
            try auth_cache.getOrResolve(io, env, effective_ws)
        else
            .{
                .token = "",
                .workspace = effective_ws,
                .api_url = core.version.DEFAULT_LINEAR_API_URL,
            };

        const dispatch = try core.mcp_proto.handleParsedRequestTyped(arena, parsed, .{
            .profile = profile,
            .read_only_policy = read_only,
            .token = auth.token,
            .api_url = auth.api_url,
            .workspace = auth.workspace,
            .era = session_era,
        });

        switch (dispatch) {
            .none => {},
            .immediate => |resp_json| try writeLine(stdout_w, resp_json),
            .run_session => |job| {
                var local_op_id: ?core.ops.OpId = null;
                const outcome = blk: {
                    if (req_obj) |ro| {
                        if (resolveLocalCallFromParsed(ro)) |call| {
                            if ((try core.ops.validateArgs(arena, call.spec, .{ .object = call.args_obj })) == null) {
                                if (try local_ops.tryHandleLocalOpFromEnviron(gpa, arena, io, env, driver, auth, call.spec, call.args_obj, true, read_only)) |local_res| {
                                    local_op_id = call.spec.id;
                                    break :blk local_res;
                                }
                            }
                        }
                    }
                    break :blk try driver.runSessionTyped(job.start_req);
                };
                defer gpa.free(outcome.payload_json);

                if (local_op_id == .auth_set_default_workspace and !outcome.is_error) {
                    auth_cache.invalidate();
                }

                const rpc_line = try core.mcp_proto.wrapToolResultForEra(
                    arena,
                    job.id_raw_json,
                    outcome.payload_json,
                    outcome.is_error,
                    job.is_modern,
                );
                try writeLine(stdout_w, rpc_line);
            },
        }
        if (reached_eof) break;
    }
}

/// Compute the next latched session protocol era from one incoming JSON-RPC frame.
/// Only latches while `current == .auto`, when `id_present` is true (never on notifications or
/// invalid-`id` requests), and when `_meta` protocolVersion is not `.invalid_type`.
pub fn nextSessionEra(
    current: core.mcp_proto.ProtocolEra,
    method: ?[]const u8,
    id_present: bool,
    meta: core.mcp_proto.MetaProtocolVersion,
) core.mcp_proto.ProtocolEra {
    if (current != .auto or !id_present or method == null) return current;
    return switch (meta) {
        .invalid_type => current,
        .present => |mp| if (core.mcp_proto.isSupportedModernVersion(mp)) .modern_2026 else current,
        .absent => blk: {
            const m = method orelse break :blk current;
            if (std.mem.eql(u8, m, "server/discover")) break :blk .modern_2026;
            if (std.mem.eql(u8, m, "initialize")) break :blk .legacy;
            break :blk current;
        },
    };
}

fn resolveLocalCallFromParsed(req_obj: std.json.ObjectMap) ?struct {
    spec: *const core.ops.OpSpec,
    args_obj: std.json.ObjectMap,
} {
    const params = core.json_util.getObj(req_obj, "params") orelse return null;
    var op_name = core.json_util.getStr(params, "name") orelse return null;
    var args_val: std.json.Value = params.get("arguments") orelse .{ .object = .empty };

    // Unwrap compact `meta.call` / `lebop_call` so local-FS tools also work in `--profile compact`!
    if (std.mem.eql(u8, op_name, "meta.call") or std.mem.eql(u8, op_name, "lebop_call")) {
        if (args_val != .object) return null;
        // Reject unknown outer keys by falling through to `Session` strict `meta.call` schema validation.
        var oit = args_val.object.iterator();
        while (oit.next()) |e| {
            const k = e.key_ptr.*;
            if (!std.mem.eql(u8, k, "op") and !std.mem.eql(u8, k, "arguments") and !std.mem.eql(u8, k, "workspace")) {
                return null;
            }
        }
        op_name = core.json_util.getStr(args_val.object, "op") orelse return null;
        args_val = args_val.object.get("arguments") orelse .{ .object = .empty };
    }
    if (args_val != .object) return null;
    const spec = core.ops.findByOpOrTool(op_name) orelse return null;
    if (!local_ops.isLocalOp(spec.id)) return null;
    return .{ .spec = spec, .args_obj = args_val.object };
}

fn extractRemoteMcpName(obj: std.json.ObjectMap, method: []const u8) ?[]const u8 {
    if (std.mem.eql(u8, method, "tools/call") or std.mem.eql(u8, method, "prompts/get")) {
        const name = core.json_util.getNestedStr(obj, "params", "name") orelse return null;
        return if (name.len > 0) name else null;
    }
    if (std.mem.eql(u8, method, "resources/read")) {
        const uri = core.json_util.getNestedStr(obj, "params", "uri") orelse return null;
        return if (uri.len > 0) uri else null;
    }
    return null;
}

fn extractCallWorkspaceFromObj(obj: std.json.ObjectMap) ?[]const u8 {
    if (core.json_util.getPathStr(.{ .object = obj }, &.{ "params", "arguments", "workspace" })) |ws| {
        if (ws.len > 0) return ws;
    }
    if (core.json_util.getPathStr(.{ .object = obj }, &.{ "params", "arguments", "arguments", "workspace" })) |ws| {
        if (ws.len > 0) return ws;
    }
    return null;
}

test "mcp_stdio single-parse local routing, workspace extraction, and AuthCache" {
    std.testing.refAllDecls(@This());

    var arena_impl = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_impl.deinit();
    const arena = arena_impl.allocator();

    // Direct local tool call
    const direct = try core.json_util.parseValueLeaky(arena,
        \\{"jsonrpc":"2.0","id":1,"method":"tools/call","params":{"name":"cache_gc","arguments":{"dry_run":true,"workspace":"acme"}}}
    );
    try std.testing.expectEqualStrings("acme", extractCallWorkspaceFromObj(direct.object).?);
    const direct_call = resolveLocalCallFromParsed(direct.object).?;
    try std.testing.expectEqual(core.ops.OpId.cache_gc, direct_call.spec.id);

    // Compact `lebop_call` unwrapping
    const compact = try core.json_util.parseValueLeaky(arena,
        \\{"jsonrpc":"2.0","id":2,"method":"tools/call","params":{"name":"lebop_call","arguments":{"op":"plan_validate","arguments":{"dir":"/tmp","workspace":"ws2"}}}}
    );
    try std.testing.expectEqualStrings("ws2", extractCallWorkspaceFromObj(compact.object).?);
    const compact_call = resolveLocalCallFromParsed(compact.object).?;
    try std.testing.expectEqual(core.ops.OpId.plan_validate, compact_call.spec.id);

    // Remote GraphQL tool skipped in O(1) via `local_ops.isLocalOp`
    const remote_req = try core.json_util.parseValueLeaky(arena,
        \\{"jsonrpc":"2.0","id":3,"method":"tools/call","params":{"name":"list_issues","arguments":{"team":"LEB"}}}
    );
    try std.testing.expect(resolveLocalCallFromParsed(remote_req.object) == null);
    try std.testing.expectEqualStrings("list_issues", extractRemoteMcpName(remote_req.object, "tools/call").?);

    const prompt_req = try core.json_util.parseValueLeaky(arena,
        \\{"jsonrpc":"2.0","id":4,"method":"prompts/get","params":{"name":"triage_prompt"}}
    );
    try std.testing.expectEqualStrings("triage_prompt", extractRemoteMcpName(prompt_req.object, "prompts/get").?);

    const res_req = try core.json_util.parseValueLeaky(arena,
        \\{"jsonrpc":"2.0","id":5,"method":"resources/read","params":{"uri":"linear://LEB-1"}}
    );
    try std.testing.expectEqualStrings("linear://LEB-1", extractRemoteMcpName(res_req.object, "resources/read").?);
    try std.testing.expect(extractRemoteMcpName(res_req.object, "tools/list") == null);

    // AuthCache caches and invalidates cleanly
    var cache = AuthCache.init(std.testing.allocator);
    defer cache.deinit();
    var env = std.process.Environ.Map.init(arena);
    try env.put("LINEAR_API_KEY", "lin_api_cached_key");
    const a1 = try cache.getOrResolve(std.testing.io, &env, "ws-a");
    try std.testing.expectEqualStrings("lin_api_cached_key", a1.token);
    try std.testing.expectEqualStrings("ws-a", a1.workspace.?);
    cache.invalidate();
    const a2 = try cache.getOrResolve(std.testing.io, &env, null);
    try std.testing.expectEqualStrings("lin_api_cached_key", a2.token);
}

test "nextSessionEra latching rules and extractRemoteMcpName edge cases" {
    const Era = core.mcp_proto.ProtocolEra;

    // Notifications (id_present == false) MUST NEVER latch session era
    try std.testing.expectEqual(Era.auto, nextSessionEra(.auto, "server/discover", false, .absent));
    try std.testing.expectEqual(Era.auto, nextSessionEra(.auto, "initialize", false, .absent));
    try std.testing.expectEqual(Era.auto, nextSessionEra(.auto, "tools/call", false, .{ .present = "2026-07-28" }));

    // Non-era-identifying requests leave .auto unchanged
    try std.testing.expectEqual(Era.auto, nextSessionEra(.auto, "ping", true, .absent));
    try std.testing.expectEqual(Era.auto, nextSessionEra(.auto, "tools/list", true, .absent));
    try std.testing.expectEqual(Era.auto, nextSessionEra(.auto, null, true, .absent));

    // Unsupported or invalid-type _meta leaves .auto unchanged (even on server/discover!)
    try std.testing.expectEqual(Era.auto, nextSessionEra(.auto, "server/discover", true, .{ .present = "2099-01-01" }));
    try std.testing.expectEqual(Era.auto, nextSessionEra(.auto, "server/discover", true, .{ .present = "2025-11-25" }));
    try std.testing.expectEqual(Era.auto, nextSessionEra(.auto, "server/discover", true, .invalid_type));
    try std.testing.expectEqual(Era.auto, nextSessionEra(.auto, "initialize", true, .invalid_type));

    // Valid era-identifying requests latch properly
    try std.testing.expectEqual(Era.modern_2026, nextSessionEra(.auto, "server/discover", true, .absent));
    try std.testing.expectEqual(Era.modern_2026, nextSessionEra(.auto, "tools/call", true, .{ .present = "2026-07-28" }));
    try std.testing.expectEqual(Era.legacy, nextSessionEra(.auto, "initialize", true, .absent));

    // Already-latched sessions remain sticky
    try std.testing.expectEqual(Era.legacy, nextSessionEra(.legacy, "server/discover", true, .absent));
    try std.testing.expectEqual(Era.legacy, nextSessionEra(.legacy, "tools/call", true, .{ .present = "2026-07-28" }));
    try std.testing.expectEqual(Era.modern_2026, nextSessionEra(.modern_2026, "initialize", true, .absent));

    // extractRemoteMcpName edge cases
    var arena_impl = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_impl.deinit();
    const arena = arena_impl.allocator();

    const empty_tool = try core.json_util.parseValueLeaky(arena, "{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"tools/call\",\"params\":{\"name\":\"\"}}");
    try std.testing.expect(extractRemoteMcpName(empty_tool.object, "tools/call") == null);

    const num_tool = try core.json_util.parseValueLeaky(arena, "{\"jsonrpc\":\"2.0\",\"id\":2,\"method\":\"tools/call\",\"params\":{\"name\":42}}");
    try std.testing.expect(extractRemoteMcpName(num_tool.object, "tools/call") == null);

    const no_params = try core.json_util.parseValueLeaky(arena, "{\"jsonrpc\":\"2.0\",\"id\":3,\"method\":\"tools/call\"}");
    try std.testing.expect(extractRemoteMcpName(no_params.object, "tools/call") == null);

    const arr_params = try core.json_util.parseValueLeaky(arena, "{\"jsonrpc\":\"2.0\",\"id\":4,\"method\":\"tools/call\",\"params\":[]}");
    try std.testing.expect(extractRemoteMcpName(arr_params.object, "tools/call") == null);

    const empty_prompt = try core.json_util.parseValueLeaky(arena, "{\"jsonrpc\":\"2.0\",\"id\":5,\"method\":\"prompts/get\",\"params\":{\"name\":\"\"}}");
    try std.testing.expect(extractRemoteMcpName(empty_prompt.object, "prompts/get") == null);

    const empty_uri = try core.json_util.parseValueLeaky(arena, "{\"jsonrpc\":\"2.0\",\"id\":6,\"method\":\"resources/read\",\"params\":{\"uri\":\"\"}}");
    try std.testing.expect(extractRemoteMcpName(empty_uri.object, "resources/read") == null);

    const wrong_key_res = try core.json_util.parseValueLeaky(arena, "{\"jsonrpc\":\"2.0\",\"id\":7,\"method\":\"resources/read\",\"params\":{\"name\":\"not-uri\"}}");
    try std.testing.expect(extractRemoteMcpName(wrong_key_res.object, "resources/read") == null);
}
