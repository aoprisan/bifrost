//! bed.add

const bf = @import("bifrost");
const m = @import("../model.zig");

pub const Op = bf.op(.{
    .name = "bed.add",
    .doc = "Add a bed under the label painted on it (up to six letters, digits and dashes), with how many days it can go without water. Organisers only.",
    .effects = &.{.write},
    .idempotency = .key_required,
    .auth = .required,
    .Input = struct { label: []const u8, water_every_days: i64 = 2 },
    .Output = m.BedOut,
    .Errors = error{ NotOrganiser, Invalid, Exists, Full },
    .http = .{ .method = .POST, .path = "/api/beds", .status = 201, .idempotency = .optional, .errors = .{ .NotOrganiser = 403, .Invalid = 400, .Exists = 409, .Full = 409 } },
});

pub fn handle(ctx: *bf.Ctx, in: Op.Input) Op.Result {
    if (!(try m.me(ctx)).organiser) return ctx.fail(error.NotOrganiser, "only an organiser can do that");
    const id = (try m.label(ctx.arena, in.label)) orelse return ctx.fail(error.Invalid, "a label has up to six letters, digits and dashes, such as A3");
    if (in.water_every_days < 1 or in.water_every_days > 60) return ctx.fail(error.Invalid, "a bed needs water every 1 to 60 days");
    if ((try ctx.list(m.Bed, m.max_beds)).len == m.max_beds) return ctx.fail(error.Full, "the garden has as many beds as it can hold");
    const bed: m.Bed = .{ .id = id, .water_every_days = in.water_every_days, .since = m.nowMs(ctx) };
    ctx.insertAs(m.Bed, id, bed) catch |err| return switch (err) {
        error.Conflict => ctx.fail(error.Exists, "there is a bed with that label already"),
        else => |e| e,
    };
    try ctx.notify(null, .{ .type = "beds" });
    return m.bedOut(ctx, bed);
}
