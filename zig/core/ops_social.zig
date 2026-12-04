const std = @import("std");
const version = @import("version.zig");
const errors = @import("errors.zig");
const graphql = @import("graphql.zig");
const rate_limit = @import("rate_limit.zig");
const ports = @import("ports.zig");

pub const LIST_COMMENTS_QUERY =
    \\query ListComments($id: String!, $first: Int!, $after: String) {
    \\  issue(id: $id) {
    \\    identifier
    \\    comments(first: $first, after: $after) {
    \\      nodes { id body createdAt updatedAt user { id name email } parent { id } }
    \\      pageInfo { hasNextPage endCursor }
    \\    }
    \\  }
    \\}
;

pub const RESOLVE_ISSUE_ID_QUERY =
    \\query ResolveIssueId($id: String!) {
    \\  issue(id: $id) { id identifier }
    \\}
;

pub const CREATE_COMMENT_MUTATION =
    \\mutation CreateComment($input: CommentCreateInput!) {
    \\  commentCreate(input: $input) {
    \\    success
    \\    comment { id body url createdAt updatedAt user { id name email } }
    \\  }
    \\}
;

pub const SEARCH_ISSUES_PRIMARY_QUERY =
    \\query LebopSemanticSearch($term: String!, $first: Int!) {
    \\  searchIssues(term: $term, first: $first) {
    \\    nodes { id identifier title url }
    \\  }
    \\}
;

pub const SEARCH_ISSUES_FALLBACK_QUERY =
    \\query LebopSearchFallback($filter: IssueFilter, $first: Int!) {
    \\  issues(filter: $filter, first: $first) {
    \\    nodes { id identifier title url }
    \\  }
    \\}
;

pub const ISSUE_HISTORY_QUERY =
    \\query IssueHistory($id: String!, $first: Int!, $after: String) {
    \\  issue(id: $id) {
    \\    id identifier
    \\    history(first: $first, after: $after) {
    \\      pageInfo { hasNextPage endCursor }
    \\      nodes {
    \\        id createdAt updatedAt
    \\        fromTitle toTitle
    \\        fromPriority toPriority
    \\        fromEstimate toEstimate
    \\        fromDueDate toDueDate
    \\        actor { name email }
    \\        fromState { name } toState { name }
    \\        fromAssignee { name } toAssignee { name }
    \\        fromProject { name } toProject { name }
    \\        fromCycle { name } toCycle { name }
    \\        addedLabelIds removedLabelIds
    \\      }
    \\    }
    \\  }
    \\}
;

pub fn formatCommentsList(
    arena: std.mem.Allocator,
    body: []const u8,
    requested_id: []const u8,
    is_mcp: bool,
    actionable_next_only: bool,
    telemetry: rate_limit.RateLimitTelemetry,
    workspace: ?[]const u8,
) !struct { is_error: bool, json: []const u8 } {
    const parsed = try std.json.parseFromSliceLeaky(std.json.Value, arena, body, .{});
    const issue_val = getNested(parsed, &.{ "data", "issue" });
    if (issue_val == null or issue_val.? != .object) {
        return .{ .is_error = true, .json = try makeErrJson(arena, !is_mcp, .not_found, try std.fmt.allocPrint(arena, "not found: {s}", .{requested_id}), "verify the issue identifier exists") };
    }
    const ident = getStr(issue_val.?.object, "identifier") orelse requested_id;
    const nodes = getNestedArray(issue_val.?, &.{ "comments", "nodes" }) orelse &.{};

    var out: std.Io.Writer.Allocating = .init(arena);
    var jw: std.json.Stringify = .{ .writer = &out.writer };
    try jw.beginObject();
    try jw.objectField("schema_version");
    try jw.write(version.SCHEMA_VERSION);
    try jw.objectField(if (is_mcp) "identifier" else "issue");
    try jw.write(ident);
    try jw.objectField("count");
    try jw.write(nodes.len);
    try jw.objectField("comments");
    try jw.beginArray();
    for (nodes) |n| {
        if (n != .object) continue;
        const o = n.object;
        try jw.beginObject();
        try jw.objectField("id");
        try jw.write(getStr(o, "id") orelse "");
        try jw.objectField("body");
        try jw.write(getStr(o, "body") orelse "");
        try jw.objectField("created_at");
        try jw.write(getStr(o, "createdAt") orelse "");
        try jw.objectField("updated_at");
        try jw.write(getStr(o, "updatedAt") orelse "");
        try jw.objectField("user");
        if (o.get("user")) |uv| {
            if (uv == .object) try jw.write(uv) else try jw.write(null);
        } else try jw.write(null);
        try jw.objectField("parent_id");
        if (getNestedStr(n, &.{ "parent", "id" })) |pid| try jw.write(pid) else try jw.write(null);
        try jw.endObject();
    }
    try jw.endArray();
    if (!actionable_next_only) {
        try jw.objectField("next");
        try jw.beginArray();
        if (is_mcp) {
            try jw.write("add_comment");
            try jw.write("get_issue");
        } else {
            try jw.write(try std.fmt.allocPrint(arena, "comment add {s}", .{ident}));
            try jw.write(try std.fmt.allocPrint(arena, "show {s}", .{ident}));
        }
        try jw.endArray();
    }
    try telemetry.writeMetaJson(workspace, &jw);
    try jw.endObject();
    return .{ .is_error = false, .json = out.written() };
}

