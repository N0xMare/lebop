const std = @import("std");
const core = @import("lebop_core");
const http = @import("native_http.zig");
const fs = @import("native_fs.zig");

const ju = core.json_util;

pub const WritebackWarning = struct {
    path: []const u8,
    identifier: []const u8,
    err_name: []const u8,
};

/// Fast O(1) predicate identifying operations handled locally on native hosts by `tryHandleLocalOpWithStore`.
pub fn isLocalOp(id: core.ops.OpId) bool {
    return switch (id) {
        .auth_list_workspaces,
        .auth_set_default_workspace,
        .config_set_workspace_default_team,
        .lint_files,
        .plan_validate,
        .plan_lint,
        .plan_diff,
        .plan_pull,
        .plan_apply,
        .pull_project,
        .cache_diff_issue,
        .cache_diff_project,
        .cache_gc,
        .cache_push,
        => true,
        else => false,
    };
}

/// Thin `Environ.Map` wrapper for CLI and stdio MCP binaries.
pub fn tryHandleLocalOpFromEnviron(
    gpa: std.mem.Allocator,
    arena: std.mem.Allocator,
    io: std.Io,
    env: *const std.process.Environ.Map,
    driver: *http.NativeDriver,
    auth: fs.ResolvedAuth,
    op_spec: *const core.ops.OpSpec,
    args: std.json.ObjectMap,
    is_mcp: bool,
    read_only: bool,
) !?http.SessionOutcome {
    return tryHandleLocalOpWithStore(
        gpa,
        arena,
        fs.Store.fromEnviron(io, env),
        driver,
        auth,
        op_spec,
        args,
        is_mcp,
        read_only,
    );
}

