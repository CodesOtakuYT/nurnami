//! nurnami-runs — the runs dashboard: everything nurnami-run supervises, live
//! (lib/rundash in a window).
const std = @import("std");
const rtm = @import("runtime");
const rundash = @import("rundash");

pub const std_options = rtm.sys.log.options;

pub fn main(init: std.process.Init) !u8 {
    const rt = try rtm.Runtime.create(init.gpa, .wayland);
    defer rt.destroy();
    rt.setProcess(init.io, init.environ_map, "runs");
    var d: rundash.Dashboard = undefined;
    try d.init(rt, init.io, init.environ_map);
    defer d.deinit();
    while (!d.shouldClose() and !rt.stopRequested()) {
        d.update();
        try rt.tick();
    }
    return 0;
}
