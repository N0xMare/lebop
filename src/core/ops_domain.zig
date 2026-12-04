const std = @import("std");
const version = @import("version.zig");
const errors = @import("errors.zig");
const ops = @import("ops.zig");
const rate_limit = @import("rate_limit.zig");
const ops_initiatives = @import("ops_initiatives.zig");
const ops_crud_extra = @import("ops_crud_extra.zig");
const ops_discovery_extra = @import("ops_discovery_extra.zig");

pub const DomainAction = union(enum) {
    graphql: struct {
        query: []const u8,
        vars_json: ?[]const u8,
        retryable: bool,
        stage: u8,
    },
    done: struct {
        is_error: bool,
        json: []const u8,
    },
};

pub fn gql(query: []const u8, vars_json: ?[]const u8, retryable: bool, stage: u8) DomainAction {
    return .{ .graphql = .{ .query = query, .vars_json = vars_json, .retryable = retryable, .stage = stage } };
}

pub fn start(
    arena: std.mem.Allocator,
    op_id: ops.OpId,
    args: std.json.ObjectMap,
    is_mcp: bool,
    workspace: ?[]const u8,
) !DomainAction {
    if (try ops_initiatives.start(arena, op_id, args, is_mcp)) |a| return a;
    if (try ops_crud_extra.start(arena, op_id, args, is_mcp)) |a| return a;
    if (try ops_discovery_extra.start(arena, op_id, args, is_mcp, workspace)) |a| return a;
    return .{ .done = .{ .is_error = true, .json = try errJson(arena, !is_mcp, .validation_error, "unsupported operation", null) } };
}

pub fn finish(
    arena: std.mem.Allocator,
    op_id: ops.OpId,
    stage: u8,
    args: std.json.ObjectMap,
    body: []const u8,
    is_mcp: bool,
    telemetry: rate_limit.RateLimitTelemetry,
    workspace: ?[]const u8,
) !DomainAction {
    if (try ops_initiatives.finish(arena, op_id, stage, args, body, is_mcp, telemetry, workspace)) |a| return a;
    if (try ops_crud_extra.finish(arena, op_id, stage, args, body, is_mcp, telemetry, workspace)) |a| return a;
    if (try ops_discovery_extra.finish(arena, op_id, stage, args, body, is_mcp, telemetry, workspace)) |a| return a;
    return .{ .done = .{ .is_error = true, .json = try errJson(arena, !is_mcp, .validation_error, "unexpected domain finish", null) } };
}

pub fn idVars(arena: std.mem.Allocator, id: []const u8) ![]const u8 {
    var vo: std.Io.Writer.Allocating = .init(arena);
    var vw: std.json.Stringify = .{ .writer = &vo.writer };
    try vw.beginObject();
    try vw.objectField("id");
    try vw.write(id);
    try vw.endObject();
    return vo.written();
}

