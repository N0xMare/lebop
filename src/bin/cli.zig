const std = @import("std");
const core = @import("lebop_core");
const native = @import("lebop_native");
const mcp_stdio = @import("mcp_stdio.zig");

pub const CliResult = struct {
    exit_code: u8 = 0,
};

pub fn run(
    gpa: std.mem.Allocator,
    io: std.Io,
    env: *const std.process.Environ.Map,
    args: []const [:0]const u8,
) !CliResult {
    var arena_impl = std.heap.ArenaAllocator.init(gpa);
    defer arena_impl.deinit();
    const arena = arena_impl.allocator();

    var out_buf: [8192]u8 = undefined;
    var stdout_w = std.Io.File.stdout().writerStreaming(io, &out_buf);
    var err_buf: [4096]u8 = undefined;
    var stderr_w = std.Io.File.stderr().writerStreaming(io, &err_buf);

    // Parse global flags up front (may appear before or after subcommand).
    var workspace: ?[]const u8 = null;
    var team: ?[]const u8 = null;
    var format_flag: ?core.toon.OutputFormat = null;
    var human = isHumanEnv(env);
    var remote_url: ?[]const u8 = env.get("LEBOP_REMOTE_URL");
    var remote_token: ?[]const u8 = env.get("LEBOP_REMOTE_TOKEN");
    var omit_nulls = false;
    var actionable_next_only = false;

    var pos: std.ArrayList([]const u8) = .empty;
    var i: usize = 1;
    while (i < args.len) : (i += 1) {
        const a: []const u8 = args[i];
        if (std.mem.eql(u8, a, "--version") or std.mem.eql(u8, a, "-V")) {
            try stdout_w.interface.print("{s}\n", .{core.version.VERSION});
            try stdout_w.interface.flush();
            return .{ .exit_code = 0 };
        }
        if (std.mem.eql(u8, a, "--workspace") and i + 1 < args.len) {
            i += 1;
            workspace = args[i];
            continue;
        }
        if (std.mem.eql(u8, a, "--team") and i + 1 < args.len) {
            i += 1;
            team = args[i];
            continue;
        }
        if (std.mem.eql(u8, a, "--format") and i + 1 < args.len) {
            i += 1;
            format_flag = core.toon.OutputFormat.parse(args[i]) orelse .toon;
            continue;
        }
        if (std.mem.eql(u8, a, "--pretty")) {
            format_flag = .pretty;
            continue;
        }
        if (std.mem.eql(u8, a, "--json")) {
            if (format_flag == null) format_flag = .auto;
            continue;
        }
        if (std.mem.eql(u8, a, "--human")) {
            human = true;
            continue;
        }
        if (std.mem.eql(u8, a, "--remote") and i + 1 < args.len) {
            i += 1;
            remote_url = args[i];
            continue;
        }
        if (std.mem.eql(u8, a, "--remote-token") and i + 1 < args.len) {
            i += 1;
            remote_token = args[i];
            continue;
        }
        if (std.mem.eql(u8, a, "--omit-nulls")) {
            omit_nulls = true;
            continue;
        }
        if (std.mem.eql(u8, a, "--actionable-next")) {
            actionable_next_only = true;
            continue;
        }
        try pos.append(arena, a);
    }

    const effective_format = resolveCliFormat(format_flag, env);

    if (pos.items.len == 0 or std.mem.eql(u8, pos.items[0], "--help") or std.mem.eql(u8, pos.items[0], "-h")) {
        const help_json = try buildDenseHelpJson(arena);
        try emitPayload(arena, help_json, effective_format, human, &stdout_w.interface);
        try stdout_w.interface.flush();
        return .{ .exit_code = 0 };
    }
    if (std.mem.eql(u8, pos.items[0], "help")) {
        const help_json = if (pos.items.len >= 2)
            try buildCommandHelpJson(arena, pos.items[1])
        else
            try buildDenseHelpJson(arena);
        try emitPayload(arena, help_json, effective_format, human, &stdout_w.interface);
        try stdout_w.interface.flush();
        return .{ .exit_code = 0 };
    }

    const cmd = pos.items[0];
    const sub = pos.items[1..];

    // Universal per-command `--help` / `-h` generated from comptime schema.
    for (sub) |a| {
        if (std.mem.eql(u8, a, "--help") or std.mem.eql(u8, a, "-h")) {
            const help_json = try buildCommandHelpJson(arena, cmd);
            try emitPayload(arena, help_json, effective_format, human, &stdout_w.interface);
            try stdout_w.interface.flush();
            return .{ .exit_code = 0 };
        }
    }

    // Special subcommand: `lebop mcp [--profile compact|core|full] [--read-only] [--remote <url>]`
    if (std.mem.eql(u8, cmd, "mcp")) {
        var profile: core.ops.Profile = .core;
        var read_only = false;
        var j: usize = 0;
        while (j < sub.len) : (j += 1) {
            if (std.mem.eql(u8, sub[j], "--help") or std.mem.eql(u8, sub[j], "-h")) {
                try emitPayload(arena, "{\"schema_version\":2,\"cmd\":\"mcp\",\"usage\":\"lebop mcp [--profile compact|core|full] [--read-only] [--remote https://<worker>/mcp]\"}", effective_format, human, &stdout_w.interface);
                try stdout_w.interface.flush();
                return .{ .exit_code = 0 };
            }
            if (std.mem.eql(u8, sub[j], "--profile") and j + 1 < sub.len) {
                j += 1;
                profile = core.ops.Profile.parse(sub[j]) orelse .core;
            } else if (std.mem.eql(u8, sub[j], "--read-only")) {
                read_only = true;
            }
        }
        const rem_opt: ?mcp_stdio.RemoteMcpOpts = if (remote_url) |rurl|
            if (rurl.len > 0) .{ .url = rurl, .bearer_token = remote_token } else null
        else
            null;
        try mcp_stdio.runStdio(gpa, io, env, profile, workspace, read_only, rem_opt);
        return .{ .exit_code = 0 };
    }

    // Local & auth subcommand: `lebop auth status|list|login|switch` (never prints tokens)
    if (std.mem.eql(u8, cmd, "auth")) {
        const sub_cmd = if (sub.len > 0) sub[0] else "status";
        if (std.mem.eql(u8, sub_cmd, "status") or std.mem.eql(u8, sub_cmd, "list")) {
            const status_json = try native.fs.inspectAuthStatusJson(arena, io, env, workspace);
            try emitPayload(arena, status_json, effective_format, human, &stdout_w.interface);
            try stdout_w.interface.flush();
            return .{ .exit_code = 0 };
        }
        if (std.mem.eql(u8, sub_cmd, "switch") and sub.len >= 2) {
            const path = native.fs.switchAuthDefaultWorkspace(arena, io, env, sub[1]) catch |err| {
                const ej = try std.fmt.allocPrint(arena, "{{\"schema_version\":2,\"ok\":false,\"error\":{{\"code\":\"not_found\",\"message\":\"cannot switch workspace: {s}\"}}}}", .{@errorName(err)});
                try emitError(arena, ej, effective_format, human, &stdout_w.interface, &stderr_w.interface);
                try stdout_w.interface.flush();
                try stderr_w.interface.flush();
                return .{ .exit_code = 1 };
            };
            const ok_json = try std.fmt.allocPrint(arena, "{{\"schema_version\":2,\"switched\":true,\"default_workspace\":{s},\"path\":{s}}}", .{ try jsonQuote(arena, sub[1]), try jsonQuote(arena, path) });
            try emitPayload(arena, ok_json, effective_format, human, &stdout_w.interface);
            try stdout_w.interface.flush();
            return .{ .exit_code = 0 };
        }
        if (std.mem.eql(u8, sub_cmd, "login")) {
            var tok_opt: ?[]const u8 = null;
            var ws_opt: ?[]const u8 = workspace;
            var make_default = true;
            var skip_verify = false;
            var j: usize = 1;
            while (j < sub.len) : (j += 1) {
                const a = sub[j];
                if (std.mem.eql(u8, a, "--token") and j + 1 < sub.len) {
                    j += 1;
                    tok_opt = sub[j];
                } else if (std.mem.eql(u8, a, "--token-env") and j + 1 < sub.len) {
                    j += 1;
                    tok_opt = env.get(sub[j]);
                } else if (std.mem.eql(u8, a, "--no-default")) {
                    make_default = false;
                } else if (std.mem.eql(u8, a, "--no-verify")) {
                    skip_verify = true;
                }
            }
            const raw_tok = std.mem.trim(u8, tok_opt orelse env.get("LINEAR_API_KEY") orelse "", " \t\r\n");
            if (raw_tok.len == 0) {
                try emitError(arena, "{\"schema_version\":2,\"ok\":false,\"error\":{\"code\":\"invalid_arguments\",\"message\":\"provide --token <KEY> or --token-env <VAR>\"}}", effective_format, human, &stdout_w.interface, &stderr_w.interface);
                try stdout_w.interface.flush();
                try stderr_w.interface.flush();
                return .{ .exit_code = 2 };
            }

            var viewer_email: ?[]const u8 = null;
            if (!skip_verify) {
                var drv = native.http.NativeDriver.init(gpa, io);
                defer drv.deinit();
                const req_json = try std.fmt.allocPrint(
                    arena,
                    "{{\"op\":\"users.viewer\",\"surface\":\"cli\",\"token\":{s},\"arguments\":{{}}}}",
                    .{try jsonQuote(arena, raw_tok)},
                );
                const vres = try drv.runSession(req_json);
                defer gpa.free(vres.payload_json);
                if (vres.is_error) {
                    try emitError(arena, vres.payload_json, effective_format, human, &stdout_w.interface, &stderr_w.interface);
                    try stdout_w.interface.flush();
                    try stderr_w.interface.flush();
                    return .{ .exit_code = 1 };
                }
                const vp = std.json.parseFromSliceLeaky(std.json.Value, arena, vres.payload_json, .{}) catch null;
                if (vp) |v| {
                    if (v == .object) {
                        if (v.object.get("viewer")) |vv| {
                            if (vv == .object) {
                                if (vv.object.get("email")) |ev| {
                                    if (ev == .string) viewer_email = ev.string;
                                }
                            }
                        }
                        if (ws_opt == null) {
                            if (v.object.get("organization")) |ov| {
                                if (ov == .object) {
                                    if (ov.object.get("urlKey")) |uk| {
                                        if (uk == .string and uk.string.len > 0) ws_opt = uk.string;
                                    }
                                }
                            }
                        }
                    }
                }
            }
            const final_ws = ws_opt orelse "default";
            const saved_path = try native.fs.saveAuthWorkspaceToken(arena, io, env, final_ws, raw_tok, make_default);
            var out: std.Io.Writer.Allocating = .init(arena);
            var jw: std.json.Stringify = .{ .writer = &out.writer };
            try jw.beginObject();
            try jw.objectField("schema_version");
            try jw.write(core.version.SCHEMA_VERSION);
            try jw.objectField("authenticated");
            try jw.write(true);
            try jw.objectField("workspace");
            try jw.write(final_ws);
            try jw.objectField("viewer_email");
            if (viewer_email) |em| try jw.write(em) else try jw.write(null);
            try jw.objectField("path");
            try jw.write(saved_path);
            try jw.endObject();
            try emitPayload(arena, out.written(), effective_format, human, &stdout_w.interface);
            try stdout_w.interface.flush();
            return .{ .exit_code = 0 };
        }
        try emitError(arena, "{\"schema_version\":2,\"ok\":false,\"error\":{\"code\":\"invalid_arguments\",\"message\":\"usage: lebop auth status|list|login|switch\"}}", effective_format, human, &stdout_w.interface, &stderr_w.interface);
        try stdout_w.interface.flush();
        try stderr_w.interface.flush();
        return .{ .exit_code = 2 };
    }

    // Orchestrated local command: `lebop plan apply <DIR> --yes` (validates -> creates project & topo-sorted issues -> links -> writes linear_id back to .md)
    if (std.mem.eql(u8, cmd, "plan") and sub.len >= 2 and std.mem.eql(u8, sub[0], "apply")) {
        const plan_dir = sub[1];
        var confirm = false;
        for (sub[2..]) |a| {
            if (std.mem.eql(u8, a, "--yes") or std.mem.eql(u8, a, "--confirm")) confirm = true;
        }
        if (!confirm) {
            try emitError(arena, "{\"schema_version\":2,\"ok\":false,\"error\":{\"code\":\"validation_error\",\"message\":\"plan apply requires --yes\",\"hint\":\"run `lebop plan validate <dir>` first, then `lebop plan apply <dir> --yes`\"}}", effective_format, human, &stdout_w.interface, &stderr_w.interface);
            try stdout_w.interface.flush();
            try stderr_w.interface.flush();
            return .{ .exit_code = 1 };
        }
        const vfiles = try native.fs.readPlanDir(arena, io, plan_dir);
        const validation = try core.plan.validatePlan(arena, vfiles);
        if (!validation.valid) {
            const vjson = try core.ops_workspace.formatPlanValidationJson(arena, validation);
            try emitError(arena, vjson, effective_format, human, &stdout_w.interface, &stderr_w.interface);
            try stdout_w.interface.flush();
            try stderr_w.interface.flush();
            return .{ .exit_code = 1 };
        }

        const auth = try native.fs.resolveAuth(arena, io, env, workspace);
        var drv = native.http.NativeDriver.init(gpa, io);
        defer drv.deinit();

        const plan_team = validation.team orelse team orelse "LEB";
        const plan_proj_name = validation.project_name orelse "Plan Project";

        // 1. Create or reuse project
        var project_id: ?[]const u8 = validation.project_linear_id;
        if (project_id == null) {
            var p_args: std.Io.Writer.Allocating = .init(arena);
            var pw: std.json.Stringify = .{ .writer = &p_args.writer };
            try pw.beginObject();
            try pw.objectField("team");
            try pw.write(plan_team);
            try pw.objectField("name");
            try pw.write(plan_proj_name);
            try pw.endObject();
            const pres = try runLocalOp(gpa, arena, &drv, auth, "projects.create", p_args.written());
            defer gpa.free(pres.payload_json);
            if (pres.is_error) {
                try emitError(arena, pres.payload_json, effective_format, human, &stdout_w.interface, &stderr_w.interface);
                try stdout_w.interface.flush();
                try stderr_w.interface.flush();
                return .{ .exit_code = 1 };
            }
            const pp = try std.json.parseFromSliceLeaky(std.json.Value, arena, pres.payload_json, .{});
            if (pp == .object) {
                if (pp.object.get("project")) |po| {
                    if (po == .object) {
                        if (po.object.get("id")) |idv| {
                            if (idv == .string) project_id = try arena.dupe(u8, idv.string);
                        }
                    }
                }
            }
            if (project_id) |pid| {
                const pf_path = try std.fmt.allocPrint(arena, "{s}/_project.md", .{plan_dir});
                native.fs.upsertFrontmatterLinearId(arena, io, pf_path, pid) catch {};
            }
        }

        // 2. Create issues in Kahn topo order (parents before children)
        var slug_to_uuid = std.StringHashMapUnmanaged([]const u8){};
        var slug_to_ident = std.StringHashMapUnmanaged([]const u8){};
        var created_ids: std.ArrayList([]const u8) = .empty;

        for (validation.topo_order) |slug| {
            var target_iss: ?core.plan.PlanIssue = null;
            for (validation.issues) |iss| {
                if (std.mem.eql(u8, iss.slug, slug)) {
                    target_iss = iss;
                    break;
                }
            }
            const iss = target_iss orelse continue;
            if (iss.linear_id) |lid| {
                try slug_to_ident.put(arena, iss.slug, lid);
                continue;
            }
            var i_args: std.Io.Writer.Allocating = .init(arena);
            var iw: std.json.Stringify = .{ .writer = &i_args.writer };
            try iw.beginObject();
            try iw.objectField("team");
            try iw.write(plan_team);
            try iw.objectField("title");
            try iw.write(iss.title);
            if (iss.body.len > 0) {
                try iw.objectField("description");
                try iw.write(iss.body);
            }
            if (project_id) |pid| {
                try iw.objectField("project_id");
                try iw.write(pid);
            }
            if (iss.priority) |pr| {
                try iw.objectField("priority");
                try iw.write(pr);
            }
            if (iss.estimate) |es| {
                try iw.objectField("estimate");
                try iw.write(es);
            }
            if (iss.state) |st| {
                try iw.objectField("state");
                try iw.write(st);
            }
            if (iss.parent) |p_slug| {
                if (slug_to_uuid.get(p_slug)) |puuid| {
                    try iw.objectField("parent_id");
                    try iw.write(puuid);
                }
            }
            if (iss.labels.len > 0) {
                try iw.objectField("labels");
                try iw.beginArray();
                for (iss.labels) |lbl| try iw.write(lbl);
                try iw.endArray();
            }
            try iw.objectField("lint_fix");
            try iw.write(true);
            try iw.endObject();

            const ires = try runLocalOp(gpa, arena, &drv, auth, "issues.create", i_args.written());
            defer gpa.free(ires.payload_json);
            if (ires.is_error) {
                try emitError(arena, ires.payload_json, effective_format, human, &stdout_w.interface, &stderr_w.interface);
                try stdout_w.interface.flush();
                try stderr_w.interface.flush();
                return .{ .exit_code = 1 };
            }
            const ip = try std.json.parseFromSliceLeaky(std.json.Value, arena, ires.payload_json, .{});
            if (ip == .object) {
                if (ip.object.get("issue")) |io_v| {
                    if (io_v == .object) {
                        const new_uuid = if (io_v.object.get("id")) |v| (if (v == .string) try arena.dupe(u8, v.string) else "") else "";
                        const new_ident = if (io_v.object.get("identifier")) |v| (if (v == .string) try arena.dupe(u8, v.string) else "") else "";
                        if (new_uuid.len > 0) try slug_to_uuid.put(arena, iss.slug, new_uuid);
                        if (new_ident.len > 0) {
                            try slug_to_ident.put(arena, iss.slug, new_ident);
                            try created_ids.append(arena, new_ident);
                            const fpath = try std.fmt.allocPrint(arena, "{s}/{s}", .{ plan_dir, iss.file_name });
                            native.fs.upsertFrontmatterLinearId(arena, io, fpath, new_ident) catch {};
                        }
                    }
                }
            }
        }

        // 3. Wire blocks / blocked_by / related links
        var links_created: usize = 0;
        for (validation.issues) |iss| {
            const src_id = slug_to_uuid.get(iss.slug) orelse slug_to_ident.get(iss.slug) orelse continue;
            const groups = [_]struct { kind: []const u8, refs: []const []const u8 }{
                .{ .kind = "blocks", .refs = iss.blocks },
                .{ .kind = "blocked_by", .refs = iss.blocked_by },
                .{ .kind = "related", .refs = iss.related },
            };
            for (groups) |g| {
                for (g.refs) |ref| {
                    const dst_id = slug_to_uuid.get(ref) orelse slug_to_ident.get(ref) orelse ref;
                    var r_args: std.Io.Writer.Allocating = .init(arena);
                    var rw: std.json.Stringify = .{ .writer = &r_args.writer };
                    try rw.beginObject();
                    try rw.objectField("identifier");
                    try rw.write(src_id);
                    try rw.objectField("target");
                    try rw.write(dst_id);
                    try rw.objectField("type");
                    try rw.write(g.kind);
                    try rw.endObject();
                    const rres = try runLocalOp(gpa, arena, &drv, auth, "relations.create", r_args.written());
                    defer gpa.free(rres.payload_json);
                    if (!rres.is_error) links_created += 1;
                }
            }
        }

        var out: std.Io.Writer.Allocating = .init(arena);
        var jw: std.json.Stringify = .{ .writer = &out.writer };
        try jw.beginObject();
        try jw.objectField("schema_version");
        try jw.write(core.version.SCHEMA_VERSION);
        try jw.objectField("applied");
        try jw.write(true);
        try jw.objectField("project_id");
        if (project_id) |pid| try jw.write(pid) else try jw.write(null);
        try jw.objectField("created_issues");
        try jw.beginArray();
        for (created_ids.items) |cid| try jw.write(cid);
        try jw.endArray();
        try jw.objectField("links_created");
        try jw.write(links_created);
        try jw.endObject();
        try emitPayload(arena, out.written(), effective_format, human, &stdout_w.interface);
        try stdout_w.interface.flush();
        return .{ .exit_code = 0 };
    }

    // Local-only subcommand: `lebop config set-team <workspace> <team>` (comment-preserving YAML patcher)
    if (std.mem.eql(u8, cmd, "config")) {
        if (sub.len >= 3 and std.mem.eql(u8, sub[0], "set-team")) {
            const cfg_path = try native.fs.patchConfigDefaultTeam(arena, io, env, sub[1], sub[2]);
            var out: std.Io.Writer.Allocating = .init(arena);
            var jw: std.json.Stringify = .{ .writer = &out.writer };
            try jw.beginObject();
            try jw.objectField("schema_version");
            try jw.write(core.version.SCHEMA_VERSION);
            try jw.objectField("updated");
            try jw.write(true);
            try jw.objectField("workspace");
            try jw.write(sub[1]);
            try jw.objectField("default_team");
            try jw.write(sub[2]);
            try jw.objectField("path");
            try jw.write(cfg_path);
            try jw.endObject();
            try emitPayload(arena, out.written(), effective_format, human, &stdout_w.interface);
            try stdout_w.interface.flush();
            return .{ .exit_code = 0 };
        }
        try emitError(arena, "{\"schema_version\":2,\"ok\":false,\"error\":{\"code\":\"invalid_arguments\",\"message\":\"usage: lebop config set-team <workspace> <team>\"}}", effective_format, human, &stdout_w.interface, &stderr_w.interface);
        try stdout_w.interface.flush();
        try stderr_w.interface.flush();
        return .{ .exit_code = 2 };
    }

    // Resolve effective workspace name for cache helpers
    const effective_ws = workspace orelse env.get("LEBOP_WORKSPACE") orelse env.get("LEBOP_LIVE_WORKSPACE");

    // Build operation invocation JSON from CLI verb + flags.
    const parsed_cmd = parseCommand(arena, io, env, effective_ws, cmd, sub, team) catch |err| {
        const err_json = try std.fmt.allocPrint(
            arena,
            "{{\"schema_version\":2,\"ok\":false,\"error\":{{\"code\":\"invalid_arguments\",\"message\":\"CLI usage error ({s})\",\"hint\":\"run `lebop help` for the dense catalog\"}}}}",
            .{@errorName(err)},
        );
        try emitError(arena, err_json, effective_format, human, &stdout_w.interface, &stderr_w.interface);
        try stdout_w.interface.flush();
        try stderr_w.interface.flush();
        return .{ .exit_code = 2 };
    };

    var driver = native.http.NativeDriver.init(gpa, io);
    defer driver.deinit();

    const outcome = blk: {
        if (remote_url) |rurl| {
            if (rurl.len > 0) {
                const rpc_body = try std.fmt.allocPrint(
                    arena,
                    "{{\"op\":\"{s}\",\"workspace\":{s},\"arguments\":{s}}}",
                    .{
                        parsed_cmd.op_name,
                        if (effective_ws) |ws| try jsonQuote(arena, ws) else "null",
                        parsed_cmd.args_json,
                    },
                );
                break :blk try driver.postRemoteRpc(rurl, remote_token, effective_ws, rpc_body);
            }
        }

        const auth = native.fs.resolveAuth(arena, io, env, workspace) catch |err| {
            const err_json = try std.fmt.allocPrint(
                arena,
                "{{\"schema_version\":2,\"ok\":false,\"error\":{{\"code\":\"validation_error\",\"message\":\"auth/config error: {s}\"}}}}",
                .{@errorName(err)},
            );
            try emitError(arena, err_json, effective_format, human, &stdout_w.interface, &stderr_w.interface);
            try stdout_w.interface.flush();
            try stderr_w.interface.flush();
            return .{ .exit_code = 1 };
        };

        var req_out: std.Io.Writer.Allocating = .init(arena);
        var rw: std.json.Stringify = .{ .writer = &req_out.writer };
        try rw.beginObject();
        try rw.objectField("op");
        try rw.write(parsed_cmd.op_name);
        try rw.objectField("surface");
        try rw.write("cli");
        try rw.objectField("api_url");
        try rw.write(auth.api_url);
        try rw.objectField("omit_nulls");
        try rw.write(omit_nulls);
        try rw.objectField("actionable_next_only");
        try rw.write(actionable_next_only);
        if (auth.token.len > 0) {
            try rw.objectField("token");
            try rw.write(auth.token);
        }
        if (auth.workspace) |ws| {
            try rw.objectField("workspace");
            try rw.write(ws);
        }
        try rw.objectField("arguments");
        try rw.beginWriteRaw();
        try rw.writer.writeAll(parsed_cmd.args_json);
        rw.endWriteRaw();
        try rw.endObject();

        break :blk try driver.runSession(req_out.written());
    };
    defer gpa.free(outcome.payload_json);

    // Optional post-processing hooks: `--content-file`, `pull` cache writeback, `publish review` persist, `diff` Myers patch.
    var final_payload: []const u8 = outcome.payload_json;
    if (!outcome.is_error) {
        if (parsed_cmd.content_file) |cf_path| {
            if (extractIssueDescription(arena, outcome.payload_json)) |desc| {
                try native.fs.writeFileAtomic(io, cf_path, desc);
            }
        }
        if (parsed_cmd.write_pull_cache) {
            _ = native.fs.writePullCache(arena, io, env, effective_ws, outcome.payload_json) catch {};
        }
        if (parsed_cmd.save_review) {
            if (extractTopStr(arena, outcome.payload_json, "review_id")) |rid| {
                native.fs.savePublishReview(arena, io, env, rid, outcome.payload_json) catch {};
            }
        }
        if (parsed_cmd.diff_identifier) |diff_id| {
            const remote_desc = extractIssueDescription(arena, outcome.payload_json) orelse "";
            const local_opt = try native.fs.readCachedDescription(arena, io, env, effective_ws, diff_id);
            const local_desc = local_opt orelse remote_desc;
            const old_lbl = try std.fmt.allocPrint(arena, "a/{s}/description.md", .{diff_id});
            const new_lbl = try std.fmt.allocPrint(arena, "b/{s}/description.md", .{diff_id});
            const patch_opt = try core.diff.createUnifiedPatch(arena, old_lbl, new_lbl, remote_desc, local_desc, "remote", "local_cache", 3);

            var diff_out: std.Io.Writer.Allocating = .init(arena);
            var dw: std.json.Stringify = .{ .writer = &diff_out.writer };
            try dw.beginObject();
            try dw.objectField("schema_version");
            try dw.write(core.version.SCHEMA_VERSION);
            try dw.objectField("identifier");
            try dw.write(diff_id);
            try dw.objectField("cached");
            try dw.write(local_opt != null);
            try dw.objectField("changed");
            try dw.write(patch_opt != null);
            try dw.objectField("diff");
            if (patch_opt) |p| try dw.write(p) else try dw.write("");
            try dw.endObject();
            final_payload = diff_out.written();
        }
    }

    if (outcome.is_error) {
        try emitError(arena, outcome.payload_json, effective_format, human, &stdout_w.interface, &stderr_w.interface);
        try stdout_w.interface.flush();
        try stderr_w.interface.flush();
        return .{ .exit_code = 1 };
    }

    try emitPayload(arena, final_payload, effective_format, human, &stdout_w.interface);
    try stdout_w.interface.flush();
    return .{ .exit_code = 0 };
}

