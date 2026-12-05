const std = @import("std");
const version = @import("version.zig");
const errors = @import("errors.zig");
const content_size = @import("content_size.zig");
const rate_limit = @import("rate_limit.zig");
const lint = @import("lint.zig");
const graphql = @import("graphql.zig");
const json_util = @import("json_util.zig");

const g = graphql.minifyGql;

pub const RESOLVE_TEAM_BY_KEY_QUERY = g(
    \\query ResolveTeamByKey($key: String!) {
    \\  teams(filter: { key: { eq: $key } }, first: 1) {
    \\    nodes {
    \\      id key name
    \\      states(first: 100) { nodes { id name type } }
    \\      labels(first: 250) { nodes { id name } }
    \\      projects(first: 100) { nodes { id name } }
    \\    }
    \\  }
    \\}
);

pub const RESOLVE_TEAM_ID_QUERY = g(
    \\query ResolveTeamId($key: String!) {
    \\  teams(filter: { key: { eq: $key } }, first: 1) {
    \\    nodes { id }
    \\  }
    \\}
);

pub const RESOLVE_TEAM_AND_PROJECT_STATUSES_QUERY = g(
    \\query ResolveTeamAndStatuses($key: String!) {
    \\  teams(filter: { key: { eq: $key } }, first: 1) {
    \\    nodes { id }
    \\  }
    \\  projectStatuses(first: 50) { nodes { id name type } }
    \\}
);

pub const PROJECT_STATUSES_QUERY = g(
    \\query ProjectStatuses {
    \\  projectStatuses(first: 50) { nodes { id name type } }
    \\}
);

pub fn resolveProjectStatusId(parsed: std.json.Value, wanted: []const u8) ?[]const u8 {
    const nodes = getPathArr(parsed, &.{ "data", "projectStatuses", "nodes" }) orelse return null;
    for (nodes) |n| {
        if (n != .object) continue;
        const id = json_util.getStr(n.object, "id") orelse continue;
        if (std.mem.eql(u8, id, wanted)) return id;
        if (json_util.getStr(n.object, "name")) |nm| {
            if (std.ascii.eqlIgnoreCase(nm, wanted)) return id;
        }
        if (json_util.getStr(n.object, "type")) |tp| {
            if (std.ascii.eqlIgnoreCase(tp, wanted)) return id;
        }
    }
    return null;
}

pub const CREATE_ISSUE_MUTATION = g(
    \\mutation CreateIssue($input: IssueCreateInput!) {
    \\  issueCreate(input: $input) {
    \\    success
    \\    issue { id identifier url title updatedAt state { name } project { name } }
    \\  }
    \\}
);

pub const ARCHIVE_ISSUE_MUTATION = g(
    \\mutation ArchiveIssue($id: String!) {
    \\  issueArchive(id: $id) {
    \\    success
    \\    entity { id identifier }
    \\  }
    \\}
);

pub const LIST_PROJECTS_ALL_QUERY = g(
    \\query ListProjects($filter: ProjectFilter, $first: Int!, $after: String, $includeArchived: Boolean) {
    \\  projects(filter: $filter, first: $first, after: $after, includeArchived: $includeArchived) {
    \\    nodes { id name description icon status { id name type } url updatedAt archivedAt }
    \\    pageInfo { hasNextPage endCursor }
    \\  }
    \\}
);

pub const LIST_PROJECTS_TEAM_QUERY = g(
    \\query ListTeamProjects($key: String!, $filter: ProjectFilter, $first: Int!, $after: String, $includeArchived: Boolean) {
    \\  teams(filter: { key: { eq: $key } }, first: 1) {
    \\    nodes {
    \\      key
    \\      projects(filter: $filter, first: $first, after: $after, includeArchived: $includeArchived) {
    \\        nodes { id name description icon status { id name type } url updatedAt archivedAt }
    \\        pageInfo { hasNextPage endCursor }
    \\      }
    \\    }
    \\  }
    \\}
);

pub const GET_PROJECT_QUERY = g(
    \\query GetProject($id: String!) {
    \\  project(id: $id) {
    \\    id name description content icon status { id name type } url updatedAt startDate targetDate archivedAt
    \\    teams { nodes { id key name } }
    \\    lead { id name email }
    \\  }
    \\}
);

fn getPathArr(root: std.json.Value, path: []const []const u8) ?[]const std.json.Value {
    const v = json_util.getPathVal(root, path) orelse return null;
    return if (v == .array) v.array.items else null;
}

