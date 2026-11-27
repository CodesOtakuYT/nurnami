//! The camera as a source to record from (not a timeline element): its live
//! picture for a preview, and while recording, every new frame encoded on the
//! GPU (H.264) with the microphone (AAC) into an MP4 — imported into the media
//! bin when it stops, like any file.
//!
//!   previewing ──record──► recording ──stop──► previewing (the file done)
//!
//! Each new camera frame is converted (capture.Camera.record) into one of two
//! images in turn — the preview shows the newer, the encoder may still read the
//! older —, submitted on our own recorder; a conversion into an image waits for
//! the encoder's read of what it held. Runs on the loop's thread (`update` per
//! app frame); PipeWire callbacks come on the same thread.
const CameraRecorder = @This();
const std = @import("std");
const rtm = @import("runtime");
const gpu = rtm.gpu;
const media = rtm.media;
const sys = rtm.sys;
const audio = rtm.audio;
const vk = gpu.vk;
const capture = @import("capture");
const container = @import("container");
const c = @import("c");

pub const State = enum { previewing, recording };

const Img = struct { id: gpu.ImageId, image: *gpu.Image, storage: gpu.Heap.Index, sampled: gpu.Heap.Index, enc_after: u64 = 0 };

/// Recording to a file: its encoders and container.
const Take = struct {
    path: []u8,
    mux: *container.Mux,
    venc: *media.Encoder,
    v_out: u32,
    aenc: ?*media.AudioEncoder,
    a_out: u32,
    mic: ?*audio.Stream,
    t0: ?i64 = null,
    frames: u64 = 0,
};

gpa: std.mem.Allocator,
rt: *rtm.Runtime,
device: *rtm.Device,
cam: *capture.Camera,
rec: gpu.Recorder,
imgs: [2]?Img = .{ null, null },
size: [2]u32 = .{ 0, 0 },
/// The image the preview shows (the newest), and the camera frame it holds.
shown: usize = 0,
seq: u64 = 0,
cc: gpu.ColorConvert,
take: ?Take = null,
pkt: *c.AVPacket,
pcm: [4096 * 2]f32 = undefined,

/// Opens the session's default camera.
pub fn start(gpa: std.mem.Allocator, rt: *rtm.Runtime, device: *rtm.Device) !*CameraRecorder {
    const r = try gpa.create(CameraRecorder);
    errdefer gpa.destroy(r);
    const cam = try gpa.create(capture.Camera);
    errdefer gpa.destroy(cam);
    try cam.init(gpa, &device.ctx, try rt.pipewireSession(), null);
    errdefer cam.deinit();
    r.* = .{
        .gpa = gpa,
        .rt = rt,
        .device = device,
        .cam = cam,
        .rec = try gpu.Recorder.init(&device.ctx, gpa, device.ctx.main),
        .cc = gpu.ColorConvert.init(gpa, &device.ctx),
        .pkt = c.av_packet_alloc() orelse return error.OutOfMemory,
    };
    return r;
}

/// Stops a recording (the file finished) and the camera.
pub fn destroy(r: *CameraRecorder) void {
    if (r.take != null) {
        if (r.stop()) |p| r.gpa.free(p) else |_| {}
    }
    const ctx = &r.device.ctx;
    r.device.ctx.device.deviceWaitIdle() catch {};
    r.cam.deinit();
    r.gpa.destroy(r.cam);
    for (r.imgs) |m| if (m) |x| r.freeImg(x);
    r.rec.deinit(ctx);
    r.cc.deinit();
    var p: [*c]c.AVPacket = r.pkt;
    c.av_packet_free(&p);
    r.gpa.destroy(r);
}

pub fn state(r: *const CameraRecorder) State {
    return if (r.take != null) .recording else .previewing;
}

/// Seconds recorded so far.
pub fn recorded(r: *const CameraRecorder) f64 {
    const t = r.take orelse return 0;
    const t0 = t.t0 orelse return 0;
    return @as(f64, @floatFromInt(sys.time.monotonicNs() - t0)) / 1e9;
}

