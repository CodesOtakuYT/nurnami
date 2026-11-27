//! How an element is sized, spaced, decorated and made interactive — chained onto
//! any element, Compose-style, by value:
//!
//!   ui.Modifier.init().fillMaxWidth().height(48).padding(.xy(16, 8)).background(c).rounded(12)
//!
//! Order-independent by design (Zig has no lambdas to capture order): `margin` is
//! outside the background, `padding` inside it — the two cases Compose expresses by
//! ordering padding before/after background.
const Modifier = @This();

pub const Size = union(enum) {
    /// As small as the content allows.
    wrap,
    /// Fixed logical units.
    fixed: f32,
    /// A fraction of the space the parent offers (1 = fill).
    fill: f32,
};

pub const Edges = struct {
    left: f32 = 0,
    top: f32 = 0,
    right: f32 = 0,
    bottom: f32 = 0,

    pub fn all(v: f32) Edges {
        return .{ .left = v, .top = v, .right = v, .bottom = v };
    }
    pub fn xy(x: f32, y: f32) Edges {
        return .{ .left = x, .top = y, .right = x, .bottom = y };
    }
    pub fn horizontal(e: Edges) f32 {
        return e.left + e.right;
    }
    pub fn vertical(e: Edges) f32 {
        return e.top + e.bottom;
    }
};

pub const Fill = union(enum) {
    none,
    /// sRGB straight alpha.
    color: [4]f32,
    /// Top → bottom, eased.
    vertical: struct { top: [4]f32, bottom: [4]f32 },
};

/// Field names differ from the builder methods (`width()`, `padding()`…).
size_w: Size = .wrap,
size_h: Size = .wrap,
min_width: f32 = 0,
min_height: f32 = 0,
max_width: f32 = std.math.inf(f32),
max_height: f32 = std.math.inf(f32),
/// Share of the leftover space along a Row/Column's main axis (0 = none).
weight: f32 = 0,
/// Inside the background (padding) / outside it (margin).
inner: Edges = .{},
outer: Edges = .{},
fill: Fill = .none,
radius: f32 = 0,
border: ?struct { width: f32, color: [4]f32 } = null,
/// Multiplies the element's and its children's alpha.
alpha: f32 = 1,
/// Receives pointer interaction (hover, press, click, drag, scroll).
interactive: bool = false,
/// Cursor while hovered (interactive elements).
cursor: Cursor = .default,
/// Reachable with Tab; Enter/Space activate it (clickable elements are).
focusable: bool = false,
/// Takes text while focused (keys go to it, not to the app).
text_input: bool = false,
/// Drawn and hit-tested with this translation (layout is unaffected).
offset: [2]f32 = .{ 0, 0 },
/// Takes no space in its parent (tooltips, bubbles, popups): laid out at the
/// parent's content origin (then `offset`), never changing the parent's size —
/// so it can't move what's under the pointer that made it appear.
floating: bool = false,
/// Children are drawn (and hit) only inside this element's bounds (rounded by
/// `radius`).
clip: bool = false,
/// Drop shadow depth (logical units; 0 = none): softness grows with it.
elevation: f32 = 0,

pub const Cursor = enum { default, pointer, text, grab, grabbing, ew_resize };

const std = @import("std");

pub fn init() Modifier {
    return .{};
}

pub fn size(m: Modifier, w: f32, hgt: f32) Modifier {
    var r = m;
    r.size_w = .{ .fixed = w };
    r.size_h = .{ .fixed = hgt };
    return r;
}
pub fn width(m: Modifier, w: f32) Modifier {
    var r = m;
    r.size_w = .{ .fixed = w };
    return r;
}
pub fn height(m: Modifier, hgt: f32) Modifier {
    var r = m;
    r.size_h = .{ .fixed = hgt };
    return r;
}
pub fn fillMaxWidth(m: Modifier) Modifier {
    var r = m;
    r.size_w = .{ .fill = 1 };
    return r;
}
pub fn fillMaxHeight(m: Modifier) Modifier {
    var r = m;
    r.size_h = .{ .fill = 1 };
    return r;
}
pub fn fillMaxSize(m: Modifier) Modifier {
    return m.fillMaxWidth().fillMaxHeight();
}
pub fn fillWidth(m: Modifier, fraction: f32) Modifier {
    var r = m;
    r.size_w = .{ .fill = fraction };
    return r;
}
pub fn widthIn(m: Modifier, min: f32, max: f32) Modifier {
    var r = m;
    r.min_width = min;
    r.max_width = max;
    return r;
}
pub fn heightIn(m: Modifier, min: f32, max: f32) Modifier {
    var r = m;
    r.min_height = min;
    r.max_height = max;
    return r;
}
pub fn weighted(m: Modifier, w: f32) Modifier {
    var r = m;
    r.weight = w;
    return r;
}
pub fn padding(m: Modifier, e: Edges) Modifier {
    var r = m;
    r.inner = e;
    return r;
}
pub fn margin(m: Modifier, e: Edges) Modifier {
    var r = m;
    r.outer = e;
    return r;
}
pub fn background(m: Modifier, c: [4]f32) Modifier {
    var r = m;
    r.fill = .{ .color = c };
    return r;
}
pub fn verticalGradient(m: Modifier, top: [4]f32, bottom: [4]f32) Modifier {
    var r = m;
    r.fill = .{ .vertical = .{ .top = top, .bottom = bottom } };
    return r;
}
pub fn rounded(m: Modifier, radius: f32) Modifier {
    var r = m;
    r.radius = radius;
    return r;
}
pub fn circle(m: Modifier) Modifier {
    var r = m;
    r.radius = std.math.inf(f32); // clamped to half the shorter side when drawn
    return r;
}
pub fn bordered(m: Modifier, w: f32, c: [4]f32) Modifier {
    var r = m;
    r.border = .{ .width = w, .color = c };
    return r;
}
pub fn alphaOf(m: Modifier, a: f32) Modifier {
    var r = m;
    r.alpha = a;
    return r;
}
pub fn clickable(m: Modifier) Modifier {
    var r = m;
    r.interactive = true;
    r.focusable = true;
    r.cursor = .pointer;
    return r;
}
pub fn textInput(m: Modifier) Modifier {
    var r = m;
    r.interactive = true;
    r.focusable = true;
    r.text_input = true;
    r.cursor = .text;
    return r;
}
pub fn hoverable(m: Modifier) Modifier {
    var r = m;
    r.interactive = true;
    return r;
}
pub fn withCursor(m: Modifier, c: Cursor) Modifier {
    var r = m;
    r.cursor = c;
    return r;
}
pub fn shadow(m: Modifier, elevation: f32) Modifier {
    var r = m;
    r.elevation = elevation;
    return r;
}
pub fn clipped(m: Modifier) Modifier {
    var r = m;
    r.clip = true;
    return r;
}
pub fn floatingOver(m: Modifier) Modifier {
    var r = m;
    r.floating = true;
    return r;
}
pub fn offsetBy(m: Modifier, x: f32, y: f32) Modifier {
    var r = m;
    r.offset = .{ x, y };
    return r;
}
