const std = @import("std");

/// Structured lebop error taxonomy matching v0.1.1 wire codes.
pub const Code = enum {
    auth_error,
    config_error,
    validation_error,
    invalid_arguments,
    cas_error,
    network_error,
    rate_limit_error,
    permission_error,
    not_found,
    unknown,

    pub fn asString(self: Code) []const u8 {
        return @tagName(self);
    }
};

pub const IssueDetail = struct {
    code: []const u8,
    path: []const []const u8 = &.{},
    message: []const u8,
};

pub const LebopError = struct {
    code: Code,
    message: []const u8,
    hint: ?[]const u8 = null,
    issues: []const IssueDetail = &.{},
    details_json: ?[]const u8 = null,
};

pub fn make(code: Code, message: []const u8, hint: ?[]const u8) LebopError {
    return .{
        .code = code,
        .message = message,
        .hint = hint,
    };
}

pub fn invalidArguments(
    message: []const u8,
    issues: []const IssueDetail,
    hint: ?[]const u8,
) LebopError {
    return .{
        .code = .invalid_arguments,
        .message = message,
        .hint = hint,
        .issues = issues,
    };
}

/// Write a `LebopError` as JSON object `{code, message, hint?, issues?, details?}`.
pub fn writeErrorObjectJson(err: LebopError, jw: *std.json.Stringify) !void {
    try jw.beginObject();
    try jw.objectField("code");
    try jw.write(err.code.asString());
    try jw.objectField("message");
    try jw.write(err.message);
    if (err.hint) |h| {
        try jw.objectField("hint");
        try jw.write(h);
    }
    if (err.issues.len > 0) {
        try jw.objectField("issues");
        try jw.beginArray();
        for (err.issues) |iss| {
            try jw.beginObject();
            try jw.objectField("code");
            try jw.write(iss.code);
            try jw.objectField("path");
            try jw.beginArray();
            for (iss.path) |seg| try jw.write(seg);
            try jw.endArray();
            try jw.objectField("message");
            try jw.write(iss.message);
            try jw.endObject();
        }
        try jw.endArray();
    }
    if (err.details_json) |raw| {
        try jw.objectField("details");
        try jw.beginWriteRaw();
        try jw.writer.writeAll(raw);
        jw.endWriteRaw();
    }
    try jw.endObject();
}

test "writeErrorObjectJson emits stable error taxonomy" {
    const gpa = std.testing.allocator;
    var out: std.Io.Writer.Allocating = .init(gpa);
    defer out.deinit();

    var jw: std.json.Stringify = .{ .writer = &out.writer };
    const issues = [_]IssueDetail{.{
        .code = "unrecognized_keys",
        .path = &.{"bogus"},
        .message = "Unrecognized key: \"bogus\"",
    }};
    try writeErrorObjectJson(invalidArguments("Invalid arguments for tool get_issue", &issues, "remove unknown keys"), &jw);

    const written = out.written();
    try std.testing.expect(std.mem.find(u8, written, "\"code\":\"invalid_arguments\"") != null);
    try std.testing.expect(std.mem.find(u8, written, "\"unrecognized_keys\"") != null);
    try std.testing.expect(std.mem.find(u8, written, "\"hint\":\"remove unknown keys\"") != null);
}
