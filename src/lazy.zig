//! Lazy sequences, as in Clojure: an item is worked out when it is first asked for, and kept.
//! So one may have no end. `'( ... ) lazy-seq` makes one of a quotation that leaves a
//! collection; `map`, `filter`, `take`, `skip`, `concat` and `zip` of one make another.
//!
//! A sequence is a chain of cells. A cell says how to work its item out, until that is done;
//! then it holds the item and the next cell, and lets go of what it was made from.
const std = @import("std");
const vm_mod = @import("vm.zig");
const prims = @import("prims.zig");
const sorted = @import("sorted.zig");
const arrays = @import("arrays.zig");
const records = @import("record.zig");
const Vm = vm_mod.Vm;
const Value = vm_mod.Value;
const Closure = vm_mod.Closure;
const Vec = vm_mod.Vec;
const Word = vm_mod.Word;
const Error = vm_mod.Error;

pub const Lazy = union(enum) {
    empty,
    item: struct { first: Value, next: *Lazy },
    /// being worked out: one that asks for itself has no answer
    running,

    // how to work it out
    call: *Closure,
    /// what `f` makes of the item before it
    after: struct { x: Value, f: *Closure },
    vec: struct { of: *const Vec, at: usize },
    array: struct { of: *const arrays.Array, at: usize },
    map: Over,
    filter: Over,
    take_while: Over,
    take: Count,
    skip: Count,
    concat: struct { *Lazy, *Lazy },
    zip: struct { *Lazy, *Lazy },

    const Over = struct { of: *Lazy, f: *Closure };
    const Count = struct { of: *Lazy, n: usize };
};

/// how many `.` and `>str` work out
const shown = 100;
/// How many may be worked out inside one another. Each takes some of the machine stack.
const most = 1000;
/// translated code of a task runs on a small stack of its own
const most_in_fiber = 8;
threadlocal var inside: u32 = 0;

pub fn make(vm: *Vm, l: Lazy) Error!*Lazy {
    const p = try vm.a.create(Lazy);
    put(p, l);
    return p;
}
fn value(vm: *Vm, l: Lazy) Error!Value {
    return .{ .lazy = try make(vm, l) };
}

/// Run `f` on `args`; it is to leave one value.
fn call(vm: *Vm, f: *Closure, args: []const Value) Error!Value {
    const base = vm.stack.items.len;
    // it cannot stop half way for other tasks: what asked for the item is waiting
    const task = vm.running;
    vm.running = null;
    defer vm.running = task;
    for (args) |x| try vm.push(x);
    try vm.apply(f);
    if (vm.stack.items.len != base + 1) {
        vm.err_token = "a quotation in a lazy sequence leaves one value";
        return error.Failed;
    }
    return vm.pop();
}
fn says(vm: *Vm, f: *Closure, x: Value) Error!bool {
    return switch (try call(vm, f, &.{x})) {
        .boolean => |b| b,
        else => error.TypeMismatch,
    };
}

/// Any collection with an order, as a lazy sequence.
pub fn of(vm: *Vm, v: Value) Error!*Lazy {
    return switch (v) {
        .lazy => |l| l,
        .vec => |x| make(vm, .{ .vec = .{ .of = x, .at = 0 } }),
        .list => |x| make(vm, .{ .vec = .{ .of = try sorted.vecOf(vm, x), .at = 0 } }),
        .array => |x| make(vm, .{ .array = .{ .of = x, .at = 0 } }),
        .sorted_set, .set => blk: {
            const es = (try sorted.pairs(vm, v)).?;
            const keys = try vm.a.alloc(Value, es.len);
            for (keys, es) |*k, e| k.* = e.key;
            const all = try vm.a.create(Vec);
            all.* = try Vec.fromSlice(vm.a, keys);
            break :blk make(vm, .{ .vec = .{ .of = all, .at = 0 } });
        },
        .nil => make(vm, .empty),
        else => error.TypeMismatch,
    };
}

/// Put `l` in the cell, and nothing else. A smaller state leaves part of a cell unused, and
/// what an ordinary copy puts there, or leaves, may be the address of another cell. The
/// collector would take it for one in use, and with that cell keep every one after it.
fn put(s: *Lazy, l: Lazy) void {
    @memset(std.mem.asBytes(s), 0);
    std.mem.doNotOptimizeAway(s);
    switch (l) {
        inline else => |x, tag| s.* = @unionInit(Lazy, @tagName(tag), x),
    }
}

