//! nurnami-edit — the video editor: lib/editor's workspace in a window.
//!
//!   nurnami-edit [files or a .nurnami project]...
const std = @import("std");
const rtm = @import("runtime");
const sys = rtm.sys;
const editor = @import("editor");

pub const std_options = sys.log.options;

pub fn main(init: std.process.Init) !u8 {
    const Args = struct {
        pub const about = "nurnami-edit — multi-track video editor (Ctrl+O open, Ctrl+S save, Ctrl+I import, Ctrl+E export, Space play, Q quit)";
        pub const positional = .{"files"};
        pub const help = .{ .files = "media files (placed one after another) or a .nurnami project" };
        files: []const [:0]const u8 = &.{},
    };
    const args = sys.cli.parse(Args, try init.minimal.args.toSlice(init.arena.allocator())) orelse return sys.cli.exitCode();
    const rt = try rtm.Runtime.create(init.gpa, .wayland);
    defer rt.destroy();
    rt.setProcess(init.io, init.environ_map, "edit");

    var ws: editor.Workspace = undefined;
    try ws.init(rt, .{ .files = @ptrCast(args.files) });
    defer ws.deinit();
    // The window's close goes through the workspace (unsaved changes are asked
    // about first).
    while (!ws.quit and !rt.stopRequested()) {
        try ws.update();
        try rt.tick();
    }
    return 0;
}
