//! H.264 / HEVC NAL framing for splicing: packets in MP4/MKV are length-prefixed
//! (avcC/hvcC, the length size in the codec's extradata); encoders emit Annex B
//! (start codes). Also the stream's own parameter sets, from that extradata, to put
//! back in band where a spliced segment's parameter sets replaced them.
const std = @import("std");

pub const Framing = struct {
    /// Bytes per NAL length prefix (1, 2 or 4); 0 = Annex B (start codes).
    length_size: u8,
    /// The extradata's parameter sets (VPS/SPS/PPS) in this framing.
    param_sets: []u8,

    pub fn deinit(f: *Framing, gpa: std.mem.Allocator) void {
        gpa.free(f.param_sets);
    }
};

pub const Codec = enum { h264, hevc };

/// The framing and parameter sets described by a stream's extradata.
pub fn framing(gpa: std.mem.Allocator, codec: Codec, extradata: []const u8) !Framing {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(gpa);
    if (isAnnexB(extradata)) {
        try out.appendSlice(gpa, extradata);
        return .{ .length_size = 0, .param_sets = try out.toOwnedSlice(gpa) };
    }
    var nals: std.ArrayList([]const u8) = .empty;
    defer nals.deinit(gpa);
    var ls: u8 = undefined;
    switch (codec) {
        .h264 => {
            // avcC: version, profile, compat, level, 0xfc|lengthSizeMinusOne,
            // 0xe0|numSPS, {u16 len, sps}…, numPPS, {u16 len, pps}…
            if (extradata.len < 7) return error.BadExtradata;
            ls = (extradata[4] & 3) + 1;
            var p: usize = 5;
            for (0..2) |list| {
                if (p >= extradata.len) return error.BadExtradata;
                const n = if (list == 0) extradata[p] & 0x1f else extradata[p];
                p += 1;
                for (0..n) |_| {
                    const len = try be16(extradata, p);
                    p += 2;
                    if (p + len > extradata.len) return error.BadExtradata;
                    try nals.append(gpa, extradata[p..][0..len]);
                    p += len;
                }
            }
        },
        .hevc => {
            // hvcC: 22 bytes of config (lengthSizeMinusOne in byte 21), numOfArrays,
            // {type, u16 numNalus, {u16 len, nal}…}…
            if (extradata.len < 23) return error.BadExtradata;
            ls = (extradata[21] & 3) + 1;
            const arrays = extradata[22];
            var p: usize = 23;
            for (0..arrays) |_| {
                p += 1; // array_completeness | type
                const n = try be16(extradata, p);
                p += 2;
                for (0..n) |_| {
                    const len = try be16(extradata, p);
                    p += 2;
                    if (p + len > extradata.len) return error.BadExtradata;
                    try nals.append(gpa, extradata[p..][0..len]);
                    p += len;
                }
            }
        },
    }
    for (nals.items) |n| try appendPrefixed(gpa, &out, ls, n);
    return .{ .length_size = ls, .param_sets = try out.toOwnedSlice(gpa) };
}

/// Annex B (start codes) → `length_size`-prefixed NAL units (0: unchanged).
pub fn toFraming(gpa: std.mem.Allocator, annexb: []const u8, length_size: u8) ![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(gpa);
    if (length_size == 0) {
        try out.appendSlice(gpa, annexb);
        return out.toOwnedSlice(gpa);
    }
    var it = AnnexB{ .data = annexb };
    while (it.next()) |n| try appendPrefixed(gpa, &out, length_size, n);
    return out.toOwnedSlice(gpa);
}

fn appendPrefixed(gpa: std.mem.Allocator, out: *std.ArrayList(u8), ls: u8, nal: []const u8) !void {
    if (ls == 0) {
        try out.appendSlice(gpa, &.{ 0, 0, 0, 1 });
    } else {
        const bits: u6 = @intCast(8 * @as(u32, ls));
        if (ls < 4 and nal.len >> bits != 0) return error.NalTooLong;
        var i: u8 = ls;
        while (i > 0) : (i -= 1) {
            const shift: u6 = @intCast(8 * @as(u32, i - 1));
            try out.append(gpa, @truncate(nal.len >> shift));
        }
    }
    try out.appendSlice(gpa, nal);
}

fn be16(b: []const u8, p: usize) !u16 {
    if (p + 2 > b.len) return error.BadExtradata;
    return (@as(u16, b[p]) << 8) | b[p + 1];
}

fn isAnnexB(b: []const u8) bool {
    return (b.len >= 4 and std.mem.eql(u8, b[0..4], &.{ 0, 0, 0, 1 })) or (b.len >= 3 and std.mem.eql(u8, b[0..3], &.{ 0, 0, 1 }));
}

/// NAL units of an Annex B buffer (without start codes or trailing zeros).
const AnnexB = struct {
    data: []const u8,
    pos: usize = 0,

    fn next(it: *AnnexB) ?[]const u8 {
        const d = it.data;
        // Skip to after the next start code.
        while (it.pos + 3 <= d.len and !(d[it.pos] == 0 and d[it.pos + 1] == 0 and d[it.pos + 2] == 1)) it.pos += 1;
        if (it.pos + 3 > d.len) return null;
        const start = it.pos + 3;
        var e = start;
        while (e + 3 <= d.len and !(d[e] == 0 and d[e + 1] == 0 and (d[e + 2] == 1 or (d[e + 2] == 0 and e + 3 < d.len and d[e + 3] == 1)))) e += 1;
        if (e + 3 > d.len) e = d.len;
        it.pos = e;
        var end = e;
        while (end > start and d[end - 1] == 0) end -= 1; // trailing_zero_8bits
        return d[start..end];
    }
};

test "Annex B → 4-byte length prefixes, and avcC parameter sets" {
    const gpa = std.testing.allocator;
    const ab = [_]u8{ 0, 0, 0, 1, 0x67, 0xaa, 0, 0, 1, 0x68, 0xbb, 0xcc, 0, 0, 0, 1, 0x65, 1, 2, 3 };
    const out = try toFraming(gpa, &ab, 4);
    defer gpa.free(out);
    try std.testing.expectEqualSlices(u8, &.{ 0, 0, 0, 2, 0x67, 0xaa, 0, 0, 0, 3, 0x68, 0xbb, 0xcc, 0, 0, 0, 4, 0x65, 1, 2, 3 }, out);
    // avcC with one SPS (67 aa) and one PPS (68 bb), 4-byte lengths.
    const avcc = [_]u8{ 1, 0x64, 0, 0x1f, 0xff, 0xe1, 0, 2, 0x67, 0xaa, 1, 0, 2, 0x68, 0xbb };
    var f = try framing(gpa, .h264, &avcc);
    defer f.deinit(gpa);
    try std.testing.expectEqual(@as(u8, 4), f.length_size);
    try std.testing.expectEqualSlices(u8, &.{ 0, 0, 0, 2, 0x67, 0xaa, 0, 0, 0, 2, 0x68, 0xbb }, f.param_sets);
}
