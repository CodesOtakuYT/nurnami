//! A PipeWire stream of interleaved f32 frames through a ring buffer, either way:
//!
//!   playback — the app pushes, `process` hands frames to PipeWire (below);
//!   capture  — `process` takes PipeWire's frames (a source, or a sink's monitor =
//!              what's being played), the app pulls them with their capture time.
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
const sys = @import("sys");

/// Where a stream goes: PipeWire, or a virtual device (headless platform) that
/// plays the ring out at the stream rate on the monotonic clock, silently.
pub const Backend = union(enum) {
    pipewire: pipewire.Core,
    /// Plays on this loop's time: wakes it for each period while playing, as a
    /// sound card's interrupts would.
    virtual: *sys.Loop,
};

/// The virtual device's period.
const virtual_period_ns = 10 * std.time.ns_per_ms;

pub const Format = struct { rate: u32 = 48000, channels: u32 = 2 };

pub const Direction = enum { playback, capture };

pub const Options = struct {
    direction: Direction = .playback,
    name: [:0]const u8,
    format: Format = .{},
    /// Ring size: how much audio can be queued ahead (playback) or held until the
    /// app pulls it (capture).
    ring_frames: u32,
    /// PipeWire node latency (frames at `format.rate`).
    latency_frames: u32 = 1024,
    /// Node name/serial to link to (null = the default sink / source, following it).
    target: ?[:0]const u8 = null,
    /// Capture what the (target or default) sink plays instead of a source.
    monitor: bool = false,
};

/// Playback: frames kept after they're handed to PipeWire, so `recent` reads what
/// was heard (the writer never reuses them for queued audio). Covers an analysis
/// window (the spectrum's FFT).
pub const history_frames = 8192;

sink: union(enum) {
    pipewire: *c.struct_pw_stream,
    /// Playing since `last_ns` (null: paused).
    virtual: struct { loop: *sys.Loop, last_ns: ?i64 = null },
},
direction: Direction,
/// Capture: ring frame `frame` was captured at monotonic `ns` (latest buffer).
captured: ?struct { frame: u64, ns: i64 } = null,
/// Capture: frames dropped because the app didn't pull in time.
overflow_frames: u64 = 0,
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
/// No more audio will be pushed (the source ended): once the ring has played
/// out, the clock goes on (silence is time) instead of holding.
finished: bool = false,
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

/// In place: the stream listener points into `self`. Connects inactive: `start`.
pub fn init(self: *Stream, gpa: std.mem.Allocator, backend: Backend, o: Options) !void {
    const format = o.format;
    const core = switch (backend) {
        .pipewire => |x| x,
        .virtual => |loop| {
            std.debug.assert(o.direction == .playback);
            self.* = .{
                .sink = .{ .virtual = .{ .loop = loop } },
                .direction = .playback,
                .format = format,
                .ring = try gpa.alloc(f32, (@as(usize, o.ring_frames) + history_frames) * format.channels),
                .gpa = gpa,
                .streaming = true,
                .linked = true,
            };
            return;
        },
    };
    var lat_buf: [32]u8 = undefined;
    const lat = try std.fmt.bufPrintSentinel(&lat_buf, "{d}/{d}", .{ o.latency_frames, format.rate }, 0);
    const props = c.pw_properties_new(
        c.PW_KEY_MEDIA_TYPE,
        "Audio",
        c.PW_KEY_MEDIA_CATEGORY,
        @as([*:0]const u8, switch (o.direction) {
            .playback => "Playback",
            .capture => "Capture",
        }),
        c.PW_KEY_MEDIA_ROLE,
        @as([*:0]const u8, switch (o.direction) {
            .playback => "Movie",
            .capture => "Production",
        }),
        c.PW_KEY_NODE_LATENCY,
        lat.ptr,
        @as(?*anyopaque, null),
    );
    if (o.target) |t| _ = c.pw_properties_set(props, c.PW_KEY_TARGET_OBJECT, t.ptr);
    if (o.monitor) _ = c.pw_properties_set(props, c.PW_KEY_STREAM_CAPTURE_SINK, "true");
    const s = c.pw_stream_new(core.core, o.name, props) orelse return error.PipeWire;
    self.* = .{
        .sink = .{ .pipewire = s },
        .direction = o.direction,
        .format = format,
        .ring = try gpa.alloc(f32, @as(usize, o.ring_frames) * format.channels),
        .gpa = gpa,
    };
    c.pw_stream_add_listener(s, &self.hook, &events, self);

    // Channel positions are left to PipeWire's default map for the channel count.
    var buf: [256]u8 align(8) = undefined;
    var b = pipewire.pod.Builder.init(&buf);
    const pod = try b.object(.{ .type = c.SPA_TYPE_OBJECT_Format, .id = c.SPA_PARAM_EnumFormat, .props = &.{
        .{ .key = c.SPA_FORMAT_mediaType, .value = .id(c.SPA_MEDIA_TYPE_audio) },
        .{ .key = c.SPA_FORMAT_mediaSubtype, .value = .id(c.SPA_MEDIA_SUBTYPE_raw) },
        .{ .key = c.SPA_FORMAT_AUDIO_format, .value = .id(@import("formats").f32_interleaved.spa) },
        .{ .key = c.SPA_FORMAT_AUDIO_rate, .value = .int(@intCast(format.rate)) },
        .{ .key = c.SPA_FORMAT_AUDIO_channels, .value = .int(@intCast(format.channels)) },
    } });
    var params = [_][*c]const c.struct_spa_pod{pod};
    const dir: c.enum_spa_direction = switch (o.direction) {
        .playback => c.SPA_DIRECTION_OUTPUT,
        .capture => c.SPA_DIRECTION_INPUT,
    };
    const r = c.pw_stream_connect(s, dir, c.PW_ID_ANY, c.PW_STREAM_FLAG_AUTOCONNECT | c.PW_STREAM_FLAG_MAP_BUFFERS | c.PW_STREAM_FLAG_INACTIVE, &params, 1);
    if (r < 0) return error.PipeWireConnect;
}

