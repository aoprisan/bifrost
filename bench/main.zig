//! The server `just bench` measures (docs/bench.md): reads, writes, and an op and a job
//! that call an outside service answering after `BENCH_OUTSIDE_MS` milliseconds.

const std = @import("std");
const bf = @import("bifrost");

const Item = struct {
    pub const indexes = .{.{.owner}};
    id: []const u8 = "",
    owner: []const u8,
    n: i64 = 0,
};

const SlowRequest = struct { id: []const u8 };
const SlowResponse = struct { ok: bool };
const Slow = bf.external(.{
    .name = "slow.call",
    .doc = "A slow outside service.",
    .Request = SlowRequest,
    .Response = SlowResponse,
    .planned = struct {
        fn f(_: SlowRequest) SlowResponse {
            return .{ .ok = true };
        }
    }.f,
});

var outside_ms: u32 = 1000;
var outside_down = false;

fn slow(io: std.Io, _: std.mem.Allocator, _: []const u8, _: Slow.Request) anyerror!Slow.Response {
    try io.sleep(.fromMilliseconds(outside_ms), .awake);
    if (outside_down) return error.Down;
    return .{ .ok = true };
}

const Add = bf.op(.{
    .name = "item.add",
    .doc = "Add an item.",
    .effects = &.{.write},
    .idempotency = .key_required,
    .Input = struct { owner: []const u8 },
    .Output = struct { id: []const u8 },
    .Errors = error{},
});
fn add(ctx: *bf.Ctx, in: Add.Input) Add.Result {
    return .{ .id = try ctx.insert(Item, .{ .owner = in.owner }) };
}

const Get = bf.op(.{
    .name = "item.get",
    .doc = "Read an item.",
    .effects = &.{.read},
    .Input = struct { id: []const u8 },
    .Output = struct { n: i64 },
    .Errors = error{ItemNotFound},
});
fn get(ctx: *bf.Ctx, in: Get.Input) Get.Result {
    return .{ .n = ((try ctx.read(Item, in.id)) orelse return error.ItemNotFound).n };
}

fn Ship(comptime name: []const u8, comptime job: bool, comptime gated: bool) type {
    return struct {
        const Op = bf.op(.{
            .name = name,
            .doc = "Call the outside service, then count it on the item.",
            .effects = if (gated) &.{ .write, .external, .irreversible } else &.{ .write, .external },
            .idempotency = .key_required,
            .job = job,
            .Input = struct { id: []const u8 },
            .Output = struct { n: i64 },
            .Errors = error{ItemNotFound},
        });
        fn handle(ctx: *bf.Ctx, in: Op.Input) Op.Result {
            var item = (try ctx.read(Item, in.id)) orelse return error.ItemNotFound;
            _ = try ctx.external(Slow, .{ .id = in.id });
            item.n += 1;
            ctx.update(Item, in.id, item) catch return error.ItemNotFound;
            return .{ .n = item.n };
        }
    };
}
const ShipNow = Ship("item.ship", false, false);
const ShipJob = Ship("item.ship_job", true, false);
/// Waits for `bench approvals approve ID`.
const ShipGated = Ship("item.ship_gated", false, true);

pub fn main(init: std.process.Init) !void {
    if (init.environ_map.get("BENCH_OUTSIDE_MS")) |v| outside_ms = try std.fmt.parseInt(u32, v, 10);
    outside_down = init.environ_map.get("BENCH_OUTSIDE_DOWN") != null;
    const quiet = init.environ_map.get("BENCH_TRACE_WRITES") != null;
    return bf.run(init, .{ .{ Add, add }, .{ Get, get }, .{ ShipNow.Op, ShipNow.handle }, .{ ShipJob.Op, ShipJob.handle }, .{ ShipGated.Op, ShipGated.handle } }, .{
        .port = 8099,
        .db_path = "bench.sqlite",
        .externals = bf.externals(.{.{ Slow, slow }}),
        .durable_writes = init.environ_map.get("BENCH_NOT_DURABLE") == null,
        .trace = if (quiet) .writes else .all,
        .metrics = if (init.environ_map.get("BENCH_METRICS") != null) .{} else null,
    });
}
