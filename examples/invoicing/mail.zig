//! The outside service `mail.send` (agent-contract reference-app/invoicing.md, `invoice.send`).
//! The reference app's mail service is a fake: it accepts every message and answers a
//! `msg_` id derived from the call's retry-stable key, and never sends anything.
//! Implementations live outside `ops/` (rule handler-io); ops only see `Service`.

const std = @import("std");
const bf = @import("bifrost");

pub const Request = struct { to: []const u8, subject: []const u8, body: []const u8 };
pub const Response = struct { message_id: []const u8 };

pub const Service = bf.external(.{
    .name = "mail.send",
    .doc = "Send one email; answers the message id.",
    .Request = Request,
    .Response = Response,
    .planned = struct {
        fn f(_: Request) Response {
            return .{ .message_id = "msg_planned" };
        }
    }.f,
});

/// The fake: `msg_` plus 16 hex digits of a hash of `key`, so a retried call gets the
/// same id, as a real mail API keyed by idempotency key would answer.
pub fn fake(_: std.Io, arena: std.mem.Allocator, key: []const u8, _: Request) anyerror!Response {
    return .{ .message_id = try std.fmt.allocPrint(arena, "msg_{x:0>16}", .{std.hash.Wyhash.hash(0, key)}) };
}

/// The fake for `bf.testing.Harness.stub`, which passes no key.
pub fn stub(req: Request) anyerror!Response {
    _ = req;
    return .{ .message_id = "msg_stub" };
}
