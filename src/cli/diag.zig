//! Diagnostics for `bifrost check --json` and `bifrost test --json`: turning Zig's
//! compiler and test-runner output into JSON lines, plus the source lints the compiler
//! cannot do (rules handler-io and one-op-per-file).
//!
//! Pure functions over text; `main.zig` does the I/O.

const std = @import("std");

/// One diagnostic line: `{"file","line","col","rule","message","fix"}` (contract §10).
pub const Diagnostic = struct {
    file: []const u8,
    line: u32,
    col: u32,
    rule: []const u8,
    message: []const u8,
    fix: []const u8,
};

/// What to do about each rule, written for an author agent.
pub fn fixFor(rule: []const u8) []const u8 {
    const table = .{
        .{ "idempotency-required", "add `.idempotency = .key_required` to the op, or declare only `.effects = &.{.read}`" },
        .{ "doc-required", "add a `.doc`: one paragraph telling a caller agent what the op does" },
        .{ "op-name", "use a dotted lowercase name such as `invoice.create`" },
        .{ "handler-shape", "declare `pub fn handle(ctx: *bf.Ctx, in: Op.Input) Op.Result`" },
        .{ "op-unique", "serve each op once; rename one of the two" },
        .{ "next-unknown-error", "remove that entry from `.next`, or add the error to `.Errors`" },
        .{ "path-unknown-field", "point `.paths` at a field of `.Input`, e.g. `/customer_id`" },
        .{ "next-unknown-op", "serve the named op (add it to ops.zig) or point the hint at a served op" },
        .{ "migration-memory", "remove the migration: records declared `durability = .memory` do not outlive the process" },
        .{ "query-unknown-field", "name a field of the record type in `where`, `order_by` or `indexes`" },
        .{ "query-field-type", "filter, order and index by string, number, boolean or enum fields only" },
        .{ "query-option", "`ctx.query` takes `.where`, `.order_by = .field`, `.desc`, `.after` and `.limit` (required); a range takes `.gt`, `.gte`, `.lt`, `.lte`" },
        .{ "mcp-reserved-field", "rename the input field; MCP passes the Idempotency-Key as `idempotency_key`" },
        .{ "handler-io", "do I/O only through `ctx` (read, list, insert, update, delete); remove the import" },
        .{ "one-op-per-file", "move each extra op into its own file under ops/ (`bifrost new op <name>`)" },
        .{ "feed-in-ops", "read what a task wrote through `ctx` (records); keep task code in feeds/ and import it only from main.zig" },
        .{ "schedule-input", "give every member of Input a default (the server sends {}), and `.every_ms` at least 100" },
        .{ "schedule-internal", "drop the member: only the server calls an op with `.every_ms`. Give clients an op of their own" },
        .{ "live-op-read-only", "declare only `.effects = &.{.read}` on a live-channel command, and no `.http`; publish from a task or a write op" },
        .{ "untrusted-in-input", "take a plain value in Input and wrap it with `bf.untrusted(...)` where it is stored or returned" },
        .{ "http-path-syntax", "write the path as `/things/{field}`: starts with /, no empty segment, each `{param}` a whole segment used once" },
        .{ "http-reserved-path", "move the route out of /op, /_agent, /mcp, /.well-known, /openapi.json and /llms.txt" },
        .{ "http-param-unknown-field", "name a field of `.Input` in the `{param}`, or add the field" },
        .{ "http-param-type", "bind only string, integer, number, bool or enum fields in the path; send objects in a POST/PUT/PATCH body" },
        .{ "http-get-read-only", "use POST, PUT, PATCH or DELETE for an op with effects other than `.read`" },
        .{ "http-body-method", "GET and DELETE carry input in the path and query only; use POST for an op whose input has objects or arrays" },
        .{ "http-reserved-field", "rename the input field; the host keeps `?mode` and `?fields`" },
        .{ "http-status", "use `.status = 200`, 201, 202 or 204" },
        .{ "http-location-unknown-field", "name a field of `.Output` in the `.location` template" },
        .{ "http-idempotency-gated", "remove `.idempotency = .optional`: money and irreversible ops always need a key" },
        .{ "http-error-unknown", "name an error of `.Errors` in `.http.errors`" },
        .{ "http-error-status", "map the error to a status from 400 to 599" },
        .{ "http-route-duplicate", "give one of the two ops another method or path" },
        .{ "fmt", "run `zig fmt` on the file" },
        .{ "build", "run `zig build` and read the full output" },
        .{ "sim-seed", "declare `const seed = b.option(u64, \"sim-seed\", \"Seed for simulated tests\");` in build.zig and pass `.@\"sim-seed\" = seed` to `b.dependency(\"bifrost\", ...)`" },
    };
    inline for (table) |e| if (std.mem.eql(u8, rule, e[0])) return e[1];
    return "fix the code at this location; the message is the compiler's";
}

