//! Docking: panels arranged in a tree of splits (each two children side by side
//! or stacked, at a ratio) and leaves (tabs of panels, one shown). Drag a
//! splitter to resize; click a tab to show its panel; drag a tab onto a panel to
//! move it there — an edge splits that panel, the middle adds a tab. A leaf left
//! empty closes and its sibling takes its place. A tab's menu (right-click)
//! stacks it with another panel, or asks for the layout to be reset
//! (`reset_asked`: the host rebuilds its default).
//!
//! The host owns the `Dock` (state across frames) and draws each panel's
//! contents (`Host.content`); `rectOf` says where a shown panel is (e.g. to place
//! a video layer under it).
const std = @import("std");
const Ui = @import("Ui.zig");
const M = Ui.Modifier;
const w = @import("widgets.zig");

pub fn Dock(comptime Panel: type) type {
    return struct {
        const Self = @This();
        pub const max_nodes = 32;
        pub const max_tabs = 8;
        const none: u8 = 255;

        pub const Node = struct {
            kind: enum { free, leaf, split } = .free,
            parent: u8 = none,
            // split
            vertical: bool = false, // stacked (a above b) vs side by side
            ratio: f32 = 0.5,
            a: u8 = none,
            b: u8 = none,
            // leaf
            tabs: [max_tabs]Panel = undefined,
            ntabs: u8 = 0,
            active: u8 = 0,
            /// Where its content was laid out last frame (window logical units).
            rect: Ui.Rect = .{},
        };

        pub const Zone = enum { left, right, top, bottom, center };

        pub const Host = struct {
            ctx: *anyopaque,
            label: *const fn (p: Panel) []const u8,
            content: *const fn (ctx: *anyopaque, u: *Ui, p: Panel) void,
        };

        nodes: [max_nodes]Node = @splat(.{}),
        root: u8 = none,
        /// A tab being dragged: which panel, from which leaf, the pointer (window).
        drag: ?struct { panel: Panel, from: u8, at: [2]f32, moved: bool } = null,
        /// A tab dropped this frame: moved once the tree is drawn (moving it
        /// mid-draw frees nodes the drawing is still in).
        dropped: ?struct { panel: Panel, leaf: u8, zone: Zone } = null,
        /// "Reset layout" was picked: the host clears (`reset`) and lays out its
        /// default again.
        reset_asked: bool = false,

        /// Empty: no panels anywhere (lay out again with `leaf`/`split`/`setRoot`).
        pub fn reset(d: *Self) void {
            d.nodes = @splat(.{});
            d.root = none;
            d.drag = null;
            d.dropped = null;
            d.reset_asked = false;
        }

        // ── building ──

        fn alloc(d: *Self) u8 {
            for (&d.nodes, 0..) |*n, i| if (n.kind == .free) {
                n.* = .{};
                return @intCast(i);
            };
            @panic("dock: out of nodes");
        }

        /// A leaf with `panels` (the first shown).
        pub fn leaf(d: *Self, panels: []const Panel) u8 {
            const i = d.alloc();
            const n = &d.nodes[i];
            n.kind = .leaf;
            for (panels, 0..) |p, k| n.tabs[k] = p;
            n.ntabs = @intCast(panels.len);
            return i;
        }

        /// A split of `a` and `b` (stacked if `vertical`), `a` getting `ratio`.
        pub fn split(d: *Self, vertical: bool, ratio: f32, a: u8, b: u8) u8 {
            const i = d.alloc();
            d.nodes[i] = .{ .kind = .split, .vertical = vertical, .ratio = ratio, .a = a, .b = b };
            d.nodes[a].parent = i;
            d.nodes[b].parent = i;
            return i;
        }

        pub fn setRoot(d: *Self, i: u8) void {
            d.root = i;
            d.nodes[i].parent = none;
        }

        // ── queries ──

        /// The leaf holding `p`.
        pub fn leafOf(d: *const Self, p: Panel) ?u8 {
            for (d.nodes, 0..) |n, i| if (n.kind == .leaf) for (n.tabs[0..n.ntabs]) |t| {
                if (t == p) return @intCast(i);
            };
            return null;
        }

        /// Where `p`'s content is, if it's the shown tab of its leaf.
        pub fn rectOf(d: *const Self, p: Panel) ?Ui.Rect {
            const i = d.leafOf(p) orelse return null;
            const n = d.nodes[i];
            if (n.tabs[n.active] != p or n.rect.w < 1) return null;
            return n.rect;
        }

        // ── edits ──

        /// Take `p` out of its leaf; an emptied leaf closes (its sibling takes the
        /// parent's place).
        pub fn remove(d: *Self, p: Panel) void {
            const li = d.leafOf(p) orelse return;
            const n = &d.nodes[li];
            var k: usize = 0;
            while (n.tabs[k] != p) k += 1;
            std.mem.copyForwards(Panel, n.tabs[k .. n.ntabs - 1], n.tabs[k + 1 .. n.ntabs]);
            n.ntabs -= 1;
            if (n.active >= n.ntabs and n.active > 0) n.active -= 1;
            if (n.ntabs > 0 or li == d.root) return;
            // Collapse: the parent split becomes the sibling.
            const pi = n.parent;
            const pn = d.nodes[pi];
            const sib = if (pn.a == li) pn.b else pn.a;
            const gp = pn.parent;
            d.nodes[li] = .{};
            d.nodes[pi] = .{};
            d.nodes[sib].parent = gp;
            if (gp == none) {
                d.root = sib;
            } else {
                const g = &d.nodes[gp];
                if (g.a == pi) g.a = sib else g.b = sib;
            }
        }

        /// Put `p` into leaf `target`: as a tab (center) or split off an edge.
        pub fn dock(d: *Self, p: Panel, target: u8, zone: Zone) void {
            if (zone == .center) {
                const n = &d.nodes[target];
                if (n.ntabs >= max_tabs) return;
                n.tabs[n.ntabs] = p;
                n.active = n.ntabs;
                n.ntabs += 1;
                return;
            }
            // The target moves into a new slot; its old slot becomes the split.
            const moved = d.alloc();
            d.nodes[moved] = d.nodes[target];
            if (d.nodes[moved].kind == .split) {
                d.nodes[d.nodes[moved].a].parent = moved;
                d.nodes[d.nodes[moved].b].parent = moved;
            }
            const fresh = d.leaf(&.{p});
            const vertical = zone == .top or zone == .bottom;
            const first = zone == .left or zone == .top;
            const parent = d.nodes[target].parent;
            d.nodes[target] = .{ .kind = .split, .parent = parent, .vertical = vertical, .ratio = if (first) 0.3 else 0.7, .a = if (first) fresh else moved, .b = if (first) moved else fresh };
            d.nodes[moved].parent = target;
            d.nodes[fresh].parent = target;
        }

        /// Move `p` onto leaf `target` at `zone` (a no-op onto itself alone).
        pub fn move(d: *Self, p: Panel, target: u8, zone: Zone) void {
            const from = d.leafOf(p) orelse return;
            if (from == target and (d.nodes[from].ntabs == 1 or zone == .center)) return;
            // Removing may collapse nodes and move `target`: find it again by a
            // panel it holds.
            const anchor = for (d.nodes[target].tabs[0..d.nodes[target].ntabs]) |t| {
                if (t != p) break t;
            } else return;
            d.remove(p);
            d.dock(p, d.leafOf(anchor).?, zone);
        }

        // ── drawing ──

        pub fn ui(d: *Self, u: *Ui, m: M, host: Host) void {
            // A tab drag whose tab went (a layout reset) ends with the button.
            if (d.drag != null and !u.down and u.released == null) d.drag = null;
            const root = u.box(m.fillMaxSize(), .{});
            if (d.root != none) d.node(u, d.root, host);
            if (d.dropped) |dz| {
                d.dropped = null;
                d.move(dz.panel, dz.leaf, dz.zone);
            }
            // A tab being dragged: the drop zone under the pointer, highlighted.
            if (d.drag) |dr| if (dr.moved) if (d.dropAt(dr.at)) |t| {
                const Hl = struct {
                    r: Ui.Rect,
                    col: [4]f32,
                    fn draw(ctx: *const anyopaque, p: Ui.Painter, rr: Ui.Rect) void {
                        _ = rr;
                        const h: *const @This() = @ptrCast(@alignCast(ctx));
                        p.rect(h.r, h.col, 6);
                    }
                };
                const hl = u.frameAllocator().create(Hl) catch return root.end();
                const c = u.theme.colors.primary;
                hl.* = .{ .r = zoneRect(d.nodes[t.leaf].rect, t.zone), .col = .{ c[0], c[1], c[2], 0.3 } };
                _ = u.canvas(M.init().fillMaxSize().floatingOver(), .{ .ctx = hl, .draw = Hl.draw });
            };
            root.end();
        }

        fn node(d: *Self, u: *Ui, i: u8, host: Host) void {
            const n = &d.nodes[i];
            u.key(@as(usize, i) + 7000);
            switch (n.kind) {
                .free => {},
                .split => {
                    const box = if (n.vertical) u.column(M.init().fillMaxSize().hoverable(), .{}) else u.row(M.init().fillMaxSize().hoverable(), .{});
                    const whole = box.interaction.rect;
                    {
                        const a = u.box(M.init().weighted(n.ratio).fillMaxSize(), .{});
                        d.node(u, n.a, host);
                        a.end();
                    }
                    const bar = u.box(if (n.vertical) M.init().fillMaxWidth().height(6).hoverable().withCursor(.ns_resize) else M.init().fillMaxHeight().width(6).hoverable().withCursor(.ew_resize), .{});
                    if (bar.interaction.pressed and whole.w > 0) {
                        const at = if (n.vertical) bar.interaction.rect.y + bar.interaction.pointer[1] else bar.interaction.rect.x + bar.interaction.pointer[0];
                        const r = if (n.vertical) (at - whole.y) / whole.h else (at - whole.x) / whole.w;
                        d.nodes[i].ratio = std.math.clamp(r, 0.1, 0.9);
                    }
                    bar.end();
                    {
                        const b = u.box(M.init().weighted(1 - n.ratio).fillMaxSize(), .{});
                        d.node(u, n.b, host);
                        b.end();
                    }
                    box.end();
                },
                .leaf => {
                    const col = u.column(M.init().fillMaxSize(), .{});
                    defer col.end();
                    {
                        const tabs = u.row(M.init().fillMaxWidth().height(28).background(u.theme.colors.chrome).padding(.xy(4, 3)), .{ .spacing = 3, .cross = .center });
                        defer tabs.end();
                        for (n.tabs[0..n.ntabs], 0..) |p, k| {
                            u.key(k + 1);
                            const on = k == n.active;
                            const t = w.chip(u, host.label(p), if (on) u.theme.colors.surface else .{ 0, 0, 0, 0 }, if (on) u.theme.colors.on_surface else u.theme.colors.on_surface_dim, M.init().clickable().withCursor(.grab));
                            const at: [2]f32 = .{ t.rect.x + t.pointer[0], t.rect.y + t.pointer[1] };
                            if (t.began) d.drag = .{ .panel = p, .from = i, .at = at, .moved = false };
                            if (t.pressed) if (d.drag) |*dr| if (dr.panel == p) {
                                if (@abs(at[0] - dr.at[0]) + @abs(at[1] - dr.at[1]) > 12) dr.moved = true;
                                if (dr.moved) dr.at = at;
                            };
                            if (t.released) if (d.drag) |dr| {
                                d.drag = null;
                                if (dr.moved) {
                                    if (d.dropAt(dr.at)) |dz| d.dropped = .{ .panel = dr.panel, .leaf = dz.leaf, .zone = dz.zone };
                                } else d.nodes[i].active = @intCast(k);
                            };
                            d.tabMenu(u, t, p, i, host);
                        }
                    }
                    const content = u.box(M.init().fillMaxWidth().weighted(1).hoverable(), .{});
                    d.nodes[i].rect = content.interaction.rect;
                    if (n.ntabs > 0) host.content(host.ctx, u, n.tabs[n.active]);
                    content.end();
                },
            }
        }

        /// A tab's menu: stack it with each other panel group, reset the layout.
        fn tabMenu(d: *Self, u: *Ui, t: Ui.Interaction, p: Panel, from: u8, host: Host) void {
            // Its items only when it's open or being opened (not every frame).
            const open = if (u.context) |c| c.id == t.id else false;
            const opening = if (u.secondary_click) |q| t.rect.contains(q[0], q[1]) else false;
            if (!open and !opening) return;
            const fa = u.frameAllocator();
            var items: std.ArrayList(Ui.ContextItem) = .empty;
            var targets: std.ArrayList(u8) = .empty;
            for (d.nodes, 0..) |n, li| if (n.kind == .leaf and li != from and n.ntabs > 0) {
                const label = std.fmt.allocPrint(fa, "Stack with {s}", .{host.label(n.tabs[0])}) catch return;
                items.append(fa, .{ .label = label }) catch return;
                targets.append(fa, @intCast(li)) catch return;
            };
            if (items.items.len > 0) items.append(fa, .{ .separator = true }) catch return;
            items.append(fa, .{ .label = "Reset layout" }) catch return;
            const k = w.contextMenu(u, t, t.id, items.items) orelse return;
            if (k < targets.items.len) {
                d.dropped = .{ .panel = p, .leaf = targets.items[k], .zone = .center };
            } else if (k == items.items.len - 1) d.reset_asked = true;
        }

        /// The leaf and zone under window point `at` (the outer quarter of a side:
        /// that edge; else the middle).
        fn dropAt(d: *const Self, at: [2]f32) ?struct { leaf: u8, zone: Zone } {
            for (d.nodes, 0..) |n, i| if (n.kind == .leaf) {
                const r = n.rect;
                if (r.w < 1 or at[0] < r.x or at[0] >= r.x + r.w or at[1] < r.y or at[1] >= r.y + r.h) continue;
                const fx = (at[0] - r.x) / r.w;
                const fy = (at[1] - r.y) / r.h;
                const zone: Zone = if (fx < 0.25) .left else if (fx > 0.75) .right else if (fy < 0.25) .top else if (fy > 0.75) .bottom else .center;
                return .{ .leaf = @intCast(i), .zone = zone };
            };
            return null;
        }

        fn zoneRect(r: Ui.Rect, z: Zone) Ui.Rect {
            return switch (z) {
                .left => .{ .x = r.x, .y = r.y, .w = r.w / 2, .h = r.h },
                .right => .{ .x = r.x + r.w / 2, .y = r.y, .w = r.w / 2, .h = r.h },
                .top => .{ .x = r.x, .y = r.y, .w = r.w, .h = r.h / 2 },
                .bottom => .{ .x = r.x, .y = r.y + r.h / 2, .w = r.w, .h = r.h / 2 },
                .center => r,
            };
        }
    };
}

