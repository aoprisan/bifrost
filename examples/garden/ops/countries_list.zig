//! countries.list

const std = @import("std");
const bf = @import("bifrost");
const m = @import("../model.zig");

pub const Country = struct { country: []const u8, gardeners: i64, swaps: i64, active: i64 };

pub const Op = bf.op(.{
    .name = "countries.list",
    .doc = "Every country someone plays in, for the globe's pins: its gardeners, those seen in the last 30 days, and its open swaps.",
    .effects = &.{.read},
    .Input = struct {},
    .Output = struct { countries: []const Country },
    .Errors = error{},
    .http = .{ .method = .GET, .path = "/v1/countries" },
});

pub fn handle(ctx: *bf.Ctx, _: Op.Input) Op.Result {
    const since = (m.nowMs(ctx) - m.active_ms) * std.time.ns_per_ms;
    var by: std.StringArrayHashMapUnmanaged(Country) = .empty;
    for (try ctx.list(m.Gardener, 1_000_000)) |g| {
        const c = g.country orelse continue;
        const e = try by.getOrPut(ctx.arena, c);
        if (!e.found_existing) e.value_ptr.* = .{ .country = c, .gardeners = 0, .swaps = 0, .active = 0 };
        e.value_ptr.gardeners += 1;
        if (try ctx.lastSeen(g.id)) |seen| if (seen >= since) {
            e.value_ptr.active += 1;
        };
    }
    for (try ctx.find(m.Swap, "state", "open", 1_000_000)) |w| if (by.getPtr(w.country)) |e| {
        e.swaps += 1;
    };
    const out = by.values();
    std.mem.sort(Country, out, {}, struct {
        fn lt(_: void, a: Country, b: Country) bool {
            return std.mem.order(u8, a.country, b.country) == .lt;
        }
    }.lt);
    return .{ .countries = out };
}
