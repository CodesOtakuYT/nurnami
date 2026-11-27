//! The project rendered to a file, on its own thread, two ways:
//!
//!   * smart (first choice): the timeline is planned (editor.smart) into
//!     stretches copied straight from files — whole GOPs, lossless, no decode —
//!     and stretches drawn (composited, encoded in the copied files' format, as
//!     closed runs); media.cut writes both; the project's mixed audio is encoded
//!     and muxed beside them. MKV (parameter sets change in band between runs).
//!   * full: every frame composited and encoded at the chosen codec, quality,
//!     size and frame rate; the audio mix encoded; MP4 or MKV by the extension.
//!
//! Drawing is shared (`Renderer`): every video lane decoded by its own
//! VideoSource (fitted to the canvas), at each output time a lane shows its
//! latest frame or a title's picture with the Scene's transforms and camera.
//! The job owns copies of everything it reads; progress and outcome are atomics.
const Export = @This();
const std = @import("std");
const rtm = @import("runtime");
const gpu = rtm.gpu;
const media = rtm.media;
const vk = gpu.vk;
const container = @import("container");
const c = @import("c");
const Project = @import("timeline").Project;
const Scene = @import("Scene.zig");
const TextLayers = @import("TextLayers.zig");
const VectorLayers = @import("VectorLayers.zig");
const smart = @import("smart.zig");

pub const State = enum(u8) { running, done, failed, cancelled };

/// What the export is doing now (for the host's progress view).
pub const Stage = enum(u8) { planning, copying, drawing, audio, muxing, finishing };

pub const Mode = enum { smart, full };

/// What the file will be.
pub const Settings = struct {
    mode: Mode = .smart,
    /// Full render: codec, constant QP (lower = better, larger; null: the
    /// encoder's default), output size (null: the canvas), frame rate.
    codec: media.Encoder.Codec = .h264,
    qp: ?u8 = null,
    size: ?[2]u32 = null,
    fps: u32 = 30,
};

pub const Job = struct {
    /// Owned by the job from here on.
    project: Project,
    lanes: []Scene.Lane,
    dissolves: []Scene.Dissolve,
    paths: [][]u8,
    video: []media.EditList,
    audio: []rtm.Player.AudioTrack,
    canvas: [2]u32,
    /// A file is deeper than 8 bits.
    deep: bool = true,
    duration: i64,
    settings: Settings = .{},
    out: []u8,
    font: []const u8,
};

/// After the fact: how it went.
pub const Report = struct {
    copied_ns: i64 = 0,
    drawn_ns: i64 = 0,
    frames_encoded: u64 = 0,
    /// Smart: GOPs in the output, and of them copied untouched.
    gops: u32 = 0,
    gops_copied: u32 = 0,
};

gpa: std.mem.Allocator,
device: *rtm.Device,
job: Job,
thread: std.Thread = undefined,
state: std.atomic.Value(State) = .init(.running),
/// Progress: timeline ns done of the duration.
done_ns: std.atomic.Value(i64) = .init(0),
cancel: std.atomic.Value(bool) = .init(false),
err: ?anyerror = null,
report: Report = .{},
stage: std.atomic.Value(Stage) = .init(.planning),
/// The smart plan (set once planned; read-only after): which stretches of the
/// timeline are copied and which drawn.
plan: []const smart.Piece = &.{},
/// Audio copied with the video (an untouched cut) rather than mixed.
audio_copied: bool = false,
/// What the output really is, as decided GOP by GOP (smart): copied or
/// re-encoded stretches in output time. Appended by the export thread under
/// `actual_lock`.
actual: std.ArrayList(Actual) = .empty,
actual_lock: rtm.sys.SpinLock = .{},

pub const Actual = struct { t0: i64, t1: i64, reencoded: bool };

