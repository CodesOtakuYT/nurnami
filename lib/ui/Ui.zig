//! Declarative UI, Compose-style, for Zig.
//!
//! Every frame the app *describes* its UI from its state — no widget objects to keep
//! in sync:
//!
//!   fn content(ui: *Ui, app: *App) void {
//!       const bar = ui.row(Modifier.init().fillMaxWidth().padding(.all(8)), .{ .spacing = 8 });
//!       defer bar.end();
//!       if (ui.iconButton(icons.play, .{}).clicked) app.play();
//!       ui.text("1:23", .{});
//!   }
//!
//! * **Identity is positional** (where an element sits in the tree, like Compose's
//!   slot table); inside loops give items a `key` so identity follows the data.
//! * **`remember`** keeps a value at that identity across frames (gone when the
//!   element stops being composed); **`animate`** eases a value toward a target.
//! * **Interactions are values, not callbacks**: an interactive element returns what
//!   the pointer did to it (hovered, pressed, clicked, dragged, scrolled), from the
//!   previous frame's layout — one frame of latency, no closures.
//! * **Layout**: constraints go down, sizes come up (Row/Column with weights,
//!   arrangement and alignment; Box stacking), in logical units; one pass.
//!
//! Frame: `begin` (input → interactions) → the app's content → `end` (measure, place,
//! keep rects for next frame's hit testing) → `draw` (quads). Fonts are cached per
//! output scale. Thread: the UI thread only.
const Ui = @This();
const std = @import("std");
const gpu = @import("gpu");
const txt = @import("text");
const geom = @import("geom");
const vec = @import("vector");
pub const Modifier = @import("Modifier.zig");
pub const Theme = @import("Theme.zig");

pub const Rect = geom.Rect;

pub const Align = geom.Align;
pub const Arrangement = enum { start, center, end, space_between, space_evenly };

pub const Interaction = struct {
    hovered: bool = false,
    /// Held down (pressed on it and not released yet — even if the pointer left).
    pressed: bool = false,
    /// Released over it after pressing on it, this frame.
    clicked: bool = false,
    double_clicked: bool = false,
    /// While pressed: the pointer relative to the element (logical units, may be
    /// outside it), and as a fraction of its size (clamped 0..1).
    pointer: [2]f32 = .{ 0, 0 },
    fraction: [2]f32 = .{ 0, 0 },
    /// Pressed this frame / released this frame (after pressing on it).
    began: bool = false,
    released: bool = false,
    /// Wheel steps while hovered this frame (positive = down).
    scroll: f32 = 0,
    /// Horizontal wheel / touchpad steps while hovered this frame (positive = right).
    scroll_x: f32 = 0,
    /// Where the element was laid out last frame (zero before its first layout).
    rect: Rect = .{},
    /// How long the pointer has rested on it (0 when not hovered).
    hover_ns: i64 = 0,
    /// Has keyboard focus (Tab, or a click on a text input).
    focused: bool = false,
    /// Escape took the focus from it this frame (the key went no further).
    escaped: bool = false,
    /// Its identity (stable across frames).
    id: u64 = 0,
};

pub const Key = struct { keysym: u32, codepoint: u21, repeat: bool, ctrl: bool = false, shift: bool = false, alt: bool = false };

/// Pointer/keyboard input fed by the host between frames.
pub const Input = union(enum) {
    motion: [2]f32,
    leave,
    button: struct { pressed: bool, ctrl: bool = false, shift: bool = false, alt: bool = false },
    /// The middle button (panning views): it presses nothing.
    middle: bool,
    /// The secondary (right) button: opens context menus.
    secondary: bool,
    /// The keyboard's modifiers with the wheel events that follow (Ctrl+wheel
    /// zooms where plain wheel scrolls).
    wheel_mods: struct { ctrl: bool = false, shift: bool = false, alt: bool = false },
    scroll: f32,
    scroll_x: f32,
    key: Key,
    /// A tablet tool: it is also the pointer (moves it, presses on contact), so every
    /// widget works with a pen; ink reads its samples (`penSamples`).
    pen: Pen,
};

/// One tablet tool sample, logical units of the target.
pub const Pen = struct {
    pos: [2]f32,
    /// 0 … 1.
    pressure: f32,
    tilt: [2]f32 = .{ 0, 0 },
    down: bool,
    /// In range; false once when the tool leaves.
    near: bool = true,
    eraser: bool = false,
    /// Stylus buttons: bit 0 lower, bit 1 upper.
    buttons: u2 = 0,
};

const Kind = enum { box, row, column, text, spacer, canvas, picture };

pub const TextStyle = struct {
    /// Logical size; null = the theme's body size.
    size: ?f32 = null,
    color: ?[4]f32 = null,
    /// Wrap to the available width (multi-line), lines aligned with `align_lines`.
    wrap: bool = false,
    align_lines: Align = .start,
    /// Draw an outline (readability over video).
    outline: ?[4]f32 = null,
    /// Single-line text wider than its space: shortened with "…" (default), or
    /// left to overflow.
    overflow: enum { ellipsis, visible } = .ellipsis,
    face: Theme.Face = .body,
};

pub const Canvas = struct {
    ctx: *const anyopaque,
    draw: *const fn (ctx: *const anyopaque, p: Painter, r: Rect) void,
};

const Node = struct {
    id: u64,
    kind: Kind,
    m: Modifier,
    parent: u32,
    first: u32 = none,
    last: u32 = none,
    next: u32 = none,
    count: u32 = 0,
    /// Children that called `remember` under this node.
    remembers: u32 = 0,
    // container
    spacing: f32 = 0,
    arrangement: Arrangement = .start,
    cross: Align = .start,
    /// Box: where children sit.
    content_align: [2]Align = .{ .start, .start },
    // leaves
    str: []const u8 = "",
    style: TextStyle = .{},
    canvas: ?Canvas = null,
    /// A vector picture drawn here (rendered to its own image before drawing).
    /// `color`: multiplies the image when drawn (icons: rendered white once,
    /// colored per draw — hover fades don't re-render).
    picture: ?struct { pic: *vec.Picture, frame: f32, tint: ?[4]f32, color: ?[4]f32 = null } = null,
    /// Scroll container: its remembered state (content offset, sizes).
    scroll: ?*ScrollState = null,
    // results
    size: [2]f32 = .{ 0, 0 },
    rect: Rect = .{},
    run: ?txt.Font.Run = null,
    layout: ?txt.Layout = null,
    font: ?*txt.Font = null,
};

const none = std.math.maxInt(u32);
const FontKey = struct { face: Theme.Face, px: u32 };

/// `kind`: the remembered type's identity (its @typeName) — a different element
/// composed at the same position gets fresh state, not the old bytes.
const Slot = struct { bytes: []align(16) u8, frame: u64, kind: [*:0]const u8 };
/// `parent`: the index of the nearest interactive ancestor's target (none: a
/// top-level one).
const Target = struct { id: u64, rect: Rect, cursor: Modifier.Cursor, focusable: bool, text_input: bool, parent: u32 = none };

/// A scroll container's state (remembered at its identity).
/// Wheel units per notch (Wayland reports axis motion in surface pixels).
pub const wheel_notch: f32 = 15;

/// One entry of a context menu (a separator: a line between groups).
pub const ContextItem = struct {
    label: []const u8 = "",
    icon: ?Icon = null,
    /// The shortcut, shown faint on the right.
    hint: []const u8 = "",
    enabled: bool = true,
    separator: bool = false,
};

pub const ScrollState = struct {
    /// Content scrolled out of view at the start (logical units, ≥ 0).
    offset: f32 = 0,
    /// From the last layout: the content's and the viewport's extent along the axis.
    content: f32 = 0,
    viewport: f32 = 0,
    /// Dragging the scrollbar: pointer offset within the thumb.
    grab: ?f32 = null,
    horizontal: bool = false,

    pub fn max(s: ScrollState) f32 {
        return @max(0, s.content - s.viewport);
    }
    /// Scroll so [start, start+len) (content coordinates) is visible.
    pub fn reveal(s: *ScrollState, start: f32, len: f32) void {
        if (start < s.offset) s.offset = start else if (start + len > s.offset + s.viewport) s.offset = start + len - s.viewport;
        s.offset = std.math.clamp(s.offset, 0, s.max());
    }
};

gpa: std.mem.Allocator,
theme: Theme,
lib: txt.Font.Library,
fonts: std.AutoHashMapUnmanaged(FontKey, *txt.Font) = .empty,
icons: std.AutoHashMapUnmanaged(IconKey, *IconEntry) = .empty,
/// Tablet: this frame's samples and the tool's latest state.
pen_samples: std.ArrayList(Pen) = .empty,
pen: ?Pen = null,
/// Logical → pixel scale of the target.
scale: f32 = 1,
/// Modifiers held at the latest press (shift-click, alt-drag read them).
mods: struct { ctrl: bool = false, shift: bool = false, alt: bool = false } = .{},
size: [2]f32 = .{ 0, 0 },
/// Set by `setCursor` for this frame (cleared by `begin`).
cursor_override: ?Modifier.Cursor = null,
/// Frame time (monotonic ns) and counter.
now: i64 = 0,
frame: u64 = 0,

nodes: std.ArrayList(Node) = .empty,
stack: std.ArrayList(u32) = .empty,
arena: std.heap.ArenaAllocator,
pending_key: ?u64 = null,
slots: std.AutoHashMapUnmanaged(u64, Slot) = .empty,

