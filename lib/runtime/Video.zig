//! A video view: a `.custom` layer showing a VideoStream on its own output's vsync.
//!
//! The stream (decode thread, seek, play mode, clock) is shared; this is the per
//! output part — a FrameQueue paced against this layer's predicted scanout, the
//! mixer drawing into this layer's swapchain, and letterboxing. Presenting, mapping,
//! hiding, sync/desync, feedback and latency are the Layer's job.
//!
//! The swapchain is at the source resolution; the compositor scales it to the layer.
//! Placement is the parent's flex layout: with `letterbox`, the view is a flex item
//! whose aspect ratio follows the stream (fits inside the parent, centered by the
//! parent's justify/align). Destroying the layer
//! — directly, or via an ancestor or the window — destroys the view (and the stream
//! with its last view).
const Video = @This();
const std = @import("std");
const rt_mod = @import("root.zig");
const sys = @import("sys");
const gpu = @import("gpu");
const media = @import("media");
const VideoStream = @import("VideoStream.zig");
const vk = gpu.vk;
const flex = @import("flex");
const log = std.log.scoped(.video);

/// What the latest vsync plan did (debug UI).
pub const Plan = enum { drew, seeking, holding, waiting_frames, clock_not_running, not_due_yet, same_target, finished };

stream: *VideoStream,
/// The view's own layer; null for an off-screen view (a compositor's lane: it
/// draws into `target`, which the compositor samples).
layer: ?*rt_mod.Layer,
target: ?Target = null,
queue: media.FrameQueue = .{},
culled: std.ArrayList(u32) = .empty,
mixer: media.Mixer,
/// Our timeline value of the last mix that read each slot.
slot_read: [media.VideoSource.slots]u64 = @splat(0),
/// The mix `plan` chose for `record`, and what was last drawn.
planned: media.FrameQueue.Mix = .{},
last_drawn: ?i64 = null,
/// End of stream shown out on this view.
finished: bool = false,
channel: media.Mixer.Channel,
/// Frames synthesized by motion interpolation (setInterpolate).
interpolated: u64 = 0,
/// Spectrum view (setSpectrum): the shown frame's 2D Fourier spectrum (lib/fft)
/// instead of the picture; the transform and its work array, made on first use.
spectrum: bool = false,
spectrum_fft: ?@import("fft").Fft = null,
spectrum_work: ?gpu.Resources.BufferId = null,
/// Letterboxed flex item (aspect ratio set once the stream's size is known).
letterbox: ?flex.Node = null,
aspect_set: bool = false,
/// The letterboxed box in the cell (left, top, w, h), as last set.
fit: [4]f32 = .{ 0, 0, 0, 0 },
/// The layer's size when this view last drew: a holding view redraws its frame
/// when it changes (the buffer a resize brings has nothing in it yet).
drawn_logical: [2]f32 = .{ 0, 0 },
/// Debug: outcome and target of the latest plan.
last_plan: Plan = .waiting_frames,
last_target: ?i64 = null,
/// Vsyncs drawn / blended.
shown: u64 = 0,
blended: u64 = 0,

pub const Options = struct {
    x: i32 = 0,
    y: i32 = 0,
    width: u32,
    height: u32,
    layer_mode: rt_mod.Mode = .desync,
    /// Fit inside this flex cell (a node of the parent layer's layout tree) at the
    /// video's aspect ratio, centered by the cell's justify/align.
    letterbox: ?flex.Node = null,
    /// What this view shows of the stream.
    channel: media.Mixer.Channel = .color,
};

/// A free-running stream with one view: the simple "play this file here" case.
pub fn open(rt: *rt_mod.Runtime, parent: *rt_mod.Layer, path: []const u8, looping: bool, o: Options) !*Video {
    const s = try VideoStream.create(rt, parent.device, .{ .path = path, .looping = looping });
    errdefer s.destroy();
    return s.addView(parent, o);
}

