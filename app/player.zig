//! nurnami-play — a video player on the nurnami runtime.
//!
//!   nurnami-play [--debug] <file>      (--debug: start with the debug overlay)
//!
//!   Space / click      pause / resume        ← →   seek 5 s     ↑ ↓   seek 60 s
//!   F / double-click   fullscreen            + −   volume       Q / Esc   quit
//!   click/drag the bar seek / scrub         hold ← → ↑ ↓   scrub            D   debug overlay (state machine, clocks, queue)
//!
//! Layers: the window root is black; the video (runtime.Player: hardware decode on a
//! decode thread, frame queue on vsync, audio-master A/V sync) is letterboxed in it;
//! on top, a transparent full-window views layer is the OSD and the input surface.
const std = @import("std");
const rtm = @import("runtime");
const gpu = rtm.gpu;
const text = rtm.text;
const scene = rtm.scene;
const flex = rtm.flex;
const sys = rtm.sys;
const vk = gpu.vk;
const fonts = @import("test_fonts");

const osd_hide_ns = 2 * std.time.ns_per_s;
const bar_h: f32 = 64;
const double_click_ns = 350 * std.time.ns_per_ms;

/// Debug-overlay model. Everything shown is aggregated so it reads at human speed:
///   * graphs: 100 ms buckets (min/max band + mean) over the last 15 s;
///   * counters: rates per second over a 1 s window, refreshed twice a second;
///   * the plan box: what share of the last second's vsyncs each outcome took;
///   * stage health: a stall turns a box red and keeps it red for 2 s (so a short
///     hiccup is visible after the fact).
const Dbg = struct {
    const Plan = rtm.Video.Plan;
    const Event = struct { at: i64, len: u8, text: [72]u8 };
    const hold_red = 2 * std.time.ns_per_s;
    const stall = 250 * std.time.ns_per_ms;
    const n_plans = @typeInfo(Plan).@"enum".field_names.len;
    const bucket_ns = 100 * std.time.ns_per_ms;
    const n_buckets = 150;
    const Stat = struct {
        min: f32 = std.math.inf(f32),
        max: f32 = -std.math.inf(f32),
        sum: f32 = 0,
        n: u32 = 0,
        fn add(s: *Stat, x: f32) void {
            s.min = @min(s.min, x);
            s.max = @max(s.max, x);
            s.sum += x;
            s.n += 1;
        }
        fn mean(s: Stat) ?f32 {
            return if (s.n == 0) null else s.sum / @as(f32, @floatFromInt(s.n));
        }
    };
    const Gpu = struct {
        ctx: gpu.Context.Stats,
        heap: gpu.Heap.Stats,
        ring: gpu.Recorder.RingStats,
        decode_ring: gpu.Recorder.RingStats,
        /// Live shaders with driver statistics (copied: the registry may change).
        shaders: [16]gpu.Shaders.Entry = undefined,
        n_shaders: usize = 0,
    };
    /// stats: 0 video−audio, 1 audio queued, 2 frame queue, 3 queue lead,
    /// 4 GPU ms per draw submission, 5 GPU ms per decode/convert submission.
    const Bucket = struct { stats: [6]Stat = @splat(.{}), plans: [n_plans]u16 = @splat(0), clock_down: bool = false };

    hist: [n_buckets]Bucket = @splat(.{}),
    count: usize = 0,
    cur: Bucket = .{},
    bucket_start: i64 = 0,

    // rates (per second), refreshed every 500 ms
    rate_at: i64 = 0,
    rate_base: [3]u64 = @splat(0),
    rates: [3]f32 = @splat(0),

    // GPU-side snapshot (every owner's stats), refreshed with the rates
    gpu: ?Gpu = null,

    // stage health
    last_decoded: u64 = 0,
    decoded_at: i64 = 0,
    last_presented: u64 = 0,
    presented_at: i64 = 0,
    decode_red_until: i64 = 0,
    present_red_until: i64 = 0,

    // event log: what happened, when, and how long the previous condition lasted
    events: [7]Event = undefined,
    n_events: usize = 0,
    last_state: ?std.meta.Tag(rtm.Player.State) = null,
    state_since: i64 = 0,
    clock_ok: bool = true,
    clock_since: i64 = 0,
    decode_ok: bool = true,
    decode_since: i64 = 0,

    fn event(d: *Dbg, now: i64, comptime f: []const u8, args: anytype) void {
        var e: Event = .{ .at = now, .len = 0, .text = undefined };
        const t = std.fmt.bufPrint(&e.text, f, args) catch e.text[0..0];
        e.len = @intCast(t.len);
        d.events[d.n_events % d.events.len] = e;
        d.n_events += 1;
    }

    fn eventsTick(d: *Dbg, p: *rtm.Player, now: i64, clock_ok: bool) void {
        const ms = std.time.ns_per_ms;
        const tag = std.meta.activeTag(p.state);
        if (d.last_state != tag) {
            if (d.last_state) |old| {
                d.event(now, "{t} → {t}  (after {d} ms)", .{ old, tag, @divTrunc(now - d.state_since, ms) });
            } else d.event(now, "start: {t}", .{tag});
            d.last_state = tag;
            d.state_since = now;
        }
        const c_ok = clock_ok or p.state != .playing;
        if (c_ok != d.clock_ok) {
            if (!c_ok) d.event(now, "audio clock stopped", .{}) else d.event(now, "audio clock back  ({d} ms without)", .{@divTrunc(now - d.clock_since, ms)});
            d.clock_ok = c_ok;
            d.clock_since = now;
        }
        const dec_ok = d.decoded_at == 0 or now - d.decoded_at <= stall;
        if (dec_ok != d.decode_ok) {
            if (!dec_ok) d.event(now, "decode stalled", .{}) else d.event(now, "decode resumed  (stalled {d} ms)", .{@divTrunc(now - d.decode_since, ms)});
            d.decode_ok = dec_ok;
            d.decode_since = now;
        }
    }

    fn sample(d: *Dbg, p: *rtm.Player) void {
        const v = p.view;
        const vs = p.video;
        const now = sys.time.monotonicNs();
        if (d.bucket_start == 0) d.bucket_start = now;

        const clock_now = if (vs.clock) |c| c.at(c.ctx, now) else null;
        if (clock_now != null and v.last_drawn != null)
            d.cur.stats[0].add(@as(f32, @floatFromInt(v.last_drawn.? - clock_now.?)) / 1e6);
        if (p.state == .playing and clock_now == null) d.cur.clock_down = true;
        if (p.sound) |snd| { // video-only files have no audio queue to graph
            const st = &snd.master().stream;
            d.cur.stats[1].add(@as(f32, @floatFromInt(st.write - st.read)) * 1000 / @as(f32, @floatFromInt(st.format.rate)));
        }
        d.cur.stats[2].add(@floatFromInt(v.queue.len));
        d.cur.plans[@backingInt(v.last_plan)] += 1;
        d.cur.stats[4].add(@as(f32, @floatFromInt(vs.device.rec.gpuTimeNs())) / 1e6);
        d.cur.stats[5].add(@as(f32, @floatFromInt(vs.source.rec.gpuTimeNs())) / 1e6);
        if (clock_now) |c| if (v.queue.len > 0) d.cur.stats[3].add(@as(f32, @floatFromInt(v.queue.entries[v.queue.len - 1].pts - c)) / 1e6);
        d.eventsTick(p, now, clock_now != null);
        while (now - d.bucket_start >= bucket_ns) {
            d.hist[d.count % n_buckets] = d.cur;
            d.count += 1;
            d.cur = .{};
            d.bucket_start += bucket_ns;
            if (now - d.bucket_start > 10 * bucket_ns) d.bucket_start = now; // paused UI: no catch-up
        }

        const counters = [3]u64{ vs.source.decoded.load(.monotonic), v.shown, v.layer.tracker.presented };
        if (now - d.rate_at >= 500 * std.time.ns_per_ms) {
            const dt = @as(f32, @floatFromInt(now - d.rate_at)) / 1e9;
            if (d.rate_at != 0) for (&d.rates, counters, d.rate_base) |*r, c, b0| {
                r.* = @as(f32, @floatFromInt(c - b0)) / dt;
            };
            d.rate_base = counters;
            d.rate_at = now;
            const dev = vs.device;
            d.gpu = .{ .ctx = dev.ctx.stats(), .heap = dev.heap.stats(), .ring = dev.rec.ringStats(), .decode_ring = vs.source.rec.ringStats() };
            if (dev.ctx.resources.shaders(p.rt.gpa)) |all| {
                defer p.rt.gpa.free(all);
                const n = @min(all.len, d.gpu.?.shaders.len);
                @memcpy(d.gpu.?.shaders[0..n], all[0..n]);
                d.gpu.?.n_shaders = n;
            } else |_| {}
        }

        // health
        if (counters[0] != d.last_decoded or v.queue.full() or v.queue.finished or vs.awaiting != null) {
            d.last_decoded = counters[0];
            d.decoded_at = now;
        } else if (now - d.decoded_at > stall) d.decode_red_until = now + hold_red;
        if (counters[2] != d.last_presented or p.state != .playing) {
            d.last_presented = counters[2];
            d.presented_at = now;
        } else if (now - d.presented_at > stall) d.present_red_until = now + hold_red;
    }

    /// Bucket i back from the newest (0 = newest complete one).
    fn back(d: *const Dbg, i: usize) ?*const Bucket {
        if (i >= @min(d.count, n_buckets)) return null;
        return &d.hist[(d.count - 1 - i) % n_buckets];
    }

    /// Plan shares over the last second.
    fn planShares(d: *const Dbg) [n_plans]f32 {
        var c: [n_plans]f32 = @splat(0);
        var total: f32 = 0;
        for (0..10) |i| if (d.back(i)) |b| for (&c, b.plans) |*x, y| {
            x.* += @floatFromInt(y);
            total += @floatFromInt(y);
        };
        if (total > 0) for (&c) |*x| {
            x.* /= total;
        };
        return c;
    }

    /// Mean of a stat over the last second.
    fn recent(d: *const Dbg, which: usize) ?f32 {
        var sum: f32 = 0;
        var n: u32 = 0;
        for (0..10) |i| if (d.back(i)) |b| {
            sum += b.stats[which].sum;
            n += b.stats[which].n;
        };
        return if (n == 0) null else sum / @as(f32, @floatFromInt(n));
    }
};

