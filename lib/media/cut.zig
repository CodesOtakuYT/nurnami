//! Cut export: spans of source files, end to end, into one file — copying every
//! packet it can and re-encoding only where a cut falls inside a GOP.
//!
//! Per span [in, out) of a source (presentation ns), each GOP is one of:
//! - skip: no frame of it is shown in the span;
//! - copy: every frame is — its packets go out as they are, timestamps shifted to
//!   the span's place in the output;
//! - re: some are — decoded, and the frames in the span encoded (a closed GOP: IDR
//!   first, no B-frames; media.smart_render's Segment);
//! - ref: decoded only, for the references of the open GOP after it.
//! Open GOPs (leading pictures referencing the previous GOP) follow smart render's
//! rules: a copied open GOP needs its predecessor copied too, else it's re-encoded,
//! and a re-encoded open GOP decodes its predecessor (re-encoding it if it shows in
//! the span, else as ref). Audio packets shown in the span are copied, shifted.
//!
//! Every span's source must match the first one's codec, size and time bases (no
//! scaling or conversion here); the output carries the first's stream parameters,
//! with each span's parameter sets in band at its start (MKV).
const std = @import("std");
const sys = @import("sys");
const c = @import("c");
const gpu = @import("gpu");
const container = @import("container");
const Device = @import("Device.zig");
const Decoder = @import("Decoder.zig");
const Encoder = @import("Encoder.zig");
const Converter = @import("Converter.zig");
const nal = @import("nal.zig");
const sr = @import("smart_render.zig");
const vk = gpu.vk;

pub const Span = struct {
    path: []const u8,
    /// Source presentation ns, [in, out).
    in: i64,
    out: i64,
};

/// A stretch of the output: a file's span (copied where it can be), or frames
/// drawn for it (encoded in the files' format: closed GOPs, IDR first).
pub const Piece = union(enum) {
    file: Span,
    rendered: struct { len: i64, draw: sr.Draw, t0: i64 = 0 },
};

pub const Options = struct {
    /// Pieces done of `total`.
    progress: ?sr.Progress = null,
    qp: ?u8 = null,
    /// Copy the files' audio (else the output has video only: the caller adds its own).
    audio: bool = true,
    /// The recorder runs are recorded on (null: its own) — drawn stretches record
    /// their drawing on it too.
    rec: ?*gpu.Recorder = null,
    /// Told what each stretch of the output really is, as decided: output
    /// [t0, t1) ns copied, or re-encoded (a GOP a cut falls in, a drawn stretch).
    gop: ?struct { ctx: *anyopaque, f: *const fn (ctx: *anyopaque, t0: i64, t1: i64, reencoded: bool) void } = null,
};

pub const Stats = sr.Stats;

const Role = enum { skip, copy, re, ref };

const Gop = struct {
    kf_pts: i64,
    min_pts: i64,
    max_pts: i64,
    reorder: i64,
    open: bool,
};

pub fn render(gpa: std.mem.Allocator, dev: *Device, heap: *gpu.Heap, spans: []const Span, out_path: []const u8, o: Options) !Stats {
    const pieces = try gpa.alloc(Piece, spans.len);
    defer gpa.free(pieces);
    for (pieces, spans) |*p, s| p.* = .{ .file = s };
    return renderPieces(gpa, dev, heap, pieces, out_path, o);
}

