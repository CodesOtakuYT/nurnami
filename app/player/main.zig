//! nurnami-play — a video player on the nurnami runtime.
//!
//!   nurnami-play [--debug] [--sub FILE] [--speed X] <file>...
//!
//! Several files make a playlist (N / P, auto-advance); files dropped on the window
//! are added and played; a dropped .srt/.ass/.vtt becomes the subtitles. Keys: see
//! Ui.keymap (H shows nothing — the controls have tooltips via toasts).
const std = @import("std");
const rtm = @import("runtime");
const sys = rtm.sys;
const App = @import("App.zig");

pub const std_options = sys.log.options;

pub fn main(init: std.process.Init) !u8 {
    const Args = struct {
        pub const about = "nurnami-play — video player (Space pause, ←→ seek, ↑↓ volume, F fullscreen, C subtitles, A audio, [ ] speed, S screenshot, N/P playlist, Q quit)";
        pub const positional = .{"files"};
        pub const help = .{
            .files = "media files (a playlist)",
            .debug = "start with the debug overlay",
            .sub = "external subtitle file (.srt/.ass/.vtt) for the first file",
            .speed = "playback speed (0.25–4)",
        };
        files: []const [:0]const u8,
        debug: bool = false,
        sub: ?[:0]const u8 = null,
        speed: f32 = 1,
    };
    const args = sys.cli.parse(Args, try init.minimal.args.toSlice(init.arena.allocator())) orelse return sys.cli.exitCode();
    const rt = try rtm.Runtime.create(init.gpa, .wayland);
    defer rt.destroy();

    var a: App = undefined;
    try a.init(rt, .{ .io = init.io, .env = init.environ_map, .files = args.files, .debug = args.debug, .subtitles = args.sub, .speed = args.speed });
    defer a.deinit();
    while (!a.win.shouldClose() and !a.quit and !rt.stopRequested()) {
        try a.update();
        try rt.tick();
    }
    return 0;
}

test {
    _ = @import("Ui.zig");
    _ = @import("Resume.zig");
}
