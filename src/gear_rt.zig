//! What a translated word's Zig code stands on (gear.zig): checked arithmetic, and the
//! way back into Pastiche for every value and word the code has no Zig for.
const std = @import("std");
const abi = @import("abi");
pub const rational = @import("rational.zig");
pub const Rat = rational.Rat;
/// a map that never leaves its word: a table of the word's own
pub const Dict = std.AutoHashMapUnmanaged(i64, i64);
pub const gpa = std.heap.c_allocator;

pub const Slot = abi.Slot;
/// Why the code stops. `Host`: the interpreter said what, and holds it.
pub const Fail = error{ Host, Range, Zero, Type };

/// A Pastiche value, carried around unread. gear.zig checks the size.
pub const Val = extern struct { w: [3]u64 };

pub const Kind = enum(u8) { int, float, boolean, str, map, rat };

pub const Host = extern struct {
    ctx: *anyopaque,
    /// what stopped the code, as `code` numbers it; a translated function that fails
    /// leaves it here and returns, and whoever called it looks
    failed: u32 = 0,
    /// the values written in the words; their addresses differ from run to run
    consts: [*]const Val,
    box: *const fn (*anyopaque, Kind, *const Slot, *Val) callconv(.c) u32,
    unbox: *const fn (*anyopaque, *const Val, Kind, *Slot) callconv(.c) u32,
    /// run word `n` on these values; `marked` puts a `mark` under them
    call: *const fn (*anyopaque, u32, u32, [*]const Val, u32, [*]Val, u32, bool) callconv(.c) u32,
    /// 1 an error value, 2 `ok`, 0 anything else
    outcome: *const fn (*const Val) callconv(.c) u32,
    /// how far on the arm for this union starts, and what the arm is handed
    match: *const fn (*anyopaque, u32, *const Val, *Val, *u32) callconv(.c) u32,
    /// where the bytes of a buffer are, and how many items: in `ptr` and `len`
    buffer: *const fn (*anyopaque, *const Val, *Slot) callconv(.c) u32,
    /// a struct of the type of constant `n`, with these fields
    record: *const fn (*anyopaque, u32, [*]const Val, u32, *Val) callconv(.c) u32,
    /// field `n` of a struct
    /// which must be of the type of constant `of`
    field: *const fn (*anyopaque, *const Val, u32, u32, *Val) callconv(.c) u32,
    concat: *const fn (*anyopaque, *const Slot, *const Slot, *Slot) callconv(.c) u32,
    upper: *const fn (*anyopaque, *const Slot, *Slot) callconv(.c) u32,
    to_str: *const fn (*anyopaque, i64, *Slot) callconv(.c) u32,
    /// 2 is a key that is not there
    map_get: *const fn (*anyopaque, *const anyopaque, *const Slot, Kind, Kind, *Slot) callconv(.c) u32,
    map_has: *const fn (*anyopaque, *const anyopaque, *const Slot, Kind) callconv(.c) u32,
    map_put: *const fn (*anyopaque, *const anyopaque, *const Slot, Kind, *const Slot, Kind, *Slot) callconv(.c) u32,
    map_len: *const fn (*const anyopaque) callconv(.c) i64,
    /// run by a task, on a stack that can be left: loops look at the clock
    task: bool,
    /// passes to go before the next look
    ticks: i32 = 256,
    look: *const fn (*anyopaque) callconv(.c) void,
};

/// Once round a loop in a task: see now and then whether it has had its share.
pub inline fn poll(h: *Host) void {
    h.ticks -= 1;
    if (h.ticks < 0) {
        @branchHint(.unlikely);
        h.ticks = 256;
        h.look(h.ctx);
    }
}