pub fn formatCommentAdd(
    arena: std.mem.Allocator,
    body: []const u8,
    ident: []const u8,
    is_mcp: bool,
    actionable_next_only: bool,
    telemetry: rate_limit.RateLimitTelemetry,
    workspace: ?[]const u8,
) !struct { is_error: bool, json: []const u8 } {
    const parsed = try std.json.parseFromSliceLeaky(std.json.Value, arena, body, .{});
    const cc = getNested(parsed, &.{ "data", "commentCreate" });
    if (cc == null or cc.? != .object) {
        return .{ .is_error = true, .json = try makeErrJson(arena, !is_mcp, .validation_error, "commentCreate returned empty payload", null) };
    }
    const ok = getBool(cc.?.object, "success") orelse false;
    const comment_val = cc.?.object.get("comment");
    if (!ok or comment_val == null or comment_val.? != .object) {
        return .{ .is_error = true, .json = try makeErrJson(arena, !is_mcp, .validation_error, "Linear failed to create comment", null) };
    }
    const co = comment_val.?.object;

    var out: std.Io.Writer.Allocating = .init(arena);
    var jw: std.json.Stringify = .{ .writer = &out.writer };
    try jw.beginObject();
    try jw.objectField("schema_version");
    try jw.write(version.SCHEMA_VERSION);
    try jw.objectField("identifier");
    try jw.write(ident);
    try jw.objectField("comment");
    try jw.beginObject();
    try jw.objectField("id");
    try jw.write(getStr(co, "id") orelse "");
    try jw.objectField("created_at");
    if (getStr(co, "createdAt")) |v| try jw.write(v) else try jw.write(null);
    try jw.objectField("body");
    if (getStr(co, "body")) |v| try jw.write(v) else try jw.write(null);
    try jw.objectField("url");
    if (getStr(co, "url")) |v| try jw.write(v) else try jw.write(null);
    try jw.objectField("user");
    if (co.get("user")) |uv| try jw.write(uv) else try jw.write(null);
    try jw.endObject();
    if (!actionable_next_only) {
        try jw.objectField("next");
        try jw.beginArray();
        if (is_mcp) {
            try jw.write("list_comments");
            try jw.write("get_issue");
        } else {
            try jw.write(try std.fmt.allocPrint(arena, "comment list {s}", .{ident}));
            try jw.write(try std.fmt.allocPrint(arena, "show {s}", .{ident}));
        }
        try jw.endArray();
    }
    try telemetry.writeMetaJson(workspace, &jw);
    try jw.endObject();
    return .{ .is_error = false, .json = out.written() };
}

pub fn formatSearchResult(
    arena: std.mem.Allocator,
    body: []const u8,
    query_str: []const u8,
    from_fallback: bool,
    is_mcp: bool,
    actionable_next_only: bool,
    telemetry: rate_limit.RateLimitTelemetry,
    workspace: ?[]const u8,
) ![]const u8 {
    const parsed = try std.json.parseFromSliceLeaky(std.json.Value, arena, body, .{});
    const nodes = if (from_fallback)
        getNestedArray(parsed, &.{ "data", "issues", "nodes" }) orelse &.{}
    else
        getNestedArray(parsed, &.{ "data", "searchIssues", "nodes" }) orelse &.{};

    var out: std.Io.Writer.Allocating = .init(arena);
    var jw: std.json.Stringify = .{ .writer = &out.writer };
    try jw.beginObject();
    try jw.objectField("schema_version");
    try jw.write(version.SCHEMA_VERSION);
    try jw.objectField("query");
    try jw.write(query_str);
    try jw.objectField("count");
    try jw.write(nodes.len);
    try jw.objectField("hits");
    try jw.beginArray();
    for (nodes) |n| {
        if (n != .object) continue;
        const o = n.object;
        try jw.beginObject();
        try jw.objectField("kind");
        try jw.write("issue");
        try jw.objectField("id");
        try jw.write(getStr(o, "id") orelse "");
        try jw.objectField("identifier");
        if (getStr(o, "identifier")) |v| try jw.write(v) else try jw.write(null);
        try jw.objectField("title");
        try jw.write(getStr(o, "title") orelse "");
        try jw.objectField("url");
        if (getStr(o, "url")) |v| try jw.write(v) else try jw.write(null);
        try jw.endObject();
    }
    try jw.endArray();
    if (!actionable_next_only) {
        try jw.objectField("next");
        try jw.beginArray();
        if (is_mcp) {
            try jw.write("get_issue");
            try jw.write("fetch_linear_workspace");
            try jw.write("list_issues");
        } else {
            try jw.write("show <id>");
            try jw.write("workspace fetch /issues/<id>");
            try jw.write("list");
        }
        try jw.endArray();
    }
    try telemetry.writeMetaJson(workspace, &jw);
    try jw.endObject();
    return out.written();
}