pub fn deinit(self: *Stream) void {
    switch (self.sink) {
        .pipewire => |s| c.pw_stream_destroy(s),
        .virtual => {},
    }
    self.gpa.free(self.ring);
}

/// Begin / resume playback (streams connect inactive so callers can preroll).
pub fn start(self: *Stream) void {
    switch (self.sink) {
        .pipewire => |s| _ = c.pw_stream_set_active(s, true),
        .virtual => |*v| if (v.last_ns == null) {
            v.last_ns = sys.time.monotonicNs();
            v.loop.wakeAt(v.last_ns.? + virtual_period_ns);
        },
    }
}

/// Stop pulling (pause). What PipeWire already has still plays out.
pub fn pause(self: *Stream) void {
    switch (self.sink) {
        .pipewire => |s| _ = c.pw_stream_set_active(s, false),
        .virtual => |*v| {
            self.playVirtual();
            v.last_ns = null;
        },
    }
    self.ref = null; // re-measured when it plays again
}

/// Seek: drop everything queued — ours and PipeWire's (no stale audio plays on) —
/// and restart the clock reference with the next audio.
pub fn clear(self: *Stream) void {
    switch (self.sink) {
        .pipewire => |s| _ = c.pw_stream_flush(s, false),
        .virtual => |*v| if (v.last_ns != null) {
            v.last_ns = sys.time.monotonicNs();
        },
    }
    self.read = self.write;
    self.ref = null;
    self.finished = false;
}

/// The virtual device's interrupt: the runtime calls it every loop iteration
/// (PipeWire's device runs on its own); no-op for PipeWire.
pub fn pump(self: *Stream) void {
    if (self.sink == .virtual) self.playVirtual();
}

/// The virtual device: everything due since the last call is played (the ring
/// frames as they come, silence when it runs dry), and the clock line set by it.
fn playVirtual(self: *Stream) void {
    const v = &self.sink.virtual;
    const last = v.last_ns orelse return;
    const now = sys.time.monotonicNs();
    // The next period (the loop comes back to play it).
    v.loop.wakeAt(now + virtual_period_ns);
    const due: u64 = @intCast(@divTrunc((now - last) * @as(i64, self.format.rate), std.time.ns_per_s));
    if (due == 0) return;
    v.last_ns = last + @as(i64, @intCast(@divTrunc(due * std.time.ns_per_s, self.format.rate)));
    const take = @min(due, self.write - self.read);
    // Frame `read` started playing at `last` (if there was one to play).
    if (take > 0) self.track(self.read, last);
    // Ran dry: an underrun is re-measured with the next audio — but after the
    // source finished it's the end, and time goes on from the line as it was.
    if (take < due and !self.finished) self.ref = null;
    self.read += take;
    self.underrun_frames += due - take;
    self.handed += due;
}

