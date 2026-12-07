const std = @import("std");
const json_util = @import("json_util.zig");
const ports = @import("ports.zig");
const rate_limit = @import("rate_limit.zig");
const session = @import("session.zig");
const ops_workspace = @import("ops_workspace.zig");
const yaml = @import("yaml.zig");
const regex = @import("regex.zig");
const toon = @import("toon.zig");
const diff = @import("diff.zig");
const webhook = @import("webhook.zig");

const HmacSha256 = std.crypto.auth.hmac.sha2.HmacSha256;

const SimOutcome = struct {
    is_done: bool,
    http_calls: usize,
    sleep_calls: usize,
    total_sleep_ms: u64,
    final_now_ms: i64,
};

fn runSeededTeamsListSim(gpa: std.mem.Allocator, seed: u64) !SimOutcome {
    var prng = std.Random.DefaultPrng.init(seed);
    const rng = prng.random();

    var now_ms: i64 = 1_700_000_000_000 + @as(i64, @intCast(seed * 1000));
    const sess = try session.Session.createTyped(gpa, .{
        .op_name = "teams.list",
        .token = "lin_api_dst",
        .workspace = "dst-ws",
        .surface = .rpc,
        .now_ms = now_ms,
        .rng_seed = seed,
    });
    defer sess.destroy();

    var next_input: ports.StepInput = .start;
    var http_calls: usize = 0;
    var sleep_calls: usize = 0;
    var total_sleep_ms: u64 = 0;

    var iter: usize = 0;
    while (iter < ports.MAX_SESSION_STEPS + 2) : (iter += 1) {
        const eff = try sess.stepTyped(next_input);
        switch (eff) {
            .done => |payload| {
                try std.testing.expect(std.mem.find(u8, payload, "\"ok\":true") != null);
                try std.testing.expect(std.mem.find(u8, payload, "\"key\":\"LEB\"") != null);
                try std.testing.expect(http_calls <= rate_limit.DEFAULT_MAX_ATTEMPTS);
                return .{
                    .is_done = true,
                    .http_calls = http_calls,
                    .sleep_calls = sleep_calls,
                    .total_sleep_ms = total_sleep_ms,
                    .final_now_ms = now_ms,
                };
            },
            .err => |payload| {
                try std.testing.expect(std.mem.find(u8, payload, "\"error\"") != null);
                try std.testing.expect(http_calls <= rate_limit.DEFAULT_MAX_ATTEMPTS);
                return .{
                    .is_done = false,
                    .http_calls = http_calls,
                    .sleep_calls = sleep_calls,
                    .total_sleep_ms = total_sleep_ms,
                    .final_now_ms = now_ms,
                };
            },
            .sleep_ms => |ms| {
                try std.testing.expect(ms >= 1 and ms <= rate_limit.DEFAULT_MAX_RATE_LIMIT_DELAY_MS);
                sleep_calls += 1;
                total_sleep_ms += ms;
                now_ms += ms;
                next_input = .{ .slept = .{ .now_ms = now_ms } };
            },
            .http_batch => |reqs| {
                try std.testing.expectEqual(@as(usize, 1), reqs.len);
                http_calls += 1;
                now_ms += 15;
                const roll = rng.uintLessThan(u8, 12);
                const resp: ports.HttpResponse = switch (roll) {
                    0, 1 => .{
                        .id = reqs[0].id,
                        .status = 429,
                        .headers = &.{.{ .name = "Retry-After", .value = "1" }},
                        .body = "{}",
                    },
                    2 => .{
                        // Huge Retry-After overflow must fail closed immediately without sleeping!
                        .id = reqs[0].id,
                        .status = 429,
                        .headers = &.{.{ .name = "Retry-After", .value = "9223372036854775807" }},
                        .body = "{}",
                    },
                    3 => .{
                        // Retry-After above 60s cap must also fail closed immediately.
                        .id = reqs[0].id,
                        .status = 429,
                        .headers = &.{.{ .name = "Retry-After", .value = "61" }},
                        .body = "{}",
                    },
                    4 => .{ .id = reqs[0].id, .status = 500, .body = "internal" },
                    5 => .{ .id = reqs[0].id, .status = 502, .body = "bad gateway" },
                    6 => .{ .id = reqs[0].id, .status = 503, .body = "unavailable" },
                    7 => .{ .id = reqs[0].id, .status = 0, .network_error = "ECONNRESET" },
                    else => .{
                        .id = reqs[0].id,
                        .status = 200,
                        .headers = &.{
                            .{ .name = "X-RateLimit-Requests-Limit", .value = "1500" },
                            .{ .name = "X-RateLimit-Requests-Remaining", .value = "1420" },
                            .{ .name = "X-Complexity", .value = "8" },
                        },
                        .body = "{\"data\":{\"teams\":{\"nodes\":[{\"id\":\"t1\",\"key\":\"LEB\",\"name\":\"Lebop\",\"description\":null}]}}}",
                    },
                };
                next_input = .{ .http_responses = .{ .responses = &.{resp}, .now_ms = now_ms } };
            },
        }
    }
    unreachable;
}

