//! nurnami-guard — Claude Code hooks for this repository (.claude/settings.json).
//!
//!   nurnami-guard edit   PreToolUse (Edit|Write|MultiEdit): existing tests are
//!                        the user's — an edit that changes or removes one (a
//!                        scenario file, a golden, a `test "…"` block, an
//!                        expectation) is refused with the reason; new tests and
//!                        new test files are fine.
//!   nurnami-guard stop   Stop: the headless suite (through nurnami-run) must be
//!                        green before work is called done; if it isn't, stopping
//!                        is refused with the failures (once per stop: a second
//!                        attempt in the same stop is let through).
//!
//! Agents get tests to pass by editing the tests far more often than anyone
//! would like (docs/research/agentic-testing-hangs.md); the tests are guarded
//! by a tool, not a request.
const std = @import("std");
const runs = @import("runs");

pub fn main(init: std.process.Init) !u8 {
    const arena = init.arena.allocator();
    const args = try init.minimal.args.toSlice(arena);
    if (args.len < 2) {
        std.debug.print("usage: nurnami-guard edit|stop  (hook JSON on stdin)\n", .{});
        return 2;
    }
    var in_buf: [1 << 16]u8 = undefined;
    var r = std.Io.File.stdin().reader(init.io, &in_buf);
    const input = try r.interface.allocRemaining(arena, .limited(16 << 20));
    const parsed = std.json.parseFromSliceLeaky(std.json.Value, arena, input, .{}) catch {
        std.debug.print("nurnami-guard: unreadable hook input\n", .{});
        return 0; // never block on our own failure
    };
    arena_ = arena;
    io_ = init.io;
    if (std.mem.eql(u8, args[1], "edit")) return guardEdit(parsed);
    if (std.mem.eql(u8, args[1], "stop")) {
        // The build cache kept under its limit before the check builds.
        if (runs.trimCache(arena, init.io, ".zig-cache", runs.cacheLimit(init.environ_map)) catch null) |t|
            std.debug.print("build cache: {d} old entries removed, {d} → {d} MB\n", .{ t.removed, t.before >> 20, t.after >> 20 });
        return guardStop(arena, init, parsed);
    }
    return 2;
}

fn str(v: std.json.Value, key: []const u8) ?[]const u8 {
    if (v != .object) return null;
    const x = v.object.get(key) orelse return null;
    return if (x == .string) x.string else null;
}

/// What makes text existing test code: a test block or an expectation.
fn hasTest(text: []const u8) bool {
    return std.mem.indexOf(u8, text, "test \"") != null or std.mem.indexOf(u8, text, "std.testing.expect") != null or std.mem.indexOf(u8, text, "testing.expect") != null;
}

/// `new` is `old` with whole lines added before or after it.
fn onlyAdds(old: []const u8, new: []const u8) bool {
    if (std.mem.startsWith(u8, new, old)) {
        const rest = new[old.len..];
        return rest.len == 0 or rest[0] == '\n' or (old.len > 0 and old[old.len - 1] == '\n');
    }
    if (std.mem.endsWith(u8, new, old)) {
        const rest = new[0 .. new.len - old.len];
        return rest.len == 0 or rest[rest.len - 1] == '\n' or (old.len > 0 and old[0] == '\n');
    }
    return false;
}

fn guarded(path: []const u8) bool {
    return std.mem.endsWith(u8, path, "/scenarios.zig") or std.mem.indexOf(u8, path, "/tests/golden/") != null;
}

fn refuse(comptime why: []const u8, args: anytype) u8 {
    std.debug.print("Refused: " ++ why ++ "\nExisting tests and expectations are the user's: changing or removing one needs their go-ahead. Fix the code instead, or ask the user (say which test and why).\n", args);
    return 2;
}

var arena_: std.mem.Allocator = undefined;
var io_: std.Io = undefined;

/// The file as committed (git show HEAD:<path>), or null (not in git).
fn committed(gpa: std.mem.Allocator, io: std.Io, path: []const u8) ?[]const u8 {
    const spec = std.fmt.allocPrint(gpa, "HEAD:./{s}", .{std.fs.path.basename(path)}) catch return null;
    const dir = std.fs.path.dirname(path) orelse ".";
    var child = std.process.spawn(io, .{ .argv = &.{ "git", "-C", dir, "show", spec }, .stdout = .pipe, .stderr = .ignore }) catch return null;
    var buf: [1 << 16]u8 = undefined;
    var rd = child.stdout.?.reader(io, &buf);
    const text = rd.interface.allocRemaining(gpa, .limited(64 << 20)) catch null;
    const term = child.wait(io) catch return null;
    if (term != .exited or term.exited != 0) return null;
    return text;
}

