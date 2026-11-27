//! Command lines, declared once: a program describes its arguments as a struct and
//! gets parsing, `--help`/`-h`, usage text and precise errors from that one place.
//!
//!   const Args = struct {
//!       pub const about = "nurnami-remux — copy streams into another container";
//!       pub const positional = .{ "in", "out" };
//!       pub const help = .{ .in = "input file", .out = "output (format from the extension)", .only = "keep only video or audio" };
//!       in: [:0]const u8,
//!       out: [:0]const u8,
//!       only: ?enum { video, audio } = null,
//!   };
//!   const a = sys.cli.parse(Args, argv) orelse return 2; // usage/--help already printed
//!
//! Field types: [:0]const u8 (text), integers, floats, enums (by name), bool (a
//! flag: `--name`), and optionals of those. Fields with a default are optional;
//! others are required. Option `foo_bar` is spelled `--foo-bar`.
//!
//! The last positional may be `[]const [:0]const u8`: it takes every remaining
//! argument (at least one), so options go before it. Or it may be `Names(n)`:
//! every positional argument, up to n, with options anywhere among them.
//!
//! `pub const after_dashes = "field"` (a `[]const [:0]const u8` field with a
//! default): everything after a `--` argument goes there untouched (a command
//! line to run).
const std = @import("std");

fn print(comptime f: []const u8, args: anytype) void {
    std.debug.print(f, args);
}

fn flagName(comptime field: []const u8) []const u8 {
    comptime {
        var out: [field.len]u8 = undefined;
        for (field, 0..) |ch, i| out[i] = if (ch == '_') '-' else ch;
        const final = out;
        return &final;
    }
}

/// A positional taking every positional argument (at most `cap`).
pub fn Names(comptime cap: usize) type {
    return struct {
        pub const names_cap = cap;
        items: [cap][:0]const u8 = undefined,
        len: usize = 0,

        pub fn slice(self: *const @This()) []const [:0]const u8 {
            return self.items[0..self.len];
        }
    };
}

fn isNames(comptime T: type) bool {
    return @typeInfo(T) == .@"struct" and @hasDecl(T, "names_cap");
}

fn isPositional(comptime S: type, comptime name: []const u8) bool {
    if (!@hasDecl(S, "positional")) return false;
    inline for (S.positional) |p| if (comptime std.mem.eql(u8, p, name)) return true;
    return false;
}

fn helpOf(comptime S: type, comptime name: []const u8) []const u8 {
    if (@hasDecl(S, "help") and @hasField(@TypeOf(S.help), name)) return @field(S.help, name);
    return "";
}

fn Base(comptime T: type) type {
    return switch (@typeInfo(T)) {
        .optional => |o| o.child,
        else => T,
    };
}

fn valueHint(comptime T: type) []const u8 {
    const B = Base(T);
    return switch (@typeInfo(B)) {
        .int => "N",
        .float => "X",
        .@"enum" => |e| comptime blk: {
            var txt: []const u8 = "";
            for (e.field_names, 0..) |n, i| txt = txt ++ (if (i > 0) "|" else "") ++ n;
            break :blk txt;
        },
        else => "TEXT",
    };
}

