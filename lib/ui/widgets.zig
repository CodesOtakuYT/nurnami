//! Building blocks on `Ui`'s primitives — each is a plain function that emits
//! elements and returns what the user did with it.
const std = @import("std");
const Ui = @import("Ui.zig");
const Modifier = Ui.Modifier;

fn withAlpha(c: [4]f32, a: f32) [4]f32 {
    return .{ c[0], c[1], c[2], c[3] * a };
}

pub const IconButtonOptions = struct {
    size: f32 = 40,
    icon_size: f32 = 22,
    tint: ?[4]f32 = null,
    enabled: bool = true,
};

/// A round, hover-highlighted icon button (the highlight fades in/out).
pub fn iconButton(u: *Ui, cp: u21, o: IconButtonOptions) Ui.Interaction {
    var m = Modifier.init().size(o.size, o.size).circle();
    if (o.enabled) m = m.clickable();
    const s = u.box(m, .{ .content_align = .{ .center, .center } });
    defer s.end();
    const t = u.animate(if (s.interaction.pressed) 1.6 else if (s.interaction.hovered) 1 else 0, 120);
    s.background(withAlpha(u.theme.colors.state, t));
    const tint = o.tint orelse u.theme.colors.on_surface;
    _ = u.icon(.{}, cp, o.icon_size, if (o.enabled) tint else withAlpha(tint, 0.38));
    return if (o.enabled) s.interaction else .{};
}

pub const TextButtonOptions = struct {
    color: ?[4]f32 = null,
    min_width: f32 = 0,
};

/// A pill-shaped text button.
pub fn textButton(u: *Ui, label: []const u8, o: TextButtonOptions) Ui.Interaction {
    const s = u.box(Modifier.init().height(40).widthIn(o.min_width, std.math.inf(f32)).padding(.xy(12, 0)).rounded(20).clickable(), .{ .content_align = .{ .center, .center } });
    defer s.end();
    const t = u.animate(if (s.interaction.hovered) 1 else 0, 120);
    s.background(withAlpha(u.theme.colors.state, t));
    _ = u.text(.{}, label, .{ .color = o.color });
    return s.interaction;
}

pub const SliderOptions = struct {
    /// Track thickness, grown while hovered/dragged.
    thickness: f32 = 4,
    hover_thickness: f32 = 6,
    thumb: f32 = 12,
    /// Always show the thumb (else only while hovered/dragged).
    always_thumb: bool = true,
    color: ?[4]f32 = null,
};

pub const SliderResult = struct {
    interaction: Ui.Interaction,
    /// The value under the pointer while dragging (0..1), else null.
    dragged: ?f32,
};

/// A horizontal slider showing `value` (0..1); give it a width (or weight). While
/// pressed it reports where the pointer is (`dragged`); the caller applies it.
pub fn slider(u: *Ui, m: Modifier, value: f32, o: SliderOptions) SliderResult {
    const s = u.box(m.height(@max(o.thumb, 20)).hoverable().withCursor(.pointer), .{});
    defer s.end();
    const active = s.interaction.hovered or s.interaction.pressed;
    const th = u.animate(if (active) o.hover_thickness else o.thickness, 120);
    const thumb = u.animate(if (active or o.always_thumb) o.thumb else 0, 120);
    const st = u.frameAllocator().create(SliderDraw) catch @panic("oom");
    st.* = .{ .value = std.math.clamp(value, 0, 1), .thickness = th, .thumb = thumb, .color = o.color orelse u.theme.colors.primary, .track = u.theme.colors.track, .hover = if (s.interaction.hovered and !s.interaction.pressed) s.interaction.fraction[0] else null, .hover_color = withAlpha(u.theme.colors.on_surface, 0.25) };
    _ = u.canvas(Modifier.init().fillMaxSize(), .{ .ctx = st, .draw = SliderDraw.draw });
    return .{ .interaction = s.interaction, .dragged = if (s.interaction.pressed) s.interaction.fraction[0] else null };
}

const SliderDraw = struct {
    value: f32,
    thickness: f32,
    thumb: f32,
    color: [4]f32,
    track: [4]f32,
    hover: ?f32,
    hover_color: [4]f32,

    fn draw(ctx: *const anyopaque, p: Ui.Painter, r: Ui.Rect) void {
        const d: *const SliderDraw = @ptrCast(@alignCast(ctx));
        const y = r.y + (r.h - d.thickness) / 2;
        p.rect(.{ .x = r.x, .y = y, .w = r.w, .h = d.thickness }, d.track, d.thickness / 2);
        if (d.hover) |h| p.rect(.{ .x = r.x, .y = y, .w = r.w * h, .h = d.thickness }, d.hover_color, d.thickness / 2);
        p.rect(.{ .x = r.x, .y = y, .w = r.w * d.value, .h = d.thickness }, d.color, d.thickness / 2);
        if (d.thumb > 0.5) p.rect(.{ .x = r.x + r.w * d.value - d.thumb / 2, .y = r.y + (r.h - d.thumb) / 2, .w = d.thumb, .h = d.thumb }, d.color, d.thumb / 2);
    }
};

