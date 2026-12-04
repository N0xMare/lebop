const std = @import("std");
const core = @import("lebop_core");
const native = @import("lebop_native");

/// Shared native host executor for local-FS, auth, config, plan, cache, diff, and lint ops.
/// Used identically by both `cli.zig` and `mcp_stdio.zig` so all 104 MCP tools and CLI verbs
/// have 100% parity on native hosts while `lebop_core` remains pure Sans-IO for Wasm.
pub fn tryHandleLocalOp(
    gpa: std.mem.Allocator,
    arena: std.mem.Allocator,
    io: std.Io,
    env: *const std.process.Environ.Map,
    driver: *native.http.NativeDriver,
    auth: native.fs.ResolvedAuth,
    op_spec: *const core.ops.OpSpec,
    args: std.json.ObjectMap,
    is_mcp: bool,
    read_only: bool,
) !?native.http.SessionOutcome {
    if (read_only and !op_spec.safety.read_only) {
        return .{
            .is_error = true,
            .payload_json = try gpa.dupe(u8, try errJson(arena, !is_mcp, .permission_error, "operation blocked by read_only policy", null)),
        };
    }

    switch (op_spec.id) {
        .auth_list_workspaces => {
            const j = try native.fs.inspectAuthStatusJson(arena, io, env, auth.workspace);
            return .{ .is_error = false, .payload_json = try gpa.dupe(u8, j) };
        },
        .auth_set_default_workspace => {
            const slug = getStr(args, "slug") orelse return .{ .is_error = true, .payload_json = try gpa.dupe(u8, try errJson(arena, !is_mcp, .invalid_arguments, "slug is required", null)) };
            const path = native.fs.switchAuthDefaultWorkspace(arena, io, env, slug) catch |err| {
                return .{ .is_error = true, .payload_json = try gpa.dupe(u8, try errJson(arena, !is_mcp, .not_found, try std.fmt.allocPrint(arena, "cannot switch workspace: {s}", .{@errorName(err)}), null)) };
            };
            var out: std.Io.Writer.Allocating = .init(arena);
            var jw: std.json.Stringify = .{ .writer = &out.writer };
            try jw.beginObject();
            try jw.objectField("schema_version");
            try jw.write(core.version.SCHEMA_VERSION);
            try jw.objectField("switched");
            try jw.write(true);
            try jw.objectField("default_workspace");
            try jw.write(slug);
            try jw.objectField("path");
            try jw.write(path);
            try jw.endObject();
            return .{ .is_error = false, .payload_json = try gpa.dupe(u8, out.written()) };
        },
        .config_set_workspace_default_team => {
            const ws = getStr(args, "workspace_slug") orelse return .{ .is_error = true, .payload_json = try gpa.dupe(u8, try errJson(arena, !is_mcp, .invalid_arguments, "workspace_slug is required", null)) };
            const tk = getStr(args, "team") orelse return .{ .is_error = true, .payload_json = try gpa.dupe(u8, try errJson(arena, !is_mcp, .invalid_arguments, "team is required", null)) };
            const cfg_path = try native.fs.patchConfigDefaultTeam(arena, io, env, ws, tk);
            var out: std.Io.Writer.Allocating = .init(arena);
            var jw: std.json.Stringify = .{ .writer = &out.writer };
            try jw.beginObject();
            try jw.objectField("schema_version");
            try jw.write(core.version.SCHEMA_VERSION);
            try jw.objectField("updated");
            try jw.write(true);
            try jw.objectField("workspace");
            try jw.write(ws);
            try jw.objectField("default_team");
            try jw.write(tk);
            try jw.objectField("path");
            try jw.write(cfg_path);
            try jw.endObject();
            return .{ .is_error = false, .payload_json = try gpa.dupe(u8, out.written()) };
        },
        .lint_files => {
            const do_fix = getBool(args, "fix") orelse false;
            var paths: std.ArrayList([]const u8) = .empty;
            if (args.get("paths")) |pv| {
                if (pv == .array) {
                    for (pv.array.items) |elem| {
                        if (elem == .string) try paths.append(arena, elem.string);
                    }
                }
            }
            if (paths.items.len == 0) {
                const cached = try native.fs.listCacheMarkdownPaths(arena, io, env, auth.workspace);
                for (cached) |p| try paths.append(arena, p);
            }
            var total_warns: usize = 0;
            var total_fixed: usize = 0;
            var out: std.Io.Writer.Allocating = .init(arena);
            var jw: std.json.Stringify = .{ .writer = &out.writer };
            try jw.beginObject();
            try jw.objectField("schema_version");
            try jw.write(core.version.SCHEMA_VERSION);
            try jw.objectField("files");
            try jw.beginArray();
            for (paths.items) |p| {
                const raw = std.Io.Dir.cwd().readFileAlloc(io, p, arena, .limited(4 * 1024 * 1024)) catch continue;
                const lr = try core.lint.lintMarkdown(arena, raw, do_fix);
                if (do_fix and lr.fixed_text != null and lr.fixed_count > 0) {
                    try native.fs.writeFileAtomic(io, p, lr.fixed_text.?);
                }
                total_warns += lr.warnings.len;
                total_fixed += lr.fixed_count;
                try jw.beginObject();
                try jw.objectField("path");
                try jw.write(p);
                try jw.objectField("warning_count");
                try jw.write(lr.warnings.len);
                try jw.objectField("fixed_count");
                try jw.write(lr.fixed_count);
                try jw.endObject();
            }
            try jw.endArray();
            try jw.objectField("total_warnings");
            try jw.write(total_warns);
            try jw.objectField("total_fixed");
            try jw.write(total_fixed);
            try jw.endObject();
            return .{ .is_error = false, .payload_json = try gpa.dupe(u8, out.written()) };
        },
        .plan_validate => {
            const dir = getStr(args, "dir") orelse return null;
            const vfiles = native.fs.readPlanDir(arena, io, dir) catch |err| {
                return .{ .is_error = true, .payload_json = try gpa.dupe(u8, try errJson(arena, !is_mcp, .not_found, try std.fmt.allocPrint(arena, "cannot read plan dir {s}: {s}", .{ dir, @errorName(err) }), null)) };
            };
            const pv = try core.plan.validatePlan(arena, vfiles);
            const j = try core.ops_workspace.formatPlanValidationJson(arena, pv);
            return .{ .is_error = !pv.valid, .payload_json = try gpa.dupe(u8, j) };
        },
        .plan_lint => {
            const dir = getStr(args, "dir") orelse return null;
            const do_fix = getBool(args, "fix") orelse false;
            const vfiles = native.fs.readPlanDir(arena, io, dir) catch |err| {
                return .{ .is_error = true, .payload_json = try gpa.dupe(u8, try errJson(arena, !is_mcp, .not_found, try std.fmt.allocPrint(arena, "cannot read plan dir {s}: {s}", .{ dir, @errorName(err) }), null)) };
            };
            var total_warns: usize = 0;
            var total_fixed: usize = 0;
            var out: std.Io.Writer.Allocating = .init(arena);
            var jw: std.json.Stringify = .{ .writer = &out.writer };
            try jw.beginObject();
            try jw.objectField("schema_version");
            try jw.write(core.version.SCHEMA_VERSION);
            try jw.objectField("dir");
            try jw.write(dir);
            try jw.objectField("results");
            try jw.beginArray();
            for (vfiles) |vf| {
                const lr = try core.lint.lintMarkdown(arena, vf.content, do_fix);
                if (do_fix and lr.fixed_text != null and lr.fixed_count > 0) {
                    const fp = try std.fmt.allocPrint(arena, "{s}/{s}", .{ dir, vf.name });
                    try native.fs.writeFileAtomic(io, fp, lr.fixed_text.?);
                }
                total_warns += lr.warnings.len;
                total_fixed += lr.fixed_count;
                try jw.beginObject();
                try jw.objectField("name");
                try jw.write(vf.name);
                try jw.objectField("warning_count");
                try jw.write(lr.warnings.len);
                try jw.objectField("fixed_count");
                try jw.write(lr.fixed_count);
                try jw.endObject();
            }
            try jw.endArray();
            try jw.objectField("total_warnings");
            try jw.write(total_warns);
            try jw.objectField("total_fixed");
            try jw.write(total_fixed);
            try jw.endObject();
            return .{ .is_error = false, .payload_json = try gpa.dupe(u8, out.written()) };
        },
        .plan_diff => {
            const dir = getStr(args, "dir") orelse return .{ .is_error = true, .payload_json = try gpa.dupe(u8, try errJson(arena, !is_mcp, .invalid_arguments, "dir is required", null)) };
            const vfiles = try native.fs.readPlanDir(arena, io, dir);
            const pv = try core.plan.validatePlan(arena, vfiles);
            var out: std.Io.Writer.Allocating = .init(arena);
            var jw: std.json.Stringify = .{ .writer = &out.writer };
            try jw.beginObject();
            try jw.objectField("schema_version");
            try jw.write(core.version.SCHEMA_VERSION);
            try jw.objectField("dir");
            try jw.write(dir);
            try jw.objectField("diffs");
            try jw.beginArray();
            for (pv.issues) |iss| {
                const lid = iss.linear_id orelse {
                    try jw.beginObject();
                    try jw.objectField("slug");
                    try jw.write(iss.slug);
                    try jw.objectField("status");
                    try jw.write("uncreated");
                    try jw.endObject();
                    continue;
                };
                const get_args = try std.fmt.allocPrint(arena, "{{\"identifier\":{s},\"full_content\":true,\"include_comments\":false,\"include_relations\":false}}", .{try jsonQuote(arena, lid)});
                const gr = try runOp(arena, driver, auth, "issues.get", get_args, is_mcp);
                defer gpa.free(gr.payload_json);
                const remote_desc = extractIssueDesc(arena, gr.payload_json) orelse "";
                const patch_opt = try core.diff.createUnifiedPatch(arena, "remote", iss.file_name, remote_desc, iss.body, null, null, 3);
                try jw.beginObject();
                try jw.objectField("slug");
                try jw.write(iss.slug);
                try jw.objectField("linear_id");
                try jw.write(lid);
                try jw.objectField("changed");
                try jw.write(patch_opt != null);
                try jw.objectField("diff");
                try jw.write(patch_opt orelse "");
                try jw.endObject();
            }
            try jw.endArray();
            try jw.endObject();
            return .{ .is_error = false, .payload_json = try gpa.dupe(u8, out.written()) };
        },
        .plan_pull => {
            const dir = getStr(args, "dir") orelse return .{ .is_error = true, .payload_json = try gpa.dupe(u8, try errJson(arena, !is_mcp, .invalid_arguments, "dir is required", null)) };
            if (!(getBool(args, "confirm") orelse false)) {
                return .{ .is_error = true, .payload_json = try gpa.dupe(u8, try errJson(arena, !is_mcp, .validation_error, "plan_pull overwrites local files and requires confirm=true", "pass --yes / confirm=true")) };
            }
            const vfiles = try native.fs.readPlanDir(arena, io, dir);
            const pv = try core.plan.validatePlan(arena, vfiles);
            var updated: usize = 0;
            for (pv.issues) |iss| {
                const lid = iss.linear_id orelse continue;
                const get_args = try std.fmt.allocPrint(arena, "{{\"identifier\":{s},\"full_content\":true,\"include_comments\":false,\"include_relations\":false}}", .{try jsonQuote(arena, lid)});
                const gr = try runOp(arena, driver, auth, "issues.get", get_args, is_mcp);
                defer gpa.free(gr.payload_json);
                if (gr.is_error) continue;
                const remote_desc = extractIssueDesc(arena, gr.payload_json) orelse "";
                const fp = try std.fmt.allocPrint(arena, "{s}/{s}", .{ dir, iss.file_name });
                const orig = std.Io.Dir.cwd().readFileAlloc(io, fp, arena, .limited(2 * 1024 * 1024)) catch continue;
                const next = try native.fs.replaceMarkdownBodyPreservingFrontmatter(arena, orig, remote_desc);
                try native.fs.writeFileAtomic(io, fp, next);
                updated += 1;
            }
            var out: std.Io.Writer.Allocating = .init(arena);
            var jw: std.json.Stringify = .{ .writer = &out.writer };
            try jw.beginObject();
            try jw.objectField("schema_version");
            try jw.write(core.version.SCHEMA_VERSION);
            try jw.objectField("dir");
            try jw.write(dir);
            try jw.objectField("updated_files");
            try jw.write(updated);
            try jw.endObject();
            return .{ .is_error = false, .payload_json = try gpa.dupe(u8, out.written()) };
        },
        .plan_apply => {
            const dir = getStr(args, "dir") orelse return .{ .is_error = true, .payload_json = try gpa.dupe(u8, try errJson(arena, !is_mcp, .invalid_arguments, "dir is required", null)) };
            const dry_run = getBool(args, "dry_run") orelse false;
            const confirm = getBool(args, "confirm") orelse false;
            if (!dry_run and !confirm) {
                return .{ .is_error = true, .payload_json = try gpa.dupe(u8, try errJson(arena, !is_mcp, .validation_error, "plan_apply requires confirm=true (or dry_run=true)", "pass --yes / confirm=true or --dry-run")) };
            }
            const vfiles = try native.fs.readPlanDir(arena, io, dir);
            const validation = try core.plan.validatePlan(arena, vfiles);
            if (!validation.valid) {
                const vj = try core.ops_workspace.formatPlanValidationJson(arena, validation);
                return .{ .is_error = true, .payload_json = try gpa.dupe(u8, vj) };
            }
            if (dry_run) {
                var out: std.Io.Writer.Allocating = .init(arena);
                var jw: std.json.Stringify = .{ .writer = &out.writer };
                try jw.beginObject();
                try jw.objectField("schema_version");
                try jw.write(core.version.SCHEMA_VERSION);
                try jw.objectField("dry_run");
                try jw.write(true);
                try jw.objectField("project_action");
                try jw.write(if (validation.project_linear_id == null) "create" else "reuse");
                try jw.objectField("topo_order");
                try jw.beginArray();
                for (validation.topo_order) |s| try jw.write(s);
                try jw.endArray();
                try jw.endObject();
                return .{ .is_error = false, .payload_json = try gpa.dupe(u8, out.written()) };
            }
            return try executePlanApply(gpa, arena, io, driver, auth, dir, validation, is_mcp);
        },
        .pull_project => {
            var aout: std.Io.Writer.Allocating = .init(arena);
            try std.json.Stringify.value(std.json.Value{ .object = args }, .{}, &aout.writer);
            const res = try runOp(arena, driver, auth, "pull.project", aout.written(), is_mcp);
            if (!res.is_error) {
                _ = native.fs.writePullProjectCache(arena, io, env, auth.workspace, res.payload_json) catch 0;
            }
            return res;
        },
        .cache_diff_issue => {
            const id = getStr(args, "identifier") orelse return null;
            var merged: std.json.ObjectMap = .empty;
            var it = args.iterator();
            while (it.next()) |e| try merged.put(arena, e.key_ptr.*, e.value_ptr.*);
            if (merged.get("local_description") == null) {
                if (try native.fs.readCachedDescription(arena, io, env, auth.workspace, id)) |ld| {
                    try merged.put(arena, "local_description", .{ .string = ld });
                }
            }
            var aout: std.Io.Writer.Allocating = .init(arena);
            try std.json.Stringify.value(std.json.Value{ .object = merged }, .{}, &aout.writer);
            return try runOp(arena, driver, auth, "cache.diff_issue", aout.written(), is_mcp);
        },
        .cache_diff_project => {
            const pid = getStr(args, "project_id") orelse return null;
            var merged: std.json.ObjectMap = .empty;
            var it = args.iterator();
            while (it.next()) |e| try merged.put(arena, e.key_ptr.*, e.value_ptr.*);
            if (merged.get("local_content") == null) {
                if (try native.fs.readCachedProjectContent(arena, io, env, auth.workspace, pid)) |lc| {
                    try merged.put(arena, "local_content", .{ .string = lc });
                }
            }
            var aout: std.Io.Writer.Allocating = .init(arena);
            try std.json.Stringify.value(std.json.Value{ .object = merged }, .{}, &aout.writer);
            return try runOp(arena, driver, auth, "cache.diff_project", aout.written(), is_mcp);
        },
        .cache_gc => {
            const dry_run = getBool(args, "dry_run") orelse false;
            const pruned = try native.fs.deleteCleanCacheEntries(arena, io, env, auth.workspace, dry_run);
            var out: std.Io.Writer.Allocating = .init(arena);
            var jw: std.json.Stringify = .{ .writer = &out.writer };
            try jw.beginObject();
            try jw.objectField("schema_version");
            try jw.write(core.version.SCHEMA_VERSION);
            try jw.objectField("dry_run");
            try jw.write(dry_run);
            try jw.objectField("pruned_count");
            try jw.write(pruned.len);
            try jw.objectField("pruned");
            try jw.beginArray();
            for (pruned) |p| try jw.write(p);
            try jw.endArray();
            try jw.endObject();
            return .{ .is_error = false, .payload_json = try gpa.dupe(u8, out.written()) };
        },
        .cache_push => {
            return try executeCachePush(gpa, arena, io, env, driver, auth, args, is_mcp);
        },
        else => return null,
    }
}

