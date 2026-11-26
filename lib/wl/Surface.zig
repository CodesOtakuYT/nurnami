//! The core primitive: one wl_surface with its viewport, fifo, fractional scale and
//! (on demand) explicit-sync object. A root surface becomes a window; any other
//! surface is a subsurface of a parent and can be re-stacked, moved, switched
//! between sync and desync, cropped (viewport source) and unmapped.
//!
//! Every commit can carry presentation feedback; the latest result is kept in
//! `presented` / `discarded` (timestamps on `Display.presentation_clock`).
const Surface = @This();
const std = @import("std");
const c = @import("c");
const Display = @import("Display.zig");
const listener = @import("listener.zig");

pub const max_outputs = 8;
pub const log_len = 32;

pub const Presented = struct {
    /// Presentation time in ns on the presentation clock.
    time_ns: u64,
    /// Output refresh period in ns (0 = unknown / variable).
    refresh_ns: u32,
    /// Output vblank counter.
    seq: u64,
    /// wp_presentation_feedback kind flags (vsync, hw_clock, hw_completion, zero_copy).
    flags: u32,
};

display: *Display,
surface: *c.struct_wl_surface,
/// Whoever owns this surface (e.g. a runtime Layer); found from a wl_surface via `of`.
owner: ?*anyopaque = null,
viewport: *c.struct_wp_viewport,
fifo: *c.struct_wp_fifo_v1,
fractional: *c.struct_wp_fractional_scale_v1,
/// Created on first `explicitSync`: buffers attached to a surface that has one must
/// be dmabufs, so surfaces showing e.g. single-pixel buffers never get one.
syncobj: ?*c.struct_wp_linux_drm_syncobj_surface_v1 = null,
subsurface: ?*c.struct_wl_subsurface = null,
/// Color management for this surface (created on first `describe`), and the
/// description last set.
color: ?*c.struct_wp_color_management_surface_v1 = null,
described: ?*c.struct_wp_image_description_v1 = null,
/// Preferred scale ×120 (wp_fractional_scale); 120 = 1.0.
scale120: u32 = 120,
/// Outputs this surface is currently on.
outputs: [max_outputs]?*c.struct_wl_output = @splat(null),
/// Latest presentation feedback.
presented: ?Presented = null,
presented_count: u64 = 0,
discarded_count: u64 = 0,
/// Every feedback result in arrival order, tagged with the sequence number
/// `requestFeedback` returned for that commit; `presented == null` = discarded.
/// Ring of the last `log_len`; `log_total` counts all.
log: [log_len]Feedback = undefined,
log_total: u64 = 0,
next_seq: u64 = 1,
/// Feedback objects in flight (with their sequence numbers); destroyed with the
/// surface so late events can't reach freed memory.
feedbacks: [8]?struct { fb: *c.struct_wp_presentation_feedback, seq: u64 } = @splat(null),

pub const Feedback = struct { seq: u64, presented: ?Presented };

/// In place: listeners keep a pointer to `self`.
pub fn init(self: *Surface, d: *Display) void {
    const g = d.globals;
    const s = c.wl_compositor_create_surface(g.wl_compositor).?;
    self.* = .{
        .display = d,
        .surface = s,
        .viewport = c.wp_viewporter_get_viewport(g.wp_viewporter, s).?,
        .fifo = c.wp_fifo_manager_v1_get_fifo(g.wp_fifo_manager_v1, s).?,
        .fractional = c.wp_fractional_scale_manager_v1_get_fractional_scale(g.wp_fractional_scale_manager_v1, s).?,
    };
    _ = c.wl_surface_add_listener(s, &surface_l, self);
    _ = c.wp_fractional_scale_v1_add_listener(self.fractional, &fractional_l, self);
}

/// The Surface for a wl_surface proxy we created (its listener data is the Surface).
pub fn of(s: *c.struct_wl_surface) *Surface {
    return @ptrCast(@alignCast(c.wl_proxy_get_user_data(@ptrCast(s))));
}

pub fn deinit(self: *Surface) void {
    for (self.feedbacks) |f| if (f) |e| c.wp_presentation_feedback_destroy(e.fb);
    if (self.subsurface) |ss| c.wl_subsurface_destroy(ss);
    if (self.syncobj) |so| c.wp_linux_drm_syncobj_surface_v1_destroy(so);
    if (self.color) |cs| c.wp_color_management_surface_v1_destroy(cs);
    c.wp_fractional_scale_v1_destroy(self.fractional);
    c.wp_fifo_v1_destroy(self.fifo);
    c.wp_viewport_destroy(self.viewport);
    c.wl_surface_destroy(self.surface);
}

/// Describe what this surface's buffers contain (applied on the next commit).
pub fn describe(self: *Surface, desc: *c.struct_wp_image_description_v1) void {
    if (self.described == desc) return;
    const cs = self.color orelse blk: {
        const x = c.wp_color_manager_v1_get_surface(self.display.globals.wp_color_manager_v1, self.surface).?;
        self.color = x;
        break :blk x;
    };
    c.wp_color_management_surface_v1_set_image_description(cs, desc, c.WP_COLOR_MANAGER_V1_RENDER_INTENT_PERCEPTUAL);
    self.described = desc;
}

/// Explicit-sync object for dmabuf presentation (created once).
pub fn explicitSync(self: *Surface) *c.struct_wp_linux_drm_syncobj_surface_v1 {
    if (self.syncobj == null)
        self.syncobj = c.wp_linux_drm_syncobj_manager_v1_get_surface(self.display.globals.wp_linux_drm_syncobj_manager_v1, self.surface).?;
    return self.syncobj.?;
}

pub const Mode = enum { sync, desync };

