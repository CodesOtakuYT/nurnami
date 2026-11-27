//! The headless platform: no socket, no compositor, no sound card — the whole
//! stack above runs unchanged (tests, renders on a server).
//!
//!   * one virtual output: size, scale and refresh chosen at creation;
//!   * surfaces keep their state; a commit takes effect at once;
//!   * vsync on the monotonic clock: a frame request made by a commit is answered,
//!     and its presentation reported, at the first vblank after the commit (the
//!     loop is woken for it);
//!   * swapchains are plain device images; the image a surface shows is readable
//!     (`Surface.shown`);
//!   * input is injected (`inject`) into the seat's queue, the same events a
//!     compositor would send.
const Headless = @This();
const std = @import("std");
const sys = @import("sys");
const gpu = @import("gpu");
const platform = @import("root.zig");
const vk = gpu.vk;

pub const Options = struct {
    /// The virtual output (logical size, scale ×120, refresh period).
    size: [2]u32 = .{ 1920, 1080 },
    scale120: u32 = 120,
    refresh_ns: i64 = 16_666_667,
    /// Virtual: time jumps to the next deadline whenever nothing is in flight
    /// (tests: fast and exact). Real: wall-clock pacing.
    clock: enum { virtual, real } = .virtual,
};

gpa: std.mem.Allocator,
loop: *sys.Loop,
o: Options,
/// Vblank k is at `epoch + k * refresh`.
epoch: i64,
/// Every live surface (vsync answers their frame requests and feedback).
surfaces: std.ArrayList(*Surface) = .empty,
seats: std.ArrayList(*Seat) = .empty,

pub fn create(gpa: std.mem.Allocator, loop: *sys.Loop, o: Options) !*Headless {
    const h = try gpa.create(Headless);
    errdefer gpa.destroy(h);
    if (o.clock == .virtual) {
        sys.time.useVirtual();
        loop.drives_clock = true;
    }
    h.* = .{ .gpa = gpa, .loop = loop, .o = o, .epoch = sys.time.monotonicNs() };
    // Frames presented but not rendered yet: virtual time waits for the GPU
    // (else a loaded GPU falls behind a clock that never waits for it).
    if (o.clock == .virtual) loop.hold(.{ .ctx = h, .busy = gpuBusy });
    const seat = try gpa.create(Seat);
    seat.* = .{};
    try h.seats.append(gpa, seat);
    return h;
}

fn gpuBusy(ctx: *anyopaque) bool {
    const h: *Headless = @ptrCast(@alignCast(ctx));
    for (h.surfaces.items) |s| {
        const im = switch (s.content) {
            .image => |x| x,
            else => continue,
        };
        if (!im.swapchain.done(im.slot)) return true;
    }
    return false;
}

pub fn destroy(h: *Headless) void {
    if (h.o.clock == .virtual) h.loop.unhold(h);
    std.debug.assert(h.surfaces.items.len == 0);
    h.surfaces.deinit(h.gpa);
    for (h.seats.items) |s| {
        for (s.events.items) |e| if (e == .drop) platform.freePaths(h.gpa, e.drop.paths);
        s.events.deinit(h.gpa);
        h.gpa.destroy(s);
    }
    h.seats.deinit(h.gpa);
    if (h.o.clock == .virtual) {
        h.loop.drives_clock = false;
        sys.time.useReal();
    }
    h.gpa.destroy(h);
}

pub fn seatCount(h: *const Headless) usize {
    return h.seats.items.len;
}

/// Queue input as if the compositor sent it (to the first seat).
pub fn inject(h: *Headless, e: platform.Event) !void {
    try h.seats.items[0].events.append(h.gpa, e);
}

/// The first vblank strictly after `t`.
pub fn nextVblank(h: *const Headless, t: i64) i64 {
    const k = @divFloor(t - h.epoch, h.o.refresh_ns) + 1;
    return h.epoch + k * h.o.refresh_ns;
}

