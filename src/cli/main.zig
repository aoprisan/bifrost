//! `bifrost`: the author-agent CLI (contract §10).
//!
//!   bifrost check [--json] [--root DIR]   build, zig fmt --check, op-file lints
//!   bifrost test  [--json] [--root DIR]   zig build test, failures as JSON lines
//!
//! With `--json` every finding is one JSON line on stdout; the exit code is 0 when
//! there are none and 1 otherwise. Without it the same findings print for a human.

const std = @import("std");
const diag = @import("diag.zig");

const Io = std.Io;

pub const usage =
    \\usage: bifrost <command> [options]
    \\
    \\  check [--json] [--root DIR]    zig build, zig fmt --check and op-file rules
    \\  test  [--json] [--root DIR]    zig build test; failures and a summary
    \\
;

const Common = struct { json: bool = false, root: []const u8 = "." };

fn parseCommon(args: []const []const u8) !Common {
    var c: Common = .{};
    var i: usize = 0;
    while (i < args.len) : (i += 1) {
        if (std.mem.eql(u8, args[i], "--json")) {
            c.json = true;
        } else if (std.mem.eql(u8, args[i], "--root") and i + 1 < args.len) {
            i += 1;
            c.root = args[i];
        } else return error.Usage;
    }
    return c;
}

pub fn main(init: std.process.Init) !void {
    const arena = init.arena.allocator();
    const io = init.io;
    const args = try init.minimal.args.toSlice(arena);
    const cmd: []const u8 = if (args.len > 1) args[1] else "";
    const rest = if (args.len > 2) args[2..] else &[_][:0]const u8{};
    const rest_plain: []const []const u8 = @ptrCast(rest);

    const code: u8 = blk: {
        if (std.mem.eql(u8, cmd, "check")) {
            const c = parseCommon(rest_plain) catch break :blk usageExit(io);
            break :blk try check(io, arena, c);
        }
        if (std.mem.eql(u8, cmd, "test")) {
            const c = parseCommon(rest_plain) catch break :blk usageExit(io);
            break :blk try runTests(io, arena, c);
        }
        break :blk usageExit(io);
    };
    std.process.exit(code);
}

fn usageExit(io: Io) u8 {
    Io.File.stderr().writeStreamingAll(io, usage) catch {};
    return 2;
}

const Out = struct {
    io: Io,
    arena: std.mem.Allocator,
    json: bool,

    fn line(o: Out, bytes: []const u8) !void {
        try Io.File.stdout().writeStreamingAll(o.io, bytes);
        try Io.File.stdout().writeStreamingAll(o.io, "\n");
    }

    fn diagnostic(o: Out, d: diag.Diagnostic) !void {
        if (o.json) return o.line(try std.json.Stringify.valueAlloc(o.arena, d, .{}));
        try o.line(try std.fmt.allocPrint(o.arena, "{s}:{d}:{d}: {s}: {s}\n    fix: {s}", .{ d.file, d.line, d.col, d.rule, d.message, d.fix }));
    }
};

fn zig(io: Io, arena: std.mem.Allocator, root: []const u8, argv: []const []const u8) !std.process.RunResult {
    return std.process.run(arena, io, .{ .argv = argv, .cwd = .{ .path = root } });
}