// input
queued: std.ArrayList(Input) = .empty,
keys_now: std.ArrayList(Key) = .empty,
pointer: ?[2]f32 = null,
/// The next text input made takes the keyboard (`focusNextInput`).
focus_next_input: bool = false,
/// The modifiers held with the latest wheel events (see Input.wheel_mods).
wheel_mods: struct { ctrl: bool = false, shift: bool = false, alt: bool = false } = .{},
/// The middle button is held (views pan with the pointer while it is).
middle: bool = false,
/// Where the right button was pressed since the last frame (taken by the first
/// element whose context menu it opens).
secondary_click: ?[2]f32 = null,
/// The open context menu: whose (an element's id), where (window units), and
/// the item picked (handed to its owner on its next call).
context: ?struct { id: u64, at: [2]f32, picked: ?usize = null } = null,
/// The open menu's items, as its owner gave them this frame.
context_items: []const ContextItem = &.{},

down: bool = false,
/// Last frame's interactive elements, in draw order (later = on top).
targets: std.ArrayList(Target) = .empty,
hover_since: i64 = 0,
/// Last frame's targets by id (their index in `targets`).
target_index: std.AutoHashMapUnmanaged(u64, u32) = .empty,
/// Shaped runs by font and text (one shaping per label, not per frame), kept
/// while they're used.
shaped: std.AutoHashMapUnmanaged(u64, struct { run: txt.Font.Run, frame: u64 }) = .empty,
/// The target under the pointer when the secondary button went down (a
/// context menu opens only for it or an element it's inside).
secondary_target: ?u64 = null,
/// The element Escape took the focus from this frame.
escaped: ?u64 = null,
/// Keyboard focus (an element id), and its keys this frame if it takes text.
focus: ?u64 = null,
focus_keys: std.ArrayList(Key) = .empty,
hover: ?u64 = null,
active: ?u64 = null,
clicked: ?u64 = null,
double_clicked: ?u64 = null,
began: ?u64 = null,
released: ?u64 = null,
/// The primary button went down since the last frame (anywhere).
pressed_now: bool = false,
scroll: f32 = 0,
scroll_x: f32 = 0,
last_click: struct { id: u64 = 0, at: i64 = 0 } = .{},
/// An animation is running: the host should render another frame.
animating: bool = false,

pub fn init(gpa: std.mem.Allocator, theme: Theme) Ui {
    return .{ .gpa = gpa, .theme = theme, .lib = txt.Font.Library.init(), .arena = .init(gpa) };
}

pub fn deinit(u: *Ui) void {
    u.freeShaped();
    var it = u.fonts.valueIterator();
    while (it.next()) |f| {
        f.*.deinit();
        u.gpa.destroy(f.*);
    }
    u.fonts.deinit(u.gpa);
    // Icons never rendered hold no GPU memory; others need releasePictures first.
    var ii = u.icons.valueIterator();
    while (ii.next()) |e| {
        std.debug.assert(e.*.pic.image == null);
        e.*.pic.deinitCpu();
        u.gpa.destroy(e.*);
    }
    u.icons.deinit(u.gpa);
    u.pen_samples.deinit(u.gpa);
    var si = u.slots.valueIterator();
    while (si.next()) |s| u.gpa.free(s.bytes);
    u.slots.deinit(u.gpa);
    u.nodes.deinit(u.gpa);
    u.stack.deinit(u.gpa);
    u.queued.deinit(u.gpa);
    u.keys_now.deinit(u.gpa);
    u.focus_keys.deinit(u.gpa);
    u.targets.deinit(u.gpa);
    u.target_index.deinit(u.gpa);
    var sh = u.shaped.valueIterator();
    while (sh.next()) |e| e.run.deinit(u.gpa);
    u.shaped.deinit(u.gpa);
    u.arena.deinit();
    u.lib.deinit();
}

/// Feed input (any time between frames).
pub fn feed(u: *Ui, e: Input) void {
    u.queued.append(u.gpa, e) catch @panic("oom");
}

/// The font for `face` at logical `size` on this target's scale.
pub fn font(u: *Ui, face: Theme.Face, size: f32) *txt.Font {
    const px: u32 = @intFromFloat(@round(size * u.scale));
    const fk: FontKey = .{ .face = face, .px = px };
    if (u.fonts.get(fk)) |f| return f;
    const f = u.gpa.create(txt.Font) catch @panic("oom");
    f.* = txt.Font.init(&u.lib, u.theme.faceBytes(face), px);
    u.fonts.put(u.gpa, fk, f) catch @panic("oom");
    return f;
}

// ── frame ─────────────────────────────────────────────────────────────────

/// Start composing a frame for a `size` (logical units) target at `scale`.
/// This frame's cursor, whatever is under the pointer (a widget that knows more
/// than its element's: a trim edge inside a timeline, a handle on a picture).
pub fn setCursor(u: *Ui, c: Modifier.Cursor) void {
    u.cursor_override = c;
}

pub fn begin(u: *Ui, size: [2]f32, scale: f32, now: i64) void {
    u.cursor_override = null;
    u.freeShaped();
    u.nodes.clearRetainingCapacity();
    u.stack.clearRetainingCapacity();
    _ = u.arena.reset(.retain_capacity);
    u.size = size;
    u.scale = scale;
    u.now = now;
    u.frame += 1;
    u.animating = false;
    u.processInput();
    // The root: a box filling the target.
    u.nodes.append(u.gpa, .{ .id = 0x9e3779b97f4a7c15, .kind = .box, .m = Modifier.init().fillMaxSize(), .parent = none }) catch @panic("oom");
    u.stack.append(u.gpa, 0) catch @panic("oom");
}

/// The next text input described gets the keyboard focus (e.g. a field that
/// opens on a double-click, ready to type in).
pub fn focusNextInput(u: *Ui) void {
    u.focus_next_input = true;
}

fn movePointer(u: *Ui, p: [2]f32) void {
    u.pointer = p;
    u.hover = u.hitTest(p);
}

fn press(u: *Ui) void {
    u.down = true;
    u.pressed_now = true;
    u.active = u.hover;
    u.began = u.hover;
    // A click focuses a text input, and takes focus from anything else.
    u.focus = if (u.hover) |h| if (u.targetOf(h)) |t| if (t.text_input) h else null else null else null;
}

fn release(u: *Ui) void {
    u.down = false;
    if (u.active) |a| {
        u.released = a;
        if (u.hover == a) {
            u.clicked = a;
            if (u.last_click.id == a and u.now - u.last_click.at < 350 * std.time.ns_per_ms) {
                u.double_clicked = a;
                u.last_click = .{};
            } else u.last_click = .{ .id = a, .at = u.now };
        }
    }
    u.active = null;
}

/// This frame's tablet samples, in order (a stroke's full resolution: several per
/// frame when the pen moves fast), and the tool's latest state (null: none in range).
pub fn penSamples(u: *const Ui) []const Pen {
    return u.pen_samples.items;
}
pub fn penState(u: *const Ui) ?Pen {
    return u.pen;
}

fn processInput(u: *Ui) void {
    u.clicked = null;
    u.double_clicked = null;
    u.began = null;
    u.released = null;
    u.escaped = null;
    u.scroll = 0;
    u.scroll_x = 0;
    u.keys_now.clearRetainingCapacity();
    u.focus_keys.clearRetainingCapacity();
    const hover_before = u.hover;
    u.pen_samples.clearRetainingCapacity();
    for (u.queued.items) |e| switch (e) {
        .motion => |p| u.movePointer(p),
        .leave => {
            u.pointer = null;
            u.hover = null;
        },
        .button => |b| if (b.pressed) {
            u.mods = .{ .ctrl = b.ctrl, .shift = b.shift, .alt = b.alt };
            u.press();
        } else u.release(),
        .middle => |down| u.middle = down,
        .secondary => |down| if (down) {
            u.secondary_click = u.pointer;
            u.secondary_target = if (u.pointer) |p| u.hitTest(p) else null;
        },
        .wheel_mods => |m| u.wheel_mods = .{ .ctrl = m.ctrl, .shift = m.shift, .alt = m.alt },
        .scroll => |s| u.scroll += s,
        .scroll_x => |s| u.scroll_x += s,
        .key => |k| u.routeKey(k),
        .pen => |p| {
            u.pen_samples.append(u.gpa, p) catch @panic("oom");
            u.pen = if (p.near) p else null;
            if (!p.near) {
                if (u.down) u.release();
                u.pointer = null;
                u.hover = null;
                continue;
            }
            u.movePointer(p.pos);
            if (p.down and !u.down) u.press() else if (!p.down and u.down) u.release();
        },
    };
    u.queued.clearRetainingCapacity();
    // Elements moved under a still pointer: re-hit against last frame's layout.
    if (u.pointer) |p| u.hover = u.hitTest(p);
    if (u.hover != hover_before) u.hover_since = u.now;
}

fn targetOf(u: *const Ui, id: u64) ?Target {
    const i = u.target_index.get(id) orelse return null;
    return u.targets.items[i];
}

/// `outer` is `inner` or one of its interactive ancestors (last frame's tree).
pub fn contains(u: *const Ui, outer: u64, inner: u64) bool {
    var i = u.target_index.get(inner) orelse return false;
    while (true) {
        if (u.targets.items[i].id == outer) return true;
        i = u.targets.items[i].parent;
        if (i == none) return false;
    }
}

/// Tab / Shift+Tab move focus; Enter/Space click the focused element; Escape
/// closes an open context menu, or drops focus (`escaped`) — and goes no
/// further; a focused text input takes every other key; the rest go to the app.
fn routeKey(u: *Ui, k: Key) void {
    const tab = 0xff09;
    const back_tab = 0xfe20; // ISO_Left_Tab (Shift+Tab)
    if (k.keysym == 0xff1b and u.context != null) {
        u.context = null;
        return;
    }
    if (k.keysym == tab or k.keysym == back_tab) return u.moveFocus(k.keysym == tab);
    const f = u.focus orelse return u.keys_now.append(u.gpa, k) catch @panic("oom");
    const t = u.targetOf(f) orelse {
        u.focus = null;
        return u.keys_now.append(u.gpa, k) catch @panic("oom");
    };
    if (k.keysym == 0xff1b) { // Escape: leave the element (consumed)
        u.focus = null;
        u.escaped = f;
        return;
    }
    if (t.text_input) return u.focus_keys.append(u.gpa, k) catch @panic("oom");
    if (!k.repeat and (k.keysym == 0xff0d or k.keysym == ' ')) {
        u.clicked = f;
        return;
    }
    u.keys_now.append(u.gpa, k) catch @panic("oom");
}

