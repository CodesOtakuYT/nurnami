//! A ring of `slots` owned dmabuf images, each a `present.Buffer`, presented on one
//! surface. First-free buffer choice; pacing by the surface's frame callbacks.
//! `ready()` = the compositor asked for a frame and a buffer is free.
//!
//! Replacing a swapchain (resize, scale change) must never unmap the surface: the
//! old one is `retire`d — it stops presenting, and once the compositor has released
//! all its buffers (it does as soon as the new swapchain's first buffer is latched)
//! `destroyReleased` frees it. A swapchain whose surface goes away is `orphan`ed
//! (the surface's owner unmapped it) and freed the same way. `deinit` (unmap +
//! drain, bounded) is for tests that own a surface.
//!
//! The images are exported: the compositor reads them on its own (foreign) queue.
//! Every frame takes its image back from the foreign queue before drawing
//! (`next`) and hands it over after (`finish`): queue-family ownership transfers
//! as Vulkan requires for external memory.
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

/// Null once orphaned (the surface is gone).
surface: ?*wl.Surface,
extent: vk.Extent2D,
/// Owned by id in ctx.resources; `images[i]` points at `image_ids[i]` (stable).
image_ids: [slots]gpu.ImageId,
images: [slots]*gpu.Image,
buffers: [slots]Buffer,
frames: u64 = 0,
/// Per image: the last submission that rendered into it (timeline + value; images may
/// be rendered by different queues/timelines). A retired swapchain is freed only
/// after all of them completed.
last_submit: [slots]?struct { timeline: *const gpu.Timeline, value: u64 } = @splat(null),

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
    self.* = .{ .surface = surface, .extent = extent, .image_ids = undefined, .images = undefined, .buffers = undefined };
    for (&self.image_ids, &self.images, &self.buffers) |*id, *img, *buf| {
        id.* = try ctx.resources.createImage(ctx, "present: swapchain image", .{
            .format = format,
            .extent = extent,
            .usage = .{ .color_attachment = true, .storage = true, .transfer_dst = true },
            .tiling = .{ .dmabuf = mods },
        });
        img.* = ctx.resources.get(.image, id.*);
        try buf.init(ctx, d, loop, drm, img.*);
    }
}

/// Teardown with the surface still ours (tests): detach so the compositor releases
/// the buffer on screen, drain the release events (at most 2 s: a compositor that
/// never answers leaks the buffers instead of hanging), free.
pub fn deinit(self: *Swapchain, ctx: *const gpu.Context, d: *wl.Display, loop: *sys.Loop) void {
    self.surface.?.unmap();
    d.roundtrip();
    self.orphan();
    const until = sys.time.monotonicNs() + 2 * std.time.ns_per_s;
    while (!self.released(ctx)) {
        if (sys.time.monotonicNs() > until) {
            std.log.scoped(.present).err("swapchain: buffers never released by the compositor; leaking them", .{});
            return;
        }
        d.flush();
        loop.run(1);
    }
    self.free(ctx);
}

/// The surface is going away (its owner has already staged and committed the
/// unmap): never touch it again. Free once `released()`.
pub fn orphan(self: *Swapchain) void {
    self.surface = null;
}

/// Every buffer is back from the compositor (release signaled, none held) and our
/// last render into it has completed (non-blocking check).
pub fn released(self: *const Swapchain, ctx: *const gpu.Context) bool {
    for (&self.buffers) |*b| if (!b.released()) return false;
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
    for (self.image_ids, &self.buffers) |id, *buf| {
        buf.deinit(ctx);
        ctx.resources.destroy(ctx, .image, id);
    }
}

/// The compositor wants a frame (surface frame callback) and a buffer is free.
pub fn ready(self: *const Swapchain) bool {
    if (!self.surface.?.frame_wanted) return false;
    for (&self.buffers) |*b| if (b.idle) return true;
    return false;
}

/// First free buffer. Records, in `cmd` (on queue family `family`), taking its
/// image for drawing: the one-time layout init on first use, else the acquire from
/// the compositor's (foreign) queue.
pub fn next(self: *Swapchain, ctx: *const gpu.Context, cmd: vk.CommandBufferProxy, family: u32) !Frame {
    const i = for (&self.buffers, 0..) |*b, i| {
        if (b.idle) break i;
    } else unreachable; // callers check ready()
    const b = &self.buffers[i];
    const img = self.images[i];
    if (img.needs_init) img.initBarrier(cmd, gpu.Scope.render_target) else img.acquireForeign(cmd, family, gpu.Scope.render_target);
    return .{ .slot = i, .image = img, .wait = try b.writeWait(ctx), .signal = b.signal() };
}

/// Record, at the end of the frame's commands, handing its image to the
/// compositor's (foreign) queue. Before the submission `present` names.
pub fn finish(self: *Swapchain, frame: Frame, cmd: vk.CommandBufferProxy, family: u32) void {
    self.images[frame.slot].releaseForeign(cmd, family, gpu.Scope.render_target);
}

/// Stage the frame on the surface (buffer, frame callback, feedback) for its owner's
/// next commit. Call after the render submission (`submitted` on `timeline`) that
/// waits/signals per `frame`.
pub fn present(self: *Swapchain, ctx: *const gpu.Context, frame: Frame, timeline: *const gpu.Timeline, submitted: u64) !void {
    const b = &self.buffers[frame.slot];
    if (frame.wait != null) b.consumed(timeline, submitted);
    self.last_submit[frame.slot] = .{ .timeline = timeline, .value = submitted };
    const surface = self.surface.?;
    try b.attach(ctx, surface, .done);
    surface.stageFrame();
    surface.stageFeedback();
    self.frames += 1;
}
