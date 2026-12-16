//! `bifrost`: the author-agent CLI (contract §10).
//!
//!   bifrost check [--json] [--root DIR]   build, zig fmt --check, op-file lints
//!   bifrost test  [--json] [--root DIR] [--sim [--seed S] [--seeds N]]
//!                                         zig build test, failures as JSON lines
//!   bifrost new op <name> [--app DIR] [--http "METHOD /path"]
//!                                         scaffold an op, its tests and a fixture
//!   bifrost contract diff <old> <new> [--allow-removal]
//!                                         classify contract changes; 1 if unacknowledged breaking
//!
//! With `--json` every finding is one JSON line on stdout; the exit code is 0 when
//! there are none and 1 otherwise. Without it the same findings print for a human.

const std = @import("std");
const diag = @import("diag.zig");
const newop = @import("newop.zig");
const contract_diff = @import("diff.zig");

const Io = std.Io;

pub const usage =
    \\usage: bifrost <command> [options]
    \\
    \\  check [--json] [--root DIR]    zig build, zig fmt --check and op-file rules
    \\  test  [--json] [--root DIR] [--sim [--seed S] [--seeds N]]
    \\                                 zig build test; failures and a summary. Tests run
    \\                                 on a simulated Io; --sim reruns them on N seeds
    \\                                 from S (default 8 from 1)
    \\  new op <name> [--app DIR] [--http "METHOD /path"]
    \\                                 scaffold ops/<name>.zig, its tests and fixture;
    \\                                 DIR holds ops.zig (found below . by default);
    \\                                 --http also binds a REST route, e.g.
    \\                                 "GET /things/{thing_id}"
    \\  contract diff <old> <new> [--allow-removal]
    \\                                 compare two `<app> contract` outputs; JSON lines;
    \\                                 exit 1 on a breaking change not marked `.breaking`
    \\
;

const Common = struct {
    json: bool = false,
    root: []const u8 = ".",
    /// `test --sim`: run the suite once per simulation seed.
    sim: bool = false,
    first_seed: u64 = 1,
    seeds: u32 = 8,
};

