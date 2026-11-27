//! A file read or written through io_uring, exposed to libavformat as an
//! AVIOContext. FFmpeg's I/O callbacks are synchronous: each read/write goes through the calling
//! thread's shared blocking ring (sys.BlockingIo), so the thread blocks in
//! io_uring_enter, never in read(2), and opening the file on one thread and decoding
//! on another needs nothing special.
const File = @This();
const std = @import("std");
const sys = @import("sys");
const c = @import("c");
const linux = std.os.linux;

pub const buffer_size = 1 << 18;

fd: linux.fd_t,
/// Readers: the file size. Writers: the highest offset written.
size: u64,
offset: u64 = 0,
avio: *c.AVIOContext,

pub const Mode = enum { read, write };

/// In place: the AVIOContext opaque points to `self`. `write` creates/truncates.
pub fn open(self: *File, path: []const u8, mode: Mode) !void {
    var zbuf: [std.fs.max_path_bytes]u8 = undefined;
    const z = try std.fmt.bufPrintSentinel(&zbuf, "{s}", .{path}, 0);
    const flags: linux.O = switch (mode) {
        .read => .{ .ACCMODE = .RDONLY, .CLOEXEC = true },
        .write => .{ .ACCMODE = .WRONLY, .CREAT = true, .TRUNC = true, .CLOEXEC = true },
    };
    const r = linux.openat(linux.AT.FDCWD, z, flags, 0o644);
    switch (linux.errno(r)) {
        .SUCCESS => {},
        .NOENT => return error.FileNotFound,
        .ACCES, .PERM => return error.AccessDenied,
        .ISDIR => return error.IsDir,
        .NOTDIR => return error.NotDir,
        .NOSPC => return error.NoSpaceLeft,
        .ROFS => return error.ReadOnlyFileSystem,
        else => |e| {
            std.log.scoped(.container).err("open {s}: {t}", .{ path, e });
            return error.OpenFailed;
        },
    }
    const fd: linux.fd_t = @intCast(r);
    errdefer _ = linux.close(fd);
    var st: linux.Statx = undefined;
    if (linux.errno(linux.statx(fd, "", linux.AT.EMPTY_PATH, .{ .SIZE = true }, &st)) != .SUCCESS) return error.Stat;
    const buf: [*]u8 = @ptrCast(c.av_malloc(buffer_size) orelse return error.OutOfMemory);
    errdefer c.av_free(buf);
    self.* = .{
        .fd = fd,
        .size = st.size,
        .avio = undefined,
    };
    self.avio = switch (mode) {
        .read => c.avio_alloc_context(buf, buffer_size, 0, self, readPacket, null, seek),
        .write => c.avio_alloc_context(buf, buffer_size, 1, self, null, writePacket, seek),
    } orelse return error.OutOfMemory;
}

pub fn close(self: *File) void {
    c.av_free(self.avio.*.buffer);
    var ctx: [*c]c.AVIOContext = self.avio;
    c.avio_context_free(&ctx);
    _ = linux.close(self.fd);
}

fn writePacket(opaque_: ?*anyopaque, buf: [*c]const u8, len: c_int) callconv(.c) c_int {
    const self: *File = @ptrCast(@alignCast(opaque_));
    const res = sys.BlockingIo.pwrite(self.fd, buf[0..@intCast(len)], self.offset);
    if (res < 0) return c.AVERROR(-res);
    self.offset += @intCast(res);
    self.size = @max(self.size, self.offset);
    return res;
}

fn readPacket(opaque_: ?*anyopaque, buf: [*c]u8, len: c_int) callconv(.c) c_int {
    const self: *File = @ptrCast(@alignCast(opaque_));
    const res = sys.BlockingIo.pread(self.fd, buf[0..@intCast(len)], self.offset);
    if (res < 0) return c.AVERROR(-res);
    if (res == 0) return c.AVERROR_EOF;
    self.offset += @intCast(res);
    return res;
}

fn seek(opaque_: ?*anyopaque, offset: i64, whence: c_int) callconv(.c) i64 {
    const self: *File = @ptrCast(@alignCast(opaque_));
    const w = whence & ~@as(c_int, c.AVSEEK_FORCE);
    if (w == c.AVSEEK_SIZE) return @intCast(self.size);
    const base: i64 = switch (w) {
        std.posix.SEEK.SET => 0,
        std.posix.SEEK.CUR => @intCast(self.offset),
        std.posix.SEEK.END => @intCast(self.size),
        else => return -1,
    };
    const pos = base + offset;
    if (pos < 0) return -1;
    self.offset = @intCast(pos);
    return pos;
}