/// A rounded panel in the theme's surface color.
pub fn surface(u: *Ui, m: Modifier) Ui.Scope {
    return u.column(m.background(u.theme.colors.surface).rounded(u.theme.corner), .{});
}

pub const MenuItem = struct { label: []const u8, selected: bool = false };

/// A titled list of choices (checked = selected); returns the index clicked.
pub fn menu(u: *Ui, m: Modifier, title: []const u8, items: []const MenuItem, check_icon: u21) ?usize {
    const s = surface(u, m.padding(.xy(6, 8)));
    defer s.end();
    _ = u.text(Modifier.init().padding(.xy(10, 4)), title, .{ .color = u.theme.colors.on_surface_dim, .face = .label });
    var picked: ?usize = null;
    for (items, 0..) |it, i| {
        u.key(i + 1);
        const r = u.row(Modifier.init().fillMaxWidth().height(34).padding(.xy(6, 0)).rounded(8).clickable(), .{ .spacing = 6 });
        defer r.end();
        const t = u.animate(if (r.interaction.hovered) 1 else 0, 100);
        r.background(withAlpha(u.theme.colors.state, t));
        if (r.interaction.clicked) picked = i;
        const box = u.box(Modifier.init().size(22, 22), .{ .content_align = .{ .center, .center } });
        if (it.selected) _ = u.icon(.{}, check_icon, 18, u.theme.colors.primary);
        box.end();
        _ = u.text(.{}, it.label, .{ .color = if (it.selected) u.theme.colors.on_surface else u.theme.colors.on_surface_dim });
    }
    return picked;
}

test "iconButton click through a frame script" {
    const testing = std.testing;
    var u = Ui.init(testing.allocator, Ui.Theme.dark(@import("test_fonts").inter_regular, @import("test_fonts").inter_regular));
    defer u.deinit();
    var clicked = false;
    const script = [_][]const Ui.Input{ &.{}, &.{.{ .motion = .{ 20, 20 } }}, &.{ .{ .button = .{ .pressed = true } }, .{ .button = .{ .pressed = false } } } };
    for (script) |ev| {
        for (ev) |e| u.feed(e);
        u.begin(.{ 200, 100 }, 1, 0);
        if (iconButton(&u, 'x', .{}).clicked) clicked = true;
        u.end();
    }
    try testing.expect(clicked);
}

test "slider reports the dragged fraction" {
    const testing = std.testing;
    var u = Ui.init(testing.allocator, Ui.Theme.dark(@import("test_fonts").inter_regular, @import("test_fonts").inter_regular));
    defer u.deinit();
    var got: ?f32 = null;
    const script = [_][]const Ui.Input{ &.{}, &.{ .{ .motion = .{ 25, 10 } }, .{ .button = .{ .pressed = true } } }, &.{.{ .motion = .{ 50, 10 } }} };
    for (script) |ev| {
        for (ev) |e| u.feed(e);
        u.begin(.{ 200, 100 }, 1, 0);
        got = slider(&u, Modifier.init().width(100), 0.5, .{}).dragged;
        u.end();
    }
    try testing.expectEqual(@as(?f32, 0.5), got);
}

/// A horizontal fill bar (progress, usage): `frac` of it in `color` over `track`.
pub fn meter(u: *Ui, m: Modifier, frac: f32, color: [4]f32, track: [4]f32) void {
    const d = u.frameAllocator().create(MeterDraw) catch @panic("oom");
    d.* = .{ .frac = std.math.clamp(frac, 0, 1), .color = color, .track = track };
    _ = u.canvas(m, .{ .ctx = d, .draw = MeterDraw.draw });
}

const MeterDraw = struct {
    frac: f32,
    color: [4]f32,
    track: [4]f32,
    fn draw(ctx: *const anyopaque, p: Ui.Painter, r: Ui.Rect) void {
        const d: *const MeterDraw = @ptrCast(@alignCast(ctx));
        p.rect(r, d.track, 2);
        p.rect(.{ .x = r.x, .y = r.y, .w = r.w * d.frac, .h = r.h }, d.color, 2);
    }
};

/// A small colored label (states, tags). Clickable: returns the interaction.
pub fn chip(u: *Ui, label: []const u8, bg: [4]f32, fg: [4]f32, m: Modifier) Ui.Interaction {
    const s = u.box(m.height(22).padding(.xy(8, 0)).background(bg).rounded(5), .{ .content_align = .{ .start, .center } });
    defer s.end();
    _ = u.text(.{}, label, .{ .color = fg, .face = .label });
    return s.interaction;
}