const ParsedCmd = struct {
    op_name: []const u8,
    args_json: []const u8,
    content_file: ?[]const u8 = null,
    write_pull_cache: bool = false,
    save_review: bool = false,
    diff_identifier: ?[]const u8 = null,
};

fn parseCommand(
    arena: std.mem.Allocator,
    io: std.Io,
    env: *const std.process.Environ.Map,
    workspace: ?[]const u8,
    cmd: []const u8,
    sub: []const []const u8,
    global_team: ?[]const u8,
) !ParsedCmd {
    if (std.mem.eql(u8, cmd, "teams")) {
        return .{ .op_name = "teams.list", .args_json = "{}" };
    }

    if (std.mem.eql(u8, cmd, "show")) {
        var ids: std.ArrayList([]const u8) = .empty;
        var include_comments = false;
        var include_relations = true;
        var full_content = false;
        var max_bytes: ?i64 = null;
        var fields: ?[]const u8 = null;
        var content_file: ?[]const u8 = null;

        var j: usize = 0;
        while (j < sub.len) : (j += 1) {
            const a = sub[j];
            if (std.mem.eql(u8, a, "--comments")) {
                include_comments = true;
            } else if (std.mem.eql(u8, a, "--no-relations")) {
                include_relations = false;
            } else if (std.mem.eql(u8, a, "--full-content")) {
                full_content = true;
            } else if (std.mem.eql(u8, a, "--max-bytes") and j + 1 < sub.len) {
                j += 1;
                max_bytes = try std.fmt.parseInt(i64, sub[j], 10);
            } else if (std.mem.eql(u8, a, "--fields") and j + 1 < sub.len) {
                j += 1;
                fields = sub[j];
            } else if (std.mem.eql(u8, a, "--content-file") and j + 1 < sub.len) {
                j += 1;
                content_file = sub[j];
                full_content = true;
            } else if (std.mem.startsWith(u8, a, "-")) {
                return error.UnknownFlag;
            } else {
                try ids.append(arena, a);
            }
        }
        if (ids.items.len == 0) return error.MissingIdentifier;

        var out: std.Io.Writer.Allocating = .init(arena);
        var jw: std.json.Stringify = .{ .writer = &out.writer };
        try jw.beginObject();
        if (ids.items.len == 1) {
            try jw.objectField("identifier");
            try jw.write(ids.items[0]);
        } else {
            try jw.objectField("identifiers");
            try jw.beginArray();
            for (ids.items) |id| try jw.write(id);
            try jw.endArray();
        }
        try jw.objectField("include_comments");
        try jw.write(include_comments);
        try jw.objectField("include_relations");
        try jw.write(include_relations);
        try jw.objectField("full_content");
        try jw.write(full_content);
        if (max_bytes) |mb| {
            try jw.objectField("max_bytes");
            try jw.write(mb);
        }
        if (fields) |f| {
            try jw.objectField("fields");
            try jw.write(f);
        }
        try jw.endObject();
        return .{ .op_name = "issues.get", .args_json = try out.toOwnedSlice(), .content_file = content_file };
    }

    if (std.mem.eql(u8, cmd, "list")) {
        var team = global_team;
        var all_teams = false;
        var state: ?[]const u8 = null;
        var state_type: ?[]const u8 = null;
        var project: ?[]const u8 = null;
        var assignee: ?[]const u8 = null;
        var unassigned = false;
        var priority: ?i64 = null;
        var search: ?[]const u8 = null;
        var limit: ?i64 = null;
        var cursor: ?[]const u8 = null;
        var fields: ?[]const u8 = null;
        var labels: std.ArrayList([]const u8) = .empty;

        var j: usize = 0;
        while (j < sub.len) : (j += 1) {
            const a = sub[j];
            if (std.mem.eql(u8, a, "--all-teams")) {
                all_teams = true;
            } else if (std.mem.eql(u8, a, "--unassigned")) {
                unassigned = true;
            } else if (std.mem.eql(u8, a, "--team") and j + 1 < sub.len) {
                j += 1;
                team = sub[j];
            } else if (std.mem.eql(u8, a, "--state") and j + 1 < sub.len) {
                j += 1;
                state = sub[j];
            } else if (std.mem.eql(u8, a, "--state-type") and j + 1 < sub.len) {
                j += 1;
                state_type = sub[j];
            } else if (std.mem.eql(u8, a, "--project") and j + 1 < sub.len) {
                j += 1;
                project = sub[j];
            } else if (std.mem.eql(u8, a, "--assignee") and j + 1 < sub.len) {
                j += 1;
                assignee = sub[j];
            } else if (std.mem.eql(u8, a, "--priority") and j + 1 < sub.len) {
                j += 1;
                priority = try std.fmt.parseInt(i64, sub[j], 10);
            } else if (std.mem.eql(u8, a, "--search") and j + 1 < sub.len) {
                j += 1;
                search = sub[j];
            } else if (std.mem.eql(u8, a, "--limit") and j + 1 < sub.len) {
                j += 1;
                limit = try std.fmt.parseInt(i64, sub[j], 10);
            } else if (std.mem.eql(u8, a, "--cursor") and j + 1 < sub.len) {
                j += 1;
                cursor = sub[j];
            } else if (std.mem.eql(u8, a, "--fields") and j + 1 < sub.len) {
                j += 1;
                fields = sub[j];
            } else if (std.mem.eql(u8, a, "--label") and j + 1 < sub.len) {
                j += 1;
                try labels.append(arena, sub[j]);
            } else {
                return error.UnknownFlag;
            }
        }

        var out: std.Io.Writer.Allocating = .init(arena);
        var jw: std.json.Stringify = .{ .writer = &out.writer };
        try jw.beginObject();
        if (team) |t| {
            try jw.objectField("team");
            try jw.write(t);
        }
        if (all_teams) {
            try jw.objectField("all_teams");
            try jw.write(true);
        }
        if (state) |s| {
            try jw.objectField("state");
            try jw.write(s);
        }
        if (state_type) |st| {
            try jw.objectField("state_type");
            try jw.write(st);
        }
        if (project) |p| {
            try jw.objectField("project");
            try jw.write(p);
        }
        if (assignee) |as| {
            try jw.objectField("assignee");
            try jw.write(as);
        }
        if (unassigned) {
            try jw.objectField("unassigned");
            try jw.write(true);
        }
        if (priority) |pr| {
            try jw.objectField("priority");
            try jw.write(pr);
        }
        if (search) |sr| {
            try jw.objectField("search");
            try jw.write(sr);
        }
        if (limit) |lm| {
            try jw.objectField("limit");
            try jw.write(lm);
        }
        if (cursor) |cu| {
            try jw.objectField("cursor");
            try jw.write(cu);
        }
        if (fields) |fl| {
            try jw.objectField("fields");
            try jw.write(fl);
        }
        if (labels.items.len > 0) {
            try jw.objectField("label");
            try jw.beginArray();
            for (labels.items) |lb| try jw.write(lb);
            try jw.endArray();
        }
        try jw.endObject();
        return .{ .op_name = "issues.list", .args_json = try out.toOwnedSlice() };
    }

    // AXI #1 + #3 + #6: `lebop set <ID> --title ... --priority ... --patch-old ... --patch-new ... --lint-fix`
    if (std.mem.eql(u8, cmd, "set")) {
        if (sub.len == 0) return error.MissingIdentifier;
        var identifier: ?[]const u8 = null;
        var title: ?[]const u8 = null;
        var description: ?[]const u8 = null;
        var patch_old: ?[]const u8 = null;
        var patch_new: ?[]const u8 = null;
        var priority: ?i64 = null;
        var estimate: ?i64 = null;
        var state_id: ?[]const u8 = null;
        var due_date: ?[]const u8 = null;
        var expected_updated_at: ?[]const u8 = null;
        var lint_fix = false;

        var j: usize = 0;
        while (j < sub.len) : (j += 1) {
            const a = sub[j];
            if (std.mem.eql(u8, a, "--title") and j + 1 < sub.len) {
                j += 1;
                title = sub[j];
            } else if (std.mem.eql(u8, a, "--description") and j + 1 < sub.len) {
                j += 1;
                description = sub[j];
            } else if (std.mem.eql(u8, a, "--patch-old") and j + 1 < sub.len) {
                j += 1;
                patch_old = sub[j];
            } else if (std.mem.eql(u8, a, "--patch-new") and j + 1 < sub.len) {
                j += 1;
                patch_new = sub[j];
            } else if (std.mem.eql(u8, a, "--priority") and j + 1 < sub.len) {
                j += 1;
                priority = try std.fmt.parseInt(i64, sub[j], 10);
            } else if (std.mem.eql(u8, a, "--estimate") and j + 1 < sub.len) {
                j += 1;
                estimate = try std.fmt.parseInt(i64, sub[j], 10);
            } else if (std.mem.eql(u8, a, "--state-id") and j + 1 < sub.len) {
                j += 1;
                state_id = sub[j];
            } else if (std.mem.eql(u8, a, "--due-date") and j + 1 < sub.len) {
                j += 1;
                due_date = sub[j];
            } else if (std.mem.eql(u8, a, "--expected-updated-at") and j + 1 < sub.len) {
                j += 1;
                expected_updated_at = sub[j];
            } else if (std.mem.eql(u8, a, "--lint-fix")) {
                lint_fix = true;
            } else if (!std.mem.startsWith(u8, a, "-") and identifier == null) {
                identifier = a;
            } else {
                return error.UnknownFlag;
            }
        }
        const id = identifier orelse return error.MissingIdentifier;

        var out: std.Io.Writer.Allocating = .init(arena);
        var jw: std.json.Stringify = .{ .writer = &out.writer };
        try jw.beginObject();
        try jw.objectField("identifier");
        try jw.write(id);
        if (title) |v| {
            try jw.objectField("title");
            try jw.write(v);
        }
        if (description) |v| {
            try jw.objectField("description");
            try jw.write(v);
        }
        if (patch_old != null and patch_new != null) {
            try jw.objectField("description_patch");
            try jw.beginArray();
            try jw.beginObject();
            try jw.objectField("old");
            try jw.write(patch_old.?);
            try jw.objectField("new");
            try jw.write(patch_new.?);
            try jw.endObject();
            try jw.endArray();
        }
        if (priority) |v| {
            try jw.objectField("priority");
            try jw.write(v);
        }
        if (estimate) |v| {
            try jw.objectField("estimate");
            try jw.write(v);
        }
        if (state_id) |v| {
            try jw.objectField("state_id");
            try jw.write(v);
        }
        if (due_date) |v| {
            try jw.objectField("due_date");
            try jw.write(v);
        }
        if (expected_updated_at) |v| {
            try jw.objectField("expected_updated_at");
            try jw.write(v);
        }
        if (lint_fix) {
            try jw.objectField("lint_fix");
            try jw.write(true);
        }
        try jw.endObject();
        return .{ .op_name = "issues.update", .args_json = try out.toOwnedSlice() };
    }

    if (std.mem.eql(u8, cmd, "lint")) {
        var fix = false;
        var file_path: ?[]const u8 = null;
        var inline_text: ?[]const u8 = null;

        var j: usize = 0;
        while (j < sub.len) : (j += 1) {
            const a = sub[j];
            if (std.mem.eql(u8, a, "--fix")) {
                fix = true;
            } else if (std.mem.eql(u8, a, "--text") and j + 1 < sub.len) {
                j += 1;
                inline_text = sub[j];
            } else if (!std.mem.startsWith(u8, a, "-") and file_path == null) {
                file_path = a;
            } else {
                return error.UnknownFlag;
            }
        }
        const content: []const u8 = if (inline_text) |t|
            t
        else if (file_path) |p|
            try std.Io.Dir.cwd().readFileAlloc(io, p, arena, .limited(4 * 1024 * 1024))
        else
            return error.MissingLintInput;

        var out: std.Io.Writer.Allocating = .init(arena);
        var jw: std.json.Stringify = .{ .writer = &out.writer };
        try jw.beginObject();
        try jw.objectField("content");
        try jw.write(content);
        try jw.objectField("fix");
        try jw.write(fix);
        try jw.endObject();
        return .{ .op_name = "lint.text", .args_json = try out.toOwnedSlice() };
    }

    if (std.mem.eql(u8, cmd, "raw")) {
        var query: ?[]const u8 = null;
        var allow_mut = false;
        var confirm = false;
        var j: usize = 0;
        while (j < sub.len) : (j += 1) {
            const a = sub[j];
            if (std.mem.eql(u8, a, "--allow-mutation")) {
                allow_mut = true;
            } else if (std.mem.eql(u8, a, "--yes") or std.mem.eql(u8, a, "--confirm")) {
                confirm = true;
            } else if (!std.mem.startsWith(u8, a, "-") and query == null) {
                query = a;
            } else {
                return error.UnknownFlag;
            }
        }
        const q = query orelse return error.MissingQuery;
        var out: std.Io.Writer.Allocating = .init(arena);
        var jw: std.json.Stringify = .{ .writer = &out.writer };
        try jw.beginObject();
        try jw.objectField("query");
        try jw.write(q);
        if (allow_mut) {
            try jw.objectField("allow_mutation");
            try jw.write(true);
        }
        if (confirm) {
            try jw.objectField("confirm");
            try jw.write(true);
        }
        try jw.endObject();
        return .{ .op_name = "raw.graphql", .args_json = try out.toOwnedSlice() };
    }

    // `lebop new --team K --title T [--description ...] [--state ...] [--priority N] [--estimate N] [--project ...] [--label ...] [--due-date ...] [--parent-id ...] [--lint-fix]`
    if (std.mem.eql(u8, cmd, "new") or std.mem.eql(u8, cmd, "create")) {
        var team_k = global_team;
        var title: ?[]const u8 = null;
        var description: ?[]const u8 = null;
        var state: ?[]const u8 = null;
        var state_id: ?[]const u8 = null;
        var project: ?[]const u8 = null;
        var project_id: ?[]const u8 = null;
        var priority: ?i64 = null;
        var estimate: ?i64 = null;
        var due_date: ?[]const u8 = null;
        var parent_id: ?[]const u8 = null;
        var lint_fix = false;
        var labels: std.ArrayList([]const u8) = .empty;

        var j: usize = 0;
        while (j < sub.len) : (j += 1) {
            const a = sub[j];
            if (std.mem.eql(u8, a, "--team") and j + 1 < sub.len) {
                j += 1;
                team_k = sub[j];
            } else if (std.mem.eql(u8, a, "--title") and j + 1 < sub.len) {
                j += 1;
                title = sub[j];
            } else if ((std.mem.eql(u8, a, "--description") or std.mem.eql(u8, a, "-d")) and j + 1 < sub.len) {
                j += 1;
                description = sub[j];
            } else if (std.mem.eql(u8, a, "--state") and j + 1 < sub.len) {
                j += 1;
                state = sub[j];
            } else if (std.mem.eql(u8, a, "--state-id") and j + 1 < sub.len) {
                j += 1;
                state_id = sub[j];
            } else if (std.mem.eql(u8, a, "--project") and j + 1 < sub.len) {
                j += 1;
                project = sub[j];
            } else if (std.mem.eql(u8, a, "--project-id") and j + 1 < sub.len) {
                j += 1;
                project_id = sub[j];
            } else if (std.mem.eql(u8, a, "--priority") and j + 1 < sub.len) {
                j += 1;
                priority = try std.fmt.parseInt(i64, sub[j], 10);
            } else if (std.mem.eql(u8, a, "--estimate") and j + 1 < sub.len) {
                j += 1;
                estimate = try std.fmt.parseInt(i64, sub[j], 10);
            } else if (std.mem.eql(u8, a, "--due-date") and j + 1 < sub.len) {
                j += 1;
                due_date = sub[j];
            } else if (std.mem.eql(u8, a, "--parent-id") and j + 1 < sub.len) {
                j += 1;
                parent_id = sub[j];
            } else if (std.mem.eql(u8, a, "--label") and j + 1 < sub.len) {
                j += 1;
                try labels.append(arena, sub[j]);
            } else if (std.mem.eql(u8, a, "--lint-fix")) {
                lint_fix = true;
            } else if (!std.mem.startsWith(u8, a, "-") and title == null) {
                title = a;
            } else {
                return error.UnknownFlag;
            }
        }
        const tk = team_k orelse env.get("LEBOP_LIVE_TEAM") orelse return error.MissingTeam;
        const ti = title orelse return error.MissingTitle;

        var out: std.Io.Writer.Allocating = .init(arena);
        var jw: std.json.Stringify = .{ .writer = &out.writer };
        try jw.beginObject();
        try jw.objectField("team");
        try jw.write(tk);
        try jw.objectField("title");
        try jw.write(ti);
        if (description) |v| {
            try jw.objectField("description");
            try jw.write(v);
        }
        if (state) |v| {
            try jw.objectField("state");
            try jw.write(v);
        }
        if (state_id) |v| {
            try jw.objectField("state_id");
            try jw.write(v);
        }
        if (project) |v| {
            try jw.objectField("project");
            try jw.write(v);
        }
        if (project_id) |v| {
            try jw.objectField("project_id");
            try jw.write(v);
        }
        if (priority) |v| {
            try jw.objectField("priority");
            try jw.write(v);
        }
        if (estimate) |v| {
            try jw.objectField("estimate");
            try jw.write(v);
        }
        if (due_date) |v| {
            try jw.objectField("due_date");
            try jw.write(v);
        }
        if (parent_id) |v| {
            try jw.objectField("parent_id");
            try jw.write(v);
        }
        if (labels.items.len > 0) {
            try jw.objectField("labels");
            try jw.beginArray();
            for (labels.items) |l| try jw.write(l);
            try jw.endArray();
        }
        if (lint_fix) {
            try jw.objectField("lint_fix");
            try jw.write(true);
        }
        try jw.endObject();
        return .{ .op_name = "issues.create", .args_json = try out.toOwnedSlice() };
    }

    // `lebop archive <ID> --yes`
    if (std.mem.eql(u8, cmd, "archive")) {
        var identifier: ?[]const u8 = null;
        var confirm = false;
        for (sub) |a| {
            if (std.mem.eql(u8, a, "--yes") or std.mem.eql(u8, a, "--confirm")) {
                confirm = true;
            } else if (!std.mem.startsWith(u8, a, "-") and identifier == null) {
                identifier = a;
            } else {
                return error.UnknownFlag;
            }
        }
        const id = identifier orelse return error.MissingIdentifier;
        var out: std.Io.Writer.Allocating = .init(arena);
        var jw: std.json.Stringify = .{ .writer = &out.writer };
        try jw.beginObject();
        try jw.objectField("identifier");
        try jw.write(id);
        try jw.objectField("confirm");
        try jw.write(confirm);
        try jw.endObject();
        return .{ .op_name = "issues.archive", .args_json = try out.toOwnedSlice() };
    }

    // `lebop comment list <ID> [--limit N] [--cursor ...]` | `lebop comment add <ID> --body "..." [--parent-id ...] [--lint-fix]`
    if (std.mem.eql(u8, cmd, "comment")) {
        if (sub.len == 0) return error.MissingSubcommand;
        const action = sub[0];
        const rest = sub[1..];
        if (std.mem.eql(u8, action, "list")) {
            var identifier: ?[]const u8 = null;
            var limit: ?i64 = null;
            var cursor: ?[]const u8 = null;
            var j: usize = 0;
            while (j < rest.len) : (j += 1) {
                const a = rest[j];
                if (std.mem.eql(u8, a, "--limit") and j + 1 < rest.len) {
                    j += 1;
                    limit = try std.fmt.parseInt(i64, rest[j], 10);
                } else if (std.mem.eql(u8, a, "--cursor") and j + 1 < rest.len) {
                    j += 1;
                    cursor = rest[j];
                } else if (!std.mem.startsWith(u8, a, "-") and identifier == null) {
                    identifier = a;
                } else {
                    return error.UnknownFlag;
                }
            }
            const id = identifier orelse return error.MissingIdentifier;
            var out: std.Io.Writer.Allocating = .init(arena);
            var jw: std.json.Stringify = .{ .writer = &out.writer };
            try jw.beginObject();
            try jw.objectField("identifier");
            try jw.write(id);
            if (limit) |v| {
                try jw.objectField("limit");
                try jw.write(v);
            }
            if (cursor) |v| {
                try jw.objectField("cursor");
                try jw.write(v);
            }
            try jw.endObject();
            return .{ .op_name = "comments.list", .args_json = try out.toOwnedSlice() };
        }
        if (std.mem.eql(u8, action, "add")) {
            var identifier: ?[]const u8 = null;
            var body: ?[]const u8 = null;
            var parent_id: ?[]const u8 = null;
            var lint_fix = false;
            var j: usize = 0;
            while (j < rest.len) : (j += 1) {
                const a = rest[j];
                if ((std.mem.eql(u8, a, "--body") or std.mem.eql(u8, a, "-b")) and j + 1 < rest.len) {
                    j += 1;
                    body = rest[j];
                } else if (std.mem.eql(u8, a, "--parent-id") and j + 1 < rest.len) {
                    j += 1;
                    parent_id = rest[j];
                } else if (std.mem.eql(u8, a, "--lint-fix")) {
                    lint_fix = true;
                } else if (!std.mem.startsWith(u8, a, "-")) {
                    if (identifier == null) identifier = a else if (body == null) body = a else return error.UnknownFlag;
                } else {
                    return error.UnknownFlag;
                }
            }
            const id = identifier orelse return error.MissingIdentifier;
            const b = body orelse return error.MissingBody;
            var out: std.Io.Writer.Allocating = .init(arena);
            var jw: std.json.Stringify = .{ .writer = &out.writer };
            try jw.beginObject();
            try jw.objectField("identifier");
            try jw.write(id);
            try jw.objectField("body");
            try jw.write(b);
            if (parent_id) |v| {
                try jw.objectField("parent_id");
                try jw.write(v);
            }
            if (lint_fix) {
                try jw.objectField("lint_fix");
                try jw.write(true);
            }
            try jw.endObject();
            return .{ .op_name = "comments.add", .args_json = try out.toOwnedSlice() };
        }
        return error.UnknownSubcommand;
    }

    // `lebop projects [--team K] [--all-teams] [--state ...] [--limit N] [--cursor ...]`
    if (std.mem.eql(u8, cmd, "projects")) {
        var team_k = global_team;
        var all_teams = false;
        var state: ?[]const u8 = null;
        var include_archived = false;
        var limit: ?i64 = null;
        var cursor: ?[]const u8 = null;
        var j: usize = 0;
        while (j < sub.len) : (j += 1) {
            const a = sub[j];
            if (std.mem.eql(u8, a, "--all-teams")) {
                all_teams = true;
            } else if (std.mem.eql(u8, a, "--include-archived")) {
                include_archived = true;
            } else if (std.mem.eql(u8, a, "--team") and j + 1 < sub.len) {
                j += 1;
                team_k = sub[j];
            } else if (std.mem.eql(u8, a, "--state") and j + 1 < sub.len) {
                j += 1;
                state = sub[j];
            } else if (std.mem.eql(u8, a, "--limit") and j + 1 < sub.len) {
                j += 1;
                limit = try std.fmt.parseInt(i64, sub[j], 10);
            } else if (std.mem.eql(u8, a, "--cursor") and j + 1 < sub.len) {
                j += 1;
                cursor = sub[j];
            } else {
                return error.UnknownFlag;
            }
        }
        var out: std.Io.Writer.Allocating = .init(arena);
        var jw: std.json.Stringify = .{ .writer = &out.writer };
        try jw.beginObject();
        if (team_k) |v| {
            try jw.objectField("team");
            try jw.write(v);
        }
        if (all_teams) {
            try jw.objectField("all_teams");
            try jw.write(true);
        }
        if (state) |v| {
            try jw.objectField("state");
            try jw.write(v);
        }
        if (include_archived) {
            try jw.objectField("include_archived");
            try jw.write(true);
        }
        if (limit) |v| {
            try jw.objectField("limit");
            try jw.write(v);
        }
        if (cursor) |v| {
            try jw.objectField("cursor");
            try jw.write(v);
        }
        try jw.endObject();
        return .{ .op_name = "projects.list", .args_json = try out.toOwnedSlice() };
    }

    // `lebop project view <UUID> | create --team K --name N | update <UUID> ...`
    if (std.mem.eql(u8, cmd, "project")) {
        if (sub.len == 0) return error.MissingSubcommand;
        if (std.mem.eql(u8, sub[0], "create")) {
            var team_k = global_team;
            var name: ?[]const u8 = null;
            var description: ?[]const u8 = null;
            var content: ?[]const u8 = null;
            var state: ?[]const u8 = null;
            var start_date: ?[]const u8 = null;
            var target_date: ?[]const u8 = null;
            var j: usize = 1;
            while (j < sub.len) : (j += 1) {
                const a = sub[j];
                if (std.mem.eql(u8, a, "--team") and j + 1 < sub.len) {
                    j += 1;
                    team_k = sub[j];
                } else if (std.mem.eql(u8, a, "--name") and j + 1 < sub.len) {
                    j += 1;
                    name = sub[j];
                } else if (std.mem.eql(u8, a, "--description") and j + 1 < sub.len) {
                    j += 1;
                    description = sub[j];
                } else if (std.mem.eql(u8, a, "--content") and j + 1 < sub.len) {
                    j += 1;
                    content = sub[j];
                } else if (std.mem.eql(u8, a, "--state") and j + 1 < sub.len) {
                    j += 1;
                    state = sub[j];
                } else if (std.mem.eql(u8, a, "--start-date") and j + 1 < sub.len) {
                    j += 1;
                    start_date = sub[j];
                } else if (std.mem.eql(u8, a, "--target-date") and j + 1 < sub.len) {
                    j += 1;
                    target_date = sub[j];
                } else if (!std.mem.startsWith(u8, a, "-") and name == null) {
                    name = a;
                } else {
                    return error.UnknownFlag;
                }
            }
            const tk = team_k orelse env.get("LEBOP_LIVE_TEAM") orelse return error.MissingTeam;
            const nm = name orelse return error.MissingName;
            var out: std.Io.Writer.Allocating = .init(arena);
            var jw: std.json.Stringify = .{ .writer = &out.writer };
            try jw.beginObject();
            try jw.objectField("team");
            try jw.write(tk);
            try jw.objectField("name");
            try jw.write(nm);
            if (description) |v| {
                try jw.objectField("description");
                try jw.write(v);
            }
            if (content) |v| {
                try jw.objectField("content");
                try jw.write(v);
            }
            if (state) |v| {
                try jw.objectField("state");
                try jw.write(v);
            }
            if (start_date) |v| {
                try jw.objectField("start_date");
                try jw.write(v);
            }
            if (target_date) |v| {
                try jw.objectField("target_date");
                try jw.write(v);
            }
            try jw.endObject();
            return .{ .op_name = "projects.create", .args_json = try out.toOwnedSlice() };
        }
        if (std.mem.eql(u8, sub[0], "update")) {
            var id: ?[]const u8 = null;
            var name: ?[]const u8 = null;
            var description: ?[]const u8 = null;
            var content: ?[]const u8 = null;
            var state: ?[]const u8 = null;
            var j: usize = 1;
            while (j < sub.len) : (j += 1) {
                const a = sub[j];
                if (std.mem.eql(u8, a, "--name") and j + 1 < sub.len) {
                    j += 1;
                    name = sub[j];
                } else if (std.mem.eql(u8, a, "--description") and j + 1 < sub.len) {
                    j += 1;
                    description = sub[j];
                } else if (std.mem.eql(u8, a, "--content") and j + 1 < sub.len) {
                    j += 1;
                    content = sub[j];
                } else if (std.mem.eql(u8, a, "--state") and j + 1 < sub.len) {
                    j += 1;
                    state = sub[j];
                } else if (!std.mem.startsWith(u8, a, "-") and id == null) {
                    id = a;
                } else {
                    return error.UnknownFlag;
                }
            }
            const pid = id orelse return error.MissingIdentifier;
            var out: std.Io.Writer.Allocating = .init(arena);
            var jw: std.json.Stringify = .{ .writer = &out.writer };
            try jw.beginObject();
            try jw.objectField("id");
            try jw.write(pid);
            if (name) |v| {
                try jw.objectField("name");
                try jw.write(v);
            }
            if (description) |v| {
                try jw.objectField("description");
                try jw.write(v);
            }
            if (content) |v| {
                try jw.objectField("content");
                try jw.write(v);
            }
            if (state) |v| {
                try jw.objectField("state");
                try jw.write(v);
            }
            try jw.endObject();
            return .{ .op_name = "projects.update", .args_json = try out.toOwnedSlice() };
        }
        const rest = if (std.mem.eql(u8, sub[0], "view") or std.mem.eql(u8, sub[0], "show")) sub[1..] else sub;
        var id: ?[]const u8 = null;
        var full_content = false;
        var max_bytes: ?i64 = null;
        var j: usize = 0;
        while (j < rest.len) : (j += 1) {
            const a = rest[j];
            if (std.mem.eql(u8, a, "--full-content")) {
                full_content = true;
            } else if (std.mem.eql(u8, a, "--max-bytes") and j + 1 < rest.len) {
                j += 1;
                max_bytes = try std.fmt.parseInt(i64, rest[j], 10);
            } else if (!std.mem.startsWith(u8, a, "-") and id == null) {
                id = a;
            } else {
                return error.UnknownFlag;
            }
        }
        const pid = id orelse return error.MissingIdentifier;
        var out: std.Io.Writer.Allocating = .init(arena);
        var jw: std.json.Stringify = .{ .writer = &out.writer };
        try jw.beginObject();
        try jw.objectField("id");
        try jw.write(pid);
        try jw.objectField("full_content");
        try jw.write(full_content);
        if (max_bytes) |v| {
            try jw.objectField("max_bytes");
            try jw.write(v);
        }
        try jw.endObject();
        return .{ .op_name = "projects.get", .args_json = try out.toOwnedSlice() };
    }

    // `lebop search <QUERY> [--team K] [--limit N]`
    if (std.mem.eql(u8, cmd, "search")) {
        var query_s: ?[]const u8 = null;
        var team_k = global_team;
        var limit: ?i64 = null;
        var j: usize = 0;
        while (j < sub.len) : (j += 1) {
            const a = sub[j];
            if (std.mem.eql(u8, a, "--team") and j + 1 < sub.len) {
                j += 1;
                team_k = sub[j];
            } else if (std.mem.eql(u8, a, "--limit") and j + 1 < sub.len) {
                j += 1;
                limit = try std.fmt.parseInt(i64, sub[j], 10);
            } else if (!std.mem.startsWith(u8, a, "-") and query_s == null) {
                query_s = a;
            } else {
                return error.UnknownFlag;
            }
        }
        const q = query_s orelse return error.MissingQuery;
        var out: std.Io.Writer.Allocating = .init(arena);
        var jw: std.json.Stringify = .{ .writer = &out.writer };
        try jw.beginObject();
        try jw.objectField("query");
        try jw.write(q);
        if (team_k) |v| {
            try jw.objectField("team");
            try jw.write(v);
        }
        if (limit) |v| {
            try jw.objectField("limit");
            try jw.write(v);
        }
        try jw.endObject();
        return .{ .op_name = "search.linear", .args_json = try out.toOwnedSlice() };
    }

    // `lebop history <ID> [--since ISO] [--limit N] [--cursor ...]`
    if (std.mem.eql(u8, cmd, "history")) {
        var identifier: ?[]const u8 = null;
        var since: ?[]const u8 = null;
        var limit: ?i64 = null;
        var cursor: ?[]const u8 = null;
        var j: usize = 0;
        while (j < sub.len) : (j += 1) {
            const a = sub[j];
            if (std.mem.eql(u8, a, "--since") and j + 1 < sub.len) {
                j += 1;
                since = sub[j];
            } else if (std.mem.eql(u8, a, "--limit") and j + 1 < sub.len) {
                j += 1;
                limit = try std.fmt.parseInt(i64, sub[j], 10);
            } else if (std.mem.eql(u8, a, "--cursor") and j + 1 < sub.len) {
                j += 1;
                cursor = sub[j];
            } else if (!std.mem.startsWith(u8, a, "-") and identifier == null) {
                identifier = a;
            } else {
                return error.UnknownFlag;
            }
        }
        const id = identifier orelse return error.MissingIdentifier;
        var out: std.Io.Writer.Allocating = .init(arena);
        var jw: std.json.Stringify = .{ .writer = &out.writer };
        try jw.beginObject();
        try jw.objectField("identifier");
        try jw.write(id);
        if (since) |v| {
            try jw.objectField("since");
            try jw.write(v);
        }
        if (limit) |v| {
            try jw.objectField("limit");
            try jw.write(v);
        }
        if (cursor) |v| {
            try jw.objectField("cursor");
            try jw.write(v);
        }
        try jw.endObject();
        return .{ .op_name = "history.list", .args_json = try out.toOwnedSlice() };
    }

    // `lebop workspace explore [PATH] [--team K] [--query Q] [--limit N]` | `lebop workspace fetch <PATH> [--full-content]`
    if (std.mem.eql(u8, cmd, "workspace")) {
        if (sub.len == 0) return error.MissingSubcommand;
        const action = sub[0];
        const rest = sub[1..];
        if (std.mem.eql(u8, action, "explore")) {
            var path_s: ?[]const u8 = null;
            var team_k = global_team;
            var query_s: ?[]const u8 = null;
            var limit: ?i64 = null;
            var cursor: ?[]const u8 = null;
            var j: usize = 0;
            while (j < rest.len) : (j += 1) {
                const a = rest[j];
                if (std.mem.eql(u8, a, "--team") and j + 1 < rest.len) {
                    j += 1;
                    team_k = rest[j];
                } else if (std.mem.eql(u8, a, "--query") and j + 1 < rest.len) {
                    j += 1;
                    query_s = rest[j];
                } else if (std.mem.eql(u8, a, "--limit") and j + 1 < rest.len) {
                    j += 1;
                    limit = try std.fmt.parseInt(i64, rest[j], 10);
                } else if (std.mem.eql(u8, a, "--cursor") and j + 1 < rest.len) {
                    j += 1;
                    cursor = rest[j];
                } else if (!std.mem.startsWith(u8, a, "-") and path_s == null) {
                    path_s = a;
                } else {
                    return error.UnknownFlag;
                }
            }
            var out: std.Io.Writer.Allocating = .init(arena);
            var jw: std.json.Stringify = .{ .writer = &out.writer };
            try jw.beginObject();
            if (path_s) |v| {
                try jw.objectField("path");
                try jw.write(v);
            }
            if (team_k) |v| {
                try jw.objectField("team");
                try jw.write(v);
            }
            if (query_s) |v| {
                try jw.objectField("query");
                try jw.write(v);
            }
            if (limit) |v| {
                try jw.objectField("limit");
                try jw.write(v);
            }
            if (cursor) |v| {
                try jw.objectField("cursor");
                try jw.write(v);
            }
            try jw.endObject();
            return .{ .op_name = "workspace.explore", .args_json = try out.toOwnedSlice() };
        }
        if (std.mem.eql(u8, action, "fetch")) {
            var path_s: ?[]const u8 = null;
            var full_content = false;
            var max_bytes: ?i64 = null;
            var j: usize = 0;
            while (j < rest.len) : (j += 1) {
                const a = rest[j];
                if (std.mem.eql(u8, a, "--full-content")) {
                    full_content = true;
                } else if (std.mem.eql(u8, a, "--max-bytes") and j + 1 < rest.len) {
                    j += 1;
                    max_bytes = try std.fmt.parseInt(i64, rest[j], 10);
                } else if (!std.mem.startsWith(u8, a, "-") and path_s == null) {
                    path_s = a;
                } else {
                    return error.UnknownFlag;
                }
            }
            const p = path_s orelse return error.MissingPath;
            var out: std.Io.Writer.Allocating = .init(arena);
            var jw: std.json.Stringify = .{ .writer = &out.writer };
            try jw.beginObject();
            try jw.objectField("path");
            try jw.write(p);
            try jw.objectField("full_content");
            try jw.write(full_content);
            if (max_bytes) |v| {
                try jw.objectField("max_bytes");
                try jw.write(v);
            }
            try jw.endObject();
            return .{ .op_name = "workspace.fetch", .args_json = try out.toOwnedSlice() };
        }
        return error.UnknownSubcommand;
    }

    // `lebop pull <ID...>` (supports TEAM-1..TEAM-5 ranges; hydrates local cache on success)
    if (std.mem.eql(u8, cmd, "pull")) {
        var ids: std.ArrayList([]const u8) = .empty;
        var include_comments = true;
        var include_relations = true;
        for (sub) |a| {
            if (std.mem.eql(u8, a, "--no-comments")) {
                include_comments = false;
            } else if (std.mem.eql(u8, a, "--no-relations")) {
                include_relations = false;
            } else if (!std.mem.startsWith(u8, a, "-")) {
                try ids.append(arena, a);
            } else {
                return error.UnknownFlag;
            }
        }
        if (ids.items.len == 0) return error.MissingIdentifier;
        var out: std.Io.Writer.Allocating = .init(arena);
        var jw: std.json.Stringify = .{ .writer = &out.writer };
        try jw.beginObject();
        try jw.objectField("identifiers");
        try jw.beginArray();
        for (ids.items) |id| try jw.write(id);
        try jw.endArray();
        try jw.objectField("include_comments");
        try jw.write(include_comments);
        try jw.objectField("include_relations");
        try jw.write(include_relations);
        try jw.endObject();
        return .{ .op_name = "pull.issues", .args_json = try out.toOwnedSlice(), .write_pull_cache = true };
    }

    // `lebop status` (scans local cache and checks live Linear updatedAt via CAS)
    if (std.mem.eql(u8, cmd, "status")) {
        const snapshots_json = try native.fs.scanCacheSnapshotsJson(arena, io, env, workspace);
        const args_json = try std.fmt.allocPrint(arena, "{{\"cached_issues\":{s}}}", .{snapshots_json});
        return .{ .op_name = "cache.status", .args_json = args_json };
    }

    // `lebop diff <ID>` (compares local cached description.md against live remote description via Myers diff)
    if (std.mem.eql(u8, cmd, "diff")) {
        if (sub.len == 0) return error.MissingIdentifier;
        const id = sub[0];
        var out: std.Io.Writer.Allocating = .init(arena);
        var jw: std.json.Stringify = .{ .writer = &out.writer };
        try jw.beginObject();
        try jw.objectField("identifier");
        try jw.write(id);
        try jw.objectField("full_content");
        try jw.write(true);
        try jw.objectField("include_comments");
        try jw.write(false);
        try jw.objectField("include_relations");
        try jw.write(false);
        try jw.endObject();
        return .{ .op_name = "issues.get", .args_json = try out.toOwnedSlice(), .diff_identifier = id };
    }

    // `lebop plan validate <DIR>`
    if (std.mem.eql(u8, cmd, "plan")) {
        if (sub.len < 2 or !std.mem.eql(u8, sub[0], "validate")) return error.UnknownSubcommand;
        const vfiles = try native.fs.readPlanDir(arena, io, sub[1]);
        var out: std.Io.Writer.Allocating = .init(arena);
        var jw: std.json.Stringify = .{ .writer = &out.writer };
        try jw.beginObject();
        try jw.objectField("files");
        try jw.beginArray();
        for (vfiles) |vf| {
            try jw.beginObject();
            try jw.objectField("name");
            try jw.write(vf.name);
            try jw.objectField("content");
            try jw.write(vf.content);
            try jw.endObject();
        }
        try jw.endArray();
        try jw.endObject();
        return .{ .op_name = "plan.validate", .args_json = try out.toOwnedSlice() };
    }

    // `lebop publish review [--changes-file f.json] [--plan dir]` | `lebop publish apply --review-id id --hash h --yes`
    if (std.mem.eql(u8, cmd, "publish")) {
        if (sub.len == 0) return error.MissingSubcommand;
        const action = sub[0];
        const rest = sub[1..];
        if (std.mem.eql(u8, action, "review")) {
            var changes_file: ?[]const u8 = null;
            var plan_dir: ?[]const u8 = null;
            var j: usize = 0;
            while (j < rest.len) : (j += 1) {
                const a = rest[j];
                if (std.mem.eql(u8, a, "--changes-file") and j + 1 < rest.len) {
                    j += 1;
                    changes_file = rest[j];
                } else if (std.mem.eql(u8, a, "--plan") and j + 1 < rest.len) {
                    j += 1;
                    plan_dir = rest[j];
                } else {
                    return error.UnknownFlag;
                }
            }
            var out: std.Io.Writer.Allocating = .init(arena);
            var jw: std.json.Stringify = .{ .writer = &out.writer };
            try jw.beginObject();
            if (changes_file) |cf| {
                const raw = try std.Io.Dir.cwd().readFileAlloc(io, cf, arena, .limited(4 * 1024 * 1024));
                try jw.objectField("changes");
                try jw.beginWriteRaw();
                try jw.writer.writeAll(raw);
                jw.endWriteRaw();
            }
            if (plan_dir) |pd| {
                const vfiles = try native.fs.readPlanDir(arena, io, pd);
                try jw.objectField("plan_files");
                try jw.beginArray();
                for (vfiles) |vf| {
                    try jw.beginObject();
                    try jw.objectField("name");
                    try jw.write(vf.name);
                    try jw.objectField("content");
                    try jw.write(vf.content);
                    try jw.endObject();
                }
                try jw.endArray();
            }
            try jw.endObject();
            return .{ .op_name = "publish.review", .args_json = try out.toOwnedSlice(), .save_review = true };
        }
        if (std.mem.eql(u8, action, "apply")) {
            var review_id: ?[]const u8 = null;
            var content_hash: ?[]const u8 = null;
            var changes_file: ?[]const u8 = null;
            var confirm = false;
            var j: usize = 0;
            while (j < rest.len) : (j += 1) {
                const a = rest[j];
                if (std.mem.eql(u8, a, "--review-id") and j + 1 < rest.len) {
                    j += 1;
                    review_id = rest[j];
                } else if ((std.mem.eql(u8, a, "--hash") or std.mem.eql(u8, a, "--content-hash")) and j + 1 < rest.len) {
                    j += 1;
                    content_hash = rest[j];
                } else if (std.mem.eql(u8, a, "--changes-file") and j + 1 < rest.len) {
                    j += 1;
                    changes_file = rest[j];
                } else if (std.mem.eql(u8, a, "--yes") or std.mem.eql(u8, a, "--confirm")) {
                    confirm = true;
                } else {
                    return error.UnknownFlag;
                }
            }
            const rid = review_id orelse return error.MissingReviewId;
            const ch = content_hash orelse return error.MissingContentHash;
            const loaded_changes: ?[]const u8 = if (changes_file) |cf|
                try std.Io.Dir.cwd().readFileAlloc(io, cf, arena, .limited(4 * 1024 * 1024))
            else
                try native.fs.loadPublishReviewChangesJson(arena, io, env, rid);

            var out: std.Io.Writer.Allocating = .init(arena);
            var jw: std.json.Stringify = .{ .writer = &out.writer };
            try jw.beginObject();
            try jw.objectField("review_id");
            try jw.write(rid);
            try jw.objectField("content_hash");
            try jw.write(ch);
            try jw.objectField("confirm");
            try jw.write(confirm);
            if (loaded_changes) |lc| {
                try jw.objectField("changes");
                try jw.beginWriteRaw();
                try jw.writer.writeAll(lc);
                jw.endWriteRaw();
            }
            try jw.endObject();
            return .{ .op_name = "publish.apply", .args_json = try out.toOwnedSlice() };
        }
        return error.UnknownSubcommand;
    }

    // --- Phase 3 Extended CLI Verbs ---

    if (std.mem.eql(u8, cmd, "team")) {
        const rest = if (sub.len > 0 and (std.mem.eql(u8, sub[0], "view") or std.mem.eql(u8, sub[0], "show"))) sub[1..] else sub;
        const tkey = if (rest.len > 0) rest[0] else (global_team orelse return error.MissingTeam);
        return .{ .op_name = "teams.get", .args_json = try std.fmt.allocPrint(arena, "{{\"team\":{s}}}", .{try jsonQuote(arena, tkey)}) };
    }

    if (std.mem.eql(u8, cmd, "whoami")) {
        return .{ .op_name = "users.viewer", .args_json = "{}" };
    }

    if (std.mem.eql(u8, cmd, "users")) {
        var limit: ?i64 = null;
        var cursor: ?[]const u8 = null;
        var j: usize = 0;
        while (j < sub.len) : (j += 1) {
            if (std.mem.eql(u8, sub[j], "--limit") and j + 1 < sub.len) {
                j += 1;
                limit = try std.fmt.parseInt(i64, sub[j], 10);
            } else if (std.mem.eql(u8, sub[j], "--cursor") and j + 1 < sub.len) {
                j += 1;
                cursor = sub[j];
            } else return error.UnknownFlag;
        }
        var out: std.Io.Writer.Allocating = .init(arena);
        var jw: std.json.Stringify = .{ .writer = &out.writer };
        try jw.beginObject();
        if (limit) |v| {
            try jw.objectField("limit");
            try jw.write(v);
        }
        if (cursor) |v| {
            try jw.objectField("cursor");
            try jw.write(v);
        }
        try jw.endObject();
        return .{ .op_name = "users.list", .args_json = try out.toOwnedSlice() };
    }

    if (std.mem.eql(u8, cmd, "cycles")) {
        var team_k = global_team;
        var active = false;
        var limit: ?i64 = null;
        var j: usize = 0;
        while (j < sub.len) : (j += 1) {
            if (std.mem.eql(u8, sub[j], "--active")) {
                active = true;
            } else if (std.mem.eql(u8, sub[j], "--team") and j + 1 < sub.len) {
                j += 1;
                team_k = sub[j];
            } else if (std.mem.eql(u8, sub[j], "--limit") and j + 1 < sub.len) {
                j += 1;
                limit = try std.fmt.parseInt(i64, sub[j], 10);
            } else return error.UnknownFlag;
        }
        var out: std.Io.Writer.Allocating = .init(arena);
        var jw: std.json.Stringify = .{ .writer = &out.writer };
        try jw.beginObject();
        if (team_k) |v| {
            try jw.objectField("team");
            try jw.write(v);
        }
        if (active) {
            try jw.objectField("active");
            try jw.write(true);
        }
        if (limit) |v| {
            try jw.objectField("limit");
            try jw.write(v);
        }
        try jw.endObject();
        return .{ .op_name = "cycles.list", .args_json = try out.toOwnedSlice() };
    }

    if (std.mem.eql(u8, cmd, "labels")) {
        var team_k = global_team;
        var ws_only = false;
        var limit: ?i64 = null;
        var j: usize = 0;
        while (j < sub.len) : (j += 1) {
            if (std.mem.eql(u8, sub[j], "--workspace-only")) {
                ws_only = true;
            } else if (std.mem.eql(u8, sub[j], "--team") and j + 1 < sub.len) {
                j += 1;
                team_k = sub[j];
            } else if (std.mem.eql(u8, sub[j], "--limit") and j + 1 < sub.len) {
                j += 1;
                limit = try std.fmt.parseInt(i64, sub[j], 10);
            } else return error.UnknownFlag;
        }
        var out: std.Io.Writer.Allocating = .init(arena);
        var jw: std.json.Stringify = .{ .writer = &out.writer };
        try jw.beginObject();
        if (team_k) |v| {
            try jw.objectField("team");
            try jw.write(v);
        }
        if (ws_only) {
            try jw.objectField("workspace_only");
            try jw.write(true);
        }
        if (limit) |v| {
            try jw.objectField("limit");
            try jw.write(v);
        }
        try jw.endObject();
        return .{ .op_name = "labels.list", .args_json = try out.toOwnedSlice() };
    }

    if (std.mem.eql(u8, cmd, "label")) {
        if (sub.len == 0) return error.MissingSubcommand;
        if (std.mem.eql(u8, sub[0], "create")) {
            var name: ?[]const u8 = null;
            var team_k = global_team;
            var color: ?[]const u8 = null;
            var desc: ?[]const u8 = null;
            var j: usize = 1;
            while (j < sub.len) : (j += 1) {
                const a = sub[j];
                if (std.mem.eql(u8, a, "--team") and j + 1 < sub.len) {
                    j += 1;
                    team_k = sub[j];
                } else if (std.mem.eql(u8, a, "--color") and j + 1 < sub.len) {
                    j += 1;
                    color = sub[j];
                } else if (std.mem.eql(u8, a, "--description") and j + 1 < sub.len) {
                    j += 1;
                    desc = sub[j];
                } else if (!std.mem.startsWith(u8, a, "-") and name == null) {
                    name = a;
                } else return error.UnknownFlag;
            }
            const nm = name orelse return error.MissingName;
            var out: std.Io.Writer.Allocating = .init(arena);
            var jw: std.json.Stringify = .{ .writer = &out.writer };
            try jw.beginObject();
            try jw.objectField("name");
            try jw.write(nm);
            if (team_k) |v| {
                try jw.objectField("team");
                try jw.write(v);
            }
            if (color) |v| {
                try jw.objectField("color");
                try jw.write(v);
            }
            if (desc) |v| {
                try jw.objectField("description");
                try jw.write(v);
            }
            try jw.endObject();
            return .{ .op_name = "labels.create", .args_json = try out.toOwnedSlice() };
        }
        if (std.mem.eql(u8, sub[0], "delete")) {
            var id: ?[]const u8 = null;
            var confirm = false;
            for (sub[1..]) |a| {
                if (std.mem.eql(u8, a, "--yes") or std.mem.eql(u8, a, "--confirm")) {
                    confirm = true;
                } else if (!std.mem.startsWith(u8, a, "-") and id == null) {
                    id = a;
                } else return error.UnknownFlag;
            }
            const lid = id orelse return error.MissingIdentifier;
            return .{ .op_name = "labels.delete", .args_json = try std.fmt.allocPrint(arena, "{{\"id\":{s},\"confirm\":{s}}}", .{ try jsonQuote(arena, lid), if (confirm) "true" else "false" }) };
        }
        return error.UnknownSubcommand;
    }

    if (std.mem.eql(u8, cmd, "milestones")) {
        var pid: ?[]const u8 = null;
        var limit: ?i64 = null;
        var j: usize = 0;
        while (j < sub.len) : (j += 1) {
            if (std.mem.eql(u8, sub[j], "--project-id") and j + 1 < sub.len) {
                j += 1;
                pid = sub[j];
            } else if (std.mem.eql(u8, sub[j], "--limit") and j + 1 < sub.len) {
                j += 1;
                limit = try std.fmt.parseInt(i64, sub[j], 10);
            } else if (!std.mem.startsWith(u8, sub[j], "-") and pid == null) {
                pid = sub[j];
            } else return error.UnknownFlag;
        }
        var out: std.Io.Writer.Allocating = .init(arena);
        var jw: std.json.Stringify = .{ .writer = &out.writer };
        try jw.beginObject();
        if (pid) |v| {
            try jw.objectField("project_id");
            try jw.write(v);
        }
        if (limit) |v| {
            try jw.objectField("limit");
            try jw.write(v);
        }
        try jw.endObject();
        return .{ .op_name = "milestones.list", .args_json = try out.toOwnedSlice() };
    }

    if (std.mem.eql(u8, cmd, "milestone")) {
        if (sub.len == 0 or !std.mem.eql(u8, sub[0], "create")) return error.UnknownSubcommand;
        var pid: ?[]const u8 = null;
        var name: ?[]const u8 = null;
        var desc: ?[]const u8 = null;
        var tdate: ?[]const u8 = null;
        var j: usize = 1;
        while (j < sub.len) : (j += 1) {
            const a = sub[j];
            if (std.mem.eql(u8, a, "--project-id") and j + 1 < sub.len) {
                j += 1;
                pid = sub[j];
            } else if (std.mem.eql(u8, a, "--name") and j + 1 < sub.len) {
                j += 1;
                name = sub[j];
            } else if (std.mem.eql(u8, a, "--description") and j + 1 < sub.len) {
                j += 1;
                desc = sub[j];
            } else if (std.mem.eql(u8, a, "--target-date") and j + 1 < sub.len) {
                j += 1;
                tdate = sub[j];
            } else return error.UnknownFlag;
        }
        var out: std.Io.Writer.Allocating = .init(arena);
        var jw: std.json.Stringify = .{ .writer = &out.writer };
        try jw.beginObject();
        try jw.objectField("project_id");
        try jw.write(pid orelse return error.MissingIdentifier);
        try jw.objectField("name");
        try jw.write(name orelse return error.MissingName);
        if (desc) |v| {
            try jw.objectField("description");
            try jw.write(v);
        }
        if (tdate) |v| {
            try jw.objectField("target_date");
            try jw.write(v);
        }
        try jw.endObject();
        return .{ .op_name = "milestones.create", .args_json = try out.toOwnedSlice() };
    }

    if (std.mem.eql(u8, cmd, "docs")) {
        var pid: ?[]const u8 = null;
        var limit: ?i64 = null;
        var j: usize = 0;
        while (j < sub.len) : (j += 1) {
            if (std.mem.eql(u8, sub[j], "--project-id") and j + 1 < sub.len) {
                j += 1;
                pid = sub[j];
            } else if (std.mem.eql(u8, sub[j], "--limit") and j + 1 < sub.len) {
                j += 1;
                limit = try std.fmt.parseInt(i64, sub[j], 10);
            } else return error.UnknownFlag;
        }
        var out: std.Io.Writer.Allocating = .init(arena);
        var jw: std.json.Stringify = .{ .writer = &out.writer };
        try jw.beginObject();
        if (pid) |v| {
            try jw.objectField("project_id");
            try jw.write(v);
        }
        if (limit) |v| {
            try jw.objectField("limit");
            try jw.write(v);
        }
        try jw.endObject();
        return .{ .op_name = "documents.list", .args_json = try out.toOwnedSlice() };
    }

    if (std.mem.eql(u8, cmd, "doc")) {
        if (sub.len == 0) return error.MissingSubcommand;
        if (std.mem.eql(u8, sub[0], "view") or std.mem.eql(u8, sub[0], "show")) {
            var id: ?[]const u8 = null;
            var full_c = false;
            for (sub[1..]) |a| {
                if (std.mem.eql(u8, a, "--full-content")) full_c = true else if (!std.mem.startsWith(u8, a, "-") and id == null) id = a else return error.UnknownFlag;
            }
            const did = id orelse return error.MissingIdentifier;
            return .{ .op_name = "documents.get", .args_json = try std.fmt.allocPrint(arena, "{{\"id\":{s},\"full_content\":{s}}}", .{ try jsonQuote(arena, did), if (full_c) "true" else "false" }) };
        }
        if (std.mem.eql(u8, sub[0], "create")) {
            var title: ?[]const u8 = null;
            var content: ?[]const u8 = null;
            var pid: ?[]const u8 = null;
            var iid: ?[]const u8 = null;
            var lint_fix = false;
            var j: usize = 1;
            while (j < sub.len) : (j += 1) {
                const a = sub[j];
                if (std.mem.eql(u8, a, "--title") and j + 1 < sub.len) {
                    j += 1;
                    title = sub[j];
                } else if (std.mem.eql(u8, a, "--content") and j + 1 < sub.len) {
                    j += 1;
                    content = sub[j];
                } else if (std.mem.eql(u8, a, "--project-id") and j + 1 < sub.len) {
                    j += 1;
                    pid = sub[j];
                } else if ((std.mem.eql(u8, a, "--issue") or std.mem.eql(u8, a, "--issue-id")) and j + 1 < sub.len) {
                    j += 1;
                    iid = sub[j];
                } else if (std.mem.eql(u8, a, "--lint-fix")) {
                    lint_fix = true;
                } else return error.UnknownFlag;
            }
            var out: std.Io.Writer.Allocating = .init(arena);
            var jw: std.json.Stringify = .{ .writer = &out.writer };
            try jw.beginObject();
            try jw.objectField("title");
            try jw.write(title orelse return error.MissingTitle);
            if (content) |v| {
                try jw.objectField("content");
                try jw.write(v);
            }
            if (pid) |v| {
                try jw.objectField("project_id");
                try jw.write(v);
            }
            if (iid) |v| {
                try jw.objectField("issue_id");
                try jw.write(v);
            }
            if (lint_fix) {
                try jw.objectField("lint_fix");
                try jw.write(true);
            }
            try jw.endObject();
            return .{ .op_name = "documents.create", .args_json = try out.toOwnedSlice() };
        }
        return error.UnknownSubcommand;
    }

    if (std.mem.eql(u8, cmd, "initiatives")) {
        var limit: ?i64 = null;
        var j: usize = 0;
        while (j < sub.len) : (j += 1) {
            if (std.mem.eql(u8, sub[j], "--limit") and j + 1 < sub.len) {
                j += 1;
                limit = try std.fmt.parseInt(i64, sub[j], 10);
            } else return error.UnknownFlag;
        }
        if (limit) |lm| return .{ .op_name = "initiatives.list", .args_json = try std.fmt.allocPrint(arena, "{{\"limit\":{d}}}", .{lm}) };
        return .{ .op_name = "initiatives.list", .args_json = "{}" };
    }

    if (std.mem.eql(u8, cmd, "initiative")) {
        const rest = if (sub.len > 0 and (std.mem.eql(u8, sub[0], "view") or std.mem.eql(u8, sub[0], "show"))) sub[1..] else sub;
        if (rest.len == 0) return error.MissingIdentifier;
        return .{ .op_name = "initiatives.get", .args_json = try std.fmt.allocPrint(arena, "{{\"id\":{s}}}", .{try jsonQuote(arena, rest[0])}) };
    }

    if (std.mem.eql(u8, cmd, "link")) {
        var src: ?[]const u8 = null;
        var dst: ?[]const u8 = null;
        var rtype: ?[]const u8 = null;
        var j: usize = 0;
        while (j < sub.len) : (j += 1) {
            const a = sub[j];
            if (std.mem.eql(u8, a, "--blocks") and j + 1 < sub.len) {
                j += 1;
                rtype = "blocks";
                dst = sub[j];
            } else if (std.mem.eql(u8, a, "--blocked-by") and j + 1 < sub.len) {
                j += 1;
                rtype = "blocked_by";
                dst = sub[j];
            } else if (std.mem.eql(u8, a, "--related") and j + 1 < sub.len) {
                j += 1;
                rtype = "related";
                dst = sub[j];
            } else if (std.mem.eql(u8, a, "--duplicate") and j + 1 < sub.len) {
                j += 1;
                rtype = "duplicate";
                dst = sub[j];
            } else if (!std.mem.startsWith(u8, a, "-") and src == null) {
                src = a;
            } else return error.UnknownFlag;
        }
        var out: std.Io.Writer.Allocating = .init(arena);
        var jw: std.json.Stringify = .{ .writer = &out.writer };
        try jw.beginObject();
        try jw.objectField("identifier");
        try jw.write(src orelse return error.MissingIdentifier);
        try jw.objectField("target");
        try jw.write(dst orelse return error.MissingTarget);
        try jw.objectField("type");
        try jw.write(rtype orelse "related");
        try jw.endObject();
        return .{ .op_name = "relations.create", .args_json = try out.toOwnedSlice() };
    }

    if (std.mem.eql(u8, cmd, "unlink")) {
        var id: ?[]const u8 = null;
        var confirm = false;
        for (sub) |a| {
            if (std.mem.eql(u8, a, "--yes") or std.mem.eql(u8, a, "--confirm")) confirm = true else if (!std.mem.startsWith(u8, a, "-") and id == null) id = a else return error.UnknownFlag;
        }
        const rid = id orelse return error.MissingIdentifier;
        return .{ .op_name = "relations.delete", .args_json = try std.fmt.allocPrint(arena, "{{\"id\":{s},\"confirm\":{s}}}", .{ try jsonQuote(arena, rid), if (confirm) "true" else "false" }) };
    }

    return error.UnknownCommand;
}

