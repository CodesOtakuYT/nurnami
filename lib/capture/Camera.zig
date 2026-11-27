//! A camera from PipeWire (a `Video/Source` node — the session's default camera,
//! or a named one) as GPU-readable frames.
//!
//! Webcams give Motion-JPEG (preferred: full HD at 30 fps over USB 2) or packed
//! YUY2, in plain memory (no dma-bufs). A YUY2 frame is copied once into a mapped
//! GPU buffer slot (a ring: the GPU may still read the previous ones); a JPEG is
//! copied out and decoded on a worker thread (CPU: libavcodec), its planes
//! written into the next slot and published to the loop's thread at its next
//! `process`. Every PipeWire buffer goes straight back. A compute
//! shader (`record`) turns it into R'G'B' (sRGB-encoded, as decoded video is), fitted into the consumer's
//! image. Only the newest frame matters: older ones are dropped unread.
//!
//! Negotiation: offer MJPEG then YUY2 at sizes up to 1920×1080 (default full HD)
//! and up to 60 fps (default 30) → the producer fixes one → we ask for mappable
//! memory buffers → first frame → streaming. Then the stream's own state (paused,
//! unconnected: unplugged, node gone), errors and the decode worker's health move
//! it on. Every transition is in `on`; `state` is the one published status.
const Camera = @This();
const std = @import("std");
const gpu = @import("gpu");
const pipewire = @import("pipewire");
const pod = pipewire.pod;
const c = @import("c");
const sys = @import("sys");
const media = @import("media");
const spirv = @import("spirv");
const vk = gpu.vk;
const log = std.log.scoped(.camera);

pub const State = enum {
    negotiating,
    /// Format fixed, buffers asked for; no frame yet.
    awaiting_frames,
    /// Frames arriving.
    streaming,
    /// The producer paused.
    paused,
    /// The camera is gone (unplugged, node removed): no more frames.
    ended,
    /// An error, a decoder that couldn't start, or frames we can't show.
    failed,
};

const Event = union(enum) {
    negotiated,
    frame,
    pw: c.enum_pw_stream_state,
    failed: []const u8,
};

/// The MJPEG worker's report to the loop thread (it never touches `state`).
const Health = enum(u8) { ok, no_decoder, unsupported_frame };
pub const Format = enum(u32) { yuy2 = 0, mjpg = 1 };

/// GPU buffer slots for frames (the newest, and ones the GPU may be reading).
const ring = 4;

gpa: std.mem.Allocator,
ctx: *const gpu.Context,
stream: *c.struct_pw_stream,
hook: c.struct_spa_hook = undefined,
state: State = .negotiating,
size: [2]u32 = .{ 0, 0 },
format: Format = .yuy2,
/// The published frame's chroma subsampling (planar: log2 x, y).
shift: [2]u32 = .{ 1, 0 },
/// MJPEG: the worker decoding frames (and what it hands over).
worker: ?sys.thread.Thread = null,
work_ev: ?sys.EventFd = null,
stop: std.atomic.Value(bool) = .init(false),
health: std.atomic.Value(Health) = .init(.ok),
lock: sys.SpinLock = .{},
/// The newest compressed frame not taken by the worker yet (under `lock`).
pending: std.ArrayList(u8) = .empty,
has_pending: bool = false,
/// Decoded by the worker: slot and its chroma shift, published as `done_seq`.
done_slot: std.atomic.Value(u32) = .init(0),
done_shift: std.atomic.Value(u32) = .init(0),
done_seq: std.atomic.Value(u64) = .init(0),
/// The worker's next slot (it owns it).
write_slot: usize = 0,
stride: u32 = 0,
/// Frame slots (allocated on negotiation, `slot_bytes` each).
frames: ?gpu.Resources.BufferId = null,
slot_bytes: usize = 0,
/// Retired buffers (renegotiated): freed with the camera.
retired: std.ArrayList(gpu.Resources.BufferId) = .empty,
/// The slot holding the newest frame, and its sequence number (0: none yet).
newest: usize = 0,
seq: u64 = 0,
shader: gpu.Shader.Ref,
/// Called (on the loop's thread) when a new frame is in.
on_frame: ?struct { ctx: *anyopaque, f: *const fn (*anyopaque) void } = null,

