const std = @import("std");
const version = @import("version.zig");
const errors = @import("errors.zig");
const content_size = @import("content_size.zig");
const rate_limit = @import("rate_limit.zig");

pub const VIEWER_QUERY =
    \\query Viewer {
    \\  viewer { id name displayName email active admin }
    \\  organization { id name urlKey }
    \\}
;

pub const LIST_USERS_QUERY =
    \\query ListUsers($first: Int!, $after: String) {
    \\  users(first: $first, after: $after) {
    \\    nodes { id name displayName email active admin }
    \\    pageInfo { hasNextPage endCursor }
    \\  }
    \\}
;

pub const LIST_CYCLES_QUERY =
    \\query ListCycles($filter: CycleFilter, $first: Int!, $after: String, $includeArchived: Boolean) {
    \\  cycles(filter: $filter, first: $first, after: $after, includeArchived: $includeArchived) {
    \\    nodes {
    \\      id name description number startsAt endsAt completedAt archivedAt
    \\      isActive isNext isPast isFuture isPrevious
    \\      team { id key name }
    \\    }
    \\    pageInfo { hasNextPage endCursor }
    \\  }
    \\}
;

pub const LIST_LABELS_QUERY =
    \\query ListLabels($filter: IssueLabelFilter, $first: Int!, $after: String) {
    \\  issueLabels(filter: $filter, first: $first, after: $after) {
    \\    nodes { id name color description team { id key name } }
    \\    pageInfo { hasNextPage endCursor }
    \\  }
    \\}
;

pub const CREATE_LABEL_MUTATION =
    \\mutation CreateLabel($input: IssueLabelCreateInput!) {
    \\  issueLabelCreate(input: $input) {
    \\    success
    \\    issueLabel { id name color description team { id key name } }
    \\  }
    \\}
;

pub const DELETE_LABEL_MUTATION =
    \\mutation DeleteLabel($id: String!) {
    \\  issueLabelDelete(id: $id) { success }
    \\}
;

pub const LIST_MILESTONES_QUERY =
    \\query ListMilestones($filter: ProjectMilestoneFilter, $first: Int!, $after: String) {
    \\  projectMilestones(filter: $filter, first: $first, after: $after) {
    \\    nodes { id name description targetDate sortOrder archivedAt project { id name } }
    \\    pageInfo { hasNextPage endCursor }
    \\  }
    \\}
;

pub const CREATE_MILESTONE_MUTATION =
    \\mutation CreateMilestone($input: ProjectMilestoneCreateInput!) {
    \\  projectMilestoneCreate(input: $input) {
    \\    success
    \\    projectMilestone { id name description targetDate sortOrder archivedAt project { id name } }
    \\  }
    \\}
;

pub const LIST_DOCUMENTS_QUERY =
    \\query ListDocuments($filter: DocumentFilter, $first: Int!, $after: String, $includeArchived: Boolean) {
    \\  documents(filter: $filter, first: $first, after: $after, includeArchived: $includeArchived) {
    \\    nodes { id title slugId icon url updatedAt archivedAt project { id name } issue { id identifier title } creator { id name email } }
    \\    pageInfo { hasNextPage endCursor }
    \\  }
    \\}
;

pub const GET_DOCUMENT_QUERY =
    \\query GetDocument($id: String!) {
    \\  document(id: $id) {
    \\    id title slugId icon url content updatedAt archivedAt
    \\    project { id name }
    \\    issue { id identifier title }
    \\    creator { id name email }
    \\  }
    \\}
;

pub const CREATE_DOCUMENT_MUTATION =
    \\mutation CreateDocument($input: DocumentCreateInput!) {
    \\  documentCreate(input: $input) {
    \\    success
    \\    document {
    \\      id title slugId icon url content archivedAt
    \\      project { id name }
    \\      issue { id identifier title }
    \\      creator { id name email }
    \\    }
    \\  }
    \\}
;

pub const LIST_INITIATIVES_QUERY =
    \\query ListInitiatives($filter: InitiativeFilter, $first: Int!, $after: String, $includeArchived: Boolean) {
    \\  initiatives(filter: $filter, first: $first, after: $after, includeArchived: $includeArchived) {
    \\    nodes { id name description status color icon url targetDate archivedAt owner { id name email } }
    \\    pageInfo { hasNextPage endCursor }
    \\  }
    \\}
;