fn executePlanApply(
    gpa: std.mem.Allocator,
    arena: std.mem.Allocator,
    io: std.Io,
    driver: *native.http.NativeDriver,
    auth: native.fs.ResolvedAuth,
    plan_dir: []const u8,
    validation: core.plan.PlanValidation,
    is_mcp: bool,
) !native.http.SessionOutcome {
    var project_id: ?[]const u8 = validation.project_linear_id;
    const plan_team = validation.team orelse "LEB";

    if (project_id == null) {
        if (validation.project_name) |proj_name| {
            var p_args: std.Io.Writer.Allocating = .init(arena);
            var pw: std.json.Stringify = .{ .writer = &p_args.writer };
            try pw.beginObject();
            try pw.objectField("team");
            try pw.write(plan_team);
            try pw.objectField("name");
            try pw.write(proj_name);
            try pw.endObject();
            const pres = try runOp(arena, driver, auth, "projects.create", p_args.written(), is_mcp);
            defer gpa.free(pres.payload_json);
            if (pres.is_error) return .{ .is_error = true, .payload_json = try gpa.dupe(u8, pres.payload_json) };
            const pp = try std.json.parseFromSliceLeaky(std.json.Value, arena, pres.payload_json, .{});
            if (pp == .object) {
                if (pp.object.get("project")) |pv| {
                    if (pv == .object) {
                        if (getStr(pv.object, "id")) |id_s| {
                            project_id = try arena.dupe(u8, id_s);
                            const ppath = try std.fmt.allocPrint(arena, "{s}/_project.md", .{plan_dir});
                            native.fs.upsertFrontmatterLinearId(arena, io, ppath, project_id.?) catch {};
                        }
                    }
                }
            }
        }
    }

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

        const ires = try runOp(arena, driver, auth, "issues.create", i_args.written(), is_mcp);
        defer gpa.free(ires.payload_json);
        if (ires.is_error) return .{ .is_error = true, .payload_json = try gpa.dupe(u8, ires.payload_json) };
        const ip = try std.json.parseFromSliceLeaky(std.json.Value, arena, ires.payload_json, .{});
        if (ip == .object) {
            if (ip.object.get("issue")) |io_v| {
                if (io_v == .object) {
                    const new_uuid = getStr(io_v.object, "id") orelse "";
                    const new_ident = getStr(io_v.object, "identifier") orelse "";
                    if (new_uuid.len > 0) try slug_to_uuid.put(arena, iss.slug, try arena.dupe(u8, new_uuid));
                    if (new_ident.len > 0) {
                        const nid = try arena.dupe(u8, new_ident);
                        try slug_to_ident.put(arena, iss.slug, nid);
                        try created_ids.append(arena, nid);
                        const fpath = try std.fmt.allocPrint(arena, "{s}/{s}", .{ plan_dir, iss.file_name });
                        native.fs.upsertFrontmatterLinearId(arena, io, fpath, nid) catch {};
                    }
                }
            }
        }
    }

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
                const rres = try runOp(arena, driver, auth, "relations.create", r_args.written(), is_mcp);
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
    return .{ .is_error = false, .payload_json = try gpa.dupe(u8, out.written()) };
}

