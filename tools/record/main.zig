//! nurrecord — record the screen (or a window) and what's playing, GPU end to end.
//!
//!   nurrecord <out.mkv|out.mp4> [--seconds N] [--window] [--codec hevc|h264]
//!             [--qp N] [--audio desktop|mic|none]
//!
//! Pipeline (frames never touch the CPU):
//!   portal (dbus) → PipeWire screencast dma-bufs → gpu.Image import → RGB→NV12
//!   compute → NVENC (Vulkan Video encode) → mux;  PipeWire capture → AAC → mux.
//!
//! Lifecycle (one state machine, `Recorder.step` per loop iteration):
//!   portal ──ready──► negotiating ──first frame──► recording
//!   recording ──Ctrl+C / --seconds──► finishing ──► done
//!   portal cancelled / any failure ──► failed
//! The portal remembers the choice (restore token in $XDG_STATE_HOME/nurnami), so
//! the picker shows only the first time.
const std = @import("std");
const sys = @import("sys");
const dbus = @import("dbus");
const portal = @import("portal");
const pipewire = @import("pipewire");
const capture = @import("capture");
const audio = @import("audio");
const gpu = @import("gpu");
const media = @import("media");
const container = @import("container");
const c = container.c;
const log = std.log.scoped(.record);

pub const std_options = sys.log.options;

const Options = struct {
    out: [:0]const u8,
    seconds: ?u32 = null,
    window: bool = false,
    codec: media.Encoder.Codec = .hevc,
    qp: ?u8 = null,
    audio: enum { desktop, mic, none } = .desktop,
};

const State = enum { portal, negotiating, recording, finishing, done, failed };

const video_tb: c.AVRational = .{ .num = 1, .den = 1_000_000 }; // µs

