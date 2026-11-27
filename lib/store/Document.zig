//! A document an app edits and keeps on disk — whatever it is (an edit project,
//! a drawing): the app gives its bytes (`Codec`), the runtime does the rest the
//! same way for every app:
//!
//!   * Save / Save As / Open through the desktop's dialogs (or a path), written
//!     atomically (a temporary file renamed over the old one);
//!   * dirty tracking against the app's change counter (`version`), the title
//!     ("name — app", a "•" when unsaved);
//!   * autosave: while unsaved, every `autosave_ns` its bytes go to this run's
//!     recovery file in the app's state directory (recovery-<pid>.<ext>: two
//!     runs never share one); a clean exit (or a save) removes it, so one found
//!     at start-up whose run is gone is work a crash would have lost
//!     (`recovered`, never written over: autosave writes this run's own);
//!   * recent documents (most recent first), kept in the state directory.
//!
//! State machine of the dialogs: idle ──open/saveAs──► asking ──chosen──► idle
//! (the load / write done), cancelled ──► idle. An action waiting on a save
//! (`after_save`: "Save" answered to quit / new / open) belongs to that save:
//! done when it succeeded, dropped when it was cancelled or failed.
const Document = @This();
const std = @import("std");
const portal = @import("portal");
const Files = @import("Files.zig");
const log = std.log.scoped(.document);

pub const Codec = struct {
    ctx: *anyopaque,
    /// The document's bytes (caller frees).
    save: *const fn (ctx: *anyopaque, gpa: std.mem.Allocator, path: []const u8) anyerror![]u8,
    /// Replace the document with these bytes (from `path`, to resolve relative
    /// references).
    load: *const fn (ctx: *anyopaque, bytes: []const u8, path: []const u8) anyerror!void,
    /// A counter that changes with every edit (undo included): dirty = it moved.
    version: *const fn (ctx: *anyopaque) u64,
    /// Become a new, empty document.
    reset: *const fn (ctx: *anyopaque) anyerror!void,
};

/// What would discard the document as it is: done at once when it's saved, else
/// asked about first (`asking`; the app shows it, `answer` decides).
pub const Action = enum { new, open, quit };
pub const Answer = enum { save, discard, cancel };

pub const Kind = struct {
    /// "Project", "Drawing" (dialog titles).
    noun: [:0]const u8,
    /// File extension without the dot.
    extension: [:0]const u8,
};

pub const Pending = enum { none, open, save_as };

/// Starts a file dialog (the runtime's `chooser()`).
pub const Chooser = struct {
    ctx: *anyopaque,
    start: *const fn (ctx: *anyopaque, o: portal.FileChooser.Options) anyerror!*portal.FileChooser,
};

/// The desktop's file dialogs (null: paths only — tests, scripts).
chooser: ?Chooser,
files: Files,
gpa: std.mem.Allocator,
kind: Kind,
codec: Codec,
/// Where it lives (owned); null: never saved.
path: ?[]u8 = null,
saved_version: u64,
autosave_ns: i64 = 30 * std.time.ns_per_s,
last_autosave: i64 = 0,
autosaved_version: u64,
dialog: ?*portal.FileChooser = null,
pending: Pending = .none,
/// An action waiting for the user's answer (the document has unsaved changes).
asking: ?Action = null,
/// An action to do once the save under way completes.
after_save: ?Action = null,
/// Quitting is allowed now (the app leaves its loop).
quit_ok: bool = false,
recent: std.ArrayList([]u8) = .empty,
/// A recovery file from a previous run that didn't exit cleanly (owned path).
recovered: ?[]u8 = null,
/// Told after an open / save completes or fails (for the app's messages).
on_event: ?struct { ctx: *anyopaque, f: *const fn (ctx: *anyopaque, e: Event) void } = null,
title_buf: [256]u8 = undefined,

pub const Event = union(enum) { opened: []const u8, saved: []const u8, failed: anyerror };

const max_recent = 12;