test "DST VOPR: 256 seeded transport fault runs enforce mutation non-retry, bounded reads, deterministic jitter, and clock monotonicity" {
    const gpa = std.testing.allocator;

    var done_count: usize = 0;
    var err_count: usize = 0;
    var total_sleeps: usize = 0;

    // 1. 256 seeded runs of idempotent reads with fault injection + determinism verification.
    for (1..257) |seed_usize| {
        const seed: u64 = @intCast(seed_usize);
        const r1 = try runSeededTeamsListSim(gpa, seed);
        const r2 = try runSeededTeamsListSim(gpa, seed);
        try std.testing.expectEqual(r1, r2);
        if (r1.is_done) done_count += 1 else err_count += 1;
        total_sleeps += r1.sleep_calls;
    }
    try std.testing.expect(done_count > 50);
    try std.testing.expect(err_count > 20);
    try std.testing.expect(total_sleeps > 50);

    // 2. 256 seeded runs proving non-idempotent mutations NEVER auto-retry on 429/500/502/503/network_error!
    var create_args = try json_util.parseValue(gpa, "{\"team\":\"LEB\",\"title\":\"Must never duplicate\"}");
    defer create_args.deinit();

    var comment_args = try json_util.parseValue(gpa, "{\"identifier\":\"11111111-1111-4111-8111-111111111111\",\"body\":\"Single shot\"}");
    defer comment_args.deinit();

    for (1..257) |seed_usize| {
        const seed: u64 = @intCast(seed_usize);
        var prng = std.Random.DefaultPrng.init(seed ^ 0x55AA_1234_9876_FEDC);
        const rng = prng.random();
        const fault_kind = rng.uintLessThan(u8, 5);
        const fault_resp: ports.HttpResponse = switch (fault_kind) {
            0 => .{ .id = 1, .status = 429, .headers = &.{.{ .name = "Retry-After", .value = "1" }}, .body = "{}" },
            1 => .{ .id = 1, .status = 500, .body = "err" },
            2 => .{ .id = 1, .status = 502, .body = "bad gw" },
            3 => .{ .id = 1, .status = 503, .body = "down" },
            else => .{ .id = 1, .status = 0, .network_error = "ETIMEDOUT" },
        };

        // 2a. issues.create: stage 1 (team resolve, idempotent) succeeds -> stage 2 (issueCreate, non-idempotent) faults -> MUST fail immediately with 0 retries!
        {
            const s = try session.Session.createTyped(gpa, .{
                .op_name = "issues.create",
                .args = create_args.value,
                .token = "lin_api_dst",
                .now_ms = 1_700_000_000_000,
                .rng_seed = seed,
            });
            defer s.destroy();

            const e1 = try s.stepTyped(.start);
            try std.testing.expect(e1 == .http_batch);

            const e2 = try s.stepTyped(.{
                .http_responses = .{
                    .responses = &.{.{ .id = 1, .status = 200, .body = "{\"data\":{\"teams\":{\"nodes\":[{\"id\":\"team-1\"}]}}}" }},
                    .now_ms = 1_700_000_000_050,
                },
            });
            try std.testing.expect(e2 == .http_batch);
            try std.testing.expect(std.mem.find(u8, e2.http_batch[0].body.?, "issueCreate") != null);

            const e3 = try s.stepTyped(.{
                .http_responses = .{
                    .responses = &.{fault_resp},
                    .now_ms = 1_700_000_000_100,
                },
            });
            // CRITICAL: must NEVER emit .sleep_ms or .http_batch for a failed non-idempotent mutation!
            try std.testing.expect(e3 == .err);
        }

        // 2b. comments.add (UUID skips resolve -> direct non-idempotent commentCreate): MUST fail immediately with 0 retries!
        {
            const s = try session.Session.createTyped(gpa, .{
                .op_name = "comments.add",
                .args = comment_args.value,
                .token = "lin_api_dst",
                .now_ms = 1_700_000_000_000,
                .rng_seed = seed,
            });
            defer s.destroy();

            const e1 = try s.stepTyped(.start);
            try std.testing.expect(e1 == .http_batch);
            try std.testing.expect(std.mem.find(u8, e1.http_batch[0].body.?, "commentCreate") != null);

            const e2 = try s.stepTyped(.{
                .http_responses = .{
                    .responses = &.{fault_resp},
                    .now_ms = 1_700_000_000_100,
                },
            });
            try std.testing.expect(e2 == .err);
        }
    }

    // 3. Partial GraphQL alias failure on pull.issues preserves hydrated items + reports missing.
    {
        var pull_args = try json_util.parseValue(gpa, "{\"identifiers\":[\"LEB-1\",\"LEB-2\",\"LEB-3\"]}");
        defer pull_args.deinit();
        const s = try session.Session.createTyped(gpa, .{
            .op_name = "pull.issues",
            .args = pull_args.value,
            .token = "lin_api_dst",
        });
        defer s.destroy();
        const e1 = try s.stepTyped(.start);
        try std.testing.expect(e1 == .http_batch);

        const e2 = try s.stepTyped(.{
            .http_responses = .{
                .responses = &.{.{
                    .id = 1,
                    .status = 200,
                    .body = "{\"data\":{\"a0\":{\"id\":\"u1\",\"identifier\":\"LEB-1\",\"title\":\"One\",\"description\":\"D1\",\"priority\":1,\"url\":\"https://linear.app/1\",\"updatedAt\":\"2026-12-06T00:00:00Z\",\"state\":{\"id\":\"s1\",\"name\":\"Todo\",\"type\":\"unstarted\"}},\"a1\":null,\"a2\":{\"id\":\"u3\",\"identifier\":\"LEB-3\",\"title\":\"Three\",\"description\":\"D3\",\"priority\":2,\"url\":\"https://linear.app/3\",\"updatedAt\":\"2026-12-06T00:00:00Z\",\"state\":{\"id\":\"s1\",\"name\":\"Todo\",\"type\":\"unstarted\"}}},\"errors\":[{\"message\":\"Entity not found\"}]}",
                }},
            },
        });
        try std.testing.expect(e2 == .done);
        try std.testing.expect(std.mem.find(u8, e2.done, "\"hydrated_count\":2") != null);
        try std.testing.expect(std.mem.find(u8, e2.done, "\"missing\":[\"LEB-2\"]") != null);
    }
}

