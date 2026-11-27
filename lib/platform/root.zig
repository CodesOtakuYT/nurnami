//! L3 — platform: everything the runtime needs from the outside world, behind one
//! interface with two complete implementations (see docs/platform.md):
//!
//!   wayland  — lib/wl + lib/present: a compositor, dmabufs, explicit sync, seats;
//!   headless — no socket: surfaces keep their state, a virtual output's vsync
//!              paces frames and answers presentation feedback, swapchains are
//!              plain device images a test reads back, input is injected.
//!
//! The runtime holds a `Platform` and only calls through it; nothing above this
//! layer knows which one runs. Handles (`Surface`, `Window`, `Swapchain`, `Seat`) are
//! tagged pointers; each method dispatches once, here.
const std = @import("std");
const sys = @import("sys");
const gpu = @import("gpu");
const wl = @import("wl");
const vk = gpu.vk;
pub const Wayland = @import("Wayland.zig");
pub const Headless = @import("Headless.zig");

pub const Kind = enum { wayland, headless };

// ── shared types ──

/// A subsurface's commits: cached until the parent commits (`sync`) or applied on
/// their own (`desync`).
pub const Mode = wl.Surface.Mode;
/// One presentation result (timestamps on CLOCK_MONOTONIC).
pub const Presented = wl.Surface.Presented;
/// Feedback for the commit tagged `seq` (`presented == null`: discarded).
pub const Feedback = wl.Surface.Feedback;
pub const log_len = wl.Surface.log_len;
/// What a surface's buffers contain (an image description).
pub const ColorParams = wl.Color.Params;
/// A window's size and state to apply (the platform acks it with the next commit).
pub const Configure = wl.Window.Configure;
pub const Mods = wl.Input.Mods;
pub const Edge = wl.Window.Edge;

/// The surface feedback ring a presentation tracker reads.
/// `dropped`: commits that wanted feedback but got none (too many in flight).
pub const FeedbackLog = struct { log: *const [log_len]Feedback, total: u64, dropped: u64 = 0 };
/// Commit → scanout tracking over a surface's feedback log.
pub const Tracker = @import("Tracker.zig");

pub const Cursor = enum { hidden, default, pointer, text, grab, grabbing, ew_resize, ns_resize, nwse_resize, nesw_resize, crosshair };

/// Input, aimed at the owner of a surface (`Surface.setOwner`; null: not one of ours).
pub const Event = union(enum) {
    key: struct { keysym: u32, codepoint: u21, pressed: bool, repeat: bool = false, mods: Mods = .{} },
    pointer_motion: struct { target: ?*anyopaque, x: f32, y: f32 },
    pointer_button: struct { button: u32, pressed: bool, mods: Mods = .{} },
    pointer_axis: struct { axis: u32, value: f32, mods: Mods = .{} },
    pointer_relative: struct { dx: f32, dy: f32 },
    focus: struct { target: ?*anyopaque, keyboard: bool, entered: bool },
    /// Files dropped (owned: the consumer frees each path and the slice with the
    /// platform's allocator).
    drop: struct { target: ?*anyopaque, paths: [][:0]u8 },
    pen: Pen,

    pub const Pen = struct {
        target: ?*anyopaque,
        x: f32,
        y: f32,
        pressure: f32,
        tilt: [2]f32 = .{ 0, 0 },
        distance: f32 = 0,
        down: bool,
        near: bool,
        eraser: bool,
        buttons: u2 = 0,
    };
};

pub fn freePaths(gpa: std.mem.Allocator, paths: [][:0]u8) void {
    for (paths) |p| gpa.free(p);
    gpa.free(paths);
}

/// One frame to draw into a swapchain image: wait for `wait` (the compositor's
/// release) and signal `signal` (render done) in the drawing submission.
pub const Frame = struct {
    slot: usize,
    image: *gpu.Image,
    wait: ?vk.SemaphoreSubmitInfo = null,
    signal: ?vk.SemaphoreSubmitInfo = null,
};

/// Linear light in half floats (see gpu.color): what every surface is described as.
pub const format: vk.Format = .r16g16b16a16_sfloat;
pub const slots = 3;

// ── the platform ──

