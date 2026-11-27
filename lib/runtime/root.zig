//! L4 — runtime: orchestrates every lower layer.
//!
//! * `Device` per usable GPU (context, recorder, descriptor heap, render node). Nothing
//!   assumes one GPU: every layer names its device.
//! * `Window` = xdg toplevel whose root is a `Layer`.
//! * `Layer` = one wl_surface in a tree. Content is one of
//!     - views:    runtime-owned swapchain; any number of `scene.View`s composed into it
//!                 (multiple viewports per surface), input hit-tested per view;
//!     - custom:   runtime-owned swapchain drawn by a component (video, compositor);
//!     - solid:    single-pixel buffer scaled by the viewport (no GPU work at all).
//!   Content changes go through one transition (`Layer.setContent`).
//!   Layers can be re-stacked, moved, resized, hidden, removed, switched between sync
//!   and desync, and cropped (viewport source). Each records presentation feedback.
//!
//! One `tick` = route input, then walk every tree children-first: draw/attach what is
//! due and commit; a parent commits after its children so `sync` children and stacking
//! changes land atomically with it. Then flush and wait on io_uring.
const std = @import("std");
pub const flex = @import("flex");
const layer_log = std.log.scoped(.layer);
pub const sys = @import("sys");
pub const gpu = @import("gpu");
pub const platform = @import("platform");
pub const scene = @import("scene");
pub const text = @import("text");
pub const media = @import("media");
pub const vector = @import("vector");
pub const annotate = @import("annotate");
pub const fft = @import("fft");
pub const Video = @import("Video.zig");
pub const VideoStream = @import("VideoStream.zig");
pub const Player = @import("Player.zig");
pub const Compositor = @import("Compositor.zig");
pub const audio = @import("audio");
pub const dbus = @import("dbus");
pub const portal = @import("portal");
pub const store = @import("store");
pub const Document = store.Document;
pub const Files = store.Files;
const vk = gpu.vk;

pub const Device = struct {
    ctx: gpu.Context,
    rec: gpu.Recorder,
    heap: gpu.Heap,
    drm: sys.drm.Device,
    /// FFmpeg hwdevice + YCbCr converter for this GPU, created on first video use.
    media_device: ?media.Device = null,
    converter_: ?media.Converter = null,
    gpa: std.mem.Allocator = undefined,

    pub fn mediaDevice(d: *Device) !*media.Device {
        if (d.media_device == null) d.media_device = try media.Device.init(&d.ctx);
        return &d.media_device.?;
    }

    pub fn converter(d: *Device) !*media.Converter {
        if (d.converter_ == null) d.converter_ = media.Converter.init(d.gpa, &d.ctx);
        return &d.converter_.?;
    }

    fn init(d: *Device, gpa: std.mem.Allocator, inst: *const gpu.Instance, physical: vk.PhysicalDevice) !void {
        d.ctx = try gpu.Context.init(gpa, inst, physical);
        errdefer d.ctx.deinit(gpa);
        d.rec = try gpu.Recorder.init(&d.ctx, gpa, d.ctx.main);
        errdefer d.rec.deinit(&d.ctx);
        d.heap = try gpu.Heap.init(&d.ctx, gpa);
        d.drm = sys.drm.Device.open(d.ctx.drm_render);
        d.media_device = null;
        d.converter_ = null;
        d.gpa = gpa;
    }

    /// Free `item` once every command recorded on this device's recorder so far
    /// (including an open command buffer) has run: GPU resources a layer, video or
    /// compositor drew with go away through this, never while a frame reads them.
    pub fn retire(d: *Device, item: gpu.Retire.Item) void {
        d.ctx.retire.after(&d.rec.timeline, d.rec.horizon(), item);
    }

    /// Process teardown.
    fn deinit(d: *Device) void {
        const gpa = d.gpa;
        d.ctx.device.deviceWaitIdle() catch {};
        // Everything queued has run: free it now, while the heap its descriptor
        // slots belong to still exists.
        d.ctx.retire.collect(&d.ctx);
        if (d.converter_) |*c_| c_.deinit();
        if (d.media_device) |*m| m.deinit();
        d.drm.close();
        d.heap.deinit(&d.ctx, gpa);
        d.rec.deinit(&d.ctx);
        d.ctx.deinit(gpa);
    }
};

