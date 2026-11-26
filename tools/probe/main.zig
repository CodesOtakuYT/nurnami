//! nurnami-probe — what's in a media file. Built with `container` only (no GPU, no
//! Wayland, no audio output): the build gives it nothing else.
//!
//!   nurnami-probe <file>
const std = @import("std");
const container = @import("container");
const c = container.c;

const sys = @import("sys");
pub const std_options = sys.log.options;

pub fn main(init: std.process.Init) !u8 {
    const Args = struct {
        pub const about = "nurnami-probe — what's in a media file (streams, codecs, color tags, packet census)";
        pub const positional = .{"file"};
        pub const help = .{ .file = "media file" };
        file: [:0]const u8,
    };
    const args = sys.cli.parse(Args, try init.minimal.args.toSlice(init.arena.allocator())) orelse return sys.cli.exitCode();
    const d = try container.Demux.open(init.gpa, args.file);
    defer d.close();
    const out = std.debug.print;
    out("{s}: {s}, {d:.3} s, {d} streams\n", .{ args.file, std.mem.span(d.fmt.iformat.*.long_name), @as(f64, @floatFromInt(d.durationNs())) / 1e9, d.count() });
    for (0..d.count()) |i| {
        const s = d.stream(@intCast(i));
        const p = s.params;
        out("  #{d} {t:<8} {s:<10}", .{ s.index, s.kind, s.codec });
        switch (s.kind) {
            .video => {
                const pix = c.av_get_pix_fmt_name(p.format);
                out(" {d}x{d} {s}", .{ p.width, p.height, if (pix != null) std.mem.span(pix) else "?" });
                const fr = d.fmt.streams[i].*.avg_frame_rate;
                if (fr.den != 0) out(" {d:.3} fps", .{@as(f64, @floatFromInt(fr.num)) / @as(f64, @floatFromInt(fr.den))});
                out(" | {s} / {s} / {s} / {s} range", .{
                    name(c.av_color_primaries_name(p.color_primaries)),
                    name(c.av_color_transfer_name(p.color_trc)),
                    name(c.av_color_space_name(p.color_space)),
                    name(c.av_color_range_name(p.color_range)),
                });
            },
            .audio => out(" {d} Hz, {d} ch", .{ p.sample_rate, p.ch_layout.nb_channels }),
            else => {},
        }
        if (p.bit_rate > 0) out(" | {d} kb/s", .{@divTrunc(p.bit_rate, 1000)});
        out("\n", .{});
    }
    // Packet census: count, keyframes, bytes per stream (reads the whole file).
    var counts: [16]struct { n: u64 = 0, key: u64 = 0, bytes: u64 = 0 } = @splat(.{});
    const pkt = c.av_packet_alloc().?;
    defer {
        var p: [*c]c.AVPacket = pkt;
        c.av_packet_free(&p);
    }
    while (try d.read(pkt)) {
        const i: usize = @intCast(pkt.*.stream_index);
        if (i >= counts.len) continue;
        counts[i].n += 1;
        counts[i].bytes += @intCast(pkt.*.size);
        if (pkt.*.flags & c.AV_PKT_FLAG_KEY != 0) counts[i].key += 1;
    }
    for (counts[0..@min(d.count(), counts.len)], 0..) |k, i| out("  #{d}: {d} packets, {d} key, {d:.2} MB\n", .{ i, k.n, k.key, @as(f64, @floatFromInt(k.bytes)) / 1e6 });
    return 0;
}

fn name(s: [*c]const u8) []const u8 {
    return if (s != null) std.mem.span(s) else "unspecified";
}