test "DST VOPR: Governor pre-flight throttling, cooldown expiry, and snapshot persistence across simulated DO wakes" {
    const gpa = std.testing.allocator;

    var persisted_snapshot: ?[]u8 = null;
    defer if (persisted_snapshot) |buf| gpa.free(buf);

    var virtual_now_ms: i64 = 1_750_000_000_000;
    var throttle_events: usize = 0;

    for (1..65) |wake_idx| {
        const seed: u64 = @intCast(wake_idx * 97);

        // Simulate Durable Object cold wake: reload Governor from JSON snapshot.
        var gov: rate_limit.Governor = if (persisted_snapshot) |snap| blk: {
            var parsed = try json_util.parseValue(gpa, snap);
            defer parsed.deinit();
            break :blk rate_limit.Governor.loadSnapshotJson(parsed.value);
        } else .{};

        // Pre-flight check: if throttled, advance virtual clock and verify throttling clears cleanly!
        const pre_delay = gov.nextDelayMs(virtual_now_ms, seed);
        if (pre_delay > 0) {
            try std.testing.expect(pre_delay <= rate_limit.DEFAULT_MAX_RATE_LIMIT_DELAY_MS);
            throttle_events += 1;
            virtual_now_ms += pre_delay;
            // After advancing past cooldown / reset window, governor must unblock (0 delay).
            try std.testing.expectEqual(@as(u32, 0), gov.nextDelayMs(virtual_now_ms, seed));
        }

        // Run a typed session and feed observed telemetry back into the Governor.
        const sess = try session.Session.createTyped(gpa, .{
            .op_name = "teams.list",
            .token = "lin_api_do",
            .workspace = "do-ws",
            .now_ms = virtual_now_ms,
            .rng_seed = seed,
        });
        defer sess.destroy();

        const e1 = try sess.stepTyped(.start);
        try std.testing.expect(e1 == .http_batch);

        var reset_buf: [24]u8 = undefined;
        const reset_str = json_util.fmtIntBuf(&reset_buf, virtual_now_ms + 3_000);

        if (wake_idx % 4 == 0) {
            // Simulate 429 cooldown observed into Governor.
            const e2 = try sess.stepTyped(.{
                .http_responses = .{
                    .responses = &.{.{
                        .id = 1,
                        .status = 429,
                        .headers = &.{.{ .name = "Retry-After", .value = "2" }},
                        .body = "{}",
                    }},
                    .now_ms = virtual_now_ms,
                },
            });
            try std.testing.expect(e2 == .sleep_ms);
            try std.testing.expectEqual(@as(u32, 2_000), e2.sleep_ms);
            gov.observe(sess.telemetry, virtual_now_ms);
            gov.recordRateLimited(e2.sleep_ms, virtual_now_ms);
            try std.testing.expect(gov.nextDelayMs(virtual_now_ms, 0) >= 2_000);
        } else if (wake_idx % 4 == 2) {
            // Simulate low remaining quota (1 request left, resets in 3s).
            const e2 = try sess.stepTyped(.{
                .http_responses = .{
                    .responses = &.{.{
                        .id = 1,
                        .status = 200,
                        .headers = &.{
                            .{ .name = "X-RateLimit-Requests-Remaining", .value = "1" },
                            .{ .name = "X-RateLimit-Requests-Reset", .value = reset_str },
                        },
                        .body = "{\"data\":{\"teams\":{\"nodes\":[]}}}",
                    }},
                    .now_ms = virtual_now_ms,
                },
            });
            try std.testing.expect(e2 == .done);
            gov.observe(sess.telemetry, virtual_now_ms);
            try std.testing.expectEqual(@as(u32, 3_000), gov.nextDelayMs(virtual_now_ms, 0));
        } else {
            // Healthy quota restores remaining count.
            const e2 = try sess.stepTyped(.{
                .http_responses = .{
                    .responses = &.{.{
                        .id = 1,
                        .status = 200,
                        .headers = &.{
                            .{ .name = "X-RateLimit-Requests-Remaining", .value = "1200" },
                            .{ .name = "X-RateLimit-Requests-Reset", .value = reset_str },
                        },
                        .body = "{\"data\":{\"teams\":{\"nodes\":[]}}}",
                    }},
                    .now_ms = virtual_now_ms,
                },
            });
            try std.testing.expect(e2 == .done);
            gov.observe(sess.telemetry, virtual_now_ms);
            try std.testing.expectEqual(@as(u32, 0), gov.nextDelayMs(virtual_now_ms, 0));
        }

        // Persist snapshot before simulated DO hibernation.
        var out: std.Io.Writer.Allocating = .init(gpa);
        errdefer out.deinit();
        var jw: std.json.Stringify = .{ .writer = &out.writer };
        try gov.writeSnapshotJson(&jw);
        if (persisted_snapshot) |old| gpa.free(old);
        persisted_snapshot = try out.toOwnedSlice();

        virtual_now_ms += 100;
    }

    try std.testing.expect(throttle_events >= 16);
}

