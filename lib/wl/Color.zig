//! Image descriptions (wp_color_manager_v1, parametric) and their cache.
//!
//! Every surface we present is described as: these primaries (by chromaticity),
//! transfer ext_linear, these luminances, plus HDR10 mastering metadata when known.
//! Descriptions are created once per distinct `Params` and kept: creating one waits
//! (roundtrip) for the compositor's `ready`, as using a not-ready one is a protocol
//! error. A handful exist per process (UI, each video's space).
const Color = @This();
const std = @import("std");
const c = @import("c");

pub const Params = struct {
    /// CIE 1931 xy: red, green, blue, white.
    primaries: [4][2]f64,
    /// cd/m².
    min_lum: f32,
    max_lum: f32,
    reference_lum: f32,
    mastering: ?struct { primaries: [4][2]f64, min: f32, max: f32 } = null,
    max_cll: u32 = 0,
    max_fall: u32 = 0,

    fn eql(a: Params, b: Params) bool {
        return std.meta.eql(a, b);
    }
};

const Entry = struct { params: Params, desc: *c.struct_wp_image_description_v1, state: enum { pending, ready, failed } = .pending };

mgr: *c.struct_wp_color_manager_v1,
entries: std.ArrayList(*Entry) = .empty,

/// Features/transfers/intents this module uses; init panics naming a missing one.
pub fn require(caps: anytype) void {
    const need_features = [_]struct { u32, []const u8 }{
        .{ c.WP_COLOR_MANAGER_V1_FEATURE_PARAMETRIC, "parametric" },
        .{ c.WP_COLOR_MANAGER_V1_FEATURE_SET_PRIMARIES, "set_primaries" },
        .{ c.WP_COLOR_MANAGER_V1_FEATURE_SET_LUMINANCES, "set_luminances" },
        .{ c.WP_COLOR_MANAGER_V1_FEATURE_SET_MASTERING_DISPLAY_PRIMARIES, "set_mastering_display_primaries" },
    };
    for (need_features) |f| if (!has(caps.features, f[0])) std.debug.panic("wl: compositor color management lacks feature {s}", .{f[1]});
    if (!has(caps.tfs, c.WP_COLOR_MANAGER_V1_TRANSFER_FUNCTION_EXT_LINEAR)) std.debug.panic("wl: compositor color management lacks tf ext_linear", .{});
    if (!has(caps.intents, c.WP_COLOR_MANAGER_V1_RENDER_INTENT_PERCEPTUAL)) std.debug.panic("wl: compositor color management lacks perceptual intent", .{});
}

fn has(set: u32, v: u32) bool {
    return set & (@as(u32, 1) << @intCast(v)) != 0;
}

pub fn deinit(self: *Color, gpa: std.mem.Allocator) void {
    for (self.entries.items) |e| {
        c.wp_image_description_v1_destroy(e.desc);
        gpa.destroy(e);
    }
    self.entries.deinit(gpa);
}

/// The ready description for `p` (created and awaited on first request).
pub fn description(self: *Color, gpa: std.mem.Allocator, display: anytype, p: Params) !*c.struct_wp_image_description_v1 {
    for (self.entries.items) |e| if (e.params.eql(p)) return e.desc;
    const cr = c.wp_color_manager_v1_create_parametric_creator(self.mgr).?;
    c.wp_image_description_creator_params_v1_set_tf_named(cr, c.WP_COLOR_MANAGER_V1_TRANSFER_FUNCTION_EXT_LINEAR);
    const xy = struct {
        fn f(v: f64) i32 {
            return @intFromFloat(@round(v * 1_000_000));
        }
    }.f;
    const pr = p.primaries;
    c.wp_image_description_creator_params_v1_set_primaries(cr, xy(pr[0][0]), xy(pr[0][1]), xy(pr[1][0]), xy(pr[1][1]), xy(pr[2][0]), xy(pr[2][1]), xy(pr[3][0]), xy(pr[3][1]));
    c.wp_image_description_creator_params_v1_set_luminances(cr, @intFromFloat(@round(p.min_lum * 10000)), @intFromFloat(@round(p.max_lum)), @intFromFloat(@round(p.reference_lum)));
    if (p.mastering) |m| {
        const q = m.primaries;
        c.wp_image_description_creator_params_v1_set_mastering_display_primaries(cr, xy(q[0][0]), xy(q[0][1]), xy(q[1][0]), xy(q[1][1]), xy(q[2][0]), xy(q[2][1]), xy(q[3][0]), xy(q[3][1]));
        c.wp_image_description_creator_params_v1_set_mastering_luminance(cr, @intFromFloat(@round(m.min * 10000)), @intFromFloat(@round(m.max)));
    }
    if (p.max_cll > 0) c.wp_image_description_creator_params_v1_set_max_cll(cr, p.max_cll);
    if (p.max_fall > 0) c.wp_image_description_creator_params_v1_set_max_fall(cr, p.max_fall);
    const e = try gpa.create(Entry);
    errdefer gpa.destroy(e);
    e.* = .{ .params = p, .desc = c.wp_image_description_creator_params_v1_create(cr).? };
    _ = c.wp_image_description_v1_add_listener(e.desc, &desc_l, e);
    while (e.state == .pending) display.roundtrip();
    if (e.state == .failed) std.debug.panic("wl: compositor rejected image description {any}", .{p});
    try self.entries.append(gpa, e);
    return e.desc;
}

const desc_l: c.struct_wp_image_description_v1_listener = .{
    .failed = struct {
        fn f(d: ?*anyopaque, _: ?*c.struct_wp_image_description_v1, cause: u32, msg: [*c]const u8) callconv(.c) void {
            std.log.scoped(.wl).err("image description failed ({d}): {s}", .{ cause, msg });
            entryOf(d).state = .failed;
        }
    }.f,
    .ready = struct {
        fn f(d: ?*anyopaque, _: ?*c.struct_wp_image_description_v1, _: u32) callconv(.c) void {
            entryOf(d).state = .ready;
        }
    }.f,
};

fn entryOf(d: ?*anyopaque) *Entry {
    return @ptrCast(@alignCast(d));
}
