//! The server of tests/access.py: ops with every kind of access (`.auth`, the approval
//! gate, a job, an outside service, the live channel, an operator's op), a site, CORS,
//! metrics behind a token and small request limits.

const std = @import("std");
const bf = @import("bifrost");

const User = struct { name: []const u8 };
const Note = struct { id: []const u8 = "", owner: []const u8, text: []const u8 };

const Empty = struct {};
const Id = struct { id: []const u8 };
const SendRequest = struct { note: []const u8 };

const Mail = bf.external(.{
    .name = "mail.send",
    .doc = "Pretends to send mail; tests/access.py counts the calls in the metrics.",
    .Request = SendRequest,
    .Response = Id,
    .planned = struct {
        fn f(_: SendRequest) Id {
            return .{ .id = "planned" };
        }
    }.f,
});
fn sendMail(_: std.Io, _: std.mem.Allocator, key: []const u8, _: Mail.Request) anyerror!Mail.Response {
    return .{ .id = key };
}

const Register = bf.op(.{
    .name = "user.register",
    .doc = "Make a user and issue their credential.",
    .effects = &.{ .write, .external },
    .idempotency = .key_required,
    .Input = struct { name: []const u8 },
    .Output = struct { token: []const u8 },
    .Errors = error{Taken},
    .http = .{ .method = .POST, .path = "/users", .idempotency = .optional },
});
fn register(ctx: *bf.Ctx, in: Register.Input) Register.Result {
    ctx.insertAs(User, in.name, .{ .name = in.name }) catch |err| return switch (err) {
        error.Conflict => error.Taken,
        else => |e| e,
    };
    return .{ .token = try ctx.issueCredential(in.name) };
}

const Logout = bf.op(.{
    .name = "user.logout",
    .doc = "Revoke the caller's credentials.",
    .effects = &.{ .write, .external },
    .idempotency = .key_required,
    .auth = .required,
    .Input = Empty,
    .Output = Empty,
    .Errors = error{},
});
fn logout(ctx: *bf.Ctx, _: Empty) Logout.Result {
    try ctx.revokeCredentials(ctx.caller().?);
    return .{};
}

const Put = bf.op(.{
    .name = "note.put",
    .doc = "Write a note of the caller's.",
    .effects = &.{.write},
    .idempotency = .key_required,
    .auth = .required,
    .Input = struct { text: []const u8 },
    .Output = Id,
    .Errors = error{},
    .http = .{ .method = .POST, .path = "/notes", .max_body = 8192 },
});
fn put(ctx: *bf.Ctx, in: Put.Input) Put.Result {
    const me = ctx.caller().?;
    try ctx.notify(me, .{ .type = "note" });
    return .{ .id = try ctx.insert(Note, .{ .owner = me, .text = in.text }) };
}

/// The caller's note `id`. Whose records a caller may use is the app's own rule: the
/// framework only says who calls.
fn mine(ctx: *bf.Ctx, id: []const u8) !?Note {
    const n = (try ctx.read(Note, id)) orelse return null;
    return if (std.mem.eql(u8, n.owner, ctx.caller().?)) n else null;
}

const Get = bf.op(.{
    .name = "note.get",
    .doc = "Read a note of the caller's.",
    .effects = &.{.read},
    .auth = .required,
    .Input = Id,
    .Output = Note,
    .Errors = error{NoteNotFound},
    .http = .{ .method = .GET, .path = "/notes/{id}" },
});
fn get(ctx: *bf.Ctx, in: Id) Get.Result {
    return (try mine(ctx, in.id)) orelse error.NoteNotFound;
}

const Hello = bf.op(.{
    .name = "note.hello",
    .doc = "Greet whoever calls.",
    .effects = &.{.read},
    .auth = .optional,
    .Input = Empty,
    .Output = struct { hello: ?[]const u8 },
    .Errors = error{},
});
fn hello(ctx: *bf.Ctx, _: Empty) Hello.Result {
    return .{ .hello = ctx.caller() };
}

