const std = @import("std");
const core = @import("lebop_core");
const test_util = @import("test_util.zig");

pub fn main(init: std.process.Init) !void {
    const gpa = init.gpa;
    const io = init.io;
    const base_env = init.environ_map;

    var arena_impl = std.heap.ArenaAllocator.init(gpa);
    defer arena_impl.deinit();
    const arena = arena_impl.allocator();

    const argv = try init.minimal.args.toSlice(arena);
    var live = false;
    var bin_path: []const u8 = "zig-out/bin/lebop";
    var i: usize = 1;
    while (i < argv.len) : (i += 1) {
        if (std.mem.eql(u8, argv[i], "--live")) {
            live = true;
        } else if (std.mem.eql(u8, argv[i], "--bin") and i + 1 < argv.len) {
            i += 1;
            bin_path = argv[i];
        }
    }

    const now_ns = std.Io.Clock.awake.now(io).nanoseconds;
    const stamp: u64 = @intCast(@abs(now_ns));
    const tmp_dir = try std.fmt.allocPrint(arena, "/tmp/lebop-zig-e2e-{d}", .{stamp});
    defer std.Io.Dir.cwd().deleteTree(io, tmp_dir) catch {};
    try std.Io.Dir.cwd().createDirPath(io, tmp_dir);

    // --- 1. Offline CLI checks ---
    {
        const ver = try runCli(gpa, arena, io, base_env, bin_path, &.{"--version"}, &.{});
        try expect(ver.exit_code == 0, "expected --version exit 0");
        const trimmed = std.mem.trim(u8, ver.stdout, " \t\r\n");
        try expect(std.mem.eql(u8, trimmed, core.version.VERSION), "unexpected --version output");

        const help = try runCli(gpa, arena, io, base_env, bin_path, &.{"help"}, &.{});
        try expect(help.exit_code == 0, "help failed");
        try expect(std.mem.find(u8, help.stdout, "schema_version: 2") != null and std.mem.find(u8, help.stdout, "cmds[") != null, "help not TOON");

        // Per-command --help (mirrors release.yml binary smoke checks)
        const help_cmds = [_][]const []const u8{
            &.{ "list", "--help" },
            &.{ "plan", "--help" },
            &.{ "project", "--help" },
            &.{ "initiative", "--help" },
            &.{ "mcp", "--help" },
            &.{ "auth", "--help" },
            &.{ "help", "set" },
        };
        for (help_cmds) |hc| {
            const r = try runCli(gpa, arena, io, base_env, bin_path, hc, &.{});
            const has_sv = std.mem.find(u8, r.stdout, "schema_version: 2") != null or
                std.mem.find(u8, r.stdout, "\"schema_version\":2") != null;
            try expect(r.exit_code == 0 and has_sv, "subcommand --help failed");
        }

        const lint_res = try runCli(
            gpa,
            arena,
            io,
            base_env,
            bin_path,
            &.{ "lint", "--text", "| a | b |\n|---|---|\n| 1. x | - y |\nPara\n---", "--fix", "--format", "json" },
            &.{},
        );
        try expect(lint_res.exit_code == 0, "lint --fix failed");
        const lint_val = try parseJson(arena, lint_res.stdout);
        try expect(getBool(lint_val, "fixed") == true and getInt(lint_val, "remaining_warning_count") == 0, "lint fix mismatch");

        const bad = try runCli(gpa, arena, io, base_env, bin_path, &.{"nonexistent-cmd"}, &.{});
        try expect(bad.exit_code == 2, "unknown cmd must exit 2");

        // Regression checks: plan --help lists `plan apply` exactly once, and dangling value flags exit 2
        const plan_help = try runCli(gpa, arena, io, base_env, bin_path, &.{ "plan", "--help", "--format", "json" }, &.{});
        try expect(plan_help.exit_code == 0, "plan --help --format json failed");
        const first_pa = std.mem.find(u8, plan_help.stdout, "\"plan apply\"") orelse return error.AssertionFailed;
        try expect(std.mem.find(u8, plan_help.stdout[first_pa + 12 ..], "\"plan apply\"") == null, "plan --help duplicated plan apply");

        const missing_val = try runCli(gpa, arena, io, base_env, bin_path, &.{ "list", "--limit" }, &.{});
        try expect(missing_val.exit_code == 2, "dangling value flag must exit 2");

        // Comment-preserving YAML config patch
        const tmp_home = try std.fmt.allocPrint(arena, "{s}/home", .{tmp_dir});
        try std.Io.Dir.cwd().createDirPath(io, tmp_home);
        const cfg_path = try std.fmt.allocPrint(arena, "{s}/config.yaml", .{tmp_home});
        try writeFile(io, cfg_path, "# User comment must survive\nworkspace_team_defaults:\n  lebop-playground: OLD\n");
        const cfg_res = try runCli(
            gpa,
            arena,
            io,
            base_env,
            bin_path,
            &.{ "config", "set-team", "lebop-playground", "LEB", "--format", "json" },
            &.{.{ .k = "LEBOP_HOME", .v = tmp_home }},
        );
        try expect(cfg_res.exit_code == 0, "config set-team failed");
        const patched_yaml = try std.Io.Dir.cwd().readFileAlloc(io, cfg_path, arena, .limited(65536));
        try expect(
            std.mem.find(u8, patched_yaml, "# User comment must survive") != null and
                std.mem.find(u8, patched_yaml, "lebop-playground: LEB") != null,
            "yaml patch failed to preserve comment or update team",
        );

        // Auth status never leaks secret token
        const auth_st = try runCli(
            gpa,
            arena,
            io,
            base_env,
            bin_path,
            &.{ "auth", "status", "--format", "json" },
            &.{
                .{ .k = "LEBOP_HOME", .v = tmp_home },
                .{ .k = "LINEAR_API_KEY", .v = "lin_api_dummy_never_echo" },
            },
        );
        try expect(auth_st.exit_code == 0 and std.mem.find(u8, auth_st.stdout, "lin_api_dummy") == null, "auth status leaked or failed");

        // Declarative plan validate (Kahn topo sort)
        const tmp_plan = try std.fmt.allocPrint(arena, "{s}/plan", .{tmp_dir});
        try std.Io.Dir.cwd().createDirPath(io, tmp_plan);
        try writeFile(io, try std.fmt.allocPrint(arena, "{s}/_project.md", .{tmp_plan}), "---\nname: E2E Plan\nteam: LEB\n---\n\nOverview.\n");
        try writeFile(io, try std.fmt.allocPrint(arena, "{s}/epic.md", .{tmp_plan}), "---\ntitle: Epic\n---\n\nTop-level.\n");
        try writeFile(io, try std.fmt.allocPrint(arena, "{s}/child.md", .{tmp_plan}), "---\ntitle: Child\nparent: epic\n---\n\nSubtask.\n");
        const pv = try runCli(gpa, arena, io, base_env, bin_path, &.{ "plan", "validate", tmp_plan, "--format", "json" }, &.{});
        try expect(pv.exit_code == 0, "plan validate failed");
        const pv_val = try parseJson(arena, pv.stdout);
        try expect(getBool(pv_val, "valid") == true, "plan expected valid=true");
        const topo = getArr(pv_val, "topo_order") orelse return error.AssertionFailed;
        try expect(topo.len == 2 and std.mem.eql(u8, topo[0].string, "epic") and std.mem.eql(u8, topo[1].string, "child"), "topo_order mismatch");
    }

    // --- 2. Offline MCP stdio checks (compact=3, core=17, full=39 + error contracts) ---
    {
        const compact_lines = try runMcpSession(gpa, arena, io, base_env, bin_path, "compact", &.{
            "{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"initialize\",\"params\":{\"protocolVersion\":\"2024-11-05\",\"capabilities\":{},\"clientInfo\":{\"name\":\"e2e\",\"version\":\"1\"}}}",
            "{\"jsonrpc\":\"2.0\",\"method\":\"notifications/initialized\"}",
            "{\"jsonrpc\":\"2.0\",\"id\":2,\"method\":\"ping\"}",
            "{\"jsonrpc\":\"2.0\",\"id\":3,\"method\":\"tools/list\"}",
            "{\"jsonrpc\":\"2.0\",\"id\":4,\"method\":\"tools/call\",\"params\":{\"name\":\"lebop_call\",\"arguments\":{\"op\":\"lint_text\",\"arguments\":{\"content\":\"A\\n---\",\"fix\":true}}}}",
            "{\"jsonrpc\":\"2.0\",\"id\":5,\"method\":\"tools/call\",\"params\":{\"name\":\"no_such_tool\",\"arguments\":{}}}",
            "{\"jsonrpc\":\"2.0\",\"id\":6,\"method\":\"tools/call\",\"params\":{\"name\":\"list_issues\",\"arguments\":{\"bogus_param\":true}}}",
        }, &.{});
        try expect(compact_lines.len == 6, "compact MCP expected 6 responses");
        const r0 = try parseJson(arena, compact_lines[0]);
        try expect(std.mem.eql(u8, getNestedStr(r0, &.{ "result", "serverInfo", "version" }) orelse "", core.version.VERSION), "MCP serverInfo.version mismatch");
        const r2 = try parseJson(arena, compact_lines[2]);
        try expect((getNestedArr(r2, &.{ "result", "tools" }) orelse EMPTY_VALS).len == 3, "compact must expose 3 tools");
        try expect(std.mem.find(u8, compact_lines[3], "\\\"fixed\\\":true") != null, "lebop_call lint_text failed");
        try expect(std.mem.find(u8, compact_lines[4], "\"isError\":true") != null, "unknown tool must set isError");
        try expect(std.mem.find(u8, compact_lines[5], "unrecognized_keys") != null, "unrecognized key envelope mismatch");

        const core_lines = try runMcpSession(gpa, arena, io, base_env, bin_path, "core", &.{
            "{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"initialize\",\"params\":{\"protocolVersion\":\"2024-11-05\"}}",
            "{\"jsonrpc\":\"2.0\",\"id\":2,\"method\":\"tools/list\"}",
        }, &.{});
        try expect(core_lines.len == 2, "core MCP expected 2 responses");
        const core_list = try parseJson(arena, core_lines[1]);
        try expect((getNestedArr(core_list, &.{ "result", "tools" }) orelse EMPTY_VALS).len == 17, "core profile must expose exactly 17 tools");

        const full_lines = try runMcpSession(gpa, arena, io, base_env, bin_path, "full", &.{
            "{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"initialize\",\"params\":{\"protocolVersion\":\"2024-11-05\"}}",
            "{\"jsonrpc\":\"2.0\",\"id\":2,\"method\":\"tools/list\"}",
            "{\"jsonrpc\":\"2.0\",\"id\":3,\"method\":\"tools/call\",\"params\":{\"name\":\"list_workspaces\",\"arguments\":{}}}",
            "{\"jsonrpc\":\"2.0\",\"id\":4,\"method\":\"tools/call\",\"params\":{\"name\":\"cache_gc\",\"arguments\":{\"dry_run\":true}}}",
            try std.fmt.allocPrint(arena, "{{\"jsonrpc\":\"2.0\",\"id\":5,\"method\":\"tools/call\",\"params\":{{\"name\":\"plan_validate\",\"arguments\":{{\"dir\":\"{s}/plan\"}}}}}}", .{tmp_dir}),
            try std.fmt.allocPrint(arena, "{{\"jsonrpc\":\"2.0\",\"id\":6,\"method\":\"tools/call\",\"params\":{{\"name\":\"plan_lint\",\"arguments\":{{\"dir\":\"{s}/plan\",\"fix\":false}}}}}}", .{tmp_dir}),
        }, &.{.{ .k = "LEBOP_HOME", .v = try std.fmt.allocPrint(arena, "{s}/home", .{tmp_dir}) }});
        try expect(full_lines.len == 6, "full MCP expected 6 responses");
        const full_list = try parseJson(arena, full_lines[1]);
        try expect((getNestedArr(full_list, &.{ "result", "tools" }) orelse EMPTY_VALS).len == 104, "full profile must expose exactly 104 tools (103 v0.1.1 parity + list_users)");
        try expect(std.mem.find(u8, full_lines[2], "\"isError\":true") == null, "MCP list_workspaces failed");
        try expect(std.mem.find(u8, full_lines[3], "\"isError\":true") == null, "MCP cache_gc dry_run failed");
        try expect(std.mem.find(u8, full_lines[4], "\\\"valid\\\":true") != null, "MCP plan_validate dir failed");
        try expect(std.mem.find(u8, full_lines[5], "\"isError\":true") == null, "MCP plan_lint dir failed");

        // Legacy 2025-11-25 stdio session (initialize -> ping -> tools/list -> tools/call; no resultType)
        const legacy_2025_lines = try runMcpSession(gpa, arena, io, base_env, bin_path, "full", &.{
            "{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"initialize\",\"params\":{\"protocolVersion\":\"2025-11-25\",\"capabilities\":{},\"clientInfo\":{\"name\":\"e2e-legacy\",\"version\":\"1\"}}}",
            "{\"jsonrpc\":\"2.0\",\"method\":\"notifications/initialized\"}",
            "{\"jsonrpc\":\"2.0\",\"id\":2,\"method\":\"ping\"}",
            "{\"jsonrpc\":\"2.0\",\"id\":3,\"method\":\"tools/list\"}",
            "{\"jsonrpc\":\"2.0\",\"id\":4,\"method\":\"tools/call\",\"params\":{\"name\":\"lint_text\",\"arguments\":{\"content\":\"A\\n---\",\"fix\":true}}}",
        }, &.{});
        try expect(legacy_2025_lines.len == 4, "legacy 2025-11-25 MCP expected 4 responses");
        const leg_init = try parseJson(arena, legacy_2025_lines[0]);
        try expect(std.mem.eql(u8, getNestedStr(leg_init, &.{ "result", "protocolVersion" }) orelse "", "2025-11-25"), "legacy 2025-11-25 protocolVersion mismatch");
        try expect(getNested(leg_init, &.{ "result", "resultType" }) == null, "legacy initialize must omit resultType");
        const leg_ping = try parseJson(arena, legacy_2025_lines[1]);
        try expect(getNested(leg_ping, &.{ "result", "resultType" }) == null, "legacy ping must omit resultType");
        const leg_list = try parseJson(arena, legacy_2025_lines[2]);
        try expect(getNested(leg_list, &.{ "result", "resultType" }) == null, "legacy tools/list must omit resultType");
        try expect((getNestedArr(leg_list, &.{ "result", "tools" }) orelse EMPTY_VALS).len == 104, "legacy full tools/list count mismatch");
        const leg_call = try parseJson(arena, legacy_2025_lines[3]);
        try expect(getNested(leg_call, &.{ "result", "resultType" }) == null, "legacy tools/call must omit resultType");
        try expect(std.mem.find(u8, legacy_2025_lines[3], "\\\"fixed\\\":true") != null, "legacy lint_text call failed");

        // Modern 2026-07-28 stdio session (new subprocess, NO initialize):
        // server/discover -> ping -> tools/list -> tools/call -> unsupported version (-32022) -> post-discover initialize (-32601)
        const modern_lines = try runMcpSession(gpa, arena, io, base_env, bin_path, "full", &.{
            "{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"server/discover\",\"params\":{\"_meta\":{\"io.modelcontextprotocol/protocolVersion\":\"2026-07-28\"}}}",
            "{\"jsonrpc\":\"2.0\",\"id\":2,\"method\":\"ping\"}",
            "{\"jsonrpc\":\"2.0\",\"id\":3,\"method\":\"tools/list\"}",
            "{\"jsonrpc\":\"2.0\",\"id\":4,\"method\":\"tools/call\",\"params\":{\"name\":\"lint_text\",\"arguments\":{\"content\":\"A\\n---\",\"fix\":true}}}",
            "{\"jsonrpc\":\"2.0\",\"id\":5,\"method\":\"tools/list\",\"params\":{\"_meta\":{\"io.modelcontextprotocol/protocolVersion\":\"2099-01-01\"}}}",
            "{\"jsonrpc\":\"2.0\",\"id\":6,\"method\":\"initialize\",\"params\":{\"protocolVersion\":\"2025-11-25\"}}",
        }, &.{});
        try expect(modern_lines.len == 6, "modern 2026-07-28 MCP expected 6 responses");

        const m_disc = try parseJson(arena, modern_lines[0]);
        try expect(std.mem.eql(u8, getNestedStr(m_disc, &.{ "result", "resultType" }) orelse "", "complete"), "discover missing resultType=complete");
        const m_sv = getNestedArr(m_disc, &.{ "result", "supportedVersions" }) orelse EMPTY_VALS;
        try expect(jsonArrayHasStr(m_sv, "2026-07-28") and jsonArrayHasStr(m_sv, "2025-11-25"), "discover supportedVersions missing 2026-07-28 or 2025-11-25");
        try expect(getNested(m_disc, &.{ "result", "capabilities", "tools" }) != null, "discover missing capabilities.tools");
        try expect(std.mem.eql(u8, getNestedStr(m_disc, &.{ "result", "_meta", "io.modelcontextprotocol/serverInfo", "version" }) orelse "", core.version.VERSION), "discover serverInfo.version mismatch");
        try expect(getNestedInt(m_disc, &.{ "result", "ttlMs" }) == core.version.DEFAULT_DISCOVERY_TTL_MS, "discover ttlMs mismatch");
        try expect(std.mem.eql(u8, getNestedStr(m_disc, &.{ "result", "cacheScope" }) orelse "", "private"), "discover cacheScope mismatch");

        const m_ping = try parseJson(arena, modern_lines[1]);
        try expect(std.mem.eql(u8, getNestedStr(m_ping, &.{ "result", "resultType" }) orelse "", "complete"), "modern ping missing resultType=complete");

        const m_list = try parseJson(arena, modern_lines[2]);
        try expect(std.mem.eql(u8, getNestedStr(m_list, &.{ "result", "resultType" }) orelse "", "complete"), "modern tools/list missing resultType=complete");
        try expect(getNestedInt(m_list, &.{ "result", "ttlMs" }) == core.version.DEFAULT_DISCOVERY_TTL_MS, "modern tools/list ttlMs mismatch");
        try expect(std.mem.eql(u8, getNestedStr(m_list, &.{ "result", "cacheScope" }) orelse "", "private"), "modern tools/list cacheScope mismatch");
        try expect((getNestedArr(m_list, &.{ "result", "tools" }) orelse EMPTY_VALS).len == 104, "modern full tools/list count mismatch");

        const m_call = try parseJson(arena, modern_lines[3]);
        try expect(std.mem.eql(u8, getNestedStr(m_call, &.{ "result", "resultType" }) orelse "", "complete"), "modern tools/call missing resultType=complete");
        try expect((getNestedArr(m_call, &.{ "result", "content" }) orelse EMPTY_VALS).len >= 1, "modern tools/call missing content");
        try expect(std.mem.find(u8, modern_lines[3], "\\\"fixed\\\":true") != null, "modern lint_text call failed");

        const m_unsup = try parseJson(arena, modern_lines[4]);
        try expect(getNestedInt(m_unsup, &.{ "error", "code" }) == -32022, "unsupported version must return -32022");
        try expect(std.mem.eql(u8, getNestedStr(m_unsup, &.{ "error", "data", "requested" }) orelse "", "2099-01-01"), "unsupported version data.requested mismatch");
        const m_unsup_sup = getNestedArr(m_unsup, &.{ "error", "data", "supported" }) orelse EMPTY_VALS;
        try expect(jsonArrayHasStr(m_unsup_sup, "2026-07-28") and jsonArrayHasStr(m_unsup_sup, "2025-11-25"), "unsupported version data.supported mismatch");

        const m_reinit = try parseJson(arena, modern_lines[5]);
        try expect(getNestedInt(m_reinit, &.{ "error", "code" }) == -32601, "post-discover initialize must return -32601");
        const m_reinit_msg = getNestedStr(m_reinit, &.{ "error", "message" }) orelse "";
        try expect(
            std.mem.find(u8, m_reinit_msg, "2026-07-28") != null and std.mem.find(u8, m_reinit_msg, "2025-11-25") != null,
            "post-discover initialize error must name supported versions",
        );

        // Stateless modern session starting directly with tools/call + _meta (NO server/discover)
        const direct_mod_lines = try runMcpSession(gpa, arena, io, base_env, bin_path, "compact", &.{
            "{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"tools/call\",\"params\":{\"name\":\"lebop_call\",\"arguments\":{\"op\":\"lint_text\",\"arguments\":{\"content\":\"A\\n---\",\"fix\":true}},\"_meta\":{\"io.modelcontextprotocol/protocolVersion\":\"2026-07-28\"}}}",
            "{\"jsonrpc\":\"2.0\",\"id\":2,\"method\":\"ping\"}",
            "{\"jsonrpc\":\"2.0\",\"id\":3,\"method\":\"tools/list\"}",
            "{\"jsonrpc\":\"2.0\",\"id\":4,\"method\":\"initialize\",\"params\":{\"protocolVersion\":\"2025-11-25\"}}",
        }, &.{});
        try expect(direct_mod_lines.len == 4, "stateless modern direct tools/call expected 4 responses");
        const dm_call = try parseJson(arena, direct_mod_lines[0]);
        try expect(std.mem.eql(u8, getNestedStr(dm_call, &.{ "result", "resultType" }) orelse "", "complete"), "direct modern tools/call missing resultType=complete");
        try expect(std.mem.find(u8, direct_mod_lines[0], "\\\"fixed\\\":true") != null, "direct modern tools/call lint_text failed");
        const dm_ping = try parseJson(arena, direct_mod_lines[1]);
        try expect(std.mem.eql(u8, getNestedStr(dm_ping, &.{ "result", "resultType" }) orelse "", "complete"), "post-tools/call ping must inherit modern era");
        const dm_list = try parseJson(arena, direct_mod_lines[2]);
        try expect(std.mem.eql(u8, getNestedStr(dm_list, &.{ "result", "resultType" }) orelse "", "complete"), "post-tools/call tools/list must inherit modern era");
        try expect(getNestedInt(dm_list, &.{ "result", "ttlMs" }) == core.version.DEFAULT_DISCOVERY_TTL_MS, "post-tools/call tools/list ttlMs mismatch");
        const dm_init = try parseJson(arena, direct_mod_lines[3]);
        try expect(getNestedInt(dm_init, &.{ "error", "code" }) == -32601, "post-tools/call initialize must return -32601");

        // Unsupported _meta on server/discover must NOT latch modern era; subsequent initialize (2025-11-25) succeeds as legacy
        const fallback_lines = try runMcpSession(gpa, arena, io, base_env, bin_path, "compact", &.{
            "{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"server/discover\",\"params\":{\"_meta\":{\"io.modelcontextprotocol/protocolVersion\":\"2099-01-01\"}}}",
            "{\"jsonrpc\":\"2.0\",\"id\":2,\"method\":\"initialize\",\"params\":{\"protocolVersion\":\"2025-11-25\"}}",
            "{\"jsonrpc\":\"2.0\",\"id\":3,\"method\":\"ping\"}",
            "{\"jsonrpc\":\"2.0\",\"id\":4,\"method\":\"tools/list\",\"params\":{\"_meta\":{\"io.modelcontextprotocol/protocolVersion\":12345}}}",
            "{\"jsonrpc\":\"2.0\",\"id\":{\"nested\":1},\"method\":\"tools/list\"}",
        }, &.{});
        try expect(fallback_lines.len == 5, "fallback + invalid meta/id MCP session expected 5 responses");
        const fb_disc = try parseJson(arena, fallback_lines[0]);
        try expect(getNestedInt(fb_disc, &.{ "error", "code" }) == -32022, "unsupported discover _meta must return -32022");
        const fb_init = try parseJson(arena, fallback_lines[1]);
        try expect(std.mem.eql(u8, getNestedStr(fb_init, &.{ "result", "protocolVersion" }) orelse "", "2025-11-25"), "fallback initialize must negotiate 2025-11-25");
        try expect(getNested(fb_init, &.{ "result", "resultType" }) == null, "fallback initialize must omit resultType");
        const fb_ping = try parseJson(arena, fallback_lines[2]);
        try expect(getNested(fb_ping, &.{ "result", "resultType" }) == null, "fallback legacy ping must omit resultType");
        const fb_bad_meta = try parseJson(arena, fallback_lines[3]);
        try expect(getNestedInt(fb_bad_meta, &.{ "error", "code" }) == -32602, "tools/list non-string _meta must return -32602");
        const fb_bad_id = try parseJson(arena, fallback_lines[4]);
        try expect(getNestedInt(fb_bad_id, &.{ "error", "code" }) == -32600, "tools/list object id must return -32600");
        try expect(getNested(fb_bad_id, &.{"id"}).? == .null, "tools/list object id error must emit id:null");

        // Notification server/discover (no id) does NOT latch; ping before server/discover -> legacy {}, then modern {"resultType":"complete"}
        const pre_disc_lines = try runMcpSession(gpa, arena, io, base_env, bin_path, "compact", &.{
            "{\"jsonrpc\":\"2.0\",\"method\":\"server/discover\"}",
            "{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"ping\"}",
            "{\"jsonrpc\":\"2.0\",\"id\":2,\"method\":\"server/discover\"}",
            "{\"jsonrpc\":\"2.0\",\"id\":3,\"method\":\"ping\"}",
        }, &.{});
        try expect(pre_disc_lines.len == 3, "pre-discover ping session expected 3 responses");
        const pd_ping1 = try parseJson(arena, pre_disc_lines[0]);
        try expect(getNested(pd_ping1, &.{ "result", "resultType" }) == null, "ping before server/discover must be legacy {}");
        const pd_disc = try parseJson(arena, pre_disc_lines[1]);
        try expect(std.mem.eql(u8, getNestedStr(pd_disc, &.{ "result", "resultType" }) orelse "", "complete"), "server/discover must return complete");
        const pd_ping2 = try parseJson(arena, pre_disc_lines[2]);
        try expect(std.mem.eql(u8, getNestedStr(pd_ping2, &.{ "result", "resultType" }) orelse "", "complete"), "ping after server/discover must be modern complete");
    }

    // --- 3. Artifact sizes & cold startup latency ---
    const native_size = (try std.Io.Dir.cwd().statFile(io, bin_path, .{})).size;
    const wasm_size: ?u64 = if (std.Io.Dir.cwd().statFile(io, "zig-out/wasm/lebop.wasm", .{})) |s| s.size else |_| null;
    const wasm_opt_size: ?u64 = if (std.Io.Dir.cwd().statFile(io, "zig-out/wasm/lebop.opt.wasm", .{})) |s| s.size else |_| null;

    var samples: [9]f64 = undefined;
    for (&samples) |*slot| {
        const t0 = std.Io.Clock.awake.now(io).nanoseconds;
        const r = try runCli(gpa, arena, io, base_env, bin_path, &.{"--version"}, &.{});
        try expect(r.exit_code == 0, "startup sample failed");
        const dt = std.Io.Clock.awake.now(io).nanoseconds - t0;
        slot.* = @as(f64, @floatFromInt(dt)) / 1_000_000.0;
    }
    std.mem.sort(f64, &samples, {}, std.sort.asc(f64));
    const median_startup_ms = samples[4];

    // --- 4. Optional Live Linear Sandbox E2E (--live) ---
    var live_ws1: ?[]const u8 = null;
    var live_ws2: ?[]const u8 = null;
    var live_passed = false;

    if (live) {
        const dotenv = test_util.loadDotEnvLocal(arena, io);
        const tok1 = nonEmpty(base_env.get("LEBOP_SANDBOX_TOKEN")) orelse
            nonEmpty(dotenv.get("LEBOP_SANDBOX_TOKEN")) orelse
            nonEmpty(base_env.get("LINEAR_API_KEY")) orelse
            nonEmpty(dotenv.get("LINEAR_API_KEY")) orelse
            return error.MissingSandboxToken;
        const tok2 = nonEmpty(base_env.get("LEBOP_2ND_SANDBOX_TOKEN")) orelse nonEmpty(dotenv.get("LEBOP_2ND_SANDBOX_TOKEN"));
        const team = nonEmpty(base_env.get("LEBOP_LIVE_TEAM")) orelse nonEmpty(dotenv.get("LEBOP_LIVE_TEAM")) orelse "LEB";

        const live_home = try std.fmt.allocPrint(arena, "{s}/live-home", .{tmp_dir});
        try std.Io.Dir.cwd().createDirPath(io, live_home);
        const live_env = [_]EnvPair{
            .{ .k = "LEBOP_HOME", .v = live_home },
            .{ .k = "LINEAR_API_KEY", .v = tok1 },
            .{ .k = "LEBOP_SANDBOX_TOKEN", .v = tok1 },
            .{ .k = "LEBOP_REMOTE_URL", .v = "" },
            .{ .k = "LEBOP_REMOTE_TOKEN", .v = "" },
        };

        // Teams + list (JSON & TOON) + raw viewer
        const teams_r = try runCli(gpa, arena, io, base_env, bin_path, &.{ "teams", "--format", "json" }, &live_env);
        try expect(teams_r.exit_code == 0, "live teams failed");
        const teams_v = try parseJson(arena, teams_r.stdout);
        try expect((getArr(teams_v, "teams") orelse EMPTY_VALS).len > 0, "expected >=1 team");

        const list_r = try runCli(gpa, arena, io, base_env, bin_path, &.{ "list", "--team", team, "--limit", "5", "--format", "json" }, &live_env);
        try expect(list_r.exit_code == 0, "live list failed");
        const list_v = try parseJson(arena, list_r.stdout);
        const listed = getArr(list_v, "issues") orelse EMPTY_VALS;

        const list_toon = try runCli(gpa, arena, io, base_env, bin_path, &.{ "list", "--team", team, "--limit", "3" }, &live_env);
        try expect(list_toon.exit_code == 0 and std.mem.find(u8, list_toon.stdout, "schema_version: 2") != null, "live TOON list failed");

        const who_r = try runCli(gpa, arena, io, base_env, bin_path, &.{ "whoami", "--format", "json" }, &live_env);
        try expect(who_r.exit_code == 0, "live whoami failed");
        const who_v = try parseJson(arena, who_r.stdout);
        live_ws1 = getNestedStr(who_v, &.{ "organization", "urlKey" });

        // Show single + batch
        if (listed.len > 0) {
            const id0 = getStr(listed[0], "identifier") orelse "";
            const s1 = try runCli(gpa, arena, io, base_env, bin_path, &.{ "show", id0, "--max-bytes", "1024", "--format", "json" }, &live_env);
            try expect(s1.exit_code == 0 and std.mem.find(u8, s1.stdout, id0) != null, "live show single failed");
            if (listed.len >= 2) {
                const id1 = getStr(listed[1], "identifier") orelse "";
                const sb = try runCli(gpa, arena, io, base_env, bin_path, &.{ "show", id0, id1, "--fields", "identifier,title,state,priority", "--format", "json" }, &live_env);
                try expect(sb.exit_code == 0 and getInt(try parseJson(arena, sb.stdout), "count") == 2, "live show batch failed");
            }
        }

        // Full Phase 2 + Phase 3 create -> patch+lint-fix -> comment -> history -> fetch -> search -> pull -> status -> diff -> publish -> extended reads -> label create/delete -> auth login/switch -> archive cleanup!
        var scratch_id: ?[]const u8 = null;
        defer if (scratch_id) |sid| {
            _ = runCli(gpa, arena, io, base_env, bin_path, &.{ "archive", sid, "--yes", "--format", "json" }, &live_env) catch {};
        };

        const marker = try std.fmt.allocPrint(arena, "zig-e2e-{d}", .{stamp});
        const title = try std.fmt.allocPrint(arena, "[{s}] Zig Pure E2E", .{marker});
        const ws_env = [_]EnvPair{
            .{ .k = "LEBOP_HOME", .v = live_home },
            .{ .k = "LINEAR_API_KEY", .v = tok1 },
            .{ .k = "LEBOP_SANDBOX_TOKEN", .v = tok1 },
            .{ .k = "LEBOP_LIVE_WORKSPACE", .v = live_ws1 orelse "lebop-playground" },
            .{ .k = "LEBOP_REMOTE_URL", .v = "" },
            .{ .k = "LEBOP_REMOTE_TOKEN", .v = "" },
        };

        const created = try runCli(
            gpa,
            arena,
            io,
            base_env,
            bin_path,
            &.{ "new", "--team", team, "--title", title, "--description", "Line 1\nOLD_TOKEN\n---", "--lint-fix", "--priority", "3", "--format", "json" },
            &ws_env,
        );
        try expect(created.exit_code == 0, "live new failed");
        const created_v = try parseJson(arena, created.stdout);
        scratch_id = getNestedStr(created_v, &.{ "issue", "identifier" });
        const sid = scratch_id orelse return error.MissingCreatedIdentifier;

        // Patch + priority
        const patched = try runCli(gpa, arena, io, base_env, bin_path, &.{ "set", sid, "--patch-old", "OLD_TOKEN", "--patch-new", "NEW_TOKEN", "--priority", "2", "--format", "json" }, &ws_env);
        try expect(patched.exit_code == 0 and getBool(try parseJson(arena, patched.stdout), "success") == true, "live set patch failed");

        // Comment add + list
        const ca = try runCli(gpa, arena, io, base_env, bin_path, &.{ "comment", "add", sid, "--body", "Pure-Zig E2E comment", "--format", "json" }, &ws_env);
        try expect(ca.exit_code == 0, "live comment add failed");
        const cl = try runCli(gpa, arena, io, base_env, bin_path, &.{ "comment", "list", sid, "--format", "json" }, &ws_env);
        try expect(cl.exit_code == 0 and (getInt(try parseJson(arena, cl.stdout), "count") orelse 0) >= 1, "live comment list failed");

        // History + workspace explore/fetch + search
        const h_r = try runCli(gpa, arena, io, base_env, bin_path, &.{ "history", sid, "--format", "json" }, &ws_env);
        try expect(h_r.exit_code == 0, "live history failed");
        const exp_r = try runCli(gpa, arena, io, base_env, bin_path, &.{ "workspace", "explore", "/issues", "--team", team, "--limit", "3", "--format", "json" }, &ws_env);
        try expect(exp_r.exit_code == 0, "live workspace explore failed");
        const fetch_path = try std.fmt.allocPrint(arena, "/issues/{s}", .{sid});
        const wf_r = try runCli(gpa, arena, io, base_env, bin_path, &.{ "workspace", "fetch", fetch_path, "--format", "json" }, &ws_env);
        try expect(wf_r.exit_code == 0, "live workspace fetch failed");
        const srch_r = try runCli(gpa, arena, io, base_env, bin_path, &.{ "search", marker, "--team", team, "--format", "json" }, &ws_env);
        try expect(srch_r.exit_code == 0, "live search failed");

        // Pull -> status clean -> edit local cache -> status modified -> Myers diff
        const pull_r = try runCli(gpa, arena, io, base_env, bin_path, &.{ "pull", sid, "--format", "json" }, &ws_env);
        try expect(pull_r.exit_code == 0 and getInt(try parseJson(arena, pull_r.stdout), "count") == 1, "live pull failed");
        const st1 = try runCli(gpa, arena, io, base_env, bin_path, &.{ "status", "--format", "json" }, &ws_env);
        try expect(st1.exit_code == 0 and std.mem.find(u8, st1.stdout, sid) != null, "live status clean failed");

        const desc_file = try std.fmt.allocPrint(arena, "{s}/cache/{s}/issues/{s}/description.md", .{ live_home, live_ws1 orelse "lebop-playground", sid });
        try writeFile(io, desc_file, "Line 1\nNEW_TOKEN\nLocal Zig edit\n");
        const st2 = try runCli(gpa, arena, io, base_env, bin_path, &.{ "status", "--format", "json" }, &ws_env);
        try expect(st2.exit_code == 0 and std.mem.find(u8, st2.stdout, "\"modified\":[") != null and std.mem.find(u8, st2.stdout, sid) != null, "live status modified failed");
        const df_r = try runCli(gpa, arena, io, base_env, bin_path, &.{ "diff", sid, "--format", "json" }, &ws_env);
        try expect(df_r.exit_code == 0 and std.mem.find(u8, df_r.stdout, "+Local Zig edit") != null, "live diff failed");

        // Publish review -> publish apply (mixed update + non-UUID TEAM-NN comment in one reviewed batch!)
        const ch_file = try std.fmt.allocPrint(arena, "{s}/changes.json", .{tmp_dir});
        try writeFile(io, ch_file, try std.fmt.allocPrint(
            arena,
            "[{{\"op\":\"update\",\"identifier\":\"{s}\",\"description\":\"Line 1\\nNEW_TOKEN\\nPublished via Zig E2E\\n\"}},{{\"op\":\"comment\",\"identifier\":\"{s}\",\"body\":\"Mixed publish.apply comment via TEAM-NN\"}}]",
            .{ sid, sid },
        ));
        const rev_r = try runCli(gpa, arena, io, base_env, bin_path, &.{ "publish", "review", "--changes-file", ch_file, "--format", "json" }, &ws_env);
        try expect(rev_r.exit_code == 0, "live publish review failed");
        const rev_v = try parseJson(arena, rev_r.stdout);
        const rid = getStr(rev_v, "review_id") orelse return error.MissingReviewId;
        const chash = getStr(rev_v, "content_hash") orelse return error.MissingContentHash;
        const app_r = try runCli(gpa, arena, io, base_env, bin_path, &.{ "publish", "apply", "--review-id", rid, "--hash", chash, "--yes", "--format", "json" }, &ws_env);
        try expect(app_r.exit_code == 0 and getInt(try parseJson(arena, app_r.stdout), "applied") == 2, "live mixed publish apply failed");

        // Pagination cursor continuation
        if (getStr(list_v, "next_cursor")) |nc| {
            const p2_r = try runCli(gpa, arena, io, base_env, bin_path, &.{ "list", "--team", team, "--limit", "2", "--cursor", nc, "--format", "json" }, &ws_env);
            try expect(p2_r.exit_code == 0, "live pagination cursor page 2 failed");
        }

        // Server-side eqIgnoreCase lookups (state positional & --team, user)
        const lu_st1 = try runCli(gpa, arena, io, base_env, bin_path, &.{ "lookup", "state", team, "backlog", "--format", "json" }, &ws_env);
        try expect(lu_st1.exit_code == 0 and getNestedStr(try parseJson(arena, lu_st1.stdout), &.{ "state", "id" }) != null, "live lookup state positional failed");
        const lu_st2 = try runCli(gpa, arena, io, base_env, bin_path, &.{ "lookup", "state", "--team", team, "in progress", "--format", "json" }, &ws_env);
        try expect(lu_st2.exit_code == 0 and getNestedStr(try parseJson(arena, lu_st2.stdout), &.{ "state", "id" }) != null, "live lookup state --team failed");
        if (getNestedStr(who_v, &.{ "viewer", "email" })) |vemail| {
            const lu_usr = try runCli(gpa, arena, io, base_env, bin_path, &.{ "lookup", "user", vemail, "--format", "json" }, &ws_env);
            try expect(lu_usr.exit_code == 0 and getNestedStr(try parseJson(arena, lu_usr.stdout), &.{ "user", "id" }) != null, "live lookup user failed");
        }

        // Full parity read checks + comment update/delete + archive/unarchive + push/cache-gc + zero-deprecation project create/update/soft-delete!
        for ([_][]const []const u8{
            &.{ "team", "view", team, "--format", "json" },
            &.{ "users", "--limit", "5", "--format", "json" },
            &.{ "cycles", "--team", team, "--limit", "5", "--format", "json" },
            &.{ "labels", "--team", team, "--limit", "10", "--format", "json" },
            &.{ "projects", "--team", team, "--limit", "5", "--format", "json" },
            &.{ "docs", "--limit", "5", "--format", "json" },
            &.{ "initiatives", "--limit", "5", "--format", "json" },
            &.{ "states", "--team", team, "--format", "json" },
            &.{ "members", team, "--format", "json" },
            &.{ "view", "list", "--limit", "5", "--format", "json" },
            &.{ "agent-session", "list", "--limit", "5", "--format", "json" },
            &.{ "notifications", "--limit", "5", "--format", "json" },
            &.{ "project-update", "list", "--limit", "5", "--format", "json" },
            &.{ "initiative-update", "list", "--limit", "5", "--format", "json" },
            &.{ "relations", sid, "--format", "json" },
            &.{ "attachment", "list", sid, "--format", "json" },
        }) |ext_cmd| {
            const er = try runCli(gpa, arena, io, base_env, bin_path, ext_cmd, &ws_env);
            try expect(er.exit_code == 0, "live extended/parity read command failed");
        }

        // Verify comment update + delete
        const c_id = getNestedStr(try parseJson(arena, ca.stdout), &.{ "comment", "id" });
        if (c_id) |cid| {
            const cu = try runCli(gpa, arena, io, base_env, bin_path, &.{ "comment", "update", cid, "--body", "Updated Zig E2E comment", "--format", "json" }, &ws_env);
            try expect(cu.exit_code == 0, "live comment update failed");
            const cd = try runCli(gpa, arena, io, base_env, bin_path, &.{ "comment", "delete", cid, "--yes", "--format", "json" }, &ws_env);
            try expect(cd.exit_code == 0, "live comment delete failed");
        }

        // Verify zero-deprecation project create (--state -> statusId) -> update -> docs/milestones/project-updates/initiatives/views/attachments CRUD -> cleanup!
        var created_proj_id: ?[]const u8 = null;
        defer if (created_proj_id) |pid| {
            _ = runCli(gpa, arena, io, base_env, bin_path, &.{ "project", "soft-delete", pid, "--yes", "--format", "json" }, &ws_env) catch {};
        };
        const proj_name = try std.fmt.allocPrint(arena, "zig-e2e-proj-{d}", .{stamp});
        const pc = try runCli(gpa, arena, io, base_env, bin_path, &.{ "project", "create", proj_name, "--team", team, "--state", "Planned", "--format", "json" }, &ws_env);
        try expect(pc.exit_code == 0, "live project create with statusId failed");
        const pid = getNestedStr(try parseJson(arena, pc.stdout), &.{ "project", "id" }) orelse return error.MissingProjectId;
        created_proj_id = pid;
        const pu = try runCli(gpa, arena, io, base_env, bin_path, &.{ "project", "update", pid, "--state", "In Progress", "--format", "json" }, &ws_env);
        try expect(pu.exit_code == 0, "live project update with statusId failed");

        // Attachment CRUD (link -> list -> update -> delete)
        var created_att_id: ?[]const u8 = null;
        defer if (created_att_id) |aid| {
            _ = runCli(gpa, arena, io, base_env, bin_path, &.{ "attachment", "delete", aid, "--yes", "--format", "json" }, &ws_env) catch {};
        };
        const att_url = try std.fmt.allocPrint(arena, "https://example.com/zig-e2e-{d}", .{stamp});
        const ac = try runCli(gpa, arena, io, base_env, bin_path, &.{ "attachment", "link", sid, "--url", att_url, "--title", "Zig E2E Link", "--format", "json" }, &ws_env);
        try expect(ac.exit_code == 0, "live attachment link failed");
        const att_id = getNestedStr(try parseJson(arena, ac.stdout), &.{ "attachment", "id" }) orelse return error.MissingAttachmentId;
        created_att_id = att_id;
        try expect((try runCli(gpa, arena, io, base_env, bin_path, &.{ "attachment", "update", att_id, "--title", "Zig E2E Link v2", "--format", "json" }, &ws_env)).exit_code == 0, "live attachment update failed");
        try expect((try runCli(gpa, arena, io, base_env, bin_path, &.{ "attachment", "delete", att_id, "--yes", "--format", "json" }, &ws_env)).exit_code == 0, "live attachment delete failed");
        created_att_id = null;

        // Document CRUD (create -> view -> update -> soft-delete)
        var created_doc_id: ?[]const u8 = null;
        defer if (created_doc_id) |did| {
            _ = runCli(gpa, arena, io, base_env, bin_path, &.{ "doc", "soft-delete", did, "--yes", "--format", "json" }, &ws_env) catch {};
        };
        const doc_title = try std.fmt.allocPrint(arena, "zig-e2e-doc-{d}", .{stamp});
        const dc = try runCli(gpa, arena, io, base_env, bin_path, &.{ "doc", "create", doc_title, "--project-id", pid, "--content", "Initial doc", "--format", "json" }, &ws_env);
        try expect(dc.exit_code == 0, "live doc create failed");
        const doc_id = getNestedStr(try parseJson(arena, dc.stdout), &.{ "document", "id" }) orelse return error.MissingDocId;
        created_doc_id = doc_id;
        try expect((try runCli(gpa, arena, io, base_env, bin_path, &.{ "doc", "view", doc_id, "--format", "json" }, &ws_env)).exit_code == 0, "live doc view failed");
        try expect((try runCli(gpa, arena, io, base_env, bin_path, &.{ "doc", "update", doc_id, "--content", "Updated doc", "--format", "json" }, &ws_env)).exit_code == 0, "live doc update failed");
        try expect((try runCli(gpa, arena, io, base_env, bin_path, &.{ "doc", "soft-delete", doc_id, "--yes", "--format", "json" }, &ws_env)).exit_code == 0, "live doc soft-delete failed");
        created_doc_id = null;

        // Milestone CRUD (create -> list -> view -> update -> delete)
        var created_ms_id: ?[]const u8 = null;
        defer if (created_ms_id) |mid| {
            _ = runCli(gpa, arena, io, base_env, bin_path, &.{ "milestone", "delete", mid, "--yes", "--format", "json" }, &ws_env) catch {};
        };
        const ms_name = try std.fmt.allocPrint(arena, "zig-e2e-ms-{d}", .{stamp});
        const mc = try runCli(gpa, arena, io, base_env, bin_path, &.{ "milestone", "create", ms_name, "--project-id", pid, "--format", "json" }, &ws_env);
        try expect(mc.exit_code == 0, "live milestone create failed");
        const ms_id = getNestedStr(try parseJson(arena, mc.stdout), &.{ "milestone", "id" }) orelse return error.MissingMilestoneId;
        created_ms_id = ms_id;
        try expect((try runCli(gpa, arena, io, base_env, bin_path, &.{ "milestones", "--project-id", pid, "--format", "json" }, &ws_env)).exit_code == 0, "live milestones list failed");
        try expect((try runCli(gpa, arena, io, base_env, bin_path, &.{ "milestone", "view", ms_id, "--format", "json" }, &ws_env)).exit_code == 0, "live milestone view failed");
        try expect((try runCli(gpa, arena, io, base_env, bin_path, &.{ "milestone", "update", ms_id, "--description", "MS v2", "--format", "json" }, &ws_env)).exit_code == 0, "live milestone update failed");
        try expect((try runCli(gpa, arena, io, base_env, bin_path, &.{ "milestone", "delete", ms_id, "--yes", "--format", "json" }, &ws_env)).exit_code == 0, "live milestone delete failed");
        created_ms_id = null;

        // Project Update CRUD (create -> update -> soft-delete)
        var created_pu_id: ?[]const u8 = null;
        defer if (created_pu_id) |puid| {
            _ = runCli(gpa, arena, io, base_env, bin_path, &.{ "project-update", "soft-delete", puid, "--yes", "--format", "json" }, &ws_env) catch {};
        };
        const puc = try runCli(gpa, arena, io, base_env, bin_path, &.{ "project-update", "create", "--project-id", pid, "--body", "On track", "--health", "onTrack", "--format", "json" }, &ws_env);
        try expect(puc.exit_code == 0, "live project-update create failed");
        const pu_id = getNestedStr(try parseJson(arena, puc.stdout), &.{ "project_update", "id" }) orelse return error.MissingProjectUpdateId;
        created_pu_id = pu_id;
        try expect((try runCli(gpa, arena, io, base_env, bin_path, &.{ "project-update", "update", pu_id, "--body", "Still on track", "--format", "json" }, &ws_env)).exit_code == 0, "live project-update update failed");
        try expect((try runCli(gpa, arena, io, base_env, bin_path, &.{ "project-update", "soft-delete", pu_id, "--yes", "--format", "json" }, &ws_env)).exit_code == 0, "live project-update soft-delete failed");
        created_pu_id = null;

        // Initiative + Initiative-to-Project + Initiative Update CRUD
        var created_init_id: ?[]const u8 = null;
        defer if (created_init_id) |iid| {
            _ = runCli(gpa, arena, io, base_env, bin_path, &.{ "initiative", "soft-delete", iid, "--yes", "--format", "json" }, &ws_env) catch {};
        };
        const init_name = try std.fmt.allocPrint(arena, "zig-e2e-init-{d}", .{stamp});
        const ic = try runCli(gpa, arena, io, base_env, bin_path, &.{ "initiative", "create", init_name, "--format", "json" }, &ws_env);
        try expect(ic.exit_code == 0, "live initiative create failed");
        const init_id = getNestedStr(try parseJson(arena, ic.stdout), &.{ "initiative", "id" }) orelse return error.MissingInitiativeId;
        created_init_id = init_id;
        try expect((try runCli(gpa, arena, io, base_env, bin_path, &.{ "initiative", "view", init_id, "--format", "json" }, &ws_env)).exit_code == 0, "live initiative view failed");
        try expect((try runCli(gpa, arena, io, base_env, bin_path, &.{ "initiative", "update", init_id, "--description", "Init v2", "--format", "json" }, &ws_env)).exit_code == 0, "live initiative update failed");
        try expect((try runCli(gpa, arena, io, base_env, bin_path, &.{ "initiative", "add-project", init_id, pid, "--format", "json" }, &ws_env)).exit_code == 0, "live initiative add-project failed");
        const iuc = try runCli(gpa, arena, io, base_env, bin_path, &.{ "initiative-update", "create", "--initiative-id", init_id, "--body", "Init update", "--health", "onTrack", "--format", "json" }, &ws_env);
        try expect(iuc.exit_code == 0, "live initiative-update create failed");
        const iu_id = getNestedStr(try parseJson(arena, iuc.stdout), &.{ "initiative_update", "id" }) orelse return error.MissingInitUpdateId;
        try expect((try runCli(gpa, arena, io, base_env, bin_path, &.{ "initiative-update", "update", iu_id, "--body", "Init update v2", "--format", "json" }, &ws_env)).exit_code == 0, "live initiative-update update failed");
        try expect((try runCli(gpa, arena, io, base_env, bin_path, &.{ "initiative-update", "soft-delete", iu_id, "--yes", "--format", "json" }, &ws_env)).exit_code == 0, "live initiative-update soft-delete failed");
        try expect((try runCli(gpa, arena, io, base_env, bin_path, &.{ "initiative", "remove-project", init_id, pid, "--yes", "--format", "json" }, &ws_env)).exit_code == 0, "live initiative remove-project failed");
        try expect((try runCli(gpa, arena, io, base_env, bin_path, &.{ "initiative", "archive", init_id, "--yes", "--format", "json" }, &ws_env)).exit_code == 0, "live initiative archive failed");
        try expect((try runCli(gpa, arena, io, base_env, bin_path, &.{ "initiative", "unarchive", init_id, "--yes", "--format", "json" }, &ws_env)).exit_code == 0, "live initiative unarchive failed");
        try expect((try runCli(gpa, arena, io, base_env, bin_path, &.{ "initiative", "soft-delete", init_id, "--yes", "--format", "json" }, &ws_env)).exit_code == 0, "live initiative soft-delete failed");
        created_init_id = null;

        // Custom View CRUD + 1-RTT `views.materialize` (`view issues`)
        var created_view_id: ?[]const u8 = null;
        defer if (created_view_id) |vid| {
            _ = runCli(gpa, arena, io, base_env, bin_path, &.{ "view", "delete", vid, "--yes", "--format", "json" }, &ws_env) catch {};
        };
        const view_name = try std.fmt.allocPrint(arena, "zig-e2e-view-{d}", .{stamp});
        const vc = try runCli(gpa, arena, io, base_env, bin_path, &.{ "view", "create", view_name, "--filter-data", "{\"priority\":{\"eq\":2}}", "--format", "json" }, &ws_env);
        try expect(vc.exit_code == 0, "live view create failed");
        const view_id = getNestedStr(try parseJson(arena, vc.stdout), &.{ "view", "id" }) orelse return error.MissingViewId;
        created_view_id = view_id;
        try expect((try runCli(gpa, arena, io, base_env, bin_path, &.{ "view", "show", view_id, "--format", "json" }, &ws_env)).exit_code == 0, "live view show failed");
        try expect((try runCli(gpa, arena, io, base_env, bin_path, &.{ "view", "update", view_id, "--description", "Updated view", "--format", "json" }, &ws_env)).exit_code == 0, "live view update failed");
        const vm = try runCli(gpa, arena, io, base_env, bin_path, &.{ "view", "issues", view_id, "--limit", "5", "--format", "json" }, &ws_env);
        try expect(vm.exit_code == 0 and getArr(try parseJson(arena, vm.stdout), "issues") != null, "live 1-RTT view materialize failed");
        try expect((try runCli(gpa, arena, io, base_env, bin_path, &.{ "view", "delete", view_id, "--yes", "--format", "json" }, &ws_env)).exit_code == 0, "live view delete failed");
        created_view_id = null;

        const pd = try runCli(gpa, arena, io, base_env, bin_path, &.{ "project", "soft-delete", pid, "--yes", "--format", "json" }, &ws_env);
        try expect(pd.exit_code == 0, "live project soft-delete failed");
        created_proj_id = null;

        // Verify pull -> remote mutate -> push CAS conflict -> push --force --yes -> cache gc
        const p2 = try runCli(gpa, arena, io, base_env, bin_path, &.{ "pull", sid, "--format", "json" }, &ws_env);
        try expect(p2.exit_code == 0, "live second pull failed");
        try expect((try runCli(gpa, arena, io, base_env, bin_path, &.{ "set", sid, "--priority", "1", "--format", "json" }, &ws_env)).exit_code == 0, "live remote mutate before CAS push failed");
        try writeFile(io, desc_file, "Line 1\nNEW_TOKEN\nPushed via lebop push\n");
        const push_dry = try runCli(gpa, arena, io, base_env, bin_path, &.{ "push", sid, "--dry-run", "--format", "json" }, &ws_env);
        try expect(push_dry.exit_code == 0, "live push --dry-run failed");
        const push_cas = try runCli(gpa, arena, io, base_env, bin_path, &.{ "push", sid, "--format", "json" }, &ws_env);
        try expect(push_cas.exit_code != 0 and std.mem.find(u8, push_cas.stdout, "cas_error") != null, "live stale push must fail with cas_error");
        const push_ok = try runCli(gpa, arena, io, base_env, bin_path, &.{ "push", sid, "--force", "--yes", "--format", "json" }, &ws_env);
        try expect(push_ok.exit_code == 0 and getInt(try parseJson(arena, push_ok.stdout), "pushed") == 1, "live forced push failed");
        const gc_r = try runCli(gpa, arena, io, base_env, bin_path, &.{ "cache", "gc", "--dry-run", "--format", "json" }, &ws_env);
        try expect(gc_r.exit_code == 0, "live cache gc failed");

        // Verify archive -> unarchive round-trip (defer will archive again cleanly)
        const ar1 = try runCli(gpa, arena, io, base_env, bin_path, &.{ "archive", sid, "--yes", "--format", "json" }, &ws_env);
        try expect(ar1.exit_code == 0, "live archive before unarchive failed");
        const unar = try runCli(gpa, arena, io, base_env, bin_path, &.{ "unarchive", sid, "--yes", "--format", "json" }, &ws_env);
        try expect(unar.exit_code == 0, "live unarchive failed");

        const lbl_name = try std.fmt.allocPrint(arena, "zig-e2e-lbl-{d}", .{stamp});
        var created_lbl_id: ?[]const u8 = null;
        defer if (created_lbl_id) |lid| {
            _ = runCli(gpa, arena, io, base_env, bin_path, &.{ "label", "delete", lid, "--yes", "--format", "json" }, &ws_env) catch {};
        };
        const lc = try runCli(gpa, arena, io, base_env, bin_path, &.{ "label", "create", lbl_name, "--team", team, "--color", "#2563EB", "--format", "json" }, &ws_env);
        try expect(lc.exit_code == 0, "live label create failed");
        const lbl_id = getNestedStr(try parseJson(arena, lc.stdout), &.{ "label", "id" }) orelse return error.MissingLabelId;
        created_lbl_id = lbl_id;
        try expect((try runCli(gpa, arena, io, base_env, bin_path, &.{ "label", "update", lbl_id, "--color", "#10B981", "--format", "json" }, &ws_env)).exit_code == 0, "live label update failed");
        const lu_lbl = try runCli(gpa, arena, io, base_env, bin_path, &.{ "lookup", "label", lbl_name, "--team", team, "--format", "json" }, &ws_env);
        try expect(lu_lbl.exit_code == 0 and getNestedStr(try parseJson(arena, lu_lbl.stdout), &.{ "label", "id" }) != null, "live lookup label failed");
        const ld = try runCli(gpa, arena, io, base_env, bin_path, &.{ "label", "delete", lbl_id, "--yes", "--format", "json" }, &ws_env);
        try expect(ld.exit_code == 0 and getBool(try parseJson(arena, ld.stdout), "success") == true, "live label delete failed");
        created_lbl_id = null;

        const auth_home = try std.fmt.allocPrint(arena, "{s}/auth-home", .{tmp_dir});
        try std.Io.Dir.cwd().createDirPath(io, auth_home);
        const al = try runCli(gpa, arena, io, base_env, bin_path, &.{ "auth", "login", "--token-env", "LINEAR_API_KEY", "--format", "json" }, &.{
            .{ .k = "LEBOP_HOME", .v = auth_home },
            .{ .k = "LINEAR_API_KEY", .v = tok1 },
        });
        try expect(al.exit_code == 0 and std.mem.find(u8, al.stdout, tok1) == null, "live auth login failed or leaked");
        const asw = try runCli(gpa, arena, io, base_env, bin_path, &.{ "auth", "switch", live_ws1 orelse "lebop-playground", "--format", "json" }, &.{
            .{ .k = "LEBOP_HOME", .v = auth_home },
        });
        try expect(asw.exit_code == 0, "live auth switch failed");

        // Live persistent MCP stdio session (2 back-to-back live GraphQL calls)
        const mcp_live = try runMcpSession(gpa, arena, io, base_env, bin_path, "full", &.{
            "{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"initialize\",\"params\":{\"protocolVersion\":\"2024-11-05\"}}",
            "{\"jsonrpc\":\"2.0\",\"method\":\"notifications/initialized\"}",
            "{\"jsonrpc\":\"2.0\",\"id\":2,\"method\":\"tools/call\",\"params\":{\"name\":\"list_teams\",\"arguments\":{}}}",
            try std.fmt.allocPrint(arena, "{{\"jsonrpc\":\"2.0\",\"id\":3,\"method\":\"tools/call\",\"params\":{{\"name\":\"list_issues\",\"arguments\":{{\"team\":\"{s}\",\"limit\":3}}}}}}", .{team}),
        }, &ws_env);
        try expect(mcp_live.len == 3, "live MCP expected 3 replies");
        try expect(std.mem.find(u8, mcp_live[1], "\"isError\":true") == null and std.mem.find(u8, mcp_live[2], "\"isError\":true") == null, "live MCP call returned error");

        // Optional 2nd workspace check
        if (tok2) |t2| {
            const w2 = try runCli(gpa, arena, io, base_env, bin_path, &.{ "whoami", "--format", "json" }, &.{
                .{ .k = "LEBOP_HOME", .v = try std.fmt.allocPrint(arena, "{s}/ws2-empty", .{tmp_dir}) },
                .{ .k = "LINEAR_API_KEY", .v = t2 },
                .{ .k = "LEBOP_SANDBOX_TOKEN", .v = t2 },
                .{ .k = "LEBOP_REMOTE_URL", .v = "" },
            });
            try expect(w2.exit_code == 0, "2nd workspace whoami failed");
            live_ws2 = getNestedStr(try parseJson(arena, w2.stdout), &.{ "organization", "urlKey" });
        }

        live_passed = true;
    }

    // Print clean summary JSON
    var out_buf: [4096]u8 = undefined;
    var stdout_w = std.Io.File.stdout().writerStreaming(io, &out_buf);
    var jw: std.json.Stringify = .{ .writer = &stdout_w.interface, .options = .{ .whitespace = .indent_2 } };
    try jw.beginObject();
    try jw.objectField("ok");
    try jw.write(true);
    try jw.objectField("version");
    try jw.write(core.version.VERSION);
    try jw.objectField("offline_cli_passed");
    try jw.write(true);
    try jw.objectField("offline_mcp_passed");
    try jw.write(true);
    try jw.objectField("native_bytes");
    try jw.write(native_size);
    try jw.objectField("wasm_bytes");
    try jw.write(wasm_size);
    try jw.objectField("wasm_opt_bytes");
    try jw.write(wasm_opt_size);
    try jw.objectField("median_cold_startup_ms");
    try jw.write(@round(median_startup_ms * 100.0) / 100.0);
    try jw.objectField("live_passed");
    try jw.write(live_passed);
    try jw.objectField("workspace_1");
    try jw.write(live_ws1);
    try jw.objectField("workspace_2");
    try jw.write(live_ws2);
    try jw.endObject();
    try stdout_w.interface.writeByte('\n');
    try stdout_w.interface.flush();
}