/// Shared native host executor for local-FS, auth, config, plan, cache, diff, and lint ops.
/// Parameterized by `store: fs.Store` so CLI, stdio MCP, and Zig embedders (`lebop.Client`)
/// all share 100% parity without requiring process `Environ.Map` or global `cwd()`.
pub fn tryHandleLocalOpWithStore(
    gpa: std.mem.Allocator,
    arena: std.mem.Allocator,
    store: fs.Store,
    driver: *http.NativeDriver,
    auth: fs.ResolvedAuth,
    op_spec: *const core.ops.OpSpec,
    args: std.json.ObjectMap,
    is_mcp: bool,
    read_only: bool,
) !?http.SessionOutcome {
    if (read_only and !op_spec.safety.read_only) {
        return .{
            .is_error = true,
            .payload_json = try gpa.dupe(u8, try makeErrJson(arena, !is_mcp, .permission_error, "operation blocked by read_only policy", null)),
        };
    }

    switch (op_spec.id) {
        .auth_list_workspaces => {
            const j = try store.inspectAuthStatusJson(arena, auth.workspace);
            return .{ .is_error = false, .payload_json = try gpa.dupe(u8, j) };
        },
        .auth_set_default_workspace => {
            const slug = ju.getStr(args, "slug") orelse return .{ .is_error = true, .payload_json = try gpa.dupe(u8, try makeErrJson(arena, !is_mcp, .invalid_arguments, "slug is required", null)) };
            const path = store.switchAuthDefaultWorkspace(arena, slug) catch |err| {
                return .{ .is_error = true, .payload_json = try gpa.dupe(u8, try makeErrJson(arena, !is_mcp, .not_found, try ju.concatSlices(arena, &.{ "cannot switch workspace: ", @errorName(err) }), null)) };
            };
            var out: std.Io.Writer.Allocating = .init(arena);
            var jw: std.json.Stringify = .{ .writer = &out.writer };
            var ow = ju.ObjWriter.init(&jw);
            try jw.beginObject();
            try ow.kvUsize("schema_version", core.version.SCHEMA_VERSION);
            try ow.kvBool("switched", true);
            try ow.kvStr("default_workspace", slug);
            try ow.kvStr("path", path);
            try jw.endObject();
            return .{ .is_error = false, .payload_json = try gpa.dupe(u8, out.written()) };
        },
        .config_set_workspace_default_team => {
            const ws = ju.getStr(args, "workspace_slug") orelse return .{ .is_error = true, .payload_json = try gpa.dupe(u8, try makeErrJson(arena, !is_mcp, .invalid_arguments, "workspace_slug is required", null)) };
            const tk = ju.getStr(args, "team") orelse return .{ .is_error = true, .payload_json = try gpa.dupe(u8, try makeErrJson(arena, !is_mcp, .invalid_arguments, "team is required", null)) };
            const cfg_path = try store.patchConfigDefaultTeam(arena, ws, tk);
            var out: std.Io.Writer.Allocating = .init(arena);
            var jw: std.json.Stringify = .{ .writer = &out.writer };
            var ow = ju.ObjWriter.init(&jw);
            try jw.beginObject();
            try ow.kvUsize("schema_version", core.version.SCHEMA_VERSION);
            try ow.kvBool("updated", true);
            try ow.kvStr("workspace", ws);
            try ow.kvStr("default_team", tk);
            try ow.kvStr("path", cfg_path);
            try jw.endObject();
            return .{ .is_error = false, .payload_json = try gpa.dupe(u8, out.written()) };
        },
        .lint_files => {
            const do_fix = ju.getBool(args, "fix") orelse false;
            var paths: std.ArrayList([]const u8) = .empty;
            if (ju.getArr(args, "paths")) |items| {
                for (items) |elem| {
                    if (elem == .string) try paths.append(arena, elem.string);
                }
            }
            if (paths.items.len == 0) {
                const cached = try store.listCacheMarkdownPaths(arena, auth.workspace);
                for (cached) |p| try paths.append(arena, p);
            }
            var total_warns: usize = 0;
            var total_fixed: usize = 0;
            var out: std.Io.Writer.Allocating = .init(arena);
            var jw: std.json.Stringify = .{ .writer = &out.writer };
            var ow = ju.ObjWriter.init(&jw);
            try jw.beginObject();
            try ow.kvUsize("schema_version", core.version.SCHEMA_VERSION);
            try jw.objectField("files");
            try jw.beginArray();
            for (paths.items) |p| {
                const raw = store.cwd.readFileAlloc(store.io, p, arena, .limited(4 * 1024 * 1024)) catch continue;
                const lr = try core.lint.lintMarkdown(arena, raw, do_fix);
                if (do_fix and lr.fixed_text != null and lr.fixed_count > 0) {
                    try store.writeFileAtomic(p, lr.fixed_text.?);
                }
                total_warns += lr.warnings.len;
                total_fixed += lr.fixed_count;
                try jw.beginObject();
                try ow.kvStr("path", p);
                try ow.kvUsize("warning_count", lr.warnings.len);
                try ow.kvUsize("fixed_count", lr.fixed_count);
                try jw.endObject();
            }
            try jw.endArray();
            try ow.kvUsize("total_warnings", total_warns);
            try ow.kvUsize("total_fixed", total_fixed);
            try jw.endObject();
            return .{ .is_error = false, .payload_json = try gpa.dupe(u8, out.written()) };
        },
        .plan_validate => {
            const dir = ju.getStr(args, "dir") orelse return null;
            const vfiles = store.readPlanDir(arena, dir) catch |err| {
                return .{ .is_error = true, .payload_json = try gpa.dupe(u8, try makeErrJson(arena, !is_mcp, .not_found, try ju.concatSlices(arena, &.{ "cannot read plan dir ", dir, ": ", @errorName(err) }), null)) };
            };
            const pv = try core.plan.validatePlan(arena, vfiles);
            const j = try core.plan.formatValidationJson(arena, pv);
            return .{ .is_error = !pv.valid, .payload_json = try gpa.dupe(u8, j) };
        },
        .plan_lint => {
            const dir = ju.getStr(args, "dir") orelse return null;
            const do_fix = ju.getBool(args, "fix") orelse false;
            const vfiles = store.readPlanDir(arena, dir) catch |err| {
                return .{ .is_error = true, .payload_json = try gpa.dupe(u8, try makeErrJson(arena, !is_mcp, .not_found, try ju.concatSlices(arena, &.{ "cannot read plan dir ", dir, ": ", @errorName(err) }), null)) };
            };
            var total_warns: usize = 0;
            var total_fixed: usize = 0;
            var out: std.Io.Writer.Allocating = .init(arena);
            var jw: std.json.Stringify = .{ .writer = &out.writer };
            var ow = ju.ObjWriter.init(&jw);
            try jw.beginObject();
            try ow.kvUsize("schema_version", core.version.SCHEMA_VERSION);
            try ow.kvStr("dir", dir);
            try jw.objectField("results");
            try jw.beginArray();
            for (vfiles) |vf| {
                const lr = try core.lint.lintMarkdown(arena, vf.content, do_fix);
                if (do_fix and lr.fixed_text != null and lr.fixed_count > 0) {
                    const fp = try ju.concatSlices(arena, &.{ dir, "/", vf.name });
                    try store.writeFileAtomic(fp, lr.fixed_text.?);
                }
                total_warns += lr.warnings.len;
                total_fixed += lr.fixed_count;
                try jw.beginObject();
                try ow.kvStr("name", vf.name);
                try ow.kvUsize("warning_count", lr.warnings.len);
                try ow.kvUsize("fixed_count", lr.fixed_count);
                try jw.endObject();
            }
            try jw.endArray();
            try ow.kvUsize("total_warnings", total_warns);
            try ow.kvUsize("total_fixed", total_fixed);
            try jw.endObject();
            return .{ .is_error = false, .payload_json = try gpa.dupe(u8, out.written()) };
        },
        .plan_diff => {
            const dir = ju.getStr(args, "dir") orelse return .{ .is_error = true, .payload_json = try gpa.dupe(u8, try makeErrJson(arena, !is_mcp, .invalid_arguments, "dir is required", null)) };
            const vfiles = try store.readPlanDir(arena, dir);
            const pv = try core.plan.validatePlan(arena, vfiles);
            const desc_map = switch (try fetchRemoteDescriptionsByIds(gpa, arena, driver, auth, pv.issues, is_mcp)) {
                .ok => |m| m,
                .err => |e| return e,
            };

            var out: std.Io.Writer.Allocating = .init(arena);
            var jw: std.json.Stringify = .{ .writer = &out.writer };
            var ow = ju.ObjWriter.init(&jw);
            try jw.beginObject();
            try ow.kvUsize("schema_version", core.version.SCHEMA_VERSION);
            try ow.kvStr("dir", dir);
            try jw.objectField("diffs");
            try jw.beginArray();
            for (pv.issues) |iss| {
                const lid = iss.linear_id orelse {
                    try jw.beginObject();
                    try ow.kvStr("slug", iss.slug);
                    try ow.kvStr("status", "uncreated");
                    try jw.endObject();
                    continue;
                };
                const key = try normalizeIssueRef(arena, lid);
                const remote_desc = desc_map.get(key) orelse "";
                const patch_opt = try core.diff.createUnifiedPatch(arena, "remote", iss.file_name, remote_desc, iss.body, null, null, 3);
                try jw.beginObject();
                try ow.kvStr("slug", iss.slug);
                try ow.kvStr("linear_id", lid);
                try ow.kvBool("changed", patch_opt != null);
                try ow.kvStr("diff", patch_opt orelse "");
                try jw.endObject();
            }
            try jw.endArray();
            try jw.endObject();
            return .{ .is_error = false, .payload_json = try gpa.dupe(u8, out.written()) };
        },
        .plan_pull => {
            const dir = ju.getStr(args, "dir") orelse return .{ .is_error = true, .payload_json = try gpa.dupe(u8, try makeErrJson(arena, !is_mcp, .invalid_arguments, "dir is required", null)) };
            if (!(ju.getBool(args, "confirm") orelse false)) {
                return .{ .is_error = true, .payload_json = try gpa.dupe(u8, try makeErrJson(arena, !is_mcp, .validation_error, "plan_pull overwrites local files and requires confirm=true", "pass --yes / confirm=true")) };
            }
            const vfiles = try store.readPlanDir(arena, dir);
            const pv = try core.plan.validatePlan(arena, vfiles);
            const desc_map = switch (try fetchRemoteDescriptionsByIds(gpa, arena, driver, auth, pv.issues, is_mcp)) {
                .ok => |m| m,
                .err => |e| return e,
            };

            // Reuse original contents already loaded in `vfiles` (zero redundant disk reads).
            var file_contents = std.StringHashMapUnmanaged([]const u8){};
            for (vfiles) |vf| try file_contents.put(arena, vf.name, vf.content);

            var updated: usize = 0;
            for (pv.issues) |iss| {
                const lid = iss.linear_id orelse continue;
                const key = try normalizeIssueRef(arena, lid);
                const remote_desc = desc_map.get(key) orelse continue;
                const orig = file_contents.get(iss.file_name) orelse continue;
                const next = try fs.replaceMarkdownBodyPreservingFrontmatter(arena, orig, remote_desc);
                const fp = try ju.concatSlices(arena, &.{ dir, "/", iss.file_name });
                try store.writeFileAtomic(fp, next);
                updated += 1;
            }
            var out: std.Io.Writer.Allocating = .init(arena);
            var jw: std.json.Stringify = .{ .writer = &out.writer };
            var ow = ju.ObjWriter.init(&jw);
            try jw.beginObject();
            try ow.kvUsize("schema_version", core.version.SCHEMA_VERSION);
            try ow.kvStr("dir", dir);
            try ow.kvUsize("updated_files", updated);
            try jw.endObject();
            return .{ .is_error = false, .payload_json = try gpa.dupe(u8, out.written()) };
        },
        .plan_apply => {
            const dir = ju.getStr(args, "dir") orelse return .{ .is_error = true, .payload_json = try gpa.dupe(u8, try makeErrJson(arena, !is_mcp, .invalid_arguments, "dir is required", null)) };
            const dry_run = ju.getBool(args, "dry_run") orelse false;
            const confirm = ju.getBool(args, "confirm") orelse false;
            if (!dry_run and !confirm) {
                return .{ .is_error = true, .payload_json = try gpa.dupe(u8, try makeErrJson(arena, !is_mcp, .validation_error, "plan_apply requires confirm=true (or dry_run=true)", "pass --yes / confirm=true or --dry-run")) };
            }
            const vfiles = try store.readPlanDir(arena, dir);
            const validation = try core.plan.validatePlan(arena, vfiles);
            if (!validation.valid) {
                const vj = try core.plan.formatValidationJson(arena, validation);
                return .{ .is_error = true, .payload_json = try gpa.dupe(u8, vj) };
            }
            if (dry_run) {
                var out: std.Io.Writer.Allocating = .init(arena);
                var jw: std.json.Stringify = .{ .writer = &out.writer };
                var ow = ju.ObjWriter.init(&jw);
                try jw.beginObject();
                try ow.kvUsize("schema_version", core.version.SCHEMA_VERSION);
                try ow.kvBool("dry_run", true);
                try ow.kvStr("project_action", if (validation.project_linear_id == null) "create" else "reuse");
                try ow.kvStrArr("topo_order", validation.topo_order);
                try jw.endObject();
                return .{ .is_error = false, .payload_json = try gpa.dupe(u8, out.written()) };
            }
            return try executePlanApply(gpa, arena, store, driver, auth, dir, validation, is_mcp);
        },
        .pull_project => {
            const res = try runOpTyped(driver, auth, "pull.project", .{ .object = args }, is_mcp, false);
            if (!res.is_error) {
                _ = store.writePullProjectCache(arena, auth.workspace, res.payload_json) catch 0;
            }
            return res;
        },
        .cache_diff_issue => {
            const id = ju.getStr(args, "identifier") orelse return null;
            var merged: std.json.ObjectMap = .empty;
            var it = args.iterator();
            while (it.next()) |e| try merged.put(arena, e.key_ptr.*, e.value_ptr.*);
            if (merged.get("local_description") == null) {
                if (try store.readCachedDescription(arena, auth.workspace, id)) |ld| {
                    try merged.put(arena, "local_description", .{ .string = ld });
                }
            }
            return try runOpTyped(driver, auth, "cache.diff_issue", .{ .object = merged }, is_mcp, false);
        },
        .cache_diff_project => {
            const pid = ju.getStr(args, "project_id") orelse return null;
            var merged: std.json.ObjectMap = .empty;
            var it = args.iterator();
            while (it.next()) |e| try merged.put(arena, e.key_ptr.*, e.value_ptr.*);
            if (merged.get("local_content") == null) {
                if (try store.readCachedProjectContent(arena, auth.workspace, pid)) |lc| {
                    try merged.put(arena, "local_content", .{ .string = lc });
                }
            }
            return try runOpTyped(driver, auth, "cache.diff_project", .{ .object = merged }, is_mcp, false);
        },
        .cache_gc => {
            const dry_run = ju.getBool(args, "dry_run") orelse false;
            const raw_age = ju.getInt(args, "max_age_days") orelse 30;
            const max_age_days: u64 = if (raw_age <= 0) 0 else @intCast(@min(raw_age, 3650));
            const pruned = try store.gcCache(arena, auth.workspace, max_age_days, dry_run);
            var out: std.Io.Writer.Allocating = .init(arena);
            var jw: std.json.Stringify = .{ .writer = &out.writer };
            var ow = ju.ObjWriter.init(&jw);
            try jw.beginObject();
            try ow.kvUsize("schema_version", core.version.SCHEMA_VERSION);
            try ow.kvBool("dry_run", dry_run);
            try ow.kvUsize("max_age_days", @intCast(max_age_days));
            try ow.kvUsize("pruned_count", pruned.len);
            try ow.kvStrArr("pruned", pruned);
            try jw.endObject();
            return .{ .is_error = false, .payload_json = try gpa.dupe(u8, out.written()) };
        },
        .cache_push => {
            return try executeCachePush(gpa, arena, store, driver, auth, args, is_mcp);
        },
        else => return null,
    }
}