/// `bifrost check`: compile, format, lint. Returns the exit code.
pub fn check(io: Io, arena: std.mem.Allocator, c: Common) !u8 {
    const out: Out = .{ .io = io, .arena = arena, .json = c.json };
    var count: usize = 0;

    const build = try zig(io, arena, c.root, &.{ "zig", "build" });
    if (!build.term.success()) {
        const ds = try diag.parseCompileErrors(arena, build.stderr);
        for (ds) |d| try out.diagnostic(d);
        count += ds.len;
        if (ds.len == 0) {
            try out.diagnostic(.{ .file = "build.zig", .line = 1, .col = 1, .rule = "build", .message = "zig build failed without a located error", .fix = diag.fixFor("build") });
            count += 1;
        }
    }

    var root_dir = try Io.Dir.cwd().openDir(io, c.root, .{ .iterate = true });
    defer root_dir.close(io);

    // zig fmt --check over the project's own sources (not fetched packages or caches).
    var fmt_argv: std.ArrayList([]const u8) = .empty;
    try fmt_argv.appendSlice(arena, &.{ "zig", "fmt", "--check" });
    var top = root_dir.iterate();
    while (try top.next(io)) |e| {
        if (skipDir(e.name)) continue;
        if (e.kind == .directory or std.mem.endsWith(u8, e.name, ".zig") or std.mem.endsWith(u8, e.name, ".zon"))
            try fmt_argv.append(arena, try arena.dupe(u8, e.name));
    }
    if (fmt_argv.items.len > 3) {
        const fmt = try zig(io, arena, c.root, fmt_argv.items);
        var it = std.mem.tokenizeScalar(u8, fmt.stdout, '\n');
        while (it.next()) |path| {
            try out.diagnostic(.{ .file = path, .line = 1, .col = 1, .rule = "fmt", .message = "file is not formatted (rule fmt)", .fix = diag.fixFor("fmt") });
            count += 1;
        }
    }

    // Op-file lints.
    var walker = try root_dir.walkSelectively(arena);
    defer walker.deinit();
    while (try walker.next(io)) |e| {
        if (e.kind == .directory) {
            if (!skipDir(e.basename)) try walker.enter(io, e);
            continue;
        }
        if (e.kind != .file or !diag.isOpFile(e.path)) continue;
        const path = try arena.dupe(u8, e.path);
        const src = try e.dir.readFileAlloc(io, e.basename, arena, .limited(4 << 20));
        const ds = try diag.lintOpFile(arena, path, src);
        for (ds) |d| try out.diagnostic(d);
        count += ds.len;
    }

    if (!c.json) try out.line(if (count == 0) "bifrost check: ok" else try std.fmt.allocPrint(arena, "bifrost check: {d} problem(s)", .{count}));
    return if (count == 0) 0 else 1;
}

fn skipDir(name: []const u8) bool {
    return name.len == 0 or name[0] == '.' or std.mem.eql(u8, name, "zig-pkg") or std.mem.eql(u8, name, "zig-out");
}

/// `bifrost test`: run the unit tests and report failures. Returns the exit code.
pub fn runTests(io: Io, arena: std.mem.Allocator, c: Common) !u8 {
    const out: Out = .{ .io = io, .arena = arena, .json = c.json };
    const r = try zig(io, arena, c.root, &.{ "zig", "build", "test", "--summary", "all" });
    const ok = r.term.success();
    if (!c.json) {
        try Io.File.stdout().writeStreamingAll(io, r.stderr);
        return if (ok) 0 else 1;
    }
    // A build that fails to compile reports diagnostics instead of test results.
    for (try diag.parseCompileErrors(arena, r.stderr)) |d| {
        try out.line(try std.json.Stringify.valueAlloc(arena, .{
            .event = "diagnostic",
            .file = d.file,
            .line = d.line,
            .col = d.col,
            .rule = d.rule,
            .message = d.message,
            .fix = d.fix,
        }, .{}));
    }
    for (try diag.parseTestOutput(arena, r.stderr, ok)) |ev| switch (ev) {
        .fail => |f| try out.line(try std.json.Stringify.valueAlloc(arena, .{
            .event = "fail",
            .@"test" = f.@"test",
            .message = f.message,
            .file = f.file,
            .line = f.line,
        }, .{})),
        .summary => |s| try out.line(try std.json.Stringify.valueAlloc(arena, .{
            .event = "summary",
            .passed = s.passed,
            .failed = s.failed,
            .skipped = s.skipped,
            .total = s.total,
            .cached = s.cached,
            .ok = s.ok,
        }, .{})),
    };
    return if (ok) 0 else 1;
}

test {
    _ = diag;
}