pub const Runtime = struct {
    gpa: std.mem.Allocator,
    instance: gpu.Instance,
    /// One per usable GPU, in `instance.usable` order.
    devices: []*Device,
    loop: sys.Loop,
    /// The outside world: Wayland, or headless (tests, servers).
    platform: platform.Platform,
    /// `loop.held_since` last reported (diagnostics).
    held_reported: i64 = 0,
    /// Scratch for draining a seat's events.
    events: std.ArrayList(platform.Event) = .empty,
    windows: std.ArrayList(*Window) = .empty,
    streams: std.ArrayList(*VideoStream) = .empty,
    players: std.ArrayList(*Player) = .empty,
    /// PipeWire on this loop and the session-daemon connection (first audio use).
    pw: ?*audio.pipewire.Context = null,
    pw_session: ?audio.pipewire.Core = null,
    /// The session D-Bus (desktop portals: file dialogs …), on this loop; opened
    /// on first use.
    bus: ?*dbus.Bus = null,
    /// The process (set by the app: `setProcess`): file access, environment, and
    /// the app's name (its state directory).
    files: ?Files = null,
    /// SIGINT/SIGTERM (sys.Signals): apps leave their loop on `stopRequested`.
    signals: sys.Signals = undefined,
    /// Per-seat input focus (one entry per live wl seat).
    seats: std.ArrayList(Seat) = .empty,
    /// Swapchains of surfaces that went away (layers removed), freed once the
    /// compositor and the GPU are done with them.
    orphans: std.ArrayList(platform.Swapchain) = .empty,

    /// Heap-allocated: wl listeners hold pointers into it.
    pub fn create(gpa: std.mem.Allocator, on: platform.Platform.Options) !*Runtime {
        const rt = try gpa.create(Runtime);
        errdefer gpa.destroy(rt);
        rt.* = .{ .gpa = gpa, .instance = undefined, .devices = &.{}, .loop = sys.Loop.init(256), .platform = undefined };
        errdefer rt.loop.deinit();
        // Before any thread exists (Vulkan driver, FFmpeg, PipeWire threads inherit
        // the mask): stop requests then only arrive through the loop.
        try rt.signals.install(&rt.loop);
        errdefer rt.signals.uninstall();
        rt.instance = try gpu.Instance.init(gpa, .{});
        errdefer rt.instance.deinit(gpa);
        rt.devices = try gpa.alloc(*Device, rt.instance.usable.len);
        var made: usize = 0;
        errdefer {
            for (rt.devices[0..made]) |d| {
                d.deinit();
                gpa.destroy(d);
            }
            gpa.free(rt.devices);
        }
        for (rt.devices, rt.instance.usable) |*d, p| {
            d.* = try gpa.create(Device);
            d.*.init(gpa, &rt.instance, p) catch |e| {
                gpa.destroy(d.*);
                return e;
            };
            made += 1;
        }
        rt.platform = try platform.Platform.init(gpa, &rt.loop, on);
        return rt;
    }

    pub fn destroy(rt: *Runtime) void {
        const gpa = rt.gpa;
        // Windows own their layer trees, which own video views; a stream (and its
        // Player) goes with its last view. Streams with no view left are freed here.
        while (rt.windows.items.len > 0) rt.windows.items[0].destroy();
        while (rt.streams.items.len > 0) rt.streams.items[0].destroy();
        std.debug.assert(rt.players.items.len == 0);
        rt.drainOrphans();
        rt.windows.deinit(gpa);
        rt.streams.deinit(gpa);
        rt.seats.deinit(gpa);
        rt.players.deinit(gpa);
        rt.events.deinit(gpa);
        rt.platform.deinit();
        if (rt.bus) |b| {
            b.deinit();
            gpa.destroy(b);
        }
        if (rt.pw_session) |core| core.disconnect();
        if (rt.pw) |p| {
            p.deinit();
            gpa.destroy(p);
        }
        rt.loop.deinit();
        rt.signals.uninstall();
        for (rt.devices) |d| {
            d.deinit();
            gpa.destroy(d);
        }
        gpa.free(rt.devices);
        rt.instance.deinit(gpa);
        gpa.destroy(rt);
    }

    /// One loop iteration: route input, apply window resizes, feed media, render and
    /// commit every tree (children first), flush, wait in io_uring. Everything that
    /// can make progress wakes the loop through an fd: Wayland, PipeWire, decode
    /// threads' eventfds, buffer-release eventfds, signals.
    pub fn tick(rt: *Runtime) !void {
        rt.routeInput();
        // Configure state machine: apply the compositor's latest configure to the
        // layer tree; its ack rides on the root's next commit (this tick).
        for (rt.windows.items) |w| if (w.surface.takeConfigure()) |cfg| {
            w.root.resize(@floatFromInt(cfg.width), @floatFromInt(cfg.height));
            w.fullscreen = cfg.fullscreen;
            w.maximized = cfg.maximized;
        };
        if (rt.pw) |p| p.dispatch();
        if (rt.bus) |b| b.dispatch();
        for (rt.players.items) |p| try p.update();
        for (rt.streams.items) |s| try s.update();
        for (rt.windows.items) |w| try w.root.update();
        rt.freeOrphans();
        rt.platform.flush();
        rt.loop.run(1);
        rt.reportHeld();
    }

    fn freeOrphans(rt: *Runtime) void {
        var i: usize = 0;
        while (i < rt.orphans.items.len) {
            const sc = rt.orphans.items[i];
            if (sc.released()) {
                sc.destroyReleased();
                _ = rt.orphans.swapRemove(i);
            } else i += 1;
        }
    }

    /// Teardown: wait (at most 2 s) for the compositor to give the orphaned
    /// swapchains back; one that never comes back is leaked, not waited on forever.
    fn drainOrphans(rt: *Runtime) void {
        const until = sys.time.monotonicNs() + 2 * std.time.ns_per_s;
        while (true) {
            rt.freeOrphans();
            if (rt.orphans.items.len == 0) break;
            if (sys.time.monotonicNs() > until) {
                std.log.err("runtime: {d} swapchain(s) never released by the compositor; leaking them", .{rt.orphans.items.len});
                break;
            }
            rt.platform.flush();
            rt.loop.run(1);
        }
        rt.orphans.deinit(rt.gpa);
    }

    /// Virtual time held (nothing scheduled, nothing busy): say what each player
    /// is in — what waits without asking the loop to come back.
    fn reportHeld(rt: *Runtime) void {
        const since = rt.loop.held_since;
        if (since == 0 or since == rt.held_reported) return;
        if (sys.time.realNs() - since < 2 * std.time.ns_per_s) return;
        rt.held_reported = since;
        for (rt.players.items) |p| std.log.warn("held: player {any} state {t}", .{ p.status(), p.state });
    }

    /// SIGINT/SIGTERM arrived: leave the loop and tear down (a second one exits).
    pub fn stopRequested(rt: *const Runtime) bool {
        return rt.signals.stopRequested();
    }

    /// What the process gives every app: file access, the environment, and the
    /// app's name (its state lives in $XDG_STATE_HOME/nurnami/<name>/).
    pub fn setProcess(rt: *Runtime, io: std.Io, env: *const std.process.Environ.Map, name: []const u8) void {
        rt.files = .{ .io = io, .env = env, .app = name };
    }

    /// The session bus (opened and attached to this loop on first use).
    pub fn sessionBus(rt: *Runtime) !*dbus.Bus {
        if (rt.bus) |b| return b;
        const b = try rt.gpa.create(dbus.Bus);
        errdefer rt.gpa.destroy(b);
        b.* = try dbus.Bus.openSession();
        b.attach(&rt.loop);
        rt.bus = b;
        return b;
    }

    /// For documents: the desktop's dialogs through this runtime.
    pub fn chooser(rt: *Runtime) store.Document.Chooser {
        return .{ .ctx = rt, .start = struct {
            fn f(ctx: *anyopaque, o: portal.FileChooser.Options) anyerror!*portal.FileChooser {
                const r: *Runtime = @ptrCast(@alignCast(ctx));
                return r.chooseFiles(o);
            }
        }.f };
    }

    /// The desktop's Open / Save dialog (xdg-desktop-portal). Poll the request's
    /// `done()` (it completes while the runtime ticks), read `paths()`, then
    /// `deinit` it.
    pub fn chooseFiles(rt: *Runtime, o: portal.FileChooser.Options) !*portal.FileChooser {
        return portal.FileChooser.start(rt.gpa, try rt.sessionBus(), o);
    }

    /// Pump the loop until `cond(ctx)` holds (tests, startup waits).
    /// Gives up after 30 s (virtual time under the headless platform: a condition
    /// that never comes fails fast instead of hanging).
    pub fn pumpUntil(rt: *Runtime, ctx: anytype, comptime cond: fn (@TypeOf(ctx)) bool) !void {
        const until = sys.time.monotonicNs() + 30 * std.time.ns_per_s;
        while (!cond(ctx)) {
            if (sys.time.monotonicNs() > until) return error.PumpTimeout;
            try rt.tick();
        }
    }

    /// Where sound goes: PipeWire, or (headless) a silent device keeping time.
    pub fn audioBackend(rt: *Runtime) !audio.Stream.Backend {
        return switch (rt.platform) {
            .wayland => .{ .pipewire = try rt.pipewireSession() },
            .headless => .{ .virtual = &rt.loop },
        };
    }

    /// The PipeWire session-daemon connection (created on first use).
    pub fn pipewireSession(rt: *Runtime) !audio.pipewire.Core {
        if (rt.pw == null) {
            const p = try rt.gpa.create(audio.pipewire.Context);
            errdefer rt.gpa.destroy(p);
            try p.init(&rt.loop);
            rt.pw = p;
        }
        if (rt.pw_session == null) rt.pw_session = try rt.pw.?.connect();
        return rt.pw_session.?;
    }

    /// The GPU the compositor composites on (its dmabuf feedback main device): buffers
    /// from it scan out / composite without a cross-GPU copy. Windows default to it.
    /// Headless composites nowhere: the first device. The compositor's GPU not
    /// being one we can use (it lacks a required feature) is not a configuration
    /// we run on: say so instead of quietly drawing on another GPU.
    pub fn preferredDevice(rt: *const Runtime) *Device {
        const main = switch (rt.platform) {
            .headless => return rt.devices[0],
            .wayland => rt.platform.mainDevice(),
        };
        for (rt.devices) |d| if (d.ctx.drm_primary == main or d.ctx.drm_render == main) return d;
        std.debug.panic("runtime: the compositor's GPU (dev {x}) is not a usable device (usable: {d})", .{ main, rt.devices.len });
    }

    /// A layer is going away: drop every seat's references to it.
    fn forget(rt: *Runtime, l: *Layer) void {
        for (rt.seats.items) |*s| {
            if (s.pointer == l) s.pointer = null;
            if (s.keyboard == l) s.keyboard = null;
        }
    }

    /// Keep `seats` in step with the display's live seats; forget removed ones.
    fn syncSeats(rt: *Runtime) void {
        var i: usize = 0;
        while (i < rt.seats.items.len) {
            const s = rt.seats.items[i];
            if (s.input.gone()) {
                for (rt.windows.items) |w| {
                    w.root.dropRouter(s.input);
                    if (w.last_press) |lp| if (lp.eql(s.input)) {
                        w.last_press = null;
                    };
                }
                _ = rt.seats.swapRemove(i);
            } else i += 1;
        }
        rt.platform.reapSeats();
        outer: for (0..rt.platform.seatCount()) |k| {
            const in = rt.platform.seatAt(k);
            for (rt.seats.items) |s| if (s.input.eql(in)) continue :outer;
            rt.seats.append(rt.gpa, .{ .input = in }) catch @panic("oom");
        }
    }

    fn layerFor(_: *Runtime, target: ?*anyopaque) ?*Layer {
        return @ptrCast(@alignCast(target orelse return null));
    }

    /// Keyboard focus moves between layers of the focused window with leave/enter.
    fn setKeyboardLayer(rt: *Runtime, s: *Seat, l: ?*Layer) void {
        _ = rt;
        if (s.keyboard == l) return;
        if (s.keyboard) |old| old.routerFor(s.input).key(old.views.items, .keyboard_leave);
        s.keyboard = l;
        if (l) |new| new.routerFor(s.input).key(new.views.items, .keyboard_enter);
    }

    fn routeInput(rt: *Runtime) void {
        rt.syncSeats();
        const now = sys.time.monotonicNs();
        for (rt.seats.items) |*s| {
            s.input.tick(now);
            rt.routeSeat(s);
            // Views change their cursor without the pointer moving (auto-hide):
            // re-apply the hovered view's cursor every tick (no-op when unchanged).
            if (s.pointer) |l| s.input.setCursor(l.hoverCursor(s.input));
            if (s.input.nextRepeat()) |t| rt.loop.wakeAt(t);
        }
    }

    fn routeSeat(rt: *Runtime, s: *Seat) void {
        s.input.drain(rt.gpa, &rt.events) catch @panic("oom");
        for (rt.events.items) |e| switch (e) {
            .focus => |f| {
                const l = rt.layerFor(f.target);
                if (f.keyboard) {
                    // wl keyboard focus is per toplevel (its root surface); keys go to
                    // the layer last clicked inside it, initially the root.
                    rt.setKeyboardLayer(s, if (f.entered) l else null);
                } else if (f.entered) {
                    s.pointer = l;
                } else {
                    if (l) |x| x.routerFor(s.input).leave(x.views.items);
                    if (s.pointer == l) s.pointer = null;
                }
            },
            .pointer_motion => |m| if (rt.layerFor(m.target)) |l| {
                const r = l.routerFor(s.input);
                r.motion(l.views.items, l.scale120, m.x, m.y);
                s.input.setCursor(l.hoverCursor(s.input));
            },
            .pointer_button => |b| if (s.pointer) |l| {
                // Before the views see it: a press may start a window move/resize,
                // which names this seat's press.
                if (b.pressed) rt.pressed(s, l);
                // Clicking a layer moves this seat's keyboard focus to it.
                if (b.pressed and s.keyboard != null) rt.setKeyboardLayer(s, l);
                l.routerFor(s.input).button(l.views.items, b.button, b.pressed, .{ .ctrl = b.mods.ctrl, .shift = b.mods.shift, .alt = b.mods.alt });
            },
            .pointer_axis => |a| if (s.pointer) |l| l.routerFor(s.input).axis(l.views.items, a.axis, a.value, .{ .ctrl = a.mods.ctrl, .shift = a.mods.shift, .alt = a.mods.alt }),
            .key => |k| if (s.keyboard) |l| l.routerFor(s.input).key(l.views.items, .{ .key = .{ .keysym = k.keysym, .codepoint = k.codepoint, .pressed = k.pressed, .repeat = k.repeat, .mods = .{ .ctrl = k.mods.ctrl, .shift = k.mods.shift, .alt = k.mods.alt } } }),
            .pointer_relative => {},
            .pen => |p| if (rt.layerFor(p.target)) |l| {
                // Touching down moves this seat's keyboard focus here, like a click.
                if (p.down) rt.pressed(s, l);
                if (p.down and s.keyboard != null) rt.setKeyboardLayer(s, l);
                l.routerFor(s.input).pen(l.views.items, l.scale120, .{
                .x = p.x,
                .y = p.y,
                .pressure = p.pressure,
                .tilt = p.tilt,
                .distance = p.distance,
                .down = p.down,
                .near = p.near,
                .eraser = p.eraser,
                .buttons = p.buttons,
            });
            },
            // Files dropped on a window: queued on it for the app (Window.takeDrops).
            .drop => |d| {
                const w = if (rt.layerFor(d.target)) |l| rt.windowOf(l) else null;
                if (w) |win| {
                    win.drops.appendSlice(rt.gpa, d.paths) catch @panic("oom");
                    rt.gpa.free(d.paths);
                } else platform.freePaths(rt.gpa, d.paths);
            },
        };
    }

    /// `s` pressed on `l`: its window's move/resize goes with this seat.
    fn pressed(rt: *Runtime, s: *Seat, l: *Layer) void {
        if (rt.windowOf(l)) |w| w.last_press = s.input;
    }

    /// The window whose tree contains `l`.
    fn windowOf(rt: *Runtime, l: *Layer) ?*Window {
        var root = l;
        while (root.parent) |p| root = p;
        for (rt.windows.items) |w| if (w.root == root) return w;
        return null;
    }

    fn cursorShape(cu: scene.Cursor) platform.Cursor {
        return switch (cu) {
            inline else => |x| @field(platform.Cursor, @tagName(x)),
        };
    }
};

