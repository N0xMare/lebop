const std = @import("std");
const core = @import("lebop_core");
const native = @import("lebop_native");

/// Pure-Zig Linear GraphQL Schema & Deprecation Auditor (`zig build schema-check`).
///
/// Validates every GraphQL Query, Mutation, Object field, and Input field used by
/// `lebop` against:
///   1. Live Linear production GraphQL introspection (`https://api.linear.app/graphql`), OR
///   2. Linear's official `@linear/sdk` raw GraphQL SDL (`--sdl <path>` or `--fetch-sdl`
///      from `https://raw.githubusercontent.com/linear/linear/master/packages/sdk/src/schema.graphql`).
///
/// Hard-fails (exit 1) if any used root, output field, or input field is missing or
/// marked `@deprecated`, and prints an upstream Linear API capability radar.
const LINEAR_SDK_SDL_URL = "https://raw.githubusercontent.com/linear/linear/master/packages/sdk/src/schema.graphql";

const USED_QUERIES = [_][]const u8{
    "teams",           "team",              "viewer",               "users",
    "issues",          "issue",             "projects",             "project",
    "projectStatuses", "projectUpdates",    "cycles",               "cycle",
    "issueLabels",     "projectMilestones", "projectMilestone",     "documents",
    "document",        "initiatives",       "initiativeToProjects", "initiativeUpdates",
    "searchIssues",    "customViews",       "customView",           "agentSessions",
    "agentSession",    "notifications",     "workflowStates",       "organization",
};

const USED_MUTATIONS = [_][]const u8{
    "issueCreate",               "issueUpdate",            "issueArchive",           "issueUnarchive",
    "issueBatchUpdate",          "commentCreate",          "commentUpdate",          "commentDelete",
    "projectCreate",             "projectUpdate",          "projectDelete",          "projectUpdateCreate",
    "projectUpdateUpdate",       "projectUpdateArchive",   "initiativeCreate",       "initiativeUpdate",
    "initiativeArchive",         "initiativeUnarchive",    "initiativeDelete",       "initiativeToProjectCreate",
    "initiativeToProjectDelete", "initiativeUpdateCreate", "initiativeUpdateUpdate", "initiativeUpdateArchive",
    "documentCreate",            "documentUpdate",         "documentDelete",         "projectMilestoneCreate",
    "projectMilestoneUpdate",    "projectMilestoneDelete", "cycleUpdate",            "cycleArchive",
    "issueLabelCreate",          "issueLabelUpdate",       "issueLabelDelete",       "issueRelationCreate",
    "issueRelationUpdate",       "issueRelationDelete",    "attachmentLinkURL",      "attachmentUpdate",
    "attachmentDelete",          "customViewCreate",       "customViewUpdate",       "customViewDelete",
};

const TypeContract = struct {
    type_name: []const u8,
    is_input: bool,
    fields: []const []const u8,
};