/// The output's stretches so far, copied into `out` (the UI's frame allocator).
pub fn actualSoFar(e: *Export, gpa: std.mem.Allocator) []Actual {
    e.actual_lock.lock();
    defer e.actual_lock.unlock();
    return gpa.dupe(Actual, e.actual.items) catch &.{};
}

fn noteGop(ctx: *anyopaque, t0: i64, t1: i64, reencoded: bool) void {
    const e: *Export = @ptrCast(@alignCast(ctx));
    e.actual_lock.lock();
    defer e.actual_lock.unlock();
    // Join with the previous stretch of the same kind.
    if (e.actual.items.len > 0) {
        const last = &e.actual.items[e.actual.items.len - 1];
        if (last.reencoded == reencoded and last.t1 >= t0 - std.time.ns_per_ms) {
            last.t1 = @max(last.t1, t1);
            return;
        }
    }
    e.actual.append(e.gpa, .{ .t0 = t0, .t1 = t1, .reencoded = reencoded }) catch {};
}

/// Starts the job (owned from here, freed with the export).
pub fn start(gpa: std.mem.Allocator, device: *rtm.Device, job: Job) !*Export {
    const e = try gpa.create(Export);
    errdefer gpa.destroy(e);
    e.* = .{ .gpa = gpa, .device = device, .job = job };
    e.thread = try std.Thread.spawn(.{}, run, .{e});
    return e;
}

/// Stops it if running (the file is left as far as it got) and frees it.
pub fn destroy(e: *Export) void {
    e.cancel.store(true, .release);
    e.thread.join();
    const j = &e.job;
    j.project.deinit();
    e.gpa.free(j.lanes);
    e.gpa.free(j.dissolves);
    for (j.paths) |p| e.gpa.free(p);
    e.gpa.free(j.paths);
    for (j.video) |l| l.deinit(e.gpa);
    e.gpa.free(j.video);
    for (j.audio) |a| a.list.deinit(e.gpa);
    e.gpa.free(j.audio);
    e.gpa.free(j.out);
    e.gpa.free(e.plan);
    e.actual.deinit(e.gpa);
    e.gpa.destroy(e);
}

pub fn progress(e: *const Export) f32 {
    return std.math.clamp(@as(f32, @floatFromInt(e.done_ns.load(.acquire))) / @as(f32, @floatFromInt(@max(1, e.job.duration))), 0, 1);
}

fn run(e: *Export) void {
    const r = switch (e.job.settings.mode) {
        .smart => e.renderSmart(),
        .full => e.renderFull(),
    };
    r catch |err| {
        e.err = err;
        e.state.store(.failed, .release);
        return;
    };
    e.state.store(if (e.cancel.load(.acquire)) .cancelled else .done, .release);
}

// ── drawing ──

/// A lane's decoder and the frames it holds: the one shown, the next (peeked).
const Lane = struct {
    src: *media.VideoSource,
    cur: ?media.VideoSource.Ready = null,
    next: ?media.VideoSource.Ready = null,
    ended: bool = false,
    /// Our timeline point after which `cur` isn't read.
    cur_after: u64 = 0,
    /// A seek in flight: frames before its flush marker are dropped.
    seek_gen: ?u32 = null,
};