/// A seat's focus: the layer under its pointer and the one receiving its keys.
pub const Seat = struct {
    input: platform.Seat,
    pointer: ?*Layer = null,
    keyboard: ?*Layer = null,
};

pub const Content = union(enum) {
    /// Runtime-owned swapchain composed from `scene.View`s (add with `Layer.addView`).
    views: struct { background: [4]f32 = .{ 0, 0, 0, 0 } },
    /// Runtime-owned swapchain drawn by a component (e.g. Video): it decides per vsync
    /// whether there is something new, then records into the swapchain image.
    custom: Custom,
    /// Premultiplied RGBA, 0..1: a single-pixel buffer scaled by the viewport.
    solid: [4]f32,
};

/// A component that draws a layer's swapchain image itself.
pub const Custom = struct {
    ctx: *anyopaque,
    /// Buffer size the component renders at; null = not ready yet (nothing shown).
    /// The compositor scales it to the layer's logical size.
    extent: *const fn (ctx: *anyopaque) ?vk.Extent2D,
    /// Called when the layer can present (vsync + free buffer). `scanout_ns` is the
    /// predicted CLOCK_MONOTONIC scanout time of this commit. Return a tag (e.g. the
    /// media time to show) to draw, or null to skip this vsync.
    plan: *const fn (ctx: *anyopaque, scanout_ns: i64) anyerror!?i64,
    /// Record the planned frame into `d.image` (storage usage). Returns semaphore
    /// waits the submission needs (e.g. a producer's timeline), at most 2.
    record: *const fn (ctx: *anyopaque, d: Draw) anyerror!Waits,
    /// The layer (and the component's surface) is going away: release everything.
    /// Called from teardown, including when an ancestor or the window is destroyed.
    /// Frames may still be in flight: GPU resources go through `Device.retire`.
    destroy: *const fn (ctx: *anyopaque) void,
};

pub const Draw = struct {
    device: *Device,
    cmd: vk.CommandBufferProxy,
    image: *gpu.Image,
    /// Storage heap index of `image`.
    image_index: gpu.Heap.Index,
    extent: vk.Extent2D,
};

pub const Waits = struct {
    /// A compositor waits on each of its lanes' producers.
    items: [media.Composite.max_layers + 2]vk.SemaphoreSubmitInfo = undefined,
    len: usize = 0,
};

pub const Mode = platform.Mode;

pub const LayerOptions = struct {
    /// Position in the parent, logical units.
    x: i32 = 0,
    y: i32 = 0,
    /// Logical size.
    width: u32,
    height: u32,
    content: Content,
    mode: Mode = .desync,
    /// Flex item in the parent's `layout` tree: position and size then come from it
    /// (x/y/width/height are only the initial values).
    node: ?flex.Node = null,
    /// GPU for this layer's content; null = the parent's.
    device: ?*Device = null,
};