const Loc = struct { file: []const u8, line: u32, col: u32, kind: []const u8, msg: []const u8 };

/// `path:line:col: kind: message`, kind being `error` or `note`.
fn parseLoc(line: []const u8) ?Loc {
    inline for (.{ ": error: ", ": note: " }) |sep| {
        if (std.mem.indexOf(u8, line, sep)) |at| {
            const head = line[0..at];
            const c2 = std.mem.lastIndexOfScalar(u8, head, ':') orelse return null;
            const c1 = std.mem.lastIndexOfScalar(u8, head[0..c2], ':') orelse return null;
            const ln = std.fmt.parseInt(u32, head[c1 + 1 .. c2], 10) catch return null;
            const col = std.fmt.parseInt(u32, head[c2 + 1 ..], 10) catch return null;
            if (c1 == 0) return null;
            return .{ .file = head[0..c1], .line = ln, .col = col, .kind = sep[2 .. sep.len - 2], .msg = line[at + sep.len ..] };
        }
    }
    return null;
}

fn ruleOf(msg: []const u8) []const u8 {
    const open = std.mem.lastIndexOf(u8, msg, "(rule ") orelse return "compile";
    const close = std.mem.indexOfScalarPos(u8, msg, open, ')') orelse return "compile";
    return msg[open + "(rule ".len .. close];
}

/// The text of the first line of `stderr` that starts with `error: `, for a build that
/// failed without a located compile error (an unknown `-D` option, a missing step).
pub fn firstError(stderr: []const u8) ?[]const u8 {
    var lines = std.mem.splitScalar(u8, stderr, '\n');
    while (lines.next()) |raw| {
        const line = std.mem.trimEnd(u8, raw, "\r");
        if (std.mem.startsWith(u8, line, "error: ")) return line["error: ".len..];
    }
    return null;
}

test "firstError: the first unlocated build error" {
    try testing.expectEqualStrings("invalid option: \"sim-seed\"", firstError("info: x\nerror: invalid option: \"sim-seed\"\nerror: configure failed\n").?);
    try testing.expect(firstError("all good\n") == null);
}

/// Compiler errors in `stderr` (from `zig build`). A bifrost rule error raised inside
/// the framework is reported at the first note outside the erroring file: the
/// author's declaration that triggered it. Duplicates are dropped.
pub fn parseCompileErrors(arena: std.mem.Allocator, stderr: []const u8) ![]Diagnostic {
    var out: std.ArrayList(Diagnostic) = .empty;
    var lines = std.mem.splitScalar(u8, stderr, '\n');
    var pending: ?Diagnostic = null;
    var pending_is_rule = false;
    var pending_file: []const u8 = "";
    while (lines.next()) |raw| {
        const line = std.mem.trimEnd(u8, raw, "\r");
        const loc = parseLoc(line) orelse continue;
        if (std.mem.eql(u8, loc.kind, "error")) {
            if (pending) |p| try appendUnique(arena, &out, p);
            const rule = ruleOf(loc.msg);
            pending = .{ .file = loc.file, .line = loc.line, .col = loc.col, .rule = rule, .message = loc.msg, .fix = fixFor(rule) };
            pending_is_rule = !std.mem.eql(u8, rule, "compile");
            pending_file = loc.file;
        } else if (pending_is_rule and pending != null and !std.mem.eql(u8, loc.file, pending_file)) {
            pending.?.file = loc.file;
            pending.?.line = loc.line;
            pending.?.col = loc.col;
            pending_is_rule = false; // keep the first outside note
        }
    }
    if (pending) |p| try appendUnique(arena, &out, p);
    return out.items;
}

