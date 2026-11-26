//! Synchronous I/O through io_uring, one ring per thread, shared by everything on
//! that thread that must block for a result (FFmpeg's AVIO callbacks are
//! synchronous). Separate from the thread's event Loop on purpose: waiting for one
//! read must never dispatch unrelated event callbacks from inside a library call.
//!
//! The ring is created on first use per thread and freed with `deinitThread` (or at
//! process exit). SINGLE_ISSUER holds by construction: only its thread submits.
const std = @import("std");
const linux = std.os.linux;

threadlocal var ring: ?linux.IoUring = null;

fn get() *linux.IoUring {
    if (ring == null) {
        var params = std.mem.zeroInit(linux.io_uring_params, .{ .flags = linux.IORING_SETUP_SINGLE_ISSUER | linux.IORING_SETUP_DEFER_TASKRUN });
        ring = linux.IoUring.init_params(4, &params) catch |e| std.debug.panic("io_uring init: {t}", .{e});
    }
    return &ring.?;
}

/// pread through this thread's ring: bytes read, or -errno.
pub fn pread(fd: linux.fd_t, buf: []u8, offset: u64) i32 {
    const r = get();
    _ = r.read(0, fd, .{ .buffer = buf }, offset) catch |e| std.debug.panic("io_uring sq: {t}", .{e});
    _ = r.submit_and_wait(1) catch |e| std.debug.panic("io_uring submit: {t}", .{e});
    const cqe = r.copy_cqe() catch |e| std.debug.panic("io_uring cq: {t}", .{e});
    return cqe.res;
}

/// pwrite through this thread's ring: bytes written, or -errno.
pub fn pwrite(fd: linux.fd_t, buf: []const u8, offset: u64) i32 {
    const r = get();
    _ = r.write(0, fd, buf, offset) catch |e| std.debug.panic("io_uring sq: {t}", .{e});
    _ = r.submit_and_wait(1) catch |e| std.debug.panic("io_uring submit: {t}", .{e});
    const cqe = r.copy_cqe() catch |e| std.debug.panic("io_uring cq: {t}", .{e});
    return cqe.res;
}

/// Free this thread's ring (threads that used it call this before exiting).
pub fn deinitThread() void {
    if (ring) |*r| r.deinit();
    ring = null;
}

test "pread via the thread ring" {
    const r = linux.open("/proc/self/stat", .{ .ACCMODE = .RDONLY }, 0);
    const fd: linux.fd_t = @intCast(r);
    defer _ = linux.close(fd);
    var buf: [16]u8 = undefined;
    try std.testing.expect(pread(fd, &buf, 0) > 0);
    deinitThread();
}
