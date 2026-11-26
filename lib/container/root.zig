//! L1 — container: media files at the byte level (FFmpeg libavformat), CPU only.
//! File I/O through io_uring, demux, mux. No codecs, no GPU: video decode/encode
//! live in `media` (Vulkan), audio decode in `media.AudioDecoder` (CPU) — they all
//! read packets from here. Owns the FFmpeg C binding every FFmpeg user shares.
const std = @import("std");
pub const c = @import("c");
pub const File = @import("File.zig");
pub const Demux = @import("Demux.zig");
pub const Mux = @import("Mux.zig");

const log = std.log.scoped(.container);

/// Log an FFmpeg error code with what failed; the one place FFmpeg errors become ours.
pub fn averr(what: []const u8, code: c_int) error{FFmpeg} {
    var buf: [128]u8 = undefined;
    _ = c.av_strerror(code, &buf, buf.len);
    log.err("{s}: {s}", .{ what, std.mem.sliceTo(&buf, 0) });
    return error.FFmpeg;
}

test {
    std.testing.refAllDecls(@This());
}

test "remux: every packet copied, timestamps kept, output readable" {
    const gpa = std.testing.allocator;
    const in = try Demux.open(gpa, @import("test_media").av);
    defer in.close();
    var path_buf: [256]u8 = undefined;
    const out_path = try std.fmt.bufPrintSentinel(&path_buf, "/tmp/nurnami-remux-test-{d}.mp4", .{std.os.linux.getpid()}, 0);
    defer _ = std.os.linux.unlink(out_path.ptr);
    const mux = try Mux.create(gpa, out_path);
    var map: [8]?u32 = @splat(null);
    for (0..in.count()) |i| {
        const s = in.stream(@intCast(i));
        if (s.kind == .video or s.kind == .audio) map[i] = try mux.addStream(s.params, s.time_base);
    }
    try mux.begin();
    const pkt = c.av_packet_alloc().?;
    defer {
        var p: [*c]c.AVPacket = pkt;
        c.av_packet_free(&p);
    }
    var n: usize = 0;
    while (try in.read(pkt)) if (map[@intCast(pkt.*.stream_index)]) |o| {
        try mux.write(o, pkt);
        n += 1;
    };
    try mux.finish();
    mux.destroy();

    const back = try Demux.open(gpa, out_path);
    defer back.close();
    var m: usize = 0;
    while (try back.read(pkt)) m += 1;
    try std.testing.expectEqual(n, m);
    try std.testing.expect(back.durationNs() > 1_900_000_000);
}