const TYPE_CONTRACTS = [_]TypeContract{
    .{ .type_name = "Issue", .is_input = false, .fields = &.{ "id", "identifier", "title", "description", "priority", "estimate", "dueDate", "url", "updatedAt", "state", "assignee", "project", "labels", "parent", "comments", "relations", "inverseRelations", "attachments", "history" } },
    .{ .type_name = "Project", .is_input = false, .fields = &.{ "id", "name", "description", "content", "icon", "status", "url", "updatedAt", "startDate", "targetDate", "archivedAt", "teams", "lead", "issues" } },
    .{ .type_name = "ProjectStatus", .is_input = false, .fields = &.{ "id", "name", "type" } },
    .{ .type_name = "Team", .is_input = false, .fields = &.{ "id", "key", "name", "description", "states", "labels", "projects", "members" } },
    .{ .type_name = "User", .is_input = false, .fields = &.{ "id", "name", "displayName", "email", "active", "admin" } },
    .{ .type_name = "Organization", .is_input = false, .fields = &.{ "id", "name", "urlKey" } },
    .{ .type_name = "Comment", .is_input = false, .fields = &.{ "id", "body", "url", "createdAt", "updatedAt", "user" } },
    .{ .type_name = "WorkflowState", .is_input = false, .fields = &.{ "id", "name", "type", "color", "position", "team" } },
    .{ .type_name = "Cycle", .is_input = false, .fields = &.{ "id", "number", "name", "description", "startsAt", "endsAt", "completedAt", "progress", "team", "issues" } },
    .{ .type_name = "Document", .is_input = false, .fields = &.{ "id", "title", "content", "url", "updatedAt" } },
    .{ .type_name = "Initiative", .is_input = false, .fields = &.{ "id", "name", "description", "content", "status", "color", "icon", "url", "targetDate", "archivedAt", "owner", "projects" } },
    .{ .type_name = "ProjectMilestone", .is_input = false, .fields = &.{ "id", "name", "description", "targetDate", "sortOrder", "project", "issues" } },
    .{ .type_name = "IssueLabel", .is_input = false, .fields = &.{ "id", "name", "color", "description", "team" } },
    .{ .type_name = "IssueRelation", .is_input = false, .fields = &.{ "id", "type", "issue", "relatedIssue" } },
    .{ .type_name = "Attachment", .is_input = false, .fields = &.{ "id", "title", "subtitle", "url", "sourceType", "metadata", "createdAt", "updatedAt", "creator" } },
    .{ .type_name = "CustomView", .is_input = false, .fields = &.{ "id", "name", "description", "icon", "color", "shared", "filterData", "updatedAt", "owner", "team" } },
    .{ .type_name = "ProjectUpdate", .is_input = false, .fields = &.{ "id", "body", "health", "url", "createdAt", "updatedAt", "archivedAt", "project", "user" } },
    .{ .type_name = "InitiativeUpdate", .is_input = false, .fields = &.{ "id", "body", "health", "url", "createdAt", "updatedAt", "archivedAt", "initiative", "user" } },
    .{ .type_name = "AgentSession", .is_input = false, .fields = &.{ "id", "status", "createdAt", "updatedAt", "endedAt", "plan", "externalLinks", "issue", "creator", "activities" } },
    .{ .type_name = "IssueHistory", .is_input = false, .fields = &.{ "id", "createdAt", "actor", "fromState", "toState", "fromAssignee", "toAssignee", "fromPriority", "toPriority", "fromTitle", "toTitle" } },
    // Input types (explicitly verifying we do NOT depend on deprecated input fields like ProjectCreateInput.state or IssueCreateInput.boardOrder!)
    .{ .type_name = "IssueCreateInput", .is_input = true, .fields = &.{ "teamId", "title", "description", "priority", "estimate", "stateId", "projectId", "labelIds", "dueDate", "parentId" } },
    .{ .type_name = "IssueUpdateInput", .is_input = true, .fields = &.{ "title", "description", "priority", "estimate", "stateId", "assigneeId", "projectId", "cycleId", "dueDate" } },
    .{ .type_name = "ProjectCreateInput", .is_input = true, .fields = &.{ "name", "teamIds", "description", "content", "statusId", "startDate", "targetDate" } },
    .{ .type_name = "ProjectUpdateInput", .is_input = true, .fields = &.{ "name", "description", "content", "statusId", "startDate", "targetDate" } },
    .{ .type_name = "ProjectUpdateCreateInput", .is_input = true, .fields = &.{ "projectId", "body", "health" } },
    .{ .type_name = "ProjectUpdateUpdateInput", .is_input = true, .fields = &.{ "body", "health" } },
    .{ .type_name = "InitiativeCreateInput", .is_input = true, .fields = &.{ "name", "description", "content", "status", "targetDate", "ownerId", "color", "icon" } },
    .{ .type_name = "InitiativeUpdateInput", .is_input = true, .fields = &.{ "name", "description", "content", "status", "targetDate", "ownerId" } },
    .{ .type_name = "InitiativeToProjectCreateInput", .is_input = true, .fields = &.{ "initiativeId", "projectId" } },
    .{ .type_name = "InitiativeUpdateCreateInput", .is_input = true, .fields = &.{ "initiativeId", "body", "health" } },
    .{ .type_name = "InitiativeUpdateUpdateInput", .is_input = true, .fields = &.{ "body", "health" } },
    .{ .type_name = "DocumentCreateInput", .is_input = true, .fields = &.{ "title", "content", "projectId", "issueId" } },
    .{ .type_name = "DocumentUpdateInput", .is_input = true, .fields = &.{ "title", "content" } },
    .{ .type_name = "ProjectMilestoneCreateInput", .is_input = true, .fields = &.{ "projectId", "name", "description", "targetDate" } },
    .{ .type_name = "ProjectMilestoneUpdateInput", .is_input = true, .fields = &.{ "name", "description", "targetDate" } },
    .{ .type_name = "CycleUpdateInput", .is_input = true, .fields = &.{ "name", "description", "startsAt", "endsAt" } },
    .{ .type_name = "IssueLabelCreateInput", .is_input = true, .fields = &.{ "name", "teamId", "color", "description" } },
    .{ .type_name = "IssueLabelUpdateInput", .is_input = true, .fields = &.{ "name", "color", "description" } },
    .{ .type_name = "CommentCreateInput", .is_input = true, .fields = &.{ "issueId", "body", "parentId" } },
    .{ .type_name = "CommentUpdateInput", .is_input = true, .fields = &.{"body"} },
    .{ .type_name = "AttachmentUpdateInput", .is_input = true, .fields = &.{ "title", "subtitle" } },
    .{ .type_name = "CustomViewCreateInput", .is_input = true, .fields = &.{ "name", "description", "teamId", "shared", "filterData" } },
    .{ .type_name = "CustomViewUpdateInput", .is_input = true, .fields = &.{ "name", "description", "shared", "filterData" } },
    .{ .type_name = "IssueRelationCreateInput", .is_input = true, .fields = &.{ "issueId", "relatedIssueId", "type" } },
    .{ .type_name = "IssueRelationUpdateInput", .is_input = true, .fields = &.{"type"} },
};

