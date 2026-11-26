//! A screen (or window) from the screencast portal as GPU images, zero copy.
//!
//! A PipeWire video stream on the portal's remote, negotiated for dma-bufs with the
//! DRM modifiers our GPU can sample. Each PipeWire buffer is imported into Vulkan
//! once (`gpu.Image` .import) and reused. Frames are offered newest-first: a frame
//! the consumer didn't take before the next arrived goes straight back to the
//! producer. The consumer reads a taken frame on the GPU after `Frame.wait` (the
//! producer's write fence, from the dma-buf's implicit sync) and reports the GPU
//! point after which the buffer may go back (`release`); buffers return to the
//! producer when that point completes — no CPU waits.
//!
//! Negotiation is a state machine: offer formats × modifiers → the producer picks a
//! format; if it left the modifier open (DONT_FIXATE) we fixate one and re-offer →
//! fixed format → we ask for dma-buf buffers → streaming.
const Screen = @This();
const std = @import("std");
const gpu = @import("gpu");
const sys = @import("sys");
const pipewire = @import("pipewire");
const formats = @import("formats");
const c = @import("c");
const vk = gpu.vk;
const log = std.log.scoped(.capture);

pub const State = enum { negotiating, fixating, streaming, failed };

pub const Frame = struct {
    image: *const gpu.Image,
    /// Wait for the producer's write before reading `image` (sync_file semaphore).
    wait: vk.SemaphoreSubmitInfo,
    /// Monotonic ns when the frame arrived.
    at_ns: i64,
    slot: usize,
};

const max_buffers = 16;

const Slot = struct {
    pw: ?*c.struct_pw_buffer = null,
    image: ?gpu.Image = null,
    /// Taken by the consumer; back to the producer once `done` reaches `value`.
    held: ?struct { timeline: *const gpu.Timeline, value: u64 } = null,
    /// Producer-write fence semaphore for the frame in this slot.
    fence: ?gpu.SyncFileSemaphore = null,
};

gpa: std.mem.Allocator,
ctx: *const gpu.Context,
stream: *c.struct_pw_stream,
hook: c.struct_spa_hook = undefined,
state: State = .negotiating,
format: vk.Format = .undefined,
extent: vk.Extent2D = .{ .width = 0, .height = 0 },
modifier: u64 = 0,
slots: [max_buffers]Slot = @splat(.{}),
/// Newest frame not yet taken.
latest: ?usize = null,
/// Modifiers offered per format (ours, for sampling).
mods_bgra: []u64,
mods_rgba: []u64,
frames: u64 = 0,
dropped: u64 = 0,

/// In place (listeners point at `self`). `node`: the portal stream's node id.
pub fn init(self: *Screen, gpa: std.mem.Allocator, ctx: *const gpu.Context, core: pipewire.Core, node: u32) !void {
    const usage: vk.FormatFeatureFlags2 = .{ .sampled_image_bit = true, .transfer_src_bit = true };
    self.* = .{
        .gpa = gpa,
        .ctx = ctx,
        .stream = undefined,
        .mods_bgra = try gpu.Image.supportedModifiers(ctx, gpa, .b8g8r8a8_unorm, usage),
        .mods_rgba = try gpu.Image.supportedModifiers(ctx, gpa, .r8g8b8a8_unorm, usage),
    };
    const props = c.pw_properties_new(c.PW_KEY_MEDIA_TYPE, "Video", c.PW_KEY_MEDIA_CATEGORY, "Capture", c.PW_KEY_MEDIA_ROLE, "Screen", @as(?*anyopaque, null));
    self.stream = c.pw_stream_new(core.core, "nurnami capture", props) orelse return error.PipeWire;
    c.pw_stream_add_listener(self.stream, &self.hook, &events, self);

    var buf: [8192]u8 align(8) = undefined;
    var b: c.struct_spa_pod_builder = .{ .data = &buf, .size = buf.len };
    var params: [4][*c]const c.struct_spa_pod = undefined;
    const n = self.offer(&b, &params, null);
    if (c.pw_stream_connect(self.stream, c.SPA_DIRECTION_INPUT, node, c.PW_STREAM_FLAG_AUTOCONNECT, &params, @intCast(n)) < 0) return error.PipeWireConnect;
}

