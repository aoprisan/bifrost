//! Group commit: calls that write at the same time share one disk sync.
//!
//! A write must be on the disk before its call is answered, and a sync is by far its
//! slowest part. Done by SQLite inside `COMMIT` it also holds the store lock, so a disk
//! that takes 5 ms serves 200 writes a second, however many callers there are. Instead a
//! call commits without a sync (`synchronous = NORMAL`: its frames are in the write-ahead
//! log, but perhaps only in the system's memory), lets go of the lock, and waits here
//! until the log is synced. One waiter does that for everybody who committed before it
//! began; those who commit meanwhile share the next one.
//!
//! Why syncing the log is enough: a commit is its frames in the log, and recovery keeps
//! the log up to the last whole commit. Frames that a checkpoint has moved into the
//! database are covered too, as SQLite syncs the log before it copies from it and the
//! database before it starts the log over (also with NORMAL).
//!
//! What a power loss can undo is therefore always the newest commits, and none that a
//! call was answered for. A call that only reads, or a live notice, can show a write in
//! the moment before it is safe (`ServeOptions.group_commit` turns this off).

const std = @import("std");

pub const Flusher = struct {
    /// The write-ahead log; null while group commit is off.
    log: ?std.Io.File = null,
    /// Commits without a sync so far. Raised with the store lock held.
    committed: std.atomic.Value(u64) = .init(0),
    mutex: std.Io.Mutex = .init,
    ended: std.Io.Condition = .init,
    /// Every commit up to this one is on the disk.
    synced: u64 = 0,
    syncing: bool = false,
    /// A sync failed. What the system had not written yet is lost to later syncs as well
    /// (they succeed without it), so no write counts as safe until the server starts again.
    failed: std.atomic.Value(bool) = .init(false),
    /// Syncs done, for tests and metrics.
    syncs: std.atomic.Value(u64) = .init(0),

    /// Open the log of the database at `path`, which must exist already.
    pub fn open(f: *Flusher, io: std.Io, arena: std.mem.Allocator, path: []const u8) !void {
        const name = try std.fmt.allocPrint(arena, "{s}-wal", .{path});
        f.* = .{ .log = try std.Io.Dir.cwd().openFile(io, name, .{ .mode = .read_write }) };
    }

    pub fn close(f: *Flusher, io: std.Io) void {
        if (f.log) |log| log.close(io);
        f.log = null;
    }

    /// Return once commit number `ticket` is on the disk. Call it without the store lock.
    pub fn wait(f: *Flusher, io: std.Io, ticket: u64) error{StoreFailed}!void {
        const log = f.log orelse return;
        f.mutex.lockUncancelable(io);
        defer f.mutex.unlock(io);
        while (f.synced < ticket) {
            if (f.failed.load(.acquire)) return error.StoreFailed;
            if (f.syncing) {
                f.ended.waitUncancelable(io, &f.mutex);
                continue;
            }
            f.syncing = true;
            f.mutex.unlock(io);
            const upto = f.committed.load(.acquire);
            // The answer of others depends on it, so a shutdown does not cut it short.
            const before = io.swapCancelProtection(.blocked);
            const result = log.sync(io);
            _ = io.swapCancelProtection(before);
            f.mutex.lockUncancelable(io);
            f.syncing = false;
            _ = f.syncs.fetchAdd(1, .monotonic);
            if (result) |_| {
                f.synced = upto;
            } else |err| {
                f.failed.store(true, .release);
                std.log.scoped(.bifrost).err("the disk did not take the last writes ({s}): writes answer 500 until the server is started again", .{@errorName(err)});
            }
            f.ended.broadcast(io);
        }
    }
};
