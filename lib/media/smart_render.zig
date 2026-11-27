//! Smart rendering: draw onto some frames of a video and write it out, re-encoding
//! only the GOPs that must change. Every other video packet — and every audio and
//! subtitle packet — is copied as is (lossless, no decode).
//!
//! A GOP (keyframe to keyframe) is the smallest replaceable unit: frames predict
//! from their neighbours. GOPs holding a drawn frame are decoded, drawn on (the
//! caller's `Overlay`, on the GPU), and encoded as closed GOPs — IDR first, no
//! B-frames — with their parameter sets in band. An open GOP (leading pictures that
//! display before its keyframe and reference the previous GOP) can't follow or
//! start a replaced run, so runs grow over open GOPs until both edges are clean.
//! Decode timestamps of the new packets are the presentation times shifted by the
//! source's reorder delay, so they continue the copied packets' monotonic order.
//!
//! Same codec and size as the source (H.264 / HEVC: our encoders). MKV output
//! carries in-band parameter-set changes everywhere.
const std = @import("std");
const c = @import("c");
const gpu = @import("gpu");
const container = @import("container");
const Device = @import("Device.zig");
const Decoder = @import("Decoder.zig");
const Encoder = @import("Encoder.zig");
const Converter = @import("Converter.zig");
const nal = @import("nal.zig");
const vk = gpu.vk;

/// What gets drawn. Times are the stream's presentation times in ns.
pub const Overlay = struct {
    ctx: *anyopaque,
    /// Anything drawn on a frame shown in [t0, t1]?
    drawnIn: *const fn (ctx: *anyopaque, t0_ns: i64, t1_ns: i64) bool,
    /// Record the drawing for the frame at `pts_ns` onto the storage image at heap
    /// slot `target` (`size` texels, opaque gamma-encoded R'G'B'). The heap is
    /// bound; the frame's write is ordered before; `rec` owns `cmd`.
    record: *const fn (ctx: *anyopaque, rec: *gpu.Recorder, cmd: vk.CommandBufferProxy, target: gpu.Heap.Index, size: [2]u32, pts_ns: i64) anyerror!void,
};

pub const Progress = struct {
    ctx: *anyopaque,
    /// Video packets handled of `total`.
    f: *const fn (ctx: *anyopaque, done: u64, total: u64) void,
};

pub const Options = struct {
    overlay: Overlay,
    progress: ?Progress = null,
    /// Constant QP for the re-encoded GOPs (null: the encoder's default).
    qp: ?u8 = null,
};

pub const Stats = struct {
    gops: u32 = 0,
    reencoded_gops: u32 = 0,
    frames_encoded: u64 = 0,
    packets_copied: u64 = 0,
};

const Gop = struct {
    /// Ordinal of its first video packet.
    first: u64,
    kf_pts: i64,
    min_pts: i64,
    max_pts: i64,
    /// kf pts − kf dts (stream time base): the source's reorder delay here.
    reorder: i64,
    /// Has leading pictures (display before the keyframe, decode after it).
    open: bool,
};

/// Ring of RGBA frames between conversion and the encoder.
const ring = 3;