/// Answer what the vblanks up to now answered; wake the loop at the next one due.
pub fn flush(h: *Headless) void {
    const now = sys.time.monotonicNs();
    var due: ?i64 = null;
    // Something delivered wakes the loop at once, as a readable socket would.
    var delivered = false;
    for (h.surfaces.items) |s| {
        if (s.frame_due) |t| {
            if (t <= now) {
                s.frame_due = null;
                s.frame_wanted = true;
                delivered = true;
            } else due = if (due) |d| @min(d, t) else t;
        }
        var i: usize = 0;
        while (i < s.pending.items.len) {
            const p = s.pending.items[i];
            if (p.at <= now) {
                s.finish(p.seq, .{ .time_ns = @intCast(p.at), .refresh_ns = @intCast(h.o.refresh_ns), .seq = @intCast(@divFloor(p.at - h.epoch, h.o.refresh_ns)), .flags = 1 });
                _ = s.pending.orderedRemove(i);
                delivered = true;
            } else {
                due = if (due) |d| @min(d, p.at) else p.at;
                i += 1;
            }
        }
    }
    for (h.seats.items) |st| if (st.events.items.len > 0) {
        delivered = true;
    };
    if (delivered) h.loop.wakeAt(now) else if (due) |t| h.loop.wakeAt(t);
}

// ── surfaces ──

pub const Content = union(enum) {
    none,
    solid: [4]f32,
    image: struct { swapchain: *Swapchain, slot: usize },
};

