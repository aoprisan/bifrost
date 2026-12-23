const std = @import("std");

pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});

    const httpz = b.dependency("httpz", .{ .target = target, .optimize = optimize }).module("httpz");

    // Shared host core, also consumed by galdr. Must not import `bifrost`.
    const host = b.addModule("bifrost_host", .{
        .root_source_file = b.path("src/host/root.zig"),
        .target = target,
        .optimize = optimize,
        .imports = &.{.{ .name = "httpz", .module = httpz }},
        .link_libc = true,
    });
    const sqlite = b.dependency("sqlite", .{});
    host.addIncludePath(sqlite.path("."));
    host.addCSourceFile(.{
        .file = sqlite.path("sqlite3.c"),
        .flags = &.{
            "-DSQLITE_DQS=0",
            "-DSQLITE_DEFAULT_MEMSTATUS=0",
            "-DSQLITE_OMIT_LOAD_EXTENSION",
            "-DSQLITE_OMIT_DEPRECATED",
            "-DSQLITE_THREADSAFE=1",
        },
    });

    const bifrost = b.addModule("bifrost", .{
        .root_source_file = b.path("src/root.zig"),
        .target = target,
        .optimize = optimize,
        .imports = &.{.{ .name = "bifrost_host", .module = host }},
    });

    // Seed for the simulated Io that bf.testing.Harness runs on (`bifrost test --sim`).
    const build_options = b.addOptions();
    build_options.addOption(u64, "sim_seed", b.option(u64, "sim-seed", "Seed for simulated tests (default 0)") orelse 0);
    bifrost.addOptions("build_options", build_options);

    const test_step = b.step("test", "Run unit tests");
    for ([_]*std.Build.Module{ bifrost, host }) |mod| {
        const t = b.addTest(.{ .root_module = mod });
        test_step.dependOn(&b.addRunArtifact(t).step);
    }

    const example = b.addExecutable(.{
        .name = "invoicing",
        .root_module = b.createModule(.{
            .root_source_file = b.path("examples/invoicing/main.zig"),
            .target = target,
            .optimize = optimize,
            .imports = &.{.{ .name = "bifrost", .module = bifrost }},
        }),
    });
    const options = b.addOptions();
    options.addOption(bool, "ledger", b.option(bool, "ledger", "Embed the prebuilt Elm ledger") orelse false);
    example.root_module.addOptions("example_options", options);
    b.installArtifact(example);
    test_step.dependOn(&b.addRunArtifact(b.addTest(.{ .root_module = example.root_module })).step);

    // A shared garden: a whole app with its web page (docs/garden.md).
    const garden = b.addExecutable(.{
        .name = "garden",
        .root_module = b.createModule(.{
            .root_source_file = b.path("examples/garden/main.zig"),
            .target = target,
            .optimize = optimize,
            .imports = &.{.{ .name = "bifrost", .module = bifrost }},
        }),
    });
    b.installArtifact(garden);
    test_step.dependOn(&b.addRunArtifact(b.addTest(.{ .root_module = garden.root_module })).step);

    // A game's economy: conserved money, goods, jobs and rewards (docs/economy.md).
    const economy = b.addExecutable(.{
        .name = "economy",
        .root_module = b.createModule(.{
            .root_source_file = b.path("examples/economy/main.zig"),
            .target = target,
            .optimize = optimize,
            .imports = &.{.{ .name = "bifrost", .module = bifrost }},
        }),
    });
    b.installArtifact(economy);
    test_step.dependOn(&b.addRunArtifact(b.addTest(.{ .root_module = economy.root_module })).step);

    // A septar-shaped quote server: app tasks, memory records, live topics (docs/feeds.md).
    const quotes = b.addExecutable(.{
        .name = "quotes",
        .root_module = b.createModule(.{
            .root_source_file = b.path("examples/quotes/main.zig"),
            .target = target,
            .optimize = optimize,
            .imports = &.{.{ .name = "bifrost", .module = bifrost }},
        }),
    });
    b.installArtifact(quotes);
    test_step.dependOn(&b.addRunArtifact(b.addTest(.{ .root_module = quotes.root_module })).step);

    // The server `just bench` measures (docs/bench.md).
    const bench = b.addExecutable(.{
        .name = "bench",
        .root_module = b.createModule(.{
            .root_source_file = b.path("bench/main.zig"),
            .target = target,
            .optimize = optimize,
            .imports = &.{.{ .name = "bifrost", .module = bifrost }},
        }),
    });
    b.step("bench", "Build the benchmark server").dependOn(&b.addInstallArtifact(bench, .{}).step);

    // The server `just crash` kills (tests/crash.py).
    const crash = b.addExecutable(.{
        .name = "crash",
        .root_module = b.createModule(.{
            .root_source_file = b.path("tests/crash/main.zig"),
            .target = target,
            .optimize = optimize,
            .imports = &.{.{ .name = "bifrost", .module = bifrost }},
        }),
    });
    b.step("crash", "Build the server that `just crash` kills").dependOn(&b.addInstallArtifact(crash, .{}).step);

    // The server of `just access` (tests/access.py).
    const access = b.addExecutable(.{
        .name = "access",
        .root_module = b.createModule(.{
            .root_source_file = b.path("tests/access/main.zig"),
            .target = target,
            .optimize = optimize,
            .imports = &.{.{ .name = "bifrost", .module = bifrost }},
        }),
    });
    b.step("access", "Build the server of `just access`").dependOn(&b.addInstallArtifact(access, .{}).step);

    // The author-agent CLI (`bifrost check`, `bifrost test`, ...). Depends on std only:
    // it drives `zig` as a child process and reads source text.
    const cli = b.addExecutable(.{
        .name = "bifrost",
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/cli/main.zig"),
            .target = target,
            .optimize = optimize,
        }),
    });
    b.installArtifact(cli);
    test_step.dependOn(&b.addRunArtifact(b.addTest(.{ .root_module = cli.root_module })).step);

    const run_example = b.addRunArtifact(example);
    b.step("run-example", "Run the invoicing reference app").dependOn(&run_example.step);
}
