//! The server `just crash` kills (tests/crash.py): an order is paid through one outside
//! service, then a receipt goes through another. The same handler runs as a call, as a
//! job, and after an approval. The services are the test's own (`CRASH_SERVICES`, a URL).

const std = @import("std");
const bf = @import("bifrost");

const Order = struct { cents: i64, times_paid: u32 = 0, charge: []const u8 = "" };

const Reply = struct { id: []const u8 };
const ChargeRequest = struct { order: []const u8, cents: i64 };
const ReceiptRequest = struct { order: []const u8, charge: []const u8 };

fn Service(comptime name: []const u8, comptime Request: type) type {
    return bf.external(.{
        .name = name,
        .doc = "A service that tests/crash.py serves.",
        .Request = Request,
        .Response = Reply,
        .planned = struct {
            fn f(_: Request) Reply {
                return .{ .id = "planned" };
            }
        }.f,
    });
}
const Charge = Service("pay.charge", ChargeRequest);
const Receipt = Service("mail.receipt", ReceiptRequest);

var services: []const u8 = "";

/// POST the request as JSON, with the key the service deduplicates by.
fn Post(comptime E: type) type {
    return struct {
        fn call(io: std.Io, arena: std.mem.Allocator, key: []const u8, request: E.Request) anyerror!Reply {
            var client: std.http.Client = .{ .io = io, .allocator = arena };
            defer client.deinit();
            var answer: std.Io.Writer.Allocating = .init(arena);
            const res = try client.fetch(.{
                .location = .{ .url = try std.fmt.allocPrint(arena, "{s}/{s}", .{ services, E.name }) },
                .method = .POST,
                .payload = try std.json.Stringify.valueAlloc(arena, request, .{}),
                .extra_headers = &.{.{ .name = "Idempotency-Key", .value = key }},
                .response_writer = &answer.writer,
            });
            if (res.status != .ok) return error.ServiceFailed;
            return std.json.parseFromSliceLeaky(Reply, arena, answer.written(), .{});
        }
    };
}

const Add = bf.op(.{
    .name = "order.add",
    .doc = "Add an unpaid order.",
    .effects = &.{.write},
    .idempotency = .key_required,
    .Input = struct { cents: i64 },
    .Output = struct { id: []const u8 },
    .Errors = error{},
});
fn add(ctx: *bf.Ctx, in: Add.Input) Add.Result {
    return .{ .id = try ctx.insert(Order, .{ .cents = in.cents }) };
}

const Get = bf.op(.{
    .name = "order.get",
    .doc = "Read an order.",
    .effects = &.{.read},
    .Input = struct { id: []const u8 },
    .Output = struct { times_paid: u32, charge: []const u8 },
    .Errors = error{OrderNotFound},
});
fn get(ctx: *bf.Ctx, in: Get.Input) Get.Result {
    const o = (try ctx.read(Order, in.id)) orelse return error.OrderNotFound;
    return .{ .times_paid = o.times_paid, .charge = o.charge };
}

fn Pay(comptime name: []const u8, comptime job: bool, comptime gated: bool) type {
    return struct {
        const Op = bf.op(.{
            .name = name,
            .doc = "Charge for an unpaid order and send a receipt.",
            .effects = if (gated) &.{ .write, .external, .irreversible } else &.{ .write, .external },
            .idempotency = .key_required,
            .job = job,
            .Input = struct { id: []const u8 },
            .Output = struct { charge: []const u8 },
            .Errors = error{ OrderNotFound, AlreadyPaid },
        });
        fn handle(ctx: *bf.Ctx, in: Op.Input) Op.Result {
            var o = (try ctx.read(Order, in.id)) orelse return error.OrderNotFound;
            if (o.times_paid > 0) return error.AlreadyPaid;
            const charge = try ctx.external(Charge, .{ .order = in.id, .cents = o.cents });
            _ = try ctx.external(Receipt, .{ .order = in.id, .charge = charge.id });
            o.times_paid += 1;
            o.charge = charge.id;
            ctx.update(Order, in.id, o) catch return error.OrderNotFound;
            return .{ .charge = charge.id };
        }
    };
}
const PayNow = Pay("order.pay", false, false);
const PayJob = Pay("order.pay_job", true, false);
const PayGated = Pay("order.pay_gated", false, true);
const PayGatedJob = Pay("order.pay_gated_job", true, true);

pub fn main(init: std.process.Init) !void {
    services = init.environ_map.get("CRASH_SERVICES") orelse "";
    const port = init.environ_map.get("CRASH_PORT") orelse "8098";
    return bf.run(init, .{
        .{ Add, add },
        .{ Get, get },
        .{ PayNow.Op, PayNow.handle },
        .{ PayJob.Op, PayJob.handle },
        .{ PayGated.Op, PayGated.handle },
        .{ PayGatedJob.Op, PayGatedJob.handle },
    }, .{
        .port = try std.fmt.parseInt(u16, port, 10),
        .db_path = "crash.sqlite",
        .externals = bf.externals(.{ .{ Charge, Post(Charge).call }, .{ Receipt, Post(Receipt).call } }),
    });
}
