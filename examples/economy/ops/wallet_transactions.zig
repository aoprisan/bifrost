//! wallet.transactions

const bf = @import("bifrost");
const m = @import("../model.zig");

pub const Op = bf.op(.{
    .name = "wallet.transactions",
    .doc = "What moved in and out of a wallet, newest first. `tx_id` is the same on both sides of a payment. For whoever may see the wallet.",
    .effects = &.{.read},
    .auth = .required,
    .Input = struct {
        wallet_id: []const u8,
        limit: u32 = 100,
        cursor: ?[]const u8 = null,

        pub const constraints = .{ .limit = .{ .min = 1, .max = 500 } };
    },
    .Output = struct { wallet: m.WalletOut, entries: []const m.Entry, next_cursor: ?[]const u8 },
    .Errors = error{ Forbidden, UnknownWallet },
    .http = .{ .method = .GET, .path = "/api/v1/economy/wallets/{wallet_id}/transactions", .errors = .{ .Forbidden = 403, .UnknownWallet = 404 } },
});

pub fn handle(ctx: *bf.Ctx, in: Op.Input) Op.Result {
    if (!m.is(ctx.caller().?, in.wallet_id)) try m.onlyGame(ctx);
    const w = (try ctx.read(m.Wallet, in.wallet_id)) orelse return error.UnknownWallet;
    const page = try ctx.query(m.Entry, .{ .where = .{ .wallet = w.id }, .order_by = .n, .desc = true, .after = in.cursor, .limit = in.limit });
    return .{ .wallet = m.walletOut(w), .entries = page.items, .next_cursor = page.next };
}
