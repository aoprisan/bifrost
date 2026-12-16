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

fn field(r: bf.testing.RestReply, name: []const u8) !std.json.Value {
    return (try r.json()).?.object.get(name).?;
}

fn register(h: anytype, ip: []const u8, id: []const u8, name: []const u8) ![]const u8 {
    h.caller = ip;
    const body = try std.fmt.allocPrint(h.arena(), "{{\"id\":\"{s}\",\"name\":\"{s}\"}}", .{ id, name });
    return tokenOf(try h.request(.POST, "/v1/gardeners", .{ .body = body }));
}

test "swaps: put up, listed by country, taken once, reported both ways, acked; limits" {
    var h = try harness();
    defer h.deinit();
    const a = try register(&h, "203.0.113.7", "gd-a", "Ana"); // RO
    const b = try register(&h, "198.51.100.9", "gd-b", "Bo"); // GB

    const put = try h.request(.POST, "/v1/swaps", .{ .token = a, .body = "{\"seed\":\"basil~2\"}" });
    try std.testing.expectEqual(@as(u16, 200), put.status);
    const sid = (try field(put, "id")).string;
    try std.testing.expectEqualStrings("RO", (try field(put, "country")).string);
    const listed = try h.request(.GET, "/v1/swaps?country=ro", .{});
    try std.testing.expectEqual(@as(usize, 1), (try field(listed, "swaps")).array.items.len);
    try std.testing.expectEqual(@as(usize, 0), (try field(try h.request(.GET, "/v1/swaps?country=GB", .{}), "swaps")).array.items.len);
    try std.testing.expectEqual(@as(usize, 1), (try field(try h.request(.GET, "/v1/swaps/mine", .{ .token = a }), "swaps")).array.items.len);

    const take_path = try std.fmt.allocPrint(h.arena(), "/v1/swaps/{s}/take", .{sid});
    try std.testing.expectEqual(@as(u16, 409), (try h.request(.POST, take_path, .{ .token = a, .body = "{\"seed\":\"rose\"}" })).status);
    try std.testing.expectEqual(@as(u16, 400), (try h.request(.POST, take_path, .{ .token = b, .body = "{\"seed\":\"\"}" })).status);
    const took = try h.request(.POST, take_path, .{ .token = b, .body = "{\"seed\":\"rose\"}" });
    try std.testing.expectEqual(@as(u16, 200), took.status);
    try std.testing.expectEqualStrings("done", (try field(took, "state")).string);
    const again = try h.request(.POST, take_path, .{ .token = b, .body = "{\"seed\":\"rose\"}" });
    try std.testing.expectEqual(@as(u16, 409), again.status);
    try std.testing.expectEqualStrings("someone got there first", (try field(again, "error")).string);

    const inbox_a = try h.request(.GET, "/v1/inbox", .{ .token = a });
    try std.testing.expectEqual(@as(usize, 1), (try field(inbox_a, "swaps")).array.items.len);
    const inbox_b = try h.request(.GET, "/v1/inbox", .{ .token = b });
    try std.testing.expectEqual(@as(usize, 1), (try field(inbox_b, "taken")).array.items.len);
    const ack = try std.fmt.allocPrint(h.arena(), "{{\"ids\":[\"{s}\"]}}", .{sid});
    try std.testing.expectEqual(@as(u16, 200), (try h.request(.POST, "/v1/inbox/ack", .{ .token = a, .body = ack })).status);
    try std.testing.expectEqual(@as(usize, 0), (try field(try h.request(.GET, "/v1/inbox", .{ .token = a }), "swaps")).array.items.len);
    try std.testing.expectEqual(@as(usize, 1), (try field(try h.request(.GET, "/v1/inbox", .{ .token = b }), "taken")).array.items.len);

    // Three open at most; a cancelled one frees its place.
    var last: []const u8 = "";
    for (0..3) |_| last = (try field(try h.request(.POST, "/v1/swaps", .{ .token = a, .body = "{\"seed\":\"mint\"}" }), "id")).string;
    try std.testing.expectEqual(@as(u16, 409), (try h.request(.POST, "/v1/swaps", .{ .token = a, .body = "{\"seed\":\"mint\"}" })).status);
    const del = try std.fmt.allocPrint(h.arena(), "/v1/swaps/{s}", .{last});
    try std.testing.expectEqual(@as(u16, 404), (try h.request(.DELETE, del, .{ .token = b })).status);
    try std.testing.expectEqual(@as(u16, 200), (try h.request(.DELETE, del, .{ .token = a })).status);
    try std.testing.expectEqual(@as(u16, 200), (try h.request(.POST, "/v1/swaps", .{ .token = a, .body = "{\"seed\":\"mint\"}" })).status);

    // Wanting a country: a seed from elsewhere is refused.
    const picky = (try field(try h.request(.POST, "/v1/swaps", .{ .token = b, .body = "{\"seed\":\"rose\",\"want\":\"fr\"}" }), "id")).string;
    const picky_take = try std.fmt.allocPrint(h.arena(), "/v1/swaps/{s}/take", .{picky});
    try std.testing.expectEqual(@as(u16, 409), (try h.request(.POST, picky_take, .{ .token = a, .body = "{\"seed\":\"basil\"}" })).status);
    try std.testing.expectEqual(@as(u16, 200), (try h.request(.POST, picky_take, .{ .token = a, .body = "{\"seed\":\"basil\",\"seedCountry\":\"FR\"}" })).status);

    const countries = try field(try h.request(.GET, "/v1/countries", .{}), "countries");
    try std.testing.expectEqual(@as(usize, 2), countries.array.items.len);
    try std.testing.expectEqualStrings("GB", countries.array.items[0].object.get("country").?.string);
    try std.testing.expectEqual(@as(i64, 1), countries.array.items[0].object.get("active").?.integer);
    try std.testing.expectEqual(@as(i64, 3), countries.array.items[1].object.get("swaps").?.integer);
}