/// Print the usage text generated from `S`.
pub fn usage(comptime S: type, program: []const u8) void {
    if (@hasDecl(S, "about")) print("{s}\n\n", .{S.about});
    print("usage: {s}", .{std.fs.path.basename(program)});
    if (@hasDecl(S, "positional")) inline for (S.positional) |p| {
        const T = @FieldType(S, p);
        if (comptime isRest(T)) print(" <{s}>...", .{p}) else if (comptime isNames(T)) print(" [{s}...]", .{p}) else if (@typeInfo(T) == .optional) print(" [{s}]", .{p}) else print(" <{s}>", .{p});
    };
    print(" [options]", .{});
    if (@hasDecl(S, "after_dashes")) print(" [-- <{s}>...]", .{S.after_dashes});
    print("\n", .{});
    if (@hasDecl(S, "positional")) inline for (S.positional) |p| print("  {s:<22} {s}\n", .{ p, helpOf(S, p) });
    print("options:\n", .{});
    const info = @typeInfo(S).@"struct";
    inline for (info.field_names, info.field_types) |name, T| {
        if (comptime isPositional(S, name)) continue;
        if (@hasDecl(S, "after_dashes") and comptime std.mem.eql(u8, name, S.after_dashes)) continue;
        const flag = comptime flagName(name);
        if (Base(T) == bool) {
            print("  --{s:<20} {s}\n", .{ flag, helpOf(S, name) });
        } else {
            var buf: [64]u8 = undefined;
            const left = std.fmt.bufPrint(&buf, "--{s} {s}", .{ flag, valueHint(T) }) catch flag;
            print("  {s:<22} {s}\n", .{ left, helpOf(S, name) });
        }
    }
    print("  {s:<22} {s}\n", .{ "-h, --help", "show this help" });
}

fn parseValue(comptime T: type, text: [:0]const u8) !T {
    const B = Base(T);
    const v: B = switch (@typeInfo(B)) {
        .int => try std.fmt.parseInt(B, text, 10),
        .float => try std.fmt.parseFloat(B, text),
        .@"enum" => std.meta.stringToEnum(B, text) orelse return error.InvalidChoice,
        .pointer => text,
        else => @compileError("cli: unsupported field type " ++ @typeName(T)),
    };
    return v;
}

pub const Error = error{ Help, Usage };

/// Parse `argv` (argv[0] is the program). Prints usage and returns null on
/// `--help` or any error (the caller exits: 0 after help is fine, 2 otherwise —
/// `wasHelp` tells which).
pub fn parse(comptime S: type, argv: []const [:0]const u8) ?S {
    return parseOrError(S, argv) catch |e| {
        if (e != error.Help) print("\n", .{});
        usage(S, argv[0]);
        last_was_help = e == error.Help;
        return null;
    };
}

var last_was_help = false;

/// After `parse` returned null: was it `--help` (exit 0) rather than an error?
pub fn wasHelp() bool {
    return last_was_help;
}

/// The exit code for a `parse` that returned null.
pub fn exitCode() u8 {
    return if (last_was_help) 0 else 2;
}

fn isRest(comptime T: type) bool {
    return T == []const [:0]const u8;
}