pub fn init(gpa: std.mem.Allocator, chooser: ?Chooser, files: Files, kind: Kind, codec: Codec) !Document {
    var d: Document = .{ .chooser = chooser, .files = files, .gpa = gpa, .kind = kind, .codec = codec, .saved_version = codec.version(codec.ctx), .autosaved_version = codec.version(codec.ctx) };
    d.loadRecent() catch |e| log.warn("recent: {t}", .{e});
    // A recovery file left behind by a run that's gone: one that didn't finish
    // cleanly (another one running keeps its own).
    const found = try files.stateFiles(gpa, "recovery", kind.extension);
    defer {
        for (found) |p| gpa.free(p);
        gpa.free(found);
    }
    for (found) |p| if (d.recovered == null and !runAlive(files, p)) {
        d.recovered = try gpa.dupe(u8, p);
    };
    return d;
}

/// The run a recovery file belongs to is still going ("recovery-<pid>.<ext>";
/// an older "recovery.<ext>": none).
fn runAlive(files: Files, path: []const u8) bool {
    const name = std.fs.path.stem(path);
    const dash = std.mem.indexOfScalar(u8, name, '-') orelse return false;
    const pid = std.fmt.parseInt(i32, name[dash + 1 ..], 10) catch return false;
    if (pid == std.os.linux.getpid()) return true; // ours
    var buf: [32]u8 = undefined;
    return files.exists(std.fmt.bufPrint(&buf, "/proc/{d}", .{pid}) catch return false);
}

/// A clean exit: no recovery needed.
pub fn deinit(d: *Document) void {
    if (d.dialog) |c| c.deinit();
    d.dropRecovery();
    if (d.recovered) |p| d.gpa.free(p);
    if (d.path) |p| d.gpa.free(p);
    for (d.recent.items) |p| d.gpa.free(p);
    d.recent.deinit(d.gpa);
}

pub fn dirty(d: *const Document) bool {
    return d.codec.version(d.codec.ctx) != d.saved_version;
}

/// "name — app" with "•" when unsaved (for the window title).
pub fn title(d: *Document, app: []const u8) []const u8 {
    const name = if (d.path) |p| std.fs.path.basename(p) else "Untitled";
    return std.fmt.bufPrint(&d.title_buf, "{s}{s} — {s}", .{ if (d.dirty()) "• " else "", name, app }) catch app;
}

/// Save where it lives, or ask where (Save As).
pub fn save(d: *Document) !void {
    const p = d.path orelse return d.saveAs();
    try d.writeTo(p);
}

pub fn saveAs(d: *Document) !void {
    if (d.dialog != null) return;
    var name_buf: [128]u8 = undefined;
    const name = try std.fmt.bufPrintSentinel(&name_buf, "{s}.{s}", .{ if (d.path) |p| std.fs.path.stem(p) else "Untitled", d.kind.extension }, 0);
    var glob_buf: [32]u8 = undefined;
    const glob = try std.fmt.bufPrintSentinel(&glob_buf, "*.{s}", .{d.kind.extension}, 0);
    var title_buf: [64]u8 = undefined;
    d.dialog = try (d.chooser orelse return error.NoDialogs).start((d.chooser orelse unreachable).ctx, .{
        .title = try std.fmt.bufPrintSentinel(&title_buf, "Save {s}", .{d.kind.noun}, 0),
        .save = true,
        .current_name = name,
        .current_folder = if (d.path) |p| std.fs.path.dirname(p) else null,
        .filters = &.{.{ .name = d.kind.noun, .globs = &.{glob} }},
    });
    d.pending = .save_as;
}

/// Ask which document to open.
pub fn open(d: *Document) !void {
    if (d.dialog != null) return;
    var glob_buf: [32]u8 = undefined;
    const glob = try std.fmt.bufPrintSentinel(&glob_buf, "*.{s}", .{d.kind.extension}, 0);
    var title_buf: [64]u8 = undefined;
    d.dialog = try (d.chooser orelse return error.NoDialogs).start((d.chooser orelse unreachable).ctx, .{
        .title = try std.fmt.bufPrintSentinel(&title_buf, "Open {s}", .{d.kind.noun}, 0),
        .filters = &.{.{ .name = d.kind.noun, .globs = &.{glob} }},
    });
    d.pending = .open;
}

/// New / open / quit: at once if nothing is unsaved, else ask first.
pub fn request(d: *Document, a: Action) !void {
    if (d.dirty()) {
        d.asking = a;
        return;
    }
    try d.perform(a);
}

