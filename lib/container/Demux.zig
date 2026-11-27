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
/// The file's start (its first video/audio timestamp, ns; see `origin`).
/// Every time this API takes or hands out is ns from here ("ns from stream start"):
/// MPEG-TS, camera and cut files often don't start at 0. Streams keep their offsets
/// to each other (A/V sync); only the common start is removed.
origin_ns: i64,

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
    self.* = .{ .gpa = gpa, .file = file, .fmt = fmt, .origin_ns = origin(fmt) };
    return self;
}

/// The earliest start of the video and audio streams (what playback starts at); 0
/// for files with neither (an external subtitle file's times are absolute).
fn origin(fmt: *const c.AVFormatContext) i64 {
    var o: ?i64 = null;
    for (fmt.streams[0..fmt.nb_streams]) |st| {
        const t = st.*.codecpar.*.codec_type;
        if (t != c.AVMEDIA_TYPE_VIDEO and t != c.AVMEDIA_TYPE_AUDIO) continue;
        if (st.*.start_time == c.AV_NOPTS_VALUE) continue;
        const s = c.av_rescale_q(st.*.start_time, st.*.time_base, ns_base);
        o = if (o) |x| @min(x, s) else s;
    }
    return o orelse 0;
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

/// A timestamp of `stream_index` (its time base) as ns from the file's start.
/// The one stream-time → ns conversion: decoders, cutters and remuxers use it.
pub fn toNs(self: *const Demux, stream_index: u32, ts: i64) i64 {
    return c.av_rescale_q(ts, self.fmt.streams[stream_index].*.time_base, ns_base) - self.origin_ns;
}

/// ns from the file's start as a timestamp of `stream_index` (inverse of `toNs`).
pub fn fromNs(self: *const Demux, stream_index: u32, ns: i64) i64 {
    return c.av_rescale_q(ns + self.origin_ns, ns_base, self.fmt.streams[stream_index].*.time_base);
}

/// Seek `stream_index` to the keyframe at or before `ns` (ns from stream start).
pub fn seek(self: *Demux, stream_index: u32, ns: i64) !void {
    const ts = self.fromNs(stream_index, ns);
    const first = self.fmt.streams[stream_index].*.start_time;
    // Byte-stream formats (MPEG-TS/PS: discontinuous timestamps, no index).
    const byte_stream = self.fmt.iformat.*.flags & c.AVFMT_TS_DISCONT != 0;
    // At or before the stream's first timestamp: the start of the data. Demuxers
    // that search by byte position (MPEG-TS, whose index takes every packet for a
    // keyframe) would otherwise land inside the first GOP and lose it.
    const r = if (first != c.AV_NOPTS_VALUE and ts <= first and byte_stream)
        c.av_seek_frame(self.fmt, -1, 0, c.AVSEEK_FLAG_BYTE)
    else
        c.av_seek_frame(self.fmt, @intCast(stream_index), ts, c.AVSEEK_FLAG_BACKWARD);
    if (r < 0) return averr("av_seek_frame", r);
}

pub const ns_base: c.AVRational = .{ .num = 1, .den = 1_000_000_000 };