/// The project's picture at any time, drawn into an image (recorded on the
/// caller's commands). Times increase between `seek`s.
const Renderer = struct {
    e: *Export,
    rec: *gpu.Recorder,
    lanes: []Lane,
    comp: media.Composite,
    texts: TextLayers,
    vectors: VectorLayers,
    scene: Scene,
    waits: [media.Composite.max_layers + 1]vk.SemaphoreSubmitInfo = undefined,

    fn init(r: *Renderer, e: *Export, rec: *gpu.Recorder) !void {
        const gpa = e.gpa;
        const j = &e.job;
        const dev = e.device;
        const paths: []const []const u8 = @ptrCast(j.paths);
        r.* = .{ .e = e, .rec = rec, .lanes = try gpa.alloc(Lane, j.video.len), .comp = undefined, .texts = undefined, .vectors = VectorLayers.init(gpa), .scene = .{ .project = &j.project, .lanes = j.lanes, .dissolves = j.dissolves } };
        errdefer gpa.free(r.lanes);
        var made: usize = 0;
        errdefer for (r.lanes[0..made]) |*l| l.src.destroy();
        for (j.video, 0..) |list, i| {
            r.lanes[i] = .{ .src = try media.VideoSource.create(gpa, try dev.mediaDevice(), &dev.heap, try dev.converter(), &rec.timeline, paths[0], .{ .looping = false, .list = list, .paths = paths, .canvas = j.canvas, .deep = j.deep, .ring = 3 }) };
            made += 1;
        }
        r.comp = try media.Composite.init(&dev.ctx);
        errdefer r.comp.deinit(&dev.ctx);
        r.texts = try TextLayers.init(gpa, j.font, j.canvas);
    }

    /// The GPU is past every use (the caller waited).
    fn deinit(r: *Renderer) void {
        const dev = r.e.device;
        for (r.lanes) |*l| {
            if (l.cur) |x| l.src.recycle(x.slot, l.cur_after);
            l.src.destroy();
        }
        r.e.gpa.free(r.lanes);
        r.texts.deinit(&dev.ctx, &dev.heap);
        r.vectors.deinit(&dev.ctx, &dev.heap);
        r.comp.deinit(&dev.ctx);
    }

    /// Jump: every lane lands exactly on `t` (frames before it dropped).
    fn seek(r: *Renderer, t: i64, after: u64) void {
        for (r.lanes) |*l| {
            if (l.cur) |x| l.src.recycle(x.slot, @max(after, l.cur_after));
            if (l.next) |x| if (!x.flush and !x.eof) l.src.recycle(x.slot, 0);
            l.* = .{ .src = l.src, .seek_gen = l.src.requestSeek(t, .exact) };
        }
    }

    /// The picture at `t` into storage image `target` (`size`: the canvas or a
    /// scaled output), recorded on `cmd`; the waits its submit needs.
    fn draw(r: *Renderer, cmd: vk.CommandBufferProxy, target: gpu.Heap.Index, size: [2]u32, t: i64, after: u64) ![]const vk.SemaphoreSubmitInfo {
        const e = r.e;
        const j = &e.job;
        const dev = e.device;
        for (r.lanes) |*l| try advance(l, t, after, &e.cancel);
        dev.heap.bind(cmd);
        for (j.project.tracks.items) |*tr| if (tr.kind == .video) for (tr.clips.items) |cl| {
            if (j.project.sources.items[cl.source].text != null) try r.texts.ensure(&dev.ctx, &dev.heap, r.rec, cmd, &j.project, cl.source);
        };
        dev.heap.bind(cmd);
        var layers: [media.Composite.max_layers]media.Composite.Layer = undefined;
        var n: usize = 0;
        var nw: usize = 0;
        for (r.lanes, 0..) |*l, i| {
            const x = l.cur orelse continue;
            if (n == layers.len) break;
            // A shape: drawn now for this frame, as vectors at the output's size.
            if (r.scene.clipOn(i, t)) |on| if (j.project.sources.items[on.clip.source].shape) |shape| if (!j.lanes[i].aux) {
                var vv = media.Composite.View.identity(j.canvas);
                vv.zoom = @min(@as(f32, @floatFromInt(size[0])) / @as(f32, @floatFromInt(j.canvas[0])), @as(f32, @floatFromInt(size[1])) / @as(f32, @floatFromInt(j.canvas[1])));
                vv.camera = r.scene.camera(t);
                try r.vectors.draw(&dev.ctx, &dev.heap, r.rec, cmd, i, shape, r.scene.xfAt(on.clip, t), vv, size);
                dev.heap.bind(cmd);
            };
            const own: ?gpu.Heap.Index = if (r.scene.clipOn(i, t)) |on| (if (j.project.sources.items[on.clip.source].shape != null and !j.lanes[i].aux) r.vectors.image(i) else if (j.project.sources.items[on.clip.source].text != null and !j.lanes[i].aux) r.texts.image(on.clip.source) else null) else null;
            layers[n] = .{ .image = own orelse l.src.pool[x.slot].sampled, .xf = r.scene.laneTransform(i, t) };
            n += 1;
            r.waits[nw] = .{ .semaphore = l.src.timeline().semaphore, .value = x.value, .stage_mask = .{ .compute_shader = true }, .device_index = 0 };
            nw += 1;
        }
        // The canvas seen whole at the output's size.
        var view = media.Composite.View.identity(j.canvas);
        view.zoom = @min(@as(f32, @floatFromInt(size[0])) / @as(f32, @floatFromInt(j.canvas[0])), @as(f32, @floatFromInt(size[1])) / @as(f32, @floatFromInt(j.canvas[1])));
        view.camera = r.scene.camera(t);
        r.comp.record(&dev.ctx, cmd, &dev.heap, layers[0..n], target, size, view);
        return r.waits[0..nw];
    }

    /// The lanes' frames drawn at `value` on our timeline are read up to it.
    fn drawn(r: *Renderer, value: u64) void {
        for (r.lanes) |*l| if (l.cur != null) {
            l.cur_after = value;
        };
    }
};