threadlocal var forced: u32 = 0;

/// Forget what calls that are over have left on the machine stack. The collector takes an old
/// address there for one in use, and that of a cell keeps every cell after it.
noinline fn wipe() void {
    @setRuntimeSafety(false);
    var old: [256]usize = undefined;
    @memset(&old, 0);
    std.mem.doNotOptimizeAway(&old);
}
/// The word `f`, which makes a sequence, and nothing of it left on the machine stack: what is
/// called next lies where it did, and may be what goes through the whole sequence.
pub fn tidy(comptime f: fn (*Vm) Error!void) *const fn (*Vm) Error!void {
    return struct {
        fn g(vm: *Vm) Error!void {
            defer wipe();
            return @call(.never_inline, f, .{vm});
        }
    }.g;
}

/// Work out whether there is an item at `s`, and which. Afterwards `s` is `item` or `empty`.
pub fn force(vm: *Vm, s: *Lazy) Error!void {
    if (s.* == .item or s.* == .empty) return;
    if (s.* == .running) {
        vm.err_token = "a lazy sequence that needs itself";
        return error.Failed;
    }
    if (inside >= @as(u32, if (vm.fiber != null) most_in_fiber else most)) return error.TooDeep;
    inside += 1;
    defer inside -= 1;
    forced +%= 1;
    if (forced % 1024 == 0) wipe();
    try vm.maybeCollect();
    // these may go past very many, and keep no address of where they began
    if (s.* == .skip) return pass(vm, s);
    if (s.* == .filter) return sift(vm, s);
    // put back after an error
    const was = s.*;
    put(s, .running);
    errdefer put(s, was);
    const now: Lazy = switch (was) {
        .empty, .item, .running, .skip, .filter => unreachable,
        .call => |f| return calls(vm, s, f),
        .after => |x| done: {
            const y = try call(vm, x.f, &.{x.x});
            break :done .{ .item = .{ .first = y, .next = try make(vm, .{ .after = .{ .x = y, .f = x.f } }) } };
        },
        .vec => |x| if (x.at == x.of.len) .empty else .{ .item = .{
            .first = x.of.get(x.at),
            .next = try make(vm, .{ .vec = .{ .of = x.of, .at = x.at + 1 } }),
        } },
        .array => |x| if (x.at == x.of.len) .empty else .{ .item = .{
            .first = x.of.get(x.at),
            .next = try make(vm, .{ .array = .{ .of = x.of, .at = x.at + 1 } }),
        } },
        .map => |x| done: {
            const e = try at(vm, x.of) orelse break :done .empty;
            const y = try call(vm, x.f, &.{e.first});
            break :done .{ .item = .{ .first = y, .next = try make(vm, .{ .map = .{ .of = e.next, .f = x.f } }) } };
        },
        .take_while => |x| done: {
            const e = try at(vm, x.of) orelse break :done .empty;
            if (!try says(vm, x.f, e.first)) break :done .empty;
            break :done .{ .item = .{ .first = e.first, .next = try make(vm, .{ .take_while = .{ .of = e.next, .f = x.f } }) } };
        },
        .take => |x| done: {
            // what comes after the last one is not asked for
            if (x.n == 0) break :done .empty;
            const e = try at(vm, x.of) orelse break :done .empty;
            break :done .{ .item = .{ .first = e.first, .next = try make(vm, .{ .take = .{ .of = e.next, .n = x.n - 1 } }) } };
        },
        .concat => |x| done: {
            if (try at(vm, x[0])) |e| break :done .{ .item = .{ .first = e.first, .next = try make(vm, .{ .concat = .{ e.next, x[1] } }) } };
            try force(vm, x[1]);
            break :done x[1].*;
        },
        .zip => |x| done: {
            const a = try at(vm, x[0]) orelse break :done .empty;
            const b = try at(vm, x[1]) orelse break :done .empty;
            const pair = try vm.a.create(Vec);
            pair.* = try Vec.fromSlice(vm.a, &.{ a.first, b.first });
            break :done .{ .item = .{ .first = .{ .vec = pair }, .next = try make(vm, .{ .zip = .{ a.next, b.next } }) } };
        },
    };
    put(s, now);
}

