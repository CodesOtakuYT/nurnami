//! Scenario tests: the editor as people use it, headless.
//!
//! Each scenario drives the real `Workspace` — the same actions its panels send —
//! on the headless platform, under virtual time (see sys.time): playing six
//! seconds takes as long as decoding them, and every time measured is exact.
//! Assertions read what the engines publish (Player.Status, the session's last
//! export), never their internals. Every bug reported against the editor gets one.
const std = @import("std");
const rtm = @import("runtime");
const sys = rtm.sys;
const Workspace = @import("Workspace.zig");
const Project = @import("timeline").Project;
const Status = rtm.Player.Status;

const S = std.time.ns_per_s;
const ms = std.time.ns_per_ms;

/// An editor on the headless platform with its own state directory, opened on
/// copies of `files` in a scratch directory (exports land next to them).
const Harness = struct {
    gpa: std.mem.Allocator,
    rt: *rtm.Runtime,
    state: rtm.store.Files.Testing,
    ws: *Workspace,

    fn init(files: []const []const u8) !*Harness {
        const gpa = std.testing.allocator;
        const h = try gpa.create(Harness);
        errdefer gpa.destroy(h);
        h.gpa = gpa;
        h.state = try .init(gpa);
        errdefer h.state.deinit(gpa);
        // The media, copied beside the state (exports are written next to them).
        var copies: std.ArrayList([]const u8) = .empty;
        defer {
            for (copies.items) |c| gpa.free(c);
            copies.deinit(gpa);
        }
        for (files, 0..) |f, i| {
            const name = try std.fmt.allocPrint(gpa, "media{d}{s}", .{ i, std.fs.path.extension(f) });
            defer gpa.free(name);
            try std.Io.Dir.cwd().copyFile(f, h.state.tmp.dir, name, std.testing.io, .{});
            try copies.append(gpa, try std.fs.path.join(gpa, &.{ h.state.root, name }));
        }
        h.rt = try rtm.Runtime.create(gpa, .{ .headless = .{} });
        errdefer h.rt.destroy();
        h.rt.files = h.state.files("edit-test");
        h.ws = try gpa.create(Workspace);
        errdefer gpa.destroy(h.ws);
        try h.ws.init(h.rt, .{ .files = copies.items });
        return h;
    }

    fn deinit(h: *Harness) void {
        const gpa = h.gpa;
        h.ws.deinit();
        gpa.destroy(h.ws);
        h.rt.destroy();
        h.state.deinit(gpa);
        gpa.destroy(h);
    }

    /// One frame of the app: what its main loop does.
    fn frame(h: *Harness) !void {
        try h.ws.update();
        try h.rt.tick();
    }

    /// Frames until `cond` holds; error after `budget` of (virtual) time.
    fn until(h: *Harness, budget: i64, ctx: anytype, comptime cond: fn (@TypeOf(ctx), Status) bool) !void {
        const end = sys.time.monotonicNs() + budget;
        while (!cond(ctx, h.status())) {
            if (sys.time.monotonicNs() > end) {
                std.debug.print("scenario timed out: {any}\n", .{h.status()});
                return error.ScenarioTimeout;
            }
            try h.frame();
        }
    }

    /// Frames for `span` of time.
    fn run(h: *Harness, span: i64) !void {
        const end = sys.time.monotonicNs() + span;
        while (sys.time.monotonicNs() < end) try h.frame();
    }

    fn act(h: *Harness, a: Workspace.Action) !void {
        h.ws.act(a);
        try h.frame();
    }

    fn edit(h: *Harness, op: @import("ProjectSession.zig").Op) !void {
        try h.act(.{ .edit = op });
    }

    fn status(h: *const Harness) Status {
        return h.ws.player().status();
    }

    fn project(h: *const Harness) *Project {
        return &h.ws.session.project;
    }

    /// Paused (or landed) at `t`, its frame on screen.
    fn seek(h: *Harness, t: i64) !void {
        try h.ws.player().seek(t, .exact);
        try h.until(5 * S, t, struct {
            fn f(want: i64, st: Status) bool {
                return st.phase != .landing and st.playhead == want and st.frame != null;
            }
        }.f);
    }

    fn play(h: *Harness) !void {
        if (h.ws.player().paused()) try h.act(.toggle_pause);
    }

    /// Played to the end: the playhead got there through playing, and stops at
    /// the project's length.
    fn playToEnd(h: *Harness) !void {
        try h.play();
        try h.until(30 * S, {}, struct {
            fn f(_: void, st: Status) bool {
                return st.phase == .ended;
            }
        }.f);
        const st = h.status();
        try std.testing.expectEqual(h.project().duration(), st.playhead);
    }

    /// Playing from where it is: the playhead moves on and frames come.
    fn expectPlays(h: *Harness) !void {
        try h.play();
        const from = h.status().playhead;
        try h.run(500 * ms);
        const st = h.status();
        try std.testing.expectEqual(Status.Phase.playing, st.phase);
        try std.testing.expect(st.playhead > from + 300 * ms);
        try std.testing.expect(st.frame != null);
    }

    fn videoClips(h: *const Harness, ti: usize) []Project.Clip {
        return h.project().tracks.items[ti].clips.items;
    }

    fn select(h: *Harness, id: Project.ClipId) !void {
        try h.edit(.{ .toggle_select = id });
    }

    /// The Delete key on the selection (panels.keymap): what follows slides back.
    fn delete(h: *Harness) !void {
        try h.edit(.{ .remove = .{ .ripple = true } });
    }

    /// Split everything at `t`.
    fn splitAt(h: *Harness, t: i64) !void {
        try h.seek(t);
        try h.edit(.split);
    }
};

