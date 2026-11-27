//! A ring over an abstract linear space of `capacity` units: allocations advance a
//! monotonic head; each is tagged (e.g. with the GPU timeline point that last uses
//! it); `reclaim` frees from the tail, in order, every tagged span the caller says
//! is done. Pure math: no memory, no clocks — the caller decides what "done" means
//! and what to do when full.
const std = @import("std");

pub fn RingAllocator(comptime Tag: type) type {
    return struct {
        const Self = @This();
        const Span = struct { end: u64, tag: Tag };

        capacity: u64,
        /// Monotonic positions; offset = pos % capacity. [tail, head) is in use.
        head: u64 = 0,
        tail: u64 = 0,
        spans: std.ArrayList(Span) = .empty,

        pub fn init(capacity: u64) Self {
            return .{ .capacity = capacity };
        }

        pub fn deinit(self: *Self, gpa: std.mem.Allocator) void {
            self.spans.deinit(gpa);
        }

        /// Offset of `n` units aligned to `alignment`, never straddling the end; null
        /// if it doesn't fit until more is reclaimed; error.TooLarge if it never
        /// can (bigger than the ring). Spans with an equal tag merge.
        pub fn alloc(self: *Self, gpa: std.mem.Allocator, n: u64, alignment: u64, tag: Tag) !?u64 {
            if (n > self.capacity) return error.TooLarge;
            var start = std.mem.alignForward(u64, self.head, alignment);
            if (start % self.capacity + n > self.capacity) start = std.mem.alignForward(u64, self.head + (self.capacity - self.head % self.capacity), alignment);
            if (start + n - self.tail > self.capacity) return null;
            self.head = start + n;
            if (self.spans.items.len > 0 and std.meta.eql(self.spans.items[self.spans.items.len - 1].tag, tag)) {
                self.spans.items[self.spans.items.len - 1].end = self.head;
            } else try self.spans.append(gpa, .{ .end = self.head, .tag = tag });
            return start % self.capacity;
        }

        /// Free the leading spans whose tag `done` accepts; returns how many.
        pub fn reclaim(self: *Self, ctx: anytype, comptime done: fn (@TypeOf(ctx), Tag) bool) usize {
            var k: usize = 0;
            while (k < self.spans.items.len and done(ctx, self.spans.items[k].tag)) : (k += 1) self.tail = self.spans.items[k].end;
            if (k > 0) {
                std.mem.copyForwards(Span, self.spans.items[0 .. self.spans.items.len - k], self.spans.items[k..]);
                self.spans.items.len -= k;
            }
            return k;
        }

        /// The oldest span's tag (what a full ring waits for).
        pub fn oldest(self: *const Self) ?Tag {
            return if (self.spans.items.len > 0) self.spans.items[0].tag else null;
        }
    };
}

test "wraps without straddling, reclaims in order, refuses when full" {
    const gpa = std.testing.allocator;
    var r = RingAllocator(u32).init(100);
    defer r.deinit(gpa);
    try std.testing.expectEqual(@as(?u64, 0), try r.alloc(gpa, 40, 1, 1));
    try std.testing.expectEqual(@as(?u64, 40), try r.alloc(gpa, 40, 1, 2));
    try std.testing.expectEqual(@as(?u64, null), try r.alloc(gpa, 30, 1, 3)); // would straddle + overlap 1
    const Done = struct {
        fn f(upto: u32, t: u32) bool {
            return t <= upto;
        }
    };
    try std.testing.expectEqual(@as(usize, 1), r.reclaim(@as(u32, 1), Done.f));
    try std.testing.expectEqual(@as(?u64, 0), try r.alloc(gpa, 30, 1, 3)); // wrapped to the start
    try std.testing.expectEqual(@as(?u32, 2), r.oldest());
}
