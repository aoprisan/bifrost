//! A simulated `std.Io` for deterministic tests: a system with no files, no network
//! and no concurrency (`std.Io.failing`), plus a clock that moves only when told to and
//! entropy from a seeded PRNG. The same seed and the same calls give the same trace
//! ids, commit tokens, timestamps and expiries, bit for bit.
//!
//! Handlers cannot reach the outside world through it: every file or socket operation
//! fails. SQLite `:memory:` databases work because SQLite does its own (here: no) I/O.
//!
//! ```zig
//! var sim: host.Sim = .init(42);
//! const io = sim.io();
//! sim.advance(6 * std.time.ns_per_min); // e.g. to expire a plan
//! ```

const std = @import("std");
const Io = std.Io;

/// 2026-01-01T00:00:00Z, the simulated epoch.
pub const start_ns: i96 = 1_767_225_600 * std.time.ns_per_s;

pub const Sim = struct {
    now_ns: i96 = start_ns,
    prng: std.Random.DefaultPrng,

    pub fn init(seed: u64) Sim {
        return .{ .prng = .init(seed) };
    }

    /// The simulated `Io`. `s` must outlive it and stay at the same address.
    pub fn io(s: *Sim) Io {
        return .{ .userdata = s, .vtable = &vtable };
    }

    /// Move every clock forward by `ns`.
    pub fn advance(s: *Sim, ns: i96) void {
        s.now_ns += ns;
    }

    const vtable: Io.VTable = blk: {
        var v = Io.failing.vtable.*;
        v.checkCancel = checkCancel;
        v.now = now;
        v.sleep = sleep;
        v.random = random;
        v.randomSecure = randomSecure;
        break :blk v;
    };

    fn of(userdata: ?*anyopaque) *Sim {
        return @ptrCast(@alignCast(userdata.?));
    }

    fn now(userdata: ?*anyopaque, clock: Io.Clock) Io.Timestamp {
        _ = clock;
        return .{ .nanoseconds = of(userdata).now_ns };
    }

    /// Sleeping advances the clock instead of waiting.
    fn sleep(userdata: ?*anyopaque, timeout: Io.Timeout) Io.Cancelable!void {
        const s = of(userdata);
        switch (timeout) {
            .none => {},
            .duration => |d| s.now_ns += @max(0, d.raw.nanoseconds),
            .deadline => |d| s.now_ns = @max(s.now_ns, d.raw.nanoseconds),
        }
    }

    /// Nothing runs beside the test, so nothing cancels it.
    fn checkCancel(_: ?*anyopaque) Io.Cancelable!void {}

    fn random(userdata: ?*anyopaque, buffer: []u8) void {
        of(userdata).prng.random().bytes(buffer);
    }

    fn randomSecure(userdata: ?*anyopaque, buffer: []u8) Io.RandomSecureError!void {
        of(userdata).prng.random().bytes(buffer);
    }
};

const testing = std.testing;

test "same seed, same entropy; the clock moves only when told" {
    var a: Sim = .init(7);
    var b: Sim = .init(7);
    var x: [16]u8 = undefined;
    var y: [16]u8 = undefined;
    a.io().random(&x);
    b.io().random(&y);
    try testing.expectEqualSlices(u8, &x, &y);

    const io = a.io();
    const t0 = Io.Clock.real.now(io).nanoseconds;
    try testing.expectEqual(start_ns, t0);
    try testing.expectEqual(t0, Io.Clock.real.now(io).nanoseconds);
    a.advance(std.time.ns_per_s);
    try testing.expectEqual(t0 + std.time.ns_per_s, Io.Clock.real.now(io).nanoseconds);
    try io.sleep(.fromSeconds(2), .awake);
    try testing.expectEqual(t0 + 3 * std.time.ns_per_s, Io.Clock.real.now(io).nanoseconds);
}

test "no files or network" {
    var s: Sim = .init(1);
    try testing.expectError(error.FileNotFound, Io.Dir.cwd().readFileAlloc(s.io(), "build.zig", testing.allocator, .limited(1024)));
}

test "an uncontended mutex works" {
    var s: Sim = .init(1);
    var m: Io.Mutex = .init;
    m.lockUncancelable(s.io());
    m.unlock(s.io());
}
