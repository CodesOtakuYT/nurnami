//! L6 — rundash: the runs dashboard (what nurnami-run supervises), as panels in
//! a shell window. Every run in the runs directory, live: its state, where it is
//! (the stage, the test), how long it's been quiet, its CPU / memory / threads
//! with their history, and every line of its output — a pipeline's stages each
//! on its own, so what a filter hides is still there to see.
//!
//! The model is lib/runs (one published status per run); this only shows it.
const std = @import("std");
const rtm = @import("runtime");
const sys = rtm.sys;
const lui = @import("ui");
const Ui = lui.Ui;
const M = lui.Modifier;
const runs = @import("runs");
const sysmon = @import("sysmon");
const shell_mod = @import("shell");
const fonts = @import("fonts");
const icons = @import("icons");

pub const Panel = enum { runs, output, usage };
pub const Shell = shell_mod.Shell(Panel);

const row_h: f32 = 18;
/// Runs shown (and held in memory), newest first.
const max_runs = 100;

pub const Dashboard = struct {
    gpa: std.mem.Allocator,
    rt: *rtm.Runtime,
    io: std.Io,
    dir: []u8,
    shell: Shell = undefined,
    list: std.ArrayList(*runs.Run) = .empty,
    selected: usize = 0,
    /// The output view follows new lines (until scrolled up).
    follow: bool = true,
    /// The output's scroll offset last frame (scrolling up is seen against it).
    last_offset: f32 = 0,
    /// A pipeline's stage shown (null: every line).
    stage: ?u8 = null,
    scanned_at: i64 = 0,
    polled_at: i64 = 0,
    /// New lines, a run ending, fresh samples: worth a frame.
    changed: bool = true,
    /// Runs present at start don't take the focus; ones that start later do.
    scanned_once: bool = false,
    sampled_at: i64 = 0,

    fn defaultLayout(k: *@TypeOf(@as(Dashboard, undefined).shell.dock)) void {
        k.setRoot(k.split(false, 0.34, k.split(true, 0.62, k.leaf(&.{.runs}), k.leaf(&.{.usage})), k.leaf(&.{.output})));
    }

    /// In place (the shell's views point back at it).
    pub fn init(d: *Dashboard, rt: *rtm.Runtime, io: std.Io, env: *const std.process.Environ.Map) !void {
        d.* = .{ .gpa = rt.gpa, .rt = rt, .io = io, .dir = try runs.dir(rt.gpa, env) };
        try d.shell.init(rt, .output, .{ .title = "nurnami-runs", .size = .{ 1500, 900 }, .layout = defaultLayout, .font = fonts.inter_regular, .host = .{ .ctx = d, .frame = frame, .label = label, .content = content, .busy = busy } });
        d.scan();
    }

    pub fn deinit(d: *Dashboard) void {
        d.shell.deinit();
        for (d.list.items) |r| {
            r.deinit();
            d.gpa.destroy(r);
        }
        d.list.deinit(d.gpa);
        d.gpa.free(d.dir);
    }

    pub fn shouldClose(d: *Dashboard) bool {
        return d.shell.takeCloseRequest();
    }

    /// Per frame, before the runtime ticks: new runs, new lines, fresh samples.
    /// Runs going are polled a few times a second; ended ones at each scan (a
    /// rerun under the same name replaces the log: the run starts over). The
    /// window redraws only when something changed — not at the display's rate.
    pub fn update(d: *Dashboard) void {
        const now = sys.time.monotonicNs();
        if (now - d.polled_at >= 250 * std.time.ns_per_ms) {
            d.polled_at = now;
            if (now - d.scanned_at > std.time.ns_per_s) d.scan();
            for (d.list.items) |r| if (r.running()) {
                if (r.update() catch false) d.changed = true;
                if (!r.running()) d.changed = true; // it just ended
            };
            if (now - d.sampled_at > std.time.ns_per_s) {
                d.sampled_at = now;
                for (d.list.items) |r| if (r.running()) {
                    r.sample();
                    d.changed = true;
                };
            }
        }
        d.shell.update();
    }

    /// The runs directory: runs not seen yet join, deleted ones go, ended ones
    /// are looked at again (newest first; at most `max_runs`).
    fn scan(d: *Dashboard) void {
        d.scanned_at = sys.time.monotonicNs();
        const paths = runs.list(d.gpa, d.io, d.dir) catch return;
        defer {
            for (paths) |p| d.gpa.free(p);
            d.gpa.free(paths);
        }
        var keep = if (d.list.items.len > 0) d.list.items[d.selected] else null;
        // Gone from the directory (pruned, deleted), or past the newest
        // `max_runs`: forgotten.
        var j: usize = 0;
        while (j < d.list.items.len) {
            const r = d.list.items[j];
            const at = for (paths, 0..) |p, k| {
                if (std.mem.eql(u8, r.path, p)) break k;
            } else null;
            if (at == null or at.? >= max_runs) {
                if (keep == r) keep = null;
                r.deinit();
                d.gpa.destroy(r);
                _ = d.list.orderedRemove(j);
                d.changed = true;
                continue;
            }
            if (!r.running()) {
                if (r.update() catch false) d.changed = true;
            }
            j += 1;
        }
        const kept = for (d.list.items) |r| {
            if (r == keep) break keep;
        } else null;
        var newest: ?*runs.Run = null;
        for (paths[0..@min(paths.len, max_runs)]) |p| {
            const known = for (d.list.items) |r| {
                if (std.mem.eql(u8, r.path, p)) break true;
            } else false;
            if (known) continue;
            const r = d.gpa.create(runs.Run) catch continue;
            r.* = runs.Run.init(d.gpa, p) catch {
                d.gpa.destroy(r);
                continue;
            };
            _ = r.update() catch {};
            d.list.append(d.gpa, r) catch {};
            d.changed = true;
            // A run that just started takes the focus (the newest one wins);
            // picking another holds until the next one starts.
            if (r.running() and d.scanned_once) newest = r;
        }
        // Newest (most recently grown) first; the selection stays on its run.
        std.mem.sort(*runs.Run, d.list.items, {}, struct {
            fn f(_: void, a: *runs.Run, b: *runs.Run) bool {
                if (a.running() != b.running()) return a.running();
                if (a.grew_at != b.grew_at) return a.grew_at > b.grew_at;
                return std.mem.lessThan(u8, a.path, b.path);
            }
        }.f);
        const focus = newest orelse kept;
        if (focus) |k| for (d.list.items, 0..) |r, i| if (r == k) {
            if (newest != null) d.select(i) else d.selected = i;
        };
        d.scanned_once = true;
    }

    fn current(d: *Dashboard) ?*runs.Run {
        if (d.list.items.len == 0) return null;
        return d.list.items[@min(d.selected, d.list.items.len - 1)];
    }

    // ── shell host ──

    fn frame(ctx: *anyopaque, u: *Ui) void {
        const d: *Dashboard = @ptrCast(@alignCast(ctx));
        for (u.keys()) |k| switch (k.keysym) {
            0xff52 => d.select(d.selected -| 1), // Up
            0xff54 => d.select(d.selected + 1), // Down
            'f' => d.follow = !d.follow,
            'a' => d.stage = null,
            '0'...'9' => d.stage = @intCast(k.keysym - '0'),
            else => {},
        };
    }

    fn select(d: *Dashboard, i: usize) void {
        if (d.list.items.len == 0) return;
        d.selected = @min(i, d.list.items.len - 1);
        d.follow = true;
        d.last_offset = 0;
        d.stage = null;
    }

    /// A frame when something changed (then quiet until the next change).
    fn busy(ctx: *anyopaque) bool {
        const d: *Dashboard = @ptrCast(@alignCast(ctx));
        const c = d.changed;
        d.changed = false;
        return c;
    }

    fn label(p: Panel) []const u8 {
        return switch (p) {
            .runs => "Runs",
            .output => "Output",
            .usage => "Resources",
        };
    }

    fn content(ctx: *anyopaque, u: *Ui, p: Panel) void {
        const d: *Dashboard = @ptrCast(@alignCast(ctx));
        switch (p) {
            .runs => d.runsPanel(u),
            .output => d.outputPanel(u),
            .usage => d.usagePanel(u),
        }
    }

    // ── panels ──

    fn stateColor(s: runs.State) [4]f32 {
        return switch (s) {
            .running => .{ 0.98, 0.56, 0.12, 1 },
            .queued => .{ 0.62, 0.66, 0.80, 1 },
            .lost => .{ 0.55, 0.55, 0.58, 1 },
            .passed => .{ 0.30, 0.78, 0.42, 1 },
            .failed => .{ 0.92, 0.30, 0.30, 1 },
            .stalled, .timed_out => .{ 0.95, 0.78, 0.20, 1 },
        };
    }

    fn stateIcon(s: runs.State) Ui.Icon {
        return switch (s) {
            .running => icons.@"loader-circle",
            .queued => icons.@"list-ordered",
            .lost => icons.@"circle-help",
            .passed => icons.@"circle-check",
            .failed => icons.@"circle-x",
            .stalled => icons.hourglass,
            .timed_out => icons.@"timer-off",
        };
    }

    /// An icon and its value, small.
    fn stat(u: *Ui, icon: Ui.Icon, color: [4]f32, comptime f: []const u8, args: anytype) void {
        const r = u.row(.{}, .{ .spacing = 4, .cross = .center });
        defer r.end();
        _ = u.icon(.{}, icon, 14, color);
        u.textf(.{}, .{ .color = color, .size = 13 }, f, args);
    }

    fn runsPanel(d: *Dashboard, u: *Ui) void {
        const col = u.scrollColumn(M.init().fillMaxSize().padding(.xy(8, 6)), .{ .spacing = 4 });
        defer col.end();
        if (d.list.items.len == 0) {
            _ = u.text(.{}, "No runs yet (nurnami-run <name> -- <command>)", .{ .color = u.theme.colors.on_surface_dim });
            return;
        }
        for (d.list.items, 0..) |r, i| {
            const sel = i == d.selected;
            const row = u.column(M.init().fillMaxWidth().clickable().padding(.xy(10, 6)).rounded(6).background(if (sel) .{ 1, 1, 1, 0.08 } else .{ 0, 0, 0, 0 }), .{ .spacing = 2 });
            if (row.interaction.clicked) d.select(i);
            {
                const top = u.row(M.init().fillMaxWidth(), .{ .spacing = 8, .cross = .center });
                _ = u.icon(.{}, stateIcon(r.state), 18, stateColor(r.state));
                _ = u.text(M.init().weighted(1), std.fs.path.stem(r.path), .{});
                stat(u, icons.clock, u.theme.colors.on_surface_dim, "{d:.1} s", .{r.elapsed});
                top.end();
            }
            {
                const info = u.row(M.init().fillMaxWidth(), .{ .spacing = 10 });
                const dim = u.theme.colors.on_surface_dim;
                if (r.test_total > 0) stat(u, icons.@"flask-conical", dim, "{d}/{d}", .{ r.test_at, r.test_total });
                if (r.failures > 0) stat(u, icons.@"triangle-alert", stateColor(.failed), "{d}", .{r.failures});
                if (r.stalls > 0) stat(u, icons.hourglass, stateColor(.stalled), "{d}", .{r.stalls});
                if (r.running()) {
                    const q = r.quiet();
                    stat(u, icons.moon, if (q > 5) stateColor(.stalled) else dim, "{d:.0} s", .{q});
                    for (summary) |m| metric(u, r, m, dim);
                }
                info.end();
            }
            if (r.running()) _ = u.text(M.init().fillMaxWidth(), r.stage(), .{ .size = 12, .color = u.theme.colors.on_surface_dim });
            row.end();
        }
    }

    fn lineColor(u: *Ui, l: runs.Line) [4]f32 {
        return switch (l.kind) {
            .failure, .detail => stateColor(.failed),
            .supervisor => u.theme.colors.primary,
            .held => stateColor(.stalled),
            .ok => .{ 0.55, 0.80, 0.60, 1 },
            .frame => .{ 0.62, 0.66, 0.80, 1 },
            .output => u.theme.colors.on_surface,
        };
    }

    fn outputPanel(d: *Dashboard, u: *Ui) void {
        const r = d.current() orelse return;
        const col = u.column(M.init().fillMaxSize().padding(.xy(10, 6)), .{ .spacing = 6 });
        defer col.end();
        {
            const head = u.row(M.init().fillMaxWidth(), .{ .spacing = 8, .cross = .center });
            _ = u.icon(.{}, stateIcon(r.state), 18, stateColor(r.state));
            _ = u.text(M.init().weighted(1), if (r.stages.items.len > 0) "pipeline" else r.command, .{ .size = 13 });
            if (lui.widgets.iconButton(u, icons.@"arrow-down-to-line", .{ .size = 30, .icon_size = 18, .tint = if (d.follow) u.theme.colors.primary else u.theme.colors.on_surface_dim, .tooltip = if (d.follow) "Following new lines (F)" else "Follow new lines (F)" }).clicked) d.follow = !d.follow;
            head.end();
        }
        // A pipeline: each stage on its own (a, 0-9).
        if (r.stages.items.len > 0) {
            const tabs = u.row(M.init().fillMaxWidth(), .{ .spacing = 6 });
            const on: [4]f32 = u.theme.colors.primary;
            const off: [4]f32 = .{ 1, 1, 1, 0.1 };
            if (tab(u, icons.layers, "", d.stage == null, on, off)) d.stage = null;
            for (r.stages.items, 0..) |cmd, k| {
                const t = std.fmt.allocPrint(u.frameAllocator(), "{d}  {s}", .{ k, cmd[0..@min(cmd.len, 40)] }) catch "";
                if (tab(u, icons.terminal, t, d.stage == @as(?u8, @intCast(k)), on, off)) d.stage = @intCast(k);
            }
            tabs.end();
        }
        // The lines shown (the stage's, or all).
        const fa = u.frameAllocator();
        var shown: std.ArrayList(u32) = .empty;
        for (r.lines.items, 0..) |l, i| if (d.stage == null or l.stage == d.stage or l.kind == .supervisor) {
            shown.append(fa, @intCast(i)) catch break;
        };
        const lz = u.lazyColumn(M.init().fillMaxWidth().weighted(1), shown.items.len, row_h);
        const st = lz.scroll.state;
        // Following: pinned to the end. Scrolling up (the offset went back since
        // last frame — not the content growing) lets go; reaching the end again
        // (or F) follows again.
        if (st.offset < d.last_offset - 0.5) d.follow = false;
        if (d.follow) st.offset = st.max() else if (st.max() > 0 and st.offset >= st.max() - 1) d.follow = true;
        d.last_offset = st.offset;
        const rg = lz.range();
        var i = rg.i;
        while (i < rg.end) : (i += 1) {
            const l = r.lines.items[shown.items[i]];
            const line = u.row(M.init().height(row_h).fillMaxWidth(), .{ .spacing = 8, .cross = .center });
            u.textf(M.init().width(56), .{ .size = 12, .color = u.theme.colors.on_surface_dim }, "{d:.2}", .{l.t});
            if (l.stage) |k| u.textf(M.init().width(22), .{ .size = 12, .color = u.theme.colors.on_surface_dim }, "[{d}]", .{k});
            _ = u.text(M.init().weighted(1), l.text, .{ .size = 12, .color = lineColor(u, l), .overflow = .visible });
            line.end();
        }
        lz.end();
    }

    /// A stage tab: an icon (and text); true when clicked.
    fn tab(u: *Ui, icon: Ui.Icon, label_: []const u8, active: bool, on: [4]f32, off: [4]f32) bool {
        const fg = if (active) u.theme.colors.on_primary else u.theme.colors.on_surface;
        const b = u.row(M.init().height(24).padding(.xy(8, 0)).background(if (active) on else off).rounded(5).clickable(), .{ .spacing = 6, .cross = .center });
        defer b.end();
        _ = u.icon(.{}, icon, 14, fg);
        if (label_.len > 0) _ = u.text(.{}, label_, .{ .color = fg, .size = 13 });
        return b.interaction.clicked;
    }

    fn usagePanel(d: *Dashboard, u: *Ui) void {
        const r = d.current() orelse return;
        const col = u.column(M.init().fillMaxSize().padding(.xy(12, 8)), .{ .spacing = 6 });
        defer col.end();
        const dim = u.theme.colors.on_surface_dim;
        const fg = u.theme.colors.on_surface;
        {
            const top = u.row(M.init().fillMaxWidth(), .{ .spacing = 14, .cross = .center });
            _ = u.icon(.{}, stateIcon(r.state), 18, stateColor(r.state));
            stat(u, icons.clock, fg, "{d:.1} s", .{r.elapsed});
            if (r.running()) {
                for (summary) |m| metric(u, r, m, fg);
            } else if (r.code) |c| stat(u, icons.terminal, if (c == 0) stateColor(.passed) else stateColor(.failed), "{d}", .{c});
            top.end();
        }
        if (r.running()) {
            const at = u.row(M.init().fillMaxWidth(), .{ .spacing = 6, .cross = .center });
            stat(u, icons.moon, if (r.quiet() > 5) stateColor(.stalled) else dim, "{d:.1} s", .{r.quiet()});
            _ = u.text(M.init().weighted(1), r.stage(), .{ .size = 12, .color = dim });
            at.end();
        }
        // Every metric: its icon, name, value now, and its history.
        const grid = u.scrollColumn(M.init().fillMaxWidth().weighted(1), .{ .spacing = 8 });
        defer grid.end();
        for (std.enums.values(sysmon.Metric)) |m| {
            if ((m == .gpu or m == .gpu_memory or m == .gpu_encode or m == .gpu_decode) and !(r.monitor orelse sysmon.Monitor{}).gpu_available) continue;
            const head = u.row(M.init().fillMaxWidth(), .{ .spacing = 6, .cross = .center });
            _ = u.icon(.{}, metricIcon(m), 14, metricColor(m));
            _ = u.text(M.init().weighted(1), m.label(), .{ .size = 12, .color = dim });
            var b: [32]u8 = undefined;
            _ = u.text(.{}, m.unit().format(r.usage.get(m), &b), .{ .size = 12, .color = fg });
            head.end();
            const g = u.frameAllocator().create(Graph) catch continue;
            g.* = .{ .h = &r.history, .m = m };
            _ = u.canvas(M.init().fillMaxWidth().height(44), .{ .ctx = @ptrCast(g), .draw = Graph.draw });
        }
    }

    /// The metrics shown with each run (the rest: the resources panel).
    const summary = [_]sysmon.Metric{ .cpu, .memory, .gpu, .disk_read, .disk_write };

    fn metricIcon(m: sysmon.Metric) Ui.Icon {
        return switch (m) {
            .cpu => icons.cpu,
            .memory => icons.@"memory-stick",
            .threads => icons.activity,
            .processes => icons.terminal,
            .open_files => icons.@"file-text",
            .disk_read => icons.@"hard-drive-download",
            .disk_write => icons.@"hard-drive-upload",
            .gpu => icons.gauge,
            .gpu_memory => icons.microchip,
            .gpu_encode => icons.@"file-video",
            .gpu_decode => icons.film,
        };
    }

    fn metricColor(m: sysmon.Metric) [4]f32 {
        return switch (m) {
            .cpu => .{ 0.98, 0.56, 0.12, 1 },
            .memory => .{ 0.45, 0.70, 0.98, 1 },
            .gpu, .gpu_encode, .gpu_decode => .{ 0.55, 0.85, 0.35, 1 },
            .gpu_memory => .{ 0.35, 0.80, 0.70, 1 },
            .disk_read, .disk_write => .{ 0.85, 0.55, 0.95, 1 },
            .threads, .processes, .open_files => .{ 0.80, 0.80, 0.85, 1 },
        };
    }

    /// A metric's icon and value, small (hidden while zero, except CPU / memory).
    fn metric(u: *Ui, r: *const runs.Run, m: sysmon.Metric, color: [4]f32) void {
        const v = r.usage.get(m);
        if (v == 0 and m != .cpu and m != .memory) return;
        var b: [32]u8 = undefined;
        stat(u, metricIcon(m), color, "{s}", .{m.unit().format(v, &b)});
    }

    /// One metric's history, drawn in a canvas.
    const Graph = struct {
        h: *const sysmon.History,
        m: sysmon.Metric,

        fn draw(ctx: *const anyopaque, p: Ui.Painter, rect: Ui.Rect) void {
            const g: *const Graph = @ptrCast(@alignCast(ctx));
            p.rect(rect, .{ 1, 1, 1, 0.04 }, 4);
            const n = g.h.count();
            if (n < 2) return;
            const floor: f64 = if (g.m.unit() == .percent) 100 else 1;
            const top = @max(floor, g.h.max(g.m));
            var pts: [sysmon.History.len][2]f32 = undefined;
            for (0..n) |i| {
                const x = rect.x + rect.w * @as(f32, @floatFromInt(i)) / @as(f32, @floatFromInt(sysmon.History.len - 1));
                const y = rect.y + rect.h - rect.h * @as(f32, @floatCast(g.h.at(g.m, i) / top)) * 0.92;
                pts[i] = .{ x, y };
            }
            p.polyline(pts[0..n], 1.5, metricColor(g.m));
        }
    };
};
