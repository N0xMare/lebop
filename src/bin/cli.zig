const std = @import("std");
const core = @import("lebop_core");
const native = @import("lebop_native");
const mcp_stdio = @import("mcp_stdio.zig");
const local_ops = @import("local_ops.zig");
const cf = @import("cli_flags.zig");
const ju = core.json_util;

pub const CliResult = struct {
    exit_code: u8 = 0,
};

const OutCtx = struct {
    format: core.toon.OutputFormat,
    human: bool,
    stdout_w: *std.Io.Writer,
    stderr_w: *std.Io.Writer,

    fn ok(self: OutCtx, arena: std.mem.Allocator, json_bytes: []const u8) !CliResult {
        const chosen: core.toon.OutputFormat = if (self.human) .pretty else self.format;
        const encoded = try core.toon.encodeJsonForAgent(arena, json_bytes, chosen);
        try self.stdout_w.writeAll(encoded);
        try self.stdout_w.writeByte('\n');
        try self.stdout_w.flush();
        return .{ .exit_code = 0 };
    }

    fn fail(self: OutCtx, arena: std.mem.Allocator, err_json: []const u8, exit_code: u8) !CliResult {
        if (!self.human) {
            const encoded = try core.toon.encodeJsonForAgent(arena, err_json, self.format);
            try self.stdout_w.writeAll(encoded);
            try self.stdout_w.writeByte('\n');
            try self.stdout_w.flush();
        } else {
            try self.stderr_w.writeAll(err_json);
            try self.stderr_w.writeByte('\n');
            try self.stderr_w.flush();
        }
        return .{ .exit_code = exit_code };
    }

    fn failUsage(self: OutCtx, arena: std.mem.Allocator, err: anyerror) !CliResult {
        const msg = try ju.concatSlices(arena, &.{ "CLI usage error (", @errorName(err), ")" });
        const ej = try ju.errJson(arena, .invalid_arguments, msg, "run `lebop help` for the dense catalog");
        return self.fail(arena, ej, 2);
    }
};

const GlobalOpts = struct {
    workspace: ?[]const u8 = null,
    team: ?[]const u8 = null,
    format_flag: ?core.toon.OutputFormat = null,
    human: bool = false,
    remote_url: ?[]const u8 = null,
    remote_token: ?[]const u8 = null,
    omit_nulls: bool = false,
    actionable_next_only: bool = false,
    show_version: bool = false,
    pos: []const []const u8 = &.{},
    err: ?anyerror = null,
};

fn parseGlobalOpts(arena: std.mem.Allocator, env: *const std.process.Environ.Map, args: []const [:0]const u8) !GlobalOpts {
    var opts: GlobalOpts = .{
        .human = isHumanEnv(env),
        .remote_url = env.get("LEBOP_REMOTE_URL"),
        .remote_token = env.get("LEBOP_REMOTE_TOKEN"),
    };
    var pos: std.ArrayList([]const u8) = .empty;

    var i: usize = 1;
    while (i < args.len) : (i += 1) {
        const a: []const u8 = args[i];
        if (std.mem.eql(u8, a, "--version") or std.mem.eql(u8, a, "-V")) {
            opts.show_version = true;
            return opts;
        }
        if (std.mem.eql(u8, a, "--workspace")) {
            opts.workspace = nextArgZ(args, &i) catch |e| {
                opts.err = e;
                break;
            };
        } else if (std.mem.eql(u8, a, "--team")) {
            opts.team = nextArgZ(args, &i) catch |e| {
                opts.err = e;
                break;
            };
        } else if (std.mem.eql(u8, a, "--format")) {
            const v = nextArgZ(args, &i) catch |e| {
                opts.err = e;
                break;
            };
            opts.format_flag = core.toon.OutputFormat.parse(v) orelse .toon;
        } else if (std.mem.eql(u8, a, "--pretty")) {
            opts.format_flag = .pretty;
        } else if (std.mem.eql(u8, a, "--json")) {
            if (opts.format_flag == null) opts.format_flag = .auto;
        } else if (std.mem.eql(u8, a, "--human")) {
            opts.human = true;
        } else if (std.mem.eql(u8, a, "--remote")) {
            opts.remote_url = nextArgZ(args, &i) catch |e| {
                opts.err = e;
                break;
            };
        } else if (std.mem.eql(u8, a, "--remote-token")) {
            opts.remote_token = nextArgZ(args, &i) catch |e| {
                opts.err = e;
                break;
            };
        } else if (std.mem.eql(u8, a, "--omit-nulls")) {
            opts.omit_nulls = true;
        } else if (std.mem.eql(u8, a, "--actionable-next")) {
            opts.actionable_next_only = true;
        } else {
            try pos.append(arena, a);
        }
    }
    opts.pos = try pos.toOwnedSlice(arena);
    return opts;
}

