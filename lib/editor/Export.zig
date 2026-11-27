//! The project rendered to a file, on its own thread: every video lane decoded
//! (a VideoSource each, not looping, frames fitted to the canvas), composited at
//! a fixed frame rate — at each output time a lane shows its latest frame, a
//! title its picture, with the Scene's transforms and camera at that time —,
//! encoded on the GPU (H.264, RGB → NV12 by ColorConvert), the audio tracks mixed
//! (AudioMix) and encoded (AAC), both muxed. The CPU only moves packets and
//! samples; nothing waits on the GPU except at the end.
//!
//! The job owns copies of everything it reads (the project, its lists): the
//! editor goes on editing meanwhile. Progress and the outcome are atomics.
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

pub const State = enum(u8) { running, done, failed, cancelled };

pub const Job = struct {
    /// Owned by the job from here on.
    project: Project,
    lanes: []Scene.Lane,
    dissolves: []Scene.Dissolve,
    paths: [][]u8,
    video: []media.EditList,
    audio: []rtm.Player.AudioTrack,
    canvas: [2]u32,
    duration: i64,
    fps: u32 = 30,
    out: []u8,
    font: []const u8,
};

gpa: std.mem.Allocator,
device: *rtm.Device,
job: Job,
thread: std.Thread = undefined,
state: std.atomic.Value(State) = .init(.running),
frames_done: std.atomic.Value(u32) = .init(0),
frames_total: u32,
cancel: std.atomic.Value(bool) = .init(false),
err: ?anyerror = null,

/// Starts the job (owned from here, freed with the export).
pub fn start(gpa: std.mem.Allocator, device: *rtm.Device, job: Job) !*Export {
    const e = try gpa.create(Export);
    errdefer gpa.destroy(e);
    const total: u32 = @intCast(@divTrunc(job.duration * job.fps + std.time.ns_per_s - 1, std.time.ns_per_s));
    e.* = .{ .gpa = gpa, .device = device, .job = job, .frames_total = @max(1, total) };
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
    e.gpa.destroy(e);
}

pub fn progress(e: *const Export) f32 {
    return @as(f32, @floatFromInt(e.frames_done.load(.acquire))) / @as(f32, @floatFromInt(e.frames_total));
}

fn run(e: *Export) void {
    e.render() catch |err| {
        e.err = err;
        e.state.store(.failed, .release);
        return;
    };
    e.state.store(if (e.cancel.load(.acquire)) .cancelled else .done, .release);
}

/// A lane's decoder and the frames it holds: the one shown, the next (peeked).
const Lane = struct {
    src: *media.VideoSource,
    cur: ?media.VideoSource.Ready = null,
    next: ?media.VideoSource.Ready = null,
    ended: bool = false,
    /// Our timeline point after which `cur` isn't read.
    cur_after: u64 = 0,
};

