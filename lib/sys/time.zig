//! The one clock: CLOCK_MONOTONIC in ns (what wp_presentation and PipeWire report on).
const std = @import("std");
const linux = std.os.linux;

/// The process clock (CLOCK_MONOTONIC ns): real, or virtual.
///
/// Virtual time (headless tests) moves only when the loop that drives it has
/// nothing to do — no completion ready, no worker thread busy — and then jumps
/// straight to that loop's next deadline. Playing two seconds of video takes as
/// long as decoding them, and every time measured is exact.
pub fn monotonicNs() i64 {
    const v = virtual_ns.load(.acquire);
    if (v >= 0) return v;
    return realNs();
}

var virtual_ns: std.atomic.Value(i64) = .init(-1);
/// Worker threads with work in hand (see `Busy`): virtual time waits for them.
var busy: std.atomic.Value(u32) = .init(0);

/// Switch to virtual time, starting at the real time now.
pub fn useVirtual() void {
    virtual_ns.store(realNs(), .release);
}

pub fn useReal() void {
    virtual_ns.store(-1, .release);
}

pub fn isVirtual() bool {
    return virtual_ns.load(.acquire) >= 0;
}

/// Virtual time to `t` (never backwards).
pub fn advanceTo(t: i64) void {
    _ = virtual_ns.fetchMax(t, .acq_rel);
}

pub fn busyCount() u32 {
    return busy.load(.acquire);
}

pub fn anyBusy() bool {
    return busy.load(.acquire) > 0;
}

/// One worker's share of `busy`: counted while it works, not while it sleeps
/// waiting to be woken. Whoever wakes it counts it first (`wake`), so virtual time
/// never jumps between a wake and the worker noticing it.
pub const Busy = struct {
    asleep: std.atomic.Value(bool) = .init(false),

    /// The worker starts (on the spawning thread, before the spawn).
    pub fn start(_: *Busy) void {
        _ = busy.fetchAdd(1, .acq_rel);
    }
    /// The worker is about to sleep.
    pub fn sleep(b: *Busy) void {
        b.asleep.store(true, .release);
        _ = busy.fetchSub(1, .acq_rel);
    }
    /// It woke (for any reason): counted again unless a waker already did.
    pub fn woke(b: *Busy) void {
        if (b.asleep.swap(false, .acq_rel)) _ = busy.fetchAdd(1, .acq_rel);
    }
    /// Another thread wakes it.
    pub fn wake(b: *Busy) void {
        if (b.asleep.swap(false, .acq_rel)) _ = busy.fetchAdd(1, .acq_rel);
    }
    /// The worker exits.
    pub fn stop(_: *Busy) void {
        _ = busy.fetchSub(1, .acq_rel);
    }
};

pub fn realNs() i64 {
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
