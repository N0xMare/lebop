const std = @import("std");
const errors = @import("errors.zig");

/// Format Linear's `Authorization` header:
/// - Personal API Keys (`lin_api_...`) are sent raw without `Bearer `.
/// - OAuth / Bearer tokens get `Bearer ` prepended unless already present.
pub fn formatAuthHeader(allocator: std.mem.Allocator, token: []const u8) ![]u8 {
    const trimmed = std.mem.trim(u8, token, " \t\r\n");
    if (std.mem.startsWith(u8, trimmed, "lin_api_") or std.mem.startsWith(u8, trimmed, "Bearer ")) {
        return allocator.dupe(u8, trimmed);
    }
    return std.fmt.allocPrint(allocator, "Bearer {s}", .{trimmed});
}

/// Build JSON POST body `{"query": "...", "variables": ...}`.
pub fn buildRequestBody(
    allocator: std.mem.Allocator,
    query: []const u8,
    variables_raw_json: ?[]const u8,
) ![]u8 {
    var out: std.Io.Writer.Allocating = .init(allocator);
    errdefer out.deinit();
    var jw: std.json.Stringify = .{ .writer = &out.writer };
    try jw.beginObject();
    try jw.objectField("query");
    try jw.write(query);
    if (variables_raw_json) |vars| {
        try jw.objectField("variables");
        try jw.beginWriteRaw();
        try jw.writer.writeAll(vars);
        jw.endWriteRaw();
    }
    try jw.endObject();
    return out.toOwnedSlice();
}

pub const RetryClass = enum {
    none,
    rate_limit,
    transient,
};

pub const GraphqlErrorInfo = struct {
    err: errors.LebopError,
    retry_class: RetryClass,
};

/// Classify an HTTP status + GraphQL response body into a structured LebopError + retry bucket.
pub fn classifyResponseError(
    allocator: std.mem.Allocator,
    status: u16,
    body: []const u8,
) !?GraphqlErrorInfo {
    if (status == 429) {
        return .{
            .err = errors.make(.rate_limit_error, "Linear API returned HTTP 429 Too Many Requests", "wait briefly and retry, or reduce request fanout"),
            .retry_class = .rate_limit,
        };
    }
    if (status == 401) {
        return .{
            .err = errors.make(.auth_error, "Linear authentication failed (HTTP 401)", "check your Linear API key or run `lebop auth login`"),
            .retry_class = .none,
        };
    }
    if (status == 403) {
        return .{
            .err = errors.make(.permission_error, "Linear rejected the request (HTTP 403)", "verify your token has permission for this workspace/team"),
            .retry_class = .none,
        };
    }
    if (status >= 500) {
        const msg = try std.fmt.allocPrint(allocator, "Linear API transient HTTP {d}", .{status});
        return .{
            .err = errors.make(.network_error, msg, "check your connection and retry"),
            .retry_class = .transient,
        };
    }

    // Parse body to check for GraphQL `errors[]` array (Linear often returns HTTP 200 or 400 with GraphQL errors).
    var parsed = std.json.parseFromSlice(std.json.Value, allocator, body, .{}) catch {
        if (status >= 400) {
            const msg = try std.fmt.allocPrint(allocator, "Linear API returned HTTP {d} with non-JSON body", .{status});
            return .{
                .err = errors.make(.network_error, msg, null),
                .retry_class = .none,
            };
        }
        return null;
    };
    defer parsed.deinit();

    if (parsed.value != .object) return null;
    const errs_val = parsed.value.object.get("errors") orelse {
        if (status >= 400) {
            const msg = try std.fmt.allocPrint(allocator, "Linear API returned HTTP {d}", .{status});
            return .{ .err = errors.make(.validation_error, msg, null), .retry_class = .none };
        }
        return null;
    };
    if (errs_val != .array or errs_val.array.items.len == 0) return null;

    const first = errs_val.array.items[0];
    if (first != .object) {
        return .{
            .err = errors.make(.unknown, "GraphQL request returned errors", null),
            .retry_class = .none,
        };
    }

    const msg_raw = if (first.object.get("message")) |mv| (if (mv == .string) mv.string else "GraphQL error") else "GraphQL error";
    const msg = try allocator.dupe(u8, msg_raw);

    var ext_code: ?[]const u8 = null;
    if (first.object.get("extensions")) |ev| {
        if (ev == .object) {
            if (ev.object.get("code")) |cv| {
                if (cv == .string) ext_code = cv.string;
            }
        }
    }

    if (ext_code) |c| {
        if (std.ascii.eqlIgnoreCase(c, "RATELIMITED") or std.ascii.eqlIgnoreCase(c, "RATE_LIMITED") or std.ascii.eqlIgnoreCase(c, "TOO_MANY_REQUESTS")) {
            return .{ .err = errors.make(.rate_limit_error, msg, "wait for Linear rate limit reset and retry"), .retry_class = .rate_limit };
        }
        if (std.ascii.eqlIgnoreCase(c, "AUTHENTICATION_ERROR") or std.ascii.eqlIgnoreCase(c, "UNAUTHENTICATED")) {
            return .{ .err = errors.make(.auth_error, msg, "check your Linear API token"), .retry_class = .none };
        }
        if (std.ascii.eqlIgnoreCase(c, "FORBIDDEN")) {
            return .{ .err = errors.make(.permission_error, msg, null), .retry_class = .none };
        }
        if (std.ascii.eqlIgnoreCase(c, "ENTITY_NOT_FOUND") or std.ascii.eqlIgnoreCase(c, "NOT_FOUND")) {
            return .{ .err = errors.make(.not_found, msg, "verify the identifier or UUID exists in this workspace"), .retry_class = .none };
        }
        if (std.ascii.eqlIgnoreCase(c, "INTERNAL_SERVER_ERROR") or std.ascii.eqlIgnoreCase(c, "INTERNALERROR") or std.ascii.eqlIgnoreCase(c, "NETWORKERROR")) {
            return .{ .err = errors.make(.network_error, msg, "retry the request"), .retry_class = .transient };
        }
    }

    // Fallback message matching for Entity not found
    if (std.mem.find(u8, msg, "Entity not found") != null or std.mem.find(u8, msg, "not found") != null) {
        return .{ .err = errors.make(.not_found, msg, "verify the identifier or UUID exists"), .retry_class = .none };
    }

    return .{
        .err = errors.make(.validation_error, msg, null),
        .retry_class = .none,
    };
}