test "DST: MAX_SESSION_STEPS guard, publish.review CAS + 51-target fail-closed, issues.get/publish.apply 51-item caps, and 50-range bound" {
    const gpa = std.testing.allocator;
    var arena_impl = std.heap.ArenaAllocator.init(gpa);
    defer arena_impl.deinit();
    const arena = arena_impl.allocator();

    // 1. publish.review CAS conflict detection + unified Myers diff.
    {
        const args = try json_util.parseValueLeaky(arena,
            \\{"changes":[{"op":"update","identifier":"LEB-42","description":"line1\nline2-new\n","expected_updated_at":"2026-12-01T00:00:00Z"}]}
        );
        const s = try session.Session.createTyped(gpa, .{
            .op_name = "publish.review",
            .args = args,
            .token = "lin_api_dst",
        });
        defer s.destroy();
        const e1 = try s.stepTyped(.start);
        try std.testing.expect(e1 == .http_batch);
        try std.testing.expect(std.mem.find(u8, e1.http_batch[0].body.?, "PublishPreflight") != null);

        const e2 = try s.stepTyped(.{
            .http_responses = .{
                .responses = &.{.{
                    .id = 1,
                    .status = 200,
                    .body = "{\"data\":{\"a0\":{\"id\":\"iss-42\",\"identifier\":\"LEB-42\",\"title\":\"T\",\"description\":\"line1\\nline2-old\\n\",\"updatedAt\":\"2026-12-05T00:00:00Z\",\"state\":{\"name\":\"Todo\"}}}}",
                }},
            },
        });
        try std.testing.expect(e2 == .done);
        try std.testing.expect(std.mem.find(u8, e2.done, "\"valid\":false") != null);
        try std.testing.expect(std.mem.find(u8, e2.done, "\"conflict_count\":1") != null);
        try std.testing.expect(std.mem.find(u8, e2.done, "\"conflict\":true") != null);
        try std.testing.expect(std.mem.find(u8, e2.done, "-line2-old") != null);
        try std.testing.expect(std.mem.find(u8, e2.done, "+line2-new") != null);
    }

    // Helper to build N unique items JSON array.
    var num_buf: [24]u8 = undefined;

    // 2. publish.review MUST fail closed at 51 unique targets (never truncate silently!).
    {
        var arr = std.json.Array.init(arena);
        for (1..ports.MAX_BATCH_SIZE + 2) |i| {
            var obj = std.json.ObjectMap.empty;
            try obj.put(arena, "op", .{ .string = "update" });
            try obj.put(arena, "identifier", .{ .string = try json_util.concatSlices(arena, &.{ "LEB-", json_util.fmtUintBuf(&num_buf, i) }) });
            try obj.put(arena, "title", .{ .string = "T" });
            try arr.append(.{ .object = obj });
        }
        var root_obj = std.json.ObjectMap.empty;
        try root_obj.put(arena, "changes", .{ .array = arr });

        const s = try session.Session.createTyped(gpa, .{
            .op_name = "publish.review",
            .args = .{ .object = root_obj },
            .token = "lin_api_dst",
        });
        defer s.destroy();
        const eff = try s.stepTyped(.start);
        try std.testing.expect(eff == .err);
        try std.testing.expect(std.mem.find(u8, eff.err, "\"validation_error\"") != null);
    }

    // 3. issues.get MUST fail closed at 51 identifiers AND succeed cleanly at 50 identifiers.
    {
        var arr51 = std.json.Array.init(arena);
        for (1..ports.MAX_BATCH_SIZE + 2) |i| {
            try arr51.append(.{ .string = try json_util.concatSlices(arena, &.{ "LEB-", json_util.fmtUintBuf(&num_buf, i) }) });
        }
        var obj51 = std.json.ObjectMap.empty;
        try obj51.put(arena, "identifiers", .{ .array = arr51 });

        const s51 = try session.Session.createTyped(gpa, .{
            .op_name = "issues.get",
            .args = .{ .object = obj51 },
            .token = "lin_api_dst",
        });
        defer s51.destroy();
        const e51 = try s51.stepTyped(.start);
        try std.testing.expect(e51 == .err);
        try std.testing.expect(std.mem.find(u8, e51.err, "\"validation_error\"") != null);

        // Exact 50 succeeds with bounded finishIssuesGet loop.
        var arr50 = std.json.Array.init(arena);
        for (1..ports.MAX_BATCH_SIZE + 1) |i| {
            try arr50.append(.{ .string = try json_util.concatSlices(arena, &.{ "LEB-", json_util.fmtUintBuf(&num_buf, i) }) });
        }
        var obj50 = std.json.ObjectMap.empty;
        try obj50.put(arena, "identifiers", .{ .array = arr50 });

        const s50 = try session.Session.createTyped(gpa, .{
            .op_name = "issues.get",
            .args = .{ .object = obj50 },
            .token = "lin_api_dst",
        });
        defer s50.destroy();
        const e50_req = try s50.stepTyped(.start);
        try std.testing.expect(e50_req == .http_batch);
        try std.testing.expectEqual(ports.MAX_BATCH_SIZE, s50.requested_count);

        const e50_done = try s50.stepTyped(.{
            .http_responses = .{
                .responses = &.{.{
                    .id = 1,
                    .status = 200,
                    .body = "{\"data\":{\"a0\":{\"id\":\"u0\",\"identifier\":\"LEB-1\",\"title\":\"First\",\"state\":{\"name\":\"Todo\",\"type\":\"unstarted\"}},\"a49\":{\"id\":\"u49\",\"identifier\":\"LEB-50\",\"title\":\"Last\",\"state\":{\"name\":\"Done\",\"type\":\"completed\"}}}}",
                }},
            },
        });
        try std.testing.expect(e50_done == .done);
        try std.testing.expect(std.mem.find(u8, e50_done.done, "\"count\":2") != null);
        try std.testing.expect(std.mem.find(u8, e50_done.done, "\"LEB-50\"") != null);
    }

    // 4. publish.apply MUST fail closed at 51 changes.
    {
        var arr51 = std.json.Array.init(arena);
        for (1..ports.MAX_BATCH_SIZE + 2) |i| {
            var ch = std.json.ObjectMap.empty;
            try ch.put(arena, "op", .{ .string = "update" });
            try ch.put(arena, "identifier", .{ .string = try json_util.concatSlices(arena, &.{ "LEB-", json_util.fmtUintBuf(&num_buf, i) }) });
            try ch.put(arena, "title", .{ .string = "X" });
            try arr51.append(.{ .object = ch });
        }
        var args51 = std.json.ObjectMap.empty;
        try args51.put(arena, "review_id", .{ .string = "pub_test" });
        try args51.put(arena, "content_hash", .{ .string = "0000" });
        try args51.put(arena, "confirm", .{ .bool = true });
        try args51.put(arena, "changes", .{ .array = arr51 });

        const s = try session.Session.createTyped(gpa, .{
            .op_name = "publish.apply",
            .args = .{ .object = args51 },
            .token = "lin_api_dst",
        });
        defer s.destroy();
        const eff = try s.stepTyped(.start);
        try std.testing.expect(eff == .err);
        try std.testing.expect(std.mem.find(u8, eff.err, "\"validation_error\"") != null);
    }

    // 5. pull.issues with 50 huge ranges fails closed immediately via bounded expandIdentifierRanges.
    {
        var ranges_arr = std.json.Array.init(arena);
        for (0..50) |_| {
            try ranges_arr.append(.{ .string = "LEB-1..LEB-200" });
        }
        var args = std.json.ObjectMap.empty;
        try args.put(arena, "identifiers", .{ .array = ranges_arr });

        const s = try session.Session.createTyped(gpa, .{
            .op_name = "pull.issues",
            .args = .{ .object = args },
            .token = "lin_api_dst",
        });
        defer s.destroy();
        const eff = try s.stepTyped(.start);
        try std.testing.expect(eff == .err);
        try std.testing.expect(std.mem.find(u8, eff.err, "\"validation_error\"") != null);

        // Direct unit check on expandIdentifierRanges as well.
        var raw_ranges: [50][]const u8 = undefined;
        for (&raw_ranges) |*r| r.* = "LEB-1..LEB-200";
        try std.testing.expectError(error.TooManyIdentifiers, ops_workspace.expandIdentifierRanges(arena, &raw_ranges));
    }

    // 6. MAX_SESSION_STEPS guard fails closed cleanly.
    {
        const s = try session.Session.createTyped(gpa, .{
            .op_name = "teams.list",
            .token = "lin_api_dst",
        });
        defer s.destroy();
        s.step_count = ports.MAX_SESSION_STEPS;
        const eff = try s.stepTyped(.start);
        try std.testing.expect(eff == .err);
        try std.testing.expect(std.mem.find(u8, eff.err, "exceeded maximum step limit") != null);
    }
}