fn moveFocus(u: *Ui, forward: bool) void {
    var order: std.ArrayList(u64) = .empty;
    defer order.deinit(u.gpa);
    for (u.targets.items) |t| if (t.focusable) order.append(u.gpa, t.id) catch @panic("oom");
    if (order.items.len == 0) return;
    const n = order.items.len;
    const cur: ?usize = if (u.focus) |f| std.mem.indexOfScalar(u64, order.items, f) else null;
    const next = if (cur) |c| (if (forward) (c + 1) % n else (c + n - 1) % n) else if (forward) 0 else n - 1;
    u.focus = order.items[next];
}

/// Keys for the focused text input this frame (empty unless it has focus).
pub fn textKeys(u: *const Ui) []const Key {
    return u.focus_keys.items;
}

fn hitTest(u: *const Ui, p: [2]f32) ?u64 {
    var i = u.targets.items.len;
    while (i > 0) {
        i -= 1;
        if (u.targets.items[i].rect.contains(p[0], p[1])) return u.targets.items[i].id;
    }
    return null;
}

/// Keys pressed this frame (in order).
pub fn keys(u: *const Ui) []const Key {
    return u.keys_now.items;
}

/// Finish the frame: measure and place everything, keep rects for hit testing,
/// forget state of elements that weren't composed.
pub fn end(u: *Ui) void {
    // A right press nothing took: no menu (and an open one stays).
    u.secondary_click = null;
    u.pressed_now = false;
    u.context_items = &.{};
    std.debug.assert(u.stack.items.len == 1); // every scope ended
    _ = u.measure(0, .{ .max_w = u.size[0], .max_h = u.size[1] });
    u.place(0, 0, 0);
    u.targets.clearRetainingCapacity();
    u.collectTargets(0, .{ 0, 0 }, Rect.everywhere, none);
    u.target_index.clearRetainingCapacity();
    for (u.targets.items, 0..) |t, ti| u.target_index.put(u.gpa, t.id, @intCast(ti)) catch @panic("oom");
    // Shaped runs not used this frame go.
    {
        var dead_runs: std.ArrayList(u64) = .empty;
        defer dead_runs.deinit(u.gpa);
        var sit = u.shaped.iterator();
        while (sit.next()) |e| if (e.value_ptr.frame != u.frame) dead_runs.append(u.gpa, e.key_ptr.*) catch @panic("oom");
        for (dead_runs.items) |k| u.shaped.fetchRemove(k).?.value.run.deinit(u.gpa);
    }
    // Garbage-collect remembered state not touched this frame.
    var it = u.slots.iterator();
    var dead: std.ArrayList(u64) = .empty;
    defer dead.deinit(u.gpa);
    while (it.next()) |e| if (e.value_ptr.frame != u.frame) dead.append(u.gpa, e.key_ptr.*) catch @panic("oom");
    for (dead.items) |k| u.gpa.free(u.slots.fetchRemove(k).?.value.bytes);
}

/// Cursor for the element under the pointer (the host shows it).
pub fn cursor(u: *const Ui) Modifier.Cursor {
    if (u.cursor_override) |c| return c;
    const id = u.active orelse u.hover orelse return .default;
    return if (u.targetOf(id)) |t| t.cursor else .default;
}

/// The pointer is inside `r` (e.g. an Interaction's rect: "over this area,
/// including its children").
pub fn pointerIn(u: *const Ui, r: Rect) bool {
    const p = u.pointer orelse return false;
    return r.contains(p[0], p[1]);
}

fn collectTargets(u: *Ui, i: u32, origin: [2]f32, clip: Rect, parent: u32) void {
    const n = &u.nodes.items[i];
    const o = .{ origin[0] + n.m.offset[0], origin[1] + n.m.offset[1] };
    const r: Rect = .{ .x = n.rect.x + o[0], .y = n.rect.y + o[1], .w = n.rect.w, .h = n.rect.h };
    // Hit only where visible: clipped by every clipping ancestor.
    var own = parent;
    if (n.m.interactive) {
        const v = r.intersect(clip);
        if (v.w > 0 and v.h > 0) {
            own = @intCast(u.targets.items.len);
            u.targets.append(u.gpa, .{ .id = n.id, .rect = v, .cursor = n.m.cursor, .focusable = n.m.focusable, .text_input = n.m.text_input, .parent = parent }) catch @panic("oom");
        }
    }
    const inner_clip = if (n.m.clip) clip.intersect(r) else clip;
    var c = n.first;
    while (c != none) : (c = u.nodes.items[c].next) u.collectTargets(c, o, inner_clip, own);
}

/// `s` shaped with `f` (cached: the same text is shaped once while it's shown).
/// Owned by the Ui; valid this frame.
pub fn shapeCached(u: *Ui, f: *txt.Font, s: []const u8) txt.Font.Run {
    var h = std.hash.Wyhash.init(f.id);
    h.update(s);
    const g = u.shaped.getOrPut(u.gpa, h.final()) catch @panic("oom");
    if (!g.found_existing) g.value_ptr.* = .{ .run = f.shape(u.gpa, s) catch @panic("oom"), .frame = u.frame };
    g.value_ptr.frame = u.frame;
    return g.value_ptr.run;
}



fn freeShaped(u: *Ui) void {
    for (u.nodes.items) |*n| {
        // (Runs are the cache's: `shaped`.)
        if (n.layout) |l| l.deinit(u.gpa);
        n.run = null;
        n.layout = null;
    }
}

// ── composition ───────────────────────────────────────────────────────────

fn mix(a: u64, b: u64) u64 {
    var h = a ^ (b +% 0x9e3779b97f4a7c15 +% (a << 6) +% (a >> 2));
    h = (h ^ (h >> 30)) *% 0xbf58476d1ce4e5b9;
    h = (h ^ (h >> 27)) *% 0x94d049bb133111eb;
    return h ^ (h >> 31);
}

/// The next element's identity follows `k` instead of its position (list items).
pub fn key(u: *Ui, k: anytype) void {
    const v: u64 = switch (@typeInfo(@TypeOf(k))) {
        .int, .comptime_int => @intCast(k),
        .pointer => std.hash.Wyhash.hash(0, k),
        else => @compileError("key: integer or string"),
    };
    u.pending_key = v;
}

fn add(u: *Ui, kind: Kind, m: Modifier) u32 {
    const pi = u.stack.items[u.stack.items.len - 1];
    const parent = &u.nodes.items[pi];
    const local = if (u.pending_key) |k| mix(k, 0xabcdef) else parent.count;
    u.pending_key = null;
    const id = mix(parent.id, local);
    parent.count += 1;
    const i: u32 = @intCast(u.nodes.items.len);
    u.nodes.append(u.gpa, .{ .id = id, .kind = kind, .m = m, .parent = pi }) catch @panic("oom");
    if (m.text_input and u.focus_next_input) {
        u.focus = id;
        u.focus_next_input = false;
    }
    const p = &u.nodes.items[pi];
    if (p.last == none) p.first = i else u.nodes.items[p.last].next = i;
    p.last = i;
    return i;
}

/// An open container; `end` closes it (use `defer scope.end()`).
pub const Scope = struct {
    ui: *Ui,
    node: u32,
    /// What the pointer did to it (when the modifier is interactive).
    interaction: Interaction,

    pub fn end(s: Scope) void {
        const top = s.ui.stack.pop().?;
        std.debug.assert(top == s.node); // scopes end in reverse order
    }

    /// Set the background once the interaction is known (hover/press states).
    pub fn background(s: Scope, c: [4]f32) void {
        s.ui.nodes.items[s.node].m.fill = .{ .color = c };
    }
};

pub const RowOptions = struct { spacing: f32 = 0, arrangement: Arrangement = .start, cross: Align = .center };
pub const ColumnOptions = struct { spacing: f32 = 0, arrangement: Arrangement = .start, cross: Align = .start };
pub const BoxOptions = struct { content_align: [2]Align = .{ .start, .start } };

fn open(u: *Ui, kind: Kind, m: Modifier) Scope {
    const i = u.add(kind, m);
    u.stack.append(u.gpa, i) catch @panic("oom");
    return .{ .ui = u, .node = i, .interaction = if (m.interactive) u.interactionOf(u.nodes.items[i].id) else .{} };
}

pub fn row(u: *Ui, m: Modifier, o: RowOptions) Scope {
    const s = u.open(.row, m);
    const n = &u.nodes.items[s.node];
    n.spacing = o.spacing;
    n.arrangement = o.arrangement;
    n.cross = o.cross;
    return s;
}

pub fn column(u: *Ui, m: Modifier, o: ColumnOptions) Scope {
    const s = u.open(.column, m);
    const n = &u.nodes.items[s.node];
    n.spacing = o.spacing;
    n.arrangement = o.arrangement;
    n.cross = o.cross;
    return s;
}

pub fn box(u: *Ui, m: Modifier, o: BoxOptions) Scope {
    const s = u.open(.box, m);
    u.nodes.items[s.node].content_align = o.content_align;
    return s;
}

pub const ScrollOptions = struct {
    spacing: f32 = 0,
    cross: Align = .start,
    /// Logical units per wheel step.
    step: f32 = 48,
};

