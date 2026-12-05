const std = @import("std");
const json_util = @import("json_util.zig");

pub const Header = struct {
    name: []const u8,
    value: []const u8,
};

pub const HttpRequest = struct {
    id: u32,
    method: []const u8 = "POST",
    url: []const u8,
    headers: []const Header = &.{},
    body: ?[]const u8 = null,
};

pub const HttpResponse = struct {
    id: u32,
    status: u16,
    headers: []const Header = &.{},
    body: []const u8 = "",
    network_error: ?[]const u8 = null,
};

/// Serialize an `http_batch` effect JSON for the Step ABI.
pub fn writeHttpBatchEffectJson(
    allocator: std.mem.Allocator,
    requests: []const HttpRequest,
) ![]u8 {
    var out: std.Io.Writer.Allocating = .init(allocator);
    errdefer out.deinit();
    var jw: std.json.Stringify = .{ .writer = &out.writer };
    var ow = json_util.ObjWriter.init(&jw);
    try jw.beginObject();
    try ow.kvStr("kind", "http_batch");
    try jw.objectField("requests");
    try jw.beginArray();
    for (requests) |req| {
        try jw.beginObject();
        try ow.kvUsize("id", req.id);
        try ow.kvStr("method", req.method);
        try ow.kvStr("url", req.url);
        try jw.objectField("headers");
        try jw.beginArray();
        for (req.headers) |h| {
            try jw.beginObject();
            try ow.kvStr("name", h.name);
            try ow.kvStr("value", h.value);
            try jw.endObject();
        }
        try jw.endArray();
        try ow.kvOptStr("body", req.body);
        try jw.endObject();
    }
    try jw.endArray();
    try jw.endObject();
    return out.toOwnedSlice();
}

/// Serialize a `sleep` effect JSON for retry / rate-limit backoff.
pub fn writeSleepEffectJson(allocator: std.mem.Allocator, duration_ms: u32) ![]u8 {
    return std.fmt.allocPrint(allocator, "{{\"kind\":\"sleep\",\"duration_ms\":{d}}}", .{duration_ms});
}

/// Serialize a terminal `done` or `error` effect wrapping raw payload JSON.
pub fn writeTerminalEffectJson(
    allocator: std.mem.Allocator,
    is_error: bool,
    payload_raw_json: []const u8,
) ![]u8 {
    var out: std.Io.Writer.Allocating = .init(allocator);
    errdefer out.deinit();
    var jw: std.json.Stringify = .{ .writer = &out.writer };
    var ow = json_util.ObjWriter.init(&jw);
    try jw.beginObject();
    try ow.kvStr("kind", if (is_error) "error" else "done");
    try ow.kvRaw("payload", payload_raw_json);
    try jw.endObject();
    return out.toOwnedSlice();
}

test "ports effect JSON writers serialize http_batch, sleep, and terminal effects" {
    const gpa = std.testing.allocator;
    const batch = try writeHttpBatchEffectJson(gpa, &.{.{
        .id = 7,
        .method = "POST",
        .url = "https://api.linear.app/graphql",
        .headers = &.{.{ .name = "Content-Type", .value = "application/json" }},
        .body = "{\"query\":\"{}\"}",
    }});
    defer gpa.free(batch);
    try std.testing.expectEqualStrings(
        "{\"kind\":\"http_batch\",\"requests\":[{\"id\":7,\"method\":\"POST\",\"url\":\"https://api.linear.app/graphql\",\"headers\":[{\"name\":\"Content-Type\",\"value\":\"application/json\"}],\"body\":\"{\\\"query\\\":\\\"{}\\\"}\"}]}",
        batch,
    );

    const sleep_json = try writeSleepEffectJson(gpa, 250);
    defer gpa.free(sleep_json);
    try std.testing.expectEqualStrings("{\"kind\":\"sleep\",\"duration_ms\":250}", sleep_json);

    const done_json = try writeTerminalEffectJson(gpa, false, "{\"ok\":true}");
    defer gpa.free(done_json);
    try std.testing.expectEqualStrings("{\"kind\":\"done\",\"payload\":{\"ok\":true}}", done_json);

    const err_json = try writeTerminalEffectJson(gpa, true, "{\"ok\":false}");
    defer gpa.free(err_json);
    try std.testing.expectEqualStrings("{\"kind\":\"error\",\"payload\":{\"ok\":false}}", err_json);
}
