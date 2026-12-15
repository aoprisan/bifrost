//! bifrost_host: the shared host core used by bifrost (Zig) and galdr (Roc).
//!
//! Owns transport, the SQLite store, idempotency records, commit tokens and traces.
//! It knows nothing about how operations are declared; it routes `POST /op/{name}` to a
//! `Dispatch` table built by the caller. Must not import `bifrost`.

const std = @import("std");

pub const EffectKind = enum { insert, update, delete, external, money, irreversible };

/// One effect, as shown to a caller in a plan and stored in a trace.
pub const Effect = struct {
    kind: EffectKind,
    target: []const u8,
    summary: []const u8,
};

pub const ServeOptions = struct {
    address: []const u8 = "127.0.0.1",
    port: u16 = 8080,
    db_path: []const u8 = "app.sqlite",
    /// Set by the conformance suite; never in production.
    auto_approve: bool = false,
};

/// Placeholder for the SQLite-backed store (milestone M3).
pub const Store = struct {
    // TODO(M3): connection, prepared statements, idempotency and trace tables.
};

/// Placeholder transport entry point (milestone M1).
pub fn serve(io: std.Io, gpa: std.mem.Allocator, options: ServeOptions) !void {
    _ = io;
    _ = gpa;
    std.log.info("bifrost_host: would listen on {s}:{d}", .{ options.address, options.port });
    return error.NotImplemented;
}

/// snake_case code for a Zig error name, used in problem+json `code`.
pub fn errorCode(comptime name: []const u8) []const u8 {
    comptime {
        var out: []const u8 = "";
        for (name, 0..) |c, i| {
            if (std.ascii.isUpper(c)) {
                if (i > 0) out = out ++ "_";
                out = out ++ [_]u8{std.ascii.toLower(c)};
            } else {
                out = out ++ [_]u8{c};
            }
        }
        return out;
    }
}

test "errorCode" {
    try std.testing.expectEqualStrings("customer_not_found", comptime errorCode("CustomerNotFound"));
    try std.testing.expectEqualStrings("plan_stale", comptime errorCode("PlanStale"));
}