pub const GET_INITIATIVE_BY_FILTER_QUERY =
    \\query GetInitiative($id: ID!) {
    \\  initiatives(filter: { id: { eq: $id } }, includeArchived: true, first: 1) {
    \\    nodes {
    \\      id name description content status color icon url targetDate archivedAt
    \\      owner { id name email }
    \\      projects(first: 50) { nodes { id name status { id name type } } }
    \\    }
    \\  }
    \\}
;

pub const CREATE_RELATION_MUTATION =
    \\mutation CreateRelation($input: IssueRelationCreateInput!) {
    \\  issueRelationCreate(input: $input) {
    \\    success
    \\    issueRelation { id type issue { id identifier } relatedIssue { id identifier } }
    \\  }
    \\}
;

pub const DELETE_RELATION_MUTATION =
    \\mutation DeleteRelation($id: String!) {
    \\  issueRelationDelete(id: $id) { success }
    \\}
;

pub const CREATE_PROJECT_MUTATION =
    \\mutation CreateProject($input: ProjectCreateInput!) {
    \\  projectCreate(input: $input) {
    \\    success
    \\    project { id name description status { id name type } url startDate targetDate }
    \\  }
    \\}
;

pub const UPDATE_PROJECT_MUTATION =
    \\mutation UpdateProject($id: String!, $input: ProjectUpdateInput!) {
    \\  projectUpdate(id: $id, input: $input) {
    \\    success
    \\    project { id name description status { id name type } url startDate targetDate updatedAt }
    \\  }
    \\}
;

pub fn formatTeamGet(
    arena: std.mem.Allocator,
    body: []const u8,
    requested_key: []const u8,
    is_mcp: bool,
    telemetry: rate_limit.RateLimitTelemetry,
    workspace: ?[]const u8,
) !struct { is_error: bool, json: []const u8 } {
    const parsed = try std.json.parseFromSliceLeaky(std.json.Value, arena, body, .{});
    const nodes = getNestedArray(parsed, &.{ "data", "teams", "nodes" }) orelse &.{};
    if (nodes.len == 0 or nodes[0] != .object) {
        return .{
            .is_error = true,
            .json = try makeErrJson(arena, !is_mcp, .not_found, try std.fmt.allocPrint(arena, "team not found: {s}", .{requested_key}), "run `lebop teams` to list available team keys"),
        };
    }
    const t = nodes[0];
    const to = t.object;
    var out: std.Io.Writer.Allocating = .init(arena);
    var jw: std.json.Stringify = .{ .writer = &out.writer };
    try jw.beginObject();
    try jw.objectField("schema_version");
    try jw.write(version.SCHEMA_VERSION);
    try jw.objectField("team");
    try jw.beginObject();
    try jw.objectField("id");
    try jw.write(getStr(to, "id") orelse "");
    try jw.objectField("key");
    try jw.write(getStr(to, "key") orelse "");
    try jw.objectField("name");
    try jw.write(getStr(to, "name") orelse "");
    try jw.objectField("states");
    try writeNodeArray(getNestedArray(t, &.{ "states", "nodes" }), &jw);
    try jw.objectField("labels");
    try writeNodeArray(getNestedArray(t, &.{ "labels", "nodes" }), &jw);
    try jw.objectField("projects");
    try writeNodeArray(getNestedArray(t, &.{ "projects", "nodes" }), &jw);
    try jw.endObject();
    try telemetry.writeMetaJson(workspace, &jw);
    try jw.endObject();
    return .{ .is_error = false, .json = out.written() };
}

pub fn formatViewer(
    arena: std.mem.Allocator,
    body: []const u8,
    telemetry: rate_limit.RateLimitTelemetry,
    workspace: ?[]const u8,
) ![]const u8 {
    const parsed = try std.json.parseFromSliceLeaky(std.json.Value, arena, body, .{});
    var out: std.Io.Writer.Allocating = .init(arena);
    var jw: std.json.Stringify = .{ .writer = &out.writer };
    try jw.beginObject();
    try jw.objectField("schema_version");
    try jw.write(version.SCHEMA_VERSION);
    try jw.objectField("viewer");
    if (getNested(parsed, &.{ "data", "viewer" })) |v| try jw.write(v) else try jw.write(null);
    try jw.objectField("organization");
    if (getNested(parsed, &.{ "data", "organization" })) |o| try jw.write(o) else try jw.write(null);
    try telemetry.writeMetaJson(workspace, &jw);
    try jw.endObject();
    return out.written();
}