const RemoteDescFetch = union(enum) {
    ok: std.StringHashMapUnmanaged([]const u8),
    err: http.SessionOutcome,
};

/// Batch-fetch remote issue descriptions for all non-null `iss.linear_id` entries in chunks of 50
/// using `pull.issues` (N RTTs -> ceil(N/50) RTTs). Maps BOTH uppercased identifier and `_server.id` UUID -> description.
fn fetchRemoteDescriptionsByIds(
    gpa: std.mem.Allocator,
    arena: std.mem.Allocator,
    driver: *http.NativeDriver,
    auth: fs.ResolvedAuth,
    issues: []const core.plan.PlanIssue,
    is_mcp: bool,
) !RemoteDescFetch {
    var desc_map = std.StringHashMapUnmanaged([]const u8){};
    var seen = std.StringHashMapUnmanaged(void){};
    var ids: std.ArrayList([]const u8) = .empty;

    for (issues) |iss| {
        const lid = iss.linear_id orelse continue;
        const norm = try normalizeIssueRef(arena, lid);
        if (!core.graphql.isSafeIssueIdentifier(norm)) continue;
        if (seen.contains(norm)) continue;
        try seen.put(arena, norm, {});
        try ids.append(arena, norm);
    }

    var start: usize = 0;
    while (start < ids.items.len) : (start += 50) {
        const chunk = ids.items[start..@min(start + 50, ids.items.len)];
        var id_arr = std.json.Array.init(arena);
        try id_arr.ensureTotalCapacity(chunk.len);
        for (chunk) |cid| id_arr.appendAssumeCapacity(.{ .string = cid });

        var args_obj: std.json.ObjectMap = .empty;
        try args_obj.put(arena, "identifiers", .{ .array = id_arr });
        try args_obj.put(arena, "include_comments", .{ .bool = false });
        try args_obj.put(arena, "include_relations", .{ .bool = false });
        try args_obj.put(arena, "full_content", .{ .bool = true });

        const pr = try runOpTyped(driver, auth, "pull.issues", .{ .object = args_obj }, is_mcp, false);
        if (pr.is_error) return .{ .err = pr };
        defer gpa.free(pr.payload_json);

        const parsed = ju.parseValueLeaky(arena, pr.payload_json) catch continue;
        if (parsed != .object) continue;
        const pulled_issues = ju.getArr(parsed.object, "issues") orelse continue;
        for (pulled_issues) |iss_val| {
            if (iss_val != .object) continue;
            const desc_owned = try arena.dupe(u8, ju.getStr(iss_val.object, "description") orelse "");
            if (ju.getPathStr(iss_val, &.{ "metadata", "identifier" })) |ident| {
                if (ident.len > 0) {
                    const ident_up = try ju.toUpper(arena, ident);
                    try desc_map.put(arena, ident_up, desc_owned);
                }
            }
            if (ju.getPathStr(iss_val, &.{ "metadata", "_server", "id" })) |uuid| {
                if (uuid.len > 0) {
                    try desc_map.put(arena, try arena.dupe(u8, uuid), desc_owned);
                }
            }
        }
    }

    return .{ .ok = desc_map };
}

fn resolveIssueUuidsBatch(
    gpa: std.mem.Allocator,
    arena: std.mem.Allocator,
    driver: *http.NativeDriver,
    auth: fs.ResolvedAuth,
    raw_refs: []const []const u8,
    out_map: *std.StringHashMapUnmanaged([]const u8),
    is_mcp: bool,
) !void {
    var pending: std.ArrayList([]const u8) = .empty;
    var queued = std.StringHashMapUnmanaged(void){};

    for (raw_refs) |raw| {
        const norm = try normalizeIssueRef(arena, raw);
        if (core.graphql.isUuid(norm)) continue;
        if (!core.graphql.isSafeIssueIdentifier(norm)) continue;
        if (out_map.contains(norm) or queued.contains(norm)) continue;
        try queued.put(arena, norm, {});
        try pending.append(arena, norm);
    }

    var start: usize = 0;
    while (start < pending.items.len) : (start += 50) {
        const chunk = pending.items[start..@min(start + 50, pending.items.len)];
        var qb: std.Io.Writer.Allocating = .init(arena);
        try qb.writer.writeAll("query ResolveRefs{");
        for (chunk, 0..) |ref, j| {
            try qb.writer.print(" r{d}:issue(id:\"{s}\"){{id}}", .{ j, ref });
        }
        try qb.writer.writeByte('}');

        const rres = try runRawGraphqlPartial(arena, driver, auth, qb.written(), null, false, is_mcp);
        defer gpa.free(rres.payload_json);
        if (rres.is_error) continue;

        const parsed = ju.parseValueLeaky(arena, rres.payload_json) catch continue;
        const data_obj = ju.getPathObj(parsed, &.{"data"}) orelse continue;
        var alias_buf: [16]u8 = undefined;
        for (chunk, 0..) |ref, j| {
            const alias = std.fmt.bufPrint(&alias_buf, "r{d}", .{j}) catch continue;
            if (ju.getObj(data_obj, alias)) |node| {
                if (ju.getStr(node, "id")) |uid| {
                    if (uid.len > 0) try out_map.put(arena, ref, try arena.dupe(u8, uid));
                }
            }
        }
    }
}

