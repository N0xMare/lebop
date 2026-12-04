const std = @import("std");

const HmacSha256 = std.crypto.auth.hmac.sha2.HmacSha256;

/// Constant-time verification of Linear's `Linear-Signature` header (hex HMAC-SHA256 of raw body).
pub fn verifySignature(secret: []const u8, raw_body: []const u8, signature_hex: []const u8) bool {
    if (secret.len == 0 or signature_hex.len != HmacSha256.mac_length * 2) return false;

    var expected: [HmacSha256.mac_length]u8 = undefined;
    HmacSha256.create(&expected, raw_body, secret);

    var provided: [HmacSha256.mac_length]u8 = undefined;
    _ = std.fmt.hexToBytes(&provided, signature_hex) catch return false;

    return std.crypto.timing_safe.eql([HmacSha256.mac_length]u8, expected, provided);
}

pub const WebhookEventKind = enum {
    issue,
    comment,
    project,
    project_update,
    initiative,
    initiative_update,
    document,
    cycle,
    issue_label,
    attachment,
    user,
    agent_session,
    unknown,

    pub fn fromLinearType(t: []const u8) WebhookEventKind {
        if (std.mem.eql(u8, t, "Issue")) return .issue;
        if (std.mem.eql(u8, t, "Comment")) return .comment;
        if (std.mem.eql(u8, t, "Project")) return .project;
        if (std.mem.eql(u8, t, "ProjectUpdate")) return .project_update;
        if (std.mem.eql(u8, t, "Initiative")) return .initiative;
        if (std.mem.eql(u8, t, "InitiativeUpdate")) return .initiative_update;
        if (std.mem.eql(u8, t, "Document")) return .document;
        if (std.mem.eql(u8, t, "Cycle")) return .cycle;
        if (std.mem.eql(u8, t, "IssueLabel")) return .issue_label;
        if (std.mem.eql(u8, t, "Attachment")) return .attachment;
        if (std.mem.eql(u8, t, "User")) return .user;
        if (std.mem.eql(u8, t, "AgentSessionEvent") or std.mem.eql(u8, t, "AgentSession")) return .agent_session;
        return .unknown;
    }

    pub fn asString(self: WebhookEventKind) []const u8 {
        return @tagName(self);
    }
};

pub const MirrorAction = enum {
    upsert,
    remove,
    ignore,

    pub fn asString(self: MirrorAction) []const u8 {
        return @tagName(self);
    }
};

pub const IngestRequest = struct {
    secret: []const u8,
    signature: []const u8,
    delivery_id: ?[]const u8 = null,
    event_header: ?[]const u8 = null,
    now_ms: ?i64 = null,
    max_skew_ms: i64 = 300_000, // 5 min replay window
    raw_body: []const u8,
};