fn render(e: *Export) !void {
    const gpa = e.gpa;
    const j = &e.job;
    const dev = e.device;
    const ctx = &dev.ctx;
    const heap = &dev.heap;
    const mdev = try dev.mediaDevice();
    const conv = try dev.converter();
    var rec = try gpu.Recorder.init(ctx, gpa, ctx.main);
    defer rec.deinit(ctx);
    var last: u64 = 0;
    // Whatever happens, the GPU is past our work before anything is freed.
    defer if (last > 0) rec.wait(ctx, last) catch {};

    const paths: []const []const u8 = @ptrCast(j.paths);
    var lanes = try gpa.alloc(Lane, j.video.len);
    defer gpa.free(lanes);
    var made: usize = 0;
    defer for (lanes[0..made]) |*l| {
        if (l.cur) |r| l.src.recycle(r.slot, l.cur_after);
        l.src.destroy();
    };
    for (j.video, 0..) |list, i| {
        lanes[i] = .{ .src = try media.VideoSource.create(gpa, mdev, heap, conv, &rec.timeline, paths[0], .{ .looping = false, .list = list, .paths = paths, .canvas = j.canvas }) };
        made += 1;
    }

    var comp = try media.Composite.init(ctx);
    defer comp.deinit(ctx);
    var texts = try TextLayers.init(gpa, j.font, j.canvas);
    defer texts.deinit(ctx, heap);
    var cc = gpu.ColorConvert.init(gpa, ctx);
    defer cc.deinit();
    const out_id = try ctx.resources.createImage(ctx, "export: frame", .{ .format = .r16g16b16a16_sfloat, .extent = .{ .width = j.canvas[0], .height = j.canvas[1] }, .usage = .{ .storage = true, .sampled = true }, .tiling = .device });
    defer ctx.resources.destroy(ctx, .image, out_id);
    const out = ctx.resources.get(.image, out_id);
    const out_st = try heap.image(ctx, .storage, out.handle, out.format);
    defer heap.release(out_st);

    const mux = try container.Mux.create(gpa, j.out);
    defer mux.destroy();
    const global = mux.fmt.oformat.*.flags & c.AVFMT_GLOBALHEADER != 0;
    const tb: c.AVRational = .{ .num = 1, .den = @intCast(j.fps) };
    // Lanes hold source-encoded R'G'B' (SDR here): the encoder takes it as such.
    const venc = try media.Encoder.open(gpa, mdev, .{
        .codec = .h264,
        .width = j.canvas[0] & ~@as(u32, 1),
        .height = j.canvas[1] & ~@as(u32, 1),
        .time_base = tb,
        .framerate = .{ .num = @intCast(j.fps), .den = 1 },
        .global_header = global,
        .signal = .{ .yuv = .{ .matrix = .bt709, .range = .limited, .depth = 8 }, .transfer = .gamma22, .primaries = .bt709 },
        .rgb = .{ .heap = heap, .convert = &cc, .transfer = .gamma22 },
    });
    defer venc.close();
    const v_out = try mux.addStream(venc.params, tb);
    const has_audio = j.audio.len > 0;
    var mix = try media.AudioMix.init(gpa, .{});
    defer mix.deinit();
    const aenc: ?*media.AudioEncoder = if (has_audio) try media.AudioEncoder.open(.{ .global_header = global }) else null;
    defer if (aenc) |a| a.close();
    const a_out: u32 = if (aenc) |a| try mux.addStream(a.params, a.timeBase()) else 0;
    if (has_audio) {
        for (j.audio) |t| {
            const l = try mix.addLane(paths, t.list, false);
            l.gain = t.gain;
            l.muted = t.muted;
        }
        try mix.restart(0);
    }
    try mux.begin();
    const pkt = c.av_packet_alloc() orelse return error.OutOfMemory;
    defer {
        var p: [*c]c.AVPacket = pkt;
        c.av_packet_free(&p);
    }

    const scene: Scene = .{ .project = &j.project, .lanes = j.lanes, .dissolves = j.dissolves };
    var enc_after: u64 = 0; // the encoder's read of the frame image
    var audio_done = !has_audio;
    var k: u32 = 0;
    while (k < e.frames_total) : (k += 1) {
        if (e.cancel.load(.acquire)) break;
        const t: i64 = @intCast(@divTrunc(@as(i128, k) * std.time.ns_per_s, j.fps));
        // Each lane: its latest frame at or before t.
        for (lanes) |*l| try advance(l, t, last, &e.cancel);
        const cmd = try rec.begin(ctx);
        heap.bind(cmd);
        // Titles shown at t, drawn (once each).
        for (j.project.tracks.items) |*tr| if (tr.kind == .video) for (tr.clips.items) |cl| {
            if (j.project.sources.items[cl.source].text != null) try texts.ensure(ctx, heap, &rec, cmd, &j.project, cl.source);
        };
        heap.bind(cmd);
        var layers: [media.Composite.max_layers]media.Composite.Layer = undefined;
        var n: usize = 0;
        var waits: [media.Composite.max_layers + 1]vk.SemaphoreSubmitInfo = undefined;
        var nw: usize = 0;
        for (lanes, 0..) |*l, i| {
            const r = l.cur orelse continue;
            if (n == layers.len) break;
            const own: ?gpu.Heap.Index = if (scene.clipOn(i, t)) |on| (if (j.project.sources.items[on.clip.source].text != null and !j.lanes[i].aux) texts.image(on.clip.source) else null) else null;
            layers[n] = .{ .image = own orelse l.src.pool[r.slot].sampled, .xf = scene.laneTransform(i, t) };
            n += 1;
            waits[nw] = .{ .semaphore = l.src.timeline().semaphore, .value = r.value, .stage_mask = .{ .compute_shader = true }, .device_index = 0 };
            nw += 1;
        }
        // The encoder is done with the previous frame before this one overwrites it.
        if (enc_after > 0) {
            waits[nw] = .{ .semaphore = venc.timeline().semaphore, .value = enc_after, .stage_mask = .{ .compute_shader = true }, .device_index = 0 };
            nw += 1;
        }
        gpu.barrier(cmd, gpu.Scope.compute_sample, gpu.Scope.compute_write);
        var view = media.Composite.View.identity(j.canvas);
        view.camera = scene.camera(t);
        comp.record(ctx, cmd, heap, layers[0..n], out_st, j.canvas, view);
        gpu.barrier(cmd, gpu.Scope.compute_write, gpu.Scope.compute_sample);
        last = try rec.submit(ctx, waits[0..nw], &.{});
        for (lanes) |*l| if (l.cur != null) {
            l.cur_after = last;
        };
        enc_after = try venc.encodeImage(out, .{ .semaphore = rec.timeline.semaphore, .value = last, .stage_mask = .{ .compute_shader = true }, .device_index = 0 }, k);
        // Audio up to the end of this frame.
        if (!audio_done) audio_done = try pullAudio(&mix, aenc.?, t + @divTrunc(std.time.ns_per_s, j.fps), j.duration);
        while (try venc.receive(pkt)) try mux.write(v_out, pkt);
        if (aenc) |a| while (try a.receive(pkt)) try mux.write(a_out, pkt);
        e.frames_done.store(k + 1, .release);
    }
    if (!audio_done) _ = try pullAudio(&mix, aenc.?, j.duration, j.duration);
    try venc.flush();
    if (aenc) |a| try a.flush();
    while (try venc.receive(pkt)) try mux.write(v_out, pkt);
    if (aenc) |a| while (try a.receive(pkt)) try mux.write(a_out, pkt);
    try mux.finish();
}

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
        const r = l.next.?;
        if (r.flush) {
            l.next = null;
            continue;
        }
        if (r.eof) {
            l.ended = true;
            l.next = null;
            return;
        }
        // A frame not shown yet: wait until its time.
        if (r.pts > t and l.cur != null) return;
        if (l.cur) |old| l.src.recycle(old.slot, @max(after, l.cur_after));
        l.cur = r;
        l.cur_after = 0;
        l.next = null;
    }
}

/// Mixed audio encoded up to `until` (ns); true once the mix (or the project) ends.
fn pullAudio(mix: *media.AudioMix, enc: *media.AudioEncoder, until: i64, end: i64) !bool {
    while (mix.pts < @min(until, end)) {
        const ch = try mix.next() orelse return true;
        var frames: usize = ch.frames;
        // Not past the project's end.
        const left = @divTrunc((end - ch.pts_ns) * 48000, std.time.ns_per_s);
        if (left <= 0) return true;
        frames = @min(frames, @as(usize, @intCast(left)));
        try enc.encode(ch.samples[0 .. frames * 2], @divTrunc(ch.pts_ns * 48000, std.time.ns_per_s));
    }
    return mix.pts >= end;
}