pub fn formatIssueHistory(
    arena: std.mem.Allocator,
    body: []const u8,
    requested_id: []const u8,
    since_opt: ?[]const u8,
    is_mcp: bool,
    actionable_next_only: bool,
    telemetry: rate_limit.RateLimitTelemetry,
    workspace: ?[]const u8,
) !struct { is_error: bool, json: []const u8 } {
    const parsed = try std.json.parseFromSliceLeaky(std.json.Value, arena, body, .{});
    const issue_val = getNested(parsed, &.{ "data", "issue" });
    if (issue_val == null or issue_val.? != .object) {
        return .{ .is_error = true, .json = try makeErrJson(arena, !is_mcp, .not_found, try std.fmt.allocPrint(arena, "not found: {s}", .{requested_id}), "verify the issue identifier exists") };
    }
    const ident = getStr(issue_val.?.object, "identifier") orelse requested_id;
    const nodes = getNestedArray(issue_val.?, &.{ "history", "nodes" }) orelse &.{};
    const has_more = getNestedBool(issue_val.?, &.{ "history", "pageInfo", "hasNextPage" }) orelse false;
    const end_cursor = getNestedStr(issue_val.?, &.{ "history", "pageInfo", "endCursor" });

    const HistoryRow = struct {
        at: []const u8,
        actor: ?[]const u8,
        kind: []const u8,
        from: ?[]const u8,
        to: ?[]const u8,
    };
    var rows: std.ArrayList(HistoryRow) = .empty;

    for (nodes) |n| {
        if (n != .object) continue;
        const o = n.object;
        const at = getStr(o, "createdAt") orelse "";
        if (since_opt) |s| {
            if (std.mem.order(u8, at, s) == .lt) continue;
        }
        const actor = getNestedStr(n, &.{ "actor", "name" }) orelse getNestedStr(n, &.{ "actor", "email" });
        const before_len = rows.items.len;

        try maybePushDiff(arena, &rows, at, actor, "title", getStr(o, "fromTitle"), getStr(o, "toTitle"));
        try maybePushIntDiff(arena, &rows, at, actor, "priority", getInt(o, "fromPriority"), getInt(o, "toPriority"));
        try maybePushIntDiff(arena, &rows, at, actor, "estimate", getInt(o, "fromEstimate"), getInt(o, "toEstimate"));
        try maybePushDiff(arena, &rows, at, actor, "due_date", getStr(o, "fromDueDate"), getStr(o, "toDueDate"));
        try maybePushDiff(arena, &rows, at, actor, "state", getNestedStr(n, &.{ "fromState", "name" }), getNestedStr(n, &.{ "toState", "name" }));
        try maybePushDiff(arena, &rows, at, actor, "assignee", getNestedStr(n, &.{ "fromAssignee", "name" }), getNestedStr(n, &.{ "toAssignee", "name" }));
        try maybePushDiff(arena, &rows, at, actor, "project", getNestedStr(n, &.{ "fromProject", "name" }), getNestedStr(n, &.{ "toProject", "name" }));
        try maybePushDiff(arena, &rows, at, actor, "cycle", getNestedStr(n, &.{ "fromCycle", "name" }), getNestedStr(n, &.{ "toCycle", "name" }));

        const added = if (o.get("addedLabelIds")) |v| (if (v == .array) v.array.items.len else 0) else 0;
        const removed = if (o.get("removedLabelIds")) |v| (if (v == .array) v.array.items.len else 0) else 0;
        if (added > 0 or removed > 0) {
            try rows.append(arena, .{
                .at = at,
                .actor = actor,
                .kind = "labels",
                .from = if (removed > 0) try std.fmt.allocPrint(arena, "-{d}", .{removed}) else null,
                .to = if (added > 0) try std.fmt.allocPrint(arena, "+{d}", .{added}) else null,
            });
        }

        if (rows.items.len == before_len) {
            try rows.append(arena, .{ .at = at, .actor = actor, .kind = "change", .from = null, .to = null });
        }
    }

    var out: std.Io.Writer.Allocating = .init(arena);
    var jw: std.json.Stringify = .{ .writer = &out.writer };
    try jw.beginObject();
    try jw.objectField("schema_version");
    try jw.write(version.SCHEMA_VERSION);
    try jw.objectField("identifier");
    try jw.write(ident);
    try jw.objectField("count");
    try jw.write(rows.items.len);
    try jw.objectField("has_more");
    try jw.write(has_more);
    try jw.objectField("next_cursor");
    if (has_more and end_cursor != null) try jw.write(end_cursor.?) else try jw.write(null);
    try jw.objectField("truncated");
    try jw.write(has_more);
    try jw.objectField("history");
    try jw.beginArray();
    for (rows.items) |r| {
        try jw.beginObject();
        try jw.objectField("at");
        try jw.write(r.at);
        try jw.objectField("actor");
        if (r.actor) |a| try jw.write(a) else try jw.write(null);
        try jw.objectField("kind");
        try jw.write(r.kind);
        try jw.objectField("from");
        if (r.from) |f| try jw.write(f) else try jw.write(null);
        try jw.objectField("to");
        if (r.to) |t| try jw.write(t) else try jw.write(null);
        try jw.endObject();
    }
    try jw.endArray();
    if (has_more and end_cursor != null) {
        try jw.objectField("next");
        try jw.beginArray();
        try jw.write(try std.fmt.allocPrint(arena, "{s} {s}", .{ if (is_mcp) "list_issue_history cursor=" else "--cursor", end_cursor.? }));
        try jw.endArray();
    } else if (!actionable_next_only) {
        try jw.objectField("next");
        try jw.beginArray();
        if (is_mcp) {
            try jw.write("get_issue");
            try jw.write("list_comments");
        } else {
            try jw.write(try std.fmt.allocPrint(arena, "show {s}", .{ident}));
            try jw.write(try std.fmt.allocPrint(arena, "comment list {s}", .{ident}));
        }
        try jw.endArray();
    }
    try telemetry.writeMetaJson(workspace, &jw);
    try jw.endObject();
    return .{ .is_error = false, .json = out.written() };
}

