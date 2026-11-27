//! Text subtitles: every cue of one stream, loaded on a background thread, looked up
//! by media time. The source is a subtitle stream inside the media file, or an
//! external file (.srt / .ass / .ssa / .vtt — anything FFmpeg demuxes as text
//! subtitles).
//!
//! Loading reads the source once with every other stream discarded (the demuxer
//! skips their payload), so a long file costs a skim, not a decode. Cues appear as
//! they're read; `active` may be called meanwhile (a cue not loaded yet just isn't
//! shown).
//!
//! Text only: ASS override tags ({\i1}, {\pos(…)}…) are removed and line breaks kept
//! — styling and positioning (libass) are not rendered. Bitmap subtitles (PGS,
//! VobSub) are rejected at open (`error.BitmapSubtitles`).
const Subtitles = @This();
const std = @import("std");
const c = @import("c");
const sys = @import("sys");
const Demux = @import("container").Demux;
const averr = @import("Device.zig").averr;
const log = std.log.scoped(.subtitles);

pub const Cue = struct { start: i64, end: i64, text: []const u8 };

gpa: std.mem.Allocator,
demux: *Demux,
codec: *c.AVCodecContext,
stream: u32,
/// Cue text storage (append-only while loading).
arena: std.heap.ArenaAllocator,
cues: std.ArrayList(Cue) = .empty,
lock: sys.SpinLock = .{},
thread: ?sys.thread.Thread = null,
stop: std.atomic.Value(bool) = .init(false),
status: std.atomic.Value(Status) = .init(.loading),
/// Packets the decoder rejected (their cues are missing); final once not `.loading`.
skipped: std.atomic.Value(u32) = .init(0),

/// The load's one published state (set only by `load`).
pub const Status = enum(u8) {
    loading,
    /// Every cue is in (`skipped` packets could not be decoded).
    loaded,
    /// Reading stopped on an error: the cues so far are all there will be.
    failed,
};

/// Stream `index` of `path` (null = the file's first subtitle stream — for an
/// external subtitle file).
pub fn open(gpa: std.mem.Allocator, path: []const u8, index: ?u32) !*Subtitles {
    const self = try gpa.create(Subtitles);
    errdefer gpa.destroy(self);
    const demux = try Demux.open(gpa, path);
    errdefer demux.close();
    const stream = index orelse demux.best(.subtitle) orelse return error.NoSubtitles;
    const st = demux.stream(stream);
    if (st.kind != .subtitle) return error.NotSubtitles;
    const desc = c.avcodec_descriptor_get(st.params.codec_id);
    if (desc == null or desc.*.props & c.AV_CODEC_PROP_TEXT_SUB == 0) return error.BitmapSubtitles;
    demux.only(stream);
    const dec = c.avcodec_find_decoder(st.params.codec_id) orelse return error.NoDecoder;
    const codec = c.avcodec_alloc_context3(dec) orelse return error.OutOfMemory;
    errdefer {
        var cc: [*c]c.AVCodecContext = codec;
        c.avcodec_free_context(&cc);
    }
    var r = c.avcodec_parameters_to_context(codec, st.params);
    if (r < 0) return averr("avcodec_parameters_to_context", r);
    codec.*.pkt_timebase = st.time_base;
    r = c.avcodec_open2(codec, dec, null);
    if (r < 0) return averr("avcodec_open2(subtitles)", r);
    self.* = .{ .gpa = gpa, .demux = demux, .codec = codec, .stream = stream, .arena = .init(gpa) };
    self.thread = try sys.thread.spawn("subs", load, .{self});
    return self;
}

pub fn close(self: *Subtitles) void {
    self.stop.store(true, .release);
    if (self.thread) |t| t.join();
    var cc: [*c]c.AVCodecContext = self.codec;
    c.avcodec_free_context(&cc);
    self.demux.close();
    self.cues.deinit(self.gpa);
    self.arena.deinit();
    self.gpa.destroy(self);
}

fn load(self: *Subtitles) void {
    self.loadAll() catch |e| {
        log.err("loading subtitles: {t}", .{e});
        self.status.store(.failed, .release);
        return;
    };
    const skipped = self.skipped.load(.monotonic);
    if (skipped > 0) log.warn("{d} subtitle packets could not be decoded", .{skipped});
    self.status.store(.loaded, .release);
}