fn buildDenseHelpJson(arena: std.mem.Allocator) ![]u8 {
    var out: std.Io.Writer.Allocating = .init(arena);
    var jw: std.json.Stringify = .{ .writer = &out.writer };
    try jw.beginObject();
    try jw.objectField("schema_version");
    try jw.write(core.version.SCHEMA_VERSION);
    try jw.objectField("v");
    try jw.write(core.version.VERSION);
    try jw.objectField("cmds");
    try jw.beginArray();
    for (&core.ops.ALL_OPS) |*op| {
        if (op.in_compact) continue;
        try jw.beginObject();
        try jw.objectField("n");
        try jw.write(op.cli_command);
        try jw.objectField("g");
        try jw.write(op.domain);
        try jw.objectField("s");
        try jw.write(op.title);
        try jw.endObject();
    }
    try jw.beginObject();
    try jw.objectField("n");
    try jw.write("mcp");
    try jw.objectField("g");
    try jw.write("meta");
    try jw.objectField("s");
    try jw.write("Run stdio MCP server (--profile compact|core|full)");
    try jw.endObject();
    try jw.endArray();
    try jw.objectField("next");
    try jw.beginArray();
    try jw.write("teams");
    try jw.write("list --team <KEY> --limit 10");
    try jw.write("show <ID...>");
    try jw.write("mcp --profile compact");
    try jw.endArray();
    try jw.endObject();
    return out.toOwnedSlice();
}