fn appendUnique(arena: std.mem.Allocator, out: *std.ArrayList(Diagnostic), d: Diagnostic) !void {
    for (out.items) |e| {
        if (e.line == d.line and e.col == d.col and std.mem.eql(u8, e.file, d.file) and std.mem.eql(u8, e.message, d.message)) return;
    }
    try out.append(arena, d);
}

const forbidden = [_][]const u8{ "std.net", "std.fs", "std.http", "std.process", "std.posix", "std.os", "std.Io.Dir", "std.Io.File", "std.Io.net", "@cImport" };

/// Lint one op file (any `.zig` under an `ops/` directory): handler-io and
/// one-op-per-file. Comments and test blocks' `std.testing` use are fine.
pub fn lintOpFile(arena: std.mem.Allocator, path: []const u8, source: []const u8) ![]Diagnostic {
    var out: std.ArrayList(Diagnostic) = .empty;
    var ops_seen: u32 = 0;
    var lines = std.mem.splitScalar(u8, source, '\n');
    var n: u32 = 0;
    while (lines.next()) |raw| {
        n += 1;
        const no_comment = if (std.mem.indexOf(u8, raw, "//")) |c| raw[0..c] else raw;
        // `@import("std").fs` is `std.fs`; columns refer to the rewritten line.
        const code = try std.mem.replaceOwned(u8, arena, no_comment, "@import(\"std\")", "std");
        for (forbidden) |f| {
            if (findToken(code, f)) |col| {
                try out.append(arena, .{
                    .file = path,
                    .line = n,
                    .col = @intCast(col + 1),
                    .rule = "handler-io",
                    .message = try std.fmt.allocPrint(arena, "op file uses `{s}`; handlers must not perform I/O (rule handler-io)", .{f}),
                    .fix = fixFor("handler-io"),
                });
            }
        }
        // An op file that imports task code (feeds/, or anything using bf.Task) would
        // reach I/O through it (rule feed-in-ops).
        if (std.mem.indexOf(u8, code, "@import(\"")) |col| {
            const rest = code[col + "@import(\"".len ..];
            const end = std.mem.indexOfScalar(u8, rest, '"') orelse rest.len;
            const target = rest[0..end];
            if (std.mem.indexOf(u8, target, "feeds/") != null or std.mem.startsWith(u8, target, "feeds.") or std.mem.indexOf(u8, target, "/feeds.") != null) try out.append(arena, .{
                .file = path,
                .line = n,
                .col = @intCast(col + 1),
                .rule = "feed-in-ops",
                .message = try std.fmt.allocPrint(arena, "op file imports task code \"{s}\"; ops must not reach a task's I/O (rule feed-in-ops)", .{target}),
                .fix = fixFor("feed-in-ops"),
            });
        }
        if (findToken(code, "bf.Task")) |col| try out.append(arena, .{
            .file = path,
            .line = n,
            .col = @intCast(col + 1),
            .rule = "feed-in-ops",
            .message = "op file uses `bf.Task`; task code lives outside ops/ (rule feed-in-ops)",
            .fix = fixFor("feed-in-ops"),
        });
        if (std.mem.indexOf(u8, code, ".op(.{")) |col| {
            ops_seen += 1;
            if (ops_seen > 1) try out.append(arena, .{
                .file = path,
                .line = n,
                .col = @intCast(col + 1),
                .rule = "one-op-per-file",
                .message = "a second op is declared in this file (rule one-op-per-file)",
                .fix = fixFor("one-op-per-file"),
            });
        }
    }
    return out.items;
}

/// Index of `tok` in `code` when not part of a longer identifier (`std.fsx` is not
/// `std.fs`).
fn findToken(code: []const u8, tok: []const u8) ?usize {
    var from: usize = 0;
    while (std.mem.indexOfPos(u8, code, from, tok)) |at| {
        const end = at + tok.len;
        const next_ok = end == code.len or !(std.ascii.isAlphanumeric(code[end]) or code[end] == '_');
        const prev_ok = at == 0 or !(std.ascii.isAlphanumeric(code[at - 1]) or code[at - 1] == '_' or code[at - 1] == '.');
        if (next_ok and prev_ok) return at;
        from = end;
    }
    return null;
}

