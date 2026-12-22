//! bifrost under norn: a separate package, so bifrost's users never fetch norn.
//! `zig build test` here (or `just test-norn` at the root) runs a bifrost server and its
//! clients inside a simulated world. `NORN_SEED=0x... zig build test` replays one seed.

const std = @import("std");

pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});
    const bifrost = b.dependency("bifrost", .{ .target = target, .optimize = optimize });
    const norn = b.dependency("norn", .{ .target = target, .optimize = optimize });
    const step = b.step("test", "Run bifrost under norn");
    for ([_][]const u8{ "orders.zig", "quotes.zig" }) |file| {
        const tests = b.addTest(.{
            .root_module = b.createModule(.{
                .root_source_file = b.path(file),
                .target = target,
                .optimize = optimize,
                .imports = &.{
                    .{ .name = "bifrost", .module = bifrost.module("bifrost") },
                    .{ .name = "bifrost_host", .module = bifrost.module("bifrost_host") },
                    .{ .name = "norn", .module = norn.module("norn") },
                },
            }),
            // Sends each host's log lines to norn's trace and failure report.
            .test_runner = .{ .path = norn.path("src/test_runner.zig"), .mode = .simple },
        });
        step.dependOn(&b.addRunArtifact(tests).step);
    }
}