test "DST Fuzz: deep recursion & adversarial inputs against yaml, regex, toon, json_util, and large divergent diff" {
    const gpa = std.testing.allocator;
    var arena_impl = std.heap.ArenaAllocator.init(gpa);
    defer arena_impl.deinit();
    const arena = arena_impl.allocator();

    // 1. YAML deep recursion (flow arrays & nested mappings > yaml.MAX_DEPTH) + 128 seeded random byte fuzz runs.
    {
        var flow_nested: std.Io.Writer.Allocating = .init(arena);
        for (0..yaml.MAX_DEPTH + 16) |_| try flow_nested.writer.writeByte('[');
        try flow_nested.writer.writeByte('1');
        for (0..yaml.MAX_DEPTH + 16) |_| try flow_nested.writer.writeByte(']');
        try std.testing.expectError(error.MaxDepthExceeded, yaml.parse(arena, flow_nested.written()));

        var block_nested: std.Io.Writer.Allocating = .init(arena);
        for (0..yaml.MAX_DEPTH + 16) |d| {
            for (0..d) |_| try block_nested.writer.writeAll("  ");
            try block_nested.writer.writeAll("k:\n");
        }
        const blk_res = yaml.parse(arena, block_nested.written());
        try std.testing.expectError(error.MaxDepthExceeded, blk_res);

        var prng = std.Random.DefaultPrng.init(0xA11CE_F022);
        const rng = prng.random();
        const alphabet = "abc:- []{},\"'#\n \t0123456789\\|>";
        var fuzz_buf: [192]u8 = undefined;
        for (0..128) |_| {
            const len = 1 + rng.uintLessThan(usize, fuzz_buf.len);
            for (fuzz_buf[0..len]) |*b| b.* = alphabet[rng.uintLessThan(usize, alphabet.len)];
            var fuzz_arena = std.heap.ArenaAllocator.init(gpa);
            defer fuzz_arena.deinit();
            _ = yaml.parse(fuzz_arena.allocator(), fuzz_buf[0..len]) catch {};
            _ = yaml.splitFrontmatter(fuzz_arena.allocator(), fuzz_buf[0..len]) catch {};
        }
    }

    // 2. Regex deep recursion, ReDoS immunity, and 128 seeded random patterns.
    {
        var deep_re: std.Io.Writer.Allocating = .init(arena);
        for (0..regex.MAX_DEPTH + 10) |_| try deep_re.writer.writeByte('(');
        try deep_re.writer.writeByte('a');
        for (0..regex.MAX_DEPTH + 10) |_| try deep_re.writer.writeByte(')');
        try std.testing.expectError(error.MaxDepthExceeded, regex.Regex.compile(arena, deep_re.written()));

        // Classic ReDoS pattern runs in linear PikeVM time with zero exponential blowup!
        const redos = try regex.Regex.compile(arena, "(a+)+b");
        const hay: [200]u8 = @splat('a');
        const m = try redos.findAt(arena, &hay, 0);
        try std.testing.expect(m == null);

        var prng = std.Random.DefaultPrng.init(0xBEAD_5EED);
        const rng = prng.random();
        const re_chars = "ab()[]*+?|^$.\\01-";
        var pat_buf: [48]u8 = undefined;
        for (0..128) |_| {
            const len = 1 + rng.uintLessThan(usize, pat_buf.len);
            for (pat_buf[0..len]) |*b| b.* = re_chars[rng.uintLessThan(usize, re_chars.len)];
            var re_arena = std.heap.ArenaAllocator.init(gpa);
            defer re_arena.deinit();
            if (regex.Regex.compile(re_arena.allocator(), pat_buf[0..len])) |compiled| {
                _ = compiled.findAt(re_arena.allocator(), "aaabbb01a", 0) catch {};
            } else |_| {}
        }
    }

    // 3. TOON & json_util deep nesting (> MAX_DEPTH) + Session clean error recovery on MaxDepthExceeded.
    {
        var deep_val: std.json.Value = .{ .integer = 7 };
        for (0..json_util.MAX_WRITE_DEPTH + 4) |_| {
            var arr = std.json.Array.init(arena);
            try arr.append(deep_val);
            deep_val = .{ .array = arr };
        }
        try std.testing.expectError(error.MaxDepthExceeded, json_util.writeValueAlloc(arena, deep_val, .{}));

        var deep_json: std.Io.Writer.Allocating = .init(arena);
        for (0..toon.MAX_DEPTH + 4) |_| try deep_json.writer.writeAll("{\"a\":");
        try deep_json.writer.writeByte('1');
        for (0..toon.MAX_DEPTH + 4) |_| try deep_json.writer.writeByte('}');
        try std.testing.expectError(error.MaxDepthExceeded, toon.encodeJsonForAgent(gpa, deep_json.written(), .toon));
        try std.testing.expectError(error.MaxDepthExceeded, toon.encodeJsonForAgent(gpa, deep_json.written(), .pretty));

        // Feed deeply nested `variables` into Session `raw.graphql` -> must recover cleanly as structured `.err`!
        var deep_obj = std.json.ObjectMap.empty;
        try deep_obj.put(arena, "nested", deep_val);
        var raw_args = std.json.ObjectMap.empty;
        try raw_args.put(arena, "query", .{ .string = "query { viewer { id } }" });
        try raw_args.put(arena, "variables", .{ .object = deep_obj });

        const s = try session.Session.createTyped(gpa, .{
            .op_name = "raw.graphql",
            .args = .{ .object = raw_args },
            .token = "lin_api_dst",
        });
        defer s.destroy();
        const eff = try s.stepTyped(.start);
        try std.testing.expect(eff == .err);
        try std.testing.expect(std.mem.find(u8, eff.err, "\"invalid_arguments\"") != null);
    }

    // 4. Diff: large completely divergent inputs (> DEFAULT_MAX_D = 512) + 32 seeded random edits.
    {
        var old_big: std.Io.Writer.Allocating = .init(arena);
        var new_big: std.Io.Writer.Allocating = .init(arena);
        var nbuf: [24]u8 = undefined;
        for (0..600) |i| {
            const ns = json_util.fmtUintBuf(&nbuf, i);
            try old_big.writer.writeAll("old-line-");
            try old_big.writer.writeAll(ns);
            try old_big.writer.writeByte('\n');
            try new_big.writer.writeAll("new-line-");
            try new_big.writer.writeAll(ns);
            try new_big.writer.writeByte('\n');
        }
        const patch_opt = try diff.createUnifiedPatch(arena, "a/big", "b/big", old_big.written(), new_big.written(), null, null, 3);
        try std.testing.expect(patch_opt != null);
        try std.testing.expect(std.mem.find(u8, patch_opt.?, "-old-line-0") != null);
        try std.testing.expect(std.mem.find(u8, patch_opt.?, "+new-line-599") != null);

        var prng = std.Random.DefaultPrng.init(0xD1FF_7E57);
        const rng = prng.random();
        const lines_pool = [_][]const u8{ "alpha", "beta", "gamma", "delta", "epsilon", "zeta", "eta", "theta" };
        for (0..32) |_| {
            var da = std.heap.ArenaAllocator.init(gpa);
            defer da.deinit();
            const a = da.allocator();
            var t1: std.Io.Writer.Allocating = .init(a);
            var t2: std.Io.Writer.Allocating = .init(a);
            const n1 = rng.uintLessThan(usize, 40);
            const n2 = rng.uintLessThan(usize, 40);
            for (0..n1) |_| {
                try t1.writer.writeAll(lines_pool[rng.uintLessThan(usize, lines_pool.len)]);
                try t1.writer.writeByte('\n');
            }
            for (0..n2) |_| {
                try t2.writer.writeAll(lines_pool[rng.uintLessThan(usize, lines_pool.len)]);
                try t2.writer.writeByte('\n');
            }
            const p = try diff.createUnifiedPatch(a, "a", "b", t1.written(), t2.written(), null, null, 2);
            if (std.mem.eql(u8, t1.written(), t2.written())) {
                try std.testing.expect(p == null);
            } else {
                try std.testing.expect(p != null);
            }
        }
    }
}

