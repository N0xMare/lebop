const std = @import("std");
const graphql = @import("graphql.zig");
const rate_limit = @import("rate_limit.zig");
const plan_mod = @import("plan.zig");
const ports = @import("ports.zig");
const json_util = @import("json_util.zig");

pub const MAX_EXPANDED_IDS: usize = ports.MAX_BATCH_SIZE;
pub const ExpandError = std.mem.Allocator.Error || error{TooManyIdentifiers};

const g = graphql.minifyGql;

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
            const norm = if (graphql.isUuid(s)) s else try json_util.toUpper(arena, s);
            return json_util.concatSlices(arena, &.{ "/issues/", norm });
        }
        return json_util.concatSlices(arena, &.{ "/", s });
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

pub noinline fn buildExploreRootEnvelope(arena: std.mem.Allocator, is_mcp: bool) ![]const u8 {
    var out: std.Io.Writer.Allocating = .init(arena);
    var jw: std.json.Stringify = .{ .writer = &out.writer };
    var ow = json_util.ObjWriter.init(&jw);
    try json_util.EnvelopeBuilder.begin(&jw, true);
    try ow.kvStr("path", "/");
    try ow.kvUsize("count", 6);
    try jw.objectField("items");
    try jw.beginArray();
    const roots = [_][]const u8{ "/teams", "/projects", "/issues", "/initiatives", "/documents", "/cycles" };
    for (roots) |p| {
        try jw.beginObject();
        try ow.kvStr("kind", "collection");
        try ow.kvStr("path", p);
        try ow.kvBool("fetchable", false);
        try jw.endObject();
    }
    try jw.endArray();
    try ow.kvBool("has_more", false);
    try ow.kvNullStr("next_cursor", null);
    try ow.kvBool("truncated", false);
    try ow.kvStrArr("next", if (is_mcp)
        &.{ "explore_linear_workspace path=/projects", "explore_linear_workspace path=/issues" }
    else
        &.{ "workspace explore /projects", "workspace explore /issues" });
    try json_util.EnvelopeBuilder.end(&jw);
    return out.written();
}

const EXPLORE_TEAMS_Q = g("query ExploreTeams($first: Int!, $after: String) { teams(first: $first, after: $after) { nodes { id key name description } pageInfo { hasNextPage endCursor } } }");
const EXPLORE_PROJECTS_Q = g("query ExploreProjects($filter: ProjectFilter, $first: Int!, $after: String) { projects(filter: $filter, first: $first, after: $after) { nodes { id name status { id name type } url updatedAt } pageInfo { hasNextPage endCursor } } }");
const EXPLORE_INITIATIVES_Q = g("query ExploreInitiatives($first: Int!, $after: String) { initiatives(first: $first, after: $after) { nodes { id name status url updatedAt } pageInfo { hasNextPage endCursor } } }");
const EXPLORE_DOCUMENTS_Q = g("query ExploreDocuments($first: Int!, $after: String) { documents(first: $first, after: $after) { nodes { id title url updatedAt } pageInfo { hasNextPage endCursor } } }");
const EXPLORE_CYCLES_Q = g("query ExploreCycles($first: Int!, $after: String) { cycles(first: $first, after: $after) { nodes { id number name startsAt endsAt team { key } } pageInfo { hasNextPage endCursor } } }");
const EXPLORE_ISSUES_Q = g("query ExploreIssues($filter: IssueFilter, $first: Int!, $after: String) { issues(filter: $filter, first: $first, after: $after) { nodes { id identifier title url updatedAt state { name } } pageInfo { hasNextPage endCursor } } }");