const FieldStatus = struct {
    deprecated: bool = false,
    reason: ?[]const u8 = null,
};

const TypeMap = std.StringHashMapUnmanaged(std.StringHashMapUnmanaged(FieldStatus));

pub fn main(init: std.process.Init) !void {
    const gpa = init.gpa;
    const io = init.io;
    const base_env = init.environ_map;
    const args = try init.minimal.args.toSlice(init.arena.allocator());

    var arena_impl = std.heap.ArenaAllocator.init(gpa);
    defer arena_impl.deinit();
    const arena = arena_impl.allocator();

    var sdl_path: ?[]const u8 = null;
    var fetch_sdl = false;
    var i: usize = 1;
    while (i < args.len) : (i += 1) {
        if (std.mem.eql(u8, args[i], "--sdl") and i + 1 < args.len) {
            i += 1;
            sdl_path = args[i];
        } else if (std.mem.eql(u8, args[i], "--fetch-sdl")) {
            fetch_sdl = true;
        }
    }

    var type_map: TypeMap = .{};
    var mode_name: []const u8 = "live_introspection";
    var total_queries: usize = 0;
    var total_mutations: usize = 0;

    if (sdl_path != null or fetch_sdl) {
        mode_name = if (fetch_sdl) "upstream_linear_sdk_sdl" else "local_sdl";
        const sdl_text: []const u8 = if (sdl_path) |p|
            try std.Io.Dir.cwd().readFileAlloc(io, p, arena, .limited(32 * 1024 * 1024))
        else
            try fetchHttpGet(gpa, arena, io, LINEAR_SDK_SDL_URL);
        try parseSdlIntoMap(arena, sdl_text, &type_map);
    } else {
        const dotenv = loadDotEnvLocal(arena, io);
        const tok = base_env.get("LEBOP_SANDBOX_TOKEN") orelse
            dotenv.get("LEBOP_SANDBOX_TOKEN") orelse
            base_env.get("LINEAR_API_KEY") orelse
            dotenv.get("LINEAR_API_KEY") orelse {
            std.debug.print("Missing LEBOP_SANDBOX_TOKEN / LINEAR_API_KEY (or pass --sdl <path> / --fetch-sdl)\n", .{});
            std.process.exit(1);
        };
        try fetchLiveIntrospection(gpa, arena, io, tok, &type_map);
    }

    if (type_map.get("Query")) |qm| total_queries = qm.count();
    if (type_map.get("Mutation")) |mm| total_mutations = mm.count();

    var failures: std.ArrayList([]const u8) = .empty;
    var checked_fields: usize = 0;

    // 1. Validate all root queries
    const qm_opt = type_map.get("Query");
    for (USED_QUERIES) |qname| {
        checked_fields += 1;
        if (qm_opt == null or qm_opt.?.get(qname) == null) {
            try failures.append(arena, try std.fmt.allocPrint(arena, "MISSING Query.{s}", .{qname}));
        } else {
            const st = qm_opt.?.get(qname).?;
            if (st.deprecated) {
                try failures.append(arena, try std.fmt.allocPrint(arena, "DEPRECATED Query.{s}: {s}", .{ qname, st.reason orelse "no reason" }));
            }
        }
    }

    // 2. Validate all root mutations
    const mm_opt = type_map.get("Mutation");
    for (USED_MUTATIONS) |mname| {
        checked_fields += 1;
        if (mm_opt == null or mm_opt.?.get(mname) == null) {
            try failures.append(arena, try std.fmt.allocPrint(arena, "MISSING Mutation.{s}", .{mname}));
        } else {
            const st = mm_opt.?.get(mname).?;
            if (st.deprecated) {
                try failures.append(arena, try std.fmt.allocPrint(arena, "DEPRECATED Mutation.{s}: {s}", .{ mname, st.reason orelse "no reason" }));
            }
        }
    }

    // 3. Validate all object & input type field contracts
    for (TYPE_CONTRACTS) |tc| {
        const fmap_opt = type_map.get(tc.type_name);
        if (fmap_opt == null) {
            try failures.append(arena, try std.fmt.allocPrint(arena, "MISSING type {s}", .{tc.type_name}));
            continue;
        }
        const fmap = fmap_opt.?;
        for (tc.fields) |fname| {
            checked_fields += 1;
            const fst = fmap.get(fname) orelse {
                try failures.append(arena, try std.fmt.allocPrint(arena, "MISSING {s}.{s}", .{ tc.type_name, fname }));
                continue;
            };
            if (fst.deprecated) {
                try failures.append(arena, try std.fmt.allocPrint(arena, "DEPRECATED {s}.{s}: {s}", .{ tc.type_name, fname, fst.reason orelse "no reason" }));
            }
        }
    }

    // 4. Upstream radar: highlight notable non-deprecated Linear roots not yet wrapped as first-class ops
    var radar: std.ArrayList([]const u8) = .empty;
    if (qm_opt) |qm| {
        var qit = qm.iterator();
        while (qit.next()) |e| {
            const k = e.key_ptr.*;
            if (e.value_ptr.deprecated) continue;
            if (!inSlice(&USED_QUERIES, k) and (std.mem.startsWith(u8, k, "agent") or std.mem.startsWith(u8, k, "customer") or std.mem.startsWith(u8, k, "projectStatus") or std.mem.startsWith(u8, k, "release"))) {
                try radar.append(arena, try std.fmt.allocPrint(arena, "Query.{s}", .{k}));
            }
        }
    }

    var out: std.Io.Writer.Allocating = .init(arena);
    var jw: std.json.Stringify = .{ .writer = &out.writer, .options = .{ .whitespace = .indent_2 } };
    try jw.beginObject();
    try jw.objectField("ok");
    try jw.write(failures.items.len == 0);
    try jw.objectField("mode");
    try jw.write(mode_name);
    try jw.objectField("checked_roots_and_fields");
    try jw.write(checked_fields);
    try jw.objectField("checked_types");
    try jw.write(TYPE_CONTRACTS.len + 2);
    try jw.objectField("upstream_query_roots");
    try jw.write(total_queries);
    try jw.objectField("upstream_mutation_roots");
    try jw.write(total_mutations);
    try jw.objectField("failures");
    try jw.beginArray();
    for (failures.items) |f| try jw.write(f);
    try jw.endArray();
    try jw.objectField("upstream_radar_sample");
    try jw.beginArray();
    for (radar.items[0..@min(radar.items.len, 25)]) |r| try jw.write(r);
    try jw.endArray();
    try jw.endObject();

    var out_buf: [4096]u8 = undefined;
    var stdout_w = std.Io.File.stdout().writerStreaming(io, &out_buf);
    try stdout_w.interface.writeAll(out.written());
    try stdout_w.interface.writeByte('\n');
    try stdout_w.interface.flush();

    if (failures.items.len > 0) std.process.exit(1);
}