test "DST: Webhook HMAC verification, replay window, canonical issue_shell hash parity, and echo fingerprint consistency" {
    const gpa = std.testing.allocator;
    const secret = "whsec_dst_super_secret";
    var num_buf: [24]u8 = undefined;

    for (1..65) |seed_usize| {
        var arena_impl = std.heap.ArenaAllocator.init(gpa);
        defer arena_impl.deinit();
        const arena = arena_impl.allocator();

        const ts: i64 = 1_750_000_000_000 + @as(i64, @intCast(seed_usize * 1_000));
        const id_s = json_util.fmtUintBuf(&num_buf, seed_usize);
        var ts_buf: [24]u8 = undefined;
        const ts_s = json_util.fmtIntBuf(&ts_buf, ts);

        const body = try json_util.concatSlices(arena, &.{
            "{\"action\":\"update\",\"type\":\"Issue\",\"url\":\"https://linear.app/leb/issue/LEB-",
            id_s,
            "\",\"webhookTimestamp\":",
            ts_s,
            ",\"actor\":{\"id\":\"actor-",
            id_s,
            "\"},\"data\":{\"id\":\"uuid-",
            id_s,
            "\",\"identifier\":\"LEB-",
            id_s,
            "\",\"title\":\"Issue ",
            id_s,
            "\",\"description\":\"Body content #",
            id_s,
            "\",\"priority\":2,\"updatedAt\":\"2026-12-06T00:00:",
            id_s,
            "Z\",\"state\":{\"id\":\"st-1\",\"name\":\"Todo\",\"type\":\"unstarted\"}}}",
        });

        var mac: [HmacSha256.mac_length]u8 = undefined;
        HmacSha256.create(&mac, body, secret);
        const sig_hex = std.fmt.bytesToHex(mac, .lower);

        // 1. Valid HMAC + within replay window passes.
        const ev1 = try webhook.ingestWebhook(arena, .{
            .secret = secret,
            .signature = &sig_hex,
            .now_ms = ts + 60_000,
            .raw_body = body,
        });
        try std.testing.expect(ev1.ok and ev1.verified);
        try std.testing.expectEqual(webhook.WebhookEventKind.issue, ev1.kind);
        try std.testing.expectEqual(webhook.MirrorAction.upsert, ev1.mirror_action);

        // 2. Identical replay produces bit-identical echo fingerprint.
        const ev2 = try webhook.ingestWebhook(arena, .{
            .secret = secret,
            .signature = &sig_hex,
            .now_ms = ts - 60_000,
            .raw_body = body,
        });
        try std.testing.expect(ev2.ok);
        try std.testing.expectEqualStrings(&ev1.fingerprint, &ev2.fingerprint);

        // 3. Single-character tampered signature fails closed.
        var bad_sig = sig_hex;
        bad_sig[0] = if (bad_sig[0] == '0') '1' else '0';
        const ev_bad = try webhook.ingestWebhook(arena, .{
            .secret = secret,
            .signature = &bad_sig,
            .now_ms = ts,
            .raw_body = body,
        });
        try std.testing.expect(!ev_bad.ok and !ev_bad.verified);
        try std.testing.expectEqualStrings("invalid_signature", ev_bad.error_code.?);

        // 4. Stale (past) and future timestamps outside skew window fail closed.
        const ev_stale = try webhook.ingestWebhook(arena, .{
            .secret = secret,
            .signature = &sig_hex,
            .now_ms = ts + 300_001,
            .raw_body = body,
        });
        try std.testing.expect(!ev_stale.ok and ev_stale.verified);
        try std.testing.expectEqualStrings("stale_timestamp", ev_stale.error_code.?);

        const ev_future = try webhook.ingestWebhook(arena, .{
            .secret = secret,
            .signature = &sig_hex,
            .now_ms = ts - 300_001,
            .raw_body = body,
        });
        try std.testing.expect(!ev_future.ok and ev_future.verified);
        try std.testing.expectEqualStrings("stale_timestamp", ev_future.error_code.?);

        // 5. On sample seeds, verify canonical webhook issue_shell description_hash matches Session issues.get byte-for-byte!
        if (seed_usize <= 4) {
            const wh_json = try webhook.ingestWebhookJson(gpa, .{
                .secret = secret,
                .signature = &sig_hex,
                .now_ms = ts,
                .raw_body = body,
            });
            defer gpa.free(wh_json);
            const wh_parsed = try json_util.parseValueLeaky(arena, wh_json);
            const wh_hash = json_util.getPathStr(wh_parsed, &.{ "issue_shell", "metadata", "_server", "description_hash" }).?;

            const get_args = try json_util.parseValueLeaky(arena, try json_util.concatSlices(arena, &.{ "{\"identifier\":\"LEB-", id_s, "\"}" }));
            const sess = try session.Session.createTyped(gpa, .{
                .op_name = "issues.get",
                .args = get_args,
                .token = "lin_api_dst",
            });
            defer sess.destroy();
            _ = try sess.stepTyped(.start);
            const gql_body = try json_util.concatSlices(arena, &.{
                "{\"data\":{\"a0\":{\"id\":\"uuid-",
                id_s,
                "\",\"identifier\":\"LEB-",
                id_s,
                "\",\"title\":\"Issue ",
                id_s,
                "\",\"description\":\"Body content #",
                id_s,
                "\",\"priority\":2,\"url\":\"https://linear.app/leb/issue/LEB-",
                id_s,
                "\",\"updatedAt\":\"2026-12-06T00:00:",
                id_s,
                "Z\",\"state\":{\"id\":\"st-1\",\"name\":\"Todo\",\"type\":\"unstarted\"}}}}",
            });
            const done = try sess.stepTyped(.{
                .http_responses = .{ .responses = &.{.{ .id = 1, .status = 200, .body = gql_body }} },
            });
            try std.testing.expect(done == .done);
            const sess_parsed = try json_util.parseValueLeaky(arena, done.done);
            const sess_hash = json_util.getPathStr(sess_parsed, &.{ "issue", "metadata", "_server", "description_hash" }).?;
            try std.testing.expectEqualStrings(sess_hash, wh_hash);
        }
    }

    // 6. Distinct (kind|action|entity_id|updated_at) tuples produce distinct fingerprints.
    {
        var arena_impl = std.heap.ArenaAllocator.init(gpa);
        defer arena_impl.deinit();
        const arena = arena_impl.allocator();
        const b1 = "{\"action\":\"update\",\"type\":\"Issue\",\"data\":{\"id\":\"i-1\",\"updatedAt\":\"2026-12-06T00:00:01Z\"}}";
        const b2 = "{\"action\":\"update\",\"type\":\"Issue\",\"data\":{\"id\":\"i-1\",\"updatedAt\":\"2026-12-06T00:00:02Z\"}}";
        var m1: [HmacSha256.mac_length]u8 = undefined;
        var m2: [HmacSha256.mac_length]u8 = undefined;
        HmacSha256.create(&m1, b1, secret);
        HmacSha256.create(&m2, b2, secret);
        const s1 = std.fmt.bytesToHex(m1, .lower);
        const s2 = std.fmt.bytesToHex(m2, .lower);
        const e1 = try webhook.ingestWebhook(arena, .{ .secret = secret, .signature = &s1, .raw_body = b1 });
        const e2 = try webhook.ingestWebhook(arena, .{ .secret = secret, .signature = &s2, .raw_body = b2 });
        try std.testing.expect(!std.mem.eql(u8, &e1.fingerprint, &e2.fingerprint));
    }
}

