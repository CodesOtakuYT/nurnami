//! L2 — store: what apps keep on disk — documents (save / open / autosave /
//! recovery / recent, `Document`) and the process's files (`Files`). Headless:
//! the desktop's dialogs come in through a `Chooser` the runtime provides.
const std = @import("std");
pub const Files = @import("Files.zig");
pub const Document = @import("Document.zig");
pub const Positions = @import("Positions.zig");

test {
    std.testing.refAllDecls(@This());
}
