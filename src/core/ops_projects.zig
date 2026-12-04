const std = @import("std");
const version = @import("version.zig");
const errors = @import("errors.zig");
const content_size = @import("content_size.zig");
const rate_limit = @import("rate_limit.zig");
const lint = @import("lint.zig");

pub const RESOLVE_TEAM_BY_KEY_QUERY =
    \\query ResolveTeamByKey($key: String!) {
    \\  teams(filter: { key: { eq: $key } }, first: 1) {
    \\    nodes {
    \\      id key name
    \\      states(first: 100) { nodes { id name type } }
    \\      labels(first: 250) { nodes { id name } }
    \\      projects(first: 100) { nodes { id name } }
    \\    }
    \\  }
    \\  projectStatuses(first: 50) { nodes { id name type } }
    \\}
;

pub const PROJECT_STATUSES_QUERY =
    \\query ProjectStatuses {
    \\  projectStatuses(first: 50) { nodes { id name type } }
    \\}
;

pub fn resolveProjectStatusId(parsed: std.json.Value, wanted: []const u8) ?[]const u8 {
    const nodes = getNestedArray(parsed, &.{ "data", "projectStatuses", "nodes" }) orelse return null;
    for (nodes) |n| {
        if (n != .object) continue;
        const id = getStr(n.object, "id") orelse continue;
        if (std.mem.eql(u8, id, wanted)) return id;
        if (getStr(n.object, "name")) |nm| {
            if (std.ascii.eqlIgnoreCase(nm, wanted)) return id;
        }
        if (getStr(n.object, "type")) |tp| {
            if (std.ascii.eqlIgnoreCase(tp, wanted)) return id;
        }
    }
    return null;
}

pub const CREATE_ISSUE_MUTATION =
    \\mutation CreateIssue($input: IssueCreateInput!) {
    \\  issueCreate(input: $input) {
    \\    success
    \\    issue { id identifier url title updatedAt state { name } project { name } }
    \\  }
    \\}
;

pub const ARCHIVE_ISSUE_MUTATION =
    \\mutation ArchiveIssue($id: String!) {
    \\  issueArchive(id: $id) {
    \\    success
    \\  }
    \\}
;

pub const LIST_PROJECTS_ALL_QUERY =
    \\query ListProjects($filter: ProjectFilter, $first: Int!, $after: String, $includeArchived: Boolean) {
    \\  projects(filter: $filter, first: $first, after: $after, includeArchived: $includeArchived) {
    \\    nodes { id name description icon status { id name type } url updatedAt archivedAt }
    \\    pageInfo { hasNextPage endCursor }
    \\  }
    \\}
;

pub const LIST_PROJECTS_TEAM_QUERY =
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
;

pub const GET_PROJECT_QUERY =
    \\query GetProject($id: String!) {
    \\  project(id: $id) {
    \\    id name description content icon status { id name type } url updatedAt startDate targetDate archivedAt
    \\    teams { nodes { id key name } }
    \\    lead { id name email }
    \\  }
    \\}
;