/// Lane `l` to its latest frame at or before `t` (frames older than that go
/// back: read up to `after`). Waits for the decoder while it's behind.
fn advance(l: *Lane, t: i64, after: u64, cancel: *const std.atomic.Value(bool)) !void {
    while (!l.ended) {
        if (l.next == null) {
            l.next = l.src.poll() orelse {
                if (l.src.failed.load(.acquire)) return error.DecodeFailed;
                if (cancel.load(.acquire)) return;
                // Until the decoder says it has more (or 50 ms: a cancel).
                const linux = std.os.linux;
                var pfd = [_]linux.pollfd{.{ .fd = l.src.ready_ev.fd, .events = linux.POLL.IN, .revents = 0 }};
                if (linux.poll(&pfd, 1, 50) > 0) {
                    var v: u64 = 0;
                    _ = linux.read(l.src.ready_ev.fd, std.mem.asBytes(&v), 8);
                }
                continue;
            };
        }
        const x = l.next.?;
        if (x.flush) {
            l.next = null;
            if (l.seek_gen) |g| if (x.value == g) {
                l.seek_gen = null;
            };
            continue;
        }
        if (l.seek_gen != null) { // from before the seek: back it goes
            if (!x.eof) l.src.recycle(x.slot, 0);
            l.next = null;
            continue;
        }
        if (x.eof) {
            l.ended = true;
            l.next = null;
            return;
        }
        // A frame not shown yet: wait until its time.
        if (x.pts > t and l.cur != null) return;
        if (l.cur) |old| l.src.recycle(old.slot, @max(after, l.cur_after));
        l.cur = x;
        l.cur_after = 0;
        l.next = null;
    }
}

// ── full ──