/// Files' spans and drawn stretches end to end: the output takes the first file
/// span's video format (every file span must match it; drawn frames are encoded
/// in it).
pub fn renderPieces(gpa: std.mem.Allocator, dev: *Device, heap: *gpu.Heap, pieces: []const Piece, out_path: []const u8, o: Options) !Stats {
    if (pieces.len == 0) return error.NothingToExport;
    var stats: Stats = .{};
    const ctx = dev.ctx;

    // The output's streams: the first file's video (and best audio).
    const first_span = for (pieces) |p| {
        if (p == .file) break p.file;
    } else return error.NoFileSpan;
    const first = try container.Demux.open(gpa, first_span.path);
    defer first.close();
    const vi0 = first.best(.video) orelse return error.NoVideo;
    const ai0 = if (o.audio) first.best(.audio) else null;
    const vst0 = first.stream(vi0);
    const codec: Encoder.Codec = switch (vst0.params.codec_id) {
        c.AV_CODEC_ID_H264 => .h264,
        c.AV_CODEC_ID_HEVC => .hevc,
        else => return error.UnsupportedCodec,
    };
    const mux = try container.Mux.create(gpa, out_path);
    defer mux.destroy();
    const v_out = try mux.addStream(vst0.params, vst0.time_base);
    const a_out: ?u32 = if (ai0) |ai| try mux.addStream(first.stream(ai).params, first.stream(ai).time_base) else null;
    try mux.begin();

    var conv = Converter.init(gpa, ctx);
    defer conv.deinit();
    var own_rec: ?gpu.Recorder = if (o.rec == null) try gpu.Recorder.init(ctx, gpa, ctx.main) else null;
    defer if (own_rec) |*x| x.deinit(ctx);
    const rec: *gpu.Recorder = o.rec orelse &own_rec.?;
    var last_v: ?i64 = null;
    var last_a: ?i64 = null;
    const pkt: *c.AVPacket = c.av_packet_alloc().?;
    defer {
        var x: [*c]c.AVPacket = pkt;
        c.av_packet_free(&x);
    }

    // GOP table, kept while consecutive spans share a source.
    var gops: std.ArrayList(Gop) = .empty;
    defer gops.deinit(gpa);
    var gops_of: ?[]const u8 = null;

    var at_ns: i64 = 0; // the piece's start in the output
    for (pieces, 0..) |piece, n| {
        if (piece == .rendered) {
            if (o.gop) |cb| cb.f(cb.ctx, at_ns, at_ns + piece.rendered.len, true);
            try renderedPiece(gpa, dev, heap, &conv, rec, mux, v_out, vst0, codec, first.fmt.streams[vi0].*.avg_frame_rate, piece.rendered, at_ns, &last_v, o, &stats);
            at_ns += piece.rendered.len;
            if (o.progress) |pr| pr.f(pr.ctx, n + 1, pieces.len);
            continue;
        }
        const sp = piece.file;
        if (sp.out <= sp.in) return error.EmptySpan;
        const src = try container.Demux.open(gpa, sp.path);
        defer src.close();
        const vi = src.best(.video) orelse return error.NoVideo;
        const vst = src.stream(vi);
        if (vst.params.codec_id != vst0.params.codec_id or vst.params.width != vst0.params.width or vst.params.height != vst0.params.height or c.av_cmp_q(vst.time_base, vst0.time_base) != 0) return error.IncompatibleSources;
        const ai = if (o.audio) src.best(.audio) else null;
        if ((ai == null) != (ai0 == null)) return error.IncompatibleSources;
        if (ai) |x| {
            const a = src.stream(x);
            const a0 = first.stream(ai0.?);
            if (a.params.codec_id != a0.params.codec_id or c.av_cmp_q(a.time_base, a0.time_base) != 0) return error.IncompatibleSources;
        }
        const vtb = vst.time_base;
        const ns = container.Demux.ns_base;

        if (gops_of == null or !std.mem.eql(u8, gops_of.?, sp.path)) {
            try scan(gpa, sp.path, &gops);
            gops_of = sp.path;
        }
        const roles = try gpa.alloc(Role, gops.items.len);
        defer gpa.free(roles);
        for (gops.items, roles) |g, *r| {
            const lo = src.toNs(vi, g.min_pts);
            const hi = src.toNs(vi, g.max_pts);
            r.* = if (hi < sp.in or lo >= sp.out) .skip else if (lo >= sp.in and hi < sp.out) .copy else .re;
        }
        var changed = true;
        while (changed) {
            changed = false;
            for (0..roles.len) |i| {
                const open = gops.items[i].open;
                // A copied open GOP needs its predecessor copied.
                if (roles[i] == .copy and open and (i == 0 or roles[i - 1] != .copy)) {
                    roles[i] = .re;
                    changed = true;
                }
                // A re-encoded open GOP decodes its predecessor: re-encode it if
                // it's copied (its frames show), else decode it for reference.
                if (roles[i] == .re and open and i > 0) switch (roles[i - 1]) {
                    .copy => {
                        roles[i - 1] = .re;
                        changed = true;
                    },
                    .skip => {
                        roles[i - 1] = .ref;
                        changed = true;
                    },
                    .re, .ref => {},
                };
            }
        }
        // The decisions, in output time (each GOP clipped to the span).
        if (o.gop) |cb| for (gops.items, roles) |g, r| {
            if (r != .copy and r != .re) continue;
            const lo = @max(sp.in, src.toNs(vi, g.min_pts));
            const hi = @min(sp.out, src.toNs(vi, g.max_pts) + frameNs(src.fmt.streams[vi].*.avg_frame_rate));
            if (hi > lo) cb.f(cb.ctx, at_ns + (lo - sp.in), at_ns + (hi - sp.in), r == .re);
        };
        var first_needed: ?usize = null;
        var last_needed: usize = 0;
        for (roles, 0..) |r, i| if (r != .skip) {
            if (first_needed == null) first_needed = i;
            last_needed = i;
            switch (r) {
                .copy => stats.gops += 1,
                .re => {
                    stats.gops += 1;
                    stats.reencoded_gops += 1;
                },
                else => {},
            }
        };
        const fi = first_needed orelse return error.EmptySpan;

        // Source stream time → output time (the output starts at 0).
        const shift_ns = at_ns - sp.in - src.origin_ns;
        const v_shift = c.av_rescale_q(shift_ns, ns, vtb);
        const a_shift: i64 = if (ai) |x| c.av_rescale_q(shift_ns, ns, src.stream(x).time_base) else 0;

        var frm = try nal.framing(gpa, if (codec == .h264) .h264 else .hevc, if (vst.params.extradata) |e| e[0..@intCast(vst.params.extradata_size)] else &.{});
        defer frm.deinit(gpa);
        const dec = try Decoder.open(gpa, dev, sp.path);
        defer dec.close();
        var seg: sr.Segment = .{
            .ctx = ctx,
            .gpa = gpa,
            .dev = dev,
            .heap = heap,
            .conv = &conv,
            .rec = rec,
            .dec = dec,
            .mux = mux,
            .v_out = v_out,
            .params = vst.params,
            .tb = vtb,
            .framerate = src.fmt.streams[vi].*.avg_frame_rate,
            .codec = codec,
            .overlay = null,
            .qp = o.qp,
            .stats = &stats,
            .framing = &frm,
            .last_dts = &last_v,
            .keep = .{ sp.in, sp.out },
            .shift = v_shift,
            // Each span's first copied packet carries its own parameter sets.
            .restore_params = true,
        };
        defer seg.freeRing();

        // From the first needed GOP's keyframe (the demuxer lands at or before it).
        try src.seek(vi, src.toNs(vi, gops.items[fi].kf_pts));
        var cur: ?usize = null; // GOP of the current video packet
        var video_done = false;
        const audio_until = sp.out + 500 * std.time.ns_per_ms; // audio interleaves late
        while (try src.read(pkt)) {
            const si: u32 = @intCast(pkt.stream_index);
            if (ai != null and si == ai.?) {
                if (pkt.pts == c.AV_NOPTS_VALUE) continue;
                const t = src.toNs(si, pkt.pts);
                if (t >= sp.in and t < sp.out) {
                    pkt.pts += a_shift;
                    if (pkt.dts != c.AV_NOPTS_VALUE) pkt.dts += a_shift;
                    sr.monotonic(pkt, &last_a);
                    try mux.write(a_out.?, pkt);
                    stats.packets_copied += 1;
                }
                if (video_done and t >= audio_until) break;
                continue;
            }
            if (si != vi or video_done) continue;
            const pts = if (pkt.pts != c.AV_NOPTS_VALUE) pkt.pts else pkt.dts;
            if (pkt.flags & c.AV_PKT_FLAG_KEY != 0) {
                cur = gopAt(gops.items, cur orelse 0, pts) orelse cur;
                const g = cur orelse continue;
                if (g > last_needed) {
                    video_done = true;
                    if (seg.enc != null) try seg.finish();
                    if (ai == null) break;
                    continue;
                }
                // A run ends where a GOP that isn't decoded begins.
                if (seg.enc != null and (roles[g] == .copy or roles[g] == .skip)) try seg.finish();
            }
            const g = cur orelse continue; // before the first keyframe
            switch (roles[g]) {
                .skip => {},
                .copy => {
                    if (seg.restore_params) {
                        try sr.prepend(pkt, frm.param_sets);
                        seg.restore_params = false;
                    }
                    pkt.pts += v_shift;
                    if (pkt.dts != c.AV_NOPTS_VALUE) pkt.dts += v_shift;
                    // No dts (MKV stores pts only) after packets we wrote: the
                    // muxer's own guess would restart; the next free one keeps
                    // decode order (and stays at or before the pts).
                    if (pkt.dts == c.AV_NOPTS_VALUE) if (last_v) |l| {
                        pkt.dts = l + 1;
                    };
                    sr.monotonic(pkt, &last_v);
                    try mux.write(v_out, pkt);
                    stats.packets_copied += 1;
                },
                .re, .ref => {
                    if (seg.enc == null) try seg.start(gops.items[g].reorder);
                    try dec.send(pkt);
                    try seg.drain();
                },
            }
        }
        if (seg.enc != null) try seg.finish();
        at_ns += sp.out - sp.in;
        if (o.progress) |pr| pr.f(pr.ctx, n + 1, pieces.len);
    }
    try mux.finish();
    return stats;
}