const Recorder = struct {
    gpa: std.mem.Allocator,
    io: std.Io,
    o: Options,
    state: State = .portal,
    loop: *sys.Loop,
    signals: *sys.Signals,
    bus: dbus.Bus,
    cast: *portal.ScreenCast,
    gpu_single: *gpu.Single,
    heap: gpu.Heap,
    dev: media.Device,
    pw: pipewire.Context = undefined,
    screen_core: ?pipewire.Core = null,
    session_core: ?pipewire.Core = null,
    screen: capture.Screen = undefined,
    sound: ?audio.Stream = null,
    mux: ?*container.Mux = null,
    venc: ?*media.Encoder = null,
    aenc: ?*media.AudioEncoder = null,
    v_out: u32 = 0,
    a_out: u32 = 0,
    pkt: *c.AVPacket,
    /// Monotonic ns of the first video frame (media time 0).
    t0: i64 = 0,
    frames: u64 = 0,
    pcm: [4096 * 2]f32 = undefined,

    fn step(r: *Recorder) !void {
        r.bus.dispatch();
        if (r.signals.stopRequested() and r.state != .finishing and r.state != .done and r.state != .failed) {
            r.state = if (r.state == .recording) .finishing else .failed;
        }
        switch (r.state) {
            .portal => if (r.cast.done()) {
                if (r.cast.state != .ready) {
                    log.err("screen cast {t}", .{r.cast.state});
                    r.state = .failed;
                    return;
                }
                try r.saveToken();
                try r.connectStreams();
                r.state = .negotiating;
            },
            .negotiating => {
                if (r.screen.state == .failed) return error.CaptureFailed;
                if (r.screen.extent.width == 0) return;
                const f = try r.screen.take() orelse return;
                try r.openOutput();
                r.t0 = f.at_ns;
                r.state = .recording;
                log.info("recording {d}x{d} → {s} (Ctrl+C to stop)", .{ r.screen.extent.width, r.screen.extent.height, r.o.out });
                try r.video(f);
            },
            .recording => {
                if (r.screen.state == .failed) return error.CaptureFailed;
                if (try r.screen.take()) |f| try r.video(f);
                try r.pullAudio();
                try r.drain();
                if (r.o.seconds) |s| {
                    const end = r.t0 + @as(i64, s) * std.time.ns_per_s;
                    if (sys.time.monotonicNs() >= end) r.state = .finishing else r.loop.wakeAt(end);
                }
            },
            .finishing => {
                try r.venc.?.flush();
                if (r.aenc) |a| try a.flush();
                try r.drain();
                try r.mux.?.finish();
                log.info("{d} frames, {d:.2} MB → {s}", .{ r.frames, @as(f64, @floatFromInt(r.mux.?.file.size)) / 1e6, r.o.out });
                r.state = .done;
            },
            .done, .failed => {},
        }
    }

    /// Portal fd → the screen stream; the session daemon → the audio capture.
    fn connectStreams(r: *Recorder) !void {
        r.screen_core = try r.pw.connectFd(r.cast.fd);
        r.cast.fd = -1; // PipeWire owns it now
        try r.screen.init(r.gpa, &r.gpu_single.ctx, r.screen_core.?, r.cast.chosen()[0].node);
        if (r.o.audio != .none) {
            r.session_core = try r.pw.connect();
            r.sound = undefined;
            try r.sound.?.init(r.gpa, r.session_core.?, .{ .direction = .capture, .name = "nurnami record", .ring_frames = 48000, .monitor = r.o.audio == .desktop });
            r.sound.?.start();
        }
    }

    fn openOutput(r: *Recorder) !void {
        const mux = try container.Mux.create(r.gpa, r.o.out);
        r.mux = mux;
        const global = mux.fmt.oformat.*.flags & c.AVFMT_GLOBALHEADER != 0;
        const e = r.screen.extent;
        r.venc = try media.Encoder.open(r.gpa, &r.dev, .{
            .codec = r.o.codec,
            .width = e.width & ~@as(u32, 1), // 4:2:0 needs even sizes
            .height = e.height & ~@as(u32, 1),
            .time_base = video_tb,
            .framerate = .{ .num = 60, .den = 1 },
            .qp = r.o.qp,
            .global_header = global,
            .heap = &r.heap,
            .rgb_is_srgb = true,
        });
        r.v_out = try mux.addStream(r.venc.?.params, video_tb);
        if (r.sound != null) {
            r.aenc = try media.AudioEncoder.open(.{ .global_header = global });
            r.a_out = try mux.addStream(r.aenc.?.params, r.aenc.?.timeBase());
        }
        try mux.begin();
    }

    fn video(r: *Recorder, f: capture.Screen.Frame) !void {
        const pts = @divTrunc(f.at_ns - r.t0, std.time.ns_per_us);
        const done = try r.venc.?.encodeImage(f.image, f.wait, pts);
        r.screen.release(f, r.venc.?.timeline(), done);
        r.frames += 1;
    }

    fn pullAudio(r: *Recorder) !void {
        const s = &(r.sound orelse return);
        while (true) {
            const got = s.pull(&r.pcm);
            if (got.samples.len == 0) return;
            const rate: i64 = s.format.rate;
            var samples = got.samples;
            var at = got.at_ns;
            if (at < r.t0) { // before the first video frame: trim
                const skip: usize = @min(samples.len / 2, @as(usize, @intCast(@divTrunc((r.t0 - at) * rate, std.time.ns_per_s))));
                samples = samples[skip * 2 ..];
                at = r.t0;
            }
            if (samples.len == 0) continue;
            try r.aenc.?.encode(samples, @divTrunc((at - r.t0) * rate, std.time.ns_per_s));
        }
    }

    fn drain(r: *Recorder) !void {
        while (try r.venc.?.receive(r.pkt)) try r.mux.?.write(r.v_out, r.pkt);
        if (r.aenc) |a| while (try a.receive(r.pkt)) try r.mux.?.write(r.a_out, r.pkt);
    }

    fn tokenPath(buf: []u8) ![:0]u8 {
        if (std.c.getenv("XDG_STATE_HOME")) |x| return std.fmt.bufPrintSentinel(buf, "{s}/nurnami/screencast-token", .{std.mem.span(x)}, 0);
        const home = std.c.getenv("HOME") orelse return error.NoHome;
        return std.fmt.bufPrintSentinel(buf, "{s}/.local/state/nurnami/screencast-token", .{std.mem.span(home)}, 0);
    }

    fn saveToken(r: *Recorder) !void {
        const t = r.cast.restore_token orelse return;
        var buf: [512]u8 = undefined;
        const path = try tokenPath(&buf);
        const dir = std.Io.Dir.cwd();
        try dir.createDirPath(r.io, std.fs.path.dirname(path).?);
        try dir.writeFile(r.io, .{ .sub_path = path, .data = t });
    }
};

