//! The debug overlay: a model of what playback is doing, aggregated to read at
//! human speed, and its pages (playback · gpu · shaders; D cycles).
//!   * graphs: 100 ms buckets (min/max band + mean) over the last 15 s;
//!   * counters: rates per second over a 1 s window, refreshed twice a second;
//!   * the plan box: what share of the last second's vsyncs each outcome took;
//!   * stage health: a stall turns a box red and keeps it red for 2 s.
const Debug = @This();
const std = @import("std");
const rtm = @import("runtime");
const G = rtm.gpu;
const lui = @import("ui");
const Ui = lui.Ui;
const M = lui.Modifier;
const w = lui.widgets;
const sys = rtm.sys;
const vk = G.vk;
const icons = @import("icons");

pub const Page = enum { hidden, playback, gpu, shaders, frame };
pub const panel_width: f32 = 560;

/// What the panel reads: this model and the player it watches.
const Ctx = struct { dbg: *Debug, player: *rtm.Player };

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
    ctx: G.Context.Stats,
    heap: G.Heap.Stats,
    ring: G.Recorder.RingStats,
    decode_ring: G.Recorder.RingStats,
    /// Live shaders with driver statistics (copied: the registry may change).
    shaders: [16]G.Shaders.Entry = undefined,
    n_shaders: usize = 0,
};
/// stats: 0 video−audio, 1 audio queued, 2 frame queue, 3 queue lead,
/// 4 GPU ms per draw submission, 5 GPU ms per decode/convert submission.
const Bucket = struct { stats: [6]Stat = @splat(.{}), plans: [n_plans]u16 = @splat(0), clock_down: bool = false };

page: Page = .hidden,
/// Frame capture: requested → recording (until a drawn frame was submitted, at
/// most 1 s) → stored in `frame`.
capture: enum { idle, requested, recording } = .idle,
capture_since: i64 = 0,

hist: [n_buckets]Bucket = @splat(.{}),
count: usize = 0,
cur: Bucket = .{},
bucket_start: i64 = 0,

// rates (per second), refreshed every 500 ms
rate_at: i64 = 0,
rate_base: [3]u64 = @splat(0),
rates: [3]f32 = @splat(0),
/// The last frame capture (gpu.Trace), shader names at capture time, selection.
frame: ?G.Trace.Frame = null,
shader_names: std.ArrayList(struct { handle: vk.ShaderEXT, name: []const u8 }) = .empty,
selected: ?usize = null,

/// GPU command counters (gpu.Trace) per second, over the same window.
cmd_base: G.Trace.Snapshot = .initFill(0),
cmd_rates: std.EnumArray(G.Trace.Kind, f32) = .initFill(0),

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

fn event(d: *Debug, now: i64, comptime f: []const u8, args: anytype) void {
    var e: Event = .{ .at = now, .len = 0, .text = undefined };
    const t = std.fmt.bufPrint(&e.text, f, args) catch e.text[0..0];
    e.len = @intCast(t.len);
    d.events[d.n_events % d.events.len] = e;
    d.n_events += 1;
}