fn nextArgZ(args: []const [:0]const u8, idx: *usize) ![]const u8 {
    if (idx.* + 1 >= args.len) return error.MissingFlagValue;
    idx.* += 1;
    return args[idx.*];
}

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

    const g = try parseGlobalOpts(arena, env, args);
    if (g.show_version) {
        try stdout_w.interface.print("{s}\n", .{core.version.VERSION});
        try stdout_w.interface.flush();
        return .{ .exit_code = 0 };
    }

    const out_ctx: OutCtx = .{
        .format = resolveCliFormat(g.format_flag, env),
        .human = g.human,
        .stdout_w = &stdout_w.interface,
        .stderr_w = &stderr_w.interface,
    };
    if (g.err) |err| return out_ctx.failUsage(arena, err);

    if (g.pos.len == 0 or isHelpFlag(g.pos[0])) {
        return out_ctx.ok(arena, try buildDenseHelpJson(arena));
    }
    if (std.mem.eql(u8, g.pos[0], "help")) {
        const help_json = if (g.pos.len >= 2) try buildCommandHelpJson(arena, g.pos[1]) else try buildDenseHelpJson(arena);
        return out_ctx.ok(arena, help_json);
    }

    const cmd = g.pos[0];
    const sub = g.pos[1..];

    // Universal per-command `--help` / `-h` generated from comptime schema.
    for (sub) |a| {
        if (isHelpFlag(a)) return out_ctx.ok(arena, try buildCommandHelpJson(arena, cmd));
    }

    // Special subcommand: `lebop mcp [--profile compact|core|full] [--read-only] [--remote <url>]`
    if (std.mem.eql(u8, cmd, "mcp")) {
        return runMcp(gpa, arena, io, env, sub, g, out_ctx);
    }

    // Special local auth command: `lebop auth login [--token KEY | --token-env VAR] [--no-default] [--no-verify]`
    if (std.mem.eql(u8, cmd, "auth") and sub.len >= 1 and std.mem.eql(u8, sub[0], "login")) {
        return runAuthLogin(gpa, arena, io, env, sub[1..], g.workspace, out_ctx);
    }

    const effective_ws = g.workspace orelse env.get("LEBOP_WORKSPACE") orelse env.get("LEBOP_LIVE_WORKSPACE");
    const is_remote = if (g.remote_url) |rurl| rurl.len > 0 else false;

    const parsed_cmd = parseCommand(arena, io, env, effective_ws, is_remote, cmd, sub, g.team) catch |err| {
        return out_ctx.failUsage(arena, err);
    };

    var driver = native.http.NativeDriver.init(gpa, io);
    defer driver.deinit();

    const outcome = blk: {
        if (!parsed_cmd.force_local and is_remote) {
            const rpc_body = try std.fmt.allocPrint(
                arena,
                "{{\"op\":{s},\"workspace\":{s},\"arguments\":{s}}}",
                .{
                    try ju.jsonQuote(arena, parsed_cmd.op_name),
                    if (effective_ws) |ws| try ju.jsonQuote(arena, ws) else "null",
                    parsed_cmd.args_json,
                },
            );
            break :blk try driver.postRemoteRpc(g.remote_url.?, g.remote_token, effective_ws, rpc_body);
        }

        const auth = native.fs.resolveAuth(arena, io, env, g.workspace) catch |err| {
            const msg = try ju.concatSlices(arena, &.{ "auth/config error: ", @errorName(err) });
            return out_ctx.fail(arena, try ju.errJson(arena, .validation_error, msg, null), 1);
        };

        if (core.ops.findByOpOrTool(parsed_cmd.op_name)) |spec| {
            if (ju.parseValueLeaky(arena, parsed_cmd.args_json)) |av| {
                if (av == .object) {
                    if (try local_ops.tryHandleLocalOp(gpa, arena, io, env, &driver, auth, spec, av.object, false, false)) |lres| {
                        break :blk lres;
                    }
                }
            } else |_| {}
        }

        var req_out: std.Io.Writer.Allocating = .init(arena);
        var rw: std.json.Stringify = .{ .writer = &req_out.writer };
        var ow = ju.ObjWriter.init(&rw);
        try rw.beginObject();
        try ow.kvStr("op", parsed_cmd.op_name);
        try ow.kvStr("surface", "cli");
        try ow.kvStr("api_url", auth.api_url);
        try ow.kvBool("omit_nulls", g.omit_nulls);
        try ow.kvBool("actionable_next_only", g.actionable_next_only);
        if (auth.token.len > 0) try ow.kvStr("token", auth.token);
        try ow.kvOptStr("workspace", auth.workspace);
        try ow.kvRaw("arguments", parsed_cmd.args_json);
        try rw.endObject();

        break :blk try driver.runSession(req_out.written());
    };
    defer gpa.free(outcome.payload_json);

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
    }

    if (outcome.is_error) return out_ctx.fail(arena, outcome.payload_json, 1);
    return out_ctx.ok(arena, outcome.payload_json);
}

// ---------------------------------------------------------------------------
// Special Commands (`mcp` & `auth login`)
// ---------------------------------------------------------------------------

const MCP_SPEC: cf.CmdSpec = .{
    .cmd = "mcp",
    .op_name = "",
    .flags = &.{
        .{ .long = "--profile", .field = "profile", .kind = .str },
        .{ .long = "--read-only", .field = "read_only", .kind = .bool_true },
    },
};

