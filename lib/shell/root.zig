//! L6 — shell: an app's window as every nurnami app has it, so apps only wire
//! and orchestrate. A window with one transparent views layer on top drawing the
//! app's lib/ui interface (input, cursor, frame pacing, pictures, glyphs), docked
//! panels (lib/ui Dock) the app fills, native picture layers (video monitors …)
//! kept under the panels that show them (`cell`), toasts, files dropped on the
//! window, and the document's title — drawn in its own title bar (client-side
//! decorations: moving, resizing, maximizing, minimizing, closing), the same
//! for every app.
//!
//! The app supplies its panels' content and keys (`Host`); per frame it calls
//! `update` before the runtime ticks.
const std = @import("std");
const rtm = @import("runtime");
const gpu = rtm.gpu;
const text = rtm.text;
const flex = rtm.flex;
const sys = rtm.sys;
const scene = rtm.scene;
const vector = rtm.vector;
const vk = gpu.vk;
const lui = @import("ui");
const Ui = lui.Ui;
const M = lui.Modifier;
const input_feed = @import("input.zig").feed;
/// scene input → lib/ui input, for every host of an interface.
pub const input = @import("input.zig");

test {
    _ = input;
}

/// How the window's area is used: docked panels the user arranges, or one
/// content filling the window (a player, a demo) with the title bar over it.
pub const Mode = enum { dock, single };