pub noinline fn buildExploreQuery(
    arena: std.mem.Allocator,
    target: ExploreTarget,
    team_opt: ?[]const u8,
    query_opt: ?[]const u8,
    limit: i64,
    cursor_opt: ?[]const u8,
) !struct { query: []const u8, vars_json: []const u8 } {
    var vo: std.Io.Writer.Allocating = .init(arena);
    var vw: std.json.Stringify = .{ .writer = &vo.writer };
    var ow = json_util.ObjWriter.init(&vw);
    try vw.beginObject();
    try ow.kvInt("first", @max(@as(i64, 1), @min(limit, 250)));
    try ow.kvOptStr("after", cursor_opt);

    switch (target) {
        .teams => {
            try vw.endObject();
            return .{ .query = EXPLORE_TEAMS_Q, .vars_json = vo.written() };
        },
        .projects => {
            try vw.objectField("filter");
            try vw.beginObject();
            if (query_opt) |q| try writeContainsFilter(&vw, q);
            if (team_opt) |t| {
                try vw.objectField("accessibleTeams");
                try vw.beginObject();
                try ow.kvNestedEqFilter("some", "key", try json_util.toUpper(arena, t));
                try vw.endObject();
            }
            try vw.endObject();
            try vw.endObject();
            return .{ .query = EXPLORE_PROJECTS_Q, .vars_json = vo.written() };
        },
        .initiatives => {
            try vw.endObject();
            return .{ .query = EXPLORE_INITIATIVES_Q, .vars_json = vo.written() };
        },
        .documents => {
            try vw.endObject();
            return .{ .query = EXPLORE_DOCUMENTS_Q, .vars_json = vo.written() };
        },
        .cycles => {
            try vw.endObject();
            return .{ .query = EXPLORE_CYCLES_Q, .vars_json = vo.written() };
        },
        .issues, .root => {
            try vw.objectField("filter");
            try vw.beginObject();
            if (team_opt) |t| try ow.kvNestedEqFilter("team", "key", try json_util.toUpper(arena, t));
            if (query_opt) |q| try writeContainsFilter(&vw, q);
            try vw.endObject();
            try vw.endObject();
            return .{ .query = EXPLORE_ISSUES_Q, .vars_json = vo.written() };
        },
    }
}

fn writeContainsFilter(vw: *std.json.Stringify, q: []const u8) !void {
    try vw.objectField("searchableContent");
    try vw.beginObject();
    try vw.objectField("contains");
    try vw.write(q);
    try vw.endObject();
}

