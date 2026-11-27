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
//! fixed format → we ask for dma-buf buffers → streaming. After that the stream's
//! own state (paused, unconnected: the share stopped, the node gone) and errors
//! move it on. Every transition is in `on`; `state` is the one published status.
const Screen = @This();
const std = @import("std");
const gpu = @import("gpu");
const sys = @import("sys");
const pipewire = @import("pipewire");
const pod = pipewire.pod;
const formats = @import("formats");
const c = @import("c");
const vk = gpu.vk;
const log = std.log.scoped(.capture);

pub const State = enum {
    /// Formats offered, waiting for the producer's choice.
    negotiating,
    /// The producer left the modifier open: ours re-offered.
    fixating,
    /// Format fixed, dma-buf buffers asked for; no frame yet.
    awaiting_buffers,
    /// Frames arriving.
    streaming,
    /// The producer paused (no frames until it resumes).
    paused,
    /// The stream is gone (share stopped, node removed): no more frames.
    ended,
    failed,
};

const Event = union(enum) {
    format_open,
    format_fixed,
    frame,
    pw: c.enum_pw_stream_state,
    failed,
};

pub const Frame = struct {
    image: *const gpu.Image,
    /// Wait for the producer's write before reading `image` (sync_file semaphore).
    wait: vk.SemaphoreSubmitInfo,
    /// CLOCK_MONOTONIC ns of the PipeWire cycle that delivered the frame (the
    /// reference audio capture is stamped on).
    at_ns: i64,
    slot: usize,
};

const max_buffers = 16;