const fixture = @import("test_media").edit;

fn track(h: *const Harness, kind: Project.Kind) usize {
    for (h.project().tracks.items, 0..) |t, i| if (t.kind == kind) return i;
    unreachable;
}

// ── reported bugs ──

test "scenario: opening with nothing crashes nothing" {
    const h = try Harness.init(&.{});
    defer h.deinit();
    try h.run(200 * ms);
    try std.testing.expectEqual(@as(usize, 0), h.project().sources.items.len);
}

test "scenario: cut in thirds, first and last removed — the middle plays to its end" {
    const h = try Harness.init(&.{fixture});
    defer h.deinit();
    try h.splitAt(2 * S);
    try h.splitAt(4 * S);
    const v = track(h, .video);
    try std.testing.expectEqual(@as(usize, 3), h.videoClips(v).len);
    // Delete the first third, then the (now) last one.
    try h.select(h.videoClips(v)[0].id);
    try h.delete();
    const clips = h.videoClips(v);
    try h.select(clips[clips.len - 1].id);
    try h.delete();
    try std.testing.expectEqual(@as(usize, 1), h.videoClips(v).len);
    try h.seek(0);
    try h.playToEnd();
}

test "scenario: the middle slid to the start plays from the start" {
    const h = try Harness.init(&.{fixture});
    defer h.deinit();
    try h.splitAt(2 * S);
    try h.splitAt(4 * S);
    const v = track(h, .video);
    const mid = h.videoClips(v)[1];
    try h.edit(.{ .move = .{ .clip = mid.id, .track = v, .at = 0 } });
    try h.seek(0);
    try h.expectPlays();
}

test "scenario: deleting a clip closes the gap behind it" {
    const h = try Harness.init(&.{fixture});
    defer h.deinit();
    try h.splitAt(2 * S);
    const v = track(h, .video);
    const total = h.project().duration();
    try h.select(h.videoClips(v)[0].id);
    try h.delete();
    try std.testing.expectEqual(@as(i64, 0), h.videoClips(v)[0].at);
    try std.testing.expectEqual(total - 2 * S, h.project().duration());
}

test "scenario: seeking never shows the playhead anywhere but the target" {
    const h = try Harness.init(&.{fixture});
    defer h.deinit();
    for ([_]bool{ false, true }) |playing| {
        try h.seek(1 * S);
        if (playing) try h.play();
        try h.ws.player().seek(4 * S, .exact);
        // Every published playhead from the seek until it lands is the target.
        while (h.status().phase == .landing) {
            try std.testing.expectEqual(@as(i64, 4 * S), h.status().playhead);
            try h.frame();
        }
        try std.testing.expect(h.status().playhead >= 4 * S);
        if (playing) try h.act(.toggle_pause);
    }
}

test "scenario: a frame step moves exactly one frame, either way" {
    const h = try Harness.init(&.{fixture});
    defer h.deinit();
    try h.seek(2 * S);
    // Paused mid-frame, as a pause during playback leaves it.
    try h.play();
    try h.run(317 * ms);
    try h.act(.toggle_pause);
    const fr = h.ws.session.frameNs();
    for ([_]i8{ 1, 1, 1, -1, -1, -1, -1 }) |d| {
        const before = h.status().frame.?;
        try h.act(.{ .frame_step = d });
        try h.until(5 * S, {}, struct {
            fn landed(_: void, st: Status) bool {
                return st.phase == .paused and st.frame != null;
            }
        }.landed);
        const after = h.status().frame.?;
        try std.testing.expect(@abs((after - before) - @as(i64, d) * fr) < @divTrunc(fr, 2));
    }
}

