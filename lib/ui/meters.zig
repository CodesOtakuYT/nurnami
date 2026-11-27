//! Meters drawn from values: level bars (a spectrum analyser's bands, VU).
const std = @import("std");
const Ui = @import("Ui.zig");
const M = Ui.Modifier;

/// Bars side by side, each `levels[i]` (0…1) of the height, on a dark rounded
/// backdrop.
pub fn levelBars(u: *Ui, m: M, levels: []const f32, color: [4]f32) void {
    const D = struct {
        level: []const f32,
        color: [4]f32,
        fn draw(ctx: *const anyopaque, p: Ui.Painter, r: Ui.Rect) void {
            const d: *const @This() = @ptrCast(@alignCast(ctx));
            p.rect(r, .{ 0, 0, 0, 0.45 }, 8);
            if (d.level.len == 0) return;
            const bw = (r.w - 16) / @as(f32, @floatFromInt(d.level.len));
            for (d.level, 0..) |l, i| {
                const h = @max(2, l * (r.h - 16));
                p.rect(.{ .x = r.x + 8 + @as(f32, @floatFromInt(i)) * bw, .y = r.y + r.h - 8 - h, .w = bw - 2, .h = h }, d.color, 2);
            }
        }
    };
    const fa = u.frameAllocator();
    const d = fa.create(D) catch return;
    d.* = .{ .level = fa.dupe(f32, levels) catch return, .color = color };
    _ = u.canvas(m, .{ .ctx = d, .draw = D.draw });
}
