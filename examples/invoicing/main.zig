//! Reference app from agent-contract/reference-app/invoicing.md.
//! Operations live one per file under ops/ and are registered in ops.zig.

const std = @import("std");
const bf = @import("bifrost");
const ops = @import("ops.zig");
const mail = @import("mail.zig");

pub const info: bf.host.Info = .{
    .name = "invoicing",
    .description = "Reference invoicing app for the agent contract: customers and draft invoices, amounts in integer cents.",
    .version = "0.7.0",
};

pub fn main(init: std.process.Init) !void {
    const auto_approve = if (init.environ_map.get("AGENT_CONTRACT_AUTO_APPROVE")) |v| std.mem.eql(u8, v, "1") else false;
    return bf.run(init, ops.all, .{
        .port = if (@import("example_options").ledger) 18127 else 8080,
        .site = if (@import("example_options").ledger) @import("web/site.zig").ledger(bf.host) else null,
        .auto_approve = auto_approve,
        // invoice.delete always waits for a human, so the suite can see a pending approval.
        .auto_approve_except = &.{"invoice.delete"},
        // invoice.export costs 10: three exports per caller per hour.
        .cost_budget = .{ .units = 30 },
        .externals = bf.externals(.{.{ mail.Service, mail.fake }}),
        .info = info,
    });
}

test {
    _ = ops;
    _ = mail;
}
