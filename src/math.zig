//! The `math` vocabulary (`use: math`, or `math/sqrt`): std.math on the language's own numbers.
//! A result comes back exact where it can be from exact numbers (`9 sqrt`, `2 -3 pow`), and
//! otherwise as a decimal.
const std = @import("std");
const vm_mod = @import("vm.zig");
const Vm = vm_mod.Vm;
const Value = vm_mod.Value;
const Error = vm_mod.Error;
const rational = vm_mod.rational;
const math = std.math;

pub fn register(vm: *Vm) !void {
    const before = vm.current;
    defer vm.current = before;
    try vm.inVocab("math");
    inline for (.{
        .{ "cbrt", math.cbrt },    .{ "exp", expF },          .{ "ln", lnF },
        .{ "log10", log10F },      .{ "log2", log2F },        .{ "sin", sinF },
        .{ "cos", cosF },          .{ "tan", tanF },          .{ "asin", math.asin },
        .{ "acos", math.acos },    .{ "atan", math.atan },    .{ "sinh", math.sinh },
        .{ "cosh", math.cosh },    .{ "tanh", math.tanh },    .{ "gamma", gammaF },
    }) |entry| try vm.defIn(entry[0], unary(entry[1]));
    try vm.defIn("sqrt", sqrtP);
    try vm.defIn("pow", powP);
    try vm.defIn("atan2", atan2P);
    try vm.defIn("hypot", hypotP);
    try vm.defIn("log-base", logBaseP);
    try vm.defIn("ceiling", ceilingP);
    try vm.defIn("trunc", truncP);
    try vm.defIn("pi", constant(math.pi));
    try vm.defIn("tau", constant(math.tau));
    try vm.defIn("e", constant(math.e));
}

fn expF(x: f64) f64 {
    return @exp(x);
}
fn lnF(x: f64) f64 {
    return @log(x);
}
fn log10F(x: f64) f64 {
    return @log10(x);
}
fn log2F(x: f64) f64 {
    return @log2(x);
}
fn sinF(x: f64) f64 {
    return @sin(x);
}
fn cosF(x: f64) f64 {
    return @cos(x);
}
fn tanF(x: f64) f64 {
    return @tan(x);
}
fn gammaF(x: f64) f64 {
    return math.gamma(f64, x);
}

fn float(v: Value) Error!f64 {
    return vm_mod.number(v) orelse error.TypeMismatch;
}
fn pop(vm: *Vm) Error!f64 {
    return float(try vm.pop());
}

fn push(vm: *Vm, x: f64) Error!void {
    if (math.isNan(x)) return fail(vm, "not a real number");
    if (math.isInf(x)) return error.OutOfRange;
    return vm.push(.{ .float = x });
}

fn fail(vm: *Vm, why: []const u8) Error {
    vm.err_token = why;
    return error.Failed;
}

fn unary(comptime f: anytype) vm_mod.Prim {
    return struct {
        fn prim(vm: *Vm) Error!void {
            const x = try pop(vm);
            return push(vm, f(x));
        }
    }.prim;
}

fn constant(comptime x: f64) vm_mod.Prim {
    return struct {
        fn prim(vm: *Vm) Error!void {
            return push(vm, x);
        }
    }.prim;
}

fn exactRoot(x: u64) ?u64 {
    // sqrt gives a type half as wide, which its own square does not fit
    const r: u64 = math.sqrt(x);
    return if (r * r == x) r else null;
}

/// ( x -- root )  exact for a square: 9 is 3, 9/4 is 3/2
fn sqrtP(vm: *Vm) Error!void {
    const v = try vm.pop();
    switch (v) {
        .int => |i| if (i >= 0) if (exactRoot(@intCast(i))) |r| return vm.push(.{ .int = @intCast(r) }),
        .rat => |q| if (q.num >= 0) if (exactRoot(@intCast(q.num))) |n| if (exactRoot(@intCast(q.den))) |d|
            return vm.push(.{ .rat = .{ .num = @intCast(n), .den = @intCast(d) } }),
        else => {},
    }
    return push(vm, @sqrt(try float(v)));
}

/// ( x n -- x^n )  exact for a whole exponent
fn powP(vm: *Vm) Error!void {
    const n = try vm.pop();
    const x = try vm.pop();
    if (n == .int and x == .int and n.int >= 0) {
        return vm.push(.{ .int = math.powi(i64, x.int, n.int) catch return error.OutOfRange });
    }
    if (n == .int and (x == .rat or x == .int)) {
        var base: rational.Frac = if (x == .int) .{ .num = x.int, .den = 1 } else .{ .num = x.rat.num, .den = x.rat.den };
        if (n.int < 0) {
            const was = base; // assigned in place, the two would read each other
            base = .{ .num = was.den, .den = was.num };
        }
        var out: rational.Rat = .{ .num = 1, .den = 1 };
        var left = @abs(n.int);
        // 1 and -1 go round, and everything else leaves the range long before 64 steps
        if (@abs(base.num) == 1 and @abs(base.den) == 1) left %= 2;
        while (left > 0) : (left -= 1) {
            out = rational.mul(.{ .num = out.num, .den = out.den }, base) catch |e| return switch (e) {
                error.DivideByZero => error.DivideByZero,
                error.OutOfRange => error.OutOfRange,
            };
            if (out.num == 0) break;
        }
        return vm.push(.{ .rat = out });
    }
    return push(vm, math.pow(f64, try float(x), try float(n)));
}

fn atan2P(vm: *Vm) Error!void {
    const x = try pop(vm);
    const y = try pop(vm);
    return push(vm, math.atan2(y, x));
}
fn hypotP(vm: *Vm) Error!void {
    const b = try pop(vm);
    const a = try pop(vm);
    return push(vm, math.hypot(a, b));
}
fn logBaseP(vm: *Vm) Error!void {
    const base = try pop(vm);
    const x = try pop(vm);
    return push(vm, @log(x) / @log(base));
}

/// ( x -- n )  the whole number not below x
fn ceilingP(vm: *Vm) Error!void {
    const v = try vm.pop();
    return vm.push(.{ .int = switch (v) {
        .int => |i| i,
        .rat => |r| std.math.cast(i64, -@divFloor(-@as(i128, r.num), r.den)) orelse return error.OutOfRange,
        .float => |f| if (@abs(f) < 0x1p62) @intFromFloat(@ceil(f)) else return error.OutOfRange,
        else => return error.TypeMismatch,
    } });
}
/// ( x -- n )  x without its fraction
fn truncP(vm: *Vm) Error!void {
    const v = try vm.pop();
    return vm.push(.{ .int = switch (v) {
        .int => |i| i,
        .rat => |r| @divTrunc(@as(i64, r.num), r.den),
        .float => |f| if (@abs(f) < 0x1p62) @intFromFloat(@trunc(f)) else return error.OutOfRange,
        else => return error.TypeMismatch,
    } });
}