test "scenario: a project shorter than a second ends at its length" {
    const h = try Harness.init(&.{fixture});
    defer h.deinit();
    const v = track(h, .video);
    const c = h.videoClips(v)[0];
    try h.edit(.{ .set_out = .{ .clip = c.id, .out = c.in + 500 * ms } });
    try std.testing.expectEqual(@as(i64, 500 * ms), h.project().duration());
    try h.seek(0);
    try h.playToEnd();
}

test "scenario: a video moved onto another layer brings its sound along" {
    const h = try Harness.init(&.{fixture});
    defer h.deinit();
    try h.edit(.{ .add_track = .video });
    const v = track(h, .video);
    const c = h.videoClips(v)[0];
    var other: ?usize = null;
    for (h.project().tracks.items, 0..) |t, i| if (t.kind == .video and i != v) {
        other = i;
    };
    try h.edit(.{ .move = .{ .clip = c.id, .track = other.?, .at = 1 * S } });
    // The video moved, and its linked sound with it (wherever it found room).
    try std.testing.expectEqual(@as(usize, 1), h.videoClips(other.?).len);
    var sound_at: ?i64 = null;
    for (h.project().tracks.items) |t| if (t.kind == .audio) for (t.clips.items) |a| if (a.link == c.link) {
        sound_at = a.at;
    };
    try std.testing.expectEqual(@as(?i64, 1 * S), sound_at);
}

test "scenario: an edit shows without seeking" {
    const h = try Harness.init(&.{fixture});
    defer h.deinit();
    try h.seek(3 * S);
    const v = track(h, .video);
    const c = h.videoClips(v)[0];
    var xf = c.xf;
    xf.scale = 0.5;
    try h.edit(.{ .transform = .{ .clip = c.id, .xf = xf } });
    // Paused where it was, the new composition's frame on screen — no seek.
    try h.until(2 * S, {}, struct {
        fn f(_: void, st: Status) bool {
            return st.phase == .paused and st.frame != null;
        }
    }.f);
    try std.testing.expectEqual(@as(i64, 3 * S), h.status().playhead);
}

test "scenario: smart export of a cut copies GOPs and draws only the edges" {
    const h = try Harness.init(&.{fixture});
    defer h.deinit();
    // Cut out 2.5 s–3.5 s: two edges inside GOPs.
    try h.splitAt(2500 * ms);
    try h.splitAt(3500 * ms);
    const v = track(h, .video);
    try h.select(h.videoClips(v)[1].id);
    try h.delete();
    try std.testing.expectEqual(@as(i64, 5 * S), h.project().duration());
    try h.edit(.{ .export_project = .{ .mode = .smart } });
    try h.until(60 * S, h, struct {
        fn f(x: *Harness, _: Status) bool {
            return x.ws.session.exporting == null;
        }
    }.f);
    const e = h.ws.session.last_export.?;
    errdefer std.debug.print("export: {any}\n", .{e.report});
    try std.testing.expectEqual(.done, e.outcome);
    // Five 1 s GOPs out: the untouched ones copied; the two cut ones re-encoded.
    try std.testing.expect(e.report.gops_copied >= 3);
    try std.testing.expect(e.report.drawn_ns <= 2 * S);
    try std.testing.expectEqual(@as(i64, 5 * S), e.report.copied_ns + e.report.drawn_ns);
}

test "scenario: many stacked tracks play and export" {
    const h = try Harness.init(&.{fixture});
    defer h.deinit();
    for (0..7) |_| try h.edit(.{ .place = .{ .source = 0, .at = 0 } });
    var layers: usize = 0;
    for (h.project().tracks.items) |t| if (t.kind == .video and t.clips.items.len > 0) {
        layers += 1;
    };
    try std.testing.expectEqual(@as(usize, 8), layers);
    try h.seek(0);
    try h.playToEnd();
    try h.edit(.{ .export_project = .{ .mode = .smart } });
    try h.until(120 * S, h, struct {
        fn f(x: *Harness, _: Status) bool {
            return x.ws.session.exporting == null;
        }
    }.f);
    try std.testing.expectEqual(.done, h.ws.session.last_export.?.outcome);
}
