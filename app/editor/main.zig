//! nurnami-edit — a cut editor on the nurnami runtime.
//!
//!   nurnami-edit <file>...
//!
//! A multi-track editor: the files open one after another on V1 (video) and A1
//! (audio). Drag clips in time and across tracks, drag their edges to trim, split
//! (B), trim to the playhead (I / O), remove (Delete; Backspace closes the gap),
//! undo (Z / Y), add tracks; video tracks stack, audio tracks mix.
const std = @import("std");
const rtm = @import("runtime");
const sys = rtm.sys;
const App = @import("App.zig");

pub const std_options = sys.log.options;

pub fn main(init: std.process.Init) !u8 {
    const Args = struct {
        pub const about = "nurnami-edit — multi-track editor (Space play, , . frame, B split, I/O trim, Delete / Backspace remove, Z/Y undo, Shift+L loop, Q quit)";
        pub const positional = .{"files"};
        pub const help = .{ .files = "media files, placed one after another (video on V1, audio on A1)" };
        files: []const [:0]const u8,
    };
    const args = sys.cli.parse(Args, try init.minimal.args.toSlice(init.arena.allocator())) orelse return sys.cli.exitCode();
    const rt = try rtm.Runtime.create(init.gpa);
    defer rt.destroy();

    var a: App = undefined;
    try a.init(rt, .{ .io = init.io, .env = init.environ_map, .files = args.files });
    defer a.deinit();
    while (!a.win.shouldClose() and !a.quit and !rt.stopRequested()) {
        try a.update();
        try rt.tick();
    }
    return 0;
}

test {
    _ = @import("Ui.zig");
}
