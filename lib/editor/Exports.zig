//! Exports running in the background, owned apart from what started them: a
//! session closing or the file changing hands its running export here
//! (`Session.detachJob`) instead of waiting for it on the interface thread.
//! Polled per frame; each finished one is reported once (`takeFinished`).
//! `deinit` waits for the rest (quitting finishes their files).
const Exports = @This();
const std = @import("std");
const rtm = @import("runtime");
const media = rtm.media;
const annotate = rtm.annotate;

pub const Kind = enum { cut, drawn };

pub const Job = union(Kind) {
    /// A cut (media.cut, from a Session).
    cut: *media.cut.Job,
    /// A video with drawings burned in (lib/annotate).
    drawn: *annotate.ExportJob,

    fn done(j: Job) bool {
        return switch (j) {
            inline else => |x| x.done(),
        };
    }
    fn progress(j: Job) f32 {
        return switch (j) {
            inline else => |x| x.progress(),
        };
    }
    fn join(j: Job) anyerror!media.smart_render.Stats {
        return switch (j) {
            inline else => |x| x.join(),
        };
    }
};

pub const Finished = struct { kind: Kind, result: anyerror!media.smart_render.Stats };

gpa: std.mem.Allocator,
jobs: std.ArrayList(Job) = .empty,

pub fn init(gpa: std.mem.Allocator) Exports {
    return .{ .gpa = gpa };
}

pub fn deinit(e: *Exports) void {
    for (e.jobs.items) |j| _ = j.join() catch {};
    e.jobs.deinit(e.gpa);
}

/// Take `j` over (on failure it is waited for here, never lost).
pub fn add(e: *Exports, j: Job) void {
    e.jobs.append(e.gpa, j) catch {
        _ = j.join() catch {};
    };
}

/// A running export of `kind`'s progress (0 … 1), if one runs.
pub fn progress(e: *const Exports, kind: Kind) ?f32 {
    for (e.jobs.items) |j| if (j == kind) return j.progress();
    return null;
}

pub fn running(e: *const Exports, kind: Kind) bool {
    return e.progress(kind) != null;
}

/// The next export that finished (collected: its thread joined, freed).
pub fn takeFinished(e: *Exports) ?Finished {
    for (e.jobs.items, 0..) |j, i| if (j.done()) {
        _ = e.jobs.swapRemove(i);
        return .{ .kind = j, .result = j.join() };
    };
    return null;
}