const EMPTY_VALS: []const std.json.Value = &.{};

const EnvPair = struct { k: []const u8, v: []const u8 };

const CliOut = struct {
    exit_code: u8,
    stdout: []const u8,
    stderr: []const u8,
};

fn buildChildEnv(arena: std.mem.Allocator, base: *const std.process.Environ.Map, overrides: []const EnvPair) !std.process.Environ.Map {
    var m = try base.clone(arena);
    for (overrides) |ov| {
        try m.put(ov.k, ov.v);
    }
    return m;
}

fn runCli(
    gpa: std.mem.Allocator,
    arena: std.mem.Allocator,
    io: std.Io,
    base_env: *const std.process.Environ.Map,
    bin_path: []const u8,
    args: []const []const u8,
    overrides: []const EnvPair,
) !CliOut {
    var argv: std.ArrayList([]const u8) = .empty;
    try argv.append(arena, bin_path);
    try argv.appendSlice(arena, args);

    var env_map = try buildChildEnv(arena, base_env, overrides);
    const res = try std.process.run(gpa, io, .{
        .argv = argv.items,
        .environ_map = &env_map,
    });
    defer {
        gpa.free(res.stdout);
        gpa.free(res.stderr);
    }
    const code: u8 = switch (res.term) {
        .exited => |c| c,
        else => 255,
    };
    return .{
        .exit_code = code,
        .stdout = try arena.dupe(u8, res.stdout),
        .stderr = try arena.dupe(u8, res.stderr),
    };
}

