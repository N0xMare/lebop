const std = @import("std");
const core = @import("lebop_core");
const native = @import("lebop_native");
const local_ops = @import("local_ops.zig");

pub const RemoteMcpOpts = struct {
    url: []const u8,
    bearer_token: ?[]const u8 = null,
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

    var in_buf: [16 * 1024]u8 = undefined;
    var stdin_r = std.Io.File.stdin().readerStreaming(io, &in_buf);

    var out_buf: [16 * 1024]u8 = undefined;
    var stdout_w = std.Io.File.stdout().writerStreaming(io, &out_buf);

    var req_arena = std.heap.ArenaAllocator.init(gpa);
    defer req_arena.deinit();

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

        // Respect per-call `params.arguments.workspace`, CLI `--workspace`, or `LEBOP_WORKSPACE` env.
        const effective_ws = extractCallWorkspace(arena, trimmed) orelse workspace_override orelse env.get("LEBOP_WORKSPACE");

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

        const auth = native.fs.resolveAuth(arena, io, env, effective_ws) catch native.fs.ResolvedAuth{
            .token = "",
            .workspace = effective_ws,
            .api_url = core.version.DEFAULT_LINEAR_API_URL,
        };

        const dispatch = try core.mcp_proto.handleRequest(arena, trimmed, .{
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
                const outcome = blk: {
                    if (try tryDispatchLocalMcp(gpa, arena, io, env, &driver, auth, job.session_req_json, read_only)) |local_res| {
                        break :blk local_res;
                    }
                    break :blk try driver.runSession(job.session_req_json);
                };
                defer gpa.free(outcome.payload_json);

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

fn tryDispatchLocalMcp(
    gpa: std.mem.Allocator,
    arena: std.mem.Allocator,
    io: std.Io,
    env: *const std.process.Environ.Map,
    driver: *native.http.NativeDriver,
    auth: native.fs.ResolvedAuth,
    session_req_json: []const u8,
    read_only: bool,
) !?native.http.SessionOutcome {
    const parsed = std.json.parseFromSliceLeaky(std.json.Value, arena, session_req_json, .{}) catch return null;
    if (parsed != .object) return null;
    const raw_op_v = parsed.object.get("op") orelse return null;
    if (raw_op_v != .string) return null;
    var op_name = raw_op_v.string;
    var args_val: std.json.Value = parsed.object.get("arguments") orelse .{ .object = .empty };

    // Unwrap compact `meta.call` / `lebop_call` so local-FS tools also work in `--profile compact`!
    if (std.mem.eql(u8, op_name, "meta.call") or std.mem.eql(u8, op_name, "lebop_call")) {
        if (args_val != .object) return null;
        const inner_op = args_val.object.get("op") orelse return null;
        if (inner_op != .string) return null;
        op_name = inner_op.string;
        args_val = args_val.object.get("arguments") orelse .{ .object = .empty };
    }
    if (args_val != .object) return null;
    const spec = core.ops.findByOpOrTool(op_name) orelse return null;
    if (try core.ops.validateArgs(arena, spec, args_val)) |_| return null;
    return local_ops.tryHandleLocalOp(gpa, arena, io, env, driver, auth, spec, args_val.object, true, read_only);
}

fn extractCallWorkspace(arena: std.mem.Allocator, line: []const u8) ?[]const u8 {
    const parsed = std.json.parseFromSliceLeaky(std.json.Value, arena, line, .{}) catch return null;
    if (parsed != .object) return null;
    const params = parsed.object.get("params") orelse return null;
    if (params != .object) return null;
    const args = params.object.get("arguments") orelse return null;
    if (args != .object) return null;
    const ws = args.object.get("workspace") orelse return null;
    return if (ws == .string and ws.string.len > 0) ws.string else null;
}