test "dock: move a panel to another's edge, to its tabs; empty leaves collapse" {
    const P = enum { media, preview, inspector, timeline };
    var d: Dock(P) = .{};
    // (media | preview | inspector) over timeline.
    const top = d.split(false, 0.2, d.leaf(&.{.media}), d.split(false, 0.75, d.leaf(&.{.preview}), d.leaf(&.{.inspector})));
    d.setRoot(d.split(true, 0.66, top, d.leaf(&.{.timeline})));
    // Inspector into the media leaf's tabs: its leaf closes, preview takes its place.
    d.move(.inspector, d.leafOf(.media).?, .center);
    try std.testing.expectEqual(d.leafOf(.media), d.leafOf(.inspector));
    try std.testing.expectEqual(@as(u8, 2), d.nodes[d.leafOf(.media).?].ntabs);
    var leaves: usize = 0;
    for (d.nodes) |n| leaves += @intFromBool(n.kind == .leaf);
    try std.testing.expectEqual(@as(usize, 3), leaves);
    // Timeline to the right of the preview: a new split there.
    d.move(.timeline, d.leafOf(.preview).?, .right);
    const pv = d.leafOf(.preview).?;
    const tl = d.leafOf(.timeline).?;
    const parent = d.nodes[pv].parent;
    try std.testing.expectEqual(parent, d.nodes[tl].parent);
    try std.testing.expect(!d.nodes[parent].vertical);
    try std.testing.expectEqual(tl, d.nodes[parent].b);
    // The old bottom (timeline's) leaf closed: the root is the top row again.
    var used: usize = 0;
    for (d.nodes) |n| used += @intFromBool(n.kind != .free);
    try std.testing.expectEqual(@as(usize, 5), used); // 3 leaves, 2 splits
}