fn renderFull(e: *Export) !void {
    const gpa = e.gpa;
    const j = &e.job;
    const st = j.settings;
    const dev = e.device;
    const ctx = &dev.ctx;
    const heap = &dev.heap;
    var rec = try gpu.Recorder.init(ctx, gpa, ctx.main);
    defer rec.deinit(ctx);
    var last: u64 = 0;
    defer if (last > 0) rec.wait(ctx, last) catch {};
    var r: Renderer = undefined;
    try r.init(e, &rec);
    defer r.deinit();
    var cc = gpu.ColorConvert.init(gpa, ctx);
    defer cc.deinit();
    const size: [2]u32 = st.size orelse j.canvas;
    const w = size[0] & ~@as(u32, 1);
    const h = size[1] & ~@as(u32, 1);
    const out_id = try ctx.resources.createImage(ctx, "export: frame", .{ .format = .r16g16b16a16_sfloat, .extent = .{ .width = w, .height = h }, .usage = .{ .storage = true, .sampled = true }, .tiling = .device });
    defer ctx.resources.destroy(ctx, .image, out_id);
    const out = ctx.resources.get(.image, out_id);
    const out_st = try heap.image(ctx, .storage, out.handle, out.format);
    defer heap.release(out_st);

    const mux = try container.Mux.create(gpa, j.out);
    defer mux.destroy();
    const global = mux.fmt.oformat.*.flags & c.AVFMT_GLOBALHEADER != 0;
    const tb: c.AVRational = .{ .num = 1, .den = @intCast(st.fps) };
    // Lanes hold source-encoded R'G'B' (SDR here): the encoder takes it as such.
    const venc = try media.Encoder.open(gpa, try dev.mediaDevice(), .{
        .codec = st.codec,
        .width = w,
        .height = h,
        .time_base = tb,
        .framerate = .{ .num = @intCast(st.fps), .den = 1 },
        .qp = st.qp,
        .global_header = global,
        .signal = .{ .yuv = .{ .matrix = .bt709, .range = .limited, .depth = 8 }, .transfer = .gamma22, .primaries = .bt709 },
        .rgb = .{ .heap = heap, .convert = &cc, .transfer = .gamma22 },
    });
    defer venc.close();
    const v_out = try mux.addStream(venc.params, tb);
    var audio = try AudioOut.init(e, mux, global);
    defer audio.deinit();
    try mux.begin();
    const pkt: *c.AVPacket = c.av_packet_alloc() orelse return error.OutOfMemory;
    defer {
        var p: [*c]c.AVPacket = pkt;
        c.av_packet_free(&p);
    }

    e.stage.store(.drawing, .release);
    const frames: u32 = @intCast(@max(1, @divTrunc(j.duration * st.fps + std.time.ns_per_s - 1, std.time.ns_per_s)));
    var enc_after: u64 = 0; // the encoder's read of the frame image
    var k: u32 = 0;
    while (k < frames) : (k += 1) {
        if (e.cancel.load(.acquire)) break;
        const t: i64 = @intCast(@divTrunc(@as(i128, k) * std.time.ns_per_s, st.fps));
        const cmd = try rec.begin(ctx);
        gpu.barrier(cmd, gpu.Scope.compute_sample, gpu.Scope.compute_write);
        const waits = try r.draw(cmd, out_st, .{ w, h }, t, last);
        gpu.barrier(cmd, gpu.Scope.compute_write, gpu.Scope.compute_sample);
        // The encoder is done with the previous frame before this one overwrites it.
        var all: [media.Composite.max_layers + 2]vk.SemaphoreSubmitInfo = undefined;
        @memcpy(all[0..waits.len], waits);
        var nw = waits.len;
        if (enc_after > 0) {
            all[nw] = .{ .semaphore = venc.timeline().semaphore, .value = enc_after, .stage_mask = .{ .compute_shader = true }, .device_index = 0 };
            nw += 1;
        }
        last = try rec.submit(ctx, all[0..nw], &.{});
        r.drawn(last);
        enc_after = try venc.encodeImage(out, .{ .semaphore = rec.timeline.semaphore, .value = last, .stage_mask = .{ .compute_shader = true }, .device_index = 0 }, k);
        e.report.frames_encoded += 1;
        try audio.pull(t + @divTrunc(std.time.ns_per_s, st.fps));
        while (try venc.receive(pkt)) try mux.write(v_out, pkt);
        try audio.drain(pkt);
        e.done_ns.store(t, .release);
    }
    e.stage.store(.finishing, .release);
    try audio.pull(j.duration);
    try venc.flush();
    try audio.flush();
    while (try venc.receive(pkt)) try mux.write(v_out, pkt);
    try audio.drain(pkt);
    try mux.finish();
    e.report.drawn_ns = j.duration;
    e.done_ns.store(j.duration, .release);
}

