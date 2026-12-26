//! Machine code for words that compute with whole numbers, decimals, ratios, flags and
//! strings, on x86-64 Linux. A struct that is built, read and dropped is kept in locals and never made.
//!
//! A word is compiled when everything it does is arithmetic, comparison, shuffling,
//! locals, `if`, `cond`, `while`, `for`, and calls of words that are the same. Such a
//! word has no effect but what it leaves, so native code never has to report anything:
//! when something is out of the ordinary (a number too large, a division by zero,
//! recursion too deep) it gives up, and the interpreter runs the word again from the
//! start, to the same result or the same error. Nothing the type checker says is relied
//! on: the arguments' tags are looked at on the way in, and every slot's kind is worked
//! out here.
//!
//! A loop outside any definition is compiled too, and boxes of numbers or flags that
//! names hold. A box is not written to while the code runs: it works on a copy, put back
//! when the whole run has succeeded, so that giving up still changes nothing.
//!
//! Registers: rbx is where the word's arguments start, on a stack of 64-bit slots of
//! our own; r12 the end of that stack; r13 how many calls deeper it may go; r14 the
//! machine stack to unwind to when giving up. A word's locals are on the machine stack.
//! It leaves its results from rbx on.
const std = @import("std");
const builtin = @import("builtin");
const vm_mod = @import("vm.zig");
const types = @import("types.zig");
const coverage = @import("coverage.zig");

const records = vm_mod.records;
const arrays = @import("arrays.zig");
const gear = @import("gear.zig");
const regs = @import("regs.zig");
const prims = @import("prims.zig");
const strings = @import("strings.zig");
const fibers = @import("fibers.zig");
const rational = @import("rational.zig");
const Vm = vm_mod.Vm;
const Word = vm_mod.Word;
const Value = vm_mod.Value;
const Code = vm_mod.Code;

pub const supported = builtin.cpu.arch == .x86_64 and builtin.os.tag == .linux;

/// how many operand slots, and locals, one word may use
const max_slots = 60;
const max_locals = 16;
/// names a loop outside a definition may use: it is never called again, so more
const max_names = 32;
/// values such a loop may find on the stack
const max_taken = 4;
/// calls deep before the interpreter takes over, which allows more
const max_depth = 20_000;
const stack_len = 64 * 1024;
const max_units = 64;
/// room for the machine stack of native code, which sets how deep it may call
const stack_bytes = 3 << 20;
/// locals the compiler makes for itself in one body, to walk vectors with
const max_hidden = 48;
/// refs from here up are things known while compiling, below it cells of boxes
const first_object = 128;

/// What a slot holds: a whole number, a flag, a decimal, a ratio or the address of a
/// string's `Head`. A ratio is its
/// numerator in the low 32 bits and its denominator in the high ones; one with a larger
/// part is left to the interpreter.
const Ty = enum(u3) { num, flag, float, ratio, str };
/// The kinds of some slots, so many bits to each.
const Kinds = u192;
const kind_bits = 3;

/// Where a string is and how long, in a block the collector knows: a slot has room for
/// one address only. Given out from blocks of many.
pub const Head = extern struct { ptr: [*]const u8, len: usize };

fn headOf(vm: *Vm, s: []const u8) std.mem.Allocator.Error!i64 {
    if (vm.heads.len == 0) {
        vm.heads = try vm.a.alloc(Head, 32);
        @memset(std.mem.sliceAsBytes(vm.heads), 0);
    }
    const h = &vm.heads[0];
    vm.heads = vm.heads[1..];
    h.* = .{ .ptr = s.ptr, .len = s.len };
    return @bitCast(@intFromPtr(h));
}
fn textOf(x: i64) []const u8 {
    const h: *const Head = @ptrFromInt(@as(usize, @bitCast(x)));
    return h.ptr[0..h.len];
}

fn tyAt(k: Kinds, i: usize) Ty {
    return @enumFromInt(@as(u3, @truncate(k >> @intCast(kind_bits * i))));
}
fn with(k: Kinds, i: usize, t: Ty) Kinds {
    const at: std.math.Log2Int(Kinds) = @intCast(kind_bits * i);
    return (k & ~(@as(Kinds, 7) << at)) | (@as(Kinds, @intFromEnum(t)) << at);
}
/// The bits of the first `n` slots.
fn lowest(n: usize) Kinds {
    return if (n >= 64) ~@as(Kinds, 0) else (@as(Kinds, 1) << @intCast(kind_bits * n)) - 1;
}
fn tyOf(v: Value) ?Ty {
    return switch (v) {
        .int => .num,
        .boolean => .flag,
        .float => .float,
        .rat => |r| if (pack(r) != null) .ratio else null,
        else => null,
    };
}
/// The same, for a value on its own: a vector is not walked for its strings.
fn tyAlone(v: Value) ?Ty {
    return if (v == .str) .str else tyOf(v);
}
/// A ratio in one word, if both its parts are small enough.
fn pack(r: rational.Rat) ?i64 {
    const num = std.math.cast(i32, r.num) orelse return null;
    const under = std.math.cast(i32, r.den) orelse return null;
    return @bitCast(@as(u64, @as(u32, @bitCast(under))) << 32 | @as(u32, @bitCast(num)));
}
/// Is it a ratio too large for native code?
fn wide(v: Value) bool {
    return v == .rat and pack(v.rat) == null;
}

const Trampoline = *const fn ([*]i64, [*]i64, u64, [*]const u8) callconv(.c) u64;

/// What a word was compiled to, or that it cannot be.
pub const State = union(enum) {
    untried,
    /// this body cannot be compiled
    never: *const Code,
    /// so small that the interpreter is done before native code would have begun; and the
    /// words it calls, which may be given a longer body
    small: struct { code: *const Code, deps: []const Dep },
    units: *Units,
    /// a word of the library that can walk a vector in one go, when its quotation can
    /// be compiled; and the body it has, which does the same
    bulk: struct { kind: Bulk, code: *const Code },
};

/// A word of at most this many operations is quicker interpreted, at about 5 ns each: to
/// go into native code and come back takes about 25.
const max_light = 4;
const max_light_calls = 4;

/// Add the weight of `code` to `sum`, and the words it calls to `deps`. False when it is
/// more than the interpreter should do, or goes round.
fn light(vm: *Vm, code: *const Code, sum: *u32, deps: *std.ArrayList(Dep)) bool {
    for (code.ops) |op| {
        sum.* += 1;
        switch (op) {
            .back, .for_back => return false,
            .call => |w| switch (w.impl) {
                .prim => {},
                .code => |c| {
                    if (w.jit == .bulk or deps.items.len == deps.capacity) return false;
                    // the library's own words stay as they are
                    if (vm.kernel.words.get(w.name) != w) deps.appendAssumeCapacity(.{ .word = w, .impl = implOf(w) });
                    sum.* += 1;
                    if (sum.* > max_light or !light(vm, c, sum, deps)) return false;
                },
                .closure => |q| {
                    if (q.code.ops.len != 0 or deps.items.len == deps.capacity) return false;
                    deps.appendAssumeCapacity(.{ .word = w, .impl = implOf(w) });
                },
                else => return false,
            },
            else => {},
        }
        if (sum.* > max_light) return false;
    }
    return true;
}

/// How many kinds of arguments one word is compiled for.
const max_ways = 6;

/// A word compiled for each kind of arguments it has been given, and the kinds it could
/// not be compiled for.
const Units = struct {
    code: *const Code,
    nin: u32,
    made: [max_ways]*Unit = undefined,
    nmade: u32 = 0,
    failed: [max_ways]Given = undefined,
    nfailed: u32 = 0,
    /// the last kinds that came to nothing, as `brief` gives them: looked at first
    known: u64 = 0,
};

/// What a word is given: the kinds of its arguments, and whether in a task.
const Given = struct {
    in: Kinds = 0,
    /// which arguments are boxes, and what those, in order, hold
    boxes: u64 = 0,
    cells: Kinds = 0,
    ncells: u32 = 0,
    /// which arguments are vectors, unpacked for the code, and what those hold
    vecs: u64 = 0,
    vec_flags: Kinds = 0,
    nvec: u32 = 0,
    /// those of them that are buffers or arrays, and of what
    mems: [max_slots]u8 = @splat(0),
    task: bool,

    /// Null when one of them is something native code does not hold.
    fn of(vm: *const Vm, nin: u32) ?Given {
        var g: Given = .{ .task = vm.running != null };
        const items = vm.stack.items;
        if (items.len < nin) return null;
        for (items[items.len - nin ..], 0..) |v, i| switch (v) {
            .int, .boolean, .float, .rat, .str => g.in = with(g.in, i, tyAlone(v) orelse return null),
            .vec => |x| {
                g.vecs |= @as(u64, 1) << @intCast(i);
                if (x.len != 0) g.vec_flags = with(g.vec_flags, i, tyOf(x.get(0)) orelse return null);
                g.nvec += 1;
            },
            .array, .buffer => |x| {
                g.vecs |= @as(u64, 1) << @intCast(i);
                g.mems[i] = memCode(x.elem, v == .buffer);
                g.nvec += 1;
            },
            .box => |box| {
                g.boxes |= @as(u64, 1) << @intCast(i);
                g.cells = with(g.cells, g.ncells, tyAlone(box.*) orelse return null);
                g.ncells += 1;
            },
            else => return null,
        };
        return g;
    }
};

/// The kinds of up to seven arguments in one word, a byte to each, and the task: equal
/// when `Given` is. 0 when there are more, or one that native code does not hold.
inline fn brief(vm: *const Vm, nin: u32) u64 {
    if (nin > 7) return 0;
    var x: u64 = if (vm.running != null) 3 else 2;
    const items = vm.stack.items;
    for (items[items.len - nin ..]) |v| {
        const code: u8 = switch (v) {
            .int => 1,
            .boolean => 2,
            .float => 3,
            .str => 4,
            .rat => 5,
            .array, .buffer => |a| 0x80 | memCode(a.elem, v == .buffer),
            // what these hold is looked at with more care
            .vec, .box => return 0,
            else => 6,
        };
        x = x << 8 | code;
    }
    return x;
}

const Bulk = enum { iota, map, filter, fold };
/// quotations compiled for the words above, by their body and the kinds they are given
pub const Quotes = std.AutoHashMapUnmanaged(struct { code: *const Code, nin: u32, in: Kinds, task: bool }, ?*const Unit);
/// fewer items than this, and compiling is not worth it the first time
const worth = 64;
const max_items = 1 << 24;

/// Say which words of the library are which, once it has been read.
pub fn mark(vm: *Vm) void {
    for ([_]Bulk{ .iota, .map, .filter, .fold }) |kind| {
        const w = vm.kernel.words.get(@tagName(kind)) orelse continue;
        if (w.impl == .code) w.jit = .{ .bulk = .{ .kind = kind, .code = w.impl.code } };
    }
}

/// A word as it was when compiled; a redefinition makes the machine code stale.
const Dep = struct { word: *const Word, impl: usize };

const max_plain = 8;

pub const Unit = struct {
    enter: Trampoline,
    entry: [*]const u8,
    nin: u32,
    given: Given,
    nout: u32,
    out: Kinds,
    /// for `enterPlain`, and the kinds of what it then takes and leaves
    plain: bool,
    takes: [max_plain]Ty = undefined,
    leaves: [max_plain]Ty = undefined,
    /// may it stop part of the way? Not one that others would see half done
    stops: bool,
    /// it could not, and took longer than a task may: left to the interpreter there
    slow: bool = false,
    /// how many tasks have stopped in it
    held: u32 = 0,
    /// how many calls deep it may go
    depth: u32,
    deps: []const Dep,
    /// the strings written in the code, which only the code names
    kept: []const *const Head,
    memory: Memory,
};

fn implOf(w: *const Word) usize {
    return switch (w.impl) {
        // with a translation that has come, callers may have to be made anew
        .code => |c| @intFromPtr(c) +% if (w.gear) |g| (if (gear.ready(w, g)) @intFromPtr(g) else 0) else 0,
        .prim => |p| @intFromPtr(p),
        .closure => |q| @intFromPtr(q),
        else => 0,
    };
}

/// What came of running a word natively: `no`, nothing was done; `stopped`, the task has
/// had its share and the code is to be gone on with by `proceed`.
pub const Ran = enum { no, done, stopped };

/// Run `w` natively if it can be. This and what runs for every call starts on a line of the
/// cache: where the linker puts it otherwise makes a small call up to 40% slower.
pub noinline fn call(vm: *Vm, w: *Word) align(64) Ran {
    if (!supported) return .no;
    const code = w.impl.code;
    const us: *Units = switch (w.jit) {
        .bulk => |b| {
            if (b.code != code) {
                w.jit = .untried;
                return call(vm, w);
            }
            return if (bulk(vm, b.kind) catch false) .done else .no;
        },
        .never => |c| {
            if (c == code) return .no;
            w.jit = .untried;
            return call(vm, w);
        },
        .units => |us| us: {
            if (us.code != code) {
                discard(vm, us);
                w.jit = .untried;
                return call(vm, w);
            }
            break :us us;
        },
        .small => |x| {
            if (x.code == code) for (x.deps) |d| {
                if (implOf(d.word) != d.impl) break;
            } else return .no;
            w.jit = .untried;
            return call(vm, w);
        },
        .untried => us: {
            if (!vm.native_small) {
                var buf: [max_light_calls]Dep = undefined;
                var deps: std.ArrayList(Dep) = .initBuffer(&buf);
                var sum: u32 = 0;
                if (light(vm, code, &sum, &deps)) {
                    w.jit = .{ .small = .{ .code = code, .deps = vm.a.dupe(Dep, deps.items) catch return .no } };
                    return .no;
                }
            }
            const nin = arityOf(vm, w) catch |e| {
                if (e == error.No) w.jit = .{ .never = code };
                return .no;
            };
            const us = vm.a.create(Units) catch return .no;
            us.* = .{ .code = code, .nin = nin };
            w.jit = .{ .units = us };
            break :us us;
        },
    };
    if (vm.stack.items.len < us.nin) return .no;
    if (us.nmade == 0 and us.known != 0 and brief(vm, us.nin) == us.known) return .no;
    for (us.made[0..us.nmade]) |u| {
        if (u.given.task != (vm.running != null)) continue;
        for (u.deps) |d| if (implOf(d.word) != d.impl) {
            discard(vm, us);
            w.jit = .untried;
            return call(vm, w);
        };
        if (if (u.plain) enterPlain(vm, w, u) else enter(vm, w, u)) |ran| return ran;
    }
    const kinds = brief(vm, us.nin);
    if (kinds != 0 and kinds == us.known) return .no;
    // other kinds than any so far, or ones it cannot be compiled for
    const given = Given.of(vm, us.nin) orelse {
        // but a ratio may be a smaller one next time
        if (kinds != 0 and !anyWide(vm, us.nin)) us.known = kinds;
        return .no;
    };
    for (us.failed[0..us.nfailed]) |g| if (std.meta.eql(g, given)) {
        us.known = kinds;
        return .no;
    };
    for (us.made[0..us.nmade]) |u| if (std.meta.eql(u.given, given)) return .no;
    if (us.nmade + us.nfailed == max_ways) {
        if (us.nmade == 0) w.jit = .{ .never = code };
        return .no;
    }
    var hopeless = false;
    const made = compile(vm, w, given, &hopeless) catch |e| {
        if (e == error.OutOfMemory) return .no;
        if (hopeless) {
            discard(vm, us);
            w.jit = .{ .never = code };
        } else {
            us.known = kinds;
            us.failed[us.nfailed] = given;
            us.nfailed += 1;
        }
        return .no;
    } orelse return .no;
    us.made[us.nmade] = made;
    us.nmade += 1;
    return (if (made.plain) enterPlain(vm, w, made) else enter(vm, w, made)) orelse .no;
}