pub const Layer = struct {
    rt: *Runtime,
    device: *Device,
    parent: ?*Layer,
    /// Bottom → top.
    children: std.ArrayList(*Layer) = .empty,
    /// Root layers borrow their window's surface; children own theirs.
    surface: platform.Surface,
    content: Content,
    logical: [2]f32,
    /// Scale the current buffers were made for.
    scale120: u32 = 120,
    visible: bool = true,
    mapped: bool = false,
    /// Sync children's commits are cached until the parent commits; desync ones apply
    /// immediately and must not cost the parent a commit.
    mode: Mode = .desync,
    /// What the buffers contain (described to the compositor on every commit).
    space: gpu.color.Space = .srgb,
    /// Flex root laid out at this layer's logical size every update; positions views
    /// and child layers bound to its nodes. Owned by whoever set it.
    layout: ?flex.Node = null,
    /// This layer's item in its parent's layout tree.
    node: ?flex.Node = null,

    // .views / .custom
    swapchain: ?platform.Swapchain = null,
    /// Storage heap views of the swapchain images (for .custom; `views_owned`).
    swapchain_views: [platform.slots]gpu.Heap.Index = undefined,
    views_owned: bool = false,
    /// Replaced swapchains waiting for the compositor to release their buffers.
    retired: std.ArrayList(platform.Swapchain) = .empty,
    /// Commit → scanout tracking for this surface.
    tracker: platform.Tracker = .{},
    views: std.ArrayList(scene.View) = .empty,
    /// One input router per seat that has interacted with this layer.
    routers: std.ArrayList(struct { seat: platform.Seat, router: scene.Router }) = .empty,

    /// Solid content changed: re-stage its buffer on the next update.
    dirty: bool = true,
    trace_last: TraceState = .drew,
    trace_since: i64 = 0,

    fn create(rt: *Runtime, parent: ?*Layer, surface: ?platform.Surface, o: LayerOptions) !*Layer {
        const l = try rt.gpa.create(Layer);
        errdefer rt.gpa.destroy(l);
        l.* = .{
            .rt = rt,
            .device = o.device orelse (if (parent) |p| p.device else rt.preferredDevice()),
            .parent = parent,
            .surface = undefined,
            .content = o.content,
            .logical = .{ @floatFromInt(o.width), @floatFromInt(o.height) },
            .mode = o.mode,
            .node = o.node,
        };
        if (surface) |s| {
            l.surface = s;
        } else {
            l.surface = try rt.platform.createSurface(parent.?.surface, o.mode);
            l.surface.setPosition(o.x, o.y);
        }
        l.surface.setSize(@intFromFloat(l.logical[0]), @intFromFloat(l.logical[1]));
        l.surface.setOwner(l);
        return l;
    }

    /// Child layer on top of this one's existing children.
    pub fn addChild(l: *Layer, o: LayerOptions) !*Layer {
        try l.children.ensureUnusedCapacity(l.rt.gpa, 1);
        const child = try create(l.rt, l, null, o);
        if (l.children.items.len > 0) child.surface.placeAbove(l.children.items[l.children.items.len - 1].surface);
        l.children.appendAssumeCapacity(child);
        return child;
    }

    /// Remove this layer and its subtree (not for window roots — destroy the window).
    pub fn destroy(l: *Layer) void {
        const p = l.parent.?;
        for (p.children.items, 0..) |x, i| if (x == l) {
            _ = p.children.orderedRemove(i);
            break;
        };
        p.surface.touch(); // the subsurface goes away with the parent's commit
        l.teardown();
    }

    /// Free the subtree. Nothing waits: frames may still be in flight, so GPU
    /// resources go through the device's retire queue and swapchains to the
    /// runtime's orphans (freed once the compositor and the GPU let go).
    fn teardown(l: *Layer) void {
        const rt = l.rt;
        while (l.children.items.len > 0) {
            const ch = l.children.pop().?;
            ch.teardown();
        }
        l.children.deinit(rt.gpa);
        l.leaveContent();
        rt.forget(l);
        // Unmapped by this layer's last commit; then its swapchains forget the
        // surface, which goes away below.
        if (l.mapped) {
            l.surface.stageDetach();
            _ = l.surface.commit();
            l.mapped = false;
        }
        l.retire() catch @panic("oom");
        rt.orphans.ensureUnusedCapacity(rt.gpa, l.retired.items.len) catch @panic("oom");
        for (l.retired.items) |sc| {
            sc.orphan();
            rt.orphans.appendAssumeCapacity(sc);
        }
        l.retired.deinit(rt.gpa);
        l.views.deinit(rt.gpa);
        l.routers.deinit(rt.gpa);
        if (l.parent != null) l.surface.destroy();
        rt.gpa.destroy(l);
    }

    /// This seat's router on this layer (created on first input).
    pub fn routerFor(l: *Layer, seat: platform.Seat) *scene.Router {
        for (l.routers.items) |*r| if (r.seat.eql(seat)) return &r.router;
        l.routers.append(l.rt.gpa, .{ .seat = seat, .router = .{} }) catch @panic("oom");
        return &l.routers.items[l.routers.items.len - 1].router;
    }

    /// A seat went away: drop its routers in this subtree.
    fn dropRouter(l: *Layer, seat: platform.Seat) void {
        for (l.routers.items, 0..) |r, i| if (r.seat.eql(seat)) {
            _ = l.routers.swapRemove(i);
            break;
        };
        for (l.children.items) |ch| ch.dropRouter(seat);
    }

    /// Add a view (drawn above existing views). Only for `.views` layers.
    pub fn addView(l: *Layer, v: scene.View) !usize {
        std.debug.assert(l.content == .views);
        try l.views.append(l.rt.gpa, v);
        return l.views.items.len - 1;
    }

    pub fn move(l: *Layer, x: i32, y: i32) void {
        l.surface.setPosition(x, y);
    }

    /// New logical size: the surface's viewport follows on this layer's next commit;
    /// buffers too (views: rebuilt at the new size; custom/solid: the compositor scales).
    pub fn resize(l: *Layer, w: f32, h: f32) void {
        l.logical = .{ w, h };
        l.surface.setSize(@intFromFloat(w), @intFromFloat(h));
    }

    pub fn setVisible(l: *Layer, v: bool) void {
        if (l.visible == v) return;
        l.visible = v;
        l.dirty = true;
    }

    pub fn setMode(l: *Layer, m: Mode) void {
        l.mode = m;
        l.surface.setMode(m);
    }

    /// Crop the buffer (buffer pixels); null = whole buffer.
    pub fn setSource(l: *Layer, rect: ?[4]f64) void {
        l.surface.setSource(rect);
    }

    /// What this layer's buffers contain (see gpu.color). UI layers stay sRGB; a
    /// video describes its surface as its stream's space.
    pub fn setSpace(l: *Layer, s: gpu.color.Space) void {
        l.space = s;
    }

    /// The surface's image description for `space` (cached by the display; sent by
    /// the surface only when it changes).
    fn describe(l: *Layer) void {
        const s = l.space;
        const lum = s.luminance();
        l.surface.setDescription(.{
            .primaries = s.primaries.xy(),
            .min_lum = lum.min,
            .max_lum = lum.max,
            .reference_lum = lum.reference,
            .mastering = if (s.mastering) |m| .{ .primaries = m.primaries, .min = m.min, .max = m.max } else null,
            .max_cll = s.max_cll,
            .max_fall = s.max_fall,
        });
    }

    /// Solid color: premultiplied, sRGB-encoded (linearized for the surface).
    pub fn setColor(l: *Layer, rgba: [4]f32) void {
        l.setContent(.{ .solid = rgba });
    }

    /// The one content transition. Leaving swapchain content (views/custom) for
    /// another kind retires the swapchain (never unmapping: the next commit shows
    /// the new content) and a custom component is destroyed; the surface switches
    /// between explicit-sync dmabufs and plain buffers on its own (wl.Surface).
    /// Views stay with the layer (a `.views` layer keeps drawing them).
    pub fn setContent(l: *Layer, c: Content) void {
        const same_swapchain = switch (l.content) {
            .views => c == .views,
            .custom => |old| c == .custom and old.ctx == c.custom.ctx,
            .solid => false,
        };
        if (!same_swapchain) {
            l.leaveContent();
            l.retire() catch @panic("oom");
        }
        l.content = c;
        l.dirty = true;
    }

    /// Before the content changes or goes: a custom component is told.
    fn leaveContent(l: *Layer) void {
        if (l.content == .custom) l.content.custom.destroy(l.content.custom.ctx);
    }

    /// Stack directly above / below a sibling.
    pub fn placeAbove(l: *Layer, sibling: *Layer) void {
        l.restack(sibling, true);
    }

    pub fn placeBelow(l: *Layer, sibling: *Layer) void {
        l.restack(sibling, false);
    }

    pub fn raise(l: *Layer) void {
        const sib = l.parent.?.children.items;
        if (sib[sib.len - 1] != l) l.placeAbove(sib[sib.len - 1]);
    }

    pub fn lower(l: *Layer) void {
        const sib = l.parent.?.children.items;
        if (sib[0] != l) l.placeBelow(sib[0]);
    }

    fn restack(l: *Layer, sibling: *Layer, above: bool) void {
        const p = l.parent.?;
        std.debug.assert(sibling.parent == p and sibling != l);
        if (above) l.surface.placeAbove(sibling.surface) else l.surface.placeBelow(sibling.surface);
        const list = &p.children;
        for (list.items, 0..) |x, i| if (x == l) {
            _ = list.orderedRemove(i);
            break;
        };
        const at = for (list.items, 0..) |x, i| {
            if (x == sibling) break i;
        } else unreachable;
        list.insertAssumeCapacity(if (above) at + 1 else at, l); // removed one above: capacity is there
        // (the surface marked the parent: stacking applies on its commit)
    }

    /// Latest presentation feedback for this layer's surface.
    pub fn presented(l: *const Layer) ?platform.Presented {
        return l.surface.presented();
    }

    /// Learned commit → scanout latency (ns).
    pub fn latency(l: *const Layer) i64 {
        return l.tracker.latency.value;
    }

    fn bufferExtent(l: *const Layer) ?vk.Extent2D {
        return switch (l.content) {
            .custom => |cu| cu.extent(cu.ctx),
            else => blk: {
                const s = @as(f32, @floatFromInt(l.scale120)) / 120.0;
                break :blk .{ .width = @intFromFloat(@ceil(l.logical[0] * s)), .height = @intFromFloat(@ceil(l.logical[1] * s)) };
            },
        };
    }

    /// One step of this layer's state machine per tick, children first:
    ///
    ///   hidden & mapped  → stage detach (unmap); swapchain retired
    ///   visible          → stage new content if due (a drawn frame / a solid buffer)
    ///   always           → describe the content's color space
    ///   then             → one commit if the surface has anything to carry
    ///
    /// The commit is the only one this layer makes; everything else only stages.
    fn update(l: *Layer) !void {
        // Layout runs top-down (children's sizes come from it), drawing bottom-up.
        if (l.layout) |root| {
            if (l.content == .views) scene.layout(l.views.items, root, l.logical[0], l.logical[1]) else root.calculate(l.logical[0], l.logical[1]);
            for (l.children.items) |ch| if (ch.node) |n| {
                const r = n.absolute();
                ch.move(@intFromFloat(@round(r.x)), @intFromFloat(@round(r.y)));
                ch.resize(@max(1, @round(r.w)), @max(1, @round(r.h)));
            };
        }
        for (l.children.items) |ch| try ch.update();
        l.tracker.update(l.surface.feedbackLog());
        l.freeRetired();

        var drawn: ?Drawn = null;
        if (!l.visible) {
            if (l.mapped) {
                // Buffers come back from the compositor and are freed like a retired
                // swapchain.
                try l.retire();
                l.surface.stageDetach();
                l.mapped = false;
            }
        } else switch (l.content) {
            .views, .custom => drawn = try l.drawSwapchain(),
            .solid => |rgba| if (l.dirty or !l.mapped) {
                l.surface.stageSolid(gpu.color.srgbToLinear(rgba)); // the surface is linear
                l.mapped = true;
            },
        }
        l.dirty = false;
        l.describe();
        if (l.surface.dirty()) {
            const seq = l.surface.commit();
            if (drawn) |d| l.tracker.committed(seq, d.at, d.tag);
        }
    }

    const Drawn = struct { at: i64, tag: i64 };

    /// Render and stage a frame if the compositor wants one and there is something to
    /// show; the caller commits.
    fn drawSwapchain(l: *Layer) !?Drawn {
        const rt = l.rt;
        const d = l.device;
        if (l.content == .views and l.surface.scale120() != l.scale120) l.scale120 = l.surface.scale120();
        const want = l.bufferExtent() orelse return null;
        if (l.swapchain) |sc| {
            if (sc.extent().width != want.width or sc.extent().height != want.height) try l.retire();
        }
        if (l.swapchain == null) {
            const sc = try rt.platform.createSwapchain(&d.ctx, d.drm, l.surface, want);
            l.swapchain = sc;
            if (l.content == .custom) for (&l.swapchain_views, sc.images()) |*i, img| {
                i.* = try d.heap.image(&d.ctx, .storage, img.handle, img.format);
            };
            l.views_owned = l.content == .custom;
        }
        const sc = l.swapchain.?;
        if (!sc.ready()) {
            l.traceState(if (l.surface.frameWanted()) .no_free_buffer else .waiting_frame_callback);
            return null;
        }

        const now = sys.time.monotonicNs();
        const tag: i64 = switch (l.content) {
            .custom => |cu| try cu.plan(cu.ctx, now + l.latency()) orelse {
                l.traceState(.plan_skipped);
                return null;
            },
            else => now,
        };
        l.traceState(.drew);
        const cmd = try d.rec.begin(&d.ctx);
        const family = d.rec.queue.family;
        const f = try sc.next(cmd, family);
        d.heap.bind(cmd);
        // The custom content's waits (a compositor's: one per lane) and ours.
        var waits: [@typeInfo(@FieldType(Waits, "items")).array.len + 4]vk.SemaphoreSubmitInfo = undefined;
        var nw: usize = 0;
        switch (l.content) {
            .views => |v| scene.compose(.{ .ctx = &d.ctx, .heap = &d.heap, .rec = &d.rec, .cmd = cmd, .target = f.image, .scale120 = l.scale120, .background = v.background }, l.views.items),
            .custom => |cu| {
                const w = try cu.record(cu.ctx, .{ .device = d, .cmd = cmd, .image = f.image, .image_index = l.swapchain_views[f.slot], .extent = sc.extent() });
                for (w.items[0..w.len]) |x| {
                    waits[nw] = x;
                    nw += 1;
                }
            },
            .solid => unreachable,
        }
        sc.finish(f, cmd, family); // to the compositor's queue
        if (f.wait) |x| {
            waits[nw] = x;
            nw += 1;
        }
        const signals: []const vk.SemaphoreSubmitInfo = if (f.signal) |*x| x[0..1] else &.{};
        const value = try d.rec.submit(&d.ctx, waits[0..nw], signals);
        try sc.present(f, &d.rec.timeline, value);
        l.mapped = true;
        return .{ .at = now, .tag = tag };
    }

    /// Move the current swapchain to `retired` without touching the surface; it is
    /// freed once the compositor has released its buffers. Swapchains live on the heap
    /// for their whole life (buffers have io_uring reads and a frame callback pointing
    /// into them), so retiring only moves the pointer.
    /// The storage views (custom content) may be read by frames still in flight:
    /// they go through the retire queue.
    fn retire(l: *Layer) !void {
        const sc = l.swapchain orelse return;
        try l.retired.ensureUnusedCapacity(l.rt.gpa, 1);
        if (l.views_owned) for (l.swapchain_views) |i| l.device.retire(.{ .heap_slot = .{ .heap = &l.device.heap, .index = i } });
        l.views_owned = false;
        l.retired.appendAssumeCapacity(sc);
        l.swapchain = null;
    }

    /// The cursor of the view `seat` hovers (default over none).
    fn hoverCursor(l: *Layer, seat: platform.Seat) platform.Cursor {
        const r = l.routerFor(seat);
        const h = r.hover orelse return .default;
        if (h >= l.views.items.len) return .default;
        return Runtime.cursorShape(l.views.items[h].cursor);
    }

    const TraceState = enum { waiting_frame_callback, no_free_buffer, plan_skipped, drew };

    /// NURNAMI_LOG=layer: log draw-state changes of custom layers.
    fn traceState(l: *Layer, s: TraceState) void {
        if (l.content != .custom or l.trace_last == s) return;
        const now = sys.time.monotonicNs();
        layer_log.debug("{x}: {t} (was {t} for {d:.1} ms)", .{
            @intFromPtr(l),
            s,
            l.trace_last,
            @as(f64, @floatFromInt(now - l.trace_since)) / 1e6,
        });
        l.trace_last = s;
        l.trace_since = now;
    }

    fn freeRetired(l: *Layer) void {
        var i: usize = 0;
        while (i < l.retired.items.len) {
            const sc = l.retired.items[i];
            if (sc.released()) {
                sc.destroyReleased();
                _ = l.retired.swapRemove(i);
            } else i += 1;
        }
    }
};