/// Use `VideoStream.addView`.
pub fn create(s: *VideoStream, parent: *rt_mod.Layer, o: Options) !*Video {
    const rt = s.rt;
    const v = try rt.gpa.create(Video);
    errdefer rt.gpa.destroy(v);
    var mixer = try media.Mixer.init(&s.device.ctx);
    errdefer mixer.deinit(&s.device.ctx);
    v.* = .{ .stream = s, .layer = undefined, .mixer = mixer, .channel = o.channel };
    if (o.letterbox) |cell| {
        std.debug.assert(parent.layout != null); // the cell is in the parent's tree
        const n = flex.Node.init(letterboxStyle(null));
        cell.add(n);
        v.letterbox = n;
    }
    errdefer if (v.letterbox) |n| n.deinit();
    try s.attach(v);
    errdefer s.detach(v);
    v.layer = try parent.addChild(.{ .x = o.x, .y = o.y, .width = o.width, .height = o.height, .mode = o.layer_mode, .node = v.letterbox, .content = .{ .custom = .{
        .ctx = v,
        .extent = extentFn,
        .plan = planFn,
        .record = recordFn,
        .destroy = destroyFn,
    } } });
    return v;
}

/// An off-screen view's image: what it last drew (premultiplied linear light in
/// the stream's space, kept until the next draw).
pub const Target = struct {
    id: gpu.ImageId,
    image: *gpu.Image,
    storage: gpu.Heap.Index,
    sampled: gpu.Heap.Index,
    extent: vk.Extent2D,
    /// The colour space the mixer wrote.
    space: gpu.color.Space = .{},
};

/// An off-screen view of `s` drawing into an image of `extent` (a compositor's
/// lane): the owner calls `plan` and `record` (like a layer would) and samples
/// `target`.
pub fn createOffscreen(s: *VideoStream, extent: vk.Extent2D) !*Video {
    const rt = s.rt;
    const ctx = &s.device.ctx;
    const v = try rt.gpa.create(Video);
    errdefer rt.gpa.destroy(v);
    var mixer = try media.Mixer.init(ctx);
    errdefer mixer.deinit(ctx);
    const id = try ctx.resources.createImage(ctx, "video: off-screen view", .{ .format = .r16g16b16a16_sfloat, .extent = extent, .usage = .{ .storage = true, .sampled = true, .transfer_dst = true }, .tiling = .device });
    errdefer ctx.resources.destroy(ctx, .image, id);
    const img = ctx.resources.get(.image, id);
    v.* = .{ .stream = s, .layer = null, .mixer = mixer, .channel = .color, .target = .{
        .id = id,
        .image = img,
        .storage = try s.device.heap.image(ctx, .storage, img.handle, img.format),
        .sampled = try s.device.heap.image(ctx, .sampled, img.handle, img.format),
        .extent = extent,
    } };
    // Transparent until the first frame (nothing drawn yet).
    const cmd = try s.device.rec.begin(ctx);
    img.initBarrier(cmd, gpu.Scope.transfer_write);
    cmd.clearColorImage(img.handle, gpu.Image.layout, &.{ .float_32 = .{ 0, 0, 0, 0 } }, &.{.{ .aspect_mask = .{ .color = true }, .base_mip_level = 0, .level_count = 1, .base_array_layer = 0, .layer_count = 1 }});
    gpu.barrier(cmd, gpu.Scope.transfer_write, gpu.Scope.compute_write);
    _ = try s.device.rec.submit(ctx, &.{}, &.{});
    try s.attach(v);
    return v;
}

/// Off-screen: plan for the vsync at `scanout_ns` (the frame to show, or null:
/// keep what `target` holds).
pub fn plan(v: *Video, scanout_ns: i64) !?i64 {
    return planFn(v, scanout_ns);
}

/// Off-screen: record the planned frame into `target` (after `plan` returned a
/// tag); the waits the submission needs.
pub fn record(v: *Video, dev: *rt_mod.Device, cmd: vk.CommandBufferProxy) !rt_mod.Waits {
    const t = &v.target.?;
    return recordFn(v, .{ .device = dev, .cmd = cmd, .image = t.image, .image_index = t.storage, .extent = t.extent });
}

/// Destroys the view's layer, which destroys the view (an off-screen view: now).
pub fn destroy(v: *Video) void {
    const l = v.layer orelse {
        v.stream.device.ctx.device.deviceWaitIdle() catch {};
        destroyFn(v);
        return;
    };
    l.destroy();
}

/// Seek: drop everything queued (the stream recycles slots no view holds).
pub fn flush(v: *Video) !void {
    try v.queue.reset(&v.culled, v.stream.rt.gpa);
    v.releaseCulled();
    v.last_drawn = null;
    v.finished = false;
}