/// Validate a Linear issue identifier (`TEAM-123` or UUID) to prevent GraphQL alias injection.
pub fn isSafeIssueIdentifier(s: []const u8) bool {
    if (s.len == 0 or s.len > 64) return false;
    if (isUuid(s)) return true;
    const dash = std.mem.findScalar(u8, s, '-') orelse return false;
    const prefix = s[0..dash];
    const num = s[dash + 1 ..];
    if (prefix.len == 0 or num.len == 0) return false;
    for (prefix) |ch| {
        if (!(std.ascii.isAlphanumeric(ch) or ch == '_')) return false;
    }
    for (num) |ch| {
        if (!std.ascii.isDigit(ch)) return false;
    }
    return true;
}

pub fn isUuid(s: []const u8) bool {
    if (s.len != 36) return false;
    for (s, 0..) |ch, i| {
        if (i == 8 or i == 13 or i == 18 or i == 23) {
            if (ch != '-') return false;
        } else if (!std.ascii.isHex(ch)) {
            return false;
        }
    }
    return true;
}

test "formatAuthHeader distinguishes PAK vs OAuth Bearer" {
    const gpa = std.testing.allocator;
    const pak = try formatAuthHeader(gpa, "lin_api_abc123");
    defer gpa.free(pak);
    try std.testing.expectEqualStrings("lin_api_abc123", pak);

    const oauth = try formatAuthHeader(gpa, "oauth_tok_xyz");
    defer gpa.free(oauth);
    try std.testing.expectEqualStrings("Bearer oauth_tok_xyz", oauth);
}

test "isSafeIssueIdentifier validates TEAM-123 and UUIDs" {
    try std.testing.expect(isSafeIssueIdentifier("LEB-42"));
    try std.testing.expect(isSafeIssueIdentifier("550e8400-e29b-41d4-a716-446655440000"));
    try std.testing.expect(!isSafeIssueIdentifier("LEB-42\" } mutation {"));
    try std.testing.expect(!isSafeIssueIdentifier(""));
}
