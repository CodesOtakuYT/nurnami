//! SPA pods in Zig: build and read PipeWire's parameter format natively.
//!
//! The format (spa/pod/pod.h) is small and stable: every pod is an 8-byte header
//! {size: u32, type: u32} + body, padded to 8. Objects are {object_type, object_id}
//! + props {key, flags, value pod}; choices are {choice_type, flags, child header}
//! + the child bodies packed back to back.
//!
//! Params are declared as data — `Prop`s with typed `Value`s — and written in one
//! pass into a caller buffer (no allocation). `Reader` gives typed access to pods
//! the other side sends (negotiated formats). Constants (types, keys, ids) come from
//! the SPA headers: they're the authority; only the encoding lives here.
const std = @import("std");
const c = @import("c");

pub const Rectangle = extern struct { width: u32, height: u32 };
pub const Fraction = extern struct { num: u32, denom: u32 };

/// A scalar value.
pub const Scalar = union(enum) {
    bool: bool,
    id: u32,
    int: i32,
    long: i64,
    rectangle: Rectangle,
    fraction: Fraction,

    fn podType(s: Scalar) u32 {
        return switch (s) {
            .bool => c.SPA_TYPE_Bool,
            .id => c.SPA_TYPE_Id,
            .int => c.SPA_TYPE_Int,
            .long => c.SPA_TYPE_Long,
            .rectangle => c.SPA_TYPE_Rectangle,
            .fraction => c.SPA_TYPE_Fraction,
        };
    }

    fn bodySize(s: Scalar) u32 {
        return switch (s) {
            .bool, .id, .int => 4,
            .long, .rectangle, .fraction => 8,
        };
    }

    fn writeBody(s: Scalar, w: *Writer) !void {
        switch (s) {
            .bool => |v| try w.u32_(@intFromBool(v)),
            .id => |v| try w.u32_(v),
            .int => |v| try w.u32_(@bitCast(v)),
            .long => |v| try w.u64_(@bitCast(v)),
            .rectangle => |v| {
                try w.u32_(v.width);
                try w.u32_(v.height);
            },
            .fraction => |v| {
                try w.u32_(v.num);
                try w.u32_(v.denom);
            },
        }
    }
};

/// A choice among values of one scalar type.
pub const Choice = union(enum) {
    /// default, min, max
    range: [3]Scalar,
    /// default, then the alternatives
    enum_: struct { default: Scalar, values: []const Scalar },
};

pub const Value = union(enum) {
    scalar: Scalar,
    choice: Choice,

    pub fn id(v: u32) Value {
        return .{ .scalar = .{ .id = v } };
    }
    pub fn int(v: i32) Value {
        return .{ .scalar = .{ .int = v } };
    }
    pub fn long(v: i64) Value {
        return .{ .scalar = .{ .long = v } };
    }
    pub fn rect(w: u32, h: u32) Value {
        return .{ .scalar = .{ .rectangle = .{ .width = w, .height = h } } };
    }
};

pub const PropFlags = struct {
    mandatory: bool = false,
    /// The receiver must not fixate this choice (DRM modifier negotiation).
    dont_fixate: bool = false,

    fn bits(f: PropFlags) u32 {
        var b: u32 = 0;
        if (f.mandatory) b |= c.SPA_POD_PROP_FLAG_MANDATORY;
        if (f.dont_fixate) b |= c.SPA_POD_PROP_FLAG_DONT_FIXATE;
        return b;
    }
};

pub const Prop = struct { key: u32, flags: PropFlags = .{}, value: Value };

pub const Object = struct {
    /// SPA_TYPE_OBJECT_* (e.g. Format, ParamBuffers).
    type: u32,
    /// SPA_PARAM_* (e.g. EnumFormat, Buffers).
    id: u32,
    props: []const Prop,
};

/// Writes pods into a buffer; each `object` returns a pointer to the pod written.
pub const Builder = struct {
    w: Writer,

    pub fn init(buf: []align(8) u8) Builder {
        return .{ .w = .{ .buf = buf } };
    }

    pub fn object(b: *Builder, o: Object) !*const c.struct_spa_pod {
        const start = b.w.at;
        try b.w.header(0, c.SPA_TYPE_Object); // size patched below
        try b.w.u32_(o.type);
        try b.w.u32_(o.id);
        for (o.props) |p| {
            try b.w.u32_(p.key);
            try b.w.u32_(p.flags.bits());
            try writeValue(&b.w, p.value);
        }
        const size: u32 = @intCast(b.w.at - start - 8);
        std.mem.writeInt(u32, b.w.buf[start..][0..4], size, .little);
        return @ptrCast(@alignCast(&b.w.buf[start]));
    }
};

