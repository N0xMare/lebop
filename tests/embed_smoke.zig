//! Downstream Zig consumer embedding smoke test.
//!
//! Imports ONLY the exported `"lebop_core"` and `"lebop"` modules (zero relative `src/` paths)
//! to verify that external `build.zig.zon` consumers can:
//!   1. Drive `lebop_core.session.Session.createTyped` + `stepTyped` purely Sans-IO (zero OS/net calls)
//!   2. Verify & parse Linear webhooks via typed `lebop_core.webhook.ingestWebhook`
//!   3. Construct `lebop.Client.init` and `lebop.fs.Store.initExplicit` cleanly without `Environ.Map`

const std = @import("std");
const lebop_core = @import("lebop_core");
const lebop = @import("lebop");

test "embed: pure Sans-IO Session.createTyped + stepTyped (zero OS/network)" {
    const gpa = std.testing.allocator;
    var arena_impl = std.heap.ArenaAllocator.init(gpa);
    defer arena_impl.deinit();
    const arena = arena_impl.allocator();

    // 1. Synchronous pure local op (`lint.text`) completes in a single step.
    {
        var args: std.json.ObjectMap = .empty;
        try args.put(arena, "content", .{ .string = "Paragraph\n---" });
        try args.put(arena, "fix", .{ .bool = true });

        const sess = try lebop_core.session.Session.createTyped(gpa, .{
            .op_name = "lint.text",
            .args = .{ .object = args },
            .surface = .rpc,
            .now_ms = 1_700_000_000_000,
            .rng_seed = 42,
        });
        defer sess.destroy();

        const eff = try sess.stepTyped(.start);
        try std.testing.expect(eff == .done);
        try std.testing.expect(std.mem.find(u8, eff.done, "\"fixed\":true") != null);
    }

    // 2. Multi-step GraphQL op (`teams.list`) driven with synthetic typed HTTP response (zero sockets).
    {
        const sess = try lebop_core.session.Session.createTyped(gpa, .{
            .op_name = "teams.list",
            .args = .{ .object = .empty },
            .token = "lin_api_synthetic_token",
            .workspace = "embed-ws",
            .surface = .rpc,
            .now_ms = 1_700_000_000_000,
            .rng_seed = 77,
        });
        defer sess.destroy();

        const eff1 = try sess.stepTyped(.start);
        try std.testing.expect(eff1 == .http_batch);
        try std.testing.expectEqual(@as(usize, 1), eff1.http_batch.len);
        try std.testing.expectEqualStrings("POST", eff1.http_batch[0].method);

        const mock_hdrs = [_]lebop_core.ports.Header{
            .{ .name = "X-RateLimit-Requests-Limit", .value = "1500" },
            .{ .name = "X-RateLimit-Requests-Remaining", .value = "1499" },
        };
        const mock_resps = [_]lebop_core.ports.HttpResponse{.{
            .id = eff1.http_batch[0].id,
            .status = 200,
            .headers = &mock_hdrs,
            .body = "{\"data\":{\"teams\":{\"nodes\":[{\"id\":\"t-1\",\"key\":\"ENG\",\"name\":\"Engineering\",\"description\":null}],\"pageInfo\":{\"hasNextPage\":false,\"endCursor\":null}}}}",
        }};

        const eff2 = try sess.stepTyped(.{ .http_responses = .{
            .responses = &mock_resps,
            .now_ms = 1_700_000_000_050,
        } });
        try std.testing.expect(eff2 == .done);
        try std.testing.expect(std.mem.find(u8, eff2.done, "\"key\":\"ENG\"") != null);
        try std.testing.expect(std.mem.find(u8, eff2.done, "\"remaining\":1499") != null);
    }
}

