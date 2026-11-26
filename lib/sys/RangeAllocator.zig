//! Allocation of ranges in an abstract linear space — offsets in a buffer, slots in
//! a descriptor heap, anything addressed by [offset, offset+size). Pure math: it
//! owns no memory of its own, only the free list. First fit with alignment; free
//! ranges are kept sorted and coalesced, so fragmentation stays bounded by what's
//! actually in use.
const RangeAllocator = @This();
const std = @import("std");

pub const Range = struct { offset: u64, size: u64 };

capacity: u64,
/// Sorted by offset, never adjacent.
free: std.ArrayList(Range) = .empty,

pub fn init(gpa: std.mem.Allocator, capacity: u64) !RangeAllocator {
    var self: RangeAllocator = .{ .capacity = capacity };
    try self.free.append(gpa, .{ .offset = 0, .size = capacity });
    return self;
}

pub fn deinit(self: *RangeAllocator, gpa: std.mem.Allocator) void {
    self.free.deinit(gpa);
}

/// Offset of `size` units aligned to `alignment` (power of two), or null if no free
/// range fits.
pub fn alloc(self: *RangeAllocator, gpa: std.mem.Allocator, size: u64, alignment: u64) !?u64 {
    std.debug.assert(size > 0 and std.math.isPowerOfTwo(alignment));
    for (self.free.items, 0..) |r, i| {
        const start = std.mem.alignForward(u64, r.offset, alignment);
        const pad = start - r.offset;
        if (pad + size > r.size) continue;
        const tail: Range = .{ .offset = start + size, .size = r.size - pad - size };
        if (pad > 0) {
            self.free.items[i].size = pad; // alignment padding stays free
            if (tail.size > 0) try self.free.insert(gpa, i + 1, tail);
        } else if (tail.size > 0) {
            self.free.items[i] = tail;
        } else {
            _ = self.free.orderedRemove(i);
        }
        return start;
    }
    return null;
}

/// Return [offset, offset+size), merging with free neighbours.
pub fn release(self: *RangeAllocator, gpa: std.mem.Allocator, offset: u64, size: u64) !void {
    var r: Range = .{ .offset = offset, .size = size };
    var i: usize = 0;
    while (i < self.free.items.len and self.free.items[i].offset < r.offset) i += 1;
    std.debug.assert(i == self.free.items.len or r.offset + r.size <= self.free.items[i].offset); // no double free
    if (i < self.free.items.len and r.offset + r.size == self.free.items[i].offset) {
        r.size += self.free.items[i].size;
        _ = self.free.orderedRemove(i);
    }
    if (i > 0 and self.free.items[i - 1].offset + self.free.items[i - 1].size == r.offset) {
        self.free.items[i - 1].size += r.size;
        return;
    }
    try self.free.insert(gpa, i, r);
}

/// Everything free again (all ranges released).
pub fn empty(self: *const RangeAllocator) bool {
    return self.free.items.len == 1 and self.free.items[0].size == self.capacity;
}

test "first fit, alignment padding reused, coalescing back to one range" {
    const gpa = std.testing.allocator;
    var ra = try init(gpa, 1024);
    defer ra.deinit(gpa);
    const a = (try ra.alloc(gpa, 10, 16)).?;
    const b = (try ra.alloc(gpa, 100, 256)).?;
    const c = (try ra.alloc(gpa, 16, 16)).?; // fits in b's alignment padding
    try std.testing.expectEqual(@as(u64, 0), a);
    try std.testing.expectEqual(@as(u64, 256), b);
    try std.testing.expectEqual(@as(u64, 16), c);
    try std.testing.expectEqual(@as(?u64, null), try ra.alloc(gpa, 2048, 1));
    try ra.release(gpa, b, 100);
    try ra.release(gpa, a, 10);
    try ra.release(gpa, c, 16);
    try std.testing.expect(ra.empty());
}
