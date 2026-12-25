//! Calling C: `c-function name "library" "symbol" ( i32 f64 -- str )` makes a word that
//! calls a function of a shared library.
//!
//! There is no libffi here. In the calling convention of x86-64 and arm64, whole numbers
//! and pointers go in one set of registers and decimals in another, each in their order,
//! whatever the order between the two. So one shape of call, filling six of the first and
//! eight of the second, fits every function that takes no more and is not variadic.
const std = @import("std");
const builtin = @import("builtin");
const vm_mod = @import("vm.zig");
const Vm = vm_mod.Vm;
const signature = @import("signature.zig");
const Value = vm_mod.Value;
const Error = vm_mod.Error;

const max_ints = 6;
const max_floats = 8;
/// declarations stay for the run and are read by every thread, so they are on no heap
const gpa = std.heap.page_allocator;

pub const supported = builtin.cpu.arch == .x86_64 or builtin.cpu.arch == .aarch64;

pub const Type = enum {
    i32,
    i64,
    u32,
    u64,
    f32,
    f64,
    str,
    ptr,

    fn isFloat(t: Type) bool {
        return t == .f32 or t == .f64;
    }
};

pub const Foreign = struct {
    address: *const anyopaque,
    args: []const Type,
    result: ?Type,
};

const Ints = fn (i64, i64, i64, i64, i64, i64, f64, f64, f64, f64, f64, f64, f64, f64) callconv(.c) i64;
const Floats = fn (i64, i64, i64, i64, i64, i64, f64, f64, f64, f64, f64, f64, f64, f64) callconv(.c) f64;

fn refuse(vm: *Vm, comptime why: []const u8, args: anytype) Error {
    vm.err_token = std.fmt.allocPrint(vm.a, why, args) catch return error.OutOfMemory;
    return error.Failed;
}

fn typeOf(c: Type) signature.T {
    return .{ .kind = if (c == .str) .str else .num };
}

/// `c-function name "library" "symbol" ( types -- type )`. An empty library name is the
/// program itself and the C library it is linked to.
fn declare(vm: *Vm) Error!void {
    if (vm.builders.items.len != 0) return error.Syntax;
    const lx = vm.lex orelse return error.Syntax;
    const from = lx.tok_start;
    const name = try vm.nextWordToken();
    try vm.checkName(name);
    try vm.warnIfReplaces(name, lx.tok_start);
    const library = try string(vm);
    const symbol = try string(vm);
    if (!std.mem.eql(u8, try vm.nextWordToken(), "(")) return error.Syntax;
    var args: std.ArrayList(Type) = .empty;
    var result: ?Type = null;
    var after = false;
    var ints: usize = 0;
    var floats: usize = 0;
    while (true) {
        const word = try vm.nextWordToken();
        if (std.mem.eql(u8, word, ")")) break;
        if (std.mem.eql(u8, word, "--")) {
            if (after) return error.Syntax;
            after = true;
            continue;
        }
        const t = std.meta.stringToEnum(Type, word) orelse return refuse(vm, "c-function: {s} is no C type: i32 i64 u32 u64 f32 f64 str ptr", .{word});
        if (after) {
            if (result != null) return refuse(vm, "c-function: a C function gives at most one result", .{});
            result = t;
        } else {
            if (t.isFloat()) floats += 1 else ints += 1;
            try args.append(gpa, t);
        }
    }
    if (!after) return error.Syntax;
    if (ints > max_ints or floats > max_floats) return refuse(vm, "c-function: at most {d} whole numbers and pointers, and {d} decimals", .{ max_ints, max_floats });
    if (!supported) return refuse(vm, "c-function: not on this processor", .{});

    if (vm.data_only) return refuse(vm, "c-function: not in a file that only describes", .{});
    const word = try vm.getOrCreateWord(name);
    // when only reading the source, nothing is opened
    if (!vm.dry) {
        const lib_z = try vm.a.dupeZ(u8, library);
        const handle = std.c.dlopen(if (library.len == 0) null else lib_z.ptr, .{ .NOW = true }) orelse
            return refuse(vm, "c-function: cannot open the library {s}", .{library});
        const address = std.c.dlsym(handle, (try vm.a.dupeZ(u8, symbol)).ptr) orelse
            return refuse(vm, "c-function: no {s} in {s}", .{ symbol, library });
        const f = try gpa.create(Foreign);
        f.* = .{ .address = address, .args = args.items, .result = result };
        const index = vm.foreign.items.len;
        try vm.foreign.append(vm.a, f);
        const ops = try vm.a.dupe(vm_mod.Op, &.{ .{ .push = .{ .int = @intCast(index) } }, .{ .call = vm.kernel.words.get("c-call").? } });
        const code = try vm.a.create(vm_mod.Code);
        code.* = .{ .ops = ops, .nslots = 0 };
        word.impl = .{ .code = code };
    } else try vm.stub(word);
    // the C types say what the word takes and leaves
    const sig = try vm.a.create(signature.Sig);
    const in = try vm.a.alloc(signature.T, args.items.len);
    for (in, args.items) |*t, c| t.* = typeOf(c);
    const out = try vm.a.alloc(signature.T, if (result == null) 0 else 1);
    if (result) |r| out[0] = typeOf(r);
    sig.* = .{ .in = in, .out = out, .text = try vm.a.dupe(u8, lx.src[from..lx.pos]) };
    if (std.mem.lastIndexOfScalar(u8, sig.text, '(')) |i| sig.text = sig.text[i..];
    word.sig = sig;
    word.pure = false;
    vm.noteDefined(word, try vm.a.dupe(u8, lx.src[from..lx.pos]));
    vm.said = lx.pos;
    vm.last_def = word;
}