pub const Window = struct {
    rt: *Runtime,
    /// The platform's toplevel (its root surface is `root`'s).
    surface: platform.Window,
    root: *Layer,
    /// From the latest applied configure.
    fullscreen: bool = false,
    maximized: bool = false,
    /// Files dropped on the window, oldest first, until the app takes them.
    drops: std.ArrayList([:0]u8) = .empty,
    /// The seat whose latest press (pointer button, pen tip) reached this window:
    /// a move or resize goes with it.
    last_press: ?platform.Seat = null,

    pub fn create(rt: *Runtime, title: [:0]const u8, o: LayerOptions) !*Window {
        try rt.windows.ensureUnusedCapacity(rt.gpa, 1);
        const w = try rt.gpa.create(Window);
        errdefer rt.gpa.destroy(w);
        w.* = .{ .rt = rt, .surface = try rt.platform.createWindow(title, o.width, o.height), .root = undefined };
        errdefer w.surface.destroy();
        // The first configure is applied (and acked) by the first tick like any other.
        w.root = try Layer.create(rt, null, w.surface.root(), o);
        rt.windows.appendAssumeCapacity(w);
        return w;
    }

    /// Take the dropped files (owned by the caller: free each path and the slice with
    /// the runtime's allocator); empty when none.
    pub fn takeDrops(w: *Window) ![][:0]u8 {
        return w.drops.toOwnedSlice(w.rt.gpa);
    }

    /// Destroys the window's whole layer tree, including videos/players in it.
    pub fn destroy(w: *Window) void {
        const rt = w.rt;
        for (rt.windows.items, 0..) |x, i| if (x == w) {
            _ = rt.windows.swapRemove(i);
            break;
        };
        w.root.teardown();
        for (w.drops.items) |p| rt.gpa.free(p);
        w.drops.deinit(rt.gpa);
        w.surface.destroy();
        rt.gpa.destroy(w);
    }

    pub fn shouldClose(w: *const Window) bool {
        return w.surface.closeRequested();
    }

    pub fn setTitle(w: *Window, t: [:0]const u8) void {
        w.surface.setTitle(t);
    }

    /// A close asked for since the last call (declining it is allowed).
    pub fn takeCloseRequest(w: *Window) bool {
        return w.surface.takeCloseRequest();
    }

    pub fn setFullscreen(w: *Window, on: bool) void {
        w.surface.setFullscreen(on);
    }

    /// Window management, for the app's own decorations (asked right after a
    /// press: the compositor ties a move or resize to it).
    pub fn beginMove(w: *Window) void {
        if (w.last_press) |s| w.surface.move(s);
    }
    pub fn beginResize(w: *Window, edge: platform.Edge) void {
        if (w.last_press) |s| w.surface.resize(s, edge);
    }
    pub fn setMaximized(w: *Window, on: bool) void {
        w.surface.setMaximized(on);
    }
    pub fn minimize(w: *Window) void {
        w.surface.minimize();
    }
};

