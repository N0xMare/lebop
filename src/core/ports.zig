const std = @import("std");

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

/// Effect yielded by `Session.step()` to the host driver (native Zig or Cloudflare Worker JS).
pub const EffectKind = enum {
    done,
    @"error",
    http_batch,
    sleep,
};

/// Serialize an `http_batch` effect JSON for the Step ABI.
pub fn writeHttpBatchEffectJson(
    allocator: std.mem.Allocator,
    requests: []const HttpRequest,
) ![]u8 {
    var out: std.Io.Writer.Allocating = .init(allocator);
    errdefer out.deinit();
    var jw: std.json.Stringify = .{ .writer = &out.writer };
    try jw.beginObject();
    try jw.objectField("kind");
    try jw.write("http_batch");
    try jw.objectField("requests");
    try jw.beginArray();
    for (requests) |req| {
        try jw.beginObject();
        try jw.objectField("id");
        try jw.write(req.id);
        try jw.objectField("method");
        try jw.write(req.method);
        try jw.objectField("url");
        try jw.write(req.url);
        try jw.objectField("headers");
        try jw.beginArray();
        for (req.headers) |h| {
            try jw.beginObject();
            try jw.objectField("name");
            try jw.write(h.name);
            try jw.objectField("value");
            try jw.write(h.value);
            try jw.endObject();
        }
        try jw.endArray();
        if (req.body) |b| {
            try jw.objectField("body");
            try jw.write(b);
        }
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
    try jw.beginObject();
    try jw.objectField("kind");
    try jw.write(if (is_error) "error" else "done");
    try jw.objectField("payload");
    try jw.beginWriteRaw();
    try jw.writer.writeAll(payload_raw_json);
    jw.endWriteRaw();
    try jw.endObject();
    return out.toOwnedSlice();
}