pub fn smartRender(gpa: std.mem.Allocator, dev: *Device, heap: *gpu.Heap, in_path: []const u8, out_path: []const u8, o: Options) !Stats {
    var stats: Stats = .{};
    const ctx = dev.ctx;

    // ── pass 1: the GOP table (packets only) ──
    var gops: std.ArrayList(Gop) = .empty;
    defer gops.deinit(gpa);
    var n_video: u64 = 0;
    {
        const scan = try container.Demux.open(gpa, in_path);
        defer scan.close();
        const vi = scan.best(.video) orelse return error.NoVideo;
        const pkt: *c.AVPacket = c.av_packet_alloc().?;
        defer {
            var x: [*c]c.AVPacket = pkt;
            c.av_packet_free(&x);
        }
        while (try scan.read(pkt)) {
            defer c.av_packet_unref(pkt);
            if (pkt.stream_index != vi) continue;
            const pts = if (pkt.pts != c.AV_NOPTS_VALUE) pkt.pts else pkt.dts;
            if (pkt.flags & c.AV_PKT_FLAG_KEY != 0 or gops.items.len == 0) {
                const dts = if (pkt.dts != c.AV_NOPTS_VALUE) pkt.dts else pts;
                try gops.append(gpa, .{ .first = n_video, .kf_pts = pts, .min_pts = pts, .max_pts = pts, .reorder = pts - dts, .open = false });
            } else {
                const g = &gops.items[gops.items.len - 1];
                if (pts < g.kf_pts) g.open = true;
                g.min_pts = @min(g.min_pts, pts);
                g.max_pts = @max(g.max_pts, pts);
            }
            n_video += 1;
        }
    }
    stats.gops = @intCast(gops.items.len);

    // ── which GOPs to re-encode ──
    const src = try container.Demux.open(gpa, in_path);
    defer src.close();
    const vi = src.best(.video).?;
    const vst = src.stream(vi);
    const codec: Encoder.Codec = switch (vst.params.codec_id) {
        c.AV_CODEC_ID_H264 => .h264,
        c.AV_CODEC_ID_HEVC => .hevc,
        else => return error.UnsupportedCodec, // smart rendering splices into the source's codec
    };
    const tb = vst.time_base;
    // The source's NAL framing (length-prefixed in MP4/MKV; the encoder writes
    // Annex B) and its parameter sets (restored after each re-encoded run: the
    // run's in-band sets reuse the same ids).
    var frm = try nal.framing(gpa, if (codec == .h264) .h264 else .hevc, if (vst.params.extradata) |e| e[0..@intCast(vst.params.extradata_size)] else &.{});
    defer frm.deinit(gpa);
    const toNs = struct {
        fn f(t: i64, base: c.AVRational) i64 {
            return c.av_rescale_q(t, base, container.Demux.ns_base);
        }
    }.f;
    const re = try gpa.alloc(bool, gops.items.len);
    defer gpa.free(re);
    for (gops.items, re) |g, *r| r.* = o.overlay.drawnIn(o.overlay.ctx, toNs(g.min_pts, tb), toNs(g.max_pts, tb));
    var changed = true;
    while (changed) {
        changed = false;
        for (0..gops.items.len) |i| {
            if (!re[i]) continue;
            // A replaced run can't be followed by an open GOP (its leading pictures
            // reference the run) nor start at one (its leading pictures need the
            // copied GOP before).
            if (i + 1 < gops.items.len and gops.items[i + 1].open and !re[i + 1]) {
                re[i + 1] = true;
                changed = true;
            }
            if (gops.items[i].open and i > 0 and !re[i - 1]) {
                re[i - 1] = true;
                changed = true;
            }
        }
    }
    for (re) |r| stats.reencoded_gops += @intFromBool(r);

    // ── pass 2: copy, or decode → draw → encode ──
    const mux = try container.Mux.create(gpa, out_path);
    defer mux.destroy();
    const map = try gpa.alloc(?u32, src.count());
    defer gpa.free(map);
    for (map, 0..) |*m, i| {
        const s = src.stream(@intCast(i));
        m.* = if (i == vi or s.kind == .audio or s.kind == .subtitle) try mux.addStream(s.params, s.time_base) else null;
    }
    const v_out = map[vi].?;
    try mux.begin();

    const dec = try Decoder.open(gpa, dev, in_path);
    defer dec.close();
    var conv = Converter.init(gpa, ctx);
    defer conv.deinit();
    var rec = try gpu.Recorder.init(ctx, gpa, ctx.main);
    defer rec.deinit(ctx);

    var last_dts: ?i64 = null;
    var seg: Segment = .{
        .ctx = ctx,
        .gpa = gpa,
        .dev = dev,
        .heap = heap,
        .conv = &conv,
        .rec = &rec,
        .dec = dec,
        .mux = mux,
        .v_out = v_out,
        .params = vst.params,
        .tb = tb,
        .framerate = src.fmt.streams[vi].*.avg_frame_rate,
        .codec = codec,
        .overlay = o.overlay,
        .qp = o.qp,
        .last_dts = &last_dts,
        .stats = &stats,
        .framing = &frm,
    };
    defer seg.freeRing();

    const pkt: *c.AVPacket = c.av_packet_alloc().?;
    defer {
        var x: [*c]c.AVPacket = pkt;
        c.av_packet_free(&x);
    }
    var k: u64 = 0; // video packet ordinal
    var gi: usize = 0;
    while (try src.read(pkt)) {
        defer c.av_packet_unref(pkt);
        const si: usize = @intCast(pkt.stream_index);
        if (si != vi) {
            if (map[si]) |out| {
                try mux.write(out, pkt);
                stats.packets_copied += 1;
            }
            continue;
        }
        while (gi + 1 < gops.items.len and k >= gops.items[gi + 1].first) gi += 1;
        if (!re[gi]) {
            if (seg.restore_params) {
                // First copied packet after a run (a keyframe): its parameter sets first.
                try prepend(pkt, frm.param_sets);
                seg.restore_params = false;
            }
            monotonic(pkt, &last_dts);
            try mux.write(v_out, pkt);
            stats.packets_copied += 1;
        } else {
            if (seg.enc == null) try seg.start(gops.items[gi].reorder);
            try dec.send(pkt);
            try seg.drain();
            // The run ends with this GOP's last packet when the next isn't re-encoded.
            const last_of_gop = if (gi + 1 < gops.items.len) k + 1 == gops.items[gi + 1].first else k + 1 == n_video;
            if (last_of_gop and (gi + 1 >= gops.items.len or !re[gi + 1])) try seg.finish();
        }
        k += 1;
        if (o.progress) |pr| pr.f(pr.ctx, k, n_video);
    }
    if (seg.enc != null) try seg.finish();
    try mux.finish();
    return stats;
}

