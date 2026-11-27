//! org.freedesktop.portal.FileChooser: the desktop's own Open / Save dialogs, for
//! any app on the runtime. One request is a small state machine:
//!
//!   asking ──Response 0 (uris)──► chosen
//!          ──Response 1 / 2────► cancelled / failed
//!
//! As with every portal request, the Response match is made before the call (its
//! path follows from our handle token). The chosen files come back as file://
//! URIs; `paths` gives them decoded.
const FileChooser = @This();
const std = @import("std");
const dbus = @import("dbus");
const log = std.log.scoped(.portal);

const dest = "org.freedesktop.portal.Desktop";
const obj = "/org/freedesktop/portal/desktop";
const iface = "org.freedesktop.portal.FileChooser";

pub const State = enum { asking, chosen, cancelled, failed };

/// A named set of glob patterns ("Videos": *.mp4, *.mkv …).
pub const Filter = struct { name: [:0]const u8, globs: []const [:0]const u8 };

pub const Options = struct {
    title: [:0]const u8,
    /// Open: several files at once; folders instead of files.
    multiple: bool = false,
    directory: bool = false,
    /// Save: a suggested name and folder.
    save: bool = false,
    current_name: ?[:0]const u8 = null,
    current_folder: ?[]const u8 = null,
    filters: []const Filter = &.{},
};

gpa: std.mem.Allocator,
bus: *dbus.Bus,
state: State = .asking,
pending: ?dbus.Slot = null,
/// Chosen files as paths (owned).
chosen: std.ArrayList([]u8) = .empty,
/// For the host: what this request was for.
purpose: u32 = 0,

var next_token: u32 = 0;

pub fn start(gpa: std.mem.Allocator, bus: *dbus.Bus, o: Options) !*FileChooser {
    const self = try gpa.create(FileChooser);
    errdefer gpa.destroy(self);
    self.* = .{ .gpa = gpa, .bus = bus };
    next_token += 1;
    var tok_buf: [32]u8 = undefined;
    const tok = try std.fmt.bufPrintSentinel(&tok_buf, "nurnamifc{d}", .{next_token}, 0);
    var sender_buf: [64]u8 = undefined;
    const uniq = bus.uniqueName();
    const sender = sender_buf[0 .. uniq.len - 1];
    for (uniq[1..], sender) |ch, *x| x.* = if (ch == '.') '_' else ch;
    var path_buf: [192]u8 = undefined;
    const path = try std.fmt.bufPrintSentinel(&path_buf, "/org/freedesktop/portal/desktop/request/{s}/{s}", .{ sender, tok }, 0);
    self.pending = try bus.match(dest, path, "org.freedesktop.portal.Request", "Response", onResponse, self);
    errdefer self.pending.?.release();

    const m = try bus.method(dest, obj, iface, if (o.save) "SaveFile" else "OpenFile");
    try m.string(""); // no parent window handle
    try m.string(o.title);
    try m.beginOptions();
    try m.beginEntry("handle_token", "s");
    try m.string(tok);
    try m.endEntry();
    if (!o.save) {
        try m.beginEntry("multiple", "b");
        try m.boolean(o.multiple);
        try m.endEntry();
        try m.beginEntry("directory", "b");
        try m.boolean(o.directory);
        try m.endEntry();
    }
    if (o.current_name) |n| {
        try m.beginEntry("current_name", "s");
        try m.string(n);
        try m.endEntry();
    }
    if (o.current_folder) |f| {
        // ay, NUL-terminated.
        var buf: [4096]u8 = undefined;
        if (f.len < buf.len) {
            @memcpy(buf[0..f.len], f);
            buf[f.len] = 0;
            try m.beginEntry("current_folder", "ay");
            try m.bytes(buf[0 .. f.len + 1]);
            try m.endEntry();
        }
    }
    if (o.filters.len > 0) {
        // a(sa(us)): name, [(0 = glob, pattern)]
        try m.beginEntry("filters", "a(sa(us))");
        try m.open('a', "(sa(us))");
        for (o.filters) |flt| {
            try m.open('r', "sa(us)");
            try m.string(flt.name);
            try m.open('a', "(us)");
            for (flt.globs) |g| {
                try m.open('r', "us");
                try m.u32_(0);
                try m.string(g);
                try m.close();
            }
            try m.close();
            try m.close();
        }
        try m.close();
        try m.endEntry();
    }
    try m.endOptions();
    try bus.call(m, onCallReply, self);
    return self;
}

pub fn deinit(self: *FileChooser) void {
    if (self.pending) |p| p.release();
    for (self.chosen.items) |p| self.gpa.free(p);
    self.chosen.deinit(self.gpa);
    self.gpa.destroy(self);
}

pub fn done(self: *const FileChooser) bool {
    return self.state != .asking;
}

pub fn paths(self: *const FileChooser) []const []const u8 {
    return @ptrCast(self.chosen.items);
}

fn onCallReply(ctx: *anyopaque, r: dbus.Reader) void {
    const self: *FileChooser = @ptrCast(@alignCast(ctx));
    if (r.errorName()) |e| {
        log.err("file chooser call: {s}", .{e});
        self.state = .failed;
    }
}

fn onResponse(ctx: *anyopaque, r: dbus.Reader) void {
    const self: *FileChooser = @ptrCast(@alignCast(ctx));
    self.response(r) catch |e| {
        log.err("file chooser response: {t}", .{e});
        self.state = .failed;
    };
}

fn response(self: *FileChooser, r: dbus.Reader) !void {
    const code = try r.u32_();
    if (code != 0) {
        self.state = if (code == 1) .cancelled else .failed;
        return;
    }
    _ = try r.enter('a', "{sv}");
    while (try r.enter('e', "sv")) {
        const key = try r.string();
        if (std.mem.eql(u8, key, "uris")) {
            _ = try r.enter('v', "as");
            _ = try r.enter('a', "s");
            while (true) {
                const p = try r.peek() orelse break;
                if (p.kind != 's') break;
                const uri = try r.string();
                if (try pathOfUri(self.gpa, uri)) |path| try self.chosen.append(self.gpa, path);
            }
            try r.exit();
            try r.exit();
        } else try r.skip("v");
        try r.exit();
    }
    try r.exit();
    self.state = .chosen;
}

/// file:///a%20b → /a b (null: not a local file).
pub fn pathOfUri(gpa: std.mem.Allocator, uri: []const u8) !?[]u8 {
    const prefix = "file://";
    if (!std.mem.startsWith(u8, uri, prefix)) return null;
    const rest = uri[prefix.len..];
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(gpa);
    var i: usize = 0;
    while (i < rest.len) : (i += 1) {
        if (rest[i] == '%' and i + 2 < rest.len) {
            const v = std.fmt.parseInt(u8, rest[i + 1 .. i + 3], 16) catch {
                try out.append(gpa, rest[i]);
                continue;
            };
            try out.append(gpa, v);
            i += 2;
        } else try out.append(gpa, rest[i]);
    }
    return try out.toOwnedSlice(gpa);
}

test "file uris decode to paths" {
    const gpa = std.testing.allocator;
    const p = (try pathOfUri(gpa, "file:///home/me/My%20Videos/clip%231.mp4")).?;
    defer gpa.free(p);
    try std.testing.expectEqualStrings("/home/me/My Videos/clip#1.mp4", p);
    try std.testing.expect(try pathOfUri(gpa, "https://example.com/x") == null);
}