pub fn parseOrError(comptime S: type, argv: []const [:0]const u8) (Error || error{ InvalidCharacter, Overflow, InvalidChoice })!S {
    const info = @typeInfo(S).@"struct";
    var out: S = undefined;
    var set: [info.field_names.len]bool = @splat(false);
    var next_positional: usize = 0;
    var i: usize = 1;
    while (i < argv.len) : (i += 1) {
        const a = argv[i];
        if (std.mem.eql(u8, a, "-h") or std.mem.eql(u8, a, "--help")) return error.Help;
        if (std.mem.eql(u8, a, "--")) {
            if (@hasDecl(S, "after_dashes")) {
                inline for (info.field_names, 0..) |fname, fi| if (comptime std.mem.eql(u8, fname, S.after_dashes)) {
                    @field(out, fname) = argv[i + 1 ..];
                    set[fi] = true;
                };
                break;
            } else {
                print("error: unexpected '--'\n", .{});
                return error.Usage;
            }
        }
        if (std.mem.startsWith(u8, a, "--")) {
            const name = a[2..];
            var matched = false;
            inline for (info.field_names, info.field_types, 0..) |fname, T, fi| {
                const flag = comptime flagName(fname);
                const pos = comptime (isPositional(S, fname) or (@hasDecl(S, "after_dashes") and std.mem.eql(u8, fname, S.after_dashes)));
                if (!pos and std.mem.eql(u8, name, flag)) {
                    matched = true;
                    if (Base(T) == bool) {
                        @field(out, fname) = true;
                    } else {
                        if (i + 1 >= argv.len) {
                            print("error: --{s} needs a value ({s})\n", .{ name, valueHint(T) });
                            return error.Usage;
                        }
                        i += 1;
                        @field(out, fname) = parseValue(T, argv[i]) catch {
                            print("error: --{s}: bad value '{s}' (expected {s})\n", .{ name, argv[i], valueHint(T) });
                            return error.Usage;
                        };
                    }
                    set[fi] = true;
                }
            }
            if (!matched) {
                print("error: unknown option '{s}'\n", .{a});
                return error.Usage;
            }
            continue;
        }
        // positional
        var placed = false;
        if (@hasDecl(S, "positional")) inline for (S.positional, 0..) |p, pi| {
            if (!placed and pi == next_positional) {
                inline for (info.field_names, info.field_types, 0..) |fname, T, fi| if (comptime std.mem.eql(u8, fname, p)) {
                    if (comptime isRest(T)) {
                        @field(out, fname) = argv[i..];
                        i = argv.len; // everything after is part of it
                    } else if (comptime isNames(T)) {
                        if (!set[fi]) @field(out, fname) = .{};
                        const names = &@field(out, fname);
                        if (names.len == T.names_cap) {
                            print("error: more than {d} <{s}>\n", .{ T.names_cap, p });
                            return error.Usage;
                        }
                        names.items[names.len] = a;
                        names.len += 1;
                    } else @field(out, fname) = parseValue(T, a) catch {
                        print("error: <{s}>: bad value '{s}'\n", .{ p, a });
                        return error.Usage;
                    };
                    set[fi] = true;
                };
                placed = true;
            }
        };
        if (!placed) {
            print("error: unexpected argument '{s}'\n", .{a});
            return error.Usage;
        }
        // A Names positional takes every one that follows.
        var many = false;
        if (@hasDecl(S, "positional")) inline for (S.positional, 0..) |p, pi| if (pi == next_positional) {
            if (comptime isNames(@FieldType(S, p))) many = true;
        };
        if (!many) next_positional += 1;
    }
    inline for (info.field_names, info.field_types, info.field_attrs, 0..) |fname, T, attr, fi| if (!set[fi]) {
        if (attr.defaultValue(T)) |d| {
            @field(out, fname) = d;
        } else if (Base(T) == bool) {
            @field(out, fname) = false;
        } else {
            const flag = comptime flagName(fname);
            if (comptime isPositional(S, fname)) print("error: missing <{s}>\n", .{fname}) else print("error: missing --{s}\n", .{flag});
            return error.Usage;
        }
    };
    return out;
}

/// Subcommands: `U` is a union(enum) whose payloads are each command's Args struct
/// (with their own about/positional/help). Returns the parsed command, or null after
/// printing help / an error (see `exitCode`).
pub fn parseCommand(comptime U: type, argv: []const [:0]const u8) ?U {
    const info = @typeInfo(U).@"union";
    const listing = struct {
        fn f(prog: []const u8) void {
            if (@hasDecl(U, "about")) print("{s}\n\n", .{U.about});
            print("usage: {s} <command> [args]   ({s} <command> --help for details)\ncommands:\n", .{ std.fs.path.basename(prog), std.fs.path.basename(prog) });
            inline for (info.field_names, info.field_types) |n, T| {
                print("  {s:<10} {s}\n", .{ n, if (@hasDecl(T, "about")) T.about else "" });
            }
        }
    }.f;
    if (argv.len < 2 or std.mem.eql(u8, argv[1], "-h") or std.mem.eql(u8, argv[1], "--help")) {
        listing(argv[0]);
        last_was_help = argv.len >= 2;
        return null;
    }
    inline for (info.field_names, info.field_types) |n, T| {
        if (std.mem.eql(u8, argv[1], n)) {
            const a = parse(T, argv[1..]) orelse return null;
            return @unionInit(U, n, a);
        }
    }
    print("error: unknown command '{s}'\n\n", .{argv[1]});
    listing(argv[0]);
    last_was_help = false;
    return null;
}

