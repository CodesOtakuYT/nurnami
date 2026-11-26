//! A ring of `slots` owned dmabuf images, each a `present.Buffer`, presented on one
//! surface. First-free buffer choice; pacing by wl_surface.frame callbacks.
//! `ready()` = the compositor asked for a frame and a buffer is free.
//!
//! Replacing a swapchain (resize, scale change) must never unmap the surface: the
//! old one is `retire`d — it stops presenting, and once the compositor has released
//! all its buffers (it does as soon as the new swapchain's first buffer is latched)
//! `destroyReleased` frees it. `deinit` (unmap + drain) is only for final teardown;
//! the caller makes sure the GPU is idle first.
const Swapchain = @This();
const std = @import("std");
const sys = @import("sys");
const gpu = @import("gpu");
const wl = @import("wl");
const vk = gpu.vk;
const c = wl.c;
const Buffer = @import("Buffer.zig");

pub const slots = 3;
/// Linear light in half floats (see gpu.color): what every surface is described as.
pub const format: vk.Format = .r16g16b16a16_sfloat;

surface: *wl.Surface,
extent: vk.Extent2D,
images: [slots]gpu.Image,
buffers: [slots]Buffer,
frames: u64 = 0,
/// Per image: the last submission that rendered into it (timeline + value; images may
/// be rendered by different queues/timelines). A retired swapchain is freed only
/// after all of them completed.
last_submit: [slots]?struct { timeline: *const gpu.Timeline, value: u64 } = @splat(null),
/// Frame callback arrived (or first frame).
wanted: bool = true,
callback: ?*c.struct_wl_callback = null,

pub const Frame = struct {
    slot: usize,
    image: *gpu.Image,
    /// Wait for the compositor's release (if any) in the render submission…
    wait: ?vk.SemaphoreSubmitInfo,
    /// …and signal render completion.
    signal: vk.SemaphoreSubmitInfo,

    pub fn waits(f: *const Frame) []const vk.SemaphoreSubmitInfo {
        return if (f.wait) |*w| w[0..1] else &.{};
    }
};

/// In place: buffers and the frame callback point into `self`.
pub fn init(self: *Swapchain, gpa: std.mem.Allocator, ctx: *const gpu.Context, d: *wl.Display, loop: *sys.Loop, drm: sys.drm.Device, surface: *wl.Surface, extent: vk.Extent2D) !void {
    const mods = try Buffer.modifiers(gpa, ctx, d, format);
    defer gpa.free(mods);
    self.* = .{ .surface = surface, .extent = extent, .images = undefined, .buffers = undefined };
    for (&self.images, &self.buffers) |*img, *buf| {
        img.* = try gpu.Image.init(ctx, .{
            .format = format,
            .extent = extent,
            .usage = .{ .color_attachment = true, .storage = true, .transfer_dst = true },
            .tiling = .{ .dmabuf = mods },
        });
        try buf.init(ctx, d, loop, drm, img);
    }
}

/// Final teardown: detach so the compositor releases the buffer on screen, drain the
/// release events, free. The caller has idled the GPU (once, for a whole tree).
pub fn deinit(self: *Swapchain, ctx: *const gpu.Context, d: *wl.Display, loop: *sys.Loop) void {
    self.surface.unmap();
    d.roundtrip();
    for (&self.buffers) |*b| while (b.pending) {
        d.flush();
        loop.run(1);
    };
    self.free(ctx);
}

/// Every buffer is back from the compositor (no release pending, none held) and our
/// last render into it has completed (non-blocking check).
pub fn released(self: *const Swapchain, ctx: *const gpu.Context) bool {
    for (&self.buffers) |*b| if (b.pending or !b.idle) return false;
    for (self.last_submit) |maybe| if (maybe) |ls| {
        const done = ctx.device.getSemaphoreCounterValue(ls.timeline.semaphore) catch return false;
        if (done < ls.value) return false;
    };
    return true;
}

/// Free a retired swapchain once `released()`; never touches the surface.
pub fn destroyReleased(self: *Swapchain, ctx: *const gpu.Context) void {
    std.debug.assert(self.released(ctx));
    self.free(ctx);
}

fn free(self: *Swapchain, ctx: *const gpu.Context) void {
    for (&self.images, &self.buffers) |*img, *buf| {
        buf.deinit(ctx);
        img.deinit(ctx);
    }
    if (self.callback) |cb| c.wl_callback_destroy(cb);
    self.callback = null;
}

pub fn ready(self: *const Swapchain) bool {
    if (!self.wanted) return false;
    for (&self.buffers) |*b| if (b.idle) return true;
    return false;
}

/// First free buffer; records the one-time layout init on first use.
pub fn next(self: *Swapchain, ctx: *const gpu.Context, cmd: vk.CommandBufferProxy) !Frame {
    const i = for (&self.buffers, 0..) |*b, i| {
        if (b.idle) break i;
    } else unreachable; // callers check ready()
    const b = &self.buffers[i];
    self.images[i].initBarrier(cmd, gpu.Scope.render_target);
    return .{ .slot = i, .image = &self.images[i], .wait = try b.writeWait(ctx), .signal = b.signal() };
}

/// Attach, request feedback + frame callback, commit. Call after the render
/// submission (`submitted` on `timeline`) that waits/signals per `frame`.
/// Returns the feedback sequence of this commit (see present.Tracker).
pub fn present(self: *Swapchain, ctx: *const gpu.Context, frame: Frame, timeline: *const gpu.Timeline, submitted: u64) !?u64 {
    const b = &self.buffers[frame.slot];
    if (frame.wait != null) b.consumed(timeline, submitted);
    self.last_submit[frame.slot] = .{ .timeline = timeline, .value = submitted };
    try b.attach(ctx, self.surface, .done);
    self.wanted = false;
    self.callback = c.wl_surface_frame(self.surface.surface).?;
    _ = c.wl_callback_add_listener(self.callback, &frame_l, self);
    const seq = self.surface.requestFeedback();
    self.surface.commit();
    self.frames += 1;
    return seq;
}

const frame_l: c.struct_wl_callback_listener = .{ .done = onFrame };

fn onFrame(data: ?*anyopaque, cb: ?*c.struct_wl_callback, _: u32) callconv(.c) void {
    const self: *Swapchain = @ptrCast(@alignCast(data));
    c.wl_callback_destroy(cb);
    self.callback = null;
    self.wanted = true;
}
