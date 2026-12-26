//! A Zig vocabulary for the tests: one word for each kind of value that crosses.
const std = @import("std");
const util = @import("kit_util.zig");

pub fn add_u8(a: u8, b: u8) u16 {
    return @as(u16, a) + b;
}
pub fn halve(x: f64) f64 {
    return x / 2;
}
pub fn flip(x: bool) bool {
    return !x;
}
pub fn shout(a: std.mem.Allocator, text: []const u8) ![]const u8 {
    return std.ascii.allocUpperString(a, text);
}
pub fn count_bytes(text: []const u8) usize {
    return text.len;
}
/// `out` is changed where it is
pub fn add_scaled(out: []f32, in: []const f32, gain: f64) void {
    for (out, in) |*o, i| o.* += i * @as(f32, @floatCast(gain));
}
pub fn total(xs: []const i64) i64 {
    var n: i64 = 0;
    for (xs) |x| n += x;
    return n;
}
pub fn squares(a: std.mem.Allocator, n: u16) ![]const i32 {
    const out = try a.alloc(i32, n);
    for (out, 0..) |*x, i| x.* = @intCast(i * i);
    return out;
}
pub fn parse_num(text: []const u8) !i64 {
    return std.fmt.parseInt(i64, text, 10);
}
pub fn check_positive(n: i64) error{NotPositive}!void {
    if (n <= 0) return error.NotPositive;
}
pub fn half(n: i64) ?i64 {
    return if (@mod(n, 2) == 0) @divExact(n, 2) else null;
}
pub fn div_mod(a: i64, b: i64) struct { i64, i64 } {
    return .{ @divFloor(a, b), @mod(a, b) };
}
pub fn @"even?"(n: i64) bool {
    return @mod(n, 2) == 0;
}
pub fn twice(n: i64) i64 {
    return util.double(n);
}
pub fn biggest() u64 {
    return std.math.maxInt(u64);
}

fn helper() void {}