/// A column whose content can be taller than it: wheel scrolls, the scrollbar on the
/// right edge can be dragged, content outside is clipped (and can't be clicked).
/// `state` gives access (reveal, offset) — e.g. `s.state.reveal(y, h)`.
pub fn scrollColumn(u: *Ui, m: Modifier, o: ScrollOptions) ScrollScope {
    return u.scrollable(.column, m, o);
}

/// A row that scrolls horizontally (wheel scrolls it; bar along the bottom).
pub fn scrollRow(u: *Ui, m: Modifier, o: ScrollOptions) ScrollScope {
    return u.scrollable(.row, m, o);
}

pub const ScrollScope = struct {
    scope: Scope,
    state: *ScrollState,
    pub fn end(s: ScrollScope) void {
        s.scope.end();
    }
};

fn scrollable(u: *Ui, kind: Kind, m: Modifier, o: ScrollOptions) ScrollScope {
    const s = u.open(kind, m.clipped().hoverable());
    const n = &u.nodes.items[s.node];
    n.spacing = o.spacing;
    n.cross = o.cross;
    const st = u.remember(ScrollState, .{ .horizontal = kind == .row });
    u.nodes.items[s.node].scroll = st;
    const it = s.interaction;
    // The wheel anywhere over it scrolls it (whatever's under the pointer inside
    // — not an overlay over it, a dialog) — but Ctrl+wheel is for zooming.
    const over = if (u.hover) |hv| u.contains(it.id, hv) else false;
    const wheel = if (st.horizontal) u.scroll_x else u.scroll;
    // Wheel values are surface pixels (Wayland: ~15 per notch): a notch is one
    // step; a touchpad's small deltas scroll smoothly by fractions of one.
    if (over and !u.wheel_mods.ctrl) st.offset += wheel / wheel_notch * o.step;
    // Scrollbar drag: press within the bar's strip, then the thumb follows.
    const along = if (st.horizontal) it.pointer[0] else it.pointer[1];
    const across = if (st.horizontal) it.rect.h - it.pointer[1] else it.rect.w - it.pointer[0];
    // The strip is grabbed even where a child covers it (a slider): the press
    // becomes the container's.
    const began_inside = if (u.began) |b| u.contains(it.id, b) else false;
    if (began_inside and across >= 0 and across <= 12 and st.content > st.viewport) {
        st.grab = 0;
        u.active = it.id;
        u.began = it.id;
    }
    if (st.grab != null) {
        if (u.active != it.id) st.grab = null else {
            const len = @max(24, st.viewport * st.viewport / @max(1, st.content));
            st.offset = std.math.clamp((along - len / 2) / @max(1, st.viewport - len), 0, 1) * st.max();
        }
    }
    st.offset = std.math.clamp(st.offset, 0, st.max());
    return .{ .scope = s, .state = st };
}

/// A vertical list of `count` rows, each `row_height` tall, composing only the rows
/// in view (plus a little margin): iterate `range()`, key each row by its index.
pub fn lazyColumn(u: *Ui, m: Modifier, count: usize, row_height: f32) Lazy {
    const sc = u.scrollColumn(m, .{});
    const st = sc.state;
    const view = if (st.viewport > 0) st.viewport else u.size[1];
    const first: usize = @intFromFloat(@max(0, @floor(st.offset / row_height) - 2));
    const last: usize = @min(count, @as(usize, @intFromFloat(@ceil((st.offset + view) / row_height) + 2)));
    const lo = @min(first, last);
    u.spacer(Modifier.init().height(@as(f32, @floatFromInt(lo)) * row_height));
    return .{ .scroll = sc, .first = lo, .last = last, .count = count, .row_height = row_height };
}

pub const Lazy = struct {
    scroll: ScrollScope,
    first: usize,
    last: usize,
    count: usize,
    row_height: f32,

    pub fn range(l: Lazy) struct { i: usize, end: usize } {
        return .{ .i = l.first, .end = l.last };
    }
    pub fn end(l: Lazy) void {
        l.scroll.scope.ui.spacer(Modifier.init().height(@as(f32, @floatFromInt(l.count - l.last)) * l.row_height));
        l.scroll.end();
    }
};

/// Text (copied for this frame).
pub fn text(u: *Ui, m: Modifier, s: []const u8, style: TextStyle) Interaction {
    const i = u.add(.text, m);
    const n = &u.nodes.items[i];
    n.str = u.arena.allocator().dupe(u8, s) catch @panic("oom");
    n.style = style;
    return if (m.interactive) u.interactionOf(n.id) else .{};
}

/// Formatted text.
pub fn textf(u: *Ui, m: Modifier, style: TextStyle, comptime f: []const u8, args: anytype) void {
    const s = std.fmt.allocPrint(u.arena.allocator(), f, args) catch @panic("oom");
    _ = u.text(m, s, style);
}

/// An icon: SVG bytes (e.g. `icons.play`), single color, `size` logical units
/// square, drawn in `color` (default on_surface).
pub const Icon = []const u8;

pub fn icon(u: *Ui, m: Modifier, svg: Icon, size: f32, color: ?[4]f32) Interaction {
    const pic = u.iconPicture(svg, size);
    const i = u.add(.picture, m.size(size, size));
    u.nodes.items[i].picture = .{ .pic = pic, .frame = 0, .tint = .{ 1, 1, 1, 1 }, .color = color orelse u.theme.colors.on_surface };
    return if (m.interactive) u.interactionOf(u.nodes.items[i].id) else .{};
}

/// Icon pictures, one per (SVG, logical size) — shared by every place showing it;
/// dropped (GPU image retired) after `icon_idle_frames` frames unused.
const IconKey = struct { svg: usize, size: u32 };
const IconEntry = struct { pic: vec.Picture, used: u64 };
const icon_idle_frames = 600;

fn iconPicture(u: *Ui, svg: Icon, size: f32) *vec.Picture {
    const k: IconKey = .{ .svg = @intFromPtr(svg.ptr), .size = @bitCast(size) };
    const g = u.icons.getOrPut(u.gpa, k) catch @panic("oom");
    if (!g.found_existing) {
        const e = u.gpa.create(IconEntry) catch @panic("oom");
        e.* = .{ .pic = vec.Picture.init(u.gpa, svg, .svg) catch |err| std.debug.panic("icon SVG: {t}", .{err}), .used = u.frame };
        g.value_ptr.* = e;
    }
    g.value_ptr.*.used = u.frame;
    return &g.value_ptr.*.pic;
}

/// Free every GPU picture the UI owns (icons). Before deinit, the GPU idle.
pub fn releasePictures(u: *Ui, ctx: *const gpu.Context, heap: *gpu.Heap) void {
    var it = u.icons.valueIterator();
    while (it.next()) |e| {
        e.*.pic.deinit(ctx, heap);
        u.gpa.destroy(e.*);
    }
    u.icons.clearRetainingCapacity();
}

pub fn spacer(u: *Ui, m: Modifier) void {
    _ = u.add(.spacer, m);
}

/// Custom drawing in the element's rect (give it a size or weight).
pub fn canvas(u: *Ui, m: Modifier, c: Canvas) Interaction {
    const i = u.add(.canvas, m);
    u.nodes.items[i].canvas = c;
    return if (m.interactive) u.interactionOf(u.nodes.items[i].id) else .{};
}

/// Memory valid until the end of this frame (draw data for canvases).
pub fn frameAllocator(u: *Ui) std.mem.Allocator {
    return u.arena.allocator();
}

pub const VectorOptions = struct {
    /// Solid paints take this color (single-color icons drawn in currentColor).
    tint: ?[4]f32 = null,
};

/// An SVG (or a still Lottie frame) — size it with the modifier (wrap = the
/// document's own size). One Picture per place it's shown (it caches one size).
pub fn vector(u: *Ui, m: Modifier, pic: *vec.Picture, o: VectorOptions) Interaction {
    return u.addPicture(m, pic, 0, o.tint);
}

pub const LottieOptions = struct {
    playing: bool = true,
    loop: bool = true,
    speed: f32 = 1,
    tint: ?[4]f32 = null,
};

/// A Lottie animation playing from when it was first composed (time remembered at
/// this element); keeps frames coming while it plays.
pub fn lottie(u: *Ui, m: Modifier, pic: *vec.Picture, o: LottieOptions) Interaction {
    const State = struct { t: f32 = 0, last: i64 = 0 };
    const st = u.remember(State, .{ .last = u.now });
    if (o.playing) {
        st.t += @as(f32, @floatFromInt(u.now - st.last)) / std.time.ns_per_s * o.speed;
        u.animating = true;
    }
    st.last = u.now;
    const frames = pic.frames();
    const dur = pic.duration();
    var frame: f32 = if (dur > 0) st.t / dur * frames else 0;
    frame = if (o.loop) @mod(frame, @max(1, frames)) else @min(frame, @max(0, frames - 1));
    return u.addPicture(m, pic, @floor(frame), o.tint);
}

fn addPicture(u: *Ui, m: Modifier, pic: *vec.Picture, frame: f32, tint: ?[4]f32) Interaction {
    var mm = m;
    const ds = pic.docSize();
    if (mm.size_w == .wrap) mm.size_w = .{ .fixed = ds[0] };
    if (mm.size_h == .wrap) mm.size_h = .{ .fixed = ds[1] };
    const i = u.add(.picture, mm);
    u.nodes.items[i].picture = .{ .pic = pic, .frame = frame, .tint = tint };
    return if (m.interactive) u.interactionOf(u.nodes.items[i].id) else .{};
}