fn buildCommandHelpJson(arena: std.mem.Allocator, topic: []const u8) ![]u8 {
    var out: std.Io.Writer.Allocating = .init(arena);
    var jw: std.json.Stringify = .{ .writer = &out.writer };
    try jw.beginObject();
    try jw.objectField("schema_version");
    try jw.write(core.version.SCHEMA_VERSION);
    try jw.objectField("v");
    try jw.write(core.version.VERSION);
    try jw.objectField("cmd");
    try jw.write(topic);

    if (std.mem.eql(u8, topic, "mcp")) {
        try jw.objectField("usage");
        try jw.write("lebop mcp [--profile compact|core|full] [--read-only] [--remote https://<worker>/mcp]");
        try jw.objectField("profiles");
        try jw.beginArray();
        try jw.write("core (17 tools, default)");
        try jw.write("compact (3 meta tools: lebop_catalog, lebop_schema, lebop_call)");
        try jw.write("full (39 tools)");
        try jw.endArray();
        try jw.endObject();
        return out.toOwnedSlice();
    }
    if (std.mem.eql(u8, topic, "auth")) {
        try jw.objectField("usage");
        try jw.write("lebop auth status | list | login --token-env LINEAR_API_KEY | switch <workspace>");
        try jw.endObject();
        return out.toOwnedSlice();
    }
    if (std.mem.eql(u8, topic, "config")) {
        try jw.objectField("usage");
        try jw.write("lebop config set-team <workspace> <team>");
        try jw.endObject();
        return out.toOwnedSlice();
    }
    if (std.mem.eql(u8, topic, "diff")) {
        try jw.objectField("usage");
        try jw.write("lebop diff <ISSUE-ID>");
        try jw.objectField("summary");
        try jw.write("Compute Myers unified diff between local ~/.lebop/cache description and live Linear remote");
        try jw.endObject();
        return out.toOwnedSlice();
    }

    try jw.objectField("ops");
    try jw.beginArray();
    for (&core.ops.ALL_OPS) |*op| {
        if (op.in_compact) continue;
        const match = std.mem.eql(u8, op.cli_command, topic) or
            std.mem.startsWith(u8, op.cli_command, topic) or
            std.mem.eql(u8, op.domain, topic) or
            (std.mem.eql(u8, topic, "create") and op.id == .issues_create);
        if (!match) continue;
        try jw.beginObject();
        try jw.objectField("cli");
        try jw.write(op.cli_command);
        try jw.objectField("op");
        try jw.write(op.op_name);
        try jw.objectField("summary");
        try jw.write(op.title);
        try jw.objectField("read_only");
        try jw.write(op.safety.read_only);
        try jw.objectField("fields");
        try jw.beginArray();
        for (op.fields) |f| {
            try jw.beginObject();
            try jw.objectField("name");
            try jw.write(f.name);
            try jw.objectField("type");
            try jw.write(@tagName(f.kind));
            if (f.required) {
                try jw.objectField("required");
                try jw.write(true);
            }
            try jw.objectField("desc");
            try jw.write(f.description);
            try jw.endObject();
        }
        try jw.endArray();
        try jw.endObject();
    }
    if (std.mem.eql(u8, topic, "plan")) {
        try jw.beginObject();
        try jw.objectField("cli");
        try jw.write("plan apply <dir> --yes");
        try jw.objectField("summary");
        try jw.write("Create project + topo-sorted issues + relations and write linear_id back to markdown frontmatter");
        try jw.endObject();
    }
    try jw.endArray();
    try jw.endObject();
    return out.toOwnedSlice();
}

