//! Records and value types shared by the invoicing ops
//! (agent-contract reference-app/invoicing.md).

const std = @import("std");
const bf = @import("bifrost");

pub const Currency = enum { EUR, RON, USD };

/// An invoice line as callers send it.
pub const Line = struct {
    description: []const u8,
    amount_cents: u64,
    pub const constraints = .{
        .description = .{ .min_len = 1, .max_len = 500 },
        .amount_cents = .{ .min = 1 },
    };
};

/// An invoice line as callers read it back: the description is caller-typed text.
pub const LineOut = struct {
    description: bf.Untrusted([]const u8),
    amount_cents: u64,
};

pub const Customer = struct {
    pub const id_prefix = "cus";
    id: []const u8 = "",
    /// Free text typed by whoever created the customer: sent as {"untrusted": …}.
    name: bf.Untrusted([]const u8),
    vat_code: ?[]const u8 = null,
    currency: Currency = .EUR,
};

pub const Status = enum { draft, issued };

pub const Invoice = struct {
    pub const id_prefix = "inv";
    pub const indexes = .{.{.customer_id}};
    id: []const u8 = "",
    customer_id: []const u8,
    lines: []const Line,
    currency: Currency,
    total_cents: u64,
    status: Status = .draft,
    number: ?[]const u8 = null,
};

/// One page of records of `T` that satisfy `keep`, walking ids after `cursor`.
/// `next_cursor` is the last id returned when at least one more match exists.
pub fn Page(comptime T: type) type {
    return struct { items: []const T, next_cursor: ?[]const u8 };
}

pub fn page(ctx: *bf.Ctx, comptime T: type, cursor: ?[]const u8, limit: usize, filter: anytype) !Page(T) {
    const batch = 200;
    var out: std.ArrayList(T) = .empty;
    var after = cursor;
    while (true) {
        const rows = try ctx.listAfter(T, after, batch);
        for (rows) |r| if (filter.keep(r)) {
            if (out.items.len == limit) return .{ .items = out.items, .next_cursor = out.items[limit - 1].id };
            try out.append(ctx.arena, r);
        };
        if (rows.len < batch) return .{ .items = out.items, .next_cursor = null };
        after = rows[rows.len - 1].id;
    }
}