test "DST regression: multi-step X-RateLimit-Endpoint-Name survives freed/poisoned header arena and huge max_bytes clamps cleanly" {
    const gpa = std.testing.allocator;
    var arena_impl = std.heap.ArenaAllocator.init(gpa);
    defer arena_impl.deinit();
    const arena = arena_impl.allocator();

    // 1. Multi-step comments.add: feed transient heap-allocated X-RateLimit-Endpoint-Name on step 1,
    //    poison + free it immediately, then complete step 2 and confirm intact endpoint name in _meta!
    {
        const args = try json_util.parseValueLeaky(arena, "{\"identifier\":\"LEB-42\",\"body\":\"hello\"}");
        const s = try session.Session.createTyped(gpa, .{
            .op_name = "comments.add",
            .args = args,
            .token = "lin_api_dst",
        });
        defer s.destroy();

        const e1 = try s.stepTyped(.start);
        try std.testing.expect(e1 == .http_batch);

        const transient_ep = try gpa.dupe(u8, "issueResolveEndpoint");
        const e2 = try s.stepTyped(.{
            .http_responses = .{
                .responses = &.{.{
                    .id = 1,
                    .status = 200,
                    .headers = &.{
                        .{ .name = "X-RateLimit-Endpoint-Name", .value = transient_ep },
                        .{ .name = "X-RateLimit-Endpoint-Requests-Remaining", .value = "99" },
                    },
                    .body = "{\"data\":{\"issue\":{\"id\":\"00000000-0000-4000-8000-000000000042\",\"identifier\":\"LEB-42\"}}}",
                }},
            },
        });
        // Poison and free transient header buffer before step 2!
        @memset(transient_ep, 0xAA);
        gpa.free(transient_ep);

        try std.testing.expect(e2 == .http_batch);
        const e3 = try s.stepTyped(.{
            .http_responses = .{
                .responses = &.{.{
                    .id = 2,
                    .status = 200,
                    .body = "{\"data\":{\"commentCreate\":{\"success\":true,\"comment\":{\"id\":\"c-1\",\"body\":\"hello\",\"createdAt\":\"2026-12-06T00:00:00Z\",\"url\":\"https://linear.app/leb/issue/LEB-42#c-1\"}}}}",
                }},
            },
        });
        try std.testing.expect(e3 == .done);
        try std.testing.expect(std.mem.find(u8, e3.done, "\"name\":\"issueResolveEndpoint\"") != null);
    }

    // 2. Huge max_bytes (> u32 maxInt): json_util.getPositiveUsize clamps cleanly as defense-in-depth,
    //    and Session schema validation rejects > 10M fail-closed without trapping/wrapping on wasm32.
    {
        const raw_huge = try json_util.parseValueLeaky(arena, "{\"max_bytes\":5000000000,\"zero\":0,\"neg\":-42}");
        const clamped = json_util.getPositiveUsize(raw_huge.object, "max_bytes").?;
        try std.testing.expectEqual(@as(usize, @intCast(@min(@as(u64, 5_000_000_000), @as(u64, std.math.maxInt(usize))))), clamped);
        try std.testing.expect(json_util.getPositiveUsize(raw_huge.object, "zero") == null);
        try std.testing.expect(json_util.getPositiveUsize(raw_huge.object, "neg") == null);

        const args = try json_util.parseValueLeaky(arena, "{\"identifier\":\"LEB-9\",\"max_bytes\":5000000000}");
        const s = try session.Session.createTyped(gpa, .{
            .op_name = "issues.get",
            .args = args,
            .token = "lin_api_dst",
        });
        defer s.destroy();
        const e1 = try s.stepTyped(.start);
        try std.testing.expect(e1 == .err);
        try std.testing.expect(std.mem.find(u8, e1.err, "\"invalid_arguments\"") != null);
    }
}