pub const Platform = union(Kind) {
    wayland: *Wayland,
    headless: *Headless,

    pub const Options = union(Kind) {
        wayland,
        headless: Headless.Options,
    };

    /// Connected and on `loop` (heap: listeners point into it).
    pub fn init(gpa: std.mem.Allocator, loop: *sys.Loop, o: Options) !Platform {
        return switch (o) {
            .wayland => .{ .wayland = try Wayland.create(gpa, loop) },
            .headless => |h| .{ .headless = try Headless.create(gpa, loop, h) },
        };
    }

    pub fn deinit(p: Platform) void {
        switch (p) {
            inline else => |x| x.destroy(),
        }
    }

    /// Right before each loop wait: send requests, arm the next wake.
    pub fn flush(p: Platform) void {
        switch (p) {
            inline else => |x| x.flush(),
        }
    }

    /// The DRM device the platform composites on (0: any).
    pub fn mainDevice(p: Platform) u64 {
        return switch (p) {
            .wayland => |w| w.display.dmabuf.main_device,
            .headless => 0,
        };
    }

    pub fn outputCount(p: Platform) usize {
        return switch (p) {
            .wayland => |w| w.display.outputs.items.len,
            .headless => 1,
        };
    }

    /// Live seats.
    pub fn seatCount(p: Platform) usize {
        return switch (p) {
            inline else => |x| x.seatCount(),
        };
    }

    pub fn seatAt(p: Platform, i: usize) Seat {
        return switch (p) {
            .wayland => |w| .{ .wayland = .{ .input = w.display.seats.items[i], .platform = w } },
            .headless => |h| .{ .headless = h.seats.items[i] },
        };
    }

    /// Free seats that went away (after their users dropped them).
    pub fn reapSeats(p: Platform) void {
        switch (p) {
            .wayland => |w| w.display.reapSeats(),
            .headless => {},
        }
    }

    /// A subsurface of `parent` (heap; `Surface.destroy`).
    pub fn createSurface(p: Platform, parent: Surface, mode: Mode) !Surface {
        return switch (p) {
            .wayland => |w| .{ .wayland = try w.createSurface(parent.wayland, mode) },
            .headless => |h| .{ .headless = try h.createSurface(parent.headless, mode) },
        };
    }

    /// A toplevel; its first configure is pending (`Window.takeConfigure`).
    pub fn createWindow(p: Platform, title: [:0]const u8, width: u32, height: u32) !Window {
        return switch (p) {
            .wayland => |w| .{ .wayland = try w.createWindow(title, width, height) },
            .headless => |h| .{ .headless = try h.createWindow(title, width, height) },
        };
    }

    /// `slots` images of `extent` presented on `surface`.
    pub fn createSwapchain(p: Platform, ctx: *const gpu.Context, drm: sys.drm.Device, surface: Surface, extent: vk.Extent2D) !Swapchain {
        return switch (p) {
            .wayland => |w| .{ .wayland = try w.createSwapchain(ctx, drm, surface.wayland, extent) },
            .headless => |h| .{ .headless = try h.createSwapchain(ctx, surface.headless, extent) },
        };
    }
};

// ── surfaces ──

