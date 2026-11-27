//! Colors, type and font faces for a UI (Compose's MaterialTheme, reduced to what
//! the widgets read). Colors are sRGB, straight alpha.
const Theme = @This();

pub const Face = enum { body, title, label };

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
    /// A selected row's faint highlight.
    selection: [4]f32,
    /// Thin lines between groups (toolbars, menus).
    divider: [4]f32,
    /// A card's faint background inside a surface; an off chip.
    raised: [4]f32,
    /// The window's own chrome (title bar, tab strips), and its glyphs.
    chrome: [4]f32,
    on_chrome: [4]f32,
    /// Recording, destructive.
    danger: [4]f32,
};

colors: Colors,
/// Font data (TTF/OTF bytes). Icons are SVGs (Ui.icon), not a font.
text_font: []const u8,
sizes: struct { body: f32 = 15, title: f32 = 22, label: f32 = 13 } = .{},
/// Corner radius of surfaces (menus, toasts).
corner: f32 = 12,

pub fn dark(text_font: []const u8) Theme {
    return .{
        .colors = .{
            .primary = .{ 0.98, 0.56, 0.12, 1 },
            .on_primary = .{ 0.08, 0.05, 0.02, 1 },
            .surface = .{ 0.035, 0.037, 0.042, 0.97 },
            .on_surface = .{ 1, 1, 1, 1 },
            .on_surface_dim = .{ 0.72, 0.72, 0.76, 1 },
            .state = .{ 1, 1, 1, 0.12 },
            .track = .{ 1, 1, 1, 0.28 },
            .scrim = .{ 0, 0, 0, 0.6 },
            .selection = .{ 1, 1, 1, 0.03 },
            .divider = .{ 1, 1, 1, 0.05 },
            .raised = .{ 1, 1, 1, 0.007 },
            .chrome = .{ 0.035, 0.035, 0.045, 1 },
            .on_chrome = .{ 0.85, 0.85, 0.88, 1 },
            .danger = .{ 0.95, 0.2, 0.2, 1 },
        },
        .text_font = text_font,
    };
}

pub fn faceBytes(t: *const Theme, f: Face) []const u8 {
    _ = f;
    return t.text_font;
}

pub fn typeSize(t: *const Theme, f: Face) f32 {
    return switch (f) {
        .body => t.sizes.body,
        .title => t.sizes.title,
        .label => t.sizes.label,
    };
}