fn runMcp(
    gpa: std.mem.Allocator,
    arena: std.mem.Allocator,
    io: std.Io,
    env: *const std.process.Environ.Map,
    sub: []const []const u8,
    g: GlobalOpts,
    out_ctx: OutCtx,
) !CliResult {
    var p = cf.parseValues(arena, null, sub, null, null, &MCP_SPEC) catch |err| {
        return out_ctx.failUsage(arena, err);
    };
    const profile = core.ops.Profile.parse(p.takeStr("profile")) orelse .core;
    const read_only = p.takeBool("read_only") orelse false;
    const rem_opt: ?mcp_stdio.RemoteMcpOpts = if (g.remote_url) |rurl|
        if (rurl.len > 0) .{ .url = rurl, .bearer_token = g.remote_token } else null
    else
        null;
    try mcp_stdio.runStdio(gpa, io, env, profile, g.workspace, read_only, rem_opt);
    return .{ .exit_code = 0 };
}

const AUTH_LOGIN_SPEC: cf.CmdSpec = .{
    .cmd = "login",
    .op_name = "",
    .flags = &.{
        .{ .long = "--token", .field = "token", .kind = .str },
        .{ .long = "--token-env", .field = "token_env", .kind = .str },
        .{ .long = "--no-default", .field = "no_default", .kind = .bool_true },
        .{ .long = "--no-verify", .field = "no_verify", .kind = .bool_true },
    },
};

fn runAuthLogin(
    gpa: std.mem.Allocator,
    arena: std.mem.Allocator,
    io: std.Io,
    env: *const std.process.Environ.Map,
    rest: []const []const u8,
    workspace: ?[]const u8,
    out_ctx: OutCtx,
) !CliResult {
    var p = cf.parseValues(arena, null, rest, null, null, &AUTH_LOGIN_SPEC) catch |err| {
        return out_ctx.failUsage(arena, err);
    };
    const tok_opt = p.takeStr("token") orelse if (p.takeStr("token_env")) |v| env.get(v) else null;
    const make_default = !(p.takeBool("no_default") orelse false);
    const skip_verify = p.takeBool("no_verify") orelse false;
    var ws_opt: ?[]const u8 = workspace;

    const raw_tok = std.mem.trim(u8, tok_opt orelse env.get("LINEAR_API_KEY") orelse "", " \t\r\n");
    if (raw_tok.len == 0) {
        return out_ctx.fail(arena, try ju.errJson(arena, .invalid_arguments, "provide --token <KEY> or --token-env <VAR>", null), 2);
    }

    var viewer_email: ?[]const u8 = null;
    if (!skip_verify) {
        var drv = native.http.NativeDriver.init(gpa, io);
        defer drv.deinit();
        const req_json = try std.fmt.allocPrint(
            arena,
            "{{\"op\":\"users.viewer\",\"surface\":\"cli\",\"token\":{s},\"arguments\":{{}}}}",
            .{try ju.jsonQuote(arena, raw_tok)},
        );
        const vres = try drv.runSession(req_json);
        defer gpa.free(vres.payload_json);
        if (vres.is_error) return out_ctx.fail(arena, vres.payload_json, 1);
        if (ju.parseValueLeaky(arena, vres.payload_json)) |v| {
            if (v == .object) {
                if (ju.getNestedStr(v.object, "viewer", "email")) |em| {
                    viewer_email = try arena.dupe(u8, em);
                }
                if (ws_opt == null) {
                    if (ju.getNestedStr(v.object, "organization", "urlKey")) |uk| {
                        if (uk.len > 0) ws_opt = try arena.dupe(u8, uk);
                    }
                }
            }
        } else |_| {}
    }

    const final_ws = ws_opt orelse "default";
    const saved_path = try native.fs.saveAuthWorkspaceToken(arena, io, env, final_ws, raw_tok, make_default);
    var out: std.Io.Writer.Allocating = .init(arena);
    var jw: std.json.Stringify = .{ .writer = &out.writer };
    var ow = ju.ObjWriter.init(&jw);
    try jw.beginObject();
    try ow.kvUsize("schema_version", core.version.SCHEMA_VERSION);
    try ow.kvBool("authenticated", true);
    try ow.kvStr("workspace", final_ws);
    try ow.kvNullStr("viewer_email", viewer_email);
    try ow.kvStr("path", saved_path);
    try jw.endObject();
    return out_ctx.ok(arena, out.written());
}

// ---------------------------------------------------------------------------
// Command Parser (Bespoke Ergonomic Commands + Declarative CMD_TABLE)
// ---------------------------------------------------------------------------

const ParsedCmd = struct {
    op_name: []const u8,
    args_json: []const u8,
    content_file: ?[]const u8 = null,
    write_pull_cache: bool = false,
    save_review: bool = false,
    force_local: bool = false,
};

fn parseCommand(
    arena: std.mem.Allocator,
    io: std.Io,
    env: *const std.process.Environ.Map,
    workspace: ?[]const u8,
    is_remote: bool,
    cmd: []const u8,
    sub: []const []const u8,
    global_team: ?[]const u8,
) !ParsedCmd {
    if (std.mem.eql(u8, cmd, "show")) return parseShow(arena, sub);
    if (std.mem.eql(u8, cmd, "set")) return parseSet(arena, io, sub);
    if (std.mem.eql(u8, cmd, "link")) return parseLink(arena, sub);
    if (std.mem.eql(u8, cmd, "pull")) return parsePull(arena, sub);
    if (std.mem.eql(u8, cmd, "status")) return parseStatus(arena, io, env, workspace, is_remote, sub, global_team);
    if (std.mem.eql(u8, cmd, "diff")) return parseDiff(arena, io, env, workspace, is_remote, sub);
    if (std.mem.eql(u8, cmd, "publish")) return parsePublish(arena, io, env, sub);
    if (std.mem.eql(u8, cmd, "lint")) return parseLint(arena, io, sub);
    if (std.mem.eql(u8, cmd, "call")) return parseCall(arena, io, sub);
    if (std.mem.eql(u8, cmd, "plan") and sub.len >= 1 and std.mem.eql(u8, sub[0], "validate")) {
        return parsePlanValidate(arena, io, sub[1..]);
    }

    if (try cf.tryParseDeclarative(arena, io, cmd, sub, global_team, env.get("LEBOP_LIVE_TEAM"))) |dec| {
        return .{ .op_name = dec.op_name, .args_json = dec.args_json, .force_local = dec.force_local };
    }
    return error.UnknownCommand;
}