fn runMcpSession(
    gpa: std.mem.Allocator,
    arena: std.mem.Allocator,
    io: std.Io,
    base_env: *const std.process.Environ.Map,
    bin_path: []const u8,
    profile: []const u8,
    requests: []const []const u8,
    overrides: []const EnvPair,
) ![]const []const u8 {
    var env_map = try buildChildEnv(arena, base_env, overrides);
    var child = try std.process.spawn(io, .{
        .argv = &.{ bin_path, "mcp", "--profile", profile },
        .environ_map = &env_map,
        .stdin = .pipe,
        .stdout = .pipe,
        .stderr = .pipe,
    });
    defer child.kill(io);

    // Feed all JSON-RPC lines then close stdin so the server drains & exits cleanly.
    {
        var wbuf: [4096]u8 = undefined;
        var sw = child.stdin.?.writerStreaming(io, &wbuf);
        for (requests) |req| {
            try sw.interface.writeAll(req);
            try sw.interface.writeByte('\n');
        }
        try sw.interface.flush();
        child.stdin.?.close(io);
        child.stdin = null;
    }

    var out_all: std.Io.Writer.Allocating = .init(gpa);
    defer out_all.deinit();
    var rbuf: [8192]u8 = undefined;
    var sr = child.stdout.?.readerStreaming(io, &rbuf);
    _ = try sr.interface.streamRemaining(&out_all.writer);

    const term = try child.wait(io);
    try expect(term.success(), "MCP child exited non-zero");

    var lines: std.ArrayList([]const u8) = .empty;
    var it = std.mem.splitScalar(u8, out_all.written(), '\n');
    while (it.next()) |raw| {
        const t = std.mem.trim(u8, raw, " \t\r");
        if (t.len > 0) try lines.append(arena, try arena.dupe(u8, t));
    }
    return lines.toOwnedSlice(arena);
}

