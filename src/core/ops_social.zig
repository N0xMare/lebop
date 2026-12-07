const std = @import("std");
const version = @import("version.zig");
const errors = @import("errors.zig");
const graphql = @import("graphql.zig");
const rate_limit = @import("rate_limit.zig");
const json_util = @import("json_util.zig");

const g = graphql.minifyGql;

pub const LIST_COMMENTS_QUERY = g(
    \\query ListComments($id: String!, $first: Int!, $after: String) {
    \\  issue(id: $id) {
    \\    identifier
    \\    comments(first: $first, after: $after) {
    \\      nodes { id body createdAt updatedAt user { id name email } parent { id } }
    \\      pageInfo { hasNextPage endCursor }
    \\    }
    \\  }
    \\}
);

pub const RESOLVE_ISSUE_ID_QUERY = g(
    \\query ResolveIssueId($id: String!) {
    \\  issue(id: $id) { id identifier }
    \\}
);

pub const CREATE_COMMENT_MUTATION = g(
    \\mutation CreateComment($input: CommentCreateInput!) {
    \\  commentCreate(input: $input) {
    \\    success
    \\    comment { id body url createdAt updatedAt user { id name email } }
    \\  }
    \\}
);

pub const SEARCH_ISSUES_PRIMARY_QUERY = g(
    \\query LebopSemanticSearch($term: String!, $first: Int!) {
    \\  searchIssues(term: $term, first: $first) {
    \\    nodes { id identifier title url }
    \\  }
    \\}
);

pub const SEARCH_ISSUES_FALLBACK_QUERY = g(
    \\query LebopSearchFallback($filter: IssueFilter, $first: Int!) {
    \\  issues(filter: $filter, first: $first) {
    \\    nodes { id identifier title url }
    \\  }
    \\}
);

pub const ISSUE_HISTORY_QUERY = g(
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
);

fn getPathArr(root: std.json.Value, path: []const []const u8) ?[]const std.json.Value {
    const v = json_util.getPathVal(root, path) orelse return null;
    return if (v == .array) v.array.items else null;
}

fn makeErrJson(arena: std.mem.Allocator, include_ok: bool, code: errors.Code, msg: []const u8, hint: ?[]const u8) ![]const u8 {
    if (include_ok) return json_util.errJson(arena, code, msg, hint);
    var out: std.Io.Writer.Allocating = .init(arena);
    var jw: std.json.Stringify = .{ .writer = &out.writer };
    var ow = json_util.ObjWriter.init(&jw);
    try jw.beginObject();
    try ow.kvUsize("schema_version", version.SCHEMA_VERSION);
    try jw.objectField("error");
    try errors.writeErrorObjectJson(errors.make(code, msg, hint), &jw);
    try jw.endObject();
    return out.written();
}