const Purge = bf.op(.{
    .name = "note.purge",
    .doc = "Delete a note for good, once a human agrees.",
    .effects = &.{ .write, .irreversible },
    .idempotency = .key_required,
    .auth = .required,
    .Input = Id,
    .Output = Empty,
    .Errors = error{NoteNotFound},
});
fn purge(ctx: *bf.Ctx, in: Id) Purge.Result {
    _ = (try mine(ctx, in.id)) orelse return error.NoteNotFound;
    ctx.delete(Note, in.id) catch return error.NoteNotFound;
    return .{};
}

const Send = bf.op(.{
    .name = "note.send",
    .doc = "Mail a note.",
    .effects = &.{.external},
    .idempotency = .key_required,
    .auth = .required,
    .Input = Id,
    .Output = Id,
    .Errors = error{NoteNotFound},
});
fn send(ctx: *bf.Ctx, in: Id) Send.Result {
    _ = (try mine(ctx, in.id)) orelse return error.NoteNotFound;
    return .{ .id = (try ctx.external(Mail, .{ .note = in.id })).id };
}

const Report = bf.op(.{
    .name = "note.report",
    .doc = "Count the caller's notes, as a job.",
    .effects = &.{.read},
    .auth = .required,
    .job = true,
    .Input = Empty,
    .Output = struct { owner: []const u8, notes: usize },
    .Errors = error{},
});
fn report(ctx: *bf.Ctx, _: Empty) Report.Result {
    var n: usize = 0;
    for (try ctx.list(Note, 1000)) |x| {
        if (std.mem.eql(u8, x.owner, ctx.caller().?)) n += 1;
    }
    return .{ .owner = ctx.caller().?, .notes = n };
}

const Watch = bf.op(.{
    .name = "note.watch",
    .doc = "Say who the connection belongs to.",
    .effects = &.{.read},
    .auth = .required,
    .live = true,
    .Input = Empty,
    .Output = Empty,
    .Errors = error{},
});
fn watch(ctx: *bf.Ctx, _: Empty) Watch.Result {
    try ctx.reply(.{ .type = "you", .name = ctx.caller().? });
    return .{};
}

const Wipe = bf.op(.{
    .name = "note.wipe",
    .doc = "Delete every note (operators only).",
    .effects = &.{.write},
    .idempotency = .key_required,
    .Input = Empty,
    .Output = struct { notes: usize },
    .Errors = error{},
});
fn wipe(ctx: *bf.Ctx, _: Empty) Wipe.Result {
    const all = try ctx.list(Note, 1000);
    for (all) |n| ctx.delete(Note, n.id) catch {};
    return .{ .notes = all.len };
}

pub fn main(init: std.process.Init) !void {
    return bf.runWith(init, .{
        .{ Register, register }, .{ Logout, logout }, .{ Put, put },   .{ Get, get },
        .{ Hello, hello },       .{ Purge, purge },   .{ Send, send }, .{ Report, report },
        .{ Watch, watch },
    }, .{.{ Wipe, wipe }}, .{
        .port = try std.fmt.parseInt(u16, init.environ_map.get("ACCESS_PORT") orelse "8097", 10),
        .db_path = "access.sqlite",
        .externals = bf.externals(.{.{ Mail, sendMail }}),
        .live = .{ .path = "/live", .presence = false, .commands = &.{.{ .name = "watch", .op = "note.watch" }} },
        .cors = .{ .origins = &.{"https://app.example"} },
        .allowed_origins = &.{"https://agent.example"},
        .metrics = .{ .token = "metrics-token" },
        .max_body = 4096,
        .site = .{ .prefix = "/ui", .spa = true, .files = &.{
            .{ .path = "index.html", .body = "<p>home</p>" },
            .{ .path = "app.js", .body = "1" },
        } },
    });
}
