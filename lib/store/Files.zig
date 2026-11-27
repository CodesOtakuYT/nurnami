//! The process's files, as every app uses them: whole-file reads, atomic writes
//! (a temporary file renamed over), and the app's state directory
//! ($XDG_STATE_HOME/nurnami/<app>/, made on first use) for its recent lists,
//! settings and recovery files.
const Files = @This();
const std = @import("std");

io: std.Io,
env: *const std.process.Environ.Map,
/// The app's name (its state directory).
app: []const u8,

/// <state dir>/<stem>.<ext>. Caller frees.
pub fn statePath(f: Files, gpa: std.mem.Allocator, ext: []const u8, stem: []const u8) ![]u8 {
    const base = if (f.env.get("XDG_STATE_HOME")) |s| try std.fs.path.join(gpa, &.{ s, "nurnami", f.app }) else try std.fs.path.join(gpa, &.{ f.env.get("HOME") orelse return error.NoHome, ".local", "state", "nurnami", f.app });
    defer gpa.free(base);
    try std.Io.Dir.cwd().createDirPath(f.io, base);
    return std.fmt.allocPrint(gpa, "{s}/{s}.{s}", .{ base, stem, ext });
}

/// The files in the state directory named <prefix>*.<ext> (full paths; caller
/// frees each and the list).
pub fn stateFiles(f: Files, gpa: std.mem.Allocator, prefix: []const u8, ext: []const u8) ![][]u8 {
    const any = try f.statePath(gpa, ext, "x");
    defer gpa.free(any);
    const dir = std.fs.path.dirname(any).?;
    var d = try std.Io.Dir.cwd().openDir(f.io, dir, .{ .iterate = true });
    defer d.close(f.io);
    var out: std.ArrayList([]u8) = .empty;
    errdefer {
        for (out.items) |p| gpa.free(p);
        out.deinit(gpa);
    }
    var it = d.iterate();
    while (try it.next(f.io)) |e| {
        if (e.kind != .file or !std.mem.startsWith(u8, e.name, prefix) or !std.mem.endsWith(u8, e.name, ext)) continue;
        if (e.name.len <= ext.len or e.name[e.name.len - ext.len - 1] != '.') continue;
        try out.append(gpa, try std.fs.path.join(gpa, &.{ dir, e.name }));
    }
    return out.toOwnedSlice(gpa);
}

pub fn read(f: Files, gpa: std.mem.Allocator, path: []const u8, limit: usize) ![]u8 {
    return std.Io.Dir.cwd().readFileAlloc(f.io, path, gpa, .limited(limit));
}

/// Written whole or not at all: into a temporary file, flushed to the disk,
/// then renamed over (a crash leaves the old file or the new, never an empty
/// one).
pub fn writeAtomic(f: Files, path: []const u8, data: []const u8) !void {
    var tmp_buf: [4096]u8 = undefined;
    const tmp = try std.fmt.bufPrint(&tmp_buf, "{s}.tmp", .{path});
    {
        const file = try std.Io.Dir.cwd().createFile(f.io, tmp, .{});
        defer file.close(f.io);
        try file.writeStreamingAll(f.io, data);
        try file.sync(f.io);
    }
    try std.Io.Dir.rename(std.Io.Dir.cwd(), tmp, std.Io.Dir.cwd(), path, f.io);
}

/// `path` as an absolute, resolved path (it must exist). Caller frees.
pub fn absolute(f: Files, gpa: std.mem.Allocator, path: []const u8) ![]u8 {
    const z = try std.Io.Dir.cwd().realPathFileAlloc(f.io, path, gpa);
    defer gpa.free(z);
    return gpa.dupe(u8, z);
}

pub fn exists(f: Files, path: []const u8) bool {
    std.Io.Dir.cwd().access(f.io, path, .{}) catch return false;
    return true;
}

pub fn delete(f: Files, path: []const u8) void {
    std.Io.Dir.cwd().deleteFile(f.io, path) catch {};
}

/// The user's folders apps save into (the XDG user dirs).
pub const UserDir = enum { pictures, videos };

/// <the user's `which` folder>/nurnami, made on first use: where screenshots and
/// exports go. The folder is the XDG user dir ($XDG_CONFIG_HOME/user-dirs.dirs,
/// XDG_PICTURES_DIR / XDG_VIDEOS_DIR), or $HOME/Pictures / $HOME/Videos when the
/// user set none (the spec's default). Caller frees.
pub fn outputDir(f: Files, gpa: std.mem.Allocator, which: UserDir) ![]u8 {
    const home = f.env.get("HOME") orelse return error.NoHome;
    const cfg = if (f.env.get("XDG_CONFIG_HOME")) |c| try std.fs.path.join(gpa, &.{ c, "user-dirs.dirs" }) else try std.fs.path.join(gpa, &.{ home, ".config", "user-dirs.dirs" });
    defer gpa.free(cfg);
    const bytes: ?[]u8 = f.read(gpa, cfg, 64 << 10) catch |e| switch (e) {
        error.FileNotFound => null,
        else => return e,
    };
    defer if (bytes) |b| gpa.free(b);
    const key, const default = switch (which) {
        .pictures => .{ "XDG_PICTURES_DIR", "Pictures" },
        .videos => .{ "XDG_VIDEOS_DIR", "Videos" },
    };
    const base = try userDirFrom(gpa, bytes orelse "", key, home) orelse try std.fs.path.join(gpa, &.{ home, default });
    defer gpa.free(base);
    const dir = try std.fs.path.join(gpa, &.{ base, "nurnami" });
    errdefer gpa.free(dir);
    try std.Io.Dir.cwd().createDirPath(f.io, dir);
    return dir;
}

