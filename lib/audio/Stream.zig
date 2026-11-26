//! A PipeWire playback stream of interleaved f32 frames, fed from a ring buffer.
//!
//! `process` (on the loop's thread, see pipewire.Context) moves frames from the ring into
//! PipeWire's buffers, padding underruns with silence. Like mpv's ao_pipewire, each
//! process call measures when the first ring frame it writes will be heard
//! (pw_time now + delay + queued + buffered) and keeps that as the clock reference.
//!
//! The reference is a line (ring frame ↔ CLOCK_MONOTONIC) at the stream rate. Each
//! process call predicts from the line when its first frame plays and moves the line
//! 1/8 of the way toward PipeWire's measurement — a simple PLL that follows the
//! average device delay without the jitter of single estimates (large on Bluetooth).
//! A disagreement over 100 ms (start, flush, device change) resets the line.
//!
//! `clockAt(t)` = ring frame audible at monotonic t on that line, clamped to ≤ `read`
//! (silence isn't ring content, so underruns hold the clock instead of advancing it).
//! A pure function of t: continuous, never frozen while audio plays. That is the
//! master clock for A/V sync. Streams start inactive; `start()` begins playback.
const Stream = @This();
const std = @import("std");
const log = std.log.scoped(.audio);
const c = @import("c");
const pipewire = @import("pipewire");

pub const Format = struct { rate: u32 = 48000, channels: u32 = 2 };

stream: *c.struct_pw_stream,
hook: c.struct_spa_hook = std.mem.zeroes(c.struct_spa_hook),
format: Format,
ring: []f32,
/// Frames in the ring: [read, write) modulo capacity.
read: u64 = 0,
write: u64 = 0,
/// Frames handed to PipeWire so far (including silence padding).
handed: u64 = 0,
/// Silence frames inserted because the ring ran dry.
underrun_frames: u64 = 0,
/// Clock line: ring frame `frame` is heard at monotonic `ns` (slope = stream rate).
ref: ?struct { frame: u64, ns: i64 } = null,
streaming: bool = false,
/// Linear gain applied in `process` (volume; applies within the device delay).
gain: f32 = 1,
/// The node is linked to a sink (mpv's signal: the Latency param arrives). Before
/// that, an active stream can be pulled with nothing audible — never start earlier.
linked: bool = false,
gpa: std.mem.Allocator,

const events: c.struct_pw_stream_events = .{
    .version = c.PW_VERSION_STREAM_EVENTS,
    .process = onProcess,
    .state_changed = onState,
    .param_changed = onParam,
};

