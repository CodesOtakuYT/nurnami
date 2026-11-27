//! The core primitive: one wl_surface with its viewport, fifo, fractional scale and
//! (on demand) explicit-sync and color-management objects. A root surface becomes a
//! window; any other surface is a subsurface of a parent.
//!
//! **The single owner of the surface's protocol state.** Wayland surface state is
//! double-buffered: requests accumulate and apply atomically on commit. This type
//! mirrors that model, and nothing else talks to the wl_surface:
//!
//!   * persistent state (`desired`: viewport size/source, image description) is set
//!     by value; `commit` sends only what differs from what was last sent;
//!   * per-commit state (`staged`: buffer attach with acquire/release points and
//!     damage, frame callback, presentation feedback, xdg configure ack) is staged
//!     and sent with the next commit;
//!   * subsurface-role state (position, stacking, sync mode) belongs to the *parent's*
//!     commit: it is sent at once and marks the parent as needing a commit;
//!   * `commit` is the only wl_surface.commit. A sync subsurface's commit is cached
//!     until its parent commits, so it marks the parent too.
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

pub const Mode = enum { sync, desync };

pub const State = struct {
    /// wp_viewport destination, logical units (0×0 = unset).
    size: [2]i32 = .{ 0, 0 },
    /// wp_viewport source, buffer pixels (null = whole buffer).
    source: ?[4]f64 = null,
    description: ?*c.struct_wp_image_description_v1 = null,
    /// xdg window geometry (x, y, w, h; logical) for toplevel roots: the window's
    /// extent regardless of subsurfaces reaching outside it (e.g. mid-resize).
    geometry: ?[4]i32 = null,
};

pub const Buffer = union(enum) {
    /// A dmabuf with explicit-sync points (full damage).
    dmabuf: struct { buffer: *c.struct_wl_buffer, timeline: *c.struct_wp_linux_drm_syncobj_timeline_v1, acquire: u64, release: u64 },
    /// An implicitly synced buffer, e.g. single-pixel (full damage).
    plain: *c.struct_wl_buffer,
    /// No buffer: unmap.
    detach,
};

pub const Staged = struct {
    buffer: ?Buffer = null,
    /// Request a frame callback with this commit (see `frame_wanted`).
    frame: bool = false,
    feedback: bool = false,
    /// xdg_surface.ack_configure sent right before this commit.
    ack: ?struct { xdg_surface: *c.struct_xdg_surface, serial: u32 } = null,
};

display: *Display,
surface: *c.struct_wl_surface,
/// Whoever owns this surface (e.g. a runtime Layer); found from a wl_surface via `of`.
owner: ?*anyopaque = null,
viewport: *c.struct_wp_viewport,
fifo: *c.struct_wp_fifo_v1,
fractional: *c.struct_wp_fractional_scale_v1,
/// Created on the first dmabuf attach: buffers attached to a surface that has one
/// must be dmabufs, so surfaces showing e.g. single-pixel buffers never get one.
syncobj: ?*c.struct_wp_linux_drm_syncobj_surface_v1 = null,
/// Created on the first image description.
color: ?*c.struct_wp_color_management_surface_v1 = null,
/// The xdg_surface when this is a toplevel's root (for geometry and acks).
xdg: ?*c.struct_xdg_surface = null,
subsurface: ?*c.struct_wl_subsurface = null,
parent: ?*Surface = null,
mode: Mode = .desync,
/// Subsurface position last sent (by value: unchanged positions send nothing).
position: ?[2]i32 = null,
/// Persistent state: what the surface should have, and what was last sent.
desired: State = .{},
sent: State = .{},
/// Per-commit state for the next commit.
staged: Staged = .{},
/// Frame pacing: false from a commit that requested a frame callback until it fires
/// (the compositor wants a new frame). One outstanding callback per surface.
frame_wanted: bool = true,
frame_cb: ?*c.struct_wl_callback = null,
/// Something only a commit of this surface applies (a child's subsurface state, a
/// sync child's cached commit).
needs_commit: bool = false,
/// Preferred scale ×120 (wp_fractional_scale); 120 = 1.0.
scale120: u32 = 120,
/// Outputs this surface is currently on.
outputs: [max_outputs]?*c.struct_wl_output = @splat(null),
/// Latest presentation feedback.
presented: ?Presented = null,
presented_count: u64 = 0,
discarded_count: u64 = 0,
/// Every feedback result in arrival order, tagged with the sequence number `commit`
/// returned; `presented == null` = discarded. Ring of the last `log_len`;
/// `log_total` counts all.
log: [log_len]Feedback = undefined,
log_total: u64 = 0,
next_seq: u64 = 1,
/// Feedback objects in flight (with their sequence numbers); destroyed with the
/// surface so late events can't reach freed memory.
feedbacks: [8]?struct { fb: *c.struct_wp_presentation_feedback, seq: u64 } = @splat(null),
/// Commits that asked for feedback while all `feedbacks` were in flight (the
/// compositor far behind): they get none.
feedback_dropped: u64 = 0,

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
    d.surfaces.append(d.gpa, self) catch @panic("oom");
}

