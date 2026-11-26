//! A file read through io_uring, exposed to libavformat as an AVIOContext.
//! FFmpeg's I/O callbacks are synchronous, so each read submits one SQE on this
//! file's own small ring and waits for it (the thread blocks in io_uring_enter,
//! never in read(2)). Rings are single-issuer: when a different thread starts
//! reading (open on the runtime thread, decode on the decode thread) the ring is
//! recreated for it.
const File = @This();
const std = @import("std");
const sys = @import("sys");
const c = @import("c");
const linux = std.os.linux;

pub const buffer_size = 1 << 18;

fd: linux.fd_t,
size: u64,
offset: u64 = 0,
loop: sys.Loop,
/// Thread that owns `loop`.
owner: i32,
op: sys.Op = .{ .callback = onRead },
result: i32 = 0,
avio: *c.AVIOContext,

/// In place: the AVIOContext opaque points to `self`.
pub fn open(self: *File, path: []const u8) !void {
    var zbuf: [std.fs.max_path_bytes]u8 = undefined;
    const z = try std.fmt.bufPrintSentinel(&zbuf, "{s}", .{path}, 0);
    const r = linux.openat(linux.AT.FDCWD, z, .{ .ACCMODE = .RDONLY, .CLOEXEC = true }, 0);
    if (linux.errno(r) != .SUCCESS) return error.FileNotFound;
    const fd: linux.fd_t = @intCast(r);
    var st: linux.Statx = undefined;
    if (linux.errno(linux.statx(fd, "", linux.AT.EMPTY_PATH, .{ .SIZE = true }, &st)) != .SUCCESS) return error.Stat;
    const buf: [*]u8 = @ptrCast(c.av_malloc(buffer_size) orelse return error.OutOfMemory);
    self.* = .{
        .fd = fd,
        .size = st.size,
        .loop = sys.Loop.init(4),
        .owner = linux.gettid(),
        .avio = undefined,
    };
    self.avio = c.avio_alloc_context(buf, buffer_size, 0, self, readPacket, null, seek) orelse return error.OutOfMemory;
}

pub fn close(self: *File) void {
    c.av_free(self.avio.*.buffer);
    var ctx: [*c]c.AVIOContext = self.avio;
    c.avio_context_free(&ctx);
    self.loop.deinit();
    _ = linux.close(self.fd);
}

fn onRead(op: *sys.Op, res: i32) void {
    const self: *File = @fieldParentPtr("op", op);
    self.result = res;
}

fn readPacket(opaque_: ?*anyopaque, buf: [*c]u8, len: c_int) callconv(.c) c_int {
    const self: *File = @ptrCast(@alignCast(opaque_));
    const tid = linux.gettid();
    if (tid != self.owner) {
        self.loop.deinit();
        self.loop = sys.Loop.init(4);
        self.owner = tid;
    }
    self.loop.read(&self.op, self.fd, buf[0..@intCast(len)], self.offset);
    self.loop.run(1);
    if (self.result < 0) return c.AVERROR(-self.result);
    if (self.result == 0) return c.AVERROR_EOF;
    self.offset += @intCast(self.result);
    return self.result;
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
