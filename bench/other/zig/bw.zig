// The inputs are read through a volatile pointer, so nothing is worked out at compile time.
const std = @import("std");
extern fn printf(format: [*:0]const u8, ...) c_int;
fn hidden(x: i64) i64 {
    var v = x;
    const p: *volatile i64 = &v;
    return p.*;
}
fn fib(n: i64) i64 {
    return if (n < 2) n else fib(n - 1) + fib(n - 2);
}
fn gcd(a0: i64, b0: i64) i64 {
    var a = a0;
    var b = b0;
    while (b != 0) {
        const t = @rem(a, b);
        a = b;
        b = t;
    }
    return a;
}
fn mandel(cr: f64, ci: f64, max: i64) i64 {
    var x: f64 = 0;
    var y: f64 = 0;
    var n: i64 = 0;
    while (n < max and x * x + y * y < 4) : (n += 1) {
        const t = x * x - y * y + cr;
        y = 2 * x * y + ci;
        x = t;
    }
    return n;
}
const P = struct { x: i64, y: i64 };

pub fn main(init: std.process.Init.Minimal) !void {
    var args = std.process.Args.Iterator.init(init.args);
    _ = args.next();
    const k = args.next().?;
    const a = std.heap.c_allocator;
    const is = struct {
        fn f(x: []const u8, y: []const u8) bool {
            return std.mem.eql(u8, x, y);
        }
    }.f;
    var fastest: i128 = std.math.maxInt(i64);
    var spent: i128 = 0;
    var runs: usize = 0;
    while (runs < 20 and (runs < 3 or spent < 25_000_000_000)) : (runs += 1) {
    const t0 = now();
    if (is(k, "fib")) {
        _ = printf("%lld\n", fib(hidden(32)));
    } else if (is(k, "collatz")) {
        var best: i64 = 0;
        var i: i64 = 1;
        const lim = hidden(1000000);
        while (i < lim) : (i += 1) {
            var n = i;
            var c: i64 = 0;
            while (n != 1) : (c += 1) n = if (@rem(n, 2) == 0) @divTrunc(n, 2) else n * 3 + 1;
            best = @max(best, c);
        }
        _ = printf("%lld\n", best);
    } else if (is(k, "mandel")) {
        const s = hidden(300);
        const fs: f64 = @floatFromInt(s);
        var t: i64 = 0;
        var j: i64 = 0;
        while (j < s) : (j += 1) {
            var i: i64 = 0;
            while (i < s) : (i += 1) t += mandel(@as(f64, @floatFromInt(i)) * 2.5 / fs - 2.0, @as(f64, @floatFromInt(j)) * 2.5 / fs - 1.25, 100);
        }
        _ = printf("%lld\n", t);
    } else if (is(k, "loop")) {
        var q: i64 = 0;
        var i: i64 = 0;
        const n = hidden(10000000);
        while (i < n) : (i += 1) q = @rem((q + 3) * 7, 1000003);
        _ = printf("%lld\n", q);
    } else if (is(k, "float")) {
        var x: f64 = 0;
        var i: i64 = 0;
        const n = hidden(3000000);
        while (i < n) : (i += 1) x = (x + 1.5) * 0.999;
        _ = printf("%.13f\n", x);
    } else if (is(k, "chain")) {
        var t: f64 = 0;
        const n = hidden(100000);
        for (0..100) |_| {
            var s: f64 = 0;
            var x: i64 = 0;
            while (x < n) : (x += 1) {
                const y = @as(f64, @floatFromInt(x)) * 0.5;
                s += y * y;
            }
            t += s;
        }
        _ = printf("%.1f\n", t);
    } else if (is(k, "array")) {
        var r: i64 = 0;
        for (0..11) |_| {
            const n = hidden(100000);
            r = 0;
            var x: i64 = 0;
            while (x < n) : (x += 1) {
                if (@rem(x * 2, 3) == 0) r += x * 2;
            }
        }
        _ = printf("%lld\n", r);
    } else if (is(k, "sieve")) {
        const n: usize = @intCast(hidden(5000000));
        const b = try a.alloc(u8, n);
        @memset(b, 0);
        var c: i64 = 0;
        var i: usize = 2;
        while (i < n) : (i += 1) if (b[i] == 0) {
            c += 1;
            var j = i * i;
            while (j < n) : (j += i) b[j] = 1;
        };
        _ = printf("%lld\n", c);
    } else if (is(k, "struct")) {
        var s: i64 = 0;
        var i: i64 = 0;
        const n = hidden(2000000);
        while (i < n) : (i += 1) {
            const p: P = .{ .x = i, .y = 2 };
            s += p.x + p.y;
        }
        _ = printf("%lld\n", s);
    } else if (is(k, "ratio")) {
        var num: i64 = 0;
        var den: i64 = 1;
        var i: i64 = 1;
        const lim = hidden(1000000);
        while (i < lim) : (i += 1) {
            const q = @rem(i, 10) + 1;
            const nn = num * q + den;
            const nd = den * q;
            const g = gcd(nn, nd);
            num = @divExact(nn, g);
            den = @divExact(nd, g);
        }
        _ = printf("%lld/%lld\n", num, den);
    } else if (is(k, "map")) {
        var m = std.AutoHashMap(i64, i64).init(a);
        var i: i64 = 0;
        const n = hidden(500000);
        while (i < n) : (i += 1) try m.put(@rem(i, 1000), i);
        var s: i64 = 0;
        i = 0;
        while (i < n) : (i += 1) s += m.get(@rem(i, 1000)).?;
        _ = printf("%lld\n", s);
    } else if (is(k, "text")) {
        var s: usize = 0;
        var i: i64 = 0;
        const n = hidden(500000);
        while (i < n) : (i += 1) {
            const t = try std.fmt.allocPrint(a, "item {d} x", .{i});
            defer a.free(t);
            s += t.len;
        }
        _ = printf("%zu\n", s);
    }
    const d = now() - t0;
    fastest = @min(fastest, d);
    spent += d;
    }
    _ = printf("BEST %.4f\n", @as(f64, @floatFromInt(fastest)) / 1e6);
}

fn now() i128 {
    var ts: std.c.timespec = undefined;
    _ = std.c.clock_gettime(.MONOTONIC, &ts);
    return @as(i128, ts.sec) * 1_000_000_000 + ts.nsec;
}