pub noinline fn formatCommentsList(
    arena: std.mem.Allocator,
    parsed: std.json.Value,
    requested_id: []const u8,
    is_mcp: bool,
    actionable_next_only: bool,
    telemetry: rate_limit.RateLimitTelemetry,
    workspace: ?[]const u8,
) !struct { is_error: bool, json: []const u8 } {
    const issue_val = json_util.getPathVal(parsed, &.{ "data", "issue" });
    if (issue_val == null or issue_val.? != .object) {
        return .{ .is_error = true, .json = try makeErrJson(arena, !is_mcp, .not_found, try json_util.concatSlices(arena, &.{ "not found: ", requested_id }), "verify the issue identifier exists") };
    }
    const ident = json_util.getStr(issue_val.?.object, "identifier") orelse requested_id;
    const nodes = getPathArr(issue_val.?, &.{ "comments", "nodes" }) orelse &.{};

    var out: std.Io.Writer.Allocating = .init(arena);
    var jw: std.json.Stringify = .{ .writer = &out.writer };
    var ow = json_util.ObjWriter.init(&jw);
    try json_util.EnvelopeBuilder.begin(&jw, true);
    try ow.kvStr(if (is_mcp) "identifier" else "issue", ident);
    try ow.kvUsize("count", nodes.len);
    try jw.objectField("comments");
    try jw.beginArray();
    for (nodes) |n| {
        if (n != .object) continue;
        const o = n.object;
        try jw.beginObject();
        try ow.kvStr("id", json_util.getStr(o, "id") orelse "");
        try ow.kvStr("body", json_util.getStr(o, "body") orelse "");
        try ow.kvStr("created_at", json_util.getStr(o, "createdAt") orelse "");
        try ow.kvStr("updated_at", json_util.getStr(o, "updatedAt") orelse "");
        const uval = if (o.get("user")) |uv| (if (uv == .object) uv else .null) else .null;
        try ow.kvVal("user", uval);
        try ow.kvNullStr("parent_id", json_util.getPathStr(n, &.{ "parent", "id" }));
        try jw.endObject();
    }
    try jw.endArray();
    if (!actionable_next_only) {
        if (is_mcp) {
            try ow.kvStrArr("next", &.{ "add_comment", "get_issue" });
        } else {
            try ow.kvStrArr("next", &.{
                try json_util.concatSlices(arena, &.{ "comment add ", ident }),
                try json_util.concatSlices(arena, &.{ "show ", ident }),
            });
        }
    }
    try telemetry.writeMetaJson(workspace, &jw);
    try json_util.EnvelopeBuilder.end(&jw);
    return .{ .is_error = false, .json = out.written() };
}

pub noinline fn formatCommentAdd(
    arena: std.mem.Allocator,
    parsed: std.json.Value,
    ident: []const u8,
    is_mcp: bool,
    actionable_next_only: bool,
    telemetry: rate_limit.RateLimitTelemetry,
    workspace: ?[]const u8,
) !struct { is_error: bool, json: []const u8 } {
    const cc = json_util.getPathObj(parsed, &.{ "data", "commentCreate" }) orelse {
        return .{ .is_error = true, .json = try makeErrJson(arena, !is_mcp, .validation_error, "commentCreate returned empty payload", null) };
    };
    const ok = json_util.getBool(cc, "success") orelse false;
    const comment_val = cc.get("comment");
    if (!ok or comment_val == null or comment_val.? != .object) {
        return .{ .is_error = true, .json = try makeErrJson(arena, !is_mcp, .validation_error, "Linear failed to create comment", null) };
    }
    const co = comment_val.?.object;

    var out: std.Io.Writer.Allocating = .init(arena);
    var jw: std.json.Stringify = .{ .writer = &out.writer };
    var ow = json_util.ObjWriter.init(&jw);
    try json_util.EnvelopeBuilder.begin(&jw, true);
    try ow.kvStr("identifier", ident);
    try jw.objectField("comment");
    try jw.beginObject();
    try ow.kvStr("id", json_util.getStr(co, "id") orelse "");
    try ow.kvNullStr("created_at", json_util.getStr(co, "createdAt"));
    try ow.kvNullStr("body", json_util.getStr(co, "body"));
    try ow.kvNullStr("url", json_util.getStr(co, "url"));
    try ow.kvVal("user", co.get("user") orelse .null);
    try jw.endObject();
    if (!actionable_next_only) {
        if (is_mcp) {
            try ow.kvStrArr("next", &.{ "list_comments", "get_issue" });
        } else {
            try ow.kvStrArr("next", &.{
                try json_util.concatSlices(arena, &.{ "comment list ", ident }),
                try json_util.concatSlices(arena, &.{ "show ", ident }),
            });
        }
    }
    try telemetry.writeMetaJson(workspace, &jw);
    try json_util.EnvelopeBuilder.end(&jw);
    return .{ .is_error = false, .json = out.written() };
}

