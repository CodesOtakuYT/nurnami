//! L6 — shell: an app's window as every nurnami app has it, so apps only wire
//! and orchestrate. A window with one transparent views layer on top drawing the
//! app's lib/ui interface (input, cursor, frame pacing, pictures, glyphs), docked
//! panels (lib/ui Dock) the app fills, native picture layers (video monitors …)
//! kept under the panels that show them (`cell`), toasts, files dropped on the
//! window, and the document's title.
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
        };

        pub const Options = struct {
            title: [:0]const u8,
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
            _ = try s.overlay.addView(.{ .node = fill, .handler = .{ .ctx = s, .prepare = prepare, .render = render, .input = input } });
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

        pub fn shouldClose(s: *const Self) bool {
            return s.win.shouldClose();
        }

        pub fn setTitle(s: *Self, t: []const u8) void {
            const z = std.fmt.bufPrintSentinel(&s.title_buf, "{s}", .{t}, 0) catch return;
            s.win.setTitle(z);
        }

        /// A message shown for a moment at the top.
        pub fn toast(s: *Self, icon: []const u8, comptime f: []const u8, args: anytype) void {
            const t = &s.toast_state;
            t.icon = icon;
            const msg = std.fmt.bufPrint(&t.buf, f, args) catch t.buf[0..0];
            t.len = msg.len;
            t.until = sys.time.monotonicNs() + 1800 * std.time.ns_per_ms;
        }

        /// Files dropped on the window since last time (caller frees each and the list).
        pub fn takeDrops(s: *Self) ![][:0]u8 {
            return s.win.takeDrops();
        }

        /// Per frame, before the runtime ticks: native layers follow their panels,
        /// the cursor follows the interface, frames keep coming while anything moves.
        pub fn update(s: *Self) void {
            for (s.cells.items) |*c| {
                const r = s.dock.rectOf(c.panel) orelse Ui.Rect{ .x = 0, .y = 0, .w = 1, .h = 1 };
                const at: [4]f32 = .{ r.x, r.y, @max(1, r.w), @max(1, r.h - c.bottom) };
                if (std.meta.eql(at, c.at)) continue;
                c.at = at;
                c.node.setStyle(.{ .absolute = true, .inset = .{ .left = at[0], .top = at[1] }, .width = .{ .points = at[2] }, .height = .{ .points = at[3] } });
            }
            const v = &s.overlay.views.items[0];
            v.cursor = switch (s.ui.cursor()) {
                .default => .default,
                .pointer => .pointer,
                .text => .text,
                .grab => .grab,
                .grabbing => .grabbing,
                .ew_resize => .ew_resize,
                .ns_resize => .ns_resize,
                .crosshair => .crosshair,
            };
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
        }

        fn render(ctx: *anyopaque, cmd: vk.CommandBufferProxy, vt: scene.ViewTarget) void {
            const s: *Self = @ptrCast(@alignCast(ctx));
            s.ui.draw(&s.quads, &s.atlas);
            s.quads.draw(cmd, vt.rec, vt.area) catch |e| std.log.err("ui draw: {t}", .{e});
        }

        fn input(ctx: *anyopaque, e: scene.Event) void {
            const s: *Self = @ptrCast(@alignCast(ctx));
            switch (e) {
                .pointer_motion => |m| s.ui.feed(.{ .motion = .{ m.tx, m.ty } }),
                .pointer_leave => s.ui.feed(.leave),
                // BTN_LEFT presses; BTN_MIDDLE pans views (it presses nothing).
                .pointer_button => |b| if (b.button == 273) s.ui.feed(.{ .secondary = b.pressed }) else if (b.button == 274) s.ui.feed(.{ .middle = b.pressed }) else if (b.button == 272) s.ui.feed(.{ .button = .{ .pressed = b.pressed, .ctrl = b.mods.ctrl, .shift = b.mods.shift, .alt = b.mods.alt } }),
                // Shift turns the wheel sideways.
                .pointer_axis => |ax| {
                    s.ui.feed(.{ .wheel_mods = .{ .ctrl = ax.mods.ctrl, .shift = ax.mods.shift, .alt = ax.mods.alt } });
                    s.ui.feed(if (ax.axis == 0 and !ax.mods.shift) .{ .scroll = ax.value } else .{ .scroll_x = ax.value });
                },
                .key => |k| if (k.pressed) s.ui.feed(.{ .key = .{ .keysym = k.keysym, .codepoint = k.codepoint, .repeat = k.repeat, .ctrl = k.mods.ctrl, .shift = k.mods.shift, .alt = k.mods.alt } }),
                else => {},
            }
        }

        fn compose(s: *Self, u: *Ui) void {
            const root = u.box(M.init().fillMaxSize(), .{});
            defer root.end();
            s.host.frame(s.host.ctx, u);
            s.dock.ui(u, M.init(), .{ .ctx = s, .label = s.host.label, .content = panelContent });
            if (s.host.overlay) |o| o(s.host.ctx, u);
            s.drawToast(u);
            // An open context menu, over everything.
            lui.widgets.contextLayer(u);
        }

        fn panelContent(ctx: *anyopaque, u: *Ui, p: Panel) void {
            const s: *Self = @ptrCast(@alignCast(ctx));
            // A press anywhere in a panel gives it the keys.
            const box = u.box(M.init().fillMaxSize().hoverable(), .{});
            defer box.end();
            if (box.interaction.began) s.focus = p;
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