const SHOW_SPEC: cf.CmdSpec = .{
    .cmd = "show",
    .op_name = "issues.get",
    .variadic_field = "identifiers",
    .variadic_required = true,
    .flags = &.{
        .{ .long = "--comments", .short = "--include-comments", .field = "include_comments", .kind = .bool_true, .default_bool = false },
        .{ .long = "--no-comments", .field = "include_comments", .kind = .bool_false },
        .{ .long = "--relations", .short = "--include-relations", .field = "include_relations", .kind = .bool_true, .default_bool = true },
        .{ .long = "--no-relations", .field = "include_relations", .kind = .bool_false },
        cf.F_FULL,
        cf.F_FRESH,
        cf.F_MAX_BYTES,
        cf.F_FIELDS,
        .{ .long = "--content-file", .field = "_content_file", .kind = .str },
    },
};

fn parseShow(arena: std.mem.Allocator, sub: []const []const u8) !ParsedCmd {
    var p = try cf.parseValues(arena, null, sub, null, null, &SHOW_SPEC);
    const content_file = p.takeStr("_content_file");
    if (content_file != null) try p.putBool(arena, "full_content", true);
    const single = p.variadic.items.len == 1;
    if (single) try p.putStr(arena, "identifier", p.variadic.items[0]);
    return .{
        .op_name = "issues.get",
        .args_json = try p.toJsonAlloc(arena, if (single) null else "identifiers"),
        .content_file = content_file,
    };
}

const SET_SPEC: cf.CmdSpec = .{
    .cmd = "set",
    .op_name = "issues.update",
    .pos = cf.POS_IDENT,
    .flags = &.{
        cf.F_TITLE,
        cf.F_DESC,
        cf.F_DESC_FILE,
        .{ .long = "--patch-old", .field = "_patch_old", .kind = .str },
        .{ .long = "--patch-new", .field = "_patch_new", .kind = .str },
        .{ .long = "--replace-all", .field = "_replace_all", .kind = .bool_true },
        cf.F_PRIORITY,
        cf.F_ESTIMATE,
        cf.F_STATE_ID,
        cf.F_DUE_DATE,
        .{ .long = "--expected-updated-at", .field = "expected_updated_at", .kind = .str },
        cf.F_LINT_FIX,
    },
};

fn parseSet(arena: std.mem.Allocator, io: ?std.Io, sub: []const []const u8) !ParsedCmd {
    var p = try cf.parseValues(arena, io, sub, null, null, &SET_SPEC);
    const patch_old = p.takeStr("_patch_old");
    const patch_new = p.takeStr("_patch_new");
    const replace_all = p.takeBool("_replace_all") orelse false;
    if ((patch_old != null) != (patch_new != null)) return error.InvalidArguments;

    var out: std.Io.Writer.Allocating = .init(arena);
    var jw: std.json.Stringify = .{ .writer = &out.writer };
    var ow = ju.ObjWriter.init(&jw);
    try jw.beginObject();
    try p.writeFields(&ow, null);
    if (patch_old != null and patch_new != null) {
        try jw.objectField("description_patch");
        try jw.beginArray();
        try jw.beginObject();
        try ow.kvStr("old", patch_old.?);
        try ow.kvStr("new", patch_new.?);
        if (replace_all) try ow.kvBool("replace_all", true);
        try jw.endObject();
        try jw.endArray();
    }
    try jw.endObject();
    return .{ .op_name = "issues.update", .args_json = try out.toOwnedSlice() };
}

fn parseLink(arena: std.mem.Allocator, sub: []const []const u8) !ParsedCmd {
    var src: ?[]const u8 = null;
    var dst: ?[]const u8 = null;
    var rtype: ?[]const u8 = null;
    var j: usize = 0;
    while (j < sub.len) : (j += 1) {
        const a = sub[j];
        if (std.mem.eql(u8, a, "--blocks")) {
            rtype = "blocks";
            dst = try cf.nextFlagVal(sub, &j);
        } else if (std.mem.eql(u8, a, "--blocked-by")) {
            rtype = "blocked_by";
            dst = try cf.nextFlagVal(sub, &j);
        } else if (std.mem.eql(u8, a, "--related")) {
            rtype = "related";
            dst = try cf.nextFlagVal(sub, &j);
        } else if (std.mem.eql(u8, a, "--duplicate")) {
            rtype = "duplicate";
            dst = try cf.nextFlagVal(sub, &j);
        } else if (std.mem.eql(u8, a, "--type")) {
            rtype = try cf.nextFlagVal(sub, &j);
        } else if (std.mem.eql(u8, a, "--target")) {
            dst = try cf.nextFlagVal(sub, &j);
        } else if (!std.mem.startsWith(u8, a, "-") and src == null) {
            src = a;
        } else {
            return error.UnknownFlag;
        }
    }
    var out: std.Io.Writer.Allocating = .init(arena);
    var jw: std.json.Stringify = .{ .writer = &out.writer };
    var ow = ju.ObjWriter.init(&jw);
    try jw.beginObject();
    try ow.kvStr("identifier", src orelse return error.MissingIdentifier);
    try ow.kvStr("target", dst orelse return error.MissingTarget);
    try ow.kvStr("type", rtype orelse "related");
    try jw.endObject();
    return .{ .op_name = "relations.create", .args_json = try out.toOwnedSlice() };
}