fn findNamedNodeId(nodes: []const std.json.Value, wanted: []const u8) ?[]const u8 {
    for (nodes) |n| {
        if (n == .object) {
            if (json_util.getStr(n.object, "name")) |nm| {
                if (std.ascii.eqlIgnoreCase(nm, wanted)) return json_util.getStr(n.object, "id");
            }
        }
    }
    return null;
}

/// Build `IssueCreateInput` JSON variables using team metadata resolved from `RESOLVE_TEAM_BY_KEY_QUERY`.
pub noinline fn buildCreateIssueVariables(
    arena: std.mem.Allocator,
    args: std.json.ObjectMap,
    parsed: std.json.Value,
) !struct { err: ?errors.LebopError = null, vars_json: []const u8 = "" } {
    const tnodes = getPathArr(parsed, &.{ "data", "teams", "nodes" }) orelse &.{};
    if (tnodes.len == 0 or tnodes[0] != .object) {
        const tkey = json_util.getStr(args, "team") orelse "";
        return .{ .err = errors.make(.not_found, try json_util.concatSlices(arena, &.{ "team not found: ", tkey }), "run `lebop teams` to list available team keys") };
    }
    const team_node = tnodes[0];
    const team_id = json_util.getStr(team_node.object, "id") orelse "";

    var desc = json_util.getStr(args, "description");
    if (desc) |d| {
        if (json_util.getBool(args, "lint_fix") orelse false) {
            const res = try lint.lintMarkdown(arena, d, true);
            if (res.fixed_text) |ft| desc = ft;
        }
    }

    var state_id: ?[]const u8 = json_util.getStr(args, "state_id");
    if (state_id == null) {
        if (json_util.getStr(args, "state")) |st_name| {
            state_id = findNamedNodeId(getPathArr(team_node, &.{ "states", "nodes" }) orelse &.{}, st_name) orelse {
                return .{ .err = errors.make(.validation_error, try json_util.concatSlices(arena, &.{ "unknown workflow state: ", st_name }), "check state names on this team") };
            };
        }
    }

    var project_id: ?[]const u8 = json_util.getStr(args, "project_id");
    if (project_id == null) {
        if (json_util.getStr(args, "project")) |pname| {
            project_id = findNamedNodeId(getPathArr(team_node, &.{ "projects", "nodes" }) orelse &.{}, pname) orelse {
                return .{ .err = errors.make(.validation_error, try json_util.concatSlices(arena, &.{ "unknown project on team: ", pname }), "run `lebop projects` or pass project_id") };
            };
        }
    }

    var label_ids: std.ArrayList([]const u8) = .empty;
    if (json_util.getArr(args, "labels")) |req_labels| {
        if (req_labels.len > 0) {
            const lnodes = getPathArr(team_node, &.{ "labels", "nodes" }) orelse &.{};
            for (req_labels) |req_l| {
                if (req_l != .string) continue;
                const fid = findNamedNodeId(lnodes, req_l.string) orelse {
                    return .{ .err = errors.make(.validation_error, try json_util.concatSlices(arena, &.{ "unknown label on team: ", req_l.string }), null) };
                };
                try label_ids.append(arena, fid);
            }
        }
    }

    var vo: std.Io.Writer.Allocating = .init(arena);
    var vw: std.json.Stringify = .{ .writer = &vo.writer };
    var ow = json_util.ObjWriter.init(&vw);
    try vw.beginObject();
    try vw.objectField("input");
    try vw.beginObject();
    try ow.kvStr("teamId", team_id);
    try ow.kvStr("title", json_util.getStr(args, "title") orelse "");
    try ow.kvOptStr("description", desc);
    try ow.kvOptStr("stateId", state_id);
    try ow.kvOptStr("projectId", project_id);
    try ow.kvOptInt("priority", json_util.getInt(args, "priority"));
    try ow.kvOptInt("estimate", json_util.getInt(args, "estimate"));
    try ow.kvOptStr("dueDate", json_util.getStr(args, "due_date"));
    try ow.kvOptStr("parentId", json_util.getStr(args, "parent_id"));
    if (label_ids.items.len > 0) try ow.kvStrArr("labelIds", label_ids.items);
    try vw.endObject();
    try vw.endObject();
    return .{ .vars_json = vo.written() };
}