/// Build `IssueCreateInput` JSON variables using team metadata resolved from `RESOLVE_TEAM_BY_KEY_QUERY`.
pub fn buildCreateIssueVariables(
    arena: std.mem.Allocator,
    args: std.json.ObjectMap,
    team_meta_body: []const u8,
) !struct { err: ?errors.LebopError = null, vars_json: []const u8 = "" } {
    const parsed = try std.json.parseFromSliceLeaky(std.json.Value, arena, team_meta_body, .{});
    const tnodes = getNestedArray(parsed, &.{ "data", "teams", "nodes" }) orelse &.{};
    if (tnodes.len == 0 or tnodes[0] != .object) {
        const tkey = getStr(args, "team") orelse "";
        return .{ .err = errors.make(.not_found, try std.fmt.allocPrint(arena, "team not found: {s}", .{tkey}), "run `lebop teams` to list available team keys") };
    }
    const team_node = tnodes[0];
    const team_id = getStr(team_node.object, "id") orelse "";

    var desc = getStr(args, "description");
    if (desc) |d| {
        if (getBool(args, "lint_fix") orelse false) {
            const res = try lint.lintMarkdown(arena, d, true);
            if (res.fixed_text) |ft| desc = ft;
        }
    }

    var state_id: ?[]const u8 = getStr(args, "state_id");
    if (state_id == null) {
        if (getStr(args, "state")) |st_name| {
            const snodes = getNestedArray(team_node, &.{ "states", "nodes" }) orelse &.{};
            for (snodes) |sn| {
                if (sn == .object) {
                    if (getStr(sn.object, "name")) |nm| {
                        if (std.ascii.eqlIgnoreCase(nm, st_name)) {
                            state_id = getStr(sn.object, "id");
                            break;
                        }
                    }
                }
            }
            if (state_id == null) {
                return .{ .err = errors.make(.validation_error, try std.fmt.allocPrint(arena, "unknown workflow state: {s}", .{st_name}), "check state names on this team") };
            }
        }
    }

    var project_id: ?[]const u8 = getStr(args, "project_id");
    if (project_id == null) {
        if (getStr(args, "project")) |pname| {
            const pnodes = getNestedArray(team_node, &.{ "projects", "nodes" }) orelse &.{};
            for (pnodes) |pn| {
                if (pn == .object) {
                    if (getStr(pn.object, "name")) |nm| {
                        if (std.ascii.eqlIgnoreCase(nm, pname)) {
                            project_id = getStr(pn.object, "id");
                            break;
                        }
                    }
                }
            }
            if (project_id == null) {
                return .{ .err = errors.make(.validation_error, try std.fmt.allocPrint(arena, "unknown project on team: {s}", .{pname}), "run `lebop projects` or pass project_id") };
            }
        }
    }

    var label_ids: std.ArrayList([]const u8) = .empty;
    if (args.get("labels")) |lv| {
        if (lv == .array and lv.array.items.len > 0) {
            const lnodes = getNestedArray(team_node, &.{ "labels", "nodes" }) orelse &.{};
            for (lv.array.items) |req_l| {
                if (req_l != .string) continue;
                var found_id: ?[]const u8 = null;
                for (lnodes) |ln| {
                    if (ln == .object) {
                        if (getStr(ln.object, "name")) |nm| {
                            if (std.ascii.eqlIgnoreCase(nm, req_l.string)) {
                                found_id = getStr(ln.object, "id");
                                break;
                            }
                        }
                    }
                }
                if (found_id) |fid| {
                    try label_ids.append(arena, fid);
                } else {
                    return .{ .err = errors.make(.validation_error, try std.fmt.allocPrint(arena, "unknown label on team: {s}", .{req_l.string}), null) };
                }
            }
        }
    }

    var vo: std.Io.Writer.Allocating = .init(arena);
    var vw: std.json.Stringify = .{ .writer = &vo.writer };
    try vw.beginObject();
    try vw.objectField("input");
    try vw.beginObject();
    try vw.objectField("teamId");
    try vw.write(team_id);
    try vw.objectField("title");
    try vw.write(getStr(args, "title") orelse "");
    if (desc) |d| {
        try vw.objectField("description");
        try vw.write(d);
    }
    if (state_id) |sid| {
        try vw.objectField("stateId");
        try vw.write(sid);
    }
    if (project_id) |pid| {
        try vw.objectField("projectId");
        try vw.write(pid);
    }
    if (getInt(args, "priority")) |pr| {
        try vw.objectField("priority");
        try vw.write(pr);
    }
    if (getInt(args, "estimate")) |est| {
        try vw.objectField("estimate");
        try vw.write(est);
    }
    if (getStr(args, "due_date")) |dd| {
        try vw.objectField("dueDate");
        try vw.write(dd);
    }
    if (getStr(args, "parent_id")) |pid| {
        try vw.objectField("parentId");
        try vw.write(pid);
    }
    if (label_ids.items.len > 0) {
        try vw.objectField("labelIds");
        try vw.beginArray();
        for (label_ids.items) |lid| try vw.write(lid);
        try vw.endArray();
    }
    try vw.endObject();
    try vw.endObject();
    return .{ .vars_json = vo.written() };
}

pub fn formatCreateIssue(
    arena: std.mem.Allocator,
    body: []const u8,
    is_mcp: bool,
    actionable_next_only: bool,
    telemetry: rate_limit.RateLimitTelemetry,
    workspace: ?[]const u8,
) !struct { is_error: bool, json: []const u8 } {
    const parsed = try std.json.parseFromSliceLeaky(std.json.Value, arena, body, .{});
    const ic = getNested(parsed, &.{ "data", "issueCreate" });
    if (ic == null or ic.? != .object) {
        return .{ .is_error = true, .json = try makeErrJson(arena, !is_mcp, .validation_error, "issueCreate returned empty response", null) };
    }
    const ok = getBool(ic.?.object, "success") orelse false;
    const iss = ic.?.object.get("issue");
    if (!ok or iss == null or iss.? != .object) {
        return .{ .is_error = true, .json = try makeErrJson(arena, !is_mcp, .validation_error, "Linear failed to create issue", null) };
    }
    const ident = getStr(iss.?.object, "identifier") orelse "";

    var out: std.Io.Writer.Allocating = .init(arena);
    var jw: std.json.Stringify = .{ .writer = &out.writer };
    try jw.beginObject();
    try jw.objectField("schema_version");
    try jw.write(version.SCHEMA_VERSION);
    try jw.objectField("issue");
    try jw.write(iss.?);
    if (!actionable_next_only) {
        try jw.objectField("next");
        try jw.beginArray();
        if (is_mcp) {
            try jw.write("get_issue");
            try jw.write("list_comments");
            try jw.write("update_issue");
        } else {
            try jw.write(try std.fmt.allocPrint(arena, "show {s}", .{ident}));
            try jw.write(try std.fmt.allocPrint(arena, "comment add {s}", .{ident}));
        }
        try jw.endArray();
    }
    try telemetry.writeMetaJson(workspace, &jw);
    try jw.endObject();
    return .{ .is_error = false, .json = out.written() };
}