fn emitPayload(
    arena: std.mem.Allocator,
    json_bytes: []const u8,
    format: core.toon.OutputFormat,
    human: bool,
    w: *std.Io.Writer,
) !void {
    const chosen: core.toon.OutputFormat = if (human) .pretty else format;
    const encoded = try core.toon.encodeJsonForAgent(arena, json_bytes, chosen);
    try w.writeAll(encoded);
    try w.writeByte('\n');
}

fn emitError(
    arena: std.mem.Allocator,
    err_json: []const u8,
    format: core.toon.OutputFormat,
    human: bool,
    stdout_w: *std.Io.Writer,
    stderr_w: *std.Io.Writer,
) !void {
    if (!human) {
        const encoded = try core.toon.encodeJsonForAgent(arena, err_json, format);
        try stdout_w.writeAll(encoded);
        try stdout_w.writeByte('\n');
        return;
    }
    try stderr_w.writeAll(err_json);
    try stderr_w.writeByte('\n');
}

fn resolveCliFormat(flag: ?core.toon.OutputFormat, env: *const std.process.Environ.Map) core.toon.OutputFormat {
    if (flag) |f| return f;
    if (env.get("LEBOP_MACHINE_FORMAT")) |mf| {
        if (core.toon.OutputFormat.parse(mf)) |parsed| return parsed;
    }
    return .auto;
}

