//! dma-buf ioctls (uapi/linux/dma-buf.h; ABI-stable, hand-declared like drm.zig).
const std = @import("std");
const linux = std.os.linux;

const ExportSyncFile = extern struct { flags: u32, fd: i32 };
const SYNC_READ: u32 = 1 << 0;

/// A sync_file that signals when the buffer's pending writes are done (what a
/// reader must wait for): implicit sync made explicit. Caller owns the fd.
pub fn exportReadFence(fd: linux.fd_t) !linux.fd_t {
    var a: ExportSyncFile = .{ .flags = SYNC_READ, .fd = -1 };
    // _IOWR('b', 2, struct dma_buf_export_sync_file)
    const req: u32 = linux.IOCTL.IOWR('b', 2, ExportSyncFile);
    const r = linux.ioctl(fd, req, @intFromPtr(&a));
    if (linux.errno(r) != .SUCCESS) return error.ExportSyncFile;
    return a.fd;
}
