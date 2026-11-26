//! Single-channel (R8 coverage) glyph atlas on the GPU. Glyphs are rasterized by
//! FreeType on first use and written straight into the image with host image copy:
//! no staging buffer, no command buffer. Shelf packing; never evicts (grow later).
const Atlas = @This();
const std = @import("std");
const gpu = @import("gpu");
const c = @import("c");
const Font = @import("Font.zig");

pub const size = 2048;

pub const Entry = struct {
    /// Texel rect in the atlas (w = 0 for blank glyphs like space).
    x: u16,
    y: u16,
    w: u16,
    h: u16,
    /// Bitmap offset from the pen position (y down).
    left: i16,
    top: i16,
};

const Key = struct { font: u32, glyph: u32 };

image: gpu.Image,
index: gpu.Heap.Index,
map: std.AutoHashMapUnmanaged(Key, Entry) = .empty,
shelf_x: u32 = 1,
shelf_y: u32 = 1,
shelf_h: u32 = 0,

pub fn init(ctx: *const gpu.Context, heap: *gpu.Heap) !Atlas {
    const image = try gpu.Image.init(ctx, .{ .format = .r8_unorm, .extent = .{ .width = size, .height = size }, .usage = .{ .sampled = true } });
    // Host image copy writes only glyph rects; clear the rest once.
    const zeros = try std.heap.page_allocator.alloc(u8, size * size);
    defer std.heap.page_allocator.free(zeros);
    @memset(zeros, 0);
    try image.upload(ctx, zeros);
    return .{ .image = image, .index = try heap.image(ctx, .sampled, image.handle, .r8_unorm) };
}

pub fn deinit(self: *Atlas, ctx: *const gpu.Context, gpa: std.mem.Allocator, heap: *gpu.Heap) void {
    heap.release(gpa, self.index);
    self.map.deinit(gpa);
    self.image.deinit(ctx);
}

pub fn get(self: *Atlas, ctx: *const gpu.Context, gpa: std.mem.Allocator, font: *const Font, glyph: u32) !Entry {
    const key: Key = .{ .font = font.id, .glyph = glyph };
    if (self.map.get(key)) |e| return e;

    if (c.FT_Load_Glyph(font.face, glyph, c.FT_LOAD_RENDER) != 0) std.debug.panic("text: FT_Load_Glyph {d}", .{glyph});
    const slot = font.face.*.glyph;
    const bm = slot.*.bitmap;
    var e: Entry = .{ .x = 0, .y = 0, .w = @intCast(bm.width), .h = @intCast(bm.rows), .left = @intCast(slot.*.bitmap_left), .top = @intCast(slot.*.bitmap_top) };
    if (e.w > 0 and e.h > 0) {
        // 1px gutter so bilinear sampling never bleeds between glyphs.
        if (self.shelf_x + e.w + 1 > size) {
            self.shelf_x = 1;
            self.shelf_y += self.shelf_h + 1;
            self.shelf_h = 0;
        }
        if (self.shelf_y + e.h + 1 > size) std.debug.panic("text: glyph atlas full", .{});
        e.x = @intCast(self.shelf_x);
        e.y = @intCast(self.shelf_y);
        self.shelf_x += e.w + 1;
        self.shelf_h = @max(self.shelf_h, e.h);

        // FreeType rows may be padded (pitch); pack them tightly for the copy.
        const tight = try gpa.alloc(u8, @as(usize, e.w) * e.h);
        defer gpa.free(tight);
        const pitch: usize = @intCast(bm.pitch);
        for (0..e.h) |row| @memcpy(tight[row * e.w ..][0..e.w], bm.buffer[row * pitch ..][0..e.w]);
        try self.image.uploadRect(ctx, e.x, e.y, e.w, e.h, tight);
    }
    try self.map.put(gpa, key, e);
    return e;
}
