//! DRM timeline syncobjs via kernel ioctls (uapi/drm/drm.h; ABI-stable, hand-declared).
//! Explicit sync with the compositor goes through these: NVIDIA's Vulkan opaque
//! semaphore fds are not syncobjs, so sync_files are moved in and out of points.
const std = @import("std");
const linux = std.os.linux;

const Create = extern struct { handle: u32 = 0, flags: u32 = 0 };
const Destroy = extern struct { handle: u32, pad: u32 = 0 };
const Handle = extern struct { handle: u32 = 0, flags: u32 = 0, fd: i32 = -1, pad: u32 = 0, point: u64 = 0 };
const TimelineWait = extern struct {
    handles: u64,
    points: u64,
    timeout_nsec: i64,
    count_handles: u32,
    flags: u32,
    first_signaled: u32 = 0,
    pad: u32 = 0,
    deadline_nsec: u64 = 0,
};
const TimelineArray = extern struct { handles: u64, points: u64, count_handles: u32, flags: u32 = 0 };
const Eventfd = extern struct { handle: u32, flags: u32, point: u64, fd: i32, pad: u32 = 0 };

fn iowr(nr: u8, comptime T: type) u32 {
    return (3 << 30) | (@as(u32, @sizeOf(T)) << 16) | (@as(u32, 'd') << 8) | nr;
}

const FD_TO_HANDLE_IMPORT_SYNC_FILE = 1 << 0;
const FD_TO_HANDLE_TIMELINE = 1 << 1;
const HANDLE_TO_FD_EXPORT_SYNC_FILE = 1 << 0;
const HANDLE_TO_FD_TIMELINE = 1 << 1;

pub const WaitFor = enum(u32) {
    /// The point's fence is signaled (submitting it first if needed).
    signaled = 1 << 1,
    /// The point has a fence attached (it may still be pending). Cheap: use this,
    /// then hand the fence to the GPU via `exportSyncFile`.
    available = 1 << 2,
};

fn ioctl(fd: linux.fd_t, req: u32, arg: anytype) void {
    const r = linux.ioctl(fd, req, @intFromPtr(arg));
    const e = linux.errno(r);
    if (e != .SUCCESS) std.debug.panic("drm ioctl 0x{x}: {t}", .{ req, e });
}

/// A GPU's render node (one per GPU, opened once); syncobj handles are local to it.
pub const Device = struct {
    fd: linux.fd_t,

    /// Open the render node with this dev_t (as reported by VK_EXT_physical_device_drm).
    pub fn open(dev: u64) Device {
        const minor: u32 = @intCast((dev & 0xff) | ((dev >> 12) & 0xffffff00));
        var buf: [32]u8 = undefined;
        const path = std.fmt.bufPrintSentinel(&buf, "/dev/dri/renderD{d}", .{minor}, 0) catch unreachable;
        const r = linux.open(path, .{ .ACCMODE = .RDWR, .CLOEXEC = true }, 0);
        if (linux.errno(r) != .SUCCESS) std.debug.panic("drm: open {s}: {t}", .{ path, linux.errno(r) });
        return .{ .fd = @intCast(r) };
    }

    pub fn close(self: Device) void {
        _ = linux.close(self.fd);
    }
};