pub const Surface = struct {
    platform: *Headless,
    owner: ?*anyopaque = null,
    parent: ?*Surface = null,
    /// Bottom → top.
    children: std.ArrayList(*Surface) = .empty,
    mode: platform.Mode = .desync,
    size: [2]i32 = .{ 0, 0 },
    source: ?[4]f64 = null,
    description: ?platform.ColorParams = null,
    position: [2]i32 = .{ 0, 0 },
    /// What the surface shows (applied by `commit`) and what the next commit brings.
    content: Content = .none,
    staged: ?Content = null,
    staged_frame: bool = false,
    staged_feedback: bool = false,
    /// State changed since the last commit.
    changed: bool = true,
    frame_wanted: bool = true,
    /// The vblank that answers the outstanding frame request.
    frame_due: ?i64 = null,
    pending: std.ArrayList(struct { seq: u64, at: i64 }) = .empty,
    last: ?platform.Presented = null,
    log: [platform.log_len]platform.Feedback = undefined,
    log_total: u64 = 0,
    next_seq: u64 = 1,
    commits: u64 = 0,

    fn init(s: *Surface, h: *Headless) !void {
        s.* = .{ .platform = h };
        try h.surfaces.append(h.gpa, s);
    }

    fn deinit(s: *Surface) void {
        const h = s.platform;
        for (h.surfaces.items, 0..) |x, i| if (x == s) {
            _ = h.surfaces.swapRemove(i);
            break;
        };
        if (s.parent) |p| {
            for (p.children.items, 0..) |x, i| if (x == s) {
                _ = p.children.orderedRemove(i);
                break;
            };
            p.changed = true;
        }
        s.children.deinit(h.gpa);
        s.pending.deinit(h.gpa);
    }

    pub fn destroy(s: *Surface) void {
        s.deinit();
        s.platform.gpa.destroy(s);
    }

    pub fn setOwner(s: *Surface, owner: *anyopaque) void {
        s.owner = owner;
    }
    pub fn setSize(s: *Surface, w: i32, h: i32) void {
        if (std.meta.eql(s.size, [2]i32{ w, h })) return;
        s.size = .{ w, h };
        s.changed = true;
    }
    pub fn setSource(s: *Surface, rect: ?[4]f64) void {
        if (std.meta.eql(s.source, rect)) return;
        s.source = rect;
        s.changed = true;
    }
    pub fn setDescription(s: *Surface, p: platform.ColorParams) void {
        if (s.description) |d| if (std.meta.eql(d, p)) return;
        s.description = p;
        s.changed = true;
    }
    pub fn setPosition(s: *Surface, x: i32, y: i32) void {
        if (std.meta.eql(s.position, [2]i32{ x, y })) return;
        s.position = .{ x, y };
        s.parent.?.changed = true;
    }
    pub fn setMode(s: *Surface, m: platform.Mode) void {
        s.mode = m;
        s.parent.?.changed = true;
    }
    pub fn placeAbove(s: *Surface, o: *Surface) void {
        s.restack(o, true);
    }
    pub fn placeBelow(s: *Surface, o: *Surface) void {
        s.restack(o, false);
    }
    fn restack(s: *Surface, o: *Surface, above: bool) void {
        const p = s.parent.?;
        const list = &p.children;
        for (list.items, 0..) |x, i| if (x == s) {
            _ = list.orderedRemove(i);
            break;
        };
        // Relative to the parent itself: the bottom or the top.
        const at = if (o == p) 0 else for (list.items, 0..) |x, i| {
            if (x == o) break if (above) i + 1 else i;
        } else list.items.len;
        list.insertAssumeCapacity(at, s);
        p.changed = true;
    }
    pub fn touch(s: *Surface) void {
        s.changed = true;
    }
    pub fn stageSolid(s: *Surface, rgba: [4]f32) void {
        s.staged = .{ .solid = rgba };
    }
    pub fn stageDetach(s: *Surface) void {
        s.staged = .none;
    }
    pub fn dirty(s: *Surface) bool {
        return s.changed or s.staged != null or s.staged_frame or s.staged_feedback;
    }
    pub fn commit(s: *Surface) ?u64 {
        const h = s.platform;
        const now = sys.time.monotonicNs();
        if (s.staged) |c| s.content = c;
        s.staged = null;
        if (s.staged_frame) {
            std.debug.assert(s.frame_due == null);
            s.frame_wanted = false;
            s.frame_due = h.nextVblank(now);
        }
        var seq: ?u64 = null;
        if (s.staged_feedback) {
            seq = s.next_seq;
            s.next_seq += 1;
            s.pending.append(h.gpa, .{ .seq = seq.?, .at = h.nextVblank(now) }) catch @panic("oom");
        }
        s.staged_frame = false;
        s.staged_feedback = false;
        s.changed = false;
        s.commits += 1;
        if (s.parent) |p| if (s.mode == .sync) {
            p.changed = true;
        };
        return seq;
    }
    pub fn frameWanted(s: *Surface) bool {
        return s.frame_wanted;
    }
    pub fn scale120(s: *Surface) u32 {
        return s.platform.o.scale120;
    }
    pub fn presented(s: *Surface) ?platform.Presented {
        return s.last;
    }
    pub fn feedbackLog(s: *Surface) platform.FeedbackLog {
        return .{ .log = &s.log, .total = s.log_total };
    }

    fn finish(s: *Surface, seq: u64, p: platform.Presented) void {
        s.last = p;
        s.log[s.log_total % platform.log_len] = .{ .seq = seq, .presented = p };
        s.log_total += 1;
    }

    /// The image this surface shows (null: nothing, or solid content), with the
    /// submission that rendered it.
    pub fn shown(s: *const Surface) ?struct { image: *gpu.Image, timeline: *const gpu.Timeline, value: u64 } {
        const im = switch (s.content) {
            .image => |x| x,
            else => return null,
        };
        const ls = im.swapchain.last_submit[im.slot] orelse return null;
        return .{ .image = im.swapchain.images_[im.slot], .timeline = ls.timeline, .value = ls.value };
    }
};

pub fn createSurface(h: *Headless, parent: *Surface, mode: platform.Mode) !*Surface {
    const s = try h.gpa.create(Surface);
    errdefer h.gpa.destroy(s);
    try s.init(h);
    s.parent = parent;
    s.mode = mode;
    try parent.children.append(h.gpa, s);
    parent.changed = true;
    return s;
}

// ── windows ──