pub noinline fn formatExploreResponse(
    arena: std.mem.Allocator,
    norm_path: []const u8,
    target: ExploreTarget,
    parsed: std.json.Value,
    team_opt: ?[]const u8,
    query_opt: ?[]const u8,
    limit: i64,
    telemetry: rate_limit.RateLimitTelemetry,
    workspace: ?[]const u8,
) ![]const u8 {
    const field_name = switch (target) {
        .teams => "teams",
        .projects => "projects",
        .initiatives => "initiatives",
        .documents => "documents",
        .cycles => "cycles",
        .issues, .root => "issues",
    };
    const conn = json_util.getPathVal(parsed, &.{ "data", field_name });
    const nodes = if (conn) |c| (if (json_util.getPathVal(c, &.{"nodes"})) |nv| (if (nv == .array) nv.array.items else &.{}) else &.{}) else &.{};
    const has_more = if (conn) |c| (if (json_util.getPathVal(c, &.{ "pageInfo", "hasNextPage" })) |v| (if (v == .bool) v.bool else false) else false) else false;
    const end_cursor = if (conn) |c| json_util.getPathStr(c, &.{ "pageInfo", "endCursor" }) else null;

    var out: std.Io.Writer.Allocating = .init(arena);
    var jw: std.json.Stringify = .{ .writer = &out.writer };
    var ow = json_util.ObjWriter.init(&jw);
    try json_util.EnvelopeBuilder.begin(&jw, true);
    try ow.kvStr("path", norm_path);
    try ow.kvNullStr("query", query_opt);
    try ow.kvNullStr("team", team_opt);
    try ow.kvUsize("count", nodes.len);
    try jw.objectField("items");
    try jw.beginArray();
    for (nodes) |n| {
        if (n != .object) continue;
        const o = n.object;
        try jw.beginObject();
        switch (target) {
            .teams => {
                const key = json_util.getStr(o, "key") orelse "";
                try ow.kvStr("kind", "team");
                try ow.kvStr("path", try json_util.concatSlices(arena, &.{ "/teams/", key }));
                try ow.kvBool("fetchable", false);
                try ow.kvStr("key", key);
                try ow.kvStr("name", json_util.getStr(o, "name") orelse "");
            },
            .projects => {
                const id = json_util.getStr(o, "id") orelse "";
                try ow.kvStr("kind", "project");
                try ow.kvStr("path", try json_util.concatSlices(arena, &.{ "/projects/", id }));
                try ow.kvBool("fetchable", true);
                try ow.kvStr("id", id);
                try ow.kvStr("name", json_util.getStr(o, "name") orelse "");
                try ow.kvStr("state", json_util.getPathStr(n, &.{ "status", "name" }) orelse json_util.getStr(o, "state") orelse "");
            },
            .initiatives => {
                const id = json_util.getStr(o, "id") orelse "";
                try ow.kvStr("kind", "initiative");
                try ow.kvStr("path", try json_util.concatSlices(arena, &.{ "/initiatives/", id }));
                try ow.kvBool("fetchable", true);
                try ow.kvStr("id", id);
                try ow.kvStr("name", json_util.getStr(o, "name") orelse "");
            },
            .documents => {
                const id = json_util.getStr(o, "id") orelse "";
                try ow.kvStr("kind", "document");
                try ow.kvStr("path", try json_util.concatSlices(arena, &.{ "/documents/", id }));
                try ow.kvBool("fetchable", true);
                try ow.kvStr("id", id);
                try ow.kvStr("title", json_util.getStr(o, "title") orelse "");
            },
            .cycles => {
                const id = json_util.getStr(o, "id") orelse "";
                try ow.kvStr("kind", "cycle");
                try ow.kvStr("path", try json_util.concatSlices(arena, &.{ "/cycles/", id }));
                try ow.kvBool("fetchable", true);
                try ow.kvStr("id", id);
                try ow.kvStr("name", json_util.getStr(o, "name") orelse "");
            },
            .issues, .root => {
                const ident = json_util.getStr(o, "identifier") orelse "";
                try ow.kvStr("kind", "issue");
                try ow.kvStr("path", try json_util.concatSlices(arena, &.{ "/issues/", ident }));
                try ow.kvBool("fetchable", true);
                try ow.kvStr("identifier", ident);
                try ow.kvStr("title", json_util.getStr(o, "title") orelse "");
                try ow.kvStr("state", json_util.getPathStr(n, &.{ "state", "name" }) orelse "");
            },
        }
        try jw.endObject();
    }
    try jw.endArray();
    try ow.kvBool("has_more", has_more);
    try ow.kvNullStr("next_cursor", if (has_more) end_cursor else null);
    try jw.objectField("page");
    try jw.beginObject();
    try ow.kvBool("has_more", has_more);
    try ow.kvInt("limit", limit);
    try jw.endObject();
    try ow.kvBool("truncated", has_more);
    try telemetry.writeMetaJson(workspace, &jw);
    try json_util.EnvelopeBuilder.end(&jw);
    return out.written();
}