/// After `end`, before drawing: render every picture this frame shows at its laid
/// out pixel size (outside a render pass; the heap bound on `cmd`).
pub fn renderPictures(u: *Ui, r: *vec.Renderer, ctx: *const gpu.Context, heap: *gpu.Heap, rec: *gpu.Recorder, cmd: gpu.vk.CommandBufferProxy) void {
    for (u.nodes.items) |n| if (n.picture) |pc| {
        const w: u32 = @intFromFloat(@max(1, @round(n.rect.w * u.scale)));
        const h: u32 = @intFromFloat(@max(1, @round(n.rect.h * u.scale)));
        pc.pic.update(r, ctx, heap, rec, cmd, .{ w, h }, pc.frame, pc.tint) catch |e| std.log.scoped(.ui).err("vector render: {t}", .{e});
    };
    // Icons unused for a while: retire their images.
    var it = u.icons.iterator();
    var dead: [16]IconKey = undefined;
    var n_dead: usize = 0;
    while (it.next()) |e| if (u.frame - e.value_ptr.*.used > icon_idle_frames and n_dead < dead.len) {
        dead[n_dead] = e.key_ptr.*;
        n_dead += 1;
    };
    for (dead[0..n_dead]) |k| {
        const e = u.icons.fetchRemove(k).?.value;
        e.pic.retire(ctx, heap, rec);
        if (e.pic.source == .doc) e.pic.source.doc.deinit();
        u.gpa.destroy(e);
    }
}

/// Identity of the element being composed right now (the innermost open scope).
fn scopeNode(u: *Ui) *Node {
    return &u.nodes.items[u.stack.items[u.stack.items.len - 1]];
}

/// State kept at this position across frames: `init` on first composition, the same
/// pointer while the element keeps being composed, dropped when it isn't.
pub fn remember(u: *Ui, comptime T: type, init_value: T) *T {
    const n = u.scopeNode();
    const id = mix(mix(n.id, 0x5eed), n.remembers);
    n.remembers += 1;
    const g = u.slots.getOrPut(u.gpa, id) catch @panic("oom");
    const kind: [*:0]const u8 = @typeName(T);
    if (g.found_existing and g.value_ptr.kind != kind) {
        // Something else was composed here before (the tree's shape changed):
        // its state goes; this element starts fresh.
        u.gpa.free(g.value_ptr.bytes);
    }
    if (!g.found_existing or g.value_ptr.kind != kind) {
        const bytes = u.gpa.alignedAlloc(u8, .@"16", @max(1, @sizeOf(T))) catch @panic("oom");
        g.value_ptr.* = .{ .bytes = bytes, .frame = u.frame, .kind = kind };
        @as(*T, @ptrCast(@alignCast(bytes.ptr))).* = init_value;
    }
    g.value_ptr.frame = u.frame;
    return @ptrCast(@alignCast(g.value_ptr.bytes.ptr));
}

/// A value easing toward `target` over `ms` (cubic ease-out), restarting whenever
/// the target changes. Requests frames while it moves.
pub fn animate(u: *Ui, target: f32, ms: f32) f32 {
    const A = struct { from: f32, to: f32, start: i64, value: f32 };
    const a = u.remember(A, .{ .from = target, .to = target, .start = u.now, .value = target });
    if (a.to != target) a.* = .{ .from = a.value, .to = target, .start = u.now, .value = a.value };
    const t = std.math.clamp(@as(f32, @floatFromInt(u.now - a.start)) / (ms * std.time.ns_per_ms), 0, 1);
    const e = geom.Easing.out_cubic.apply(t);
    a.value = a.from + (a.to - a.from) * e;
    if (t < 1) u.animating = true;
    return a.value;
}

fn interactionOf(u: *Ui, id: u64) Interaction {
    var r: Interaction = .{
        .hovered = u.hover == id,
        .pressed = u.active == id,
        .clicked = u.clicked == id,
        .double_clicked = u.double_clicked == id,
        .began = u.began == id,
        .released = u.released == id,
        .scroll = if (u.hover == id) u.scroll else 0,
        .scroll_x = if (u.hover == id) u.scroll_x else 0,
        .hover_ns = if (u.hover == id) u.now - u.hover_since else 0,
        .focused = u.focus == id,
        .escaped = u.escaped == id,
        .id = id,
    };
    if (u.targetOf(id)) |t| {
        r.rect = t.rect;
        if (u.pointer) |p| {
            r.pointer = .{ p[0] - t.rect.x, p[1] - t.rect.y };
            r.fraction = .{ std.math.clamp(r.pointer[0] / @max(1, t.rect.w), 0, 1), std.math.clamp(r.pointer[1] / @max(1, t.rect.h), 0, 1) };
        }
    }
    return r;
}

// ── measure & place ───────────────────────────────────────────────────────

const Constraints = struct { max_w: f32, max_h: f32 };

/// Outer size including margin, given what the parent offers.
fn measure(u: *Ui, i: u32, c: Constraints) [2]f32 {
    var n = &u.nodes.items[i];
    const m = n.m;
    const avail_w = c.max_w - m.outer.horizontal();
    const avail_h = c.max_h - m.outer.vertical();
    const fixed_w: ?f32 = switch (m.size_w) {
        .fixed => |v| v,
        .fill => |f| if (std.math.isFinite(avail_w)) avail_w * f else null,
        .wrap => null,
    };
    const fixed_h: ?f32 = switch (m.size_h) {
        .fixed => |v| v,
        .fill => |f| if (std.math.isFinite(avail_h)) avail_h * f else null,
        .wrap => null,
    };
    const inner: Constraints = .{
        .max_w = @max(0, @min(fixed_w orelse avail_w, m.max_width) - m.inner.horizontal()),
        .max_h = @max(0, @min(fixed_h orelse avail_h, m.max_height) - m.inner.vertical()),
    };
    var content_c = inner;
    if (n.scroll) |st| {
        if (st.horizontal) content_c.max_w = std.math.inf(f32) else content_c.max_h = std.math.inf(f32);
    }
    const content = u.measureContent(i, content_c);
    n = &u.nodes.items[i];
    var w = fixed_w orelse (content[0] + m.inner.horizontal());
    var h = fixed_h orelse (content[1] + m.inner.vertical());
    w = std.math.clamp(w, m.min_width, @max(m.min_width, @min(m.max_width, @max(0, avail_w))));
    h = std.math.clamp(h, m.min_height, @max(m.min_height, @min(m.max_height, @max(0, avail_h))));
    n.size = .{ w, h };
    if (n.scroll) |st| {
        st.content = if (st.horizontal) content[0] else content[1];
        st.viewport = if (st.horizontal) w - m.inner.horizontal() else h - m.inner.vertical();
        st.offset = std.math.clamp(st.offset, 0, st.max());
    }
    return .{ w + m.outer.horizontal(), h + m.outer.vertical() };
}

fn measureContent(u: *Ui, i: u32, c: Constraints) [2]f32 {
    const n = &u.nodes.items[i];
    switch (n.kind) {
        .spacer, .canvas, .picture => return .{ 0, 0 },
        .text => {
            const size = n.style.size orelse u.theme.typeSize(n.style.face);
            const f = u.font(n.style.face, size);
            n.font = f;
            const line_h = f.lineHeight() / u.scale;
            if (n.style.wrap and std.math.isFinite(c.max_w)) {
                const l = txt.Layout.init(u.gpa, f, n.str, c.max_w * u.scale) catch @panic("oom");
                n.layout = l;
                var widest: f32 = 0;
                for (l.lines) |ln| widest = @max(widest, ln.width);
                return .{ widest / u.scale, l.height / u.scale };
            }
            var r = u.shapeCached(f, n.str);
            if (n.style.overflow == .ellipsis and std.math.isFinite(c.max_w) and r.advance / u.scale > c.max_w + 0.5) {
                n.str = u.ellipsize(f, n.str, c.max_w * u.scale);
                r = u.shapeCached(f, n.str);
            }
            n.run = r;
            return .{ r.advance / u.scale, line_h };
        },
        .box => {
            var w: f32 = 0;
            var h: f32 = 0;
            var ch = n.first;
            while (ch != none) : (ch = u.nodes.items[ch].next) {
                // Floating content (tooltips, bubbles) isn't bound by its anchor's size.
                const s = u.measure(ch, if (u.nodes.items[ch].m.float_centered) .{ .max_w = std.math.inf(f32), .max_h = std.math.inf(f32) } else c);
                if (u.nodes.items[ch].m.floating) continue;
                w = @max(w, s[0]);
                h = @max(h, s[1]);
            }
            return .{ w, h };
        },
        .row, .column => return u.measureLinear(i, c, n.kind == .row),
    }
}

/// Row/Column: unweighted children first, then the leftover split by weight.
fn measureLinear(u: *Ui, i: u32, c: Constraints, horizontal: bool) [2]f32 {
    const main_max = if (horizontal) c.max_w else c.max_h;
    const n0 = u.nodes.items[i];
    const flow = u.flowCount(i);
    var used: f32 = n0.spacing * @as(f32, @floatFromInt(@max(1, flow) - 1));
    var cross: f32 = 0;
    var total_weight: f32 = 0;
    var ch = n0.first;
    while (ch != none) : (ch = u.nodes.items[ch].next) {
        const m = u.nodes.items[ch].m;
        if (m.floating) {
            _ = u.measure(ch, if (m.float_centered) .{ .max_w = std.math.inf(f32), .max_h = std.math.inf(f32) } else c);
            continue;
        }
        if (m.weight > 0) {
            total_weight += m.weight;
            continue;
        }
        const left = @max(0, main_max - used);
        const s = u.measure(ch, if (horizontal) .{ .max_w = left, .max_h = c.max_h } else .{ .max_w = c.max_w, .max_h = left });
        used += if (horizontal) s[0] else s[1];
        cross = @max(cross, if (horizontal) s[1] else s[0]);
    }
    if (total_weight > 0) {
        const leftover = if (std.math.isFinite(main_max)) @max(0, main_max - used) else 0;
        ch = n0.first;
        while (ch != none) : (ch = u.nodes.items[ch].next) {
            const node = &u.nodes.items[ch];
            if (node.m.weight == 0 or node.m.floating) continue;
            const share = leftover * node.m.weight / total_weight;
            // A weighted child gets exactly its share along the main axis.
            var m = node.m;
            if (horizontal) m.size_w = .{ .fixed = share - m.outer.horizontal() } else m.size_h = .{ .fixed = share - m.outer.vertical() };
            node.m = m;
            const s = u.measure(ch, .{ .max_w = if (horizontal) share else c.max_w, .max_h = if (horizontal) c.max_h else share });
            used += if (horizontal) s[0] else s[1];
            cross = @max(cross, if (horizontal) s[1] else s[0]);
        }
    }
    return if (horizontal) .{ used, cross } else .{ cross, used };
}