// ── smart ──

fn renderSmart(e: *Export) !void {
    const gpa = e.gpa;
    const j = &e.job;
    const dev = e.device;
    const ctx = &dev.ctx;
    // Which files' video can be copied, as far as format goes.
    const streams = try gpa.alloc(?smart.Stream, j.project.sources.items.len);
    defer gpa.free(streams);
    for (streams, j.project.sources.items) |*s, src| s.* = if (src.drawn()) null else streamOf(gpa, src.path);
    const scene: Scene = .{ .project = &j.project, .lanes = j.lanes, .dissolves = j.dissolves };
    const plan = try smart.plan(gpa, scene, j.duration, streams);
    e.plan = plan; // freed with the export
    const copies = for (plan) |p| {
        if (p == .file) break true;
    } else false;
    // Nothing to copy: every frame is drawn — a full render in the copy format's
    // place (MKV, H.264).
    if (!copies) return e.renderFull();
    // A plain cut (nothing drawn, the sound as the picture's files have it):
    // every packet, audio too, copied straight into the output.
    const drawn_any = for (plan) |p| {
        if (p == .drawn) break true;
    } else false;
    e.audio_copied = !drawn_any and e.audioFollowsPicture();

    var rec = try gpu.Recorder.init(ctx, gpa, ctx.main);
    defer rec.deinit(ctx);
    // The renderer (decoding every lane) only once something is drawn.
    var r: Renderer = undefined;
    var r_made = false;
    defer if (r_made) {
        rec.wait(ctx, rec.timeline.value) catch {};
        r.deinit();
    };
    // Drawn pieces: the renderer, seeking to each one's start.
    const Drawer = struct {
        e: *Export,
        r: *Renderer,
        made: *bool,
        at: ?i64 = null,
        fn record(ctx_: *anyopaque, rc: *gpu.Recorder, cmd: vk.CommandBufferProxy, target: gpu.Heap.Index, size: [2]u32, t: i64) anyerror![]const vk.SemaphoreSubmitInfo {
            const d: *@This() = @ptrCast(@alignCast(ctx_));
            if (!d.made.*) {
                try d.r.init(d.e, rc);
                d.made.* = true;
            }
            d.e.stage.store(.drawing, .release);
            if (d.at == null or t < d.at.? or t - d.at.? > std.time.ns_per_s) d.r.seek(t, rc.timeline.value);
            d.at = t;
            const w = try d.r.draw(cmd, target, size, t, rc.timeline.value);
            d.r.drawn(rc.timeline.value + 1); // this submit
            d.e.done_ns.store(t, .release);
            return w;
        }
    };
    var drawer: Drawer = .{ .e = e, .r = &r, .made = &r_made };
    const pieces = try gpa.alloc(media.cut.Piece, plan.len);
    defer gpa.free(pieces);
    for (pieces, plan) |*p, x| p.* = switch (x) {
        .file => |f| blk: {
            e.report.copied_ns += f.out - f.in;
            break :blk .{ .file = .{ .path = j.paths[f.source], .in = f.in, .out = f.out } };
        },
        .drawn => |d| blk: {
            e.report.drawn_ns += d.len;
            break :blk .{ .rendered = .{ .len = d.len, .t0 = d.t0, .draw = .{ .ctx = &drawer, .record = Drawer.record } } };
        },
    };
    e.stage.store(.copying, .release);
    if (e.audio_copied) {
        const st0 = try media.cut.renderPieces(gpa, try dev.mediaDevice(), &dev.heap, pieces, j.out, .{ .audio = true, .progress = .{ .ctx = e, .f = progressFn(plan) }, .rec = &rec, .gop = .{ .ctx = e, .f = noteGop } });
        e.report.frames_encoded = st0.frames_encoded;
        e.report.gops = st0.gops;
        e.report.gops_copied = st0.gops - st0.reencoded_gops;
        e.done_ns.store(j.duration, .release);
        return;
    }
    // Video (copied + drawn runs) into a temporary file, then with the mix.
    var tmp_buf: [4096]u8 = undefined;
    const tmp = try std.fmt.bufPrint(&tmp_buf, "{s}.video.mkv", .{j.out});
    defer {
        var z: [4097]u8 = undefined;
        if (std.fmt.bufPrintSentinel(&z, "{s}", .{tmp}, 0)) |p| {
            _ = std.os.linux.unlink(p.ptr);
        } else |_| {}
    }

    // One recorder for the runs and the drawing (the lanes' frames are given
    // back against its timeline).
    const stats = try media.cut.renderPieces(gpa, try dev.mediaDevice(), &dev.heap, pieces, tmp, .{ .audio = false, .progress = .{ .ctx = e, .f = progressFn(plan) }, .rec = &rec, .gop = .{ .ctx = e, .f = noteGop } });
    e.stage.store(.audio, .release);
    e.report.frames_encoded = stats.frames_encoded;
    e.report.gops = stats.gops;
    e.report.gops_copied = stats.gops - stats.reencoded_gops;
    e.stage.store(.muxing, .release);
    try e.muxWithAudio(tmp);
    e.done_ns.store(j.duration, .release);
}

