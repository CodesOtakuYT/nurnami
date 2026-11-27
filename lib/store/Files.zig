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