/// The ring's slots: the queue (`ring_frames`) plus the history kept behind `read`.
pub fn capacity(self: *const Stream) u64 {
    return self.ring.len / self.format.channels;
}

/// Frames that can be written now (the history behind `read` is never overwritten).
pub fn space(self: *Stream) u64 {
    if (self.sink == .virtual) self.playVirtual();
    return self.capacity() - history_frames - (self.write - self.read);
}

/// Queue interleaved frames; returns how many frames were taken.
pub fn push(self: *Stream, samples: []const f32) u64 {
    if (self.sink == .virtual) self.playVirtual();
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
    // The virtual device plays the ring out between calls: up to `write`.
    const played = if (self.sink == .virtual) self.write else self.read;
    const line = @as(i64, @intCast(r.frame)) + ahead;
    const heard = if (self.finished) line else @min(line, @as(i64, @intCast(played)));
    if (heard < 0) return null;
    return .{ .now_ns = t, .heard = heard, .rate = self.format.rate };
}

/// The `out.len` frames ending at the one audible at monotonic `t`, mixed to mono
/// (for analysis: a spectrum of what is heard). False before enough is heard.
/// Reads frames already handed to PipeWire: `space` keeps `history_frames` of them
/// behind `read` (heard ≤ read), so these are never the next audio.
pub fn recent(self: *const Stream, t: i64, out: []f32) bool {
    std.debug.assert(out.len <= history_frames);
    const cl = self.clockAt(t) orelse return false;
    if (cl.heard < out.len) return false;
    // Older than the history (the clock ran ahead of `read`, e.g. after the end).
    if (@as(i64, @intCast(self.read)) - (cl.heard - @as(i64, @intCast(out.len))) > history_frames) return false;
    const ch = self.format.channels;
    const cap = self.capacity();
    const first: u64 = @intCast(cl.heard - @as(i64, @intCast(out.len)));
    const inv: f32 = 1 / @as(f32, @floatFromInt(ch));
    for (out, 0..) |*o, i| {
        const slot = (first + i) % cap;
        var sum: f32 = 0;
        for (self.ring[slot * ch ..][0..ch]) |x| sum += x;
        o.* = sum * inv;
    }
    return true;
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
    switch (self.direction) {
        .playback => self.processPlayback(),
        .capture => self.processCapture(),
    }
}

/// Capture: PipeWire's frames into the ring, stamped with when they were captured
/// (cycle time minus the device delay). A full ring drops the oldest frames.
fn processCapture(self: *Stream) void {
    const pwb = c.pw_stream_dequeue_buffer(self.sink.pipewire) orelse return;
    defer _ = c.pw_stream_queue_buffer(self.sink.pipewire, pwb);
    const d = &pwb.*.buffer.*.datas[0];
    const ch = self.format.channels;
    const stride = 4 * ch;
    const frames: u64 = d.chunk.*.size / stride;
    if (frames == 0 or d.data == null) return;
    const in: [*]const f32 = @ptrCast(@alignCast(@as([*]const u8, @ptrCast(d.data.?)) + d.chunk.*.offset));

    var t: c.struct_pw_time = undefined;
    _ = c.pw_stream_get_time_n(self.sink.pipewire, &t, @sizeOf(c.struct_pw_time));
    const rate_num: i64 = if (t.rate.num == 0) 1 else t.rate.num;
    const rate_den: i64 = if (t.rate.denom == 0) self.format.rate else t.rate.denom;
    self.captured = .{ .frame = self.write, .ns = t.now - @divTrunc(t.delay * std.time.ns_per_s * rate_num, rate_den) };

    const cap = self.capacity();
    if (self.write + frames - self.read > cap) {
        const drop = self.write + frames - self.read - cap;
        self.read += drop;
        self.overflow_frames += drop;
    }
    for (0..frames) |i| {
        const slot = (self.write + i) % cap;
        @memcpy(self.ring[slot * ch ..][0..ch], in[i * ch ..][0..ch]);
    }
    self.write += frames;
}