fn fetchLiveIntrospection(
    gpa: std.mem.Allocator,
    arena: std.mem.Allocator,
    io: std.Io,
    token: []const u8,
    type_map: *TypeMap,
) !void {
    // Build one batched introspection query covering Query, Mutation, and every contract type!
    var qb: std.Io.Writer.Allocating = .init(arena);
    try qb.writer.writeAll("query LebopSchemaCheck {\n");
    try qb.writer.writeAll("  t_Query: __type(name: \"Query\") { fields(includeDeprecated: true) { name isDeprecated deprecationReason } }\n");
    try qb.writer.writeAll("  t_Mutation: __type(name: \"Mutation\") { fields(includeDeprecated: true) { name isDeprecated deprecationReason } }\n");
    for (TYPE_CONTRACTS) |tc| {
        const attr = if (tc.is_input) "inputFields" else "fields";
        try qb.writer.print("  t_{s}: __type(name: \"{s}\") {{ {s}(includeDeprecated: true) {{ name isDeprecated deprecationReason }} }}\n", .{ tc.type_name, tc.type_name, attr });
    }
    try qb.writer.writeAll("}\n");

    var req_out: std.Io.Writer.Allocating = .init(arena);
    var rw: std.json.Stringify = .{ .writer = &req_out.writer };
    try rw.beginObject();
    try rw.objectField("op");
    try rw.write("raw.graphql");
    try rw.objectField("surface");
    try rw.write("cli");
    try rw.objectField("api_url");
    try rw.write(core.version.DEFAULT_LINEAR_API_URL);
    try rw.objectField("token");
    try rw.write(token);
    try rw.objectField("arguments");
    try rw.beginObject();
    try rw.objectField("query");
    try rw.write(qb.written());
    try rw.endObject();
    try rw.endObject();

    var drv = native.http.NativeDriver.init(gpa, io);
    defer drv.deinit();
    const res = try drv.runSession(req_out.written());
    defer gpa.free(res.payload_json);
    if (res.is_error) {
        std.debug.print("Linear live introspection failed: {s}\n", .{res.payload_json});
        return error.IntrospectionFailed;
    }

    const parsed = try std.json.parseFromSliceLeaky(std.json.Value, arena, res.payload_json, .{});
    if (parsed != .object) return error.InvalidIntrospection;
    const data_v = parsed.object.get("data") orelse return error.InvalidIntrospection;
    if (data_v != .object) return error.InvalidIntrospection;

    var it = data_v.object.iterator();
    while (it.next()) |e| {
        const alias = e.key_ptr.*;
        if (!std.mem.startsWith(u8, alias, "t_")) continue;
        const type_name = alias[2..];
        if (e.value_ptr.* != .object) continue;
        const arr_v = e.value_ptr.object.get("fields") orelse e.value_ptr.object.get("inputFields") orelse continue;
        if (arr_v != .array) continue;
        var fmap: std.StringHashMapUnmanaged(FieldStatus) = .{};
        for (arr_v.array.items) |f| {
            if (f != .object) continue;
            const fn_v = f.object.get("name") orelse continue;
            if (fn_v != .string) continue;
            const dep = if (f.object.get("isDeprecated")) |dv| (dv == .bool and dv.bool) else false;
            const reason: ?[]const u8 = if (f.object.get("deprecationReason")) |rv| (if (rv == .string) rv.string else null) else null;
            try fmap.put(arena, fn_v.string, .{ .deprecated = dep, .reason = reason });
        }
        try type_map.put(arena, type_name, fmap);
    }
}

