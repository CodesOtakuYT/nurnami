//! Edit mode: the player's file cut on a timeline — an editor.Session (its cut,
//! the player playing it, thumbnails, export), shown by Ui's edit panel. Leaving
//! edit mode plays the whole file again; coming back resumes the cut.
const Edit = @This();
const std = @import("std");
const icons = @import("icons");
const editor = @import("editor");
const App = @import("App.zig");

pub const Op = editor.Session.Op;

on: bool = false,
session: ?editor.Session = null,

pub fn deinit(e: *Edit) void {
    if (e.session) |*s| s.deinit();
}

/// The file changed: its session goes (an export finishes first).
pub fn reset(e: *Edit) void {
    if (e.session) |*s| s.deinit();
    e.session = null;
}

pub fn toggle(e: *Edit, a: *App) !void {
    e.on = !e.on;
    if (e.on) {
        if (e.session) |*s| try s.resumeCut() else {
            const gpa = a.rt.gpa;
            const dir = try std.fs.path.join(gpa, &.{ a.home, "Videos", "nurnami" });
            defer gpa.free(dir);
            std.Io.Dir.cwd().createDirPath(a.io, dir) catch {};
            e.session = try editor.Session.init(gpa, &a.dev.ctx, &a.dev.heap, a.player, dir, .{ .ctx = a, .say = say });
        }
    } else if (e.session) |*s| {
        // The whole file again, at the frame on screen.
        try a.player.clearEditList(s.frameSource());
    }
    a.say(icons.scissors, "{s}", .{if (e.on) "Editing: B split · I/O trim · Delete remove · −/= move · Z/Y undo · X export" else "Editing off"});
}

pub fn apply(e: *Edit, a: *App, op: Op) !void {
    const s = &(e.session orelse return a.say(icons.scissors, "Not editing (R)", .{}));
    try s.apply(op);
}

pub fn update(e: *Edit) void {
    if (e.session) |*s| s.update();
}

fn say(ctx: *anyopaque, note: editor.Session.Note, text: []const u8) void {
    const a: *App = @ptrCast(@alignCast(ctx));
    const icon = switch (note) {
        .split => icons.scissors,
        .removed => icons.trash,
        .trimmed_in => icons.@"arrow-right-to-line",
        .trimmed_out => icons.@"arrow-left-to-line",
        .moved => icons.@"move-horizontal",
        .undone => icons.undo,
        .redone => icons.redo,
        .nothing => icons.info,
        .refused, .failed => icons.@"circle-alert",
        .exporting => icons.@"file-video",
        .exported => icons.@"circle-check",
    };
    a.say(icon, "{s}", .{text});
}