/// Make `self` a subsurface of `parent`. `sync` children apply their state on the
/// parent's next commit (atomic with it); `desync` children present on their own.
pub fn attachTo(self: *Surface, parent: *const Surface, mode: Mode) void {
    std.debug.assert(self.subsurface == null);
    self.subsurface = c.wl_subcompositor_get_subsurface(self.display.globals.wl_subcompositor, self.surface, parent.surface).?;
    self.setMode(mode);
}

pub fn setMode(self: *Surface, mode: Mode) void {
    switch (mode) {
        .sync => c.wl_subsurface_set_sync(self.subsurface.?),
        .desync => c.wl_subsurface_set_desync(self.subsurface.?),
    }
}

/// Position relative to the parent, logical units (applied on the parent's next commit).
pub fn setPosition(self: *Surface, x: i32, y: i32) void {
    c.wl_subsurface_set_position(self.subsurface.?, x, y);
}

/// Stack directly above / below a sibling or the parent (applied on the parent's next commit).
pub fn placeAbove(self: *Surface, other: *const Surface) void {
    c.wl_subsurface_place_above(self.subsurface.?, other.surface);
}

pub fn placeBelow(self: *Surface, other: *const Surface) void {
    c.wl_subsurface_place_below(self.subsurface.?, other.surface);
}

/// Logical size on screen; the buffer can be any pixel size (viewport scales).
pub fn setSize(self: *Surface, w: i32, h: i32) void {
    c.wp_viewport_set_destination(self.viewport, w, h);
}

/// Show only this rectangle of the buffer (buffer pixels, fractional allowed).
/// The compositor crops and scales; no GPU work on our side.
pub fn setSource(self: *Surface, x: f64, y: f64, w: f64, h: f64) void {
    c.wp_viewport_set_source(self.viewport, c.wl_fixed_from_double(x), c.wl_fixed_from_double(y), c.wl_fixed_from_double(w), c.wl_fixed_from_double(h));
}

pub fn clearSource(self: *Surface) void {
    const none = c.wl_fixed_from_int(-1);
    c.wp_viewport_set_source(self.viewport, none, none, none, none);
}

/// Unmap: no buffer → the surface (and its subsurface tree) disappears on commit.
pub fn unmap(self: *Surface) void {
    c.wl_surface_attach(self.surface, null, 0, 0);
    self.commit();
}

/// Ask for presentation feedback on the next commit; returns its sequence number
/// (matched in `log`). Null if 8 are already in flight (compositor far behind).
pub fn requestFeedback(self: *Surface) ?u64 {
    const slot = for (&self.feedbacks) |*f| {
        if (f.* == null) break f;
    } else return null;
    const fb = c.wp_presentation_feedback(self.display.globals.wp_presentation, self.surface).?;
    _ = c.wp_presentation_feedback_add_listener(fb, &feedback_l, self);
    const seq = self.next_seq;
    self.next_seq += 1;
    slot.* = .{ .fb = fb, .seq = seq };
    return seq;
}

fn finishFeedback(self: *Surface, fb: ?*c.struct_wp_presentation_feedback, presented: ?Presented) void {
    for (&self.feedbacks) |*f| if (f.*) |e| if (e.fb == fb) {
        self.log[self.log_total % log_len] = .{ .seq = e.seq, .presented = presented };
        self.log_total += 1;
        f.* = null;
    };
    c.wp_presentation_feedback_destroy(fb);
}

pub fn commit(self: *Surface) void {
    c.wl_surface_commit(self.surface);
}

pub fn isOn(self: *const Surface, output: *c.struct_wl_output) bool {
    for (self.outputs) |o| if (o == output) return true;
    return false;
}

fn from(data: ?*anyopaque) *Surface {
    return @ptrCast(@alignCast(data));
}

const surface_l = listener.fill(c.struct_wl_surface_listener, struct {
    pub fn enter(data: ?*anyopaque, _: ?*c.struct_wl_surface, output: ?*c.struct_wl_output) callconv(.c) void {
        const self = from(data);
        for (&self.outputs) |*o| if (o.* == null) {
            o.* = output;
            return;
        };
    }
    pub fn leave(data: ?*anyopaque, _: ?*c.struct_wl_surface, output: ?*c.struct_wl_output) callconv(.c) void {
        const self = from(data);
        for (&self.outputs) |*o| if (o.* == output) {
            o.* = null;
        };
    }
});

const fractional_l = listener.fill(c.struct_wp_fractional_scale_v1_listener, struct {
    pub fn preferred_scale(data: ?*anyopaque, _: ?*c.struct_wp_fractional_scale_v1, scale: u32) callconv(.c) void {
        from(data).scale120 = scale;
    }
});

const feedback_l = listener.fill(c.struct_wp_presentation_feedback_listener, struct {
    pub fn presented(data: ?*anyopaque, fb: ?*c.struct_wp_presentation_feedback, sec_hi: u32, sec_lo: u32, nsec: u32, refresh: u32, seq_hi: u32, seq_lo: u32, flags: u32) callconv(.c) void {
        const self = from(data);
        const sec = (@as(u64, sec_hi) << 32) | sec_lo;
        self.presented = .{
            .time_ns = sec * std.time.ns_per_s + nsec,
            .refresh_ns = refresh,
            .seq = (@as(u64, seq_hi) << 32) | seq_lo,
            .flags = flags,
        };
        self.presented_count += 1;
        self.finishFeedback(fb, self.presented);
    }
    pub fn discarded(data: ?*anyopaque, fb: ?*c.struct_wp_presentation_feedback) callconv(.c) void {
        const self = from(data);
        self.discarded_count += 1;
        self.finishFeedback(fb, null);
    }
});