pub fn add(a: i64, b: i64) Fail!i64 {
    return std.math.add(i64, a, b) catch error.Range;
}
pub fn sub(a: i64, b: i64) Fail!i64 {
    return std.math.sub(i64, a, b) catch error.Range;
}
pub fn mul(a: i64, b: i64) Fail!i64 {
    return std.math.mul(i64, a, b) catch error.Range;
}
pub fn div(a: i64, b: i64) Fail!i64 {
    if (b == 0) return error.Zero;
    if (b == -1 and a == std.math.minInt(i64)) return error.Range;
    return @divTrunc(a, b);
}
pub fn mod(a: i64, b: i64) Fail!i64 {
    if (b == 0) return error.Zero;
    return if (b == -1) 0 else @rem(a, b);
}
pub fn fdiv(a: f64, b: f64) Fail!f64 {
    if (b == 0) return error.Zero;
    return a / b;
}
pub fn float(x: i64) f64 {
    return @floatFromInt(x);
}
/// A whole number against a decimal, exactly, as vm.orderIntFloat: turning it into a
/// decimal would round a large one. Null for a decimal that is not a number.
fn order(i: i64, f: f64) ?std.math.Order {
    if (std.math.isNan(f)) return null;
    if (f >= 0x1p63) return .lt;
    if (f < -0x1p63) return .gt;
    const below = @floor(f);
    const n: i64 = @intFromFloat(below);
    if (i != n) return std.math.order(i, n);
    return if (f > below) .lt else .eq;
}
pub fn same(i: i64, f: f64) bool {
    return order(i, f) == .eq;
}
pub fn less(i: i64, f: f64) bool {
    return order(i, f) == .lt;
}
pub fn more(i: i64, f: f64) bool {
    return order(i, f) == .gt;
}

fn exact(e: rational.Error) Fail {
    return switch (e) {
        error.DivideByZero => error.Zero,
        error.OutOfRange => error.Range,
    };
}
// inline, as the code is compiled twice: what both copies call is not taken into either
pub inline fn ratio(n: i64, d: i64) Fail!Rat {
    return rational.make(n, d) catch |e| exact(e);
}
pub fn whole(n: i64) rational.Frac {
    return .{ .num = n, .den = 1 };
}
pub fn frac(x: Rat) rational.Frac {
    return .{ .num = x.num, .den = x.den };
}
pub inline fn radd(a: rational.Frac, b: rational.Frac) Fail!Rat {
    return rational.add(a, b) catch |e| exact(e);
}
pub inline fn rsub(a: rational.Frac, b: rational.Frac) Fail!Rat {
    return rational.sub(a, b) catch |e| exact(e);
}
pub inline fn rmul(a: rational.Frac, b: rational.Frac) Fail!Rat {
    return rational.mul(a, b) catch |e| exact(e);
}
pub inline fn rdiv(a: rational.Frac, b: rational.Frac) Fail!Rat {
    return rational.div(a, b) catch |e| exact(e);
}
pub fn requal(a: rational.Frac, b: rational.Frac) bool {
    return a.num * b.den == b.num * a.den;
}
pub fn part(x: Rat) Slot {
    return .{ .int = x.num, .len = @bitCast(@as(isize, x.den)) };
}
pub fn unpart(x: Slot) Rat {
    return .{ .num = x.int, .den = @as(isize, @bitCast(x.len)) };
}

/// a buffer: the value itself, and its items in place
pub fn Buf(comptime T: type) type {
    return struct { val: Val, items: []align(1) T };
}
pub fn buf(h: *const Host, comptime T: type, x: Val) Fail!Buf(T) {
    var out: Slot = .{};
    try ok(h.buffer(h.ctx, &x, &out));
    const items: [*]align(1) T = @ptrCast(out.ptr orelse return .{ .val = x, .items = &.{} });
    return .{ .val = x, .items = items[0..out.len] };
}
pub fn index(i: i64, len: usize) Fail!usize {
    if (i < 0 or i >= len) return error.Range;
    return @intCast(i);
}
pub fn fit(comptime T: type, x: i64) Fail!T {
    return std.math.cast(T, x) orelse error.Range;
}
pub fn record(h: *const Host, n: u32, fields: []const Val) Fail!Val {
    var out: Val = undefined;
    try ok(h.record(h.ctx, n, fields.ptr, @intCast(fields.len), &out));
    return out;
}