const PULL_SPEC: cf.CmdSpec = .{
    .cmd = "pull",
    .op_name = "pull.issues",
    .variadic_field = "identifiers",
    .flags = &.{
        .{ .long = "--project", .short = "--project-id", .field = "_project_id", .kind = .str },
        .{ .long = "--limit", .short = "-n", .field = "_limit", .kind = .int },
        .{ .long = "--comments", .short = "--include-comments", .field = "include_comments", .kind = .bool_true, .default_bool = true },
        .{ .long = "--no-comments", .field = "include_comments", .kind = .bool_false },
        .{ .long = "--relations", .short = "--include-relations", .field = "include_relations", .kind = .bool_true, .default_bool = true },
        .{ .long = "--no-relations", .field = "include_relations", .kind = .bool_false },
        .{ .long = "--full-content", .field = "full_content", .kind = .bool_true },
        cf.F_MAX_BYTES,
    },
};

fn parsePull(arena: std.mem.Allocator, sub: []const []const u8) !ParsedCmd {
    var p = try cf.parseValues(arena, null, sub, null, null, &PULL_SPEC);
    const proj_id = p.takeStr("_project_id");
    const lim = p.takeInt("_limit");
    if (proj_id) |pid| {
        if (p.variadic.items.len > 0) return error.InvalidArguments;
        var out: std.Io.Writer.Allocating = .init(arena);
        var jw: std.json.Stringify = .{ .writer = &out.writer };
        var ow = ju.ObjWriter.init(&jw);
        try jw.beginObject();
        try ow.kvStr("project_id", pid);
        try ow.kvOptInt("limit", lim);
        try jw.endObject();
        return .{ .op_name = "pull.project", .args_json = try out.toOwnedSlice() };
    }
    if (lim != null) return error.UnknownFlag;
    if (p.variadic.items.len == 0) return error.MissingIdentifier;
    return .{ .op_name = "pull.issues", .args_json = try p.toJsonAlloc(arena, "identifiers"), .write_pull_cache = true };
}

const STATUS_SPEC: cf.CmdSpec = .{
    .cmd = "status",
    .op_name = "cache.status",
    .team_field = "team",
    .flags = &.{cf.F_TEAM},
};

fn parseStatus(
    arena: std.mem.Allocator,
    io: std.Io,
    env: *const std.process.Environ.Map,
    workspace: ?[]const u8,
    is_remote: bool,
    sub: []const []const u8,
    global_team: ?[]const u8,
) !ParsedCmd {
    const p = try cf.parseValues(arena, null, sub, global_team, null, &STATUS_SPEC);
    var out: std.Io.Writer.Allocating = .init(arena);
    var jw: std.json.Stringify = .{ .writer = &out.writer };
    var ow = ju.ObjWriter.init(&jw);
    try jw.beginObject();
    if (!is_remote) {
        const snapshots_json = try native.fs.scanCacheSnapshotsJson(arena, io, env, workspace);
        try ow.kvRaw("cached_issues", snapshots_json);
    }
    try p.writeFields(&ow, null);
    try jw.endObject();
    return .{ .op_name = "cache.status", .args_json = try out.toOwnedSlice() };
}

const DIFF_SPEC: cf.CmdSpec = .{
    .cmd = "diff",
    .op_name = "cache.diff_issue",
    .pos = &.{.{ .field = "identifier", .required = false }},
    .flags = &.{.{ .long = "--project", .short = "--project-id", .field = "_project_id", .kind = .str }},
};

fn parseDiff(
    arena: std.mem.Allocator,
    io: std.Io,
    env: *const std.process.Environ.Map,
    workspace: ?[]const u8,
    is_remote: bool,
    sub: []const []const u8,
) !ParsedCmd {
    var p = try cf.parseValues(arena, null, sub, null, null, &DIFF_SPEC);
    const proj_id = p.takeStr("_project_id");
    const ident = p.takeStr("identifier");
    var out: std.Io.Writer.Allocating = .init(arena);
    var jw: std.json.Stringify = .{ .writer = &out.writer };
    var ow = ju.ObjWriter.init(&jw);
    try jw.beginObject();
    if (proj_id) |pid| {
        if (ident != null) return error.InvalidArguments;
        try ow.kvStr("project_id", pid);
        try jw.endObject();
        return .{ .op_name = "cache.diff_project", .args_json = try out.toOwnedSlice() };
    }
    const id = ident orelse return error.MissingIdentifier;
    try ow.kvStr("identifier", id);
    if (is_remote) {
        if (try native.fs.readCachedDescription(arena, io, env, workspace, id)) |ld| {
            try ow.kvStr("local_description", ld);
        }
    }
    try jw.endObject();
    return .{ .op_name = "cache.diff_issue", .args_json = try out.toOwnedSlice() };
}