/// A floating child: at the content origin, or centered on it (float_centered).
/// Kept inside the window (with its offset): a tooltip at an edge slides in.
fn placeFloating(u: *Ui, ch: u32, inner: Rect) void {
    const c = u.nodes.items[ch];
    const ow = c.size[0] + c.m.outer.horizontal();
    const oh = c.size[1] + c.m.outer.vertical();
    var x = if (c.m.float_centered) inner.x + (inner.w - ow) / 2 else inner.x;
    var y = if (c.m.float_centered) inner.y + (inner.h - oh) / 2 else inner.y;
    const m = 4; // margin from the window's edge
    if (u.size[0] > ow + 2 * m) x = std.math.clamp(x + c.m.offset[0], m, u.size[0] - ow - m) - c.m.offset[0];
    if (u.size[1] > oh + 2 * m) y = std.math.clamp(y + c.m.offset[1], m, u.size[1] - oh - m) - c.m.offset[1];
    u.place(ch, x, y);
}

/// Children that take space (not floating).
fn flowCount(u: *const Ui, i: u32) u32 {
    var k: u32 = 0;
    var ch = u.nodes.items[i].first;
    while (ch != none) : (ch = u.nodes.items[ch].next) k += @intFromBool(!u.nodes.items[ch].m.floating);
    return k;
}

/// The longest prefix of `s` (at codepoint boundaries) that fits `max_px` with "…"
/// appended (binary search over the prefix length; shaped with the real font).
fn ellipsize(u: *Ui, f: *txt.Font, s: []const u8, max_px: f32) []const u8 {
    const a = u.arena.allocator();
    var bounds: std.ArrayList(usize) = .empty;
    var it = (std.unicode.Utf8View.init(s) catch return s).iterator();
    while (it.nextCodepointSlice()) |cs| bounds.append(a, @intFromPtr(cs.ptr) - @intFromPtr(s.ptr) + cs.len) catch @panic("oom");
    var lo: usize = 0;
    var hi: usize = bounds.items.len;
    var best: []const u8 = "…";
    while (lo < hi) {
        const mid = (lo + hi + 1) / 2;
        const cand = std.mem.concat(a, u8, &.{ std.mem.trimEnd(u8, s[0..bounds.items[mid - 1]], " "), "…" }) catch @panic("oom");
        const r = u.shapeCached(f, cand);
        if (r.advance <= max_px) {
            best = cand;
            lo = mid;
        } else hi = mid - 1;
    }
    return best;
}

/// Positions: `x`,`y` is where the node's margin box starts.
fn place(u: *Ui, i: u32, x: f32, y: f32) void {
    const n = &u.nodes.items[i];
    n.rect = .{ .x = x + n.m.outer.left, .y = y + n.m.outer.top, .w = n.size[0], .h = n.size[1] };
    var inner: Rect = .{ .x = n.rect.x + n.m.inner.left, .y = n.rect.y + n.m.inner.top, .w = n.rect.w - n.m.inner.horizontal(), .h = n.rect.h - n.m.inner.vertical() };
    if (n.scroll) |st| {
        // Children laid out over the whole content, shifted by the offset.
        if (st.horizontal) {
            inner.x -= st.offset;
            inner.w = @max(inner.w, st.content);
        } else {
            inner.y -= st.offset;
            inner.h = @max(inner.h, st.content);
        }
    }
    switch (n.kind) {
        .box => {
            var ch = n.first;
            while (ch != none) : (ch = u.nodes.items[ch].next) {
                const c = u.nodes.items[ch];
                if (c.m.floating) {
                    u.placeFloating(ch, inner);
                    continue;
                }
                const ow = c.size[0] + c.m.outer.horizontal();
                const oh = c.size[1] + c.m.outer.vertical();
                u.place(ch, inner.x + geom.alignOffset(n.content_align[0], inner.w - ow), inner.y + geom.alignOffset(n.content_align[1], inner.h - oh));
            }
        },
        .row, .column => u.placeLinear(i, inner, n.kind == .row),
        else => {},
    }
}


fn placeLinear(u: *Ui, i: u32, inner: Rect, horizontal: bool) void {
    const n = u.nodes.items[i];
    var total: f32 = 0;
    var ch = n.first;
    while (ch != none) : (ch = u.nodes.items[ch].next) {
        const c = u.nodes.items[ch];
        if (c.m.floating) continue;
        total += if (horizontal) c.size[0] + c.m.outer.horizontal() else c.size[1] + c.m.outer.vertical();
    }
    const count: f32 = @floatFromInt(u.flowCount(i));
    const main = if (horizontal) inner.w else inner.h;
    const free = @max(0, main - total - n.spacing * @max(0, count - 1));
    var pos: f32 = 0;
    var gap = n.spacing;
    switch (n.arrangement) {
        .start => {},
        .center => pos = free / 2,
        .end => pos = free,
        .space_between => gap += if (count > 1) free / (count - 1) else 0,
        .space_evenly => {
            gap += free / (count + 1);
            pos = free / (count + 1);
        },
    }
    ch = n.first;
    while (ch != none) : (ch = u.nodes.items[ch].next) {
        const c = u.nodes.items[ch];
        if (c.m.floating) {
            u.placeFloating(ch, inner);
            continue;
        }
        const ow = c.size[0] + c.m.outer.horizontal();
        const oh = c.size[1] + c.m.outer.vertical();
        if (horizontal) {
            u.place(ch, inner.x + pos, inner.y + geom.alignOffset(n.cross, inner.h - oh));
            pos += ow + gap;
        } else {
            u.place(ch, inner.x + geom.alignOffset(n.cross, inner.w - ow), inner.y + pos);
            pos += oh + gap;
        }
    }
}

/// The rect an element got last frame (by the Scope it was opened with this frame is
/// not laid out yet — use this for drawing decisions that need sizes).
/// The primary button went down this frame outside `s` (as laid out last frame).
pub fn pressedOutside(u: *const Ui, s: Scope) bool {
    if (!u.pressed_now) return false;
    const p = u.pointer orelse return true;
    return !s.interaction.rect.contains(p[0], p[1]);
}

pub fn rectOf(u: *const Ui, s: Scope) Rect {
    return u.nodes.items[s.node].rect;
}

// ── draw ──────────────────────────────────────────────────────────────────

/// Drawing into a quad batch, in logical units (scaled to pixels here).
pub const Painter = struct {
    quads: *gpu.Quads,
    atlas: *txt.Atlas,
    scale: f32,
    alpha: f32 = 1,

    fn fade(p: Painter, c: [4]f32) [4]f32 {
        const a = p.alpha;
        return .{ c[0] * a, c[1] * a, c[2] * a, c[3] * a };
    }

    /// Straight sRGB color.
    pub fn rect(p: Painter, r: Rect, color: [4]f32, radius: f32) void {
        const c = p.fade(gpu.color.premultiply(color));
        const rad = @min(radius, @min(r.w, r.h) / 2);
        p.quads.rect(r.x * p.scale, r.y * p.scale, r.w * p.scale, r.h * p.scale, c, rad * p.scale) catch {};
    }

    /// A segment `width` units wide, round caps, antialiased (straight sRGB color).
    pub fn line(p: Painter, x0: f32, y0: f32, x1: f32, y1: f32, width: f32, color: [4]f32) void {
        p.quads.line(x0 * p.scale, y0 * p.scale, x1 * p.scale, y1 * p.scale, width * p.scale, p.fade(gpu.color.premultiply(color))) catch {};
    }

    /// Connected segments through `pts` (round joins from the caps).
    pub fn polyline(p: Painter, pts: []const [2]f32, width: f32, color: [4]f32) void {
        if (pts.len < 2) return;
        for (pts[0 .. pts.len - 1], pts[1..]) |a, b| p.line(a[0], a[1], b[0], b[1], width, color);
    }

    /// A sampled heap image (linear-light, premultiplied) filling `r`; `uv` the
    /// part of it shown (u0, v0, u1, v1), `radius` its corners.
    pub fn image(p: Painter, r: Rect, texture: u32, uv: [4]f32, radius: f32) void {
        const a = p.alpha;
        const rad = @min(radius, @min(r.w, r.h) / 2);
        p.quads.add(.{ .rect = .{ r.x * p.scale, r.y * p.scale, r.w * p.scale, r.h * p.scale }, .uv = uv, .color = .{ a, a, a, a }, .radius = rad * p.scale, .texture = texture, .sampler = p.quads.heap.linear, .mode = .image }) catch {};
    }

    /// A rectangle's outline, `width` wide, inside `r`.
    pub fn outline(p: Painter, r: Rect, color: [4]f32, width: f32) void {
        const h = width / 2;
        p.line(r.x + h, r.y + h, r.x + r.w - h, r.y + h, width, color);
        p.line(r.x + r.w - h, r.y + h, r.x + r.w - h, r.y + r.h - h, width, color);
        p.line(r.x + r.w - h, r.y + r.h - h, r.x + h, r.y + r.h - h, width, color);
        p.line(r.x + h, r.y + r.h - h, r.x + h, r.y + h, width, color);
    }

    pub fn gradient(p: Painter, r: Rect, top: [4]f32, bottom: [4]f32) void {
        p.quads.gradient(r.x * p.scale, r.y * p.scale, r.w * p.scale, r.h * p.scale, p.fade(gpu.color.premultiply(top)), p.fade(gpu.color.premultiply(bottom))) catch {};
    }
};