pub fn Shell(comptime Panel: type) type {
    return struct {
        const Self = @This();

        pub const Host = struct {
            ctx: *anyopaque,
            /// Each frame, before the panels: the app's keys (`u.keys()`), banners.
            frame: *const fn (ctx: *anyopaque, u: *Ui) void,
            label: *const fn (p: Panel) []const u8,
            content: *const fn (ctx: *anyopaque, u: *Ui, p: Panel) void,
            /// GPU work recorded before the UI samples it (waveforms …); heap bound after.
            prepare: ?*const fn (ctx: *anyopaque, cmd: vk.CommandBufferProxy) void = null,
            /// Keep frames coming (playing media …).
            busy: ?*const fn (ctx: *anyopaque) bool = null,
            /// Above the panels: dialogs, banners.
            overlay: ?*const fn (ctx: *anyopaque, u: *Ui) void = null,
            /// GPU work recorded after the interface's pictures, heap bound, with
            /// the view's target (an analyser's transform …).
            prepare_view: ?*const fn (ctx: *anyopaque, cmd: vk.CommandBufferProxy, vt: scene.ViewTarget) void = null,
            /// Each input event, before the interface gets it (a player shows its
            /// controls on any motion).
            input: ?*const fn (ctx: *anyopaque, e: scene.Event) void = null,
            /// Nothing to show over the content now (a video playing untouched):
            /// the title bar and the cursor hide.
            idle: ?*const fn (ctx: *anyopaque) bool = null,
        };

        pub const Options = struct {
            title: [:0]const u8,
            mode: Mode = .dock,
            /// The panels' default arrangement (laid out at start, and again on
            /// "Reset layout"); none in `.single` mode (the content is `first_focus`).
            layout: ?*const fn (d: *lui.Dock(Panel)) void = null,
            size: [2]u32 = .{ 1600, 900 },
            background: [4]f32 = .{ 0.012, 0.012, 0.016, 1 },
            font: []const u8,
            host: Host,
        };

        /// A native layer's place: where `panel` shows, minus `bottom` (its controls).
        const Cell = struct { node: flex.Node, panel: Panel, bottom: f32, at: [4]f32 = .{ 0, 0, 0, 0 } };

        rt: *rtm.Runtime,
        dev: *rtm.Device,
        win: *rtm.Window,
        overlay: *rtm.Layer,
        host: Host,
        dock: lui.Dock(Panel) = .{},
        /// The panel keys go to (the last one pressed in).
        focus: Panel,
        atlas: text.Atlas,
        quads: gpu.Quads,
        ui: Ui,
        vectors: vector.Renderer,
        cells: std.ArrayList(Cell) = .empty,
        toast_state: struct { buf: [160]u8 = undefined, len: usize = 0, until: i64 = 0, icon: []const u8 = "" } = .{},
        win_layout: flex.Node,
        overlay_layout: flex.Node,
        title_buf: [256]u8 = undefined,
        title_len: usize = 0,
        layout: ?*const fn (d: *lui.Dock(Panel)) void = null,
        mode: Mode = .dock,
        /// The title bar: a press on it (a drag past a few px moves the window),
        /// the last press (two quick ones maximize).
        bar_press: ?[2]f32 = null,
        bar_last: i64 = 0,
        /// Close asked from the title bar.
        close_clicked: bool = false,

        /// In place (the views point back at it). Lay out `dock` before `update`.
        pub fn init(s: *Self, rt: *rtm.Runtime, first_focus: Panel, o: Options) !void {
            const dev = rt.preferredDevice();
            s.* = .{
                .rt = rt,
                .dev = dev,
                .win = undefined,
                .overlay = undefined,
                .host = o.host,
                .focus = first_focus,
                .atlas = try text.Atlas.init(rt.gpa),
                .quads = try gpu.Quads.init(&dev.ctx, &dev.heap),
                .ui = Ui.init(rt.gpa, lui.Theme.dark(o.font)),
                .vectors = try vector.Renderer.init(&dev.ctx),
                .win_layout = flex.Node.init(.{}),
                .overlay_layout = flex.Node.init(.{}),
            };
            s.win = try rtm.Window.create(rt, o.title, .{ .width = o.size[0], .height = o.size[1], .content = .{ .solid = o.background } });
            s.win.root.layout = s.win_layout;
            const overlay_node = flex.Node.init(.{ .absolute = true, .inset = .{ .left = 0, .top = 0, .right = 0, .bottom = 0 } });
            s.win_layout.add(overlay_node);
            s.overlay = try s.win.root.addChild(.{ .width = o.size[0], .height = o.size[1], .node = overlay_node, .content = .{ .views = .{ .background = .{ 0, 0, 0, 0 } } } });
            const fill = flex.Node.init(.{ .absolute = true, .inset = .{ .left = 0, .top = 0, .right = 0, .bottom = 0 } });
            s.overlay_layout.add(fill);
            s.overlay.layout = s.overlay_layout;
            _ = try s.overlay.addView(.{ .node = fill, .handler = .{ .ctx = s, .prepare = prepare, .render = render, .input = onInput } });
            s.layout = o.layout;
            s.mode = o.mode;
            std.debug.assert((o.mode == .dock) == (o.layout != null));
            if (s.layout) |l| l(&s.dock);
        }

        /// Native layers (players …) went first (they live in the window's tree).
        pub fn deinit(s: *Self) void {
            s.win.destroy();
            s.dev.ctx.device.deviceWaitIdle() catch {};
            s.cells.deinit(s.rt.gpa);
            s.win_layout.deinit();
            s.overlay_layout.deinit();
            s.quads.deinit();
            s.atlas.deinit();
            s.ui.releasePictures(&s.dev.ctx, &s.dev.heap);
            s.ui.deinit();
            s.vectors.deinit(&s.dev.ctx);
        }

        /// A layout node for a native layer under `panel` (its bottom `bottom` px
        /// left to the panel's controls); placed each `update`.
        pub fn cell(s: *Self, panel: Panel, bottom: f32) !flex.Node {
            const n = flex.Node.init(.{ .absolute = true, .width = .{ .points = 1 }, .height = .{ .points = 1 } });
            s.win_layout.add(n);
            try s.cells.append(s.rt.gpa, .{ .node = n, .panel = panel, .bottom = bottom });
            return n;
        }

        /// After adding native layers: the interface stays above them.
        pub fn raiseUi(s: *Self) void {
            s.overlay.raise();
        }

        /// The window's close (its own button, or the compositor's) was asked
        /// for since the last call: once per ask, so the app may decline.
        pub fn takeCloseRequest(s: *Self) bool {
            const r = s.win.takeCloseRequest() or s.close_clicked;
            s.close_clicked = false;
            return r;
        }

        pub fn setTitle(s: *Self, t: []const u8) void {
            const z = std.fmt.bufPrintSentinel(&s.title_buf, "{s}", .{t}, 0) catch return;
            s.title_len = z.len;
            s.win.setTitle(z);
        }

        /// A message shown for a moment at the top (too long: cut with an ellipsis).
        pub fn toast(s: *Self, icon: []const u8, comptime f: []const u8, args: anytype) void {
            const t = &s.toast_state;
            t.icon = icon;
            t.len = lui.format.fitted(&t.buf, f, args).len;
            t.until = sys.time.monotonicNs() + toast_ns;
        }

        pub const toast_ns = 1800 * std.time.ns_per_ms;

        /// The content's area in `.single` mode (logical units): the whole window.
        fn singleRect(s: *const Self) Ui.Rect {
            return .{ .x = 0, .y = 0, .w = s.ui.size[0], .h = s.ui.size[1] };
        }

        fn isIdle(s: *const Self) bool {
            return if (s.host.idle) |f| f(s.host.ctx) else false;
        }

        /// Files dropped on the window since last time (caller frees each and the list).
        pub fn takeDrops(s: *Self) ![][:0]u8 {
            return s.win.takeDrops();
        }

        /// Per frame, before the runtime ticks: native layers follow their panels,
        /// the cursor follows the interface, frames keep coming while anything moves.
        pub fn update(s: *Self) void {
            if (s.dock.reset_asked) if (s.layout) |l| {
                s.dock.reset();
                l(&s.dock);
            };
            for (s.cells.items) |*c| {
                const r = switch (s.mode) {
                    .dock => s.dock.rectOf(c.panel) orelse Ui.Rect{ .x = 0, .y = 0, .w = 1, .h = 1 },
                    .single => s.singleRect(),
                };
                const at: [4]f32 = .{ r.x, r.y, @max(1, r.w), @max(1, r.h - c.bottom) };
                if (std.meta.eql(at, c.at)) continue;
                c.at = at;
                c.node.setStyle(.{ .absolute = true, .inset = .{ .left = at[0], .top = at[1] }, .width = .{ .points = at[2] }, .height = .{ .points = at[3] } });
            }
            const v = &s.overlay.views.items[0];
            v.cursor = if (s.isIdle()) .hidden else std.meta.stringToEnum(@TypeOf(v.cursor), @tagName(s.ui.cursor())).?;
            const now = sys.time.monotonicNs();
            const busy = if (s.host.busy) |b| b(s.host.ctx) else false;
            if (s.ui.animating or busy or now < s.toast_state.until) s.rt.loop.wakeAt(now + 16 * std.time.ns_per_ms);
        }

        // ── the views layer ──

        fn prepare(ctx: *anyopaque, cmd: vk.CommandBufferProxy, vt: scene.ViewTarget) void {
            const s: *Self = @ptrCast(@alignCast(ctx));
            const k = @as(f32, @floatFromInt(vt.scale120)) / 120.0;
            const size = .{ @as(f32, @floatFromInt(vt.area.extent.width)) / k, @as(f32, @floatFromInt(vt.area.extent.height)) / k };
            s.ui.begin(size, k, sys.time.monotonicNs());
            s.compose(&s.ui);
            s.ui.end();
            if (s.host.prepare) |p| p(s.host.ctx, cmd);
            s.dev.heap.bind(cmd);
            s.ui.renderPictures(&s.vectors, &s.dev.ctx, &s.dev.heap, vt.rec, cmd);
            if (s.host.prepare_view) |p| p(s.host.ctx, cmd, vt);
        }

        fn render(ctx: *anyopaque, cmd: vk.CommandBufferProxy, vt: scene.ViewTarget) void {
            const s: *Self = @ptrCast(@alignCast(ctx));
            s.ui.draw(&s.quads, &s.atlas);
            s.quads.draw(cmd, vt.rec, vt.area) catch |e| std.log.err("ui draw: {t}", .{e});
        }

        fn onInput(ctx: *anyopaque, e: scene.Event) void {
            const s: *Self = @ptrCast(@alignCast(ctx));
            if (s.host.input) |f| f(s.host.ctx, e);
            input_feed(&s.ui, e);
        }

        fn compose(s: *Self, u: *Ui) void {
            if (s.mode == .single) return s.composeSingle(u);
            const root = u.column(M.init().fillMaxSize(), .{});
            defer root.end();
            if (!s.win.fullscreen) s.titleBar(u);
            {
                const body = u.box(M.init().fillMaxWidth().weighted(1), .{});
                defer body.end();
                s.host.frame(s.host.ctx, u);
                s.dock.ui(u, M.init(), .{ .ctx = s, .label = s.host.label, .content = panelContent });
            }
            if (!s.win.fullscreen and !s.win.maximized) s.resizeEdges(u);
            if (s.host.overlay) |o| o(s.host.ctx, u);
            s.drawToast(u);
            // An open context menu, over everything.
            lui.widgets.contextLayer(u);
        }

        /// `.single`: the content fills the window; the title bar lies over its
        /// top (hidden fullscreen, and while idle).
        fn composeSingle(s: *Self, u: *Ui) void {
            const root = u.box(M.init().fillMaxSize(), .{});
            defer root.end();
            {
                const body = u.box(M.init().fillMaxSize(), .{});
                defer body.end();
                s.host.frame(s.host.ctx, u);
                s.host.content(s.host.ctx, u, s.focus);
            }
            if (!s.win.fullscreen) {
                const shown = u.animate(if (s.isIdle()) 0 else 1, 180);
                if (shown > 0.01) {
                    const top = u.box(M.init().fillMaxWidth().floatingOver().alphaOf(shown), .{});
                    defer top.end();
                    s.titleBar(u);
                }
                if (!s.win.maximized) s.resizeEdges(u);
            }
            if (s.host.overlay) |o| o(s.host.ctx, u);
            s.drawToast(u);
            lui.widgets.contextLayer(u);
        }

        /// Where the content's own top controls start (below the title bar).
        pub fn topInset(s: *const Self) f32 {
            return if (s.win.fullscreen) 0 else bar_h;
        }

        pub const bar_h = 30;

        /// The window's title bar: its title, and minimize / maximize / close.
        /// Dragging it moves the window; a double press maximizes.
        fn titleBar(s: *Self, u: *Ui) void {
            const bar = u.row(M.init().fillMaxWidth().height(bar_h).padding(.{ .left = 12 }).background(u.theme.colors.chrome).hoverable(), .{ .cross = .center, .spacing = 0 });
            defer bar.end();
            _ = u.text(M.init().weighted(1), s.title_buf[0..s.title_len], .{ .face = .label, .color = u.theme.colors.on_surface_dim });
            const it = bar.interaction;
            if (it.began) {
                // A second press soon after a press that wasn't a drag.
                const now = u.now;
                if (s.bar_last != 0 and now - s.bar_last < 400 * std.time.ns_per_ms) {
                    s.win.setMaximized(!s.win.maximized);
                    s.bar_last = 0;
                    s.bar_press = null;
                } else {
                    s.bar_last = now;
                    s.bar_press = .{ it.pointer[0], it.pointer[1] };
                }
            }
            // A drag past 4 px: the compositor takes over (and keeps the
            // release; the interface lets go now).
            if (s.bar_press) |p0| if (it.pressed) {
                if (@abs(it.pointer[0] - p0[0]) + @abs(it.pointer[1] - p0[1]) > 4) {
                    s.bar_press = null;
                    s.bar_last = 0; // a drag: no double press with the next one
                    s.win.beginMove();
                    u.feed(.{ .button = .{ .pressed = false } });
                }
            } else {
                s.bar_press = null;
            };
            inline for (.{ Glyph.minimize, if (s.win.maximized) Glyph.restore else Glyph.maximize, Glyph.close }) |g| {
                const b = u.box(M.init().size(46, bar_h).clickable(), .{});
                const hot = u.animate(if (b.interaction.hovered) 1 else 0, 90);
                b.background(if (g == .close) .{ 0.85, 0.2, 0.2, hot * 0.9 } else .{ 1, 1, 1, hot * 0.08 });
                const d = u.frameAllocator().create(Glyph) catch return;
                d.* = g;
                _ = u.canvas(M.init().fillMaxSize(), .{ .ctx = d, .draw = Glyph.draw });
                b.end();
                if (b.interaction.clicked) switch (g) {
                    .minimize => s.win.minimize(),
                    .maximize, .restore => s.win.setMaximized(!s.win.maximized),
                    .close => s.close_clicked = true,
                };
            }
        }

        const Glyph = enum {
            minimize,
            maximize,
            restore,
            close,
            fn draw(ctx: *const anyopaque, p: Ui.Painter, r: Ui.Rect) void {
                const g: *const Glyph = @ptrCast(@alignCast(ctx));
                const cx = r.x + r.w / 2;
                const cy = r.y + r.h / 2;
                const col: [4]f32 = .{ 0.85, 0.85, 0.88, 1 };
                const k: f32 = 5;
                switch (g.*) {
                    .minimize => p.line(cx - k, cy, cx + k, cy, 1.2, col),
                    .maximize => box(p, cx - k, cy - k, 2 * k, col),
                    .restore => {
                        box(p, cx - k, cy - k + 2, 2 * k - 2, col);
                        p.line(cx - k + 2, cy - k, cx + k, cy - k, 1.2, col);
                        p.line(cx + k, cy - k, cx + k, cy + k - 2, 1.2, col);
                    },
                    .close => {
                        p.line(cx - k, cy - k, cx + k, cy + k, 1.2, col);
                        p.line(cx + k, cy - k, cx - k, cy + k, 1.2, col);
                    },
                }
            }
            fn box(p: Ui.Painter, x: f32, y: f32, w: f32, col: [4]f32) void {
                p.line(x, y, x + w, y, 1.2, col);
                p.line(x + w, y, x + w, y + w, 1.2, col);
                p.line(x + w, y + w, x, y + w, 1.2, col);
                p.line(x, y + w, x, y, 1.2, col);
            }
        };

        /// Invisible borders (and corners) a press on resizes the window from.
        fn resizeEdges(s: *Self, u: *Ui) void {
            const t: f32 = 5; // thickness
            const c: f32 = 14; // corner reach
            const W = u.size[0];
            const H = u.size[1];
            const Zone = struct { x: f32, y: f32, w: f32, h: f32, edge: rtm.platform.Edge, cursor: M.Cursor };
            const zones = [_]Zone{
                .{ .x = c, .y = 0, .w = W - 2 * c, .h = t, .edge = .top, .cursor = .ns_resize },
                .{ .x = c, .y = H - t, .w = W - 2 * c, .h = t, .edge = .bottom, .cursor = .ns_resize },
                .{ .x = 0, .y = c, .w = t, .h = H - 2 * c, .edge = .left, .cursor = .ew_resize },
                .{ .x = W - t, .y = c, .w = t, .h = H - 2 * c, .edge = .right, .cursor = .ew_resize },
                .{ .x = 0, .y = 0, .w = c, .h = t, .edge = .top_left, .cursor = .nwse_resize },
                .{ .x = 0, .y = 0, .w = t, .h = c, .edge = .top_left, .cursor = .nwse_resize },
                .{ .x = W - c, .y = 0, .w = c, .h = t, .edge = .top_right, .cursor = .nesw_resize },
                .{ .x = W - t, .y = 0, .w = t, .h = c, .edge = .top_right, .cursor = .nesw_resize },
                .{ .x = 0, .y = H - t, .w = c, .h = t, .edge = .bottom_left, .cursor = .nesw_resize },
                .{ .x = 0, .y = H - c, .w = t, .h = c, .edge = .bottom_left, .cursor = .nesw_resize },
                .{ .x = W - c, .y = H - t, .w = c, .h = t, .edge = .bottom_right, .cursor = .nwse_resize },
                .{ .x = W - t, .y = H - c, .w = t, .h = c, .edge = .bottom_right, .cursor = .nwse_resize },
            };
            for (zones, 0..) |z, i| {
                u.key(90000 + i);
                const b = u.box(M.init().floatingOver().offsetBy(z.x, z.y).size(@max(1, z.w), @max(1, z.h)).hoverable().withCursor(z.cursor), .{});
                if (b.interaction.began) {
                    s.win.beginResize(z.edge);
                    u.feed(.{ .button = .{ .pressed = false } });
                }
                b.end();
            }
        }

        fn panelContent(ctx: *anyopaque, u: *Ui, p: Panel) void {
            const s: *Self = @ptrCast(@alignCast(ctx));
            // A press anywhere in a panel gives it the keys — on its controls and
            // pictures too (the element pressed, as hit-tested, is inside it).
            const box = u.box(M.init().fillMaxSize().hoverable(), .{});
            defer box.end();
            if (u.began) |hit| if (u.contains(box.interaction.id, hit)) {
                s.focus = p;
            };
            s.host.content(s.host.ctx, u, p);
        }

        fn drawToast(s: *Self, u: *Ui) void {
            const t = &s.toast_state;
            const shown = sys.time.monotonicNs() < t.until;
            const a = u.animate(if (shown) 1 else 0, 160);
            if (a < 0.01) return;
            const area = u.box(M.init().fillMaxSize().padding(.{ .top = 18 }).floatingOver(), .{ .content_align = .{ .center, .start } });
            defer area.end();
            const chip = u.row(M.init().background(u.theme.colors.surface).rounded(10).padding(.xy(14, 8)).shadow(8).alphaOf(a), .{ .spacing = 10, .cross = .center });
            defer chip.end();
            if (t.icon.len > 0) _ = u.icon(.{}, t.icon, 18, u.theme.colors.primary);
            _ = u.text(.{}, t.buf[0..t.len], .{});
        }
    };
}