test "friends: a code each, accepted both ways, five at most; check-in gifts and bought presents reach the inbox" {
    var h = try harness();
    defer h.deinit();
    const a = try register(&h, "203.0.113.7", "gd-a", "Ana");
    const b = try register(&h, "198.51.100.9", "gd-b", "Bo");
    const mine = try h.request(.GET, "/v1/friends", .{ .token = a });
    const code = (try field(mine, "code")).string;
    try std.testing.expectEqual(@as(usize, 8), code.len);
    try std.testing.expectEqualStrings(code, (try field(try h.request(.GET, "/v1/friends", .{ .token = a }), "code")).string);

    const accept = try std.fmt.allocPrint(h.arena(), "{{\"code\":\"{s}\"}}", .{code});
    try std.testing.expectEqual(@as(u16, 409), (try h.request(.POST, "/v1/friends/accept", .{ .token = a, .body = accept })).status);
    try std.testing.expectEqual(@as(u16, 400), (try h.request(.POST, "/v1/friends/accept", .{ .token = b, .body = "{\"code\":\"NOPE2345\"}" })).status);
    const made = try h.request(.POST, "/v1/friends/accept", .{ .token = b, .body = accept });
    try std.testing.expectEqual(@as(u16, 200), made.status);
    try std.testing.expectEqualStrings("gd-a", (try field(made, "id")).string);
    try std.testing.expectEqual(@as(u16, 409), (try h.request(.POST, "/v1/friends/accept", .{ .token = b, .body = accept })).status);
    try std.testing.expectEqualStrings("gd-b", (try field(try h.request(.GET, "/v1/friends", .{ .token = a }), "friends")).array.items[0].object.get("id").?.string);

    // The first visit of a day leaves a gift at every friend's tree; a second, none.
    const first = try h.request(.POST, "/v1/checkin", .{ .token = a, .body = "{\"day\":\"2026-01-01\"}" });
    try std.testing.expectEqual(@as(i64, 1), (try field(first, "gifts")).integer);
    try std.testing.expectEqual(@as(i64, 0), (try field(try h.request(.POST, "/v1/checkin", .{ .token = a, .body = "{\"day\":\"2026-01-01\"}" }), "gifts")).integer);
    try std.testing.expectEqual(@as(i64, 0), (try field(try h.request(.POST, "/v1/checkin", .{ .token = a, .body = "{\"day\":\"2025-06-01\"}" }), "gifts")).integer);
    try std.testing.expectEqual(@as(u16, 400), (try h.request(.POST, "/v1/checkin", .{ .token = a, .body = "{\"day\":\"soon\"}" })).status);

    // A present bought for every friend.
    const basket = "{\"purchase\":\"p-1\",\"basket\":{\"id\":\"small\",\"name\":\"A little something\",\"petals\":50,\"boosts\":[{\"id\":\"sun\",\"count\":1}]}}";
    const sent = try h.request(.POST, "/v1/gifts", .{ .token = a, .body = basket });
    try std.testing.expectEqual(@as(u16, 200), sent.status);
    try std.testing.expectEqual(@as(i64, 1), (try field(sent, "sent")).integer);
    try std.testing.expectEqual(@as(u16, 400), (try h.request(.POST, "/v1/gifts", .{ .token = a, .body = "{\"purchase\":\"p-2\",\"basket\":{\"id\":\"x\",\"name\":\"x\"}}" })).status);

    const inbox = try h.request(.GET, "/v1/inbox", .{ .token = b });
    const gifts = (try field(inbox, "gifts")).array.items;
    const presents = (try field(inbox, "presents")).array.items;
    try std.testing.expectEqual(@as(usize, 1), gifts.len);
    try std.testing.expectEqualStrings("Ana", gifts[0].object.get("fromName").?.string);
    try std.testing.expectEqual(@as(usize, 1), presents.len);
    try std.testing.expectEqual(@as(i64, 50), presents[0].object.get("basket").?.object.get("petals").?.integer);
    const ack = try std.fmt.allocPrint(h.arena(), "{{\"ids\":[\"{s}\",\"{s}\"]}}", .{ gifts[0].object.get("id").?.string, presents[0].object.get("id").?.string });
    // Only the recipient can ack.
    _ = try h.request(.POST, "/v1/inbox/ack", .{ .token = a, .body = ack });
    try std.testing.expectEqual(@as(usize, 1), (try field(try h.request(.GET, "/v1/inbox", .{ .token = b }), "gifts")).array.items.len);
    _ = try h.request(.POST, "/v1/inbox/ack", .{ .token = b, .body = ack });
    const after = try h.request(.GET, "/v1/inbox", .{ .token = b });
    try std.testing.expectEqual(@as(usize, 0), (try field(after, "gifts")).array.items.len);
    try std.testing.expectEqual(@as(usize, 0), (try field(after, "presents")).array.items.len);

    try std.testing.expectEqual(@as(u16, 200), (try h.request(.DELETE, "/v1/friends/gd-a", .{ .token = b })).status);
    try std.testing.expectEqual(@as(usize, 0), (try field(try h.request(.GET, "/v1/friends", .{ .token = a }), "friends")).array.items.len);
    // The same purchase again answers what it did; a new one finds no friend.
    try std.testing.expectEqual(@as(i64, 1), (try field(try h.request(.POST, "/v1/gifts", .{ .token = a, .body = basket }), "sent")).integer);
    const other = try std.mem.replaceOwned(u8, h.arena(), basket, "p-1", "p-9");
    try std.testing.expectEqual(@as(u16, 409), (try h.request(.POST, "/v1/gifts", .{ .token = a, .body = other })).status);

    // Five friends at most.
    var tokens: [5][]const u8 = undefined;
    for (&tokens, 0..) |*t, i| t.* = try register(&h, "203.0.113.8", try std.fmt.allocPrint(h.arena(), "gd-f{d}", .{i}), "F");
    for (tokens) |t| try std.testing.expectEqual(@as(u16, 200), (try h.request(.POST, "/v1/friends/accept", .{ .token = t, .body = accept })).status);
    const full = try h.request(.POST, "/v1/friends/accept", .{ .token = b, .body = accept });
    try std.testing.expectEqual(@as(u16, 409), full.status);
}

