//! Lock-free single-producer / single-consumer ring of `T` (capacity N, power of two).
//! One thread pushes, one thread pops.
const std = @import("std");

pub fn Spsc(comptime T: type, comptime N: u32) type {
    std.debug.assert(std.math.isPowerOfTwo(N));
    return struct {
        const Self = @This();
        items: [N]T = undefined,
        head: std.atomic.Value(u32) = .init(0), // next to pop
        tail: std.atomic.Value(u32) = .init(0), // next to push

        pub fn push(self: *Self, v: T) bool {
            const t = self.tail.load(.monotonic);
            if (t -% self.head.load(.acquire) == N) return false;
            self.items[t % N] = v;
            self.tail.store(t +% 1, .release);
            return true;
        }

        pub fn pop(self: *Self) ?T {
            const h = self.head.load(.monotonic);
            if (h == self.tail.load(.acquire)) return null;
            const v = self.items[h % N];
            self.head.store(h +% 1, .release);
            return v;
        }
    };
}

test "spsc across threads" {
    const Q = Spsc(u64, 16);
    var q: Q = .{};
    const n = 100_000;
    const producer = try @import("thread.zig").spawn("producer", struct {
        fn run(qq: *Q) void {
            var i: u64 = 0;
            while (i < n) {
                if (qq.push(i)) i += 1 else std.atomic.spinLoopHint();
            }
        }
    }.run, .{&q});
    var expect: u64 = 0;
    while (expect < n) {
        if (q.pop()) |v| {
            try std.testing.expectEqual(expect, v);
            expect += 1;
        }
    }
    producer.join();
}