pub fn formatProjectsList(
    arena: std.mem.Allocator,
    body: []const u8,
    team_label: []const u8,
    is_team_scoped: bool,
    limit_val: i64,
    is_mcp: bool,
    actionable_next_only: bool,
    telemetry: rate_limit.RateLimitTelemetry,
    workspace: ?[]const u8,
) !struct { is_error: bool, json: []const u8 } {
    const parsed = try std.json.parseFromSliceLeaky(std.json.Value, arena, body, .{});
    const conn = if (is_team_scoped) blk: {
        const tnodes = getNestedArray(parsed, &.{ "data", "teams", "nodes" }) orelse &.{};
        if (tnodes.len == 0 or tnodes[0] != .object) {
            return .{ .is_error = true, .json = try makeErrJson(arena, !is_mcp, .not_found, try std.fmt.allocPrint(arena, "team not found: {s}", .{team_label}), "run `lebop teams`") };
        }
        break :blk tnodes[0].object.get("projects");
    } else getNested(parsed, &.{ "data", "projects" });

    const nodes = if (conn) |c| getNestedArray(c, &.{"nodes"}) orelse &.{} else &.{};
    const has_more = if (conn) |c| getNestedBool(c, &.{ "pageInfo", "hasNextPage" }) orelse false else false;
    const end_cursor = if (conn) |c| getNestedStr(c, &.{ "pageInfo", "endCursor" }) else null;

    var out: std.Io.Writer.Allocating = .init(arena);
    var jw: std.json.Stringify = .{ .writer = &out.writer };
    try jw.beginObject();
    try jw.objectField("schema_version");
    try jw.write(version.SCHEMA_VERSION);
    try jw.objectField("team");
    try jw.write(team_label);
    try jw.objectField("count");
    try jw.write(nodes.len);
    try jw.objectField("limit");
    try jw.write(limit_val);
    try jw.objectField("has_more");
    try jw.write(has_more);
    try jw.objectField("next_cursor");
    if (has_more and end_cursor != null) try jw.write(end_cursor.?) else try jw.write(null);
    try jw.objectField("truncated");
    try jw.write(has_more);
    try jw.objectField("projects");
    try jw.beginArray();
    for (nodes) |n| {
        if (n != .object) continue;
        const o = n.object;
        try jw.beginObject();
        try jw.objectField("id");
        try jw.write(getStr(o, "id") orelse "");
        try jw.objectField("name");
        try jw.write(getStr(o, "name") orelse "");
        try jw.objectField("description");
        if (getStr(o, "description")) |v| try jw.write(v) else try jw.write(null);
        try jw.objectField("icon");
        if (getStr(o, "icon")) |v| try jw.write(v) else try jw.write(null);
        try jw.objectField("state");
        try jw.write(getNestedStr(n, &.{ "status", "name" }) orelse getStr(o, "state") orelse "");
        if (o.get("status")) |sv| {
            try jw.objectField("status");
            try jw.write(sv);
        }
        try jw.objectField("url");
        try jw.write(getStr(o, "url") orelse "");
        try jw.objectField("updated_at");
        try jw.write(getStr(o, "updatedAt") orelse "");
        try jw.objectField("archived_at");
        if (getStr(o, "archivedAt")) |v| try jw.write(v) else try jw.write(null);
        try jw.endObject();
    }
    try jw.endArray();
    if (has_more and end_cursor != null) {
        try jw.objectField("next");
        try jw.beginArray();
        try jw.write(try std.fmt.allocPrint(arena, "{s} {s}", .{ if (is_mcp) "list_projects cursor=" else "--cursor", end_cursor.? }));
        try jw.endArray();
    } else if (!actionable_next_only) {
        try jw.objectField("next");
        try jw.beginArray();
        if (is_mcp) {
            try jw.write("get_project");
            try jw.write("list_issues");
            try jw.write("fetch_linear_workspace");
        } else {
            try jw.write("project view <id>");
            try jw.write("workspace fetch /projects/<id>");
        }
        try jw.endArray();
    }
    try telemetry.writeMetaJson(workspace, &jw);
    try jw.endObject();
    return .{ .is_error = false, .json = out.written() };
}

