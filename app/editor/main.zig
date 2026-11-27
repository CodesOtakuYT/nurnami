//! nurnami-edit — a cut editor on the nurnami runtime.
//!
//!   nurnami-edit <file>
//!
//! The file opens as one clip on a timeline. Split (B), trim (I / O), remove
//! (Delete), reorder (− / =), undo (Z / Y); the preview plays the cut gaplessly;
//! export (X) re-encodes only the GOPs a cut falls inside.
const std = @import("std");
const rtm = @import("runtime");
const sys = rtm.sys;
const App = @import("App.zig");

pub const std_options = sys.log.options;

pub fn main(init: std.process.Init) !u8 {
    const Args = struct {
        pub const about = "nurnami-edit — cut editor (Space play, , . frame, B split, I/O trim, Delete remove, −/= move, Z/Y undo, X export, Shift+L loop, Q quit)";
        pub const positional = .{"file"};
        pub const help = .{ .file = "the video to edit" };
        file: [:0]const u8,
    };
    const args = sys.cli.parse(Args, try init.minimal.args.toSlice(init.arena.allocator())) orelse return sys.cli.exitCode();
    const rt = try rtm.Runtime.create(init.gpa);
    defer rt.destroy();

    var a: App = undefined;
    try a.init(rt, .{ .io = init.io, .env = init.environ_map, .file = args.file });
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
