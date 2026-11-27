//! The one translation from the scene's input (a view's pointer, wheel, keys,
//! tablet) to lib/ui's: every button, both wheel axes with their modifiers, pen
//! samples. Whatever hosts a lib/ui interface in a scene view feeds it through
//! here, so every app's interface gets the same input.
const std = @import("std");
const rtm = @import("runtime");
const scene = rtm.scene;
const Ui = @import("ui").Ui;

/// evdev button codes.
pub const btn_left = 272;
pub const btn_right = 273;
pub const btn_middle = 274;

/// Feed `e` (target logical units) to `u`.
pub fn feed(u: *Ui, e: scene.Event) void {
    switch (e) {
        .pointer_motion => |m| u.feed(.{ .motion = .{ m.tx, m.ty } }),
        .pointer_leave => u.feed(.leave),
        // The left button presses; the right opens context menus; the middle pans
        // views (it presses nothing).
        .pointer_button => |b| switch (b.button) {
            btn_left => u.feed(.{ .button = .{ .pressed = b.pressed, .ctrl = b.mods.ctrl, .shift = b.mods.shift, .alt = b.mods.alt } }),
            btn_right => u.feed(.{ .secondary = b.pressed }),
            btn_middle => u.feed(.{ .middle = b.pressed }),
            else => {},
        },
        // Shift turns the wheel sideways.
        .pointer_axis => |ax| {
            u.feed(.{ .wheel_mods = .{ .ctrl = ax.mods.ctrl, .shift = ax.mods.shift, .alt = ax.mods.alt } });
            u.feed(if (ax.axis == 0 and !ax.mods.shift) .{ .scroll = ax.value } else .{ .scroll_x = ax.value });
        },
        .key => |k| if (k.pressed) u.feed(.{ .key = .{ .keysym = k.keysym, .codepoint = k.codepoint, .repeat = k.repeat, .ctrl = k.mods.ctrl, .shift = k.mods.shift, .alt = k.mods.alt } }),
        .pen => |p| u.feed(.{ .pen = .{ .pos = .{ p.tx, p.ty }, .pressure = p.pressure, .tilt = p.tilt, .down = p.down, .near = p.near, .eraser = p.eraser, .buttons = p.buttons } }),
        .pointer_enter, .keyboard_enter, .keyboard_leave => {},
    }
}

test "input: every button, both wheels, keys and the pen reach the interface" {
    const gpa = std.testing.allocator;
    var u = Ui.init(gpa, @import("ui").Theme.dark(@import("test_fonts").inter_regular));
    defer u.deinit();
    feed(&u, .{ .pointer_motion = .{ .x = 0, .y = 0, .tx = 5, .ty = 6 } });
    feed(&u, .{ .pointer_button = .{ .button = btn_left, .pressed = true, .mods = .{ .ctrl = true } } });
    feed(&u, .{ .pointer_button = .{ .button = btn_right, .pressed = true } });
    feed(&u, .{ .pointer_button = .{ .button = btn_middle, .pressed = false } });
    feed(&u, .{ .pointer_axis = .{ .axis = 0, .value = 3 } });
    feed(&u, .{ .pointer_axis = .{ .axis = 1, .value = -2 } });
    feed(&u, .{ .pointer_axis = .{ .axis = 0, .value = 4, .mods = .{ .shift = true } } });
    feed(&u, .{ .key = .{ .keysym = 'a', .codepoint = 'a', .pressed = true, .repeat = true } });
    feed(&u, .{ .key = .{ .keysym = 'a', .codepoint = 'a', .pressed = false } }); // releases: nothing
    feed(&u, .{ .pen = .{ .x = 0, .y = 0, .tx = 1, .ty = 2, .pressure = 0.5, .down = true, .near = true, .eraser = true } });
    const q = u.queued.items;
    try std.testing.expectEqual(@as(usize, 12), q.len);
    try std.testing.expectEqual([2]f32{ 5, 6 }, q[0].motion);
    try std.testing.expect(q[1].button.pressed and q[1].button.ctrl);
    try std.testing.expect(q[2].secondary);
    try std.testing.expect(!q[3].middle);
    try std.testing.expectEqual(@as(f32, 3), q[5].scroll);
    try std.testing.expectEqual(@as(f32, -2), q[7].scroll_x);
    try std.testing.expectEqual(@as(f32, 4), q[9].scroll_x);
    try std.testing.expect(q[10].key.repeat);
    try std.testing.expect(q[11].pen.eraser and q[11].pen.down);
    try std.testing.expectEqual([2]f32{ 1, 2 }, q[11].pen.pos);
}