fn frameNs(rate: c.AVRational) i64 {
    if (rate.num <= 0 or rate.den <= 0) return 0;
    return @divTrunc(@as(i64, rate.den) * std.time.ns_per_s, rate.num);
}

/// A drawn stretch: frames at the stream's rate from `at_ns`, drawn by the
/// piece's `draw` (its times from `t0`), encoded as one closed run.
fn renderedPiece(gpa: std.mem.Allocator, dev: *Device, heap: *gpu.Heap, conv: *Converter, rec: *gpu.Recorder, mux: *container.Mux, v_out: u32, vst0: container.Demux.Stream, codec: Encoder.Codec, rate: c.AVRational, r: @FieldType(Piece, "rendered"), at_ns: i64, last_v: *?i64, o: Options, stats: *Stats) !void {
    const ns = container.Demux.ns_base;
    const fr = if (rate.num > 0 and rate.den > 0) rate else c.AVRational{ .num = 30, .den = 1 };
    const frame_ns: i64 = @divTrunc(@as(i64, fr.den) * std.time.ns_per_s, fr.num);
    const frames: i64 = @max(1, @divTrunc(r.len + @divTrunc(frame_ns, 2), frame_ns));
    var frm = try nal.framing(gpa, if (codec == .h264) .h264 else .hevc, if (vst0.params.extradata) |e| e[0..@intCast(vst0.params.extradata_size)] else &.{});
    defer frm.deinit(gpa);
    var seg: sr.Segment = .{
        .ctx = dev.ctx,
        .gpa = gpa,
        .dev = dev,
        .heap = heap,
        .conv = conv,
        .rec = rec,
        .dec = null,
        .mux = mux,
        .v_out = v_out,
        .params = vst0.params,
        .tb = vst0.time_base,
        .framerate = fr,
        .codec = codec,
        .overlay = null,
        .qp = o.qp,
        .stats = stats,
        .framing = &frm,
        .last_dts = last_v,
    };
    defer seg.freeRing();
    try seg.start(0);
    var k: i64 = 0;
    while (k < frames) : (k += 1) {
        const t = k * frame_ns;
        try seg.rendered(r.draw, r.t0 + t, c.av_rescale_q(at_ns + t, ns, vst0.time_base));
    }
    try seg.finish();
    stats.gops += 1;
    stats.reencoded_gops += 1;
}