fn releaseCulled(v: *Video) void {
    for (v.culled.items) |id| v.stream.release(id, v.slot_read[id]);
    v.culled.clearRetainingCapacity();
}

/// Mean and worst |media time shown − clock| at scanout over recent frames.
pub fn syncStats(v: *const Video) ?struct { mean_ns: i64, worst_ns: i64, samples: usize } {
    const m = v.stream.clock orelse return null;
    var sum: i64 = 0;
    var worst: i64 = 0;
    var n: usize = 0;
    const l = v.layer orelse return null;
    for (l.tracker.recent()) |s| {
        const media_t = m.at(m.ctx, s.scanout_ns) orelse continue;
        const o = s.tag - media_t;
        sum += o;
        worst = @max(worst, @as(i64, @intCast(@abs(o))));
        n += 1;
    }
    if (n == 0) return null;
    return .{ .mean_ns = @divTrunc(sum, @as(i64, @intCast(n))), .worst_ns = worst, .samples = n };
}

/// Where the picture is, in the window's logical units (its letterboxed
/// rect once the stream's size is known), and the stream's frame size in pixels.
pub fn placement(v: *const Video) ?struct { rect: [4]f32, frame: [2]u32 } {
    const e = v.stream.extent orelse return null;
    const n = v.letterbox orelse return null;
    if (!v.aspect_set) return null;
    const r = n.absolute(); // the window's layout root = the window's logical space
    return .{ .rect = .{ r.x, r.y, r.w, r.h }, .frame = .{ e.width, e.height } };
}

/// Motion interpolation: between two decoded frames, draw the moment itself
/// (optical flow measured as frames decode; media.Interpolator) instead of
/// holding or blending.
pub fn setInterpolate(v: *Video, on: bool) void {
    v.queue.motion = on;
    v.stream.source.interpolate.store(on, .release);
}

pub fn interpolating(v: *const Video) bool {
    return v.queue.motion;
}

/// Spectrum transform size (the frame's luma resampled to n×n).
const spectrum_n = 1024;

/// Show the shown frame's 2D Fourier spectrum (log magnitude, zero frequency in
/// the centre) instead of the picture.
pub fn setSpectrum(v: *Video, on: bool) void {
    v.spectrum = on;
}

/// Per tick (from the stream): once the stream's size is known, the picture is
/// fitted into its cell — the largest box of its aspect inside it, centred — and
/// refitted when the cell's size changes (as laid out last tick).
pub fn update(v: *Video) void {
    const n = v.letterbox orelse return;
    const e = v.stream.extent orelse return;
    const cell = n.parentRect() orelse return;
    if (cell.w < 1 or cell.h < 1) return;
    const fit = fitBox(cell.w, cell.h, @as(f32, @floatFromInt(e.width)) / @as(f32, @floatFromInt(e.height)));
    if (v.aspect_set and std.meta.eql(fit, v.fit)) return;
    n.setStyle(.{ .absolute = true, .inset = .{ .left = fit[0], .top = fit[1] }, .width = .{ .points = fit[2] }, .height = .{ .points = fit[3] } });
    v.fit = fit;
    v.aspect_set = true;
}

/// The largest box of `aspect` inside a cell of `cw`×`ch`, centred: left, top, w, h.
pub fn fitBox(cw: f32, ch: f32, aspect: f32) [4]f32 {
    var w = cw;
    var h = w / aspect;
    if (h > ch) {
        h = ch;
        w = h * aspect;
    }
    return .{ @round((cw - w) / 2), @round((ch - h) / 2), @round(w), @round(h) };
}

fn letterboxStyle(aspect: ?f32) flex.Style {
    return .{ .absolute = true, .aspect_ratio = aspect, .width = .{ .percent = 100 }, .max_height = .{ .percent = 100 }, .hidden = aspect == null };
}

fn extentFn(ctx: *anyopaque) ?vk.Extent2D {
    const v: *Video = @ptrCast(@alignCast(ctx));
    return v.stream.extent;
}