pub const Window = struct {
    platform: *Headless,
    root: Surface,
    title: std.ArrayList(u8) = .empty,
    size: [2]i32,
    pending: ?platform.Configure,
    close_requested: bool = false,
    serial: u32 = 1,
    /// What the app asked of the window manager (tests read these).
    moves: u32 = 0,
    last_edge: ?platform.Edge = null,
    minimized: bool = false,

    pub fn destroy(w: *Window) void {
        w.root.deinit();
        w.title.deinit(w.platform.gpa);
        w.platform.gpa.destroy(w);
    }
    pub fn takeConfigure(w: *Window) ?platform.Configure {
        const cfg = w.pending orelse return null;
        w.pending = null;
        w.root.changed = true; // the ack rides on the next commit
        return cfg;
    }
    pub fn setTitle(w: *Window, t: [:0]const u8) void {
        w.title.clearRetainingCapacity();
        w.title.appendSlice(w.platform.gpa, t) catch @panic("oom");
    }
    pub fn setFullscreen(w: *Window, on: bool) void {
        const o = w.platform.o.size;
        w.serial += 1;
        w.pending = if (on)
            .{ .serial = w.serial, .width = @intCast(o[0]), .height = @intCast(o[1]), .constrained = true, .fullscreen = true }
        else
            .{ .serial = w.serial, .width = w.size[0], .height = w.size[1] };
    }
    pub fn closeRequested(w: *const Window) bool {
        return w.close_requested;
    }
    pub fn setMaximized(w: *Window, on: bool) void {
        const o = w.platform.o.size;
        w.serial += 1;
        w.pending = if (on)
            .{ .serial = w.serial, .width = @intCast(o[0]), .height = @intCast(o[1]), .constrained = true, .maximized = true }
        else
            .{ .serial = w.serial, .width = w.size[0], .height = w.size[1] };
    }
    /// As if the user resized the window.
    pub fn resize(w: *Window, width: u32, height: u32) void {
        w.size = .{ @intCast(width), @intCast(height) };
        w.serial += 1;
        w.pending = .{ .serial = w.serial, .width = w.size[0], .height = w.size[1] };
    }
};

pub fn createWindow(h: *Headless, title: [:0]const u8, width: u32, height: u32) !*Window {
    const w = try h.gpa.create(Window);
    errdefer h.gpa.destroy(w);
    w.* = .{ .platform = h, .root = undefined, .size = .{ @intCast(width), @intCast(height) }, .pending = .{ .serial = 1, .width = @intCast(width), .height = @intCast(height) } };
    try w.root.init(h);
    w.setTitle(title);
    return w;
}

// ── swapchains ──