/// In place (listeners point at `self`). `target`: a node name or serial (null:
/// the default camera).
pub fn init(self: *Camera, gpa: std.mem.Allocator, ctx: *const gpu.Context, core: pipewire.Core, target: ?[:0]const u8) !void {
    self.* = .{ .gpa = gpa, .ctx = ctx, .stream = undefined, .shader = try gpu.Shader.create(ctx, spirv.@"yuy2.comp") };
    errdefer gpu.Shader.destroy(ctx, self.shader);
    const props = c.pw_properties_new(c.PW_KEY_MEDIA_TYPE, "Video", c.PW_KEY_MEDIA_CATEGORY, "Capture", c.PW_KEY_MEDIA_ROLE, "Camera", @as(?*anyopaque, null));
    if (target) |t| _ = c.pw_properties_set(props, c.PW_KEY_TARGET_OBJECT, t.ptr);
    self.stream = c.pw_stream_new(core.core, "nurnami camera", props) orelse return error.PipeWire;
    c.pw_stream_add_listener(self.stream, &self.hook, &events, self);
    var buf: [4096]u8 align(8) = undefined;
    var b = pod.Builder.init(&buf);
    const size: pod.Prop = .{ .key = c.SPA_FORMAT_VIDEO_size, .value = .{ .choice = .{ .range = .{ .{ .rectangle = .{ .width = 1920, .height = 1080 } }, .{ .rectangle = .{ .width = 1, .height = 1 } }, .{ .rectangle = .{ .width = 1920, .height = 1080 } } } } } };
    const rate: pod.Prop = .{ .key = c.SPA_FORMAT_VIDEO_framerate, .value = .{ .choice = .{ .range = .{ .{ .fraction = .{ .num = 30, .denom = 1 } }, .{ .fraction = .{ .num = 0, .denom = 1 } }, .{ .fraction = .{ .num = 60, .denom = 1 } } } } } };
    var params = [_][*c]const c.struct_spa_pod{
        try b.object(.{ .type = c.SPA_TYPE_OBJECT_Format, .id = c.SPA_PARAM_EnumFormat, .props = &.{
            .{ .key = c.SPA_FORMAT_mediaType, .value = .id(c.SPA_MEDIA_TYPE_video) },
            .{ .key = c.SPA_FORMAT_mediaSubtype, .value = .id(c.SPA_MEDIA_SUBTYPE_mjpg) },
            size,
            rate,
        } }),
        try b.object(.{ .type = c.SPA_TYPE_OBJECT_Format, .id = c.SPA_PARAM_EnumFormat, .props = &.{
            .{ .key = c.SPA_FORMAT_mediaType, .value = .id(c.SPA_MEDIA_TYPE_video) },
            .{ .key = c.SPA_FORMAT_mediaSubtype, .value = .id(c.SPA_MEDIA_SUBTYPE_raw) },
            .{ .key = c.SPA_FORMAT_VIDEO_format, .value = .id(c.SPA_VIDEO_FORMAT_YUY2) },
            size,
            rate,
        } }),
    };
    if (c.pw_stream_connect(self.stream, c.SPA_DIRECTION_INPUT, c.PW_ID_ANY, c.PW_STREAM_FLAG_AUTOCONNECT | c.PW_STREAM_FLAG_MAP_BUFFERS, &params, params.len) < 0) return error.PipeWireConnect;
}

/// The GPU is past every recorded read by now (the caller's frames went first).
pub fn deinit(self: *Camera) void {
    _ = c.pw_stream_disconnect(self.stream);
    c.pw_stream_destroy(self.stream);
    self.stopWorker();
    self.pending.deinit(self.gpa);
    if (self.frames) |f| self.ctx.resources.destroy(self.ctx, .buffer, f);
    for (self.retired.items) |f| self.ctx.resources.destroy(self.ctx, .buffer, f);
    self.retired.deinit(self.gpa);
    gpu.Shader.destroy(self.ctx, self.shader);
}

