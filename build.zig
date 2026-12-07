const std = @import("std");

pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});

    // 1. Pure Sans-IO core module (exported to Zig consumers; zero OS/network imports).
    const core_mod = b.addModule("lebop_core", .{
        .root_source_file = b.path("src/core/root.zig"),
        .target = target,
        .optimize = optimize,
    });

    // 2. Native adapters module (exported to native Zig consumers).
    const native_adapters_mod = b.addModule("lebop_native", .{
        .root_source_file = b.path("src/adapters/native.zig"),
        .target = target,
        .optimize = optimize,
        .imports = &.{
            .{ .name = "lebop_core", .module = core_mod },
        },
    });

    // 2b. Top-level batteries-included convenience module (`@import("lebop")`).
    const lebop_mod = b.addModule("lebop", .{
        .root_source_file = b.path("src/adapters/native.zig"),
        .target = target,
        .optimize = optimize,
        .imports = &.{
            .{ .name = "lebop_core", .module = core_mod },
        },
    });

    // 3. Native CLI + stdio MCP executable.
    const exe_mod = b.createModule(.{
        .root_source_file = b.path("src/bin/main.zig"),
        .target = target,
        .optimize = optimize,
        .strip = optimize != .debug,
        .unwind_tables = if (optimize != .debug) .none else null,
        .single_threaded = if (optimize != .debug) true else null,
        .imports = &.{
            .{ .name = "lebop_core", .module = core_mod },
            .{ .name = "lebop_native", .module = native_adapters_mod },
        },
    });

    const exe = b.addExecutable(.{
        .name = "lebop",
        .root_module = exe_mod,
    });
    // Enable static PIE on Linux for ASLR hardening and clean ELF PT_LOAD layout (also fixes Rosetta-for-Linux `bss_size overflow`).
    if (target.result.os.tag == .linux) {
        exe.pie = true;
    }
    b.installArtifact(exe);

    // 4. Freestanding WASM library target (optimized for Cloudflare Workers / Durable Objects).
    const wasm_target = b.resolveTargetQuery(.{
        .cpu_arch = .wasm32,
        .os_tag = .freestanding,
    });
    const wasm_optimize = b.option(
        std.builtin.OptimizeMode,
        "wasm-optimize",
        "Optimization mode for lebop.wasm (default: small)",
    ) orelse .small;

    const wasm_core_mod = b.createModule(.{
        .root_source_file = b.path("src/core/root.zig"),
        .target = wasm_target,
        .optimize = wasm_optimize,
        .strip = wasm_optimize != .debug,
    });

    const wasm_mod = b.createModule(.{
        .root_source_file = b.path("src/adapters/wasm_abi.zig"),
        .target = wasm_target,
        .optimize = wasm_optimize,
        .strip = wasm_optimize != .debug,
        .imports = &.{
            .{ .name = "lebop_core", .module = wasm_core_mod },
        },
    });
    wasm_mod.export_symbol_names = &.{
        "lebop_alloc",
        "lebop_free",
        "lebop_manifest",
        "lebop_session_start",
        "lebop_session_step",
        "lebop_session_step_http",
        "lebop_session_destroy",
        "lebop_ingest_webhook",
        "lebop_ingest_webhook_raw",
    };

    const wasm = b.addExecutable(.{
        .name = "lebop",
        .root_module = wasm_mod,
    });
    wasm.entry = .disabled;
    wasm.stack_size = 128 * 1024;
    const install_wasm = b.addInstallArtifact(wasm, .{
        .dest_dir = .{ .override = .{ .custom = "wasm" } },
    });

    const wasm_step = b.step("wasm", "Build lebop.wasm (wasm32-freestanding)");
    wasm_step.dependOn(&install_wasm.step);
    b.getInstallStep().dependOn(&install_wasm.step);

    // Optional `wasm-opt -Oz` step (`zig build wasm-opt`, or `-Dwasm-opt=/path/to/wasm-opt`).
    const wasm_opt_bin = b.option([]const u8, "wasm-opt", "Path to Binaryen wasm-opt binary") orelse "wasm-opt";
    const wasm_opt_step = b.step("wasm-opt", "Optimize zig-out/wasm/lebop.wasm with wasm-opt -Oz");
    const run_wasm_opt = b.addSystemCommand(&.{
        wasm_opt_bin,
        "-Oz",
        "--converge",
        "--merge-similar-functions",
        "--one-caller-inline-max-function-size=200",
        "--enable-bulk-memory",
        "--enable-sign-ext",
        "--enable-mutable-globals",
        "--enable-nontrapping-float-to-int",
        "-o",
    });
    const opt_out = run_wasm_opt.addOutputFileArg("lebop.opt.wasm");
    run_wasm_opt.addArtifactArg(wasm);
    const install_opt = b.addInstallFile(opt_out, "wasm/lebop.opt.wasm");
    wasm_opt_step.dependOn(&install_opt.step);

    // 5. Run helper (`zig build run -- ...`).
    const run_cmd = b.addRunArtifact(exe);
    run_cmd.step.dependOn(b.getInstallStep());
    run_cmd.addPassthruArgs();
    const run_step = b.step("run", "Run native lebop CLI");
    run_step.dependOn(&run_cmd.step);

    // 6. Unit tests (colocated in src/core, src/adapters, src/bin).
    const test_step = b.step("test", "Run all Zig unit tests");

    const core_tests = b.addTest(.{ .root_module = core_mod });
    const run_core_tests = b.addRunArtifact(core_tests);
    test_step.dependOn(&run_core_tests.step);

    const native_tests = b.addTest(.{ .root_module = native_adapters_mod });
    const run_native_tests = b.addRunArtifact(native_tests);
    test_step.dependOn(&run_native_tests.step);

    const bin_tests = b.addTest(.{ .root_module = exe_mod });
    const run_bin_tests = b.addRunArtifact(bin_tests);
    test_step.dependOn(&run_bin_tests.step);

    const embed_smoke_mod = b.createModule(.{
        .root_source_file = b.path("tests/embed_smoke.zig"),
        .target = target,
        .optimize = optimize,
        .imports = &.{
            .{ .name = "lebop_core", .module = core_mod },
            .{ .name = "lebop", .module = lebop_mod },
        },
    });
    const embed_smoke_tests = b.addTest(.{ .root_module = embed_smoke_mod });
    const run_embed_smoke_tests = b.addRunArtifact(embed_smoke_tests);
    test_step.dependOn(&run_embed_smoke_tests.step);

    // 7. Black-box native CLI + stdio MCP integration & live E2E suite (`zig build e2e [-- --live]`).
    const e2e_mod = b.createModule(.{
        .root_source_file = b.path("tests/e2e.zig"),
        .target = target,
        .optimize = optimize,
        .imports = &.{
            .{ .name = "lebop_core", .module = core_mod },
        },
    });
    const e2e_exe = b.addExecutable(.{
        .name = "lebop-e2e",
        .root_module = e2e_mod,
    });
    const run_e2e = b.addRunArtifact(e2e_exe);
    run_e2e.step.dependOn(b.getInstallStep());
    run_e2e.addPassthruArgs();
    const e2e_step = b.step("e2e", "Run black-box CLI + MCP integration suite (pass -- --live for sandbox E2E)");
    e2e_step.dependOn(&run_e2e.step);

    // 8. Pure-Zig Linear GraphQL Schema & Deprecation Auditor (`zig build schema-check [-- --fetch-sdl | --sdl <path>]`).
    const schema_mod = b.createModule(.{
        .root_source_file = b.path("tests/schema_check.zig"),
        .target = target,
        .optimize = optimize,
        .imports = &.{
            .{ .name = "lebop_core", .module = core_mod },
            .{ .name = "lebop_native", .module = native_adapters_mod },
        },
    });
    const schema_exe = b.addExecutable(.{
        .name = "lebop-schema-check",
        .root_module = schema_mod,
    });
    const run_schema = b.addRunArtifact(schema_exe);
    run_schema.addPassthruArgs();
    const schema_step = b.step("schema-check", "Audit all lebop GraphQL queries/mutations/inputs against live Linear introspection or official Linear SDK SDL");
    schema_step.dependOn(&run_schema.step);
}