fn parsePlanValidate(arena: std.mem.Allocator, io: std.Io, rest: []const []const u8) !ParsedCmd {
    if (rest.len == 0) return error.MissingPath;
    if (rest.len > 1 or std.mem.startsWith(u8, rest[0], "-")) return error.UnknownFlag;
    const vfiles = try native.fs.readPlanDir(arena, io, rest[0]);
    var out: std.Io.Writer.Allocating = .init(arena);
    var jw: std.json.Stringify = .{ .writer = &out.writer };
    var ow = ju.ObjWriter.init(&jw);
    try jw.beginObject();
    try jw.objectField("files");
    try writePlanFilesArray(&jw, &ow, vfiles);
    try jw.endObject();
    return .{ .op_name = "plan.validate", .args_json = try out.toOwnedSlice() };
}

const PUB_REVIEW_SPEC: cf.CmdSpec = .{
    .cmd = "review",
    .op_name = "publish.review",
    .flags = &.{
        .{ .long = "--changes-file", .field = "_changes_file", .kind = .str },
        .{ .long = "--plan", .field = "_plan", .kind = .str },
    },
};

const PUB_APPLY_SPEC: cf.CmdSpec = .{
    .cmd = "apply",
    .op_name = "publish.apply",
    .flags = &.{
        .{ .long = "--review-id", .field = "review_id", .kind = .str, .required = true },
        .{ .long = "--hash", .short = "--content-hash", .field = "content_hash", .kind = .str, .required = true },
        .{ .long = "--changes-file", .field = "_changes_file", .kind = .str },
        cf.F_CONFIRM,
    },
};

fn parsePublish(
    arena: std.mem.Allocator,
    io: std.Io,
    env: *const std.process.Environ.Map,
    sub: []const []const u8,
) !ParsedCmd {
    if (sub.len == 0) return error.MissingSubcommand;
    const action = sub[0];
    const rest = sub[1..];

    var out: std.Io.Writer.Allocating = .init(arena);
    var jw: std.json.Stringify = .{ .writer = &out.writer };
    var ow = ju.ObjWriter.init(&jw);

    if (std.mem.eql(u8, action, "review")) {
        var p = try cf.parseValues(arena, null, rest, null, null, &PUB_REVIEW_SPEC);
        try jw.beginObject();
        if (p.takeStr("_changes_file")) |path| try ow.kvRaw("changes", try cf.readFileLimited(arena, io, path));
        if (p.takeStr("_plan")) |pd| {
            try jw.objectField("plan_files");
            try writePlanFilesArray(&jw, &ow, try native.fs.readPlanDir(arena, io, pd));
        }
        try jw.endObject();
        return .{ .op_name = "publish.review", .args_json = try out.toOwnedSlice(), .save_review = true };
    }
    if (std.mem.eql(u8, action, "apply")) {
        var p = try cf.parseValues(arena, null, rest, null, null, &PUB_APPLY_SPEC);
        const changes_file = p.takeStr("_changes_file");
        const rid = p.values.get("review_id").?.str;
        const loaded_changes: ?[]const u8 = if (changes_file) |path|
            try cf.readFileLimited(arena, io, path)
        else
            try native.fs.loadPublishReviewChangesJson(arena, io, env, rid);
        try jw.beginObject();
        try p.writeFields(&ow, null);
        if (loaded_changes) |lc| try ow.kvRaw("changes", lc);
        try jw.endObject();
        return .{ .op_name = "publish.apply", .args_json = try out.toOwnedSlice() };
    }
    return error.UnknownSubcommand;
}

const LINT_SPEC: cf.CmdSpec = .{
    .cmd = "lint",
    .op_name = "lint.text",
    .variadic_field = "paths",
    .flags = &.{
        .{ .long = "--fix", .field = "fix", .kind = .bool_true, .default_bool = false },
        .{ .long = "--files", .field = "_files", .kind = .bool_true },
        .{ .long = "--text", .field = "_text", .kind = .str },
    },
};

fn parseLint(arena: std.mem.Allocator, io: std.Io, sub: []const []const u8) !ParsedCmd {
    var p = try cf.parseValues(arena, null, sub, null, null, &LINT_SPEC);
    const fix = p.takeBool("fix") orelse false;
    const files_mode = p.takeBool("_files") orelse false;
    const inline_text = p.takeStr("_text");

    var out: std.Io.Writer.Allocating = .init(arena);
    var jw: std.json.Stringify = .{ .writer = &out.writer };
    var ow = ju.ObjWriter.init(&jw);
    try jw.beginObject();

    if (files_mode or (inline_text == null and p.variadic.items.len > 1)) {
        if (p.variadic.items.len > 0) try ow.kvStrArr("paths", p.variadic.items);
        try ow.kvBool("fix", fix);
        try jw.endObject();
        return .{ .op_name = "lint.files", .args_json = try out.toOwnedSlice(), .force_local = true };
    }
    const content: []const u8 = if (inline_text) |t|
        t
    else if (p.variadic.items.len == 1)
        try cf.readFileLimited(arena, io, p.variadic.items[0])
    else
        return error.MissingLintInput;
    try ow.kvStr("content", content);
    try ow.kvBool("fix", fix);
    try jw.endObject();
    return .{ .op_name = "lint.text", .args_json = try out.toOwnedSlice() };
}