fn parseCommon(args: []const []const u8, allow_sim: bool) !Common {
    var c: Common = .{};
    var i: usize = 0;
    while (i < args.len) : (i += 1) {
        const has_value = i + 1 < args.len;
        if (std.mem.eql(u8, args[i], "--json")) {
            c.json = true;
        } else if (std.mem.eql(u8, args[i], "--root") and has_value) {
            i += 1;
            c.root = args[i];
        } else if (allow_sim and std.mem.eql(u8, args[i], "--sim")) {
            c.sim = true;
        } else if (allow_sim and std.mem.eql(u8, args[i], "--seed") and has_value) {
            i += 1;
            c.first_seed = std.fmt.parseInt(u64, args[i], 10) catch return error.Usage;
            c.sim = true;
        } else if (allow_sim and std.mem.eql(u8, args[i], "--seeds") and has_value) {
            i += 1;
            c.seeds = std.fmt.parseInt(u32, args[i], 10) catch return error.Usage;
            if (c.seeds == 0) return error.Usage;
            c.sim = true;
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
            const c = parseCommon(rest_plain, false) catch break :blk usageExit(io);
            break :blk try check(io, arena, c);
        }
        if (std.mem.eql(u8, cmd, "test")) {
            const c = parseCommon(rest_plain, true) catch break :blk usageExit(io);
            break :blk try runTests(io, arena, c);
        }
        if (std.mem.eql(u8, cmd, "new") and rest_plain.len >= 2 and std.mem.eql(u8, rest_plain[0], "op")) {
            var app: ?[]const u8 = null;
            var http: ?[]const u8 = null;
            var i: usize = 2;
            while (i < rest_plain.len) : (i += 2) {
                if (i + 1 >= rest_plain.len) break :blk usageExit(io);
                if (std.mem.eql(u8, rest_plain[i], "--app")) {
                    app = rest_plain[i + 1];
                } else if (std.mem.eql(u8, rest_plain[i], "--http")) {
                    http = rest_plain[i + 1];
                } else break :blk usageExit(io);
            }
            break :blk try newOp(io, arena, rest_plain[1], app, http);
        }
        if (std.mem.eql(u8, cmd, "contract") and rest_plain.len >= 3 and std.mem.eql(u8, rest_plain[0], "diff")) {
            var opts: contract_diff.Options = .{};
            for (rest_plain[3..]) |a| {
                if (std.mem.eql(u8, a, "--allow-removal")) opts.allow_removal = true else break :blk usageExit(io);
            }
            break :blk try contractDiff(io, arena, rest_plain[1], rest_plain[2], opts);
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

    // zig fmt --check over the project's own sources: every .zig and .zon file outside
    // fetched packages, caches and build output, at any depth (a nested package such as
    // a test harness has its own zig-pkg/).
    var fmt_argv: std.ArrayList([]const u8) = .empty;
    try fmt_argv.appendSlice(arena, &.{ "zig", "fmt", "--check" });
    {
        var files = try root_dir.walkSelectively(arena);
        defer files.deinit();
        while (try files.next(io)) |e| {
            if (e.kind == .directory) {
                if (!skipDir(e.basename)) try files.enter(io, e);
                continue;
            }
            if (e.kind == .file and (std.mem.endsWith(u8, e.basename, ".zig") or std.mem.endsWith(u8, e.basename, ".zon")))
                try fmt_argv.append(arena, try arena.dupe(u8, e.path));
        }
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

/// `bifrost new op`: write the op file and fixture, register the import.
pub fn newOp(io: Io, arena: std.mem.Allocator, name: []const u8, app_arg: ?[]const u8, http_arg: ?[]const u8) !u8 {
    const err = Io.File.stderr();
    const http: ?newop.Http = if (http_arg) |spec| (try newop.parseHttp(arena, spec)) orelse {
        try err.writeStreamingAll(io, try std.fmt.allocPrint(arena, "bifrost: --http \"{s}\" is not \"METHOD /path\" (GET, POST, PUT, PATCH or DELETE; {{param}} segments in lowercase)\n", .{spec}));
        return 1;
    } else null;
    if (!newop.validName(name)) {
        try err.writeStreamingAll(io, try std.fmt.allocPrint(arena, "bifrost: \"{s}\" is not a dotted lowercase op name such as invoice.void (rule op-name)\n", .{name}));
        return 1;
    }
    const cwd = Io.Dir.cwd();
    const app = app_arg orelse found: {
        const apps = try findApps(io, arena);
        if (apps.len == 1) break :found apps[0];
        if (apps.len == 0) {
            try err.writeStreamingAll(io, "bifrost: no ops.zig containing \"" ++ newop.marker ++ "\" below this directory; pass --app DIR\n");
        } else {
            try err.writeStreamingAll(io, try std.fmt.allocPrint(arena, "bifrost: {d} apps below this directory ({s}); pass --app DIR\n", .{ apps.len, try std.mem.join(arena, ", ", apps) }));
        }
        return 1;
    };
    const file_stem = try newop.stem(arena, name);
    const registry = try std.fs.path.join(arena, &.{ app, "ops.zig" });
    const op_path = try std.fmt.allocPrint(arena, "{s}/ops/{s}.zig", .{ app, file_stem });
    const fixture_path = try std.fmt.allocPrint(arena, "{s}/fixtures/{s}.json", .{ app, file_stem });

    if (cwd.access(io, op_path, .{})) |_| {
        try err.writeStreamingAll(io, try std.fmt.allocPrint(arena, "bifrost: {s} already exists\n", .{op_path}));
        return 1;
    } else |_| {}
    const ops_src = cwd.readFileAlloc(io, registry, arena, .limited(1 << 20)) catch {
        try err.writeStreamingAll(io, try std.fmt.allocPrint(arena, "bifrost: cannot read {s}\n", .{registry}));
        return 1;
    };
    const updated = newop.register(arena, ops_src, file_stem) catch |e| {
        try err.writeStreamingAll(io, try std.fmt.allocPrint(arena, "bifrost: {s}: {s}\n", .{ registry, switch (e) {
            error.NoMarker => "no line \"" ++ newop.marker ++ "\"",
            error.AlreadyRegistered => "the op is already registered",
            error.OutOfMemory => return e,
        } }));
        return 1;
    };

    try cwd.createDirPath(io, try std.fs.path.join(arena, &.{ app, "ops" }));
    try cwd.createDirPath(io, try std.fs.path.join(arena, &.{ app, "fixtures" }));
    try cwd.writeFile(io, .{ .sub_path = op_path, .data = try newop.opSource(arena, name, file_stem, http) });
    try cwd.writeFile(io, .{ .sub_path = fixture_path, .data = try newop.fixtureSource(arena, name, http) });
    try cwd.writeFile(io, .{ .sub_path = registry, .data = updated });

    try Io.File.stdout().writeStreamingAll(io, try std.fmt.allocPrint(arena,
        \\created {s}
        \\created {s}
        \\updated {s}
        \\next: fill in .doc, .Input, .Output, .Errors and handle, then `bifrost check --json` and `bifrost test --json`
        \\
    , .{ op_path, fixture_path, registry }));
    return 0;
}

/// `bifrost contract diff`: one JSON line per change; exit 1 when any breaking
/// change is unacknowledged.
pub fn contractDiff(io: Io, arena: std.mem.Allocator, old_path: []const u8, new_path: []const u8, opts: contract_diff.Options) !u8 {
    const cwd = Io.Dir.cwd();
    const old = try cwd.readFileAlloc(io, old_path, arena, .limited(16 << 20));
    const new = try cwd.readFileAlloc(io, new_path, arena, .limited(16 << 20));
    const changes = contract_diff.diff(arena, old, new, opts) catch |e| {
        try Io.File.stderr().writeStreamingAll(io, try std.fmt.allocPrint(arena, "bifrost: cannot compare contracts ({s}); both files must be `<app> contract` output\n", .{@errorName(e)}));
        return 2;
    };
    var failing = false;
    for (changes) |ch| {
        try Io.File.stdout().writeStreamingAll(io, try std.fmt.allocPrint(arena, "{s}\n", .{try std.json.Stringify.valueAlloc(arena, ch, .{})}));
        if (ch.breaking and !ch.acknowledged) failing = true;
    }
    return if (failing) 1 else 0;
}

/// The directory below cwd whose ops.zig carries the registry marker, if exactly one.
/// The directories below the working one whose `ops.zig` has the new-op marker.
fn findApps(io: Io, arena: std.mem.Allocator) ![]const []const u8 {
    var root = try Io.Dir.cwd().openDir(io, ".", .{ .iterate = true });
    defer root.close(io);
    var walker = try root.walkSelectively(arena);
    defer walker.deinit();
    var found: std.ArrayList([]const u8) = .empty;
    while (try walker.next(io)) |e| {
        if (e.kind == .directory) {
            if (!skipDir(e.basename)) try walker.enter(io, e);
            continue;
        }
        if (e.kind != .file or !std.mem.eql(u8, e.basename, "ops.zig")) continue;
        const src = try e.dir.readFileAlloc(io, e.basename, arena, .limited(1 << 20));
        if (std.mem.indexOf(u8, src, newop.marker) == null) continue;
        try found.append(arena, try arena.dupe(u8, std.fs.path.dirname(e.path) orelse "."));
    }
    std.mem.sort([]const u8, found.items, {}, struct {
        fn lt(_: void, x: []const u8, y: []const u8) bool {
            return std.mem.order(u8, x, y) == .lt;
        }
    }.lt);
    return found.items;
}

fn skipDir(name: []const u8) bool {
    return name.len == 0 or name[0] == '.' or std.mem.eql(u8, name, "zig-pkg") or std.mem.eql(u8, name, "zig-out");
}

/// `bifrost test`: run the unit tests and report failures. With `--sim`, run them
/// once per seed (`-Dsim-seed`), each line tagged with its seed. Returns the exit code.
pub fn runTests(io: Io, arena: std.mem.Allocator, c: Common) !u8 {
    if (!c.sim) return if (try runOnce(io, arena, c, null)) 0 else 1;
    var all_ok = true;
    var seed = c.first_seed;
    while (seed < c.first_seed + c.seeds) : (seed += 1) {
        if (!c.json) try Io.File.stdout().writeStreamingAll(io, try std.fmt.allocPrint(arena, "== sim seed {d}\n", .{seed}));
        if (!try runOnce(io, arena, c, seed)) all_ok = false;
    }
    return if (all_ok) 0 else 1;
}

fn runOnce(io: Io, arena: std.mem.Allocator, c: Common, seed: ?u64) !bool {
    const out: Out = .{ .io = io, .arena = arena, .json = c.json };
    // `-Dsim-seed` only with `--sim`: an app's build.zig need not declare the option
    // unless it forwards the seed to the bifrost dependency.
    const r = if (seed) |s|
        try zig(io, arena, c.root, &.{ "zig", "build", "test", try std.fmt.allocPrint(arena, "-Dsim-seed={d}", .{s}), "--summary", "all" })
    else
        try zig(io, arena, c.root, &.{ "zig", "build", "test", "--summary", "all" });
    const ok = r.term.success();
    if (!c.json) {
        try Io.File.stdout().writeStreamingAll(io, r.stderr);
        return ok;
    }
    const opts: std.json.Stringify.Options = .{ .emit_null_optional_fields = false };
    // A build that fails to compile reports diagnostics instead of test results.
    const located = try diag.parseCompileErrors(arena, r.stderr);
    if (!ok and located.len == 0) if (diag.firstError(r.stderr)) |msg| {
        const rule = if (std.mem.indexOf(u8, msg, "\"sim-seed\"") != null) "sim-seed" else "build";
        // A build that fails before compiling (an unknown -D option, a missing step)
        // has no file location; report its first error rather than an empty summary.
        try out.line(try std.json.Stringify.valueAlloc(arena, .{
            .event = "diagnostic",
            .file = "build.zig",
            .line = 1,
            .col = 1,
            .rule = rule,
            .message = msg,
            .fix = diag.fixFor(rule),
            .seed = seed,
        }, opts));
    };
    for (located) |d| {
        try out.line(try std.json.Stringify.valueAlloc(arena, .{
            .event = "diagnostic",
            .file = d.file,
            .line = d.line,
            .col = d.col,
            .rule = d.rule,
            .message = d.message,
            .fix = d.fix,
            .seed = seed,
        }, opts));
    }
    for (try diag.parseTestOutput(arena, r.stderr, ok)) |ev| switch (ev) {
        .fail => |f| try out.line(try std.json.Stringify.valueAlloc(arena, .{
            .event = "fail",
            .@"test" = f.@"test",
            .message = f.message,
            .file = f.file,
            .line = f.line,
            .seed = seed,
        }, opts)),
        .summary => |s| try out.line(try std.json.Stringify.valueAlloc(arena, .{
            .event = "summary",
            .passed = s.passed,
            .failed = s.failed,
            .skipped = s.skipped,
            .total = s.total,
            .cached = s.cached,
            .ok = s.ok,
            .seed = seed,
        }, opts)),
    };
    return ok;
}

test {
    _ = diag;
    _ = newop;
    _ = contract_diff;
}