fn planFn(ctx: *anyopaque, scanout_ns: i64) !?i64 {
    const v: *Video = @ptrCast(@alignCast(ctx));
    const s = v.stream;
    if (v.finished) return v.say(.finished);
    if (s.awaiting != null) return v.say(.seeking);
    if (s.mode == .hold and s.landed != null and v.last_drawn != null) {
        const logical = if (v.layer) |l| l.logical else v.drawn_logical;
        if (!std.meta.eql(logical, v.drawn_logical)) {
            v.drawn_logical = logical;
            return v.last_drawn; // the same frame again (`planned` is still held)
        }
        return v.say(.holding);
    }
    const first: ?i64 = if (v.queue.len > 0) v.queue.entries[0].pts else null;
    const want = s.target(first, scanout_ns) orelse return v.say(if (s.mode == .hold) .waiting_frames else .clock_not_running);
    v.last_target = want;
    if (v.last_drawn) |prev| if (want == prev) return v.say(.same_target);
    const status, const mix = try v.queue.update(want, &v.culled, s.rt.gpa);
    v.releaseCulled();
    switch (status) {
        .eof => {
            v.finished = true;
            return v.say(.finished);
        },
        .more, .ok => if (mix.count == 0) {
            // Following but the next frame isn't due yet: wake when it is (bounded,
            // so a clock that speeds up is caught within a few ms).
            if (s.mode == .follow and v.queue.len > 0) {
                const lead = std.math.clamp(v.queue.entries[0].pts - want, 1 * std.time.ns_per_ms, 20 * std.time.ns_per_ms);
                s.rt.loop.wakeAt(sys.time.monotonicNs() + lead);
            }
            return v.say(if (v.queue.len == 0) .waiting_frames else .not_due_yet);
        },
    }
    v.planned = mix;
    v.last_drawn = want;
    if (v.layer) |l| v.drawn_logical = l.logical;
    if (s.mode == .hold and s.landed == null) s.landed = mix.pts;
    if (v.last_plan != .drew) log.debug("{t} → drew {d} ms", .{ v.last_plan, @divTrunc(mix.pts, std.time.ns_per_ms) });
    v.last_plan = .drew;
    return want;
}

fn say(v: *Video, p: Plan) ?i64 {
    if (p != v.last_plan) log.debug("{t} → {t} (mode {t}, queue {d}, target {?d} ms)", .{ v.last_plan, p, v.stream.mode, v.queue.len, if (v.last_target) |t| @divTrunc(t, std.time.ns_per_ms) else null });
    v.last_plan = p;
    return null;
}

fn recordFn(ctx: *anyopaque, d: rt_mod.Draw) !rt_mod.Waits {
    const v: *Video = @ptrCast(@alignCast(ctx));
    const s = v.stream;
    const mix = v.planned;
    const space = s.source.pool[mix.ids[0]].space;
    if (v.spectrum) {
        const gctx = &d.device.ctx;
        if (v.spectrum_fft == null) {
            v.spectrum_fft = try @import("fft").Fft.init(gctx);
            v.spectrum_work = try gctx.resources.createDeviceBuffer(gctx, "video: spectrum work", @import("fft").Fft.workBytes(spectrum_n));
        }
        const work = gctx.resources.get(.buffer, v.spectrum_work.?).address;
        v.spectrum_fft.?.recordImage(d.cmd, s.sampled[mix.ids[0]], d.device.heap.linear, space.primaries.luma(), spectrum_n, work, d.image_index, .{ d.extent.width, d.extent.height });
        v.setSpace(.{}); // a plain grey-level image, not the source's space
    } else {
    // Two frames with motion measured between them: synthesize the moment
    // (media.Interpolator); otherwise the mixer (one frame, or a blend).
    const synth = mix.count == 2 and v.queue.motion and v.channel == .color and if (s.source.interp) |*it| it.pairOf(mix.src_pts[0], mix.ids[1]) else false;
    if (synth) {
        s.source.interp.?.record(d.cmd, s.sampled[mix.ids[0]], s.sampled[mix.ids[1]], mix.ids[1], mix.weights[1], d.image_index, d.extent, space);
        v.interpolated += 1;
    } else v.mixer.record(d.cmd, mix, &s.sampled, d.image_index, d.extent, space, v.channel);
    v.setSpace(space); // the surface is described as what the mixer wrote
    }
    // The submission carrying this is the recorder's next timeline value.
    const value = d.device.rec.timeline.value + 1;
    var conv_value = s.slot_ready[mix.ids[0]];
    v.slot_read[mix.ids[0]] = value;
    if (mix.count == 2) {
        conv_value = @max(conv_value, s.slot_ready[mix.ids[1]]);
        v.slot_read[mix.ids[1]] = value;
        v.blended += 1;
    }
    v.shown += 1;
    var w: rt_mod.Waits = .{};
    w.items[0] = .{ .semaphore = s.source.timeline().semaphore, .value = conv_value, .stage_mask = .{ .compute_shader = true }, .device_index = 0 };
    w.len = 1;
    return w;
}

