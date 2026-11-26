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
//!
//! Like Sebastian Aaltonen's OffsetAllocator: `alloc` returns an `Allocation`
//! handle (offset + node) and `release` takes it — no lookup; nodes come from a pool
//! sized at init (`max_allocations`), so alloc/release never allocate: hard
//! real-time, safe under spinlocks. Finer classes than its 256 bins (32 per power
//! of two), 64-bit offsets and alignment support.
const RangeAllocator = @This();
const std = @import("std");

pub const Range = struct { offset: u64, size: u64 };

/// What `alloc` returns and `release` takes.
pub const Allocation = struct {
    offset: u64,
    node: u32,
};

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
/// Node pool (2 per allocation worst case + the initial range), fixed at init.
nodes: []Node,
/// Unused node indices (a stack).
spare: []u32,
spare_len: usize,
heads: [fl_count][sl_count]u32 = @splat(@splat(none)),
fl_bitmap: u64 = 0,
sl_bitmap: [fl_count]u32 = @splat(0),
live: usize = 0,
/// Units in live allocations, and free ranges (fragmentation).
used: u64 = 0,
free_ranges: u32 = 0,

/// `max_allocations`: live allocations at most (bounds the node pool).
pub fn init(gpa: std.mem.Allocator, capacity: u64, max_allocations: u32) !RangeAllocator {
    std.debug.assert(capacity > 0);
    const n_nodes = 2 * @as(usize, max_allocations) + 1;
    const nodes = try gpa.alloc(Node, n_nodes);
    errdefer gpa.free(nodes);
    const spare = try gpa.alloc(u32, n_nodes);
    for (spare, 0..) |*x, i| x.* = @intCast(n_nodes - 1 - i);
    var self: RangeAllocator = .{ .capacity = capacity, .nodes = nodes, .spare = spare, .spare_len = n_nodes };
    const first = self.newNode(.{ .offset = 0, .size = capacity, .free = true }).?;
    self.insertFree(first);
    return self;
}

