//! Building blocks on `Ui`'s primitives — each is a plain function that emits
//! elements and returns what the user did with it.
const std = @import("std");
const Ui = @import("Ui.zig");
const Modifier = Ui.Modifier;
const geom = @import("geom");

fn withAlpha(c: [4]f32, a: f32) [4]f32 {
    return .{ c[0], c[1], c[2], c[3] * a };
}

pub const IconButtonOptions = struct {
    size: f32 = 40,
    icon_size: f32 = 22,
    tint: ?[4]f32 = null,
    enabled: bool = true,
    /// Shown after hovering a moment (and while focused).
    tooltip: ?[]const u8 = null,
};

/// A round, hover-highlighted icon button (the highlight fades in/out).
pub fn iconButton(u: *Ui, icon: Ui.Icon, o: IconButtonOptions) Ui.Interaction {
    var m = Modifier.init().size(o.size, o.size).circle();
    if (o.enabled) m = m.clickable();
    const s = u.box(m, .{ .content_align = .{ .center, .center } });
    defer s.end();
    const t = u.animate(if (s.interaction.pressed) 1.6 else if (s.interaction.hovered) 1 else 0, 120);
    s.background(withAlpha(u.theme.colors.state, t));
    const tint = o.tint orelse u.theme.colors.on_surface;
    _ = u.icon(.{}, icon, o.icon_size, if (o.enabled) tint else withAlpha(tint, 0.38));
    if (o.tooltip) |tip| tooltip(u, s.interaction, tip, 600);
    return if (o.enabled) s.interaction else .{};
}

pub const TextButtonOptions = struct {
    color: ?[4]f32 = null,
    /// Shown before the label, in the label's color.
    icon: ?Ui.Icon = null,
    tooltip: ?[]const u8 = null,
    min_width: f32 = 0,
};

