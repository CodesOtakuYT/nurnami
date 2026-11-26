//! Single-channel (R8 coverage) glyph atlas: one glyph cache, a texture per device.
//!
//! The cache (glyph → rect, shelf packing, the coverage pixels) is CPU-side and
//! shared by every renderer on every GPU, so a glyph is rasterized by FreeType once.
//! Each device that draws text gets its own R8 image (`texture(ctx, heap)`), brought
//! up to date with host image copy right before use: only rects added since that
//! device last synced are written — no staging buffer, no command buffer.
//! Never evicts (grow later).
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

gpa: std.mem.Allocator,
map: std.AutoHashMapUnmanaged(Key, Entry) = .empty,
shelf_x: u32 = 1,
shelf_y: u32 = 1,
shelf_h: u32 = 0,
/// Coverage of the whole atlas (size × size), the source for every device texture.
pixels: []u8,
/// Rects in insertion order; a texture has synced the first `synced` of them.
rects: std.ArrayList(Entry) = .empty,
textures: std.ArrayList(Texture) = .empty,

/// One device's copy of the atlas.
pub const Texture = struct {
    ctx: *const gpu.Context,
    heap: *gpu.Heap,
    image_id: gpu.ImageId,
    image: *gpu.Image,
    index: gpu.Heap.Index,
    synced: usize = 0,
};

pub fn init(gpa: std.mem.Allocator) !Atlas {
    const pixels = try gpa.alloc(u8, size * size);
    @memset(pixels, 0);
    return .{ .gpa = gpa, .pixels = pixels };
}

pub fn deinit(self: *Atlas) void {
    for (self.textures.items) |*t| {
        t.heap.release(self.gpa, t.index);
        t.ctx.resources.destroy(t.ctx, .image, t.image_id);
    }
    self.textures.deinit(self.gpa);
    self.rects.deinit(self.gpa);
    self.map.deinit(self.gpa);
    self.gpa.free(self.pixels);
}

/// This device's texture, with every glyph cached so far uploaded.
pub fn texture(self: *Atlas, ctx: *const gpu.Context, heap: *gpu.Heap) !*Texture {
    const t = for (self.textures.items) |*t| {
        if (t.ctx == ctx) break t;
    } else blk: {
        const id = try ctx.resources.createImage(ctx, "text: glyph atlas", .{ .format = .r8_unorm, .extent = .{ .width = size, .height = size }, .usage = .{ .sampled = true } });
        errdefer ctx.resources.destroy(ctx, .image, id);
        const image = ctx.resources.get(.image, id);
        try self.textures.append(self.gpa, .{ .ctx = ctx, .heap = heap, .image_id = id, .image = image, .index = try heap.image(ctx, .sampled, image.handle, .r8_unorm) });
        const t = &self.textures.items[self.textures.items.len - 1];
        try t.image.upload(ctx, self.pixels); // everything so far in one copy
        t.synced = self.rects.items.len;
        break :blk t;
    };
    if (t.synced < self.rects.items.len) {
        var tight: std.ArrayList(u8) = .empty;
        defer tight.deinit(self.gpa);
        for (self.rects.items[t.synced..]) |e| {
            try tight.resize(self.gpa, @as(usize, e.w) * e.h);
            for (0..e.h) |row| @memcpy(tight.items[row * e.w ..][0..e.w], self.pixels[(@as(usize, e.y) + row) * size + e.x ..][0..e.w]);
            try t.image.uploadRect(ctx, e.x, e.y, e.w, e.h, tight.items);
        }
        t.synced = self.rects.items.len;
    }
    return t;
}

/// The glyph's rect, rasterizing it into the cache on first use (CPU only; devices
/// pick it up on their next `texture`).
pub fn get(self: *Atlas, font: *const Font, glyph: u32) !Entry {
    const gpa = self.gpa;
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

        // FreeType rows may be padded (pitch).
        const pitch: usize = @intCast(bm.pitch);
        for (0..e.h) |row| @memcpy(self.pixels[(@as(usize, e.y) + row) * size + e.x ..][0..e.w], bm.buffer[row * pitch ..][0..e.w]);
        try self.rects.append(gpa, e);
    }
    try self.map.put(gpa, key, e);
    return e;
}