fn eventsTick(d: *Debug, p: *rtm.Player, now: i64, clock_ok: bool) void {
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

/// The page shown (hidden: the overlay is off).
pub fn nextPage(d: *Debug) void {
    d.page = switch (d.page) {
        .hidden => .playback,
        .playback => .gpu,
        .gpu => .shaders,
        .shaders => .frame,
        .frame => .hidden,
    };
}

/// Record every command of the next displayed frame (the frame page shows it).
pub fn requestCapture(d: *Debug) void {
    d.capture = .requested;
    d.page = .frame;
}

/// Per frame, before the runtime ticks: sample `p` while shown, and run a frame
/// capture. A capture covers one displayed frame: from the request until a
/// submission carrying a render pass went out (ticks without drawing just wait),
/// capped at 1 s so a paused, undrawn window still ends it.
pub fn update(d: *Debug, rt: *rtm.Runtime, p: *rtm.Player) !void {
    if (d.page != .hidden) d.sample(p);
    switch (d.capture) {
        .idle => {},
        .requested => {
            G.Trace.beginCapture();
            d.capture = .recording;
            d.capture_since = sys.time.monotonicNs();
        },
        .recording => if (G.Trace.capturedFrame() or sys.time.monotonicNs() - d.capture_since > std.time.ns_per_s) {
            d.capture = .idle;
            const f = try G.Trace.endCapture(rt.gpa);
            d.setFrame(rt.gpa, f, &p.video.device.ctx);
        } else rt.loop.wakeAt(sys.time.monotonicNs() + 4 * std.time.ns_per_ms),
    }
}

/// The overlay (when a page is shown), its top `top` px below the window's top.
pub fn content(d: *Debug, u: *Ui, p: *rtm.Player, top: f32) void {
    if (d.page == .hidden) return;
    panelView(u, .{ .dbg = d, .player = p }, top);
}

fn setFrame(d: *Debug, gpa: std.mem.Allocator, f: G.Trace.Frame, ctx: *const G.Context) void {
    if (d.frame) |old| G.Trace.freeFrame(gpa, old);
    d.frame = f;
    d.selected = null;
    d.shader_names.clearRetainingCapacity();
    const all = ctx.resources.shaders(gpa) catch return;
    defer gpa.free(all);
    for (all) |e| d.shader_names.append(gpa, .{ .handle = e.handle, .name = e.info.name }) catch {};
}

pub fn deinit(d: *Debug, gpa: std.mem.Allocator) void {
    if (d.frame) |f| G.Trace.freeFrame(gpa, f);
    d.shader_names.deinit(gpa);
}

fn shaderName(d: *const Debug, h: vk.ShaderEXT) []const u8 {
    for (d.shader_names.items) |e| if (e.handle == h) return e.name;
    return "?";
}

pub fn sample(d: *Debug, p: *rtm.Player) void {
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

    const counters = [3]u64{ vs.source.decoded.load(.monotonic), v.shown, v.layer.?.tracker.presented };
    if (now - d.rate_at >= 500 * std.time.ns_per_ms) {
        const dt = @as(f32, @floatFromInt(now - d.rate_at)) / 1e9;
        const cmds = G.Trace.snapshot();
        if (d.rate_at != 0) for (std.meta.tags(G.Trace.Kind)) |k| d.cmd_rates.set(k, @as(f32, @floatFromInt(cmds.get(k) - d.cmd_base.get(k))) / dt);
        d.cmd_base = cmds;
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
fn back(d: *const Debug, i: usize) ?*const Bucket {
    if (i >= @min(d.count, n_buckets)) return null;
    return &d.hist[(d.count - 1 - i) % n_buckets];
}

/// Plan shares over the last second.
fn planShares(d: *const Debug) [n_plans]f32 {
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
fn recent(d: *const Debug, which: usize) ?f32 {
    var sum: f32 = 0;
    var n: u32 = 0;
    for (0..10) |i| if (d.back(i)) |b| {
        sum += b.stats[which].sum;
        n += b.stats[which].n;
    };
    return if (n == 0) null else sum / @as(f32, @floatFromInt(n));
}

/// Visual debugger, composed with lib/ui: the Player state machine, the pipeline
/// stages colored by health, a media-time timeline around the audio clock, rolling
/// graphs, GPU numbers and shader statistics (pages: playback · gpu · shaders; the
/// tabs are clickable, D cycles). When the picture freezes, the red box / flat line
/// shows which stage stopped.
fn panelView(u: *Ui, a: Ctx, top: f32) void {
    // Below the title line.
    const dock = u.box(M.init().fillMaxSize().padding(.{ .left = 8, .top = top, .right = 8, .bottom = 8 }), .{});
    defer dock.end();
    // Scrolls (wheel / its bar) when taller than the window; clipped to its corners.
    const panel = u.scrollColumn(M.init().width(panel_width).background(.{ 0.09, 0.095, 0.11, 0.95 }).rounded(12).padding(.all(10)).shadow(10), .{ .spacing = 10 });
    defer panel.end();
    header(u, a);
    const fa = u.frameAllocator();
    switch (a.dbg.page) {
        .hidden => {},
        .playback => {
            playbackTiles(u, a);
            {
                const c = w.card(u, M.init().fillMaxWidth(), icons.workflow, "Pipeline", "throughput vs the source rate");
                defer c.end();
                stateRow(u, a);
                pipeRow(u, a);
                vsyncRow(u, a);
            }
            {
                const c = w.card(u, M.init().fillMaxWidth(), icons.@"audio-waveform", "A/V sync", "video frames vs the audio you hear");
                defer c.end();
                timeline(u, a);
            }
            {
                const c = w.card(u, M.init().fillMaxWidth(), icons.@"chart-line", "Last 15 s", "band min…max · line mean");
                defer c.end();
                graphs(u, a, &playback_graphs);
            }
            {
                const c = w.card(u, M.init().fillMaxWidth(), icons.@"scroll-text", "Events", null);
                defer c.end();
                eventList(u, a);
            }
        },
        .gpu => {
            gpuTiles(u, a);
            {
                const c = w.card(u, M.init().fillMaxWidth(), icons.timer, "GPU time per submission", "timestamp queries");
                defer c.end();
                graphs(u, a, &gpu_graphs);
            }
            {
                const c = w.card(u, M.init().fillMaxWidth(), icons.@"chart-no-axes-column", "Commands", "gpu.Trace");
                defer c.end();
                commandTable(u, a);
            }
            {
                const c = w.card(u, M.init().fillMaxWidth(), icons.@"memory-stick", "Memory & resources", null);
                defer c.end();
                gpuRows(u, a);
            }
        },
        .shaders => {
            const n = if (a.dbg.gpu) |g| g.n_shaders else 0;
            const c = w.card(u, M.init().fillMaxWidth(), icons.code, "Shaders", std.fmt.allocPrint(fa, "{d} live · driver statistics", .{n}) catch null);
            defer c.end();
            shaderTable(u, a);
        },
        .frame => {
            const c = w.card(u, M.init().fillMaxWidth(), icons.scan, "Frame capture", "every command of one frame, GPU-timed");
            defer c.end();
            frameView(u, a);
        },
    }
}

const pages = [_]Page{ .playback, .gpu, .shaders, .frame };
const page_tabs = [_]w.Tab{
    .{ .icon = icons.activity, .label = "Playback" },
    .{ .icon = icons.cpu, .label = "GPU" },
    .{ .icon = icons.code, .label = "Shaders" },
    .{ .icon = icons.scan, .label = "Frame" },
};

fn header(u: *Ui, a: Ctx) void {
    const r = u.row(M.init().fillMaxWidth(), .{ .spacing = 10 });
    defer r.end();
    const ib = u.box(M.init().size(32, 32).rounded(8).background(.{ 0.98, 0.56, 0.12, 0.18 }), .{ .content_align = .{ .center, .center } });
    _ = u.icon(.{}, icons.bug, 18, u.theme.colors.primary);
    ib.end();
    {
        const t = u.column(M.init().weighted(1), .{});
        defer t.end();
        _ = u.text(.{}, "Debug", .{ .color = white });
        _ = u.text(.{}, "D next page · G capture a frame", .{ .color = dim, .face = .label });
    }
    const cur = std.mem.indexOfScalar(Page, &pages, a.dbg.page) orelse 0;
    if (w.tabBar(u, .{}, &page_tabs, cur)) |i| a.dbg.page = pages[i];
}

fn fmt(u: *Ui, comptime f: []const u8, args: anytype) []const u8 {
    return std.fmt.allocPrint(u.frameAllocator(), f, args) catch "?";
}

fn playbackTiles(u: *Ui, a: Ctx) void {
    const db = a.dbg;
    const r = u.row(M.init().fillMaxWidth(), .{ .spacing = 8 });
    defer r.end();
    const T = M.init().weighted(1);
    const sync = db.recent(0);
    w.statTile(u, T, icons.film, fmt(u, "{d:.0} fps", .{db.rates[0]}), "decoded", blue);
    w.statTile(u, T, icons.monitor, fmt(u, "{d:.0} fps", .{db.rates[2]}), "presented", green);
    w.statTile(u, T, icons.@"audio-waveform", if (sync) |v| fmt(u, "{s}{d:.1} ms", .{ if (v >= 0) "+" else "−", @abs(v) }) else "–", "video − audio", if (sync) |v| (if (@abs(v) > 17) amber else green) else dim);
    w.statTile(u, T, icons.layers, fmt(u, "{d}/{d}", .{ a.player.view.queue.len, rtm.media.FrameQueue.capacity }), "frames queued", purple);
}

fn gpuTiles(u: *Ui, a: Ctx) void {
    const db = a.dbg;
    const r = u.row(M.init().fillMaxWidth(), .{ .spacing = 8 });
    defer r.end();
    const T = M.init().weighted(1);
    const fps = @max(1, db.rates[2]);
    const draw_ms = db.recent(4);
    w.statTile(u, T, icons.paintbrush, if (draw_ms) |v| fmt(u, "{d:.2} ms", .{v}) else "–", "GPU draw", if (draw_ms) |v| (if (v > 8) amber else green) else dim);
    w.statTile(u, T, icons.film, if (db.recent(5)) |v| fmt(u, "{d:.2} ms", .{v}) else "–", "GPU decode", blue);
    w.statTile(u, T, icons.layers, fmt(u, "{d:.0}", .{db.cmd_rates.get(G.Trace.Kind.draws) / fps}), "draws / frame", purple);
    if (db.gpu) |gs| {
        const vf = @as(f32, @floatFromInt(gs.ctx.vram_usage)) / @as(f32, @floatFromInt(@max(1, gs.ctx.vram_budget)));
        w.statTile(u, T, icons.@"memory-stick", fmt(u, "{d:.0}%", .{vf * 100}), "VRAM budget", usage(vf));
    } else w.statTile(u, T, icons.@"memory-stick", "–", "VRAM budget", dim);
}

const white = [4]f32{ 0.92, 0.92, 0.95, 1 };
const dim = [4]f32{ 0.55, 0.57, 0.62, 1 };
const dark = [4]f32{ 0.07, 0.07, 0.09, 1 };
const green = [4]f32{ 0.25, 0.75, 0.4, 1 };
const amber = [4]f32{ 0.95, 0.7, 0.15, 1 };
const red = [4]f32{ 0.9, 0.25, 0.25, 1 };
const blue = [4]f32{ 0.3, 0.55, 0.95, 1 };
const off = [4]f32{ 0.18, 0.19, 0.22, 1 };
const label_w: f32 = 62;

fn label(u: *Ui, s: []const u8) void {
    _ = u.text(M.init().width(label_w), s, .{ .color = dim, .face = .label });
}

fn stateRow(u: *Ui, a: Ctx) void {
    const r = u.row(.{}, .{ .spacing = 8 });
    defer r.end();
    label(u, "player");
    const cur = std.meta.activeTag(a.player.state);
    const states = .{ .{ "landing", icons.loader }, .{ "playing", icons.play }, .{ "paused", icons.pause }, .{ "ended", icons.square } };
    inline for (states, 0..) |st, i| {
        const on = cur == @field(std.meta.Tag(rtm.Player.State), st[0]);
        const col = if (!on) off else if (i == 0) amber else if (i == 1) green else blue;
        _ = w.iconChip(u, M.init().width(104), st[1], st[0], col, if (on) dark else dim);
    }
}

fn pipeRow(u: *Ui, a: Ctx) void {
    const p = a.player;
    const v = p.view;
    const vs = p.video;
    const db = a.dbg;
    const now = sys.time.monotonicNs();
    const r = u.row(.{}, .{ .spacing = 8, .cross = .start });
    defer r.end();
    label(u, "pipe");
    const fps: f32 = if (v.queue.fps_ns > 0) 1e9 / @as(f32, @floatFromInt(v.queue.fps_ns)) else 60;
    const stalled = [_]bool{ now < db.decode_red_until, false, false, now < db.present_red_until };
    const rates = [_]f32{ db.rates[0], 0, db.rates[1], db.rates[2] };
    const stage_icons = [_]Ui.Icon{ icons.film, icons.layers, icons.paintbrush, icons.monitor };
    inline for (.{ "decode", "queue", "draw", "present" }, 0..) |name, i| {
        const col = u.column(M.init().width(108), .{ .spacing = 2 });
        defer col.end();
        if (i == 1) {
            // The frame queue: its slots, filled.
            const slots = u.row(M.init().fillMaxWidth().height(22).background(off).rounded(5).padding(.xy(3, 3)), .{ .spacing = 2 });
            for (0..rtm.media.FrameQueue.capacity) |si| u.spacer(M.init().weighted(1).fillMaxHeight().background(if (si < v.queue.len) blue else .{ 0.25, 0.26, 0.3, 1 }).rounded(2));
            slots.end();
            u.textf(.{}, .{ .color = dim, .face = .label }, "{d}/{d} slots", .{ v.queue.len, rtm.media.FrameQueue.capacity });
        } else {
            const b = u.box(M.init().fillMaxWidth().height(22).background(if (stalled[i]) red else off).rounded(5), .{ .content_align = .{ .start, .center } });
            // Throughput vs the source frame rate: a full box keeps up.
            if (!stalled[i] and p.state == .playing) {
                const frac = std.math.clamp(rates[i] / fps, 0, 1);
                u.spacer(M.init().fillWidth(frac).fillMaxHeight().background(if (frac > 0.95) .{ 0.2, 0.5, 0.3, 1 } else if (frac > 0.7) amber else red).rounded(5).floatingOver());
            }
            {
                const nm = u.row(M.init().margin(.{ .left = 6 }), .{ .spacing = 5 });
                defer nm.end();
                _ = u.icon(.{}, stage_icons[i], 14, white);
                _ = u.text(.{}, name, .{ .color = white, .face = .label });
            }
            b.end();
            u.textf(.{}, .{ .color = dim, .face = .label }, "{d:.0} / {d:.0} fps", .{ rates[i], fps });
        }
        _ = vs;
    }
}

/// Why each vsync did or didn't draw, over the last second: weights = shares.
fn vsyncRow(u: *Ui, a: Ctx) void {
    const r = u.row(M.init().fillMaxWidth(), .{ .spacing = 8 });
    defer r.end();
    label(u, "vsync");
    const bar = u.row(M.init().weighted(1).height(20).background(off).rounded(5), .{});
    defer bar.end();
    for (a.dbg.planShares(), 0..) |sh, pi| if (sh > 0.005) {
        const plan: rtm.Video.Plan = @enumFromInt(pi);
        u.key(pi + 1);
        const seg = u.box(M.init().weighted(sh).fillMaxHeight().background(planColor(plan)), .{ .content_align = .{ .start, .center } });
        defer seg.end();
        if (sh > 0.15) u.textf(M.init().margin(.{ .left = 4 }), .{ .color = dark, .face = .label }, "{t} {d:.0}%", .{ plan, sh * 100 });
    };
}

/// A/V sync at a glance: the audio you hear now is the centre line; each queued
/// video frame is a tick at its offset from it, the frame on screen is the green
/// mark. The legend says it in words: offset of what's on screen (and whether
/// that's in sync), how many frames are queued and how far ahead decoding is.
fn timeline(u: *Ui, a: Ctx) void {
    const p = a.player;
    const v = p.view;
    const vs = p.video;
    const now = sys.time.monotonicNs();
    const clock_now = if (vs.clock) |c| c.at(c.ctx, now) else null;
    const frame_ns: i64 = if (v.queue.fps_ns > 0) v.queue.fps_ns else std.time.ns_per_s / 30;

    const d = u.frameAllocator().create(TimelineDraw) catch @panic("oom");
    d.* = .{ .clock = clock_now, .drawn = v.last_drawn, .frame_ns = frame_ns };
    for (v.queue.entries[0..v.queue.len]) |e| {
        d.queued[d.n] = e.pts;
        d.n += 1;
    }
    _ = u.canvas(M.init().fillMaxWidth().height(28), .{ .ctx = d, .draw = TimelineDraw.draw });
    {
        // The axis under it: ms relative to what you hear.
        const axis = u.row(M.init().fillMaxWidth(), .{ .arrangement = .space_between });
        defer axis.end();
        inline for (.{ "−500 ms", "−250", "0 = now", "+250", "+500 ms" }) |t| _ = u.text(.{}, t, .{ .color = dim, .face = .label });
    }
    const legend = u.row(.{}, .{ .spacing = 18 });
    defer legend.end();
    const c = clock_now orelse {
        _ = u.text(.{}, "audio clock not running (paused, seeking or no audio)", .{ .color = red, .face = .label });
        return;
    };
    if (v.last_drawn) |t| {
        const off_ms = @as(f32, @floatFromInt(t - c)) / std.time.ns_per_ms;
        const frame_ms = @as(f32, @floatFromInt(frame_ns)) / std.time.ns_per_ms;
        const verdict, const col = if (@abs(off_ms) <= frame_ms) .{ "in sync", green } else if (@abs(off_ms) <= 3 * frame_ms) .{ "off by a frame or two", amber } else .{ "out of sync", red };
        u.textf(.{}, .{ .color = col, .face = .label }, "on screen {s}{d:.0} ms · {s}", .{ if (off_ms >= 0) "+" else "", off_ms, verdict });
    }
    if (v.queue.len > 0) {
        const ahead = @as(f32, @floatFromInt(v.queue.entries[v.queue.len - 1].pts - c)) / std.time.ns_per_ms;
        u.textf(.{}, .{ .color = blue, .face = .label }, "{d} frame{s} queued, decoded up to {s}{d:.0} ms ahead", .{ v.queue.len, if (v.queue.len == 1) "" else "s", if (ahead >= 0) "+" else "", ahead });
    } else _ = u.text(.{}, "queue empty: decoding isn't keeping up", .{ .color = red, .face = .label });
}

const TimelineDraw = struct {
    clock: ?i64,
    drawn: ?i64,
    frame_ns: i64,
    queued: [32]i64 = undefined,
    n: usize = 0,
    const span: f32 = 1000 * std.time.ns_per_ms;
    fn x(r: Ui.Rect, t: i64, c: i64) f32 {
        return r.x + r.w * std.math.clamp(0.5 + @as(f32, @floatFromInt(t - c)) / span, 0, 1);
    }
    fn draw(ctx: *const anyopaque, p: Ui.Painter, r: Ui.Rect) void {
        const d: *const TimelineDraw = @ptrCast(@alignCast(ctx));
        p.rect(r, off, 4);
        // Ticks every 250 ms.
        for (0..5) |i| {
            const tx = r.x + r.w * @as(f32, @floatFromInt(i)) / 4;
            p.rect(.{ .x = tx - 0.5, .y = r.y + r.h - 5, .w = 1, .h = 5 }, dim, 0);
        }
        const c = d.clock orelse return;
        // One block per queued frame, as wide as it lasts on screen.
        const fw = @max(2, r.w * @as(f32, @floatFromInt(d.frame_ns)) / span - 1);
        for (d.queued[0..d.n]) |t| p.rect(.{ .x = x(r, t, c), .y = r.y + 7, .w = fw, .h = r.h - 14 }, blue, 2);
        // The frame on screen.
        if (d.drawn) |t| p.rect(.{ .x = x(r, t, c), .y = r.y + 2, .w = fw, .h = r.h - 4 }, green, 2);
        // Now: the audio being heard.
        p.rect(.{ .x = r.x + r.w / 2 - 1, .y = r.y - 3, .w = 2, .h = r.h + 6 }, white, 0);
    }
};

const Graph = struct { title: []const u8, stat: usize, height: f32, signed: bool, scale: f32, unit: []const u8, warn: f32 };
const playback_graphs = [_]Graph{
    .{ .title = "video − audio", .stat = 0, .height = 50, .signed = true, .scale = 50, .unit = "ms", .warn = 17 },
    .{ .title = "audio queued", .stat = 1, .height = 30, .signed = false, .scale = 600, .unit = "ms", .warn = -1 },
    .{ .title = "frame queue", .stat = 2, .height = 30, .signed = false, .scale = 8, .unit = "", .warn = -1 },
};
/// GPU time per submission (timestamp queries); warn past half a 60 Hz frame.
const gpu_graphs = [_]Graph{
    .{ .title = "gpu time: draw", .stat = 4, .height = 36, .signed = false, .scale = 4, .unit = "ms", .warn = 8 },
    .{ .title = "gpu time: decode + convert", .stat = 5, .height = 36, .signed = false, .scale = 4, .unit = "ms", .warn = 8 },
};

/// 15 s of 100 ms buckets: band = min…max, line = mean.
fn graphs(u: *Ui, a: Ctx, list: []const Graph) void {
    for (list, 0..) |*gr, gi| {
        u.key(gi + 100);
        const col = u.column(M.init().fillMaxWidth(), .{ .spacing = 4 });
        defer col.end();
        {
            const head = u.row(M.init().fillMaxWidth(), .{});
            defer head.end();
            _ = u.text(M.init().weighted(1), gr.title, .{ .color = dim, .face = .label });
            _ = u.text(M.init().weighted(1), "15 s", .{ .color = dim, .face = .label });
            if (a.dbg.recent(gr.stat)) |m| u.textf(.{}, .{ .color = white, .face = .label }, "{d:.2} {s}", .{ m, gr.unit });
        }
        const d = u.frameAllocator().create(GraphDraw) catch @panic("oom");
        d.* = .{ .dbg = a.dbg, .g = gr };
        _ = u.canvas(M.init().fillMaxWidth().height(gr.height), .{ .ctx = d, .draw = GraphDraw.draw });
    }
}

const GraphDraw = struct {
    dbg: *const Debug,
    g: *const Graph,
    fn draw(ctx: *const anyopaque, p: Ui.Painter, r: Ui.Rect) void {
        const d: *const GraphDraw = @ptrCast(@alignCast(ctx));
        const gr = d.g;
        p.rect(r, off, 4);
        const full = if (gr.signed) r.h / 2 else r.h;
        const base = r.y + full;
        if (gr.signed) p.rect(.{ .x = r.x, .y = base, .w = r.w, .h = 1 }, dim, 0);
        // Band (min…max) as a soft fill per bucket; the mean as one antialiased
        // polyline through the bucket centers (broken where data is missing).
        const bw = r.w / @as(f32, n_buckets);
        var pts: [n_buckets][2]f32 = undefined;
        var np: usize = 0;
        var bad_any = false;
        for (0..n_buckets) |i| {
            const x = r.x + @as(f32, @floatFromInt(i)) * bw;
            const bk = d.dbg.back(n_buckets - 1 - i) orelse {
                p.polyline(pts[0..np], 1.5, if (bad_any) amber else blue);
                np = 0;
                continue;
            };
            if (gr.stat == 0 and bk.clock_down) {
                p.rect(.{ .x = x, .y = r.y, .w = bw, .h = r.h }, .{ 0.4, 0.12, 0.12, 1 }, 0);
                p.polyline(pts[0..np], 1.5, if (bad_any) amber else blue);
                np = 0;
                continue;
            }
            const st = bk.stats[gr.stat];
            const m = st.mean() orelse continue;
            const hi = yAt(st.max, base, full, gr.scale);
            const lo = yAt(st.min, base, full, gr.scale);
            const bad = gr.warn > 0 and @abs(m) > gr.warn;
            bad_any = bad_any or bad;
            p.rect(.{ .x = x, .y = hi, .w = bw + 0.5, .h = @max(1, lo - hi) }, if (bad) .{ 0.45, 0.33, 0.1, 0.55 } else .{ 0.25, 0.4, 0.7, 0.35 }, 0);
            pts[np] = .{ x + bw / 2, yAt(m, base, full, gr.scale) };
            np += 1;
        }
        p.polyline(pts[0..np], 1.5, if (bad_any) amber else blue);
    }
    fn yAt(v: f32, base: f32, full: f32, scale: f32) f32 {
        return base - std.math.clamp(v / scale, -1, 1) * full;
    }
};

fn eventList(u: *Ui, a: Ctx) void {
    const db = a.dbg;
    const now = sys.time.monotonicNs();
    const ne = @min(db.n_events, db.events.len);
    if (ne == 0) {
        const r = u.row(.{}, .{ .spacing = 8 });
        defer r.end();
        _ = u.icon(.{}, icons.@"circle-check", 14, green);
        _ = u.text(.{}, "nothing happened yet", .{ .color = dim, .face = .label });
    }
    for (0..ne) |i| {
        const e = &db.events[(db.n_events - 1 - i) % db.events.len];
        u.key(db.n_events - i); // identity follows the event, not its row
        const r = u.row(.{}, .{ .spacing = 10 });
        defer r.end();
        const ago = @as(f32, @floatFromInt(now - e.at)) / 1e9;
        _ = u.icon(.{}, if (ago < 3) icons.@"circle-alert" else icons.clock, 14, if (ago < 3) amber else dim);
        u.textf(M.init().width(80), .{ .color = dim, .face = .label }, "{d:>5.1} s ago", .{ago});
        _ = u.text(.{}, e.text[0..e.len], .{ .color = if (ago < 3) white else dim, .face = .label });
    }
}

/// What we record, per presented frame and per second (gpu.Trace: every
/// command through our dispatch tables; FFmpeg's decode commands aren't in it).
fn commandTable(u: *Ui, a: Ctx) void {
    const db = a.dbg;
    const fps = @max(1, db.rates[2]); // presented frames per second
    const cols = [_]f32{ 150, 90, 90 };
    {
        const h = u.row(.{}, .{});
        defer h.end();
        inline for (.{ "per frame / per second", "frame", "second" }, 0..) |t, i| _ = u.text(M.init().width(cols[i]), t, .{ .color = dim, .face = .label });
    }
    const rows = .{
        .{ "submissions", G.Trace.Kind.submits },
        .{ "render passes", G.Trace.Kind.render_passes },
        .{ "draw calls", G.Trace.Kind.draws },
        .{ "instances (quads)", G.Trace.Kind.instances },
        .{ "dispatches", G.Trace.Kind.dispatches },
        .{ "workgroups", G.Trace.Kind.workgroups },
        .{ "barrier calls", G.Trace.Kind.barrier_calls },
        .{ "barriers", G.Trace.Kind.barriers },
        .{ "copies", G.Trace.Kind.copies },
        .{ "clears", G.Trace.Kind.clears },
    };
    inline for (rows) |row| {
        const per_s = db.cmd_rates.get(row[1]);
        const r = u.row(.{}, .{});
        defer r.end();
        _ = u.text(M.init().width(cols[0]), row[0], .{ .face = .label, .color = if (per_s > 0) white else dim });
        u.textf(M.init().width(cols[1]), .{ .face = .label, .color = if (per_s > 0) white else dim }, "{d:.1}", .{per_s / fps});
        u.textf(M.init().width(cols[2]), .{ .face = .label, .color = dim }, "{d:.0}", .{per_s});
    }
    _ = u.text(.{}, "FFmpeg's own decode commands are not counted here", .{ .color = dim, .face = .label });
}

fn MiB(b: u64) f32 {
    return @as(f32, @floatFromInt(b)) / (1024 * 1024);
}

fn usage(f: f32) [4]f32 {
    return if (f > 0.9) red else if (f > 0.7) amber else green;
}

/// One stat row: name, meter, value text.
fn statRow(u: *Ui, name: []const u8, frac: ?f32, color: [4]f32, active: bool, comptime f: []const u8, args: anytype) void {
    const r = u.row(M.init().fillMaxWidth(), .{ .spacing = 10 });
    defer r.end();
    _ = u.text(M.init().width(118), name, .{ .color = if (active) white else dim, .face = .label });
    if (frac) |v| w.meter(u, M.init().size(90, 12), v, color, off) else u.spacer(M.init().width(90));
    u.textf(M.init().weighted(1), .{ .color = if (active) white else dim, .face = .label, .wrap = true }, f, args);
}

fn gpuRows(u: *Ui, a: Ctx) void {
    const gs = a.dbg.gpu orelse return;
    const c = gs.ctx;
    const vf = @as(f32, @floatFromInt(c.vram_usage)) / @as(f32, @floatFromInt(@max(1, c.vram_budget)));
    statRow(u, "vram", vf, usage(vf), true, "{d:.0} / {d:.0} MiB  (card {d:.0})", .{ MiB(c.vram_usage), MiB(c.vram_budget), MiB(c.vram_size) });
    {
        const r = u.row(.{}, .{ .spacing = 16 });
        defer r.end();
        inline for (.{ "device", "mapped", "dmabuf", "imported" }) |name| {
            const st = c.memory.get(@field(G.Memory.Kind, name));
            u.textf(.{}, .{ .color = if (st.count > 0) white else dim, .face = .label }, "{s}: {d} · {d:.0} MiB", .{ name, st.count, MiB(st.bytes) });
        }
    }
    const im = c.images;
    statRow(u, "image blocks", @as(f32, @floatFromInt(im.used)) / @as(f32, @floatFromInt(@max(1, im.reserved))), blue, true, "{d} images {d:.1}/{d:.0}M in {d} blocks  {d} dedicated", .{ im.images, MiB(im.used), MiB(im.reserved), im.blocks, im.dedicated_images });
    inline for (.{ .{ "storage", "arena storage" }, .{ "device", "arena device" }, .{ "descriptor_heap", "arena heap" } }) |cl| {
        const s = c.arena.get(@field(G.Arena.Class, cl[0]));
        const f = @as(f32, @floatFromInt(s.used)) / @as(f32, @floatFromInt(@max(1, s.reserved)));
        if (s.blocks > 0)
            statRow(u, cl[1], f, blue, true, "{d:.1}/{d:.0}M  {d} live  {d} holes  max {d:.0}M", .{ MiB(s.used), MiB(s.reserved), s.slices, s.free_ranges, MiB(s.largest_free) })
        else
            statRow(u, cl[1], 0, blue, false, "no blocks", .{});
    }
    const hf = @as(f32, @floatFromInt(gs.heap.slots)) / @as(f32, @floatFromInt(gs.heap.capacity));
    statRow(u, "descriptors", hf, usage(hf), true, "{d} / {d} slots  ({d} descriptors)", .{ gs.heap.slots, gs.heap.capacity, gs.heap.descriptors });
    inline for (.{ .{ "upload (draw)", gs.ring }, .{ "upload (decode)", gs.decode_ring } }) |rr| {
        const st = rr[1];
        const f = if (st.capacity == 0) 0 else @as(f32, @floatFromInt(st.in_flight)) / @as(f32, @floatFromInt(st.capacity));
        if (st.capacity == 0)
            statRow(u, rr[0], 0, green, false, "unused (no uploads yet)", .{})
        else
            statRow(u, rr[0], f, usage(f), true, "{d:.0} KiB / {d:.0}M in flight  {d} stalls", .{ @as(f32, @floatFromInt(st.in_flight)) / 1024, MiB(st.capacity), st.stalls });
    }
    const live = c.resources.live;
    statRow(u, "resources", null, white, true, "{d} images {d:.0}M   {d} buffers {d:.1}M   {d} retiring", .{ live.get(.image), MiB(c.resources.image_bytes), live.get(.buffer), MiB(c.resources.buffer_bytes), c.retire_pending });
    statRow(u, "", null, white, false, "{d} shaders  {d} timelines  {d} semaphores  {d} ycbcr  {d} cmd pools  {d} query pools", .{ live.get(.shader), live.get(.timeline), live.get(.semaphore), live.get(.ycbcr), live.get(.command_pool), live.get(.query_pool) });
}

/// One row per distinct shader (instances counted): registers, occupancy by
/// registers on this GPU class, shared memory, stack (spills), code size.
fn shaderTable(u: *Ui, a: Ctx) void {
    const gs = a.dbg.gpu orelse return;
    const Row = struct { e: *const G.Shaders.Entry, n: u32 };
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
    const cols = [_]f32{ 170, 44, 120, 56, 50, 56 };
    {
        const h = u.row(.{}, .{});
        defer h.end();
        inline for (.{ "shader", "regs", "occupancy", "shared", "stack", "code" }, 0..) |t, i| _ = u.text(M.init().width(cols[i]), t, .{ .color = dim, .face = .label });
    }
    for (rows[0..nr]) |r| {
        const e = r.e;
        u.key(e.info.name);
        const row = u.row(.{}, .{});
        defer row.end();
        if (r.n > 1) u.textf(M.init().width(cols[0]), .{ .face = .label }, "{s} ×{d}", .{ e.info.name, r.n }) else _ = u.text(M.init().width(cols[0]), e.info.name, .{ .face = .label });
        if (e.get("Register Count")) |v| u.textf(M.init().width(cols[1]), .{ .face = .label }, "{d:.0}", .{v}) else u.spacer(M.init().width(cols[1]));
        {
            const occ = u.row(M.init().width(cols[2]), .{ .spacing = 6 });
            defer occ.end();
            if (e.warpsByRegisters()) |wp| {
                const f = @as(f32, @floatFromInt(wp)) / 48;
                w.meter(u, M.init().size(56, 12), f, if (f >= 0.5) green else if (f >= 0.25) amber else red, off);
                u.textf(.{}, .{ .face = .label }, "{d}/48", .{wp});
            }
        }
        if (e.get("Shared Memory Size")) |v| u.textf(M.init().width(cols[3]), .{ .color = if (v > 0) white else dim, .face = .label }, "{d:.0}", .{v}) else _ = u.text(M.init().width(cols[3]), "–", .{ .color = dim, .face = .label });
        if (e.get("Stack Size")) |v| u.textf(M.init().width(cols[4]), .{ .color = if (v > 0) amber else dim, .face = .label }, "{d:.0}", .{v}) else u.spacer(M.init().width(cols[4]));
        if (e.get("Binary Size")) |v| u.textf(M.init().width(cols[5]), .{ .color = dim, .face = .label }, "{d:.1}K", .{v / 1024});
    }
}

fn planColor(p: rtm.Video.Plan) [4]f32 {
    return switch (p) {
        .drew => green,
        .not_due_yet, .same_target, .holding => .{ off[0] + 0.12, off[1] + 0.12, off[2] + 0.14, 1 },
        .seeking => amber,
        .clock_not_running, .waiting_frames => red,
        .finished => blue,
    };
}

// ── frame inspector ───────────────────────────────────────────────────────

const purple = [4]f32{ 0.65, 0.45, 0.95, 1 };

fn kindColor(w_: G.Trace.What) [4]f32 {
    return switch (w_) {
        .draw => blue,
        .dispatch => purple,
        .copy => amber,
        .clear => .{ 0.6, 0.6, 0.65, 1 },
        .barrier => red,
        else => dim,
    };
}

fn kindName(w_: G.Trace.What) []const u8 {
    return switch (w_) {
        .begin_rendering => "render pass",
        .end_rendering => "end pass",
        .bind_shaders => "bind",
        .push_data => "push",
        .draw => "draw",
        .dispatch => "dispatch",
        .barrier => "barrier",
        .copy => "copy",
        .clear => "clear",
    };
}

/// Names of the set bits of a Vulkan flags value (e.g. stages), "a | b | c".
fn flagNames(comptime T: type, bits: u64, out: *std.ArrayList(u8), gpa: std.mem.Allocator) void {
    const v: T = @bitCast(@as(@typeInfo(T).@"struct".backing_integer.?, @truncate(bits)));
    inline for (@typeInfo(T).@"struct".field_names) |name| {
        if (@TypeOf(@field(v, name)) == bool and @field(v, name)) {
            if (out.items.len > 0) out.appendSlice(gpa, " | ") catch {};
            out.appendSlice(gpa, name) catch {};
        }
    }
}

/// One line describing a command (and the full detail for the selected one).
fn describe(d: *const Debug, c: G.Trace.Command, full: bool, gpa: std.mem.Allocator) []const u8 {
    var out: std.ArrayList(u8) = .empty;
    switch (c.what) {
        .begin_rendering => |x| out.print(gpa, "{d}×{d}, {d} attachment{s}{s}", .{ x.w, x.h, x.attachments, if (x.attachments == 1) "" else "s", if (x.clears) ", clears" else "" }) catch {},
        .end_rendering => {},
        .bind_shaders => |x| for (x.shaders[0..x.n], 0..) |h, i| out.print(gpa, "{s}{s}", .{ if (i > 0) " + " else "", d.shaderName(h) }) catch {},
        .push_data => |x| out.print(gpa, "{d} bytes", .{x.bytes}) catch {},
        .draw => |x| out.print(gpa, "{d} vertices × {d} instance{s}", .{ x.vertices, x.instances, if (x.instances == 1) "" else "s" }) catch {},
        .dispatch => |x| out.print(gpa, "{d}×{d}×{d} = {d} workgroups", .{ x.x, x.y, x.z, @as(u64, x.x) * x.y * x.z }) catch {},
        .barrier => |x| {
            out.print(gpa, "{d} memory, {d} buffer, {d} image ({d} layout change{s})", .{ x.memory, x.buffer, x.image, x.layout_changes, if (x.layout_changes == 1) "" else "s" }) catch {};
            if (full) {
                out.appendSlice(gpa, "\nsrc stages: ") catch {};
                var tmp: std.ArrayList(u8) = .empty;
                defer tmp.deinit(gpa);
                flagNames(vk.PipelineStageFlags2, x.src_stages, &tmp, gpa);
                out.appendSlice(gpa, tmp.items) catch {};
                tmp.clearRetainingCapacity();
                flagNames(vk.AccessFlags2, x.src_access, &tmp, gpa);
                out.print(gpa, "\nsrc access: {s}", .{tmp.items}) catch {};
                tmp.clearRetainingCapacity();
                flagNames(vk.PipelineStageFlags2, x.dst_stages, &tmp, gpa);
                out.print(gpa, "\ndst stages: {s}", .{tmp.items}) catch {};
                tmp.clearRetainingCapacity();
                flagNames(vk.AccessFlags2, x.dst_access, &tmp, gpa);
                out.print(gpa, "\ndst access: {s}", .{tmp.items}) catch {};
            }
        },
        .copy => |x| out.print(gpa, "{t}, {d} region{s}{s}", .{ x.kind, x.regions, if (x.regions == 1) "" else "s", if (x.bytes > 0) (std.fmt.allocPrint(gpa, ", {d} KiB", .{x.bytes / 1024}) catch "") else "" }) catch {},
        .clear => |x| out.print(gpa, "{d} range{s}", .{ x.ranges, if (x.ranges == 1) "" else "s" }) catch {},
    }
    if (full) if (c.gpu) |g| out.print(gpa, "\nGPU: {d:.1} µs, from +{d:.1} µs", .{ @as(f64, @floatFromInt(g.end - g.start)) / 1000, @as(f64, @floatFromInt(g.start)) / 1000 }) catch {};
    return out.items;
}

/// The frame inspector: capture one frame's commands (G), see where GPU time went
/// on a timeline, browse the commands grouped by command buffer, inspect one.
fn frameView(u: *Ui, a: Ctx) void {
    const d = a.dbg;
    const fa = u.frameAllocator();
    {
        const head = u.row(M.init().fillMaxWidth(), .{ .spacing = 10 });
        defer head.end();
        if (w.textButton(u, if (a.dbg.capture == .idle) "Capture frame (G)" else "capturing…", .{ .color = u.theme.colors.primary }).clicked) a.dbg.requestCapture();
        if (d.frame) |f| {
            var timed: usize = 0;
            for (f.commands) |c| timed += @intFromBool(c.gpu != null);
            u.textf(.{}, .{ .color = dim, .face = .label, .wrap = true }, "{d} commands in {d} submissions · {d} timed · GPU span {d:.2} ms{s}", .{ f.commands.len, f.submits.len, timed, @as(f64, @floatFromInt(f.span_ns)) / 1e6, if (f.dropped > 0) " · some dropped" else "" });
        } else _ = u.text(.{}, "Records every command of one frame, with GPU time per command.", .{ .color = dim, .face = .label, .wrap = true });
    }
    const f = d.frame orelse return;

    // Timeline: each timed command as a bar at its GPU start/end.
    _ = u.text(.{}, "GPU timeline (draw blue · dispatch purple · copy amber · clear grey)", .{ .color = dim, .face = .label });
    const tl = fa.create(FrameTimeline) catch return;
    tl.* = .{ .frame = &d.frame.?, .selected = d.selected };
    _ = u.canvas(M.init().fillMaxWidth().height(40), .{ .ctx = tl, .draw = FrameTimeline.draw });

    // Command list, grouped by command buffer (in order of first command).
    const list = u.scrollColumn(M.init().fillMaxWidth().heightIn(0, 320).background(.{ 0, 0, 0, 0.25 }).rounded(6).padding(.all(4)), .{ .spacing = 1 });
    var buffers: [32]vk.CommandBuffer = undefined;
    var nb: usize = 0;
    for (f.commands) |c| {
        if (std.mem.indexOfScalar(vk.CommandBuffer, buffers[0..nb], c.cmd) == null and nb < buffers.len) {
            buffers[nb] = c.cmd;
            nb += 1;
        }
    }
    for (buffers[0..nb], 0..) |cb, bi| {
        const sub = for (f.submits, 0..) |s, si| {
            if (std.mem.indexOfScalar(vk.CommandBuffer, s.cmds[0..s.n_cmds], cb) != null) break .{ si, s };
        } else null;
        u.key(bi + 10_000);
        if (sub) |x| u.textf(M.init().padding(.xy(4, 4)), .{ .face = .label, .color = white }, "command buffer {d} → submit {d} ({d} wait{s}, {d} signal{s})", .{ bi + 1, x[0] + 1, x[1].waits, if (x[1].waits == 1) "" else "s", x[1].signals, if (x[1].signals == 1) "" else "s" }) else u.textf(M.init().padding(.xy(4, 4)), .{ .face = .label, .color = amber }, "command buffer {d} (not submitted during the capture)", .{bi + 1});
        for (f.commands, 0..) |c, ci| {
            if (c.cmd != cb) continue;
            u.key(ci + 1);
            const row = u.row(M.init().fillMaxWidth().height(22).padding(.{ .left = 6 + 14 * @as(f32, @floatFromInt(c.depth)), .right = 6 }).rounded(4).clickable(), .{ .spacing = 8 });
            defer row.end();
            if (row.interaction.clicked) d.selected = ci;
            row.background(if (d.selected == ci) .{ 0.3, 0.55, 0.95, 0.35 } else if (row.interaction.hovered) .{ 1, 1, 1, 0.07 } else .{ 0, 0, 0, 0 });
            u.spacer(M.init().size(6, 6).circle().background(kindColor(c.what)));
            _ = u.text(M.init().width(84), kindName(c.what), .{ .face = .label, .color = if (c.what == .barrier) red else white });
            _ = u.text(M.init().weighted(1), describe(d, c, false, fa), .{ .face = .label, .color = dim });
            if (c.gpu) |g| u.textf(.{}, .{ .face = .label, .color = white }, "{d:.1} µs", .{@as(f64, @floatFromInt(g.end - g.start)) / 1000});
        }
    }
    list.end();

    // The selected command, in full.
    if (d.selected) |si| if (si < f.commands.len) {
        const c = f.commands[si];
        const box = u.column(M.init().fillMaxWidth().background(.{ 0, 0, 0, 0.25 }).rounded(6).padding(.all(8)), .{ .spacing = 4 });
        defer box.end();
        u.textf(.{}, .{ .color = kindColor(c.what) }, "#{d} {s}", .{ c.seq, kindName(c.what) });
        _ = u.text(M.init().fillMaxWidth(), describe(d, c, true, fa), .{ .face = .label, .wrap = true });
    };
}

const FrameTimeline = struct {
    frame: *const G.Trace.Frame,
    selected: ?usize,
    fn draw(ctx: *const anyopaque, p: Ui.Painter, r: Ui.Rect) void {
        const t: *const FrameTimeline = @ptrCast(@alignCast(ctx));
        const f = t.frame;
        p.rect(r, off, 4);
        if (f.span_ns == 0) return;
        const span: f32 = @floatFromInt(f.span_ns);
        // Lanes: draws/clears on top, dispatches below, copies at the bottom.
        for (f.commands, 0..) |c, i| {
            const g = c.gpu orelse continue;
            const lane: f32 = switch (c.what) {
                .dispatch => 1,
                .copy => 2,
                else => 0,
            };
            const x0 = r.x + r.w * @as(f32, @floatFromInt(g.start)) / span;
            const x1 = r.x + r.w * @as(f32, @floatFromInt(g.end)) / span;
            const lh = (r.h - 8) / 3;
            const sel = t.selected == i;
            p.rect(.{ .x = x0, .y = r.y + 4 + lane * lh, .w = @max(1.5, x1 - x0), .h = lh - 2 }, if (sel) white else kindColor(c.what), 1);
        }
    }
};
