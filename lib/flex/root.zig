//! L1 — flex: flexbox layout through Yoga (facebook/yoga, pinned, built from source).
//! Pure CPU geometry in logical units: no GPU, no Wayland.
//!
//! A `Node` is one box. Style is set declaratively — one `Style` value per node
//! (`setStyle`), every field explicit with CSS-like defaults — not dozens of setter
//! calls scattered around. `calculate` lays a tree out for a given size; `rect` /
//! `absolute` read the results.
//!
//! Who uses it: scene views and runtime layers (subsurfaces) can be bound to nodes;
//! their rects then come from the layout every update.
const std = @import("std");
pub const c = @import("c");

pub const Dim = union(enum) {
    auto,
    points: f32,
    percent: f32,
};

pub const Edges = @import("geom").Edges;

pub const Direction = enum { row, column, row_reverse, column_reverse };
pub const Justify = enum { start, center, end, space_between, space_around, space_evenly };
pub const Align = enum { auto, start, center, end, stretch, baseline };

pub const Style = struct {
    direction: Direction = .column,
    justify: Justify = .start,
    align_items: Align = .stretch,
    align_self: Align = .auto,
    grow: f32 = 0,
    shrink: f32 = 1,
    basis: Dim = .auto,
    width: Dim = .auto,
    height: Dim = .auto,
    min_width: ?Dim = null,
    min_height: ?Dim = null,
    max_width: ?Dim = null,
    max_height: ?Dim = null,
    /// width / height, kept while the other constraints allow.
    aspect_ratio: ?f32 = null,
    padding: Edges = .{},
    margin: Edges = .{},
    gap: f32 = 0,
    /// Out of flow, positioned by `inset` within the parent.
    absolute: bool = false,
    inset: struct { left: ?f32 = null, top: ?f32 = null, right: ?f32 = null, bottom: ?f32 = null } = .{},
    /// display: none — takes no space, its rect is empty.
    hidden: bool = false,
};

pub const Rect = @import("geom").Rect;

pub const Node = struct {
    ref: c.YGNodeRef,

    pub fn init(s: Style) Node {
        const n: Node = .{ .ref = c.YGNodeNew().? };
        n.setStyle(s);
        return n;
    }

    /// Frees the node and its subtree.
    pub fn deinit(n: Node) void {
        c.YGNodeFreeRecursive(n.ref);
    }

    /// Append `child` as the last child.
    pub fn add(n: Node, child: Node) void {
        c.YGNodeInsertChild(n.ref, child.ref, c.YGNodeGetChildCount(n.ref));
    }

    pub fn remove(n: Node, child: Node) void {
        c.YGNodeRemoveChild(n.ref, child.ref);
    }

    pub fn setStyle(n: Node, s: Style) void {
        const r = n.ref;
        c.YGNodeStyleSetFlexDirection(r, switch (s.direction) {
            .row => c.YGFlexDirectionRow,
            .column => c.YGFlexDirectionColumn,
            .row_reverse => c.YGFlexDirectionRowReverse,
            .column_reverse => c.YGFlexDirectionColumnReverse,
        });
        c.YGNodeStyleSetJustifyContent(r, switch (s.justify) {
            .start => c.YGJustifyFlexStart,
            .center => c.YGJustifyCenter,
            .end => c.YGJustifyFlexEnd,
            .space_between => c.YGJustifySpaceBetween,
            .space_around => c.YGJustifySpaceAround,
            .space_evenly => c.YGJustifySpaceEvenly,
        });
        c.YGNodeStyleSetAlignItems(r, align_(s.align_items));
        c.YGNodeStyleSetAlignSelf(r, align_(s.align_self));
        c.YGNodeStyleSetFlexGrow(r, s.grow);
        c.YGNodeStyleSetFlexShrink(r, s.shrink);
        switch (s.basis) {
            .auto => c.YGNodeStyleSetFlexBasisAuto(r),
            .points => |v| c.YGNodeStyleSetFlexBasis(r, v),
            .percent => |v| c.YGNodeStyleSetFlexBasisPercent(r, v),
        }
        switch (s.width) {
            .auto => c.YGNodeStyleSetWidthAuto(r),
            .points => |v| c.YGNodeStyleSetWidth(r, v),
            .percent => |v| c.YGNodeStyleSetWidthPercent(r, v),
        }
        switch (s.height) {
            .auto => c.YGNodeStyleSetHeightAuto(r),
            .points => |v| c.YGNodeStyleSetHeight(r, v),
            .percent => |v| c.YGNodeStyleSetHeightPercent(r, v),
        }
        limit(r, s.min_width, c.YGNodeStyleSetMinWidth, c.YGNodeStyleSetMinWidthPercent);
        limit(r, s.min_height, c.YGNodeStyleSetMinHeight, c.YGNodeStyleSetMinHeightPercent);
        limit(r, s.max_width, c.YGNodeStyleSetMaxWidth, c.YGNodeStyleSetMaxWidthPercent);
        limit(r, s.max_height, c.YGNodeStyleSetMaxHeight, c.YGNodeStyleSetMaxHeightPercent);
        c.YGNodeStyleSetAspectRatio(r, s.aspect_ratio orelse std.math.nan(f32));
        edges(r, s.padding, c.YGNodeStyleSetPadding);
        edges(r, s.margin, c.YGNodeStyleSetMargin);
        c.YGNodeStyleSetGap(r, c.YGGutterAll, s.gap);
        c.YGNodeStyleSetPositionType(r, if (s.absolute) c.YGPositionTypeAbsolute else c.YGPositionTypeRelative);
        inset(r, c.YGEdgeLeft, s.inset.left);
        inset(r, c.YGEdgeTop, s.inset.top);
        inset(r, c.YGEdgeRight, s.inset.right);
        inset(r, c.YGEdgeBottom, s.inset.bottom);
        c.YGNodeStyleSetDisplay(r, if (s.hidden) c.YGDisplayNone else c.YGDisplayFlex);
    }

    /// Lay this tree out in a `w` × `h` box.
    pub fn calculate(n: Node, w: f32, h: f32) void {
        c.YGNodeCalculateLayout(n.ref, w, h, c.YGDirectionLTR);
    }

    /// Box relative to the parent node.
    pub fn rect(n: Node) Rect {
        return .{ .x = c.YGNodeLayoutGetLeft(n.ref), .y = c.YGNodeLayoutGetTop(n.ref), .w = c.YGNodeLayoutGetWidth(n.ref), .h = c.YGNodeLayoutGetHeight(n.ref) };
    }

    /// The parent's box (its own parent's coordinates), if it has one.
    pub fn parentRect(n: Node) ?Rect {
        const pp = c.YGNodeGetParent(n.ref) orelse return null;
        return .{ .x = c.YGNodeLayoutGetLeft(pp), .y = c.YGNodeLayoutGetTop(pp), .w = c.YGNodeLayoutGetWidth(pp), .h = c.YGNodeLayoutGetHeight(pp) };
    }

    /// Box relative to the root of its tree.
    pub fn absolute(n: Node) Rect {
        var r = n.rect();
        var p = c.YGNodeGetParent(n.ref);
        while (p) |pp| : (p = c.YGNodeGetParent(pp)) {
            r.x += c.YGNodeLayoutGetLeft(pp);
            r.y += c.YGNodeLayoutGetTop(pp);
        }
        return r;
    }
};