// ---------------------------------------------------------------------------

test {
    std.testing.refAllDecls(@This());
}

const Probe = struct {
    events: std.ArrayList(scene.Event) = .empty,
    frames: u32 = 0,
    fn handler(p: *Probe) scene.Handler {
        return .{ .ctx = p, .render = render, .input = input };
    }
    fn render(ctx: *anyopaque, _: vk.CommandBufferProxy, _: scene.ViewTarget) void {
        const p: *Probe = @ptrCast(@alignCast(ctx));
        p.frames += 1;
    }
    fn input(ctx: *anyopaque, e: scene.Event) void {
        const p: *Probe = @ptrCast(@alignCast(ctx));
        p.events.append(std.testing.allocator, e) catch unreachable;
    }
};

test "layer tree: views, solid, restack, move, hide, remove, sync child, feedback" {
    const gpa = std.testing.allocator;
    const rt = try Runtime.create(gpa, .{ .headless = .{} });
    defer rt.destroy();

    var a: Probe = .{};
    defer a.events.deinit(gpa);
    var b: Probe = .{};
    defer b.events.deinit(gpa);

    const w = try Window.create(rt, "tree test", .{ .width = 320, .height = 200, .content = .{ .views = .{ .background = .{ 0.1, 0.1, 0.1, 1 } } } });
    defer w.destroy();
    // Two viewports in one surface.
    _ = try w.root.addView(.{ .rect = .{ .x = 0, .y = 0, .w = 160, .h = 200 }, .handler = a.handler(), .clear = .{ 0.5, 0, 0, 1 } });
    _ = try w.root.addView(.{ .rect = .{ .x = 160, .y = 0, .w = 160, .h = 200 }, .handler = b.handler(), .clear = .{ 0, 0.5, 0, 1 } });

    const solid = try w.root.addChild(.{ .x = 10, .y = 10, .width = 50, .height = 50, .content = .{ .solid = .{ 1, 1, 0, 1 } } });
    const panel = try w.root.addChild(.{ .x = 40, .y = 40, .width = 100, .height = 60, .content = .{ .views = .{} }, .mode = .sync });
    var pp: Probe = .{};
    defer pp.events.deinit(gpa);
    _ = try panel.addView(.{ .rect = .{ .x = 0, .y = 0, .w = 100, .h = 60 }, .handler = pp.handler() });
    const nested = try panel.addChild(.{ .x = 5, .y = 5, .width = 20, .height = 20, .content = .{ .solid = .{ 0, 0, 1, 1 } } });
    _ = nested;

    const Done = struct {
        fn f(x: [3]*Probe) bool {
            return x[0].frames >= 5 and x[1].frames >= 5 and x[2].frames >= 5;
        }
    };
    try rt.pumpUntil([3]*Probe{ &a, &b, &pp }, Done.f);
    try std.testing.expect(w.root.presented() != null);
    try std.testing.expect(solid.mapped);

    // Restack: solid above panel, then lower it again.
    solid.raise();
    try std.testing.expectEqual(solid, w.root.children.items[1]);
    solid.lower();
    try std.testing.expectEqual(solid, w.root.children.items[0]);
    solid.move(200, 100);
    solid.setColor(.{ 0, 1, 1, 1 });
    panel.setMode(.desync);
    panel.setSource(.{ 0, 0, 50, 30 });

    // Hide the panel subtree, keep running, show again.
    panel.setVisible(false);
    for (0..5) |_| try rt.tick();
    try std.testing.expect(!panel.mapped);
    const before = pp.frames;
    for (0..5) |_| try rt.tick();
    try std.testing.expectEqual(before, pp.frames);
    panel.setVisible(true);
    const Again = struct {
        fn f(x: struct { *Probe, u32 }) bool {
            return x[0].frames > x[1] + 2;
        }
    };
    try rt.pumpUntil(.{ &pp, before }, Again.f);

    // Remove a subtree.
    panel.destroy();
    try std.testing.expectEqual(@as(usize, 1), w.root.children.items.len);
    for (0..3) |_| try rt.tick();
}

test "input routes to the view under the pointer, in view-local buffer pixels" {
    const gpa = std.testing.allocator;
    const rt = try Runtime.create(gpa, .{ .headless = .{} });
    defer rt.destroy();
    var left: Probe = .{};
    defer left.events.deinit(gpa);
    var right: Probe = .{};
    defer right.events.deinit(gpa);
    var child: Probe = .{};
    defer child.events.deinit(gpa);

    const w = try Window.create(rt, "input test", .{ .width = 200, .height = 100, .content = .{ .views = .{} } });
    defer w.destroy();
    _ = try w.root.addView(.{ .rect = .{ .x = 0, .y = 0, .w = 100, .h = 100 }, .handler = left.handler() });
    _ = try w.root.addView(.{ .rect = .{ .x = 100, .y = 0, .w = 100, .h = 100 }, .handler = right.handler() });
    const sub = try w.root.addChild(.{ .x = 10, .y = 10, .width = 50, .height = 50, .content = .{ .views = .{} } });
    _ = try sub.addView(.{ .rect = .{ .x = 0, .y = 0, .w = 50, .h = 50 }, .handler = child.handler() });
    sub.scale120 = 180; // pretend the child's buffers are at 1.5x

    rt.syncSeats();
    const h = rt.platform.headless;
    // The window gets keyboard focus (wl keyboard enter on its root surface): keys go
    // to the root layer's focused view — the first one until something is clicked.
    try h.inject(.{ .focus = .{ .target = w.root, .keyboard = true, .entered = true } });
    // Pointer over the root's right view.
    try h.inject(.{ .focus = .{ .target = w.root, .keyboard = false, .entered = true } });
    try h.inject(.{ .pointer_motion = .{ .target = w.root, .x = 150, .y = 40 } });
    try h.inject(.{ .pointer_button = .{ .button = 272, .pressed = true } });
    try h.inject(.{ .key = .{ .keysym = 0x61, .codepoint = 'a', .pressed = true } });
    // Then into the subsurface.
    try h.inject(.{ .focus = .{ .target = w.root, .keyboard = false, .entered = false } });
    try h.inject(.{ .focus = .{ .target = sub, .keyboard = false, .entered = true } });
    try h.inject(.{ .pointer_motion = .{ .target = sub, .x = 10, .y = 20 } });
    rt.routeInput();

    // left: had keyboard focus first, lost it to the click on the right view.
    try std.testing.expectEqual(@as(usize, 2), left.events.items.len);
    try std.testing.expectEqual(scene.Event.keyboard_enter, std.meta.activeTag(left.events.items[0]));
    try std.testing.expectEqual(scene.Event.keyboard_leave, std.meta.activeTag(left.events.items[1]));
    // right: enter, motion(50,40), keyboard_enter, button, key, leave
    const r = right.events.items;
    try std.testing.expectEqual(scene.Event.pointer_enter, std.meta.activeTag(r[0]));
    try std.testing.expectEqual(@as(f32, 50), r[1].pointer_motion.x);
    try std.testing.expectEqual(scene.Event.keyboard_enter, std.meta.activeTag(r[2]));
    try std.testing.expect(r[3].pointer_button.pressed);
    try std.testing.expectEqual(@as(u21, 'a'), r[4].key.codepoint);
    try std.testing.expectEqual(scene.Event.pointer_leave, std.meta.activeTag(r[5]));
    // child: enter + motion in 1.5x buffer pixels
    try std.testing.expectEqual(@as(f32, 15), child.events.items[1].pointer_motion.x);
    try std.testing.expectEqual(@as(f32, 30), child.events.items[1].pointer_motion.y);
}

