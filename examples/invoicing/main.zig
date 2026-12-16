//! Reference app from agent-contract/reference-app/invoicing.md.
//! Operations live one per file under ops/ and are registered in ops.zig.

const std = @import("std");
const bf = @import("bifrost");
const ops = @import("ops.zig");

pub const info: bf.host.Info = .{
    .name = "invoicing",
    .description = "Reference invoicing app for the agent contract: customers and draft invoices, amounts in integer cents.",
    .version = "0.2.0",
};

pub fn main(init: std.process.Init) !void {
    const auto_approve = if (init.environ_map.get("AGENT_CONTRACT_AUTO_APPROVE")) |v| std.mem.eql(u8, v, "1") else false;
    return bf.run(init, ops.all, .{ .auto_approve = auto_approve, .info = info });
}

test {
    _ = ops;
}
