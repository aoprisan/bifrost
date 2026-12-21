//! Shared public mount for the Zig and Roc invoicing examples.
pub fn ledger(comptime host: type) host.Site {
    return .{
        .prefix = "/ui",
        .spa = true,
        .files = &.{
            .{ .path = "index.html", .body = @embedFile("index.html") },
            .{ .path = "app.js", .body = @embedFile("app.js") },
        },
    };
}