pub fn deinit(self: *Screen) void {
    _ = c.pw_stream_disconnect(self.stream);
    for (&self.slots) |*s| self.dropSlot(s);
    c.pw_stream_destroy(self.stream);
    self.gpa.free(self.mods_bgra);
    self.gpa.free(self.mods_rgba);
}

/// EnumFormat params: each 8-bit RGB layout we can sample, with our modifiers (or
/// exactly `fixed` once the producer left the choice to us).
fn offer(self: *Screen, b: *c.struct_spa_pod_builder, out: *[4][*c]const c.struct_spa_pod, fixed: ?struct { spa: u32, modifier: u64 }) usize {
    const layouts = [_]struct { spa: u32, mods: []const u64 }{
        .{ .spa = formats.byDrm(formats.c.DRM_FORMAT_XRGB8888).?.spa.?, .mods = self.mods_bgra },
        .{ .spa = formats.byDrm(formats.c.DRM_FORMAT_ARGB8888).?.spa.?, .mods = self.mods_bgra },
        .{ .spa = formats.byDrm(formats.c.DRM_FORMAT_XBGR8888).?.spa.?, .mods = self.mods_rgba },
        .{ .spa = formats.byDrm(formats.c.DRM_FORMAT_ABGR8888).?.spa.?, .mods = self.mods_rgba },
    };
    var n: usize = 0;
    for (layouts) |l| {
        if (fixed) |f| if (f.spa != l.spa) continue;
        var frame: c.struct_spa_pod_frame = undefined;
        var choice: c.struct_spa_pod_frame = undefined;
        _ = c.spa_pod_builder_push_object(b, &frame, c.SPA_TYPE_OBJECT_Format, c.SPA_PARAM_EnumFormat);
        _ = c.spa_pod_builder_prop(b, c.SPA_FORMAT_mediaType, 0);
        _ = c.spa_pod_builder_id(b, c.SPA_MEDIA_TYPE_video);
        _ = c.spa_pod_builder_prop(b, c.SPA_FORMAT_mediaSubtype, 0);
        _ = c.spa_pod_builder_id(b, c.SPA_MEDIA_SUBTYPE_raw);
        _ = c.spa_pod_builder_prop(b, c.SPA_FORMAT_VIDEO_format, 0);
        _ = c.spa_pod_builder_id(b, l.spa);
        // Modifiers: a choice the producer may leave open (DONT_FIXATE) until we fix it.
        if (fixed) |f| {
            _ = c.spa_pod_builder_prop(b, c.SPA_FORMAT_VIDEO_modifier, c.SPA_POD_PROP_FLAG_MANDATORY);
            _ = c.spa_pod_builder_long(b, @bitCast(f.modifier));
        } else {
            _ = c.spa_pod_builder_prop(b, c.SPA_FORMAT_VIDEO_modifier, c.SPA_POD_PROP_FLAG_MANDATORY | c.SPA_POD_PROP_FLAG_DONT_FIXATE);
            _ = c.spa_pod_builder_push_choice(b, &choice, c.SPA_CHOICE_Enum, 0);
            _ = c.spa_pod_builder_long(b, @bitCast(l.mods[0])); // default
            for (l.mods) |m| _ = c.spa_pod_builder_long(b, @bitCast(m));
            _ = c.spa_pod_builder_pop(b, &choice);
        }
        _ = c.spa_pod_builder_prop(b, c.SPA_FORMAT_VIDEO_size, 0);
        _ = c.spa_pod_builder_push_choice(b, &choice, c.SPA_CHOICE_Range, 0);
        _ = c.spa_pod_builder_rectangle(b, 1920, 1080);
        _ = c.spa_pod_builder_rectangle(b, 1, 1);
        _ = c.spa_pod_builder_rectangle(b, 16384, 16384);
        _ = c.spa_pod_builder_pop(b, &choice);
        _ = c.spa_pod_builder_prop(b, c.SPA_FORMAT_VIDEO_framerate, 0);
        _ = c.spa_pod_builder_push_choice(b, &choice, c.SPA_CHOICE_Range, 0);
        _ = c.spa_pod_builder_fraction(b, 60, 1);
        _ = c.spa_pod_builder_fraction(b, 0, 1);
        _ = c.spa_pod_builder_fraction(b, 1000, 1);
        _ = c.spa_pod_builder_pop(b, &choice);
        out[n] = @ptrCast(@alignCast(c.spa_pod_builder_pop(b, &frame)));
        n += 1;
    }
    return n;
}