/// The preview: the newest frame's image (sampled) and its size; null before
/// the first.
pub fn preview(r: *const CameraRecorder) ?struct { tex: u32, size: [2]u32 } {
    if (r.seq == 0) return null;
    const m = r.imgs[r.shown] orelse return null;
    return .{ .tex = m.sampled.slot(), .size = r.size };
}

fn freeImg(r: *CameraRecorder, m: Img) void {
    const heap = &r.device.heap;
    heap.release(m.storage);
    heap.release(m.sampled);
    r.device.ctx.resources.destroy(&r.device.ctx, .image, m.id);
}

/// Per app frame: a new camera frame converted (and encoded while recording);
/// the microphone's samples encoded; packets into the file. True when a new
/// frame came (the preview changed).
pub fn update(r: *CameraRecorder) !bool {
    var fresh = false;
    if (r.cam.seq != 0 and r.cam.seq != r.seq) {
        try r.convert();
        fresh = true;
    }
    if (r.take) |*t| {
        try r.pullMic(t);
        while (try t.venc.receive(r.pkt)) try t.mux.write(t.v_out, r.pkt);
        if (t.aenc) |a| while (try a.receive(r.pkt)) try t.mux.write(t.a_out, r.pkt);
    }
    return fresh;
}

fn convert(r: *CameraRecorder) !void {
    const ctx = &r.device.ctx;
    const heap = &r.device.heap;
    // Images of the camera's size (a new size: new images; the old ones go
    // once the GPU is idle — a renegotiation is rare).
    if (!std.meta.eql(r.size, r.cam.size)) {
        if (r.take != null) return; // mid-recording: keep the encoder's size (frames skipped)
        r.device.ctx.device.deviceWaitIdle() catch {};
        for (&r.imgs) |*m| if (m.*) |x| {
            r.freeImg(x);
            m.* = null;
        };
        r.size = r.cam.size;
    }
    const next = if (r.seq == 0) 0 else 1 - r.shown;
    if (r.imgs[next] == null) {
        const id = try ctx.resources.createImage(ctx, "editor: camera frame", .{ .format = .r16g16b16a16_sfloat, .extent = .{ .width = r.size[0], .height = r.size[1] }, .usage = .{ .storage = true, .sampled = true }, .tiling = .device });
        const img = ctx.resources.get(.image, id);
        r.imgs[next] = .{ .id = id, .image = img, .storage = try heap.image(ctx, .storage, img.handle, img.format), .sampled = try heap.image(ctx, .sampled, img.handle, img.format) };
    }
    const m = &r.imgs[next].?;
    const cmd = try r.rec.begin(ctx);
    m.image.initBarrier(cmd, gpu.Scope.compute_write);
    heap.bind(cmd);
    gpu.barrier(cmd, gpu.Scope.compute_sample, gpu.Scope.compute_write);
    _ = r.cam.recordAs(cmd, m.storage, r.size, false, true); // linear: the preview draws it as an image
    gpu.barrier(cmd, gpu.Scope.compute_write, gpu.Scope.compute_sample);
    var waits: [1]vk.SemaphoreSubmitInfo = undefined;
    var nw: usize = 0;
    if (r.take) |*t| if (m.enc_after > 0) {
        waits[0] = .{ .semaphore = t.venc.timeline().semaphore, .value = m.enc_after, .stage_mask = .{ .compute_shader = true }, .device_index = 0 };
        nw = 1;
    };
    const done = try r.rec.submit(ctx, waits[0..nw], &.{});
    r.shown = next;
    r.seq = r.cam.seq;
    if (r.take) |*t| {
        const now = sys.time.monotonicNs();
        if (t.t0 == null) t.t0 = now;
        const pts = @divTrunc(now - t.t0.?, std.time.ns_per_us);
        m.enc_after = try t.venc.encodeImage(m.image, .{ .semaphore = r.rec.timeline.semaphore, .value = done, .stage_mask = .{ .compute_shader = true }, .device_index = 0 }, pts);
        t.frames += 1;
    }
}

