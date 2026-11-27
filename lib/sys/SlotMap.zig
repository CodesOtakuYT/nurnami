//! Generational slot map: values addressed by typed ids {index, generation}. A
//! removed slot's generation is bumped, so a stale id is detected (panics), never
//! silently aliases a new value. Storage is chunked: pointers from `get` stay valid
//! until that value is removed (inserts never move values). Free slots are reused
//! LIFO. Pure data structure; callers lock if shared.
const std = @import("std");

pub fn SlotMap(comptime T: type) type {
    return struct {
        const Self = @This();
        const chunk_log2 = 8;
        const chunk_len = 1 << chunk_log2;
        const none = std.math.maxInt(u32);

        /// A typed id: 32-bit index, 32-bit generation (odd = occupied).
        pub const Id = enum(u64) {
            _,
            pub fn index(id: Id) u32 {
                return @truncate(@backingInt(id));
            }
            pub fn generation(id: Id) u32 {
                return @intCast(@backingInt(id) >> 32);
            }
            fn make(i: u32, g: u32) Id {
                return @fromBackingInt(@intCast((@as(u64, g) << 32) | i));
            }
            pub fn format(id: Id, w: *std.Io.Writer) std.Io.Writer.Error!void {
                try w.print("{d}v{d}", .{ id.index(), id.generation() });
            }
        };

        const Slot = struct {
            value: T = undefined,
            /// Odd while occupied; bumped on insert and remove.
            generation: u32 = 0,
            next_free: u32 = none,
        };

        chunks: std.ArrayList(*[chunk_len]Slot) = .empty,
        len: u32 = 0,
        free_head: u32 = none,
        live: u32 = 0,

        pub fn deinit(self: *Self, gpa: std.mem.Allocator) void {
            for (self.chunks.items) |c| gpa.destroy(c);
            self.chunks.deinit(gpa);
        }

        fn slot(self: *const Self, i: u32) *Slot {
            return &self.chunks.items[i >> chunk_log2][i & (chunk_len - 1)];
        }

        pub fn insert(self: *Self, gpa: std.mem.Allocator, value: T) !Id {
            const i = if (self.free_head != none) blk: {
                const i = self.free_head;
                self.free_head = self.slot(i).next_free;
                break :blk i;
            } else blk: {
                if (self.len == self.chunks.items.len * chunk_len) {
                    const c = try gpa.create([chunk_len]Slot);
                    c.* = @splat(.{});
                    self.chunks.append(gpa, c) catch |e| {
                        gpa.destroy(c);
                        return e;
                    };
                }
                self.len += 1;
                break :blk self.len - 1;
            };
            const s = self.slot(i);
            s.generation +%= 1;
            s.value = value;
            self.live += 1;
            return Id.make(i, s.generation);
        }

        /// The value; panics on a stale or foreign id.
        pub fn get(self: *const Self, id: Id) *T {
            return &self.check(id).value;
        }

        /// The value if `id` is live, null if it was removed.
        pub fn tryGet(self: *const Self, id: Id) ?*T {
            if (id.index() >= self.len) return null;
            const s = self.slot(id.index());
            return if (s.generation == id.generation()) &s.value else null;
        }

        fn check(self: *const Self, id: Id) *Slot {
            if (id.index() >= self.len) std.debug.panic("SlotMap({s}): id {f} out of range", .{ @typeName(T), id });
            const s = self.slot(id.index());
            if (s.generation != id.generation()) std.debug.panic("SlotMap({s}): stale id {f} (slot is at v{d})", .{ @typeName(T), id, s.generation });
            return s;
        }

        /// Remove and return the value; the id (and copies of it) go stale.
        pub fn remove(self: *Self, id: Id) T {
            const s = self.check(id);
            const v = s.value;
            s.value = undefined;
            s.generation +%= 1;
            s.next_free = self.free_head;
            self.free_head = id.index();
            self.live -= 1;
            return v;
        }

        pub fn count(self: *const Self) u32 {
            return self.live;
        }

        pub const Iterator = struct {
            map: *const Self,
            i: u32 = 0,
            pub fn next(it: *Iterator) ?struct { id: Id, value: *T } {
                while (it.i < it.map.len) {
                    const i = it.i;
                    it.i += 1;
                    const s = it.map.slot(i);
                    if (s.generation & 1 == 1) return .{ .id = Id.make(i, s.generation), .value = &s.value };
                }
                return null;
            }
        };

        /// Live values in index order.
        pub fn iterator(self: *const Self) Iterator {
            return .{ .map = self };
        }
    };
}

test "ids are generational: reuse bumps, stale ids detected" {
    const gpa = std.testing.allocator;
    var m: SlotMap(u32) = .{};
    defer m.deinit(gpa);
    const a = try m.insert(gpa, 1);
    const b = try m.insert(gpa, 2);
    try std.testing.expectEqual(@as(u32, 2), m.get(b).*);
    _ = m.remove(a);
    try std.testing.expect(m.tryGet(a) == null);
    const c = try m.insert(gpa, 3); // reuses a's slot, new generation
    try std.testing.expectEqual(a.index(), c.index());
    try std.testing.expect(c != a);
    try std.testing.expect(m.tryGet(a) == null);
    try std.testing.expectEqual(@as(u32, 3), m.get(c).*);
    try std.testing.expectEqual(@as(u32, 2), m.count());
}

test "pointers stay valid across growth; iteration sees live values" {
    const gpa = std.testing.allocator;
    var m: SlotMap(u64) = .{};
    defer m.deinit(gpa);
    const first = try m.insert(gpa, 42);
    const p = m.get(first);
    var ids: std.ArrayList(SlotMap(u64).Id) = .empty;
    defer ids.deinit(gpa);
    for (0..2000) |i| try ids.append(gpa, try m.insert(gpa, i));
    try std.testing.expectEqual(@as(u64, 42), p.*); // not moved
    for (ids.items, 0..) |id, i| if (i % 2 == 0) {
        _ = m.remove(id);
    };
    var n: usize = 0;
    var it = m.iterator();
    while (it.next()) |e| {
        try std.testing.expect(e.value.* == 42 or e.value.* % 2 == 1);
        n += 1;
    }
    try std.testing.expectEqual(@as(usize, 1001), n);
}