/// `render` on its own thread (the spans and paths copied).
pub const Job = struct {
    gpa: std.mem.Allocator,
    ctx: *const gpu.Context,
    heap: *gpu.Heap,
    spans: []Span,
    out: []u8,
    thread: sys.thread.Thread = undefined,
    done_spans: std.atomic.Value(usize) = .init(0),
    finished: std.atomic.Value(bool) = .init(false),
    result: anyerror!Stats = error.NotFinished,

    pub fn start(gpa: std.mem.Allocator, ctx: *const gpu.Context, heap: *gpu.Heap, spans: []const Span, out: []const u8) !*Job {
        const j = try gpa.create(Job);
        errdefer gpa.destroy(j);
        const copy = try gpa.alloc(Span, spans.len);
        var made: usize = 0;
        errdefer {
            for (copy[0..made]) |x| gpa.free(x.path);
            gpa.free(copy);
        }
        for (copy, spans) |*d, x| {
            d.* = .{ .path = try gpa.dupe(u8, x.path), .in = x.in, .out = x.out };
            made += 1;
        }
        const out_copy = try gpa.dupe(u8, out);
        errdefer gpa.free(out_copy);
        j.* = .{ .gpa = gpa, .ctx = ctx, .heap = heap, .spans = copy, .out = out_copy };
        j.thread = try sys.thread.spawn("cut", run, .{j});
        return j;
    }

    /// 0 … 1 (by spans).
    pub fn progress(j: *const Job) f32 {
        if (j.spans.len == 0) return 1;
        return @as(f32, @floatFromInt(j.done_spans.load(.acquire))) / @as(f32, @floatFromInt(j.spans.len));
    }

    pub fn done(j: *const Job) bool {
        return j.finished.load(.acquire);
    }

    /// Wait for it, free it; its result.
    pub fn join(j: *Job) anyerror!Stats {
        j.thread.join();
        const r = j.result;
        for (j.spans) |x| j.gpa.free(x.path);
        j.gpa.free(j.spans);
        j.gpa.free(j.out);
        j.gpa.destroy(j);
        return r;
    }

    fn run(j: *Job) void {
        j.result = j.work();
        j.finished.store(true, .release);
    }

    fn work(j: *Job) !Stats {
        var dev = try Device.init(j.ctx);
        defer dev.deinit();
        const P = struct {
            fn f(ctx: *anyopaque, d: u64, _: u64) void {
                const job: *Job = @ptrCast(@alignCast(ctx));
                job.done_spans.store(@intCast(d), .release);
            }
        };
        return render(j.gpa, &dev, j.heap, j.spans, j.out, .{ .progress = .{ .ctx = j, .f = P.f } });
    }
};