fn setSpace(v: *Video, space: gpu.color.Space) void {
    if (v.layer) |l| l.setSpace(space);
    if (v.target) |*t| t.space = space;
}

/// Layer teardown (GPU already idle): give back what we hold, leave the stream.
fn destroyFn(ctx: *anyopaque) void {
    const v: *Video = @ptrCast(@alignCast(ctx));
    const s = v.stream;
    const gpa = s.rt.gpa;
    v.queue.reset(&v.culled, gpa) catch {};
    v.releaseCulled();
    v.culled.deinit(gpa);
    const gctx = &s.device.ctx; // GPU idle (layer teardown)
    if (v.spectrum_fft) |*f| f.deinit(gctx);
    if (v.spectrum_work) |w| gctx.resources.destroy(gctx, .buffer, w);
    v.mixer.deinit(&s.device.ctx);
    if (v.letterbox) |n| n.deinit(); // the layer is gone; so is its item
    if (v.target) |t| {
        s.device.heap.release(t.storage);
        s.device.heap.release(t.sampled);
        gctx.resources.destroy(gctx, .image, t.id);
    }
    s.detach(v);
    gpa.destroy(v);
}

/// The frame this view last drew, read back from the GPU (blocks until the copy is
/// done, ~1 ms). Pixels are the decoded slot: source-encoded RGB, 8- or 16-bit per
/// channel as decoded. Null before the first frame. Caller frees `data`.
pub fn capture(v: *Video, gpa: std.mem.Allocator) !?media.still.Pixels {
    if (v.last_drawn == null) return null;
    const s = v.stream;
    const dev = s.device;
    const ctx = &dev.ctx;
    const img = s.source.pool[v.planned.ids[0]].image;
    const depth: u8 = if (img.format == .r16g16b16a16_unorm) 16 else 8;
    const size = @as(u64, img.extent.width) * img.extent.height * 4 * (depth / 8);
    const buf_id = try ctx.resources.createBuffer(ctx, "video: capture readback", size);
    defer ctx.resources.destroy(ctx, .buffer, buf_id);
    const buf = ctx.resources.get(.buffer, buf_id);
    // The slot is held by this view (shown frame), so it can't be recycled under us;
    // the copy is ordered after the decode's write by the same queue + barrier.
    const cmd = try dev.rec.begin(ctx);
    gpu.barrier(cmd, gpu.Scope.compute_write, .{ .stage = .{ .copy = true }, .access = .{ .transfer_read = true } });
    const b, const off = gpu.Arena.bufferOf(buf.range_);
    cmd.copyImageToBuffer(img.handle, gpu.Image.layout, b, &.{.{
        .buffer_offset = off,
        .buffer_row_length = 0,
        .buffer_image_height = 0,
        .image_subresource = .{ .aspect_mask = .{ .color = true }, .mip_level = 0, .base_array_layer = 0, .layer_count = 1 },
        .image_offset = .{ .x = 0, .y = 0, .z = 0 },
        .image_extent = .{ .width = img.extent.width, .height = img.extent.height, .depth = 1 },
    }});
    try dev.rec.wait(ctx, try dev.rec.submit(ctx, &.{}, &.{}));
    const data = try gpa.dupe(u8, buf.mapped[0..size]);
    // Opaque: alpha of a decoded frame is meaningless.
    if (depth == 8) {
        var i: usize = 3;
        while (i < data.len) : (i += 4) data[i] = 255;
    } else {
        var i: usize = 6;
        while (i < data.len) : (i += 8) std.mem.writeInt(u16, data[i..][0..2], 0xffff, .little);
    }
    return .{ .width = img.extent.width, .height = img.extent.height, .depth = depth, .data = data };
}