fn maybePushDiff(
    arena: std.mem.Allocator,
    rows: anytype,
    at: []const u8,
    actor: ?[]const u8,
    kind: []const u8,
    from: ?[]const u8,
    to: ?[]const u8,
) !void {
    if (from == null and to == null) return;
    if (from != null and to != null and std.mem.eql(u8, from.?, to.?)) return;
    try rows.append(arena, .{ .at = at, .actor = actor, .kind = kind, .from = from, .to = to });
}

fn maybePushIntDiff(
    arena: std.mem.Allocator,
    rows: anytype,
    at: []const u8,
    actor: ?[]const u8,
    kind: []const u8,
    from: ?i64,
    to: ?i64,
) !void {
    if (from == null and to == null) return;
    if (from != null and to != null and from.? == to.?) return;
    const f_s = if (from) |v| try std.fmt.allocPrint(arena, "{d}", .{v}) else null;
    const t_s = if (to) |v| try std.fmt.allocPrint(arena, "{d}", .{v}) else null;
    try rows.append(arena, .{ .at = at, .actor = actor, .kind = kind, .from = f_s, .to = t_s });
}

fn makeErrJson(arena: std.mem.Allocator, include_ok: bool, code: errors.Code, msg: []const u8, hint: ?[]const u8) ![]const u8 {
    var out: std.Io.Writer.Allocating = .init(arena);
    var jw: std.json.Stringify = .{ .writer = &out.writer };
    try jw.beginObject();
    try jw.objectField("schema_version");
    try jw.write(version.SCHEMA_VERSION);
    if (include_ok) {
        try jw.objectField("ok");
        try jw.write(false);
    }
    try jw.objectField("error");
    try errors.writeErrorObjectJson(errors.make(code, msg, hint), &jw);
    try jw.endObject();
    return out.written();
}

fn getStr(obj: std.json.ObjectMap, key: []const u8) ?[]const u8 {
    const v = obj.get(key) orelse return null;
    return if (v == .string) v.string else null;
}

fn getBool(obj: std.json.ObjectMap, key: []const u8) ?bool {
    const v = obj.get(key) orelse return null;
    return if (v == .bool) v.bool else null;
}

fn getInt(obj: std.json.ObjectMap, key: []const u8) ?i64 {
    const v = obj.get(key) orelse return null;
    return if (v == .integer) v.integer else null;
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