/// The GOP whose keyframe is at `pts`, searching from `from` (packets come in
/// order; a seek can land a GOP early, so search the whole table if needed).
fn gopAt(gops: []const Gop, from: usize, pts: i64) ?usize {
    for (gops[from..], from..) |g, i| if (g.kf_pts == pts) return i;
    for (gops[0..from], 0..) |g, i| if (g.kf_pts == pts) return i;
    return null;
}

/// The source's GOP table (video packets only).
fn scan(gpa: std.mem.Allocator, path: []const u8, gops: *std.ArrayList(Gop)) !void {
    gops.clearRetainingCapacity();
    const d = try container.Demux.open(gpa, path);
    defer d.close();
    const vi = d.best(.video) orelse return error.NoVideo;
    d.only(vi);
    const pkt: *c.AVPacket = c.av_packet_alloc().?;
    defer {
        var x: [*c]c.AVPacket = pkt;
        c.av_packet_free(&x);
    }
    while (try d.read(pkt)) {
        if (pkt.stream_index != vi) continue;
        const pts = if (pkt.pts != c.AV_NOPTS_VALUE) pkt.pts else pkt.dts;
        if (pkt.flags & c.AV_PKT_FLAG_KEY != 0 or gops.items.len == 0) {
            const dts = if (pkt.dts != c.AV_NOPTS_VALUE) pkt.dts else pts;
            try gops.append(gpa, .{ .kf_pts = pts, .min_pts = pts, .max_pts = pts, .reorder = pts - dts, .open = false });
        } else {
            const g = &gops.items[gops.items.len - 1];
            if (pts < g.kf_pts) g.open = true;
            g.min_pts = @min(g.min_pts, pts);
            g.max_pts = @max(g.max_pts, pts);
        }
    }
}