pub fn deinit(self: *RangeAllocator, gpa: std.mem.Allocator) void {
    gpa.free(self.nodes);
    gpa.free(self.spare);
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

fn newNode(self: *RangeAllocator, n: Node) ?u32 {
    if (self.spare_len == 0) return null;
    self.spare_len -= 1;
    const i = self.spare[self.spare_len];
    self.nodes[i] = n;
    return i;
}

fn freeNode(self: *RangeAllocator, i: u32) void {
    self.spare[self.spare_len] = i;
    self.spare_len += 1;
}

fn insertFree(self: *RangeAllocator, i: u32) void {
    const n = &self.nodes[i];
    const fl, const sl = mapping(n.size);
    n.free = true;
    self.free_ranges += 1;
    n.prev_free = none;
    n.next_free = self.heads[fl][sl];
    if (n.next_free != none) self.nodes[n.next_free].prev_free = i;
    self.heads[fl][sl] = i;
    self.fl_bitmap |= @as(u64, 1) << fl;
    self.sl_bitmap[fl] |= @as(u32, 1) << sl;
}

fn removeFree(self: *RangeAllocator, i: u32) void {
    const n = &self.nodes[i];
    const fl, const sl = mapping(n.size);
    if (n.prev_free != none) self.nodes[n.prev_free].next_free = n.next_free else self.heads[fl][sl] = n.next_free;
    if (n.next_free != none) self.nodes[n.next_free].prev_free = n.prev_free;
    if (self.heads[fl][sl] == none) {
        self.sl_bitmap[fl] &= ~(@as(u32, 1) << sl);
        if (self.sl_bitmap[fl] == 0) self.fl_bitmap &= ~(@as(u64, 1) << fl);
    }
    n.free = false;
    self.free_ranges -= 1;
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
fn split(self: *RangeAllocator, i: u32, at: u64) u32 {
    const old = self.nodes[i];
    const j = self.newNode(.{ .offset = old.offset + at, .size = old.size - at, .free = false, .prev_phys = i, .next_phys = old.next_phys }).?; // the pool holds 2 per allocation
    if (old.next_phys != none) self.nodes[old.next_phys].prev_phys = j;
    self.nodes[i].size = at;
    self.nodes[i].next_phys = j;
    return j;
}

/// `size` units aligned to `alignment` (power of two), or null if no free range fits
/// (or `max_allocations` are live). Never allocates.
pub fn alloc(self: *RangeAllocator, size: u64, alignment: u64) ?Allocation {
    std.debug.assert(size > 0 and std.math.isPowerOfTwo(alignment));
    if (self.spare_len < 2) return null;
    var i = self.findFree(size + alignment - 1) orelse return null;
    self.removeFree(i);
    // Leading padding back to the free lists.
    const n = self.nodes[i];
    const pad = std.mem.alignForward(u64, n.offset, alignment) - n.offset;
    if (pad > 0) {
        const j = self.split(i, pad);
        self.insertFree(i);
        i = j;
    }
    // Trailing remainder back too.
    if (self.nodes[i].size > size) {
        const k = self.split(i, size);
        self.insertFree(k);
    }
    self.nodes[i].free = false;
    self.live += 1;
    self.used += size;
    return .{ .offset = self.nodes[i].offset, .node = i };
}

/// Return an allocation, merging with free physical neighbours. Never allocates.
pub fn release(self: *RangeAllocator, a: Allocation) void {
    var i = a.node;
    std.debug.assert(!self.nodes[i].free and self.nodes[i].offset == a.offset); // live, ours
    self.live -= 1;
    self.used -= self.nodes[i].size;
    // Merge with the next range if free.
    const next = self.nodes[i].next_phys;
    if (next != none and self.nodes[next].free) {
        self.removeFree(next);
        self.absorbNext(i, next);
        self.freeNode(next);
    }
    // Merge into the previous range if free.
    const prev = self.nodes[i].prev_phys;
    if (prev != none and self.nodes[prev].free) {
        self.removeFree(prev);
        self.absorbNext(prev, i);
        self.freeNode(i);
        i = prev;
    }
    self.insertFree(i);
}

/// `a` takes over its physical successor `b`.
fn absorbNext(self: *RangeAllocator, a: u32, b: u32) void {
    const nb = self.nodes[b];
    self.nodes[a].size += nb.size;
    self.nodes[a].next_phys = nb.next_phys;
    if (nb.next_phys != none) self.nodes[nb.next_phys].prev_phys = a;
}

pub const Stats = struct {
    capacity: u64,
    used: u64,
    live: usize,
    free_ranges: u32,
    /// The largest single allocation that would succeed (alignment 1).
    largest_free: u64,
};

/// O(1) except the walk of the top size class's free list (short by construction).
pub fn stats(self: *const RangeAllocator) Stats {
    var largest: u64 = 0;
    if (self.fl_bitmap != 0) {
        const fl = 63 - @clz(self.fl_bitmap);
        const sl = 31 - @clz(self.sl_bitmap[fl]);
        var i = self.heads[fl][sl];
        while (i != none) : (i = self.nodes[i].next_free) largest = @max(largest, self.nodes[i].size);
    }
    return .{ .capacity = self.capacity, .used = self.used, .live = self.live, .free_ranges = self.free_ranges, .largest_free = largest };
}

/// Everything free again (all ranges released): one free range spanning it all.
pub fn empty(self: *const RangeAllocator) bool {
    return self.live == 0;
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
    var ra = try init(gpa, 1024, 16);
    defer ra.deinit(gpa);
    const a = ra.alloc(10, 16).?;
    const b = ra.alloc(100, 256).?;
    try std.testing.expect(b.offset % 256 == 0);
    try std.testing.expect(ra.alloc(2048, 1) == null);
    ra.release(b);
    ra.release(a);
    try std.testing.expect(ra.empty());
    const st = ra.stats();
    try std.testing.expectEqual(@as(u64, 0), st.used);
    try std.testing.expectEqual(@as(u32, 1), st.free_ranges);
    try std.testing.expectEqual(@as(u64, 1024), st.largest_free);
    try std.testing.expectEqual(@as(u64, 0), ra.alloc(1024, 1).?.offset); // one range again
}

test "randomized: no overlap, in bounds, aligned, fully coalesced at the end" {
    const gpa = std.testing.allocator;
    const cap: u64 = 1 << 16;
    var ra = try init(gpa, cap, 4096);
    defer ra.deinit(gpa);
    var model = try std.DynamicBitSet.initEmpty(gpa, cap); // units in use
    defer model.deinit();
    const Live = struct { a: Allocation, size: u64 };
    var live: std.ArrayList(Live) = .empty;
    defer live.deinit(gpa);
    var rng = std.Random.DefaultPrng.init(0x5eed);
    const r = rng.random();
    for (0..20000) |_| {
        if (live.items.len > 0 and r.boolean()) {
            const k = r.uintLessThan(usize, live.items.len);
            const x = live.swapRemove(k);
            ra.release(x.a);
            model.setRangeValue(.{ .start = x.a.offset, .end = x.a.offset + x.size }, false);
        } else {
            const size = 1 + r.uintLessThan(u64, 700);
            const alignment = @as(u64, 1) << r.uintLessThan(u6, 9);
            const a = ra.alloc(size, alignment) orelse continue;
            const off = a.offset;
            try std.testing.expect(off % alignment == 0 and off + size <= cap);
            for (off..off + size) |u| try std.testing.expect(!model.isSet(u)); // no overlap
            model.setRangeValue(.{ .start = off, .end = off + size }, true);
            try live.append(gpa, .{ .a = a, .size = size });
        }
        // Stats agree with the model.
        const st = ra.stats();
        try std.testing.expectEqual(@as(u64, model.count()), st.used);
        try std.testing.expectEqual(live.items.len, st.live);
    }
    for (live.items) |x| ra.release(x.a);
    try std.testing.expect(ra.empty());
    try std.testing.expectEqual(@as(u64, 0), ra.alloc(cap, 1).?.offset);
}