/// Progress by pieces: the timeline end of the last piece written.
fn progressFn(plan: []const smart.Piece) *const fn (*anyopaque, u64, u64) void {
    _ = plan;
    return struct {
        fn f(ctx_: *anyopaque, done: u64, _: u64) void {
            const ex: *Export = @ptrCast(@alignCast(ctx_));
            var t: i64 = 0;
            for (ex.plan[0..@min(done, ex.plan.len)]) |p| t += p.len();
            if (ex.stage.load(.acquire) == .drawing) ex.stage.store(.copying, .release);
            ex.done_ns.store(t, .release);
        }
    }.f;
}

/// The sound is the picture's files' own: one audio track at full gain, each of
/// its clips the linked twin of a video clip (same file, footage, place), no
/// fades — so the files' audio packets can be copied with the video.
fn audioFollowsPicture(e: *const Export) bool {
    const p = &e.job.project;
    var audio_tracks: usize = 0;
    for (p.tracks.items) |*t| if (t.kind == .audio and t.clips.items.len > 0) {
        audio_tracks += 1;
        if (t.muted or t.gain != 1) return false;
        for (t.clips.items) |a| {
            if (a.xf.fade_in != 0 or a.xf.fade_out != 0 or a.xf.dissolve != 0) return false;
            var twin = false;
            for (p.tracks.items) |*v| if (v.kind == .video) for (v.clips.items) |vc| {
                if (vc.source == a.source and vc.in == a.in and vc.out == a.out and vc.at == a.at) twin = true;
            };
            if (!twin) return false;
        }
    };
    if (audio_tracks != 1) return false;
    // Every video clip's file has audio, with its twin on the audio track.
    for (p.tracks.items) |*v| if (v.kind == .video) for (v.clips.items) |vc| {
        if (!p.sources.items[vc.source].has_audio) return false;
    };
    return true;
}