/// The Surface for a wl_surface proxy we created (its listener data is the Surface).
pub fn of(s: *c.struct_wl_surface) *Surface {
    return @ptrCast(@alignCast(c.wl_proxy_get_user_data(@ptrCast(s))));
}

pub fn deinit(self: *Surface) void {
    const list = &self.display.surfaces;
    for (list.items, 0..) |x, i| if (x == self) {
        _ = list.swapRemove(i);
        break;
    };
    if (self.frame_cb) |cb| c.wl_callback_destroy(cb);
    for (self.feedbacks) |f| if (f) |e| c.wp_presentation_feedback_destroy(e.fb);
    if (self.subsurface) |ss| c.wl_subsurface_destroy(ss);
    if (self.syncobj) |so| c.wp_linux_drm_syncobj_surface_v1_destroy(so);
    if (self.color) |cs| c.wp_color_management_surface_v1_destroy(cs);
    c.wp_fractional_scale_v1_destroy(self.fractional);
    c.wp_fifo_v1_destroy(self.fifo);
    c.wp_viewport_destroy(self.viewport);
    c.wl_surface_destroy(self.surface);
}

// ---- persistent state (by value; sent on change) ---------------------------

/// Logical size on screen; the buffer can be any pixel size (viewport scales).
pub fn setSize(self: *Surface, w: i32, h: i32) void {
    self.desired.size = .{ w, h };
}

/// Show only this rectangle of the buffer (buffer pixels, fractional allowed); null
/// = the whole buffer. The compositor crops and scales; no GPU work on our side.
pub fn setSource(self: *Surface, rect: ?[4]f64) void {
    self.desired.source = rect;
}

/// The window's extent (toplevel roots only).
pub fn setGeometry(self: *Surface, x: i32, y: i32, w: i32, h: i32) void {
    std.debug.assert(self.xdg != null);
    self.desired.geometry = .{ x, y, w, h };
}

/// What this surface's buffers contain.
pub fn setDescription(self: *Surface, desc: *c.struct_wp_image_description_v1) void {
    self.desired.description = desc;
}

// ---- per-commit state ------------------------------------------------------

pub fn stageBuffer(self: *Surface, b: Buffer) void {
    self.staged.buffer = b;
}

pub fn stageFrame(self: *Surface) void {
    self.staged.frame = true;
}

pub fn stageFeedback(self: *Surface) void {
    self.staged.feedback = true;
}

pub fn stageAck(self: *Surface, xdg_surface: *c.struct_xdg_surface, serial: u32) void {
    self.staged.ack = .{ .xdg_surface = xdg_surface, .serial = serial };
}

/// Anything for a commit to carry?
pub fn dirty(self: *const Surface) bool {
    return self.needs_commit or !std.meta.eql(self.desired, self.sent) or !std.meta.eql(self.staged, Staged{});
}