test "subcommands" {
    const Cmd = union(enum) {
        png: struct {
            pub const positional = .{ "in", "out" };
            in: [:0]const u8,
            out: [:0]const u8,
        },
        device: struct {},
    };
    const c = parseCommand(Cmd, &.{ "x", "png", "a.pam", "b.png" }).?;
    try std.testing.expectEqualStrings("b.png", c.png.out);
    try std.testing.expect(parseCommand(Cmd, &.{ "x", "device" }).? == .device);
    try std.testing.expect(parseCommand(Cmd, &.{ "x", "nope" }) == null);
}

test "trailing list positional" {
    const Args = struct {
        pub const positional = .{"files"};
        files: []const [:0]const u8,
        speed: f32 = 1,
    };
    const a = try parseOrError(Args, &.{ "x", "--speed", "1.5", "a.mkv", "b.mp4" });
    try std.testing.expectEqual(@as(usize, 2), a.files.len);
    try std.testing.expectEqualStrings("b.mp4", a.files[1]);
    try std.testing.expectEqual(@as(f32, 1.5), a.speed);
    try std.testing.expectError(error.Usage, parseOrError(Args, &.{"x"})); // at least one
}

test "positionals, typed options, flags, defaults, errors" {
    const Args = struct {
        pub const positional = .{ "in", "out" };
        in: [:0]const u8,
        out: [:0]const u8,
        codec: enum { h264, hevc } = .hevc,
        qp: ?u8 = null,
        video_only: bool = false,
    };
    const ok = try parseOrError(Args, &.{ "x", "a.mp4", "--qp", "24", "b.mkv", "--video-only" });
    try std.testing.expectEqualStrings("a.mp4", ok.in);
    try std.testing.expectEqualStrings("b.mkv", ok.out);
    try std.testing.expectEqual(@as(?u8, 24), ok.qp);
    try std.testing.expect(ok.video_only);
    try std.testing.expectEqual(.hevc, ok.codec);
    try std.testing.expectError(error.Help, parseOrError(Args, &.{ "x", "--help" }));
    try std.testing.expectError(error.Usage, parseOrError(Args, &.{ "x", "a" })); // missing <out>
    try std.testing.expectError(error.Usage, parseOrError(Args, &.{ "x", "a", "b", "--codec", "vp9" }));
    try std.testing.expectError(error.Usage, parseOrError(Args, &.{ "x", "a", "b", "--nope" }));
    try std.testing.expectError(error.Usage, parseOrError(Args, &.{ "x", "a", "b", "c" }));
}

test "names anywhere among options; a command after --" {
    const Args = struct {
        pub const positional = .{"logs"};
        pub const after_dashes = "command";
        logs: Names(4) = .{},
        command: []const [:0]const u8 = &.{},
        grep: ?[:0]const u8 = null,
        failures: bool = false,
    };
    const a = try parseOrError(Args, &.{ "x", "a", "--failures", "b", "--grep", "P", "--", "zig", "build", "--grep", "a" });
    try std.testing.expectEqual(@as(usize, 2), a.logs.len);
    try std.testing.expectEqualStrings("b", a.logs.slice()[1]);
    try std.testing.expect(a.failures);
    try std.testing.expectEqualStrings("P", a.grep.?);
    try std.testing.expectEqual(@as(usize, 4), a.command.len);
    try std.testing.expectEqualStrings("--grep", a.command[2]);
    const none = try parseOrError(Args, &.{"x"});
    try std.testing.expectEqual(@as(usize, 0), none.logs.len);
    try std.testing.expectEqual(@as(usize, 0), none.command.len);
    // A value-taking option at the end: an error, not a crash.
    try std.testing.expectError(error.Usage, parseOrError(Args, &.{ "x", "a", "--grep" }));
    try std.testing.expectError(error.Usage, parseOrError(Args, &.{ "x", "a", "b", "c", "d", "e" }));
    try std.testing.expectError(error.Usage, parseOrError(Args, &.{ "x", "--command", "y" }));
}
