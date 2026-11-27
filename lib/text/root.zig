//! L2 — text: FreeType rasterization into a GPU atlas, HarfBuzz shaping, layout;
//! drawn as coverage quads into a gpu.Quads (`draw`), or traced as outlines
//! (`Outline`: vectors, for drawing at any scale).
pub const c = @import("c");
pub const Font = @import("Font.zig");
pub const Atlas = @import("Atlas.zig");
pub const draw = @import("draw.zig");
pub const Layout = @import("Layout.zig");
pub const Outline = @import("Outline.zig");

test {
    @import("std").testing.refAllDecls(@This());
}

test "shape a run with kerning and ligature-capable font" {
    const std = @import("std");
    const fonts = @import("test_fonts");
    var lib = Font.Library.init();
    defer lib.deinit();
    var f = Font.init(&lib, fonts.inter_regular, 32);
    defer f.deinit();
    const r = try f.shape(std.testing.allocator, "AVA office");
    defer r.deinit(std.testing.allocator);
    try std.testing.expect(r.glyphs.len >= 8 and r.glyphs.len <= 10);
    try std.testing.expect(r.advance > 100 and r.advance < 300);
    try std.testing.expect(f.lineHeight() > 32);
}