fn isHumanEnv(env: *const std.process.Environ.Map) bool {
    const raw = env.get("LEBOP_HUMAN") orelse return false;
    return std.mem.eql(u8, raw, "1") or std.mem.eql(u8, raw, "true");
}

fn jsonQuote(arena: std.mem.Allocator, s: []const u8) ![]u8 {
    var out: std.Io.Writer.Allocating = .init(arena);
    try std.json.Stringify.encodeJsonString(s, .{}, &out.writer);
    return out.toOwnedSlice();
}

fn extractIssueDescription(arena: std.mem.Allocator, payload_json: []const u8) ?[]const u8 {
    const parsed = std.json.parseFromSlice(std.json.Value, arena, payload_json, .{}) catch return null;
    if (parsed.value != .object) return null;
    const iss = parsed.value.object.get("issue") orelse return null;
    if (iss != .object) return null;
    const desc = iss.object.get("description") orelse return null;
    return if (desc == .string) desc.string else null;
}

fn extractTopStr(arena: std.mem.Allocator, payload_json: []const u8, key: []const u8) ?[]const u8 {
    const parsed = std.json.parseFromSlice(std.json.Value, arena, payload_json, .{}) catch return null;
    if (parsed.value != .object) return null;
    const v = parsed.value.object.get(key) orelse return null;
    return if (v == .string) v.string else null;
}

fn runLocalOp(
    gpa: std.mem.Allocator,
    arena: std.mem.Allocator,
    driver: *native.http.NativeDriver,
    auth: native.fs.ResolvedAuth,
    op_name: []const u8,
    args_json: []const u8,
) !native.http.SessionOutcome {
    _ = gpa;
    var req_out: std.Io.Writer.Allocating = .init(arena);
    var rw: std.json.Stringify = .{ .writer = &req_out.writer };
    try rw.beginObject();
    try rw.objectField("op");
    try rw.write(op_name);
    try rw.objectField("surface");
    try rw.write("cli");
    try rw.objectField("api_url");
    try rw.write(auth.api_url);
    if (auth.token.len > 0) {
        try rw.objectField("token");
        try rw.write(auth.token);
    }
    if (auth.workspace) |ws| {
        try rw.objectField("workspace");
        try rw.write(ws);
    }
    try rw.objectField("arguments");
    try rw.beginWriteRaw();
    try rw.writer.writeAll(args_json);
    rw.endWriteRaw();
    try rw.endObject();
    return driver.runSession(req_out.written());
}
