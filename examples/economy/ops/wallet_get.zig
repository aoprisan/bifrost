//! wallet.get

const bf = @import("bifrost");
const m = @import("../model.zig");

pub const Op = bf.op(.{
    .name = "wallet.get",
    .doc = "What a wallet holds. A player sees their own; the game's server and the operator see any (`treasury`, `venue`, `issuer_ORE`, a budget's or a player's).",
    .effects = &.{.read},
    .auth = .required,
    .Input = struct { wallet_id: []const u8 },
    .Output = m.WalletOut,
    .Errors = error{ Forbidden, UnknownWallet },
    .http = .{ .method = .GET, .path = "/api/v1/economy/wallets/{wallet_id}", .errors = .{ .Forbidden = 403, .UnknownWallet = 404 } },
});

pub fn handle(ctx: *bf.Ctx, in: Op.Input) Op.Result {
    if (!m.is(ctx.caller().?, in.wallet_id)) try m.onlyGame(ctx);
    return m.walletOut((try ctx.read(m.Wallet, in.wallet_id)) orelse return error.UnknownWallet);
}
