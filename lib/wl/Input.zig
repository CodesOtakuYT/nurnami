//! One seat's input → a flat event queue the runtime drains each frame. Seats are
//! globals that come and go (multi-seat, remote desktop); Display keeps the live
//! list, like outputs. A removed seat is marked `gone` and stays until the runtime
//! has dropped its references (`Display.reapSeats`).
//! Keyboard goes through xkbcommon (keymap from the compositor's fd). Key repeat is
//! the client's job on Wayland: the compositor sends rate/delay (repeat_info); a held
//! key that repeats (per keymap) produces `repeat` key events from `tick`, and the
//! runtime wakes its loop at `nextRepeat`.
const Input = @This();
const std = @import("std");
const c = @import("c");
const listener = @import("listener.zig");
const DataDevice = @import("DataDevice.zig");
const Tablet = @import("Tablet.zig");
const sys = @import("sys");

pub const Event = union(enum) {
    key: struct { keysym: u32, codepoint: u21, pressed: bool, repeat: bool = false, mods: Mods = .{} },
    pointer_motion: struct { surface: *c.struct_wl_surface, x: f32, y: f32 },
    pointer_button: struct { button: u32, pressed: bool, mods: Mods = .{} },
    pointer_axis: struct { axis: u32, value: f32, mods: Mods = .{} },
    pointer_relative: struct { dx: f32, dy: f32 },
    focus: struct { surface: *c.struct_wl_surface, keyboard: bool, entered: bool },
    /// Files dropped on `surface` (owned: the consumer frees each path and the slice
    /// with the seat's allocator).
    drop: struct { surface: *c.struct_wl_surface, paths: [][:0]u8 },
    /// A tablet tool's state after one of its frames (Tablet.Pen).
    pen: Tablet.Pen,
};

gpa: std.mem.Allocator,
/// Registry name, for global_remove.
global: u32,
seat: *c.struct_wl_seat,
/// The compositor removed this seat; freed by `Display.reapSeats`.
gone: bool = false,
keyboard: ?*c.struct_wl_keyboard = null,
pointer: ?*c.struct_wl_pointer = null,
pointer_surface: ?*c.struct_wl_surface = null,
pointer_serial: u32 = 0,
/// The live implicit grab: the serial of the press (pointer button or tablet tool
/// tip) still held. A window move/resize must name it; none = nothing to name.
/// Set and cleared only by `beginGrab` / `endGrab`.
grab: ?Grab = null,
/// Pointer buttons held (the pointer's grab lasts until the last is released).
buttons_held: u32 = 0,
xkb: *c.struct_xkb_context,
keymap: ?*c.struct_xkb_keymap = null,
state: ?*c.struct_xkb_state = null,
events: std.ArrayList(Event) = .empty,
/// Repeat parameters from the compositor (rate 0 = no repeat).
repeat_rate: i32 = 25,
repeat_delay_ms: i32 = 600,
/// wp_cursor_shape device for this seat's pointer (created on first use) and the
/// shape last set since the pointer entered a surface.
cursor_device: ?*c.struct_wp_cursor_shape_device_v1 = null,
cursor_shape: u32 = 0,
/// The held key that repeats, and when it next fires (monotonic ns).
held: ?struct { code: u32, next_ns: i64 } = null,
/// Drag-and-drop target (started once the event loop exists).
data: ?*DataDevice = null,
/// Drawing tablets on this seat.
tablet: ?*Tablet = null,

pub const Grab = struct { serial: u32, by: enum { pointer, tablet } };

fn beginGrab(self: *Input, g: Grab) void {
    self.grab = g;
}

/// The press of `by` ended (released, left, lost): its grab is over.
fn endGrab(self: *Input, by: @FieldType(Grab, "by")) void {
    if (self.grab) |g| if (g.by == by) {
        self.grab = null;
    };
}

/// The serial a window move/resize names: the live grab's, if any.
pub fn grabSerial(self: *const Input) ?u32 {
    return if (self.grab) |g| g.serial else null;
}

pub fn create(gpa: std.mem.Allocator, reg: *c.struct_wl_registry, global: u32) !*Input {
    const self = try gpa.create(Input);
    self.* = .{
        .gpa = gpa,
        .global = global,
        .seat = @ptrCast(c.wl_registry_bind(reg, global, &c.wl_seat_interface, 9).?),
        .xkb = c.xkb_context_new(c.XKB_CONTEXT_NO_FLAGS).?,
    };
    _ = c.wl_seat_add_listener(self.seat, &seat_l, self);
    return self;
}