/// The user's answer to `asking`.
pub fn answer(d: *Document, ans: Answer) !void {
    const a = d.asking orelse return;
    d.asking = null;
    switch (ans) {
        .cancel => {},
        .discard => try d.perform(a),
        .save => {
            // Saved where it lives right away; else once the dialog chose where
            // (the action waits on that save, and goes with it if it doesn't
            // happen).
            if (d.path != null) {
                try d.save();
                try d.perform(a);
            } else {
                d.after_save = a;
                errdefer d.after_save = null;
                try d.saveAs();
            }
        },
    }
}

fn perform(d: *Document, a: Action) !void {
    switch (a) {
        .new => {
            try d.codec.reset(d.codec.ctx);
            if (d.path) |p| d.gpa.free(p);
            d.path = null;
            d.saved_version = d.codec.version(d.codec.ctx);
            d.autosaved_version = d.saved_version;
            d.dropRecovery();
        },
        .open => try d.open(),
        .quit => d.quit_ok = true,
    }
}

/// Load the document at `path` (it becomes where it lives).
pub fn openPath(d: *Document, path: []const u8) !void {
    const bytes = try d.files.read(d.gpa, path, 512 << 20);
    defer d.gpa.free(bytes);
    try d.codec.load(d.codec.ctx, bytes, path);
    try d.setPath(path);
    d.saved_version = d.codec.version(d.codec.ctx);
    d.autosaved_version = d.saved_version;
    d.event(.{ .opened = path });
}

/// The recovered work instead of what's open: unsaved, and no longer where the
/// open document lives ("Save" asks where). It becomes this run's to recover.
pub fn restoreRecovered(d: *Document) !void {
    const p = d.recovered orelse return;
    const bytes = try d.files.read(d.gpa, p, 512 << 20);
    defer d.gpa.free(bytes);
    try d.codec.load(d.codec.ctx, bytes, p);
    d.saved_version = d.codec.version(d.codec.ctx) -% 1; // unsaved
    if (d.path) |old| d.gpa.free(old);
    d.path = null;
    // Kept as this run's recovery (written first), the left-over file goes.
    try d.autosave();
    d.files.delete(p);
    d.gpa.free(p);
    d.recovered = null;
}

pub fn discardRecovered(d: *Document) void {
    const p = d.recovered orelse return;
    d.files.delete(p);
    d.gpa.free(p);
    d.recovered = null;
}

/// Per app frame: finished dialogs acted on; autosave when due.
pub fn tick(d: *Document) void {
    if (d.dialog) |c| if (c.done()) {
        // The action waiting on this dialog's save: done below if it saved;
        // dropped otherwise (cancelled, failed).
        const then = d.after_save;
        d.after_save = null;
        defer {
            c.deinit();
            d.dialog = null;
            d.pending = .none;
        }
        if (c.state == .chosen and c.paths().len > 0) {
            const p = c.paths()[0];
            switch (d.pending) {
                .open => d.openPath(p) catch |e| d.event(.{ .failed = e }),
                .save_as => {
                    // The dialog may hand back a name without our extension.
                    const with = if (std.mem.endsWith(u8, p, d.kind.extension)) d.gpa.dupe(u8, p) else std.fmt.allocPrint(d.gpa, "{s}.{s}", .{ p, d.kind.extension });
                    if (with) |w| {
                        defer d.gpa.free(w);
                        d.writeTo(w) catch |e| d.event(.{ .failed = e });
                    } else |e| d.event(.{ .failed = e });
                    // Saved for an action waiting on it: do it now.
                    if (then) |a| if (!d.dirty()) {
                        d.perform(a) catch |e| d.event(.{ .failed = e });
                    };
                },
                .none => {},
            }
        }
    };
    const now = @import("sys").time.monotonicNs();
    const v = d.codec.version(d.codec.ctx);
    if (d.dirty() and v != d.autosaved_version and now - d.last_autosave >= d.autosave_ns) {
        d.last_autosave = now;
        d.autosaved_version = v;
        d.autosave() catch |e| log.warn("autosave: {t}", .{e});
    }
}

fn writeTo(d: *Document, path: []const u8) !void {
    const bytes = try d.codec.save(d.codec.ctx, d.gpa, path);
    defer d.gpa.free(bytes);
    try d.files.writeAtomic(path, bytes);
    try d.setPath(path);
    d.saved_version = d.codec.version(d.codec.ctx);
    d.dropRecovery();
    d.event(.{ .saved = path });
}