fn writeFile(io: std.Io, path: []const u8, content: []const u8) !void {
    var atomic = try std.Io.Dir.cwd().createFileAtomic(io, path, .{ .replace = true });
    defer atomic.deinit(io);
    var buf: [4096]u8 = undefined;
    var w = atomic.file.writerStreaming(io, &buf);
    try w.interface.writeAll(content);
    try w.interface.flush();
    try atomic.replace(io);
}

fn parseJson(arena: std.mem.Allocator, text: []const u8) !std.json.Value {
    return std.json.parseFromSliceLeaky(std.json.Value, arena, text, .{});
}

fn getStr(val: std.json.Value, key: []const u8) ?[]const u8 {
    if (val != .object) return null;
    const v = val.object.get(key) orelse return null;
    return if (v == .string) v.string else null;
}

fn getBool(val: std.json.Value, key: []const u8) ?bool {
    if (val != .object) return null;
    const v = val.object.get(key) orelse return null;
    return if (v == .bool) v.bool else null;
}

fn getInt(val: std.json.Value, key: []const u8) ?i64 {
    if (val != .object) return null;
    const v = val.object.get(key) orelse return null;
    return if (v == .integer) v.integer else null;
}

fn getArr(val: std.json.Value, key: []const u8) ?[]const std.json.Value {
    if (val != .object) return null;
    const v = val.object.get(key) orelse return null;
    return if (v == .array) v.array.items else null;
}

