//! Allocation of ranges in an abstract linear space — offsets in a GPU buffer, slots
//! in a descriptor heap, anything addressed by [offset, offset+size). Pure math: the
//! space itself is never touched; bookkeeping lives in CPU-side nodes.
//!
//! TLSF (two-level segregated fit, Masmano et al.): free ranges are bucketed by size
//! class — first level = power of two, second level = `sl_count` linear subdivisions
//! — with a bitmap per level, so finding a fitting free range is O(1) (two
//! find-first-set). Every range links to its physical neighbours (by offset), so
//! freeing coalesces with free neighbours in O(1). Fragmentation is bounded by the
//! size classes (good-fit, not first-fit).
//!
//! Alignment: the search asks for `size + alignment - 1` (any range in that class
//! can hold an aligned `size`); the leading padding becomes a free range again.
const RangeAllocator = @This();
const std = @import("std");

pub const Range = struct { offset: u64, size: u64 };

const sl_log2 = 5;
const sl_count = 1 << sl_log2;
const fl_count = 64;
const none = std.math.maxInt(u32);

const Node = struct {
    offset: u64,
    size: u64,
    free: bool,
    /// Physical neighbours (by offset), `none` at the ends.
    prev_phys: u32 = none,
    next_phys: u32 = none,
    /// Free-list links within its size class.
    prev_free: u32 = none,
    next_free: u32 = none,
};

capacity: u64,
nodes: std.ArrayList(Node) = .empty,
/// Recycled node indices.
spare: std.ArrayList(u32) = .empty,
heads: [fl_count][sl_count]u32 = @splat(@splat(none)),
fl_bitmap: u64 = 0,
sl_bitmap: [fl_count]u32 = @splat(0),
/// Allocated offset → its node.
used: std.AutoHashMapUnmanaged(u64, u32) = .empty,

pub fn init(gpa: std.mem.Allocator, capacity: u64) !RangeAllocator {
    std.debug.assert(capacity > 0);
    var self: RangeAllocator = .{ .capacity = capacity };
    const n = try self.newNode(gpa, .{ .offset = 0, .size = capacity, .free = true });
    self.insertFree(n);
    return self;
}

pub fn deinit(self: *RangeAllocator, gpa: std.mem.Allocator) void {
    self.nodes.deinit(gpa);
    self.spare.deinit(gpa);
    self.used.deinit(gpa);
}

/// Size class of `size`: (first level, second level).
fn mapping(size: u64) struct { u6, u5 } {
    if (size < sl_count) return .{ 0, @intCast(size) };
    const fl: u6 = @intCast(63 - @clz(size));
    const sl: u5 = @intCast((size >> (fl - sl_log2)) ^ sl_count);
    return .{ fl - sl_log2 + 1, sl };
}

/// The class to search so any range found is >= `size` (round up to the next
/// class boundary).
fn searchMapping(size: u64) struct { u6, u5 } {
    if (size < sl_count) return mapping(size);
    const fl: u6 = @intCast(63 - @clz(size));
    const round = (@as(u64, 1) << (fl - sl_log2)) - 1;
    return mapping(size + round);
}

fn newNode(self: *RangeAllocator, gpa: std.mem.Allocator, n: Node) !u32 {
    if (self.spare.pop()) |i| {
        self.nodes.items[i] = n;
        return i;
    }
    try self.nodes.append(gpa, n);
    return @intCast(self.nodes.items.len - 1);
}

fn insertFree(self: *RangeAllocator, i: u32) void {
    const n = &self.nodes.items[i];
    const fl, const sl = mapping(n.size);
    n.free = true;
    n.prev_free = none;
    n.next_free = self.heads[fl][sl];
    if (n.next_free != none) self.nodes.items[n.next_free].prev_free = i;
    self.heads[fl][sl] = i;
    self.fl_bitmap |= @as(u64, 1) << fl;
    self.sl_bitmap[fl] |= @as(u32, 1) << sl;
}

fn removeFree(self: *RangeAllocator, i: u32) void {
    const n = &self.nodes.items[i];
    const fl, const sl = mapping(n.size);
    if (n.prev_free != none) self.nodes.items[n.prev_free].next_free = n.next_free else self.heads[fl][sl] = n.next_free;
    if (n.next_free != none) self.nodes.items[n.next_free].prev_free = n.prev_free;
    if (self.heads[fl][sl] == none) {
        self.sl_bitmap[fl] &= ~(@as(u32, 1) << sl);
        if (self.sl_bitmap[fl] == 0) self.fl_bitmap &= ~(@as(u64, 1) << fl);
    }
    n.free = false;
}

/// A free range of at least `size` (O(1): two find-first-set).
fn findFree(self: *const RangeAllocator, size: u64) ?u32 {
    var fl, const sl = searchMapping(size);
    var sl_map = self.sl_bitmap[fl] & (~@as(u32, 0) << sl);
    if (sl_map == 0) {
        const fl_map = if (@as(u7, fl) + 1 >= fl_count) 0 else self.fl_bitmap & (~@as(u64, 0) << (fl + 1));
        if (fl_map == 0) return null;
        fl = @intCast(@ctz(fl_map));
        sl_map = self.sl_bitmap[fl];
    }
    return self.heads[fl][@ctz(sl_map)];
}

/// Split node `i` at `at` (relative to its offset): `i` keeps [0, at), a new node
/// gets the rest. Returns the new node.
fn split(self: *RangeAllocator, gpa: std.mem.Allocator, i: u32, at: u64) !u32 {
    const old = self.nodes.items[i];
    const j = try self.newNode(gpa, .{ .offset = old.offset + at, .size = old.size - at, .free = false, .prev_phys = i, .next_phys = old.next_phys });
    if (old.next_phys != none) self.nodes.items[old.next_phys].prev_phys = j;
    self.nodes.items[i].size = at;
    self.nodes.items[i].next_phys = j;
    return j;
}