const App = struct {
    rt: *rtm.Runtime,
    win: *rtm.Window,
    player: *rtm.Player,
    osd: *rtm.Layer,
    // text
    lib: text.Font.Library,
    font: text.Font,
    font_scale: u32 = 120,
    atlas: text.Atlas,
    /// The bar's text, and the debug panel's shapes + text (one batch per view).
    quads: gpu.Quads,
    dbg_quads: gpu.Quads,
    /// Debug overlay page (D cycles); hidden = off.
    page: Page = .hidden,
    /// The panel's flex node and the content height the last render produced (the
    /// panel is sized to it on the next update).
    n_dbg: flex.Node = undefined,
    dbg_content_h: f32 = 200,
    dbg: Dbg = .{},
    // state
    volume: f32 = 1,
    fullscreen: bool = false,
    osd_until: i64 = 0,
    last_click: i64 = 0,
    pointer: [2]f32 = .{ 0, 0 },
    /// Dragging the seek bar (scrubbing).
    dragging: bool = false,
    quit: bool = false,

    /// Layout: the window root centers the letterboxed video; the OSD layer fills the
    /// window; inside it, the bar sits at the bottom (track over text) and the debug
    /// panel floats top-left. Owned here (freed after the layers).
    win_layout: flex.Node = undefined,
    osd_layout: flex.Node = undefined,
    n_bar: flex.Node = undefined,
    n_track: flex.Node = undefined,
    n_fill: flex.Node = undefined,

    // OSD view indices (see setupOsd)
    const v_input = 0;
    const v_bar = 1;
    const v_track = 2;
    const v_fill = 3;
    const v_text = 4;
    const v_debug = 5;
    const Page = enum { hidden, playback, gpu, shaders };
    const dbg_w: f32 = 560;
    const media_slots = 8;

    fn dbgStyle(h: f32) flex.Style {
        return .{ .absolute = true, .inset = .{ .left = 8, .top = 8 }, .width = .{ .points = dbg_w }, .max_width = .{ .percent = 100 }, .height = .{ .points = h }, .max_height = .{ .percent = 100 } };
    }

    fn handler(a: *App, render: *const fn (*anyopaque, vk.CommandBufferProxy, scene.ViewTarget) void, input: ?*const fn (*anyopaque, scene.Event) void) scene.Handler {
        return .{ .ctx = a, .render = render, .input = input };
    }

    fn setupOsd(a: *App) !void {
        const noop = struct {
            fn f(_: *anyopaque, _: vk.CommandBufferProxy, _: scene.ViewTarget) void {}
        }.f;
        // Flex tree of the OSD (logical units).
        const root = a.osd_layout;
        const fill_all = flex.Node.init(.{ .absolute = true, .inset = .{ .left = 0, .top = 0, .right = 0, .bottom = 0 } });
        root.add(fill_all);
        a.n_bar = flex.Node.init(.{ .height = .{ .points = bar_h }, .padding = flex.Edges.xy(16, 12), .gap = 6 });
        root.add(a.n_bar);
        a.n_track = flex.Node.init(.{ .height = .{ .points = 6 } });
        a.n_bar.add(a.n_track);
        a.n_fill = flex.Node.init(.{ .absolute = true, .inset = .{ .left = 0, .top = 0, .bottom = 0 }, .width = .{ .percent = 0 } });
        a.n_track.add(a.n_fill);
        const n_text = flex.Node.init(.{ .grow = 1 });
        a.n_bar.add(n_text);
        const dbg = flex.Node.init(dbgStyle(a.dbg_content_h));
        a.n_dbg = dbg;
        root.add(dbg);
        a.osd.layout = root;

        _ = try a.osd.addView(.{ .node = fill_all, .handler = a.handler(noop, inputAll) });
        _ = try a.osd.addView(.{ .node = a.n_bar, .handler = a.handler(noop, inputBar), .clear = .{ 0, 0, 0, 0.6 }, .cursor = .pointer });
        _ = try a.osd.addView(.{ .node = a.n_track, .handler = a.handler(noop, inputBar), .clear = .{ 0.3, 0.3, 0.3, 0.9 }, .cursor = .pointer });
        _ = try a.osd.addView(.{ .node = a.n_fill, .handler = a.handler(noop, inputBar), .clear = .{ 0.95, 0.55, 0.1, 1 }, .cursor = .pointer });
        _ = try a.osd.addView(.{ .node = n_text, .handler = .{ .ctx = a, .prepare = prepareText, .render = renderText } });
        _ = try a.osd.addView(.{ .node = dbg, .handler = .{ .ctx = a, .render = renderDebug }, .clear = .{ 0.11, 0.115, 0.13, 0.94 } });
        a.update();
    }

    /// Per frame: progress, visibility, cursors. Geometry is the flex layout's (the
    /// runtime lays the OSD out at its size every update).
    fn update(a: *App) void {
        const views = a.osd.views.items;
        const shown = sys.time.monotonicNs() < a.osd_until or a.player.paused() or a.dragging;
        views[v_input].cursor = if (a.dragging) .grabbing else .default;
        for (views[v_bar .. v_fill + 1]) |*v| v.cursor = if (a.dragging) .grabbing else .pointer;
        const dur = a.player.duration();
        const frac: f32 = if (dur > 0) std.math.clamp(@as(f32, @floatFromInt(a.player.position())) / @as(f32, @floatFromInt(dur)), 0, 1) else 0;
        a.n_fill.setStyle(.{ .absolute = true, .inset = .{ .left = 0, .top = 0, .bottom = 0 }, .width = .{ .percent = frac * 100 } });
        for (views[v_bar..v_debug]) |*v| v.visible = shown;
        views[v_debug].visible = a.page != .hidden;
        a.n_dbg.setStyle(dbgStyle(a.dbg_content_h));
    }

    fn poke(a: *App) void {
        a.osd_until = sys.time.monotonicNs() + osd_hide_ns;
    }

    fn seekBy(a: *App, delta_s: i64, mode: rtm.Player.SeekMode) void {
        a.player.seek(a.player.position() + delta_s * std.time.ns_per_s, mode) catch |e| std.log.err("seek: {t}", .{e});
        a.poke();
    }

    /// Seek to the media time under the pointer's x on the bar's track.
    fn seekToPointer(a: *App, mode: rtm.Player.SeekMode) void {
        const track = a.n_track.absolute();
        const frac = std.math.clamp((a.pointer[0] - track.x) / track.w, 0, 1);
        const dur: f32 = @floatFromInt(a.player.duration());
        a.player.seek(@intFromFloat(frac * dur), mode) catch |e| std.log.err("seek: {t}", .{e});
        a.poke();
    }

    /// Pointer moved (any OSD view; layer-logical position): scrub while dragging.
    fn moved(a: *App, x: f32, y: f32) void {
        a.pointer = .{ x, y };
        if (a.dragging) a.seekToPointer(.scrub);
        a.poke();
    }

    /// Button released anywhere: a drag ends with an exact seek where it let go.
    fn released(a: *App) void {
        if (!a.dragging) return;
        a.dragging = false;
        a.seekToPointer(.exact);
    }

    fn toggleFullscreen(a: *App) void {
        a.fullscreen = !a.fullscreen;
        a.win.wl_window.setFullscreen(a.fullscreen);
    }

    fn inputAll(ctx: *anyopaque, e: scene.Event) void {
        const a: *App = @ptrCast(@alignCast(ctx));
        switch (e) {
            .pointer_motion => |m| a.moved(m.tx, m.ty),
            .pointer_button => |b| if (b.button == 272 and !b.pressed) a.released() else if (b.button == 272 and !a.dragging) {
                const t = sys.time.monotonicNs();
                if (t - a.last_click < double_click_ns) {
                    a.toggleFullscreen();
                    a.player.setPaused(!a.player.paused()); // undo the first click's toggle
                } else {
                    a.player.setPaused(!a.player.paused());
                }
                a.last_click = t;
                a.poke();
            },
            .key => |k| if (k.pressed) {
                switch (k.keysym) {
                    ' ' => if (!k.repeat) a.player.setPaused(!a.player.paused()),
                    // Held keys repeat: repeats scrub (keyframe landings, coalesced).
                    0xff51 => a.seekBy(-5, if (k.repeat) .scrub else .auto), // Left
                    0xff53 => a.seekBy(5, if (k.repeat) .scrub else .auto), // Right
                    0xff52 => a.seekBy(60, if (k.repeat) .scrub else .auto), // Up
                    0xff54 => a.seekBy(-60, if (k.repeat) .scrub else .auto), // Down
                    'f' => if (!k.repeat) a.toggleFullscreen(),
                    'd' => if (!k.repeat) {
                        a.page = switch (a.page) {
                            .hidden => .playback,
                            .playback => .gpu,
                            .gpu => .shaders,
                            .shaders => .hidden,
                        };
                    },
                    '+', '=' => {
                        a.volume = @min(2, a.volume + 0.1);
                        a.player.setVolume(a.volume);
                    },
                    '-' => {
                        a.volume = @max(0, a.volume - 0.1);
                        a.player.setVolume(a.volume);
                    },
                    'q', 0xff1b => if (!k.repeat) {
                        a.quit = true;
                    },
                    else => {},
                }
                a.poke();
            },
            else => {},
        }
    }

    /// Press on the bar seeks there and starts a drag: moving scrubs (anywhere in
    /// the window), releasing lands exactly where it let go.
    fn inputBar(ctx: *anyopaque, e: scene.Event) void {
        const a: *App = @ptrCast(@alignCast(ctx));
        switch (e) {
            .pointer_motion => |m| a.moved(m.tx, m.ty),
            .pointer_button => |b| if (b.button == 272) {
                if (b.pressed) {
                    a.dragging = true;
                    a.seekToPointer(.scrub);
                } else a.released();
            },
            .key => inputAll(ctx, e),
            else => {},
        }
    }

    fn prepareText(ctx: *anyopaque, _: vk.CommandBufferProxy, vt: scene.ViewTarget) void {
        const a: *App = @ptrCast(@alignCast(ctx));
        if (a.font_scale != vt.scale120) {
            a.font.deinit();
            a.font = text.Font.init(&a.lib, fonts.inter_regular, 16 * vt.scale120 / 120);
            a.font_scale = vt.scale120;
        }
    }

    /// Visual debugger: the Player state machine, the pipeline stages colored by
    /// health, a media-time timeline around the audio clock, and rolling graphs. When
    /// the picture freezes, the red box / flat line shows which stage stopped.
    fn renderDebug(ctx: *anyopaque, cmd: vk.CommandBufferProxy, vt: scene.ViewTarget) void {
        const a: *App = @ptrCast(@alignCast(ctx));
        const p = a.player;
        const v = p.view;
        const vs = p.video;
        const g = scene.Painter.init(&a.dbg_quads, vt);
        const k = g.k;
        const ms = std.time.ns_per_ms;
        const now = sys.time.monotonicNs();
        const W = dbg_w - 16;
        const D = struct {
            a: *App,
            vt: scene.ViewTarget,
            k: f32,
            fn label(d: @This(), x: f32, y: f32, color: [4]f32, comptime f: []const u8, args: anytype) void {
                var buf: [96]u8 = undefined;
                const s = std.fmt.bufPrint(&buf, f, args) catch return;
                const r = d.a.font.shape(d.a.rt.gpa, s) catch return;
                defer r.deinit(d.a.rt.gpa);
                text.draw.run(&d.a.dbg_quads, &d.a.atlas, &d.a.font, r, x * d.k, y * d.k + d.a.font.ascent(), color) catch {};
            }
            /// Width of the text in overlay units.
            fn width(d: @This(), comptime f: []const u8, args: anytype) f32 {
                var buf: [96]u8 = undefined;
                const s = std.fmt.bufPrint(&buf, f, args) catch return 0;
                const r = d.a.font.shape(d.a.rt.gpa, s) catch return 0;
                defer r.deinit(d.a.rt.gpa);
                return r.advance / d.k;
            }
        };
        const d: D = .{ .a = a, .vt = vt, .k = k };
        const white = [4]f32{ 0.92, 0.92, 0.95, 1 };
        const dim = [4]f32{ 0.55, 0.57, 0.62, 1 };
        const dark = [4]f32{ 0.07, 0.07, 0.09, 1 };
        const green = [4]f32{ 0.25, 0.75, 0.4, 1 };
        const amber = [4]f32{ 0.95, 0.7, 0.15, 1 };
        const red = [4]f32{ 0.9, 0.25, 0.25, 1 };
        const blue = [4]f32{ 0.3, 0.55, 0.95, 1 };
        const off = [4]f32{ 0.18, 0.19, 0.22, 1 };

        const db = &a.dbg;
        const tx: f32 = 8;
        // ── page tabs (D cycles) ──────────────────────────────────
        var y: f32 = 8;
        {
            var x: f32 = 8;
            inline for (.{ Page.playback, Page.gpu, Page.shaders }) |pg| {
                const on = a.page == pg;
                const w = d.width("{t}", .{pg}) + 16;
                g.rect(x, y - 2, w, 22, if (on) blue else off);
                d.label(x + 8, y, if (on) dark else dim, "{t}", .{pg});
                x += w + 6;
            }
            d.label(x + 6, y, dim, "D: next page", .{});
        }
        y += 32;

        if (a.page == .playback) {
            // ── state machine ─────────────────────────────────────────
            d.label(8, y, dim, "player", .{});
            const states = [_][]const u8{ "landing", "playing", "paused", "ended" };
            const cur = @backingInt(p.state);
            for (states, 0..) |name, i| {
                const x = 70 + @as(f32, @floatFromInt(i)) * 118;
                const on = i == cur;
                g.rect(x, y - 2, 108, 22, if (on) (if (i == 0) amber else if (i == 1) green else blue) else off);
                d.label(x + 8, y, if (on) dark else dim, "{s}", .{name});
            }
            y += 34;

            // ── pipeline stages ───────────────────────────────────────
            const box_w: f32 = 108;
            const col_x = struct {
                fn f(i: usize) f32 {
                    return 70 + @as(f32, @floatFromInt(i)) * 118;
                }
            }.f;
            d.label(8, y, dim, "pipe", .{});
            const decode_col = if (now < db.decode_red_until) red else if (vs.awaiting != null) amber else if (v.queue.full()) off else green;
            const queue_col = if (v.queue.len == 0) red else if (v.queue.len < 3) amber else green;
            const present_col = if (now < db.present_red_until) red else green;
            const boxes = [_]struct { name: []const u8, col: [4]f32, rate: f32 }{
                .{ .name = "decode", .col = decode_col, .rate = db.rates[0] },
                .{ .name = "queue", .col = queue_col, .rate = -1 },
                .{ .name = "draw", .col = off, .rate = db.rates[1] },
                .{ .name = "present", .col = present_col, .rate = db.rates[2] },
            };
            const fps: f32 = if (v.queue.fps_ns > 0) 1e9 / @as(f32, @floatFromInt(v.queue.fps_ns)) else 60;
            for (boxes, 0..) |bx, i| {
                const x = col_x(i);
                g.rect(x, y - 2, box_w, 22, off);
                if (i == 1) {
                    // queue: its 8 slots fill the box
                    for (0..media_slots) |si| g.rect(x + 2 + @as(f32, @floatFromInt(si)) * 13, y + 1, 11, 16, if (si < v.queue.len) blue else .{ 0.25, 0.26, 0.3, 1 });
                } else if (bx.col[0] == red[0] and bx.col[1] == red[1]) {
                    g.rect(x, y - 2, box_w, 22, red);
                } else if (p.state == .playing) {
                    // throughput vs the source frame rate: a full box keeps up
                    const frac = std.math.clamp(bx.rate / fps, 0, 1);
                    g.rect(x, y - 2, box_w * frac, 22, if (frac > 0.95) .{ 0.2, 0.5, 0.3, 1 } else if (frac > 0.7) amber else red);
                }
                if (i < boxes.len - 1) g.rect(x + box_w, y + 8, 10, 2, dim);
                if (i != 1) d.label(x + 6, y, white, "{s}", .{bx.name});
                if (i == 1) d.label(x + 2, y + 24, dim, "{d}/8 slots", .{v.queue.len}) else d.label(x + 2, y + 24, dim, "{d:.0} / {d:.0} fps", .{ bx.rate, fps });
            }
            y += 48;
            // vsync outcomes over the last second (why a vsync did or didn't draw)
            {
                d.label(8, y, dim, "vsync", .{});
                const shares = db.planShares();
                var px: f32 = 70;
                const total_w: f32 = 4 * 118 - 10;
                for (shares, 0..) |sh, pi| if (sh > 0.005) {
                    const w = sh * total_w;
                    g.rect(px, y - 2, w, 20, planColor(@fromBackingInt(@intCast(pi)), green, amber, red, blue, off));
                    if (w > 70) d.label(px + 4, y, dark, "{s} {d:.0}%", .{ @tagName(@as(rtm.Video.Plan, @fromBackingInt(@intCast(pi)))), sh * 100 });
                    px += w;
                };
            }
            y += 30;

            // ── timeline: where the queued frames sit relative to the audio clock ──
            const clock_now = if (vs.clock) |c| c.at(c.ctx, now) else null;
            const span: i64 = 1000 * ms; // −500 … +500 ms
            const th: f32 = 26;
            d.label(8, y, dim, "frames vs audio clock  (−500 … +500 ms)", .{});
            y += 20;
            g.rect(tx, y, W, th, off);
            g.rect(tx + W / 2 - 1, y - 3, 2, th + 6, if (clock_now != null) white else red);
            if (clock_now) |c| {
                const X = struct {
                    fn at(t: i64, c0: i64, sp: i64, x0: f32, w: f32) f32 {
                        return x0 + w * std.math.clamp(0.5 + @as(f32, @floatFromInt(t - c0)) / @as(f32, @floatFromInt(sp)), 0, 1);
                    }
                };
                if (v.queue.len > 0) {
                    // Queue as one band (stable to read), drawn frame as a marker.
                    const x0 = X.at(v.queue.entries[0].pts, c, span, tx, W);
                    const x1 = X.at(v.queue.entries[v.queue.len - 1].pts, c, span, tx, W);
                    g.rect(x0, y + 5, @max(3, x1 - x0), th - 10, blue);
                }
                if (v.last_drawn) |t| g.rect(X.at(t, c, span, tx, W) - 2, y, 4, th, green);
                const lead = db.recent(3) orelse 0;
                y += th + 4;
                var lx: f32 = 8;
                d.label(lx, y, blue, "queued ~{d:.0} ms ahead", .{@round(lead / 10) * 10});
                lx += d.width("queued ~{d:.0} ms ahead", .{@round(lead / 10) * 10}) + 20;
                d.label(lx, y, green, "on screen", .{});
                lx += d.width("on screen", .{}) + 20;
                const secs: u64 = @intCast(@max(0, @divTrunc(c, std.time.ns_per_s)));
                d.label(lx, y, white, "audio clock {d}:{d:0>2}", .{ secs / 60, secs % 60 });
            } else {
                y += th + 4;
                d.label(8, y, red, "audio clock not running", .{});
            }
            y += 26;
        }

        // ── graphs: 15 s, 100 ms buckets (band = min…max, line = mean) ──
        const Graph = struct { title: []const u8, stat: usize, height: f32, signed: bool, scale: f32, unit: []const u8, warn: f32 };
        const playback_graphs = [_]Graph{
            .{ .title = "video − audio", .stat = 0, .height = 50, .signed = true, .scale = 50, .unit = "ms", .warn = 17 },
            .{ .title = "audio queued", .stat = 1, .height = 30, .signed = false, .scale = 600, .unit = "ms", .warn = -1 },
            .{ .title = "frame queue", .stat = 2, .height = 30, .signed = false, .scale = 8, .unit = "", .warn = -1 },
        };
        // GPU time per submission (timestamp queries); warn past half a 60 Hz frame.
        const gpu_graphs = [_]Graph{
            .{ .title = "gpu time: draw", .stat = 4, .height = 36, .signed = false, .scale = 4, .unit = "ms", .warn = 8 },
            .{ .title = "gpu time: decode + convert", .stat = 5, .height = 36, .signed = false, .scale = 4, .unit = "ms", .warn = 8 },
        };
        const graphs: []const Graph = switch (a.page) {
            .playback => &playback_graphs,
            .gpu => &gpu_graphs,
            else => &.{},
        };
        const bw = W / @as(f32, Dbg.n_buckets);
        for (graphs) |gr| {
            const gi = gr.stat;
            d.label(8, y, dim, "{s}", .{gr.title});
            if (db.recent(gi)) |m| d.label(W - 80, y, white, "{d:.2} {s}", .{ m, gr.unit });
            d.label(W / 2 - 20, y, dim, "15 s", .{});
            y += 20;
            g.rect(tx, y, W, gr.height, off);
            const full = if (gr.signed) gr.height / 2 else gr.height;
            const base = y + full;
            const Y = struct {
                fn at(val: f32, b0: f32, f: f32, sc: f32) f32 {
                    return b0 - std.math.clamp(val / sc, -1, 1) * f;
                }
            };
            if (gr.signed) g.rect(tx, base, W, 1, dim);
            for (0..Dbg.n_buckets) |i| {
                const bk = db.back(Dbg.n_buckets - 1 - i) orelse continue;
                const x = tx + @as(f32, @floatFromInt(i)) * bw;
                if (gi == 0 and bk.clock_down) {
                    g.rect(x, y, bw, gr.height, .{ 0.4, 0.12, 0.12, 1 });
                    continue;
                }
                const stt = bk.stats[gi];
                const m = stt.mean() orelse continue;
                const hi = Y.at(stt.max, base, full, gr.scale);
                const lo = Y.at(stt.min, base, full, gr.scale);
                const bad = gr.warn > 0 and @abs(m) > gr.warn;
                g.rect(x, hi, @max(1, bw), @max(1, lo - hi), if (bad) .{ 0.45, 0.33, 0.1, 1 } else .{ 0.2, 0.3, 0.48, 1 });
                g.rect(x, Y.at(m, base, full, gr.scale) - 1, @max(1, bw), 2, if (bad) amber else blue);
            }
            y += gr.height + 8;
        }
        // ── gpu: every owner's numbers (memory, arenas, registry, heap, rings) ──
        if (db.gpu) |gs| {
            const mib = 1024.0 * 1024.0;
            const MiB = struct {
                fn f(b: u64) f32 {
                    return @as(f32, @floatFromInt(b)) / mib;
                }
            }.f;
            const Bar = struct {
                fn draw(gg: scene.Painter, x: f32, yy: f32, w: f32, frac: f32, col: [4]f32, bg: [4]f32) void {
                    gg.rect(x, yy, w, 14, bg);
                    gg.rect(x, yy, w * std.math.clamp(frac, 0, 1), 14, col);
                }
            };
            const gap: f32 = 10;
            const row_labels = [_][]const u8{ "vram", "image blocks", "arena storage", "arena device", "arena heap", "descriptors", "upload (draw)", "upload (decode)", "resources" };
            var key_w: f32 = 0;
            for (row_labels) |l| key_w = @max(key_w, d.width("{s}", .{l}));
            const bar_x: f32 = 8 + key_w + gap;
            const bar_w: f32 = 90;
            const val_x = bar_x + bar_w + gap;
            const fill = struct {
                fn col(f: f32, ok: [4]f32, warn: [4]f32, bad: [4]f32) [4]f32 {
                    return if (f > 0.9) bad else if (f > 0.7) warn else ok;
                }
            }.col;
            const c = gs.ctx;
            if (a.page == .gpu) {
                // VRAM: ours vs the driver's budget for us, on the card's total
                const vf = @as(f32, @floatFromInt(c.vram_usage)) / @as(f32, @floatFromInt(@max(1, c.vram_budget)));
                d.label(8, y, white, "vram", .{});
                Bar.draw(g, bar_x, y + 2, bar_w, vf, fill(vf, green, amber, red), off);
                d.label(val_x, y, white, "{d:.0} / {d:.0} MiB  (card {d:.0})", .{ MiB(c.vram_usage), MiB(c.vram_budget), MiB(c.vram_size) });
                y += 18;
                // allocations by memory kind, laid out one after another
                {
                    var x: f32 = 8;
                    inline for (.{ "device", "mapped", "dmabuf", "imported" }) |name| {
                        const st = c.memory.get(@field(gpu.Memory.Kind, name));
                        d.label(x, y, if (st.count > 0) white else dim, "{s}: {d} · {d:.0} MiB", .{ name, st.count, MiB(st.bytes) });
                        x += d.width("{s}: {d} · {d:.0} MiB", .{ name, st.count, MiB(st.bytes) }) + 16;
                    }
                }
                y += 20;
                // image memory: shared blocks vs what the driver wanted dedicated
                {
                    const im = c.images;
                    const f = @as(f32, @floatFromInt(im.used)) / @as(f32, @floatFromInt(@max(1, im.reserved)));
                    d.label(8, y, white, "image blocks", .{});
                    Bar.draw(g, bar_x, y + 2, bar_w, f, blue, off);
                    d.label(val_x, y, white, "{d} images {d:.1}/{d:.0}M in {d} blocks  {d} dedicated", .{ im.images, MiB(im.used), MiB(im.reserved), im.blocks, im.dedicated_images });
                    y += 18;
                }
                // megabuffer classes: used of reserved, fragmentation
                inline for (.{ .{ "storage", "arena storage" }, .{ "device", "arena device" }, .{ "descriptor_heap", "arena heap" } }) |cl| {
                    const a_ = c.arena.get(@field(gpu.Arena.Class, cl[0]));
                    const f = @as(f32, @floatFromInt(a_.used)) / @as(f32, @floatFromInt(@max(1, a_.reserved)));
                    const tone = if (a_.blocks > 0) white else dim;
                    d.label(8, y, tone, cl[1], .{});
                    Bar.draw(g, bar_x, y + 2, bar_w, f, blue, off);
                    if (a_.blocks > 0)
                        d.label(val_x, y, tone, "{d:.1}/{d:.0}M  {d} live  {d} holes  max {d:.0}M", .{ MiB(a_.used), MiB(a_.reserved), a_.slices, a_.free_ranges, MiB(a_.largest_free) })
                    else
                        d.label(val_x, y, tone, "no blocks", .{});
                    y += 18;
                }
                // descriptor heap slots
                {
                    const f = @as(f32, @floatFromInt(gs.heap.slots)) / @as(f32, @floatFromInt(gs.heap.capacity));
                    d.label(8, y, white, "descriptors", .{});
                    Bar.draw(g, bar_x, y + 2, bar_w, f, fill(f, green, amber, red), off);
                    d.label(val_x, y, white, "{d} / {d} slots  ({d} descriptors)", .{ gs.heap.slots, gs.heap.capacity, gs.heap.descriptors });
                    y += 18;
                }
                // upload rings: bytes the GPU hasn't passed yet; stalls = waited for space
                inline for (.{ .{ "upload (draw)", gs.ring }, .{ "upload (decode)", gs.decode_ring } }) |r| {
                    const st = r[1];
                    const f = if (st.capacity == 0) 0 else @as(f32, @floatFromInt(st.in_flight)) / @as(f32, @floatFromInt(st.capacity));
                    d.label(8, y, if (st.capacity > 0) white else dim, r[0], .{});
                    Bar.draw(g, bar_x, y + 2, bar_w, f, fill(f, green, amber, red), off);
                    if (st.capacity == 0)
                        d.label(val_x, y, dim, "unused (no uploads yet)", .{})
                    else
                        d.label(val_x, y, if (st.stalls > 0) amber else white, "{d:.0} KiB / {d:.0}M in flight  {d} stalls", .{ @as(f32, @floatFromInt(st.in_flight)) / 1024, MiB(st.capacity), st.stalls });
                    y += 18;
                }
                // the registry and the removal queue
                const live = c.resources.live;
                d.label(8, y, white, "resources", .{});
                d.label(bar_x, y, white, "{d} images {d:.0}M   {d} buffers {d:.1}M   {d} retiring", .{ live.get(.image), MiB(c.resources.image_bytes), live.get(.buffer), MiB(c.resources.buffer_bytes), c.retire_pending });
                y += 18;
                d.label(bar_x, y, dim, "{d} shaders  {d} timelines  {d} semaphores  {d} ycbcr  {d} cmd pools", .{ live.get(.shader), live.get(.timeline), live.get(.semaphore), live.get(.ycbcr), live.get(.command_pool) });
                y += 26;
            }
            if (a.page == .shaders) {
                // shaders: one row per distinct shader (instances counted), columns placed
                // after their widest cell
                const Row = struct { e: *const gpu.Shaders.Entry, n: u32 };
                var rows: [16]Row = undefined;
                var nr: usize = 0;
                for (gs.shaders[0..gs.n_shaders]) |*e| {
                    const seen = for (rows[0..nr]) |*r| {
                        if (std.mem.eql(u8, r.e.info.name, e.info.name)) break r;
                    } else null;
                    if (seen) |r| r.n += 1 else {
                        rows[nr] = .{ .e = e, .n = 1 };
                        nr += 1;
                    }
                }
                var name_w = d.width("shaders", .{});
                for (rows[0..nr]) |r| name_w = @max(name_w, d.width("{s} ×{d}", .{ r.e.info.name, r.n }));
                const cx = [_]f32{ 8, 8 + name_w + gap };
                const regs_x = cx[1];
                const occ_x = regs_x + d.width("regs", .{}) + gap;
                const occ_bar: f32 = 60;
                const shared_x = occ_x + occ_bar + d.width("48/48", .{}) + 2 * gap;
                const stack_x = shared_x + d.width("shared", .{}) + gap;
                const code_x = stack_x + d.width("stack", .{}) + gap;
                d.label(cx[0], y, dim, "shaders", .{});
                d.label(regs_x, y, dim, "regs", .{});
                d.label(occ_x, y, dim, "occupancy", .{});
                d.label(shared_x, y, dim, "shared", .{});
                d.label(stack_x, y, dim, "stack", .{});
                d.label(code_x, y, dim, "code", .{});
                y += 18;
                for (rows[0..nr]) |r| {
                    const e = r.e;
                    if (r.n > 1) d.label(cx[0], y, white, "{s} ×{d}", .{ e.info.name, r.n }) else d.label(cx[0], y, white, "{s}", .{e.info.name});
                    if (e.get("Register Count")) |val| d.label(regs_x, y, white, "{d:.0}", .{val});
                    if (e.warpsByRegisters()) |w| {
                        const f = @as(f32, @floatFromInt(w)) / 48;
                        Bar.draw(g, occ_x, y + 2, occ_bar, f, if (f >= 0.5) green else if (f >= 0.25) amber else red, off);
                        d.label(occ_x + occ_bar + 6, y, white, "{d}/48", .{w});
                    }
                    if (e.get("Shared Memory Size")) |val| d.label(shared_x, y, if (val > 0) white else dim, "{d:.0}", .{val}) else d.label(shared_x, y, dim, "–", .{});
                    if (e.get("Stack Size")) |val| d.label(stack_x, y, if (val > 0) amber else dim, "{d:.0}", .{val});
                    if (e.get("Binary Size")) |val| d.label(code_x, y, dim, "{d:.1}K", .{val / 1024});
                    y += 18;
                }
            }
            y += 8;
        }

        // ── events ───────────────────────────────────────────────
        if (a.page == .playback) {
            d.label(8, y, dim, "events", .{});
            y += 20;
            const ne = @min(db.n_events, db.events.len);
            for (0..ne) |i| {
                const e = &db.events[(db.n_events - 1 - i) % db.events.len];
                const ago = @as(f32, @floatFromInt(now - e.at)) / 1e9;
                d.label(8, y, dim, "{d:>5.1} s ago", .{ago});
                d.label(100, y, if (ago < 3) white else dim, "{s}", .{e.text[0..e.len]});
                y += 18;
            }
        }
        a.dbg_content_h = y + 8;
        a.dbg_quads.draw(cmd, vt.rec, vt.area) catch |e| std.log.err("debug draw: {t}", .{e});
    }

    fn planColor(p: rtm.Video.Plan, green: [4]f32, amber: [4]f32, red: [4]f32, blue: [4]f32, off: [4]f32) [4]f32 {
        return switch (p) {
            .drew => green,
            .not_due_yet, .same_target, .holding => .{ off[0] + 0.12, off[1] + 0.12, off[2] + 0.14, 1 },
            .seeking => amber,
            .clock_not_running, .waiting_frames => red,
            .finished => blue,
        };
    }

    fn renderText(ctx: *anyopaque, cmd: vk.CommandBufferProxy, vt: scene.ViewTarget) void {
        const a: *App = @ptrCast(@alignCast(ctx));
        var buf: [128]u8 = undefined;
        const pos = @divTrunc(a.player.position(), std.time.ns_per_s);
        const dur = @divTrunc(a.player.duration(), std.time.ns_per_s);
        const s = std.fmt.bufPrint(&buf, "{s}  {d}:{d:0>2} / {d}:{d:0>2}    vol {d}%", .{
            if (a.player.paused()) "paused" else "",
            @divTrunc(pos, 60),
            @mod(pos, 60),
            @divTrunc(dur, 60),
            @mod(dur, 60),
            @as(u32, @intFromFloat(@round(a.volume * 100))),
        }) catch return;
        const r = a.font.shape(a.rt.gpa, s) catch return;
        defer r.deinit(a.rt.gpa);
        text.draw.run(&a.quads, &a.atlas, &a.font, r, 0, a.font.ascent(), .{ 1, 1, 1, 1 }) catch return;
        a.quads.draw(cmd, vt.rec, vt.area) catch |e| std.log.err("text draw: {t}", .{e});
    }
};

