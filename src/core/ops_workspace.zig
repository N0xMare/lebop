const std = @import("std");
const version = @import("version.zig");
const errors = @import("errors.zig");
const graphql = @import("graphql.zig");
const rate_limit = @import("rate_limit.zig");
const plan_mod = @import("plan.zig");

/// Normalize workspace paths (`""`, `"."`, `"linear://"`, bare `"TEAM-12"` -> `"/issues/TEAM-12"`).
pub fn normalizeWorkspacePath(arena: std.mem.Allocator, raw_opt: ?[]const u8) ![]const u8 {
    const raw = std.mem.trim(u8, raw_opt orelse "/", " \t\r\n");
    if (raw.len == 0 or std.mem.eql(u8, raw, ".") or std.mem.eql(u8, raw, "linear:") or std.mem.eql(u8, raw, "linear://")) {
        return "/";
    }
    var s = raw;
    if (std.mem.startsWith(u8, s, "linear://workspace/current")) {
        s = s["linear://workspace/current".len..];
    } else if (std.mem.startsWith(u8, s, "linear://")) {
        s = s["linear://".len..];
    } else if (std.mem.startsWith(u8, s, "linear:")) {
        s = s["linear:".len..];
    }
    if (s.len == 0) return "/";
    if (s[0] != '/') {
        if (graphql.isSafeIssueIdentifier(s)) {
            const upper = try toUpperAlloc(arena, s);
            return std.fmt.allocPrint(arena, "/issues/{s}", .{upper});
        }
        return std.fmt.allocPrint(arena, "/{s}", .{s});
    }
    const trimmed = std.mem.trimEnd(u8, s, "/");
    return if (trimmed.len == 0) "/" else trimmed;
}

pub const ExploreTarget = enum {
    root,
    teams,
    projects,
    issues,
    initiatives,
    documents,
    cycles,
};

pub fn classifyExplorePath(norm_path: []const u8) ExploreTarget {
    if (std.mem.eql(u8, norm_path, "/")) return .root;
    if (std.mem.startsWith(u8, norm_path, "/teams")) return .teams;
    if (std.mem.startsWith(u8, norm_path, "/projects")) return .projects;
    if (std.mem.startsWith(u8, norm_path, "/initiatives")) return .initiatives;
    if (std.mem.startsWith(u8, norm_path, "/documents")) return .documents;
    if (std.mem.startsWith(u8, norm_path, "/cycles")) return .cycles;
    return .issues;
}

pub fn buildExploreRootEnvelope(arena: std.mem.Allocator, is_mcp: bool) ![]const u8 {
    var out: std.Io.Writer.Allocating = .init(arena);
    var jw: std.json.Stringify = .{ .writer = &out.writer };
    try jw.beginObject();
    try jw.objectField("schema_version");
    try jw.write(version.SCHEMA_VERSION);
    try jw.objectField("path");
    try jw.write("/");
    try jw.objectField("count");
    try jw.write(@as(usize, 6));
    try jw.objectField("items");
    try jw.beginArray();
    const roots = [_]struct { k: []const u8, p: []const u8 }{
        .{ .k = "collection", .p = "/teams" },
        .{ .k = "collection", .p = "/projects" },
        .{ .k = "collection", .p = "/issues" },
        .{ .k = "collection", .p = "/initiatives" },
        .{ .k = "collection", .p = "/documents" },
        .{ .k = "collection", .p = "/cycles" },
    };
    for (roots) |r| {
        try jw.beginObject();
        try jw.objectField("kind");
        try jw.write(r.k);
        try jw.objectField("path");
        try jw.write(r.p);
        try jw.objectField("fetchable");
        try jw.write(false);
        try jw.endObject();
    }
    try jw.endArray();
    try jw.objectField("has_more");
    try jw.write(false);
    try jw.objectField("next_cursor");
    try jw.write(null);
    try jw.objectField("truncated");
    try jw.write(false);
    try jw.objectField("next");
    try jw.beginArray();
    if (is_mcp) {
        try jw.write("explore_linear_workspace path=/projects");
        try jw.write("explore_linear_workspace path=/issues");
    } else {
        try jw.write("workspace explore /projects");
        try jw.write("workspace explore /issues");
    }
    try jw.endArray();
    try jw.endObject();
    return out.written();
}