pub fn formatProjectGet(
    arena: std.mem.Allocator,
    body: []const u8,
    requested_id: []const u8,
    full_content: bool,
    max_bytes: ?usize,
    is_mcp: bool,
    actionable_next_only: bool,
    telemetry: rate_limit.RateLimitTelemetry,
    workspace: ?[]const u8,
) !struct { is_error: bool, json: []const u8 } {
    const parsed = try std.json.parseFromSliceLeaky(std.json.Value, arena, body, .{});
    const proj_val = getNested(parsed, &.{ "data", "project" });
    if (proj_val == null or proj_val.? != .object) {
        return .{ .is_error = true, .json = try makeErrJson(arena, !is_mcp, .not_found, try std.fmt.allocPrint(arena, "project not found: {s}", .{requested_id}), "verify the project UUID via `list_projects`") };
    }
    const o = proj_val.?.object;
    const raw_content = getStr(o, "content");
    const raw_desc = getStr(o, "description");
    const use_content = raw_content != null and raw_content.?.len > 0;
    const primary_text = if (use_content) raw_content.? else (raw_desc orelse "");
    const applied = content_size.applyPolicy(primary_text, full_content, max_bytes);

    var out: std.Io.Writer.Allocating = .init(arena);
    var jw: std.json.Stringify = .{ .writer = &out.writer };
    try jw.beginObject();
    try jw.objectField("schema_version");
    try jw.write(version.SCHEMA_VERSION);
    try jw.objectField("project");
    try jw.beginObject();
    try jw.objectField("id");
    try jw.write(getStr(o, "id") orelse "");
    try jw.objectField("name");
    try jw.write(getStr(o, "name") orelse "");
    try jw.objectField("description");
    if (use_content) {
        if (raw_desc) |v| try jw.write(v) else try jw.write(null);
    } else if (raw_desc != null) {
        try jw.write(applied.value);
    } else {
        try jw.write(null);
    }
    try jw.objectField("content");
    if (use_content) try jw.write(applied.value) else try jw.write(null);
    try jw.objectField("icon");
    if (getStr(o, "icon")) |v| try jw.write(v) else try jw.write(null);
    try jw.objectField("state");
    try jw.write(getNestedStr(proj_val.?, &.{ "status", "name" }) orelse getStr(o, "state") orelse "");
    if (o.get("status")) |sv| {
        try jw.objectField("status");
        try jw.write(sv);
    }
    try jw.objectField("url");
    try jw.write(getStr(o, "url") orelse "");
    try jw.objectField("updated_at");
    try jw.write(getStr(o, "updatedAt") orelse "");
    try jw.objectField("start_date");
    if (getStr(o, "startDate")) |v| try jw.write(v) else try jw.write(null);
    try jw.objectField("target_date");
    if (getStr(o, "targetDate")) |v| try jw.write(v) else try jw.write(null);
    try jw.objectField("archived_at");
    if (getStr(o, "archivedAt")) |v| try jw.write(v) else try jw.write(null);
    try jw.objectField("teams");
    if (getNestedArray(proj_val.?, &.{ "teams", "nodes" })) |tn| {
        try jw.beginArray();
        for (tn) |t| try jw.write(t);
        try jw.endArray();
    } else {
        try jw.beginArray();
        try jw.endArray();
    }
    try jw.objectField("lead");
    if (o.get("lead")) |lv| try jw.write(lv) else try jw.write(null);
    try jw.endObject();

    try jw.objectField("content");
    try jw.beginObject();
    try jw.objectField(if (use_content) "content_truncated" else "description_truncated");
    try jw.write(applied.truncated);
    try jw.objectField(if (use_content) "content_original_bytes" else "description_original_bytes");
    try jw.write(applied.original_bytes);
    try jw.objectField(if (use_content) "content_limit_bytes" else "description_limit_bytes");
    try jw.write(applied.limit_bytes);
    try jw.objectField("body_source");
    try jw.write(applied.body_source.asString());
    try jw.endObject();

    if (!actionable_next_only or applied.truncated) {
        try jw.objectField("next");
        try jw.beginArray();
        if (applied.truncated) {
            try jw.write(try std.fmt.allocPrint(arena, "{s} {s}", .{ if (is_mcp) "get_project full_content=true id=" else "project view --full-content", requested_id }));
        } else if (is_mcp) {
            try jw.write("list_issues");
            try jw.write("fetch_linear_workspace");
        } else {
            try jw.write(try std.fmt.allocPrint(arena, "workspace fetch /projects/{s}", .{requested_id}));
        }
        try jw.endArray();
    }
    try telemetry.writeMetaJson(workspace, &jw);
    try jw.endObject();
    return .{ .is_error = false, .json = out.written() };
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