/// Generic paginated connection formatter (`users`, `cycles`, `issueLabels`, `projectMilestones`, `documents`, `initiatives`).
pub fn formatConnectionList(
    arena: std.mem.Allocator,
    body: []const u8,
    gql_field: []const u8,
    out_array_key: []const u8,
    telemetry: rate_limit.RateLimitTelemetry,
    workspace: ?[]const u8,
) ![]const u8 {
    const parsed = try std.json.parseFromSliceLeaky(std.json.Value, arena, body, .{});
    const conn = getNested(parsed, &.{ "data", gql_field });
    const nodes = if (conn) |c| getNestedArray(c, &.{"nodes"}) orelse &.{} else &.{};
    const has_more = if (conn) |c| getNestedBool(c, &.{ "pageInfo", "hasNextPage" }) orelse false else false;
    const end_cursor = if (conn) |c| getNestedStr(c, &.{ "pageInfo", "endCursor" }) else null;

    var out: std.Io.Writer.Allocating = .init(arena);
    var jw: std.json.Stringify = .{ .writer = &out.writer };
    try jw.beginObject();
    try jw.objectField("schema_version");
    try jw.write(version.SCHEMA_VERSION);
    try jw.objectField("count");
    try jw.write(nodes.len);
    try jw.objectField("has_more");
    try jw.write(has_more);
    try jw.objectField("next_cursor");
    if (has_more and end_cursor != null) try jw.write(end_cursor.?) else try jw.write(null);
    try jw.objectField(out_array_key);
    try writeNodeArray(nodes, &jw);
    try telemetry.writeMetaJson(workspace, &jw);
    try jw.endObject();
    return out.written();
}

pub fn formatDocumentGet(
    arena: std.mem.Allocator,
    body: []const u8,
    requested_id: []const u8,
    full_content: bool,
    max_bytes: ?usize,
    is_mcp: bool,
    telemetry: rate_limit.RateLimitTelemetry,
    workspace: ?[]const u8,
) !struct { is_error: bool, json: []const u8 } {
    const parsed = try std.json.parseFromSliceLeaky(std.json.Value, arena, body, .{});
    const doc = getNested(parsed, &.{ "data", "document" });
    if (doc == null or doc.? != .object) {
        return .{
            .is_error = true,
            .json = try makeErrJson(arena, !is_mcp, .not_found, try std.fmt.allocPrint(arena, "document not found: {s}", .{requested_id}), "run `lebop docs` to discover document UUIDs"),
        };
    }
    const o = doc.?.object;
    const raw_c = getStr(o, "content") orelse "";
    const applied = content_size.applyPolicy(raw_c, full_content, max_bytes);

    var out: std.Io.Writer.Allocating = .init(arena);
    var jw: std.json.Stringify = .{ .writer = &out.writer };
    try jw.beginObject();
    try jw.objectField("schema_version");
    try jw.write(version.SCHEMA_VERSION);
    try jw.objectField("document");
    try jw.beginObject();
    try jw.objectField("id");
    try jw.write(getStr(o, "id") orelse "");
    try jw.objectField("title");
    try jw.write(getStr(o, "title") orelse "");
    try jw.objectField("url");
    try jw.write(getStr(o, "url") orelse "");
    try jw.objectField("updated_at");
    try jw.write(getStr(o, "updatedAt") orelse "");
    try jw.objectField("project");
    if (o.get("project")) |pv| try jw.write(pv) else try jw.write(null);
    try jw.objectField("issue");
    if (o.get("issue")) |iv| try jw.write(iv) else try jw.write(null);
    try jw.objectField("content");
    try jw.write(applied.value);
    try jw.endObject();
    try jw.objectField("content");
    try jw.beginObject();
    try jw.objectField("content_truncated");
    try jw.write(applied.truncated);
    try jw.objectField("content_original_bytes");
    try jw.write(applied.original_bytes);
    try jw.objectField("content_limit_bytes");
    try jw.write(applied.limit_bytes);
    try jw.endObject();
    try telemetry.writeMetaJson(workspace, &jw);
    try jw.endObject();
    return .{ .is_error = false, .json = out.written() };
}