/// A node of the surface tree. Persistent state is set by value (sent on change);
/// buffers, frame requests and feedback are staged; `commit` applies everything.
pub const Surface = union(Kind) {
    wayland: *Wayland.Surface,
    headless: *Headless.Surface,

    pub fn destroy(s: Surface) void {
        switch (s) {
            inline else => |x| x.destroy(),
        }
    }

    /// Whoever owns this surface: input aimed at it names this.
    pub fn setOwner(s: Surface, owner: *anyopaque) void {
        switch (s) {
            inline else => |x| x.setOwner(owner),
        }
    }

    pub fn setSize(s: Surface, w: i32, h: i32) void {
        switch (s) {
            inline else => |x| x.setSize(w, h),
        }
    }

    pub fn setSource(s: Surface, rect: ?[4]f64) void {
        switch (s) {
            inline else => |x| x.setSource(rect),
        }
    }

    pub fn setDescription(s: Surface, params: ColorParams) void {
        switch (s) {
            inline else => |x| x.setDescription(params),
        }
    }

    pub fn setPosition(s: Surface, x_: i32, y: i32) void {
        switch (s) {
            inline else => |x| x.setPosition(x_, y),
        }
    }

    pub fn setMode(s: Surface, m: Mode) void {
        switch (s) {
            inline else => |x| x.setMode(m),
        }
    }

    pub fn placeAbove(s: Surface, other: Surface) void {
        switch (s) {
            .wayland => |x| x.placeAbove(other.wayland),
            .headless => |x| x.placeAbove(other.headless),
        }
    }

    pub fn placeBelow(s: Surface, other: Surface) void {
        switch (s) {
            .wayland => |x| x.placeBelow(other.wayland),
            .headless => |x| x.placeBelow(other.headless),
        }
    }

    /// Something only this surface's commit applies (a child went away …).
    pub fn touch(s: Surface) void {
        switch (s) {
            inline else => |x| x.touch(),
        }
    }

    /// Show `rgba` (premultiplied, linear) over the whole surface from the next commit.
    pub fn stageSolid(s: Surface, rgba: [4]f32) void {
        switch (s) {
            inline else => |x| x.stageSolid(rgba),
        }
    }

    /// Unmap with the next commit.
    pub fn stageDetach(s: Surface) void {
        switch (s) {
            inline else => |x| x.stageDetach(),
        }
    }

    pub fn dirty(s: Surface) bool {
        return switch (s) {
            inline else => |x| x.dirty(),
        };
    }

    /// The one commit; the feedback sequence if a swapchain staged feedback.
    pub fn commit(s: Surface) ?u64 {
        return switch (s) {
            inline else => |x| x.commit(),
        };
    }

    /// The output wants a new frame (the last frame request was answered).
    pub fn frameWanted(s: Surface) bool {
        return switch (s) {
            inline else => |x| x.frameWanted(),
        };
    }

    /// Preferred scale ×120.
    pub fn scale120(s: Surface) u32 {
        return switch (s) {
            inline else => |x| x.scale120(),
        };
    }

    pub fn presented(s: Surface) ?Presented {
        return switch (s) {
            inline else => |x| x.presented(),
        };
    }

    pub fn feedbackLog(s: Surface) FeedbackLog {
        return switch (s) {
            inline else => |x| x.feedbackLog(),
        };
    }
};

// ── windows ──

pub const Window = union(Kind) {
    wayland: *Wayland.Window,
    headless: *Headless.Window,

    pub fn destroy(w: Window) void {
        switch (w) {
            inline else => |x| x.destroy(),
        }
    }

    pub fn root(w: Window) Surface {
        return switch (w) {
            .wayland => |x| .{ .wayland = &x.root },
            .headless => |x| .{ .headless = &x.root },
        };
    }

    /// The configure to apply now (cleared); acked with the root's next commit.
    pub fn takeConfigure(w: Window) ?Configure {
        return switch (w) {
            inline else => |x| x.takeConfigure(),
        };
    }

    pub fn setTitle(w: Window, t: [:0]const u8) void {
        switch (w) {
            inline else => |x| x.setTitle(t),
        }
    }

    pub fn setFullscreen(w: Window, on: bool) void {
        switch (w) {
            inline else => |x| x.setFullscreen(on),
        }
    }

    pub fn closeRequested(w: Window) bool {
        return switch (w) {
            inline else => |x| x.closeRequested(),
        };
    }

    /// A close asked for since the last call (the app may decline it: asked
    /// again, it's seen again).
    pub fn takeCloseRequest(w: Window) bool {
        return switch (w) {
            inline else => |x| x.takeCloseRequest(),
        };
    }

    /// The compositor moves the window with `seat`'s pointer or pen, during the
    /// press that started it (its implicit grab); without one this does nothing.
    pub fn move(w: Window, seat: Seat) void {
        switch (w) {
            .wayland => |x| x.move(seat.wayland.input),
            .headless => |x| x.grabMove(seat.headless),
        }
    }

    pub fn resize(w: Window, seat: Seat, edge: Edge) void {
        switch (w) {
            .wayland => |x| x.resize(seat.wayland.input, edge),
            .headless => |x| x.grabResize(seat.headless, edge),
        }
    }

    pub fn setMaximized(w: Window, on: bool) void {
        switch (w) {
            inline else => |x| x.setMaximized(on),
        }
    }

    pub fn minimize(w: Window) void {
        switch (w) {
            .wayland => |x| x.window.minimize(),
            .headless => |x| x.minimized = true,
        }
    }
};