/// Keep a stream's dts strictly increasing (never past pts): splices can tie.
pub fn monotonic(pkt: *c.AVPacket, last: *?i64) void {
    if (pkt.dts == c.AV_NOPTS_VALUE) return; // the muxer derives it
    if (last.*) |l| if (pkt.dts <= l) {
        pkt.dts = l + 1;
    };
    if (pkt.pts != c.AV_NOPTS_VALUE and pkt.dts > pkt.pts) pkt.pts = pkt.dts;
    last.* = pkt.dts;
}

/// Replace a packet's payload, keeping its timestamps and flags.
pub fn replaceData(pkt: *c.AVPacket, data: []const u8) !void {
    const tmp: *c.AVPacket = c.av_packet_alloc() orelse return error.OutOfMemory;
    defer {
        var x: [*c]c.AVPacket = tmp;
        c.av_packet_free(&x);
    }
    if (c.av_new_packet(tmp, @intCast(data.len)) < 0) return error.OutOfMemory;
    @memcpy(tmp.data[0..data.len], data);
    if (c.av_packet_copy_props(tmp, pkt) < 0) return error.OutOfMemory;
    c.av_packet_unref(pkt);
    c.av_packet_move_ref(pkt, tmp);
}

pub fn prepend(pkt: *c.AVPacket, head: []const u8) !void {
    const gpa = std.heap.c_allocator;
    const both = try gpa.alloc(u8, head.len + @as(usize, @intCast(pkt.size)));
    defer gpa.free(both);
    @memcpy(both[0..head.len], head);
    @memcpy(both[head.len..], pkt.data[0..@intCast(pkt.size)]);
    try replaceData(pkt, both);
}

/// Draws a whole frame for a rendered run: at time `t_ns` into the storage image
/// `target` (`size`); the semaphores the drawing's submit must wait on (its inputs).
pub const Draw = struct {
    ctx: *anyopaque,
    record: *const fn (ctx: *anyopaque, rec: *gpu.Recorder, cmd: vk.CommandBufferProxy, target: gpu.Heap.Index, size: [2]u32, t_ns: i64) anyerror![]const vk.SemaphoreSubmitInfo,
};

