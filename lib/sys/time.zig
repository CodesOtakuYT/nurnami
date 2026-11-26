//! The one clock: CLOCK_MONOTONIC in ns (what wp_presentation and PipeWire report on).
const std = @import("std");
const linux = std.os.linux;

pub fn monotonicNs() i64 {
    var ts: linux.timespec = undefined;
    _ = linux.clock_gettime(.MONOTONIC, &ts);
    return @as(i64, ts.sec) * std.time.ns_per_s + ts.nsec;
}

/// Exponential moving average of an i64 quantity (latencies, durations).
/// `shift` = log2 of the smoothing window (3 → 1/8 per sample). A sample further than
/// `reset_ratio`× away resets the estimate (seek/jump), like libplacebo's estimators.
pub fn Ema(comptime shift: u5) type {
    return struct {
        const Self = @This();
        value: i64 = 0,

        pub fn add(self: *Self, sample: i64) void {
            if (self.value == 0 or @abs(sample - self.value) * 2 > @abs(self.value)) {
                self.value = sample;
            } else {
                self.value += (sample - self.value) >> shift;
            }
        }

        /// Smoothing without the jump reset (for noisy but bounded samples).
        pub fn addSmooth(self: *Self, sample: i64) void {
            if (self.value == 0) self.value = sample else self.value += (sample - self.value) >> shift;
        }
    };
}

test "ema converges and resets on jumps" {
    var e: Ema(3) = .{};
    e.add(10_000_000); // 10 ms
    for (0..100) |_| e.add(11_000_000);
    try std.testing.expect(e.value > 10_990_000 and e.value <= 11_000_000);
    e.add(40_000_000); // jump → reset
    try std.testing.expectEqual(@as(i64, 40_000_000), e.value);
}