pub fn destroy(self: *Input, gpa: std.mem.Allocator) void {
    if (self.data) |d| d.destroy();
    if (self.tablet) |t| t.destroy();
    for (self.events.items) |e| if (e == .drop) freePaths(gpa, e.drop.paths);
    self.events.deinit(gpa);
    if (self.cursor_device) |d| c.wp_cursor_shape_device_v1_destroy(d);
    if (self.keyboard) |k| c.wl_keyboard_release(k);
    if (self.pointer) |p| c.wl_pointer_release(p);
    c.wl_seat_release(self.seat);
    if (self.state) |s| c.xkb_state_unref(s);
    if (self.keymap) |k| c.xkb_keymap_unref(k);
    c.xkb_context_unref(self.xkb);
    gpa.destroy(self);
}

pub fn startDataDevice(self: *Input, mgr: *c.struct_wl_data_device_manager, display: *c.struct_wl_display, loop: *sys.Loop) !void {
    if (self.data != null) return;
    self.data = try DataDevice.create(self.gpa, mgr, self.seat, display, loop, .{ .ctx = self, .drop = onDrop });
}

pub fn startTablet(self: *Input, mgr: *c.struct_zwp_tablet_manager_v2) !void {
    if (self.tablet != null) return;
    self.tablet = try Tablet.create(self.gpa, mgr, self.seat, .{ .ctx = self, .pen = onPen });
}

fn onPen(ctx: *anyopaque, p: Tablet.Pen) void {
    const self: *Input = @ptrCast(@alignCast(ctx));
    if (p.down) {
        if (p.down_serial) |serial| self.beginGrab(.{ .serial = serial, .by = .tablet });
    } else self.endGrab(.tablet);
    self.push(.{ .pen = p });
}

fn onDrop(ctx: *anyopaque, surface: *c.struct_wl_surface, paths: [][:0]u8) void {
    const self: *Input = @ptrCast(@alignCast(ctx));
    self.push(.{ .drop = .{ .surface = surface, .paths = paths } });
}

pub fn freePaths(gpa: std.mem.Allocator, paths: [][:0]u8) void {
    for (paths) |p| gpa.free(p);
    gpa.free(paths);
}

/// Show cursor `shape` (WP_CURSOR_SHAPE_DEVICE_V1_SHAPE_*) on the surface the pointer
/// is over, or none (null). Cheap when unchanged.
pub fn setCursor(self: *Input, mgr: *c.struct_wp_cursor_shape_manager_v1, shape: ?u32) void {
    const p = self.pointer orelse return;
    const want = shape orelse hidden_cursor;
    if (self.pointer_surface == null or want == self.cursor_shape) return;
    if (shape == null) {
        c.wl_pointer_set_cursor(p, self.pointer_serial, null, 0, 0);
        self.cursor_shape = hidden_cursor;
        return;
    }
    const shape_v = shape.?;
    const dev = self.cursor_device orelse blk: {
        const d = c.wp_cursor_shape_manager_v1_get_pointer(mgr, p).?;
        self.cursor_device = d;
        break :blk d;
    };
    c.wp_cursor_shape_device_v1_set_shape(dev, self.pointer_serial, shape_v);
    self.cursor_shape = shape_v;
}

/// Modifiers held when a key was pressed.
pub const Mods = struct {
    ctrl: bool = false,
    shift: bool = false,
    alt: bool = false,
};

fn modsOf(st: *c.struct_xkb_state) Mods {
    const on = struct {
        fn f(s: *c.struct_xkb_state, name: [*:0]const u8) bool {
            return c.xkb_state_mod_name_is_active(s, name, c.XKB_STATE_MODS_EFFECTIVE) > 0;
        }
    }.f;
    return .{ .ctrl = on(st, c.XKB_MOD_NAME_CTRL), .shift = on(st, c.XKB_MOD_NAME_SHIFT), .alt = on(st, c.XKB_MOD_NAME_ALT) };
}

/// `cursor_shape` value meaning "no cursor" (not a protocol shape).
const hidden_cursor = std.math.maxInt(u32);

/// Queue repeat events that are due. Call before `drain`.
pub fn tick(self: *Input, now: i64) void {
    const h = &(self.held orelse return);
    const st = self.state orelse return;
    const period: i64 = @divTrunc(std.time.ns_per_s, @max(1, self.repeat_rate));
    if (h.next_ns > now) return;
    // One repeat per due period while we keep up; after a stall (a long frame,
    // suspend) one repeat, not the backlog, and the rhythm restarts from now.
    self.push(.{ .key = .{
        .keysym = c.xkb_state_key_get_one_sym(st, h.code),
        .codepoint = @intCast(c.xkb_state_key_get_utf32(st, h.code)),
        .pressed = true,
        .repeat = true,
        .mods = modsOf(st),
    } });
    h.next_ns = if (now - h.next_ns < period) h.next_ns + period else now + period;
}