test "demo gardens: loaded by an admin op, best in their country, visited, made again, taken away" {
    const admin = @import("admin.zig");
    var h = try bf.testing.Harness(ops.all ++ admin.all).init(std.testing.allocator);
    defer h.deinit();
    try h.stub(services.GeoIp, services.geoStub);
    const a = try register(&h, "203.0.113.7", "gd-a", "Ana");
    _ = try h.request(.PUT, "/v1/garden", .{ .token = a, .body = "{\"beds\":[]}" });

    const load = "{\"gardens\":[{\"id\":\"demo-kew\",\"name\":\"Kew\",\"country\":\"ro\",\"charm\":5000,\"picture\":{\"beds\":[1]}},{\"id\":\"demo-old\",\"name\":\"Old\",\"country\":\"RO\",\"charm\":1,\"picture\":{}}]}";
    const r1 = try h.callRaw("demo.load", load, .{ .key = "k1" });
    try std.testing.expectEqual(@as(i64, 0), r1.data().?.object.get("removed").?.integer);
    const best = (try field(try h.request(.GET, "/v1/best?country=RO", .{}), "gardens")).array.items;
    try std.testing.expectEqual(@as(usize, 3), best.len);
    try std.testing.expectEqualStrings("demo-kew", best[0].object.get("id").?.string);
    try std.testing.expect(std.mem.indexOf(u8, (try h.request(.GET, "/v1/gardens/demo-kew", .{})).body, "\"beds\":[1]") != null);

    const r2 = try h.callRaw("demo.load", "{\"gardens\":[{\"id\":\"demo-kew\",\"name\":\"Kew Gardens\",\"country\":\"RO\",\"charm\":6000,\"picture\":{}}]}", .{ .key = "k2" });
    try std.testing.expectEqual(@as(i64, 1), r2.data().?.object.get("removed").?.integer);
    try std.testing.expectEqual(@as(u16, 404), (try h.request(.GET, "/v1/gardens/demo-old", .{})).status);
    try std.testing.expectEqual(@as(usize, 2), (try field(try h.request(.GET, "/v1/best?country=RO", .{}), "gardens")).array.items.len);
    const bad = try h.callRaw("demo.load", "{\"gardens\":[{\"id\":\"kew\",\"name\":\"K\",\"country\":\"RO\",\"charm\":1,\"picture\":{}}]}", .{ .key = "k3" });
    try std.testing.expectEqual(@as(u16, 422), bad.status);
}
