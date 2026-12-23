//! wallet.sweep

const bf = @import("bifrost");
const m = @import("../model.zig");

pub const Op = bf.op(.{
    .name = "wallet.sweep",
    .doc = "Bring what a good's issuer or the venue took in back to the treasury: all of it, or `amount_cents`. Operator only.",
    .effects = &.{.write},
    .idempotency = .key_required,
    .auth = .required,
    .Input = struct { wallet_id: []const u8, amount_cents: ?i64 = null },
    .Output = struct { wallet: m.WalletOut, swept_cents: i64, treasury_cents: i64 },
    .Errors = error{ Forbidden, UnknownWallet, NotTakings, InvalidAmount, InsufficientFunds, BalanceCap },
    .http = .{ .method = .POST, .path = "/api/v1/economy/admin/wallets/{wallet_id}/sweep", .idempotency = .optional, .errors = .{ .Forbidden = 403, .UnknownWallet = 404, .InvalidAmount = 400 } },
});

pub fn handle(ctx: *bf.Ctx, in: Op.Input) Op.Result {
    try m.onlyOperator(ctx);
    const w = (try ctx.read(m.Wallet, in.wallet_id)) orelse return error.UnknownWallet;
    if (w.kind != .issuer and w.kind != .venue) return ctx.fail(error.NotTakings, "only an issuer's or the venue's takings are swept");
    const cents = in.amount_cents orelse w.balance_cents;
    if (!m.isAmount(cents)) return ctx.fail(error.InvalidAmount, "there is nothing to sweep");
    _ = try m.pay(ctx, .{ .from = w.id, .to = m.treasury, .cents = cents, .out = .transfer, .in = .transfer, .memo = try m.print(ctx, "sweep: {s}", .{w.id}) });
    return .{ .wallet = m.walletOut(try m.wallet(ctx, w.id)), .swept_cents = cents, .treasury_cents = (try m.wallet(ctx, m.treasury)).balance_cents };
}