/// Record converting the newest frame into storage image `dst` (`dst_size`,
/// sRGB-encoded RGBA, as decoded video frames are): fitted, centred, transparent around; the
/// picture mirrored if `mirror` (as a selfie view). Heap bound. False: no frame yet.
pub fn record(self: *const Camera, cmd: vk.CommandBufferProxy, dst: gpu.Heap.Index, dst_size: [2]u32, mirror: bool) bool {
    return self.recordAs(cmd, dst, dst_size, mirror, false);
}

/// As `record`, in linear light if `linear` (for drawing as an image, and an
/// encoder told so).
pub fn recordAs(self: *const Camera, cmd: vk.CommandBufferProxy, dst: gpu.Heap.Index, dst_size: [2]u32, mirror: bool, linear: bool) bool {
    if (self.seq == 0) return false;
    const f = self.ctx.resources.get(.buffer, self.frames.?);
    gpu.Shader.bindCompute(cmd, self.shader);
    const w = self.size[0];
    const h = self.size[1];
    const cw = (w + (@as(u32, 1) << @intCast(self.shift[0])) - 1) >> @intCast(self.shift[0]);
    const ch = (h + (@as(u32, 1) << @intCast(self.shift[1])) - 1) >> @intCast(self.shift[1]);
    gpu.Heap.push(cmd, &extern struct { src: u64, src_size: [2]u32, stride: u32, dst: u32, dst_size: [2]u32, mirror: u32, planar: u32, shift: [2]u32, chroma_stride: u32, u_off: u32, v_off: u32, linear: u32 }{
        .src = f.address + self.newest * self.slot_bytes,
        .src_size = self.size,
        .stride = if (self.format == .mjpg) w else self.stride,
        .dst = dst.slot(),
        .dst_size = dst_size,
        .mirror = @intFromBool(mirror),
        .planar = @intFromBool(self.format == .mjpg),
        .shift = self.shift,
        .chroma_stride = cw,
        .u_off = w * h,
        .v_off = w * h + cw * ch,
        .linear = @intFromBool(linear),
    });
    cmd.dispatch((dst_size[0] + 15) / 16, (dst_size[1] + 7) / 8, 1);
    return true;
}

fn from(data: ?*anyopaque) *Camera {
    return @ptrCast(@alignCast(data));
}

const events: c.struct_pw_stream_events = .{
    .version = c.PW_VERSION_STREAM_EVENTS,
    .param_changed = onParam,
    .process = onProcess,
    .state_changed = onState,
};

fn onState(data: ?*anyopaque, _: c.enum_pw_stream_state, state: c.enum_pw_stream_state, err: [*c]const u8) callconv(.c) void {
    const self = from(data);
    if (state == c.PW_STREAM_STATE_ERROR) log.err("stream error: {s}", .{if (err != null) std.mem.span(err) else "?"});
    self.on(.{ .pw = state });
}

/// The state machine: every change of `state` happens here (the loop's thread).
fn on(self: *Camera, ev: Event) void {
    const before = self.state;
    if (before == .failed or before == .ended) return; // final
    self.state = switch (ev) {
        .failed => |why| blk: {
            log.err("camera: {s}", .{why});
            break :blk .failed;
        },
        .negotiated => .awaiting_frames,
        .frame => switch (before) {
            .awaiting_frames, .paused, .streaming => .streaming,
            else => before,
        },
        .pw => |s| switch (s) {
            c.PW_STREAM_STATE_ERROR => .failed,
            c.PW_STREAM_STATE_UNCONNECTED => if (before == .negotiating) before else .ended,
            c.PW_STREAM_STATE_PAUSED => if (before == .streaming) .paused else before,
            else => before,
        },
    };
    if (self.state != before) log.info("camera: {t} → {t}", .{ before, self.state });
}

fn onParam(data: ?*anyopaque, id: u32, param: [*c]const c.struct_spa_pod) callconv(.c) void {
    const self = from(data);
    if (id != c.SPA_PARAM_Format or param == null) return;
    self.negotiated(pod.Reader.of(param)) catch |e| self.on(.{ .failed = @errorName(e) });
}