pub noinline fn formatSearchResult(
    arena: std.mem.Allocator,
    parsed: std.json.Value,
    query_str: []const u8,
    from_fallback: bool,
    is_mcp: bool,
    actionable_next_only: bool,
    telemetry: rate_limit.RateLimitTelemetry,
    workspace: ?[]const u8,
) ![]const u8 {
    const nodes = getPathArr(parsed, &.{ "data", if (from_fallback) "issues" else "searchIssues", "nodes" }) orelse &.{};

    var out: std.Io.Writer.Allocating = .init(arena);
    var jw: std.json.Stringify = .{ .writer = &out.writer };
    var ow = json_util.ObjWriter.init(&jw);
    try json_util.EnvelopeBuilder.begin(&jw, true);
    try ow.kvStr("query", query_str);
    try ow.kvUsize("count", nodes.len);
    try jw.objectField("hits");
    try jw.beginArray();
    for (nodes) |n| {
        if (n != .object) continue;
        const o = n.object;
        try jw.beginObject();
        try ow.kvStr("kind", "issue");
        try ow.kvStr("id", json_util.getStr(o, "id") orelse "");
        try ow.kvNullStr("identifier", json_util.getStr(o, "identifier"));
        try ow.kvStr("title", json_util.getStr(o, "title") orelse "");
        try ow.kvNullStr("url", json_util.getStr(o, "url"));
        try jw.endObject();
    }
    try jw.endArray();
    if (!actionable_next_only) {
        try ow.kvStrArr("next", if (is_mcp) &.{ "get_issue", "fetch_linear_workspace", "list_issues" } else &.{ "show <id>", "workspace fetch /issues/<id>", "list" });
    }
    try telemetry.writeMetaJson(workspace, &jw);
    try json_util.EnvelopeBuilder.end(&jw);
    return out.written();
}

