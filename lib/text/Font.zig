//! A font face at one pixel size: FreeType for rasterization, HarfBuzz for shaping.
//! Faces are loaded from bytes (the caller owns where fonts come from).
const Font = @This();
const std = @import("std");
const c = @import("c");

/// Owns FreeType and hands out font ids (atlas cache keys). One per text user
/// (thread); no process globals.
pub const Library = struct {
    ft: c.FT_Library,
    next_id: u32 = 0,

    pub fn init() Library {
        var ft: c.FT_Library = undefined;
        check(c.FT_Init_FreeType(&ft));
        // libunibreak's tables; idempotent, done once per library owner.
        c.init_linebreak();
        return .{ .ft = ft };
    }

    pub fn deinit(self: Library) void {
        _ = c.FT_Done_FreeType(self.ft);
    }
};

face: c.FT_Face,
hb: *c.hb_font_t,
/// Pixel size (em height).
size: u32,
/// Unique per Font instance; part of the atlas cache key.
id: u32,

/// `bytes` must outlive the font.
pub fn init(lib: *Library, bytes: []const u8, size: u32) Font {
    var face: c.FT_Face = undefined;
    check(c.FT_New_Memory_Face(lib.ft, bytes.ptr, @intCast(bytes.len), 0, &face));
    check(c.FT_Set_Pixel_Sizes(face, 0, size));
    lib.next_id += 1;
    return .{ .face = face, .hb = c.hb_ft_font_create_referenced(face).?, .size = size, .id = lib.next_id };
}

pub fn deinit(self: *Font) void {
    c.hb_font_destroy(self.hb);
    _ = c.FT_Done_Face(self.face);
}

/// Ascender / line height in pixels.
pub fn ascent(self: *const Font) f32 {
    return @as(f32, @floatFromInt(self.face.*.size.*.metrics.ascender)) / 64.0;
}

pub fn lineHeight(self: *const Font) f32 {
    return @as(f32, @floatFromInt(self.face.*.size.*.metrics.height)) / 64.0;
}

pub const Glyph = struct {
    id: u32,
    /// Pen offset of this glyph from the run origin, in pixels (baseline at y = 0, y down).
    x: f32,
    y: f32,
    cluster: u32,
};

pub const Run = struct {
    glyphs: []Glyph,
    advance: f32,

    pub fn deinit(self: Run, gpa: std.mem.Allocator) void {
        gpa.free(self.glyphs);
    }
};

pub const Direction = enum { auto, ltr, rtl };

/// Shape one UTF-8 run of a single script and direction. Glyphs come out in visual
/// (left-to-right on screen) order, as HarfBuzz emits them.
pub fn shape(self: *const Font, gpa: std.mem.Allocator, text: []const u8) !Run {
    return self.shapeDir(gpa, text, .auto);
}

pub fn shapeDir(self: *const Font, gpa: std.mem.Allocator, text: []const u8, dir: Direction) !Run {
    const buf = c.hb_buffer_create().?;
    defer c.hb_buffer_destroy(buf);
    c.hb_buffer_add_utf8(buf, text.ptr, @intCast(text.len), 0, @intCast(text.len));
    switch (dir) {
        .auto => {},
        .ltr => c.hb_buffer_set_direction(buf, c.HB_DIRECTION_LTR),
        .rtl => c.hb_buffer_set_direction(buf, c.HB_DIRECTION_RTL),
    }
    c.hb_buffer_guess_segment_properties(buf);
    c.hb_shape(self.hb, buf, null, 0);
    var n: c_uint = 0;
    const infos = c.hb_buffer_get_glyph_infos(buf, &n);
    const pos = c.hb_buffer_get_glyph_positions(buf, &n);
    const glyphs = try gpa.alloc(Glyph, n);
    var pen_x: f32 = 0;
    var pen_y: f32 = 0;
    for (glyphs, 0..) |*g, i| {
        g.* = .{
            .id = infos[i].codepoint,
            .x = pen_x + @as(f32, @floatFromInt(pos[i].x_offset)) / 64.0,
            .y = pen_y - @as(f32, @floatFromInt(pos[i].y_offset)) / 64.0,
            .cluster = infos[i].cluster,
        };
        pen_x += @as(f32, @floatFromInt(pos[i].x_advance)) / 64.0;
        pen_y -= @as(f32, @floatFromInt(pos[i].y_advance)) / 64.0;
    }
    return .{ .glyphs = glyphs, .advance = pen_x };
}

fn check(err: c.FT_Error) void {
    if (err != 0) std.debug.panic("freetype error {d}", .{err});
}