test "embed: typed lebop_core.webhook.ingestWebhook verifies HMAC and normalizes payload" {
    const gpa = std.testing.allocator;
    var arena_impl = std.heap.ArenaAllocator.init(gpa);
    defer arena_impl.deinit();
    const arena = arena_impl.allocator();

    const secret = "whsec_embed_smoke";
    const body =
        \\{"action":"update","type":"Issue","webhookTimestamp":1700000000000,"actor":{"id":"u-1"},"data":{"id":"iss-123","identifier":"ENG-123","title":"Ship SDK","updatedAt":"2026-12-06T00:00:00.000Z"}}
    ;

    var mac: [std.crypto.auth.hmac.sha2.HmacSha256.mac_length]u8 = undefined;
    std.crypto.auth.hmac.sha2.HmacSha256.create(&mac, body, secret);
    const sig_hex = std.fmt.bytesToHex(mac, .lower);

    const ev = try lebop_core.webhook.ingestWebhook(arena, .{
        .secret = secret,
        .signature = &sig_hex,
        .delivery_id = "deliv-embed-1",
        .now_ms = 1_700_000_005_000,
        .raw_body = body,
    });
    try std.testing.expect(ev.ok);
    try std.testing.expect(ev.verified);
    try std.testing.expectEqual(lebop_core.webhook.WebhookEventKind.issue, ev.kind);
    try std.testing.expectEqual(lebop_core.webhook.MirrorAction.upsert, ev.mirror_action);
    try std.testing.expectEqualStrings("ENG-123", ev.identifier.?);
    try std.testing.expectEqualStrings("ENG", ev.team_key.?);

    const bad = try lebop_core.webhook.ingestWebhook(arena, .{
        .secret = "wrong_secret",
        .signature = &sig_hex,
        .now_ms = 1_700_000_005_000,
        .raw_body = body,
    });
    try std.testing.expect(!bad.ok);
    try std.testing.expect(!bad.verified);
    try std.testing.expectEqualStrings("invalid_signature", bad.error_code.?);
}

test "embed: lebop.Client.init and lebop.fs.Store.initExplicit work cleanly without Environ.Map" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var arena_impl = std.heap.ArenaAllocator.init(gpa);
    defer arena_impl.deinit();
    const arena = arena_impl.allocator();

    const stamp: u64 = @intCast(@abs(std.Io.Clock.awake.now(io).nanoseconds));
    const tmp_root = try std.fmt.allocPrint(arena, "/tmp/lebop-embed-smoke-{d}", .{stamp});
    defer std.Io.Dir.cwd().deleteTree(io, tmp_root) catch {};
    var base_dir = try std.Io.Dir.cwd().createDirPathOpen(io, tmp_root, .{});
    defer base_dir.close(io);

    // 1. Construct Store explicitly relative to base_dir (no Environ.Map).
    const store = lebop.fs.Store.initExplicit(io, base_dir, .{
        .lebop_home = "lebop-home",
        .env_api_key = "lin_api_embed_store",
        .env_workspace = "embed-ws",
    });
    const auth = try store.resolveAuth(arena, null);
    try std.testing.expectEqualStrings("lin_api_embed_store", auth.token);
    try std.testing.expectEqualStrings("embed-ws", auth.workspace.?);

    // Seed a local plan directory inside base_dir.
    try store.writeFileAtomic("plan/_project.md", "---\nname: Embed Plan\nteam: ENG\n---\n\nOverview.\n");
    try store.writeFileAtomic("plan/epic.md", "---\ntitle: Embed Epic\n---\n\nBody.\n");
    try store.writeFileAtomic("plan/task.md", "---\ntitle: Embed Task\nparent: epic\n---\n\nSubtask.\n");

    // 2. Construct batteries-included Client explicitly (no Environ.Map).
    var client = lebop.Client.init(gpa, io, .{
        .token = "lin_api_embed_client",
        .workspace = "embed-ws",
        .lebop_home = "lebop-home",
        .base_dir = base_dir,
    });
    defer client.deinit();

    // 2a. Invoke pure Sans-IO op via Client.invoke
    var lint_args: std.json.ObjectMap = .empty;
    try lint_args.put(arena, "content", .{ .string = "Line\n---" });
    try lint_args.put(arena, "fix", .{ .bool = true });
    const lint_res = try client.invoke("lint.text", .{ .object = lint_args }, .{});
    defer gpa.free(lint_res.payload_json);
    try std.testing.expect(!lint_res.is_error);
    try std.testing.expect(std.mem.find(u8, lint_res.payload_json, "\"fixed\":true") != null);

    // 2b. Invoke local-FS op (`plan.validate` with `dir`) via Client.invoke using embedded Store
    var plan_args: std.json.ObjectMap = .empty;
    try plan_args.put(arena, "dir", .{ .string = "plan" });
    const plan_res = try client.invoke("plan.validate", .{ .object = plan_args }, .{});
    defer gpa.free(plan_res.payload_json);
    try std.testing.expect(!plan_res.is_error);
    try std.testing.expect(std.mem.find(u8, plan_res.payload_json, "\"valid\":true") != null);
    try std.testing.expect(std.mem.find(u8, plan_res.payload_json, "\"topo_order\":[\"epic\",\"task\"]") != null);

    // 2c. Drive typed StartRequest directly via Client.runSession
    const cat_res = try client.runSession(.{
        .op_name = "meta.catalog",
        .args = .{ .object = .empty },
        .surface = .rpc,
    });
    defer gpa.free(cat_res.payload_json);
    try std.testing.expect(!cat_res.is_error);
    try std.testing.expect(std.mem.find(u8, cat_res.payload_json, "\"issues.get\"") != null);
}
