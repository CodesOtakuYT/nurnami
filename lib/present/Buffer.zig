//! One dmabuf `gpu.Image` exposed to the compositor as a wl_buffer, with the explicit
//! sync state that follows it (the model of NVIDIA's egl-wayland2):
//!
//!   * one DRM timeline syncobj per buffer; the n-th attach uses acquire = 2n+1,
//!     release = 2n+2, so points are monotonic per buffer whatever order buffers are
//!     released in;
//!   * acquire: a sync_file of the producing GPU work is imported into the acquire point;
//!   * release: after attach, the release point is registered on an eventfd (with
//!     WAIT_AVAILABLE) read through io_uring; completion marks the buffer `idle`. The
//!     release fence itself (possibly still pending) is then handed to whoever writes
//!     the image next — a GPU wait, never a CPU wait.
//!
//! The image is borrowed: a Swapchain owns its images; external producers (video
//! decode, other devices) own theirs and wrap them here.
const Buffer = @This();
const std = @import("std");
const sys = @import("sys");
const gpu = @import("gpu");
const wl = @import("wl");
const vk = gpu.vk;
const c = wl.c;

/// DRM fourcc for each Vulkan format we present.
pub fn drmFormat(f: vk.Format) u32 {
    return switch (f) {
        .b8g8r8a8_unorm, .b8g8r8a8_srgb => 0x34325241, // ARGB8888
        .r8g8b8a8_unorm, .r8g8b8a8_srgb => 0x34324241, // ABGR8888
        .a2r10g10b10_unorm_pack32 => 0x30335241, // ARGB2101010
        .r16g16b16a16_sfloat => 0x48344241, // ABGR16161616F
        else => std.debug.panic("present: no DRM format for {t}", .{f}),
    };
}

image: *gpu.Image,
loop: *sys.Loop,
buffer: *c.struct_wl_buffer,
timeline: sys.drm.Syncobj,
timeline_wl: *c.struct_wp_linux_drm_syncobj_timeline_v1,
/// Last point used (release point of the latest attach; 0 = never attached).
point: u64 = 0,
/// Signaled by our own render submissions into the image (exported at attach).
done: gpu.SyncFileSemaphore,
/// Temporary import of the release fence for the next GPU write into the image.
free: gpu.SyncFileSemaphore,
/// Submission that last waited on `free`; the next import must not replace a payload
/// that wait hasn't consumed yet.
consumer: ?struct { timeline: *const gpu.Timeline, value: u64 } = null,
/// Not held by the compositor.
idle: bool = true,
/// Release eventfd read in flight.
pending: bool = false,
efd: std.posix.fd_t,
op: sys.Op = .{ .callback = onReleased },
count: u64 = 0,

/// In place: the io_uring op points into `self`.
pub fn init(self: *Buffer, ctx: *const gpu.Context, d: *wl.Display, loop: *sys.Loop, drm: sys.drm.Device, image: *gpu.Image) !void {
    const db = image.dmabuf orelse std.debug.panic("present: Buffer needs a dmabuf image", .{});
    const params = c.zwp_linux_dmabuf_v1_create_params(d.globals.zwp_linux_dmabuf_v1).?;
    c.zwp_linux_buffer_params_v1_add(params, db.fd, 0, db.offset, db.stride, @truncate(db.modifier >> 32), @truncate(db.modifier));
    const buffer = c.zwp_linux_buffer_params_v1_create_immed(params, @intCast(image.extent.width), @intCast(image.extent.height), drmFormat(image.format), 0).?;
    c.zwp_linux_buffer_params_v1_destroy(params);

    const tl = sys.drm.Syncobj.create(drm);
    const tl_fd = tl.exportFd();
    defer _ = std.os.linux.close(tl_fd);
    self.* = .{
        .image = image,
        .loop = loop,
        .buffer = buffer,
        .timeline = tl,
        .timeline_wl = c.wp_linux_drm_syncobj_manager_v1_import_timeline(d.globals.wp_linux_drm_syncobj_manager_v1, tl_fd).?,
        .done = try gpu.SyncFileSemaphore.init(ctx),
        .free = try gpu.SyncFileSemaphore.init(ctx),
        .efd = @intCast(std.os.linux.eventfd(0, std.os.linux.EFD.CLOEXEC)),
    };
}

/// Call once the compositor no longer uses the buffer (surface detached/destroyed and
/// a roundtrip done) and no eventfd read is pending.
pub fn deinit(self: *Buffer, ctx: *const gpu.Context) void {
    std.debug.assert(!self.pending);
    if (self.point > 0) self.timeline.wait(self.point, .signaled);
    _ = std.os.linux.close(self.efd);
    c.wl_buffer_destroy(self.buffer);
    c.wp_linux_drm_syncobj_timeline_v1_destroy(self.timeline_wl);
    self.timeline.destroy();
    self.done.deinit(ctx);
    self.free.deinit(ctx);
}

