//! The garden server's routes end to end on the Harness, as the game calls them:
//! no Idempotency-Key, bearer tokens, `{"error": ...}` on failure.

const std = @import("std");
const bf = @import("bifrost");
const ops = @import("ops.zig");
const services = @import("services.zig");

const H = bf.testing.Harness(ops.all);

fn harness() !H {
    var h = try H.init(std.testing.allocator);
    try h.stub(services.GeoIp, services.geoStub);
    try h.stub(services.PlantNet, services.plantStub);
    return h;
}

fn tokenOf(r: bf.testing.RestReply) ![]const u8 {
    return (try r.json()).?.object.get("token").?.string;
}

test "gardeners: register, me, update; the country from the address, set once" {
    var h = try harness();
    defer h.deinit();
    h.caller = "203.0.113.7";
    const reg = try h.request(.POST, "/v1/gardeners", .{ .body = "{\"id\":\"gd-a\",\"name\":\"  Ana \",\"home\":\"london\",\"country\":\"GB\"}" });
    try std.testing.expectEqual(@as(u16, 200), reg.status);
    const t = try tokenOf(reg);
    try std.testing.expect(std.mem.indexOf(u8, reg.body, "\"name\":\"Ana\",\"home\":\"london\",\"country\":\"RO\"") != null);

    const dup = try h.request(.POST, "/v1/gardeners", .{ .body = "{\"id\":\"gd-a\",\"name\":\"Bo\"}" });
    try std.testing.expectEqual(@as(u16, 409), dup.status);
    try std.testing.expectEqualStrings("that gardener is already on the server", (try dup.json()).?.object.get("error").?.string);
    try std.testing.expectEqual(@as(u16, 400), (try h.request(.POST, "/v1/gardeners", .{ .body = "{\"id\":\"demo-x\",\"name\":\"Bo\"}" })).status);

    const no = try h.request(.GET, "/v1/me", .{});
    try std.testing.expectEqual(@as(u16, 401), no.status);
    try std.testing.expect((try no.json()).?.object.get("error") != null);
    try std.testing.expectEqual(@as(u16, 401), (try h.request(.GET, "/v1/me", .{ .token = "nope" })).status);

    const me = try h.request(.GET, "/v1/me", .{ .token = t });
    try std.testing.expectEqualStrings("{\"id\":\"gd-a\",\"name\":\"Ana\",\"home\":\"london\",\"country\":\"RO\",\"charm\":0}", me.body);
    const up = try h.request(.PATCH, "/v1/me", .{ .token = t, .body = "{\"name\":\"Ana B\",\"charm\":42}" });
    try std.testing.expectEqualStrings("{\"id\":\"gd-a\",\"name\":\"Ana B\",\"home\":\"london\",\"country\":\"RO\",\"charm\":42}", up.body);
    const cleared = try h.request(.PATCH, "/v1/me", .{ .token = t, .body = "{\"home\":null}" });
    try std.testing.expect(std.mem.indexOf(u8, cleared.body, "\"home\":null") != null);
}

