//! Colors, type and font faces for a UI (Compose's MaterialTheme, reduced to what
//! the widgets read). Colors are sRGB, straight alpha.
const Theme = @This();

pub const Face = enum { body, title, label, icon };

pub const Colors = struct {
    primary: [4]f32,
    on_primary: [4]f32,
    surface: [4]f32,
    on_surface: [4]f32,
    on_surface_dim: [4]f32,
    /// Overlay tint for hovered/pressed states.
    state: [4]f32,
    track: [4]f32,
    scrim: [4]f32,
};

colors: Colors,
/// Font data per face (TTF/OTF bytes; `icon` maps codepoints to glyphs).
text_font: []const u8,
icon_font: []const u8,
sizes: struct { body: f32 = 15, title: f32 = 22, label: f32 = 13 } = .{},
/// Corner radius of surfaces (menus, toasts).
corner: f32 = 12,

pub fn dark(text_font: []const u8, icon_font: []const u8) Theme {
    return .{
        .colors = .{
            .primary = .{ 0.98, 0.56, 0.12, 1 },
            .on_primary = .{ 0.08, 0.05, 0.02, 1 },
            .surface = .{ 0.075, 0.08, 0.09, 0.94 },
            .on_surface = .{ 1, 1, 1, 1 },
            .on_surface_dim = .{ 0.72, 0.72, 0.76, 1 },
            .state = .{ 1, 1, 1, 0.12 },
            .track = .{ 1, 1, 1, 0.28 },
            .scrim = .{ 0, 0, 0, 0.6 },
        },
        .text_font = text_font,
        .icon_font = icon_font,
    };
}

pub fn faceBytes(t: *const Theme, f: Face) []const u8 {
    return if (f == .icon) t.icon_font else t.text_font;
}

pub fn typeSize(t: *const Theme, f: Face) f32 {
    return switch (f) {
        .body => t.sizes.body,
        .title => t.sizes.title,
        .label => t.sizes.label,
        .icon => 20,
    };
}
