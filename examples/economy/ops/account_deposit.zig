//! account.deposit

const bf = @import("bifrost");
const m = @import("../model.zig");

pub const Op = bf.op(.{
    .name = "account.deposit",
    .doc = "Create money in a player's wallet. With `account.withdraw`, the only way the supply changes. Operator only.",
    .effects = &.{.write},
    .idempotency = .key_required,
    .auth = .required,
    .Input = struct { account_id: []const u8, amount_cents: i64, memo: ?[]const u8 = null },
    .Output = struct { account: m.WalletOut, entries: []const m.Entry },
    .Errors = error{ Forbidden, UnknownAccount, InvalidAmount, InsufficientFunds, BalanceCap },
    .http = .{ .method = .POST, .path = "/api/v1/economy/admin/accounts/{account_id}/deposit", .idempotency = .optional, .errors = .{ .Forbidden = 403, .UnknownAccount = 404, .InvalidAmount = 400 } },
});

pub fn handle(ctx: *bf.Ctx, in: Op.Input) Op.Result {
    try m.onlyOperator(ctx);
    if (!m.isAmount(in.amount_cents)) return ctx.fail(error.InvalidAmount, "an amount is one cent or more");
    if (try ctx.read(m.Player, in.account_id) == null) return error.UnknownAccount;
    const entry = try m.mint(ctx, in.account_id, in.amount_cents, m.clean(in.memo, 140));
    try m.tell(ctx, "minted", .{ .account_id = in.account_id, .entry = entry });
    return .{ .account = m.walletOut(try m.wallet(ctx, in.account_id)), .entries = try ctx.arena.dupe(m.Entry, &.{entry}) };
}