fn executeCachePush(
    gpa: std.mem.Allocator,
    arena: std.mem.Allocator,
    io: std.Io,
    env: *const std.process.Environ.Map,
    driver: *native.http.NativeDriver,
    auth: native.fs.ResolvedAuth,
    args: std.json.ObjectMap,
    is_mcp: bool,
) !native.http.SessionOutcome {
    const dry_run = getBool(args, "dry_run") orelse false;
    const force = getBool(args, "force") orelse false;
    const confirm = getBool(args, "confirm") orelse false;
    const lint_fix = getBool(args, "lint_fix") orelse false;
    if (force and !confirm) {
        return .{ .is_error = true, .payload_json = try gpa.dupe(u8, try errJson(arena, !is_mcp, .validation_error, "push --force requires --yes / confirm=true", null)) };
    }

    var filter_ids: std.ArrayList([]const u8) = .empty;
    if (args.get("identifiers")) |iv| {
        if (iv == .array) {
            for (iv.array.items) |el| if (el == .string) try filter_ids.append(arena, el.string);
        }
    }

    const snap_json = try native.fs.scanCacheSnapshotsJson(arena, io, env, auth.workspace);
    const parsed = try std.json.parseFromSliceLeaky(std.json.Value, arena, snap_json, .{});
    if (parsed != .array) return .{ .is_error = false, .payload_json = try gpa.dupe(u8, "{\"schema_version\":2,\"pushed\":0,\"items\":[]}") };

    var pushed: usize = 0;
    var out: std.Io.Writer.Allocating = .init(arena);
    var jw: std.json.Stringify = .{ .writer = &out.writer };
    try jw.beginObject();
    try jw.objectField("schema_version");
    try jw.write(core.version.SCHEMA_VERSION);
    try jw.objectField("dry_run");
    try jw.write(dry_run);
    try jw.objectField("items");
    try jw.beginArray();

    for (parsed.array.items) |item| {
        if (item != .object) continue;
        const mod = if (item.object.get("local_modified")) |v| (v == .bool and v.bool) else false;
        if (!mod) continue;
        const ident = getStr(item.object, "identifier") orelse continue;
        if (filter_ids.items.len > 0) {
            var matched = false;
            for (filter_ids.items) |fid| {
                if (std.ascii.eqlIgnoreCase(fid, ident)) {
                    matched = true;
                    break;
                }
            }
            if (!matched) continue;
        }
        const desc = (try native.fs.readCachedDescription(arena, io, env, auth.workspace, ident)) orelse continue;
        const exp_upd = getStr(item.object, "updated_at") orelse "";
        if (dry_run) {
            try jw.beginObject();
            try jw.objectField("identifier");
            try jw.write(ident);
            try jw.objectField("action");
            try jw.write("update");
            try jw.endObject();
            continue;
        }
        var uo: std.Io.Writer.Allocating = .init(arena);
        var uw: std.json.Stringify = .{ .writer = &uo.writer };
        try uw.beginObject();
        try uw.objectField("identifier");
        try uw.write(ident);
        try uw.objectField("description");
        try uw.write(desc);
        if (!force and exp_upd.len > 0) {
            try uw.objectField("expected_updated_at");
            try uw.write(exp_upd);
        }
        if (lint_fix) {
            try uw.objectField("lint_fix");
            try uw.write(true);
        }
        try uw.endObject();
        const ures = try runOp(arena, driver, auth, "issues.update", uo.written(), is_mcp);
        defer gpa.free(ures.payload_json);
        if (ures.is_error) return .{ .is_error = true, .payload_json = try gpa.dupe(u8, ures.payload_json) };
        pushed += 1;
        try jw.beginObject();
        try jw.objectField("identifier");
        try jw.write(ident);
        try jw.objectField("status");
        try jw.write("pushed");
        try jw.endObject();
    }
    try jw.endArray();
    try jw.objectField("pushed");
    try jw.write(pushed);
    try jw.endObject();
    return .{ .is_error = false, .payload_json = try gpa.dupe(u8, out.written()) };
}

