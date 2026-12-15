//! Records and value types shared by the invoicing ops.

const bf = @import("bifrost");

pub const Currency = enum { EUR, RON, USD };
pub const Line = struct { description: []const u8, amount_cents: u64 };

pub const Customer = struct {
    pub const id_prefix = "cus";
    id: []const u8 = "",
    /// Free text typed by whoever created the customer: sent as {"untrusted": …}.
    name: bf.Untrusted([]const u8),
    vat_code: ?[]const u8 = null,
    currency: Currency = .EUR,
};

pub const Invoice = struct {
    pub const id_prefix = "inv";
    id: []const u8 = "",
    customer_id: []const u8,
    lines: []const Line,
    currency: Currency,
    total_cents: u64,
    status: enum { draft, issued } = .draft,
};