/// `enter` for a word that takes and leaves a few numbers, flags or strings, and that
/// runs to its end: with nothing to put back or clear away.
noinline fn enterPlain(vm: *Vm, w: *Word, unit: *const Unit) align(64) ?Ran {
    const stack = &vm.stack;
    const base = stack.items.len - unit.nin;
    if (base + unit.nout > stack.capacity) return .no;
    const slots = vm.jit_stack;
    for (stack.items[base..], unit.takes[0..unit.nin], slots[0..unit.nin]) |v, ty, *x| {
        x.* = switch (ty) {
            .num => if (v == .int) v.int else return null,
            .float => if (v == .float) @bitCast(v.float) else return null,
            else => rawAlone(vm, v, ty) orelse return null,
        };
    }
    const depth = @min(unit.depth, vm.frames.capacity - vm.frames.items.len);
    if (unit.enter(slots.ptr, slots.ptr + stack_len, depth, unit.entry) != 0) {
        w.jit = .{ .never = w.impl.code };
        return .no;
    }
    stack.items.len = base + unit.nout;
    for (stack.items[base..], unit.leaves[0..unit.nout], slots[0..unit.nout]) |*v, ty, x| v.* = switch (ty) {
        .num => .{ .int = x },
        .float => .{ .float = @bitCast(x) },
        else => value(x, ty),
    };
    return .done;
}

/// Run `unit` on what is on the stack. Null when that is of other kinds than it is for.
fn enter(vm: *Vm, w: *Word, unit: *Unit) ?Ran {
    const stack = &vm.stack;
    const base = stack.items.len - unit.nin;
    if (base + unit.nout > stack.capacity) return .no;
    const g = &unit.given;
    // a stack of its own when it may stop, and there is room to note that it has
    const inside = vm.fiber;
    const fiber = if (inside == null and unit.stops and vm.floor == 0 and vm.frames.capacity - vm.frames.items.len > 2) fibers.take(vm) else null;
    var stopped = false;
    defer if (fiber) |f| {
        f.busy = stopped;
    };
    const slots = if (fiber orelse inside) |f| f.slots() else vm.jit_stack;
    var held: [max_slots]*Value = undefined;
    var ncells: u32 = 0;
    var arena: std.heap.ArenaAllocator = .init(std.heap.page_allocator);
    defer arena.deinit();
    var nvec: u32 = 0;
    const vec_at = unit.nin + g.ncells;
    for (stack.items[base..], 0..) |v, i| {
        if (g.boxes >> @intCast(i) & 1 != 0) {
            if (v != .box) return null;
            // two names for one box would each get a copy
            for (held[0..ncells]) |other| if (other == v.box) return .no;
            slots[i] = 0;
            slots[unit.nin + ncells] = rawAlone(vm, v.box.*, tyAt(g.cells, ncells)) orelse return null;
            held[ncells] = v.box;
            ncells += 1;
        } else if (g.mems[i] != 0) {
            const x = switch (v) {
                .array, .buffer => |x| x,
                else => return null,
            };
            if (memCode(x.elem, v == .buffer) != g.mems[i]) return null;
            slots[i] = 0;
            slots[vec_at + 2 * nvec] = @bitCast(@intFromPtr(x.items().ptr));
            slots[vec_at + 2 * nvec + 1] = @intCast(x.len);
            nvec += 1;
        } else if (g.vecs >> @intCast(i) & 1 != 0) {
            if (v != .vec) return null;
            const holds = tyAt(g.vec_flags, i);
            var found = holds;
            const items = (unpack(arena.allocator(), v.vec, &found) catch return .no) orelse return null;
            if (found != holds) return null;
            slots[i] = 0;
            slots[vec_at + 2 * nvec] = @bitCast(@intFromPtr(items.ptr));
            slots[vec_at + 2 * nvec + 1] = @intCast(items.len);
            nvec += 1;
        } else slots[i] = rawAlone(vm, v, tyAt(g.in, i)) orelse return null;
    }
    if (g.task and unit.slow) return .no;
    const depth = @min(unit.depth, vm.frames.capacity - vm.frames.items.len);
    if (fiber) |f| {
        f.unit = unit;
        f.depth = depth;
        f.run = &onFiber;
        f.gear = null;
        f.prepare();
        if (!f.go(vm)) {
            stopped = true;
            unit.held += 1;
            vm.running.?.fiber = f;
            return .stopped;
        }
        if (f.ran) return leave(vm, unit, slots);
        w.jit = .{ .never = w.impl.code };
        return .no;
    }
    // called by translated code of a task, it may stop as that does
    const was = vm.whole;
    vm.whole = !unit.stops;
    unit.held += 1;
    const gave_up = unit.enter(slots.ptr, slots.ptr + slots.len, depth, unit.entry) != 0;
    unit.held -= 1;
    vm.whole = was;
    settle(!gave_up);
    if (gave_up) {
        if (g.task and prims.nowNs() >= vm.slice_end) {
            unit.slow = true;
            return .no;
        }
        // not tried again: a word that gives up deep down would do so over and over
        w.jit = .{ .never = w.impl.code };
        return .no;
    }
    for (held[0..ncells], 0..) |box, k| box.* = value(slots[unit.nout + k], tyAt(g.cells, k));
    return leave(vm, unit, slots);
}

/// Put what the code left in place of what it was given.
fn leave(vm: *Vm, unit: *const Unit, slots: []const i64) Ran {
    const stack = &vm.stack;
    const base = stack.items.len - unit.nin;
    stack.items.len = base + unit.nout;
    for (stack.items[base..], 0..) |*v, i| v.* = value(slots[i], tyAt(unit.out, i));
    return .done;
}

fn onFiber(f: *fibers.Fiber) void {
    const unit: *const Unit = @ptrCast(@alignCast(f.unit));
    const slots = f.slots();
    f.ran = unit.enter(slots.ptr, slots.ptr + slots.len, f.depth, unit.entry) == 0;
}

/// Go on with the native code the running task stopped in. What it was given is still on
/// the task's stack, for when it gives up.
pub fn proceed(vm: *Vm) Ran {
    if (!supported) return .no;
    const f = vm.running.?.fiber.?;
    const unit: *Unit = @ptrCast(@alignCast(@constCast(f.unit)));
    if (!f.go(vm)) return .stopped;
    vm.running.?.fiber = null;
    f.busy = false;
    unit.held -= 1;
    return if (f.ran) leave(vm, unit, f.slots()) else .no;
}

/// A value as native code holds it, if it is of the kind asked for.
fn raw(v: Value, ty: Ty) ?i64 {
    if (tyOf(v) != ty) return null;
    return switch (v) {
        .int => |x| x,
        .boolean => |x| @intFromBool(x),
        .float => |x| @bitCast(x),
        .rat => |r| pack(r).?,
        else => unreachable,
    };
}

fn rawAlone(vm: *Vm, v: Value, ty: Ty) ?i64 {
    if (ty != .str) return raw(v, ty);
    return if (v == .str) headOf(vm, v.str) catch null else null;
}

fn value(x: i64, ty: Ty) Value {
    return switch (ty) {
        .str => .{ .str = textOf(x) },
        .num => .{ .int = x },
        .flag => .{ .boolean = x != 0 },
        .float => .{ .float = @bitCast(x) },
        .ratio => .{ .rat = .{ .num = @as(i32, @truncate(x)), .den = x >> 32 } },
    };
}

/// Exact arithmetic for native code, done by what the interpreter does it with. The two
/// numbers are numerators over denominators; the result goes to `out`, and one that
/// cannot be had says so, for the interpreter to report.
const Exact = enum { add, sub, mul, div, make, lt };

fn exact(comptime op: Exact) *const fn (i64, i64, i64, i64, [*]i64) callconv(.c) u64 {
    return &struct {
        fn f(an: i64, ad: i64, bn: i64, bd: i64, out: [*]i64) callconv(.c) u64 {
            const a: rational.Frac = .{ .num = an, .den = ad };
            const b: rational.Frac = .{ .num = bn, .den = bd };
            if (op == .lt) {
                out[0] = @intFromBool(rational.less(a, b));
                return 0;
            }
            const r = (switch (op) {
                .add => rational.add(a, b),
                .sub => rational.sub(a, b),
                .mul => rational.mul(a, b),
                .div => rational.div(a, b),
                .make => rational.make(an, bn),
                .lt => unreachable,
            }) catch return 1;
            out[0] = pack(r) orelse return 1;
            return 0;
        }
    }.f;
}

/// Work on strings, done by what the interpreter does it with. What native code holds is
/// on the machine stack and in `jit_stack`, where the collector looks, so it may run
/// first. The arguments are the slots' contents, or `kind` a number that says what `x` is.
const Text = struct {
    fn join(x: i64, y: i64, out: *i64, vm: *Vm) callconv(.c) u64 {
        vm.maybeCollect() catch return 1;
        const s = strings.concat(vm, textOf(x), textOf(y)) catch return 1;
        out.* = headOf(vm, s) catch return 1;
        return 0;
    }
    fn write(x: i64, kind: u64, out: *i64, vm: *Vm) callconv(.c) u64 {
        vm.maybeCollect() catch return 1;
        const s = strings.of(vm, value(x, @enumFromInt(kind))) catch return 1;
        out.* = headOf(vm, s) catch return 1;
        return 0;
    }
    fn upper(x: i64, down: u64, out: *i64, vm: *Vm) callconv(.c) u64 {
        vm.maybeCollect() catch return 1;
        const s = (if (down != 0) std.ascii.allocLowerString(vm.a, textOf(x)) else std.ascii.allocUpperString(vm.a, textOf(x))) catch return 1;
        out.* = headOf(vm, s) catch return 1;
        return 0;
    }
    fn same(x: i64, y: i64, out: *i64, _: *Vm) callconv(.c) u64 {
        out.* = @intFromBool(std.mem.eql(u8, textOf(x), textOf(y)));
        return 0;
    }
    fn less(x: i64, y: i64, out: *i64, _: *Vm) callconv(.c) u64 {
        out.* = @intFromBool(std.mem.lessThan(u8, textOf(x), textOf(y)));
        return 0;
    }
};

/// Is the quotation nothing but `+` or `*`? Then a whole start may be taken as a decimal
/// when the items are decimals: `0 '+ fold` gives the same as `0.0 '+ fold` would.
fn plainSum(vm: *Vm, code: *const Code) bool {
    if (code.ops.len != 1 or code.ops[0] != .call) return false;
    const w = code.ops[0].call;
    return w.impl == .prim and (vm.kernel.words.get("+") == w or vm.kernel.words.get("*") == w);
}

// ---- buffers ----

/// What a buffer from outside held where native code wrote, to put back if it gives up.
const Undo = struct { at: [*]u8, width: u8, old: [8]u8 };
threadlocal var undo: std.ArrayList(Undo) = .empty;
/// the buffers native code made: none outlives the run that made it
threadlocal var scratch: std.heap.ArenaAllocator = .init(std.heap.page_allocator);
threadlocal var scratch_used: usize = 0;
/// writes to remember, and bytes of buffers to hold, before the interpreter takes over
const max_undo = 1 << 20;
const max_scratch = 1 << 28;

/// After a run: put back what was written if it did not finish, and give up its buffers.
fn settle(finished: bool) void {
    if (undo.items.len != 0) {
        if (!finished) {
            var i = undo.items.len;
            while (i > 0) {
                i -= 1;
                const u = undo.items[i];
                @memcpy(u.at[0..u.width], u.old[0..u.width]);
            }
        }
        undo.clearAndFree(std.heap.page_allocator);
    }
    if (scratch_used != 0) {
        _ = scratch.reset(.free_all);
        scratch_used = 0;
    }
}

fn remember(at: [*]u8, width: u64) callconv(.c) u64 {
    if (undo.items.len == max_undo) return 1;
    var u: Undo = .{ .at = at, .width = @intCast(width), .old = undefined };
    @memcpy(u.old[0..u.width], at[0..u.width]);
    undo.append(std.heap.page_allocator, u) catch return 1;
    return 0;
}

/// `len` zeros of `width` bytes: their address and number go to `out`.
fn allocate(len: i64, width: u64, out: *[2]i64) callconv(.c) u64 {
    if (len < 0 or len > max_scratch) return 1;
    const size = @as(u64, @intCast(len)) * width;
    if (size > max_scratch - scratch_used) return 1;
    const bytes = scratch.allocator().alignedAlloc(u8, .@"8", @max(size, 1)) catch return 1;
    scratch_used += bytes.len;
    @memset(bytes, 0);
    out.* = .{ @bitCast(@intFromPtr(bytes.ptr)), len };
    return 0;
}

/// An argument that is a buffer or an array, as a unit remembers it; 0 is neither.
fn memCode(elem: records.FieldKind, mutable: bool) u8 {
    return (@as(u8, @intFromEnum(elem)) + 1) << 1 | @intFromBool(mutable);
}

// ---- words that walk a vector ----

/// The compiled form of a quotation that takes `nin` values and leaves one.
fn quote(vm: *Vm, code: *const Code, nin: u32, in: Kinds, items: usize) Failed!?*const Unit {
    if (vm.jit_quotes.get(.{ .code = code, .nin = nin, .in = in, .task = vm.running != null })) |found| {
        const u = found orelse return null;
        for (u.deps) |d| if (implOf(d.word) != d.impl) {
            unmap(vm, u.memory);
            _ = vm.jit_quotes.remove(.{ .code = code, .nin = nin, .in = in, .task = vm.running != null });
            return quote(vm, code, nin, in, items);
        };
        return u;
    }
    if (items < worth) return null;
    var arena: std.heap.ArenaAllocator = .init(std.heap.page_allocator);
    defer arena.deinit();
    var c: Compiler = .{ .vm = vm, .a = arena.allocator(), .polls = vm.running != null };
    try c.jobs.append(c.a, .{ .word = null, .code = code, .nin = nin, .in = in, .nout = 1 });
    const unit: ?*const Unit = if (c.all()) |_| try c.unit(.{ .task = vm.running != null }) else |e| switch (e) {
        error.No => null,
        error.OutOfMemory => return e,
    };
    try vm.jit_quotes.put(vm.a, .{ .code = code, .nin = nin, .in = in, .task = vm.running != null }, unit);
    return unit;
}

/// A quotation ready to be run on one or two values at a time.
const Each = struct {
    unit: *const Unit,
    slots: []i64,
    /// its captured values, which follow the items it is given
    captured: []const Value,
    given: u32,

    fn init(vm: *Vm, q: Value, given: u32, flags: Kinds, items: usize) Failed!?Each {
        if (q != .quot) return null;
        const captured = q.quot.curried;
        const nin = given + captured.len;
        if (nin > max_slots) return null;
        var in = flags;
        for (captured, given..) |v, i| in = with(in, i, tyOf(v) orelse return null);
        const unit = try quote(vm, q.quot.code, @intCast(nin), in, items) orelse return null;
        if (vm.jit_stack.len == 0) vm.jit_stack = try vm.a.alloc(i64, stack_len);
        return .{ .unit = unit, .slots = vm.jit_stack, .captured = captured, .given = given };
    }

    /// Run it on what has been put in the first slots; null if it gave up.
    fn run(e: Each) ?i64 {
        for (e.captured, e.given..) |v, i| e.slots[i] = raw(v, tyOf(v).?).?;
        const gave_up = e.unit.enter(e.slots.ptr, e.slots.ptr + stack_len, e.unit.depth, e.unit.entry) != 0;
        settle(!gave_up);
        return if (gave_up) null else e.slots[0];
    }

    fn ty(e: Each) Ty {
        return tyAt(e.unit.out, 0);
    }
};