test "cut: whole GOPs copied, cut GOPs re-encoded to the frame, timestamps continuous" {
    const gpa = std.testing.allocator;
    var single: gpu.Single = undefined;
    try single.init(gpa, .{});
    defer single.deinit(gpa);
    var dev = try Device.init(&single.ctx);
    defer dev.deinit();
    var heap = try gpu.Heap.init(&single.ctx, gpa);
    defer heap.deinit(&single.ctx, gpa);
    const src = @import("test_media").h264_gops; // 30 frames at 30 fps, keyframe every 10
    const ms = std.time.ns_per_ms;
    // Frame k shows at k·33.3 ms. Span 1: frames 0–9 (GOP 1 whole: copied).
    // Span 2: frames 15–26 (cuts inside GOPs 2 and 3: both re-encoded, 5 + 7 frames).
    // Edges on the source's frame times (an editor snaps cuts to them): MKV
    // stores ms, so frame k is at round(k·33.33) ms.
    const spans = [_]Span{
        .{ .path = src, .in = 0, .out = 333 * ms },
        .{ .path = src, .in = 500 * ms, .out = 900 * ms },
    };
    var buf: [128]u8 = undefined;
    const out = try std.fmt.bufPrintSentinel(&buf, "/tmp/nurnami-cut-test-{d}.mkv", .{std.os.linux.getpid()}, 0);
    defer if (std.c.getenv("NURNAMI_KEEP") == null) {
        _ = std.os.linux.unlink(out.ptr);
    };
    const st = try render(gpa, &dev, &heap, &spans, out, .{});
    try std.testing.expectEqual(@as(u32, 3), st.gops);
    try std.testing.expectEqual(@as(u32, 2), st.reencoded_gops);
    try std.testing.expectEqual(@as(u64, 12), st.frames_encoded);

    // The output decodes to 22 frames, evenly spaced from 0 (no gap at the cut).
    const dec = try Decoder.open(gpa, &dev, out);
    defer dec.close();
    var n: usize = 0;
    var prev: ?i64 = null;
    while (try dec.next()) |f| {
        defer dec.release(f);
        if (prev) |p| try std.testing.expectApproxEqAbs(@as(f64, 33.33), @as(f64, @floatFromInt(f.pts_ns - p)) / ms, 1.5);
        if (n == 0) try std.testing.expect(f.pts_ns < 2 * ms);
        prev = f.pts_ns;
        n += 1;
    }
    try std.testing.expectEqual(@as(usize, 22), n);
}