fn negotiated(self: *Camera, r: pod.Reader) !void {
    const sub = try (r.prop(c.SPA_FORMAT_mediaSubtype) orelse return error.NoFormat).value.get(u32);
    if (sub == c.SPA_MEDIA_SUBTYPE_mjpg) {
        self.format = .mjpg;
    } else {
        const fmt = try (r.prop(c.SPA_FORMAT_VIDEO_format) orelse return error.NoFormat).value.get(u32);
        if (fmt != c.SPA_VIDEO_FORMAT_YUY2) return error.NotYuy2;
        self.format = .yuy2;
        self.shift = .{ 1, 0 };
    }
    const size = try (r.prop(c.SPA_FORMAT_VIDEO_size) orelse return error.NoSize).value.get(pod.Rectangle);
    self.stopWorker(); // a renegotiation: the old one may write old slots
    self.size = .{ size.width, size.height };
    self.stride = size.width * 2;
    // Slots for this size (a previous set may still be read: retired, not freed).
    // Big enough for YUY2 or planar 4:2:2 (both two bytes a pixel).
    if (self.frames) |f| try self.retired.append(self.gpa, f);
    self.slot_bytes = std.mem.alignForward(usize, @as(usize, self.stride) * size.height, 256);
    self.frames = try self.ctx.resources.createBuffer(self.ctx, "capture: camera frames", ring * self.slot_bytes);
    self.seq = 0;
    self.newest = 0;
    self.write_slot = 1;
    self.done_seq.store(0, .release);
    if (self.format == .mjpg) {
        self.stop.store(false, .release);
        self.health.store(.ok, .release);
        self.work_ev = try sys.EventFd.init();
        errdefer {
            self.work_ev.?.deinit();
            self.work_ev = null;
        }
        self.worker = try sys.thread.spawn("camera", work, .{self});
    }
    log.info("camera: {t} {d}x{d}", .{ self.format, size.width, size.height });
    var buf: [512]u8 align(8) = undefined;
    var b = pod.Builder.init(&buf);
    var params = [_][*c]const c.struct_spa_pod{try b.object(.{ .type = c.SPA_TYPE_OBJECT_ParamBuffers, .id = c.SPA_PARAM_Buffers, .props = &.{
        .{ .key = c.SPA_PARAM_BUFFERS_dataType, .value = .int((1 << c.SPA_DATA_MemPtr) | (1 << c.SPA_DATA_MemFd)) },
    } })};
    _ = c.pw_stream_update_params(self.stream, &params, 1);
    self.on(.negotiated);
}

fn stopWorker(self: *Camera) void {
    const t = self.worker orelse return;
    self.stop.store(true, .release);
    self.work_ev.?.poke();
    t.join();
    self.work_ev.?.deinit();
    self.worker = null;
    self.work_ev = null;
}

/// The decode thread: the newest JPEG handed over → planes into its next slot,
/// published (`done_*`) for the loop's thread.
fn work(self: *Camera) void {
    var jpeg = media.Jpeg.init(self.gpa) catch |e| {
        log.err("no MJPEG decoder: {t}", .{e});
        self.health.store(.no_decoder, .release);
        return;
    };
    defer jpeg.deinit();
    var mine: std.ArrayList(u8) = .empty;
    defer mine.deinit(self.gpa);
    var ring_loop = sys.Loop.init(2);
    defer ring_loop.deinit();
    var n: u64 = 0;
    while (!self.stop.load(.acquire)) {
        self.work_ev.?.wait(&ring_loop);
        if (self.stop.load(.acquire)) break;
        {
            self.lock.lock();
            defer self.lock.unlock();
            if (!self.has_pending) continue;
            std.mem.swap(std.ArrayList(u8), &mine, &self.pending);
            self.has_pending = false;
        }
        const p = jpeg.decode(mine.items) catch continue;
        if (p.width != self.size[0] or p.height != self.size[1]) continue;
        const cw = (p.width + (@as(u32, 1) << p.shift[0]) - 1) >> p.shift[0];
        const ch = (p.height + (@as(u32, 1) << p.shift[1]) - 1) >> p.shift[1];
        if (@as(usize, p.width) * p.height + 2 * @as(usize, cw) * ch > self.slot_bytes) {
            // Wider chroma than 4:2:2 (4:4:4 JPEG): every frame would be dropped.
            self.health.store(.unsupported_frame, .release);
            return;
        }
        const slot = self.write_slot;
        const dst = self.ctx.resources.get(.buffer, self.frames.?).mapped[slot * self.slot_bytes ..];
        // Tightly packed planes: Y, then Cb, then Cr.
        for (0..p.height) |y| @memcpy(dst[y * p.width ..][0..p.width], p.planes[0][y * p.strides[0] ..][0..p.width]);
        const uo = @as(usize, p.width) * p.height;
        for (0..ch) |y| {
            @memcpy(dst[uo + y * cw ..][0..cw], p.planes[1][y * p.strides[1] ..][0..cw]);
            @memcpy(dst[uo + cw * ch + y * cw ..][0..cw], p.planes[2][y * p.strides[2] ..][0..cw]);
        }
        self.write_slot = (slot + 1) % ring;
        n += 1;
        self.done_slot.store(@intCast(slot), .release);
        self.done_shift.store(@as(u32, p.shift[0]) | (@as(u32, p.shift[1]) << 8), .release);
        self.done_seq.store(n, .release);
    }
}