/// For a GPU submission that writes the image: the release fence of the previous
/// attach (if any) as a semaphore wait. Pass the submission's timeline point to
/// `consumed` afterwards.
pub fn writeWait(self: *Buffer, ctx: *const gpu.Context) !?vk.SemaphoreSubmitInfo {
    std.debug.assert(self.idle);
    if (self.point == 0) return null;
    if (self.consumer) |cons| try cons.timeline.wait(ctx, cons.value);
    try self.free.importSyncFile(ctx, self.timeline.exportSyncFile(self.point));
    return self.free.wait(@import("gpu").Scope.render_target.stage);
}

pub fn consumed(self: *Buffer, timeline: *const gpu.Timeline, value: u64) void {
    self.consumer = .{ .timeline = timeline, .value = value };
}

/// For an external producer: the previous release fence as a sync_file (caller owns,
/// may be -1 = already signaled / never attached).
pub fn releaseSyncFile(self: *const Buffer) std.posix.fd_t {
    if (self.point == 0) return -1;
    return self.timeline.exportSyncFile(self.point);
}

pub const Acquire = union(enum) {
    /// Our own submission signaled `done` (see `signal`).
    done,
    /// Fence of the producing work as a sync_file (-1 = already complete). Borrowed.
    sync_file: std.posix.fd_t,
};

/// The semaphore to signal from a render submission that will be attached with `.done`.
pub fn signal(self: *const Buffer) vk.SemaphoreSubmitInfo {
    return self.done.signal();
}

/// Attach to `surface` with acquire/release points and damage. Does not commit.
pub fn attach(self: *Buffer, ctx: *const gpu.Context, surface: *wl.Surface, acquire: Acquire) !void {
    std.debug.assert(self.idle and !self.pending);
    const a = self.point + 1;
    const r = self.point + 2;
    self.point = r;
    self.idle = false;

    const fence = switch (acquire) {
        .done => try self.done.exportSyncFile(ctx),
        .sync_file => |fd| fd,
    };
    if (fence >= 0) {
        self.timeline.importSyncFile(a, fence);
        if (acquire == .done) _ = std.os.linux.close(fence);
    } else {
        self.timeline.signal(a);
    }

    const sync = surface.explicitSync();
    c.wp_linux_drm_syncobj_surface_v1_set_acquire_point(sync, self.timeline_wl, @truncate(a >> 32), @truncate(a));
    c.wp_linux_drm_syncobj_surface_v1_set_release_point(sync, self.timeline_wl, @truncate(r >> 32), @truncate(r));
    c.wl_surface_attach(surface.surface, self.buffer, 0, 0);
    c.wl_surface_damage_buffer(surface.surface, 0, 0, std.math.maxInt(i32), std.math.maxInt(i32));

    self.timeline.eventfd(r, .available, self.efd);
    self.loop.read(&self.op, self.efd, std.mem.asBytes(&self.count), 0);
    self.pending = true;
}

fn onReleased(op: *sys.Op, res: i32) void {
    const self: *Buffer = @fieldParentPtr("op", op);
    if (res != 8) std.debug.panic("present: release eventfd read: {d}", .{res});
    self.idle = true;
    self.pending = false;
}

/// DRM modifiers usable for presenting `format` from `ctx`'s GPU: the compositor's
/// dmabuf-feedback tranche for that GPU ∩ what Vulkan can render to.
pub fn modifiers(gpa: std.mem.Allocator, ctx: *const gpu.Context, d: *const wl.Display, format: vk.Format) ![]u64 {
    const dev = for (d.dmabuf.formats.items) |f| {
        if (f.device == ctx.drm_render or f.device == ctx.drm_primary) break f.device;
    } else std.debug.panic("present: compositor has no dmabuf tranche for {s} (render {x}, primary {x})", .{ ctx.name(), ctx.drm_render, ctx.drm_primary });
    const comp = try d.dmabuf.modifiersFor(gpa, dev, drmFormat(format));
    defer gpa.free(comp);
    const ours = try gpu.Image.supportedModifiers(ctx, gpa, format, .{ .color_attachment = true, .storage_image = true });
    defer gpa.free(ours);
    var out: std.ArrayList(u64) = .empty;
    for (ours) |m| if (std.mem.indexOfScalar(u64, comp, m) != null) try out.append(gpa, m);
    if (out.items.len == 0) std.debug.panic("present: no common modifier for {t}", .{format});
    return out.toOwnedSlice(gpa);
}
