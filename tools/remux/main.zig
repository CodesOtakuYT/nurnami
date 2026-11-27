//! nurnami-remux — copy streams into another container (format from the extension),
//! no decoding. Built with `container` only (no GPU, no Wayland).
//!
//!   nurnami-remux <in> <out.mkv|out.mp4|...> [--only video|audio]
const std = @import("std");
const container = @import("container");
const c = container.c;

const sys = @import("sys");
pub const std_options = sys.log.options;

pub fn main(init: std.process.Init) !u8 {
    const gpa = init.gpa;
    const Args = struct {
        pub const about = "nurnami-remux — copy streams into another container, no decoding";
        pub const positional = .{ "in", "out" };
        pub const help = .{ .in = "input file", .out = "output file (format from the extension)", .only = "keep only video or only audio" };
        in: [:0]const u8,
        out: [:0]const u8,
        only: ?container.Demux.Kind = null,
    };
    const args = sys.cli.parse(Args, try init.minimal.args.toSlice(init.arena.allocator())) orelse return sys.cli.exitCode();
    const only = args.only;

    const in = try container.Demux.open(gpa, args.in);
    defer in.close();
    const mux = try container.Mux.create(gpa, args.out);
    defer mux.destroy();
    const map = try gpa.alloc(?u32, in.count());
    defer gpa.free(map);
    for (map, 0..) |*m, i| {
        const s = in.stream(@intCast(i));
        const keep = (s.kind == .video or s.kind == .audio or s.kind == .subtitle) and (only == null or only.? == s.kind);
        m.* = if (keep) try mux.addStream(s.params, s.time_base) else null;
        std.debug.print("#{d} {t} {s}: {s}\n", .{ i, s.kind, s.codec, if (keep) "copy" else "drop" });
    }
    try mux.begin();
    const pkt = c.av_packet_alloc().?;
    defer {
        var p: [*c]c.AVPacket = pkt;
        c.av_packet_free(&p);
    }
    var n: u64 = 0;
    // (A stream that appears mid-file is not in the map: dropped.)
    while (try in.read(pkt)) if (if (pkt.*.stream_index >= 0 and pkt.*.stream_index < map.len) map[@intCast(pkt.*.stream_index)] else null) |o| {
        try mux.write(o, pkt);
        n += 1;
    };
    try mux.finish();
    std.debug.print("{d} packets → {s} ({d:.2} MB)\n", .{ n, args.out, @as(f64, @floatFromInt(mux.file.size)) / 1e6 });
    return 0;
}
