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
const Map = vm_mod.Map;
const Table = @import("table.zig").Table;
const Vec = vm_mod.Vec;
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
/// part is left to the interpreter. The next three are maps, by what all their values
/// are: whole numbers, decimals or strings. From `first_record` up it is the address of a
/// struct or a union, of the type with that number in `Vm.known`, and from `first_vec` up that
/// of a vector whose items are of the kind in `Vm.rows`. That they are is seen when one is
/// taken out: until then only the first has been looked at.
pub const Ty = enum(u6) {
    num,
    flag,
    float,
    ratio,
    str,
    nums,
    decimals,
    texts,
    _,

    fn record(ty: Ty) ?usize {
        const n: usize = @intFromEnum(ty);
        return if (n >= first_record and n < first_vec) n - first_record else null;
    }
    fn vec(ty: Ty) ?usize {
        const n: usize = @intFromEnum(ty);
        return if (n >= first_vec) n - first_vec else null;
    }
    /// may what it stands for hold on to something on the heap?
    fn onHeap(ty: Ty) bool {
        return ty == .str or @intFromEnum(ty) > @intFromEnum(Ty.str);
    }
    /// what a map of this kind holds
    fn holds(ty: Ty) ?Ty {
        return switch (ty) {
            .nums => .num,
            .decimals => .float,
            .texts => .str,
            else => null,
        };
    }
    /// the kind of map that holds this
    fn mapOf(ty: Ty) ?Ty {
        return switch (ty) {
            .num => .nums,
            .float => .decimals,
            .str => .texts,
            else => null,
        };
    }
    fn number(ty: Ty) bool {
        return ty == .num or ty == .float or ty == .ratio;
    }
};
/// The kinds of some slots, so many bits to each.
const Kinds = u384;
const kind_bits = 6;

const first_record = 8;
const first_vec = first_record + max_known;
pub const max_rows = 24;

/// A type compiled code has met. `seen` is what a field or a variant whose kind says too
/// little (`num`, `any`, `Map`) held the first time: code is made for that, and looks
/// whether it is so.
pub const Known = struct { type: *const records.Type, seen: [max_fields]?Ty = @splat(null) };
const max_fields = 16;
pub const max_known = 32;

/// Where in a `Value` its parts are, which Zig does not promise. Null when they are not
/// where compiled code could get at them.
const Layout = struct {
    /// the value itself, and the byte that says of what kind it is
    at: u7,
    tag: u7,

    fn of() ?Layout {
        const Found = struct {
            threadlocal var known: ??Layout = null;
        };
        if (Found.known) |x| return x;
        Found.known = find();
        return Found.known.?;
    }
    fn blank(v: Value) [@sizeOf(Value)]u8 {
        var x: Value = undefined;
        @memset(std.mem.asBytes(&x), 0);
        x = v;
        return std.mem.toBytes(x);
    }
    fn find() ?Layout {
        const some = "text";
        const samples = [_]Value{ .{ .int = 0 }, .{ .float = 0 }, .{ .boolean = false }, .{ .str = some }, .{ .map = @ptrCast(&some) }, .{ .record = @ptrCast(&some) } };
        var at: ?usize = null;
        for (&samples) |*x| {
            const here = switch (x.*) {
                inline .int, .float, .boolean, .str, .map, .record => |*y| @intFromPtr(y) - @intFromPtr(x),
                else => unreachable,
            };
            if (at != null and at.? != here) return null;
            at = here;
        }
        // a string's address comes before its length, as in `Head`
        const text = blank(.{ .str = some });
        const head: Head = .{ .ptr = some.ptr, .len = some.len };
        if (!std.mem.eql(u8, text[at.?..][0..@sizeOf(Head)], std.mem.asBytes(&head))) return null;
        const tag = for (0..@sizeOf(Value)) |i| {
            if (i >= at.? and i < at.? + 16) continue;
            for (&samples) |x| {
                if (blank(x)[i] != @intFromEnum(std.meta.activeTag(x))) break;
            } else break i;
        } else return null;
        return .{ .at = std.math.cast(u7, at.?) orelse return null, .tag = std.math.cast(u7, tag) orelse return null };
    }
};

/// The kind for values of type `t`, if there is one or room for one more.
fn recordTy(vm: *Vm, t: *const records.Type) ?Ty {
    for (vm.known[0..vm.nknown], first_record..) |k, i| if (k.type == t) return @enumFromInt(i);
    if (vm.nknown == max_known or t.fields.len > max_fields or Layout.of() == null) return null;
    vm.known[vm.nknown] = .{ .type = t };
    vm.nknown += 1;
    return @enumFromInt(first_record + vm.nknown - 1);
}

/// The kind for vectors of what `item` says, if there is one or room for one more.
fn vecTy(vm: *Vm, item: Ty) ?Ty {
    for (vm.rows[0..vm.nrows], first_vec..) |x, i| if (x == item) return @enumFromInt(i);
    if (vm.nrows == max_rows or Layout.of() == null) return null;
    vm.rows[vm.nrows] = item;
    vm.nrows += 1;
    return @enumFromInt(first_vec + vm.nrows - 1);
}
/// what the items of a vector of this kind are
fn itemTy(vm: *const Vm, ty: Ty) ?Ty {
    return vm.rows[ty.vec() orelse return null];
}

/// What compiled code takes field or variant `i` to hold; null for what it does not hold.
fn fieldTy(vm: *Vm, ty: Ty, i: usize) ?Ty {
    const known = &vm.known[ty.record().?];
    const t = known.type;
    return switch (t.kinds[i]) {
        .num, .any => known.seen[i] orelse .num,
        .map => known.seen[i] orelse .nums,
        .vec => known.seen[i] orelse vecTy(vm, .num),
        .bool => .flag,
        .str => .str,
        .f32, .f64 => .float,
        .r32, .r64, .r128 => .ratio,
        .i8, .i16, .i32, .i64, .u4, .u7, .u8, .u16, .u32, .u64 => .num,
        .record => recordTy(vm, t.of[i] orelse t),
        else => null,
    };
}

/// Note what the fields hold whose kinds say too little, and those of what is in them.
fn learn(vm: *Vm, ty: Ty, r: *const records.Record, deep: u32) void {
    const known = &vm.known[ty.record().?];
    const t = known.type;
    if (deep == 6) return;
    for (r.values, if (t.is_union) r.tag else 0..) |v, i| {
        switch (t.kinds[i]) {
            .num, .any, .map, .vec => {
                if (known.seen[i] != null) continue;
                known.seen[i] = tyAlone(vm, v);
            },
            .record => {},
            else => continue,
        }
        learnFrom(vm, v, deep + 1);
    }
}

fn learnFrom(vm: *Vm, v: Value, deep: u32) void {
    const x = if (v == .vec and v.vec.len != 0) v.vec.get(0) else v;
    if (x == .record) learn(vm, recordTy(vm, x.record.type) orelse return, x.record, deep);
}

/// Is a value of this type one that compiled code can take apart? Of a union that is what
/// this one carries.
fn admits(vm: *Vm, ty: Ty, r: *const records.Record) bool {
    const known = &vm.known[ty.record().?];
    const t = known.type;
    if (r.type != t) return false;
    for (r.values, if (t.is_union) r.tag else 0..) |v, i| switch (t.kinds[i]) {
        // a struct may have one that is not held, as long as nothing reads it
        .vec => {
            if (known.seen[i] == null) learn(vm, ty, r, 0);
            if (v.vec.len != 0 and (t.is_union or known.seen[i] != null) and (known.seen[i] == null or tyAlone(vm, v) != known.seen[i])) return false;
        },
        .num, .any, .map => {
            const has = tyAlone(vm, v) orelse return false;
            if (known.seen[i] == null) learn(vm, ty, r, 0);
            if (known.seen[i] != has) return false;
        },
        .record => {
            if (v.record.type != (t.of[i] orelse t)) return false;
            learn(vm, recordTy(vm, v.record.type) orelse continue, v.record, 1);
        },
        .r128 => if (tyOf(v) == null) return false,
        // a struct may have one as long as nothing reads it, which is known beforehand
        else => if (t.is_union and fieldTy(vm, ty, i) == null) return false,
    };
    return true;
}

/// A union with what it carries, in one piece: given out from blocks of many.
pub const Carried = struct { record: records.Record, value: Value };

