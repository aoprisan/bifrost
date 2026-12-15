//! customer.search (provisional shape; see docs/DECISIONS.md).

const std = @import("std");
const bf = @import("bifrost");
const m = @import("../model.zig");

pub const Op = bf.op(.{
    .name = "customer.search",
    .doc = "Find customers whose name or VAT code contains the query (case-insensitive). Returns at most 20 matches.",
    .effects = &.{.read},
    .Input = struct { query: []const u8 },
    .Output = struct { customers: []const m.Customer },
    .Errors = error{},
});

pub fn handle(ctx: *bf.Ctx, in: Op.Input) Op.Result {
    const all = try ctx.list(m.Customer, 1000);
    var out: std.ArrayList(m.Customer) = .empty;
    for (all) |c| {
        if (out.items.len == 20) break;
        const hit = std.ascii.findIgnoreCase(c.name, in.query) != null or
            (if (c.vat_code) |v| std.ascii.findIgnoreCase(v, in.query) != null else false);
        if (hit) try out.append(ctx.arena, c);
    }
    return .{ .customers = out.items };
}