fn getNested(root: std.json.Value, path: []const []const u8) ?std.json.Value {
    var cur = root;
    for (path) |seg| {
        if (cur != .object) return null;
        cur = cur.object.get(seg) orelse return null;
    }
    return cur;
}

fn getNestedStr(root: std.json.Value, path: []const []const u8) ?[]const u8 {
    const v = getNested(root, path) orelse return null;
    return if (v == .string) v.string else null;
}

fn getNestedArr(root: std.json.Value, path: []const []const u8) ?[]const std.json.Value {
    const v = getNested(root, path) orelse return null;
    return if (v == .array) v.array.items else null;
}

fn getNestedInt(root: std.json.Value, path: []const []const u8) ?i64 {
    const v = getNested(root, path) orelse return null;
    return if (v == .integer) v.integer else null;
}

fn jsonArrayHasStr(items: []const std.json.Value, target: []const u8) bool {
    for (items) |it| {
        if (it == .string and std.mem.eql(u8, it.string, target)) return true;
    }
    return false;
}

fn nonEmpty(s: ?[]const u8) ?[]const u8 {
    const val = s orelse return null;
    return if (val.len > 0) val else null;
}

fn expect(cond: bool, msg: []const u8) !void {
    if (!cond) {
        std.debug.print("E2E assertion failed: {s}\n", .{msg});
        return error.AssertionFailed;
    }
}
