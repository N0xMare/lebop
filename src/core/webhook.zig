const std = @import("std");
const json_util = @import("json_util.zig");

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

pub const WebhookEvent = struct {
    ok: bool,
    verified: bool,
    error_code: ?[]const u8 = null,
    kind: WebhookEventKind = .unknown,
    action: []const u8 = "",
    mirror_action: MirrorAction = .ignore,
    delivery_id: ?[]const u8 = null,
    entity_id: ?[]const u8 = null,
    identifier: ?[]const u8 = null,
    team_key: ?[]const u8 = null,
    updated_at: ?[]const u8 = null,
    actor_id: ?[]const u8 = null,
    webhook_timestamp: ?i64 = null,
    fingerprint: [64]u8 = @splat(0),
    data: ?std.json.Value = null,
};

const IngestInternal = struct {
    event: WebhookEvent,
    root_url: ?[]const u8 = null,
};

fn ingestWebhookInternal(arena: std.mem.Allocator, req: IngestRequest) std.mem.Allocator.Error!IngestInternal {
    if (!verifySignature(req.secret, req.raw_body, req.signature)) {
        return .{ .event = .{
            .ok = false,
            .verified = false,
            .error_code = "invalid_signature",
        } };
    }

    const parsed_val = json_util.parseValueLeaky(arena, req.raw_body) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return .{ .event = .{
            .ok = false,
            .verified = true,
            .error_code = "invalid_json",
        } },
    };

    if (parsed_val != .object) {
        return .{ .event = .{
            .ok = false,
            .verified = true,
            .error_code = "invalid_payload",
        } };
    }
    const obj = parsed_val.object;

    // Replay protection against webhookTimestamp (ms) if caller supplies now_ms.
    const webhook_ts: ?i64 = if (obj.get("webhookTimestamp")) |v| json_util.parseEpochMs(v) else null;
    if (req.now_ms) |now_ms| {
        if (webhook_ts) |ts| {
            const diff: i128 = if (now_ms >= ts)
                @as(i128, now_ms) - @as(i128, ts)
            else
                @as(i128, ts) - @as(i128, now_ms);
            if (diff > @as(i128, req.max_skew_ms)) {
                return .{ .event = .{
                    .ok = false,
                    .verified = true,
                    .error_code = "stale_timestamp",
                    .webhook_timestamp = ts,
                } };
            }
        }
    }

    const type_str = json_util.getStr(obj, "type") orelse req.event_header orelse "";
    const action_str = json_util.getStr(obj, "action") orelse "unknown";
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

    const entity_id = if (data_obj) |d| json_util.getStr(d, "id") else null;
    const identifier = if (data_obj) |d| json_util.getStr(d, "identifier") else null;
    const updated_at = if (data_obj) |d| json_util.getStr(d, "updatedAt") else null;
    const team_key: ?[]const u8 = blk: {
        if (data_obj) |d| {
            if (json_util.getNestedStr(d, "team", "key")) |k| break :blk k;
            if (identifier) |ident| {
                if (std.mem.findScalar(u8, ident, '-')) |dash| {
                    break :blk ident[0..dash];
                }
            }
        }
        break :blk null;
    };
    const actor_id = json_util.getNestedStr(obj, "actor", "id");
    const root_url = json_util.getStr(obj, "url");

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

    return .{
        .event = .{
            .ok = true,
            .verified = true,
            .error_code = null,
            .kind = kind,
            .action = action_str,
            .mirror_action = mirror_action,
            .delivery_id = req.delivery_id,
            .entity_id = entity_id,
            .identifier = identifier,
            .team_key = team_key,
            .updated_at = updated_at,
            .actor_id = actor_id,
            .webhook_timestamp = webhook_ts,
            .fingerprint = fp_hex,
            .data = data_val,
        },
        .root_url = root_url,
    };
}

/// Pure Sans-IO typed webhook verifier & normalizer.
/// Parses JSON directly into the caller-provided `arena` without re-stringifying.
pub fn ingestWebhook(arena: std.mem.Allocator, req: IngestRequest) std.mem.Allocator.Error!WebhookEvent {
    const res = try ingestWebhookInternal(arena, req);
    return res.event;
}