pub const Swapchain = struct {
    platform: *Headless,
    ctx: *const gpu.Context,
    surface: *Surface,
    ext: vk.Extent2D,
    ids: [platform.slots]gpu.ImageId,
    images_: [platform.slots]*gpu.Image,
    last_submit: [platform.slots]?struct { timeline: *const gpu.Timeline, value: u64 } = @splat(null),

    fn onSurface(s: *const Swapchain, slot: usize) bool {
        const on = struct {
            fn f(c: ?Content, sc: *const Swapchain, i: usize) bool {
                const x = c orelse return false;
                return x == .image and x.image.swapchain == sc and x.image.slot == i;
            }
        }.f;
        return on(s.surface.content, s, slot) or on(s.surface.staged, s, slot);
    }

    fn done(s: *const Swapchain, slot: usize) bool {
        const ls = s.last_submit[slot] orelse return true;
        const v = s.ctx.device.getSemaphoreCounterValue(ls.timeline.semaphore) catch return false;
        return v >= ls.value;
    }

    fn free(s: *const Swapchain) ?usize {
        for (0..platform.slots) |i| if (!s.onSurface(i) and s.done(i)) return i;
        return null;
    }

    pub fn destroy(s: *Swapchain) void {
        // Final teardown (GPU idle): what the surface shows of ours goes away.
        if (s.surface.content == .image and s.surface.content.image.swapchain == s) s.surface.content = .none;
        if (s.surface.staged) |c| if (c == .image and c.image.swapchain == s) {
            s.surface.staged = null;
        };
        s.freeImages();
    }
    pub fn released(s: *Swapchain) bool {
        for (0..platform.slots) |i| if (s.onSurface(i) or !s.done(i)) return false;
        return true;
    }
    pub fn destroyReleased(s: *Swapchain) void {
        std.debug.assert(s.released());
        s.freeImages();
    }
    fn freeImages(s: *Swapchain) void {
        for (s.ids) |id| s.ctx.resources.destroy(s.ctx, .image, id);
        s.platform.gpa.destroy(s);
    }
    pub fn extent(s: *Swapchain) vk.Extent2D {
        return s.ext;
    }
    pub fn images(s: *Swapchain) [platform.slots]*gpu.Image {
        return s.images_;
    }
    pub fn ready(s: *Swapchain) bool {
        return s.surface.frame_wanted and s.free() != null;
    }
    pub fn next(s: *Swapchain, cmd: vk.CommandBufferProxy) !platform.Frame {
        const i = s.free().?; // callers check ready()
        s.images_[i].initBarrier(cmd, gpu.Scope.render_target);
        return .{ .slot = i, .image = s.images_[i] };
    }
    pub fn present(s: *Swapchain, f: platform.Frame, timeline: *const gpu.Timeline, submitted: u64) !void {
        s.last_submit[f.slot] = .{ .timeline = timeline, .value = submitted };
        s.surface.staged = .{ .image = .{ .swapchain = s, .slot = f.slot } };
        s.surface.staged_frame = true;
        s.surface.staged_feedback = true;
    }
};

pub fn createSwapchain(h: *Headless, ctx: *const gpu.Context, surface: *Surface, ext: vk.Extent2D) !*Swapchain {
    const s = try h.gpa.create(Swapchain);
    errdefer h.gpa.destroy(s);
    s.* = .{ .platform = h, .ctx = ctx, .surface = surface, .ext = ext, .ids = undefined, .images_ = undefined };
    var made: usize = 0;
    errdefer for (s.ids[0..made]) |id| ctx.resources.destroy(ctx, .image, id);
    for (&s.ids, &s.images_) |*id, *img| {
        id.* = try ctx.resources.createImage(ctx, "headless: swapchain image", .{
            .format = platform.format,
            .extent = ext,
            .usage = .{ .color_attachment = true, .storage = true, .transfer_dst = true, .transfer_src = true, .sampled = true },
            .tiling = .device,
        });
        img.* = ctx.resources.get(.image, id.*);
        made += 1;
    }
    return s;
}

// ── seats ──

pub const Seat = struct {
    events: std.ArrayList(platform.Event) = .empty,
    cursor: platform.Cursor = .default,
};

test "vsync answers a frame request and feedback at the next vblank" {
    const gpa = std.testing.allocator;
    var loop = sys.Loop.init(8);
    defer loop.deinit();
    const h = try create(gpa, &loop, .{ .refresh_ns = 4 * std.time.ns_per_ms });
    defer h.destroy();
    const w = try h.createWindow("t", 320, 200);
    defer w.destroy();
    try std.testing.expect(w.takeConfigure() != null);
    const child = try h.createSurface(&w.root, .sync);
    defer child.destroy();
    child.stageSolid(.{ 1, 0, 0, 1 });
    child.staged_frame = true;
    child.staged_feedback = true;
    const seq = child.commit().?;
    try std.testing.expect(!child.frameWanted());
    try std.testing.expect(w.root.dirty()); // a sync child's commit waits for the parent
    while (true) {
        h.flush();
        if (child.frameWanted() and child.feedbackLog().total > 0) break;
        loop.run(1);
    }
    const fl = child.feedbackLog();
    try std.testing.expectEqual(@as(u64, 1), fl.total);
    try std.testing.expectEqual(seq, fl.log[0].seq);
    try std.testing.expect(child.content == .solid);
}
