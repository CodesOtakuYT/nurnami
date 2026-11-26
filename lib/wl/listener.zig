//! Build a complete wl listener struct from a namespace of handlers.
//! libwayland calls every slot, so unhandled events get a no-op. On x86-64 SysV,
//! calling a no-arg C function with extra args is well-defined (caller cleans up),
//! and x86-64 is our only target.
const std = @import("std");

fn noop() callconv(.c) void {}

pub fn fill(comptime T: type, comptime impl: type) T {
    // Catch typos: every pub decl in `impl` must name an event.
    for (@typeInfo(impl).@"struct".decl_names) |d| {
        if (!@hasField(T, d)) @compileError(@typeName(T) ++ " has no event '" ++ d ++ "'");
    }
    var l: T = .{};
    const info = @typeInfo(T).@"struct";
    inline for (info.field_names, info.field_types) |name, FT| {
        @field(l, name) = if (@hasDecl(impl, name)) @field(impl, name) else @as(FT, @ptrCast(&noop));
    }
    return l;
}