test "one runtime device per usable GPU; layers can target any of them" {
    const gpa = std.testing.allocator;
    const rt = try Runtime.create(gpa, .{ .headless = .{} });
    defer rt.destroy();
    try std.testing.expectEqual(rt.instance.usable.len, rt.devices.len);
    var p: Probe = .{};
    defer p.events.deinit(gpa);
    const last = rt.devices[rt.devices.len - 1];
    const w = try Window.create(rt, "device test", .{ .width = 100, .height = 100, .content = .{ .views = .{} }, .device = last });
    defer w.destroy();
    _ = try w.root.addView(.{ .rect = .{ .x = 0, .y = 0, .w = 100, .h = 100 }, .handler = p.handler() });
    try std.testing.expectEqual(last, w.root.device);
    const Done = struct {
        fn f(x: *Probe) bool {
            return x.frames >= 3;
        }
    };
    try rt.pumpUntil(&p, Done.f);
}

test "video: frame queue presents on vsync, blending mismatched rates" {
    const gpa = std.testing.allocator;
    const rt = try Runtime.create(gpa, .{ .headless = .{} });
    defer rt.destroy();
    const w = try Window.create(rt, "video test", .{ .width = 640, .height = 360, .content = .{ .solid = .{ 0, 0, 0, 1 } } });
    defer w.destroy();
    // 320x180 at 30 fps, shown at 480x270 (compositor scales) on the 75 Hz output.
    const v = try Video.open(rt, w.root, @import("test_media").h264, false, .{ .x = 80, .y = 45, .width = 480, .height = 270 });
    const t0 = sys.time.monotonicNs();
    try rt.pumpUntil(v, struct {
        fn f(x: *Video) bool {
            return x.finished;
        }
    }.f);
    const elapsed = sys.time.monotonicNs() - t0;
    try std.testing.expectEqual(@as(u64, 30), v.stream.received);
    // 30 frames + one held duration ≈ 1.03 s of vsyncs.
    try std.testing.expect(elapsed > 900 * std.time.ns_per_ms and elapsed < 1500 * std.time.ns_per_ms);
    try std.testing.expect(v.shown >= 60); // presented every vsync, not every source frame
    try std.testing.expect(v.blended > 0); // 30 fps ≠ 75 Hz → oversampled boundaries
    try std.testing.expect(v.blended < v.shown / 2); // but only at frame boundaries
    for (0..20) |_| try rt.tick();
    try std.testing.expect(v.layer.?.tracker.presented + 5 >= v.shown);
    v.destroy();
}

test "player: audio-master A/V sync measured at scanout" {
    const gpa = std.testing.allocator;
    const rt = try Runtime.create(gpa, .{ .headless = .{} });
    defer rt.destroy();
    const w = try Window.create(rt, "av sync test", .{ .width = 640, .height = 360, .content = .{ .solid = .{ 0, 0, 0, 1 } } });
    defer w.destroy();
    const p = try Player.create(rt, w.root, .{ .path = @import("test_media").av, .x = 80, .y = 45, .width = 480, .height = 270, .looping = false });
    // Measured while it plays (the clock stops at the end): near the end, once
    // the frames presented so far have their feedback.
    while (p.status().phase != .playing or p.status().playhead < 1900 * std.time.ns_per_ms) try rt.tick();
    const st = p.view.syncStats().?;
    errdefer std.debug.print("player: {any} state {t} sound done {} video finished {}\n", .{ p.status(), p.state, p.sound.?.done, p.video.finished() });
    try rt.pumpUntil(p, struct {
        fn f(x: *Player) bool {
            return x.finished();
        }
    }.f);
    try std.testing.expectEqual(@as(u64, 60), p.video.received); // 2 s at 30 fps, none lost
    try std.testing.expect(st.samples >= 40);
    // Within one 75 Hz refresh on average, never more than ~2 refreshes.
    try std.testing.expect(@abs(st.mean_ns) < 14 * std.time.ns_per_ms);
    try std.testing.expect(st.worst_ns < 30 * std.time.ns_per_ms);
    p.destroy();
    try std.testing.expectEqual(@as(usize, 0), rt.players.items.len);
}

test "resizing a views window rebuilds buffers without unmapping it" {
    const gpa = std.testing.allocator;
    const rt = try Runtime.create(gpa, .{ .headless = .{} });
    defer rt.destroy();
    var pr: Probe = .{};
    defer pr.events.deinit(gpa);
    const w = try Window.create(rt, "resize test", .{ .width = 300, .height = 200, .content = .{ .views = .{} } });
    defer w.destroy();
    _ = try w.root.addView(.{ .rect = .{ .x = 0, .y = 0, .w = 300, .h = 200 }, .handler = pr.handler() });
    const Frames = struct {
        fn f(x: struct { *Probe, u32 }) bool {
            return x[0].frames >= x[1];
        }
    };
    try rt.pumpUntil(@as(struct { *Probe, u32 }, .{ &pr, 3 }), Frames.f);
    for ([_][2]f32{ .{ 400, 260 }, .{ 500, 300 }, .{ 320, 240 } }) |sz| {
        w.root.resize(sz[0], sz[1]);
        const before = pr.frames;
        try rt.pumpUntil(@as(struct { *Probe, u32 }, .{ &pr, before + 3 }), Frames.f);
        try std.testing.expect(w.root.mapped);
        try std.testing.expectEqual(@as(u32, @intFromFloat(sz[0])), w.root.swapchain.?.extent().width);
    }
    // Old swapchains are freed once the compositor releases their buffers.
    const Retired = struct {
        fn f(l: *Layer) bool {
            return l.retired.items.len == 0;
        }
    };
    try rt.pumpUntil(w.root, Retired.f);
    try std.testing.expect(w.root.tracker.discarded + w.root.tracker.presented > 0);
}

test "videos are owned by their layer: hiding unmaps, destroying the parent destroys them" {
    const gpa = std.testing.allocator;
    const rt = try Runtime.create(gpa, .{ .headless = .{} });
    defer rt.destroy();
    const w = try Window.create(rt, "ownership test", .{ .width = 640, .height = 360, .content = .{ .solid = .{ 0, 0, 0, 1 } } });
    defer w.destroy();
    const panel = try w.root.addChild(.{ .width = 640, .height = 360, .content = .{ .solid = .{ 0.1, 0.1, 0.1, 1 } } });
    const v = try Video.open(rt, panel, @import("test_media").h264, true, .{ .width = 320, .height = 180 });
    const Shown = struct {
        fn f(x: struct { *Video, u64 }) bool {
            return x[0].shown >= x[1];
        }
    };
    try rt.pumpUntil(@as(struct { *Video, u64 }, .{ v, 5 }), Shown.f);
    try std.testing.expect(v.layer.?.mapped);
    v.layer.?.setVisible(false);
    for (0..5) |_| try rt.tick();
    try std.testing.expect(!v.layer.?.mapped);
    const frozen = v.shown;
    for (0..10) |_| try rt.tick();
    try std.testing.expectEqual(frozen, v.shown); // hidden: no drawing
    v.layer.?.setVisible(true);
    try rt.pumpUntil(@as(struct { *Video, u64 }, .{ v, frozen + 3 }), Shown.f);
    // Destroy the parent: the video (and its decode thread) go with it.
    panel.destroy();
    try std.testing.expectEqual(@as(usize, 0), rt.streams.items.len);
}