test "market: post, list, buy once, withdraw; the inbox until acknowledged" {
    var h = try harness();
    defer h.deinit();
    const a = try tokenOf(try h.request(.POST, "/v1/gardeners", .{ .body = "{\"id\":\"gd-a\",\"name\":\"Ana\"}" }));
    const b = try tokenOf(try h.request(.POST, "/v1/gardeners", .{ .body = "{\"id\":\"gd-b\",\"name\":\"Bo\"}" }));
    const c = try tokenOf(try h.request(.POST, "/v1/gardeners", .{ .body = "{\"id\":\"gd-c\",\"name\":\"Cy\"}" }));

    try std.testing.expectEqual(@as(u16, 400), (try h.request(.POST, "/v1/offers", .{ .token = a, .body = "{\"seed\":\"Basil\",\"count\":1,\"price\":1}" })).status);
    try std.testing.expectEqual(@as(u16, 400), (try h.request(.POST, "/v1/offers", .{ .token = a, .body = "{\"seed\":\"basil\",\"count\":99,\"price\":1}" })).status);
    const post = try h.request(.POST, "/v1/offers", .{ .token = a, .body = "{\"seed\":\"basil~3\",\"count\":5,\"price\":40}" });
    try std.testing.expectEqual(@as(u16, 200), post.status);
    const offer = (try post.json()).?.object;
    const id = offer.get("id").?.string;
    try std.testing.expectEqualStrings("Ana", offer.get("sellerName").?.string);
    try std.testing.expectEqualStrings("open", offer.get("state").?.string);
    _ = try h.request(.POST, "/v1/offers", .{ .token = a, .body = "{\"seed\":\"mint\",\"count\":1,\"price\":0}" });

    const market = try h.request(.GET, "/v1/market?seed=basil~3", .{});
    try std.testing.expectEqual(@as(usize, 1), (try market.json()).?.object.get("offers").?.array.items.len);
    try std.testing.expectEqual(@as(usize, 2), (try (try h.request(.GET, "/v1/market", .{})).json()).?.object.get("offers").?.array.items.len);

    const path = try std.fmt.allocPrint(h.arena(), "/v1/offers/{s}/buy", .{id});
    try std.testing.expectEqual(@as(u16, 409), (try h.request(.POST, path, .{ .token = a })).status);
    const bought = try h.request(.POST, path, .{ .token = b });
    try std.testing.expectEqual(@as(u16, 200), bought.status);
    try std.testing.expectEqualStrings("Bo", (try bought.json()).?.object.get("buyerName").?.string);
    const late = try h.request(.POST, path, .{ .token = c });
    try std.testing.expectEqual(@as(u16, 409), late.status);
    try std.testing.expectEqualStrings("someone got there first", (try late.json()).?.object.get("error").?.string);
    try std.testing.expectEqual(@as(u16, 404), (try h.request(.POST, "/v1/offers/off_nope/buy", .{ .token = c })).status);

    const sold_inbox = (try (try h.request(.GET, "/v1/inbox", .{ .token = a })).json()).?.object;
    try std.testing.expectEqual(@as(usize, 1), sold_inbox.get("sales").?.array.items.len);
    try std.testing.expectEqual(@as(usize, 1), (try (try h.request(.GET, "/v1/inbox", .{ .token = b })).json()).?.object.get("purchases").?.array.items.len);
    const ack_body = try std.fmt.allocPrint(h.arena(), "{{\"ids\":[\"{s}\"]}}", .{id});
    try std.testing.expectEqualStrings("{\"acked\":1}", (try h.request(.POST, "/v1/inbox/ack", .{ .token = a, .body = ack_body })).body);
    try std.testing.expectEqualStrings("{\"acked\":0}", (try h.request(.POST, "/v1/inbox/ack", .{ .token = a, .body = ack_body })).body);
    try std.testing.expectEqual(@as(usize, 0), (try (try h.request(.GET, "/v1/inbox", .{ .token = a })).json()).?.object.get("sales").?.array.items.len);

    const del = try std.fmt.allocPrint(h.arena(), "/v1/offers/{s}", .{id});
    try std.testing.expectEqualStrings("someone has already bought it", (try (try h.request(.DELETE, del, .{ .token = a })).json()).?.object.get("error").?.string);
}

test "offers expire after fourteen days and come back through the inbox" {
    var h = try harness();
    defer h.deinit();
    const a = try tokenOf(try h.request(.POST, "/v1/gardeners", .{ .body = "{\"id\":\"gd-a\",\"name\":\"Ana\"}" }));
    _ = try h.request(.POST, "/v1/offers", .{ .token = a, .body = "{\"seed\":\"basil\",\"count\":1,\"price\":1}" });
    h.advance(15 * std.time.ns_per_day);
    try std.testing.expectEqual(@as(usize, 0), (try (try h.request(.GET, "/v1/market", .{})).json()).?.object.get("offers").?.array.items.len);
    try std.testing.expectEqual(@as(usize, 1), (try (try h.request(.GET, "/v1/inbox", .{ .token = a })).json()).?.object.get("expired").?.array.items.len);
}

test "gardens on show: PUT the whole document, GET it back; identify a photograph" {
    var h = try harness();
    defer h.deinit();
    const a = try tokenOf(try h.request(.POST, "/v1/gardeners", .{ .body = "{\"id\":\"gd-a\",\"name\":\"Ana\"}" }));
    try std.testing.expectEqual(@as(u16, 400), (try h.request(.PUT, "/v1/garden", .{ .token = a, .body = "[1]" })).status);
    try std.testing.expectEqualStrings("{\"ok\":true}", (try h.request(.PUT, "/v1/garden", .{ .token = a, .body = "{\"beds\":[{\"x\":1}],\"theme\":\"spring\"}" })).body);
    const visit = try h.request(.GET, "/v1/gardens/gd-a", .{});
    try std.testing.expect(std.mem.indexOf(u8, visit.body, "\"garden\":{\"beds\":[{\"x\":1}],\"theme\":\"spring\"}") != null);
    try std.testing.expectEqual(@as(u16, 404), (try h.request(.GET, "/v1/gardens/gd-z", .{})).status);

    const id = try h.request(.POST, "/v1/identify", .{ .token = a, .body = "\x89PNG\r\n\x1a\n" });
    try std.testing.expectEqual(@as(u16, 200), id.status);
    try std.testing.expect(std.mem.indexOf(u8, id.body, "Ocimum basilicum") != null);
    try std.testing.expectEqual(@as(u16, 401), (try h.request(.POST, "/v1/identify", .{ .body = "x" })).status);
}