fn align_(a: Align) c.YGAlign {
    return switch (a) {
        .auto => c.YGAlignAuto,
        .start => c.YGAlignFlexStart,
        .center => c.YGAlignCenter,
        .end => c.YGAlignFlexEnd,
        .stretch => c.YGAlignStretch,
        .baseline => c.YGAlignBaseline,
    };
}

fn limit(r: c.YGNodeRef, d: ?Dim, pts: anytype, pct: anytype) void {
    const v = d orelse return pts(r, std.math.nan(f32));
    switch (v) {
        .auto => pts(r, std.math.nan(f32)),
        .points => |x| pts(r, x),
        .percent => |x| pct(r, x),
    }
}

fn edges(r: c.YGNodeRef, e: Edges, set: anytype) void {
    set(r, c.YGEdgeLeft, e.left);
    set(r, c.YGEdgeTop, e.top);
    set(r, c.YGEdgeRight, e.right);
    set(r, c.YGEdgeBottom, e.bottom);
}

fn inset(r: c.YGNodeRef, edge: c.YGEdge, v: ?f32) void {
    if (v) |x| c.YGNodeStyleSetPosition(r, edge, x) else c.YGNodeStyleSetPositionAuto(r, edge);
}

test "bar at the bottom, track stretched with padding, letterboxed 16:9 child" {
    const root = Node.init(.{ .justify = .end });
    defer root.deinit();
    const bar = Node.init(.{ .height = .{ .points = 64 }, .padding = Edges.xy(16, 12), .gap = 6 });
    root.add(bar);
    const track = Node.init(.{ .height = .{ .points = 6 } });
    bar.add(track);
    const video = Node.init(.{ .absolute = true, .aspect_ratio = 16.0 / 9.0, .width = .{ .percent = 100 }, .max_height = .{ .percent = 100 }, .align_self = .center });
    root.add(video);
    root.calculate(1000, 800);
    try std.testing.expectEqual(Rect{ .x = 0, .y = 736, .w = 1000, .h = 64 }, bar.rect());
    try std.testing.expectEqual(Rect{ .x = 16, .y = 748, .w = 968, .h = 6 }, track.absolute());
    const v = video.rect();
    try std.testing.expectApproxEqAbs(@as(f32, 1000), v.w, 0.5);
    try std.testing.expectApproxEqAbs(@as(f32, 562.5), v.h, 1);
}
