//! nurremux — copy streams into another container (format from the extension),
//! no decoding. Built with `container` only (no GPU, no Wayland).
//!
//!   nurremux <in> <out.mkv|out.mp4|...> [--video-only | --audio-only]
const std = @import("std");
const container = @import("container");
const c = container.c;

pub const std_options = @import("sys").log.options;

pub fn main(init: std.process.Init) !u8 {
    const gpa = init.gpa;
    const args = try init.minimal.args.toSlice(init.arena.allocator());
    if (args.len < 3 or args.len > 4) {
        std.debug.print("usage: nurremux <in> <out> [--video-only | --audio-only]\n", .{});
        return 2;
    }
    const only: ?container.Demux.Kind = if (args.len == 4) (if (std.mem.eql(u8, args[3], "--video-only")) .video else if (std.mem.eql(u8, args[3], "--audio-only")) .audio else return 2) else null;

    const in = try container.Demux.open(gpa, args[1]);
    defer in.close();
    const mux = try container.Mux.create(gpa, args[2]);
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
    while (try in.read(pkt)) if (map[@intCast(pkt.*.stream_index)]) |o| {
        try mux.write(o, pkt);
        n += 1;
    };
    try mux.finish();
    std.debug.print("{d} packets → {s} ({d:.2} MB)\n", .{ n, args[2], @as(f64, @floatFromInt(mux.file.size)) / 1e6 });
    return 0;
}