const events: c.struct_pw_stream_events = .{
    .version = c.PW_VERSION_STREAM_EVENTS,
    .param_changed = onParam,
    .add_buffer = onAddBuffer,
    .remove_buffer = onRemoveBuffer,
    .process = onProcess,
    .state_changed = onState,
};

fn from(data: ?*anyopaque) *Screen {
    return @ptrCast(@alignCast(data));
}

fn onState(data: ?*anyopaque, _: c.enum_pw_stream_state, state: c.enum_pw_stream_state, err: [*c]const u8) callconv(.c) void {
    const self = from(data);
    if (state == c.PW_STREAM_STATE_ERROR) {
        log.err("stream error: {s}", .{if (err != null) std.mem.span(err) else "?"});
        self.state = .failed;
    }
}

/// The negotiated format: fixate the modifier if left open, else ask for dma-bufs.
fn onParam(data: ?*anyopaque, id: u32, param: [*c]const c.struct_spa_pod) callconv(.c) void {
    const self = from(data);
    if (id != c.SPA_PARAM_Format or param == null) return;
    const obj: *const c.struct_spa_pod_object = @ptrCast(@alignCast(param));

    const fmt_prop = c.spa_pod_object_find_prop(obj, null, c.SPA_FORMAT_VIDEO_format) orelse return self.fail("no format");
    var spa_fmt: u32 = 0;
    _ = c.spa_pod_get_id(&fmt_prop.*.value, &spa_fmt);
    const row = formats.bySpa(spa_fmt) orelse return self.fail("unknown format");
    const size_prop = c.spa_pod_object_find_prop(obj, null, c.SPA_FORMAT_VIDEO_size) orelse return self.fail("no size");
    var size: c.struct_spa_rectangle = .{ .width = 0, .height = 0 };
    _ = c.spa_pod_get_rectangle(&size_prop.*.value, &size);
    const mod_prop = c.spa_pod_object_find_prop(obj, null, c.SPA_FORMAT_VIDEO_modifier) orelse return self.fail("no modifier: not a dma-buf format");

    var buf: [8192]u8 align(8) = undefined;
    var b: c.struct_spa_pod_builder = .{ .data = &buf, .size = buf.len };
    if (mod_prop.*.flags & c.SPA_POD_PROP_FLAG_DONT_FIXATE != 0) {
        // The producer left the modifier to us: fix the first candidate and re-offer.
        var n_vals: u32 = 0;
        var choice: u32 = 0;
        const vals: [*]const i64 = @ptrCast(@alignCast(c.spa_pod_get_values(&mod_prop.*.value, &n_vals, &choice)));
        const m: u64 = @bitCast(vals[0]);
        log.debug("fixating {s} modifier 0x{x} (of {d})", .{ row.name, m, n_vals });
        var params: [4][*c]const c.struct_spa_pod = undefined;
        const n = self.offer(&b, &params, .{ .spa = spa_fmt, .modifier = m });
        _ = c.pw_stream_update_params(self.stream, &params, @intCast(n));
        self.state = .fixating;
        return;
    }
    var modifier: i64 = 0;
    _ = c.spa_pod_get_long(&mod_prop.*.value, &modifier);
    self.format = row.vk;
    self.extent = .{ .width = size.width, .height = size.height };
    self.modifier = @bitCast(modifier);
    log.info("negotiated {s} {d}x{d} modifier 0x{x}", .{ row.name, size.width, size.height, self.modifier });

    // Buffers: dma-buf only.
    var frame: c.struct_spa_pod_frame = undefined;
    _ = c.spa_pod_builder_push_object(&b, &frame, c.SPA_TYPE_OBJECT_ParamBuffers, c.SPA_PARAM_Buffers);
    _ = c.spa_pod_builder_prop(&b, c.SPA_PARAM_BUFFERS_dataType, 0);
    _ = c.spa_pod_builder_int(&b, 1 << c.SPA_DATA_DmaBuf);
    const bufs: [*c]const c.struct_spa_pod = @ptrCast(@alignCast(c.spa_pod_builder_pop(&b, &frame)));
    var params = [_][*c]const c.struct_spa_pod{bufs};
    _ = c.pw_stream_update_params(self.stream, &params, 1);
    self.state = .streaming;
}