/// Emit the frame into `quads` (glyphs through `atlas`); the caller draws the batch.
pub fn draw(u: *Ui, quads: *gpu.Quads, atlas: *txt.Atlas) void {
    if (u.nodes.items.len == 0) return;
    u.drawNode(0, .{ .quads = quads, .atlas = atlas, .scale = u.scale }, .{ 0, 0 });
}

fn drawNode(u: *Ui, i: u32, parent: Painter, origin: [2]f32) void {
    const n = &u.nodes.items[i];
    var p = parent;
    p.alpha *= n.m.alpha;
    if (p.alpha <= 0.001) return;
    const o = .{ origin[0] + n.m.offset[0], origin[1] + n.m.offset[1] };
    const r: Rect = .{ .x = n.rect.x + o[0], .y = n.rect.y + o[1], .w = n.rect.w, .h = n.rect.h };
    if (n.m.elevation > 0) {
        const e = n.m.elevation;
        const rad = @min(n.m.radius, @min(r.w, r.h) / 2);
        p.quads.shadow(r.x * u.scale, (r.y + e * 0.4) * u.scale, r.w * u.scale, r.h * u.scale, rad * u.scale, e * 1.2 * u.scale, p.fade(.{ 0, 0, 0, 0.45 })) catch {};
    }
    if (n.m.border) |b| p.rect(r, b.color, n.m.radius);
    // Focus ring (keyboard focus): an outline just outside the element (never a
    // fill: what's under or in it stays visible).
    if (u.focus == n.id) p.outline(.{ .x = r.x - 3, .y = r.y - 3, .w = r.w + 6, .h = r.h + 6 }, u.theme.colors.primary, 2);
    const body: Rect = if (n.m.border) |b| .{ .x = r.x + b.width, .y = r.y + b.width, .w = r.w - 2 * b.width, .h = r.h - 2 * b.width } else r;
    switch (n.m.fill) {
        .none => {},
        .color => |c| p.rect(body, c, n.m.radius),
        .vertical => |g| p.gradient(body, g.top, g.bottom),
    }
    const inner: Rect = .{ .x = r.x + n.m.inner.left, .y = r.y + n.m.inner.top, .w = r.w - n.m.inner.horizontal(), .h = r.h - n.m.inner.vertical() };
    switch (n.kind) {
        .text => u.drawText(n, p, inner),
        .canvas => if (n.canvas) |c| c.draw(c.ctx, p, inner),
        .picture => if (n.picture) |pc| if (pc.pic.sampled) |slot| {
            // On whole pixels at the image's own size (renderPictures rounds the
            // same way): 1:1 texels, no resampling blur.
            const pw = @max(1, @round(inner.w * u.scale));
            const ph = @max(1, @round(inner.h * u.scale));
            p.quads.add(.{
                .rect = .{ @round(inner.x * u.scale + (inner.w * u.scale - pw) / 2), @round(inner.y * u.scale + (inner.h * u.scale - ph) / 2), pw, ph },
                .color = if (pc.color) |c| gpu.color.srgbToLinear(p.fade(gpu.color.premultiply(c))) else .{ p.alpha, p.alpha, p.alpha, p.alpha },
                .texture = slot.slot(),
                .sampler = p.quads.heap.linear,
                .mode = .image,
            }) catch {};
        },
        else => {},
    }
    const prev = if (n.m.clip) p.quads.pushClip(r.scale(u.scale), @min(n.m.radius, @min(r.w, r.h) / 2) * u.scale) else null;
    var ch = n.first;
    while (ch != none) : (ch = u.nodes.items[ch].next) u.drawNode(ch, p, o);
    if (n.scroll) |st| drawScrollbar(p, r, st.*, u.theme.colors.on_surface);
    if (prev) |c| p.quads.popClip(c);
}

/// A thin bar along the scrolling edge, only when the content overflows.
fn drawScrollbar(p: Painter, r: Rect, s: ScrollState, color: [4]f32) void {
    if (s.content <= s.viewport + 0.5) return;
    const len = @max(24, s.viewport * s.viewport / s.content);
    const pos = (s.viewport - len) * (s.offset / s.max());
    const c: [4]f32 = .{ color[0], color[1], color[2], if (s.grab != null) 0.7 else 0.35 };
    if (s.horizontal) p.rect(.{ .x = r.x + pos, .y = r.y + r.h - 6, .w = len, .h = 4 }, c, 2) else p.rect(.{ .x = r.x + r.w - 6, .y = r.y + pos, .w = 4, .h = len }, c, 2);
}

fn drawText(u: *Ui, n: *Node, p: Painter, inner: Rect) void {
    const f = n.font.?;
    const color = p.fade(n.style.color orelse u.theme.colors.on_surface);
    const outline: ?[4]f32 = if (n.style.outline) |c| p.fade(c) else null;
    const k = u.scale;
    const Emit = struct {
        fn run(pp: Painter, ff: *txt.Font, r: txt.Font.Run, x: f32, y: f32, col: [4]f32, ol: ?[4]f32, kk: f32) void {
            if (ol) |oc| for ([_][2]f32{ .{ -1.5, 0 }, .{ 1.5, 0 }, .{ 0, -1.5 }, .{ 0, 1.5 }, .{ -1, -1 }, .{ 1, -1 }, .{ -1, 1 }, .{ 1, 1 } }) |d| {
                txt.draw.run(pp.quads, pp.atlas, ff, r, x + d[0] * kk, y + d[1] * kk, oc) catch {};
            };
            txt.draw.run(pp.quads, pp.atlas, ff, r, x, y, col) catch {};
        }
    };
    if (n.layout) |l| {
        for (l.lines) |line| {
            const lx = inner.x * k + geom.alignOffset(n.style.align_lines, inner.w * k - line.width);
            for (line.runs) |pl| Emit.run(p, f, pl.run, @round(lx + pl.x), @round(inner.y * k + line.baseline), color, outline, k);
        }
    } else if (n.run) |r| {
        Emit.run(p, f, r, @round(inner.x * k), @round(inner.y * k + f.ascent()), color, outline, k);
    }
}

// ── tests (layout, identity, state, interaction; no GPU) ──────────────────

const testing = std.testing;

fn testUi() Ui {
    return Ui.init(testing.allocator, Theme.dark(@import("test_fonts").inter_regular));
}

test "row: fixed children, weight takes the rest, cross-axis centered" {
    var u = testUi();
    defer u.deinit();
    u.begin(.{ 300, 100 }, 1, 0);
    {
        const r = u.row(Modifier.init().fillMaxWidth().height(40).padding(.xy(10, 0)), .{ .spacing = 5 });
        defer r.end();
        u.spacer(Modifier.init().size(20, 20));
        u.spacer(Modifier.init().weighted(1).height(10));
        u.spacer(Modifier.init().size(30, 30));
    }
    u.end();
    const n = u.nodes.items;
    try testing.expectEqual(@as(f32, 300), n[1].rect.w);
    try testing.expectEqual(Rect{ .x = 10, .y = 10, .w = 20, .h = 20 }, n[2].rect);
    // 300 − 20 padding − 20 − 30 − 2×5 spacing = 220 for the weighted child.
    try testing.expectEqual(Rect{ .x = 35, .y = 15, .w = 220, .h = 10 }, n[3].rect);
    try testing.expectEqual(Rect{ .x = 260, .y = 5, .w = 30, .h = 30 }, n[4].rect);
}

test "column arrangement, box alignment, margin outside padding inside" {
    var u = testUi();
    defer u.deinit();
    u.begin(.{ 200, 200 }, 1, 0);
    {
        const b = u.box(Modifier.init().fillMaxSize(), .{ .content_align = .{ .center, .end } });
        defer b.end();
        const c = u.column(Modifier.init().margin(.all(5)).padding(.all(10)), .{ .spacing = 4, .cross = .center });
        defer c.end();
        u.spacer(Modifier.init().size(40, 10));
        u.spacer(Modifier.init().size(20, 10));
    }
    u.end();
    const n = u.nodes.items;
    // Column: content 40×24, + padding 20 → 60×44, centered horizontally, at the bottom
    // with its 5 margin.
    try testing.expectEqual(Rect{ .x = 70, .y = 151, .w = 60, .h = 44 }, n[2].rect);
    try testing.expectEqual(Rect{ .x = 80, .y = 161, .w = 40, .h = 10 }, n[3].rect);
    try testing.expectEqual(Rect{ .x = 90, .y = 175, .w = 20, .h = 10 }, n[4].rect);
}

test "text measures with the font; wrapping respects the width" {
    var u = testUi();
    defer u.deinit();
    u.begin(.{ 120, 400 }, 1, 0);
    {
        const c = u.column(Modifier.init().fillMaxWidth(), .{});
        defer c.end();
        _ = u.text(.{}, "Hello", .{ .size = 20 });
        _ = u.text(Modifier.init().fillMaxWidth(), "a fairly long sentence that must wrap", .{ .size = 20, .wrap = true });
    }
    u.end();
    const n = u.nodes.items;
    try testing.expect(n[2].rect.w > 30 and n[2].rect.w < 70);
    try testing.expect(n[3].rect.h > 2 * n[2].rect.h); // several lines
}

test "text that doesn't fit ends with an ellipsis and fits" {
    var u = testUi();
    defer u.deinit();
    u.begin(.{ 80, 40 }, 1, 0);
    _ = u.text(.{}, "a long label that cannot fit", .{ .size = 16 });
    u.end();
    const n = u.nodes.items[1];
    try testing.expect(std.mem.endsWith(u8, n.str, "…"));
    try testing.expect(n.rect.w <= 80);
}

