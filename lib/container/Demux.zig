//! Read a media file's packets (any container FFmpeg knows), through io_uring
//! (`File`). Pure CPU and byte-level: no codecs are opened here — decoders (GPU video
//! in `media`, CPU audio) and the remuxer consume the packets.
const Demux = @This();
const std = @import("std");
const c = @import("c");
const File = @import("File.zig");
const averr = @import("root.zig").averr;

pub const Kind = enum { video, audio, subtitle, other };

pub const Stream = struct {
    index: u32,
    kind: Kind,
    codec: []const u8,
    time_base: c.AVRational,
    params: *const c.AVCodecParameters,
    /// ns, 0 if unknown.
    duration_ns: i64,
    /// Container metadata ("language" ISO 639, "title"); empty when absent.
    language: []const u8,
    title: []const u8,
    /// Marked default by the container.
    default: bool,
};

gpa: std.mem.Allocator,
file: *File,
fmt: *c.AVFormatContext,

pub fn open(gpa: std.mem.Allocator, path: []const u8) !*Demux {
    const self = try gpa.create(Demux);
    errdefer gpa.destroy(self);
    const file = try gpa.create(File);
    errdefer gpa.destroy(file);
    try file.open(path, .read);
    errdefer file.close();
    var fmt: [*c]c.AVFormatContext = c.avformat_alloc_context();
    fmt.*.pb = file.avio;
    var r = c.avformat_open_input(&fmt, null, null, null);
    if (r < 0) return averr("avformat_open_input", r);
    errdefer c.avformat_close_input(&fmt);
    r = c.avformat_find_stream_info(fmt, null);
    if (r < 0) return averr("avformat_find_stream_info", r);
    self.* = .{ .gpa = gpa, .file = file, .fmt = fmt };
    return self;
}

pub fn close(self: *Demux) void {
    var fmt: [*c]c.AVFormatContext = self.fmt;
    c.avformat_close_input(&fmt);
    self.file.close();
    self.gpa.destroy(self.file);
    self.gpa.destroy(self);
}

pub fn count(self: *const Demux) u32 {
    return self.fmt.nb_streams;
}

pub fn stream(self: *const Demux, i: u32) Stream {
    const st = self.fmt.streams[i];
    const p = st.*.codecpar;
    return .{
        .index = i,
        .kind = switch (p.*.codec_type) {
            c.AVMEDIA_TYPE_VIDEO => .video,
            c.AVMEDIA_TYPE_AUDIO => .audio,
            c.AVMEDIA_TYPE_SUBTITLE => .subtitle,
            else => .other,
        },
        .codec = std.mem.span(c.avcodec_get_name(p.*.codec_id)),
        .time_base = st.*.time_base,
        .params = p,
        .duration_ns = if (st.*.duration > 0) c.av_rescale_q(st.*.duration, st.*.time_base, ns_base) else 0,
        .language = meta(st.*.metadata, "language"),
        .title = meta(st.*.metadata, "title"),
        .default = st.*.disposition & c.AV_DISPOSITION_DEFAULT != 0,
    };
}

fn meta(dict: ?*c.AVDictionary, key: [*:0]const u8) []const u8 {
    const e = c.av_dict_get(dict, key, null, 0) orelse return "";
    return std.mem.span(e.*.value);
}

/// Read only `keep` (the demuxer skips every other stream's payload).
pub fn only(self: *Demux, keep: u32) void {
    for (0..self.fmt.nb_streams) |i| self.fmt.streams[i].*.discard = if (i == keep) c.AVDISCARD_DEFAULT else c.AVDISCARD_ALL;
}

/// The stream FFmpeg considers primary for `kind`, if any.
pub fn best(self: *const Demux, kind: Kind) ?u32 {
    const t: c.enum_AVMediaType = switch (kind) {
        .video => c.AVMEDIA_TYPE_VIDEO,
        .audio => c.AVMEDIA_TYPE_AUDIO,
        .subtitle => c.AVMEDIA_TYPE_SUBTITLE,
        .other => return null,
    };
    const r = c.av_find_best_stream(self.fmt, t, -1, -1, null, 0);
    return if (r < 0) null else @intCast(r);
}

/// Container duration in ns (0 if unknown).
pub fn durationNs(self: *const Demux) i64 {
    return if (self.fmt.duration > 0) self.fmt.duration * 1000 else 0;
}

/// Next packet into `pkt` (unref'd first); false at end of file.
pub fn read(self: *Demux, pkt: *c.AVPacket) !bool {
    c.av_packet_unref(pkt);
    const r = c.av_read_frame(self.fmt, pkt);
    if (r == c.AVERROR_EOF) return false;
    if (r < 0) return averr("av_read_frame", r);
    return true;
}

/// Seek `stream_index` to the keyframe at or before `ns` (ns from stream start).
pub fn seek(self: *Demux, stream_index: u32, ns: i64) !void {
    const st = self.fmt.streams[stream_index];
    const ts = c.av_rescale_q(ns, ns_base, st.*.time_base);
    const r = c.av_seek_frame(self.fmt, @intCast(stream_index), ts, c.AVSEEK_FLAG_BACKWARD);
    if (r < 0) return averr("av_seek_frame", r);
}

pub const ns_base: c.AVRational = .{ .num = 1, .den = 1_000_000_000 };
