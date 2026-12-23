//! Public in-memory files. The request path is never a filesystem path.
const std = @import("std");
const host = @import("root.zig");

/// Mount trusted assets below an absolute prefix such as "/ui", or "/" for the whole
/// address: ops and the server's own paths always come first.
/// Keep prefix, files and bytes alive for the server's lifetime.
pub const Site = struct {
    prefix: []const u8,
    files: []const File,
    /// Serve index.html for extensionless HTML navigations under this mount.
    spa: bool = false,

    /// A relative URL path and its bytes, typically from @embedFile.
    pub const File = struct {
        path: []const u8,
        body: []const u8,
        content_type: ?[]const u8 = null,
    };

    /// Resolve an unmatched GET. A miss retains the app's normal 404.
    pub fn lookup(site: Site, path: []const u8, accept: []const u8) ?host.Response {
        const at_root = std.mem.eql(u8, site.prefix, "/");
        const prefix = if (at_root) "" else site.prefix;
        if (!at_root and (prefix.len < 2 or prefix[0] != '/' or prefix[prefix.len - 1] == '/')) return null;
        for ([_][]const u8{ "/op", "/_agent", "/mcp", "/.well-known", "/openapi.json", "/llms.txt" }) |reserved| {
            if (under(if (at_root) path else prefix, reserved)) return null;
        }
        if (!under(path, prefix)) return null;
        const tail = path[prefix.len..];
        const key = if (tail.len <= 1) "index.html" else tail[1..];
        if (std.mem.indexOfAny(u8, key, "%\\") != null) return null;
        var parts = std.mem.splitScalar(u8, key, '/');
        while (parts.next()) |part| {
            if (part.len > 0 and part[0] == '.') return null;
        }
        var index: ?File = null;
        for (site.files) |file| {
            if (std.mem.eql(u8, file.path, key)) return response(file);
            if (std.mem.eql(u8, file.path, "index.html")) index = file;
        }
        if (!site.spa or std.mem.indexOfScalar(u8, key, '.') != null) return null;
        var types = std.mem.tokenizeScalar(u8, accept, ',');
        while (types.next()) |media| {
            if (std.ascii.eqlIgnoreCase(std.mem.trim(u8, media, " \t"), "text/html"))
                return response(index orelse return null);
        }
        return null;
    }

    fn under(path: []const u8, prefix: []const u8) bool {
        return std.mem.startsWith(u8, path, prefix) and (path.len == prefix.len or path[prefix.len] == '/');
    }

    fn response(file: File) host.Response {
        return .{
            .status = 200,
            .body = file.body,
            .content_type = file.content_type orelse mime(file.path),
            .headers = &.{
                .{ .name = "X-Content-Type-Options", .value = "nosniff" },
                .{ .name = "Vary", .value = "Accept" },
            },
        };
    }

    fn mime(path: []const u8) []const u8 {
        const types = std.StaticStringMap([]const u8).initComptime(.{
            .{ "html", "text/html; charset=utf-8" },
            .{ "css", "text/css; charset=utf-8" },
            .{ "js", "text/javascript; charset=utf-8" },
            .{ "mjs", "text/javascript; charset=utf-8" },
            .{ "json", "application/json" },
            .{ "svg", "image/svg+xml" },
            .{ "png", "image/png" },
            .{ "jpg", "image/jpeg" },
            .{ "jpeg", "image/jpeg" },
            .{ "webp", "image/webp" },
            .{ "woff2", "font/woff2" },
            .{ "wasm", "application/wasm" },
        });
        const dot = std.mem.lastIndexOfScalar(u8, path, '.') orelse return "application/octet-stream";
        return types.get(path[dot + 1 ..]) orelse "application/octet-stream";
    }
};

test "site isolates navigation fallback from API and file misses" {
    const site: Site = .{ .prefix = "/ui", .spa = true, .files = &.{
        .{ .path = "index.html", .body = "home" },
        .{ .path = "app.js", .body = "code" },
    } };
    for ([_][]const u8{ "/ui", "/ui/", "/ui/orders/42" }) |path|
        try std.testing.expectEqualStrings("home", site.lookup(path, "text/html,*/*").?.body);
    try std.testing.expectEqualStrings("text/javascript; charset=utf-8", site.lookup("/ui/app.js", "").?.content_type);
    for ([_][]const u8{ "/ui2", "/op/foo", "/ui/../foo", "/ui/%2e", "/ui/missing.js" }) |path|
        try std.testing.expect(site.lookup(path, "text/html") == null);
    try std.testing.expect(site.lookup("/ui/orders", "application/json") == null);
    var exact = site;
    exact.spa = false;
    try std.testing.expect(exact.lookup("/ui/orders", "text/html") == null);
    exact.prefix = "/_agent";
    try std.testing.expect(exact.lookup("/_agent", "") == null);
}

test "a site at the root leaves the server's own paths alone" {
    const site: Site = .{ .prefix = "/", .spa = true, .files = &.{
        .{ .path = "index.html", .body = "home" },
        .{ .path = "app.js", .body = "code" },
    } };
    for ([_][]const u8{ "/", "/orders/42" }) |path|
        try std.testing.expectEqualStrings("home", site.lookup(path, "text/html").?.body);
    try std.testing.expectEqualStrings("code", site.lookup("/app.js", "").?.body);
    for ([_][]const u8{ "/op/foo", "/_agent/nope", "/.well-known/x", "/missing.js", "/../app.js" }) |path|
        try std.testing.expect(site.lookup(path, "text/html") == null);
}