test "cut: a drawn stretch between file spans — encoded in the files' format, timestamps continuous" {
    const gpa = std.testing.allocator;
    var single: gpu.Single = undefined;
    try single.init(gpa, .{});
    defer single.deinit(gpa);
    var dev = try Device.init(&single.ctx);
    defer dev.deinit();
    var heap = try gpu.Heap.init(&single.ctx, gpa);
    defer heap.deinit(&single.ctx, gpa);
    const src = @import("test_media").h264_gops; // 30 frames at 30 fps, keyframe every 10
    const ms = std.time.ns_per_ms;
    // Draws black frames (a composite of nothing) and counts them.
    const Black = struct {
        comp: @import("Composite.zig"),
        ctx: *const gpu.Context,
        heap: *gpu.Heap,
        drawn: u32 = 0,
        fn record(ctx: *anyopaque, rec: *gpu.Recorder, cmd: vk.CommandBufferProxy, target: gpu.Heap.Index, size: [2]u32, _: i64) anyerror![]const vk.SemaphoreSubmitInfo {
            const b: *@This() = @ptrCast(@alignCast(ctx));
            try b.comp.record(b.ctx, rec, cmd, b.heap, &.{}, target, size, @import("Composite.zig").View.identity(size));
            b.drawn += 1;
            return &.{};
        }
    };
    var black: Black = .{ .comp = try @import("Composite.zig").init(&single.ctx), .ctx = &single.ctx, .heap = &heap };
    defer black.comp.deinit(&single.ctx);
    const pieces = [_]Piece{
        .{ .file = .{ .path = src, .in = 0, .out = 333 * ms } }, // GOP 1: copied
        .{ .rendered = .{ .len = 300 * ms, .draw = .{ .ctx = &black, .record = Black.record } } }, // 9 frames
        .{ .file = .{ .path = src, .in = 333 * ms, .out = 667 * ms } }, // GOP 2: copied
    };
    var buf: [128]u8 = undefined;
    const out = try std.fmt.bufPrintSentinel(&buf, "/tmp/nurnami-cut-drawn-{d}.mkv", .{std.os.linux.getpid()}, 0);
    defer if (std.c.getenv("NURNAMI_KEEP") == null) {
        _ = std.os.linux.unlink(out.ptr);
    };
    const st = try renderPieces(gpa, &dev, &heap, &pieces, out, .{ .audio = false });
    try std.testing.expectEqual(@as(u32, 9), black.drawn);
    try std.testing.expectEqual(@as(u64, 9), st.frames_encoded);
    try std.testing.expectEqual(@as(u32, 1), st.reencoded_gops);
    // 10 copied + 9 drawn + 10 copied frames, evenly spaced, no gap.
    const dec = try Decoder.open(gpa, &dev, out);
    defer dec.close();
    var n: usize = 0;
    var prev: ?i64 = null;
    while (try dec.next()) |f| {
        defer dec.release(f);
        if (prev) |p| try std.testing.expect(f.pts_ns - p > 25 * ms and f.pts_ns - p < 42 * ms);
        prev = f.pts_ns;
        n += 1;
    }
    std.debug.print("cut drawn: {d} frames, last at {d} ms\n", .{ n, @divTrunc(prev.?, ms) });
    try std.testing.expectEqual(@as(usize, 29), n);
}

test "cut: a span cut inside GOPs at both ends — two re-encoded runs, a copied GOP between" {
    const gpa = std.testing.allocator;
    var single: gpu.Single = undefined;
    try single.init(gpa, .{});
    defer single.deinit(gpa);
    var dev = try Device.init(&single.ctx);
    defer dev.deinit();
    var heap = try gpu.Heap.init(&single.ctx, gpa);
    defer heap.deinit(&single.ctx, gpa);
    const src = @import("test_media").h264_gops; // 30 frames at 30 fps, keyframe every 10
    const ms = std.time.ns_per_ms;
    // Frames 5–23: GOP 1's tail (re-encoded), GOP 2 whole (copied), GOP 3's head
    // (re-encoded) — the second run's encoder must not wait on the first's
    // timeline (it hung there).
    var buf: [128]u8 = undefined;
    const out = try std.fmt.bufPrintSentinel(&buf, "/tmp/nurnami-cut-runs-{d}.mkv", .{std.os.linux.getpid()}, 0);
    defer if (std.c.getenv("NURNAMI_KEEP") == null) {
        _ = std.os.linux.unlink(out.ptr);
    };
    const st = try render(gpa, &dev, &heap, &.{.{ .path = src, .in = 167 * ms, .out = 800 * ms }}, out, .{});
    try std.testing.expectEqual(@as(u32, 3), st.gops);
    try std.testing.expectEqual(@as(u32, 2), st.reencoded_gops);
    try std.testing.expectEqual(@as(u64, 9), st.frames_encoded); // 5 + 4
}