const CALL_SPEC: cf.CmdSpec = .{
    .cmd = "call",
    .op_name = "meta.call",
    .pos = &.{ .{ .field = "_op" }, .{ .field = "_args", .required = false } },
    .flags = &.{
        .{ .long = "--args", .field = "_args", .kind = .str },
        .{ .long = "--args-file", .field = "_args", .kind = .file_str },
    },
};

fn parseCall(arena: std.mem.Allocator, io: ?std.Io, sub: []const []const u8) !ParsedCmd {
    var p = try cf.parseValues(arena, io, sub, null, null, &CALL_SPEC);
    const op = p.takeStr("_op") orelse return error.MissingIdentifier;
    const raw_args = p.takeStr("_args");
    const json_src: []const u8 = if (raw_args) |ra|
        if (ra.len > 1 and ra[0] == '@')
            try cf.readFileLimited(arena, io orelse return error.NoIo, ra[1..])
        else
            ra
    else
        "{}";
    const parsed = ju.parseValueLeaky(arena, json_src) catch return error.InvalidJson;
    if (parsed != .object) return error.InvalidJson;
    return .{ .op_name = op, .args_json = try ju.writeValueAlloc(arena, parsed, .{}) };
}

fn writePlanFilesArray(jw: *std.json.Stringify, ow: *ju.ObjWriter, vfiles: []const core.plan.VirtualFile) !void {
    try jw.beginArray();
    for (vfiles) |vf| {
        try jw.beginObject();
        try ow.kvStr("name", vf.name);
        try ow.kvStr("content", vf.content);
        try jw.endObject();
    }
    try jw.endArray();
}

// ---------------------------------------------------------------------------
// Comptime Schema-Driven Help
// ---------------------------------------------------------------------------

fn buildDenseHelpJson(arena: std.mem.Allocator) ![]u8 {
    var out: std.Io.Writer.Allocating = .init(arena);
    var jw: std.json.Stringify = .{ .writer = &out.writer };
    var ow = ju.ObjWriter.init(&jw);
    try jw.beginObject();
    try ow.kvUsize("schema_version", core.version.SCHEMA_VERSION);
    try ow.kvStr("v", core.version.VERSION);
    try jw.objectField("cmds");
    try jw.beginArray();
    for (&core.ops.ALL_OPS) |*op| {
        if (op.in_compact) continue;
        try jw.beginObject();
        try ow.kvStr("n", op.cli_command);
        try ow.kvStr("g", op.domain);
        try ow.kvStr("s", op.title);
        try jw.endObject();
    }
    try jw.beginObject();
    try ow.kvStr("n", "mcp");
    try ow.kvStr("g", "meta");
    try ow.kvStr("s", "Run stdio MCP server (--profile compact|core|full)");
    try jw.endObject();
    try jw.endArray();
    try ow.kvStrArr("next", &.{ "teams", "list --team <KEY> --limit 10", "show <ID...>", "mcp --profile compact" });
    try jw.endObject();
    return out.toOwnedSlice();
}

pub fn buildCommandHelpJson(arena: std.mem.Allocator, topic: []const u8) ![]u8 {
    var out: std.Io.Writer.Allocating = .init(arena);
    var jw: std.json.Stringify = .{ .writer = &out.writer };
    var ow = ju.ObjWriter.init(&jw);
    try jw.beginObject();
    try ow.kvUsize("schema_version", core.version.SCHEMA_VERSION);
    try ow.kvStr("v", core.version.VERSION);
    try ow.kvStr("cmd", topic);

    if (std.mem.eql(u8, topic, "mcp")) {
        try ow.kvStr("usage", "lebop mcp [--profile compact|core|full] [--read-only] [--remote https://<worker>/mcp]");
        try ow.kvStrArr("profiles", &.{
            "core (17 tools, default)",
            "compact (3 meta tools: lebop_catalog, lebop_schema, lebop_call)",
            "full (104 tools — 100% v0.1.1 103-tool parity + list_users)",
        });
        try jw.endObject();
        return out.toOwnedSlice();
    }
    if (std.mem.eql(u8, topic, "auth")) {
        try ow.kvStr("usage", "lebop auth status | list | whoami | login --token-env LINEAR_API_KEY | switch <workspace>");
        try jw.endObject();
        return out.toOwnedSlice();
    }
    if (std.mem.eql(u8, topic, "config")) {
        try ow.kvStr("usage", "lebop config set-team <workspace> <team>");
        try jw.endObject();
        return out.toOwnedSlice();
    }
    if (std.mem.eql(u8, topic, "diff")) {
        try ow.kvStr("usage", "lebop diff <ISSUE-ID> | --project <PROJECT-UUID>");
        try ow.kvStr("summary", "Compute Myers unified diff between local ~/.lebop/cache description and live Linear remote");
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
        try ow.kvStr("cli", op.cli_command);
        try ow.kvStr("op", op.op_name);
        try ow.kvStr("summary", op.title);
        try ow.kvBool("read_only", op.safety.read_only);
        try jw.objectField("fields");
        try jw.beginArray();
        for (op.fields) |f| {
            try jw.beginObject();
            try ow.kvStr("name", f.name);
            try ow.kvStr("type", @tagName(f.kind));
            if (f.required) try ow.kvBool("required", true);
            try ow.kvStr("desc", f.description);
            try jw.endObject();
        }
        try jw.endArray();
        try jw.endObject();
    }
    try jw.endArray();
    try jw.endObject();
    return out.toOwnedSlice();
}