fn newCarried(vm: *Vm) vm_mod.Error!*Carried {
    if (vm.carried.len == 0) {
        try vm.maybeCollect();
        vm.carried = try vm.a.alloc(Carried, 16);
        @memset(std.mem.sliceAsBytes(vm.carried), 0);
    }
    const x = &vm.carried[0];
    vm.carried = vm.carried[1..];
    return x;
}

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
    return @enumFromInt(@as(u6, @truncate(k >> @intCast(kind_bits * i))));
}
fn with(k: Kinds, i: usize, t: Ty) Kinds {
    const at: std.math.Log2Int(Kinds) = @intCast(kind_bits * i);
    return (k & ~(@as(Kinds, 63) << at)) | (@as(Kinds, @intFromEnum(t)) << at);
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
fn tyAlone(vm: *Vm, v: Value) ?Ty {
    return switch (v) {
        .str => .str,
        .map => |m| switch (m.marks >> 8) {
            0, 1 => .nums,
            2 => .decimals,
            8 => .texts,
            else => null,
        },
        .record => |r| recordTy(vm, r.type),
        .vec => |x| vecTy(vm, if (x.len == 0) .num else tyAlone(vm, x.get(0)) orelse return null),
        else => tyOf(v),
    };
}
/// The same, for what a word is given: not a struct or union it could not take apart.
fn tyGiven(vm: *Vm, v: Value) ?Ty {
    const ty = tyAlone(vm, v) orelse return null;
    if (v == .vec) learnFrom(vm, v, 0);
    return if (v == .record and !admits(vm, ty, v.record)) null else ty;
}
/// The same, for an item of a vector.
fn tyItem(vm: *Vm, v: Value) ?Ty {
    return if (v == .record) tyGiven(vm, v) else tyOf(v);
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
    /// is there a vector, and is it held as one? The other way is to have its items
    /// unpacked, which is quicker for a word that only goes through them
    vec: bool = false,
    whole: bool = false,

    /// Null when one of them is something native code does not hold.
    fn of(vm: *Vm, nin: u32, whole: bool) ?Given {
        var g: Given = .{ .task = vm.running != null, .whole = whole };
        const items = vm.stack.items;
        if (items.len < nin) return null;
        for (items[items.len - nin ..], 0..) |v, i| switch (v) {
            .int, .boolean, .float, .rat, .str, .map, .record => g.in = with(g.in, i, tyGiven(vm, v) orelse return null),
            .vec => |x| {
                g.vec = true;
                if (whole) {
                    g.in = with(g.in, i, tyGiven(vm, v) orelse return null);
                    continue;
                }
                g.vecs |= @as(u64, 1) << @intCast(i);
                if (x.len != 0) g.vec_flags = with(g.vec_flags, i, tyItem(vm, x.get(0)) orelse return null);
                g.nvec += 1;
            },
            .array, .buffer => |x| {
                g.vecs |= @as(u64, 1) << @intCast(i);
                g.mems[i] = memCode(x.elem, v == .buffer);
                g.nvec += 1;
            },
            .box => |box| {
                g.boxes |= @as(u64, 1) << @intCast(i);
                g.cells = with(g.cells, g.ncells, tyGiven(vm, box.*) orelse return null);
                g.ncells += 1;
            },
            else => return null,
        };
        return g;
    }
};

/// The kinds of up to seven arguments in one word, a byte to each, and the task: equal
/// when `Given` is. 0 when there are more, or one that native code does not hold.
inline fn brief(vm: *Vm, nin: u32) u64 {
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
            .map, .record, .vec => if (tyGiven(vm, v)) |ty| @as(u8, 7) + @intFromEnum(ty) else 6,
            .array, .buffer => |a| 0x80 | memCode(a.elem, v == .buffer),
            // what these hold is looked at with more care
            .box => return 0,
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
    var some = false;
    var hopeless = false;
    for ([_]bool{ false, true }) |whole| {
        const given = Given.of(vm, us.nin, whole) orelse continue;
        if (whole and !given.vec) break;
        some = true;
        for (us.failed[0..us.nfailed]) |g| {
            if (std.meta.eql(g, given)) break;
        } else {
            for (us.made[0..us.nmade]) |u| if (std.meta.eql(u.given, given)) return .no;
            if (us.nmade + us.nfailed == max_ways) {
                if (us.nmade == 0) w.jit = .{ .never = code };
                return .no;
            }
            const made = compile(vm, w, given, &hopeless) catch |e| {
                if (e == error.OutOfMemory) return .no;
                if (hopeless) {
                    discard(vm, us);
                    w.jit = .{ .never = code };
                    return .no;
                }
                us.failed[us.nfailed] = given;
                us.nfailed += 1;
                continue;
            } orelse return .no;
            us.made[us.nmade] = made;
            us.nmade += 1;
            return (if (made.plain) enterPlain(vm, w, made) else enter(vm, w, made)) orelse .no;
        }
    }
    // but a ratio may be a smaller one next time
    if (some or kinds != 0 and !anyWide(vm, us.nin)) us.known = kinds;
    return .no;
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
            const items = (unpack(vm, arena.allocator(), v.vec, &found) catch return .no) orelse return null;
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
    switch (v) {
        .str => |s| return if (ty == .str) headOf(vm, s) catch null else null,
        // an empty one is of every kind
        .map => |m| return if (tyAlone(vm, v) == ty or m.marks >> 8 == 0 and ty.holds() != null) @bitCast(@intFromPtr(m)) else null,
        .record => |x| return if (ty.record() != null and admits(vm, ty, x)) @bitCast(@intFromPtr(x)) else null,
        .vec => |x| return if (ty.vec() != null and (x.len == 0 or tyAlone(vm, v) == ty)) @bitCast(@intFromPtr(x)) else null,
        else => return raw(v, ty),
    }
}

fn value(x: i64, ty: Ty) Value {
    return switch (ty) {
        .str => .{ .str = textOf(x) },
        .nums, .decimals, .texts => .{ .map = mapAt(x) },
        _ => if (ty.record() != null) .{ .record = recordAt(x) } else .{ .vec = vecAt(x) },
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

fn mapAt(x: i64) *const Map {
    return @ptrFromInt(@as(usize, @bitCast(x)));
}

/// Work on maps, done by what the interpreter does it with. What a word takes is in slots
/// from `s` on, and what it leaves goes to the first. `how` says of what kind the keys and
/// the values are.
const Maps = struct {
    const How = packed struct(u32) { key: Ty, value: Ty, len: u20 = 0 };

    /// from keys and values in turn, `len` of them
    fn make(s: [*]i64, how: How, vm: *Vm) callconv(.c) u64 {
        vm.maybeCollect() catch return 1;
        var m: Map = .empty;
        var i: usize = 0;
        while (i < how.len) : (i += 2) m = m.put(vm.a, value(s[i], how.key), value(s[i + 1], how.value)) catch return 1;
        return leaveMap(s, m, vm);
    }
    fn leaveMap(s: [*]i64, m: Map, vm: *Vm) u64 {
        const v = prims.mapValue(vm, m) catch return 1;
        s[0] = @bitCast(@intFromPtr(v.map));
        return 0;
    }
    fn assoc(s: [*]i64, how: How, vm: *Vm) callconv(.c) u64 {
        vm.maybeCollect() catch return 1;
        return leaveMap(s, mapAt(s[0]).put(vm.a, value(s[1], how.key), value(s[2], how.value)) catch return 1, vm);
    }
    fn get(s: [*]i64, how: How, vm: *Vm) callconv(.c) u64 {
        if (how.value == .str) vm.maybeCollect() catch return 1;
        const v = mapAt(s[0]).get(value(s[1], how.key)) orelse return 1;
        s[0] = rawAlone(vm, v, how.value) orelse return 1;
        return 0;
    }
    fn atOr(s: [*]i64, how: How, vm: *Vm) callconv(.c) u64 {
        if (how.value == .str) vm.maybeCollect() catch return 1;
        const v = mapAt(s[0]).get(value(s[1], how.key)) orelse {
            s[0] = s[2];
            return 0;
        };
        s[0] = rawAlone(vm, v, how.value) orelse return 1;
        return 0;
    }
    fn has(s: [*]i64, how: How, _: *Vm) callconv(.c) u64 {
        s[0] = @intFromBool(mapAt(s[0]).get(value(s[1], how.key)) != null);
        return 0;
    }

    // ---- tables: maps nothing else can see ----

    const Whole = struct {
        pub inline fn hash(k: i64) u64 {
            return @as(u64, @bitCast(k)) *% 0x9e3779b97f4a7c15;
        }
        pub inline fn eql(a: i64, b: i64) bool {
            return a == b;
        }
    };
    const Words = struct {
        pub fn hash(k: i64) u64 {
            return std.hash.Wyhash.hash(0, textOf(k));
        }
        pub fn eql(a: i64, b: i64) bool {
            return std.mem.eql(u8, textOf(a), textOf(b));
        }
    };
    fn tableAt(x: i64) *Table {
        return @ptrFromInt(@as(usize, @bitCast(x)));
    }
    fn newTable(s: [*]i64, _: How, vm: *Vm) callconv(.c) u64 {
        vm.maybeCollect() catch return 1;
        const t = vm.a.create(Table) catch return 1;
        t.init(vm.a) catch return 1;
        s[0] = @bitCast(@intFromPtr(t));
        return 0;
    }
    fn tablePut(s: [*]i64, how: How, vm: *Vm) callconv(.c) u64 {
        const t = tableAt(s[0]);
        (if (how.key == .str) t.put(Words, vm.a, s[1], s[2]) else t.put(Whole, vm.a, s[1], s[2])) catch return 1;
        return 0;
    }
    inline fn found(s: [*]i64, how: How) ?i64 {
        const t = tableAt(s[0]);
        return if (how.key == .str) t.get(Words, s[1]) else t.get(Whole, s[1]);
    }
    fn tableGet(s: [*]i64, how: How, _: *Vm) callconv(.c) u64 {
        s[0] = found(s, how) orelse return 1;
        return 0;
    }
    fn tableAtOr(s: [*]i64, how: How, _: *Vm) callconv(.c) u64 {
        s[0] = found(s, how) orelse s[2];
        return 0;
    }
    fn tableHas(s: [*]i64, how: How, _: *Vm) callconv(.c) u64 {
        s[0] = @intFromBool(found(s, how) != null);
        return 0;
    }
    /// the map a table stands for
    fn freeze(s: [*]i64, how: How, vm: *Vm) callconv(.c) u64 {
        const t = tableAt(s[0]);
        var m: Map = .empty;
        for (t.entries[0..t.count]) |e| m = m.put(vm.a, value(e.key, how.key), value(e.value, how.value)) catch return 1;
        return leaveMap(s, m, vm);
    }
};

fn recordAt(x: i64) *const records.Record {
    return @ptrFromInt(@as(usize, @bitCast(x)));
}

/// Work on structs and unions, as with `Maps`.
const Records = struct {
    /// What `s` holds becomes the variant `of` stands for. That it may is known.
    fn wrap(s: [*]i64, of: *const records.Record, ty: u64, vm: *Vm) callconv(.c) u64 {
        const x = newCarried(vm) catch return 1;
        x.value = value(s[0], @enumFromInt(ty));
        x.record = .{ .type = of.type, .values = @as(*const [1]Value, &x.value), .tag = of.tag };
        s[0] = @bitCast(@intFromPtr(&x.record));
        return 0;
    }
    /// A struct of the fields in `s`, their kinds one after the other in `kinds`.
    fn build(s: [*]i64, t: *const records.Type, kinds: u64, vm: *Vm) callconv(.c) u64 {
        vm.maybeCollect() catch return 1;
        const values = vm.a.alloc(Value, t.fields.len) catch return 1;
        for (values, 0..) |*v, i| v.* = value(s[i], tyAt(kinds, i));
        const x = vm.a.create(records.Record) catch return 1;
        x.* = .{ .type = t, .values = values };
        s[0] = @bitCast(@intFromPtr(x));
        return 0;
    }
    /// The value at the address in `s`, if it is of this kind.
    fn unwrap(s: [*]i64, _: ?*const anyopaque, ty: u64, vm: *Vm) callconv(.c) u64 {
        const v: *const Value = @ptrFromInt(@as(usize, @bitCast(s[0])));
        s[0] = rawAlone(vm, v.*, @enumFromInt(ty)) orelse return 1;
        return 0;
    }
    fn sameVec(x: i64, y: i64, out: *i64, _: *Vm) callconv(.c) u64 {
        out.* = @intFromBool(vm_mod.valuesEqual(.{ .vec = vecAt(x) }, .{ .vec = vecAt(y) }));
        return 0;
    }
    fn same(x: i64, y: i64, out: *i64, _: *Vm) callconv(.c) u64 {
        out.* = @intFromBool(vm_mod.valuesEqual(.{ .record = recordAt(x) }, .{ .record = recordAt(y) }));
        return 0;
    }
    fn sameMap(x: i64, y: i64, out: *i64, _: *Vm) callconv(.c) u64 {
        out.* = @intFromBool(vm_mod.valuesEqual(.{ .map = mapAt(x) }, .{ .map = mapAt(y) }));
        return 0;
    }
};

fn vecAt(x: i64) *const Vec {
    return @ptrFromInt(@as(usize, @bitCast(x)));
}

/// A vector native code keeps for itself, as `Table` is a map: adding to it changes it.
const Row = extern struct { len: usize, items: [*]i64, room: usize };

/// Work on vectors, called as `Records` are. `ty` says what is put in, or what the items are.
const Vecs = struct {
    fn leaveVec(s: [*]i64, v: Vec, vm: *Vm) u64 {
        const x = prims.vecValue(vm, v) catch return 1;
        s[0] = @bitCast(@intFromPtr(x.vec));
        return 0;
    }
    /// where the item is: whoever takes it from there looks at what it is
    fn get(s: [*]i64, _: usize, _: u64, _: *Vm) callconv(.c) u64 {
        const v = vecAt(s[0]);
        if (s[1] < 0 or s[1] >= v.len) return 1;
        s[0] = @bitCast(@intFromPtr(v.ptrTo(@intCast(s[1]))));
        return 0;
    }
    fn add(s: [*]i64, _: usize, ty: u64, vm: *Vm) callconv(.c) u64 {
        vm.maybeCollect() catch return 1;
        return leaveVec(s, vecAt(s[0]).push(vm.a, value(s[1], @enumFromInt(ty))) catch return 1, vm);
    }
    fn assoc(s: [*]i64, _: usize, ty: u64, vm: *Vm) callconv(.c) u64 {
        const v = vecAt(s[0]);
        if (s[1] < 0 or s[1] >= v.len) return 1;
        vm.maybeCollect() catch return 1;
        return leaveVec(s, v.set(vm.a, @intCast(s[1]), value(s[2], @enumFromInt(ty))) catch return 1, vm);
    }
    /// leaves where the last item is second
    fn pop(s: [*]i64, _: usize, _: u64, vm: *Vm) callconv(.c) u64 {
        const v = vecAt(s[0]);
        if (v.len == 0) return 1;
        vm.maybeCollect() catch return 1;
        s[1] = @bitCast(@intFromPtr(v.ptrTo(v.len - 1)));
        return leaveVec(s, v.pop(vm.a) catch return 1, vm);
    }
    fn skip(s: [*]i64, _: usize, _: u64, vm: *Vm) callconv(.c) u64 {
        vm.maybeCollect() catch return 1;
        return leaveVec(s, vecAt(s[0]).skip(vm.a, @intCast(@max(0, s[1]))) catch return 1, vm);
    }
    fn concat(s: [*]i64, _: usize, _: u64, vm: *Vm) callconv(.c) u64 {
        vm.maybeCollect() catch return 1;
        var out = vecAt(s[0]).*;
        const more = vecAt(s[1]);
        for (0..more.len) |i| out = out.push(vm.a, more.get(i)) catch return 1;
        return leaveVec(s, out, vm);
    }
    fn has(s: [*]i64, _: usize, ty: u64, _: *Vm) callconv(.c) u64 {
        const v = vecAt(s[0]);
        const x = value(s[1], @enumFromInt(ty));
        s[0] = @intFromBool(for (0..v.len) |i| {
            if (vm_mod.valuesEqual(v.get(i), x)) break true;
        } else false);
        return 0;
    }

    const Raw = struct {
        items: [*]const i64,
        ty: Ty,
        pub fn at(x: Raw, i: usize) Value {
            return value(x.items[i], x.ty);
        }
    };
    /// from what is in the first `n` slots
    fn make(s: [*]i64, n: usize, ty: u64, vm: *Vm) callconv(.c) u64 {
        vm.maybeCollect() catch return 1;
        return leaveVec(s, Vec.build(vm.a, n, Raw{ .items = s, .ty = @enumFromInt(ty) }) catch return 1, vm);
    }
    /// from the items at an address, and how many
    fn gather(s: [*]i64, _: usize, ty: u64, vm: *Vm) callconv(.c) u64 {
        const items: [*]const i64 = @ptrFromInt(@as(usize, @bitCast(s[0])));
        return leaveVec(s, Vec.build(vm.a, @intCast(s[1]), Raw{ .items = items, .ty = @enumFromInt(ty) }) catch return 1, vm);
    }
    /// room for so many items
    fn space(s: [*]i64, _: usize, _: u64, vm: *Vm) callconv(.c) u64 {
        vm.maybeCollect() catch return 1;
        const items = vm.a.alloc(i64, @intCast(@max(1, s[0]))) catch return 1;
        s[0] = @bitCast(@intFromPtr(items.ptr));
        return 0;
    }
    /// the other way round: the items of a vector, to go through
    fn spread(s: [*]i64, _: usize, ty: u64, vm: *Vm) callconv(.c) u64 {
        vm.maybeCollect() catch return 1;
        const v = vecAt(s[0]);
        const items = vm.a.alloc(i64, @max(1, v.len)) catch return 1;
        const of: Ty = @enumFromInt(ty);
        for (items[0..v.len], 0..) |*x, i| {
            const item = v.ptrTo(i);
            // a string in place is laid out as a `Head`
            x.* = if (of == .str and item.* == .str) @bitCast(@intFromPtr(&item.str)) else rawAlone(vm, item.*, of) orelse return 1;
        }
        s[0] = @bitCast(@intFromPtr(items.ptr));
        s[1] = @intCast(v.len);
        return 0;
    }

    fn newRow(s: [*]i64, _: usize, _: u64, vm: *Vm) callconv(.c) u64 {
        vm.maybeCollect() catch return 1;
        const x = vm.a.create(Row) catch return 1;
        x.* = .{ .len = 0, .items = (vm.a.alloc(i64, 8) catch return 1).ptr, .room = 8 };
        s[0] = @bitCast(@intFromPtr(x));
        return 0;
    }
    /// add to one that is full
    fn grow(s: [*]i64, _: usize, _: u64, vm: *Vm) callconv(.c) u64 {
        vm.maybeCollect() catch return 1;
        const x: *Row = @ptrFromInt(@as(usize, @bitCast(s[0])));
        const items = vm.a.alloc(i64, x.room * 2) catch return 1;
        @memcpy(items[0..x.len], x.items[0..x.len]);
        items[x.len] = s[1];
        x.* = .{ .len = x.len + 1, .items = items.ptr, .room = items.len };
        return 0;
    }
    /// the vector a row stands for
    fn freeze(s: [*]i64, _: usize, ty: u64, vm: *Vm) callconv(.c) u64 {
        const x: *const Row = @ptrFromInt(@as(usize, @bitCast(s[0])));
        return leaveVec(s, Vec.build(vm.a, x.len, Raw{ .items = x.items, .ty = @enumFromInt(ty) }) catch return 1, vm);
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
    var c: Compiler = .{ .vm = vm, .a = arena.allocator(), .polls = vm.running != null, .maps = .{ .no_tables = true } };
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
fn unpack(vm: *Vm, a: std.mem.Allocator, v: *const vm_mod.Vec, ty: *Ty) Failed!?[]i64 {
    if (v.len > max_items) return null;
    const out = try a.alloc(i64, v.len);
    for (out, 0..) |*x, i| {
        const item = v.get(i);
        if (i == 0) ty.* = tyItem(vm, item) orelse return null;
        x.* = (if (item == .record) rawAlone(vm, item, ty.*) else raw(item, ty.*)) orelse return null;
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
            const in = try unpack(vm, a, top[0].vec, &ty) orelse return false;
            const each = try Each.init(vm, top[1], 1, with(0, 0, ty), in.len) orelse return false;
            if (kind == .filter and each.ty() != .flag) return false;
            // strings made on the way are held by this alone
            const out = try (if (each.ty().onHeap()) vm.a else a).alloc(Value, in.len);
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
            const in = try unpack(vm, a, top[0].vec, &ty) orelse return false;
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
    var c: Compiler = .{ .vm = vm, .a = arena.allocator(), .maps = .{ .no_tables = true } };

    var root: Root = .{ .region = true };
    var held: [max_names + max_taken]*Value = undefined;
    var cells: [max_names + max_taken]i64 = undefined;
    const stack = &vm.stack;
    const base = stack.items.len - nin;
    var args: [max_taken]i64 = undefined;
    var in: Kinds = 0;
    for (stack.items[base..], 0..) |v, i| {
        const ty = tyGiven(vm, v) orelse return false;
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
            const ty = tyGiven(vm, v) orelse return false;
            root.cell_flags = with(root.cell_flags, k, ty);
            cells[k] = rawAlone(vm, v, ty) orelse return false;
            root.ncells += 1;
            root.local_set |= bit;
        } else switch (v) {
            // not given a value yet, or left over from a loop that is done
            .nil => {},
            else => {
                const ty = tyGiven(vm, v) orelse return false;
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

const Prim = enum { add, sub, mul, div, mod, eq, lt, @"and", @"or", not, dup, drop, swap, over, fetch, store, curry, length, mark, one, build, ratio, get, set, new, box, concat, str, upper, lower, true, false, close_map, assoc, at_or, has, close_vec, append, pop, skip, top_index };
const prim_names = [_]struct { []const u8, Prim }{
    .{ "+", .add },              .{ "-", .sub },         .{ "*", .mul },       .{ "/", .div },
    .{ "mod", .mod },            .{ "=", .eq },          .{ "<", .lt },        .{ "and", .@"and" },
    .{ "or", .@"or" },           .{ "not", .not },       .{ "dup", .dup },     .{ "drop", .drop },
    .{ "swap", .swap },          .{ "over", .over },     .{ "@", .fetch },     .{ "!", .store },
    .{ "curry", .curry },        .{ "length", .length }, .{ "mark", .mark },   .{ "mark>one", .one },
    .{ "mark>struct", .build },  .{ "ratio", .ratio },   .{ "get", .get },     .{ "set!", .set },
    .{ "new-buffer", .new },     .{ "<box>", .box },     .{ "true", .true },   .{ "false", .false },
    .{ "mark>vec", .close_vec }, .{ "add", .append },    .{ "pop", .pop },     .{ "skip", .skip },
    .{ "mark>map", .close_map }, .{ "assoc", .assoc },   .{ "at-or", .at_or }, .{ "has?", .has },
    .{ "concat", .concat },      .{ ">str", .str },      .{ "upper", .upper }, .{ "lower", .lower },
    .{ "top-index", .top_index },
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
        array: struct { ptr: u32, len: u32, ty: Ty, row: u8 = 0 },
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
const Object = union(enum) { quote: Quote, stream: Stream, spec: *const records.Record, record: Built, elem: records.FieldKind, mem: Mem, cell: Cell, table: Kept, row: Line };

/// A map that is only ever one name's: a `Table`, whose address is in a local. What puts
/// something in it has to put it back under that name at once, and nothing else may hold
/// it then.
const Kept = struct { local: u32 };
/// The same for a vector: a `Row`, with what its items are and where it was made.
const Line = struct { local: u32, ty: Ty, site: usize };

/// What is taken to be so of the maps a word makes, until that turns out to be wrong; then
/// it is compiled once more with what was found.
const Guess = struct {
    /// what kind they hold, and the keys of those kept in tables
    value: Ty = .num,
    key: Ty = .num,
    value_found: bool = false,
    key_found: bool = false,
    /// what vectors made empty hold, and those made at some places
    item: Ty = .num,
    item_found: bool = false,
    sites: [8]struct { at: usize, ty: Ty } = undefined,
    nsites: usize = 0,
    /// make persistent ones only
    no_tables: bool = false,
};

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
    maps: Guess = .{},
    /// what to compile it again with
    better: ?Guess = null,
    /// were tables made?
    tables: bool = false,
    /// where the op being compiled is
    here: usize = 0,
    /// the op after the one being compiled, if that is the only way to get there
    next: ?vm_mod.Op = null,
    /// does it make buffers, which are given up when any native code ends?
    scratch: bool = false,
    /// what stands in the way does so for arguments of any kind
    hopeless: bool = false,
    /// the largest frame of any job, in words
    frame_words: u32 = 0,
    /// what the body being compiled may keep in registers
    regs: regs.Body = .{},
    /// the last few values put in a slot of which more is known, oldest first
    recent: [4]Recent = undefined,
    nrecent: usize = 0,

    /// Something put in slot `d` by the code from `start` to `end`. As long as nothing was
    /// written after it, whoever takes it may leave that code out and do better.
    const Recent = struct {
        what: union(enum) {
            num: i64,
            /// a flag, from the processor's own: the condition that sets it
            flag: u8,
            /// what is left after dividing rax by one more than this, a power of two
            low: u31,
            /// what is in this local
            local: u32,
            /// only that rax has it too
            other,
        },
        d: u32,
        start: usize,
        /// where what puts it in the slot, from rax, starts
        stored: usize = 0,
        end: usize = 0,
    };

    /// Say more of what `store` just did.
    fn note(c: *Compiler, r: Recent) void {
        var more = r;
        more.stored = c.recent[c.nrecent - 1].stored;
        more.end = c.out.items.len;
        c.recent[c.nrecent - 1] = more;
    }
    fn stored(c: *Compiler, r: Recent) void {
        if (c.nrecent == c.recent.len) {
            std.mem.copyForwards(Recent, c.recent[0 .. c.recent.len - 1], c.recent[1..]);
            c.nrecent -= 1;
        }
        c.recent[c.nrecent] = r;
        c.recent[c.nrecent].end = c.out.items.len;
        c.nrecent += 1;
    }
    /// What slot `d` was just given, if it is the last thing done.
    fn last(c: *const Compiler, d: u32) ?Recent {
        if (c.nrecent == 0) return null;
        const r = c.recent[c.nrecent - 1];
        return if (r.d == d and r.end == c.out.items.len) r else null;
    }
    /// Leave out the code that gave it.
    fn undo(c: *Compiler) void {
        c.nrecent -= 1;
        const start = c.recent[c.nrecent].start;
        c.out.shrinkRetainingCapacity(start);
        c.regs.cut(start);
    }
    /// Slot `d` into rax, for the last time: where it was just put there from rax, that
    /// need not be done.
    fn take(c: *Compiler, d: u32) Failed!void {
        const r = c.last(d) orelse return c.load(d);
        c.nrecent -= 1;
        c.out.shrinkRetainingCapacity(r.stored);
        c.regs.cut(r.stored);
    }
    /// Where a second operand is, once what follows is done with it: its slot, or the
    /// local it is a copy of.
    const Operand = union(enum) { slot: u32, local: u32 };
    fn operand(c: *Compiler, d: u32) Operand {
        if (c.last(d)) |r| if (r.what == .local) {
            c.undo();
            return .{ .local = r.what.local };
        };
        return .{ .slot = d };
    }
    /// An instruction on rax and an operand.
    fn onRax(c: *Compiler, comptime op: []const u8, y: Operand) Failed!void {
        switch (y) {
            .slot => |d| try c.slot(op ++ .{0x83}, d),
            .local => |k| try c.slot(op ++ .{ 0x84, 0x24 }, k),
        }
    }
    /// The whole number just put in slot `d`, its code left out, if it fits an instruction
    /// and is not below `least`.
    fn number(c: *Compiler, d: u32, least: ?i32) ?i32 {
        const r = c.last(d) orelse return null;
        if (r.what != .num) return null;
        const x = std.math.cast(i32, r.what.num) orelse return null;
        if (least) |m| if (x < m) return null;
        c.undo();
        return x;
    }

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
        // who comes from elsewhere has not run what is just before
        if (to == c.out.items.len) c.nrecent = 0;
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

    /// The struct, union or vector a signature speaks of.
    fn saidTy(c: *Compiler, t: @import("signature.zig").T) ?Ty {
        return switch (t) {
            .record => |x| recordTy(c.vm, x),
            .vec => |x| vecTy(c.vm, c.saidTy(x.*) orelse if (x.* == .kind) switch (x.kind) {
                .num => .num,
                .str => .str,
                .bool => .flag,
                .map => c.maps.value.mapOf().?,
                else => return null,
            } else c.maps.item),
            .kind => |k| if (k == .vec) vecTy(c.vm, c.maps.item) else null,
            else => null,
        };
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
            const mapped = if (w.sig) |s| s.out[i] == .map or s.out[i] == .kind and s.out[i].kind == .map else false;
            const of: ?Ty = if (w.sig) |s| c.saidTy(s.out[i]) else if (i + 1 == effect.out) c.leavesVariant(w.impl.code) else null;
            likely = with(likely, i, if (of) |ty| ty else if (mapped) c.maps.value.mapOf().? else if (flag) .flag else if (text) .str else if (decimals) .float else if (ratios) .ratio else .num);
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
        /// the locals that hold the step of a loop, where it is 1
        ones: u32 = 0,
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
        const at = c.out.items.len;
        try c.slot(&.{ 0x48, 0x89, 0x83 }, d);
        c.stored(.{ .what = .other, .d = d, .start = at, .stored = at });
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
                if (!x.ty.number() or !y.ty.number()) return error.No;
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
                if (c.number(y.d, if (p == .div) 2 else null)) |k| {
                    try c.take(x.d);
                    switch (p) {
                        .add => try c.bytes(&.{ 0x48, 0x05 }), // add rax, k
                        .sub => try c.bytes(&.{ 0x48, 0x2d }),
                        .mul => try c.bytes(&.{ 0x48, 0x69, 0xc0 }), // imul rax, rax, k
                        else => return c.divideBy(b, p, k),
                    }
                    try c.imm32(k);
                    try c.bail(&.{ 0x0f, 0x80 }); // jo
                    return c.store(try push(b, .num));
                }
                if (p == .div) {
                    try c.load(x.d);
                    return c.divide(b, p, y.d);
                }
                // the other way round, if the second is at hand
                const turned = p != .sub and c.last(y.d) != null and c.last(y.d).?.what != .local;
                const other = if (turned) Operand{ .slot = x.d } else c.operand(y.d);
                try c.take(if (turned) y.d else x.d);
                switch (p) {
                    .add => try c.onRax(&.{ 0x48, 0x03 }, other),
                    .sub => try c.onRax(&.{ 0x48, 0x2b }, other),
                    else => try c.onRax(&.{ 0x48, 0x0f, 0xaf }, other),
                }
                try c.bail(&.{ 0x0f, 0x80 }); // jo
                try c.store(try push(b, .num));
            },
            .mod => {
                const y = try popNum(b);
                const x = try popNum(b);
                if (c.number(y, 2)) |k| {
                    try c.take(x);
                    return c.divideBy(b, p, k);
                }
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
                if (x.ty != y.ty or (p == .lt and !x.ty.number() and x.ty != .str)) return error.No;
                if (x.ty.holds() != null) return c.callText(&Records.sameMap, x, .{ .slot = y.d }, try push(b, .flag));
                if (x.ty.vec() != null) return c.callText(&Records.sameVec, x, .{ .slot = y.d }, try push(b, .flag));
                if (x.ty.record() != null) return c.callText(&Records.same, x, .{ .slot = y.d }, try push(b, .flag));
                if (x.ty == .str) return c.callText(if (p == .eq) &Text.same else &Text.less, x, .{ .slot = y.d }, try push(b, .flag));
                if (x.ty == .float) {
                    try c.float(x, 0);
                    try c.float(y, 1);
                    // unordered, as with NaN, is neither equal nor less
                    if (p == .eq)
                        try c.bytes(&.{ 0x66, 0x0f, 0x2e, 0xc1, 0x0f, 0x94, 0xc0, 0x0f, 0x9b, 0xc1, 0x20, 0xc8 }) // sete, setnp
                    else {
                        try c.bytes(&.{ 0x66, 0x0f, 0x2e, 0xc8 });
                        return c.setFlag(try push(b, .flag), above); // y above x
                    }
                } else {
                    if (c.number(y.d, null)) |k| {
                        // all that counts is whether some low bits are 0, not the sign
                        if (p == .eq and k == 0) if (c.last(x.d)) |r| if (r.what == .low) {
                            c.undo();
                            try c.bytes(&.{ 0x48, 0xa9 }); // test rax, bits
                            try c.imm32(r.what.low);
                            return c.setFlag(try push(b, .flag), equal);
                        };
                        try c.take(x.d);
                        try c.bytes(&.{ 0x48, 0x3d }); // cmp rax, k
                        try c.imm32(k);
                    } else {
                        const other = c.operand(y.d);
                        try c.take(x.d);
                        try c.onRax(&.{ 0x48, 0x3b }, other); // cmp
                    }
                    return c.setFlag(try push(b, .flag), if (p == .eq) equal else less);
                }
                try c.bytes(&.{ 0x0f, 0xb6, 0xc0 }); // movzx
                try c.store(try push(b, .flag));
            },
            .@"and", .@"or" => {
                const y = try popValue(b);
                const x = try popValue(b);
                if (x.ty != y.ty or (x.ty != .num and x.ty != .flag)) return error.No;
                const other = c.operand(y.d);
                try c.take(x.d);
                if (p == .@"and") try c.onRax(&.{ 0x48, 0x23 }, other) else try c.onRax(&.{ 0x48, 0x0b }, other);
                try c.store(try push(b, x.ty));
            },
            .not => {
                const x = try popValue(b);
                if (x.ty != .num and x.ty != .flag) return error.No;
                if (c.last(x.d)) |r| if (r.what == .flag) {
                    c.undo();
                    return c.setFlag(try push(b, .flag), r.what.flag ^ 1);
                };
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
            .close_map => try c.closeMap(b),
            .assoc => try c.assoc(b),
            .at_or => try c.atOr(b),
            .close_vec => try c.closeVec(b),
            .append => try c.append(b),
            .pop => {
                const m = try popValue(b);
                const ty = itemTy(c.vm, m.ty) orelse return error.No;
                _ = try push(b, m.ty);
                const d = try push(b, ty);
                try c.callRecords(&Vecs.pop, m.d, 0, 0);
                try c.takeAt(d, ty);
            },
            .skip => {
                try c.settle(b, 1);
                _ = try popNum(b);
                const m = try popValue(b);
                if (m.ty.vec() == null) return error.No;
                try c.callRecords(&Vecs.skip, try push(b, m.ty), 0, 0);
            },
            .has => {
                try c.settle(b, 1);
                const key = try popValue(b);
                const s = b.now.?;
                if (s.depth != 0 and s.boxes[s.depth - 1] == 0 and tyAt(s.kinds, s.depth - 1).vec() != null) {
                    const m = try popValue(b);
                    _ = try push(b, .flag);
                    return c.callRecords(&Vecs.has, m.d, 0, @intFromEnum(key.ty));
                }
                try c.lookUp(b, key, null, &Maps.tableHas, &Maps.has, .flag);
            },
            // no list comes here, so it is that of the last
            .top_index => {
                try c.prim(b, .length);
                try c.load(try popNum(b));
                try c.bytes(&.{ 0x48, 0x83, 0xe8, 0x01 }); // sub rax, 1
                try c.store(try push(b, .num));
            },
            .length => {
                const x = try pop(b);
                if (c.table(x.box)) |t| {
                    try c.loadLocal(t.local);
                    try c.bytes(&.{ 0x48, 0x8b, 0x40, @offsetOf(Table, "count") }); // mov rax, [rax+count]
                    return c.store(try push(b, .num));
                }
                if (c.row(x.box)) |t| {
                    try c.loadLocal(t.local);
                    try c.bytes(&.{ 0x48, 0x8b, 0x40, @offsetOf(Row, "len") });
                    return c.store(try push(b, .num));
                }
                if (x.box == 0 and x.ty.vec() != null) {
                    try c.load(x.d);
                    try c.bytes(&.{ 0x48, 0x8b, 0x40, @offsetOf(Vec, "len") });
                    return c.store(try push(b, .num));
                }
                if (x.box == 0 and x.ty.holds() != null) {
                    try c.load(x.d);
                    try c.bytes(&.{ 0x48, 0x8b, 0x40, @offsetOf(Map, "count") });
                    return c.store(try push(b, .num));
                }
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
                _ = try c.loop(b, s, null, false);
            },
            .true, .false => {
                try c.constant(@intFromBool(p == .true));
                try c.store(try push(b, .flag));
            },
            .concat => {
                try c.settle(b, 0);
                try c.settle(b, 1);
                const y = try popValue(b);
                const x = try popValue(b);
                if (x.ty.vec() != null) {
                    if (x.ty != y.ty) return error.No;
                    return c.callRecords(&Vecs.concat, try push(b, x.ty), 0, 0);
                }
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
            .get => {
                try c.settle(b, 1);
                const s = b.now.?;
                if (s.depth < 2) return error.No;
                const box = s.boxes[s.depth - 2];
                if (c.row(box)) |t| {
                    const i = try popNum(b);
                    _ = try pop(b);
                    try c.take(i);
                    try c.slot(&.{ 0x48, 0x8b, 0x8c, 0x24 }, t.local); // mov rcx, row
                    try c.bytes(&.{ 0x48, 0x3b, 0x41, @offsetOf(Row, "len") }); // cmp rax, [rcx+len]
                    try c.bail(&.{ 0x0f, 0x83 }); // jae
                    try c.bytes(&.{ 0x48, 0x8b, 0x49, @offsetOf(Row, "items"), 0x48, 0x8b, 0x04, 0xc1 }); // mov rcx, [rcx+items]; mov rax, [rcx+rax*8]
                    return c.store(try push(b, t.ty));
                }
                if (box == 0) if (itemTy(c.vm, tyAt(s.kinds, s.depth - 2))) |ty| {
                    _ = try popNum(b);
                    _ = try pop(b);
                    const d = try push(b, ty);
                    try c.callRecords(&Vecs.get, d, 0, 0);
                    return c.takeAt(d, ty);
                };
                if (c.table(box) == null and (box != 0 or tyAt(s.kinds, s.depth - 2).holds() == null)) return c.getItem(b);
                const key = try popValue(b);
                try c.lookUp(b, key, null, &Maps.tableGet, &Maps.get, null);
            },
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
                try c.take(x.d);
                try c.storeLocal(cell.local);
            },
            // only where `newCell` takes it
            .box => return error.No,
        }
    }

    /// conditions, as instructions name them; with the lowest bit changed, the opposite
    const equal = 0x4;
    const above = 0x7;
    const less = 0xc;

    /// Put a condition of the processor in slot `d`.
    fn setFlag(c: *Compiler, d: u32, condition: u8) Failed!void {
        const start = c.out.items.len;
        try c.bytes(&.{ 0x0f, 0x90 | condition, 0xc0, 0x0f, 0xb6, 0xc0 }); // setcc al; movzx eax, al
        try c.store(d);
        c.note(.{ .what = .{ .flag = condition }, .d = d, .start = start });
    }

    /// The dividend is in rax: divide it by `k`, 2 or more, without the slow instruction. Division rounds to nothing, and what is left has the sign of the dividend.
    fn divideBy(c: *Compiler, b: *Body, p: Prim, k: i32) Failed!void {
        const start = c.out.items.len;
        const d = try push(b, .num);
        try c.bytes(&.{ 0x48, 0x89, 0xc1 }); // mov rcx, rax
        if (std.math.isPowerOfTwo(k)) {
            const n: u8 = std.math.log2_int(u32, @intCast(k));
            // one less than the divisor is added to a negative number, so that it rounds up
            if (n > 1) try c.bytes(&.{ 0x48, 0xc1, 0xf9, 0x3f }); // sar rcx, 63
            try c.bytes(&.{ 0x48, 0xc1, 0xe9, 64 - n, 0x48, 0x01, 0xc8 }); // shr rcx, 64-n; add rax, rcx
            if (p == .div) {
                try c.bytes(&.{ 0x48, 0xc1, 0xf8, n }); // sar rax, n
                return c.store(d);
            }
            try c.bytes(&.{ 0x48, 0x25 }); // and rax, k-1
            try c.imm32(k - 1);
            try c.bytes(&.{ 0x48, 0x29, 0xc8 }); // sub rax, rcx
            try c.store(d);
            return c.note(.{ .what = .{ .low = @intCast(k - 1) }, .d = d, .start = start });
        }
        // times 2^(64+s)/k, rounded up, of which the high part is taken
        const m = inverse(k);
        try c.bytes(&.{ 0x48, 0xba }); // mov rdx, m
        try c.word(@bitCast(m.times));
        try c.bytes(&.{ 0x48, 0xf7, 0xea }); // imul rdx
        if (m.times < 0) try c.bytes(&.{ 0x48, 0x01, 0xca }); // add rdx, rcx
        if (m.shift != 0) try c.bytes(&.{ 0x48, 0xc1, 0xfa, m.shift }); // sar rdx, s
        try c.bytes(&.{ 0x48, 0x89, 0xc8, 0x48, 0xc1, 0xe8, 0x3f, 0x48, 0x01, 0xd0 }); // mov rax, rcx; shr rax, 63; add rax, rdx
        if (p == .mod) {
            try c.bytes(&.{ 0x48, 0x69, 0xc0 }); // imul rax, rax, k
            try c.imm32(k);
            try c.bytes(&.{ 0x48, 0x29, 0xc1, 0x48, 0x89, 0xc8 }); // sub rcx, rax; mov rax, rcx
        }
        try c.store(d);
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

    // ---- maps ----

    fn table(c: *const Compiler, ref: u8) ?Kept {
        if (ref < first_object) return null;
        return switch (c.objects.items[ref - first_object]) {
            .table => |t| t,
            else => null,
        };
    }

    /// Call one of `Maps` on the slots from `d` on.
    fn callMaps(c: *Compiler, f: *const fn ([*]i64, Maps.How, *Vm) callconv(.c) u64, d: u32, how: Maps.How) Failed!void {
        try c.site(.store);
        try c.bytes(&.{ 0x48, 0x8d, 0xbb }); // lea rdi, [rbx+d]
        try c.imm32(@as(i64, d) * 8);
        try c.bytes(&.{0xbe}); // mov esi, how
        try c.imm32(@as(i32, @bitCast(how)));
        try c.bytes(&.{ 0x48, 0xba }); // mov rdx, vm
        try c.word(@intFromPtr(c.vm));
        try c.callZig(@intFromPtr(f));
    }

    /// The maps made here turn out to hold `ty`: compile again, if that was not known yet.
    fn wrongValue(c: *Compiler, ty: Ty) error{No} {
        if (!c.maps.value_found and ty.mapOf() != null) {
            c.better = c.maps;
            c.better.?.value = ty;
            c.better.?.value_found = true;
        }
        return error.No;
    }
    fn wrongKey(c: *Compiler, ty: Ty) error{No} {
        if (!c.maps.key_found and ty == .str) {
            c.better = c.maps;
            c.better.?.key = ty;
            c.better.?.key_found = true;
        }
        return error.No;
    }

    /// what is since the mark, keys and values in turn, as a map
    fn closeMap(c: *Compiler, b: *Body) Failed!void {
        const s = &b.now.?;
        if (s.nmarks == 0) return error.No;
        s.nmarks -= 1;
        const from = s.marks[s.nmarks];
        const n = s.depth - from;
        if (n == 0) {
            if (try c.newTable(b)) return;
            const d = try push(b, c.maps.value.mapOf().?);
            return c.callMaps(&Maps.make, d, .{ .key = .num, .value = c.maps.value });
        }
        if (n % 2 != 0) return error.No;
        const key = tyAt(s.kinds, from);
        const x = tyAt(s.kinds, from + 1);
        const ty = x.mapOf() orelse return error.No;
        if (key.holds() != null) return error.No;
        for (from..s.depth) |i| if (s.boxes[i] != 0 or tyAt(s.kinds, i) != if ((i - from) % 2 == 0) key else x) return error.No;
        s.depth = from;
        try c.callMaps(&Maps.make, try push(b, ty), .{ .key = key, .value = x, .len = @intCast(n) });
    }

    /// An empty map that gets a name: a table, if it may be the only one to have it.
    fn newTable(c: *Compiler, b: *Body) Failed!bool {
        const next = c.next orelse return false;
        if (next != .local_set or c.maps.no_tables or b.root != null and b.root.?.region) return false;
        const k = try local(b, next.local_set);
        const known = b.local_known >> @intCast(k) & 1 != 0;
        if (known and c.table(b.local_box[k]) == null) return false;
        const box = if (known) b.local_box[k] else try c.object(.{ .table = .{ .local = try hidden(b) } });
        // the one of before is lost, unless the stack still has it
        if (c.onStack(b, box)) return error.No;
        c.tables = true;
        const d = try push(b, .num);
        try c.callMaps(&Maps.newTable, d, .{ .key = c.maps.key, .value = c.maps.value });
        try c.load(d);
        try c.storeLocal(c.table(box).?.local);
        b.now.?.boxes[d] = box;
        return true;
    }
    fn onStack(c: *const Compiler, b: *const Body, box: u8) bool {
        const s = b.now.?;
        return for (s.boxes[0..s.depth]) |x| {
            if (x == box) break true;
            // a chain that is still to go through it
            if (c.stream(x)) |y| if (y.source == .array and y.source.array.row == box) break true;
        } else false;
    }

    /// A table is given a name, or is put back under it.
    fn nameTable(b: *Body, k: u32, box: u8) Failed!void {
        const bit = @as(u32, 1) << @intCast(k);
        for (b.local_box[0..b.nlocals], 0..) |other, i| if (i != k and other == box) return error.No;
        if (b.local_known & bit != 0 and b.local_box[k] != box) return error.No;
        b.local_known |= bit;
        b.local_flags = with(b.local_flags, k, .num);
        b.local_box[k] = box;
        b.now.?.set |= bit;
    }

    fn assoc(c: *Compiler, b: *Body) Failed!void {
        if (b.now.?.depth == 0) return error.No;
        try c.made(b, b.now.?.depth - 1);
        try c.settle(b, 2);
        const x = try popValue(b);
        const key = try popValue(b);
        const m = try pop(b);
        if (c.row(m.box) != null or m.box == 0 and m.ty.vec() != null) return c.replace(b, m, key, x);
        if (c.table(m.box)) |t| {
            if (x.ty != c.maps.value) return c.wrongValue(x.ty);
            if (key.ty != c.maps.key) return c.wrongKey(key.ty);
            // back under its name at once, with nothing else that has it
            try c.goesHome(b, m.box);
            try c.loadLocal(t.local);
            try c.store(m.d);
            try c.callMaps(&Maps.tablePut, m.d, .{ .key = key.ty, .value = x.ty });
            _ = try again(b, m);
            return;
        }
        if (m.box != 0) return error.No;
        const holds = m.ty.holds() orelse return error.No;
        if (x.ty != holds) return c.wrongValue(x.ty);
        if (key.ty.holds() != null) return error.No;
        try c.callMaps(&Maps.assoc, try push(b, m.ty), .{ .key = key.ty, .value = x.ty });
    }

    fn atOr(c: *Compiler, b: *Body) Failed!void {
        const default = try popValue(b);
        const key = try popValue(b);
        try c.lookUp(b, key, default.ty, &Maps.tableAtOr, &Maps.atOr, null);
    }

    /// What is under a key, with a map as what is still to be taken.
    fn lookUp(c: *Compiler, b: *Body, key: Item, default: ?Ty, in_table: anytype, in_map: anytype, gives: ?Ty) Failed!void {
        const m = try pop(b);
        const t = c.table(m.box);
        if (t == null and m.box != 0) return error.No;
        const holds = if (t != null) c.maps.value else m.ty.holds() orelse return error.No;
        if (default) |ty| if (ty != holds) return c.wrongValue(ty);
        if (key.ty.holds() != null) return error.No;
        if (t) |x| {
            if (key.ty != c.maps.key) return c.wrongKey(key.ty);
            try c.loadLocal(x.local);
            try c.store(m.d);
        }
        const d = try push(b, gives orelse holds);
        try c.callMaps(if (t != null) in_table else in_map, d, .{ .key = key.ty, .value = holds });
    }

    // ---- vectors ----

    fn row(c: *const Compiler, ref: u8) ?Line {
        if (ref < first_object) return null;
        return switch (c.objects.items[ref - first_object]) {
            .row => |x| x,
            else => null,
        };
    }

    /// The item whose address is in slot `d`, put there itself.
    fn takeAt(c: *Compiler, d: u32, ty: Ty) Failed!void {
        try c.load(d);
        try c.bytes(&.{ 0x48, 0x89, 0xc1 }); // mov rcx, rax
        try c.takeValue(true, ty, d);
    }

    /// What vectors that turn out to hold `ty` were taken to hold is wrong.
    fn wrongItem(c: *Compiler, line: ?Line, ty: Ty) error{No} {
        const g = &c.maps;
        if (line) |x| {
            if (g.nsites == g.sites.len) return error.No;
            for (g.sites[0..g.nsites]) |s| if (s.at == x.site) return error.No;
            c.better = g.*;
            c.better.?.sites[g.nsites] = .{ .at = x.site, .ty = ty };
            c.better.?.nsites += 1;
        } else if (!g.item_found) {
            c.better = g.*;
            c.better.?.item = ty;
            c.better.?.item_found = true;
        }
        return error.No;
    }

    /// what is since the mark, as a vector
    fn closeVec(c: *Compiler, b: *Body) Failed!void {
        const s = &b.now.?;
        if (s.nmarks == 0) return error.No;
        const from = s.marks[s.nmarks - 1];
        for (from..s.depth) |i| try c.made(b, @intCast(i));
        s.nmarks -= 1;
        const n = s.depth - from;
        if (n == 0) {
            const ty = for (c.maps.sites[0..c.maps.nsites]) |x| {
                if (x.at == c.here) break x.ty;
            } else c.maps.item;
            if (try c.newRow(b, ty)) return;
            return c.callRecords(&Vecs.make, try push(b, vecTy(c.vm, ty) orelse return error.No), 0, 0);
        }
        const ty = tyAt(s.kinds, from);
        for (from..s.depth) |i| if (s.boxes[i] != 0 or tyAt(s.kinds, i) != ty) return error.No;
        s.depth = from;
        try c.callRecords(&Vecs.make, try push(b, vecTy(c.vm, ty) orelse return error.No), n, @intFromEnum(ty));
    }

    /// An empty vector that gets a name, as `newTable`.
    fn newRow(c: *Compiler, b: *Body, ty: Ty) Failed!bool {
        const next = c.next orelse return false;
        if (next != .local_set or c.maps.no_tables or b.root != null and b.root.?.region) return false;
        const k = try local(b, next.local_set);
        const known = b.local_known >> @intCast(k) & 1 != 0;
        if (known and (c.row(b.local_box[k]) == null or c.row(b.local_box[k]).?.ty != ty)) return false;
        const box = if (known) b.local_box[k] else try c.object(.{ .row = .{ .local = try hidden(b), .ty = ty, .site = c.here } });
        if (c.onStack(b, box)) return error.No;
        c.tables = true;
        const d = try push(b, .num);
        try c.callRecords(&Vecs.newRow, d, 0, 0);
        try c.load(d);
        try c.storeLocal(c.row(box).?.local);
        b.now.?.boxes[d] = box;
        return true;
    }

    /// Is a table or row about to be changed put back under its name at once, with nothing
    /// else that has it?
    fn goesHome(c: *Compiler, b: *Body, box: u8) Failed!void {
        const next = c.next orelse return error.No;
        if (next != .local_set or b.local_box[try local(b, next.local_set)] != box or c.onStack(b, box)) return error.No;
    }

    fn append(c: *Compiler, b: *Body) Failed!void {
        const depth = b.now.?.depth;
        if (depth < 2) return error.No;
        try c.made(b, depth - 1);
        try c.settle(b, 1);
        const x = try popValue(b);
        const m = try pop(b);
        if (c.row(m.box)) |t| {
            if (x.ty != t.ty) return c.wrongItem(t, x.ty);
            try c.goesHome(b, m.box);
            try c.take(x.d);
            try c.slot(&.{ 0x48, 0x8b, 0x8c, 0x24 }, t.local); // mov rcx, row
            try c.bytes(&.{ 0x48, 0x8b, 0x51, @offsetOf(Row, "len"), 0x48, 0x3b, 0x51, @offsetOf(Row, "room") }); // mov rdx, [rcx+len]; cmp rdx, [rcx+room]
            const full = try c.jump(&.{ 0x0f, 0x83 }); // jae
            // inc [rcx+len]; mov rcx, [rcx+items]; mov [rcx+rdx*8], rax
            try c.bytes(&.{ 0x48, 0xff, 0x41, @offsetOf(Row, "len"), 0x48, 0x8b, 0x49, @offsetOf(Row, "items"), 0x48, 0x89, 0x04, 0xd1 });
            const done = try c.jump(&.{0xe9});
            c.patch(full, c.out.items.len);
            try c.store(x.d);
            try c.loadLocal(t.local);
            try c.store(m.d);
            try c.callRecords(&Vecs.grow, m.d, 0, 0);
            c.patch(done, c.out.items.len);
            _ = try again(b, m);
            return;
        }
        if (m.box != 0) return error.No;
        if (x.ty != itemTy(c.vm, m.ty) orelse return error.No) return c.wrongItem(null, x.ty);
        try c.callRecords(&Vecs.add, try push(b, m.ty), 0, @intFromEnum(x.ty));
    }

    /// `assoc` on a vector: what is replaced has to be of the same kind.
    fn replace(c: *Compiler, b: *Body, m: Item, i: Item, x: Item) Failed!void {
        if (i.ty != .num) return error.No;
        if (c.row(m.box)) |t| {
            if (x.ty != t.ty) return c.wrongItem(t, x.ty);
            try c.goesHome(b, m.box);
            try c.take(x.d);
            try c.slot(&.{ 0x48, 0x8b, 0x93 }, i.d); // mov rdx, [i]
            try c.slot(&.{ 0x48, 0x8b, 0x8c, 0x24 }, t.local); // mov rcx, row
            try c.bytes(&.{ 0x48, 0x3b, 0x51, @offsetOf(Row, "len") }); // cmp rdx, [rcx+len]
            try c.bail(&.{ 0x0f, 0x83 }); // jae
            try c.bytes(&.{ 0x48, 0x8b, 0x49, @offsetOf(Row, "items"), 0x48, 0x89, 0x04, 0xd1 }); // mov rcx, [rcx+items]; mov [rcx+rdx*8], rax
            _ = try again(b, m);
            return;
        }
        if (x.ty != itemTy(c.vm, m.ty).?) return error.No;
        try c.callRecords(&Vecs.assoc, try push(b, m.ty), 0, @intFromEnum(x.ty));
    }

    /// A chain so many below the top that has to be a vector now is made one. One that is
    /// only an argument stays as it is.
    fn settle(c: *Compiler, b: *Body, below: u32) Failed!void {
        const depth = b.now.?.depth;
        if (depth > below) try c.keep(b, depth - 1 - below);
    }
    fn keep(c: *Compiler, b: *Body, i: u32) Failed!void {
        const s = &b.now.?;
        const x = c.stream(s.boxes[i]) orelse return;
        if (x.source == .array and x.stages.len == 0) return;
        const d = s.depth;
        const ty = try c.loop(b, x, null, true);
        try c.load(d);
        try c.store(i);
        s.boxes[i] = 0;
        s.kinds = with(s.kinds, i, vecTy(c.vm, ty) orelse return error.No);
    }

    // ---- structs and unions as values ----

    /// The variant the word makes, if that is all it does.
    fn variantOf(c: *Compiler, w: *const Word) ?*const records.Record {
        if (w.impl != .code) return null;
        const ops = w.impl.code.ops;
        if (ops.len != 2 or ops[0] != .push or ops[0].push != .record or ops[1] != .call) return null;
        const of = ops[0].push.record;
        return if (of.type.is_union and ops[1].call == c.vm.kernel.words.get("variant")) of else null;
    }
    fn leavesVariant(c: *Compiler, code: *const Code) ?Ty {
        if (code.ops.len == 0) return null;
        const last_op = code.ops[code.ops.len - 1];
        if (last_op != .call) return null;
        return recordTy(c.vm, (c.variantOf(last_op.call) orelse return null).type);
    }

    /// Call one of `Records` on the slots from `d` on.
    fn callRecords(c: *Compiler, f: anytype, d: u32, about: usize, kinds: u64) Failed!void {
        try c.site(.store);
        try c.bytes(&.{ 0x48, 0x8d, 0xbb }); // lea rdi, [rbx+d]
        try c.imm32(@as(i64, d) * 8);
        try c.bytes(&.{ 0x48, 0xbe }); // mov rsi, about
        try c.word(about);
        try c.bytes(&.{ 0x48, 0xba }); // mov rdx, kinds
        try c.word(kinds);
        try c.bytes(&.{ 0x48, 0xb9 }); // mov rcx, vm
        try c.word(@intFromPtr(c.vm));
        try c.callZig(@intFromPtr(f));
    }

    fn makeVariant(c: *Compiler, b: *Body, of: *const records.Record) Failed!void {
        const t = of.type;
        const ty = recordTy(c.vm, t) orelse return error.No;
        if (t.kinds[of.tag] == .none) {
            try c.constant(@bitCast(@intFromPtr(of)));
            return c.store(try push(b, ty));
        }
        const depth = b.now.?.depth;
        if (depth == 0) return error.No;
        try c.made(b, depth - 1);
        const x = try popValue(b);
        try c.load(x.d);
        try c.checkField(t, of.tag, x.ty);
        const seen = &c.vm.known[ty.record().?].seen[of.tag];
        if (seen.* == null) seen.* = x.ty;
        try c.callRecords(&Records.wrap, x.d, @intFromPtr(of), @intFromEnum(x.ty));
        _ = try push(b, ty);
    }

    /// May field or variant `i` hold what is in rax, of kind `ty`?
    fn checkField(c: *Compiler, t: *const records.Type, i: usize, ty: Ty) Failed!void {
        switch (t.kinds[i]) {
            .map => if (ty.holds() == null) return error.No,
            .vec => if (ty.vec() == null) return error.No,
            .record => {
                const n = ty.record() orelse return error.No;
                if (c.vm.known[n].type != (t.of[i] orelse t)) return error.No;
            },
            else => |k| try c.check(k, ty),
        }
    }

    /// A struct in slot `i` that was not built yet is.
    fn made(c: *Compiler, b: *Body, i: u32) Failed!void {
        const s = &b.now.?;
        try c.keep(b, i);
        const x = c.built(s.boxes[i]) orelse return;
        const ty = recordTy(c.vm, x.type) orelse return error.No;
        const from = s.depth;
        const n: u32 = @intCast(x.fields.len);
        if (from + n > max_slots or n > 10) return error.No;
        b.max = @max(b.max, from + n);
        var kinds: u64 = 0;
        for (x.fields, 0..) |f, k| {
            const seen = &c.vm.known[ty.record().?].seen[k];
            if (seen.* == null) seen.* = f.ty;
            kinds |= @as(u64, @intFromEnum(f.ty)) << @intCast(kind_bits * k);
            try c.loadLocal(f.local);
            try c.store(from + @as(u32, @intCast(k)));
        }
        if (n == 0) b.max = @max(b.max, from + 1);
        try c.callRecords(&Records.build, from, @intFromPtr(x.type), kinds);
        try c.load(from);
        try c.store(i);
        s.boxes[i] = 0;
        s.kinds = with(s.kinds, i, ty);
    }

    /// Field or variant `i` of the value whose address is in rax goes to slot `d`, taken to
    /// be of kind `ty`; if it is not, that is for the interpreter.
    fn takeOut(c: *Compiler, t: *const records.Type, i: usize, ty: Ty, d: u32) Failed!void {
        try c.bytes(&.{ 0x48, 0x8b, 0x48, @offsetOf(records.Record, "values") }); // mov rcx, [rax+values]
        const at = if (t.is_union) 0 else i;
        try c.bytes(&.{ 0x48, 0x8d, 0x89 }); // lea rcx, [rcx+at]
        try c.imm32(@intCast(at * @sizeOf(Value)));
        // most kinds say all there is to know
        return c.takeValue(t.kinds[i] == .num or t.kinds[i] == .any, ty, d);
    }

    /// The value whose address is in rcx goes to slot `d`. `look`: it may be of another kind.
    fn takeValue(c: *Compiler, look: bool, ty: Ty, d: u32) Failed!void {
        const l = Layout.of().?;
        const tag: ?std.meta.Tag(Value) = switch (ty) {
            .num => .int,
            .float => .float,
            .flag => .boolean,
            .str => .str,
            .ratio, .nums, .decimals, .texts => {
                try c.bytes(&.{ 0x48, 0x89, 0xc8 }); // mov rax, rcx
                try c.store(d);
                return c.callRecords(&Records.unwrap, d, 0, @intFromEnum(ty));
            },
            _ => if (ty.record() != null) .record else .vec,
        };
        if (look) {
            try c.bytes(&.{ 0x80, 0x79, l.tag, @intFromEnum(tag.?) }); // cmp byte [rcx+tag], tag
            try c.bail(&.{ 0x0f, 0x85 }); // jne
        }
        try c.bytes(switch (ty) {
            .flag => &.{ 0x0f, 0xb6, 0x41, l.at }, // movzx eax, byte [rcx+at]
            .str => &.{ 0x48, 0x8d, 0x41, l.at }, // lea rax, [rcx+at]: laid out as a `Head`
            else => &.{ 0x48, 0x8b, 0x41, l.at }, // mov rax, [rcx+at]
        });
        if (ty.record()) |n| {
            try c.bytes(&.{ 0x48, 0xba }); // mov rdx, type
            try c.word(@intFromPtr(c.vm.known[n].type));
            try c.bytes(&.{ 0x48, 0x39, 0x50, @offsetOf(records.Record, "type") }); // cmp [rax+type], rdx
            try c.bail(&.{ 0x0f, 0x85 });
        }
        try c.store(d);
    }

    /// `match`: the ops of its arms start at `from`.
    fn match(c: *Compiler, b: *Body, m: *const vm_mod.Match, from: usize) Failed!void {
        const x = try popValue(b);
        const t = c.vm.known[x.ty.record() orelse return error.No].type;
        if (!t.is_union) return error.No;
        // one that leaves out a variant, or has one too many, is an error every time
        var named: usize = 0;
        for (t.fields) |f| {
            for (m.arms) |a| {
                if (a.name.ptr == f.ptr) break;
            } else {
                if (m.other == null) return error.No;
                continue;
            }
            named += 1;
        }
        if (named != m.arms.len) return error.No;
        try c.load(x.d);
        try c.bytes(&.{ 0x8b, 0x50, @offsetOf(records.Record, "tag") }); // mov edx, [rax+tag]
        for (m.arms) |a| {
            const i = t.find(a.name).?;
            try c.bytes(&.{ 0x83, 0xfa, @intCast(i) }); // cmp edx, i
            const before = b.now;
            if (t.kinds[i] == .none) {
                if (a.bound) try c.bail(&.{ 0x0f, 0x84 }) else try c.goTo(b, &.{ 0x0f, 0x84 }, from + a.at); // je
                continue;
            }
            // what compiled code cannot hold is not here either
            const ty = fieldTy(c.vm, x.ty, i) orelse {
                try c.bail(&.{ 0x0f, 0x84 });
                continue;
            };
            const next = try c.jump(&.{ 0x0f, 0x85 }); // jne
            const d = try push(b, ty);
            try c.takeOut(t, i, ty, d);
            try c.goTo(b, &.{0xe9}, from + a.at);
            b.now = before;
            c.patch(next, c.out.items.len);
        }
        if (m.other) |at| {
            _ = try again(b, x);
            try c.goTo(b, &.{0xe9}, from + at);
        } else try c.bail(&.{0xe9});
        b.now = null;
    }

    /// What is left of tables and of structs when a body ends, as the values they stand for.
    fn freeze(c: *Compiler, b: *Body) Failed!void {
        const s = &b.now.?;
        for (0..s.depth) |i| {
            try c.made(b, @intCast(i));
            const d: u32 = @intCast(i);
            if (c.row(s.boxes[i])) |x| {
                try c.loadLocal(x.local);
                try c.store(d);
                try c.callRecords(&Vecs.freeze, d, 0, @intFromEnum(x.ty));
                s.boxes[i] = 0;
                s.kinds = with(s.kinds, i, vecTy(c.vm, x.ty) orelse return error.No);
                continue;
            }
            const t = c.table(s.boxes[i]) orelse continue;
            try c.loadLocal(t.local);
            try c.store(d);
            try c.callMaps(&Maps.freeze, d, .{ .key = c.maps.key, .value = c.maps.value });
            s.boxes[i] = 0;
            s.kinds = with(s.kinds, i, c.maps.value.mapOf().?);
        }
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
            // mov ecx, [rcx+rax*4]; movsx eax, cx; shr ecx, 16; inc ecx; shl rcx, 32; or rax, rcx:
            // 16 bits each, the denominator less one (arrays.zig), to 32 bits each (`pack`)
            .r32 => &.{ 0x8b, 0x0c, 0x81, 0x0f, 0xbf, 0xc1, 0xc1, 0xe9, 16, 0xff, 0xc1, 0x48, 0xc1, 0xe1, 32, 0x48, 0x09, 0xc8 },
            else => return error.No,
        });
        try c.store(try push(b, switch (m.elem) {
            .f32, .f64 => .float,
            .r32 => .ratio,
            else => .num,
        }));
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
        // mov rcx, rax; shr rcx, 32; dec ecx; shl ecx, 16; movzx eax, ax; or eax, ecx
        if (m.elem == .r32) try c.bytes(&.{ 0x48, 0x89, 0xc1, 0x48, 0xc1, 0xe9, 32, 0xff, 0xc9, 0xc1, 0xe1, 16, 0x0f, 0xb7, 0xc0, 0x09, 0xc8 });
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
        for (from..s.depth) |i| try c.made(b, @intCast(i));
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
            try c.checkField(t, i, ty);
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
            // 32 bits for each part is what one is here (`pack`)
            .r64, .r128 => if (ty != .ratio) return error.No,
            .r32 => {
                if (ty != .ratio) return error.No;
                // the numerator is the low half: the same when only 16 bits of it are read
                try c.bytes(&.{ 0x48, 0x0f, 0xbf, 0xc8, 0x39, 0xc1 }); // movsx rcx, ax; cmp ecx, eax
                try c.bail(&.{ 0x0f, 0x85 }); // jne
                // the denominator is the high half, and never negative
                try c.bytes(&.{ 0x48, 0x89, 0xc1, 0x48, 0xc1, 0xe9, 47 }); // mov rcx, rax; shr rcx, 47
                try c.bail(&.{ 0x0f, 0x85 }); // jnz
            },
            .num => if (!ty.number()) return error.No,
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
        if (c.stream(x.box)) |s| return s;
        const ptr = try hidden(b);
        const len = try hidden(b);
        if (c.row(x.box)) |t| {
            for ([_]u8{ @offsetOf(Row, "items"), @offsetOf(Row, "len") }, [_]u32{ ptr, len }) |from, to| {
                try c.loadLocal(t.local);
                try c.bytes(&.{ 0x48, 0x8b, 0x40, from }); // mov rax, [rax+from]
                try c.storeLocal(to);
            }
            return .{ .source = .{ .array = .{ .ptr = ptr, .len = len, .ty = t.ty, .row = x.box } }, .stages = &.{} };
        }
        if (x.box != 0) return error.No;
        const ty = itemTy(c.vm, x.ty) orelse return error.No;
        // above what may still be on the way: a start and a quotation
        const d = x.d + 3;
        if (d + 2 > max_slots) return error.No;
        b.max = @max(b.max, d + 2);
        try c.load(x.d);
        try c.store(d);
        try c.callRecords(&Vecs.spread, d, 0, @intFromEnum(ty));
        for ([_]u32{ ptr, len }, d..) |to, at| {
            try c.load(@intCast(at));
            try c.storeLocal(to);
        }
        return .{ .source = .{ .array = .{ .ptr = ptr, .len = len, .ty = ty } }, .stages = &.{} };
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
                _ = try c.loop(b, s, .{ .quote = q, .init = init }, false);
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
    /// What `code` takes and leaves on the stack, followed from `height`, when it is only
    /// arithmetic and stack words and words made of those: then it can be put in the loop
    /// that uses it. Null when it is anything else, or reaches below what it was given.
    fn plain(c: *Compiler, code: *const Code, height: u32, deep: u32) ?u32 {
        if (code.nslots != 0 or code.ops.len > 24 or deep == 4) return null;
        var h = height;
        for (code.ops) |op| switch (op) {
            .push => |v| {
                if (tyOf(v) == null) return null;
                h += 1;
            },
            .call => |w| if (c.primOf(w)) |p| {
                const in: u32, const out: u32 = switch (p) {
                    .add, .sub, .mul, .div, .mod, .eq, .lt, .@"and", .@"or" => .{ 2, 1 },
                    .not => .{ 1, 1 },
                    .dup => .{ 1, 2 },
                    .drop => .{ 1, 0 },
                    .swap => .{ 2, 2 },
                    .over => .{ 2, 3 },
                    else => return null,
                };
                if (h < in) return null;
                h = h - in + out;
            } else {
                if (w.impl != .code or walker(w) != null) return null;
                h = c.plain(w.impl.code, h, deep + 1) orelse return null;
            },
            else => return null,
        };
        return h;
    }

    /// Run the quotation on the `n` values from slot `d`, of the kinds in `given`: its one
    /// result is left in slot `d`, and what kind that is returned. A plain one is put here,
    /// which lets its values stay in registers; any other is called.
    fn apply(c: *Compiler, b: *Body, q: Quote, job_at: usize, d: u32, n: u32, given: Kinds) Failed!Ty {
        const top = d + n + @as(u32, @intCast(q.caps.len));
        if (top > max_slots) return error.No;
        b.max = @max(b.max, top);
        for (q.caps, d + n..) |cap, at| {
            try c.loadLocal(cap.local);
            try c.store(@intCast(at));
        }
        if (c.plain(q.code, top - d, 0) == 1) {
            const was = b.now.?;
            defer b.now = was;
            b.now.?.depth = d;
            for (0..n) |i| _ = try push(b, tyAt(given, i));
            for (q.caps) |cap| _ = try push(b, cap.ty);
            c.next = null;
            try c.inPlace(b, q.code);
            const left = b.now.?;
            if (left.depth != d + 1 or left.boxes[d] != 0) return error.No;
            return tyAt(left.kinds, d);
        }
        try c.site(.store);
        if (d != 0) try c.slot(&.{ 0x48, 0x8d, 0x9b }, d); // lea rbx, [rbx+d]
        try c.calls.append(c.a, .{ .at = try c.jump(&.{0xe8}), .job = job_at });
        if (d != 0) {
            try c.bytes(&.{ 0x48, 0x8d, 0x9b }); // lea rbx, [rbx-d]
            try c.imm32(-@as(i64, d) * 8);
        }
        try c.site(.load);
        return tyAt(c.jobs.items[job_at].out, 0);
    }

    fn increment(c: *Compiler, local_at: u32) Failed!void {
        try c.loadLocal(local_at);
        try c.bytes(&.{ 0x48, 0x83, 0xc0, 0x01 }); // add rax, 1
        try c.storeLocal(local_at);
    }

    /// Walk a stream: fold it, or with no quotation count what comes out of it.
    fn loop(c: *Compiler, b: *Body, s: Stream, fold: ?struct { quote: Quote, init: Item }, collect: bool) Failed!Ty {
        const index = try hidden(b);
        const item = try hidden(b);
        const acc = try hidden(b);
        const into = if (collect) try hidden(b) else 0;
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

        const limit = switch (s.source) {
            .count => |n| n,
            .array => |a| a.len,
        };
        if (collect) {
            try c.loadLocal(limit);
            try c.store(d);
            try c.callRecords(&Vecs.space, d, 0, 0);
            try c.load(d);
            try c.storeLocal(into);
        }
        const top = c.out.items.len;
        c.nrecent = 0;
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
            const out = try c.apply(b, stage.quote, j, d, 1, with(0, 0, ty));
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
            const left = try c.apply(b, f.quote, j, d, 2, with(with(0, 0, acc_ty), 1, ty));
            // what it leaves is what it is given next
            if (left != acc_ty) return error.No;
            try c.load(d);
            try c.storeLocal(acc);
            if (seen) |at| {
                try c.constant(1);
                try c.storeLocal(at);
            }
        } else {
            if (collect) {
                try c.load(d);
                try c.slot(&.{ 0x48, 0x8b, 0x8c, 0x24 }, into); // mov rcx, into
                try c.slot(&.{ 0x48, 0x8b, 0x94, 0x24 }, acc); // mov rdx, acc
                try c.bytes(&.{ 0x48, 0x89, 0x04, 0xd1 }); // mov [rcx+rdx*8], rax
            }
            try c.increment(acc);
        }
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
        if (collect) {
            try c.loadLocal(into);
            try c.store(d);
            try c.loadLocal(acc);
            try c.store(d + 1);
            try c.callRecords(&Vecs.gather, d, 0, @intFromEnum(ty));
            return ty;
        }
        try c.loadLocal(acc);
        try c.store(try push(b, acc_ty));
        return ty;
    }

    /// Is the body short and made of primitives and words like itself, so that it can be
    /// put in place of a call?
    fn small(c: *Compiler, code: *const Code, deep: u32) bool {
        if (code.nslots != 0 or code.ops.len > 12 or deep == 4) return false;
        for (code.ops) |op| switch (op) {
            // a word that makes a box is compiled as a word, not put in place
            .call => |w| if (c.primOf(w) == .box or c.primOf(w) == null and (w.impl != .code or !c.small(w.impl.code, deep + 1))) return false,
            .push => |v| if (v != .str and tyOf(v) == null) return false,
            else => return false,
        };
        return true;
    }

    fn inPlace(c: *Compiler, b: *Body, code: *const Code) Failed!void {
        const next = c.next;
        for (code.ops, 1..) |op, n| {
            c.next = if (n == code.ops.len) next else null;
            switch (op) {
                .push => |v| try c.literal(b, v),
                .call => |w| {
                    try c.depend(w);
                    if (c.primOf(w)) |p| try c.prim(b, p) else try c.inPlace(b, w.impl.code);
                },
                else => unreachable,
            }
        }
    }

    /// What `constant` made of the word: values to push, and nothing to do.
    fn constantOf(w: *const Word) ?[]const Value {
        if (w.impl != .closure or w.impl.closure.code.ops.len != 0) return null;
        return w.impl.closure.curried;
    }

    /// The value of a constant, which the word it is in keeps.
    fn held(c: *Compiler, b: *Body, v: Value) Failed!void {
        const x: usize = switch (v) {
            .map => |m| @intFromPtr(m),
            .record => |m| @intFromPtr(m),
            .vec => |m| @intFromPtr(m),
            else => return c.literal(b, v),
        };
        const ty = tyGiven(c.vm, v) orelse return error.No;
        try c.constant(@bitCast(x));
        try c.store(try push(b, ty));
    }

    fn literal(c: *Compiler, b: *Body, v: Value) Failed!void {
        switch (v) {
            .int, .boolean, .float, .rat => {
                const ty = tyOf(v) orelse return error.No;
                const start = c.out.items.len;
                try c.constant(raw(v, ty).?);
                const d = try push(b, ty);
                try c.store(d);
                if (v == .int) c.note(.{ .what = .{ .num = v.int }, .d = d, .start = start });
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
            for (values) |v| try c.held(b, v);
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
            if (x.box == 0) {
                const t = c.vm.known[x.ty.record() orelse return error.No].type;
                if (t.is_union) return error.No;
                const i = t.find(name) orelse return error.No;
                const ty = fieldTy(c.vm, x.ty, i) orelse return error.No;
                try c.take(x.d);
                return c.takeOut(t, i, ty, try push(b, ty));
            }
            const r = c.built(x.box) orelse return error.No;
            const field = r.fields[r.type.find(name) orelse return error.No];
            try c.loadLocal(field.local);
            return c.store(try push(b, field.ty));
        }
        if (c.variantOf(w)) |of| {
            try c.depend(w);
            return c.makeVariant(b, of);
        }
        if (walker(w)) |kind| {
            try c.depend(w);
            return c.walk(b, kind);
        }
        // one with names of its own, or with blocks, is not put in place
        const flat = w.impl.code.nslots == 0 and for (w.impl.code.ops) |op| {
            if (op != .push and op != .call) break false;
        } else true;
        if (flat and try c.partOfChain(b, w)) {
            const code = w.impl.code;
            if (b.inlined == 16) return error.No;
            b.inlined += 1;
            defer b.inlined -= 1;
            try c.depend(w);
            c.next = null;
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
        const depth = b.now.?.depth;
        if (depth < nin) return error.No;
        for (depth - nin..depth) |i| try c.made(b, @intCast(i));
        const s = b.now.?;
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
        c.nrecent = 0;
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
                c.nrecent = 0;
                if (b.now) |here| try meet(&b, i, here);
                b.now = b.shapes[i] orelse s;
            } else if (b.now != null) b.shapes[i] = b.now;
            b.places[i] = c.out.items.len;
            if (i == ops.len) break;
            if (b.now == null) continue;
            c.here = @intFromPtr(&ops[i]);
            c.next = if (i + 1 < ops.len and b.shapes[i + 1] == null) ops[i + 1] else null;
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
                    const start = c.out.items.len;
                    try c.loadLocal(k);
                    try c.store(d);
                    c.note(.{ .what = .{ .local = k }, .d = d, .start = start });
                },
                .local_set => |to| {
                    const k = try local(&b, to);
                    try c.settle(&b, 0);
                    const v = try pop(&b);
                    if (c.mem(v.box)) |m| {
                        try c.setMem(&b, k, m);
                        continue;
                    }
                    if (c.built(v.box)) |r| {
                        try c.setStruct(&b, k, r);
                        continue;
                    }
                    if (c.table(v.box) != null or c.row(v.box) != null) {
                        try nameTable(&b, k, v.box);
                        continue;
                    }
                    try c.setLocal(&b, k, v);
                    if (v.box != 0) continue;
                    try c.take(v.d);
                    try c.storeLocal(k);
                },
                .jump => |n| {
                    try c.goTo(&b, &.{0xe9}, i + 1 + n);
                    b.now = null;
                },
                .branch => |x| {
                    const flag = try popValue(&b);
                    if (flag.ty != .flag) return error.No;
                    if (c.last(flag.d)) |r| if (r.what == .flag) {
                        c.undo();
                        try c.goTo(&b, &.{ 0x0f, 0x80 | r.what.flag ^ 1 }, i + 1 + x.to);
                        continue;
                    };
                    try c.take(flag.d);
                    try c.bytes(&.{ 0x48, 0x85, 0xc0 }); // test rax, rax
                    try c.goTo(&b, &.{ 0x0f, 0x84 }, i + 1 + x.to);
                },
                // the way back comes here
                .loop_top => c.nrecent = 0,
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
                    const bit = @as(u32, 1) << @intCast(by);
                    if (x.stepped) b.ones &= ~bit else b.ones |= bit;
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
                    const by = try local(&b, x.slot + 2);
                    c.nrecent = 0;
                    if (b.ones >> @intCast(by) & 1 != 0) {
                        try c.loadLocal(index);
                        try c.slot(&.{ 0x48, 0x3b, 0x84, 0x24 }, limit); // cmp rax, limit
                        try c.goTo(&b, &.{ 0x0f, 0x8d }, target); // jge
                        try c.store(try push(&b, .num));
                        continue;
                    }
                    try c.loadLocal(by);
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
                    const by = try local(&b, x.slot + 2);
                    try c.loadLocal(index);
                    if (b.ones >> @intCast(by) & 1 != 0) {
                        // it was below the limit, so there is a next number
                        try c.bytes(&.{ 0x48, 0x83, 0xc0, 0x01 }); // add rax, 1
                        try c.storeLocal(index);
                        try c.goTo(&b, &.{0xe9}, i + 1 - x.back);
                        b.now = null;
                        continue;
                    }
                    try c.slot(&.{ 0x48, 0x03, 0x84, 0x24 }, by); // add rax, step
                    // a step past the largest number ends the loop
                    const fits = try c.jump(&.{ 0x0f, 0x81 }); // jno
                    try c.loadLocal(try local(&b, x.slot + 1));
                    c.patch(fits, c.out.items.len);
                    try c.storeLocal(index);
                    try c.goTo(&b, &.{0xe9}, i + 1 - x.back);
                    b.now = null;
                },
                .match => |m| try c.match(&b, m, i + 1),
                .@"try" => {
                    c.hopeless = true;
                    return error.No;
                },
            }
        }

        // a body that only ever ends in a jump leaves what is at the other end of it
        if (b.now == null) for (c.jobs.items[j].tails.items) |t| {
            if (t != j) c.jobs.items[j].out = c.jobs.items[t].out;
        };
        if (b.now != null) {
            try c.freeze(&b);
            const end = b.now.?;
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
        0x48, 0x89, 0xfb, 0x49, 0x89, 0xf4, 0x49, 0x89, 0xd5, 0x49,
        0x89, 0xe6, 0xff, 0xd1, 0x31, 0xc0, 0xeb, 0x08,
        // giving up: back to the stack as it was
        0x4c, 0x89,
        0xf4, 0xb8, 0x01, 0x00, 0x00, 0x00, 0x41, 0x5f, 0x41, 0x5e,
        0x41, 0x5d, 0x41, 0x5c, 0x5b, 0x5d, 0xc3,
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
            c.better = null;
            var failed = false;
            try c.bytes(&trampoline);
            for (c.jobs.items) |*x| x.tails.clearRetainingCapacity();
            var assumed: std.ArrayList(Kinds) = .empty;
            var j: usize = 0;
            while (j < c.jobs.items.len) : (j += 1) {
                while (assumed.items.len < c.jobs.items.len) try assumed.append(c.a, c.jobs.items[assumed.items.len].out);
                c.body(j) catch |e| {
                    if (e != error.No or c.hopeless) return e;
                    // perhaps for what another was taken to leave: once more, if that was wrong
                    failed = true;
                };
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
            if (failed) return error.No;
            for (c.calls.items) |x| c.patch(x.at, c.jobs.items[x.job].at);
            for (c.bails.items) |at| c.patch(at, give_up);
            return;
        }
        return error.No;
    }
};

/// How to divide by `k`, over 2 and no power of two, by multiplying: the high part of
/// `times` the number, read as a whole number from 0 to 2^64, shifted right by `shift`,
/// and one more for a negative number. (Warren, Hacker's Delight, chapter 10.)
fn inverse(k: i32) struct { times: i64, shift: u8 } {
    const by: u128 = @intCast(k);
    // the least shift with which no number up to 2^63 is rounded the wrong way
    const worst = (@as(u128, 1) << 63) - 1 - (@as(u128, 1) << 63) % by;
    var p: u7 = 64;
    while (@as(u256, 1) << p <= @as(u256, worst) * (by - (@as(u128, 1) << p) % by)) p += 1;
    const m: u64 = @intCast(((@as(u128, 1) << p) + by - (@as(u128, 1) << p) % by) / by);
    return .{ .times = @bitCast(m), .shift = p - 64 };
}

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
    var maps: Guess = .{};
    while (true) {
        var better: ?Guess = null;
        return compileWith(vm, w, given, hopeless, maps, &better) catch |e| {
            if (e == error.No) if (better) |g| {
                maps = g;
                continue;
            };
            return e;
        };
    }
}

fn compileWith(vm: *Vm, w: *Word, given: Given, hopeless: *bool, maps: Guess, better: *?Guess) Failed!?*Unit {
    var arena: std.heap.ArenaAllocator = .init(std.heap.page_allocator);
    defer arena.deinit();
    var c: Compiler = .{ .vm = vm, .a = arena.allocator(), .polls = given.task, .maps = maps };
    defer hopeless.* = c.hopeless;
    // each of these can come once
    defer better.* = c.better orelse if (c.tables and !maps.no_tables) without: {
        var g = maps;
        g.no_tables = true;
        break :without g;
    } else null;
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