test "player: pause freezes, seek is exact" {
    const gpa = std.testing.allocator;
    const rt = try Runtime.create(gpa, .{ .headless = .{} });
    defer rt.destroy();
    const w = try Window.create(rt, "controls test", .{ .width = 640, .height = 360, .content = .{ .solid = .{ 0, 0, 0, 1 } } });
    defer w.destroy();
    const p = try Player.create(rt, w.root, .{ .path = @import("test_media").av, .width = 640, .height = 360, .looping = false });
    const Playing = struct {
        fn f(x: *Player) bool {
            return x.state == .playing and x.position() > 300 * std.time.ns_per_ms;
        }
    };
    try rt.pumpUntil(p, Playing.f);

    p.setPaused(true);
    const at = p.position();
    const shown = p.view.shown;
    for (0..30) |_| try rt.tick();
    try std.testing.expectEqual(at, p.position());
    try std.testing.expect(p.view.shown <= shown + 1); // nothing new drawn while paused

    p.setPaused(false);
    try p.seek(1500 * std.time.ns_per_ms, .exact);
    try std.testing.expectEqual(@as(i64, 1500 * std.time.ns_per_ms), p.position()); // until audio resumes
    // The first frame on screen after the seek (published status).
    const Resumed = struct {
        fn f(x: *Player) bool {
            return x.status().frame != null;
        }
    };
    try rt.pumpUntil(p, Resumed.f);
    // Exact seek: it is the target's frame (±1 frame), and playing goes on from it.
    const first = p.status().frame.?;
    try std.testing.expect(first >= 1500 * std.time.ns_per_ms - 34 * std.time.ns_per_ms and first < 1500 * std.time.ns_per_ms + 34 * std.time.ns_per_ms);
    try std.testing.expectEqual(Player.Status.Phase.playing, p.status().phase);
}

test "player: scrub landings hold their frame; release resumes playing" {
    const gpa = std.testing.allocator;
    const rt = try Runtime.create(gpa, .{ .headless = .{} });
    defer rt.destroy();
    const w = try Window.create(rt, "scrub test", .{ .width = 640, .height = 360, .content = .{ .solid = .{ 0, 0, 0, 1 } } });
    defer w.destroy();
    const p = try Player.create(rt, w.root, .{ .path = @import("test_media").av, .width = 640, .height = 360, .looping = false });
    const Playing = struct {
        fn f(x: *Player) bool {
            return x.state == .playing and x.position() > 200 * std.time.ns_per_ms;
        }
    };
    try rt.pumpUntil(p, Playing.f);
    // A drag: several scrub seeks, then let the last land.
    for ([_]i64{ 800, 1200, 1600 }) |ms| try p.seek(ms * std.time.ns_per_ms, .scrub);
    const Held = struct {
        fn f(x: *Player) bool {
            return x.state == .paused;
        }
    };
    try rt.pumpUntil(p, Held.f);
    // Held: nothing plays on while the pointer rests mid-drag.
    const at = p.position();
    for (0..30) |_| try rt.tick();
    try std.testing.expectEqual(at, p.position());
    // Release: an exact seek, and playback resumes as it was before the drag.
    try p.seek(1600 * std.time.ns_per_ms, .exact);
    errdefer {
        const so = p.sound.?;
        const st = &so.master().stream;
        std.debug.print("after release: {any} state {t} done {} anchors {d} read {d} write {d} ref {any} sink {any} chunk {d}\n", .{ p.status(), p.state, so.done, so.master().anchor_count, st.read, st.write, st.ref, st.sink, so.chunk.len });
    }
    const Resumed = struct {
        fn f(x: *Player) bool {
            const st = x.status();
            return (st.phase == .playing and st.playhead > 1700 * std.time.ns_per_ms) or st.phase == .ended;
        }
    };
    try rt.pumpUntil(p, Resumed.f);
    try std.testing.expectEqual(Player.Status.Phase.playing, p.status().phase);
}

test "one stream, two views: both draw every frame; slots outlive the slower view" {
    const gpa = std.testing.allocator;
    const rt = try Runtime.create(gpa, .{ .headless = .{} });
    defer rt.destroy();
    const w = try Window.create(rt, "two views", .{ .width = 640, .height = 360, .content = .{ .solid = .{ 0, 0, 0, 1 } } });
    defer w.destroy();
    const s = try VideoStream.create(rt, w.root.device, .{ .path = @import("test_media").h264, .looping = false });
    const a = try s.addView(w.root, .{ .width = 320, .height = 180 });
    const b = try s.addView(w.root, .{ .x = 320, .y = 180, .width = 320, .height = 180 });
    try rt.pumpUntil(s, struct {
        fn f(x: *VideoStream) bool {
            return x.finished();
        }
    }.f);
    try std.testing.expectEqual(@as(u64, 30), s.received); // decoded once
    try std.testing.expect(a.shown >= 30 and b.shown >= 30); // shown on both
    a.destroy();
    try std.testing.expectEqual(@as(usize, 1), rt.streams.items.len); // b keeps it
    b.destroy();
    try std.testing.expectEqual(@as(usize, 0), rt.streams.items.len); // last view takes it
}

test "window move/resize go with the seat whose press reached the window, only while held" {
    const gpa = std.testing.allocator;
    const rt = try Runtime.create(gpa, .{ .headless = .{} });
    defer rt.destroy();
    var p: Probe = .{};
    defer p.events.deinit(gpa);
    const w = try Window.create(rt, "seat test", .{ .width = 200, .height = 100, .content = .{ .views = .{} } });
    defer w.destroy();
    _ = try w.root.addView(.{ .rect = .{ .x = 0, .y = 0, .w = 200, .h = 100 }, .handler = p.handler() });
    const h = rt.platform.headless;
    const second = try h.addSeat();
    rt.syncSeats();
    const hw = w.surface.headless;
    // No press yet: nothing to name.
    w.beginMove();
    try std.testing.expectEqual(@as(u32, 0), hw.moves);
    // The second seat presses on the window.
    try h.injectTo(second, .{ .focus = .{ .target = w.root, .keyboard = false, .entered = true } });
    try h.injectTo(second, .{ .pointer_motion = .{ .target = w.root, .x = 10, .y = 10 } });
    try h.injectTo(second, .{ .pointer_button = .{ .button = 272, .pressed = true } });
    rt.routeInput();
    w.beginMove();
    try std.testing.expectEqual(@as(u32, 1), hw.moves);
    try std.testing.expectEqual(second, hw.grab_seat.?);
    w.beginResize(.bottom_right);
    try std.testing.expectEqual(platform.Edge.bottom_right, hw.last_edge.?);
    // Released: the grab is over.
    try h.injectTo(second, .{ .pointer_button = .{ .button = 272, .pressed = false } });
    rt.routeInput();
    w.beginMove();
    try std.testing.expectEqual(@as(u32, 1), hw.moves);
}

test "layer content transitions: views -> solid -> views -> solid, then removal" {
    const gpa = std.testing.allocator;
    const rt = try Runtime.create(gpa, .{ .headless = .{} });
    defer rt.destroy();
    var p: Probe = .{};
    defer p.events.deinit(gpa);
    const w = try Window.create(rt, "content test", .{ .width = 200, .height = 100, .content = .{ .solid = .{ 0, 0, 0, 1 } } });
    defer w.destroy();
    const l = try w.root.addChild(.{ .width = 100, .height = 50, .content = .{ .views = .{} } });
    _ = try l.addView(.{ .rect = .{ .x = 0, .y = 0, .w = 100, .h = 50 }, .handler = p.handler() });
    const Frames = struct {
        fn f(x: struct { *Probe, u32 }) bool {
            return x[0].frames >= x[1];
        }
    };
    try rt.pumpUntil(@as(struct { *Probe, u32 }, .{ &p, 3 }), Frames.f);
    const hs = l.surface.headless;
    l.setColor(.{ 1, 0, 0, 1 });
    try std.testing.expect(l.swapchain == null); // retired, not unmapped
    try rt.tick();
    try std.testing.expect(hs.content == .solid and l.mapped);
    l.setContent(.{ .views = .{} });
    const before = p.frames;
    try rt.pumpUntil(@as(struct { *Probe, u32 }, .{ &p, before + 2 }), Frames.f);
    try std.testing.expect(hs.content == .image);
    l.setColor(.{ 0, 1, 0, 1 });
    try rt.tick();
    try std.testing.expect(hs.content == .solid);
    l.destroy();
    // Everything it had goes once the GPU and the platform let go.
    const Clean = struct {
        fn f(r: *Runtime) bool {
            return r.orphans.items.len == 0;
        }
    };
    try rt.pumpUntil(rt, Clean.f);
}