fn runOp(
    arena: std.mem.Allocator,
    driver: *native.http.NativeDriver,
    auth: native.fs.ResolvedAuth,
    op_name: []const u8,
    args_json: []const u8,
    is_mcp: bool,
) !native.http.SessionOutcome {
    var req_out: std.Io.Writer.Allocating = .init(arena);
    var rw: std.json.Stringify = .{ .writer = &req_out.writer };
    try rw.beginObject();
    try rw.objectField("op");
    try rw.write(op_name);
    try rw.objectField("surface");
    try rw.write(if (is_mcp) "mcp" else "cli");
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

fn errJson(arena: std.mem.Allocator, include_ok: bool, code: core.errors.Code, msg: []const u8, hint: ?[]const u8) ![]const u8 {
    var out: std.Io.Writer.Allocating = .init(arena);
    var jw: std.json.Stringify = .{ .writer = &out.writer };
    try jw.beginObject();
    try jw.objectField("schema_version");
    try jw.write(core.version.SCHEMA_VERSION);
    if (include_ok) {
        try jw.objectField("ok");
        try jw.write(false);
    }
    try jw.objectField("error");
    try core.errors.writeErrorObjectJson(core.errors.make(code, msg, hint), &jw);
    try jw.endObject();
    return out.written();
}

fn extractIssueDesc(arena: std.mem.Allocator, payload_json: []const u8) ?[]const u8 {
    const parsed = std.json.parseFromSliceLeaky(std.json.Value, arena, payload_json, .{}) catch return null;
    if (parsed != .object) return null;
    const iss = parsed.object.get("issue") orelse return null;
    if (iss != .object) return null;
    return getStr(iss.object, "description");
}

fn jsonQuote(arena: std.mem.Allocator, s: []const u8) ![]u8 {
    var out: std.Io.Writer.Allocating = .init(arena);
    try std.json.Stringify.encodeJsonString(s, .{}, &out.writer);
    return out.toOwnedSlice();
}

fn getStr(obj: std.json.ObjectMap, key: []const u8) ?[]const u8 {
    const v = obj.get(key) orelse return null;
    return if (v == .string) v.string else null;
}

fn getBool(obj: std.json.ObjectMap, key: []const u8) ?bool {
    const v = obj.get(key) orelse return null;
    return if (v == .bool) v.bool else null;
}