// ── swapchains ──

/// Images presented on one surface. Replacing one never unmaps: the old one is
/// retired and freed once `released`. When the surface itself goes, its owner
/// stages and commits the unmap, then `orphan`s every swapchain of it; they are
/// freed the same way. Nothing here waits on the GPU or the compositor.
pub const Swapchain = union(Kind) {
    wayland: *Wayland.Swapchain,
    headless: *Headless.Swapchain,

    /// The surface is going away: never touch it again (free once `released`).
    pub fn orphan(s: Swapchain) void {
        switch (s) {
            inline else => |x| x.orphan(),
        }
    }

    pub fn released(s: Swapchain) bool {
        return switch (s) {
            inline else => |x| x.released(),
        };
    }

    /// Free a retired swapchain once `released`; never touches the surface.
    pub fn destroyReleased(s: Swapchain) void {
        switch (s) {
            inline else => |x| x.destroyReleased(),
        }
    }

    pub fn extent(s: Swapchain) vk.Extent2D {
        return switch (s) {
            inline else => |x| x.extent(),
        };
    }

    pub fn images(s: Swapchain) [slots]*gpu.Image {
        return switch (s) {
            inline else => |x| x.images(),
        };
    }

    /// The output wants a frame and an image is free.
    pub fn ready(s: Swapchain) bool {
        return switch (s) {
            inline else => |x| x.ready(),
        };
    }

    /// A free image to draw in `cmd` (on queue family `family`): taken back from
    /// the compositor's queue first.
    pub fn next(s: Swapchain, cmd: vk.CommandBufferProxy, family: u32) !Frame {
        return switch (s) {
            inline else => |x| x.next(cmd, family),
        };
    }

    /// Last in the frame's commands: hand the image to the compositor's queue.
    pub fn finish(s: Swapchain, frame: Frame, cmd: vk.CommandBufferProxy, family: u32) void {
        switch (s) {
            inline else => |x| x.finish(frame, cmd, family),
        }
    }

    /// Stage `frame` (rendered by submission `submitted` on `timeline`) with a frame
    /// request and feedback, for the owner's next commit.
    pub fn present(s: Swapchain, frame: Frame, timeline: *const gpu.Timeline, submitted: u64) !void {
        switch (s) {
            inline else => |x| try x.present(frame, timeline, submitted),
        }
    }
};

// ── seats ──

pub const Seat = union(Kind) {
    wayland: struct { input: *wl.Input, platform: *Wayland },
    headless: *Headless.Seat,

    pub fn eql(a: Seat, b: Seat) bool {
        return std.meta.eql(a, b);
    }

    pub fn gone(s: Seat) bool {
        return switch (s) {
            .wayland => |w| w.input.gone,
            .headless => false,
        };
    }

    /// Queue key repeats that are due.
    pub fn tick(s: Seat, now: i64) void {
        switch (s) {
            .wayland => |w| w.input.tick(now),
            .headless => {},
        }
    }

    pub fn nextRepeat(s: Seat) ?i64 {
        return switch (s) {
            .wayland => |w| w.input.nextRepeat(),
            .headless => null,
        };
    }

    /// Move the queued events into `out` (cleared first).
    pub fn drain(s: Seat, gpa: std.mem.Allocator, out: *std.ArrayList(Event)) !void {
        out.clearRetainingCapacity();
        switch (s) {
            .wayland => |w| for (w.input.drain()) |e| try out.append(gpa, Wayland.event(e)),
            .headless => |h| try h.drain(gpa, out),
        }
    }

    pub fn setCursor(s: Seat, cu: Cursor) void {
        switch (s) {
            .wayland => |w| w.platform.setCursor(w.input, cu),
            .headless => |h| h.cursor = cu,
        }
    }
};

test {
    std.testing.refAllDecls(@This());
    _ = Headless;
}
