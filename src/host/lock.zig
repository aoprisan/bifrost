//! Which process serves a database: whoever holds an exclusive lock on the empty file
//! `<database>-server` beside it. The system releases it when the process ends, however it
//! ends. SQLite's own files are not used: closing one would drop SQLite's locks.

const std = @import("std");
const Store = @import("store.zig").Store;

pub const ServerLock = struct {
    /// Null for a database in memory, which no other process can open.
    file: ?std.Io.File,

    /// Null while another process holds it.
    pub fn take(io: std.Io, arena: std.mem.Allocator, store: *Store) !?ServerLock {
        const db = try store.filePath(arena);
        if (db.len == 0) return .{ .file = null };
        const path = try std.mem.concat(arena, u8, &.{ db, "-server" });
        // Opened for reading, so a file that root's shell created does not stop the server.
        const file = std.Io.Dir.openFileAbsolute(io, path, .{ .lock = .exclusive, .lock_nonblocking = true }) catch |err| switch (err) {
            error.WouldBlock => return null,
            error.FileNotFound => std.Io.Dir.createFileAbsolute(io, path, .{ .truncate = false, .lock = .exclusive, .lock_nonblocking = true }) catch |e| switch (e) {
                error.WouldBlock => return null,
                else => return e,
            },
            else => return err,
        };
        return .{ .file = file };
    }

    pub fn release(l: ServerLock, io: std.Io) void {
        if (l.file) |f| f.close(io);
    }
};