/// Offset of `size` units aligned to `alignment` (power of two), or null if no free
/// range fits.
pub fn alloc(self: *RangeAllocator, gpa: std.mem.Allocator, size: u64, alignment: u64) !?u64 {
    std.debug.assert(size > 0 and std.math.isPowerOfTwo(alignment));
    try self.nodes.ensureUnusedCapacity(gpa, 2);
    try self.used.ensureUnusedCapacity(gpa, 1);
    var i = self.findFree(size + alignment - 1) orelse return null;
    self.removeFree(i);
    // Leading padding back to the free lists.
    const n = self.nodes.items[i];
    const pad = std.mem.alignForward(u64, n.offset, alignment) - n.offset;
    if (pad > 0) {
        const j = try self.split(gpa, i, pad);
        self.insertFree(i);
        i = j;
    }
    // Trailing remainder back too.
    if (self.nodes.items[i].size > size) {
        const k = try self.split(gpa, i, size);
        self.insertFree(k);
    }
    self.nodes.items[i].free = false;
    self.used.putAssumeCapacity(self.nodes.items[i].offset, i);
    return self.nodes.items[i].offset;
}

/// Return the range allocated at `offset` (`size` as allocated), merging with free
/// physical neighbours.
pub fn release(self: *RangeAllocator, gpa: std.mem.Allocator, offset: u64, size: u64) !void {
    const kv = self.used.fetchRemove(offset) orelse std.debug.panic("RangeAllocator: release of unallocated offset {d}", .{offset});
    var i = kv.value;
    std.debug.assert(self.nodes.items[i].size == size);
    // Merge with the next range if free.
    const next = self.nodes.items[i].next_phys;
    if (next != none and self.nodes.items[next].free) {
        self.removeFree(next);
        self.absorbNext(i, next);
        try self.spare.append(gpa, next);
    }
    // Merge into the previous range if free.
    const prev = self.nodes.items[i].prev_phys;
    if (prev != none and self.nodes.items[prev].free) {
        self.removeFree(prev);
        self.absorbNext(prev, i);
        try self.spare.append(gpa, i);
        i = prev;
    }
    self.insertFree(i);
}

/// `a` takes over its physical successor `b`.
fn absorbNext(self: *RangeAllocator, a: u32, b: u32) void {
    const nb = self.nodes.items[b];
    self.nodes.items[a].size += nb.size;
    self.nodes.items[a].next_phys = nb.next_phys;
    if (nb.next_phys != none) self.nodes.items[nb.next_phys].prev_phys = a;
}

/// Everything free again (all ranges released): one free range spanning it all.
pub fn empty(self: *const RangeAllocator) bool {
    return self.used.count() == 0;
}

test "size classes: classes partition sizes, search rounds up" {
    var prev: struct { u6, u5 } = mapping(1);
    var s: u64 = 2;
    while (s < 1 << 20) : (s += 1) {
        const m = mapping(s);
        try std.testing.expect(m[0] > prev[0] or (m[0] == prev[0] and m[1] >= prev[1])); // monotonic
        prev = m;
        // Every range in the searched class is >= s.
        const fl, const sl = searchMapping(s);
        const class_min: u64 = if (fl == 0) sl else (@as(u64, sl_count) + sl) << (fl - 1);
        try std.testing.expect(class_min >= s);
    }
}

test "alignment padding is reused; everything coalesces back" {
    const gpa = std.testing.allocator;
    var ra = try init(gpa, 1024);
    defer ra.deinit(gpa);
    const a = (try ra.alloc(gpa, 10, 16)).?;
    const b = (try ra.alloc(gpa, 100, 256)).?;
    try std.testing.expect(b % 256 == 0);
    try std.testing.expectEqual(@as(?u64, null), try ra.alloc(gpa, 2048, 1));
    try ra.release(gpa, b, 100);
    try ra.release(gpa, a, 10);
    try std.testing.expect(ra.empty());
    try std.testing.expectEqual(@as(?u64, 0), try ra.alloc(gpa, 1024, 1)); // one range again
}

test "randomized: no overlap, in bounds, aligned, fully coalesced at the end" {
    const gpa = std.testing.allocator;
    const cap: u64 = 1 << 16;
    var ra = try init(gpa, cap);
    defer ra.deinit(gpa);
    var model = try std.DynamicBitSet.initEmpty(gpa, cap); // units in use
    defer model.deinit();
    var live: std.ArrayList(Range) = .empty;
    defer live.deinit(gpa);
    var rng = std.Random.DefaultPrng.init(0x5eed);
    const r = rng.random();
    for (0..20000) |_| {
        if (live.items.len > 0 and r.boolean()) {
            const k = r.uintLessThan(usize, live.items.len);
            const x = live.swapRemove(k);
            try ra.release(gpa, x.offset, x.size);
            model.setRangeValue(.{ .start = x.offset, .end = x.offset + x.size }, false);
        } else {
            const size = 1 + r.uintLessThan(u64, 700);
            const alignment = @as(u64, 1) << r.uintLessThan(u6, 9);
            const off = (try ra.alloc(gpa, size, alignment)) orelse continue;
            try std.testing.expect(off % alignment == 0 and off + size <= cap);
            for (off..off + size) |u| try std.testing.expect(!model.isSet(u)); // no overlap
            model.setRangeValue(.{ .start = off, .end = off + size }, true);
            try live.append(gpa, .{ .offset = off, .size = size });
        }
    }
    for (live.items) |x| try ra.release(gpa, x.offset, x.size);
    try std.testing.expect(ra.empty());
    try std.testing.expectEqual(@as(?u64, 0), try ra.alloc(gpa, cap, 1));
}