/// The newest buffer into the next slot (MJPEG: to the worker); every buffer
/// straight back.
fn onProcess(data: ?*anyopaque) callconv(.c) void {
    const self = from(data);
    // A frame the worker finished since: shown from now on.
    if (self.format == .mjpg) {
        switch (self.health.load(.acquire)) {
            .ok => {},
            .no_decoder => self.on(.{ .failed = "no MJPEG decoder" }),
            .unsupported_frame => self.on(.{ .failed = "MJPEG frames with unsupported chroma (4:4:4)" }),
        }
        const done = self.done_seq.load(.acquire);
        if (done != 0 and done != self.seq) {
            self.newest = self.done_slot.load(.acquire);
            const sh = self.done_shift.load(.acquire);
            self.shift = .{ sh & 0xff, sh >> 8 };
            self.seq = done;
            self.on(.frame);
            if (self.on_frame) |cb| cb.f(cb.ctx);
        }
    }
    var newest: ?*c.struct_pw_buffer = null;
    while (c.pw_stream_dequeue_buffer(self.stream)) |pwb| {
        if (newest) |old| _ = c.pw_stream_queue_buffer(self.stream, old);
        newest = pwb;
    }
    const pwb = newest orelse return;
    defer _ = c.pw_stream_queue_buffer(self.stream, pwb);
    const frames = self.frames orelse return;
    const d = &pwb.*.buffer.*.datas[0];
    if (d.data == null or d.chunk.*.size == 0) return;
    if (self.format == .mjpg) {
        const src: [*]const u8 = @as([*]const u8, @ptrCast(d.data.?)) + d.chunk.*.offset;
        self.lock.lock();
        defer self.lock.unlock();
        self.pending.clearRetainingCapacity();
        self.pending.appendSlice(self.gpa, src[0..d.chunk.*.size]) catch return;
        self.has_pending = true;
        self.work_ev.?.poke();
        return;
    }
    const stride: u32 = if (d.chunk.*.stride > 0) @intCast(d.chunk.*.stride) else self.stride;
    const rows = self.size[1];
    const need = @as(usize, stride) * rows;
    if (d.chunk.*.size < need or stride < self.size[0] * 2) return;
    const src: [*]const u8 = @as([*]const u8, @ptrCast(d.data.?)) + d.chunk.*.offset;
    const slot = (self.newest + 1) % ring;
    const dst = self.ctx.resources.get(.buffer, frames).mapped[slot * self.slot_bytes ..][0 .. @as(usize, self.stride) * rows];
    // Marshal into the GPU's memory, tightly packed.
    for (0..rows) |y| @memcpy(dst[y * self.stride ..][0..self.stride], src[y * stride ..][0..self.stride]);
    self.newest = slot;
    self.seq += 1;
    self.on(.frame);
    if (self.on_frame) |cb| cb.f(cb.ctx);
}

