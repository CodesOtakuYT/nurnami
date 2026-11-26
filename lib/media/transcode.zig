//! Transcode a file: the primary video stream re-encoded on the GPU (Decoder →
//! Encoder), every audio/subtitle stream copied. A library function (the tool and the
//! tests share it): the CPU side is only packets (container.Demux/Mux).
const std = @import("std");
const c = @import("c");
const container = @import("container");
const Device = @import("Device.zig");
const Decoder = @import("Decoder.zig");
const Encoder = @import("Encoder.zig");

pub const Options = struct {
    codec: Encoder.Codec = .hevc,
    qp: ?u8 = null,
    /// Frames between keyframes (null: the encoder's 2 s default).
    gop: ?u32 = null,
};
pub const Stats = struct { frames: u64 = 0, copied: u64 = 0, bytes: u64 = 0 };

pub fn transcode(gpa: std.mem.Allocator, dev: *Device, in_path: []const u8, out_path: []const u8, o: Options) !Stats {
    var stats: Stats = .{};
    const dec = try Decoder.open(gpa, dev, in_path);
    defer dec.close();
    // A second demuxer for the copied streams (the decoder's reads only its own).
    const side = try container.Demux.open(gpa, in_path);
    defer side.close();
    const vst = dec.demux.stream(@intCast(dec.stream));
    const fr = dec.demux.fmt.streams[@intCast(dec.stream)].*.avg_frame_rate;

    const mux = try container.Mux.create(gpa, out_path);
    defer mux.destroy();
    const p = vst.params;
    const enc = try Encoder.open(gpa, dev, .{
        .codec = o.codec,
        .width = @intCast(p.width),
        .height = @intCast(p.height),
        // Planes are copied: the signal (and its tags) is the source's.
        .signal = signalOf(p),
        .time_base = vst.time_base,
        .framerate = fr,
        .qp = o.qp,
        .gop = o.gop,
        .global_header = mux.fmt.oformat.*.flags & c.AVFMT_GLOBALHEADER != 0,
    });
    defer enc.close();
    const vout = try mux.addStream(enc.params, vst.time_base);
    const map = try gpa.alloc(?u32, side.count());
    defer gpa.free(map);
    for (map, 0..) |*m, i| {
        const s = side.stream(@intCast(i));
        m.* = if (i != dec.stream and (s.kind == .audio or s.kind == .subtitle)) try mux.addStream(s.params, s.time_base) else null;
    }
    try mux.begin();

    const pkt: *c.AVPacket = c.av_packet_alloc().?;
    defer {
        var x: [*c]c.AVPacket = pkt;
        c.av_packet_free(&x);
    }
    const side_pkt: *c.AVPacket = c.av_packet_alloc().?;
    defer {
        var x: [*c]c.AVPacket = side_pkt;
        c.av_packet_free(&x);
    }
    var side_done = false;
    var have_side = false;
    // Copy side packets up to media time `until_ns` (keeps the output interleaved).
    const Side = struct {
        fn pump(sd: *container.Demux, mx: *container.Mux, mp: []const ?u32, sp: *c.AVPacket, have: *bool, done: *bool, until_ns: i64, st: *Stats) !void {
            while (!done.*) {
                if (!have.*) {
                    if (!try sd.read(sp)) {
                        done.* = true;
                        return;
                    }
                    have.* = true;
                }
                const o_idx = mp[@intCast(sp.stream_index)] orelse {
                    have.* = false;
                    continue;
                };
                const tb = sd.fmt.streams[@intCast(sp.stream_index)].*.time_base;
                const ts = if (sp.dts != c.AV_NOPTS_VALUE) sp.dts else sp.pts;
                if (ts != c.AV_NOPTS_VALUE and c.av_rescale_q(ts, tb, container.Demux.ns_base) > until_ns) return;
                try mx.write(o_idx, sp);
                have.* = false;
                st.copied += 1;
            }
        }
    };

    while (try dec.next()) |f| {
        defer dec.release(f);
        try enc.encode(f);
        stats.frames += 1;
        while (try enc.receive(pkt)) {
            const ns = c.av_rescale_q(pkt.dts, vst.time_base, container.Demux.ns_base);
            try Side.pump(side, mux, map, side_pkt, &have_side, &side_done, ns, &stats);
            try mux.write(vout, pkt);
        }
    }
    try enc.flush();
    while (try enc.receive(pkt)) try mux.write(vout, pkt);
    try Side.pump(side, mux, map, side_pkt, &have_side, &side_done, std.math.maxInt(i64), &stats);
    try mux.finish();
    stats.bytes = mux.file.size;
    return stats;
}

/// The signal a stream carries, from its codec parameters (unspecified → BT.709 SDR).
fn signalOf(p: *const c.AVCodecParameters) Encoder.Signal {
    const desc = c.av_pix_fmt_desc_get(p.format);
    return .{
        .yuv = .{
            .matrix = switch (p.color_space) {
                c.AVCOL_SPC_BT2020_NCL, c.AVCOL_SPC_BT2020_CL => .bt2020,
                c.AVCOL_SPC_SMPTE170M, c.AVCOL_SPC_BT470BG => .bt601,
                else => .bt709,
            },
            .range = if (p.color_range == c.AVCOL_RANGE_JPEG) .full else .limited,
            .depth = if (desc != null and desc.*.comp[0].depth > 8) 10 else 8,
        },
        .transfer = switch (p.color_trc) {
            c.AVCOL_TRC_SMPTE2084 => .pq,
            c.AVCOL_TRC_ARIB_STD_B67 => .hlg,
            c.AVCOL_TRC_LINEAR => .linear,
            else => .gamma22,
        },
        .primaries = switch (p.color_primaries) {
            c.AVCOL_PRI_BT2020 => .bt2020,
            c.AVCOL_PRI_SMPTE432 => .display_p3,
            c.AVCOL_PRI_BT470BG => .bt601_625,
            c.AVCOL_PRI_SMPTE170M => .bt601_525,
            else => .bt709,
        },
    };
}