/// Whether `path` is an op file: a `.zig` file with an `ops` directory component.
pub fn isOpFile(path: []const u8) bool {
    if (!std.mem.endsWith(u8, path, ".zig")) return false;
    var it = std.mem.splitAny(u8, path, "/\\");
    var prev: ?[]const u8 = null;
    while (it.next()) |part| {
        if (prev) |p| if (std.mem.eql(u8, p, "ops")) return true;
        prev = part;
    }
    return false;
}

/// One `bifrost test --json` line.
pub const TestEvent = union(enum) {
    fail: struct { @"test": []const u8, message: []const u8, file: ?[]const u8 = null, line: ?u32 = null },
    /// `cached` counts test binaries zig did not rerun because nothing changed; their
    /// tests are not in the counts (they passed last time).
    summary: struct { passed: u32, failed: u32, skipped: u32, total: u32, cached: u32 = 0, ok: bool },
};

/// Failures and the summary from `zig build test --summary all` output.
pub fn parseTestOutput(arena: std.mem.Allocator, out_text: []const u8, exited_ok: bool) ![]TestEvent {
    var events: std.ArrayList(TestEvent) = .empty;
    var lines = std.mem.splitScalar(u8, out_text, '\n');
    var current: ?usize = null;
    var summary: ?TestEvent = null;
    var tree_passed: u32 = 0;
    var tree_total: u32 = 0;
    var cached: u32 = 0;
    while (lines.next()) |raw| {
        const line = std.mem.trimEnd(u8, raw, "\r");
        const crashed = std.mem.indexOf(u8, line, "' terminated with signal ");
        if (std.mem.startsWith(u8, line, "error: '") and (std.mem.endsWith(u8, line, "' failed:") or crashed != null)) {
            const end = crashed orelse line.len - "' failed:".len;
            const name = line["error: '".len..end];
            try events.append(arena, .{ .fail = .{ .@"test" = name, .message = "" } });
            current = events.items.len - 1;
            continue;
        }
        if (current) |i| {
            const t = std.mem.trim(u8, line, " \t");
            if (line.len > 0 and (line[0] == ' ' or line[0] == '\t')) {
                var f = &events.items[i].fail;
                if (f.message.len == 0) {
                    // A crash reads "thread 5304 panic: ..."; the thread id is noise.
                    f.message = if (std.mem.startsWith(u8, t, "thread ")) if (std.mem.indexOf(u8, t, " panic: ")) |p| t[p + 1 ..] else t else t;
                } else if (f.file == null and std.mem.indexOf(u8, t, " in test.") != null) {
                    if (parseTraceLoc(t)) |loc| {
                        f.file = loc.file;
                        f.line = loc.line;
                    }
                }
                continue;
            }
            current = null;
        }
        if (std.mem.indexOf(u8, line, " tests passed")) |at| {
            summary = parseSummary(line, at, exited_ok);
        } else if (std.mem.indexOf(u8, line, "+- run test ")) |at| {
            const tail = line[at + "+- run test ".len ..];
            if (std.mem.startsWith(u8, tail, "cached")) {
                cached += 1;
            } else {
                tree_passed += countBefore(tail, " pass");
                tree_total += countBefore(tail, " total)");
            }
        }
    }
    var final = summary orelse TestEvent{ .summary = .{ .passed = tree_passed, .failed = 0, .skipped = 0, .total = tree_total, .ok = exited_ok } };
    final.summary.cached = cached;
    // Crashed tests are neither passed nor skipped; count them as failed.
    const accounted = final.summary.passed + final.summary.skipped;
    if (final.summary.total > accounted) final.summary.failed = @max(final.summary.failed, final.summary.total - accounted);
    try events.append(arena, final);
    return events.items;
}