pub fn formatMutation(
    arena: std.mem.Allocator,
    body: []const u8,
    mutation_field: []const u8,
    entity_field: ?[]const u8,
    out_key: []const u8,
    is_mcp: bool,
    telemetry: rate_limit.RateLimitTelemetry,
    workspace: ?[]const u8,
) !DomainAction {
    const parsed = try std.json.parseFromSliceLeaky(std.json.Value, arena, body, .{});
    const res = getNested(parsed, &.{ "data", mutation_field });
    if (res == null or res.? != .object) {
        return .{ .done = .{ .is_error = true, .json = try errJson(arena, !is_mcp, .validation_error, try std.fmt.allocPrint(arena, "{s} returned empty payload", .{mutation_field}), null) } };
    }
    if (!(getBool(res.?.object, "success") orelse false)) {
        return .{ .done = .{ .is_error = true, .json = try errJson(arena, !is_mcp, .validation_error, try std.fmt.allocPrint(arena, "Linear rejected {s}", .{mutation_field}), null) } };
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
    return .{ .done = .{ .is_error = false, .json = out.written() } };
}

pub fn formatConnection(
    arena: std.mem.Allocator,
    body: []const u8,
    conn_field: []const u8,
    out_key: []const u8,
    is_mcp: bool,
    telemetry: rate_limit.RateLimitTelemetry,
    workspace: ?[]const u8,
) !DomainAction {
    _ = is_mcp;
    const parsed = try std.json.parseFromSliceLeaky(std.json.Value, arena, body, .{});
    const nodes = getNestedArr(parsed, &.{ "data", conn_field, "nodes" }) orelse &.{};
    const has_more = getNestedBool(parsed, &.{ "data", conn_field, "pageInfo", "hasNextPage" }) orelse false;
    const end_cursor = getNestedStr(parsed, &.{ "data", conn_field, "pageInfo", "endCursor" });
    var out: std.Io.Writer.Allocating = .init(arena);
    var jw: std.json.Stringify = .{ .writer = &out.writer };
    try jw.beginObject();
    try jw.objectField("schema_version");
    try jw.write(version.SCHEMA_VERSION);
    try jw.objectField("count");
    try jw.write(nodes.len);
    try jw.objectField("has_more");
    try jw.write(has_more);
    if (has_more and end_cursor != null) {
        try jw.objectField("next_cursor");
        try jw.write(end_cursor.?);
    }
    try jw.objectField(out_key);
    try jw.beginArray();
    for (nodes) |n| try jw.write(n);
    try jw.endArray();
    try telemetry.writeMetaJson(workspace, &jw);
    try jw.endObject();
    return .{ .done = .{ .is_error = false, .json = out.written() } };
}

pub fn formatSingle(
    arena: std.mem.Allocator,
    body: []const u8,
    root_field: []const u8,
    out_key: []const u8,
    is_mcp: bool,
    telemetry: rate_limit.RateLimitTelemetry,
    workspace: ?[]const u8,
) !DomainAction {
    const parsed = try std.json.parseFromSliceLeaky(std.json.Value, arena, body, .{});
    const val = getNested(parsed, &.{ "data", root_field });
    if (val == null or val.? != .object) {
        return .{ .done = .{ .is_error = true, .json = try errJson(arena, !is_mcp, .not_found, try std.fmt.allocPrint(arena, "{s} not found", .{out_key}), null) } };
    }
    var out: std.Io.Writer.Allocating = .init(arena);
    var jw: std.json.Stringify = .{ .writer = &out.writer };
    try jw.beginObject();
    try jw.objectField("schema_version");
    try jw.write(version.SCHEMA_VERSION);
    try jw.objectField(out_key);
    try jw.write(val.?);
    try telemetry.writeMetaJson(workspace, &jw);
    try jw.endObject();
    return .{ .done = .{ .is_error = false, .json = out.written() } };
}

pub fn errJson(arena: std.mem.Allocator, include_ok: bool, code: errors.Code, msg: []const u8, hint: ?[]const u8) ![]const u8 {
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

pub fn toUpper(arena: std.mem.Allocator, s: []const u8) ![]u8 {
    const buf = try arena.alloc(u8, s.len);
    for (s, 0..) |c, i| buf[i] = std.ascii.toUpper(c);
    return buf;
}

pub fn getStr(obj: std.json.ObjectMap, key: []const u8) ?[]const u8 {
    const v = obj.get(key) orelse return null;
    return if (v == .string) v.string else null;
}

pub fn getBool(obj: std.json.ObjectMap, key: []const u8) ?bool {
    const v = obj.get(key) orelse return null;
    return if (v == .bool) v.bool else null;
}

pub fn getInt(obj: std.json.ObjectMap, key: []const u8) ?i64 {
    const v = obj.get(key) orelse return null;
    return if (v == .integer) v.integer else null;
}

pub fn getNested(root: std.json.Value, path: []const []const u8) ?std.json.Value {
    var cur = root;
    for (path) |seg| {
        if (cur != .object) return null;
        cur = cur.object.get(seg) orelse return null;
    }
    return cur;
}

pub fn getNestedStr(root: std.json.Value, path: []const []const u8) ?[]const u8 {
    const v = getNested(root, path) orelse return null;
    return if (v == .string) v.string else null;
}

pub fn getNestedBool(root: std.json.Value, path: []const []const u8) ?bool {
    const v = getNested(root, path) orelse return null;
    return if (v == .bool) v.bool else null;
}

pub fn getNestedArr(root: std.json.Value, path: []const []const u8) ?[]const std.json.Value {
    const v = getNested(root, path) orelse return null;
    return if (v == .array) v.array.items else null;
}
