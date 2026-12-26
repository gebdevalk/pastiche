//! What a translated word's Zig code stands on (gear.zig): checked arithmetic, and the
//! way back into Pastiche for what allocates or looks inside a map. Built into both.
const std = @import("std");
const abi = @import("abi");

pub const Slot = abi.Slot;
/// something out of the ordinary: the interpreter runs the word again and says what
pub const Bail = error{Bail};

pub const Kind = enum(u8) { int, float, boolean, str, map };

pub const Host = extern struct {
    ctx: *anyopaque,
    /// the maps written in the words; their addresses differ from run to run
    maps: [*]const *const anyopaque,
    concat: *const fn (*anyopaque, *const Slot, *const Slot, *Slot) callconv(.c) u32,
    upper: *const fn (*anyopaque, *const Slot, *Slot) callconv(.c) u32,
    to_str: *const fn (*anyopaque, i64, *Slot) callconv(.c) u32,
    /// 2 is a key that is not there
    map_get: *const fn (*anyopaque, *const anyopaque, *const Slot, Kind, Kind, *Slot) callconv(.c) u32,
    map_has: *const fn (*anyopaque, *const anyopaque, *const Slot, Kind) callconv(.c) u32,
    map_put: *const fn (*anyopaque, *const anyopaque, *const Slot, Kind, *const Slot, Kind, *Slot) callconv(.c) u32,
    map_len: *const fn (*const anyopaque) callconv(.c) i64,
};

pub fn add(a: i64, b: i64) Bail!i64 {
    return std.math.add(i64, a, b) catch error.Bail;
}
pub fn sub(a: i64, b: i64) Bail!i64 {
    return std.math.sub(i64, a, b) catch error.Bail;
}
pub fn mul(a: i64, b: i64) Bail!i64 {
    return std.math.mul(i64, a, b) catch error.Bail;
}
pub fn div(a: i64, b: i64) Bail!i64 {
    if (b == 0 or (b == -1 and a == std.math.minInt(i64))) return error.Bail;
    return @divTrunc(a, b);
}
pub fn mod(a: i64, b: i64) Bail!i64 {
    if (b == 0) return error.Bail;
    return if (b == -1) 0 else @rem(a, b);
}
pub fn fdiv(a: f64, b: f64) Bail!f64 {
    if (b == 0) return error.Bail;
    return a / b;
}
pub fn float(x: i64) f64 {
    return @floatFromInt(x);
}

pub fn str(x: []const u8) Slot {
    return .{ .ptr = @constCast(x.ptr), .len = x.len };
}
pub fn text(x: Slot) []const u8 {
    return if (x.ptr) |p| p[0..x.len] else "";
}
pub fn int(x: i64) Slot {
    return .{ .int = x };
}
pub fn dec(x: f64) Slot {
    return .{ .float = x };
}
pub fn flag(x: bool) Slot {
    return .{ .int = @intFromBool(x) };
}
pub fn ref(x: *const anyopaque) Slot {
    return .{ .ptr = @ptrCast(@constCast(x)) };
}
pub fn map(x: Slot) *const anyopaque {
    return @ptrCast(x.ptr.?);
}

pub fn concat(h: *const Host, a: []const u8, b: []const u8) Bail![]const u8 {
    var out: Slot = .{};
    if (h.concat(h.ctx, &str(a), &str(b), &out) != 0) return error.Bail;
    return text(out);
}
pub fn upper(h: *const Host, a: []const u8) Bail![]const u8 {
    var out: Slot = .{};
    if (h.upper(h.ctx, &str(a), &out) != 0) return error.Bail;
    return text(out);
}
pub fn toStr(h: *const Host, a: i64) Bail![]const u8 {
    var out: Slot = .{};
    if (h.to_str(h.ctx, a, &out) != 0) return error.Bail;
    return text(out);
}
pub fn get(h: *const Host, m: *const anyopaque, key: Slot, k: Kind, v: Kind) Bail!Slot {
    var out: Slot = .{};
    if (h.map_get(h.ctx, m, &key, k, v, &out) != 0) return error.Bail;
    return out;
}
pub fn atOr(h: *const Host, m: *const anyopaque, key: Slot, k: Kind, v: Kind, other: Slot) Bail!Slot {
    var out: Slot = .{};
    return switch (h.map_get(h.ctx, m, &key, k, v, &out)) {
        0 => out,
        2 => other,
        else => error.Bail,
    };
}
pub fn has(h: *const Host, m: *const anyopaque, key: Slot, k: Kind) bool {
    return h.map_has(h.ctx, m, &key, k) != 0;
}
pub fn put(h: *const Host, m: *const anyopaque, key: Slot, k: Kind, x: Slot, v: Kind) Bail!*const anyopaque {
    var out: Slot = .{};
    if (h.map_put(h.ctx, m, &key, k, &x, v, &out) != 0) return error.Bail;
    return map(out);
}

// A safety check still ends the program and says why.
pub const panic = std.debug.FullPanic(say);

fn say(message: []const u8, _: ?usize) noreturn {
    const head = "panic in a translated word: ";
    _ = std.c.write(2, head, head.len);
    _ = std.c.write(2, message.ptr, message.len);
    _ = std.c.write(2, "\n", 1);
    std.c.abort();
}