/// In place: the stream listener points into `self`.
/// `ring_frames`: how much decoded audio can be queued ahead.
/// `target`: PipeWire node name or serial to link to (null = default sink, and follow
/// it when the default changes).
pub fn init(self: *Stream, gpa: std.mem.Allocator, core: pipewire.Core, name: [:0]const u8, format: Format, ring_frames: u32, latency_frames: u32, target: ?[:0]const u8) !void {
    var lat_buf: [32]u8 = undefined;
    const lat = try std.fmt.bufPrintSentinel(&lat_buf, "{d}/{d}", .{ latency_frames, format.rate }, 0);
    const props = c.pw_properties_new(
        c.PW_KEY_MEDIA_TYPE,
        "Audio",
        c.PW_KEY_MEDIA_CATEGORY,
        "Playback",
        c.PW_KEY_MEDIA_ROLE,
        "Movie",
        c.PW_KEY_NODE_LATENCY,
        lat.ptr,
        @as(?*anyopaque, null),
    );
    if (target) |t| _ = c.pw_properties_set(props, c.PW_KEY_TARGET_OBJECT, t.ptr);
    const s = c.pw_stream_new(core.core, name, props) orelse return error.PipeWire;
    self.* = .{
        .stream = s,
        .format = format,
        .ring = try gpa.alloc(f32, @as(usize, ring_frames) * format.channels),
        .gpa = gpa,
    };
    c.pw_stream_add_listener(s, &self.hook, &events, self);

    var buf: [1024]u8 align(8) = undefined;
    var b: c.struct_spa_pod_builder = .{ .data = &buf, .size = buf.len };
    // EnumFormat object built with the non-variadic builder primitives (the
    // variadic spa_format_audio_raw_build helper doesn't translate). Channel
    // positions are left to PipeWire's default map for the channel count.
    var frame: c.struct_spa_pod_frame = undefined;
    _ = c.spa_pod_builder_push_object(&b, &frame, c.SPA_TYPE_OBJECT_Format, c.SPA_PARAM_EnumFormat);
    _ = c.spa_pod_builder_prop(&b, c.SPA_FORMAT_mediaType, 0);
    _ = c.spa_pod_builder_id(&b, c.SPA_MEDIA_TYPE_audio);
    _ = c.spa_pod_builder_prop(&b, c.SPA_FORMAT_mediaSubtype, 0);
    _ = c.spa_pod_builder_id(&b, c.SPA_MEDIA_SUBTYPE_raw);
    _ = c.spa_pod_builder_prop(&b, c.SPA_FORMAT_AUDIO_format, 0);
    _ = c.spa_pod_builder_id(&b, @import("formats").f32_interleaved.spa);
    _ = c.spa_pod_builder_prop(&b, c.SPA_FORMAT_AUDIO_rate, 0);
    _ = c.spa_pod_builder_int(&b, @intCast(format.rate));
    _ = c.spa_pod_builder_prop(&b, c.SPA_FORMAT_AUDIO_channels, 0);
    _ = c.spa_pod_builder_int(&b, @intCast(format.channels));
    const pod: [*c]const c.struct_spa_pod = @ptrCast(@alignCast(c.spa_pod_builder_pop(&b, &frame)));
    var params = [_][*c]const c.struct_spa_pod{pod};
    const r = c.pw_stream_connect(s, c.SPA_DIRECTION_OUTPUT, c.PW_ID_ANY, c.PW_STREAM_FLAG_AUTOCONNECT | c.PW_STREAM_FLAG_MAP_BUFFERS | c.PW_STREAM_FLAG_INACTIVE, &params, 1);
    if (r < 0) return error.PipeWireConnect;
}

pub fn deinit(self: *Stream) void {
    c.pw_stream_destroy(self.stream);
    self.gpa.free(self.ring);
}

/// Begin / resume playback (streams connect inactive so callers can preroll).
pub fn start(self: *Stream) void {
    _ = c.pw_stream_set_active(self.stream, true);
}

/// Stop pulling (pause). What PipeWire already has still plays out.
pub fn pause(self: *Stream) void {
    _ = c.pw_stream_set_active(self.stream, false);
    self.ref = null; // re-measured when it plays again
}

/// Seek: drop everything queued — ours and PipeWire's (no stale audio plays on) —
/// and restart the clock reference with the next audio.
pub fn clear(self: *Stream) void {
    _ = c.pw_stream_flush(self.stream, false);
    self.read = self.write;
    self.ref = null;
}

pub fn capacity(self: *const Stream) u64 {
    return self.ring.len / self.format.channels;
}

/// Frames that can be written now.
pub fn space(self: *const Stream) u64 {
    return self.capacity() - (self.write - self.read);
}

/// Queue interleaved frames; returns how many frames were taken.
pub fn push(self: *Stream, samples: []const f32) u64 {
    const ch = self.format.channels;
    const n = @min(samples.len / ch, self.space());
    const cap = self.capacity();
    for (0..n) |i| {
        const slot = (self.write + i) % cap;
        @memcpy(self.ring[slot * ch ..][0..ch], samples[i * ch ..][0..ch]);
    }
    self.write += n;
    return n;
}

pub const Clock = struct {
    /// CLOCK_MONOTONIC ns the position refers to.
    now_ns: i64,
    /// Ring frame audible at `now_ns` (frames pushed before it have been heard).
    heard: i64,
    rate: u32,
};