pub noinline fn formatCreateIssue(
    arena: std.mem.Allocator,
    parsed: std.json.Value,
    is_mcp: bool,
    actionable_next_only: bool,
    telemetry: rate_limit.RateLimitTelemetry,
    workspace: ?[]const u8,
) !struct { is_error: bool, json: []const u8 } {
    const ic = json_util.getPathObj(parsed, &.{ "data", "issueCreate" }) orelse {
        return .{ .is_error = true, .json = try makeErrJson(arena, !is_mcp, .validation_error, "issueCreate returned empty response", null) };
    };
    const ok = json_util.getBool(ic, "success") orelse false;
    const iss = ic.get("issue");
    if (!ok or iss == null or iss.? != .object) {
        return .{ .is_error = true, .json = try makeErrJson(arena, !is_mcp, .validation_error, "Linear failed to create issue", null) };
    }
    const ident = json_util.getStr(iss.?.object, "identifier") orelse "";

    var out: std.Io.Writer.Allocating = .init(arena);
    var jw: std.json.Stringify = .{ .writer = &out.writer };
    var ow = json_util.ObjWriter.init(&jw);
    try jw.beginObject();
    try ow.kvUsize("schema_version", version.SCHEMA_VERSION);
    try ow.kvVal("issue", iss.?);
    if (!actionable_next_only) {
        if (is_mcp) {
            try ow.kvStrArr("next", &.{ "get_issue", "list_comments", "update_issue" });
        } else {
            try ow.kvStrArr("next", &.{
                try json_util.concatSlices(arena, &.{ "show ", ident }),
                try json_util.concatSlices(arena, &.{ "comment add ", ident }),
            });
        }
    }
    try telemetry.writeMetaJson(workspace, &jw);
    try jw.endObject();
    return .{ .is_error = false, .json = out.written() };
}

pub noinline fn formatProjectsList(
    arena: std.mem.Allocator,
    parsed: std.json.Value,
    team_label: []const u8,
    is_team_scoped: bool,
    limit_val: i64,
    is_mcp: bool,
    actionable_next_only: bool,
    telemetry: rate_limit.RateLimitTelemetry,
    workspace: ?[]const u8,
) !struct { is_error: bool, json: []const u8 } {
    const conn = if (is_team_scoped) blk: {
        const tnodes = getPathArr(parsed, &.{ "data", "teams", "nodes" }) orelse &.{};
        if (tnodes.len == 0 or tnodes[0] != .object) {
            return .{ .is_error = true, .json = try makeErrJson(arena, !is_mcp, .not_found, try json_util.concatSlices(arena, &.{ "team not found: ", team_label }), "run `lebop teams`") };
        }
        break :blk tnodes[0].object.get("projects");
    } else json_util.getPathVal(parsed, &.{ "data", "projects" });

    const nodes = if (conn) |c| getPathArr(c, &.{"nodes"}) orelse &.{} else &.{};
    const has_more = if (conn) |c| (if (json_util.getPathVal(c, &.{ "pageInfo", "hasNextPage" })) |v| (if (v == .bool) v.bool else false) else false) else false;
    const end_cursor = if (conn) |c| json_util.getPathStr(c, &.{ "pageInfo", "endCursor" }) else null;

    var out: std.Io.Writer.Allocating = .init(arena);
    var jw: std.json.Stringify = .{ .writer = &out.writer };
    var ow = json_util.ObjWriter.init(&jw);
    try jw.beginObject();
    try ow.kvUsize("schema_version", version.SCHEMA_VERSION);
    try ow.kvStr("team", team_label);
    try ow.kvUsize("count", nodes.len);
    try ow.kvInt("limit", limit_val);
    try ow.kvBool("has_more", has_more);
    try ow.kvNullStr("next_cursor", if (has_more) end_cursor else null);
    try ow.kvBool("truncated", has_more);
    try jw.objectField("projects");
    try jw.beginArray();
    for (nodes) |n| {
        if (n != .object) continue;
        const o = n.object;
        try jw.beginObject();
        try ow.kvStr("id", json_util.getStr(o, "id") orelse "");
        try ow.kvStr("name", json_util.getStr(o, "name") orelse "");
        try ow.kvNullStr("description", json_util.getStr(o, "description"));
        try ow.kvNullStr("icon", json_util.getStr(o, "icon"));
        try ow.kvStr("state", json_util.getPathStr(n, &.{ "status", "name" }) orelse json_util.getStr(o, "state") orelse "");
        if (o.get("status")) |sv| try ow.kvVal("status", sv);
        try ow.kvStr("url", json_util.getStr(o, "url") orelse "");
        try ow.kvStr("updated_at", json_util.getStr(o, "updatedAt") orelse "");
        try ow.kvNullStr("archived_at", json_util.getStr(o, "archivedAt"));
        try jw.endObject();
    }
    try jw.endArray();
    if (has_more and end_cursor != null) {
        try ow.kvStrArr("next", &.{try json_util.concatSlices(arena, &.{ if (is_mcp) "list_projects cursor=" else "--cursor ", end_cursor.? })});
    } else if (!actionable_next_only) {
        try ow.kvStrArr("next", if (is_mcp) &.{ "get_project", "list_issues", "fetch_linear_workspace" } else &.{ "project view <id>", "workspace fetch /projects/<id>" });
    }
    try telemetry.writeMetaJson(workspace, &jw);
    try jw.endObject();
    return .{ .is_error = false, .json = out.written() };
}