/// Go past what a `skip` leaves out. How far it is stands in the cell.
noinline fn pass(vm: *Vm, s: *Lazy) Error!void {
    while (s.skip.n > 0) {
        const e = try at(vm, s.skip.of) orelse return put(s, .empty);
        s.skip = .{ .of = e.next, .n = s.skip.n - 1 };
    }
    try force(vm, s.skip.of);
    put(s, s.skip.of.*);
}
/// Go on to the next item a `filter` lets through.
noinline fn sift(vm: *Vm, s: *Lazy) Error!void {
    while (try at(vm, s.filter.of)) |e| {
        const f = s.filter.f;
        if (try says(vm, f, e.first)) {
            const next = try make(vm, .{ .filter = .{ .of = e.next, .f = f } });
            return put(s, .{ .item = .{ .first = e.first, .next = next } });
        }
        s.filter.of = e.next;
    }
    put(s, .empty);
}

/// A `lazy-seq` whose quotation leaves another `lazy-seq` that is not worked out, and so on:
/// gone through one after the other and not inside one another, so there may be many.
fn calls(vm: *Vm, s: *Lazy, f: *Closure) Error!void {
    const Open = struct { cell: *Lazy, f: *Closure };
    var open: std.ArrayList(Open) = .empty;
    defer open.deinit(vm.a);
    errdefer for (open.items) |o| {
        put(o.cell, .{ .call = o.f });
    };
    try open.append(vm.a, .{ .cell = s, .f = f });
    const end = while (true) {
        const next = try of(vm, try call(vm, open.getLast().f, &.{}));
        if (next.* != .call) break next;
        try open.append(vm.a, .{ .cell = next, .f = next.call });
        put(next, .running);
    };
    try force(vm, end);
    for (open.items) |o| put(o.cell, end.*);
}

const Item = @FieldType(Lazy, "item");

/// the item at `s` and the next cell, or null at the end
pub fn at(vm: *Vm, s: *Lazy) Error!?Item {
    try force(vm, s);
    return if (s.* == .item) s.item else null;
}

/// the cell after `n` items, or the end if there are fewer
fn walk(vm: *Vm, s: *Lazy, n: usize) Error!*Lazy {
    var c = s;
    for (0..n) |_| c = (try at(vm, c) orelse return c).next;
    return c;
}
pub fn get(vm: *Vm, s: *Lazy, i: i64) Error!Value {
    // from the end it has to be known where that is
    const n = if (i < 0) i + @as(i64, @intCast(try len(vm, s))) else i;
    if (n < 0) return error.OutOfRange;
    return (try at(vm, try walk(vm, s, @intCast(n))) orelse return error.OutOfRange).first;
}
pub fn len(vm: *Vm, s: *Lazy) Error!usize {
    var n: usize = 0;
    var c = s;
    while (try at(vm, c)) |e| : (c = e.next) n += 1;
    return n;
}
pub fn vecOf(vm: *Vm, s: *Lazy) Error!*const Vec {
    var all: std.ArrayList(Value) = .empty;
    defer all.deinit(vm.a);
    var c = s;
    while (try at(vm, c)) |e| : (c = e.next) try all.append(vm.a, e.first);
    const out = try vm.a.create(Vec);
    out.* = try Vec.fromSlice(vm.a, all.items);
    return out;
}
/// where `x` is, looking no further
pub fn find(vm: *Vm, s: *Lazy, x: Value) Error!?usize {
    var n: usize = 0;
    var c = s;
    while (try at(vm, c)) |e| : (c = e.next) {
        if (try same(vm, e.first, x)) return n;
        n += 1;
    }
    return null;
}
fn add(vm: *Vm, s: *Lazy, x: Value) Error!Value {
    return value(vm, .{ .item = .{ .first = x, .next = s } });
}
fn skip(vm: *Vm, s: *Lazy, n: usize) Error!Value {
    // past what is known already, so that nothing of it is kept
    var c = s;
    var left = n;
    while (left > 0 and c.* == .item) : (left -= 1) c = c.item.next;
    if (left == 0 or c.* == .empty) return .{ .lazy = c };
    // one more after others is one longer, and not one inside another
    if (c.* == .skip) return value(vm, .{ .skip = .{ .of = c.skip.of, .n = c.skip.n +| left } });
    return value(vm, .{ .skip = .{ .of = c, .n = left } });
}
/// what `add`, `skip` and `concat` do when they are given a sequence
fn addTo(vm: *Vm) Error!void {
    const x = try vm.pop();
    try vm.push(try add(vm, (try vm.pop()).lazy, x));
}
fn skipOf(vm: *Vm) Error!void {
    const n = try vm.popInt();
    try vm.push(try skip(vm, (try vm.pop()).lazy, @intCast(@max(0, n))));
}
fn join(vm: *Vm) Error!void {
    const b = try vm.pop();
    const a = try vm.pop();
    try vm.push(try value(vm, .{ .concat = .{ try of(vm, a), try of(vm, b) } }));
}
pub const adds = tidy(addTo);
const skipped = tidy(skipOf);
pub fn skips(vm: *Vm) Error!void {
    // going on by one, in a loop, makes nothing
    const items = vm.stack.items;
    if (items[items.len - 1] == .int and items[items.len - 1].int == 1) {
        const s = items[items.len - 2].lazy;
        if (s.* == .item) {
            items[items.len - 2] = .{ .lazy = s.item.next };
            _ = try vm.pop();
            return;
        }
    }
    return skipped(vm);
}
pub const concats = tidy(join);
/// Is there a sequence `down` below the top of the stack?
pub fn below(vm: *const Vm, down: usize) bool {
    const items = vm.stack.items;
    return down < items.len and items[items.len - 1 - down] == .lazy;
}

