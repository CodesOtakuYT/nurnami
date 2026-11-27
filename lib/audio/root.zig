//! L2 — audio: PipeWire playback on the runtime's io_uring loop, with a stream clock
//! that is the master for A/V sync.
pub const c = @import("c");
pub const pipewire = @import("pipewire");
pub const Stream = @import("Stream.zig");

const std = @import("std");
const sys = @import("sys");

test {
    std.testing.refAllDecls(@This());
}

fn monotonic() i64 {
    var ts: std.os.linux.timespec = undefined;
    _ = std.os.linux.clock_gettime(.MONOTONIC, &ts);
    return @as(i64, ts.sec) * std.time.ns_per_s + ts.nsec;
}

test "play a tone; the stream clock advances in real time" {
    const gpa = std.testing.allocator;
    var loop = sys.Loop.init(16);
    defer loop.deinit();
    var ctx: pipewire.Context = undefined;
    try ctx.init(&loop);
    defer ctx.deinit();
    const core = try ctx.connect();
    defer core.disconnect();
    var s: Stream = undefined;
    try s.init(gpa, .{ .pipewire = core }, .{ .name = "nurnami test tone", .ring_frames = 48000, .latency_frames = 512 });
    defer s.deinit();
    s.start();

    // 1 s of 440 Hz at -24 dBFS, fed as space allows.
    var phase: f32 = 0;
    var produced: u64 = 0;
    var chunk: [512 * 2]f32 = undefined;
    var tick: sys.Op = .{ .callback = struct {
        fn f(_: *sys.Op, _: i32) void {}
    }.f };
    var first: ?Stream.Clock = null;
    var last: ?Stream.Clock = null;
    const t0 = monotonic();
    while (monotonic() - t0 < 1500 * std.time.ns_per_ms) {
        while (produced < 48000 and s.space() >= 512) {
            for (0..512) |i| {
                const v = 0.063 * @sin(phase);
                phase += 2 * std.math.pi * 440.0 / 48000.0;
                chunk[i * 2] = v;
                chunk[i * 2 + 1] = v;
            }
            produced += s.push(&chunk);
        }
        loop.timeout(&tick, 5 * std.time.ns_per_ms);
        loop.run(1);
        if (s.streaming) if (s.clockAt(monotonic())) |cl| {
            // Measure only while real content is audible (after the tone ends the
            // clock correctly stops: silence padding doesn't advance it).
            if (cl.heard > 0 and cl.heard < 48000 - 4800) {
                if (first == null) first = cl;
                last = cl;
            }
        };
    }
    try std.testing.expect(s.handed >= 48000);
    const a = first.?;
    const b = last.?;
    // Audible position advanced like wall time (±30 ms over ~1 s).
    const dt_ns = b.now_ns - a.now_ns;
    const dframes = b.heard - a.heard;
    const drift_ns = @divTrunc(dframes * std.time.ns_per_s, 48000) - dt_ns;
    try std.testing.expect(dt_ns > 500 * std.time.ns_per_ms);
    try std.testing.expect(@abs(drift_ns) < 30 * std.time.ns_per_ms);
}
