//! An audio analyser: the last `n` samples heard, Hann-windowed, through a GPU FFT
//! recorded with a frame; its magnitudes are read once that submission completed
//! and folded into log-spaced bars (dB, smoothed falling) — a spectrum meter any
//! app shows (lib/ui `widgets.levelBars`).
const Analyser = @This();
const std = @import("std");
const gpu = @import("gpu");
const vk = gpu.vk;
const Fft = @import("root.zig").Fft;

pub const n = 2048;
pub const bars = 48;
/// The lowest band starts here (Hz); the highest ends at Nyquist.
const low_hz = 30.0;

/// What the analyser listens to: fills `out` with the latest samples heard
/// (mono f32) and returns their rate (Hz), or null when nothing is playing.
pub const Source = struct {
    ctx: *anyopaque,
    fill: *const fn (ctx: *anyopaque, out: []f32) ?u32,
};

fft: Fft,
/// Host-visible: n real samples, then n complex bins.
buf_id: gpu.Resources.BufferId,
/// The submission carrying the transform, and the rate of its samples.
pending: ?struct { value: u64, rate: u32 } = null,
/// dB-scaled 0…1 per bar, smoothed.
level: [bars]f32 = @splat(0),

pub fn init(ctx: *const gpu.Context) !Analyser {
    var f = try Fft.init(ctx);
    errdefer f.deinit(ctx);
    return .{ .fft = f, .buf_id = try ctx.resources.createBuffer(ctx, "analyser", n * 4 + n * 8) };
}

pub fn deinit(an: *Analyser, ctx: *const gpu.Context) void {
    an.fft.deinit(ctx);
    ctx.resources.destroy(ctx, .buffer, an.buf_id);
}

/// Per frame (heap bound): take finished results, record the next transform.
pub fn frame(an: *Analyser, ctx: *const gpu.Context, rec: *gpu.Recorder, cmd: vk.CommandBufferProxy, src: Source) void {
    const buf = ctx.resources.get(.buffer, an.buf_id);
    if (an.pending) |p| {
        if ((rec.timeline.completed(ctx) catch 0) < p.value) return;
        an.pending = null;
        const bins: []const [2]f32 = @alignCast(std.mem.bytesAsSlice([2]f32, buf.mapped[n * 4 ..][0 .. n * 8]));
        fold(&an.level, bins, p.rate);
    }
    const samples: []f32 = @alignCast(std.mem.bytesAsSlice(f32, buf.mapped[0 .. n * 4]));
    const open = rec.open orelse return;
    const rate = src.fill(src.ctx, samples) orelse return;
    an.fft.record1d(cmd, .{ .src = buf.address, .dst = buf.address + n * 4, .n = n, .real_in = true, .window = true });
    an.pending = .{ .value = open, .rate = rate };
}

/// The bin a frequency falls in, at `rate`.
fn binOf(hz: f32, rate: u32) f32 {
    return hz * n / @as(f32, @floatFromInt(rate));
}

/// Bins of a Hann-windowed transform → log-spaced bars from `low_hz` to Nyquist
/// (the bars' frequencies follow the samples' rate), rising at once, falling
/// smoothly.
pub fn fold(level: *[bars]f32, bins: []const [2]f32, rate: u32) void {
    const lo: f32 = @log(binOf(low_hz, rate));
    const hi: f32 = @log(@as(f32, n / 2));
    for (level, 0..) |*l, i| {
        const f0: usize = @intFromFloat(@exp(lo + (hi - lo) * @as(f32, @floatFromInt(i)) / bars));
        const f1: usize = @max(f0 + 1, @as(usize, @intFromFloat(@exp(lo + (hi - lo) * @as(f32, @floatFromInt(i + 1)) / bars))));
        var peak: f32 = 0;
        for (bins[@min(f0, n / 2)..@min(f1, n / 2)]) |b| peak = @max(peak, @sqrt(b[0] * b[0] + b[1] * b[1]));
        // Hann-windowed full-scale sine: n/4. dB over a 72 dB range.
        const db = 20 * std.math.log10(@max(peak / (n / 4), 1e-6));
        const target = std.math.clamp((db + 72) / 72, 0, 1);
        l.* = if (target > l.*) target else l.* * 0.85 + target * 0.15;
    }
}

/// The bar a frequency shows in, at `rate`.
pub fn barOf(hz: f32, rate: u32) usize {
    const lo: f32 = @log(binOf(low_hz, rate));
    const hi: f32 = @log(@as(f32, n / 2));
    const x = (@log(binOf(hz, rate)) - lo) / (hi - lo) * bars;
    return @intFromFloat(std.math.clamp(@floor(x), 0, bars - 1));
}

test "analyser: a tone shows in its band at the stream's rate" {
    // A full-scale 1 kHz tone, at 44.1 kHz and at 48 kHz: the peak bin differs,
    // the bar holding 1 kHz lights at both.
    for ([_]u32{ 44_100, 48_000 }) |rate| {
        var bins: [n][2]f32 = @splat(.{ 0, 0 });
        const k: usize = @intFromFloat(@round(binOf(1000, rate)));
        bins[k] = .{ n / 4, 0 };
        var level: [bars]f32 = @splat(0);
        fold(&level, &bins, rate);
        const want = barOf(@as(f32, @floatFromInt(k)) * @as(f32, @floatFromInt(rate)) / n, rate);
        try std.testing.expectApproxEqAbs(@as(f32, 1), level[want], 0.01);
        for (level, 0..) |l, i| if (i != want) try std.testing.expect(l < 0.01);
    }
}
