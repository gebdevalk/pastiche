//! Exact fractions, the language's `3/4`. A `Rat` is two 64-bit integers,
//! which fit in a `Value` as a slice does, so a fraction needs no allocation. A fraction is
//! always in lowest terms with a positive denominator, and it stays a fraction
//! when it is whole: `4/2` is `2/1`, not the int 2. Ints and fractions compare
//! by value (`2/1` equals `2`).
const std = @import("std");

pub const Rat = struct { num: i64, den: i64 };

/// A number as numerator over denominator, before it is reduced.
pub const Frac = struct { num: i128, den: i128 };

pub const Error = error{ DivideByZero, OutOfRange };

/// The greatest common divisor, never negative; gcd(0, 0) is 0.
pub fn gcd(a: i128, b: i128) i128 {
    var x = if (a < 0) -a else a;
    var y = if (b < 0) -b else b;
    // most fractions are small: dividing 64 bits costs a fraction of dividing 128
    if (x >= 0 and y >= 0 and x <= std.math.maxInt(u64) and y <= std.math.maxInt(u64)) {
        var u: u64 = @intCast(x);
        var v: u64 = @intCast(y);
        while (v != 0) {
            const t = u % v;
            u = v;
            v = t;
        }
        return u;
    }
    while (y != 0) {
        const t = @mod(x, y);
        x = y;
        y = t;
    }
    return x;
}

/// The fraction `n/d` in lowest terms. A result that does not fit (a
/// numerator or denominator beyond 64 bits) is `OutOfRange`.
pub fn make(n: i128, d: i128) Error!Rat {
    if (d == 0) return error.DivideByZero;
    var num = n;
    var den = d;
    if (den < 0) {
        num = -num;
        den = -den;
    }
    const g = gcd(num, den);
    if (g > 1) {
        if (std.math.cast(i64, num) != null and std.math.cast(i64, den) != null) {
            num = @divExact(@as(i64, @intCast(num)), @as(i64, @intCast(g)));
            den = @divExact(@as(i64, @intCast(den)), @as(i64, @intCast(g)));
        } else {
            num = @divExact(num, g);
            den = @divExact(den, g);
        }
    }
    return .{
        .num = std.math.cast(i64, num) orelse return error.OutOfRange,
        .den = std.math.cast(i64, den) orelse return error.OutOfRange,
    };
}

/// The least common multiple, never negative; 0 when either is 0.
pub fn lcm(a: i128, b: i128) Error!i64 {
    if (a == 0 or b == 0) return 0;
    const g = gcd(a, b);
    const m = @divExact(if (a < 0) -a else a, g) * (if (b < 0) -b else b);
    return std.math.cast(i64, m) orelse error.OutOfRange;
}

pub fn add(a: Frac, b: Frac) Error!Rat {
    return make(a.num * b.den + b.num * a.den, a.den * b.den);
}
pub fn sub(a: Frac, b: Frac) Error!Rat {
    return make(a.num * b.den - b.num * a.den, a.den * b.den);
}
pub fn mul(a: Frac, b: Frac) Error!Rat {
    return make(a.num * b.num, a.den * b.den);
}
pub fn div(a: Frac, b: Frac) Error!Rat {
    return make(a.num * b.den, a.den * b.num);
}
pub fn less(a: Frac, b: Frac) bool {
    return a.num * b.den < b.num * a.den;
}

/// Parse `n/d` (`3/4`, `-1/2`). Null when the text is not that.
pub fn parse(s: []const u8) ?struct { n: i64, d: i64 } {
    const i = std.mem.indexOfScalar(u8, s, '/') orelse return null;
    const n = std.fmt.parseInt(i64, s[0..i], 10) catch return null;
    const d = std.fmt.parseInt(i64, s[i + 1 ..], 10) catch return null;
    return .{ .n = n, .d = d };
}

/// a decimal: digits with one point among them, `-0.7`, `.25`
pub fn decimal(s: []const u8) ?f64 {
    const body = s[@intFromBool(s.len > 0 and s[0] == '-')..];
    const dot = std.mem.indexOfScalar(u8, body, '.') orelse return null;
    if (dot + 1 == body.len) return null;
    for (body, 0..) |c, i| if (i != dot and !std.ascii.isDigit(c)) return null;
    return std.fmt.parseFloat(f64, s) catch null;
}

/// The closest fraction to x with a denominator up to max_den and a numerator below 2^62, by
/// continued fractions: what exact time makes of a decimal. 0.9 is 9/10.
pub fn closest(x: f64, max_den: i64) Error!Rat {
    const limit: f64 = 0x1p62;
    if (!(@abs(x) <= limit)) return error.OutOfRange;
    var rest = @abs(x);
    var p0: i64 = 0;
    var q0: i64 = 1;
    var p1: i64 = 1;
    var q1: i64 = 0;
    while (true) {
        const whole = @floor(rest);
        if (whole > limit) break;
        const a: i64 = @intFromFloat(whole);
        const p2 = a *| p1 +| p0;
        const q2 = a *| q1 +| q0;
        if (q2 > max_den or p2 > 1 << 62) break;
        p0 = p1;
        q0 = q1;
        p1 = p2;
        q1 = q2;
        const part = rest - whole;
        if (part < 1e-12) break;
        rest = 1 / part;
    }
    const num: i64 = @intCast(p1);
    return .{ .num = if (x < 0) -num else num, .den = @intCast(q1) };
}

/// the denominator a decimal may take on in exact time
pub const decimal_den = 1_000_000;

test "rationals reduce and stay fractions" {
    try std.testing.expectEqual(Rat{ .num = 1, .den = 2 }, try make(2, 4));
    try std.testing.expectEqual(Rat{ .num = -1, .den = 2 }, try make(1, -2));
    try std.testing.expectEqual(Rat{ .num = 2, .den = 1 }, try make(4, 2));
    try std.testing.expectError(error.DivideByZero, make(1, 0));
}

test "gcd and lcm" {
    try std.testing.expectEqual(@as(i128, 6), gcd(12, 18));
    try std.testing.expectEqual(@as(i128, 6), gcd(-12, 18));
    try std.testing.expectEqual(@as(i128, 5), gcd(0, 5));
    try std.testing.expectEqual(@as(i64, 36), try lcm(12, 18));
    try std.testing.expectEqual(@as(i64, 0), try lcm(0, 4));
}