pub fn field(h: *const Host, x: Val, n: u32, of: u32) Fail!Val {
    var out: Val = undefined;
    try ok(h.field(h.ctx, &x, n, of, &out));
    return out;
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

fn ok(status: u32) Fail!void {
    if (status != 0) return error.Host;
}

pub fn box(h: *const Host, k: Kind, x: Slot) Fail!Val {
    var out: Val = undefined;
    try ok(h.box(h.ctx, k, &x, &out));
    return out;
}
pub fn unbox(h: *const Host, x: Val, k: Kind) Fail!Slot {
    var out: Slot = .{};
    try ok(h.unbox(h.ctx, &x, k, &out));
    return out;
}
pub fn call(h: *const Host, word: u32, depth: u32, args: []const Val, out: []Val, marked: bool) Fail!void {
    try ok(h.call(h.ctx, word, depth, args.ptr, @intCast(args.len), out.ptr, @intCast(out.len), marked));
}
/// `try` on what is an error or `ok`
pub fn isError(h: *const Host, x: Val) bool {
    return h.outcome(&x) == 1;
}
/// `try` on a value of which nothing is known: true if it is an error to leave with
pub fn failed(h: *const Host, x: Val) Fail!bool {
    return switch (h.outcome(&x)) {
        1 => true,
        // `ok` would be dropped here, and the code has no way to
        2 => error.Type,
        else => false,
    };
}
pub fn match(h: *const Host, n: u32, x: Val, out: *Val, count: *u32) Fail!u32 {
    const at = h.match(h.ctx, n, &x, out, count);
    if (at == std.math.maxInt(u32)) return error.Host;
    return at;
}

pub fn concat(h: *const Host, a: []const u8, b: []const u8) Fail![]const u8 {
    var out: Slot = .{};
    try ok(h.concat(h.ctx, &str(a), &str(b), &out));
    return text(out);
}
pub fn upper(h: *const Host, a: []const u8) Fail![]const u8 {
    var out: Slot = .{};
    try ok(h.upper(h.ctx, &str(a), &out));
    return text(out);
}
pub fn toStr(h: *const Host, a: i64) Fail![]const u8 {
    var out: Slot = .{};
    try ok(h.to_str(h.ctx, a, &out));
    return text(out);
}
pub fn get(h: *const Host, m: *const anyopaque, key: Slot, k: Kind, v: Kind) Fail!Slot {
    var out: Slot = .{};
    try ok(h.map_get(h.ctx, m, &key, k, v, &out));
    return out;
}
pub fn atOr(h: *const Host, m: *const anyopaque, key: Slot, k: Kind, v: Kind, other: Slot) Fail!Slot {
    var out: Slot = .{};
    return switch (h.map_get(h.ctx, m, &key, k, v, &out)) {
        0 => out,
        2 => other,
        else => error.Host,
    };
}
pub fn has(h: *const Host, m: *const anyopaque, key: Slot, k: Kind) bool {
    return h.map_has(h.ctx, m, &key, k) != 0;
}
pub fn put(h: *const Host, m: *const anyopaque, key: Slot, k: Kind, x: Slot, v: Kind) Fail!*const anyopaque {
    var out: Slot = .{};
    try ok(h.map_put(h.ctx, m, &key, k, &x, v, &out));
    return map(out);
}

/// what the exported function answers for a failure
pub fn code(e: Fail) u32 {
    return switch (e) {
        error.Host => 1,
        error.Range => 2,
        error.Zero => 3,
        error.Type => 4,
    };
}

/// leave a translated function with nothing
pub noinline fn stop(h: *Host, comptime T: type, e: Fail) T {
    @branchHint(.cold);
    if (h.failed == 0) h.failed = code(e);
    return undefined;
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