/// Lightweight zero-dep GraphQL SDL parser extracting `type X { ... }` and `input X { ... }`
/// fields and `@deprecated(reason: "...")` directives from Linear's `schema.graphql`.
fn parseSdlIntoMap(arena: std.mem.Allocator, sdl: []const u8, type_map: *TypeMap) !void {
    var lines = std.mem.splitScalar(u8, sdl, '\n');
    var in_block_desc = false;
    var cur_type: ?[]const u8 = null;
    var cur_map: std.StringHashMapUnmanaged(FieldStatus) = .{};
    var brace_depth: usize = 0;

    while (lines.next()) |raw_line| {
        const line = std.mem.trim(u8, raw_line, " \t\r");
        if (line.len == 0 or line[0] == '#') continue;

        // Track triple-quoted GraphQL descriptions `"""..."""`
        var triple_count: usize = 0;
        var search_idx: usize = 0;
        while (std.mem.find(u8, line[search_idx..], "\"\"\"")) |pos| {
            triple_count += 1;
            search_idx += pos + 3;
        }
        if (triple_count > 0) {
            if (triple_count % 2 == 1) in_block_desc = !in_block_desc;
            continue;
        }
        if (in_block_desc) continue;

        if (cur_type == null) {
            const is_type = std.mem.startsWith(u8, line, "type ") or std.mem.startsWith(u8, line, "input ") or std.mem.startsWith(u8, line, "interface ");
            if (is_type and std.mem.findScalar(u8, line, '{') != null) {
                var tok_it = std.mem.tokenizeAny(u8, line, " \t{");
                _ = tok_it.next(); // keyword
                if (tok_it.next()) |tname| {
                    cur_type = try arena.dupe(u8, tname);
                    cur_map = .{};
                    brace_depth = 1;
                }
            }
            continue;
        }

        // Inside type/input block
        if (line[0] == '}') {
            if (brace_depth <= 1) {
                try type_map.put(arena, cur_type.?, cur_map);
                cur_type = null;
                brace_depth = 0;
            } else {
                brace_depth -= 1;
            }
            continue;
        }
        if (brace_depth == 1 and std.ascii.isAlphabetic(line[0])) {
            var end_idx: usize = 0;
            while (end_idx < line.len and (std.ascii.isAlphanumeric(line[end_idx]) or line[end_idx] == '_')) : (end_idx += 1) {}
            if (end_idx > 0 and end_idx < line.len and (line[end_idx] == ':' or line[end_idx] == '(')) {
                const fname = try arena.dupe(u8, line[0..end_idx]);
                const dep = std.mem.find(u8, line, "@deprecated") != null;
                var reason: ?[]const u8 = null;
                if (dep) {
                    if (std.mem.find(u8, line, "reason:")) |rp| {
                        if (std.mem.findScalar(u8, line[rp..], '"')) |q1| {
                            const start = rp + q1 + 1;
                            if (std.mem.findScalar(u8, line[start..], '"')) |q2| {
                                reason = try arena.dupe(u8, line[start .. start + q2]);
                            }
                        }
                    }
                }
                try cur_map.put(arena, fname, .{ .deprecated = dep, .reason = reason });
            }
        }
        for (line) |ch| {
            if (ch == '{') brace_depth += 1 else if (ch == '}' and brace_depth > 0) brace_depth -= 1;
        }
    }
}