/// `key="…"` from a user-dirs.dirs file, $HOME expanded (null: not set).
fn userDirFrom(gpa: std.mem.Allocator, bytes: []const u8, key: []const u8, home: []const u8) !?[]u8 {
    var lines = std.mem.tokenizeScalar(u8, bytes, '\n');
    while (lines.next()) |raw| {
        const line = std.mem.trim(u8, raw, " \t\r");
        if (!std.mem.startsWith(u8, line, key) or line.len <= key.len or line[key.len] != '=') continue;
        const v = std.mem.trim(u8, line[key.len + 1 ..], "\"");
        if (v.len == 0) return null;
        if (std.mem.startsWith(u8, v, "$HOME")) return try std.mem.concat(gpa, u8, &.{ home, v[5..] });
        return try gpa.dupe(u8, v);
    }
    return null;
}

/// <dir>/<stem>.<ext>, or <stem>-2.<ext>, -3 … when that exists: a save never
/// overwrites an earlier one. Caller frees.
pub fn uniquePath(f: Files, gpa: std.mem.Allocator, dir: []const u8, stem: []const u8, ext: []const u8) ![]u8 {
    var i: u32 = 1;
    while (true) : (i += 1) {
        const p = if (i == 1) try std.fmt.allocPrint(gpa, "{s}/{s}.{s}", .{ dir, stem, ext }) else try std.fmt.allocPrint(gpa, "{s}/{s}-{d}.{s}", .{ dir, stem, i, ext });
        if (!f.exists(p)) return p;
        gpa.free(p);
    }
}

/// For tests: files under a temporary state directory.
pub const Testing = struct {
    tmp: std.testing.TmpDir,
    env: std.process.Environ.Map,
    root: []u8,

    pub fn init(gpa: std.mem.Allocator) !Testing {
        var tmp = std.testing.tmpDir(.{});
        errdefer tmp.cleanup();
        var buf: [4096]u8 = undefined;
        const n = try tmp.dir.realPath(std.testing.io, &buf);
        const root = try gpa.dupe(u8, buf[0..n]);
        var env: std.process.Environ.Map = .init(gpa);
        try env.put("XDG_STATE_HOME", root);
        try env.put("XDG_CONFIG_HOME", root);
        try env.put("HOME", root);
        return .{ .tmp = tmp, .env = env, .root = root };
    }
    pub fn files(t: *Testing, app: []const u8) Files {
        return .{ .io = std.testing.io, .env = &t.env, .app = app };
    }
    pub fn deinit(t: *Testing, gpa: std.mem.Allocator) void {
        t.env.deinit();
        gpa.free(t.root);
        t.tmp.cleanup();
    }
};

test "files: atomic writes, reads, the state directory" {
    const gpa = std.testing.allocator;
    var t = try Testing.init(gpa);
    defer t.deinit(gpa);
    const f = t.files("test-app");
    const p = try f.statePath(gpa, "txt", "notes");
    defer gpa.free(p);
    try std.testing.expect(std.mem.endsWith(u8, p, "/nurnami/test-app/notes.txt"));
    try std.testing.expect(!f.exists(p));
    try f.writeAtomic(p, "one");
    try f.writeAtomic(p, "two");
    const b = try f.read(gpa, p, 100);
    defer gpa.free(b);
    try std.testing.expectEqualStrings("two", b);
    const abs = try f.absolute(gpa, p);
    defer gpa.free(abs);
    try std.testing.expect(std.fs.path.isAbsolute(abs));
    f.delete(p);
    try std.testing.expect(!f.exists(p));
}

test "files: output folders from the user dirs, unique names" {
    const gpa = std.testing.allocator;
    var t = try Testing.init(gpa);
    defer t.deinit(gpa);
    const f = t.files("test-app");
    // No user-dirs.dirs: $HOME/Videos.
    const v = try f.outputDir(gpa, .videos);
    defer gpa.free(v);
    const want_v = try std.fs.path.join(gpa, &.{ t.root, "Videos", "nurnami" });
    defer gpa.free(want_v);
    try std.testing.expectEqualStrings(want_v, v);
    // Set: the user's folder, $HOME expanded.
    const cfg = try std.fs.path.join(gpa, &.{ t.root, "user-dirs.dirs" });
    defer gpa.free(cfg);
    try f.writeAtomic(cfg, "# comment\nXDG_PICTURES_DIR=\"$HOME/Bilder\"\n");
    const p = try f.outputDir(gpa, .pictures);
    defer gpa.free(p);
    const want_p = try std.fs.path.join(gpa, &.{ t.root, "Bilder", "nurnami" });
    defer gpa.free(want_p);
    try std.testing.expectEqualStrings(want_p, p);
    // Names never collide.
    const a = try f.uniquePath(gpa, p, "shot", "png");
    defer gpa.free(a);
    try f.writeAtomic(a, "x");
    const b = try f.uniquePath(gpa, p, "shot", "png");
    defer gpa.free(b);
    try std.testing.expect(std.mem.endsWith(u8, b, "/shot-2.png"));
}