fn executePlanApply(
    gpa: std.mem.Allocator,
    arena: std.mem.Allocator,
    store: fs.Store,
    driver: *http.NativeDriver,
    auth: fs.ResolvedAuth,
    plan_dir: []const u8,
    validation: core.plan.PlanValidation,
    is_mcp: bool,
) !http.SessionOutcome {
    var project_id: ?[]const u8 = validation.project_linear_id;
    const plan_team = validation.team orelse "LEB";
    var writeback_warnings: std.ArrayList(WritebackWarning) = .empty;

    if (project_id == null) {
        if (validation.project_name) |proj_name| {
            var p_args: std.json.ObjectMap = .empty;
            try p_args.put(arena, "team", .{ .string = plan_team });
            try p_args.put(arena, "name", .{ .string = proj_name });
            const pres = try runOpTyped(driver, auth, "projects.create", .{ .object = p_args }, is_mcp, false);
            defer gpa.free(pres.payload_json);
            if (pres.is_error) return .{ .is_error = true, .payload_json = try gpa.dupe(u8, pres.payload_json) };
            const pp = try ju.parseValueLeaky(arena, pres.payload_json);
            if (ju.getPathStr(pp, &.{ "project", "id" })) |id_s| {
                project_id = try arena.dupe(u8, id_s);
                const ppath = try ju.concatSlices(arena, &.{ plan_dir, "/_project.md" });
                store.upsertFrontmatterLinearId(arena, ppath, project_id.?) catch |err| {
                    try writeback_warnings.append(arena, .{
                        .path = ppath,
                        .identifier = project_id.?,
                        .err_name = @errorName(err),
                    });
                };
            }
        }
    }

    var slug_to_idx = std.StringHashMapUnmanaged(usize){};
    for (validation.issues, 0..) |iss, idx| {
        try slug_to_idx.put(arena, iss.slug, idx);
    }

    var slug_to_uuid = std.StringHashMapUnmanaged([]const u8){};
    var slug_to_ident = std.StringHashMapUnmanaged([]const u8){};
    var slug_to_depth = std.StringHashMapUnmanaged(usize){};
    var created_ids: std.ArrayList([]const u8) = .empty;
    var ref_to_uuid = std.StringHashMapUnmanaged([]const u8){};

    var max_depth: usize = 0;
    var uncreated_count: usize = 0;
    var pre_parent_refs: std.ArrayList([]const u8) = .empty;

    // `validation.topo_order` guarantees every local parent appears before its sub-issues,
    // so depth levels can be assigned in a single linear pass.
    for (validation.topo_order) |slug| {
        const idx = slug_to_idx.get(slug) orelse continue;
        const iss = validation.issues[idx];
        if (iss.linear_id) |lid| {
            try slug_to_ident.put(arena, iss.slug, lid);
            if (core.graphql.isUuid(lid)) try slug_to_uuid.put(arena, iss.slug, lid);
            continue;
        }
        uncreated_count += 1;
        var depth: usize = 0;
        if (iss.parent) |p_slug| {
            if (slug_to_depth.get(p_slug)) |pd| {
                depth = pd + 1;
            } else if (slug_to_ident.get(p_slug)) |plid| {
                if (!core.graphql.isUuid(plid)) try pre_parent_refs.append(arena, plid);
            } else if (!core.graphql.isUuid(p_slug)) {
                try pre_parent_refs.append(arena, p_slug);
            }
        }
        try slug_to_depth.put(arena, iss.slug, depth);
        if (depth > max_depth) max_depth = depth;
    }

    if (uncreated_count > 0) {
        // Resolve team ID + workflow states + labels ONCE via `teams.get`.
        var t_args: std.json.ObjectMap = .empty;
        try t_args.put(arena, "team", .{ .string = plan_team });

        const tres = try runOpTyped(driver, auth, "teams.get", .{ .object = t_args }, is_mcp, false);
        defer gpa.free(tres.payload_json);
        if (tres.is_error) return .{ .is_error = true, .payload_json = try gpa.dupe(u8, tres.payload_json) };

        const tp = try ju.parseValueLeaky(arena, tres.payload_json);
        const team_obj = ju.getPathObj(tp, &.{"team"}) orelse {
            return .{ .is_error = true, .payload_json = try gpa.dupe(u8, try makeErrJson(arena, !is_mcp, .not_found, try ju.concatSlices(arena, &.{ "team not found: ", plan_team }), "run `lebop teams` to list available team keys")) };
        };
        const raw_team_id = ju.getStr(team_obj, "id") orelse "";
        if (raw_team_id.len == 0) {
            return .{ .is_error = true, .payload_json = try gpa.dupe(u8, try makeErrJson(arena, !is_mcp, .not_found, try ju.concatSlices(arena, &.{ "team not found: ", plan_team }), "run `lebop teams` to list available team keys")) };
        }
        const team_id = try arena.dupe(u8, raw_team_id);

        var state_map = std.StringHashMapUnmanaged([]const u8){};
        if (ju.getArr(team_obj, "states")) |snodes| {
            for (snodes) |sn| {
                if (sn != .object) continue;
                const sid = ju.getStr(sn.object, "id") orelse continue;
                const sname = ju.getStr(sn.object, "name") orelse continue;
                try state_map.put(arena, try toLowerAlloc(arena, sname), try arena.dupe(u8, sid));
            }
        }

        var label_map = std.StringHashMapUnmanaged([]const u8){};
        if (ju.getArr(team_obj, "labels")) |lnodes| {
            for (lnodes) |ln| {
                if (ln != .object) continue;
                const lid = ju.getStr(ln.object, "id") orelse continue;
                const lname = ju.getStr(ln.object, "name") orelse continue;
                try label_map.put(arena, try toLowerAlloc(arena, lname), try arena.dupe(u8, lid));
            }
        }

        // Pre-validate state and label names for all uncreated issues before mutating Linear.
        for (validation.topo_order) |slug| {
            if (!slug_to_depth.contains(slug)) continue;
            const idx = slug_to_idx.get(slug) orelse continue;
            const iss = validation.issues[idx];
            if (iss.state) |st| {
                if (st.len > 0 and !core.graphql.isUuid(st)) {
                    const lower = try toLowerAlloc(arena, st);
                    if (!state_map.contains(lower)) {
                        return .{ .is_error = true, .payload_json = try gpa.dupe(u8, try makeErrJson(arena, !is_mcp, .validation_error, try ju.concatSlices(arena, &.{ "unknown workflow state: ", st }), "check state names on this team")) };
                    }
                }
            }
            for (iss.labels) |lbl| {
                if (lbl.len == 0 or core.graphql.isUuid(lbl)) continue;
                const lower = try toLowerAlloc(arena, lbl);
                if (!label_map.contains(lower)) {
                    return .{ .is_error = true, .payload_json = try gpa.dupe(u8, try makeErrJson(arena, !is_mcp, .validation_error, try ju.concatSlices(arena, &.{ "unknown label on team: ", lbl }), null)) };
                }
            }
        }

        if (pre_parent_refs.items.len > 0) {
            try resolveIssueUuidsBatch(gpa, arena, driver, auth, pre_parent_refs.items, &ref_to_uuid, is_mcp);
        }

        // Execute batched aliased `issueCreate` mutations level-by-level in chunks of up to 20.
        var depth: usize = 0;
        while (depth <= max_depth) : (depth += 1) {
            var level_issues: std.ArrayList(core.plan.PlanIssue) = .empty;
            for (validation.topo_order) |slug| {
                if ((slug_to_depth.get(slug) orelse continue) != depth) continue;
                const idx = slug_to_idx.get(slug) orelse continue;
                try level_issues.append(arena, validation.issues[idx]);
            }

            var start: usize = 0;
            while (start < level_issues.items.len) : (start += 20) {
                const chunk = level_issues.items[start..@min(start + 20, level_issues.items.len)];
                var decls: std.Io.Writer.Allocating = .init(arena);
                var body_q: std.Io.Writer.Allocating = .init(arena);
                var vo: std.Io.Writer.Allocating = .init(arena);
                var vw: std.json.Stringify = .{ .writer = &vo.writer };
                var vow = ju.ObjWriter.init(&vw);
                try vw.beginObject();

                var key_buf: [16]u8 = undefined;
                for (chunk, 0..) |iss, j| {
                    if (j > 0) try decls.writer.writeByte(',');
                    try decls.writer.print("$in{d}:IssueCreateInput!", .{j});
                    try body_q.writer.print(" c{d}:issueCreate(input:$in{d}){{success issue{{id identifier}}}}", .{ j, j });

                    const k = try std.fmt.bufPrint(&key_buf, "in{d}", .{j});
                    try vw.objectField(k);
                    try vw.beginObject();
                    try vow.kvStr("teamId", team_id);
                    try vow.kvStr("title", iss.title);
                    if (iss.body.len > 0) {
                        const lr = try core.lint.lintMarkdown(arena, iss.body, true);
                        try vow.kvStr("description", lr.fixed_text orelse iss.body);
                    }
                    try vow.kvOptStr("projectId", project_id);
                    try vow.kvOptInt("priority", iss.priority);
                    try vow.kvOptInt("estimate", iss.estimate);
                    if (iss.state) |st| {
                        if (st.len > 0) {
                            const sid = if (core.graphql.isUuid(st)) st else state_map.get(try toLowerAlloc(arena, st));
                            try vow.kvOptStr("stateId", sid);
                        }
                    }
                    if (iss.parent) |p_slug| {
                        const parent_uuid: ?[]const u8 = slug_to_uuid.get(p_slug) orelse blk: {
                            const raw_parent = slug_to_ident.get(p_slug) orelse p_slug;
                            if (core.graphql.isUuid(raw_parent)) break :blk raw_parent;
                            break :blk ref_to_uuid.get(try normalizeIssueRef(arena, raw_parent));
                        };
                        try vow.kvOptStr("parentId", parent_uuid);
                    }
                    if (iss.labels.len > 0) {
                        var resolved_labels: std.ArrayList([]const u8) = .empty;
                        for (iss.labels) |lbl| {
                            if (lbl.len == 0) continue;
                            if (core.graphql.isUuid(lbl)) {
                                try resolved_labels.append(arena, lbl);
                            } else if (label_map.get(try toLowerAlloc(arena, lbl))) |lid| {
                                try resolved_labels.append(arena, lid);
                            }
                        }
                        if (resolved_labels.items.len > 0) {
                            try vow.kvStrArr("labelIds", resolved_labels.items);
                        }
                    }
                    try vw.endObject();
                }
                try vw.endObject();

                const query = try ju.concatSlices(arena, &.{ "mutation BatchCreate(", decls.written(), "){", body_q.written(), "}" });
                const bres = try runRawGraphqlPartial(arena, driver, auth, query, vo.written(), true, is_mcp);
                defer gpa.free(bres.payload_json);
                if (bres.is_error) return .{ .is_error = true, .payload_json = try gpa.dupe(u8, bres.payload_json) };

                const bp = try ju.parseValueLeaky(arena, bres.payload_json);
                const data_obj = ju.getPathObj(bp, &.{"data"}) orelse {
                    return .{ .is_error = true, .payload_json = try gpa.dupe(u8, try makeErrJson(arena, !is_mcp, .validation_error, "BatchCreate returned empty data payload", null)) };
                };

                // Persist EVERY succeeded alias's `linear_id` to frontmatter BEFORE reporting any partial alias failure
                // so retrying `plan apply` never creates duplicate issues for items that already succeeded in Linear!
                var first_fail_slug: ?[]const u8 = null;
                var alias_buf: [16]u8 = undefined;
                for (chunk, 0..) |iss, j| {
                    const alias = try std.fmt.bufPrint(&alias_buf, "c{d}", .{j});
                    const c_obj = ju.getObj(data_obj, alias) orelse {
                        if (first_fail_slug == null) first_fail_slug = iss.slug;
                        continue;
                    };
                    const ok = ju.getBool(c_obj, "success") orelse false;
                    const io_obj = ju.getObj(c_obj, "issue") orelse {
                        if (first_fail_slug == null) first_fail_slug = iss.slug;
                        continue;
                    };
                    if (!ok) {
                        if (first_fail_slug == null) first_fail_slug = iss.slug;
                        continue;
                    }
                    const new_uuid = ju.getStr(io_obj, "id") orelse "";
                    const new_ident = ju.getStr(io_obj, "identifier") orelse "";
                    if (new_uuid.len > 0) try slug_to_uuid.put(arena, iss.slug, try arena.dupe(u8, new_uuid));
                    if (new_ident.len > 0) {
                        const nid = try arena.dupe(u8, new_ident);
                        try slug_to_ident.put(arena, iss.slug, nid);
                        try created_ids.append(arena, nid);
                        const fpath = try ju.concatSlices(arena, &.{ plan_dir, "/", iss.file_name });
                        store.upsertFrontmatterLinearId(arena, fpath, nid) catch |err| {
                            try writeback_warnings.append(arena, .{
                                .path = fpath,
                                .identifier = nid,
                                .err_name = @errorName(err),
                            });
                        };
                    }
                }
                if (first_fail_slug) |bad_slug| {
                    const msg = try ju.concatSlices(arena, &.{ "Linear failed to create issue for plan slug ", bad_slug });
                    const hint = if (writeback_warnings.items.len > 0)
                        "some frontmatter writebacks failed — inspect writeback_warnings and record linear_id manually before retrying"
                    else
                        "previously created issues in this batch were saved to frontmatter; re-run plan apply after fixing the failing issue";
                    return .{
                        .is_error = true,
                        .payload_json = try gpa.dupe(
                            u8,
                            try makePlanApplyPartialErrJson(arena, !is_mcp, msg, hint, created_ids.items, writeback_warnings.items),
                        ),
                    };
                }
            }
        }
    }

    // Collect all relation edges, batch-resolve any non-UUID external refs in 1 RTT, then batch-create relations in chunks of 25.
    const RelEdge = struct {
        src_ref: []const u8,
        dst_ref: []const u8,
        kind: []const u8,
    };
    var edges: std.ArrayList(RelEdge) = .empty;
    var ext_refs: std.ArrayList([]const u8) = .empty;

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
                try edges.append(arena, .{ .src_ref = src_id, .dst_ref = dst_id, .kind = g.kind });
                if (!core.graphql.isUuid(src_id)) try ext_refs.append(arena, src_id);
                if (!core.graphql.isUuid(dst_id)) try ext_refs.append(arena, dst_id);
            }
        }
    }

    if (ext_refs.items.len > 0) {
        try resolveIssueUuidsBatch(gpa, arena, driver, auth, ext_refs.items, &ref_to_uuid, is_mcp);
    }

    const ResolvedRel = struct {
        issue_id: []const u8,
        related_issue_id: []const u8,
        rel_type: []const u8,
    };
    var resolved_rels: std.ArrayList(ResolvedRel) = .empty;
    for (edges.items) |edge| {
        const src_uuid = if (core.graphql.isUuid(edge.src_ref))
            edge.src_ref
        else
            (ref_to_uuid.get(try normalizeIssueRef(arena, edge.src_ref)) orelse continue);
        const dst_uuid = if (core.graphql.isUuid(edge.dst_ref))
            edge.dst_ref
        else
            (ref_to_uuid.get(try normalizeIssueRef(arena, edge.dst_ref)) orelse continue);

        const is_blocked_by = std.mem.eql(u8, edge.kind, "blocked_by");
        try resolved_rels.append(arena, .{
            .issue_id = if (is_blocked_by) dst_uuid else src_uuid,
            .related_issue_id = if (is_blocked_by) src_uuid else dst_uuid,
            .rel_type = if (is_blocked_by) "blocks" else edge.kind,
        });
    }

    var links_created: usize = 0;
    var rel_start: usize = 0;
    while (rel_start < resolved_rels.items.len) : (rel_start += 25) {
        const chunk = resolved_rels.items[rel_start..@min(rel_start + 25, resolved_rels.items.len)];
        var decls: std.Io.Writer.Allocating = .init(arena);
        var body_q: std.Io.Writer.Allocating = .init(arena);
        var vo: std.Io.Writer.Allocating = .init(arena);
        var vw: std.json.Stringify = .{ .writer = &vo.writer };
        var vow = ju.ObjWriter.init(&vw);
        try vw.beginObject();

        var key_buf: [16]u8 = undefined;
        for (chunk, 0..) |rel, j| {
            if (j > 0) try decls.writer.writeByte(',');
            try decls.writer.print("$in{d}:IssueRelationCreateInput!", .{j});
            try body_q.writer.print(" r{d}:issueRelationCreate(input:$in{d}){{success}}", .{ j, j });

            const k = try std.fmt.bufPrint(&key_buf, "in{d}", .{j});
            try vw.objectField(k);
            try vw.beginObject();
            try vow.kvStr("issueId", rel.issue_id);
            try vow.kvStr("relatedIssueId", rel.related_issue_id);
            try vow.kvStr("type", rel.rel_type);
            try vw.endObject();
        }
        try vw.endObject();

        const query = try ju.concatSlices(arena, &.{ "mutation BatchRel(", decls.written(), "){", body_q.written(), "}" });
        const rres = try runRawGraphqlPartial(arena, driver, auth, query, vo.written(), true, is_mcp);
        defer gpa.free(rres.payload_json);
        if (rres.is_error) continue;

        const rp = ju.parseValueLeaky(arena, rres.payload_json) catch continue;
        const data_obj = ju.getPathObj(rp, &.{"data"}) orelse continue;
        var alias_buf: [16]u8 = undefined;
        for (0..chunk.len) |j| {
            const alias = std.fmt.bufPrint(&alias_buf, "r{d}", .{j}) catch continue;
            if (ju.getObj(data_obj, alias)) |ro| {
                if (ju.getBool(ro, "success") orelse false) links_created += 1;
            }
        }
    }

    var out: std.Io.Writer.Allocating = .init(arena);
    var jw: std.json.Stringify = .{ .writer = &out.writer };
    var ow = ju.ObjWriter.init(&jw);
    try jw.beginObject();
    try ow.kvUsize("schema_version", core.version.SCHEMA_VERSION);
    try ow.kvBool("applied", true);
    try ow.kvNullStr("project_id", project_id);
    try ow.kvStrArr("created_issues", created_ids.items);
    try ow.kvUsize("links_created", links_created);
    try jw.objectField("writeback_warnings");
    try writeWritebackWarningsJson(&jw, writeback_warnings.items);
    try jw.endObject();
    return .{ .is_error = false, .payload_json = try gpa.dupe(u8, out.written()) };
}