fn fetchHttpGet(gpa: std.mem.Allocator, arena: std.mem.Allocator, io: std.Io, url: []const u8) ![]u8 {
    var client: std.http.Client = .{ .allocator = gpa, .io = io };
    defer client.deinit();
    var body_out: std.Io.Writer.Allocating = .init(arena);
    const res = try client.fetch(.{
        .location = .{ .url = url },
        .method = .GET,
        .response_writer = &body_out.writer,
    });
    if (@backingInt(res.status) >= 400) return error.SdlFetchFailed;
    return body_out.toOwnedSlice();
}

fn inSlice(haystack: []const []const u8, needle: []const u8) bool {
    for (haystack) |h| {
        if (std.mem.eql(u8, h, needle)) return true;
    }
    return false;
}

fn loadDotEnvLocal(arena: std.mem.Allocator, io: std.Io) std.StringHashMapUnmanaged([]const u8) {
    var map: std.StringHashMapUnmanaged([]const u8) = .{};
    const raw = std.Io.Dir.cwd().readFileAlloc(io, ".env.local", arena, .limited(256 * 1024)) catch return map;
    var lines = std.mem.splitScalar(u8, raw, '\n');
    while (lines.next()) |raw_line| {
        const line = std.mem.trim(u8, raw_line, " \t\r");
        if (line.len == 0 or line[0] == '#') continue;
        const eq = std.mem.findScalar(u8, line, '=') orelse continue;
        if (eq == 0) continue;
        const k = std.mem.trim(u8, line[0..eq], " \t");
        var v = std.mem.trim(u8, line[eq + 1 ..], " \t");
        if (v.len >= 2 and ((v[0] == '"' and v[v.len - 1] == '"') or (v[0] == '\'' and v[v.len - 1] == '\''))) {
            v = v[1 .. v.len - 1];
        }
        map.put(arena, k, v) catch {};
    }
    return map;
}