const Slot = struct {
    pw: ?*c.struct_pw_buffer = null,
    image: ?gpu.ImageId = null,
    /// Taken by the consumer; back to the producer once `done` reaches `value`.
    held: ?struct { timeline: *const gpu.Timeline, value: u64 } = null,
    /// Producer-write fence semaphore for the frame in this slot.
    fence: ?gpu.SyncFileSemaphore = null,
    /// When the frame in this slot arrived (see `Frame.at_ns`).
    at_ns: i64 = 0,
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
    const usage: vk.FormatFeatureFlags2 = .{ .sampled_image = true, .transfer_src = true };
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
    var b = pod.Builder.init(&buf);
    var params: [4][*c]const c.struct_spa_pod = undefined;
    const n = try self.offer(&b, &params, null);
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
fn offer(self: *Screen, b: *pod.Builder, out: *[4][*c]const c.struct_spa_pod, fixed: ?struct { spa: u32, modifier: u64 }) !usize {
    const layouts = [_]struct { spa: u32, mods: []const u64 }{
        .{ .spa = formats.byDrm(formats.c.DRM_FORMAT_XRGB8888).?.spa.?, .mods = self.mods_bgra },
        .{ .spa = formats.byDrm(formats.c.DRM_FORMAT_ARGB8888).?.spa.?, .mods = self.mods_bgra },
        .{ .spa = formats.byDrm(formats.c.DRM_FORMAT_XBGR8888).?.spa.?, .mods = self.mods_rgba },
        .{ .spa = formats.byDrm(formats.c.DRM_FORMAT_ABGR8888).?.spa.?, .mods = self.mods_rgba },
    };
    var n: usize = 0;
    var choices: [64]pod.Scalar = undefined;
    for (layouts) |l| {
        if (fixed) |f| if (f.spa != l.spa) continue;
        // Modifiers: a choice the producer may leave open (DONT_FIXATE) until we fix it.
        const modifier: pod.Prop = if (fixed) |f|
            .{ .key = c.SPA_FORMAT_VIDEO_modifier, .flags = .{ .mandatory = true }, .value = .long(@bitCast(f.modifier)) }
        else blk: {
            const m = choices[0..@min(l.mods.len, choices.len)];
            for (m, l.mods[0..m.len]) |*x, v| x.* = .{ .long = @bitCast(v) };
            break :blk .{ .key = c.SPA_FORMAT_VIDEO_modifier, .flags = .{ .mandatory = true, .dont_fixate = true }, .value = .{ .choice = .{ .enum_ = .{ .default = m[0], .values = m } } } };
        };
        out[n] = try b.object(.{ .type = c.SPA_TYPE_OBJECT_Format, .id = c.SPA_PARAM_EnumFormat, .props = &.{
            .{ .key = c.SPA_FORMAT_mediaType, .value = .id(c.SPA_MEDIA_TYPE_video) },
            .{ .key = c.SPA_FORMAT_mediaSubtype, .value = .id(c.SPA_MEDIA_SUBTYPE_raw) },
            .{ .key = c.SPA_FORMAT_VIDEO_format, .value = .id(l.spa) },
            modifier,
            .{ .key = c.SPA_FORMAT_VIDEO_size, .value = .{ .choice = .{ .range = .{ .{ .rectangle = .{ .width = 1920, .height = 1080 } }, .{ .rectangle = .{ .width = 1, .height = 1 } }, .{ .rectangle = .{ .width = 16384, .height = 16384 } } } } } },
            .{ .key = c.SPA_FORMAT_VIDEO_framerate, .value = .{ .choice = .{ .range = .{ .{ .fraction = .{ .num = 60, .denom = 1 } }, .{ .fraction = .{ .num = 0, .denom = 1 } }, .{ .fraction = .{ .num = 1000, .denom = 1 } } } } } },
        } });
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
    if (state == c.PW_STREAM_STATE_ERROR) log.err("stream error: {s}", .{if (err != null) std.mem.span(err) else "?"});
    self.on(.{ .pw = state });
}

/// The state machine: every change of `state` happens here.
fn on(self: *Screen, ev: Event) void {
    const before = self.state;
    if (before == .failed or before == .ended) return; // final
    self.state = switch (ev) {
        .failed => .failed,
        .format_open => .fixating,
        .format_fixed => .awaiting_buffers,
        .frame => switch (before) {
            .awaiting_buffers, .paused, .streaming => .streaming,
            else => before,
        },
        .pw => |s| switch (s) {
            c.PW_STREAM_STATE_ERROR => .failed,
            // Disconnected after it was up: the share/node is gone.
            c.PW_STREAM_STATE_UNCONNECTED => if (before == .negotiating) before else .ended,
            c.PW_STREAM_STATE_PAUSED => if (before == .streaming) .paused else before,
            else => before, // CONNECTING, STREAMING: frames decide `streaming`
        },
    };
    if (self.state != before) log.info("screen: {t} → {t}", .{ before, self.state });
}

/// The negotiated format: fixate the modifier if left open, else ask for dma-bufs.
fn onParam(data: ?*anyopaque, id: u32, param: [*c]const c.struct_spa_pod) callconv(.c) void {
    const self = from(data);
    if (id != c.SPA_PARAM_Format or param == null) return;
    self.negotiated(pod.Reader.of(param)) catch |e| self.fail(@errorName(e));
}

fn negotiated(self: *Screen, r: pod.Reader) !void {
    const spa_fmt = try (r.prop(c.SPA_FORMAT_VIDEO_format) orelse return error.NoFormat).value.get(u32);
    const row = formats.bySpa(spa_fmt) orelse return error.UnknownFormat;
    const size = try (r.prop(c.SPA_FORMAT_VIDEO_size) orelse return error.NoSize).value.get(pod.Rectangle);
    const mod = r.prop(c.SPA_FORMAT_VIDEO_modifier) orelse return error.NotDmabuf;

    var buf: [8192]u8 align(8) = undefined;
    var b = pod.Builder.init(&buf);
    if (mod.dontFixate()) {
        // The producer left the modifier to us: fix the first candidate, re-offer.
        const candidates = mod.value.values(i64);
        const m: u64 = @bitCast(candidates[0]);
        log.debug("fixating {s} modifier 0x{x} (of {d})", .{ row.name, m, candidates.len });
        var params: [4][*c]const c.struct_spa_pod = undefined;
        const n = try self.offer(&b, &params, .{ .spa = spa_fmt, .modifier = m });
        _ = c.pw_stream_update_params(self.stream, &params, @intCast(n));
        self.on(.format_open);
        return;
    }
    self.format = row.vk;
    self.extent = .{ .width = size.width, .height = size.height };
    self.modifier = @bitCast(try mod.value.get(i64));
    log.info("negotiated {s} {d}x{d} modifier 0x{x}", .{ row.name, size.width, size.height, self.modifier });

    // Buffers: dma-buf only.
    const bufs = try b.object(.{ .type = c.SPA_TYPE_OBJECT_ParamBuffers, .id = c.SPA_PARAM_Buffers, .props = &.{
        .{ .key = c.SPA_PARAM_BUFFERS_dataType, .value = .int(1 << c.SPA_DATA_DmaBuf) },
    } });
    var params = [_][*c]const c.struct_spa_pod{bufs};
    _ = c.pw_stream_update_params(self.stream, &params, 1);
    self.on(.format_fixed);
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
    // The fence too: the consumer's submission waits on it.
    if (s.held) |h| {
        if (s.image) |img| self.ctx.retire.after(h.timeline, h.value, .{ .image = img });
        if (s.fence) |f| self.ctx.retire.after(h.timeline, h.value, .{ .semaphore = f.id });
    } else {
        if (s.image) |img| self.ctx.resources.destroy(self.ctx, .image, img);
        if (s.fence) |*f| f.deinit(self.ctx);
    }
    if (self.latest) |l| if (&self.slots[l] == s) {
        self.latest = null;
    };
    s.* = .{};
}

/// Newest buffer wins; an untaken older one goes straight back.
fn onProcess(data: ?*anyopaque) callconv(.c) void {
    const self = from(data);
    self.recycle();
    // This cycle's graph time (CLOCK_MONOTONIC), as audio capture is stamped.
    var t: c.struct_pw_time = undefined;
    const at_ns: i64 = if (c.pw_stream_get_time_n(self.stream, &t, @sizeOf(c.struct_pw_time)) == 0 and t.now != 0) t.now else sys.time.monotonicNs();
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
        s.at_ns = at_ns;
        self.frames += 1;
        self.on(.frame);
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
    // Failing here hands the buffer straight back (never lost to the producer).
    errdefer _ = c.pw_stream_queue_buffer(self.stream, s.pw);
    const buf = s.pw.?.*.buffer;
    if (s.image == null) try self.importSlot(s);
    // Implicit sync → explicit: wait for the producer's writes to this buffer.
    const fence = try sys.dmabuf.exportReadFence(@intCast(buf.*.datas[0].fd));
    try s.fence.?.importSyncFile(self.ctx, fence);
    return .{ .image = self.ctx.resources.get(.image, s.image.?), .wait = s.fence.?.wait(.{ .compute_shader = true, .copy = true }), .at_ns = s.at_ns, .slot = i };
}

/// First time we see this buffer: import its planes and make its fence (both or
/// neither).
fn importSlot(self: *Screen, s: *Slot) !void {
    const buf = s.pw.?.*.buffer;
    var planes: [4]@typeInfo(@FieldType(gpu.Image.Import, "planes")).pointer.child = undefined;
    const n = buf.*.n_datas;
    for (0..n) |p| planes[p] = .{ .offset = buf.*.datas[p].chunk.*.offset, .stride = @intCast(buf.*.datas[p].chunk.*.stride) };
    const image = try self.ctx.resources.createImage(self.ctx, "capture: screencast buffer", .{
        .format = self.format,
        .extent = self.extent,
        .usage = .{ .sampled = true, .transfer_src = true },
        .tiling = .{ .import = .{ .fd = @intCast(buf.*.datas[0].fd), .modifier = self.modifier, .planes = planes[0..n] } },
    });
    errdefer self.ctx.resources.destroy(self.ctx, .image, image);
    s.fence = try gpu.SyncFileSemaphore.init(self.ctx, "capture: implicit-sync read fence");
    s.image = image;
}

/// The consumer's GPU reads of `frame` finish at `value` on `timeline`; the buffer
/// goes back to the producer after that.
pub fn release(self: *Screen, frame: Frame, timeline: *const gpu.Timeline, value: u64) void {
    self.slots[frame.slot].held = .{ .timeline = timeline, .value = value };
}

fn fail(self: *Screen, why: []const u8) void {
    log.err("{s}", .{why});
    self.on(.failed);
}
