//! notice.list

const bf = @import("bifrost");
const m = @import("../model.zig");

pub const NoticeOut = struct { id: []const u8, text: bf.Untrusted([]const u8), by: m.Person, at: i64 };

pub const Op = bf.op(.{
    .name = "notice.list",
    .doc = "The noticeboard, newest first.",
    .effects = &.{.read},
    .auth = .required,
    .Input = struct { cursor: ?[]const u8 = null },
    .Output = struct { notices: []const NoticeOut, next_cursor: ?[]const u8 },
    .Errors = error{},
    .http = .{ .method = .GET, .path = "/api/notices" },
});

pub fn handle(ctx: *bf.Ctx, in: Op.Input) Op.Result {
    const page = try ctx.query(m.Notice, .{ .order_by = .at, .desc = true, .after = in.cursor, .limit = 50 });
    const out = try ctx.arena.alloc(NoticeOut, page.items.len);
    for (page.items, out) |n, *o| o.* = .{ .id = n.id, .text = n.text, .by = try m.person(ctx, n.by), .at = n.at };
    return .{ .notices = out, .next_cursor = page.next };
}