pub noinline fn formatProjectGet(
    arena: std.mem.Allocator,
    parsed: std.json.Value,
    requested_id: []const u8,
    full_content: bool,
    max_bytes: ?usize,
    is_mcp: bool,
    actionable_next_only: bool,
    telemetry: rate_limit.RateLimitTelemetry,
    workspace: ?[]const u8,
) !struct { is_error: bool, json: []const u8 } {
    const proj_val = json_util.getPathVal(parsed, &.{ "data", "project" });
    if (proj_val == null or proj_val.? != .object) {
        return .{ .is_error = true, .json = try makeErrJson(arena, !is_mcp, .not_found, try json_util.concatSlices(arena, &.{ "project not found: ", requested_id }), "verify the project UUID via `list_projects`") };
    }
    const o = proj_val.?.object;
    const raw_content = json_util.getStr(o, "content");
    const raw_desc = json_util.getStr(o, "description");
    const use_content = raw_content != null and raw_content.?.len > 0;
    const primary_text = if (use_content) raw_content.? else (raw_desc orelse "");
    const applied = content_size.applyPolicy(primary_text, full_content, max_bytes);

    var out: std.Io.Writer.Allocating = .init(arena);
    var jw: std.json.Stringify = .{ .writer = &out.writer };
    var ow = json_util.ObjWriter.init(&jw);
    try jw.beginObject();
    try ow.kvUsize("schema_version", version.SCHEMA_VERSION);
    try jw.objectField("project");
    try jw.beginObject();
    try ow.kvStr("id", json_util.getStr(o, "id") orelse "");
    try ow.kvStr("name", json_util.getStr(o, "name") orelse "");
    try ow.kvNullStr("description", if (use_content) raw_desc else if (raw_desc != null) applied.value else null);
    try ow.kvNullStr("content", if (use_content) applied.value else null);
    try ow.kvNullStr("icon", json_util.getStr(o, "icon"));
    try ow.kvStr("state", json_util.getPathStr(proj_val.?, &.{ "status", "name" }) orelse json_util.getStr(o, "state") orelse "");
    if (o.get("status")) |sv| try ow.kvVal("status", sv);
    try ow.kvStr("url", json_util.getStr(o, "url") orelse "");
    try ow.kvStr("updated_at", json_util.getStr(o, "updatedAt") orelse "");
    try ow.kvNullStr("start_date", json_util.getStr(o, "startDate"));
    try ow.kvNullStr("target_date", json_util.getStr(o, "targetDate"));
    try ow.kvNullStr("archived_at", json_util.getStr(o, "archivedAt"));
    try jw.objectField("teams");
    try jw.beginArray();
    if (getPathArr(proj_val.?, &.{ "teams", "nodes" })) |tn| {
        for (tn) |t| try json_util.writeValue(&jw, t);
    }
    try jw.endArray();
    try ow.kvVal("lead", o.get("lead") orelse .null);
    try jw.endObject();

    try jw.objectField("content");
    try jw.beginObject();
    try ow.kvBool(if (use_content) "content_truncated" else "description_truncated", applied.truncated);
    try ow.kvUsize(if (use_content) "content_original_bytes" else "description_original_bytes", applied.original_bytes);
    try ow.kvUsize(if (use_content) "content_limit_bytes" else "description_limit_bytes", applied.limit_bytes);
    try ow.kvStr("body_source", applied.body_source.asString());
    try jw.endObject();

    if (!actionable_next_only or applied.truncated) {
        if (applied.truncated) {
            try ow.kvStrArr("next", &.{try json_util.concatSlices(arena, &.{ if (is_mcp) "get_project full_content=true id=" else "project view --full-content ", requested_id })});
        } else if (is_mcp) {
            try ow.kvStrArr("next", &.{ "list_issues", "fetch_linear_workspace" });
        } else {
            try ow.kvStrArr("next", &.{try json_util.concatSlices(arena, &.{ "workspace fetch /projects/", requested_id })});
        }
    }
    try telemetry.writeMetaJson(workspace, &jw);
    try jw.endObject();
    return .{ .is_error = false, .json = out.written() };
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