// ---------------------------------------------------------------------------
// Small Helpers
// ---------------------------------------------------------------------------

fn isHelpFlag(a: []const u8) bool {
    return std.mem.eql(u8, a, "--help") or std.mem.eql(u8, a, "-h");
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

fn extractIssueDescription(arena: std.mem.Allocator, payload_json: []const u8) ?[]const u8 {
    const val = ju.parseValueLeaky(arena, payload_json) catch return null;
    if (val != .object) return null;
    return ju.getNestedStr(val.object, "issue", "description");
}

fn extractTopStr(arena: std.mem.Allocator, payload_json: []const u8, key: []const u8) ?[]const u8 {
    const val = ju.parseValueLeaky(arena, payload_json) catch return null;
    if (val != .object) return null;
    return ju.getStr(val.object, key);
}

// ---------------------------------------------------------------------------
// Unit Tests
// ---------------------------------------------------------------------------

test {
    _ = cf;
}

test "buildCommandHelpJson(plan) lists plan apply exactly once" {
    var arena_impl = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_impl.deinit();
    const arena = arena_impl.allocator();

    const json = try buildCommandHelpJson(arena, "plan");
    const parsed = try ju.parseValueLeaky(arena, json);
    try std.testing.expect(parsed == .object);
    const ops_arr = ju.getArr(parsed.object, "ops") orelse return error.TestUnexpectedResult;

    var plan_apply_count: usize = 0;
    for (ops_arr) |item| {
        if (item != .object) continue;
        if (ju.getStr(item.object, "cli")) |cli_cmd| {
            if (std.mem.startsWith(u8, cli_cmd, "plan apply")) plan_apply_count += 1;
        }
    }
    try std.testing.expectEqual(@as(usize, 1), plan_apply_count);
}

test "bespoke parsers return error.MissingFlagValue and preserve exact args" {
    var arena_impl = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_impl.deinit();
    const arena = arena_impl.allocator();

    try std.testing.expectError(error.MissingFlagValue, parseShow(arena, &.{ "LEB-1", "--max-bytes" }));
    try std.testing.expectError(error.MissingFlagValue, parseSet(arena, null, &.{ "LEB-1", "--priority" }));
    try std.testing.expectError(error.MissingFlagValue, parseLink(arena, &.{ "LEB-1", "--blocks" }));
    try std.testing.expectError(error.MissingFlagValue, parsePull(arena, &.{"--project"}));
    try std.testing.expectError(error.MissingFlagValue, parseCall(arena, null, &.{ "issues.get", "--args" }));

    const sh = try parseShow(arena, &.{ "LEB-1", "--comments", "--content-file", "/tmp/out.md" });
    try std.testing.expectEqualStrings("issues.get", sh.op_name);
    try std.testing.expectEqualStrings("/tmp/out.md", sh.content_file.?);
    const shv = try ju.parseValueLeaky(arena, sh.args_json);
    try std.testing.expectEqual(@as(?bool, true), ju.getBool(shv.object, "full_content"));
    try std.testing.expectEqual(@as(?bool, true), ju.getBool(shv.object, "include_comments"));
    try std.testing.expectEqual(@as(?bool, true), ju.getBool(shv.object, "include_relations"));

    const st = try parseSet(arena, null, &.{ "LEB-1", "--patch-old", "A", "--patch-new", "B", "-p", "2" });
    try std.testing.expectEqualStrings("issues.update", st.op_name);
    const stv = try ju.parseValueLeaky(arena, st.args_json);
    try std.testing.expectEqual(@as(?i64, 2), ju.getInt(stv.object, "priority"));
    const patches = ju.getArr(stv.object, "description_patch") orelse return error.TestUnexpectedResult;
    try std.testing.expectEqual(@as(usize, 1), patches.len);

    const cl = try parseCall(arena, null, &.{ "issues.get", "{\"identifier\":\"LEB-1\"}" });
    try std.testing.expectEqualStrings("issues.get", cl.op_name);
    const clv = try ju.parseValueLeaky(arena, cl.args_json);
    try std.testing.expectEqualStrings("LEB-1", ju.getStr(clv.object, "identifier").?);
}

test "global flags report MissingFlagValue when value is omitted" {
    var arena_impl = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_impl.deinit();
    const arena = arena_impl.allocator();
    var empty_env = std.process.Environ.Map.init(arena);

    const g1 = try parseGlobalOpts(arena, &empty_env, &.{ "lebop", "list", "--format" });
    try std.testing.expectEqual(@as(?anyerror, error.MissingFlagValue), g1.err);
    const g2 = try parseGlobalOpts(arena, &empty_env, &.{ "lebop", "--workspace" });
    try std.testing.expectEqual(@as(?anyerror, error.MissingFlagValue), g2.err);
    const g3 = try parseGlobalOpts(arena, &empty_env, &.{ "lebop", "teams", "--team" });
    try std.testing.expectEqual(@as(?anyerror, error.MissingFlagValue), g3.err);
}