fn writeValue(w: *Writer, v: Value) !void {
    switch (v) {
        .scalar => |s| {
            try w.header(s.bodySize(), s.podType());
            try s.writeBody(w);
            try w.pad();
        },
        .choice => |ch| {
            const first: Scalar, const rest: []const Scalar, const kind: u32 = switch (ch) {
                .range => |r| .{ r[0], r[1..], c.SPA_CHOICE_Range },
                .enum_ => |e| .{ e.default, e.values, c.SPA_CHOICE_Enum },
            };
            for (rest) |x| std.debug.assert(std.meta.activeTag(x) == std.meta.activeTag(first));
            const n: u32 = @intCast(1 + rest.len);
            // choice body: type, flags, child header {child size, child type}, values
            try w.header(16 + n * first.bodySize(), c.SPA_TYPE_Choice);
            try w.u32_(kind);
            try w.u32_(0);
            try w.u32_(first.bodySize());
            try w.u32_(first.podType());
            try first.writeBody(w);
            for (rest) |x| try x.writeBody(w);
            try w.pad();
        },
    }
}

const Writer = struct {
    buf: []align(8) u8,
    at: usize = 0,

    fn u32_(w: *Writer, v: u32) !void {
        if (w.at + 4 > w.buf.len) return error.PodBufferFull;
        std.mem.writeInt(u32, w.buf[w.at..][0..4], v, .little);
        w.at += 4;
    }
    fn u64_(w: *Writer, v: u64) !void {
        if (w.at + 8 > w.buf.len) return error.PodBufferFull;
        std.mem.writeInt(u64, w.buf[w.at..][0..8], v, .little);
        w.at += 8;
    }
    fn header(w: *Writer, size: u32, t: u32) !void {
        try w.u32_(size);
        try w.u32_(t);
    }
    fn pad(w: *Writer) !void {
        while (w.at % 8 != 0) {
            if (w.at >= w.buf.len) return error.PodBufferFull;
            w.buf[w.at] = 0;
            w.at += 1;
        }
    }
};

// ---- reading ---------------------------------------------------------------

/// A pod someone sent us (valid while their buffer is).
pub const Reader = struct {
    bytes: []const u8,

    pub fn of(pod: *const c.struct_spa_pod) Reader {
        const p: [*]const u8 = @ptrCast(pod);
        const size = std.mem.readInt(u32, p[0..4], .little);
        return .{ .bytes = p[0 .. 8 + size] };
    }

    fn podType(r: Reader) u32 {
        return std.mem.readInt(u32, r.bytes[4..8], .little);
    }

    pub const Found = struct {
        flags: u32,
        value: Reader,

        pub fn dontFixate(f: Found) bool {
            return f.flags & c.SPA_POD_PROP_FLAG_DONT_FIXATE != 0;
        }
    };

    /// The property `key` of this object pod, if present.
    pub fn prop(r: Reader, key: u32) ?Found {
        if (r.podType() != c.SPA_TYPE_Object) return null;
        var at: usize = 16; // header + object type/id
        while (at + 16 <= r.bytes.len) {
            const k = std.mem.readInt(u32, r.bytes[at..][0..4], .little);
            const flags = std.mem.readInt(u32, r.bytes[at + 4 ..][0..4], .little);
            const vsize = std.mem.readInt(u32, r.bytes[at + 8 ..][0..4], .little);
            const value: Reader = .{ .bytes = r.bytes[at + 8 ..][0 .. 8 + vsize] };
            if (k == key) return .{ .flags = flags, .value = value };
            at += 8 + std.mem.alignForward(usize, 8 + vsize, 8);
        }
        return null;
    }

    /// The scalar of type `T` (a choice yields its default).
    pub fn get(r: Reader, comptime T: type) !T {
        const body, const t = r.scalarBody();
        const want: u32 = switch (T) {
            u32 => c.SPA_TYPE_Id,
            i32 => c.SPA_TYPE_Int,
            i64 => c.SPA_TYPE_Long,
            Rectangle => c.SPA_TYPE_Rectangle,
            Fraction => c.SPA_TYPE_Fraction,
            else => @compileError("unsupported pod scalar"),
        };
        if (t != want and !(T == u32 and t == c.SPA_TYPE_Int)) return error.PodType;
        return std.mem.bytesToValue(T, body[0..@sizeOf(T)]);
    }

    /// Every value of a choice (or the one scalar), as `T`.
    pub fn values(r: Reader, comptime T: type) []align(1) const T {
        if (r.podType() == c.SPA_TYPE_Choice) {
            const child = std.mem.readInt(u32, r.bytes[16..20], .little);
            std.debug.assert(child == @sizeOf(T));
            const body = r.bytes[24..];
            return std.mem.bytesAsSlice(T, body[0 .. body.len / child * child]);
        }
        return std.mem.bytesAsSlice(T, r.bytes[8..][0..@sizeOf(T)]);
    }

    fn scalarBody(r: Reader) struct { []const u8, u32 } {
        if (r.podType() == c.SPA_TYPE_Choice) return .{ r.bytes[24..], std.mem.readInt(u32, r.bytes[20..24], .little) };
        return .{ r.bytes[8..], r.podType() };
    }
};