/// The one commit: send changed persistent state and everything staged, commit.
/// Returns the presentation-feedback sequence if feedback was staged (see `log`).
pub fn commit(self: *Surface) ?u64 {
    const d = self.desired;
    if (!std.meta.eql(d.size, self.sent.size)) c.wp_viewport_set_destination(self.viewport, d.size[0], d.size[1]);
    if (!std.meta.eql(d.source, self.sent.source)) {
        if (d.source) |r| {
            c.wp_viewport_set_source(self.viewport, c.wl_fixed_from_double(r[0]), c.wl_fixed_from_double(r[1]), c.wl_fixed_from_double(r[2]), c.wl_fixed_from_double(r[3]));
        } else {
            const none = c.wl_fixed_from_int(-1);
            c.wp_viewport_set_source(self.viewport, none, none, none, none);
        }
    }
    if (!std.meta.eql(d.geometry, self.sent.geometry)) if (d.geometry) |g| c.xdg_surface_set_window_geometry(self.xdg.?, g[0], g[1], g[2], g[3]);
    if (d.description != self.sent.description) {
        if (d.description) |desc| {
            const cs = self.color orelse blk: {
                const x = c.wp_color_manager_v1_get_surface(self.display.globals.wp_color_manager_v1, self.surface).?;
                self.color = x;
                break :blk x;
            };
            c.wp_color_management_surface_v1_set_image_description(cs, desc, c.WP_COLOR_MANAGER_V1_RENDER_INTENT_PERCEPTUAL);
        } else if (self.color) |cs| c.wp_color_management_surface_v1_unset_image_description(cs);
    }
    self.sent = d;

    const st = self.staged;
    self.staged = .{};
    if (st.buffer) |b| switch (b) {
        .dmabuf => |x| {
            if (self.syncobj == null) self.syncobj = c.wp_linux_drm_syncobj_manager_v1_get_surface(self.display.globals.wp_linux_drm_syncobj_manager_v1, self.surface).?;
            const sync = self.syncobj.?;
            c.wp_linux_drm_syncobj_surface_v1_set_acquire_point(sync, x.timeline, @truncate(x.acquire >> 32), @truncate(x.acquire));
            c.wp_linux_drm_syncobj_surface_v1_set_release_point(sync, x.timeline, @truncate(x.release >> 32), @truncate(x.release));
            c.wl_surface_attach(self.surface, x.buffer, 0, 0);
            c.wl_surface_damage_buffer(self.surface, 0, 0, std.math.maxInt(i32), std.math.maxInt(i32));
        },
        .plain => |buf| {
            // An implicitly synced buffer on a surface with explicit sync is a
            // protocol error (it has no acquire point): drop the sync object first.
            // Points already committed stay valid; the next dmabuf makes a new one.
            if (self.syncobj) |so| {
                c.wp_linux_drm_syncobj_surface_v1_destroy(so);
                self.syncobj = null;
            }
            c.wl_surface_attach(self.surface, buf, 0, 0);
            c.wl_surface_damage_buffer(self.surface, 0, 0, std.math.maxInt(i32), std.math.maxInt(i32));
        },
        .detach => c.wl_surface_attach(self.surface, null, 0, 0),
    };
    if (st.frame) {
        std.debug.assert(self.frame_cb == null);
        self.frame_cb = c.wl_surface_frame(self.surface).?;
        _ = c.wl_callback_add_listener(self.frame_cb, &frame_l, self);
        self.frame_wanted = false;
    }
    const seq = if (st.feedback) self.requestFeedback() else null;
    if (st.ack) |a| c.xdg_surface_ack_configure(a.xdg_surface, a.serial);
    c.wl_surface_commit(self.surface);
    self.needs_commit = false;
    // A sync child's commit is cached until the parent commits.
    if (self.parent) |p| if (self.mode == .sync) {
        p.needs_commit = true;
    };
    return seq;
}

/// Unmap now: no buffer → the surface (and its subsurface tree) disappears.
pub fn unmap(self: *Surface) void {
    self.stageBuffer(.detach);
    _ = self.commit();
}

// ---- subsurface role (applies on the parent's commit) -----------------------

/// Make `self` a subsurface of `parent`. `sync` children apply their state on the
/// parent's next commit (atomic with it); `desync` children present on their own.
pub fn attachTo(self: *Surface, parent: *Surface, mode: Mode) void {
    std.debug.assert(self.subsurface == null);
    self.subsurface = c.wl_subcompositor_get_subsurface(self.display.globals.wl_subcompositor, self.surface, parent.surface).?;
    self.parent = parent;
    self.setMode(mode);
}

pub fn setMode(self: *Surface, mode: Mode) void {
    self.mode = mode;
    switch (mode) {
        .sync => c.wl_subsurface_set_sync(self.subsurface.?),
        .desync => c.wl_subsurface_set_desync(self.subsurface.?),
    }
    self.parent.?.needs_commit = true;
}

/// Position relative to the parent, logical units.
pub fn setPosition(self: *Surface, x: i32, y: i32) void {
    if (std.meta.eql(self.position, [2]i32{ x, y })) return;
    self.position = .{ x, y };
    c.wl_subsurface_set_position(self.subsurface.?, x, y);
    self.parent.?.needs_commit = true;
}

/// Stack directly above / below a sibling or the parent.
pub fn placeAbove(self: *Surface, other: *const Surface) void {
    c.wl_subsurface_place_above(self.subsurface.?, other.surface);
    self.parent.?.needs_commit = true;
}

pub fn placeBelow(self: *Surface, other: *const Surface) void {
    c.wl_subsurface_place_below(self.subsurface.?, other.surface);
    self.parent.?.needs_commit = true;
}

// ---- feedback / output tracking --------------------------------------------

/// Presentation feedback for the commit being sent; its sequence number. Null if 8
/// are already in flight (compositor far behind).
fn requestFeedback(self: *Surface) ?u64 {
    const slot = for (&self.feedbacks) |*f| {
        if (f.* == null) break f;
    } else {
        self.feedback_dropped += 1;
        return null;
    };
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

/// `output` was removed: this surface is no longer on it.
pub fn outputGone(self: *Surface, output: *c.struct_wl_output) void {
    for (&self.outputs) |*o| if (o.* == output) {
        o.* = null;
    };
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

const frame_l: c.struct_wl_callback_listener = .{ .done = struct {
    fn f(data: ?*anyopaque, cb: ?*c.struct_wl_callback, _: u32) callconv(.c) void {
        const self = from(data);
        c.wl_callback_destroy(cb);
        self.frame_cb = null;
        self.frame_wanted = true;
    }
}.f };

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
