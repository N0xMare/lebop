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

    while (true) {
        _ = req_arena.reset(.retain_capacity);
        const arena = req_arena.allocator();

        var line_out: std.Io.Writer.Allocating = .init(arena);
        const read_res = stdin_r.interface.streamDelimiterLimit(&line_out.writer, '\n', .limited(8 * 1024 * 1024));
        const reached_eof = if (read_res) |_| blk: {
            if (stdin_r.interface.seek < stdin_r.interface.end) {
                stdin_r.interface.toss(1);
                break :blk false;
            }
            break :blk true;
        } else |err| switch (err) {
            error.StreamTooLong => {
                // Drain remainder of oversized line cleanly before replying.
                _ = stdin_r.interface.discardDelimiterInclusive('\n') catch {};
                try stdout_w.interface.writeAll("{\"jsonrpc\":\"2.0\",\"id\":null,\"error\":{\"code\":-32600,\"message\":\"Request line exceeds 8 MiB limit\"}}\n");
                try stdout_w.interface.flush();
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
            try stdout_w.interface.writeAll("{\"jsonrpc\":\"2.0\",\"id\":null,\"error\":{\"code\":-32700,\"message\":\"Parse error\"}}\n");
            try stdout_w.interface.flush();
            if (reached_eof) break;
            continue;
        };

        const req_obj: ?std.json.ObjectMap = if (parsed == .object) parsed.object else null;
        const method: ?[]const u8 = if (req_obj) |o| core.json_util.getStr(o, "method") else null;
        const id_val: ?std.json.Value = if (req_obj) |o| o.get("id") else null;

        // Respect per-call `params.arguments.workspace`, CLI `--workspace`, or `LEBOP_WORKSPACE` env.
        const call_ws: ?[]const u8 = if (req_obj) |o| extractCallWorkspaceFromObj(o) else null;
        const effective_ws = call_ws orelse workspace_override orelse env.get("LEBOP_WORKSPACE");

        // Remote proxy mode: forward raw JSON-RPC frame straight to Cloudflare LebopWorkspaceDO `/mcp`.
        if (remote) |rem| {
            if (try driver.postRemoteMcp(rem.url, rem.bearer_token, @tagName(profile), read_only, effective_ws, trimmed)) |reply| {
                defer gpa.free(reply);
                try stdout_w.interface.writeAll(reply);
                try stdout_w.interface.writeByte('\n');
                try stdout_w.interface.flush();
            }
            if (reached_eof) break;
            continue;
        }

        // Notifications (valid method with omitted `id`) produce no response and require no auth lookup.
        if (method != null and id_val == null) {
            if (reached_eof) break;
            continue;
        }

        // Fast-path `tools/list` from session-cached JSON tools array (skipping `resolveAuth` and repeated schema formatting).
        if (method) |m| {
            if (id_val) |iv| {
                if (std.mem.eql(u8, m, "tools/list")) {
                    if (cached_tools_json == null) {
                        var tools_out: std.Io.Writer.Allocating = .init(gpa);
                        errdefer tools_out.deinit();
                        var jw: std.json.Stringify = .{ .writer = &tools_out.writer };
                        try core.ops.writeToolsArrayJson(profile, read_only, &jw);
                        cached_tools_json = try tools_out.toOwnedSlice();
                    }
                    const id_raw = try core.json_util.writeValueAlloc(arena, iv, .{});
                    const resp = try core.json_util.concatSlices(arena, &.{
                        "{\"jsonrpc\":\"2.0\",\"id\":",
                        id_raw,
                        ",\"result\":{\"tools\":",
                        cached_tools_json.?,
                        "}}",
                    });
                    try stdout_w.interface.writeAll(resp);
                    try stdout_w.interface.writeByte('\n');
                    try stdout_w.interface.flush();
                    if (reached_eof) break;
                    continue;
                }
            }
        }

        // Skip `resolveAuth` entirely for `initialize`, `ping`, unknown methods, and malformed requests;
        // only resolve (from persistent session cache) on `tools/call`.
        const is_tool_call = method != null and id_val != null and std.mem.eql(u8, method.?, "tools/call");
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
        });

        switch (dispatch) {
            .none => {},
            .immediate => |resp_json| {
                try stdout_w.interface.writeAll(resp_json);
                try stdout_w.interface.writeByte('\n');
                try stdout_w.interface.flush();
            },
            .run_session => |job| {
                var local_op_id: ?core.ops.OpId = null;
                const outcome = blk: {
                    if (req_obj) |ro| {
                        if (resolveLocalCallFromParsed(ro)) |call| {
                            if ((try core.ops.validateArgs(arena, call.spec, .{ .object = call.args_obj })) == null) {
                                if (try local_ops.tryHandleLocalOpFromEnviron(gpa, arena, io, env, &driver, auth, call.spec, call.args_obj, true, read_only)) |local_res| {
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

                const rpc_line = try core.mcp_proto.wrapToolResult(
                    arena,
                    job.id_raw_json,
                    outcome.payload_json,
                    outcome.is_error,
                );
                try stdout_w.interface.writeAll(rpc_line);
                try stdout_w.interface.writeByte('\n');
                try stdout_w.interface.flush();
            },
        }
        if (reached_eof) break;
    }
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