/// A pill-shaped text button.
pub fn textButton(u: *Ui, label: []const u8, o: TextButtonOptions) Ui.Interaction {
    const s = u.row(Modifier.init().height(40).widthIn(o.min_width, std.math.inf(f32)).padding(.xy(12, 0)).rounded(20).clickable(), .{ .spacing = 6, .arrangement = .center });
    defer s.end();
    const t = u.animate(if (s.interaction.hovered) 1 else 0, 120);
    s.background(withAlpha(u.theme.colors.state, t));
    if (o.icon) |ic| _ = u.icon(.{}, ic, 18, o.color);
    _ = u.text(.{}, label, .{ .color = o.color });
    if (o.tooltip) |tip| tooltip(u, s.interaction, tip, 600);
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

/// A section: a raised rounded panel headed by an icon and a title (and optional
/// trailing text, e.g. a summary). Returns the open body column — `end` it.
pub fn card(u: *Ui, m: Modifier, icon: Ui.Icon, title: []const u8, trailing: ?[]const u8) Ui.Scope {
    const c = u.column(m.background(withAlpha(u.theme.colors.on_surface, 0.045)).rounded(8).padding(.all(10)), .{ .spacing = 8 });
    const h = u.row(Modifier.init().fillMaxWidth(), .{ .spacing = 8 });
    _ = u.icon(.{}, icon, 16, u.theme.colors.primary);
    _ = u.text(Modifier.init().weighted(1), title, .{ .face = .label, .color = u.theme.colors.on_surface });
    if (trailing) |t| _ = u.text(.{}, t, .{ .face = .label, .color = u.theme.colors.on_surface_dim });
    h.end();
    return c;
}

pub const Tab = struct { icon: Ui.Icon, label: []const u8 };

/// A row of icon + label tabs; the selected one is highlighted (animated).
/// Returns the index clicked this frame.
pub fn tabBar(u: *Ui, m: Modifier, tabs: []const Tab, selected: usize) ?usize {
    const r = u.row(m.background(withAlpha(u.theme.colors.on_surface, 0.05)).rounded(8).padding(.all(3)), .{ .spacing = 2 });
    defer r.end();
    var clicked: ?usize = null;
    for (tabs, 0..) |t, i| {
        u.key(i + 1);
        const on = i == selected;
        const b = u.row(Modifier.init().height(30).padding(.xy(10, 0)).rounded(6).clickable(), .{ .spacing = 6 });
        const k = u.animate(if (on) 1 else 0, 140);
        const hv = u.animate(if (b.interaction.hovered and !on) 1 else 0, 120);
        b.background(geom.lerpN(4, withAlpha(u.theme.colors.state, hv * 0.8), u.theme.colors.primary, k));
        const fg = geom.lerpN(4, u.theme.colors.on_surface_dim, u.theme.colors.on_primary, k);
        _ = u.icon(.{}, t.icon, 16, fg);
        _ = u.text(.{}, t.label, .{ .face = .label, .color = fg });
        if (b.interaction.clicked) clicked = i;
        b.end();
    }
    return clicked;
}

/// A summary number: icon, big value, caption under it.
pub fn statTile(u: *Ui, m: Modifier, icon: Ui.Icon, value: []const u8, caption: []const u8, accent: [4]f32) void {
    const c = u.row(m.background(withAlpha(u.theme.colors.on_surface, 0.045)).rounded(8).padding(.xy(10, 8)), .{ .spacing = 10 });
    defer c.end();
    const ib = u.box(Modifier.init().size(30, 30).rounded(8).background(withAlpha(accent, 0.18)), .{ .content_align = .{ .center, .center } });
    _ = u.icon(.{}, icon, 16, accent);
    ib.end();
    const col = u.column(.{}, .{ .spacing = 0 });
    defer col.end();
    _ = u.text(.{}, value, .{ .color = u.theme.colors.on_surface });
    _ = u.text(.{}, caption, .{ .face = .label, .color = u.theme.colors.on_surface_dim });
}

/// A chip with an icon (states, tags).
pub fn iconChip(u: *Ui, m: Modifier, icon: Ui.Icon, label: []const u8, bg: [4]f32, fg: [4]f32) Ui.Interaction {
    const s = u.row(m.height(24).padding(.xy(8, 0)).background(bg).rounded(6), .{ .spacing = 6 });
    defer s.end();
    _ = u.icon(.{}, icon, 14, fg);
    _ = u.text(.{}, label, .{ .color = fg, .face = .label });
    return s.interaction;
}

/// One ink sample: element-local position as a fraction of its size (0…1 inside),
/// pressure 0…1 (1 for a mouse).
pub const InkPoint = struct { at: [2]f32, pressure: f32 };

pub const InkResult = struct {
    /// A stroke started this frame (pen touched / button pressed on the element).
    began: bool = false,
    /// This frame's new samples of the stroke in progress, in order.
    points: []const InkPoint = &.{},
    /// The stroke ended this frame (after `points`).
    ended: bool = false,
    /// The stroke is drawn with the pen's eraser end.
    eraser: bool = false,
    /// The element's laid-out rect (logical), for drawing the stroke in progress.
    rect: Ui.Rect = .{},
    hovered: bool = false,
};

/// A surface to draw on with a pen (pressure from the tablet, every sample of the
/// frame) or the mouse (one sample per frame at pressure 1). Owns no strokes: the
/// caller accumulates `points` between `began` and `ended`.
pub fn ink(u: *Ui, m: Modifier) InkResult {
    const s = u.box(m.clickable().withCursor(.crosshair), .{});
    defer s.end();
    const it = s.interaction;
    var r: InkResult = .{ .began = it.began, .ended = it.released, .rect = it.rect, .hovered = it.hovered };
    if (!(it.pressed or it.began or it.released) or it.rect.w <= 0 or it.rect.h <= 0) return r;
    const fa = u.frameAllocator();
    var pts: std.ArrayList(InkPoint) = .empty;
    const toLocal = struct {
        fn f(rect: Ui.Rect, p: [2]f32) [2]f32 {
            return .{ (p[0] - rect.x) / rect.w, (p[1] - rect.y) / rect.h };
        }
    }.f;
    const samples = u.penSamples();
    if (samples.len > 0) {
        for (samples) |p| if (p.down) pts.append(fa, .{ .at = toLocal(it.rect, p.pos), .pressure = p.pressure }) catch @panic("oom");
        r.eraser = samples[samples.len - 1].eraser;
    } else if (it.pressed or it.began) {
        const p: [2]f32 = .{ it.rect.x + it.pointer[0], it.rect.y + it.pointer[1] };
        pts.append(fa, .{ .at = toLocal(it.rect, p), .pressure = 1 }) catch @panic("oom");
    }
    r.points = pts.items;
    return r;
}

/// The element whose interaction is `it` has a context menu (`id`: stable and
/// unique to it): a right press inside it opens `items` at the pointer.
/// Returns the item picked (once). The menu itself is drawn by `contextLayer`
/// (the shell's, over everything).
/// Only for a press on it (or on an element inside it) as hit-tested: one on an
/// overlay over it is the overlay's.
pub fn contextMenu(u: *Ui, it: Ui.Interaction, id: u64, items: []const Ui.ContextItem) ?usize {
    if (u.secondary_click) |p| if (it.rect.contains(p[0], p[1])) if (u.secondary_target) |hit| if (u.contains(it.id, hit)) {
        u.context = .{ .id = id, .at = p };
        u.secondary_click = null;
    };
    const c = &(u.context orelse return null);
    if (c.id != id) return null;
    if (c.picked) |k| {
        u.context = null;
        return k;
    }
    u.context_items = u.frameAllocator().dupe(Ui.ContextItem, items) catch &.{};
    return null;
}

/// The open context menu, drawn at the pointer where it opened (kept inside
/// the window). Call last, at the root. A click picks an item; a click
/// elsewhere, Escape, or its owner not asking for it this frame, closes it.
pub fn contextLayer(u: *Ui) void {
    const c = &(u.context orelse return);
    if (u.context_items.len == 0 and c.picked == null) {
        u.context = null; // its owner is gone
        return;
    }
    for (u.keys()) |k| if (k.keysym == 0xff1b) {
        u.context = null;
        return;
    };
    const items = u.context_items;
    const w: f32 = 230;
    var h: f32 = 12;
    for (items) |it| h += if (it.separator) 9 else 30;
    const x = std.math.clamp(c.at[0], 4, @max(4, u.size[0] - w - 4));
    const y = std.math.clamp(c.at[1], 4, @max(4, u.size[1] - h - 4));
    const box = u.column(Modifier.init().floatingOver().offsetBy(x, y).width(w).padding(.xy(6, 6)).background(u.theme.colors.surface).rounded(8).shadow(10).hoverable(), .{});
    defer box.end();
    for (items, 0..) |it, i| {
        u.key(50000 + i);
        if (it.separator) {
            u.spacer(Modifier.init().fillMaxWidth().height(1).margin(.xy(4, 4)).background(u.theme.colors.divider));
            continue;
        }
        var m = Modifier.init().fillMaxWidth().height(30).padding(.xy(8, 0)).rounded(6);
        if (it.enabled) m = m.clickable();
        const r = u.row(m, .{ .spacing = 8, .cross = .center });
        defer r.end();
        if (it.enabled) r.background(withAlpha(u.theme.colors.state, u.animate(if (r.interaction.hovered) 1 else 0, 80)));
        const fg = if (it.enabled) u.theme.colors.on_surface else u.theme.colors.on_surface_dim;
        const ib = u.box(Modifier.init().size(18, 18), .{ .content_align = .{ .center, .center } });
        if (it.icon) |ic| _ = u.icon(.{}, ic, 15, fg);
        ib.end();
        _ = u.text(Modifier.init().weighted(1), it.label, .{ .color = fg });
        if (it.hint.len > 0) _ = u.text(.{}, it.hint, .{ .face = .label, .color = u.theme.colors.on_surface_dim });
        if (r.interaction.clicked and it.enabled) c.picked = i;
    }
    // A press elsewhere closes it.
    if (u.pressedOutside(box)) u.context = null;
}

pub const MenuItem = struct { label: []const u8, selected: bool = false };

/// A titled list of choices (checked = selected); returns the index clicked.
pub fn menu(u: *Ui, m: Modifier, title: []const u8, title_icon: ?Ui.Icon, items: []const MenuItem, check_icon: Ui.Icon) ?usize {
    const s = surface(u, m.padding(.xy(6, 8)));
    defer s.end();
    {
        const h = u.row(Modifier.init().padding(.xy(10, 4)), .{ .spacing = 8 });
        defer h.end();
        if (title_icon) |ic| _ = u.icon(.{}, ic, 16, u.theme.colors.on_surface_dim);
        _ = u.text(.{}, title, .{ .color = u.theme.colors.on_surface_dim, .face = .label });
    }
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
    var u = Ui.init(testing.allocator, Ui.Theme.dark(@import("test_fonts").inter_regular));
    defer u.deinit();
    var clicked = false;
    const script = [_][]const Ui.Input{ &.{}, &.{.{ .motion = .{ 20, 20 } }}, &.{ .{ .button = .{ .pressed = true } }, .{ .button = .{ .pressed = false } } } };
    for (script) |ev| {
        for (ev) |e| u.feed(e);
        u.begin(.{ 200, 100 }, 1, 0);
        if (iconButton(&u, test_icon, .{}).clicked) clicked = true;
        u.end();
    }
    try testing.expect(clicked);
}

test "slider reports the dragged fraction" {
    const testing = std.testing;
    var u = Ui.init(testing.allocator, Ui.Theme.dark(@import("test_fonts").inter_regular));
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

/// Show `label` above the element whose `it` this is, after the pointer rested on it
/// for `delay_ms` (or while it has keyboard focus). Call inside the element's scope:
/// the tooltip floats, so it never moves anything.
pub fn tooltip(u: *Ui, it: Ui.Interaction, label: []const u8, delay_ms: i64) void {
    const on = (it.hovered and it.hover_ns > delay_ms * std.time.ns_per_ms) or it.focused;
    const t = u.animate(if (on) 1 else 0, 120);
    if (t < 0.01) return;
    const tip = u.box(Modifier.init().height(26).padding(.xy(10, 0)).background(u.theme.colors.surface).rounded(6).shadow(4).floatingCentered().offsetBy(0, -34 - 4 * (1 - t)).alphaOf(t), .{ .content_align = .{ .center, .center } });
    defer tip.end();
    _ = u.text(.{}, label, .{ .face = .label });
}

/// An on/off switch; returns the new state when toggled this frame.
pub fn switchToggle(u: *Ui, on: bool) ?bool {
    const s = u.box(Modifier.init().size(40, 22).rounded(11).clickable(), .{ .content_align = .{ .start, .center } });
    defer s.end();
    const t = u.animate(if (on) 1 else 0, 140);
    s.background(geom.lerpN(4, u.theme.colors.track, u.theme.colors.primary, t));
    u.spacer(Modifier.init().size(16, 16).circle().background(.{ 1, 1, 1, 1 }).shadow(2).offsetBy(3 + 18 * t, 0));
    return if (s.interaction.clicked) !on else null;
}

/// A checkbox with a label; returns the new state when toggled this frame.
pub fn checkbox(u: *Ui, checked: bool, label: []const u8, check_icon: Ui.Icon) ?bool {
    const r = u.row(Modifier.init().height(32).padding(.xy(4, 0)).rounded(6).clickable(), .{ .spacing = 8 });
    defer r.end();
    const b = u.box(Modifier.init().size(18, 18).rounded(4).bordered(2, if (checked) u.theme.colors.primary else u.theme.colors.on_surface_dim), .{ .content_align = .{ .center, .center } });
    if (checked) {
        b.background(u.theme.colors.primary);
        _ = u.icon(.{}, check_icon, 14, u.theme.colors.on_primary);
    }
    b.end();
    _ = u.text(.{}, label, .{});
    return if (r.interaction.clicked) !checked else null;
}

/// Text the user edits: UTF-8 in a fixed buffer, with a cursor (byte offset).
pub const TextBuffer = struct {
    bytes: [256]u8 = undefined,
    len: usize = 0,
    cursor: usize = 0,

    pub fn text(b: *const TextBuffer) []const u8 {
        return b.bytes[0..b.len];
    }

    pub fn set(b: *TextBuffer, s: []const u8) void {
        const n = @min(s.len, b.bytes.len);
        @memcpy(b.bytes[0..n], s[0..n]);
        b.len = n;
        b.cursor = n;
    }

    fn prevBoundary(b: *const TextBuffer, i: usize) usize {
        var j = i;
        while (j > 0) {
            j -= 1;
            if (b.bytes[j] & 0xc0 != 0x80) break;
        }
        return j;
    }

    fn nextBoundary(b: *const TextBuffer, i: usize) usize {
        var j = i + 1;
        while (j < b.len and b.bytes[j] & 0xc0 == 0x80) j += 1;
        return @min(j, b.len);
    }

    /// Apply one key; returns true if the text changed.
    pub fn key(b: *TextBuffer, k: Ui.Key) bool {
        switch (k.keysym) {
            0xff08 => if (b.cursor > 0) { // BackSpace
                const p = b.prevBoundary(b.cursor);
                std.mem.copyForwards(u8, b.bytes[p..], b.bytes[b.cursor..b.len]);
                b.len -= b.cursor - p;
                b.cursor = p;
                return true;
            },
            0xffff => if (b.cursor < b.len) { // Delete
                const n = b.nextBoundary(b.cursor);
                std.mem.copyForwards(u8, b.bytes[b.cursor..], b.bytes[n..b.len]);
                b.len -= n - b.cursor;
                return true;
            },
            0xff51 => b.cursor = if (b.cursor > 0) b.prevBoundary(b.cursor) else 0, // Left
            0xff53 => b.cursor = if (b.cursor < b.len) b.nextBoundary(b.cursor) else b.len, // Right
            0xff50 => b.cursor = 0, // Home
            0xff57 => b.cursor = b.len, // End
            else => if (k.codepoint >= 0x20 and k.codepoint != 0x7f) {
                var enc: [4]u8 = undefined;
                const n = std.unicode.utf8Encode(k.codepoint, &enc) catch return false;
                if (b.len + n > b.bytes.len) return false;
                std.mem.copyBackwards(u8, b.bytes[b.cursor + n .. b.len + n], b.bytes[b.cursor..b.len]);
                @memcpy(b.bytes[b.cursor..][0..n], enc[0..n]);
                b.len += n;
                b.cursor += n;
                return true;
            },
        }
        return false;
    }
};

pub const TextFieldResult = struct { changed: bool = false, submitted: bool = false, interaction: Ui.Interaction = .{} };

/// A single-line text field editing `buf` (click or Tab to focus; Enter submits).
pub fn textField(u: *Ui, m: Modifier, buf: *TextBuffer, placeholder: []const u8) TextFieldResult {
    const s = u.box(m.height(36).padding(.xy(10, 0)).rounded(8).textInput().clipped(), .{ .content_align = .{ .start, .center } });
    defer s.end();
    var res: TextFieldResult = .{ .interaction = s.interaction };
    const focused = s.interaction.focused;
    s.background(if (focused) .{ 1, 1, 1, 0.14 } else if (s.interaction.hovered) .{ 1, 1, 1, 0.1 } else .{ 1, 1, 1, 0.07 });
    if (focused) for (u.textKeys()) |k| {
        if (k.keysym == 0xff0d) res.submitted = true else if (buf.key(k)) res.changed = true;
    };
    if (buf.len == 0) {
        _ = u.text(.{}, placeholder, .{ .color = u.theme.colors.on_surface_dim, .overflow = .visible });
    } else _ = u.text(.{}, buf.text(), .{ .overflow = .visible });
    if (focused) {
        // Caret after the text before the cursor (measured with the field's font).
        const f = u.font(.body, u.theme.sizes.body);
        const r = u.shapeCached(f, buf.bytes[0..buf.cursor]);
        const blink = @mod(@divTrunc(u.now, 530 * std.time.ns_per_ms), 2) == 0;
        u.animating = true; // keep blinking
        if (blink) u.spacer(Modifier.init().size(1.5, 20).background(u.theme.colors.primary).floatingOver().offsetBy(r.advance / u.scale, 0));
    }
    return res;
}

test "TextBuffer: insert, UTF-8 backspace/delete, cursor moves" {
    const testing = std.testing;
    var b: TextBuffer = .{};
    for ([_]u21{ 'h', 0xe9, 'l', 'l', 'o' }) |cp| _ = b.key(.{ .keysym = 0, .codepoint = cp, .repeat = false });
    try testing.expectEqualStrings("héllo", b.text());
    _ = b.key(.{ .keysym = 0xff51, .codepoint = 0, .repeat = false }); // ←
    _ = b.key(.{ .keysym = 0xff51, .codepoint = 0, .repeat = false });
    _ = b.key(.{ .keysym = 0xff51, .codepoint = 0, .repeat = false });
    _ = b.key(.{ .keysym = 0xff08, .codepoint = 0, .repeat = false }); // ⌫ removes é (2 bytes)
    try testing.expectEqualStrings("hllo", b.text());
    _ = b.key(.{ .keysym = 0xffff, .codepoint = 0, .repeat = false }); // ⌦
    try testing.expectEqualStrings("hlo", b.text());
    _ = b.key(.{ .keysym = 0xff57, .codepoint = 0, .repeat = false }); // End
    _ = b.key(.{ .keysym = 0, .codepoint = '!', .repeat = false });
    try testing.expectEqualStrings("hlo!", b.text());
}

test "text field takes typed keys while focused; the app doesn't see them" {
    const testing = std.testing;
    var u = Ui.init(testing.allocator, Ui.Theme.dark(@import("test_fonts").inter_regular));
    defer u.deinit();
    var buf: TextBuffer = .{};
    const k = struct {
        fn c(cp: u21) Ui.Input {
            return .{ .key = .{ .keysym = cp, .codepoint = cp, .repeat = false } };
        }
    };
    const script = [_][]const Ui.Input{ &.{}, &.{ .{ .motion = .{ 20, 18 } }, .{ .button = .{ .pressed = true } }, .{ .button = .{ .pressed = false } } }, &.{ k.c('h'), k.c('i') }, &.{} };
    var app_keys: usize = 0;
    for (script) |ev| {
        for (ev) |e| u.feed(e);
        u.begin(.{ 300, 100 }, 1, 0);
        app_keys += u.keys().len;
        _ = textField(&u, Modifier.init().width(200), &buf, "type here");
        u.end();
    }
    try testing.expectEqualStrings("hi", buf.text());
    try testing.expectEqual(@as(usize, 0), app_keys);
}

const test_icon: Ui.Icon =
    \\<svg xmlns="http://www.w3.org/2000/svg" width="24" height="24" viewBox="0 0 24 24"><path d="M5 5 L19 19" stroke="#000" stroke-width="2"/></svg>
;

test "a tooltip over a small button gets its full text width, centered" {
    const testing = std.testing;
    var u = Ui.init(testing.allocator, Ui.Theme.dark(@import("test_fonts").inter_regular));
    defer u.deinit();
    var anchor: Ui.Rect = undefined;
    var tip: Ui.Rect = undefined;
    for (0..2) |_| {
        u.begin(.{ 400, 200 }, 1, 0);
        const holder = u.box(Modifier.init().padding(.xy(150, 100)), .{});
        const b = u.box(Modifier.init().size(40, 40), .{ .content_align = .{ .center, .center } });
        const t = u.box(Modifier.init().height(26).padding(.xy(10, 0)).floatingCentered(), .{});
        _ = u.text(.{}, "Play / pause (Space)", .{});
        t.end();
        b.end();
        holder.end();
        u.end();
        anchor = u.rectOf(b);
        tip = u.rectOf(t);
    }
    try testing.expect(tip.w > 100); // the whole label, not the 40-unit anchor
    try testing.expectApproxEqAbs(anchor.x + anchor.w / 2, tip.x + tip.w / 2, 0.5);
}

// ── dialogs and forms ──────────────────────────────────────────────────────

pub const DialogResult = struct {
    scrim: Ui.Scope,
    body: Ui.Scope,
    /// Dismissed this frame (a click on the scrim, or Escape).
    closed: bool,

    pub fn end(d: DialogResult) void {
        d.body.end();
        d.scrim.end();
    }
};

/// A modal dialog: a dimmed scrim over everything (a click on it, or Escape,
/// closes), a card in the middle titled `title`. Fill it, then `end` it.
pub fn dialog(u: *Ui, title: []const u8, width: f32) DialogResult {
    const scrim = u.box(Modifier.init().fillMaxSize().background(u.theme.colors.scrim).floatingOver().clickable(), .{ .content_align = .{ .center, .center } });
    var closed = scrim.interaction.clicked;
    for (u.keys()) |k| if (k.keysym == 0xff1b) {
        closed = true;
    };
    const body = u.column(Modifier.init().width(width).background(u.theme.colors.surface).rounded(12).shadow(16).padding(.all(18)).clickable(), .{ .spacing = 12 });
    _ = u.text(.{}, title, .{ .face = .title });
    return .{ .scrim = scrim, .body = body, .closed = closed };
}

/// A row in a form: a label on the left, the control on the right (the returned
/// row: put the control in it, then `end` it).
pub fn formRow(u: *Ui, label: []const u8) Ui.Scope {
    const r = u.row(Modifier.init().fillMaxWidth(), .{ .spacing = 10, .cross = .center });
    _ = u.text(Modifier.init().width(120), label, .{ .face = .label, .color = u.theme.colors.on_surface_dim });
    return r;
}

/// One of `options` (labels), as a row of chips; the new index when one is
/// clicked this frame.
pub fn choice(u: *Ui, options: []const []const u8, selected: usize) ?usize {
    const r = u.row(Modifier.init(), .{ .spacing = 4 });
    defer r.end();
    var picked: ?usize = null;
    for (options, 0..) |o, i| {
        u.key(i + 1);
        const on = i == selected;
        const c = chip(u, o, if (on) u.theme.colors.primary else withAlpha(u.theme.colors.on_surface, 0.06), if (on) u.theme.colors.on_primary else u.theme.colors.on_surface, Modifier.init().clickable());
        if (c.clicked and !on) picked = i;
    }
    return picked;
}

test "a dialog: Escape closes it" {
    const testing = std.testing;
    var u = Ui.init(testing.allocator, Ui.Theme.dark(@import("test_fonts").inter_regular));
    defer u.deinit();
    var closed = false;
    for (0..2) |frame| {
        if (frame == 1) u.feed(.{ .key = .{ .keysym = 0xff1b, .codepoint = 0, .repeat = false } });
        u.begin(.{ 800, 600 }, 1, 0);
        const d = dialog(&u, "Settings", 300);
        if (choice(&u, &.{ "A", "B" }, 0)) |_| {}
        d.end();
        u.end();
        if (frame == 1) closed = d.closed;
    }
    try testing.expect(closed);
}
