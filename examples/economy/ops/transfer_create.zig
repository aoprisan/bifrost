//! transfer.create

const bf = @import("bifrost");
const m = @import("../model.zig");

pub const Op = bf.op(.{
    .name = "transfer.create",
    .doc = "Pay another player. The sender or the operator.",
    .effects = &.{.write},
    .idempotency = .key_required,
    .auth = .required,
    .Input = struct { from_account_id: []const u8, to_account_id: []const u8, amount_cents: i64, memo: ?[]const u8 = null },
    .Output = struct { from: m.WalletOut, sent: m.Entry, received: m.Entry, to_account_id: []const u8 },
    .Errors = error{ Forbidden, UnknownTrader, UnknownAccount, InvalidAmount, SameAccount, InsufficientFunds, BalanceCap },
    .next = .{ .InsufficientFunds = .{ .op = "wallet.get", .why = "see what there is to spend" } },
    .paths = .{ .UnknownAccount = "/to_account_id", .InvalidAmount = "/amount_cents" },
    .http = .{ .method = .POST, .path = "/api/v1/economy/transfers", .status = 201, .idempotency = .optional, .errors = .{ .Forbidden = 403, .UnknownTrader = 404, .UnknownAccount = 404, .InvalidAmount = 400, .SameAccount = 400 } },
});

pub fn handle(ctx: *bf.Ctx, in: Op.Input) Op.Result {
    _ = try m.actFor(ctx, in.from_account_id, false);
    if (!m.isAmount(in.amount_cents)) return ctx.fail(error.InvalidAmount, "an amount is one cent or more");
    if (m.is(in.from_account_id, in.to_account_id)) return error.SameAccount;
    if (try ctx.read(m.Player, in.to_account_id) == null) return error.UnknownAccount;
    const memo = m.clean(in.memo, 140);
    const paid = try m.pay(ctx, .{ .from = in.from_account_id, .to = in.to_account_id, .cents = in.amount_cents, .out = .transfer_out, .in = .transfer_in, .memo = memo });
    try m.tell(ctx, "transferred", .{ .from_account_id = in.from_account_id, .to_account_id = in.to_account_id, .amount_cents = in.amount_cents, .tx_id = paid.tx_id, .memo = memo });
    return .{ .from = m.walletOut(try m.wallet(ctx, in.from_account_id)), .sent = paid.sent, .received = paid.received, .to_account_id = in.to_account_id };
}