/// The video file `video` and the project's mixed audio, into the output.
fn muxWithAudio(e: *Export, video: []const u8) !void {
    const gpa = e.gpa;
    const j = &e.job;
    const src = try container.Demux.open(gpa, video);
    defer src.close();
    const vi = src.best(.video) orelse return error.NoVideo;
    const mux = try container.Mux.create(gpa, j.out);
    defer mux.destroy();
    const global = mux.fmt.oformat.*.flags & c.AVFMT_GLOBALHEADER != 0;
    const vst = src.stream(vi);
    const v_out = try mux.addStream(vst.params, vst.time_base);
    var audio = try AudioOut.init(e, mux, global);
    defer audio.deinit();
    try mux.begin();
    const pkt: *c.AVPacket = c.av_packet_alloc() orelse return error.OutOfMemory;
    defer {
        var p: [*c]c.AVPacket = pkt;
        c.av_packet_free(&p);
    }
    const apkt: *c.AVPacket = c.av_packet_alloc() orelse return error.OutOfMemory;
    defer {
        var p: [*c]c.AVPacket = apkt;
        c.av_packet_free(&p);
    }
    // Video packets in order; the audio encoded up to each one's time
    // (interleaved as they go).
    while (try src.read(pkt)) {
        if (pkt.stream_index != vi) continue;
        const ts = if (pkt.dts != c.AV_NOPTS_VALUE) pkt.dts else pkt.pts;
        if (ts != c.AV_NOPTS_VALUE) try audio.pull(c.av_rescale_q(ts, vst.time_base, container.Demux.ns_base));
        try audio.drain(apkt);
        try mux.write(v_out, pkt);
        if (e.cancel.load(.acquire)) break;
    }
    try audio.pull(j.duration);
    try audio.flush();
    try audio.drain(apkt);
    try mux.finish();
}

/// A file's video stream, if it has one (codec, size, time base).
fn streamOf(gpa: std.mem.Allocator, path: []const u8) ?smart.Stream {
    const d = container.Demux.open(gpa, path) catch return null;
    defer d.close();
    const vi = d.best(.video) orelse return null;
    const s = d.stream(vi);
    return .{ .codec = @intCast(s.params.codec_id), .size = .{ @intCast(s.params.width), @intCast(s.params.height) }, .time_base = .{ s.time_base.num, s.time_base.den } };
}

// ── audio ──

/// The project's audio tracks mixed (gains, mutes, fades, crossfades) and
/// encoded (AAC) into the output; none if the project has no audio.
const AudioOut = struct {
    e: *Export,
    mix: ?media.AudioMix = null,
    enc: ?*media.AudioEncoder = null,
    out: u32 = 0,
    mux: *container.Mux,
    done: bool = false,

    fn init(e: *Export, mux: *container.Mux, global: bool) !AudioOut {
        var a: AudioOut = .{ .e = e, .mux = mux };
        const j = &e.job;
        if (j.audio.len == 0) return a;
        a.mix = try media.AudioMix.init(e.gpa, .{});
        errdefer a.mix.?.deinit();
        for (j.audio) |t| {
            const l = try a.mix.?.addLane(@ptrCast(j.paths), t.list, false);
            l.gain = t.gain;
            l.muted = t.muted;
        }
        try a.mix.?.restart(0);
        a.enc = try media.AudioEncoder.open(.{ .global_header = global });
        a.out = try mux.addStream(a.enc.?.params, a.enc.?.timeBase());
        return a;
    }

    fn deinit(a: *AudioOut) void {
        if (a.enc) |x| x.close();
        if (a.mix) |*m| m.deinit();
    }

    /// Mixed and encoded up to `until` (ns, not past the project's end).
    fn pull(a: *AudioOut, until: i64) !void {
        const mix = &(a.mix orelse return);
        const end = a.e.job.duration;
        while (!a.done and mix.pts < @min(until, end)) {
            const ch = try mix.next() orelse {
                a.done = true;
                return;
            };
            const left = @divTrunc((end - ch.pts_ns) * 48000, std.time.ns_per_s);
            if (left <= 0) {
                a.done = true;
                return;
            }
            const frames = @min(ch.frames, @as(usize, @intCast(left)));
            try a.enc.?.encode(ch.samples[0 .. frames * 2], @divTrunc(ch.pts_ns * 48000, std.time.ns_per_s));
        }
    }

    fn flush(a: *AudioOut) !void {
        if (a.enc) |x| try x.flush();
    }

    fn drain(a: *AudioOut, pkt: *c.AVPacket) !void {
        const enc = a.enc orelse return;
        while (try enc.receive(pkt)) try a.mux.write(a.out, pkt);
    }
};
