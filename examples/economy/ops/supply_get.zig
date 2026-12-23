//! supply.get

const bf = @import("bifrost");
const m = @import("../model.zig");

pub const Op = bf.op(.{
    .name = "supply.get",
    .doc = "How much money exists and who holds it. `balanced` says that the wallets hold exactly what was minted less what was burned.",
    .effects = &.{.read},
    .Input = struct {},
    .Output = SupplyOut,
    .Errors = error{},
    .http = .{ .method = .GET, .path = "/api/v1/economy/supply" },
});

pub const SupplyOut = struct {
    minted_cents: i64,
    burned_cents: i64,
    outstanding_cents: i64,
    circulating_cents: i64,
    balanced: bool,
    treasury_cents: i64 = 0,
    venue_cents: i64 = 0,
    issuer_cents: i64 = 0,
    player_cents: i64 = 0,
    budget_cents: i64 = 0,
    wallets: i64 = 0,
};

pub fn count(ctx: *bf.Ctx) bf.FrameworkError!SupplyOut {
    const world: m.World = (try ctx.read(m.World, m.the_world)) orelse .{ .minted_cents = 0 };
    const out_cents = world.minted_cents - world.burned_cents;
    var s: SupplyOut = .{ .minted_cents = world.minted_cents, .burned_cents = world.burned_cents, .outstanding_cents = out_cents, .circulating_cents = 0, .balanced = false };
    var after: ?[]const u8 = null;
    while (true) {
        const page = try ctx.listAfter(m.Wallet, after, 1000);
        for (page) |w| {
            s.circulating_cents += w.balance_cents;
            s.wallets += 1;
            switch (w.kind) {
                .treasury => s.treasury_cents += w.balance_cents,
                .venue => s.venue_cents += w.balance_cents,
                .issuer => s.issuer_cents += w.balance_cents,
                .player => s.player_cents += w.balance_cents,
                .budget => s.budget_cents += w.balance_cents,
            }
        }
        if (page.len < 1000) break;
        after = page[page.len - 1].id;
    }
    s.balanced = s.circulating_cents == s.outstanding_cents;
    return s;
}

pub fn handle(ctx: *bf.Ctx, _: Op.Input) Op.Result {
    return count(ctx);
}