/// Work out what is about to be written.
pub fn show(vm: *Vm, v: Value) Error!void {
    try deeply(vm, v, shown + 1);
}
/// Work out all the lazy sequences in `v`, but at most `n` items of each.
fn deeply(vm: *Vm, v: Value, n: usize) Error!void {
    switch (v) {
        .lazy, .vec, .list, .map, .sorted_map, .record => {},
        else => return,
    }
    if (!vm_mod.descend()) return error.TooDeep;
    defer vm_mod.ascend();
    switch (v) {
        .lazy => |s| {
            var c = s;
            for (0..n) |_| {
                const e = try at(vm, c) orelse break;
                try deeply(vm, e.first, n);
                c = e.next;
            }
        },
        inline .vec, .list => |x| for (0..x.len) |i| try deeply(vm, x.get(i), n),
        .map, .sorted_map => for ((try sorted.pairs(vm, v)).?) |e| try deeply(vm, e.value, n),
        .record => |r| for (r.values) |x| try deeply(vm, x, n),
        else => unreachable,
    }
}

/// What is worked out, up to `shown`, and `...` if there may be more.
pub fn write(w: *std.Io.Writer, s: *const Lazy, depth: u8) std.Io.Writer.Error!void {
    try w.writeByte('(');
    var c = s;
    var n: usize = 0;
    while (c.* == .item and n < shown) : (n += 1) {
        if (n > 0) try w.writeByte(' ');
        try vm_mod.writeValueDepth(w, c.item.first, true, depth + 1);
        c = c.item.next;
    }
    if (c.* != .empty) try w.writeAll(if (n > 0) " ..." else "...");
    try w.writeByte(')');
}

/// set where a comparison came to an item not worked out, and so may be wrong
pub threadlocal var unknown = false;

/// `s` and another collection, as far as they are worked out
pub fn equal(s: *const Lazy, v: Value) bool {
    var c = s;
    switch (v) {
        .lazy => |l| {
            var d: *const Lazy = l;
            while (c != d) {
                if (c.* != .item or d.* != .item) break;
                if (!vm_mod.valuesEqual(c.item.first, d.item.first)) return false;
                c = c.item.next;
                d = d.item.next;
            } else return true;
            if (c.* == .empty and d.* == .empty) return true;
            if ((c.* == .item or c.* == .empty) and (d.* == .item or d.* == .empty)) return false;
        },
        inline .vec, .list => |x| {
            for (0..x.len) |i| {
                if (c.* != .item) break;
                if (!vm_mod.valuesEqual(c.item.first, x.get(i))) return false;
                c = c.item.next;
            } else if (c.* == .empty) return true else if (c.* == .item) return false;
            if (c.* == .empty) return false;
        },
        else => return false,
    }
    unknown = true;
    return false;
}

/// `a` and `b` equal, with what that takes worked out
pub fn same(vm: *Vm, a: Value, b: Value) Error!bool {
    unknown = false;
    const answer = vm_mod.valuesEqual(a, b);
    if (!unknown) return answer;
    // one of two that differ early on may have no end
    if (a == .lazy or b == .lazy) {
        if (!vm_mod.descend()) return error.TooDeep;
        defer vm_mod.ascend();
        var c = try of(vm, a);
        var d = try of(vm, b);
        while (c != d) {
            const x = try at(vm, c) orelse return try at(vm, d) == null;
            const y = try at(vm, d) orelse return false;
            if (!try same(vm, x.first, y.first)) return false;
            c = x.next;
            d = y.next;
        }
        return true;
    }
    try deeply(vm, a, std.math.maxInt(usize));
    try deeply(vm, b, std.math.maxInt(usize));
    return vm_mod.valuesEqual(a, b);
}

