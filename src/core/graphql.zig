const std = @import("std");
const errors = @import("errors.zig");
const json_util = @import("json_util.zig");

/// Comptime GraphQL query/mutation whitespace minifier.
/// Strips newlines/indentation and redundant spaces around punctuation (`{`, `}`, `(`, `)`, `:`, `,`),
/// preserving string literals intact and keeping single spaces between identifiers/tokens.
pub inline fn minifyGql(comptime src: []const u8) []const u8 {
    comptime {
        @setEvalBranchQuota(100_000);
        var buf: [src.len]u8 = undefined;
        var out_len: usize = 0;
        var in_str = false;
        var esc = false;
        var pending_space = false;

        for (src) |ch| {
            if (in_str) {
                buf[out_len] = ch;
                out_len += 1;
                if (esc) {
                    esc = false;
                } else if (ch == '\\') {
                    esc = true;
                } else if (ch == '"') {
                    in_str = false;
                }
                continue;
            }
            if (ch == ' ' or ch == '\t' or ch == '\n' or ch == '\r') {
                if (out_len > 0) pending_space = true;
                continue;
            }
            if (ch == '"') {
                if (pending_space and needsSpaceBefore(buf[out_len - 1], ch)) {
                    buf[out_len] = ' ';
                    out_len += 1;
                }
                pending_space = false;
                buf[out_len] = ch;
                out_len += 1;
                in_str = true;
                continue;
            }
            if (pending_space and needsSpaceBefore(buf[out_len - 1], ch)) {
                buf[out_len] = ' ';
                out_len += 1;
            }
            pending_space = false;
            buf[out_len] = ch;
            out_len += 1;
        }
        const final = buf[0..out_len].*;
        return &final;
    }
}

fn isTightPunct(ch: u8) bool {
    return ch == '{' or ch == '}' or ch == '(' or ch == ')' or ch == ':' or ch == ',' or ch == '[' or ch == ']';
}

fn needsSpaceBefore(prev: u8, cur: u8) bool {
    if (isTightPunct(prev) or isTightPunct(cur)) return false;
    return true;
}

/// Format Linear's `Authorization` header:
/// - Personal API Keys (`lin_api_...`) are sent raw without `Bearer `.
/// - OAuth / Bearer tokens get `Bearer ` prepended unless already present.
pub fn formatAuthHeader(allocator: std.mem.Allocator, token: []const u8) ![]u8 {
    const trimmed = std.mem.trim(u8, token, " \t\r\n");
    if (std.mem.startsWith(u8, trimmed, "lin_api_") or std.mem.startsWith(u8, trimmed, "Bearer ")) {
        return allocator.dupe(u8, trimmed);
    }
    return json_util.concatSlices(allocator, &.{ "Bearer ", trimmed });
}

/// Build JSON POST body `{"query": "...", "variables": ...}`.
pub fn buildRequestBody(
    allocator: std.mem.Allocator,
    query: []const u8,
    variables_raw_json: ?[]const u8,
) ![]u8 {
    std.debug.assert(query.len > 0);
    var out: std.Io.Writer.Allocating = .init(allocator);
    errdefer out.deinit();
    var jw: std.json.Stringify = .{ .writer = &out.writer };
    var ow = json_util.ObjWriter.init(&jw);
    try jw.beginObject();
    try ow.kvStr("query", query);
    if (variables_raw_json) |vars| try ow.kvRaw("variables", vars);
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

/// Fast HTTP status check (429 / 401 / 403 / 5xx) before parsing response JSON.
pub fn classifyHttpStatus(allocator: std.mem.Allocator, status: u16) !?GraphqlErrorInfo {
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
        var num_buf: [24]u8 = undefined;
        const msg = try json_util.concatSlices(allocator, &.{ "Linear API transient HTTP ", json_util.fmtUintBuf(&num_buf, status) });
        return .{
            .err = errors.make(.network_error, msg, "check your connection and retry"),
            .retry_class = .transient,
        };
    }
    return null;
}

/// Inspect an already-parsed Linear JSON response for GraphQL `errors[]` or HTTP 4xx errors.
pub fn classifyParsedBody(
    allocator: std.mem.Allocator,
    status: u16,
    parsed_val: std.json.Value,
) !?GraphqlErrorInfo {
    if (parsed_val != .object) {
        if (status >= 400) {
            var num_buf: [24]u8 = undefined;
            const msg = try json_util.concatSlices(allocator, &.{ "Linear API returned HTTP ", json_util.fmtUintBuf(&num_buf, status) });
            return .{ .err = errors.make(.validation_error, msg, null), .retry_class = .none };
        }
        return null;
    }
    const errs_val = parsed_val.object.get("errors") orelse {
        if (status >= 400) {
            var num_buf: [24]u8 = undefined;
            const msg = try json_util.concatSlices(allocator, &.{ "Linear API returned HTTP ", json_util.fmtUintBuf(&num_buf, status) });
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

    const msg_raw = json_util.getStr(first.object, "message") orelse "GraphQL error";
    const msg = try allocator.dupe(u8, msg_raw);
    const ext_code = json_util.getNestedStr(first.object, "extensions", "code");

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

    if (std.mem.find(u8, msg, "Entity not found") != null or std.mem.find(u8, msg, "not found") != null) {
        return .{ .err = errors.make(.not_found, msg, "verify the identifier or UUID exists"), .retry_class = .none };
    }

    return .{
        .err = errors.make(.validation_error, msg, null),
        .retry_class = .none,
    };
}

/// Classify an HTTP status + raw GraphQL response body into a structured LebopError + retry bucket.
pub fn classifyResponseError(
    allocator: std.mem.Allocator,
    status: u16,
    body: []const u8,
) !?GraphqlErrorInfo {
    if (try classifyHttpStatus(allocator, status)) |info| return info;
    var parsed = json_util.parseValue(allocator, body) catch {
        if (status >= 400) {
            var num_buf: [24]u8 = undefined;
            const msg = try json_util.concatSlices(allocator, &.{ "Linear API returned HTTP ", json_util.fmtUintBuf(&num_buf, status), " with non-JSON body" });
            return .{ .err = errors.make(.network_error, msg, null), .retry_class = .none };
        }
        return null;
    };
    defer parsed.deinit();
    return classifyParsedBody(allocator, status, parsed.value);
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

test "minifyGql collapses whitespace while preserving tokens and strings" {
    const q = comptime minifyGql(
        \\query ListTeams($first: Int!) {
        \\  teams(first: $first) {
        \\    nodes { id key name }
        \\  }
        \\}
    );
    try std.testing.expectEqualStrings("query ListTeams($first:Int!){teams(first:$first){nodes{id key name}}}", q);
}