test "camera: YUY2 converted on the GPU — limited-range grey and colour, fitted, mirrored" {
    const gpa = std.testing.allocator;
    var single: gpu.Single = undefined;
    try single.init(gpa, .{});
    defer single.deinit(gpa);
    const ctx = &single.ctx;
    var heap = try gpu.Heap.init(ctx, gpa);
    defer heap.deinit(ctx, gpa);
    var rec = try gpu.Recorder.init(ctx, gpa, ctx.main);
    defer rec.deinit(ctx);
    // A camera without a stream: just its frames and shader.
    var cam: Camera = .{ .gpa = gpa, .ctx = ctx, .stream = undefined, .shader = try gpu.Shader.create(ctx, spirv.@"yuy2.comp") };
    defer gpu.Shader.destroy(ctx, cam.shader);
    // 4×2 source: left half mid-grey (Y 126 → 0.5 sRGB), right half pure-ish red.
    cam.size = .{ 4, 2 };
    cam.stride = 8;
    cam.slot_bytes = 256;
    cam.frames = try ctx.resources.createBuffer(ctx, "test: camera", ring * 256);
    defer ctx.resources.destroy(ctx, .buffer, cam.frames.?);
    const row = [_]u8{ 126, 128, 126, 128, 81, 90, 81, 240 }; // grey pair, red pair (BT.601 limited)
    const m = ctx.resources.get(.buffer, cam.frames.?).mapped;
    @memcpy(m[0..8], &row);
    @memcpy(m[8..16], &row);
    cam.newest = 0;
    cam.seq = 1;
    // Into an 8×4 image: the 2:1 picture fills it; mirrored: red on the left.
    const W = 8;
    const H = 4;
    const id = try ctx.resources.createImage(ctx, "test: camera out", .{ .format = .r16g16b16a16_sfloat, .extent = .{ .width = W, .height = H }, .usage = .{ .storage = true, .sampled = true }, .tiling = .host });
    defer ctx.resources.destroy(ctx, .image, id);
    const img = ctx.resources.get(.image, id);
    const st = try heap.image(ctx, .storage, img.handle, img.format);
    defer heap.release(st);
    const cmd = try rec.begin(ctx);
    heap.bind(cmd);
    try std.testing.expect(cam.record(cmd, st, .{ W, H }, true));
    try rec.wait(ctx, try rec.submit(ctx, &.{}, &.{}));
    var px: [W * H][4]f16 = undefined;
    try img.readback(ctx, std.mem.sliceAsBytes(&px));
    std.debug.print("camera: a {d:.2} left {d:.3} {d:.3} {d:.3}, right {d:.3} {d:.3} {d:.3}\n", .{ @as(f32, px[1][3]), @as(f32, px[1][0]), @as(f32, px[1][1]), @as(f32, px[1][2]), @as(f32, px[6][0]), @as(f32, px[6][1]), @as(f32, px[6][2]) });
    // Right (mirrored from the left): grey, 0.5 encoded in all channels.
    for (0..3) |ch| try std.testing.expectApproxEqAbs(@as(f32, 0.5), @as(f32, px[6][ch]), 0.01);
    // Left: red.
    try std.testing.expect(px[1][0] > 0.8 and px[1][1] < 0.05 and px[1][2] < 0.05);
    try std.testing.expectEqual(@as(f32, 1), @as(f32, px[1][3]));
    // A decoded JPEG (planar 4:2:2, full range): Y 200, neutral chroma → 200/255 grey.
    cam.format = .mjpg;
    cam.shift = .{ 1, 0 };
    @memset(m[0..8], 200); // Y 4×2
    @memset(m[8..16], 128); // Cb, Cr 2×2 each
    const cmd2 = try rec.begin(ctx);
    heap.bind(cmd2);
    try std.testing.expect(cam.record(cmd2, st, .{ W, H }, false));
    try rec.wait(ctx, try rec.submit(ctx, &.{}, &.{}));
    try img.readback(ctx, std.mem.sliceAsBytes(&px));
    try std.testing.expectApproxEqAbs(@as(f32, 200.0 / 255.0), @as(f32, px[3][0]), 0.005);
    try std.testing.expectApproxEqAbs(@as(f32, 200.0 / 255.0), @as(f32, px[3][2]), 0.005);
}