/// Pure Sans-IO webhook verifier & normalizer.
/// Returns JSON describing `{ok, verified, kind, action, mirror_action, entity_id, identifier, updated_at, team_key, actor_id, webhook_timestamp, fingerprint, data}`.
pub fn ingestWebhookJson(gpa: std.mem.Allocator, req: IngestRequest) ![]u8 {
    var out: std.Io.Writer.Allocating = .init(gpa);
    errdefer out.deinit();
    var jw: std.json.Stringify = .{ .writer = &out.writer };

    if (!verifySignature(req.secret, req.raw_body, req.signature)) {
        try jw.beginObject();
        try jw.objectField("ok");
        try jw.write(false);
        try jw.objectField("verified");
        try jw.write(false);
        try jw.objectField("error_code");
        try jw.write("invalid_signature");
        try jw.endObject();
        return out.toOwnedSlice();
    }

    var parsed = std.json.parseFromSlice(std.json.Value, gpa, req.raw_body, .{}) catch {
        try jw.beginObject();
        try jw.objectField("ok");
        try jw.write(false);
        try jw.objectField("verified");
        try jw.write(true);
        try jw.objectField("error_code");
        try jw.write("invalid_json");
        try jw.endObject();
        return out.toOwnedSlice();
    };
    defer parsed.deinit();

    if (parsed.value != .object) {
        try jw.beginObject();
        try jw.objectField("ok");
        try jw.write(false);
        try jw.objectField("verified");
        try jw.write(true);
        try jw.objectField("error_code");
        try jw.write("invalid_payload");
        try jw.endObject();
        return out.toOwnedSlice();
    }
    const obj = parsed.value.object;

    // Replay protection against webhookTimestamp (ms) if caller supplies now_ms.
    const webhook_ts: ?i64 = blk: {
        if (obj.get("webhookTimestamp")) |v| {
            break :blk switch (v) {
                .integer => |n| n,
                .float => |f| @intFromFloat(f),
                else => null,
            };
        }
        break :blk null;
    };
    if (req.now_ms) |now_ms| {
        if (webhook_ts) |ts| {
            const diff = if (now_ms >= ts) now_ms - ts else ts - now_ms;
            if (diff > req.max_skew_ms) {
                try jw.beginObject();
                try jw.objectField("ok");
                try jw.write(false);
                try jw.objectField("verified");
                try jw.write(true);
                try jw.objectField("error_code");
                try jw.write("stale_timestamp");
                try jw.objectField("webhook_timestamp");
                try jw.write(ts);
                try jw.endObject();
                return out.toOwnedSlice();
            }
        }
    }

    const type_str = getString(obj, "type") orelse req.event_header orelse "";
    const action_str = getString(obj, "action") orelse "unknown";
    const kind = WebhookEventKind.fromLinearType(type_str);
    const mirror_action: MirrorAction = if (kind == .unknown)
        .ignore
    else if (std.mem.eql(u8, action_str, "remove"))
        .remove
    else if (std.mem.eql(u8, action_str, "create") or std.mem.eql(u8, action_str, "update"))
        .upsert
    else
        .ignore;

    const data_val = obj.get("data");
    const data_obj = if (data_val != null and data_val.? == .object) data_val.?.object else null;

    const entity_id = if (data_obj) |d| getString(d, "id") else null;
    const identifier = if (data_obj) |d| getString(d, "identifier") else null;
    const updated_at = if (data_obj) |d| getString(d, "updatedAt") else null;
    const team_key: ?[]const u8 = blk: {
        if (data_obj) |d| {
            if (d.get("team")) |tv| {
                if (tv == .object) {
                    if (getString(tv.object, "key")) |k| break :blk k;
                }
            }
            if (identifier) |ident| {
                if (std.mem.findScalar(u8, ident, '-')) |dash| {
                    break :blk ident[0..dash];
                }
            }
        }
        break :blk null;
    };
    const actor_id: ?[]const u8 = blk: {
        if (obj.get("actor")) |av| {
            if (av == .object) break :blk getString(av.object, "id");
        }
        break :blk null;
    };

    // Fingerprint for DO echo suppression: sha256(kind|action|entity_id|updated_at).
    var hasher = std.crypto.hash.sha2.Sha256.init(.{});
    hasher.update(kind.asString());
    hasher.update("|");
    hasher.update(action_str);
    hasher.update("|");
    hasher.update(entity_id orelse "");
    hasher.update("|");
    hasher.update(updated_at orelse "");
    var digest: [32]u8 = undefined;
    hasher.final(&digest);
    const fp_hex = std.fmt.bytesToHex(digest, .lower);

    try jw.beginObject();
    try jw.objectField("ok");
    try jw.write(true);
    try jw.objectField("verified");
    try jw.write(true);
    try jw.objectField("kind");
    try jw.write(kind.asString());
    try jw.objectField("action");
    try jw.write(action_str);
    try jw.objectField("mirror_action");
    try jw.write(mirror_action.asString());
    if (req.delivery_id) |d| {
        try jw.objectField("delivery_id");
        try jw.write(d);
    }
    if (entity_id) |id| {
        try jw.objectField("entity_id");
        try jw.write(id);
    }
    if (identifier) |ident| {
        try jw.objectField("identifier");
        try jw.write(ident);
    }
    if (team_key) |tk| {
        try jw.objectField("team_key");
        try jw.write(tk);
    }
    if (updated_at) |ua| {
        try jw.objectField("updated_at");
        try jw.write(ua);
    }
    if (actor_id) |aid| {
        try jw.objectField("actor_id");
        try jw.write(aid);
    }
    if (webhook_ts) |ts| {
        try jw.objectField("webhook_timestamp");
        try jw.write(ts);
    }
    try jw.objectField("fingerprint");
    try jw.write(fp_hex[0..]);
    if (data_val) |dv| {
        try jw.objectField("data");
        try jw.write(dv);
    }
    try jw.endObject();

    return out.toOwnedSlice();
}

fn getString(obj: std.json.ObjectMap, key: []const u8) ?[]const u8 {
    const val = obj.get(key) orelse return null;
    return switch (val) {
        .string => |s| s,
        else => null,
    };
}

test "verifySignature and ingestWebhookJson validate HMAC and replay window" {
    const gpa = std.testing.allocator;
    const secret = "whsec_test_secret";
    const body =
        \\{"action":"update","type":"Issue","webhookTimestamp":1700000000000,"actor":{"id":"user-1"},"data":{"id":"iss-1","identifier":"LEB-42","title":"Fix bug","updatedAt":"2026-12-04T12:00:00.000Z"}}
    ;

    var mac: [HmacSha256.mac_length]u8 = undefined;
    HmacSha256.create(&mac, body, secret);
    const sig_hex = std.fmt.bytesToHex(mac, .lower);

    try std.testing.expect(verifySignature(secret, body, &sig_hex));
    try std.testing.expect(!verifySignature("wrong", body, &sig_hex));

    const res = try ingestWebhookJson(gpa, .{
        .secret = secret,
        .signature = &sig_hex,
        .delivery_id = "deliv-1",
        .now_ms = 1700000001000,
        .raw_body = body,
    });
    defer gpa.free(res);
    try std.testing.expect(std.mem.find(u8, res, "\"ok\":true") != null);
    try std.testing.expect(std.mem.find(u8, res, "\"kind\":\"issue\"") != null);
    try std.testing.expect(std.mem.find(u8, res, "\"mirror_action\":\"upsert\"") != null);
    try std.testing.expect(std.mem.find(u8, res, "\"identifier\":\"LEB-42\"") != null);
    try std.testing.expect(std.mem.find(u8, res, "\"team_key\":\"LEB\"") != null);

    // Stale timestamp rejected
    const stale = try ingestWebhookJson(gpa, .{
        .secret = secret,
        .signature = &sig_hex,
        .now_ms = 1700000900000,
        .raw_body = body,
    });
    defer gpa.free(stale);
    try std.testing.expect(std.mem.find(u8, stale, "\"stale_timestamp\"") != null);
}