/// Expand identifier ranges like `TEAM-10..TEAM-13` into individual identifiers.
/// Strictly bounded to `MAX_EXPANDED_IDS` (fail-closed `error.TooManyIdentifiers`) so
/// range expansion cannot amplify memory before batch validation.
pub fn expandIdentifierRanges(arena: std.mem.Allocator, raw_ids: []const []const u8) ExpandError![]const []const u8 {
    var out: std.ArrayList([]const u8) = .empty;
    var num_buf: [24]u8 = undefined;
    for (raw_ids) |raw| {
        if (std.mem.find(u8, raw, "..")) |dots| {
            const left = std.mem.trim(u8, raw[0..dots], " \t");
            const right = std.mem.trim(u8, raw[dots + 2 ..], " \t");
            const ld = std.mem.findScalar(u8, left, '-');
            const rd = std.mem.findScalar(u8, right, '-');
            if (ld != null and rd != null) {
                const lprefix = try json_util.toUpper(arena, left[0..ld.?]);
                const rprefix = try json_util.toUpper(arena, right[0..rd.?]);
                if (lprefix.len > 0 and std.mem.eql(u8, lprefix, rprefix)) {
                    const start_n = std.fmt.parseInt(u32, left[ld.? + 1 ..], 10) catch null;
                    const end_n = std.fmt.parseInt(u32, right[rd.? + 1 ..], 10) catch null;
                    if (start_n != null and end_n != null and end_n.? >= start_n.?) {
                        const span: u64 = @as(u64, end_n.?) - @as(u64, start_n.?) + 1;
                        const remaining: usize = MAX_EXPANDED_IDS - out.items.len;
                        if (span > remaining) return error.TooManyIdentifiers;
                        const span_usize: usize = @intCast(span);
                        for (0..span_usize) |offset| {
                            const cur: u32 = start_n.? + @as(u32, @intCast(offset));
                            try out.append(arena, try json_util.concatSlices(arena, &.{ lprefix, "-", json_util.fmtUintBuf(&num_buf, cur) }));
                        }
                        std.debug.assert(out.items.len <= MAX_EXPANDED_IDS);
                        continue;
                    }
                }
            }
        }
        const trimmed = std.mem.trim(u8, raw, " \t");
        if (trimmed.len > 0) {
            if (out.items.len >= MAX_EXPANDED_IDS) return error.TooManyIdentifiers;
            try out.append(arena, if (graphql.isUuid(trimmed)) trimmed else try json_util.toUpper(arena, trimmed));
        }
    }
    std.debug.assert(out.items.len <= MAX_EXPANDED_IDS);
    return out.toOwnedSlice(arena);
}

/// Forwarding alias for `plan.formatValidationJson` (kept temporarily for `local_ops.zig` until Wave 2).
pub noinline fn formatPlanValidationJson(arena: std.mem.Allocator, v: plan_mod.PlanValidation) ![]const u8 {
    return plan_mod.formatValidationJson(arena, v);
}

test "expandIdentifierRanges expands TEAM-1..TEAM-3 cleanly and bounds amplification" {
    var arena_impl = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_impl.deinit();
    const arena = arena_impl.allocator();
    const expanded = try expandIdentifierRanges(arena, &.{ "leb-1..leb-3", "LEB-9" });
    try std.testing.expectEqual(@as(usize, 4), expanded.len);
    try std.testing.expectEqualStrings("LEB-1", expanded[0]);
    try std.testing.expectEqualStrings("LEB-3", expanded[2]);
    try std.testing.expectEqualStrings("LEB-9", expanded[3]);

    // Exact boundary (50) succeeds.
    const exact_50 = try expandIdentifierRanges(arena, &.{"LEB-1..LEB-50"});
    try std.testing.expectEqual(@as(usize, MAX_EXPANDED_IDS), exact_50.len);
    try std.testing.expectEqualStrings("LEB-50", exact_50[49]);

    // 51 fails closed immediately.
    try std.testing.expectError(error.TooManyIdentifiers, expandIdentifierRanges(arena, &.{"LEB-1..LEB-51"}));

    // 50 large ranges (10,050 nominal IDs) fail closed immediately with bounded allocations.
    var many_ranges: [50][]const u8 = undefined;
    for (&many_ranges) |*slot| slot.* = "LEB-1..LEB-200";
    try std.testing.expectError(error.TooManyIdentifiers, expandIdentifierRanges(arena, &many_ranges));

    // Many small ranges summing to >50 fail closed cleanly.
    var small_ranges: [6][]const u8 = undefined;
    for (&small_ranges) |*slot| slot.* = "LEB-1..LEB-10";
    try std.testing.expectError(error.TooManyIdentifiers, expandIdentifierRanges(arena, &small_ranges));
}