/// When the next repeat fires, if a key is held.
pub fn nextRepeat(self: *const Input) ?i64 {
    return if (self.held) |h| h.next_ns else null;
}

/// Take all events queued since the last drain. Valid until the next event is queued.
pub fn drain(self: *Input) []const Event {
    const items = self.events.items;
    self.events.items.len = 0;
    return items;
}

fn push(self: *Input, e: Event) void {
    self.events.append(self.gpa, e) catch @panic("oom");
}

fn from(data: ?*anyopaque) *Input {
    return @ptrCast(@alignCast(data));
}

const seat_l = listener.fill(c.struct_wl_seat_listener, struct {
    pub fn capabilities(data: ?*anyopaque, seat: ?*c.struct_wl_seat, caps: u32) callconv(.c) void {
        const self = from(data);
        const has_kb = caps & c.WL_SEAT_CAPABILITY_KEYBOARD != 0;
        const has_ptr = caps & c.WL_SEAT_CAPABILITY_POINTER != 0;
        if (has_kb and self.keyboard == null) {
            self.keyboard = c.wl_seat_get_keyboard(seat);
            _ = c.wl_keyboard_add_listener(self.keyboard, &keyboard_l, self);
        } else if (!has_kb) if (self.keyboard) |k| {
            // Lost (unplugged): release it; a re-add gets a fresh one.
            c.wl_keyboard_release(k);
            self.keyboard = null;
            self.held = null;
        };
        if (has_ptr and self.pointer == null) {
            self.pointer = c.wl_seat_get_pointer(seat);
            _ = c.wl_pointer_add_listener(self.pointer, &pointer_l, self);
        } else if (!has_ptr) if (self.pointer) |p| {
            if (self.cursor_device) |d| c.wp_cursor_shape_device_v1_destroy(d);
            self.cursor_device = null;
            if (self.pointer_surface) |s| self.push(.{ .focus = .{ .surface = s, .keyboard = false, .entered = false } });
            self.pointer_surface = null;
            self.buttons_held = 0;
            self.endGrab(.pointer);
            c.wl_pointer_release(p);
            self.pointer = null;
        };
    }
});

const keyboard_l = listener.fill(c.struct_wl_keyboard_listener, struct {
    pub fn keymap(data: ?*anyopaque, _: ?*c.struct_wl_keyboard, format: u32, fd: i32, size: u32) callconv(.c) void {
        const self = from(data);
        defer _ = std.os.linux.close(fd);
        if (format != c.WL_KEYBOARD_KEYMAP_FORMAT_XKB_V1) return;
        const map = std.posix.mmap(null, size, .{ .READ = true }, .{ .TYPE = .PRIVATE }, fd, 0) catch @panic("wl: keymap mmap");
        defer std.posix.munmap(map);
        // A keymap xkb can't compile keeps the previous one (keys still work).
        const km = c.xkb_keymap_new_from_string(self.xkb, map.ptr, c.XKB_KEYMAP_FORMAT_TEXT_V1, c.XKB_KEYMAP_COMPILE_NO_FLAGS) orelse {
            std.log.scoped(.wl).err("keyboard keymap failed to compile; keeping the previous one", .{});
            return;
        };
        const st = c.xkb_state_new(km) orelse {
            c.xkb_keymap_unref(km);
            std.log.scoped(.wl).err("keyboard state for the new keymap failed; keeping the previous one", .{});
            return;
        };
        if (self.state) |s| c.xkb_state_unref(s);
        if (self.keymap) |k| c.xkb_keymap_unref(k);
        self.keymap = km;
        self.state = st;
    }
    pub fn enter(data: ?*anyopaque, _: ?*c.struct_wl_keyboard, _: u32, surface: ?*c.struct_wl_surface, _: [*c]c.struct_wl_array) callconv(.c) void {
        if (surface) |s| from(data).push(.{ .focus = .{ .surface = s, .keyboard = true, .entered = true } });
    }
    pub fn leave(data: ?*anyopaque, _: ?*c.struct_wl_keyboard, _: u32, surface: ?*c.struct_wl_surface) callconv(.c) void {
        from(data).held = null;
        if (surface) |s| from(data).push(.{ .focus = .{ .surface = s, .keyboard = true, .entered = false } });
    }
    pub fn repeat_info(data: ?*anyopaque, _: ?*c.struct_wl_keyboard, rate: i32, delay: i32) callconv(.c) void {
        const self = from(data);
        self.repeat_rate = rate;
        self.repeat_delay_ms = delay;
        if (rate == 0) self.held = null;
    }
    pub fn key(data: ?*anyopaque, _: ?*c.struct_wl_keyboard, _: u32, _: u32, k: u32, state: u32) callconv(.c) void {
        const self = from(data);
        const st = self.state orelse return;
        const code = k + 8; // evdev → xkb
        const pressed = state == c.WL_KEYBOARD_KEY_STATE_PRESSED;
        self.push(.{ .key = .{
            .keysym = c.xkb_state_key_get_one_sym(st, code),
            .codepoint = @intCast(c.xkb_state_key_get_utf32(st, code)),
            .pressed = pressed,
            .mods = modsOf(st),
        } });
        if (pressed and self.repeat_rate > 0 and c.xkb_keymap_key_repeats(self.keymap, code) != 0) {
            self.held = .{ .code = code, .next_ns = sys.time.monotonicNs() + @as(i64, self.repeat_delay_ms) * std.time.ns_per_ms };
        } else if (!pressed) if (self.held) |h| if (h.code == code) {
            self.held = null;
        };
    }
    pub fn modifiers(data: ?*anyopaque, _: ?*c.struct_wl_keyboard, _: u32, dep: u32, lat: u32, lock: u32, group: u32) callconv(.c) void {
        if (from(data).state) |st| _ = c.xkb_state_update_mask(st, dep, lat, lock, 0, 0, group);
    }
});

