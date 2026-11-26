//! An encoder's output side, FFmpeg send/receive done once for every encoder (video
//! and audio): `send` never fails with EAGAIN — when the codec is full, its ready
//! packets move into our queue and the frame is sent again. `receive` serves the
//! queue first, then the codec.
const Output = @This();
const std = @import("std");
const c = @import("c");
const averr = @import("container").averr;

codec: *c.AVCodecContext,
queue: std.ArrayList(*c.AVPacket) = .empty,
head: usize = 0,

pub fn deinit(self: *Output) void {
    for (self.queue.items[self.head..]) |p| {
        var x: [*c]c.AVPacket = p;
        c.av_packet_free(&x);
    }
    self.queue.deinit(std.heap.c_allocator);
}

/// Send `frame` (null = flush).
pub fn send(self: *Output, frame: ?*const c.AVFrame) !void {
    while (true) {
        const r = c.avcodec_send_frame(self.codec, frame);
        if (r == 0) return;
        if (r != c.AVERROR(c.EAGAIN)) return averr("avcodec_send_frame", r);
        // Full: take its ready packets, then the frame fits.
        while (true) {
            const p: *c.AVPacket = c.av_packet_alloc() orelse return error.OutOfMemory;
            const g = c.avcodec_receive_packet(self.codec, p);
            if (g != 0) {
                var x: [*c]c.AVPacket = p;
                c.av_packet_free(&x);
                if (g == c.AVERROR(c.EAGAIN)) break;
                return averr("avcodec_receive_packet", g);
            }
            try self.queue.append(std.heap.c_allocator, p);
        }
    }
}

/// Next packet into `pkt`; false when none is ready (or drained after a flush).
pub fn receive(self: *Output, pkt: *c.AVPacket) !bool {
    if (self.head < self.queue.items.len) {
        const q = self.queue.items[self.head];
        c.av_packet_move_ref(pkt, q);
        var x: [*c]c.AVPacket = q;
        c.av_packet_free(&x);
        self.head += 1;
        if (self.head == self.queue.items.len) {
            self.queue.clearRetainingCapacity();
            self.head = 0;
        }
        return true;
    }
    const r = c.avcodec_receive_packet(self.codec, pkt);
    if (r == 0) return true;
    if (r == c.AVERROR(c.EAGAIN) or r == c.AVERROR_EOF) return false;
    return averr("avcodec_receive_packet", r);
}