pub fn buildExploreQuery(
    arena: std.mem.Allocator,
    target: ExploreTarget,
    team_opt: ?[]const u8,
    query_opt: ?[]const u8,
    limit: i64,
    cursor_opt: ?[]const u8,
) !struct { query: []const u8, vars_json: []const u8 } {
    var vo: std.Io.Writer.Allocating = .init(arena);
    var vw: std.json.Stringify = .{ .writer = &vo.writer };
    try vw.beginObject();
    try vw.objectField("first");
    try vw.write(@max(@as(i64, 1), @min(limit, 250)));
    if (cursor_opt) |c| {
        try vw.objectField("after");
        try vw.write(c);
    }

    switch (target) {
        .teams => {
            try vw.endObject();
            return .{
                .query = "query ExploreTeams($first: Int!, $after: String) { teams(first: $first, after: $after) { nodes { id key name description } pageInfo { hasNextPage endCursor } } }",
                .vars_json = vo.written(),
            };
        },
        .projects => {
            try vw.objectField("filter");
            try vw.beginObject();
            if (query_opt) |q| {
                try vw.objectField("searchableContent");
                try vw.beginObject();
                try vw.objectField("contains");
                try vw.write(q);
                try vw.endObject();
            }
            if (team_opt) |t| {
                try vw.objectField("accessibleTeams");
                try vw.beginObject();
                try vw.objectField("some");
                try vw.beginObject();
                try vw.objectField("key");
                try vw.beginObject();
                try vw.objectField("eq");
                try vw.write(try toUpperAlloc(arena, t));
                try vw.endObject();
                try vw.endObject();
                try vw.endObject();
            }
            try vw.endObject();
            try vw.endObject();
            return .{
                .query = "query ExploreProjects($filter: ProjectFilter, $first: Int!, $after: String) { projects(filter: $filter, first: $first, after: $after) { nodes { id name status { id name type } url updatedAt } pageInfo { hasNextPage endCursor } } }",
                .vars_json = vo.written(),
            };
        },
        .initiatives => {
            try vw.endObject();
            return .{
                .query = "query ExploreInitiatives($first: Int!, $after: String) { initiatives(first: $first, after: $after) { nodes { id name status url updatedAt } pageInfo { hasNextPage endCursor } } }",
                .vars_json = vo.written(),
            };
        },
        .documents => {
            try vw.endObject();
            return .{
                .query = "query ExploreDocuments($first: Int!, $after: String) { documents(first: $first, after: $after) { nodes { id title url updatedAt } pageInfo { hasNextPage endCursor } } }",
                .vars_json = vo.written(),
            };
        },
        .cycles => {
            try vw.endObject();
            return .{
                .query = "query ExploreCycles($first: Int!, $after: String) { cycles(first: $first, after: $after) { nodes { id number name startsAt endsAt team { key } } pageInfo { hasNextPage endCursor } } }",
                .vars_json = vo.written(),
            };
        },
        .issues, .root => {
            try vw.objectField("filter");
            try vw.beginObject();
            if (team_opt) |t| {
                try vw.objectField("team");
                try vw.beginObject();
                try vw.objectField("key");
                try vw.beginObject();
                try vw.objectField("eq");
                try vw.write(try toUpperAlloc(arena, t));
                try vw.endObject();
                try vw.endObject();
            }
            if (query_opt) |q| {
                try vw.objectField("searchableContent");
                try vw.beginObject();
                try vw.objectField("contains");
                try vw.write(q);
                try vw.endObject();
            }
            try vw.endObject();
            try vw.endObject();
            return .{
                .query = "query ExploreIssues($filter: IssueFilter, $first: Int!, $after: String) { issues(filter: $filter, first: $first, after: $after) { nodes { id identifier title url updatedAt state { name } } pageInfo { hasNextPage endCursor } } }",
                .vars_json = vo.written(),
            };
        },
    }
}