pub const Syncobj = struct {
    dev: Device,
    handle: u32,

    pub fn create(dev: Device) Syncobj {
        var a: Create = .{};
        ioctl(dev.fd, iowr(0xBF, Create), &a);
        return .{ .dev = dev, .handle = a.handle };
    }

    pub fn destroy(self: Syncobj) void {
        var a: Destroy = .{ .handle = self.handle };
        ioctl(self.dev.fd, iowr(0xC0, Destroy), &a);
    }

    /// fd for the whole syncobj (what wp_linux_drm_syncobj_manager.import_timeline takes). Caller owns.
    pub fn exportFd(self: Syncobj) linux.fd_t {
        var a: Handle = .{ .handle = self.handle };
        ioctl(self.dev.fd, iowr(0xC1, Handle), &a);
        return a.fd;
    }

    /// Attach a sync_file's fence to timeline `point`. Does not take ownership of `sync_file`.
    pub fn importSyncFile(self: Syncobj, point: u64, sync_file: linux.fd_t) void {
        var a: Handle = .{ .handle = self.handle, .flags = FD_TO_HANDLE_IMPORT_SYNC_FILE | FD_TO_HANDLE_TIMELINE, .fd = sync_file, .point = point };
        ioctl(self.dev.fd, iowr(0xC2, Handle), &a);
    }

    /// Signal `point` from the CPU (for work that already completed).
    pub fn signal(self: Syncobj, point: u64) void {
        const h = self.handle;
        const p = point;
        var a: TimelineArray = .{ .handles = @intFromPtr(&h), .points = @intFromPtr(&p), .count_handles = 1 };
        ioctl(self.dev.fd, iowr(0xCD, TimelineArray), &a);
    }

    /// The fence at timeline `point` as a new sync_file fd. Caller owns it.
    pub fn exportSyncFile(self: Syncobj, point: u64) linux.fd_t {
        var a: Handle = .{ .handle = self.handle, .flags = HANDLE_TO_FD_EXPORT_SYNC_FILE | HANDLE_TO_FD_TIMELINE, .point = point };
        ioctl(self.dev.fd, iowr(0xC1, Handle), &a);
        return a.fd;
    }

    /// The highest point signaled so far (non-blocking).
    pub fn signaledPoint(self: Syncobj) u64 {
        const h = self.handle;
        var p: u64 = 0;
        var a: TimelineArray = .{ .handles = @intFromPtr(&h), .points = @intFromPtr(&p), .count_handles = 1 };
        ioctl(self.dev.fd, iowr(0xCB, TimelineArray), &a);
        return p;
    }

    /// Block until `point` reaches `what`.
    pub fn wait(self: Syncobj, point: u64, what: WaitFor) void {
        const h = self.handle;
        const p = point;
        var a: TimelineWait = .{
            .handles = @intFromPtr(&h),
            .points = @intFromPtr(&p),
            .timeout_nsec = std.math.maxInt(i64),
            .count_handles = 1,
            .flags = @intFromEnum(what),
        };
        ioctl(self.dev.fd, iowr(0xCA, TimelineWait), &a);
    }

    /// Make `efd` readable when `point` reaches `what` — lets io_uring wait on
    /// GPU/compositor fences instead of blocking in an ioctl.
    pub fn eventfd(self: Syncobj, point: u64, what: WaitFor, efd: linux.fd_t) void {
        var a: Eventfd = .{ .handle = self.handle, .flags = if (what == .available) @intFromEnum(what) else 0, .point = point, .fd = efd };
        ioctl(self.dev.fd, iowr(0xCF, Eventfd), &a);
    }
};

test "syncobj create/export/destroy" {
    // renderD128 = char 226:128
    const dev = Device.open((226 << 8) | 128);
    defer dev.close();
    const s = Syncobj.create(dev);
    defer s.destroy();
    const fd = s.exportFd();
    try std.testing.expect(fd >= 0);
    _ = linux.close(fd);
    s.signal(1);
    s.wait(1, .signaled);
    try std.testing.expect(s.signaledPoint() >= 1);
    const efd: linux.fd_t = @intCast(linux.eventfd(0, linux.EFD.CLOEXEC));
    defer _ = linux.close(efd);
    s.eventfd(1, .signaled, efd);
    var n: u64 = 0;
    try std.testing.expectEqual(@as(usize, 8), linux.read(efd, std.mem.asBytes(&n), 8));
    const sf = s.exportSyncFile(1);
    try std.testing.expect(sf >= 0);
    _ = linux.close(sf);
}