test "remember: kept by position, keyed items follow their key, forgotten when gone" {
    var u = testUi();
    defer u.deinit();
    var keys_list = [_]u32{ 7, 9 };
    for (0..2) |frame| {
        u.begin(.{ 100, 100 }, 1, 0);
        {
            const c = u.column(.{}, .{});
            defer c.end();
            const counter = u.remember(u32, 0);
            counter.* += 1;
            try testing.expectEqual(@as(u32, @intCast(frame + 1)), counter.*);
            for (keys_list) |k| {
                u.key(k);
                const item = u.box(.{}, .{});
                defer item.end();
                const v = u.remember(u32, k * 100);
                if (frame == 1) try testing.expectEqual(k * 100, v.*); // its own state, despite reordering
            }
        }
        u.end();
        std.mem.swap(u32, &keys_list[0], &keys_list[1]); // reorder the list
    }
    const before = u.slots.count();
    u.begin(.{ 100, 100 }, 1, 0); // nothing composed
    u.end();
    try testing.expect(before == 3 and u.slots.count() == 0);
}

test "interaction: hover, press, click from last frame's layout; drag fraction" {
    var u = testUi();
    defer u.deinit();
    var clicks: u32 = 0;
    var last: Interaction = .{};
    const script = [_][]const Input{
        &.{}, // first frame: layout only
        &.{.{ .motion = .{ 50, 15 } }},
        &.{.{ .button = .{ .pressed = true } }},
        &.{ .{ .motion = .{ 75, 15 } }, .{ .button = .{ .pressed = false } } },
    };
    for (script) |events| {
        for (events) |e| u.feed(e);
        u.begin(.{ 200, 100 }, 1, 0);
        {
            const s = u.box(Modifier.init().size(100, 30).clickable(), .{});
            defer s.end();
            last = s.interaction;
            if (s.interaction.clicked) clicks += 1;
        }
        u.end();
    }
    try testing.expectEqual(@as(u32, 1), clicks);
    try testing.expect(last.hovered and last.released);
    try testing.expectEqual(@as(f32, 0.75), last.fraction[0]);
    try testing.expectEqual(Modifier.Cursor.pointer, u.cursor());
}

test "floating children take no space (a bubble can't move what's under it)" {
    var u = testUi();
    defer u.deinit();
    for (0..2) |frame| {
        u.begin(.{ 200, 200 }, 1, 0);
        {
            const col = u.column(.{}, .{});
            defer col.end();
            const holder = u.box(Modifier.init().fillMaxWidth(), .{});
            u.spacer(Modifier.init().height(20).fillMaxWidth());
            if (frame == 1) u.spacer(Modifier.init().size(60, 28).floatingOver().offsetBy(10, -34));
            holder.end();
            u.spacer(Modifier.init().size(10, 10));
        }
        u.end();
        const n = u.nodes.items;
        try testing.expectEqual(@as(f32, 20), n[2].rect.h); // holder unchanged by the bubble
        try testing.expectEqual(@as(f32, 20), n[n.len - 1].rect.y); // the next sibling didn't move
    }
}

test "animate eases toward a target and reports it is moving" {
    var u = testUi();
    defer u.deinit();
    var target: f32 = 0;
    var values: [3]f32 = undefined;
    for (0..3) |f| {
        u.begin(.{ 10, 10 }, 1, @intCast(f * 100 * std.time.ns_per_ms));
        if (f == 1) target = 1;
        values[f] = u.animate(target, 200);
        u.end();
    }
    try testing.expectEqual(@as(f32, 0), values[0]);
    try testing.expectEqual(@as(f32, 0), values[1]); // target just changed: starts from 0
    try testing.expect(values[2] > 0.8 and values[2] < 1); // halfway in time, ease-out
    try testing.expect(u.animating);
}

test "scroll column: content measured unbounded, clipped, wheel scrolls, clamped" {
    var u = testUi();
    defer u.deinit();
    var offset: f32 = 0;
    const script = [_][]const Input{ &.{}, &.{ .{ .motion = .{ 50, 50 } }, .{ .scroll = 3 * wheel_notch } }, &.{.{ .scroll = 100 * wheel_notch }} };
    var last_child: Rect = .{};
    for (script) |ev| {
        for (ev) |e| u.feed(e);
        u.begin(.{ 200, 200 }, 1, 0);
        {
            const sc = u.scrollColumn(Modifier.init().size(100, 100), .{ .step = 10 });
            defer sc.end();
            for (0..10) |k| {
                u.key(k);
                u.spacer(Modifier.init().fillMaxWidth().height(30));
            }
            offset = sc.state.offset;
        }
        u.end();
        last_child = u.nodes.items[u.nodes.items.len - 1].rect;
    }
    try testing.expectEqual(@as(f32, 200), offset); // 300 content − 100 viewport
    try testing.expectEqual(@as(f32, 270 - 200), last_child.y); // the last row moved up
}

test "lazy column composes only visible rows" {
    var u = testUi();
    defer u.deinit();
    var composed: usize = 0;
    for (0..2) |_| {
        u.begin(.{ 200, 200 }, 1, 0);
        {
            const list = u.lazyColumn(Modifier.init().size(100, 100), 100_000, 20);
            defer list.end();
            composed = 0;
            var r = list.range();
            while (r.i < r.end) : (r.i += 1) {
                u.key(r.i);
                u.spacer(Modifier.init().fillMaxWidth().height(20));
                composed += 1;
            }
        }
        u.end();
    }
    try testing.expect(composed < 12);
    const sc = u.nodes.items[1];
    try testing.expectEqual(@as(f32, 100_000 * 20), sc.scroll.?.content);
}

test "focus: Tab walks focusable elements, Enter clicks the focused one" {
    var u = testUi();
    defer u.deinit();
    var clicks: [2]u32 = .{ 0, 0 };
    var focused: [2]bool = undefined;
    const script = [_][]const Input{ &.{}, &.{.{ .key = .{ .keysym = 0xff09, .codepoint = 0, .repeat = false } }}, &.{.{ .key = .{ .keysym = 0xff09, .codepoint = 0, .repeat = false } }}, &.{.{ .key = .{ .keysym = 0xff0d, .codepoint = 0, .repeat = false } }} };
    for (script) |ev| {
        for (ev) |e| u.feed(e);
        u.begin(.{ 200, 100 }, 1, 0);
        {
            const r = u.row(.{}, .{});
            defer r.end();
            for (0..2) |k| {
                const b = u.box(Modifier.init().size(40, 40).clickable(), .{});
                defer b.end();
                if (b.interaction.clicked) clicks[k] += 1;
                focused[k] = b.interaction.focused;
            }
        }
        u.end();
    }
    try testing.expect(!focused[0] and focused[1]); // second Tab moved to the second
    try testing.expectEqual([2]u32{ 0, 1 }, clicks); // Enter clicked the focused one
    try testing.expectEqual(@as(usize, 0), u.keys().len); // consumed
}

test "remember: a different type at the same position starts fresh (no stale bytes)" {
    var u = testUi();
    defer u.deinit();
    // Frame 1: an i64 remembered at the root's first slot.
    u.begin(.{ 100, 100 }, 1, 0);
    u.remember(i64, 7).* = 42;
    u.end();
    // Frame 2: the tree changed — a struct of a different type at the same position.
    u.begin(.{ 100, 100 }, 1, 1);
    const S = struct { a: f32, b: f32 };
    const st = u.remember(S, .{ .a = 1, .b = 2 });
    try testing.expectEqual(@as(f32, 1), st.a);
    try testing.expectEqual(@as(f32, 2), st.b);
    u.end();
    // Frame 3: same type again keeps its state.
    u.begin(.{ 100, 100 }, 1, 2);
    try testing.expectEqual(@as(f32, 1), u.remember(S, .{ .a = 9, .b = 9 }).a);
    u.end();
}

test "a floating child near the window's edge is kept inside it" {
    var u = testUi();
    defer u.deinit();
    for (0..2) |_| {
        u.begin(.{ 200, 200 }, 1, 0);
        {
            const line = u.row(Modifier.init().fillMaxWidth(), .{});
            defer line.end();
            u.spacer(Modifier.init().weighted(1));
            const b = u.box(Modifier.init().size(20, 20), .{}); // at the top right corner
            u.spacer(Modifier.init().size(100, 20).floatingCentered().offsetBy(0, -34));
            b.end();
        }
        u.end();
    }
    const tip = u.nodes.items[u.nodes.items.len - 1];
    const x = tip.rect.x + tip.m.offset[0];
    const y = tip.rect.y + tip.m.offset[1];
    try testing.expect(x >= 4 and x + 100 <= 196);
    try testing.expect(y >= 4);
}

test "the wheel over anything inside a scroll area scrolls it; Ctrl+wheel doesn't" {
    var u = testUi();
    defer u.deinit();
    var offsets: [3]f32 = undefined;
    for (0..3) |frame| {
        if (frame == 1) {
            u.feed(.{ .motion = .{ 50, 50 } });
            u.feed(.{ .wheel_mods = .{} });
            u.feed(.{ .scroll = 1 });
        }
        if (frame == 2) {
            u.feed(.{ .wheel_mods = .{ .ctrl = true } });
            u.feed(.{ .scroll = 1 });
        }
        u.begin(.{ 200, 100 }, 1, 0);
        {
            const sc = u.scrollColumn(Modifier.init().size(200, 100), .{});
            // A hoverable child covering it (like the timeline's tracks).
            const child = u.box(Modifier.init().size(200, 400).hoverable(), .{});
            child.end();
            offsets[frame] = sc.state.offset;
            sc.end();
        }
        u.end();
    }
    try testing.expect(offsets[1] > offsets[0]); // the plain wheel scrolled it
    try testing.expectEqual(offsets[1], offsets[2]); // Ctrl+wheel didn't
}