/// Emit canonical issue shell matching `session.zig`'s `writeIssueMetadataJson` + `description`.
noinline fn writeIssueShellJson(
    io: std.json.ObjectMap,
    root_url: ?[]const u8,
    jw: *std.json.Stringify,
) std.Io.Writer.Error!void {
    const v = std.json.Value{ .object = io };
    const desc_raw = json_util.getStr(io, "description") orelse "";
    var desc_digest: [32]u8 = undefined;
    std.crypto.hash.sha2.Sha256.hash(desc_raw, &desc_digest, .{});
    const desc_hash = std.fmt.bytesToHex(desc_digest, .lower);

    const ident = json_util.getStr(io, "identifier") orelse "";
    const url = json_util.getStr(io, "url") orelse root_url orelse "";
    const state_id = json_util.getPathStr(v, &.{ "state", "id" }) orelse json_util.getStr(io, "stateId") orelse "";
    const state_name = json_util.getPathStr(v, &.{ "state", "name" }) orelse json_util.getStr(io, "state") orelse "";
    const state_type = json_util.getPathStr(v, &.{ "state", "type" }) orelse "";
    const priority = json_util.getInt(io, "priority") orelse 0;
    const assignee = json_util.getPathStr(v, &.{ "assignee", "email" }) orelse json_util.getPathStr(v, &.{ "assignee", "name" });
    const assignee_name = json_util.getPathStr(v, &.{ "assignee", "name" });

    var ow = json_util.ObjWriter.init(jw);
    try jw.beginObject();
    try jw.objectField("metadata");
    try jw.beginObject();
    try ow.kvStr("identifier", ident);
    try ow.kvStr("title", json_util.getStr(io, "title") orelse "");
    try ow.kvStr("state", state_name);
    try ow.kvInt("priority", priority);
    try ow.kvNullInt("estimate", json_util.getInt(io, "estimate"));

    try jw.objectField("labels");
    try jw.beginArray();
    if (io.get("labels")) |lv| {
        const label_items: ?[]const std.json.Value = switch (lv) {
            .array => |a| a.items,
            .object => |lo| if (lo.get("nodes")) |nv| (if (nv == .array) nv.array.items else null) else null,
            else => null,
        };
        if (label_items) |items| {
            for (items) |item| {
                switch (item) {
                    .object => |lo| if (json_util.getStr(lo, "name")) |nm| try jw.write(nm),
                    .string => |s| try jw.write(s),
                    else => {},
                }
            }
        }
    }
    try jw.endArray();

    try ow.kvNullStr("assignee", assignee);
    try ow.kvNullStr("due_date", json_util.getStr(io, "dueDate"));
    try ow.kvNullStr("project", json_util.getPathStr(v, &.{ "project", "name" }));
    try ow.kvNullStr("milestone", json_util.getPathStr(v, &.{ "projectMilestone", "name" }));
    try ow.kvNullStr("cycle", json_util.getPathStr(v, &.{ "cycle", "name" }));
    try ow.kvNullStr("parent", json_util.getPathStr(v, &.{ "parent", "identifier" }));

    try jw.objectField("_server");
    try jw.beginObject();
    try ow.kvStr("id", json_util.getStr(io, "id") orelse "");
    try ow.kvStr("identifier", ident);
    try ow.kvStr("url", url);
    try ow.kvStr("state_id", state_id);
    try ow.kvStr("state_name", state_name);
    try ow.kvStr("state_type", state_type);
    try ow.kvOptStr("assignee_name", assignee_name);
    try ow.kvInt("priority", priority);
    try ow.kvStr("description_hash", &desc_hash);
    try ow.kvStr("updated_at", json_util.getStr(io, "updatedAt") orelse "");
    try jw.endObject();

    try jw.endObject();
    try ow.kvStr("description", desc_raw);
    try jw.endObject();
}