fn autosave(d: *Document) !void {
    const p = try d.recoveryPath();
    defer d.gpa.free(p);
    // Saved as if where it lives (its relative references stay right).
    const bytes = try d.codec.save(d.codec.ctx, d.gpa, d.path orelse p);
    defer d.gpa.free(bytes);
    try d.files.writeAtomic(p, bytes);
}

/// This run's recovery file goes (a previous run's stays until restored or
/// discarded: it's another file).
fn dropRecovery(d: *Document) void {
    const p = d.recoveryPath() catch |e| return log.warn("recovery: {t}", .{e});
    defer d.gpa.free(p);
    d.files.delete(p);
}

/// This run's recovery file: recovery-<pid>.<ext>.
fn recoveryPath(d: *const Document) ![]u8 {
    var buf: [32]u8 = undefined;
    return d.files.statePath(d.gpa, d.kind.extension, try std.fmt.bufPrint(&buf, "recovery-{d}", .{std.os.linux.getpid()}));
}

fn setPath(d: *Document, path: []const u8) !void {
    const own = try d.gpa.dupe(u8, path);
    if (d.path) |p| d.gpa.free(p);
    d.path = own;
    try d.addRecent(path);
}

fn event(d: *Document, e: Event) void {
    if (d.on_event) |h| h.f(h.ctx, e);
}

// ── recent documents ──

fn recentPath(d: *const Document) ![]u8 {
    return d.files.statePath(d.gpa, d.kind.extension, "recent");
}

fn loadRecent(d: *Document) !void {
    const p = try d.recentPath();
    defer d.gpa.free(p);
    const bytes = d.files.read(d.gpa, p, 1 << 20) catch return;
    defer d.gpa.free(bytes);
    var it = std.mem.tokenizeScalar(u8, bytes, '\n');
    while (it.next()) |line| if (d.recent.items.len < max_recent) try d.recent.append(d.gpa, try d.gpa.dupe(u8, line));
}

fn addRecent(d: *Document, path: []const u8) !void {
    for (d.recent.items, 0..) |r, i| if (std.mem.eql(u8, r, path)) {
        d.gpa.free(d.recent.orderedRemove(i));
        break;
    };
    try d.recent.insert(d.gpa, 0, try d.gpa.dupe(u8, path));
    while (d.recent.items.len > max_recent) d.gpa.free(d.recent.pop().?);
    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(d.gpa);
    for (d.recent.items) |r| {
        try out.appendSlice(d.gpa, r);
        try out.append(d.gpa, '\n');
    }
    const p = try d.recentPath();
    defer d.gpa.free(p);
    d.files.writeAtomic(p, out.items) catch |e| log.warn("recent: {t}", .{e});
}

test "document: save, dirty, reopen, recent, autosave recovery" {
    const gpa = std.testing.allocator;
    var t = try Files.Testing.init(gpa);
    defer t.deinit(gpa);
    const files = t.files("doc-test");
    const Model = struct {
        text: std.ArrayList(u8) = .empty,
        version: u64 = 0,
        fn saveFn(ctx: *anyopaque, a: std.mem.Allocator, _: []const u8) anyerror![]u8 {
            const m: *@This() = @ptrCast(@alignCast(ctx));
            return a.dupe(u8, m.text.items);
        }
        fn loadFn(ctx: *anyopaque, bytes: []const u8, _: []const u8) anyerror!void {
            const m: *@This() = @ptrCast(@alignCast(ctx));
            m.text.clearRetainingCapacity();
            try m.text.appendSlice(std.testing.allocator, bytes);
            m.version += 1;
        }
        fn ver(ctx: *anyopaque) u64 {
            const m: *@This() = @ptrCast(@alignCast(ctx));
            return m.version;
        }
        fn resetFn(ctx: *anyopaque) anyerror!void {
            const m: *@This() = @ptrCast(@alignCast(ctx));
            m.text.clearRetainingCapacity();
            m.version += 1;
        }
        fn codec(m: *@This()) Codec {
            return .{ .ctx = m, .save = saveFn, .load = loadFn, .version = ver, .reset = resetFn };
        }
    };
    var m: Model = .{};
    defer m.text.deinit(gpa);
    const kind: Kind = .{ .noun = "Note", .extension = "note" };
    const path = try std.fmt.allocPrint(gpa, "{s}/a.note", .{t.root});
    defer gpa.free(path);
    {
        var d = try init(gpa, null, files, kind, m.codec());
        defer d.deinit();
        try std.testing.expect(!d.dirty());
        try m.text.appendSlice(gpa, "hello");
        m.version += 1;
        try std.testing.expect(d.dirty());
        try std.testing.expectEqualStrings("• Untitled — app", d.title("app"));
        // Autosave goes to the recovery file while unsaved.
        d.autosave_ns = 0;
        d.tick();
        const rec = try d.recoveryPath();
        defer gpa.free(rec);
        try std.testing.expect(files.exists(rec));
        try d.writeTo(path);
        try std.testing.expect(!d.dirty());
        try std.testing.expect(!files.exists(rec)); // saved: no recovery needed
        try std.testing.expectEqualStrings("a.note — app", d.title("app"));
        // Unsaved work at "crash" time: autosaved, and deinit isn't reached cleanly
        // — simulate by autosaving and then not dropping it.
        try m.text.appendSlice(gpa, " world");
        m.version += 1;
        d.tick();
        try std.testing.expect(files.exists(rec));
        // (A clean exit drops it: deinit.)
    }
    {
        var d = try init(gpa, null, files, kind, m.codec());
        defer d.deinit();
        try std.testing.expect(d.recovered == null); // the clean exit removed it
        try std.testing.expectEqual(@as(usize, 1), d.recent.items.len);
        try std.testing.expectEqualStrings(path, d.recent.items[0]);
        try d.openPath(path);
        try std.testing.expectEqualStrings("hello", m.text.items);
        try std.testing.expect(!d.dirty());
    }
}