/// The items of a vector as native code holds them, all of one kind.
fn unpack(a: std.mem.Allocator, v: *const vm_mod.Vec, ty: *Ty) Failed!?[]i64 {
    if (v.len > max_items) return null;
    const out = try a.alloc(i64, v.len);
    for (out, 0..) |*x, i| {
        const item = v.get(i);
        if (i == 0) ty.* = tyOf(item) orelse return null;
        x.* = raw(item, ty.*) orelse return null;
    }
    return out;
}

/// Has the task had its share? Looked at every so many items.
fn late(vm: *const Vm, i: usize) bool {
    return vm.running != null and i % 64 == 63 and prims.nowNs() >= vm.slice_end;
}

/// Do what the library word would, if every item and the quotation allow it. Nothing is
/// changed before that is known: a false leaves the word to run as it is written.
fn bulk(vm: *Vm, kind: Bulk) (Failed || vm_mod.Error)!bool {
    var arena: std.heap.ArenaAllocator = .init(std.heap.page_allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const items = vm.stack.items;
    const args: usize = switch (kind) {
        .iota => 1,
        .map, .filter => 2,
        .fold => 3,
    };
    if (items.len < args) return false;
    const was = vm.whole;
    vm.whole = true;
    defer vm.whole = was;
    const top = items[items.len - args ..];
    var result: Value = undefined;
    switch (kind) {
        .iota => {
            if (top[0] != .int or top[0].int > max_items) return false;
            const n: usize = @intCast(@max(0, top[0].int));
            const out = try a.alloc(Value, n);
            for (out, 0..) |*x, i| x.* = .{ .int = @intCast(i) };
            result = try vector(vm, out);
        },
        .map, .filter => {
            if (top[0] != .vec) return false;
            var ty: Ty = .num;
            const in = try unpack(a, top[0].vec, &ty) orelse return false;
            const each = try Each.init(vm, top[1], 1, with(0, 0, ty), in.len) orelse return false;
            if (kind == .filter and each.ty() != .flag) return false;
            // strings made on the way are held by this alone
            const out = try (if (each.ty() == .str) vm.a else a).alloc(Value, in.len);
            var n: usize = 0;
            for (in, 0..) |x, i| {
                if (late(vm, i)) return false;
                each.slots[0] = x;
                const y = each.run() orelse return false;
                if (kind == .map) {
                    out[n] = value(y, each.ty());
                    n += 1;
                } else if (y != 0) {
                    out[n] = value(x, ty);
                    n += 1;
                }
            }
            result = try vector(vm, out[0..n]);
        },
        .fold => {
            if (top[0] != .vec) return false;
            var ty: Ty = .num;
            const in = try unpack(a, top[0].vec, &ty) orelse return false;
            var start = tyOf(top[1]) orelse return false;
            var acc = raw(top[1], start).?;
            const whole = acc;
            if (start == .num and (ty == .float or ty == .ratio) and in.len != 0 and top[2] == .quot and top[2].quot.curried.len == 0 and plainSum(vm, top[2].quot.code)) {
                start = ty;
                acc = if (ty == .float) @bitCast(@as(f64, @floatFromInt(whole))) else pack(.{ .num = whole, .den = 1 }) orelse return false;
            }
            const each = try Each.init(vm, top[2], 2, with(with(0, 0, start), 1, ty), in.len) orelse return false;
            // what it leaves is what it is given next
            if (each.ty() != start) return false;
            for (in, 0..) |x, i| {
                if (late(vm, i)) return false;
                each.slots[0] = acc;
                each.slots[1] = x;
                acc = each.run() orelse return false;
            }
            result = value(acc, start);
        },
    }
    vm.stack.items.len -= args;
    try vm.push(result);
    return true;
}

fn vector(vm: *Vm, items: []const Value) (Failed || vm_mod.Error)!Value {
    const v = try vm.a.create(vm_mod.Vec);
    v.* = try vm_mod.Vec.fromSlice(vm.a, items);
    return .{ .vec = v };
}

// ---- running a block outside any definition ----

fn loops(code: *const Code) bool {
    for (code.ops) |op| switch (op) {
        .back, .for_back => return true,
        else => {},
    };
    return false;
}

/// Run a block written outside any definition natively if it can be. Its names are those
/// of the prompt, unless it has its own (in a file that is being loaded).
pub fn block(vm: *Vm, code: *const Code) bool {
    if (!supported or !vm.native or coverage.enabled or vm.watch != null or vm.running != null) return false;
    if (!loops(code)) return false;
    var taken: u32 = 0;
    while (taken <= @min(max_taken, vm.stack.items.len)) : (taken += 1) {
        const done = runBlock(vm, code, taken) catch |e| switch (e) {
            // perhaps it takes more from the stack
            error.No => continue,
            error.OutOfMemory => return false,
        };
        return done;
    }
    return false;
}

/// Compile a block that takes `nin` values, run it once and throw the code away. An
/// error says it cannot be compiled so; false that it was not run to the end.
fn runBlock(vm: *Vm, code: *const Code, nin: u32) Failed!bool {
    var arena: std.heap.ArenaAllocator = .init(std.heap.page_allocator);
    defer arena.deinit();
    var c: Compiler = .{ .vm = vm, .a = arena.allocator() };

    var root: Root = .{ .region = true };
    var held: [max_names + max_taken]*Value = undefined;
    var cells: [max_names + max_taken]i64 = undefined;
    const stack = &vm.stack;
    const base = stack.items.len - nin;
    var args: [max_taken]i64 = undefined;
    var in: Kinds = 0;
    for (stack.items[base..], 0..) |v, i| {
        const ty = tyAlone(v) orelse return false;
        args[i] = rawAlone(vm, v, ty) orelse return false;
        in = with(in, i, ty);
    }

    // the names it uses, and what they hold now
    var names: [max_names]u32 = undefined;
    var values: [max_names]i64 = @splat(0);
    var n: u32 = 0;
    for (code.ops) |op| {
        const used: struct { u32, u32 } = switch (op) {
            .local_get, .local_set => |k| .{ k, 1 },
            .for_start => |x| .{ x.slot, 3 },
            else => continue,
        };
        next: for (used[0]..used[0] + used[1]) |k| {
            for (names[0..n]) |seen| if (seen == k) continue :next;
            if (n == max_names) return false;
            names[n] = @intCast(k);
            n += 1;
        }
    }
    const own = code.nslots != 0;
    if (!own) for (names[0..n], 0..) |name, i| {
        const bit = @as(u32, 1) << @intCast(i);
        const at = vm.fp + name;
        if (at >= vm.ls.items.len) return false;
        var v = vm.ls.items[at];
        if (v == .box) {
            for (held[0..root.ncells]) |other| if (other == v.box) return false;
            const k = root.ncells;
            root.local_box[i] = @intCast(k + 1);
            held[k] = v.box;
            v = v.box.*;
            const ty = tyAlone(v) orelse return false;
            root.cell_flags = with(root.cell_flags, k, ty);
            cells[k] = rawAlone(vm, v, ty) orelse return false;
            root.ncells += 1;
            root.local_set |= bit;
        } else switch (v) {
            // not given a value yet, or left over from a loop that is done
            .nil => {},
            else => {
                const ty = tyAlone(v) orelse return false;
                values[i] = rawAlone(vm, v, ty) orelse return false;
                root.local_set |= bit;
                root.local_flags = with(root.local_flags, i, ty);
            },
        }
    };
    root.names = names[0..n];

    try c.jobs.append(c.a, .{ .word = null, .code = code, .nin = nin, .in = in, .nout = null, .root = &root });
    try c.all();
    const memory = try c.install() orelse return false;
    defer _ = std.os.linux.munmap(memory.ptr, memory.len);
    if (vm.jit_stack.len == 0) vm.jit_stack = try vm.a.alloc(i64, stack_len);

    vm.jit_kept = try vm.a.dupe(*const Head, c.kept.items);
    defer vm.jit_kept = &.{};
    const slots = vm.jit_stack;
    const m = root.ncells;
    @memcpy(slots[0..nin], args[0..nin]);
    const outer = slots[nin..];
    @memcpy(outer[0..n], values[0..n]);
    @memcpy(outer[n..][0..m], cells[0..m]);
    @memset(outer[n + m ..][0..n], 0);
    const first = c.jobs.items[0];
    const run: Trampoline = @ptrCast(memory.ptr);
    const gave_up = run(slots.ptr, slots.ptr + stack_len, c.deepest(), memory.ptr + first.at) != 0;
    settle(!gave_up);
    if (gave_up) return false;

    const nout = first.nout.?;
    if (base + nout > stack.capacity) return false;
    const after = slots[nout..];
    for (held[0..m], 0..) |box, k| box.* = value(after[n + k], tyAt(root.cell_flags, k));
    if (!own) for (names[0..n], 0..) |name, i| {
        const bit = @as(u32, 1) << @intCast(i);
        if (root.local_box[i] != 0) continue;
        // only what was given a value: the rest stays as it was
        if (root.local_set & bit == 0 and after[n + m + i] == 0) continue;
        vm.ls.items[vm.fp + name] = value(after[i], tyAt(first.local_flags, i));
    };
    stack.items.len = base + nout;
    for (stack.items[base..], 0..) |*v, i| v.* = value(slots[i], tyAt(first.out, i));
    return true;
}

const Memory = []align(std.heap.page_size_min) u8;

/// Give up what a word was compiled to, but code a task has stopped in: that goes with
/// the VM.
fn discard(vm: *Vm, us: *Units) void {
    for (us.made[0..us.nmade]) |u| if (u.held == 0) unmap(vm, u.memory);
    us.nmade = 0;
}

fn unmap(vm: *Vm, memory: Memory) void {
    for (vm.jit_code.items, 0..) |m, i| if (m.ptr == memory.ptr) {
        _ = vm.jit_code.swapRemove(i);
        break;
    };
    _ = std.os.linux.munmap(memory.ptr, memory.len);
}

/// The code comes from the system and not the VM's heap: give it back with the VM.
pub fn release(vm: *Vm) void {
    if (!supported) return;
    for (vm.jit_code.items) |m| _ = std.os.linux.munmap(m.ptr, m.len);
    vm.jit_code.clearRetainingCapacity();
    fibers.release(vm);
}

// ---- what a word is made of ----

const Prim = enum { add, sub, mul, div, mod, eq, lt, @"and", @"or", not, dup, drop, swap, over, fetch, store, curry, length, mark, one, build, ratio, get, set, new, box, concat, str, upper, lower, true, false };
const prim_names = [_]struct { []const u8, Prim }{
    .{ "+", .add },  .{ "-", .sub },      .{ "*", .mul },    .{ "/", .div },
    .{ "mod", .mod }, .{ "=", .eq },      .{ "<", .lt },     .{ "and", .@"and" },
    .{ "or", .@"or" }, .{ "not", .not },  .{ "dup", .dup },  .{ "drop", .drop },
    .{ "swap", .swap }, .{ "over", .over },   .{ "@", .fetch },  .{ "!", .store },
    .{ "curry", .curry }, .{ "length", .length },
    .{ "mark", .mark }, .{ "mark>one", .one }, .{ "mark>struct", .build }, .{ "ratio", .ratio },
    .{ "get", .get }, .{ "set!", .set }, .{ "new-buffer", .new }, .{ "<box>", .box },
    .{ "true", .true }, .{ "false", .false },
    .{ "concat", .concat }, .{ ">str", .str }, .{ "upper", .upper }, .{ "lower", .lower },
};

const Failed = error{ No, OutOfMemory };

/// One word compiled for the kinds of arguments it is given.
const Job = struct {
    /// none for a block outside a definition
    word: ?*Word,
    code: *const Code,
    nin: u32,
    in: Kinds,
    /// null until known, for a block
    nout: ?u32,
    /// for the first job only: what it is given besides its arguments
    root: ?*const Root = null,
    local_flags: Kinds = 0,
    /// assumed until the body has been gone through
    out: Kinds = 0,
    at: usize = 0,
    /// jobs this one ends by jumping to: what they leave is what it leaves
    tails: std.ArrayList(usize) = .empty,
};

/// A value captured by a quotation, kept in a local.
const Cap = struct { local: u32, ty: Ty };
const Quote = struct { code: *const Code, caps: []const Cap };
/// A vector not built: where its items come from, and what is done to each.
const Stream = struct {
    source: union(enum) {
        /// the numbers below what the local holds
        count: u32,
        /// an argument: a local with the address of its items, one with how many
        array: struct { ptr: u32, len: u32, ty: Ty },
    },
    stages: []const Stage,
};
const Stage = struct { filter: bool, quote: Quote };
/// A struct not built: its fields, each in a local.
const Built = struct { type: *const records.Type, fields: []const Cap };
/// `spec` is what a struct literal says of itself, which `mark>struct` reads.
/// A buffer or an array: locals with the address of its items and how many. `outside` is
/// one that was there before the run, whose writes are remembered.
const Mem = struct { elem: records.FieldKind, ptr: u32, len: u32, mutable: bool, outside: bool };
/// `elem` is the kind written after `buffer`, which `new-buffer` reads.
const Object = union(enum) { quote: Quote, stream: Stream, spec: *const records.Record, record: Built, elem: records.FieldKind, mem: Mem, cell: Cell };

/// A box a word makes for itself: one of its locals. Nothing that could take it out of
/// the word accepts a box, so it is never made.
const Cell = struct { local: u32, ty: Ty };

/// What the code called from outside has that a word it calls has not: boxes, and for a
/// block, names that live on after it.
const Root = struct {
    region: bool,
    /// the block's names, which are slots of the frame around it
    names: []const u32 = &.{},
    /// for each argument, name: the cell of the box it holds, plus one
    arg_box: [max_slots]u8 = @splat(0),
    local_box: [max_names]u8 = @splat(0),
    local_set: u32 = 0,
    local_flags: Kinds = 0,
    ncells: u32 = 0,
    cell_flags: Kinds = 0,
    nvec: u32 = 0,
    vecs: u64 = 0,
    vec_flags: Kinds = 0,
    mems: [max_slots]u8 = @splat(0),
};

const Boxes = [max_slots]u8;

/// What is known where an op starts.
const Shape = struct {
    depth: u32,
    kinds: Kinds,
    /// the slots that stand for a box: its cell plus one
    boxes: Boxes = @splat(0),
    /// each local keeps one kind; `set` says which have been given a value
    set: u32,
    /// where the struct literals that are open started
    marks: [4]u32 = @splat(0),
    nmarks: u32 = 0,
};

const Compiler = struct {
    vm: *Vm,
    a: std.mem.Allocator,
    out: std.ArrayList(u8) = .empty,
    jobs: std.ArrayList(Job) = .empty,
    deps: std.ArrayList(Dep) = .empty,
    /// jumps to where native code gives up
    bails: std.ArrayList(usize) = .empty,
    /// calls, and which job each goes to
    calls: std.ArrayList(struct { at: usize, job: usize }) = .empty,
    objects: std.ArrayList(Object) = .empty,
    /// the strings written in the code
    kept: std.ArrayList(*const Head) = .empty,
    /// is it for a task, so that a loop has to look at the clock?
    polls: bool = false,
    /// and does any of it do so?
    polled: bool = false,
    /// does it make buffers, which are given up when any native code ends?
    scratch: bool = false,
    /// what stands in the way does so for arguments of any kind
    hopeless: bool = false,
    /// the largest frame of any job, in words
    frame_words: u32 = 0,
    /// what the body being compiled may keep in registers
    regs: regs.Body = .{},

    /// How many calls deep the code may go without running off the machine stack.
    fn deepest(c: *const Compiler) u32 {
        return @min(max_depth, stack_bytes / (8 * (c.frame_words + 2)));
    }

    // ---- bytes ----

    fn bytes(c: *Compiler, b: []const u8) Failed!void {
        try c.out.appendSlice(c.a, b);
    }
    fn imm32(c: *Compiler, x: i64) Failed!void {
        var b: [4]u8 = undefined;
        std.mem.writeInt(i32, &b, std.math.cast(i32, x) orelse return error.No, .little);
        try c.bytes(&b);
    }
    /// an instruction on the operand slot `d`
    fn slot(c: *Compiler, op: []const u8, d: u32) Failed!void {
        const at = c.out.items.len;
        try c.bytes(op);
        try c.imm32(@as(i64, d) * 8);
        try c.regs.note(c.a, at, op, d);
    }
    /// room for the registers to be put away or got back
    fn site(c: *Compiler, kind: regs.Site) Failed!void {
        try c.regs.site(c.a, &c.out, kind, false);
    }
    /// Once round a loop, or where one word goes on as another: in a task, see now and
    /// then whether it has had its share.
    fn poll(c: *Compiler) Failed!void {
        if (!c.polls) return;
        c.polled = true;
        try c.constant(@bitCast(@intFromPtr(&c.vm.ticks)));
        try c.bytes(&.{ 0x48, 0x83, 0x28, 0x01 }); // sub qword [rax], 1
        const on = try c.jump(&.{ 0x0f, 0x89 }); // jns
        try c.regs.site(c.a, &c.out, .store, true);
        try c.bytes(&.{ 0x48, 0xbf }); // mov rdi, vm
        try c.word(@intFromPtr(c.vm));
        try c.callOut(@intFromPtr(&fibers.poll));
        try c.regs.site(c.a, &c.out, .load, true);
        c.patch(on, c.out.items.len);
    }
    /// a jump whose target is not known yet: where its four bytes are
    fn jump(c: *Compiler, op: []const u8) Failed!usize {
        try c.bytes(op);
        const at = c.out.items.len;
        try c.imm32(0);
        return at;
    }
    fn patch(c: *Compiler, at: usize, to: usize) void {
        const rel: i32 = @intCast(@as(i64, @intCast(to)) - @as(i64, @intCast(at + 4)));
        std.mem.writeInt(i32, c.out.items[at..][0..4], rel, .little);
    }
    /// a jump back makes a loop
    fn loopBack(c: *Compiler, at: usize, to: usize) Failed!void {
        if (to < at) try c.regs.loops.append(c.a, .{ to, at + 4 });
    }
    fn bail(c: *Compiler, op: []const u8) Failed!void {
        try c.bails.append(c.a, try c.jump(op));
    }

    // ---- which words ----

    fn primOf(c: *Compiler, w: *const Word) ?Prim {
        if (w.impl != .prim) return null;
        for (prim_names) |p| if (c.vm.kernel.words.get(p[0]) == w) return p[1];
        return null;
    }

    fn depend(c: *Compiler, w: *const Word) Failed!void {
        for (c.deps.items) |d| if (d.word == w) return;
        try c.deps.append(c.a, .{ .word = w, .impl = implOf(w) });
    }

    /// The job for a word given arguments of these kinds, new or not.
    fn job(c: *Compiler, w: *Word, nin: u32, in: Kinds) Failed!usize {
        for (c.jobs.items, 0..) |j, i| if (j.word == w and j.in == in and j.root == null) return i;
        if (c.jobs.items.len == max_units or w.impl != .code) return error.No;
        const effect = try c.arity(w);
        if (effect.in != nin) return error.No;
        try c.depend(w);
        // the first guess at what it leaves: flags it says it does, and else decimals
        // if it is given one or writes one
        const decimals = writesDecimal(w.impl.code) or for (0..nin) |i| {
            if (tyAt(in, i) == .float) break true;
        } else false;
        const ratios = c.writesRatio(w.impl.code) or for (0..nin) |i| {
            if (tyAt(in, i) == .ratio) break true;
        } else false;
        var likely: Kinds = 0;
        for (0..effect.out) |i| {
            const flag = if (w.sig) |s| s.out[i] == .kind and s.out[i].kind == .bool else false;
            const text = if (w.sig) |s| s.out[i] == .kind and s.out[i].kind == .str else i + 1 == effect.out and c.leavesText(w.impl.code, 0);
            likely = with(likely, i, if (flag) .flag else if (text) .str else if (decimals) .float else if (ratios) .ratio else .num);
        }
        try c.jobs.append(c.a, .{ .word = w, .code = w.impl.code, .nin = nin, .in = in, .nout = effect.out, .out = likely });
        return c.jobs.items.len - 1;
    }

    fn writesRatio(c: *Compiler, code: *const Code) bool {
        for (code.ops) |op| switch (op) {
            .push => |v| if (v == .rat) return true,
            .call => |w| {
                if (c.primOf(w) == .ratio) return true;
                if (constantOf(w)) |values| for (values) |v| if (v == .rat) return true;
            },
            else => {},
        };
        return false;
    }

    fn arity(c: *Compiler, w: *Word) Failed!struct { in: u32, out: u32 } {
        const n: struct { usize, usize } = if (w.sig) |s| .{ s.in.len, s.out.len } else switch (try types.infer(c.vm, c.a, w)) {
            .effect => |e| .{ e.in.len, e.out.len },
            else => return error.No,
        };
        if (n[0] > max_slots or n[1] > max_slots) return error.No;
        return .{ .in = @intCast(n[0]), .out = @intCast(n[1]) };
    }

    // ---- one body ----

    const Body = struct {
        /// what is known at each op that is jumped to, and where its code is
        shapes: []?Shape,
        places: []usize,
        jumps: std.ArrayList(struct { at: usize, op: usize }) = .empty,
        /// the kind of each local once it has one
        local_known: u32 = 0,
        local_flags: Kinds = 0,
        local_box: [max_names]u8 = @splat(0),
        nlocals: u32,
        /// words of the frame: those known at the start, and then the hidden ones
        frame: u32,
        /// where the frame's size is written, to be filled in at the end
        sizes: std.ArrayList(usize) = .empty,
        root: ?*const Root,
        now: ?Shape,
        max: u32 = 0,
        /// how deep we are in words put in place
        inlined: u32 = 0,
    };

    /// Join what is known here with what is known at op `i`.
    fn meet(b: *Body, i: usize, s: Shape) Failed!void {
        if (b.shapes[i]) |*t| {
            const live = lowest(s.depth);
            if (t.nmarks != s.nmarks or !std.mem.eql(u32, t.marks[0..s.nmarks], s.marks[0..s.nmarks])) return error.No;
            if (t.depth != s.depth or (t.kinds ^ s.kinds) & live != 0) return error.No;
            if (!std.mem.eql(u8, t.boxes[0..s.depth], s.boxes[0..s.depth])) return error.No;
            // backwards, the code there is already made: it must ask no more than we have
            if (b.places[i] != std.math.maxInt(usize)) {
                if (t.set & ~s.set != 0) return error.No;
            } else t.set &= s.set;
        } else {
            if (b.places[i] != std.math.maxInt(usize)) return error.No;
            b.shapes[i] = s;
        }
    }

    fn push(b: *Body, ty: Ty) Failed!u32 {
        const s = &b.now.?;
        if (s.depth == max_slots) return error.No;
        const d = s.depth;
        s.kinds = with(s.kinds, d, ty);
        s.boxes[d] = 0;
        s.depth += 1;
        b.max = @max(b.max, s.depth);
        return d;
    }

    /// The top slot is taken: where it is, and what kind it holds.
    fn pop(b: *Body) Failed!Item {
        const s = &b.now.?;
        if (s.depth == 0) return error.No;
        s.depth -= 1;
        return .{ .d = s.depth, .ty = tyAt(s.kinds, s.depth), .box = s.boxes[s.depth] };
    }

    const Item = struct { d: u32, ty: Ty, box: u8 };

    /// A value, and not a box.
    fn popValue(b: *Body) Failed!Item {
        const x = try pop(b);
        if (x.box != 0) return error.No;
        return x;
    }

    /// Put back what was taken, in another place perhaps: the same kind, or box.
    fn again(b: *Body, x: Item) Failed!u32 {
        const d = try push(b, x.ty);
        b.now.?.boxes[d] = x.box;
        return d;
    }

    /// Copy what is in one slot to another.
    fn move(c: *Compiler, from: u32, to: u32) Failed!void {
        try c.load(from);
        try c.store(to);
    }

    /// Call an exact operation on two numbers, its result at slot `d`. For `make` the
    /// two are the parts of one.
    fn callExact(c: *Compiler, op: Exact, x: Item, y: Item, d: u32) Failed!void {
        try c.site(.store);
        // into rdi, rsi and rdx, rcx: the halves of a ratio, or a whole number over 1
        if (x.ty == .ratio) {
            try c.slot(&.{ 0x48, 0x63, 0xbb }, x.d); // movsxd rdi, [x]
            try c.bytes(&.{ 0x48, 0x63, 0xb3 }); // movsxd rsi, [x+4]
            try c.imm32(@as(i64, x.d) * 8 + 4);
            try c.regs.pin(c.a, x.d);
        } else {
            try c.slot(&.{ 0x48, 0x8b, 0xbb }, x.d);
            try c.bytes(&.{ 0x48, 0xc7, 0xc6, 1, 0, 0, 0 });
        }
        if (y.ty == .ratio) {
            try c.slot(&.{ 0x48, 0x63, 0x93 }, y.d); // movsxd rdx, [y]
            try c.bytes(&.{ 0x48, 0x63, 0x8b }); // movsxd rcx, [y+4]
            try c.imm32(@as(i64, y.d) * 8 + 4);
            try c.regs.pin(c.a, y.d);
        } else {
            try c.slot(&.{ 0x48, 0x8b, 0x93 }, y.d);
            try c.bytes(&.{ 0x48, 0xc7, 0xc1, 1, 0, 0, 0 });
        }
        try c.slot(&.{ 0x4c, 0x8d, 0x83 }, d); // lea r8, [rbx+d]
        try c.callZig(switch (op) {
            inline else => |tag| @intFromPtr(exact(tag)),
        });
    }

    /// Call one of `Text` on what is in slot `x`, its result at slot `d`.
    fn callText(c: *Compiler, f: anytype, x: Item, second: union(enum) { slot: u32, number: u8 }, d: u32) Failed!void {
        try c.site(.store);
        try c.slot(&.{ 0x48, 0x8b, 0xbb }, x.d); // mov rdi, [x]
        switch (second) {
            .slot => |y| try c.slot(&.{ 0x48, 0x8b, 0xb3 }, y), // mov rsi, [y]
            .number => |n| try c.bytes(&.{ 0xbe, n, 0, 0, 0 }), // mov esi, n
        }
        try c.slot(&.{ 0x48, 0x8d, 0x93 }, d); // lea rdx, [rbx+d]
        try c.bytes(&.{ 0x48, 0xb9 }); // mov rcx, vm
        try c.word(@intFromPtr(c.vm));
        try c.callZig(@intFromPtr(f));
    }

    /// Call a function of ours whose arguments are in place, and give up if it says so.
    fn callZig(c: *Compiler, address: usize) Failed!void {
        try c.callOut(address);
        try c.site(.load);
        c.regs.calls_ours = true;
    }

    fn callOut(c: *Compiler, address: usize) Failed!void {
        // the machine stack, set as Zig expects it, and as it was afterwards
        try c.bytes(&.{ 0x54, 0xff, 0x34, 0x24, 0x48, 0x83, 0xe4, 0xf0 }); // push rsp; push [rsp]; and rsp, -16
        try c.constant(@bitCast(@as(u64, address)));
        try c.bytes(&.{ 0xff, 0xd0, 0x48, 0x8b, 0x64, 0x24, 0x08, 0x48, 0x85, 0xc0 }); // call rax; mov rsp; test rax, rax
        try c.bail(&.{ 0x0f, 0x85 }); // jnz
    }

    /// A whole number.
    fn popNum(b: *Body) Failed!u32 {
        const x = try popValue(b);
        if (x.ty != .num) return error.No;
        return x.d;
    }

    /// Put a number in a floating register (0 or 1), made a decimal if it is whole.
    fn float(c: *Compiler, x: Item, register: u8) Failed!void {
        const modrm: u8 = 0x83 | register << 3;
        if (x.ty == .float)
            try c.slot(&.{ 0xf2, 0x0f, 0x10, modrm }, x.d) // movsd
        else
            try c.slot(&.{ 0xf2, 0x48, 0x0f, 0x2a, modrm }, x.d); // cvtsi2sd
    }

    fn floatArithmetic(c: *Compiler, b: *Body, p: Prim, x: Item, y: Item) Failed!void {
        try c.float(x, 0);
        try c.float(y, 1);
        // by nothing is an error, which the interpreter reports; by NaN is not
        if (p == .div) {
            try c.bytes(&.{ 0x66, 0x0f, 0x57, 0xd2, 0x66, 0x0f, 0x2e, 0xca, 0x7a, 0x06 }); // xorpd; ucomisd; jp over
            try c.bail(&.{ 0x0f, 0x84 }); // jz
        }
        try c.bytes(&.{ 0xf2, 0x0f, switch (p) {
            .add => 0x58,
            .sub => 0x5c,
            .mul => 0x59,
            else => 0x5e,
        }, 0xc1 });
        try c.slot(&.{ 0xf2, 0x0f, 0x11, 0x83 }, try push(b, .float)); // movsd [rbx+d], xmm0
    }

    fn load(c: *Compiler, d: u32) Failed!void { // mov rax, [rbx+d]
        try c.slot(&.{ 0x48, 0x8b, 0x83 }, d);
    }
    fn store(c: *Compiler, d: u32) Failed!void { // mov [rbx+d], rax
        try c.slot(&.{ 0x48, 0x89, 0x83 }, d);
    }
    fn loadLocal(c: *Compiler, i: u32) Failed!void { // mov rax, [rsp+i]
        try c.slot(&.{ 0x48, 0x8b, 0x84, 0x24 }, i);
    }
    fn storeLocal(c: *Compiler, i: u32) Failed!void { // mov [rsp+i], rax
        try c.slot(&.{ 0x48, 0x89, 0x84, 0x24 }, i);
    }
    fn constant(c: *Compiler, x: i64) Failed!void { // mov rax, x
        try c.bytes(&.{ 0x48, 0xb8 });
        var buf: [8]u8 = undefined;
        std.mem.writeInt(i64, &buf, x, .little);
        try c.bytes(&buf);
    }

    fn prim(c: *Compiler, b: *Body, p: Prim) Failed!void {
        switch (p) {
            .add, .sub, .mul, .div => {
                const y = try popValue(b);
                const x = try popValue(b);
                for ([_]Ty{ x.ty, y.ty }) |t| if (t == .flag or t == .str) return error.No;
                if (x.ty == .ratio or y.ty == .ratio) {
                    if (x.ty == .float or y.ty == .float) return error.No;
                    const d = try push(b, .ratio);
                    return c.callExact(switch (p) {
                        .add => .add,
                        .sub => .sub,
                        .mul => .mul,
                        else => .div,
                    }, x, y, d);
                }
                if (x.ty == .float or y.ty == .float) return c.floatArithmetic(b, p, x, y);
                try c.load(x.d);
                if (p == .div) return c.divide(b, p, y.d);
                try c.slot(switch (p) {
                    .add => &.{ 0x48, 0x03, 0x83 },
                    .sub => &.{ 0x48, 0x2b, 0x83 },
                    else => &.{ 0x48, 0x0f, 0xaf, 0x83 },
                }, y.d);
                try c.bail(&.{ 0x0f, 0x80 }); // jo
                try c.store(try push(b, .num));
            },
            .mod => {
                const y = try popNum(b);
                const x = try popNum(b);
                try c.load(x);
                try c.divide(b, p, y);
            },
            .eq, .lt => {
                const y = try popValue(b);
                const x = try popValue(b);
                if (x.ty == .ratio or y.ty == .ratio) {
                    // with a whole number or another ratio, which is over 1 or not
                    for ([_]Ty{ x.ty, y.ty }) |t| if (t != .ratio and t != .num) return error.No;
                    const d = try push(b, .flag);
                    if (p == .lt) return c.callExact(.lt, x, y, d);
                    // in lowest terms, equal numbers are written the same
                    if (x.ty == y.ty) {
                        try c.load(x.d);
                        try c.slot(&.{ 0x48, 0x3b, 0x83 }, y.d); // cmp rax, [y]
                        try c.bytes(&.{ 0x0f, 0x94, 0xc0 }); // sete al
                    } else {
                        const r = if (x.ty == .ratio) x else y;
                        const n = if (x.ty == .ratio) y else x;
                        try c.slot(&.{ 0x48, 0x63, 0x83 }, r.d); // movsxd rax, [r]
                        try c.slot(&.{ 0x48, 0x3b, 0x83 }, n.d); // cmp rax, [n]
                        try c.bytes(&.{ 0x0f, 0x94, 0xc1, 0x83, 0xbb }); // sete cl; cmp dword [r+4], 1
                        try c.imm32(@as(i64, r.d) * 8 + 4);
                        try c.regs.pin(c.a, r.d);
                        try c.bytes(&.{ 0x01, 0x0f, 0x94, 0xc0, 0x20, 0xc8 }); // sete al; and al, cl
                    }
                    try c.bytes(&.{ 0x0f, 0xb6, 0xc0 }); // movzx
                    return c.store(d);
                }
                // a whole number and a decimal are compared exactly, which is left to the
                // interpreter; a number and a flag are never equal, and have no order
                if (x.ty != y.ty or (p == .lt and x.ty == .flag)) return error.No;
                if (x.ty == .str) return c.callText(if (p == .eq) &Text.same else &Text.less, x, .{ .slot = y.d }, try push(b, .flag));
                if (x.ty == .float) {
                    try c.float(x, 0);
                    try c.float(y, 1);
                    // unordered, as with NaN, is neither equal nor less
                    if (p == .eq)
                        try c.bytes(&.{ 0x66, 0x0f, 0x2e, 0xc1, 0x0f, 0x94, 0xc0, 0x0f, 0x9b, 0xc1, 0x20, 0xc8 }) // sete, setnp
                    else
                        try c.bytes(&.{ 0x66, 0x0f, 0x2e, 0xc8, 0x0f, 0x97, 0xc0 }); // y above x
                } else {
                    try c.load(x.d);
                    try c.slot(&.{ 0x48, 0x3b, 0x83 }, y.d); // cmp rax, [y]
                    try c.bytes(&.{ 0x0f, if (p == .eq) 0x94 else 0x9c, 0xc0 }); // sete/setl al
                }
                try c.bytes(&.{ 0x0f, 0xb6, 0xc0 }); // movzx
                try c.store(try push(b, .flag));
            },
            .@"and", .@"or" => {
                const y = try popValue(b);
                const x = try popValue(b);
                if (x.ty != y.ty or (x.ty != .num and x.ty != .flag)) return error.No;
                try c.load(x.d);
                try c.slot(if (p == .@"and") &.{ 0x48, 0x23, 0x83 } else &.{ 0x48, 0x0b, 0x83 }, y.d);
                try c.store(try push(b, x.ty));
            },
            .not => {
                const x = try popValue(b);
                if (x.ty != .num and x.ty != .flag) return error.No;
                try c.load(x.d);
                if (x.ty == .flag) try c.bytes(&.{ 0x48, 0x83, 0xf0, 0x01 }) // xor rax, 1
                else try c.bytes(&.{ 0x48, 0xf7, 0xd0 }); // not rax
                try c.store(try push(b, x.ty));
            },
            .mark => {
                const s = &b.now.?;
                if (s.nmarks == s.marks.len) return error.No;
                s.marks[s.nmarks] = s.depth;
                s.nmarks += 1;
            },
            .one => {
                const s = &b.now.?;
                if (s.nmarks == 0 or s.depth != s.marks[s.nmarks - 1] + 1) return error.No;
                s.nmarks -= 1;
            },
            .build => try c.build(b),
            .ratio => {
                const y = try popValue(b);
                const x = try popValue(b);
                if (x.ty != .num or y.ty != .num) return error.No;
                const d = try push(b, .ratio);
                try c.callExact(.make, x, y, d);
            },
            .dup => {
                const x = try pop(b);
                _ = try again(b, x);
                try c.move(x.d, try again(b, x));
            },
            .drop => {
                const x = try pop(b);
                // what is never walked never runs its quotations, nor finds their errors
                if (c.stream(x.box)) |s| if (s.stages.len != 0) return error.No;
            },
            .swap => {
                const y = try pop(b);
                const x = try pop(b);
                try c.load(x.d);
                try c.slot(&.{ 0x48, 0x8b, 0x8b }, y.d);
                try c.store(y.d);
                try c.slot(&.{ 0x48, 0x89, 0x8b }, x.d); // mov [x], rcx
                _ = try again(b, y);
                _ = try again(b, x);
            },
            .curry => {
                const q = try c.popQuote(b);
                const x = try popValue(b);
                const at = try hidden(b);
                try c.load(x.d);
                try c.storeLocal(at);
                const caps = try c.a.alloc(Cap, q.caps.len + 1);
                caps[0] = .{ .local = at, .ty = x.ty };
                @memcpy(caps[1..], q.caps);
                try c.pushObject(b, .{ .quote = .{ .code = q.code, .caps = caps } });
            },
            .length => {
                const x = try pop(b);
                if (c.mem(x.box)) |m| {
                    try c.loadLocal(m.len);
                    return c.store(try push(b, .num));
                }
                if (x.box == 0 and x.ty == .str) {
                    try c.load(x.d);
                    try c.bytes(&.{ 0x48, 0x8b, 0x40, @offsetOf(Head, "len") }); // mov rax, [rax+len]
                    return c.store(try push(b, .num));
                }
                const s = c.stream(x.box) orelse return error.No;
                try c.loop(b, s, null);
            },
            .true, .false => {
                try c.constant(@intFromBool(p == .true));
                try c.store(try push(b, .flag));
            },
            .concat => {
                const y = try popValue(b);
                const x = try popValue(b);
                if (x.ty != .str or y.ty != .str) return error.No;
                try c.callText(&Text.join, x, .{ .slot = y.d }, try push(b, .str));
            },
            .str => {
                const x = try popValue(b);
                try c.callText(&Text.write, x, .{ .number = @intFromEnum(x.ty) }, try push(b, .str));
            },
            .upper, .lower => {
                const x = try popValue(b);
                if (x.ty != .str) return error.No;
                try c.callText(&Text.upper, x, .{ .number = @intFromBool(p == .lower) }, try push(b, .str));
            },
            .get => try c.getItem(b),
            .set => try c.setItem(b),
            .new => try c.newBuffer(b),
            .over => {
                const y = try pop(b);
                const x = try pop(b);
                _ = try again(b, x);
                _ = try again(b, y);
                try c.move(x.d, try again(b, x));
            },
            .fetch => {
                const cell = try c.cellOf(b, (try pop(b)).box);
                try c.loadLocal(cell.local);
                try c.store(try push(b, cell.ty));
            },
            .store => {
                const cell = try c.cellOf(b, (try pop(b)).box);
                const x = try popValue(b);
                if (x.ty != cell.ty) return error.No;
                try c.load(x.d);
                try c.storeLocal(cell.local);
            },
            // only where `newCell` takes it
            .box => return error.No,
        }
    }

    /// The dividend is in rax: divide it by the slot `y`.
    fn divide(c: *Compiler, b: *Body, p: Prim, y: u32) Failed!void {
        try c.slot(&.{ 0x48, 0x8b, 0x8b }, y); // mov rcx, [y]
        try c.bytes(&.{ 0x48, 0x85, 0xc9 }); // test rcx, rcx
        try c.bail(&.{ 0x0f, 0x84 }); // jz
        try c.bytes(&.{ 0x48, 0x83, 0xf9, 0xff }); // cmp rcx, -1
        const ordinary = try c.jump(&.{ 0x0f, 0x85 }); // jnz
        // by -1, which `idiv` cannot do for the smallest number
        if (p == .div) {
            try c.bytes(&.{ 0x48, 0xf7, 0xd8 }); // neg rax
            try c.bail(&.{ 0x0f, 0x80 });
        } else try c.bytes(&.{ 0x31, 0xc0 }); // xor eax, eax
        const done = try c.jump(&.{0xe9});
        c.patch(ordinary, c.out.items.len);
        try c.bytes(&.{ 0x48, 0x99, 0x48, 0xf7, 0xf9 }); // cqo; idiv rcx
        if (p == .mod) try c.bytes(&.{ 0x48, 0x89, 0xd0 }); // mov rax, rdx
        c.patch(done, c.out.items.len);
        try c.store(try push(b, .num));
    }

    // ---- buffers ----

    fn mem(c: *const Compiler, ref: u8) ?Mem {
        if (ref < first_object) return null;
        return switch (c.objects.items[ref - first_object]) {
            .mem => |m| m,
            else => null,
        };
    }

    /// The local a box is in: an argument's, or one the word made.
    fn cellOf(c: *const Compiler, b: *const Body, ref: u8) Failed!Cell {
        if (ref == 0) return error.No;
        if (ref < first_object) return .{ .local = b.nlocals + ref - 1, .ty = tyAt(b.root.?.cell_flags, ref - 1) };
        return switch (c.objects.items[ref - first_object]) {
            .cell => |cell| cell,
            else => error.No,
        };
    }

    /// `<box>` in a word, at `at`. Not in a loop, where each turn would make another.
    fn newCell(c: *Compiler, b: *Body, ops: []const vm_mod.Op, at: usize) Failed!void {
        if (b.root) |r| if (r.region) return error.No;
        for (ops[at..], at..) |op, j| switch (op) {
            .back => |n| if (j + 1 - n <= at) return error.No,
            .for_back => |x| if (j + 1 - x.back <= at) return error.No,
            else => {},
        };
        const x = try popValue(b);
        const local_ = try hidden(b);
        try c.load(x.d);
        try c.storeLocal(local_);
        try c.pushObject(b, .{ .cell = .{ .local = local_, .ty = x.ty } });
    }

    fn popMem(c: *Compiler, b: *Body) Failed!Mem {
        return c.mem((try pop(b)).box) orelse error.No;
    }

    /// Leave the index in rax, having given up unless the buffer has such an item.
    fn bounded(c: *Compiler, m: Mem, i: u32) Failed!void {
        try c.load(i);
        try c.slot(&.{ 0x48, 0x3b, 0x84, 0x24 }, m.len); // cmp rax, len
        try c.bail(&.{ 0x0f, 0x83 }); // jae: and so is one below 0
    }

    fn getItem(c: *Compiler, b: *Body) Failed!void {
        const i = try popNum(b);
        const m = try c.popMem(b);
        try c.bounded(m, i);
        try c.slot(&.{ 0x48, 0x8b, 0x8c, 0x24 }, m.ptr); // mov rcx, ptr
        try c.bytes(switch (m.elem) {
            .i8 => &.{ 0x48, 0x0f, 0xbe, 0x04, 0x01 },
            .u4, .u7, .u8 => &.{ 0x0f, 0xb6, 0x04, 0x01 },
            .i16 => &.{ 0x48, 0x0f, 0xbf, 0x04, 0x41 },
            .u16 => &.{ 0x0f, 0xb7, 0x04, 0x41 },
            .i32 => &.{ 0x48, 0x63, 0x04, 0x81 },
            .u32 => &.{ 0x8b, 0x04, 0x81 },
            .i64, .u64, .f64 => &.{ 0x48, 0x8b, 0x04, 0xc1 },
            // cvtss2sd xmm0; movq rax, xmm0
            .f32 => &.{ 0xf3, 0x0f, 0x5a, 0x04, 0x81, 0x66, 0x48, 0x0f, 0x7e, 0xc0 },
            else => return error.No,
        });
        try c.store(try push(b, if (m.elem == .f32 or m.elem == .f64) .float else .num));
    }

    fn setItem(c: *Compiler, b: *Body) Failed!void {
        const x = try popValue(b);
        const i = try popNum(b);
        const m = try c.popMem(b);
        if (!m.mutable) return error.No;
        const width = arrays.Array.width(m.elem);
        // [rcx + rax * width]
        const sib: u8 = switch (width) {
            1 => 0x01,
            2 => 0x41,
            4 => 0x81,
            else => 0xc1,
        };
        if (m.outside) {
            try c.site(.store);
            try c.bounded(m, i);
            try c.slot(&.{ 0x48, 0x8b, 0x8c, 0x24 }, m.ptr);
            try c.bytes(&.{ 0x48, 0x8d, 0x3c, sib }); // lea rdi
            try c.bytes(&.{ 0xbe, @intCast(width), 0, 0, 0 }); // mov esi, width
            try c.callZig(@intFromPtr(&remember));
        }
        try c.load(x.d);
        if (m.elem == .f32) {
            if (x.ty != .float) return error.No;
            // finite and too large is out of range: compare without the signs
            const largest: u64 = @as(u64, @bitCast(@as(f64, std.math.floatMax(f32)))) << 1;
            try c.bytes(&.{ 0x48, 0x89, 0xc1, 0x48, 0xd1, 0xe1, 0x48, 0xba }); // mov rcx, rax; shl rcx; mov rdx,
            try c.word(largest);
            try c.bytes(&.{ 0x48, 0x39, 0xd1 }); // cmp rcx, rdx
            const fits = try c.jump(&.{ 0x0f, 0x86 }); // jbe
            try c.bytes(&.{ 0x48, 0xba });
            try c.word(@as(u64, @bitCast(std.math.inf(f64))) << 1);
            try c.bytes(&.{ 0x48, 0x39, 0xd1 });
            try c.bail(&.{ 0x0f, 0x82 }); // jb
            c.patch(fits, c.out.items.len);
        } else try c.check(m.elem, x.ty);
        try c.bytes(&.{ 0x48, 0x89, 0xc2 }); // mov rdx, rax
        try c.bounded(m, i);
        try c.slot(&.{ 0x48, 0x8b, 0x8c, 0x24 }, m.ptr);
        if (m.elem == .f32) {
            // movq xmm0, rdx; cvtsd2ss; movss
            try c.bytes(&.{ 0x66, 0x48, 0x0f, 0x6e, 0xc2, 0xf2, 0x0f, 0x5a, 0xc0, 0xf3, 0x0f, 0x11, 0x04, 0x81 });
            return;
        }
        try c.bytes(switch (width) {
            1 => &.{0x88},
            2 => &.{ 0x66, 0x89 },
            4 => &.{0x89},
            else => &.{ 0x48, 0x89 },
        });
        try c.bytes(&.{ 0x14, sib });
    }

    fn word(c: *Compiler, x: u64) Failed!void {
        var buf: [8]u8 = undefined;
        std.mem.writeInt(u64, &buf, x, .little);
        try c.bytes(&buf);
    }

    fn newBuffer(c: *Compiler, b: *Body) Failed!void {
        const kind = try pop(b);
        if (kind.box < first_object) return error.No;
        const elem = switch (c.objects.items[kind.box - first_object]) {
            .elem => |e| e,
            else => return error.No,
        };
        c.scratch = true;
        const n = try popNum(b);
        const at = try hidden(b);
        const len = try hidden(b);
        try c.site(.store);
        try c.slot(&.{ 0x48, 0x8b, 0xbb }, n); // mov rdi, n
        try c.bytes(&.{ 0xbe, @intCast(arrays.Array.width(elem)), 0, 0, 0 }); // mov esi, width
        try c.slot(&.{ 0x48, 0x8d, 0x94, 0x24 }, at); // lea rdx, [rsp+at]
        try c.callZig(@intFromPtr(&allocate));
        try c.pushObject(b, .{ .mem = .{ .elem = elem, .ptr = at, .len = len, .mutable = true, .outside = false } });
    }

    /// A name given a buffer holds its address: the same buffer, not a copy of it.
    fn setMem(c: *Compiler, b: *Body, k: u32, m: Mem) Failed!void {
        if (b.root != null and b.root.?.region) return error.No;
        const bit = @as(u32, 1) << @intCast(k);
        if (b.local_known & bit == 0) {
            b.local_known |= bit;
            var own = m;
            own.ptr = try hidden(b);
            own.len = try hidden(b);
            b.local_box[k] = try c.object(.{ .mem = own });
        }
        const own = c.mem(b.local_box[k]) orelse return error.No;
        if (own.elem != m.elem or own.mutable != m.mutable or own.outside != m.outside) return error.No;
        // what the stack still holds of this name must not change under it
        const now = b.now.?;
        for (now.boxes[0..now.depth]) |ref| if (ref == b.local_box[k]) return error.No;
        try c.loadLocal(m.ptr);
        try c.storeLocal(own.ptr);
        try c.loadLocal(m.len);
        try c.storeLocal(own.len);
        b.now.?.set |= bit;
    }

    // ---- structs ----

    /// `mark>struct`: the fields go into locals, checked as the struct would check them.
    fn build(c: *Compiler, b: *Body) Failed!void {
        const top = try pop(b);
        if (top.box < first_object) return error.No;
        const of = switch (c.objects.items[top.box - first_object]) {
            .spec => |r| r,
            else => return error.No,
        };
        const t = of.type;
        const s = &b.now.?;
        if (s.nmarks == 0 or t.is_union or t.fields.len > 12) return error.No;
        s.nmarks -= 1;
        const from = s.marks[s.nmarks];
        if (s.depth < from) return error.No;
        const given = s.depth - from;
        const named = of.values.len > 0 or given == 0;
        if (given != if (named) of.values.len else t.fields.len) return error.No;
        const fields = try c.a.alloc(Cap, t.fields.len);
        for (fields, 0..) |*field, i| {
            const at: ?usize = if (!named) i else for (of.values, 0..) |o, j| {
                if (o.int == i) break j;
            } else null;
            var ty: Ty = undefined;
            if (at) |j| {
                const slot_at = from + @as(u32, @intCast(j));
                if (s.boxes[slot_at] != 0) return error.No;
                ty = tyAt(s.kinds, slot_at);
                try c.load(slot_at);
            } else {
                const d = (if (i < t.defaults.len) t.defaults[i] else null) orelse return error.No;
                ty = tyOf(d) orelse return error.No;
                try c.constant(raw(d, ty).?);
            }
            try c.check(t.kinds[i], ty);
            field.* = .{ .local = try hidden(b), .ty = ty };
            try c.storeLocal(field.local);
        }
        s.depth = from;
        try c.pushObject(b, .{ .record = .{ .type = t, .fields = fields } });
    }

    /// May a field of this kind hold what is in rax, of kind `ty`?
    fn check(c: *Compiler, k: records.FieldKind, ty: Ty) Failed!void {
        switch (k) {
            .any => {},
            .r64, .r128 => if (ty != .ratio) return error.No,
            .num => if (ty == .flag or ty == .str) return error.No,
            .str => if (ty != .str) return error.No,
            .bool => if (ty != .flag) return error.No,
            .f64 => if (ty != .float) return error.No,
            .i64 => if (ty != .num) return error.No,
            .u64 => {
                if (ty != .num) return error.No;
                try c.bytes(&.{ 0x48, 0x85, 0xc0 }); // test rax, rax
                try c.bail(&.{ 0x0f, 0x88 }); // js
            },
            inline .i8, .i16, .i32, .u4, .u7, .u8, .u16, .u32 => |tag| {
                if (ty != .num) return error.No;
                const T = @Int(if (@tagName(tag)[0] == 'i') .signed else .unsigned, std.fmt.parseInt(u16, @tagName(tag)[1..], 10) catch unreachable);
                for ([_]i64{ std.math.minInt(T), std.math.maxInt(T) }, [_]u8{ 0x8c, 0x8f }) |bound, outside| {
                    try c.bytes(&.{ 0x48, 0xb9 }); // mov rcx, bound
                    var buf: [8]u8 = undefined;
                    std.mem.writeInt(i64, &buf, bound, .little);
                    try c.bytes(&buf);
                    try c.bytes(&.{ 0x48, 0x39, 0xc8 }); // cmp rax, rcx
                    try c.bail(&.{ 0x0f, outside }); // jl, jg
                }
            },
            else => return error.No,
        }
    }

    fn built(c: *const Compiler, ref: u8) ?Built {
        if (ref < first_object) return null;
        return switch (c.objects.items[ref - first_object]) {
            .record => |r| r,
            else => null,
        };
    }

    /// The fields copied to other locals: a value of its own, whatever happens to the first.
    fn copy(c: *Compiler, r: Built, to: []const Cap) Failed!void {
        for (r.fields, to) |from, dest| {
            try c.loadLocal(from.local);
            try c.storeLocal(dest.local);
        }
    }

    fn fresh(c: *Compiler, b: *Body, r: Built) Failed!Built {
        const fields = try c.a.alloc(Cap, r.fields.len);
        for (fields, r.fields) |*f, x| f.* = .{ .local = try hidden(b), .ty = x.ty };
        return .{ .type = r.type, .fields = fields };
    }

    /// `.field`: which field it reads, if that is all `w` does.
    fn reads(c: *Compiler, w: *const Word) ?[]const u8 {
        if (w.impl != .code) return null;
        const ops = w.impl.code.ops;
        if (ops.len != 2 or ops[0] != .push or ops[0].push != .kw or ops[1] != .call) return null;
        return if (ops[1].call == c.vm.kernel.words.get("field")) ops[0].push.kw else null;
    }

    // ---- quotations and vectors ----

    fn object(c: *Compiler, o: Object) Failed!u8 {
        if (c.objects.items.len == 255 - first_object) return error.No;
        try c.objects.append(c.a, o);
        return @intCast(first_object + c.objects.items.len - 1);
    }
    fn stream(c: *const Compiler, ref: u8) ?Stream {
        if (ref < first_object) return null;
        return switch (c.objects.items[ref - first_object]) {
            .stream => |s| s,
            else => null,
        };
    }
    fn popStream(c: *Compiler, b: *Body) Failed!Stream {
        const x = try pop(b);
        return c.stream(x.box) orelse error.No;
    }
    fn popQuote(c: *Compiler, b: *Body) Failed!Quote {
        const x = try pop(b);
        if (x.box < first_object) return error.No;
        return switch (c.objects.items[x.box - first_object]) {
            .quote => |q| q,
            else => error.No,
        };
    }
    /// A slot that stands for an object: nothing is in it when the code runs.
    fn pushObject(c: *Compiler, b: *Body, o: Object) Failed!void {
        const d = try push(b, .num);
        b.now.?.boxes[d] = try c.object(o);
    }

    fn hidden(b: *Body) Failed!u32 {
        const known = if (b.root) |r| (if (r.region) 2 * b.nlocals + r.ncells else b.nlocals + r.ncells + 2 * r.nvec) else b.nlocals;
        if (b.frame - known == max_hidden) return error.No;
        b.frame += 1;
        return b.frame - 1;
    }

    /// The library word that walks a vector, if `w` is still that.
    fn walker(w: *const Word) ?Bulk {
        if (w.impl != .code or w.jit != .bulk or w.jit.bulk.code != w.impl.code) return null;
        return w.jit.bulk.kind;
    }

    fn walks(c: *Compiler, code: *const Code, deep: u32) bool {
        if (deep == 6) return false;
        for (code.ops) |op| switch (op) {
            .call => |w| {
                if (walker(w) != null or c.primOf(w) == .length) return true;
                if (w.impl == .code and w.impl.code != code and c.walks(w.impl.code, deep + 1)) return true;
            },
            else => {},
        };
        return false;
    }

    /// does the word go round, over numbers, a vector or itself?
    fn long(c: *Compiler, w: *const Word) bool {
        const code = w.impl.code;
        for (code.ops) |op| if (op == .call and op.call == w) return true;
        return loops(code) or c.walks(code, 0);
    }

    /// Does the body end by making one number of a vector?
    fn consumes(c: *Compiler, code: *const Code, deep: u32) bool {
        if (deep == 6 or code.ops.len == 0) return false;
        const w = switch (code.ops[code.ops.len - 1]) {
            .call => |w| w,
            else => return false,
        };
        if (walker(w)) |kind| return kind == .fold;
        if (c.primOf(w) == .length) return true;
        return w.impl == .code and c.consumes(w.impl.code, deep + 1);
    }

    /// Must `w` be put in place, so that the chain it is part of can be seen whole?
    fn partOfChain(c: *Compiler, b: *const Body, w: *Word) Failed!bool {
        if (w.impl != .code) return false;
        const now = b.now.?;
        const holds = for (now.boxes[0..now.depth]) |ref| {
            if (c.built(ref) != null or c.mem(ref) != null) break true;
        } else false;
        const chain = c.walks(w.impl.code, 0);
        if (!holds and !chain) return false;
        const n = (c.arity(w) catch |e| switch (e) {
            error.No => return chain,
            error.OutOfMemory => return e,
        }).in;
        const s = b.now.?;
        if (s.depth < n) return true;
        for (s.boxes[s.depth - n .. s.depth]) |ref| {
            if (c.built(ref) != null or c.mem(ref) != null) return true;
            if (ref != 0 and chain) return true;
        }
        // one with names of its own cannot be put in place, so is called
        return chain and w.impl.code.nslots == 0 and !c.consumes(w.impl.code, 0);
    }

    fn walk(c: *Compiler, b: *Body, kind: Bulk) Failed!void {
        switch (kind) {
            .iota => {
                const n = try popNum(b);
                const at = try hidden(b);
                try c.load(n);
                // more than a vector may hold is left to the interpreter to refuse
                try c.bytes(&.{ 0x48, 0x3d }); // cmp rax
                try c.imm32(max_items);
                try c.bail(&.{ 0x0f, 0x8f }); // jg
                try c.storeLocal(at);
                try c.pushObject(b, .{ .stream = .{ .source = .{ .count = at }, .stages = &.{} } });
            },
            .map, .filter => {
                const q = try c.popQuote(b);
                const s = try c.popStream(b);
                const stages = try c.a.alloc(Stage, s.stages.len + 1);
                @memcpy(stages[0..s.stages.len], s.stages);
                stages[s.stages.len] = .{ .filter = kind == .filter, .quote = q };
                try c.pushObject(b, .{ .stream = .{ .source = s.source, .stages = stages } });
            },
            .fold => {
                const q = try c.popQuote(b);
                const init = try popValue(b);
                const s = try c.popStream(b);
                try c.loop(b, s, .{ .quote = q, .init = init });
            },
        }
    }

    /// Does the quotation end in a comparison? A first guess, verified like any other.
    fn leavesFlag(c: *Compiler, code: *const Code, deep: u32) bool {
        if (deep == 4 or code.ops.len == 0) return false;
        const w = switch (code.ops[code.ops.len - 1]) {
            .call => |w| w,
            else => return false,
        };
        if (c.primOf(w)) |p| return p == .eq or p == .lt or p == .true or p == .false or (p == .not and code.ops.len > 1 and c.leavesFlag(&.{ .ops = code.ops[0 .. code.ops.len - 1], .nslots = 0 }, deep + 1));
        if (w.sig) |s| return s.out.len == 1 and s.out[0] == .kind and s.out[0].kind == .bool;
        return w.impl == .code and c.leavesFlag(w.impl.code, deep + 1);
    }

    /// Does the body end by making a string? A guess of the same sort.
    fn leavesText(c: *Compiler, code: *const Code, deep: u32) bool {
        if (deep == 4 or code.ops.len == 0) return false;
        const w = switch (code.ops[code.ops.len - 1]) {
            .call => |w| w,
            .push => |v| return v == .str,
            else => return false,
        };
        if (constantOf(w)) |values| return values.len != 0 and values[values.len - 1] == .str;
        if (c.primOf(w)) |p| return p == .concat or p == .str or p == .upper or p == .lower;
        if (w.sig) |s| return s.out.len == 1 and s.out[0] == .kind and s.out[0].kind == .str;
        return w.impl == .code and c.leavesText(w.impl.code, deep + 1);
    }

    /// What a quotation given an `x` probably leaves. Verified like any other guess.
    fn guess(c: *Compiler, code: *const Code, x: Ty) Ty {
        if (c.leavesFlag(code, 0)) return .flag;
        if (c.leavesText(code, 0)) return .str;
        // of a string it makes something else
        if (x == .str and code.ops.len != 0) return if (writesDecimal(code)) .float else .num;
        return if (writesDecimal(code)) .float else if (c.writesRatio(code)) .ratio else x;
    }

    fn writesDecimal(code: *const Code) bool {
        for (code.ops) |op| {
            if (op == .push and op.push == .float) return true;
            if (op == .call) if (constantOf(op.call)) |values| for (values) |v| if (v == .float) return true;
        }
        return false;
    }

    /// The job for a quotation given `n` values of the kinds in `given`.
    fn quotation(c: *Compiler, q: Quote, n: u32, given: Kinds, leaves: Ty) Failed!usize {
        var in = given;
        for (q.caps, n..) |cap, i| {
            if (i >= max_slots) return error.No;
            in = with(in, i, cap.ty);
        }
        const nin: u32 = @intCast(n + q.caps.len);
        if (nin > max_slots) return error.No;
        for (c.jobs.items, 0..) |j, i| if (j.word == null and j.root == null and j.code == q.code and j.nin == nin and j.in == in) return i;
        if (c.jobs.items.len == max_units) return error.No;
        try c.jobs.append(c.a, .{ .word = null, .code = q.code, .nin = nin, .in = in, .nout = 1, .out = @intFromEnum(leaves) });
        return c.jobs.items.len - 1;
    }

    /// Call a quotation whose values are in the slots from `d`, after putting what it
    /// captured above them. Its result is left at `d`.
    fn apply(c: *Compiler, b: *Body, q: Quote, job_at: usize, d: u32, n: u32) Failed!void {
        const top = d + n + @as(u32, @intCast(q.caps.len));
        if (top > max_slots) return error.No;
        b.max = @max(b.max, top);
        for (q.caps, d + n..) |cap, at| {
            try c.loadLocal(cap.local);
            try c.store(@intCast(at));
        }
        try c.site(.store);
        if (d != 0) try c.slot(&.{ 0x48, 0x8d, 0x9b }, d); // lea rbx, [rbx+d]
        try c.calls.append(c.a, .{ .at = try c.jump(&.{0xe8}), .job = job_at });
        if (d != 0) {
            try c.bytes(&.{ 0x48, 0x8d, 0x9b }); // lea rbx, [rbx-d]
            try c.imm32(-@as(i64, d) * 8);
        }
        try c.site(.load);
    }

    fn increment(c: *Compiler, local_at: u32) Failed!void {
        try c.loadLocal(local_at);
        try c.bytes(&.{ 0x48, 0x83, 0xc0, 0x01 }); // add rax, 1
        try c.storeLocal(local_at);
    }

    /// Walk a stream: fold it, or with no quotation count what comes out of it.
    fn loop(c: *Compiler, b: *Body, s: Stream, fold: ?struct { quote: Quote, init: Item }) Failed!void {
        const index = try hidden(b);
        const item = try hidden(b);
        const acc = try hidden(b);
        // free slots, from the first above what stays on the stack
        const d = b.now.?.depth;
        if (d + 2 > max_slots) return error.No;
        b.max = @max(b.max, d + 2);
        var acc_ty: Ty = .num;
        const items: Ty = switch (s.source) {
            .count => .num,
            .array => |a| a.ty,
        };
        // what reaches the fold, found by going through the stages
        var reaching = items;
        for (s.stages) |stage| {
            if (stage.filter) continue;
            const j = try c.quotation(stage.quote, 1, with(0, 0, reaching), c.guess(stage.quote.code, reaching));
            reaching = tyAt(c.jobs.items[j].out, 0);
        }
        // a whole start of a sum of decimals: taken as a decimal, if anything is added
        var seen: ?u32 = null;
        if (fold) |f| {
            acc_ty = f.init.ty;
            if (acc_ty == .num and (reaching == .float or reaching == .ratio) and f.quote.caps.len == 0 and plainSum(c.vm, f.quote.code)) {
                acc_ty = reaching;
                seen = try hidden(b);
                if (reaching == .float) {
                    try c.float(f.init, 0);
                    try c.slot(&.{ 0xf2, 0x0f, 0x11, 0x84, 0x24 }, acc); // movsd [rsp+acc], xmm0
                } else {
                    // over 1, if it fits
                    try c.slot(&.{ 0x48, 0x63, 0x83 }, f.init.d); // movsxd rax, [d]
                    try c.slot(&.{ 0x48, 0x3b, 0x83 }, f.init.d); // cmp rax, [d]
                    try c.bail(&.{ 0x0f, 0x85 }); // jnz
                    try c.bytes(&.{ 0x89, 0xc0, 0x48, 0x0f, 0xba, 0xe8, 0x20 }); // mov eax, eax; bts rax, 32
                    try c.storeLocal(acc);
                }
                try c.constant(0);
                try c.storeLocal(seen.?);
            } else {
                try c.load(f.init.d);
                try c.storeLocal(acc);
            }
        } else {
            try c.constant(0);
            try c.storeLocal(acc);
        }
        try c.constant(0);
        try c.storeLocal(index);

        const top = c.out.items.len;
        const limit = switch (s.source) {
            .count => |n| n,
            .array => |a| a.len,
        };
        try c.loadLocal(index);
        try c.slot(&.{ 0x48, 0x3b, 0x84, 0x24 }, limit); // cmp rax, limit
        const done = try c.jump(&.{ 0x0f, 0x8d }); // jge
        var ty = items;
        switch (s.source) {
            .count => {},
            .array => |a| {
                try c.slot(&.{ 0x48, 0x8b, 0x8c, 0x24 }, a.ptr); // mov rcx, [rsp+ptr]
                try c.bytes(&.{ 0x48, 0x8b, 0x04, 0xc1 }); // mov rax, [rcx+rax*8]
            },
        }
        try c.store(d);

        var skips: std.ArrayList(usize) = .empty;
        for (s.stages) |stage| {
            const j = try c.quotation(stage.quote, 1, with(0, 0, ty), if (stage.filter) .flag else c.guess(stage.quote.code, ty));
            if (stage.filter) {
                try c.load(d);
                try c.storeLocal(item);
            }
            try c.apply(b, stage.quote, j, d, 1);
            const out = tyAt(c.jobs.items[j].out, 0);
            if (stage.filter) {
                if (out != .flag) return error.No;
                try c.load(d);
                try c.bytes(&.{ 0x48, 0x85, 0xc0 }); // test rax, rax
                try skips.append(c.a, try c.jump(&.{ 0x0f, 0x84 })); // jz
                try c.loadLocal(item);
                try c.store(d);
            } else ty = out;
        }
        if (fold) |f| {
            const j = try c.quotation(f.quote, 2, with(with(0, 0, acc_ty), 1, ty), acc_ty);
            try c.load(d);
            try c.store(d + 1);
            try c.loadLocal(acc);
            try c.store(d);
            try c.apply(b, f.quote, j, d, 2);
            // what it leaves is what it is given next
            if (tyAt(c.jobs.items[j].out, 0) != acc_ty) return error.No;
            try c.load(d);
            try c.storeLocal(acc);
            if (seen) |at| {
                try c.constant(1);
                try c.storeLocal(at);
            }
        } else try c.increment(acc);
        for (skips.items) |at| c.patch(at, c.out.items.len);
        try c.increment(index);
        try c.poll();
        const round = try c.jump(&.{0xe9});
        c.patch(round, top);
        try c.loopBack(round, top);
        c.patch(done, c.out.items.len);
        // nothing added: the whole start is what is left, which the interpreter gives
        if (seen) |at| {
            try c.loadLocal(at);
            try c.bytes(&.{ 0x48, 0x85, 0xc0 });
            try c.bail(&.{ 0x0f, 0x84 });
        }
        try c.loadLocal(acc);
        try c.store(try push(b, acc_ty));
    }

    /// Is the body short and made of primitives and words like itself, so that it can be
    /// put in place of a call?
    fn small(c: *Compiler, code: *const Code, deep: u32) bool {
        if (code.nslots != 0 or code.ops.len > 12 or deep == 4) return false;
        for (code.ops) |op| switch (op) {
            // a word that makes a box is compiled as a word, not put in place
            .call => |w| if (c.primOf(w) == .box or c.primOf(w) == null and (w.impl != .code or !c.small(w.impl.code, deep + 1))) return false,
            .push => |v| if (tyAlone(v) == null) return false,
            else => return false,
        };
        return true;
    }

    fn inPlace(c: *Compiler, b: *Body, code: *const Code) Failed!void {
        for (code.ops) |op| switch (op) {
            .push => |v| try c.literal(b, v),
            .call => |w| {
                try c.depend(w);
                if (c.primOf(w)) |p| try c.prim(b, p) else try c.inPlace(b, w.impl.code);
            },
            else => unreachable,
        };
    }

    /// What `constant` made of the word: values to push, and nothing to do.
    fn constantOf(w: *const Word) ?[]const Value {
        if (w.impl != .closure or w.impl.closure.code.ops.len != 0) return null;
        return w.impl.closure.curried;
    }

    fn literal(c: *Compiler, b: *Body, v: Value) Failed!void {
        switch (v) {
            .int, .boolean, .float, .rat => {
                const ty = tyOf(v) orelse return error.No;
                try c.constant(raw(v, ty).?);
                try c.store(try push(b, ty));
            },
            .str => |s| {
                const head = for (c.kept.items) |h| {
                    if (h.ptr == s.ptr and h.len == s.len) break h;
                } else made: {
                    const h = try c.vm.a.create(Head);
                    h.* = .{ .ptr = s.ptr, .len = s.len };
                    try c.kept.append(c.a, h);
                    break :made h;
                };
                try c.constant(@bitCast(@intFromPtr(head)));
                try c.store(try push(b, .str));
            },
            .kw => |k| try c.pushObject(b, .{ .elem = arrays.elementKind(k) orelse return error.No }),
            // what a struct literal says of itself
            .record => |r| try c.pushObject(b, .{ .spec = r }),
            .quot => |q| {
                if (q.curried.len != 0) return error.No;
                try c.pushObject(b, .{ .quote = .{ .code = q.code, .caps = &.{} } });
            },
            else => {
                c.hopeless = true;
                return error.No;
            },
        }
    }

    /// The words of the frame that go in and out: a block's names, cells and marks of
    /// which names were given a value; a word's cells.
    fn extra(b: *const Body) struct { from: u32, len: u32 } {
        const root = b.root orelse return .{ .from = 0, .len = 0 };
        if (root.region) return .{ .from = 0, .len = 2 * b.nlocals + root.ncells };
        return .{ .from = b.nlocals, .len = root.ncells + 2 * root.nvec };
    }

    fn leave(c: *Compiler, b: *Body, depth: u32) Failed!void {
        const x = extra(b);
        for (0..x.len) |k| {
            try c.loadLocal(x.from + @as(u32, @intCast(k)));
            try c.store(depth + @as(u32, @intCast(k)));
        }
        try c.site(.leave);
        try c.bytes(&.{ 0x48, 0x81, 0xc4 }); // add rsp
        try b.sizes.append(c.a, c.out.items.len);
        try c.imm32(0);
        try c.bytes(&.{ 0x49, 0xff, 0xc5 }); // inc r13
    }

    fn callOp(c: *Compiler, b: *Body, w: *Word, tail: bool, from: usize) (Failed)!void {
        if (c.primOf(w)) |p| {
            try c.depend(w);
            return c.prim(b, p);
        }
        if (constantOf(w)) |values| {
            try c.depend(w);
            for (values) |v| try c.literal(b, v);
            return;
        }
        if (w.impl != .code) {
            c.hopeless = true;
            return error.No;
        }
        // Work that goes round is worth leaving to its translation, which only the
        // interpreter calls; a word that does little is quicker as part of this code
        if (w.gear) |g| if (gear.ready(w, g) and c.jobs.items[0].word != w and c.long(w)) return error.No;
        if (c.reads(w)) |name| {
            try c.depend(w);
            const x = try pop(b);
            const r = c.built(x.box) orelse return error.No;
            const field = r.fields[r.type.find(name) orelse return error.No];
            try c.loadLocal(field.local);
            return c.store(try push(b, field.ty));
        }
        if (walker(w)) |kind| {
            try c.depend(w);
            return c.walk(b, kind);
        }
        if (try c.partOfChain(b, w)) {
            const code = w.impl.code;
            // one with names of its own, or with blocks, is not put in place
            if (code.nslots != 0 or b.inlined == 16) return error.No;
            b.inlined += 1;
            defer b.inlined -= 1;
            try c.depend(w);
            for (code.ops) |op| switch (op) {
                .push => |v| try c.literal(b, v),
                .call => |inner| try c.callOp(b, inner, false, from),
                else => return error.No,
            };
            return;
        }
        if (c.small(w.impl.code, 0)) {
            try c.depend(w);
            return c.inPlace(b, w.impl.code);
        }
        const nin = (try c.arity(w)).in;
        const s = b.now.?;
        if (s.depth < nin) return error.No;
        // a box is a cell of this frame, which a word called cannot reach
        for (s.boxes[s.depth - nin .. s.depth]) |box| if (box != 0) return error.No;
        const first = s.depth - nin;
        const in = if (nin == 0) 0 else s.kinds >> @intCast(kind_bits * first) & lowest(nin);
        const i = try c.job(w, nin, in);
        const callee = c.jobs.items[i];
        for (0..nin) |_| _ = try pop(b);
        for (0..callee.nout.?) |k| _ = try push(b, tyAt(callee.out, k));
        // the last call of a body, with nothing of ours beneath it: go there, so that a
        // word that ends by calling itself runs in constant depth
        if (tail and first == 0 and b.root == null) {
            try c.poll();
            try c.leave(b, 0);
            try c.jobs.items[from].tails.append(c.a, i);
            try c.calls.append(c.a, .{ .at = try c.jump(&.{0xe9}), .job = i });
            b.now = null;
            return;
        }
        try c.site(.store);
        if (first != 0) try c.slot(&.{ 0x48, 0x8d, 0x9b }, first); // lea rbx, [rbx+first]
        try c.calls.append(c.a, .{ .at = try c.jump(&.{0xe8}), .job = i });
        if (first != 0) {
            try c.bytes(&.{ 0x48, 0x8d, 0x9b }); // lea rbx, [rbx-first]
            try c.imm32(-@as(i64, first) * 8);
        }
        try c.site(.load);
    }

    fn goTo(c: *Compiler, b: *Body, op: []const u8, target: usize) Failed!void {
        try meet(b, target, b.now.?);
        const at = try c.jump(op);
        try b.jumps.append(c.a, .{ .at = at, .op = target });
    }

    fn body(c: *Compiler, j: usize) Failed!void {
        const code = c.jobs.items[j].code;
        const ops = code.ops;
        const nin = c.jobs.items[j].nin;
        const root = c.jobs.items[j].root;
        const region = if (root) |r| r.region else false;
        const nlocals: u32 = if (region) @intCast(root.?.names.len) else code.nslots;
        if (!region and nlocals > max_locals) return error.No;
        var b: Compiler.Body = .{
            .shapes = try c.a.alloc(?Shape, ops.len + 1),
            .places = try c.a.alloc(usize, ops.len + 1),
            .nlocals = nlocals,
            .frame = if (root) |r| (if (r.region) 2 * nlocals + r.ncells else nlocals + r.ncells + 2 * r.nvec) else nlocals,
            .root = root,
            .now = .{ .depth = nin, .kinds = c.jobs.items[j].in, .set = 0 },
            .max = nin,
        };
        if (root) |r| {
            b.now.?.boxes = r.arg_box;
            b.now.?.set = r.local_set;
            b.local_known = r.local_set;
            b.local_flags = r.local_flags;
            b.local_box = r.local_box;
            // the vectors among the arguments, as streams
            var nvec: u32 = 0;
            for (0..nin) |i| {
                if (r.vecs >> @intCast(i) & 1 == 0) continue;
                const at = nlocals + r.ncells + 2 * nvec;
                if (r.mems[i] != 0) {
                    const elem: records.FieldKind = @enumFromInt((r.mems[i] >> 1) - 1);
                    b.now.?.boxes[i] = try c.object(.{ .mem = .{ .elem = elem, .ptr = at, .len = at + 1, .mutable = r.mems[i] & 1 != 0, .outside = true } });
                } else {
                    const ty = tyAt(r.vec_flags, i);
                    b.now.?.boxes[i] = try c.object(.{ .stream = .{ .source = .{ .array = .{ .ptr = at, .len = at + 1, .ty = ty } }, .stages = &.{} } });
                }
                nvec += 1;
            }
        }
        @memset(b.shapes, null);
        @memset(b.places, std.math.maxInt(usize));

        c.regs.clear(loops(code) or c.walks(code, 0));
        c.jobs.items[j].at = c.out.items.len;
        try c.bytes(&.{ 0x49, 0xff, 0xcd }); // dec r13
        try c.bail(&.{ 0x0f, 0x84 }); // jz
        // room for the slots this body uses; how many is filled in at the end
        try c.bytes(&.{ 0x48, 0x8d, 0x83 }); // lea rax, [rbx+max]
        const room = c.out.items.len;
        try c.imm32(0);
        try c.bytes(&.{ 0x4c, 0x39, 0xe0 }); // cmp rax, r12
        try c.bail(&.{ 0x0f, 0x87 }); // ja
        try c.bytes(&.{ 0x48, 0x81, 0xec }); // sub rsp
        try b.sizes.append(c.a, c.out.items.len);
        try c.imm32(0);
        try c.site(.load);
        const passed = extra(&b);
        for (0..passed.len) |k| {
            try c.load(nin + @as(u32, @intCast(k)));
            try c.storeLocal(passed.from + @as(u32, @intCast(k)));
        }

        var i: usize = 0;
        while (i <= ops.len) : (i += 1) {
            if (b.shapes[i]) |s| {
                if (b.now) |here| try meet(&b, i, here);
                b.now = b.shapes[i] orelse s;
            } else if (b.now != null) b.shapes[i] = b.now;
            b.places[i] = c.out.items.len;
            if (i == ops.len) break;
            if (b.now == null) continue;
            switch (ops[i]) {
                .push => |v| try c.literal(&b, v),
                .call => |w| {
                    if (c.primOf(w) == .box) {
                        try c.newCell(&b, ops, i);
                        continue;
                    }
                    const tail = i + 1 == ops.len or (ops[i + 1] == .jump and i + 2 + ops[i + 1].jump == ops.len);
                    // a tail call has to leave what this word leaves
                    const same = tail and w.impl == .code and !c.small(w.impl.code, 0) and root == null and (try c.arity(w)).out == c.jobs.items[j].nout.?;
                    try c.callOp(&b, w, same, j);
                },
                .local_get => |from| {
                    const k = try local(&b, from);
                    if (b.now.?.set >> @intCast(k) & 1 == 0) return error.No;
                    if (c.built(b.local_box[k])) |r| {
                        // read at once, no copy is needed: nothing can change it first
                        if (i + 1 < ops.len and ops[i + 1] == .call and c.reads(ops[i + 1].call) != null) {
                            try c.pushObject(&b, .{ .record = r });
                            continue;
                        }
                        const out = try c.fresh(&b, r);
                        try c.copy(r, out.fields);
                        try c.pushObject(&b, .{ .record = out });
                        continue;
                    }
                    const d = try push(&b, tyAt(b.local_flags, k));
                    b.now.?.boxes[d] = b.local_box[k];
                    if (b.local_box[k] != 0) continue;
                    try c.loadLocal(k);
                    try c.store(d);
                },
                .local_set => |to| {
                    const k = try local(&b, to);
                    const v = try pop(&b);
                    if (c.mem(v.box)) |m| {
                        try c.setMem(&b, k, m);
                        continue;
                    }
                    if (c.built(v.box)) |r| {
                        try c.setStruct(&b, k, r);
                        continue;
                    }
                    try c.setLocal(&b, k, v);
                    if (v.box != 0) continue;
                    try c.load(v.d);
                    try c.storeLocal(k);
                },
                .jump => |n| {
                    try c.goTo(&b, &.{0xe9}, i + 1 + n);
                    b.now = null;
                },
                .branch => |x| {
                    const flag = try popValue(&b);
                    if (flag.ty != .flag) return error.No;
                    try c.load(flag.d);
                    try c.bytes(&.{ 0x48, 0x85, 0xc0 }); // test rax, rax
                    try c.goTo(&b, &.{ 0x0f, 0x84 }, i + 1 + x.to);
                },
                .loop_top => {},
                .back => |n| {
                    try c.poll();
                    try c.goTo(&b, &.{0xe9}, i + 1 - n);
                    b.now = null;
                },
                .for_start => |x| {
                    // three locals: the index, the limit and the step
                    const index = try local(&b, x.slot);
                    const limit = try local(&b, x.slot + 1);
                    const by = try local(&b, x.slot + 2);
                    if (x.stepped) {
                        const step = try popNum(&b);
                        try c.load(step);
                        try c.bytes(&.{ 0x48, 0x85, 0xc0 });
                        try c.bail(&.{ 0x0f, 0x84 });
                    } else try c.constant(1);
                    try c.setLocal(&b, by, .{ .d = 0, .ty = .num, .box = 0 });
                    try c.storeLocal(by);
                    for ([_]u32{ limit, index }) |k| {
                        const v = try popNum(&b);
                        try c.setLocal(&b, k, .{ .d = v, .ty = .num, .box = 0 });
                        try c.load(v);
                        try c.storeLocal(k);
                    }
                },
                .for_next => |x| {
                    const target = i + 1 + x.exit;
                    const index = try local(&b, x.slot);
                    const limit = try local(&b, x.slot + 1);
                    try c.loadLocal(try local(&b, x.slot + 2));
                    try c.bytes(&.{ 0x48, 0x85, 0xc0 });
                    const down = try c.jump(&.{ 0x0f, 0x8e }); // jle
                    try c.loadLocal(index);
                    try c.slot(&.{ 0x48, 0x3b, 0x84, 0x24 }, limit); // cmp rax, limit
                    try c.goTo(&b, &.{ 0x0f, 0x8d }, target); // jge
                    const go = try c.jump(&.{0xe9});
                    c.patch(down, c.out.items.len);
                    try c.loadLocal(index);
                    try c.slot(&.{ 0x48, 0x3b, 0x84, 0x24 }, limit);
                    try c.goTo(&b, &.{ 0x0f, 0x8e }, target); // jle
                    c.patch(go, c.out.items.len);
                    try c.loadLocal(index);
                    try c.store(try push(&b, .num));
                },
                .for_back => |x| {
                    try c.poll();
                    const index = try local(&b, x.slot);
                    try c.loadLocal(index);
                    try c.slot(&.{ 0x48, 0x03, 0x84, 0x24 }, try local(&b, x.slot + 2)); // add rax, step
                    // a step past the largest number ends the loop
                    const fits = try c.jump(&.{ 0x0f, 0x81 }); // jno
                    try c.loadLocal(try local(&b, x.slot + 1));
                    c.patch(fits, c.out.items.len);
                    try c.storeLocal(index);
                    try c.goTo(&b, &.{0xe9}, i + 1 - x.back);
                    b.now = null;
                },
                .@"try", .match => {
                    c.hopeless = true;
                    return error.No;
                },
            }
        }

        // a body that only ever ends in a jump leaves what is at the other end of it
        if (b.now == null) for (c.jobs.items[j].tails.items) |t| {
            if (t != j) c.jobs.items[j].out = c.jobs.items[t].out;
        };
        if (b.now) |end| {
            if (c.jobs.items[j].nout) |nout| {
                if (end.depth != nout) return error.No;
            } else c.jobs.items[j].nout = end.depth;
            for (end.boxes[0..end.depth]) |box| if (box != 0) return error.No;
            // results of other kinds than were assumed: note them, and compile again
            if (end.nmarks != 0) return error.No;
            c.jobs.items[j].out = end.kinds & lowest(end.depth);
            c.jobs.items[j].local_flags = b.local_flags;
            try c.leave(&b, end.depth);
            try c.bytes(&.{0xc3});
        }
        for (b.jumps.items) |x| {
            c.patch(x.at, b.places[x.op]);
            try c.loopBack(x.at, b.places[x.op]);
        }
        try c.regs.finish(c.a, c.out.items);
        for (b.sizes.items) |at| std.mem.writeInt(i32, c.out.items[at..][0..4], @intCast(b.frame * 8), .little);
        c.frame_words = @max(c.frame_words, b.frame);
        std.mem.writeInt(i32, c.out.items[room..][0..4], @intCast((b.max + passed.len) * 8), .little);
    }

    /// Where the frame keeps the local an op names.
    fn local(b: *const Body, named: u32) Failed!u32 {
        if (b.root) |r| if (r.region) {
            for (r.names, 0..) |name, i| if (name == named) return @intCast(i);
            return error.No;
        };
        if (named >= b.nlocals) return error.No;
        return named;
    }

    /// A name given a struct keeps its fields in locals of its own. Not one of a block's,
    /// which would have to be built when the block ends.
    fn setStruct(c: *Compiler, b: *Body, k: u32, r: Built) Failed!void {
        if (b.root != null and b.root.?.region) return error.No;
        const bit = @as(u32, 1) << @intCast(k);
        if (b.local_known & bit == 0) {
            b.local_known |= bit;
            const own = try c.fresh(b, r);
            b.local_box[k] = try c.object(.{ .record = own });
        }
        const own = c.built(b.local_box[k]) orelse return error.No;
        if (own.type != r.type) return error.No;
        for (own.fields, r.fields) |x, y| if (x.ty != y.ty) return error.No;
        try c.copy(r, own.fields);
        b.now.?.set |= bit;
    }

    fn setLocal(c: *Compiler, b: *Body, k: u32, v: Item) Failed!void {
        // of the things known while compiling, only an argument's vector stays where it is
        if (v.box >= first_object and c.objects.items[v.box - first_object] != .cell) {
            const s = c.stream(v.box) orelse return error.No;
            if (s.source != .array or s.stages.len != 0) return error.No;
        }
        const bit = @as(u32, 1) << @intCast(k);
        // a local keeps one kind, and one box
        if (b.local_known & bit != 0 and (tyAt(b.local_flags, k) != v.ty or b.local_box[k] != v.box)) return error.No;
        b.local_known |= bit;
        b.local_flags = with(b.local_flags, k, v.ty);
        b.local_box[k] = v.box;
        b.now.?.set |= bit;
        const root = b.root orelse return;
        // a block's name with no value yet: mark that it has one now
        if (!root.region or root.local_set & bit != 0) return;
        try c.slot(&.{ 0x48, 0xc7, 0x84, 0x24 }, b.nlocals + root.ncells + k); // mov qword [rsp+..], 1
        try c.imm32(1);
    }

    // ---- the whole ----

    /// push rbp rbx r12 r13 r14 r15; take the arguments; note the stack; call; say how it went
    const trampoline = [_]u8{
        0x55, 0x53, 0x41, 0x54, 0x41, 0x55, 0x41, 0x56, 0x41, 0x57,
        0x48, 0x89, 0xfb, 0x49, 0x89, 0xf4, 0x49, 0x89, 0xd5,
        0x49, 0x89, 0xe6, 0xff, 0xd1, 0x31, 0xc0, 0xeb, 0x08,
        // giving up: back to the stack as it was
        0x4c, 0x89, 0xf4, 0xb8, 0x01, 0x00, 0x00, 0x00,
        0x41, 0x5f, 0x41, 0x5e, 0x41, 0x5d, 0x41, 0x5c, 0x5b, 0x5d, 0xc3,
    };
    const give_up = 28;

    /// The bytes made, somewhere they can be run.
    fn install(c: *Compiler) Failed!?Memory {
        const linux = std.os.linux;
        const len = std.mem.alignForward(usize, c.out.items.len, std.heap.page_size_min);
        const at = linux.mmap(null, len, .{ .READ = true, .WRITE = true }, .{ .TYPE = .PRIVATE, .ANONYMOUS = true }, -1, 0);
        if (linux.errno(at) != .SUCCESS) return null;
        const memory = @as([*]align(std.heap.page_size_min) u8, @ptrFromInt(at))[0..len];
        @memcpy(memory[0..c.out.items.len], c.out.items);
        if (linux.errno(linux.mprotect(memory.ptr, len, .{ .READ = true, .EXEC = true })) != .SUCCESS) return null;
        return memory;
    }

    /// What calls the first job from outside.
    fn unit(c: *Compiler, given: Given) Failed!?*Unit {
        const vm = c.vm;
        const memory = try c.install() orelse return null;
        try vm.jit_code.append(vm.a, memory);
        const first = c.jobs.items[0];
        const u = try vm.a.create(Unit);
        u.* = .{
            .enter = @ptrCast(memory.ptr),
            .entry = memory.ptr + first.at,
            .nin = first.nin,
            .given = given,
            .nout = first.nout.?,
            .out = first.out,
            // one that looks at the clock may give up only for being late
            .plain = given.boxes == 0 and given.vecs == 0 and !c.scratch and !c.polled and first.nin <= max_plain and first.nout.? <= max_plain,
            .stops = given.task and given.boxes == 0 and given.vecs == 0 and !c.scratch and c.polled,
            .depth = c.deepest(),
            // kept where the collector looks, so that a body compiled is not given to another
            .deps = try vm.a.dupe(Dep, c.deps.items),
            .kept = try vm.a.dupe(*const Head, c.kept.items),
            .memory = memory,
        };
        if (u.plain) {
            for (u.takes[0..u.nin], 0..) |*ty, i| ty.* = tyAt(first.in, i);
            for (u.leaves[0..u.nout], 0..) |*ty, i| ty.* = tyAt(first.out, i);
        }
        if (vm.jit_stack.len == 0) vm.jit_stack = try vm.a.alloc(i64, stack_len);
        return u;
    }

    /// Compile the first job and all it calls. The kinds a word leaves are found by
    /// assuming them, and going again if the assumption was wrong.
    fn all(c: *Compiler) Failed!void {
        for (0..16) |_| {
            c.out.clearRetainingCapacity();
            c.bails.clearRetainingCapacity();
            c.calls.clearRetainingCapacity();
            c.objects.clearRetainingCapacity();
            c.frame_words = 0;
            try c.bytes(&trampoline);
            for (c.jobs.items) |*x| x.tails.clearRetainingCapacity();
            var assumed: std.ArrayList(Kinds) = .empty;
            var j: usize = 0;
            while (j < c.jobs.items.len) : (j += 1) {
                while (assumed.items.len < c.jobs.items.len) try assumed.append(c.a, c.jobs.items[assumed.items.len].out);
                try c.body(j);
            }
            while (assumed.items.len < c.jobs.items.len) try assumed.append(c.a, c.jobs.items[assumed.items.len].out);
            const right = for (c.jobs.items, assumed.items) |x, was| {
                if (x.out != was) break false;
                for (x.tails.items) |t| {
                    if (c.jobs.items[t].out != x.out) break;
                } else continue;
                break false;
            } else true;
            if (!right) continue;
            for (c.calls.items) |x| c.patch(x.at, c.jobs.items[x.job].at);
            for (c.bails.items) |at| c.patch(at, give_up);
            return;
        }
        return error.No;
    }
};

fn anyWide(vm: *const Vm, nin: u32) bool {
    const items = vm.stack.items;
    return for (items[items.len - nin ..]) |v| {
        if (wide(v)) break true;
    } else false;
}

/// How many values `w` takes.
fn arityOf(vm: *Vm, w: *Word) Failed!u32 {
    var arena: std.heap.ArenaAllocator = .init(std.heap.page_allocator);
    defer arena.deinit();
    var c: Compiler = .{ .vm = vm, .a = arena.allocator() };
    return (try c.arity(w)).in;
}

/// Compile `w` for arguments like these.
fn compile(vm: *Vm, w: *Word, given: Given, hopeless: *bool) Failed!?*Unit {
    var arena: std.heap.ArenaAllocator = .init(std.heap.page_allocator);
    defer arena.deinit();
    var c: Compiler = .{ .vm = vm, .a = arena.allocator(), .polls = given.task };
    defer hopeless.* = c.hopeless;
    var root: Root = .{
        .region = false,
        .ncells = given.ncells,
        .cell_flags = given.cells,
        .nvec = given.nvec,
        .vecs = given.vecs,
        .vec_flags = given.vec_flags,
        .mems = given.mems,
    };
    var n: u8 = 0;
    for (&root.arg_box, 0..) |*box, i| if (given.boxes >> @intCast(i) & 1 != 0) {
        n += 1;
        box.* = n;
    };
    const job = try c.job(w, @intCast((try c.arity(w)).in), given.in);
    if (root.ncells != 0 or root.nvec != 0) c.jobs.items[job].root = &root;
    try c.all();
    return c.unit(given);
}