fn parseTraceLoc(t: []const u8) ?struct { file: []const u8, line: u32 } {
    const sp = std.mem.indexOf(u8, t, ": 0x") orelse return null;
    const head = t[0..sp];
    const c2 = std.mem.lastIndexOfScalar(u8, head, ':') orelse return null;
    const c1 = std.mem.lastIndexOfScalar(u8, head[0..c2], ':') orelse return null;
    return .{ .file = head[0..c1], .line = std.fmt.parseInt(u32, head[c1 + 1 .. c2], 10) catch return null };
}

fn parseSummary(line: []const u8, at: usize, exited_ok: bool) TestEvent {
    // "...; 45/47 tests passed (1 skipped, 1 failed)"
    const slash = std.mem.lastIndexOfScalar(u8, line[0..at], '/') orelse return .{ .summary = .{ .passed = 0, .failed = 0, .skipped = 0, .total = 0, .ok = exited_ok } };
    var start = slash;
    while (start > 0 and std.ascii.isDigit(line[start - 1])) start -= 1;
    const passed = std.fmt.parseInt(u32, line[start..slash], 10) catch 0;
    const total = std.fmt.parseInt(u32, line[slash + 1 .. at], 10) catch 0;
    return .{ .summary = .{
        .passed = passed,
        .total = total,
        .failed = countBefore(line[at..], " failed"),
        .skipped = countBefore(line[at..], " skipped"),
        .ok = exited_ok,
    } };
}

fn countBefore(text: []const u8, word: []const u8) u32 {
    const at = std.mem.indexOf(u8, text, word) orelse return 0;
    var start = at;
    while (start > 0 and std.ascii.isDigit(text[start - 1])) start -= 1;
    return std.fmt.parseInt(u32, text[start..at], 10) catch 0;
}

const testing = std.testing;

test "compile errors: rule errors move to the author's declaration" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const stderr =
        \\install
        \\+- install invoicing
        \\   +- compile exe invoicing debug native 1 errors
        \\src/root.zig:50:17: error: bifrost: op "customer.create" declares effect .write but idempotency = .none (rule idempotency-required)
        \\                @compileError("bifrost: op \"" ++ spec.name ++ "\" declares effect ." ++ @tagName(e) ++
        \\                ^~~~~~~~~~~~~
        \\examples/invoicing/ops/customer_create.zig:6:21: note: called at comptime here
        \\pub const Op = bf.op(.{
        \\referenced by:
        \\examples/invoicing/ops/x.zig:3:9: error: use of undeclared identifier 'foo'
        \\src/root.zig:50:17: error: bifrost: op "customer.create" declares effect .write but idempotency = .none (rule idempotency-required)
        \\examples/invoicing/ops/customer_create.zig:6:21: note: called at comptime here
    ;
    const ds = try parseCompileErrors(arena_state.allocator(), stderr);
    try testing.expectEqual(@as(usize, 2), ds.len);
    try testing.expectEqualStrings("examples/invoicing/ops/customer_create.zig", ds[0].file);
    try testing.expectEqual(@as(u32, 6), ds[0].line);
    try testing.expectEqualStrings("idempotency-required", ds[0].rule);
    try testing.expect(std.mem.indexOf(u8, ds[0].fix, "key_required") != null);
    try testing.expectEqualStrings("compile", ds[1].rule);
    try testing.expectEqual(@as(u32, 3), ds[1].line);
}

test "lintOpFile: handler-io and one-op-per-file" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const src =
        \\const std = @import("std");
        \\// std.fs in a comment is fine
        \\pub const Op = bf.op(.{ .name = "a.b" });
        \\pub const Op2 = bf.op(.{ .name = "a.c" });
        \\fn h() void { _ = std.fs.cwd(); _ = std.fsx; }
        \\const n = @import("std").net;
        \\test { _ = std.testing; }
    ;
    const ds = try lintOpFile(arena_state.allocator(), "ops/a.zig", src);
    try testing.expectEqual(@as(usize, 3), ds.len);
    try testing.expectEqualStrings("handler-io", ds[2].rule);
    try testing.expectEqual(@as(u32, 6), ds[2].line);
    try testing.expectEqualStrings("one-op-per-file", ds[0].rule);
    try testing.expectEqual(@as(u32, 4), ds[0].line);
    try testing.expectEqualStrings("handler-io", ds[1].rule);
    try testing.expectEqual(@as(u32, 5), ds[1].line);
    try testing.expectEqual(@as(u32, 19), ds[1].col);
}

test "isOpFile" {
    try testing.expect(isOpFile("examples/invoicing/ops/invoice_create.zig"));
    try testing.expect(isOpFile("ops/a.zig"));
    try testing.expect(!isOpFile("src/ops.zig"));
    try testing.expect(!isOpFile("src/opsx/a.zig"));
}

test "parseTestOutput: failures with location and the summary" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const text =
        \\test
        \\error: 'ops.customer_search.test.deliberately fails' failed:
        \\       expected 1, found 2
        \\       /zig/lib/std/testing.zig:93:17: 0x1353fb1 in expectEqualInner__func_1608 (std.zig)
        \\                       return error.TestExpectedEqual;
        \\       /w/examples/invoicing/ops/customer_search.zig:28:5: 0x1354041 in test.deliberately fails (main.zig)
        \\failed command: ./.zig-cache/o/46d/test --listen=-
        \\
        \\Build Summary: 7/9 steps succeeded (1 failed); 45/47 tests passed (1 skipped, 1 failed)
    ;
    const evs = try parseTestOutput(arena_state.allocator(), text, false);
    try testing.expectEqual(@as(usize, 2), evs.len);
    const f = evs[0].fail;
    try testing.expectEqualStrings("ops.customer_search.test.deliberately fails", f.@"test");
    try testing.expectEqualStrings("expected 1, found 2", f.message);
    try testing.expectEqualStrings("/w/examples/invoicing/ops/customer_search.zig", f.file.?);
    try testing.expectEqual(@as(?u32, 28), f.line);
    const s = evs[1].summary;
    try testing.expectEqual(@as(u32, 45), s.passed);
    try testing.expectEqual(@as(u32, 47), s.total);
    try testing.expectEqual(@as(u32, 1), s.failed);
    try testing.expectEqual(@as(u32, 1), s.skipped);
    try testing.expect(!s.ok);
}