pub const std_options = sys.log.options;

pub fn main(init: std.process.Init) !u8 {
    const gpa = init.gpa;
    const Args = struct {
        pub const about = "nurnami-play — a video player on the nurnami runtime (space pause, arrows seek, F fullscreen, D debug overlay, Q quit)";
        pub const positional = .{"file"};
        pub const help = .{ .file = "media file to play", .debug = "start with the debug overlay" };
        file: [:0]const u8,
        debug: bool = false,
    };
    const args = sys.cli.parse(Args, try init.minimal.args.toSlice(init.arena.allocator())) orelse return sys.cli.exitCode();
    const debug = args.debug;
    const rt = try rtm.Runtime.create(gpa);
    defer rt.destroy();
    const dev = rt.preferredDevice();

    var a: App = undefined;
    a = .{ .rt = rt, .win = undefined, .player = undefined, .osd = undefined, .lib = text.Font.Library.init(), .font = undefined, .atlas = undefined, .quads = undefined, .dbg_quads = undefined };
    defer a.lib.deinit();
    a.font = text.Font.init(&a.lib, fonts.inter_regular, 16);
    defer a.font.deinit();
    a.atlas = try text.Atlas.init(gpa);
    defer a.atlas.deinit();
    a.quads = try gpu.Quads.init(&dev.ctx, &dev.heap);
    defer a.quads.deinit();
    a.dbg_quads = try gpu.Quads.init(&dev.ctx, &dev.heap);
    defer a.dbg_quads.deinit();

    // Layout trees outlive the layers bound to them (freed after the window's tree).
    // The window centers its flex items (the letterboxed video).
    a.win_layout = flex.Node.init(.{ .justify = .center, .align_items = .center });
    defer a.win_layout.deinit();
    a.osd_layout = flex.Node.init(.{ .justify = .end });
    defer a.osd_layout.deinit();
    a.win = try rtm.Window.create(rt, "nurnami-play", .{ .width = 1280, .height = 720, .content = .{ .solid = .{ 0, 0, 0, 1 } } });
    defer a.win.destroy(); // also destroys the player and the OSD (they live in its tree)
    a.win.wl_window.setTitle(try std.fmt.allocPrintSentinel(init.arena.allocator(), "{s}", .{std.fs.path.basename(args.file)}, 0));
    a.win.root.layout = a.win_layout;
    a.player = try rtm.Player.create(rt, a.win.root, .{ .path = args.file, .width = 1280, .height = 720, .looping = false, .letterbox = a.win_layout });
    const osd_node = flex.Node.init(.{ .absolute = true, .inset = .{ .left = 0, .top = 0, .right = 0, .bottom = 0 } });
    a.win_layout.add(osd_node);
    a.osd = try a.win.root.addChild(.{ .width = 1280, .height = 720, .node = osd_node, .content = .{ .views = .{ .background = .{ 0, 0, 0, 0 } } } });
    a.page = if (debug) .playback else .hidden;
    try a.setupOsd();
    a.poke();

    while (!a.win.shouldClose() and !a.quit and !rt.stopRequested() and !a.player.finished()) {
        a.update();
        if (a.page != .hidden) a.dbg.sample(a.player);
        try rt.tick();
    }
    dev.ctx.device.deviceWaitIdle() catch {}; // text resources outlive the frames using them
    return 0;
}