fn loadAll(self: *Subtitles) !void {
    const pkt = c.av_packet_alloc() orelse return error.OutOfMemory;
    defer {
        var p: [*c]c.AVPacket = pkt;
        c.av_packet_free(&p);
    }
    while (!self.stop.load(.acquire)) {
        if (!try self.demux.read(pkt)) break;
        if (pkt.*.stream_index != self.stream) continue;
        var sub: c.AVSubtitle = undefined;
        var got: c_int = 0;
        const r = c.avcodec_decode_subtitle2(self.codec, &sub, &got, pkt);
        if (r < 0) {
            _ = self.skipped.fetchAdd(1, .monotonic);
            continue;
        }
        if (got == 0) continue;
        defer c.avsubtitle_free(&sub);
        if (pkt.*.pts == c.AV_NOPTS_VALUE) {
            _ = self.skipped.fetchAdd(1, .monotonic);
            continue;
        }
        const pts = self.demux.toNs(self.stream, pkt.*.pts);
        const dur: i64 = if (pkt.*.duration > 0) c.av_rescale_q(pkt.*.duration, self.demux.fmt.streams[self.stream].*.time_base, Demux.ns_base) else @as(i64, sub.end_display_time) * std.time.ns_per_ms;
        var text: std.ArrayList(u8) = .empty;
        for (sub.rects[0..sub.num_rects]) |rect| {
            const raw = if (rect.*.ass != null) std.mem.span(rect.*.ass) else if (rect.*.text != null) std.mem.span(rect.*.text) else continue;
            if (text.items.len > 0) try text.append(self.arena.allocator(), '\n');
            try plain(self.arena.allocator(), &text, if (rect.*.ass != null) dialogueText(raw) else raw);
        }
        if (text.items.len == 0) continue;
        const cue: Cue = .{ .start = pts + @as(i64, sub.start_display_time) * std.time.ns_per_ms, .end = pts + dur, .text = text.items };
        self.lock.lock();
        defer self.lock.unlock();
        // Keep cues sorted by start (containers interleave them nearly in order).
        var i = self.cues.items.len;
        while (i > 0 and self.cues.items[i - 1].start > cue.start) i -= 1;
        try self.cues.insert(self.gpa, i, cue);
    }
}

/// FFmpeg's ASS event line: "ReadOrder,Layer,Style,Name,MarginL,MarginR,MarginV,
/// Effect,Text" — the text is everything after the 8th comma.
fn dialogueText(line: []const u8) []const u8 {
    var commas: u32 = 0;
    for (line, 0..) |ch, i| if (ch == ',') {
        commas += 1;
        if (commas == 8) return line[i + 1 ..];
    };
    return line;
}

/// ASS text → plain: drop {…} override blocks, \N / \n → newline, \h → space.
fn plain(a: std.mem.Allocator, out: *std.ArrayList(u8), s: []const u8) !void {
    var i: usize = 0;
    while (i < s.len) {
        if (s[i] == '{') {
            i = (std.mem.indexOfScalarPos(u8, s, i, '}') orelse (s.len - 1)) + 1;
        } else if (s[i] == '\\' and i + 1 < s.len and (s[i + 1] == 'N' or s[i + 1] == 'n')) {
            try out.append(a, '\n');
            i += 2;
        } else if (s[i] == '\\' and i + 1 < s.len and s[i + 1] == 'h') {
            try out.append(a, ' ');
            i += 2;
        } else if (s[i] != '\r') {
            try out.append(a, s[i]);
            i += 1;
        } else i += 1;
    }
    while (out.items.len > 0 and (out.items[out.items.len - 1] == '\n' or out.items[out.items.len - 1] == ' ')) out.items.len -= 1;
}

/// The text of every cue showing at media time `t`, joined by newlines, into `buf`.
pub fn active(self: *Subtitles, t: i64, buf: []u8) []const u8 {
    self.lock.lock();
    defer self.lock.unlock();
    var n: usize = 0;
    for (self.cues.items) |cue| {
        if (cue.start > t) break;
        if (t >= cue.end) continue;
        const sep: usize = @intFromBool(n > 0);
        if (n + sep + cue.text.len > buf.len) break;
        if (sep == 1) buf[n] = '\n';
        @memcpy(buf[n + sep ..][0..cue.text.len], cue.text);
        n += sep + cue.text.len;
    }
    return buf[0..n];
}

pub fn count(self: *Subtitles) usize {
    self.lock.lock();
    defer self.lock.unlock();
    return self.cues.items.len;
}

test "ASS text to plain" {
    const gpa = std.testing.allocator;
    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(gpa);
    try plain(gpa, &out, dialogueText("0,0,Default,,0,0,0,,{\\i1}Hello{\\i0}\\Nworld\\hagain"));
    try std.testing.expectEqualStrings("Hello\nworld again", out.items);
}

test "external SRT: cues by time" {
    const gpa = std.testing.allocator;
    const s = try open(gpa, @import("test_media").srt, null);
    defer s.close();
    while (s.status.load(.acquire) == .loading) std.Thread.yield() catch {};
    try std.testing.expectEqual(Status.loaded, s.status.load(.acquire));
    try std.testing.expectEqual(@as(usize, 2), s.count());
    var buf: [256]u8 = undefined;
    try std.testing.expectEqualStrings("First line\nsecond line", s.active(500 * std.time.ns_per_ms, &buf));
    try std.testing.expectEqualStrings("", s.active(1500 * std.time.ns_per_ms, &buf));
    try std.testing.expectEqualStrings("Italic", s.active(2100 * std.time.ns_per_ms, &buf));
}

test "embedded subtitle stream" {
    const gpa = std.testing.allocator;
    var l = try @import("tracks.zig").list(gpa, @import("test_media").multi);
    defer l.deinit();
    var buf: [4]@import("tracks.zig").Track = undefined;
    const s = try open(gpa, @import("test_media").multi, l.of(.subtitle, &buf)[0].index);
    defer s.close();
    while (s.status.load(.acquire) == .loading) std.Thread.yield() catch {};
    try std.testing.expectEqual(Status.loaded, s.status.load(.acquire));
    var tb: [256]u8 = undefined;
    try std.testing.expectEqualStrings("First line\nsecond line", s.active(500 * std.time.ns_per_ms, &tb));
}
