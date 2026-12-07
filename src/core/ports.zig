const std = @import("std");
const json_util = @import("json_util.zig");

pub const MAX_SESSION_STEPS: u16 = 64;
pub const MAX_BATCH_SIZE: usize = 50;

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

/// Typed Zig-native Sans-IO effect emitted by a session step.
pub const Effect = union(enum) {
    http_batch: []const HttpRequest,
    sleep_ms: u32,
    done: []const u8,
    err: []const u8,
};

/// Typed Zig-native Sans-IO input fed into a session step.
pub const StepInput = union(enum) {
    start,
    slept: struct {
        now_ms: i64 = 0,
    },
    http_responses: struct {
        responses: []const HttpResponse,
        now_ms: i64 = 0,
    },
};

/// Serialize any typed `Effect` into the Step ABI wire JSON format.
pub fn writeEffectJson(allocator: std.mem.Allocator, effect: Effect) ![]u8 {
    return switch (effect) {
        .http_batch => |reqs| writeHttpBatchEffectJson(allocator, reqs),
        .sleep_ms => |ms| writeSleepEffectJson(allocator, ms),
        .done => |payload| writeTerminalEffectJson(allocator, false, payload),
        .err => |payload| writeTerminalEffectJson(allocator, true, payload),
    };
}

/// Serialize an `http_batch` effect JSON for the Step ABI.
pub fn writeHttpBatchEffectJson(
    allocator: std.mem.Allocator,
    requests: []const HttpRequest,
) ![]u8 {
    std.debug.assert(requests.len <= MAX_BATCH_SIZE);
    var out: std.Io.Writer.Allocating = .init(allocator);
    errdefer out.deinit();
    var jw: std.json.Stringify = .{ .writer = &out.writer };
    var ow = json_util.ObjWriter.init(&jw);
    try jw.beginObject();
    try ow.kvStr("kind", "http_batch");
    try jw.objectField("requests");
    try jw.beginArray();
    for (requests) |req| {
        std.debug.assert(req.method.len > 0);
        std.debug.assert(req.url.len > 0);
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

/// Serialize a `sleep` effect JSON for retry / rate-limit backoff (zero `std.fmt` monomorphization).
pub fn writeSleepEffectJson(allocator: std.mem.Allocator, duration_ms: u32) std.mem.Allocator.Error![]u8 {
    var num_buf: [24]u8 = undefined;
    const ms_str = json_util.fmtUintBuf(&num_buf, duration_ms);
    return json_util.concatSlices(allocator, &.{ "{\"kind\":\"sleep\",\"duration_ms\":", ms_str, "}" });
}

/// Serialize a terminal `done` or `error` effect wrapping raw payload JSON.
pub fn writeTerminalEffectJson(
    allocator: std.mem.Allocator,
    is_error: bool,
    payload_raw_json: []const u8,
) ![]u8 {
    std.debug.assert(payload_raw_json.len > 0);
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
    const reqs = [_]HttpRequest{.{
        .id = 7,
        .method = "POST",
        .url = "https://api.linear.app/graphql",
        .headers = &.{.{ .name = "Content-Type", .value = "application/json" }},
        .body = "{\"query\":\"{}\"}",
    }};
    const batch = try writeHttpBatchEffectJson(gpa, &reqs);
    defer gpa.free(batch);
    try std.testing.expectEqualStrings(
        "{\"kind\":\"http_batch\",\"requests\":[{\"id\":7,\"method\":\"POST\",\"url\":\"https://api.linear.app/graphql\",\"headers\":[{\"name\":\"Content-Type\",\"value\":\"application/json\"}],\"body\":\"{\\\"query\\\":\\\"{}\\\"}\"}]}",
        batch,
    );

    const sleep_json = try writeSleepEffectJson(gpa, 250);
    defer gpa.free(sleep_json);
    try std.testing.expectEqualStrings("{\"kind\":\"sleep\",\"duration_ms\":250}", sleep_json);

    const sleep_zero = try writeSleepEffectJson(gpa, 0);
    defer gpa.free(sleep_zero);
    try std.testing.expectEqualStrings("{\"kind\":\"sleep\",\"duration_ms\":0}", sleep_zero);

    const done_json = try writeTerminalEffectJson(gpa, false, "{\"ok\":true}");
    defer gpa.free(done_json);
    try std.testing.expectEqualStrings("{\"kind\":\"done\",\"payload\":{\"ok\":true}}", done_json);

    const err_json = try writeTerminalEffectJson(gpa, true, "{\"ok\":false}");
    defer gpa.free(err_json);
    try std.testing.expectEqualStrings("{\"kind\":\"error\",\"payload\":{\"ok\":false}}", err_json);

    // Typed Effect + writeEffectJson round-trip across all variants.
    const e_batch = try writeEffectJson(gpa, .{ .http_batch = &reqs });
    defer gpa.free(e_batch);
    try std.testing.expectEqualStrings(batch, e_batch);

    const e_sleep = try writeEffectJson(gpa, .{ .sleep_ms = 250 });
    defer gpa.free(e_sleep);
    try std.testing.expectEqualStrings(sleep_json, e_sleep);

    const e_done = try writeEffectJson(gpa, .{ .done = "{\"ok\":true}" });
    defer gpa.free(e_done);
    try std.testing.expectEqualStrings(done_json, e_done);

    const e_err = try writeEffectJson(gpa, .{ .err = "{\"ok\":false}" });
    defer gpa.free(e_err);
    try std.testing.expectEqualStrings(err_json, e_err);

    // StepInput typed union defaults.
    const s0: StepInput = .start;
    const s1: StepInput = .{ .slept = .{ .now_ms = 1234 } };
    const s2: StepInput = .{ .http_responses = .{ .responses = &.{.{ .id = 7, .status = 200 }}, .now_ms = 5678 } };
    try std.testing.expect(s0 == .start);
    try std.testing.expectEqual(@as(i64, 1234), s1.slept.now_ms);
    try std.testing.expectEqual(@as(u16, 200), s2.http_responses.responses[0].status);
    try std.testing.expectEqual(@as(u16, 64), MAX_SESSION_STEPS);
    try std.testing.expectEqual(@as(usize, 50), MAX_BATCH_SIZE);
}