fn guardEdit(v: std.json.Value) u8 {
    const tool = str(v, "tool_name") orelse return 0;
    const ti = (if (v == .object) v.object.get("tool_input") else null) orelse return 0;
    const path = str(ti, "file_path") orelse return 0;
    if (!std.mem.endsWith(u8, path, ".zig") and std.mem.indexOf(u8, path, "/tests/golden/") == null) return 0;
    if (std.mem.eql(u8, tool, "Write")) {
        // A new file is fine; overwriting one with tests in it is not.
        const linux = std.os.linux;
        var pz: [4096]u8 = undefined;
        const p = std.fmt.bufPrintSentinel(&pz, "{s}", .{path}, 0) catch return 0;
        const r = linux.open(p, .{ .ACCMODE = .RDONLY }, 0);
        if (linux.errno(r) != .SUCCESS) return 0; // a new file
        const fd: i32 = @intCast(r);
        defer _ = linux.close(fd);
        var buf: [1 << 20]u8 = undefined;
        const n = linux.read(fd, &buf, buf.len);
        if (linux.errno(n) != .SUCCESS) return 0;
        if (guarded(path) or hasTest(buf[0..n])) return refuse("overwriting {s}, which holds tests", .{path});
        return 0;
    }
    // Edit / MultiEdit: what is replaced must not be test code (adding is fine:
    // new text may hold new tests).
    var olds: [64][]const u8 = undefined;
    var n: usize = 0;
    if (str(ti, "old_string")) |o| {
        olds[n] = o;
        n += 1;
    }
    if (ti == .object) if (ti.object.get("edits")) |edits| if (edits == .array) for (edits.array.items) |e| {
        if (str(e, "old_string")) |o| if (n < olds.len) {
            olds[n] = o;
            n += 1;
        };
    };
    // Existing = committed: text not in the file's HEAD version is new work
    // (this session's, uncommitted) and free to change.
    const head = committed(arena_, io_, path);
    for (olds[0..n]) |o| {
        if (head) |h| if (std.mem.indexOf(u8, h, o) == null) continue;
        if (hasTest(o)) return refuse("this edit changes existing test code in {s}", .{path});
        if (guarded(path) and o.len > 0) {
            // In a scenario file only appending is free: the replaced text must
            // reappear unchanged in the new one.
            const news = str(ti, "new_string") orelse "";
            if (!onlyAdds(o, news)) return refuse("this edit changes {s} (scenario tests)", .{path});
        }
    }
    return 0;
}

fn guardStop(arena: std.mem.Allocator, init: std.process.Init, v: std.json.Value) !u8 {
    // A second stop attempt after we refused once: let it through (no loops).
    if (v == .object) if (v.object.get("stop_hook_active")) |a| if (a == .bool and a.bool) return 0;
    const run = "zig-out/bin/nurnami-run";
    var child = std.process.spawn(init.io, .{
        // zig build test prints nothing while its tests run (minutes after a
        // rebuild): no stall limit short of the timeout; hangs inside are caught
        // by virtual time's own limit and the tests' budgets.
        .argv = &.{ run, "--stall", "900", "--timeout", "900", "stop-check", "--", "zig", "build", "test" },
        .stdout = .ignore,
        .stderr = .ignore,
    }) catch return 0; // no runner built: nothing to check with
    const term = try child.wait(init.io);
    const ok = switch (term) {
        .exited => |c| c == 0,
        else => false,
    };
    if (ok) return 0;
    // The failures, from the run's log.
    var show = std.process.spawn(init.io, .{ .argv = &.{ run, "--show", "stop-check", "--failures" }, .stdout = .pipe, .stderr = .pipe }) catch return 0;
    var buf: [1 << 16]u8 = undefined;
    var rd = show.stderr.?.reader(init.io, &buf);
    const text = rd.interface.allocRemaining(arena, .limited(64 << 10)) catch "";
    _ = show.wait(init.io) catch {};
    std.debug.print("The test suite isn't green (run stop-check; watch it in nurnami-runs):\n{s}\nFix it before stopping, or tell the user what's failing and why.\n", .{text[0..@min(text.len, 6000)]});
    return 2;
}
