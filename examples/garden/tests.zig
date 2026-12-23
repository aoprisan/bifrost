//! The shared garden over its HTTP routes, on the Harness.

const std = @import("std");
const bf = @import("bifrost");
const ops = @import("ops.zig");
const admin = @import("admin.zig");
const m = @import("model.zig");

const H = bf.testing.Harness(ops.all ++ admin.all);
const eq = std.testing.expectEqual;
const eqs = std.testing.expectEqualStrings;
const has = struct {
    fn f(text: []const u8, part: []const u8) !void {
        if (std.mem.indexOf(u8, text, part) == null) {
            std.debug.print("no {s} in {s}\n", .{ part, text });
            return error.TestExpectedText;
        }
    }
}.f;

const Someone = struct { token: []const u8, id: []const u8 };

fn openCode(h: *H, key: []const u8) ![]const u8 {
    const r = try h.call("garden.open", .{ .name = "Elm Street" }, .{ .key = key });
    return r.data().?.object.get("organiser_code").?.string;
}

fn join(h: *H, code: []const u8, name: []const u8) !Someone {
    const r = try h.request(.POST, "/api/join", .{ .body = try std.fmt.allocPrint(h.arena(), "{{\"code\":\"{s}\",\"name\":\"{s}\"}}", .{ code, name }) });
    try eq(@as(u16, 200), r.status);
    const o = (try r.json()).?.object;
    return .{ .token = o.get("token").?.string, .id = o.get("member").?.object.get("id").?.string };
}

fn invited(h: *H, by: Someone, name: []const u8) !Someone {
    const r = try h.request(.POST, "/api/invites", .{ .token = by.token, .body = "{}" });
    try eq(@as(u16, 201), r.status);
    return join(h, (try r.json()).?.object.get("code").?.string, name);
}

fn send(h: *H, who: Someone, method: bf.host.Request.Method, path: []const u8, body: []const u8, status: u16) ![]const u8 {
    const r = try h.request(method, path, .{ .token = who.token, .body = body });
    if (r.status != status) std.debug.print("{s} {s}: {d} {s}\n", .{ @tagName(method), path, r.status, r.body });
    try eq(status, r.status);
    return r.body;
}

fn at(h: *H, comptime path: []const u8, args: anytype) ![]const u8 {
    return std.fmt.allocPrint(h.arena(), path, args);
}

test "invitations: used once, run out, and the garden is closed to everyone else" {
    var h = try H.init(std.testing.allocator);
    defer h.deinit();
    const code = try openCode(&h, "o1");
    const ana = try join(&h, code, "Ana");
    try eq(@as(u16, 404), (try h.request(.POST, "/api/join", .{ .body = try at(&h, "{{\"code\":\"{s}\",\"name\":\"Eve\"}}", .{code}) })).status);
    for ([_][]const u8{ "/api/me", "/api/members", "/api/beds", "/api/seeds", "/api/notices" }) |path|
        try eq(@as(u16, 401), (try h.request(.GET, path, .{})).status);
    try eq(@as(u16, 200), (try h.request(.GET, "/api/health", .{})).status);
    try has(try send(&h, ana, .GET, "/api/me", "", 200), "\"garden\":\"Elm Street\"");

    const bo = try invited(&h, ana, "Bo");
    _ = try send(&h, bo, .POST, "/api/invites", "{}", 403);
    const late = try h.request(.POST, "/api/invites", .{ .token = ana.token, .body = "{}" });
    h.advance(15 * std.time.ns_per_day);
    try eq(@as(u16, 404), (try h.request(.POST, "/api/join", .{ .body = try at(&h, "{{\"code\":\"{s}\",\"name\":\"Cy\"}}", .{(try late.json()).?.object.get("code").?.string}) })).status);
}

test "a lost phone: the new code signs the same member in and the old token out" {
    var h = try H.init(std.testing.allocator);
    defer h.deinit();
    const ana = try join(&h, try openCode(&h, "o1"), "Ana");
    const bo = try invited(&h, ana, "Bo");
    const r = try send(&h, ana, .POST, "/api/invites", try at(&h, "{{\"member_id\":\"{s}\"}}", .{bo.id}), 201);
    _ = try send(&h, bo, .GET, "/api/me", "", 401);
    const code = (try std.json.parseFromSliceLeaky(std.json.Value, h.arena(), r, .{})).object.get("code").?.string;
    const back = try h.request(.POST, "/api/join", .{ .body = try at(&h, "{{\"code\":\"{s}\"}}", .{code}) });
    try eqs(bo.id, (try back.json()).?.object.get("member").?.object.get("id").?.string);
    try has(back.body, "\"name\":{\"untrusted\":\"Bo\"}");
}