pub fn formatExploreResponse(
    arena: std.mem.Allocator,
    norm_path: []const u8,
    target: ExploreTarget,
    body: []const u8,
    team_opt: ?[]const u8,
    query_opt: ?[]const u8,
    limit: i64,
    telemetry: rate_limit.RateLimitTelemetry,
    workspace: ?[]const u8,
) ![]const u8 {
    const parsed = try std.json.parseFromSliceLeaky(std.json.Value, arena, body, .{});
    const field_name = switch (target) {
        .teams => "teams",
        .projects => "projects",
        .initiatives => "initiatives",
        .documents => "documents",
        .cycles => "cycles",
        .issues, .root => "issues",
    };
    const conn = getNested(parsed, &.{ "data", field_name });
    const nodes = if (conn) |c| getNestedArray(c, &.{"nodes"}) orelse &.{} else &.{};
    const has_more = if (conn) |c| getNestedBool(c, &.{ "pageInfo", "hasNextPage" }) orelse false else false;
    const end_cursor = if (conn) |c| getNestedStr(c, &.{ "pageInfo", "endCursor" }) else null;

    var out: std.Io.Writer.Allocating = .init(arena);
    var jw: std.json.Stringify = .{ .writer = &out.writer };
    try jw.beginObject();
    try jw.objectField("schema_version");
    try jw.write(version.SCHEMA_VERSION);
    try jw.objectField("path");
    try jw.write(norm_path);
    try jw.objectField("query");
    if (query_opt) |q| try jw.write(q) else try jw.write(null);
    try jw.objectField("team");
    if (team_opt) |t| try jw.write(t) else try jw.write(null);
    try jw.objectField("count");
    try jw.write(nodes.len);
    try jw.objectField("items");
    try jw.beginArray();
    for (nodes) |n| {
        if (n != .object) continue;
        const o = n.object;
        try jw.beginObject();
        switch (target) {
            .teams => {
                const key = getStr(o, "key") orelse "";
                try jw.objectField("kind");
                try jw.write("team");
                try jw.objectField("path");
                try jw.write(try std.fmt.allocPrint(arena, "/teams/{s}", .{key}));
                try jw.objectField("fetchable");
                try jw.write(false);
                try jw.objectField("key");
                try jw.write(key);
                try jw.objectField("name");
                try jw.write(getStr(o, "name") orelse "");
            },
            .projects => {
                const id = getStr(o, "id") orelse "";
                try jw.objectField("kind");
                try jw.write("project");
                try jw.objectField("path");
                try jw.write(try std.fmt.allocPrint(arena, "/projects/{s}", .{id}));
                try jw.objectField("fetchable");
                try jw.write(true);
                try jw.objectField("id");
                try jw.write(id);
                try jw.objectField("name");
                try jw.write(getStr(o, "name") orelse "");
                try jw.objectField("state");
                try jw.write(getNestedStr(n, &.{ "status", "name" }) orelse getStr(o, "state") orelse "");
            },
            .initiatives => {
                const id = getStr(o, "id") orelse "";
                try jw.objectField("kind");
                try jw.write("initiative");
                try jw.objectField("path");
                try jw.write(try std.fmt.allocPrint(arena, "/initiatives/{s}", .{id}));
                try jw.objectField("fetchable");
                try jw.write(true);
                try jw.objectField("id");
                try jw.write(id);
                try jw.objectField("name");
                try jw.write(getStr(o, "name") orelse "");
            },
            .documents => {
                const id = getStr(o, "id") orelse "";
                try jw.objectField("kind");
                try jw.write("document");
                try jw.objectField("path");
                try jw.write(try std.fmt.allocPrint(arena, "/documents/{s}", .{id}));
                try jw.objectField("fetchable");
                try jw.write(true);
                try jw.objectField("id");
                try jw.write(id);
                try jw.objectField("title");
                try jw.write(getStr(o, "title") orelse "");
            },
            .cycles => {
                const id = getStr(o, "id") orelse "";
                try jw.objectField("kind");
                try jw.write("cycle");
                try jw.objectField("path");
                try jw.write(try std.fmt.allocPrint(arena, "/cycles/{s}", .{id}));
                try jw.objectField("fetchable");
                try jw.write(true);
                try jw.objectField("id");
                try jw.write(id);
                try jw.objectField("name");
                try jw.write(getStr(o, "name") orelse "");
            },
            .issues, .root => {
                const ident = getStr(o, "identifier") orelse "";
                try jw.objectField("kind");
                try jw.write("issue");
                try jw.objectField("path");
                try jw.write(try std.fmt.allocPrint(arena, "/issues/{s}", .{ident}));
                try jw.objectField("fetchable");
                try jw.write(true);
                try jw.objectField("identifier");
                try jw.write(ident);
                try jw.objectField("title");
                try jw.write(getStr(o, "title") orelse "");
                try jw.objectField("state");
                try jw.write(getNestedStr(n, &.{ "state", "name" }) orelse "");
            },
        }
        try jw.endObject();
    }
    try jw.endArray();
    try jw.objectField("has_more");
    try jw.write(has_more);
    try jw.objectField("next_cursor");
    if (has_more and end_cursor != null) try jw.write(end_cursor.?) else try jw.write(null);
    try jw.objectField("page");
    try jw.beginObject();
    try jw.objectField("has_more");
    try jw.write(has_more);
    try jw.objectField("limit");
    try jw.write(limit);
    try jw.endObject();
    try jw.objectField("truncated");
    try jw.write(has_more);
    try telemetry.writeMetaJson(workspace, &jw);
    try jw.endObject();
    return out.written();
}