pub fn writeWritebackWarningsJson(jw: *std.json.Stringify, warnings: []const WritebackWarning) !void {
    var ow = ju.ObjWriter.init(jw);
    try jw.beginArray();
    for (warnings) |w| {
        try jw.beginObject();
        try ow.kvStr("path", w.path);
        try ow.kvStr("identifier", w.identifier);
        try ow.kvStr("error", w.err_name);
        try jw.endObject();
    }
    try jw.endArray();
}

fn makePlanApplyPartialErrJson(
    arena: std.mem.Allocator,
    include_ok: bool,
    msg: []const u8,
    hint: ?[]const u8,
    created_ids: []const []const u8,
    warnings: []const WritebackWarning,
) ![]const u8 {
    var out: std.Io.Writer.Allocating = .init(arena);
    var jw: std.json.Stringify = .{ .writer = &out.writer };
    var ow = ju.ObjWriter.init(&jw);
    try jw.beginObject();
    try ow.kvUsize("schema_version", core.version.SCHEMA_VERSION);
    if (include_ok) try ow.kvBool("ok", false);
    try jw.objectField("error");
    try core.errors.writeErrorObjectJson(core.errors.make(.validation_error, msg, hint), &jw);
    if (created_ids.len > 0) try ow.kvStrArr("created_issues", created_ids);
    if (warnings.len > 0) {
        try jw.objectField("writeback_warnings");
        try writeWritebackWarningsJson(&jw, warnings);
    }
    try jw.endObject();
    return out.written();
}