pub fn formatInitiativeGet(
    arena: std.mem.Allocator,
    body: []const u8,
    requested_id: []const u8,
    is_mcp: bool,
    telemetry: rate_limit.RateLimitTelemetry,
    workspace: ?[]const u8,
) !struct { is_error: bool, json: []const u8 } {
    const parsed = try std.json.parseFromSliceLeaky(std.json.Value, arena, body, .{});
    const nodes = getNestedArray(parsed, &.{ "data", "initiatives", "nodes" }) orelse &.{};
    if (nodes.len == 0 or nodes[0] != .object) {
        return .{
            .is_error = true,
            .json = try makeErrJson(arena, !is_mcp, .not_found, try std.fmt.allocPrint(arena, "initiative not found: {s}", .{requested_id}), "run `lebop initiatives` to list initiative UUIDs"),
        };
    }
    var out: std.Io.Writer.Allocating = .init(arena);
    var jw: std.json.Stringify = .{ .writer = &out.writer };
    try jw.beginObject();
    try jw.objectField("schema_version");
    try jw.write(version.SCHEMA_VERSION);
    try jw.objectField("initiative");
    try jw.write(nodes[0]);
    try telemetry.writeMetaJson(workspace, &jw);
    try jw.endObject();
    return .{ .is_error = false, .json = out.written() };
}

pub fn formatEntityMutation(
    arena: std.mem.Allocator,
    body: []const u8,
    mutation_field: []const u8,
    entity_field: ?[]const u8,
    out_key: []const u8,
    is_mcp: bool,
    telemetry: rate_limit.RateLimitTelemetry,
    workspace: ?[]const u8,
) !struct { is_error: bool, json: []const u8 } {
    const parsed = try std.json.parseFromSliceLeaky(std.json.Value, arena, body, .{});
    const res = getNested(parsed, &.{ "data", mutation_field });
    if (res == null or res.? != .object) {
        return .{
            .is_error = true,
            .json = try makeErrJson(arena, !is_mcp, .validation_error, try std.fmt.allocPrint(arena, "{s} returned empty payload", .{mutation_field}), null),
        };
    }
    const ok = getBool(res.?.object, "success") orelse false;
    if (!ok) {
        return .{
            .is_error = true,
            .json = try makeErrJson(arena, !is_mcp, .validation_error, try std.fmt.allocPrint(arena, "Linear rejected {s}", .{mutation_field}), null),
        };
    }
    var out: std.Io.Writer.Allocating = .init(arena);
    var jw: std.json.Stringify = .{ .writer = &out.writer };
    try jw.beginObject();
    try jw.objectField("schema_version");
    try jw.write(version.SCHEMA_VERSION);
    try jw.objectField("success");
    try jw.write(true);
    if (entity_field) |ef| {
        if (res.?.object.get(ef)) |ev| {
            try jw.objectField(out_key);
            try jw.write(ev);
        }
    }
    try telemetry.writeMetaJson(workspace, &jw);
    try jw.endObject();
    return .{ .is_error = false, .json = out.written() };
}

fn writeNodeArray(nodes_opt: ?[]const std.json.Value, jw: *std.json.Stringify) !void {
    try jw.beginArray();
    if (nodes_opt) |nodes| {
        for (nodes) |n| try jw.write(n);
    }
    try jw.endArray();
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

test "formatConnectionList and formatEntityMutation preserve schema_version 2" {
    var arena_impl = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_impl.deinit();
    const arena = arena_impl.allocator();

    const list_json = try formatConnectionList(
        arena,
        "{\"data\":{\"users\":{\"nodes\":[{\"id\":\"u1\",\"name\":\"Ada\"}],\"pageInfo\":{\"hasNextPage\":false,\"endCursor\":null}}}}",
        "users",
        "users",
        .{},
        "ws",
    );
    try std.testing.expect(std.mem.startsWith(u8, list_json, "{\"schema_version\":2,"));
    try std.testing.expect(std.mem.find(u8, list_json, "\"Ada\"") != null);

    const mut_res = try formatEntityMutation(
        arena,
        "{\"data\":{\"issueLabelCreate\":{\"success\":true,\"issueLabel\":{\"id\":\"l1\",\"name\":\"bug\"}}}}",
        "issueLabelCreate",
        "issueLabel",
        "label",
        false,
        .{},
        "ws",
    );
    try std.testing.expect(!mut_res.is_error);
    try std.testing.expect(std.mem.find(u8, mut_res.json, "\"bug\"") != null);
}