fn string(vm: *Vm) Error![]const u8 {
    const t = (try vm.lex.?.next(vm.a)) orelse return error.Syntax;
    return switch (t) {
        .string => |s| s,
        else => error.Syntax,
    };
}

/// ( args... n -- result? )  what a word made by `c-function` runs
fn call(vm: *Vm) Error!void {
    const n = try vm.popInt();
    if (n < 0 or n >= vm.foreign.items.len) return error.OutOfRange;
    const f = vm.foreign.items[@intCast(n)];
    if (vm.stack.items.len < f.args.len) return error.StackUnderflow;
    const given = vm.stack.items[vm.stack.items.len - f.args.len ..];
    var ints = [_]i64{0} ** max_ints;
    var floats = [_]f64{0} ** max_floats;
    var i: usize = 0;
    var j: usize = 0;
    for (f.args, given) |t, v| {
        if (t.isFloat()) {
            const x = vm_mod.number(v) orelse return error.TypeMismatch;
            // a C float is read from the low half of the register
            floats[j] = if (t == .f64) x else @bitCast(@as(u64, @as(u32, @bitCast(@as(f32, @floatCast(x))))));
            j += 1;
            continue;
        }
        ints[i] = switch (t) {
            .str => blk: {
                if (v != .str) return error.TypeMismatch;
                if (std.mem.indexOfScalar(u8, v.str, 0) != null) return error.OutOfRange;
                break :blk @bitCast(@as(u64, @intFromPtr((try vm.a.dupeZ(u8, v.str)).ptr)));
            },
            // a buffer's bytes, for C to read and write; a number is an address it gave
            .ptr => switch (v) {
                .int => |x| x,
                .nil => 0,
                .buffer => |b| @bitCast(@as(u64, @intFromPtr(b.items().ptr))),
                else => return error.TypeMismatch,
            },
            else => blk: {
                if (v != .int) return error.TypeMismatch;
                const fits = switch (t) {
                    .i32 => std.math.cast(i32, v.int) != null,
                    .u32 => std.math.cast(u32, v.int) != null,
                    .u64 => v.int >= 0,
                    else => true,
                };
                if (!fits) return error.OutOfRange;
                break :blk v.int;
            },
        };
        i += 1;
    }
    // what was printed comes before what C prints
    vm.out.flush() catch return error.Failed;
    const a = ints;
    const x = floats;
    var out: ?Value = null;
    if (f.result != null and f.result.?.isFloat()) {
        const g: *const Floats = @ptrCast(@alignCast(f.address));
        const r = g(a[0], a[1], a[2], a[3], a[4], a[5], x[0], x[1], x[2], x[3], x[4], x[5], x[6], x[7]);
        out = .{ .float = if (f.result.? == .f64) r else @as(f32, @bitCast(@as(u32, @truncate(@as(u64, @bitCast(r)))))) };
    } else {
        const g: *const Ints = @ptrCast(@alignCast(f.address));
        const r = g(a[0], a[1], a[2], a[3], a[4], a[5], x[0], x[1], x[2], x[3], x[4], x[5], x[6], x[7]);
        if (f.result) |t| out = switch (t) {
            .i32 => .{ .int = @as(i32, @truncate(r)) },
            .u32 => .{ .int = @as(u32, @truncate(@as(u64, @bitCast(r)))) },
            .u64 => .{ .int = if (r < 0) return error.OutOfRange else r },
            .i64, .ptr => .{ .int = r },
            .str => if (r == 0) .nil else blk: {
                const s: [*:0]const u8 = @ptrFromInt(@as(u64, @bitCast(r)));
                break :blk .{ .str = try vm.a.dupe(u8, std.mem.span(s)) };
            },
            .f32, .f64 => unreachable,
        };
    }
    vm.stack.shrinkRetainingCapacity(vm.stack.items.len - f.args.len);
    if (out) |v| try vm.push(v);
}

pub const Entry = struct { []const u8, *const fn (*Vm) Error!void };
pub const words = [_]Entry{.{ "c-call", call }};
pub const immediates = [_]Entry{.{ "c-function", declare }};