/// One re-encoded run: its encoder and the RGBA frames in flight (shared with
/// media.cut, which re-encodes the GOPs at its cuts).
pub const Segment = struct {
    ctx: *const gpu.Context,
    gpa: std.mem.Allocator,
    dev: *Device,
    heap: *gpu.Heap,
    conv: *Converter,
    rec: *gpu.Recorder,
    /// The run's frames come decoded (cut, smart render) — or drawn (`rendered`).
    dec: ?*Decoder,
    mux: *container.Mux,
    v_out: u32,
    params: *const c.AVCodecParameters,
    tb: c.AVRational,
    framerate: c.AVRational,
    codec: Encoder.Codec,
    overlay: ?Overlay,
    qp: ?u8,
    stats: *Stats,
    framing: *const nal.Framing,
    enc: ?*Encoder = null,
    /// A run just ended: the next copied packet carries the source's parameter sets.
    restore_params: bool = false,
    /// dts = pts − reorder (the source's delay at the run's first keyframe).
    reorder: i64 = 0,
    /// Only frames shown in [keep[0], keep[1]) (source ns) are encoded (cut: the
    /// rest of an edge GOP is decoded for reference only).
    keep: ?[2]i64 = null,
    /// Added to output timestamps (stream time base): the run's place in the output.
    shift: i64 = 0,
    /// Output dts never goes back (the mux needs it increasing): the last written.
    last_dts: *?i64,
    images: [ring]?Slot = @splat(null),
    next: usize = 0,

    const Slot = struct { id: gpu.ImageId, image: *const gpu.Image, storage: gpu.Heap.Index, done: u64, size: [2]u32 };

    pub fn start(s: *Segment, reorder: i64) !void {
        s.reorder = reorder;
        if (s.dec) |d| d.reset();
        s.enc = try Encoder.open(s.gpa, s.dev, .{
            .codec = s.codec,
            .width = @intCast(s.params.width),
            .height = @intCast(s.params.height),
            .time_base = s.tb,
            .framerate = s.framerate,
            .qp = s.qp,
            // One run = one GOP structure: an IDR first, then P-frames only.
            .gop = std.math.maxInt(u31),
            .b_frames = 0,
            // In-band parameter sets: the copied stream's extradata stays.
            .global_header = false,
            .signal = Encoder.signalOf(s.params),
            .tags_from = s.params,
            // Decoded R'G'B' is in the source's encoding: no transfer change.
            .rgb = .{ .heap = s.heap, .convert = &s.conv.convert, .transfer = Encoder.signalOf(s.params).transfer },
        });
    }

    pub fn finish(s: *Segment) !void {
        if (s.dec) |d| {
            try d.send(null);
            try s.drain();
        }
        const enc = s.enc.?;
        try enc.flush();
        try s.writePackets();
        // The ring's images are read up to points on this encoder's timeline:
        // done with them all before it goes (the next run's encoder counts anew).
        for (&s.images) |*im| if (im.*) |*sl| {
            try enc.timeline().wait(s.ctx, sl.done);
            sl.done = 0;
        };
        enc.close();
        s.enc = null;
        if (s.dec) |d| d.reset();
        s.restore_params = true;
    }

    /// Every frame the decoder has ready: convert, draw, encode.
    pub fn drain(s: *Segment) !void {
        const dec = s.dec.?;
        while (try dec.receive()) |f| {
            defer dec.release(f);
            try s.frame(f);
            try s.writePackets();
        }
    }

    /// A drawn frame (no decoder): `draw` records the whole picture (opaque
    /// R'G'B' in the stream's encoding) into the run's image of the stream's size;
    /// encoded at `pts` (stream time base, output place).
    pub fn rendered(s: *Segment, draw: Draw, t_ns: i64, pts: i64) !void {
        const enc = s.enc.?;
        const size: [2]u32 = .{ @intCast(s.params.width), @intCast(s.params.height) };
        const slot = try s.slotOf(size, if (Encoder.signalOf(s.params).yuv.depth > 8) .r16g16b16a16_unorm else .r8g8b8a8_unorm);
        try enc.timeline().wait(s.ctx, slot.done);
        const cmd = try s.rec.begin(s.ctx);
        s.heap.bind(cmd);
        gpu.barrier(cmd, gpu.Scope.compute_sample, gpu.Scope.compute_write);
        const waits = try draw.record(draw.ctx, s.rec, cmd, slot.storage, size, t_ns);
        gpu.barrier(cmd, gpu.Scope.compute_write, gpu.Scope.compute_sample);
        const value = try s.rec.submit(s.ctx, waits, &.{});
        slot.done = try enc.encodeImage(slot.image, .{ .semaphore = s.rec.timeline.semaphore, .value = value, .stage_mask = .{ .compute_shader = true }, .device_index = 0 }, pts);
        s.stats.frames_encoded += 1;
        try s.writePackets();
    }

    fn frame(s: *Segment, f: Decoder.Frame) !void {
        const enc = s.enc.?;
        if (s.keep) |k| {
            const raw = if (f.av.pts != c.AV_NOPTS_VALUE) f.av.pts else f.av.best_effort_timestamp;
            const t = c.av_rescale_q(raw, s.tb, container.Demux.ns_base);
            if (t < k[0] or t >= k[1]) return; // reference only
        }
        const slot = try s.slotFor(f);
        // The encoder must be done reading this image (the ring's previous use).
        try enc.timeline().wait(s.ctx, slot.done);
        const cmd = try s.rec.begin(s.ctx);
        s.heap.bind(cmd);
        const sync = try s.conv.record(cmd, s.heap, f, slot.storage);
        const raw = if (f.av.pts != c.AV_NOPTS_VALUE) f.av.pts else f.av.best_effort_timestamp;
        const pts_ns = c.av_rescale_q(raw, s.tb, container.Demux.ns_base);
        if (s.overlay) |ov| if (ov.drawnIn(ov.ctx, pts_ns, pts_ns)) {
            const rw: gpu.Scope = .{ .stage = .{ .compute_shader = true }, .access = .{ .shader_storage_read = true, .shader_storage_write = true } };
            gpu.barrier(cmd, gpu.Scope.compute_write, rw);
            try ov.record(ov.ctx, s.rec, cmd, slot.storage, slot.size, pts_ns);
        };
        gpu.barrier(cmd, gpu.Scope.compute_write, gpu.Scope.compute_sample);
        const value = try s.rec.submit(s.ctx, &.{sync.wait}, &.{sync.signal});
        s.conv.submitted(f);
        slot.done = try enc.encodeImage(slot.image, .{ .semaphore = s.rec.timeline.semaphore, .value = value, .stage_mask = .{ .compute_shader = true }, .device_index = 0 }, raw + s.shift);
        s.stats.frames_encoded += 1;
    }

    fn writePackets(s: *Segment) !void {
        const enc = s.enc.?;
        const pkt: *c.AVPacket = c.av_packet_alloc().?;
        defer {
            var x: [*c]c.AVPacket = pkt;
            c.av_packet_free(&x);
        }
        while (try enc.receive(pkt)) {
            defer c.av_packet_unref(pkt);
            pkt.dts = pkt.pts - s.reorder;
            monotonic(pkt, s.last_dts);
            // Annex B → the stream's framing.
            const framed = try nal.toFraming(s.gpa, pkt.data[0..@intCast(pkt.size)], s.framing.length_size);
            defer s.gpa.free(framed);
            try replaceData(pkt, framed);
            try s.mux.write(s.v_out, pkt);
        }
    }

    /// The next ring image, (re)created at the frame's size and depth.
    fn slotFor(s: *Segment, f: Decoder.Frame) !*Slot {
        return s.slotOf(.{ f.width, f.height }, if (f.color.bit_depth > 8) .r16g16b16a16_unorm else .r8g8b8a8_unorm);
    }

    fn slotOf(s: *Segment, size: [2]u32, fmt: vk.Format) !*Slot {
        const i = s.next;
        s.next = (s.next + 1) % ring;
        if (s.images[i]) |*sl| {
            if (sl.size[0] == size[0] and sl.size[1] == size[1] and sl.image.format == fmt) return sl;
            try s.enc.?.timeline().wait(s.ctx, sl.done);
            s.freeSlot(i);
        }
        const id = try s.ctx.resources.createImage(s.ctx, "media: smart render frame", .{ .format = fmt, .extent = .{ .width = size[0], .height = size[1] }, .usage = .{ .storage = true, .sampled = true }, .tiling = .device });
        const img = s.ctx.resources.get(.image, id);
        s.images[i] = .{ .id = id, .image = img, .storage = try s.heap.image(s.ctx, .storage, img.handle, img.format), .done = 0, .size = size };
        const cmd = try s.rec.begin(s.ctx);
        img.initBarrier(cmd, gpu.Scope.compute_write);
        _ = try s.rec.submit(s.ctx, &.{}, &.{});
        return &s.images[i].?;
    }

    fn freeSlot(s: *Segment, i: usize) void {
        const sl = s.images[i] orelse return;
        s.heap.release(sl.storage);
        s.ctx.resources.destroy(s.ctx, .image, sl.id);
        s.images[i] = null;
    }

    pub fn freeRing(s: *Segment) void {
        // The encoders are closed (they wait for their GPU work); our recorder's
        // submissions finish before its deinit, which runs after this — wait here.
        if (s.rec.open == null) {
            const last = s.rec.timeline.value;
            s.rec.wait(s.ctx, last) catch {};
        }
        for (0..ring) |i| s.freeSlot(i);
    }
};
