//! L2 — present: GPU images → wl surfaces, zero copy, explicit sync.
//! The only layer that knows both Vulkan and Wayland.
pub const Buffer = @import("Buffer.zig");
pub const Swapchain = @import("Swapchain.zig");

const std = @import("std");
const gpu = @import("gpu");
const wl = @import("wl");
const sys = @import("sys");

test {
    std.testing.refAllDecls(@This());
}

const Env = struct {
    single: gpu.Single,
    rec: gpu.Recorder,
    loop: sys.Loop,
    d: wl.Display,
    drm: sys.drm.Device,
    w: wl.Window,

    fn init(self: *Env, gpa: std.mem.Allocator) !void {
        try self.single.init(gpa, .{});
        self.rec = try gpu.Recorder.init(&self.single.ctx, gpa, self.single.ctx.main);
        self.loop = sys.Loop.init(64);
        try self.d.init(gpa);
        self.d.attach(&self.loop);
        self.drm = sys.drm.Device.open(self.single.ctx.drm_render);
        self.w.init(&self.d, "nurnami present test", 640, 360);
        _ = self.w.takeConfigure(); // acked with the first commit
    }

    fn deinit(self: *Env, gpa: std.mem.Allocator) void {
        self.w.deinit();
        self.drm.close();
        self.d.deinit(gpa);
        self.loop.deinit();
        self.rec.deinit(&self.single.ctx);
        self.single.deinit(gpa);
    }

    fn pump(self: *Env) void {
        self.d.flush();
        self.loop.run(1);
    }
};

test "swapchain: 60 frames with presentation feedback" {
    const gpa = std.testing.allocator;
    var e: Env = undefined;
    try e.init(gpa);
    defer e.deinit(gpa);
    const ctx = &e.single.ctx;
    var sc: Swapchain = undefined;
    try sc.init(gpa, ctx, &e.d, &e.loop, e.drm, &e.w.root, .{ .width = 640, .height = 360 });
    defer {
        ctx.device.deviceWaitIdle() catch {};
        sc.deinit(ctx, &e.d, &e.loop);
    }
    e.w.root.setSize(640, 360);

    while (sc.frames < 60) {
        if (sc.ready()) {
            const cmd = try e.rec.begin(ctx);
            const f = try sc.next(ctx, cmd, ctx.main.family);
            const t: f32 = @as(f32, @floatFromInt(sc.frames)) / 60.0;
            cmd.clearColorImage(f.image.handle, gpu.Image.layout, &.{ .float_32 = .{ t, 0.2, 1 - t, 1 } }, &.{gpu.Image.range()});
            sc.finish(f, cmd, ctx.main.family);
            const v = try e.rec.submit(ctx, f.waits(), &.{f.signal});
            try sc.present(ctx, f, &e.rec.timeline, v);
            _ = e.w.root.commit();
        }
        e.pump();
    }
    // Feedback for the last frames arrives after their vblank.
    while (e.w.root.presented_count < 55) e.pump();
    const p = e.w.root.presented.?;
    try std.testing.expect(p.time_ns > 0 and p.refresh_ns > 0);
}

test "external buffers: producer-owned dmabuf images shown on a cropped subsurface" {
    const gpa = std.testing.allocator;
    var e: Env = undefined;
    try e.init(gpa);
    defer e.deinit(gpa);
    const ctx = &e.single.ctx;
    const c = wl.c;

    // The parent must be mapped for the subsurface to show: give it a solid buffer.
    const bg = c.wp_single_pixel_buffer_manager_v1_create_u32_rgba_buffer(e.d.globals.wp_single_pixel_buffer_manager_v1, 0, 0, 0, std.math.maxInt(u32)).?;
    defer c.wl_buffer_destroy(bg);
    e.w.root.stageBuffer(.{ .plain = bg });
    e.w.root.setSize(640, 360);
    _ = e.w.root.commit();

    var child: wl.Surface = undefined;
    child.init(&e.d);
    defer child.deinit();
    child.attachTo(&e.w.root, .desync);
    child.setPosition(20, 20);
    child.setSize(128, 72);
    child.setSource(.{ 0, 0, 128, 72 }); // show the top-left quarter of the 256x144 images
    _ = child.commit();
    _ = e.w.root.commit();

    // A producer (e.g. a video decoder) owns these; two, because the compositor keeps
    // the on-screen buffer until the next one replaces it.
    const mods = try Buffer.modifiers(gpa, ctx, &e.d, .b8g8r8a8_unorm);
    defer gpa.free(mods);
    var ids: [2]gpu.ImageId = undefined;
    var imgs: [2]*gpu.Image = undefined;
    var bufs: [2]Buffer = undefined;
    for (&ids, &imgs, &bufs) |*id, *img, *buf| {
        id.* = try ctx.resources.createImage(ctx, "present test: producer image", .{ .format = .b8g8r8a8_unorm, .extent = .{ .width = 256, .height = 144 }, .usage = .{ .transfer_dst = true }, .tiling = .{ .dmabuf = mods } });
        img.* = ctx.resources.get(.image, id.*);
        try buf.init(ctx, &e.d, &e.loop, e.drm, img.*);
    }
    var done = try gpu.SyncFileSemaphore.init(ctx, "present test: done");
    defer done.deinit(ctx);
    var free = try gpu.SyncFileSemaphore.init(ctx, "present test: free");
    defer free.deinit(ctx);

    for (0..6) |i| {
        const k = i % 2;
        while (!bufs[k].idle) e.pump();
        const cmd = try e.rec.begin(ctx);
        // Ours on first use, then taken back from the compositor's queue each time.
        if (imgs[k].needs_init) imgs[k].initBarrier(cmd, gpu.Scope.transfer_write) else imgs[k].acquireForeign(cmd, ctx.main.family, gpu.Scope.transfer_write);
        cmd.clearColorImage(imgs[k].handle, gpu.Image.layout, &.{ .float_32 = .{ 0, @floatFromInt(k), 1, 1 } }, &.{gpu.Image.range()});
        imgs[k].releaseForeign(cmd, ctx.main.family, gpu.Scope.transfer_write);
        // Producer protocol: wait the release sync_file, signal its own fence.
        const rel = bufs[k].releaseSyncFile();
        var v: u64 = undefined;
        if (rel >= 0) {
            try e.rec.wait(ctx, e.rec.timeline.value); // `free` from the previous use is consumed
            try free.importSyncFile(ctx, rel);
            v = try e.rec.submit(ctx, &.{free.wait(gpu.Scope.transfer_write.stage)}, &.{done.signal()});
        } else {
            v = try e.rec.submit(ctx, &.{}, &.{done.signal()});
        }
        const fence = try done.exportSyncFile(ctx);
        try bufs[k].attach(ctx, &child, .{ .sync_file = fence });
        if (fence >= 0) _ = std.os.linux.close(fence);
        child.stageFeedback();
        _ = child.commit();
    }
    while (child.presented_count + child.discarded_count < 6) e.pump();
    try std.testing.expect(child.presented_count >= 1);

    ctx.device.deviceWaitIdle() catch {};
    child.unmap();
    e.d.roundtrip();
    for (&bufs) |*b| while (b.pending) e.pump();
    for (ids, &bufs) |id, *buf| {
        buf.deinit(ctx);
        ctx.resources.destroy(ctx, .image, id);
    }
}