test "dock: random moves keep the tree whole" {
    const P = enum { media, source, preview, inspector, timeline };
    var prng = std.Random.DefaultPrng.init(7);
    const r = prng.random();
    for (0..200) |_| {
        var d: Dock(P) = .{};
        const top = d.split(false, 0.2, d.leaf(&.{.media}), d.split(false, 0.5, d.leaf(&.{.source}), d.split(false, 0.6, d.leaf(&.{.preview}), d.leaf(&.{.inspector}))));
        d.setRoot(d.split(true, 0.66, top, d.leaf(&.{.timeline})));
        for (0..60) |_| {
            const p = r.enumValue(P);
            const q = r.enumValue(P);
            d.move(p, d.leafOf(q).?, r.enumValue(@TypeOf(d).Zone));
            // Every panel somewhere; every reachable node's links valid.
            for (std.enums.values(P)) |x| try std.testing.expect(d.leafOf(x) != null);
            var stack: [64]u8 = undefined;
            var n: usize = 1;
            stack[0] = d.root;
            var seen: usize = 0;
            while (n > 0) {
                n -= 1;
                const i = stack[n];
                try std.testing.expect(i < 32);
                seen += 1;
                const node = d.nodes[i];
                switch (node.kind) {
                    .split => {
                        try std.testing.expect(node.a < 32 and node.b < 32);
                        try std.testing.expectEqual(i, d.nodes[node.a].parent);
                        try std.testing.expectEqual(i, d.nodes[node.b].parent);
                        stack[n] = node.a;
                        stack[n + 1] = node.b;
                        n += 2;
                    },
                    .leaf => try std.testing.expect(node.ntabs > 0 and node.active < node.ntabs),
                    .free => return error.FreeNodeInTree,
                }
            }
            var live: usize = 0;
            for (d.nodes) |x| live += @intFromBool(x.kind != .free);
            try std.testing.expectEqual(live, seen); // no leaks
        }
    }
}
