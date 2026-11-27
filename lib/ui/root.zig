//! L3 — declarative UI. See Ui.zig for the model; widgets.zig for the building blocks.
pub const Ui = @import("Ui.zig");
pub const Modifier = Ui.Modifier;
pub const Theme = Ui.Theme;
pub const Interaction = Ui.Interaction;
pub const widgets = @import("widgets.zig");
pub const Dock = @import("dock.zig").Dock;
pub const format = @import("format.zig");
pub const meters = @import("meters.zig");

test {
    _ = Ui;
    _ = widgets;
    _ = @import("dock.zig");
    _ = format;
    _ = meters;
}