test "builds the same bytes as SPA's C builder, and reads back" {
    var zbuf: [512]u8 align(8) = undefined;
    var b = Builder.init(&zbuf);
    const mods = [_]Scalar{ .{ .long = 0 }, .{ .long = 0x0300000000606010 } };
    const zpod = try b.object(.{ .type = c.SPA_TYPE_OBJECT_Format, .id = c.SPA_PARAM_EnumFormat, .props = &.{
        .{ .key = c.SPA_FORMAT_mediaType, .value = .id(c.SPA_MEDIA_TYPE_video) },
        .{ .key = c.SPA_FORMAT_VIDEO_format, .value = .id(c.SPA_VIDEO_FORMAT_BGRx) },
        .{ .key = c.SPA_FORMAT_VIDEO_modifier, .flags = .{ .mandatory = true, .dont_fixate = true }, .value = .{ .choice = .{ .enum_ = .{ .default = mods[1], .values = &mods } } } },
        .{ .key = c.SPA_FORMAT_VIDEO_size, .value = .{ .choice = .{ .range = .{ .{ .rectangle = .{ .width = 1920, .height = 1080 } }, .{ .rectangle = .{ .width = 1, .height = 1 } }, .{ .rectangle = .{ .width = 16384, .height = 16384 } } } } } },
        .{ .key = c.SPA_FORMAT_AUDIO_channels, .value = .int(2) },
    } });

    // The same object through libspa's builder (the reference implementation).
    var cbuf: [512]u8 align(8) = undefined;
    var cb: c.struct_spa_pod_builder = .{ .data = &cbuf, .size = cbuf.len };
    var f: c.struct_spa_pod_frame = undefined;
    var ch: c.struct_spa_pod_frame = undefined;
    _ = c.spa_pod_builder_push_object(&cb, &f, c.SPA_TYPE_OBJECT_Format, c.SPA_PARAM_EnumFormat);
    _ = c.spa_pod_builder_prop(&cb, c.SPA_FORMAT_mediaType, 0);
    _ = c.spa_pod_builder_id(&cb, c.SPA_MEDIA_TYPE_video);
    _ = c.spa_pod_builder_prop(&cb, c.SPA_FORMAT_VIDEO_format, 0);
    _ = c.spa_pod_builder_id(&cb, c.SPA_VIDEO_FORMAT_BGRx);
    _ = c.spa_pod_builder_prop(&cb, c.SPA_FORMAT_VIDEO_modifier, c.SPA_POD_PROP_FLAG_MANDATORY | c.SPA_POD_PROP_FLAG_DONT_FIXATE);
    _ = c.spa_pod_builder_push_choice(&cb, &ch, c.SPA_CHOICE_Enum, 0);
    _ = c.spa_pod_builder_long(&cb, 0x0300000000606010);
    _ = c.spa_pod_builder_long(&cb, 0);
    _ = c.spa_pod_builder_long(&cb, 0x0300000000606010);
    _ = c.spa_pod_builder_pop(&cb, &ch);
    _ = c.spa_pod_builder_prop(&cb, c.SPA_FORMAT_VIDEO_size, 0);
    _ = c.spa_pod_builder_push_choice(&cb, &ch, c.SPA_CHOICE_Range, 0);
    _ = c.spa_pod_builder_rectangle(&cb, 1920, 1080);
    _ = c.spa_pod_builder_rectangle(&cb, 1, 1);
    _ = c.spa_pod_builder_rectangle(&cb, 16384, 16384);
    _ = c.spa_pod_builder_pop(&cb, &ch);
    _ = c.spa_pod_builder_prop(&cb, c.SPA_FORMAT_AUDIO_channels, 0);
    _ = c.spa_pod_builder_int(&cb, 2);
    const cpod: *const c.struct_spa_pod = @ptrCast(@alignCast(c.spa_pod_builder_pop(&cb, &f)));
    try std.testing.expectEqualSlices(u8, Reader.of(cpod).bytes, Reader.of(zpod).bytes);

    const r = Reader.of(zpod);
    try std.testing.expectEqual(@as(u32, c.SPA_VIDEO_FORMAT_BGRx), try r.prop(c.SPA_FORMAT_VIDEO_format).?.value.get(u32));
    const m = r.prop(c.SPA_FORMAT_VIDEO_modifier).?;
    try std.testing.expect(m.dontFixate());
    try std.testing.expectEqual(@as(usize, 3), m.value.values(i64).len);
    try std.testing.expectEqual(Rectangle{ .width = 1920, .height = 1080 }, try r.prop(c.SPA_FORMAT_VIDEO_size).?.value.get(Rectangle));
    try std.testing.expectEqual(@as(i32, 2), try r.prop(c.SPA_FORMAT_AUDIO_channels).?.value.get(i32));
    try std.testing.expect(r.prop(c.SPA_FORMAT_VIDEO_framerate) == null);
}