test "parseTestOutput: a crashed test" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const text =
        \\error: 'root.test.sim: expires' terminated with signal ABRT with stderr:
        \\       thread 5304 panic: attempt to use null value
        \\       /w/src/root.zig:955:60: 0x1337220 in test.sim: expires (root.zig)
        \\+- run test 25 pass, 2 crash (27 total)
    ;
    const evs = try parseTestOutput(arena_state.allocator(), text, false);
    try testing.expectEqualStrings("root.test.sim: expires", evs[0].fail.@"test");
    try testing.expectEqualStrings("panic: attempt to use null value", evs[0].fail.message);
    try testing.expectEqual(@as(?u32, 955), evs[0].fail.line);
    try testing.expectEqual(@as(u32, 2), evs[1].summary.failed);
    try testing.expectEqual(@as(u32, 27), evs[1].summary.total);
}

test "parseTestOutput: all-pass tree with cached binaries" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const text =
        \\Build Summary: 11/11 steps succeeded
        \\test success
        \\+- run test 5 pass (5 total) 7ms MaxRSS:4M
        \\|  +- compile test debug native success 506ms MaxRSS:137M
        \\+- run test cached
        \\+- run test 40 pass (41 total) 1s MaxRSS:9M
    ;
    const evs = try parseTestOutput(arena_state.allocator(), text, true);
    const s = evs[0].summary;
    try testing.expectEqual(@as(u32, 45), s.passed);
    try testing.expectEqual(@as(u32, 46), s.total);
    try testing.expectEqual(@as(u32, 1), s.cached);
    try testing.expect(s.ok);
}

test "lintOpFile: feed-in-ops" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const src =
        \\const feed = @import("../feeds/ibkr.zig");
        \\const m = @import("../model.zig");
        \\fn run(t: *bf.Task) void { _ = t; }
    ;
    const ds = try lintOpFile(arena_state.allocator(), "ops/a.zig", src);
    try testing.expectEqual(@as(usize, 2), ds.len);
    try testing.expectEqualStrings("feed-in-ops", ds[0].rule);
    try testing.expectEqual(@as(u32, 1), ds[0].line);
    try testing.expectEqual(@as(u32, 3), ds[1].line);
}
