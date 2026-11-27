//! A camera from PipeWire (a `Video/Source` node — the session's default camera,
//! or a named one) as GPU-readable frames.
//!
//! Webcams give packed YUY2 in plain memory (no dma-bufs), so each newest frame
//! is copied once into a mapped GPU buffer slot (a ring: the GPU may still read
//! the previous ones) and the PipeWire buffer goes straight back; a compute
//! shader (`record`) turns it into R'G'B' (sRGB-encoded, as decoded video is), fitted into the consumer's
//! image. Only the newest frame matters: older ones are dropped unread.
//!
//! Negotiation: offer YUY2 at sizes up to 1920×1080 (default 1280×720) and up to
//! 60 fps (default 30) → the producer fixes one → we ask for mappable memory
//! buffers → streaming.
const Camera = @This();
const std = @import("std");
const gpu = @import("gpu");
const pipewire = @import("pipewire");
const pod = pipewire.pod;
const c = @import("c");
const spirv = @import("spirv");
const vk = gpu.vk;
const log = std.log.scoped(.camera);

pub const State = enum { negotiating, streaming, failed };

/// GPU buffer slots for frames (the newest, and ones the GPU may be reading).
const ring = 4;

gpa: std.mem.Allocator,
ctx: *const gpu.Context,
stream: *c.struct_pw_stream,
hook: c.struct_spa_hook = undefined,
state: State = .negotiating,
size: [2]u32 = .{ 0, 0 },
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
    var buf: [2048]u8 align(8) = undefined;
    var b = pod.Builder.init(&buf);
    var params = [_][*c]const c.struct_spa_pod{try b.object(.{ .type = c.SPA_TYPE_OBJECT_Format, .id = c.SPA_PARAM_EnumFormat, .props = &.{
        .{ .key = c.SPA_FORMAT_mediaType, .value = .id(c.SPA_MEDIA_TYPE_video) },
        .{ .key = c.SPA_FORMAT_mediaSubtype, .value = .id(c.SPA_MEDIA_SUBTYPE_raw) },
        .{ .key = c.SPA_FORMAT_VIDEO_format, .value = .id(c.SPA_VIDEO_FORMAT_YUY2) },
        .{ .key = c.SPA_FORMAT_VIDEO_size, .value = .{ .choice = .{ .range = .{ .{ .rectangle = .{ .width = 1280, .height = 720 } }, .{ .rectangle = .{ .width = 1, .height = 1 } }, .{ .rectangle = .{ .width = 1920, .height = 1080 } } } } } },
        .{ .key = c.SPA_FORMAT_VIDEO_framerate, .value = .{ .choice = .{ .range = .{ .{ .fraction = .{ .num = 30, .denom = 1 } }, .{ .fraction = .{ .num = 0, .denom = 1 } }, .{ .fraction = .{ .num = 60, .denom = 1 } } } } } },
    } })};
    if (c.pw_stream_connect(self.stream, c.SPA_DIRECTION_INPUT, c.PW_ID_ANY, c.PW_STREAM_FLAG_AUTOCONNECT | c.PW_STREAM_FLAG_MAP_BUFFERS, &params, 1) < 0) return error.PipeWireConnect;
}

/// The GPU is past every recorded read by now (the caller's frames went first).
pub fn deinit(self: *Camera) void {
    _ = c.pw_stream_disconnect(self.stream);
    c.pw_stream_destroy(self.stream);
    if (self.frames) |f| self.ctx.resources.destroy(self.ctx, .buffer, f);
    for (self.retired.items) |f| self.ctx.resources.destroy(self.ctx, .buffer, f);
    self.retired.deinit(self.gpa);
    gpu.Shader.destroy(self.ctx, self.shader);
}

/// Record converting the newest frame into storage image `dst` (`dst_size`,
/// sRGB-encoded RGBA, as decoded video frames are): fitted, centred, transparent around; the
/// picture mirrored if `mirror` (as a selfie view). Heap bound. False: no frame yet.
pub fn record(self: *const Camera, cmd: vk.CommandBufferProxy, dst: gpu.Heap.Index, dst_size: [2]u32, mirror: bool) bool {
    if (self.seq == 0) return false;
    const f = self.ctx.resources.get(.buffer, self.frames.?);
    gpu.Shader.bindCompute(cmd, self.shader);
    gpu.Heap.push(cmd, &extern struct { src: u64, src_size: [2]u32, stride: u32, dst: u32, dst_size: [2]u32, mirror: u32 }{
        .src = f.address + self.newest * self.slot_bytes,
        .src_size = self.size,
        .stride = self.stride,
        .dst = dst.slot(),
        .dst_size = dst_size,
        .mirror = @intFromBool(mirror),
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
    if (state == c.PW_STREAM_STATE_ERROR) {
        log.err("stream error: {s}", .{if (err != null) std.mem.span(err) else "?"});
        self.state = .failed;
    }
}

fn onParam(data: ?*anyopaque, id: u32, param: [*c]const c.struct_spa_pod) callconv(.c) void {
    const self = from(data);
    if (id != c.SPA_PARAM_Format or param == null) return;
    self.negotiated(pod.Reader.of(param)) catch |e| {
        log.err("negotiation: {t}", .{e});
        self.state = .failed;
    };
}

fn negotiated(self: *Camera, r: pod.Reader) !void {
    const fmt = try (r.prop(c.SPA_FORMAT_VIDEO_format) orelse return error.NoFormat).value.get(u32);
    if (fmt != c.SPA_VIDEO_FORMAT_YUY2) return error.NotYuy2;
    const size = try (r.prop(c.SPA_FORMAT_VIDEO_size) orelse return error.NoSize).value.get(pod.Rectangle);
    self.size = .{ size.width, size.height };
    self.stride = size.width * 2;
    // Slots for this size (a previous set may still be read: retired, not freed).
    if (self.frames) |f| try self.retired.append(self.gpa, f);
    self.slot_bytes = std.mem.alignForward(usize, @as(usize, self.stride) * size.height, 256);
    self.frames = try self.ctx.resources.createBuffer(self.ctx, "capture: camera frames", ring * self.slot_bytes);
    self.seq = 0;
    log.info("camera: YUY2 {d}x{d}", .{ size.width, size.height });
    var buf: [512]u8 align(8) = undefined;
    var b = pod.Builder.init(&buf);
    var params = [_][*c]const c.struct_spa_pod{try b.object(.{ .type = c.SPA_TYPE_OBJECT_ParamBuffers, .id = c.SPA_PARAM_Buffers, .props = &.{
        .{ .key = c.SPA_PARAM_BUFFERS_dataType, .value = .int((1 << c.SPA_DATA_MemPtr) | (1 << c.SPA_DATA_MemFd)) },
    } })};
    _ = c.pw_stream_update_params(self.stream, &params, 1);
    self.state = .streaming;
}

/// The newest buffer into the next slot; every buffer straight back.
fn onProcess(data: ?*anyopaque) callconv(.c) void {
    const self = from(data);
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
}