fn onAddBuffer(data: ?*anyopaque, pwb: [*c]c.struct_pw_buffer) callconv(.c) void {
    const self = from(data);
    for (&self.slots) |*s| if (s.pw == null) {
        s.* = .{ .pw = pwb };
        pwb.*.user_data = s;
        return;
    };
    self.fail("more buffers than slots");
}

fn onRemoveBuffer(data: ?*anyopaque, pwb: [*c]c.struct_pw_buffer) callconv(.c) void {
    const self = from(data);
    const s: *Slot = @ptrCast(@alignCast(pwb.*.user_data));
    self.dropSlot(s);
}

fn dropSlot(self: *Screen, s: *Slot) void {
    // Still being read by the consumer: freed when its GPU work passes (no wait).
    if (s.image) |img| {
        if (s.held) |h| self.ctx.retire.after(h.timeline, h.value, .{ .image = img }) else {
            var x = img;
            x.deinit(self.ctx);
        }
    }
    if (s.fence) |*f| f.deinit(self.ctx);
    if (self.latest) |l| if (&self.slots[l] == s) {
        self.latest = null;
    };
    s.* = .{};
}

/// Newest buffer wins; an untaken older one goes straight back.
fn onProcess(data: ?*anyopaque) callconv(.c) void {
    const self = from(data);
    self.recycle();
    while (c.pw_stream_dequeue_buffer(self.stream)) |pwb| {
        const s: *Slot = @ptrCast(@alignCast(pwb.*.user_data));
        const d = &pwb.*.buffer.*.datas[0];
        if (d.type != c.SPA_DATA_DmaBuf or d.chunk.*.size == 0) {
            _ = c.pw_stream_queue_buffer(self.stream, pwb);
            continue;
        }
        if (self.latest) |old| {
            _ = c.pw_stream_queue_buffer(self.stream, self.slots[old].pw);
            self.dropped += 1;
        }
        self.latest = (@intFromPtr(s) - @intFromPtr(&self.slots)) / @sizeOf(Slot);
        self.frames += 1;
    }
}

/// Return buffers whose consumer GPU work is done (non-blocking).
pub fn recycle(self: *Screen) void {
    for (&self.slots) |*s| if (s.held) |h| {
        const done = self.ctx.device.getSemaphoreCounterValue(h.timeline.semaphore) catch continue;
        if (done < h.value) continue;
        s.held = null;
        _ = c.pw_stream_queue_buffer(self.stream, s.pw);
    };
}

/// The newest frame since the last take, if any. Read it on the GPU after
/// `frame.wait`, then `release` it with the point after which it isn't read.
pub fn take(self: *Screen) !?Frame {
    const i = self.latest orelse return null;
    self.latest = null;
    const s = &self.slots[i];
    const buf = s.pw.?.*.buffer;
    if (s.image == null) {
        // First time we see this buffer: import its planes.
        var planes: [4]@typeInfo(@FieldType(gpu.Image.Import, "planes")).pointer.child = undefined;
        const n = buf.*.n_datas;
        for (0..n) |p| planes[p] = .{ .offset = buf.*.datas[p].chunk.*.offset, .stride = @intCast(buf.*.datas[p].chunk.*.stride) };
        s.image = try gpu.Image.init(self.ctx, .{
            .format = self.format,
            .extent = self.extent,
            .usage = .{ .sampled = true, .transfer_src = true },
            .tiling = .{ .import = .{ .fd = @intCast(buf.*.datas[0].fd), .modifier = self.modifier, .planes = planes[0..n] } },
        });
        s.fence = try gpu.SyncFileSemaphore.init(self.ctx);
    }
    // Implicit sync → explicit: wait for the producer's writes to this buffer.
    const fence = try sys.dmabuf.exportReadFence(@intCast(buf.*.datas[0].fd));
    try s.fence.?.importSyncFile(self.ctx, fence);
    return .{ .image = &s.image.?, .wait = s.fence.?.wait(.{ .compute_shader = true, .copy = true }), .at_ns = sys.time.monotonicNs(), .slot = i };
}

/// The consumer's GPU reads of `frame` finish at `value` on `timeline`; the buffer
/// goes back to the producer after that.
pub fn release(self: *Screen, frame: Frame, timeline: *const gpu.Timeline, value: u64) void {
    self.slots[frame.slot].held = .{ .timeline = timeline, .value = value };
}

fn fail(self: *Screen, why: []const u8) void {
    log.err("{s}", .{why});
    self.state = .failed;
}