/// ( '( -- coll ) -- seq ) or ( coll -- seq )
fn lazySeq(vm: *Vm) Error!void {
    const v = try vm.pop();
    if (v == .quot) return vm.push(try value(vm, .{ .call = v.quot }));
    try vm.push(.{ .lazy = try of(vm, v) });
}
/// ( coll -- ? )
fn isEmpty(vm: *Vm) Error!void {
    if (vm.stack.getLastOrNull()) |top| if (top == .lazy) {
        const none = try at(vm, top.lazy) == null;
        _ = try vm.pop();
        return vm.push(.{ .boolean = none });
    };
    try prims.length(vm);
    try vm.push(.{ .boolean = try vm.popInt() == 0 });
}

fn over(comptime tag: std.meta.Tag(Lazy)) *const fn (*Vm) Error!void {
    return tidy(struct {
        fn f(vm: *Vm) Error!void {
            const q = try vm.popQuot();
            const s = try of(vm, try vm.pop());
            try vm.push(try value(vm, @unionInit(Lazy, @tagName(tag), .{ .of = s, .f = q })));
        }
    }.f);
}
fn lazyTake(vm: *Vm) Error!void {
    const n = try vm.popInt();
    const s = try of(vm, try vm.pop());
    try vm.push(try value(vm, .{ .take = .{ .of = s, .n = @intCast(@max(0, n)) } }));
}
fn lazyIterate(vm: *Vm) Error!void {
    const f = try vm.popQuot();
    const x = try vm.pop();
    try vm.push(try add(vm, try make(vm, .{ .after = .{ .x = x, .f = f } }), x));
}
fn lazyZip(vm: *Vm) Error!void {
    const b = try of(vm, try vm.pop());
    const a = try of(vm, try vm.pop());
    try vm.push(try value(vm, .{ .zip = .{ a, b } }));
}

pub const Entry = struct { []const u8, *const fn (*Vm) Error!void };

pub const words = [_]Entry{
    .{ "lazy-seq", tidy(lazySeq) },
    .{ "empty?", isEmpty },
};
/// what the library's words do for a lazy sequence; private
pub const own = [_]Entry{
    .{ "lazy-map", over(.map) },
    .{ "lazy-filter", over(.filter) },
    .{ "lazy-take-while", over(.take_while) },
    .{ "lazy-take", tidy(lazyTake) },
    .{ "lazy-zip", tidy(lazyZip) },
    .{ "lazy-iterate", tidy(lazyIterate) },
};

/// The word that does the work of a library word when it is given a lazy sequence. The
/// library's is written for vectors, and compiled for them (jit.zig), so it is not to ask.
pub const Instead = struct { code: *const vm_mod.Code, at: []const usize, to: *Word };

const instead = [_]struct { []const u8, []const usize, []const u8 }{
    // the word, how far down the sequence may be, and the other word
    .{ "map", &.{1}, "lazy-map" },
    .{ "filter", &.{1}, "lazy-filter" },
    .{ "take-while", &.{1}, "lazy-take-while" },
    .{ "take", &.{1}, "lazy-take" },
    .{ "zip", &.{ 0, 1 }, "lazy-zip" },
    .{ "each", &.{1}, "lazy-each" },
    .{ "fold", &.{2}, "lazy-fold" },
    .{ "find-index", &.{1}, "lazy-find-index" },
    .{ "reverse", &.{0}, "lazy-reverse" },
};
/// Say which words these are, once the library has been read.
pub fn mark(vm: *Vm) Error!void {
    for (instead) |x| {
        const w = vm.kernel.words.get(x[0]).?;
        const p = try vm.a.create(Instead);
        p.* = .{ .code = w.impl.code, .at = x[1], .to = vm.kernel.words.get(x[2]).? };
        w.lazy = p;
    }
}
/// The word to run in place of `w`, whose definition is `code`, on what is on the stack.
pub fn other(vm: *const Vm, x: *const Instead, code: *const vm_mod.Code) ?*Word {
    // one defined anew does what it says
    if (x.code != code) return null;
    for (x.at) |down| if (below(vm, down)) return x.to;
    return null;
}