const pointer_l = listener.fill(c.struct_wl_pointer_listener, struct {
    pub fn enter(data: ?*anyopaque, _: ?*c.struct_wl_pointer, serial: u32, surface: ?*c.struct_wl_surface, x: c.wl_fixed_t, y: c.wl_fixed_t) callconv(.c) void {
        const self = from(data);
        const s = surface orelse return;
        self.pointer_surface = s;
        self.pointer_serial = serial;
        self.cursor_shape = 0; // a new enter needs the shape set again
        self.push(.{ .focus = .{ .surface = s, .keyboard = false, .entered = true } });
        self.push(.{ .pointer_motion = .{ .surface = s, .x = fixed(x), .y = fixed(y) } });
    }
    pub fn leave(data: ?*anyopaque, _: ?*c.struct_wl_pointer, _: u32, surface: ?*c.struct_wl_surface) callconv(.c) void {
        const self = from(data);
        self.pointer_surface = null;
        // Buttons held across a leave are not ours any more (e.g. a move started).
        self.buttons_held = 0;
        self.endGrab(.pointer);
        if (surface) |s| self.push(.{ .focus = .{ .surface = s, .keyboard = false, .entered = false } });
    }
    pub fn motion(data: ?*anyopaque, _: ?*c.struct_wl_pointer, _: u32, x: c.wl_fixed_t, y: c.wl_fixed_t) callconv(.c) void {
        const self = from(data);
        if (self.pointer_surface) |s| self.push(.{ .pointer_motion = .{ .surface = s, .x = fixed(x), .y = fixed(y) } });
    }
    pub fn button(data: ?*anyopaque, _: ?*c.struct_wl_pointer, serial: u32, _: u32, b: u32, state: u32) callconv(.c) void {
        const self = from(data);
        if (state == c.WL_POINTER_BUTTON_STATE_PRESSED) {
            self.buttons_held += 1;
            self.beginGrab(.{ .serial = serial, .by = .pointer });
        } else {
            self.buttons_held -|= 1;
            if (self.buttons_held == 0) self.endGrab(.pointer);
        }
        // The keyboard's modifiers at the press (shift-click, alt-drag).
        self.push(.{ .pointer_button = .{ .button = b, .pressed = state == c.WL_POINTER_BUTTON_STATE_PRESSED, .mods = if (self.state) |st| modsOf(st) else .{} } });
    }
    pub fn axis(data: ?*anyopaque, _: ?*c.struct_wl_pointer, _: u32, a: u32, v: c.wl_fixed_t) callconv(.c) void {
        const self = from(data);
        // The keyboard's modifiers with it (shift-wheel scrolls sideways).
        self.push(.{ .pointer_axis = .{ .axis = a, .value = fixed(v), .mods = if (self.state) |st| modsOf(st) else .{} } });
    }
});

fn fixed(v: c.wl_fixed_t) f32 {
    return @as(f32, @floatFromInt(v)) / 256.0;
}