/// Expand identifier ranges like `TEAM-10..TEAM-13` into individual identifiers.
pub fn expandIdentifierRanges(arena: std.mem.Allocator, raw_ids: []const []const u8) ![]const []const u8 {
    var out: std.ArrayList([]const u8) = .empty;
    for (raw_ids) |raw| {
        if (std.mem.find(u8, raw, "..")) |dots| {
            const left = std.mem.trim(u8, raw[0..dots], " \t");
            const right = std.mem.trim(u8, raw[dots + 2 ..], " \t");
            const ld = std.mem.findScalar(u8, left, '-');
            const rd = std.mem.findScalar(u8, right, '-');
            if (ld != null and rd != null) {
                const lprefix = try toUpperAlloc(arena, left[0..ld.?]);
                const rprefix = try toUpperAlloc(arena, right[0..rd.?]);
                if (std.mem.eql(u8, lprefix, rprefix)) {
                    const start_n = std.fmt.parseInt(u32, left[ld.? + 1 ..], 10) catch null;
                    const end_n = std.fmt.parseInt(u32, right[rd.? + 1 ..], 10) catch null;
                    if (start_n != null and end_n != null and end_n.? >= start_n.? and (end_n.? - start_n.?) <= 200) {
                        var cur = start_n.?;
                        while (cur <= end_n.?) : (cur += 1) {
                            try out.append(arena, try std.fmt.allocPrint(arena, "{s}-{d}", .{ lprefix, cur }));
                        }
                        continue;
                    }
                }
            }
        }
        const trimmed = std.mem.trim(u8, raw, " \t");
        if (trimmed.len > 0) {
            try out.append(arena, if (graphql.isUuid(trimmed)) trimmed else try toUpperAlloc(arena, trimmed));
        }
    }
    return out.toOwnedSlice(arena);
}

/// Format `plan.validate` envelope JSON from `PlanValidation`.
pub fn formatPlanValidationJson(arena: std.mem.Allocator, v: plan_mod.PlanValidation) ![]const u8 {
    var out: std.Io.Writer.Allocating = .init(arena);
    var jw: std.json.Stringify = .{ .writer = &out.writer };
    try jw.beginObject();
    try jw.objectField("schema_version");
    try jw.write(version.SCHEMA_VERSION);
    try jw.objectField("valid");
    try jw.write(v.valid);
    try jw.objectField("project_name");
    if (v.project_name) |n| try jw.write(n) else try jw.write(null);
    try jw.objectField("team");
    if (v.team) |t| try jw.write(t) else try jw.write(null);
    try jw.objectField("issue_count");
    try jw.write(v.issues.len);
    try jw.objectField("lint_warnings");
    try jw.write(v.lint_warnings);
    try jw.objectField("topo_order");
    try jw.beginArray();
    for (v.topo_order) |s| try jw.write(s);
    try jw.endArray();
    try jw.objectField("errors");
    try jw.beginArray();
    for (v.errors) |e| try jw.write(e);
    try jw.endArray();
    try jw.endObject();
    return out.written();
}

fn toUpperAlloc(arena: std.mem.Allocator, s: []const u8) ![]u8 {
    const out = try arena.alloc(u8, s.len);
    for (s, 0..) |ch, i| out[i] = std.ascii.toUpper(ch);
    return out;
}

fn getStr(obj: std.json.ObjectMap, key: []const u8) ?[]const u8 {
    const v = obj.get(key) orelse return null;
    return if (v == .string) v.string else null;
}

fn getNested(root: std.json.Value, path: []const []const u8) ?std.json.Value {
    var cur = root;
    for (path) |seg| {
        if (cur != .object) return null;
        cur = cur.object.get(seg) orelse return null;
    }
    return cur;
}

fn getNestedStr(root: std.json.Value, path: []const []const u8) ?[]const u8 {
    const v = getNested(root, path) orelse return null;
    return if (v == .string) v.string else null;
}

fn getNestedBool(root: std.json.Value, path: []const []const u8) ?bool {
    const v = getNested(root, path) orelse return null;
    return if (v == .bool) v.bool else null;
}

fn getNestedArray(root: std.json.Value, path: []const []const u8) ?[]const std.json.Value {
    const v = getNested(root, path) orelse return null;
    return if (v == .array) v.array.items else null;
}

test "expandIdentifierRanges expands TEAM-1..TEAM-3 cleanly" {
    var arena_impl = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_impl.deinit();
    const arena = arena_impl.allocator();
    const expanded = try expandIdentifierRanges(arena, &.{ "leb-1..leb-3", "LEB-9" });
    try std.testing.expectEqual(@as(usize, 4), expanded.len);
    try std.testing.expectEqualStrings("LEB-1", expanded[0]);
    try std.testing.expectEqualStrings("LEB-3", expanded[2]);
    try std.testing.expectEqualStrings("LEB-9", expanded[3]);
}