test "beds: one holder, three at most, and only its holder or an organiser plants" {
    var h = try H.init(std.testing.allocator);
    defer h.deinit();
    const ana = try join(&h, try openCode(&h, "o1"), "Ana");
    const bo = try invited(&h, ana, "Bo");
    const cy = try invited(&h, ana, "Cy");
    _ = try send(&h, bo, .POST, "/api/beds", "{\"label\":\"A1\"}", 403);
    for ([_][]const u8{ "a1", "A2", "A3", "A4" }) |l| _ = try send(&h, ana, .POST, "/api/beds", try at(&h, "{{\"label\":\"{s}\"}}", .{l}), 201);
    _ = try send(&h, ana, .POST, "/api/beds", "{\"label\":\"A1\"}", 409);
    _ = try send(&h, ana, .POST, "/api/beds", "{\"label\":\"A5\",\"water_every_days\":0}", 400);

    try has(try send(&h, bo, .POST, "/api/beds/A1/claim", "", 200), "\"untrusted\":\"Bo\"");
    _ = try send(&h, cy, .POST, "/api/beds/A1/claim", "", 409);
    _ = try send(&h, bo, .POST, "/api/beds/A2/claim", "", 200);
    _ = try send(&h, bo, .POST, "/api/beds/A3/claim", "", 200);
    try has(try send(&h, bo, .POST, "/api/beds/A4/claim", "", 409), "3 beds is the most");
    _ = try send(&h, bo, .POST, "/api/beds/Z9/claim", "", 404);

    const rows = "{\"rows\":[[\"tomato\",\"\"],[\"basil\",\"\"]]}";
    try has(try send(&h, bo, .PUT, "/api/beds/A1/planting", rows, 200), rows);
    _ = try send(&h, cy, .PUT, "/api/beds/A1/planting", rows, 403);
    _ = try send(&h, ana, .PUT, "/api/beds/A1/planting", rows, 200);
    _ = try send(&h, bo, .PUT, "/api/beds/A1/planting", "{\"rows\":\"no\"}", 400);
    _ = try send(&h, cy, .POST, "/api/beds/A1/release", "", 403);
    _ = try send(&h, bo, .POST, "/api/beds/A1/release", "", 200);
    try has(try send(&h, cy, .POST, "/api/beds/A1/claim", "", 200), "tomato");
}

test "watering: dry after its days, watered once, and a retry is the same watering" {
    var h = try H.init(std.testing.allocator);
    defer h.deinit();
    const ana = try join(&h, try openCode(&h, "o1"), "Ana");
    const bo = try invited(&h, ana, "Bo");
    _ = try send(&h, ana, .POST, "/api/beds", "{\"label\":\"A1\",\"water_every_days\":2}", 201);
    h.advance(3 * std.time.ns_per_day);
    // Nobody waters a bed that nobody holds.
    try eqs("{\"beds\":[]}", try send(&h, ana, .GET, "/api/beds?dry=true", "", 200));
    try has(try send(&h, ana, .POST, "/api/beds/A1/claim", "", 200), "\"dry\":false");
    h.advance(2 * std.time.ns_per_day);
    try has(try send(&h, ana, .GET, "/api/beds?dry=true", "", 200), "\"dry\":true");

    const first = try h.request(.POST, "/api/beds/A1/water", .{ .token = bo.token, .key = "w1" });
    try has(first.body, "\"dry\":false");
    const again = try h.request(.POST, "/api/beds/A1/water", .{ .token = bo.token, .key = "w1" });
    try std.testing.expect(again.replayed);
    try eqs(first.body, again.body);
    h.advance(2 * std.time.ns_per_hour);
    try has(try send(&h, ana, .POST, "/api/beds/A1/water", "", 409), "Bo watered it 2 hours ago");
    h.advance(11 * std.time.ns_per_hour);
    _ = try send(&h, ana, .POST, "/api/beds/A1/water", "", 200);
}