/// Pure Sans-IO webhook verifier & normalizer.
/// Returns JSON describing `{ok, verified, kind, action, mirror_action, entity_id, identifier, updated_at, team_key, actor_id, webhook_timestamp, fingerprint, data, issue_shell?}`.
pub fn ingestWebhookJson(gpa: std.mem.Allocator, req: IngestRequest) ![]u8 {
    var arena_impl = std.heap.ArenaAllocator.init(gpa);
    defer arena_impl.deinit();

    const res = try ingestWebhookInternal(arena_impl.allocator(), req);
    const ev = res.event;

    var out: std.Io.Writer.Allocating = .init(gpa);
    errdefer out.deinit();
    var jw: std.json.Stringify = .{ .writer = &out.writer };
    var ow = json_util.ObjWriter.init(&jw);

    if (!ev.ok) {
        try jw.beginObject();
        try ow.kvBool("ok", false);
        try ow.kvBool("verified", ev.verified);
        try ow.kvStr("error_code", ev.error_code orelse "unknown");
        try ow.kvOptInt("webhook_timestamp", ev.webhook_timestamp);
        try jw.endObject();
        return out.toOwnedSlice();
    }

    try jw.beginObject();
    try ow.kvBool("ok", true);
    try ow.kvBool("verified", true);
    try ow.kvStr("kind", ev.kind.asString());
    try ow.kvStr("action", ev.action);
    try ow.kvStr("mirror_action", ev.mirror_action.asString());
    try ow.kvOptStr("delivery_id", ev.delivery_id);
    try ow.kvOptStr("entity_id", ev.entity_id);
    try ow.kvOptStr("identifier", ev.identifier);
    try ow.kvOptStr("team_key", ev.team_key);
    try ow.kvOptStr("updated_at", ev.updated_at);
    try ow.kvOptStr("actor_id", ev.actor_id);
    try ow.kvOptInt("webhook_timestamp", ev.webhook_timestamp);
    try ow.kvStr("fingerprint", ev.fingerprint[0..]);
    if (ev.data) |dv| {
        try ow.kvVal("data", dv);
        if (ev.kind == .issue and ev.mirror_action == .upsert and dv == .object) {
            try jw.objectField("issue_shell");
            try writeIssueShellJson(dv.object, res.root_url, &jw);
        }
    }
    try jw.endObject();

    return out.toOwnedSlice();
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

test "ingestWebhook typed API and canonical issue_shell with description_hash" {
    const gpa = std.testing.allocator;
    var arena_impl = std.heap.ArenaAllocator.init(gpa);
    defer arena_impl.deinit();
    const arena = arena_impl.allocator();

    const secret = "whsec_canonical_test";
    const body =
        \\{"action":"update","type":"Issue","url":"https://linear.app/leb/issue/LEB-99/canonical","webhookTimestamp":1700000000000,"actor":{"id":"u-9"},"data":{"id":"iss-99","identifier":"LEB-99","title":"Canonical shell","description":"hello","priority":2,"estimate":5,"dueDate":"2026-12-31","updatedAt":"2026-12-06T00:00:00.000Z","state":{"id":"st-1","name":"In Progress","type":"started"},"assignee":{"email":"ada@example.com","name":"Ada Lovelace"},"labels":[{"id":"l1","name":"bug"},{"id":"l2","name":"area:core"}],"project":{"name":"Core"},"projectMilestone":{"name":"M1"},"cycle":{"name":"Sprint 4"},"parent":{"identifier":"LEB-10"}}}
    ;

    var mac: [HmacSha256.mac_length]u8 = undefined;
    HmacSha256.create(&mac, body, secret);
    const sig_hex = std.fmt.bytesToHex(mac, .lower);

    // 1. Typed ingestWebhook parses directly into caller arena.
    const ev = try ingestWebhook(arena, .{
        .secret = secret,
        .signature = &sig_hex,
        .delivery_id = "deliv-99",
        .now_ms = 1700000005000,
        .raw_body = body,
    });
    try std.testing.expect(ev.ok);
    try std.testing.expect(ev.verified);
    try std.testing.expectEqual(@as(?[]const u8, null), ev.error_code);
    try std.testing.expectEqual(WebhookEventKind.issue, ev.kind);
    try std.testing.expectEqual(MirrorAction.upsert, ev.mirror_action);
    try std.testing.expectEqualStrings("update", ev.action);
    try std.testing.expectEqualStrings("deliv-99", ev.delivery_id.?);
    try std.testing.expectEqualStrings("iss-99", ev.entity_id.?);
    try std.testing.expectEqualStrings("LEB-99", ev.identifier.?);
    try std.testing.expectEqualStrings("LEB", ev.team_key.?);
    try std.testing.expectEqualStrings("u-9", ev.actor_id.?);
    try std.testing.expectEqual(@as(?i64, 1700000000000), ev.webhook_timestamp);
    try std.testing.expect(ev.data != null and ev.data.? == .object);

    // 2. ingestWebhookJson emits canonical issue_shell with exact SHA-256 description_hash.
    const json_bytes = try ingestWebhookJson(gpa, .{
        .secret = secret,
        .signature = &sig_hex,
        .delivery_id = "deliv-99",
        .now_ms = 1700000005000,
        .raw_body = body,
    });
    defer gpa.free(json_bytes);

    var parsed = try json_util.parseValue(gpa, json_bytes);
    defer parsed.deinit();
    const shell = json_util.getObj(parsed.value.object, "issue_shell").?;
    try std.testing.expectEqualStrings("hello", json_util.getStr(shell, "description").?);

    const meta = json_util.getObj(shell, "metadata").?;
    try std.testing.expectEqualStrings("LEB-99", json_util.getStr(meta, "identifier").?);
    try std.testing.expectEqualStrings("Canonical shell", json_util.getStr(meta, "title").?);
    try std.testing.expectEqualStrings("In Progress", json_util.getStr(meta, "state").?);
    try std.testing.expectEqual(@as(?i64, 2), json_util.getInt(meta, "priority"));
    try std.testing.expectEqual(@as(?i64, 5), json_util.getInt(meta, "estimate"));
    try std.testing.expectEqualStrings("ada@example.com", json_util.getStr(meta, "assignee").?);
    try std.testing.expectEqualStrings("2026-12-31", json_util.getStr(meta, "due_date").?);
    try std.testing.expectEqualStrings("Core", json_util.getStr(meta, "project").?);
    try std.testing.expectEqualStrings("M1", json_util.getStr(meta, "milestone").?);
    try std.testing.expectEqualStrings("Sprint 4", json_util.getStr(meta, "cycle").?);
    try std.testing.expectEqualStrings("LEB-10", json_util.getStr(meta, "parent").?);

    const labels = json_util.getArr(meta, "labels").?;
    try std.testing.expectEqual(@as(usize, 2), labels.len);
    try std.testing.expectEqualStrings("bug", labels[0].string);
    try std.testing.expectEqualStrings("area:core", labels[1].string);

    const srv = json_util.getObj(meta, "_server").?;
    try std.testing.expectEqualStrings("iss-99", json_util.getStr(srv, "id").?);
    try std.testing.expectEqualStrings("LEB-99", json_util.getStr(srv, "identifier").?);
    try std.testing.expectEqualStrings("https://linear.app/leb/issue/LEB-99/canonical", json_util.getStr(srv, "url").?);
    try std.testing.expectEqualStrings("st-1", json_util.getStr(srv, "state_id").?);
    try std.testing.expectEqualStrings("In Progress", json_util.getStr(srv, "state_name").?);
    try std.testing.expectEqualStrings("started", json_util.getStr(srv, "state_type").?);
    try std.testing.expectEqualStrings("Ada Lovelace", json_util.getStr(srv, "assignee_name").?);
    try std.testing.expectEqual(@as(?i64, 2), json_util.getInt(srv, "priority"));
    try std.testing.expectEqualStrings("2026-12-06T00:00:00.000Z", json_util.getStr(srv, "updated_at").?);
    // sha256("hello") = 2cf24dba5fb0a30e26e83b2ac5b9e29e1b161e5c1fa7425e73043362938b9824
    try std.testing.expectEqualStrings(
        "2cf24dba5fb0a30e26e83b2ac5b9e29e1b161e5c1fa7425e73043362938b9824",
        json_util.getStr(srv, "description_hash").?,
    );

    // 3. Remove action must NOT emit issue_shell.
    const rm_body =
        \\{"action":"remove","type":"Issue","data":{"id":"iss-99","identifier":"LEB-99"}}
    ;
    HmacSha256.create(&mac, rm_body, secret);
    const rm_sig = std.fmt.bytesToHex(mac, .lower);
    const rm_json = try ingestWebhookJson(gpa, .{
        .secret = secret,
        .signature = &rm_sig,
        .raw_body = rm_body,
    });
    defer gpa.free(rm_json);
    try std.testing.expect(std.mem.find(u8, rm_json, "\"issue_shell\"") == null);
    try std.testing.expect(std.mem.find(u8, rm_json, "\"mirror_action\":\"remove\"") != null);
}