fn executeCachePush(
    gpa: std.mem.Allocator,
    arena: std.mem.Allocator,
    store: fs.Store,
    driver: *http.NativeDriver,
    auth: fs.ResolvedAuth,
    args: std.json.ObjectMap,
    is_mcp: bool,
) !http.SessionOutcome {
    const dry_run = ju.getBool(args, "dry_run") orelse false;
    const force = ju.getBool(args, "force") orelse false;
    const confirm = ju.getBool(args, "confirm") orelse false;
    const lint_fix = ju.getBool(args, "lint_fix") orelse false;
    if (force and !confirm) {
        return .{ .is_error = true, .payload_json = try gpa.dupe(u8, try makeErrJson(arena, !is_mcp, .validation_error, "push --force requires --yes / confirm=true", null)) };
    }

    var filter_ids: std.ArrayList([]const u8) = .empty;
    if (ju.getArr(args, "identifiers")) |items| {
        for (items) |el| if (el == .string) try filter_ids.append(arena, el.string);
    }

    const snaps = try store.scanCacheSnapshots(arena, auth.workspace);

    const PushCandidate = struct {
        identifier: []const u8,
        expected_updated_at: []const u8,
        description: []const u8,
    };
    var candidates: std.ArrayList(PushCandidate) = .empty;

    for (snaps) |snap| {
        if (!snap.local_modified) continue;
        if (filter_ids.items.len > 0) {
            var matched = false;
            for (filter_ids.items) |fid| {
                if (std.ascii.eqlIgnoreCase(fid, snap.identifier)) {
                    matched = true;
                    break;
                }
            }
            if (!matched) continue;
        }
        const desc = (try store.readCachedDescription(arena, auth.workspace, snap.identifier)) orelse continue;
        try candidates.append(arena, .{
            .identifier = snap.identifier,
            .expected_updated_at = snap.updated_at,
            .description = desc,
        });
    }

    if (candidates.items.len == 0 or dry_run) {
        var out: std.Io.Writer.Allocating = .init(arena);
        var jw: std.json.Stringify = .{ .writer = &out.writer };
        var ow = ju.ObjWriter.init(&jw);
        try jw.beginObject();
        try ow.kvUsize("schema_version", core.version.SCHEMA_VERSION);
        try ow.kvBool("dry_run", dry_run);
        try jw.objectField("items");
        try jw.beginArray();
        if (dry_run) {
            for (candidates.items) |cand| {
                try jw.beginObject();
                try ow.kvStr("identifier", cand.identifier);
                try ow.kvStr("action", "update");
                try jw.endObject();
            }
        }
        try jw.endArray();
        try ow.kvUsize("pushed", 0);
        try jw.endObject();
        return .{ .is_error = false, .payload_json = try gpa.dupe(u8, out.written()) };
    }

    // Batched CAS preflight in 1 RTT per 50 candidates when `!force`.
    if (!force) {
        var cas_targets: std.ArrayList(PushCandidate) = .empty;
        for (candidates.items) |cand| {
            if (cand.expected_updated_at.len > 0 and core.graphql.isSafeIssueIdentifier(cand.identifier)) {
                try cas_targets.append(arena, cand);
            }
        }
        var c_start: usize = 0;
        while (c_start < cas_targets.items.len) : (c_start += 50) {
            const chunk = cas_targets.items[c_start..@min(c_start + 50, cas_targets.items.len)];
            var qb: std.Io.Writer.Allocating = .init(arena);
            try qb.writer.writeAll("query CasPush{");
            for (chunk, 0..) |cand, j| {
                try qb.writer.print(" a{d}:issue(id:\"{s}\"){{id identifier updatedAt}}", .{ j, cand.identifier });
            }
            try qb.writer.writeByte('}');

            const cas_res = try runRawGraphql(arena, driver, auth, qb.written(), null, false, is_mcp);
            defer gpa.free(cas_res.payload_json);
            if (cas_res.is_error) return .{ .is_error = true, .payload_json = try gpa.dupe(u8, cas_res.payload_json) };

            const cp = try ju.parseValueLeaky(arena, cas_res.payload_json);
            const data_obj = ju.getPathObj(cp, &.{"data"}) orelse {
                return .{ .is_error = true, .payload_json = try gpa.dupe(u8, try makeErrJson(arena, !is_mcp, .network_error, "missing data object in CAS preflight response", null)) };
            };

            var alias_buf: [16]u8 = undefined;
            for (chunk, 0..) |cand, j| {
                const alias = try std.fmt.bufPrint(&alias_buf, "a{d}", .{j});
                const node = ju.getObj(data_obj, alias) orelse {
                    return .{ .is_error = true, .payload_json = try gpa.dupe(u8, try makeErrJson(arena, !is_mcp, .not_found, try ju.concatSlices(arena, &.{ "issue not found: ", cand.identifier }), "verify the issue still exists in Linear")) };
                };
                const remote_upd = ju.getStr(node, "updatedAt") orelse "";
                if (!std.mem.eql(u8, remote_upd, cand.expected_updated_at)) {
                    const msg = try ju.concatSlices(arena, &.{
                        "stale issue ",
                        cand.identifier,
                        ": expected updatedAt=",
                        cand.expected_updated_at,
                        ", remote has ",
                        remote_upd,
                    });
                    return .{ .is_error = true, .payload_json = try gpa.dupe(u8, try makeErrJson(arena, !is_mcp, .cas_error, msg, "re-pull the issue before pushing, or pass --force --yes")) };
                }
            }
        }
    }

    // Batched aliased `issueUpdate` mutations in chunks of up to 25.
    var pushed: usize = 0;
    var out: std.Io.Writer.Allocating = .init(arena);
    var jw: std.json.Stringify = .{ .writer = &out.writer };
    var ow = ju.ObjWriter.init(&jw);
    try jw.beginObject();
    try ow.kvUsize("schema_version", core.version.SCHEMA_VERSION);
    try ow.kvBool("dry_run", false);
    try jw.objectField("items");
    try jw.beginArray();

    var p_start: usize = 0;
    while (p_start < candidates.items.len) : (p_start += 25) {
        const chunk = candidates.items[p_start..@min(p_start + 25, candidates.items.len)];
        var decls: std.Io.Writer.Allocating = .init(arena);
        var body_q: std.Io.Writer.Allocating = .init(arena);
        var vo: std.Io.Writer.Allocating = .init(arena);
        var vw: std.json.Stringify = .{ .writer = &vo.writer };
        var vow = ju.ObjWriter.init(&vw);
        try vw.beginObject();

        var key_buf: [16]u8 = undefined;
        for (chunk, 0..) |cand, j| {
            var final_desc = cand.description;
            if (lint_fix) {
                const lr = try core.lint.lintMarkdown(arena, final_desc, true);
                if (lr.fixed_text) |ft| final_desc = ft;
            }
            if (j > 0) try decls.writer.writeByte(',');
            try decls.writer.print("$id{d}:String!,$in{d}:IssueUpdateInput!", .{ j, j });
            try body_q.writer.print(" u{d}:issueUpdate(id:$id{d},input:$in{d}){{success issue{{id identifier updatedAt}}}}", .{ j, j, j });

            const idk = try std.fmt.bufPrint(&key_buf, "id{d}", .{j});
            try vow.kvStr(idk, cand.identifier);
            const ink = try std.fmt.bufPrint(&key_buf, "in{d}", .{j});
            try vw.objectField(ink);
            try vw.beginObject();
            try vow.kvStr("description", final_desc);
            try vw.endObject();
        }
        try vw.endObject();

        const query = try ju.concatSlices(arena, &.{ "mutation BatchPush(", decls.written(), "){", body_q.written(), "}" });
        const ures = try runRawGraphql(arena, driver, auth, query, vo.written(), true, is_mcp);
        defer gpa.free(ures.payload_json);
        if (ures.is_error) return .{ .is_error = true, .payload_json = try gpa.dupe(u8, ures.payload_json) };

        const up = try ju.parseValueLeaky(arena, ures.payload_json);
        const data_obj = ju.getPathObj(up, &.{"data"}) orelse {
            return .{ .is_error = true, .payload_json = try gpa.dupe(u8, try makeErrJson(arena, !is_mcp, .network_error, "missing data object in push batch response", null)) };
        };

        var alias_buf: [16]u8 = undefined;
        for (chunk, 0..) |cand, j| {
            const alias = try std.fmt.bufPrint(&alias_buf, "u{d}", .{j});
            const uo = ju.getObj(data_obj, alias) orelse {
                return .{ .is_error = true, .payload_json = try gpa.dupe(u8, try makeErrJson(arena, !is_mcp, .validation_error, try ju.concatSlices(arena, &.{ "Linear failed to update issue ", cand.identifier }), null)) };
            };
            if (!(ju.getBool(uo, "success") orelse false)) {
                return .{ .is_error = true, .payload_json = try gpa.dupe(u8, try makeErrJson(arena, !is_mcp, .validation_error, try ju.concatSlices(arena, &.{ "Linear failed to update issue ", cand.identifier }), null)) };
            }
            pushed += 1;
            try jw.beginObject();
            try ow.kvStr("identifier", cand.identifier);
            try ow.kvStr("status", "pushed");
            try jw.endObject();
        }
    }

    try jw.endArray();
    try ow.kvUsize("pushed", pushed);
    try jw.endObject();
    return .{ .is_error = false, .payload_json = try gpa.dupe(u8, out.written()) };
}