test "seeds: no more than there are, and a spreadsheet goes in whole or not at all" {
    var h = try H.init(std.testing.allocator);
    defer h.deinit();
    const ana = try join(&h, try openCode(&h, "o1"), "Ana");
    const bo = try invited(&h, ana, "Bo");
    const given = try send(&h, bo, .POST, "/api/seeds", "{\"name\":\"Broad bean\",\"packets\":2,\"sow\":\"October\"}", 201);
    const id = (try std.json.parseFromSliceLeaky(std.json.Value, h.arena(), given, .{})).object.get("id").?.string;
    const take = try at(&h, "/api/seeds/{s}/take", .{id});
    try has(try send(&h, ana, .POST, take, "{\"packets\":3}", 409), "only 2 left");
    try eqs("{\"taken\":1,\"left\":1}", try send(&h, ana, .POST, take, "{}", 200));
    try eqs("{\"taken\":1,\"left\":0}", try send(&h, ana, .POST, take, "{}", 200));
    _ = try send(&h, ana, .POST, take, "{}", 404);

    try has(try send(&h, ana, .POST, "/api/seeds/import", "name,packets,sow\nBasil,3,April\nMint,none\n", 400), "line 3");
    try eqs("{\"seeds\":[]}", try send(&h, ana, .GET, "/api/seeds", "", 200));
    try eqs("{\"added\":2}", try send(&h, ana, .POST, "/api/seeds/import", "name,packets,sow\r\nBasil,3,April\r\nMint,1\r\n", 200));
    _ = try send(&h, bo, .POST, "/api/seeds/import", "Basil,3\n", 403);
}

test "notices: words are marked as someone's, and their writer or an organiser takes them down" {
    var h = try H.init(std.testing.allocator);
    defer h.deinit();
    const ana = try join(&h, try openCode(&h, "o1"), "Ana");
    const bo = try invited(&h, ana, "Bo");
    const cy = try invited(&h, ana, "Cy");
    for (0..m.max_notices_each) |i| _ = try send(&h, bo, .POST, "/api/notices", try at(&h, "{{\"text\":\"note {d}\"}}", .{i}), 201);
    _ = try send(&h, bo, .POST, "/api/notices", "{\"text\":\"one more\"}", 409);
    const board = try send(&h, cy, .GET, "/api/notices", "", 200);
    try has(board, "\"text\":{\"untrusted\":\"note 9\"}");
    const id = (try std.json.parseFromSliceLeaky(std.json.Value, h.arena(), board, .{})).object.get("notices").?.array.items[0].object.get("id").?.string;
    const path = try at(&h, "/api/notices/{s}", .{id});
    _ = try send(&h, cy, .DELETE, path, "", 403);
    _ = try send(&h, ana, .DELETE, path, "", 200);
    _ = try send(&h, bo, .DELETE, path, "", 404);
}

test "members: change what others see; leaving frees beds, and the last organiser stays" {
    var h = try H.init(std.testing.allocator);
    defer h.deinit();
    const ana = try join(&h, try openCode(&h, "o1"), "Ana");
    const bo = try invited(&h, ana, "Bo");
    const cy = try invited(&h, ana, "Cy");
    try has(try send(&h, bo, .PATCH, "/api/me", "{\"contact\":\"bo@example.org\"}", 200), "bo@example.org");
    try has(try send(&h, bo, .PATCH, "/api/me", "{\"name\":\"Bo B\"}", 200), "bo@example.org");
    try has(try send(&h, bo, .PATCH, "/api/me", "{\"contact\":null}", 200), "\"contact\":null");
    _ = try send(&h, ana, .POST, "/api/beds", "{\"label\":\"A1\"}", 201);
    _ = try send(&h, bo, .POST, "/api/beds/A1/claim", "", 200);
    _ = try send(&h, bo, .POST, "/api/beds/A1/water", "", 200);

    const bo_path = try at(&h, "/api/members/{s}", .{bo.id});
    _ = try send(&h, cy, .DELETE, bo_path, "", 403);
    // A code for a lost phone goes with the member it was made for.
    const again = try send(&h, ana, .POST, "/api/invites", try at(&h, "{{\"member_id\":\"{s}\"}}", .{bo.id}), 201);
    try eqs("{\"beds_freed\":[\"A1\"]}", try send(&h, ana, .DELETE, bo_path, "", 200));
    const code = (try std.json.parseFromSliceLeaky(std.json.Value, h.arena(), again, .{})).object.get("code").?.string;
    try eq(@as(u16, 404), (try h.request(.POST, "/api/join", .{ .body = try at(&h, "{{\"code\":\"{s}\"}}", .{code}) })).status);
    const beds = try send(&h, ana, .GET, "/api/beds", "", 200);
    try has(beds, "\"holder\":null");
    try has(beds, "\"name\":null");

    const ana_path = try at(&h, "/api/members/{s}", .{ana.id});
    _ = try send(&h, ana, .DELETE, ana_path, "", 409);
    // Locked out: the operator opens the garden again and gets an organiser's code.
    const dee = try join(&h, try openCode(&h, "o2"), "Dee");
    _ = try send(&h, ana, .DELETE, ana_path, "", 200);
    _ = try send(&h, ana, .GET, "/api/me", "", 401);
    _ = try send(&h, dee, .GET, "/api/me", "", 200);
}