const TestModel = struct {
    version: u64 = 0,
    fn saveFn(_: *anyopaque, a: std.mem.Allocator, _: []const u8) anyerror![]u8 {
        return a.dupe(u8, "now");
    }
    fn loadFn(ctx: *anyopaque, _: []const u8, _: []const u8) anyerror!void {
        const m: *@This() = @ptrCast(@alignCast(ctx));
        m.version += 1;
    }
    fn ver(ctx: *anyopaque) u64 {
        const m: *@This() = @ptrCast(@alignCast(ctx));
        return m.version;
    }
    fn resetFn(ctx: *anyopaque) anyerror!void {
        const m: *@This() = @ptrCast(@alignCast(ctx));
        m.version += 1;
    }
    fn codec(m: *@This()) Codec {
        return .{ .ctx = m, .save = saveFn, .load = loadFn, .version = ver, .reset = resetFn };
    }
};

test "document: a save that doesn't happen drops the action waiting on it" {
    const gpa = std.testing.allocator;
    var t = try Files.Testing.init(gpa);
    defer t.deinit(gpa);
    var m: TestModel = .{};
    var d = try init(gpa, null, t.files("doc-test"), .{ .noun = "Note", .extension = "note" }, m.codec());
    defer d.deinit();
    m.version += 1; // unsaved
    try d.request(.quit);
    try std.testing.expectEqual(@as(?Action, .quit), d.asking);
    // "Save": no dialog to ask where (it fails): quitting isn't pending after.
    try std.testing.expectError(error.NoDialogs, d.answer(.save));
    try std.testing.expect(d.after_save == null);
    try std.testing.expect(!d.quit_ok);
}

test "document: autosave never writes over a recovered file; another run's is left alone" {
    const gpa = std.testing.allocator;
    var t = try Files.Testing.init(gpa);
    defer t.deinit(gpa);
    const files = t.files("doc-test");
    // A run that crashed (its process gone) left its work.
    const left = try files.statePath(gpa, "note", "recovery-999999999");
    defer gpa.free(left);
    try files.writeAtomic(left, "lost work");
    var m: TestModel = .{};
    var d = try init(gpa, null, files, .{ .noun = "Note", .extension = "note" }, m.codec());
    defer d.deinit();
    try std.testing.expectEqualStrings(left, d.recovered.?);
    // Edits before deciding: autosaved into this run's own file.
    m.version += 1;
    d.autosave_ns = 0;
    d.tick();
    const kept = try files.read(gpa, left, 100);
    defer gpa.free(kept);
    try std.testing.expectEqualStrings("lost work", kept);
    const own = try d.recoveryPath();
    defer gpa.free(own);
    try std.testing.expect(files.exists(own));
    // Restored: it's ours now, unsaved, nowhere yet.
    try d.restoreRecovered();
    try std.testing.expect(d.path == null and d.dirty());
    try std.testing.expect(!files.exists(left));
}