fn pullMic(r: *CameraRecorder, t: *Take) !void {
    const s = t.mic orelse return;
    const a = t.aenc.?;
    while (true) {
        const got = s.pull(&r.pcm);
        if (got.samples.len == 0) return;
        const t0 = t.t0 orelse continue; // before the first frame: dropped
        const rate: i64 = s.format.rate;
        var samples = got.samples;
        var at = got.at_ns;
        if (at < t0) {
            const skip: usize = @min(samples.len / 2, @as(usize, @intCast(@divTrunc((t0 - at) * rate, std.time.ns_per_s))));
            samples = samples[skip * 2 ..];
            at = t0;
        }
        if (samples.len == 0) continue;
        try a.encode(samples, @divTrunc((at - t0) * rate, std.time.ns_per_s));
    }
}

/// Start recording into `path` (owned from here), with the microphone if there
/// is one.
pub fn record(r: *CameraRecorder, path: []u8) !void {
    if (r.take != null) return error.AlreadyRecording;
    if (r.seq == 0) return error.NoPictureYet;
    const gpa = r.gpa;
    const mux = try container.Mux.create(gpa, path);
    errdefer mux.destroy();
    const global = mux.fmt.oformat.*.flags & c.AVFMT_GLOBALHEADER != 0;
    const tb: c.AVRational = .{ .num = 1, .den = 1_000_000 };
    const venc = try media.Encoder.open(gpa, try r.device.mediaDevice(), .{
        .codec = .h264,
        .width = r.size[0] & ~@as(u32, 1),
        .height = r.size[1] & ~@as(u32, 1),
        .time_base = tb,
        .framerate = .{ .num = 30, .den = 1 },
        .global_header = global,
        .signal = .{ .yuv = .{ .matrix = .bt709, .range = .limited, .depth = 8 }, .transfer = .gamma22, .primaries = .bt709 },
        .rgb = .{ .heap = &r.device.heap, .convert = &r.cc, .transfer = .linear },
    });
    errdefer venc.close();
    const v_out = try mux.addStream(venc.params, tb);
    // The microphone (the session's default source).
    const mic = try gpa.create(audio.Stream);
    errdefer gpa.destroy(mic);
    try mic.init(gpa, .{ .pipewire = try r.rt.pipewireSession() }, .{ .direction = .capture, .name = "nurnami camera mic", .ring_frames = 48000 });
    errdefer mic.deinit();
    mic.start();
    const aenc = try media.AudioEncoder.open(.{ .global_header = global });
    errdefer aenc.close();
    const a_out = try mux.addStream(aenc.params, aenc.timeBase());
    try mux.begin();
    for (&r.imgs) |*m| if (m.*) |*x| {
        x.enc_after = 0;
    };
    r.take = .{ .path = path, .mux = mux, .venc = venc, .v_out = v_out, .aenc = aenc, .a_out = a_out, .mic = mic };
}

/// Stop recording: the file finished; its path (the caller owns it).
pub fn stop(r: *CameraRecorder) ![]u8 {
    var t = r.take orelse return error.NotRecording;
    r.take = null;
    defer {
        if (t.mic) |m| {
            m.deinit();
            r.gpa.destroy(m);
        }
        if (t.aenc) |a| a.close();
        t.venc.close();
        t.mux.destroy();
    }
    errdefer r.gpa.free(t.path);
    try r.pullMic(&t);
    try t.venc.flush();
    if (t.aenc) |a| try a.flush();
    while (try t.venc.receive(r.pkt)) try t.mux.write(t.v_out, r.pkt);
    if (t.aenc) |a| while (try a.receive(r.pkt)) try t.mux.write(t.a_out, r.pkt);
    try t.mux.finish();
    return t.path;
}