fn runRawGraphql(
    arena: std.mem.Allocator,
    driver: *http.NativeDriver,
    auth: fs.ResolvedAuth,
    query: []const u8,
    variables_raw_json: ?[]const u8,
    is_mutation: bool,
    is_mcp: bool,
) !http.SessionOutcome {
    return runRawGraphqlEx(arena, driver, auth, query, variables_raw_json, is_mutation, is_mcp, false);
}

fn runRawGraphqlPartial(
    arena: std.mem.Allocator,
    driver: *http.NativeDriver,
    auth: fs.ResolvedAuth,
    query: []const u8,
    variables_raw_json: ?[]const u8,
    is_mutation: bool,
    is_mcp: bool,
) !http.SessionOutcome {
    return runRawGraphqlEx(arena, driver, auth, query, variables_raw_json, is_mutation, is_mcp, true);
}

fn runRawGraphqlEx(
    arena: std.mem.Allocator,
    driver: *http.NativeDriver,
    auth: fs.ResolvedAuth,
    query: []const u8,
    variables_raw_json: ?[]const u8,
    is_mutation: bool,
    is_mcp: bool,
    allow_partial_errors: bool,
) !http.SessionOutcome {
    var args_obj: std.json.ObjectMap = .empty;
    try args_obj.put(arena, "query", .{ .string = query });
    if (variables_raw_json) |vars| {
        const parsed_vars = try ju.parseValueLeaky(arena, vars);
        try args_obj.put(arena, "variables", parsed_vars);
    }
    if (is_mutation) {
        try args_obj.put(arena, "allow_mutation", .{ .bool = true });
        try args_obj.put(arena, "confirm", .{ .bool = true });
    }
    return runOpTyped(driver, auth, "raw.graphql", .{ .object = args_obj }, is_mcp, allow_partial_errors);
}