pub noinline fn formatIssueHistory(
    arena: std.mem.Allocator,
    parsed: std.json.Value,
    requested_id: []const u8,
    since_opt: ?[]const u8,
    is_mcp: bool,
    actionable_next_only: bool,
    telemetry: rate_limit.RateLimitTelemetry,
    workspace: ?[]const u8,
) !struct { is_error: bool, json: []const u8 } {
    const issue_val = json_util.getPathVal(parsed, &.{ "data", "issue" });
    if (issue_val == null or issue_val.? != .object) {
        return .{ .is_error = true, .json = try makeErrJson(arena, !is_mcp, .not_found, try json_util.concatSlices(arena, &.{ "not found: ", requested_id }), "verify the issue identifier exists") };
    }
    const ident = json_util.getStr(issue_val.?.object, "identifier") orelse requested_id;
    const nodes = getPathArr(issue_val.?, &.{ "history", "nodes" }) orelse &.{};
    const has_more = if (json_util.getPathVal(issue_val.?, &.{ "history", "pageInfo", "hasNextPage" })) |v| (if (v == .bool) v.bool else false) else false;
    const end_cursor = json_util.getPathStr(issue_val.?, &.{ "history", "pageInfo", "endCursor" });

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
        const at = json_util.getStr(o, "createdAt") orelse "";
        if (since_opt) |s| {
            if (std.mem.order(u8, at, s) == .lt) continue;
        }
        const actor = json_util.getPathStr(n, &.{ "actor", "name" }) orelse json_util.getPathStr(n, &.{ "actor", "email" });
        const before_len = rows.items.len;

        try maybePushDiff(arena, &rows, at, actor, "title", json_util.getStr(o, "fromTitle"), json_util.getStr(o, "toTitle"));
        try maybePushIntDiff(arena, &rows, at, actor, "priority", json_util.getInt(o, "fromPriority"), json_util.getInt(o, "toPriority"));
        try maybePushIntDiff(arena, &rows, at, actor, "estimate", json_util.getInt(o, "fromEstimate"), json_util.getInt(o, "toEstimate"));
        try maybePushDiff(arena, &rows, at, actor, "due_date", json_util.getStr(o, "fromDueDate"), json_util.getStr(o, "toDueDate"));
        try maybePushDiff(arena, &rows, at, actor, "state", json_util.getPathStr(n, &.{ "fromState", "name" }), json_util.getPathStr(n, &.{ "toState", "name" }));
        try maybePushDiff(arena, &rows, at, actor, "assignee", json_util.getPathStr(n, &.{ "fromAssignee", "name" }), json_util.getPathStr(n, &.{ "toAssignee", "name" }));
        try maybePushDiff(arena, &rows, at, actor, "project", json_util.getPathStr(n, &.{ "fromProject", "name" }), json_util.getPathStr(n, &.{ "toProject", "name" }));
        try maybePushDiff(arena, &rows, at, actor, "cycle", json_util.getPathStr(n, &.{ "fromCycle", "name" }), json_util.getPathStr(n, &.{ "toCycle", "name" }));

        const added = if (json_util.getArr(o, "addedLabelIds")) |a| a.len else 0;
        const removed = if (json_util.getArr(o, "removedLabelIds")) |a| a.len else 0;
        if (added > 0 or removed > 0) {
            var rem_buf: [24]u8 = undefined;
            var add_buf: [24]u8 = undefined;
            try rows.append(arena, .{
                .at = at,
                .actor = actor,
                .kind = "labels",
                .from = if (removed > 0) try json_util.concatSlices(arena, &.{ "-", json_util.fmtUintBuf(&rem_buf, removed) }) else null,
                .to = if (added > 0) try json_util.concatSlices(arena, &.{ "+", json_util.fmtUintBuf(&add_buf, added) }) else null,
            });
        }
        std.debug.assert(rows.items.len >= before_len);
        if (rows.items.len == before_len) {
            try rows.append(arena, .{ .at = at, .actor = actor, .kind = "change", .from = null, .to = null });
        }
    }

    var out: std.Io.Writer.Allocating = .init(arena);
    var jw: std.json.Stringify = .{ .writer = &out.writer };
    var ow = json_util.ObjWriter.init(&jw);
    try json_util.EnvelopeBuilder.begin(&jw, true);
    try ow.kvStr("identifier", ident);
    try ow.kvUsize("count", rows.items.len);
    try ow.kvBool("has_more", has_more);
    try ow.kvNullStr("next_cursor", if (has_more) end_cursor else null);
    try ow.kvBool("truncated", has_more);
    try jw.objectField("history");
    try jw.beginArray();
    for (rows.items) |r| {
        try jw.beginObject();
        try ow.kvStr("at", r.at);
        try ow.kvNullStr("actor", r.actor);
        try ow.kvStr("kind", r.kind);
        try ow.kvNullStr("from", r.from);
        try ow.kvNullStr("to", r.to);
        try jw.endObject();
    }
    try jw.endArray();
    if (has_more and end_cursor != null) {
        try ow.kvStrArr("next", &.{try json_util.concatSlices(arena, &.{ if (is_mcp) "list_issue_history cursor=" else "--cursor ", end_cursor.? })});
    } else if (!actionable_next_only) {
        if (is_mcp) {
            try ow.kvStrArr("next", &.{ "get_issue", "list_comments" });
        } else {
            try ow.kvStrArr("next", &.{
                try json_util.concatSlices(arena, &.{ "show ", ident }),
                try json_util.concatSlices(arena, &.{ "comment list ", ident }),
            });
        }
    }
    try telemetry.writeMetaJson(workspace, &jw);
    try json_util.EnvelopeBuilder.end(&jw);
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
    var f_buf: [24]u8 = undefined;
    var t_buf: [24]u8 = undefined;
    const f_s = if (from) |v| try arena.dupe(u8, json_util.fmtIntBuf(&f_buf, v)) else null;
    const t_s = if (to) |v| try arena.dupe(u8, json_util.fmtIntBuf(&t_buf, v)) else null;
    try rows.append(arena, .{ .at = at, .actor = actor, .kind = kind, .from = f_s, .to = t_s });
}