/// Which ring frame is audible at monotonic `t`, or null before anything is heard.
pub fn clockAt(self: *const Stream, t: i64) ?Clock {
    const r = self.ref orelse return null;
    const ahead = @divTrunc((t - r.ns) * @as(i64, self.format.rate), std.time.ns_per_s);
    const heard = @min(@as(i64, @intCast(r.frame)) + ahead, @as(i64, @intCast(self.read)));
    if (heard < 0) return null;
    return .{ .now_ns = t, .heard = heard, .rate = self.format.rate };
}

/// Fold one measurement (ring frame `frame` plays at `measured_ns`) into the line.
fn track(self: *Stream, frame: u64, measured_ns: i64) void {
    const r = self.ref orelse {
        self.ref = .{ .frame = frame, .ns = measured_ns };
        return;
    };
    const predicted = r.ns + @as(i64, @intCast(@divTrunc((frame - r.frame) * std.time.ns_per_s, self.format.rate)));
    const err = measured_ns - predicted;
    self.ref = .{ .frame = frame, .ns = if (@abs(err) > 100 * std.time.ns_per_ms) measured_ns else predicted + @divTrunc(err, 8) };
}

fn onParam(data: ?*anyopaque, id: u32, _: [*c]const c.struct_spa_pod) callconv(.c) void {
    const self: *Stream = @ptrCast(@alignCast(data));
    if (id == c.SPA_PARAM_Latency) self.linked = true;
}

fn onState(data: ?*anyopaque, _: c.enum_pw_stream_state, state: c.enum_pw_stream_state, err: [*c]const u8) callconv(.c) void {
    const self: *Stream = @ptrCast(@alignCast(data));
    self.streaming = state == c.PW_STREAM_STATE_STREAMING;
    if (err != null) log.err("stream error: {s}", .{err});
}

fn onProcess(data: ?*anyopaque) callconv(.c) void {
    const self: *Stream = @ptrCast(@alignCast(data));
    const pwb = c.pw_stream_dequeue_buffer(self.stream) orelse return;
    const spa = pwb.*.buffer;
    const d = &spa.*.datas[0];
    const ch = self.format.channels;
    const stride = 4 * ch;
    var frames: u64 = d.maxsize / stride;
    if (pwb.*.requested != 0) frames = @min(frames, pwb.*.requested);
    const out: [*]f32 = @ptrCast(@alignCast(d.data));
    const avail = self.write - self.read;
    const take = @min(frames, avail);

    // When will this buffer's first sample be heard? (mpv ao_pipewire's formula)
    var t: c.struct_pw_time = undefined;
    _ = c.pw_stream_get_time_n(self.stream, &t, @sizeOf(c.struct_pw_time));
    const rate_num: i64 = if (t.rate.num == 0) 1 else t.rate.num;
    const rate_den: i64 = if (t.rate.denom == 0) self.format.rate else t.rate.denom;
    const ns = std.time.ns_per_s;
    // t.now is the graph time of this cycle on CLOCK_MONOTONIC; the buffer we write
    // now plays after the device delay plus whatever is already queued/buffered.
    const play_ns = t.now +
        @divTrunc(t.delay * ns * rate_num, rate_den) +
        @divTrunc(@as(i64, @intCast(t.queued / stride)) * ns, self.format.rate) +
        @divTrunc(@as(i64, @intCast(t.buffered)) * ns, self.format.rate);
    if (take > 0) self.track(self.read, play_ns);
    const cap = self.capacity();
    for (0..take) |i| {
        const slot = (self.read + i) % cap;
        @memcpy(out[i * ch ..][0..ch], self.ring[slot * ch ..][0..ch]);
    }
    @memset(out[take * ch .. frames * ch], 0);
    if (self.gain != 1) for (out[0 .. take * ch]) |*x| {
        x.* *= self.gain;
    };
    self.read += take;
    self.underrun_frames += frames - take;
    self.handed += frames;
    d.chunk.*.offset = 0;
    d.chunk.*.stride = @intCast(stride);
    d.chunk.*.size = @intCast(frames * stride);
    _ = c.pw_stream_queue_buffer(self.stream, pwb);
}