/// Capture: take up to `out.len / channels` frames; returns them and the monotonic
/// time the first one was captured.
pub fn pull(self: *Stream, out: []f32) struct { samples: []f32, at_ns: i64 } {
    const ch = self.format.channels;
    const n = @min(out.len / ch, self.write - self.read);
    const cap = self.capacity();
    for (0..n) |i| {
        const slot = (self.read + i) % cap;
        @memcpy(out[i * ch ..][0..ch], self.ring[slot * ch ..][0..ch]);
    }
    const ref = self.captured orelse return .{ .samples = out[0..0], .at_ns = 0 };
    const at = ref.ns + @divTrunc((@as(i64, @intCast(self.read)) - @as(i64, @intCast(ref.frame))) * std.time.ns_per_s, self.format.rate);
    self.read += n;
    return .{ .samples = out[0 .. n * ch], .at_ns = at };
}

fn processPlayback(self: *Stream) void {
    const pwb = c.pw_stream_dequeue_buffer(self.sink.pipewire) orelse return;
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
    _ = c.pw_stream_get_time_n(self.sink.pipewire, &t, @sizeOf(c.struct_pw_time));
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
    _ = c.pw_stream_queue_buffer(self.sink.pipewire, pwb);
}

test "virtual device: after the source finished, running dry ends nothing — the clock goes on" {
    const gpa = std.testing.allocator;
    var loop = sys.Loop.init(8);
    defer loop.deinit();
    sys.time.useVirtual();
    defer sys.time.useReal();
    var s: Stream = undefined;
    try s.init(gpa, .{ .virtual = &loop }, .{ .name = "t", .ring_frames = 4800 });
    defer s.deinit();
    s.start();
    var frames: [480 * 2]f32 = @splat(0);
    _ = s.push(&frames); // 10 ms of audio
    s.finished = true;
    // A late wake: 50 ms pass at once (far more than is queued).
    const t0 = sys.time.monotonicNs();
    sys.time.advanceTo(t0 + 50 * std.time.ns_per_ms);
    s.pump();
    const c1 = s.clockAt(sys.time.monotonicNs()).?;
    sys.time.advanceTo(t0 + 100 * std.time.ns_per_ms);
    const c2 = s.clockAt(sys.time.monotonicNs()).?;
    try std.testing.expect(c2.heard > c1.heard); // still running
    try std.testing.expect(c2.heard >= 4000); // ≈ 100 ms at 48 kHz from the start
}

test "recent: the frames heard, not the audio queued after them (full ring)" {
    const gpa = std.testing.allocator;
    var loop = sys.Loop.init(8);
    defer loop.deinit();
    sys.time.useVirtual();
    defer sys.time.useReal();
    var s: Stream = undefined;
    try s.init(gpa, .{ .virtual = &loop }, .{ .name = "t", .ring_frames = 4800 });
    defer s.deinit();
    s.start();
    // Frame k holds the value k (both channels); the producer keeps the ring full.
    var k: u64 = 0;
    var chunk: [256 * 2]f32 = undefined;
    const fill = struct {
        fn f(st: *Stream, next: *u64, buf: []f32) void {
            while (st.space() > 0) {
                const n = @min(buf.len / 2, st.space());
                for (0..n) |i| {
                    const v: f32 = @floatFromInt(next.* + i);
                    buf[2 * i] = v;
                    buf[2 * i + 1] = v;
                }
                next.* += st.push(buf[0 .. n * 2]);
            }
        }
    }.f;
    fill(&s, &k, &chunk);
    const t0 = sys.time.monotonicNs();
    for (1..11) |i| {
        sys.time.advanceTo(t0 + @as(i64, @intCast(i)) * 10 * std.time.ns_per_ms);
        s.pump();
        fill(&s, &k, &chunk);
    }
    const t = sys.time.monotonicNs();
    const cl = s.clockAt(t).?;
    var out: [1024]f32 = undefined;
    try std.testing.expect(s.recent(t, &out));
    try std.testing.expectEqual(@as(f32, @floatFromInt(cl.heard - 1)), out[out.len - 1]);
    try std.testing.expectEqual(@as(f32, @floatFromInt(cl.heard - @as(i64, out.len))), out[0]);
}
