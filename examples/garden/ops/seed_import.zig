//! seed.import

const std = @import("std");
const bf = @import("bifrost");
const m = @import("../model.zig");

pub const Op = bf.op(.{
    .name = "seed.import",
    .doc = "Put a whole box of seeds on the shelf from a spreadsheet: lines of name,packets,sow (CSV without quotes; sow can be left out). All of it, or nothing when a line is wrong. Organisers only.",
    .effects = &.{.write},
    .idempotency = .key_required,
    .auth = .required,
    .Input = struct {
        /// The file, base64 (over HTTP: the raw body).
        csv: []const u8,
    },
    .Output = struct { added: usize },
    .Errors = error{ NotOrganiser, Invalid, Full },
    .http = .{ .method = .POST, .path = "/api/seeds/import", .body = .{ .raw = "csv" }, .max_body = 256 * 1024, .idempotency = .optional, .errors = .{ .NotOrganiser = 403, .Invalid = 400, .Full = 409 } },
});

pub fn handle(ctx: *bf.Ctx, in: Op.Input) Op.Result {
    if (!(try m.me(ctx)).organiser) return ctx.fail(error.NotOrganiser, "only an organiser can do that");
    const D = std.base64.standard.Decoder;
    const text = try ctx.arena.alloc(u8, D.calcSizeForSlice(in.csv) catch return ctx.fail(error.Invalid, "the file is not base64"));
    D.decode(text, in.csv) catch return ctx.fail(error.Invalid, "the file is not base64");
    const now = m.nowMs(ctx);
    var room = m.max_seeds - (try ctx.list(m.Seed, m.max_seeds)).len;
    var added: usize = 0;
    var line_no: usize = 0;
    var lines = std.mem.splitScalar(u8, text, '\n');
    while (lines.next()) |raw| {
        line_no += 1;
        const line = std.mem.trim(u8, raw, " \t\r");
        if (line.len == 0) continue;
        if (line_no == 1 and std.ascii.startsWithIgnoreCase(line, "name,")) continue;
        var cells = std.mem.splitScalar(u8, line, ',');
        const name = try m.clean(ctx.arena, cells.first(), 60);
        const packets = std.fmt.parseInt(i64, std.mem.trim(u8, cells.next() orelse "", " "), 10) catch 0;
        const sow = try m.clean(ctx.arena, cells.next() orelse "", 40);
        if (name == null or packets < 1 or packets > 100 or cells.next() != null)
            return ctx.fail(error.Invalid, try std.fmt.allocPrint(ctx.arena, "line {d} is not name,packets,sow with 1 to 100 packets", .{line_no}));
        if (room == 0) return ctx.fail(error.Full, "there is not enough room on the shelf");
        room -= 1;
        _ = try ctx.insert(m.Seed, .{
            .name = bf.untrusted(name.?),
            .sow = if (sow) |s| bf.untrusted(s) else null,
            .packets = packets,
            .given_by = ctx.caller().?,
            .added_at = now,
        });
        added += 1;
    }
    if (added > 0) try ctx.notify(null, .{ .type = "seeds" });
    return .{ .added = added };
}