fn runOpTyped(
    driver: *http.NativeDriver,
    auth: fs.ResolvedAuth,
    op_name: []const u8,
    args_val: std.json.Value,
    is_mcp: bool,
    allow_partial_errors: bool,
) !http.SessionOutcome {
    return driver.runSessionTyped(.{
        .op_name = op_name,
        .args = args_val,
        .token = auth.token,
        .workspace = auth.workspace,
        .api_url = auth.api_url,
        .surface = if (is_mcp) .mcp else .cli,
        .allow_partial_errors = allow_partial_errors,
    });
}

fn makeErrJson(arena: std.mem.Allocator, include_ok: bool, code: core.errors.Code, msg: []const u8, hint: ?[]const u8) ![]const u8 {
    if (include_ok) return ju.errJson(arena, code, msg, hint);
    var out: std.Io.Writer.Allocating = .init(arena);
    var jw: std.json.Stringify = .{ .writer = &out.writer };
    var ow = ju.ObjWriter.init(&jw);
    try jw.beginObject();
    try ow.kvUsize("schema_version", core.version.SCHEMA_VERSION);
    try jw.objectField("error");
    try core.errors.writeErrorObjectJson(core.errors.make(code, msg, hint), &jw);
    try jw.endObject();
    return out.written();
}

fn normalizeIssueRef(arena: std.mem.Allocator, raw: []const u8) ![]const u8 {
    const trimmed = std.mem.trim(u8, raw, " \t\r\n");
    if (core.graphql.isUuid(trimmed)) return arena.dupe(u8, trimmed);
    return ju.toUpper(arena, trimmed);
}

fn toLowerAlloc(arena: std.mem.Allocator, s: []const u8) ![]u8 {
    const buf = try arena.alloc(u8, s.len);
    for (s, 0..) |c, i| buf[i] = std.ascii.toLower(c);
    return buf;
}

test "local_ops compiles all batched handlers and classifies isLocalOp accurately" {
    std.testing.refAllDecls(@This());

    const expected_local = [_]core.ops.OpId{
        .auth_list_workspaces,
        .auth_set_default_workspace,
        .config_set_workspace_default_team,
        .lint_files,
        .plan_validate,
        .plan_lint,
        .plan_diff,
        .plan_pull,
        .plan_apply,
        .pull_project,
        .cache_diff_issue,
        .cache_diff_project,
        .cache_gc,
        .cache_push,
    };
    for (expected_local) |id| {
        try std.testing.expect(isLocalOp(id));
    }
    try std.testing.expect(!isLocalOp(.issues_get));
    try std.testing.expect(!isLocalOp(.issues_list));
    try std.testing.expect(!isLocalOp(.raw_graphql));

    var arena_impl = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_impl.deinit();
    const arena = arena_impl.allocator();

    try std.testing.expectEqualStrings("LEB-42", try normalizeIssueRef(arena, " leb-42 "));
    try std.testing.expectEqualStrings("550e8400-e29b-41d4-a716-446655440000", try normalizeIssueRef(arena, "550e8400-e29b-41d4-a716-446655440000"));

    const cli_err = try makeErrJson(arena, true, .cas_error, "stale", "re-pull");
    try std.testing.expect(std.mem.find(u8, cli_err, "\"ok\":false") != null);
    try std.testing.expect(std.mem.find(u8, cli_err, "\"cas_error\"") != null);

    const mcp_err = try makeErrJson(arena, false, .cas_error, "stale", null);
    try std.testing.expect(std.mem.find(u8, mcp_err, "\"ok\":false") == null);
    try std.testing.expect(std.mem.find(u8, mcp_err, "\"cas_error\"") != null);
}

test "local_ops cache_gc honors max_age_days and writeback_warnings formats cleanly" {
    const gpa = std.testing.allocator;
    var arena_impl = std.heap.ArenaAllocator.init(gpa);
    defer arena_impl.deinit();
    const arena = arena_impl.allocator();
    const io = std.testing.io;

    const stamp: u64 = @intCast(@abs(std.Io.Clock.awake.now(io).nanoseconds));
    const tmp_root = try std.fmt.allocPrint(arena, "/tmp/lebop-local-ops-test-{d}", .{stamp});
    defer std.Io.Dir.cwd().deleteTree(io, tmp_root) catch {};
    var base_dir = try std.Io.Dir.cwd().createDirPathOpen(io, tmp_root, .{});
    defer base_dir.close(io);

    const store = fs.Store.initExplicit(io, base_dir, .{ .lebop_home = "lebop" });
    var driver = http.NativeDriver.init(gpa, io);
    defer driver.deinit();

    // Seed two clean cached issues: LEB-30 (45 days old) and LEB-31 (5 days old)
    const pull_payload =
        \\{"issues":[
        \\  {"metadata":{"identifier":"LEB-30","_server":{"updated_at":"2026-01-01T00:00:00Z","description_hash":"2cf24dba5fb0a30e26e83b2ac5b9e29e1b161e5c1fa7425e73043362938b9824"}},"description":"hello"},
        \\  {"metadata":{"identifier":"LEB-31","_server":{"updated_at":"2026-01-02T00:00:00Z","description_hash":"2cf24dba5fb0a30e26e83b2ac5b9e29e1b161e5c1fa7425e73043362938b9824"}},"description":"hello"}
        \\]}
    ;
    try std.testing.expectEqual(@as(usize, 2), try store.writePullCache(arena, "ws-ops", pull_payload));

    const now_ns = std.Io.Clock.real.now(io).nanoseconds;
    const ns_per_day: i96 = @as(i96, 86_400) * std.time.ns_per_s;
    const old_ts = std.Io.Timestamp.fromNanoseconds(now_ns - 45 * ns_per_day);
    const fresh_ts = std.Io.Timestamp.fromNanoseconds(now_ns - 5 * ns_per_day);
    inline for (.{
        .{ "lebop/cache/ws-ops/issues/LEB-30/metadata.json", old_ts },
        .{ "lebop/cache/ws-ops/issues/LEB-30/description.md", old_ts },
        .{ "lebop/cache/ws-ops/issues/LEB-31/metadata.json", fresh_ts },
        .{ "lebop/cache/ws-ops/issues/LEB-31/description.md", fresh_ts },
    }) |pair| {
        var f = try base_dir.openFile(io, pair[0], .{ .mode = .read_write });
        defer f.close(io);
        try f.setTimestamps(io, .{ .modify_timestamp = .{ .new = pair[1] } });
    }

    const gc_spec = core.ops.findByOpOrTool("cache.gc").?;
    const auth: fs.ResolvedAuth = .{
        .token = "",
        .workspace = "ws-ops",
        .api_url = core.version.DEFAULT_LINEAR_API_URL,
    };

    var gc_args: std.json.ObjectMap = .empty;
    try gc_args.put(arena, "max_age_days", .{ .integer = 30 });
    try gc_args.put(arena, "dry_run", .{ .bool = false });

    const res30 = (try tryHandleLocalOpWithStore(gpa, arena, store, &driver, auth, gc_spec, gc_args, false, false)).?;
    defer gpa.free(res30.payload_json);
    try std.testing.expect(!res30.is_error);
    try std.testing.expect(std.mem.find(u8, res30.payload_json, "\"pruned_count\":1") != null);
    try std.testing.expect(std.mem.find(u8, res30.payload_json, "\"LEB-30\"") != null);
    try std.testing.expect(std.mem.find(u8, res30.payload_json, "\"LEB-31\"") == null);

    // Structured writeback_warnings serialization check
    var warn_out: std.Io.Writer.Allocating = .init(arena);
    var wjw: std.json.Stringify = .{ .writer = &warn_out.writer };
    try writeWritebackWarningsJson(&wjw, &.{
        .{ .path = "plan/epic.md", .identifier = "LEB-99", .err_name = "AccessDenied" },
    });
    try std.testing.expectEqualStrings(
        "[{\"path\":\"plan/epic.md\",\"identifier\":\"LEB-99\",\"error\":\"AccessDenied\"}]",
        warn_out.written(),
    );
}
