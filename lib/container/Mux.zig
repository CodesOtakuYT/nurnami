//! Write packets into a container (format from the file extension), through
//! io_uring (`File`). Pure CPU and byte-level: streams are declared from codec
//! parameters (copied from a Demux stream, or an encoder's), packets are rescaled
//! from their source time base.
const Mux = @This();
const std = @import("std");
const c = @import("c");
const File = @import("File.zig");
const averr = @import("root.zig").averr;

gpa: std.mem.Allocator,
file: *File,
fmt: *c.AVFormatContext,
/// Source time base of each output stream's packets.
src_tb: std.ArrayList(c.AVRational) = .empty,
started: bool = false,

pub fn create(gpa: std.mem.Allocator, path: []const u8) !*Mux {
    const self = try gpa.create(Mux);
    errdefer gpa.destroy(self);
    var zbuf: [std.fs.max_path_bytes]u8 = undefined;
    const z = try std.fmt.bufPrintSentinel(&zbuf, "{s}", .{path}, 0);
    var fmt: [*c]c.AVFormatContext = null;
    const r = c.avformat_alloc_output_context2(&fmt, null, null, z.ptr);
    if (r < 0) return averr("avformat_alloc_output_context2", r);
    errdefer c.avformat_free_context(fmt);
    const file = try gpa.create(File);
    errdefer gpa.destroy(file);
    try file.open(path, .write);
    fmt.*.pb = file.avio;
    fmt.*.flags |= c.AVFMT_FLAG_CUSTOM_IO;
    self.* = .{ .gpa = gpa, .file = file, .fmt = fmt };
    return self;
}

/// Declare an output stream with these codec parameters; returns its index.
/// `src_tb`: time base of the packets that will be written to it.
pub fn addStream(self: *Mux, params: *const c.AVCodecParameters, src_tb: c.AVRational) !u32 {
    std.debug.assert(!self.started);
    const st = c.avformat_new_stream(self.fmt, null) orelse return error.OutOfMemory;
    const r = c.avcodec_parameters_copy(st.*.codecpar, params);
    if (r < 0) return averr("avcodec_parameters_copy", r);
    st.*.codecpar.*.codec_tag = 0; // let the muxer pick its own tag
    st.*.time_base = src_tb;
    try self.src_tb.append(self.gpa, src_tb);
    return @intCast(st.*.index);
}

pub fn begin(self: *Mux) !void {
    const r = c.avformat_write_header(self.fmt, null);
    if (r < 0) return averr("avformat_write_header", r);
    self.started = true;
}

/// Write `pkt` to output stream `out` (timestamps rescaled from the stream's source
/// time base; the packet is consumed).
pub fn write(self: *Mux, out: u32, pkt: *c.AVPacket) !void {
    pkt.stream_index = @intCast(out);
    c.av_packet_rescale_ts(pkt, self.src_tb.items[out], self.fmt.streams[out].*.time_base);
    pkt.pos = -1;
    const r = c.av_interleaved_write_frame(self.fmt, pkt);
    if (r < 0) return averr("av_interleaved_write_frame", r);
}

/// Trailer, flush, close.
pub fn finish(self: *Mux) !void {
    if (self.started) {
        const r = c.av_write_trailer(self.fmt);
        if (r < 0) return averr("av_write_trailer", r);
    }
    c.avio_flush(self.file.avio);
}

pub fn destroy(self: *Mux) void {
    self.src_tb.deinit(self.gpa);
    c.avformat_free_context(self.fmt);
    self.file.close();
    self.gpa.destroy(self.file);
    self.gpa.destroy(self);
}
