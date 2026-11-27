//! nurnami-guard — Claude Code hooks for this repository (.claude/settings.json).
//!
//!   nurnami-guard edit   PreToolUse (Edit|Write|MultiEdit): existing tests are
//!                        the user's — an edit that changes or removes one (a
//!                        scenario file, a golden, a `test "…"` block, an
//!                        expectation) is refused with the reason; new tests and
//!                        new test files are fine. (Not wired in
//!                        .claude/settings.json at present — the user's choice;
//!                        it works when a PreToolUse hook runs it.)
//!   nurnami-guard stop   Stop: the headless suite (through nurnami-run) must be
//!                        green before work is called done; if it isn't, stopping
//!                        is refused with the failures (once per stop: a second
//!                        attempt in the same stop is let through).
//!
//! Agents get tests to pass by editing the tests far more often than anyone
//! would like (docs/research/agentic-testing-hangs.md); the tests are guarded
//! by a tool, not a request (where the hook is installed).
const std = @import("std");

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
    // (The build cache is kept under its limit by the nurnami-run it starts.)
    if (std.mem.eql(u8, args[1], "stop")) return guardStop(init, parsed);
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
    // new text may hold new tests). Each edit: its old text, its own new text.
    const Change = struct { old: []const u8, new: []const u8 };
    var changes: std.ArrayList(Change) = .empty;
    if (str(ti, "old_string")) |o| changes.append(arena_, .{ .old = o, .new = str(ti, "new_string") orelse "" }) catch return 0;
    if (ti == .object) if (ti.object.get("edits")) |edits| if (edits == .array) for (edits.array.items) |e| {
        if (str(e, "old_string")) |o| changes.append(arena_, .{ .old = o, .new = str(e, "new_string") orelse "" }) catch return 0;
    };
    // Existing = committed: text not in the file's HEAD version is new work
    // (this session's, uncommitted) and free to change.
    const head = committed(arena_, io_, path);
    for (changes.items) |ch| if (refusal(path, head, ch.old, ch.new)) |code| return code;
    return 0;
}

/// Why one replacement of `old` by `new` in `path` is refused (null: it's fine).
fn refusal(path: []const u8, head: ?[]const u8, old: []const u8, new: []const u8) ?u8 {
    if (head) |h| if (std.mem.indexOf(u8, h, old) == null) return null;
    if (hasTest(old)) return refuse("this edit changes existing test code in {s}", .{path});
    // In a scenario file only appending is free: the replaced text must
    // reappear unchanged in the new one.
    if (guarded(path) and old.len > 0 and !onlyAdds(old, new)) return refuse("this edit changes {s} (scenario tests)", .{path});
    return null;
}

test "a MultiEdit appending to a scenario file is judged edit by edit" {
    const path = "/x/lib/editor/scenarios.zig";
    const head = "const a = 1;\nconst b = 2;\n";
    // Each edit appends after its own old text: fine.
    try std.testing.expectEqual(@as(?u8, null), refusal(path, head, "const a = 1;\n", "const a = 1;\nconst a2 = 3;\n"));
    try std.testing.expectEqual(@as(?u8, null), refusal(path, head, "const b = 2;\n", "const b = 2;\nconst b2 = 4;\n"));
    // Changing one: refused.
    try std.testing.expectEqual(@as(?u8, 2), refusal(path, head, "const b = 2;\n", "const b = 5;\n"));
}

fn guardStop(init: std.process.Init, v: std.json.Value) !u8 {
    // A second stop attempt after we refused once: let it through (no loops).
    if (v == .object) if (v.object.get("stop_hook_active")) |a| if (a == .bool and a.bool) return 0;
    const run = "zig-out/bin/nurnami-run";
    // One run per session: concurrent sessions don't share a log.
    const session = str(v, "session_id") orelse "";
    var name_buf: [96]u8 = undefined;
    var name: std.ArrayList(u8) = .initBuffer(&name_buf);
    name.appendSliceBounded("stop-check") catch {};
    if (session.len > 0) name.appendBounded('-') catch {};
    for (session) |ch| if (std.ascii.isAlphanumeric(ch) or ch == '-') name.appendBounded(ch) catch break;
    var child = std.process.spawn(init.io, .{
        // zig build test prints nothing while its tests run (minutes after a
        // rebuild): no stall limit short of the timeout; hangs inside are caught
        // by virtual time's own limit and the tests' budgets. The timeout is
        // well under the hook's own (900 s in .claude/settings.json), so a
        // suite that runs out of time is reported, not cut off with the hook.
        .argv = &.{ run, "--stall", run_timeout, "--timeout", run_timeout, name.items, "--", "zig", "build", "test" },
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
    var show = std.process.spawn(init.io, .{ .argv = &.{ run, "--show", name.items, "--failures" }, .stdout = .ignore, .stderr = .pipe }) catch return 0;
    // Read to the end (a child blocked on a full pipe never exits), keep the
    // first part.
    var buf: [1 << 16]u8 = undefined;
    var rd = show.stderr.?.reader(init.io, &buf);
    var kept: [6000]u8 = undefined;
    var n: usize = 0;
    while (true) {
        const chunk = rd.interface.peekGreedy(1) catch break;
        const take = @min(chunk.len, kept.len - n);
        @memcpy(kept[n..][0..take], chunk[0..take]);
        n += take;
        rd.interface.toss(chunk.len);
    }
    _ = show.wait(init.io) catch {};
    std.debug.print("The test suite isn't green (run {s}; watch it in nurnami-runs):\n{s}\nFix it before stopping, or tell the user what's failing and why.\n", .{ name.items, kept[0..n] });
    return 2;
}

/// The check's limit: well under the Stop hook's 900 s.
const run_timeout = "780";