pub fn main(init: std.process.Init) !u8 {
    const gpa = init.gpa;
    const o = parse(try init.minimal.args.toSlice(init.arena.allocator())) orelse {
        std.debug.print("usage: nurrecord <out.mkv|out.mp4> [--seconds N] [--window] [--codec hevc|h264] [--qp N] [--audio desktop|mic|none]\n", .{});
        return 2;
    };

    var loop = sys.Loop.init(64);
    defer loop.deinit();
    // Before any thread exists (Vulkan, PipeWire): stop requests come through the loop.
    var signals: sys.Signals = undefined;
    try signals.install(&loop);
    defer signals.uninstall();

    var single: gpu.Single = undefined;
    try single.init(gpa, .{});
    defer single.deinit(gpa);

    var token_buf: [512]u8 = undefined;
    const token: ?[:0]u8 = blk: {
        const path = Recorder.tokenPath(&token_buf) catch break :blk null;
        const bytes = std.Io.Dir.cwd().readFileAlloc(init.io, path, init.arena.allocator(), .limited(4096)) catch break :blk null;
        break :blk try init.arena.allocator().dupeSentinel(u8, bytes, 0);
    };

    var r: Recorder = .{
        .gpa = gpa,
        .io = init.io,
        .o = o,
        .loop = &loop,
        .signals = &signals,
        .bus = try dbus.Bus.openSession(),
        .cast = undefined,
        .gpu_single = &single,
        .heap = try gpu.Heap.init(&single.ctx),
        .dev = try media.Device.init(&single.ctx),
        .pkt = c.av_packet_alloc().?,
    };
    r.bus.attach(&loop);
    r.cast = try portal.ScreenCast.start(gpa, &r.bus, .{ .sources = .{ .monitor = !o.window, .window = o.window }, .restore_token = token });
    try r.pw.init(&loop);
    defer {
        if (r.aenc) |a| a.close();
        if (r.venc) |v| v.close();
        if (r.mux) |m| m.destroy();
        if (r.sound) |*s| s.deinit();
        if (r.state != .portal) r.screen.deinit();
        if (r.session_core) |core| core.disconnect();
        if (r.screen_core) |core| core.disconnect();
        r.pw.deinit();
        r.cast.deinit();
        r.bus.deinit();
        var p: [*c]c.AVPacket = r.pkt;
        c.av_packet_free(&p);
        r.dev.deinit();
        r.heap.deinit(&single.ctx, gpa);
    }

    while (r.state != .done and r.state != .failed) {
        r.step() catch |e| {
            log.err("{t}", .{e});
            r.state = .failed;
            break;
        };
        if (r.state == .done or r.state == .failed) break;
        loop.run(1);
    }
    return if (r.state == .done) 0 else 1;
}

fn parse(args: []const [:0]const u8) ?Options {
    if (args.len < 2) return null;
    var o: Options = .{ .out = args[1] };
    var i: usize = 2;
    while (i < args.len) : (i += 1) {
        const a = args[i];
        if (std.mem.eql(u8, a, "--window")) {
            o.window = true;
            continue;
        }
        if (i + 1 >= args.len) return null;
        const v = args[i + 1];
        i += 1;
        if (std.mem.eql(u8, a, "--seconds")) {
            o.seconds = std.fmt.parseInt(u32, v, 10) catch return null;
        } else if (std.mem.eql(u8, a, "--codec")) {
            o.codec = std.meta.stringToEnum(media.Encoder.Codec, v) orelse return null;
        } else if (std.mem.eql(u8, a, "--qp")) {
            o.qp = std.fmt.parseInt(u8, v, 10) catch return null;
        } else if (std.mem.eql(u8, a, "--audio")) {
            o.audio = std.meta.stringToEnum(@FieldType(Options, "audio"), v) orelse return null;
        } else return null;
    }
    return o;
}
