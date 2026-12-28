//! Arrays and buffers: numbers of one sized kind, packed side by side. An array never
//! changes, like a vector; a buffer is changed in place, like a box.
const std = @import("std");
const vm_mod = @import("vm.zig");
const records = @import("record.zig");
const rational = @import("rational.zig");
const frac = @import("prims.zig").frac;
const Vm = vm_mod.Vm;
const Value = vm_mod.Value;
const Vec = vm_mod.Vec;
const Error = vm_mod.Error;
const Kind = records.FieldKind;

pub const Array = struct {
    elem: Kind,
    /// the whole storage; a view made by `skip` shares it
    bytes: []u8,
    start: usize,
    len: usize,

    /// A fraction in four bytes. The denominator is kept less one, so that zero bytes, as new
    /// memory is, are 0/1. Compiled code reads and writes it too (jit.zig).
    const Fraction = packed struct(u32) { num: i16, under: u16 };

    pub fn width(k: Kind) usize {
        return switch (k) {
            .i8, .u4, .u7, .u8 => 1,
            .i16, .u16 => 2,
            .i32, .u32, .f32, .r32 => 4,
            else => 8,
        };
    }

    /// the bytes of the items
    pub fn items(x: Array) []u8 {
        const w = width(x.elem);
        return x.bytes[x.start * w ..][0 .. x.len * w];
    }

    fn at(x: Array, i: usize, comptime T: type) *align(1) T {
        return @ptrCast(x.items().ptr + i * @sizeOf(T));
    }

    pub fn get(x: Array, i: usize) Value {
        return switch (x.elem) {
            .i8 => .{ .int = x.at(i, i8).* },
            .i16 => .{ .int = x.at(i, i16).* },
            .i32 => .{ .int = x.at(i, i32).* },
            .u4, .u7, .u8 => .{ .int = x.at(i, u8).* },
            .u16 => .{ .int = x.at(i, u16).* },
            .u32 => .{ .int = x.at(i, u32).* },
            // a u64 is only ever stored from a value that was an i64
            .i64, .u64 => .{ .int = x.at(i, i64).* },
            .f32 => .{ .float = x.at(i, f32).* },
            .f64 => .{ .float = x.at(i, f64).* },
            .r32 => {
                const r = x.at(i, Fraction).*;
                return .{ .rat = .{ .num = r.num, .den = @as(i64, r.under) + 1 } };
            },
            else => unreachable,
        };
    }

    pub fn set(x: Array, i: usize, v: Value) error{ TypeMismatch, OutOfRange }!void {
        try x.elem.check(v);
        switch (x.elem) {
            .i8 => x.at(i, i8).* = @intCast(v.int),
            .i16 => x.at(i, i16).* = @intCast(v.int),
            .i32 => x.at(i, i32).* = @intCast(v.int),
            .u4, .u7, .u8 => x.at(i, u8).* = @intCast(v.int),
            .u16 => x.at(i, u16).* = @intCast(v.int),
            .u32 => x.at(i, u32).* = @intCast(v.int),
            .i64, .u64 => x.at(i, i64).* = v.int,
            .f32 => x.at(i, f32).* = @floatCast(v.float),
            .f64 => x.at(i, f64).* = v.float,
            .r32 => x.at(i, Fraction).* = .{ .num = @intCast(v.rat.num), .under = @intCast(v.rat.den - 1) },
            else => unreachable,
        }
    }

    pub fn same(a: Array, b: Array) bool {
        if (a.elem != b.elem or a.len != b.len) return false;
        for (0..a.len) |i| if (!vm_mod.valuesEqual(a.get(i), b.get(i))) return false;
        return true;
    }
};

/// the kind `name` names, if arrays can hold it
pub fn elementKind(name: []const u8) ?Kind {
    const k = std.meta.stringToEnum(Kind, name) orelse return null;
    return switch (k) {
        .i8, .i16, .i32, .i64, .u4, .u7, .u8, .u16, .u32, .u64, .f32, .f64, .r32 => k,
        else => null,
    };
}

/// `len` zeros
pub fn make(a: std.mem.Allocator, elem: Kind, len: usize) Error!*Array {
    const size = std.math.mul(usize, len, Array.width(elem)) catch return error.OutOfRange;
    if (size > 1 << 30) return error.OutOfRange;
    const bytes = try a.alloc(u8, size);
    @memset(bytes, 0);
    const x = try a.create(Array);
    x.* = .{ .elem = elem, .bytes = bytes, .start = 0, .len = len };
    return x;
}

/// a copy of its own
pub fn copy(a: std.mem.Allocator, from: Array) Error!*Array {
    const x = try make(a, from.elem, from.len);
    @memcpy(x.bytes, from.items());
    return x;
}

/// an array or a buffer, to read
fn popAny(vm: *Vm) Error!Array {
    return switch (try vm.pop()) {
        .array => |x| x.*,
        .buffer => |x| x.*,
        else => error.TypeMismatch,
    };
}
fn popArray(vm: *Vm) Error!*const Array {
    return switch (try vm.pop()) {
        .array => |x| x,
        else => error.TypeMismatch,
    };
}
fn popBuffer(vm: *Vm) Error!*Array {
    return switch (try vm.pop()) {
        .buffer => |x| x,
        else => error.TypeMismatch,
    };
}
fn popElem(vm: *Vm) Error!Kind {
    return switch (try vm.pop()) {
        .kw => |k| elementKind(k) orelse error.TypeMismatch,
        else => error.TypeMismatch,
    };
}

fn of(vm: *Vm, elem: Kind, values: []const Value) Error!*Array {
    const x = try make(vm.a, elem, values.len);
    for (values, 0..) |v, i| try x.set(i, v);
    return x;
}

fn marked(vm: *Vm) Error!*Array {
    const elem = try popElem(vm);
    const mark = vm.marks.pop() orelse return error.Syntax;
    if (mark > vm.stack.items.len) return error.StackUnderflow;
    const x = try of(vm, elem, vm.stack.items[mark..]);
    vm.stack.shrinkRetainingCapacity(mark);
    return x;
}

/// what `#u8[ ]` runs
fn markArray(vm: *Vm) Error!void {
    const x = try marked(vm);
    try vm.push(.{ .array = x });
}
/// what `*u8[ ]` runs
fn markBuffer(vm: *Vm) Error!void {
    const x = try marked(vm);
    try vm.push(.{ .buffer = x });
}
/// ( n kind -- buf )  what `buffer kind` runs
fn newBuffer(vm: *Vm) Error!void {
    const elem = try popElem(vm);
    const n = try vm.popInt();
    if (n < 0) return error.OutOfRange;
    const x = try make(vm.a, elem, @intCast(n));
    try vm.push(.{ .buffer = x });
}
/// ( vec kind -- array )  what `>array kind` runs
fn toArray(vm: *Vm) Error!void {
    const elem = try popElem(vm);
    const v = try @import("prims.zig").popVec(vm);
    const x = try make(vm.a, elem, v.len);
    for (0..v.len) |i| try x.set(i, v.get(i));
    try vm.push(.{ .array = x });
}
/// ( array|buf|list -- vec )
fn toVec(vm: *Vm) Error!void {
    if (vm.stack.getLastOrNull()) |top| if (top == .list or top == .vec or top == .lazy) {
        return vm.push(.{ .vec = try @import("prims.zig").popVec(vm) });
    };
    const x = try popAny(vm);
    const values = try vm.a.alloc(Value, x.len);
    for (values, 0..) |*v, i| v.* = x.get(i);
    const out = try vm.a.create(Vec);
    out.* = try Vec.fromSlice(vm.a, values);
    try vm.push(.{ .vec = out });
}
/// ( array -- buf )
fn thaw(vm: *Vm) Error!void {
    const x = try popArray(vm);
    try vm.push(.{ .buffer = try copy(vm.a, x.*) });
}
/// ( buf -- array )
fn freeze(vm: *Vm) Error!void {
    const x = try popBuffer(vm);
    try vm.push(.{ .array = try copy(vm.a, x.*) });
}
/// ( buf i x -- )
fn setItem(vm: *Vm) Error!void {
    const v = try vm.pop();
    const i = try vm.popInt();
    const x = try popBuffer(vm);
    if (i < 0 or i >= x.len) return error.OutOfRange;
    try x.set(@intCast(i), v);
}
/// ( buf x -- )  every item x
fn fill(vm: *Vm) Error!void {
    const v = try vm.pop();
    const x = try popBuffer(vm);
    try x.elem.check(v);
    for (0..x.len) |i| try x.set(i, v);
}

fn isFloat(k: Kind) bool {
    return k == .f32 or k == .f64;
}

/// ( a b -- c )  item by item
fn add(vm: *Vm) Error!void {
    const b = try popArray(vm);
    const a = try popArray(vm);
    if (a.elem != b.elem) return error.TypeMismatch;
    if (a.len != b.len) return error.OutOfRange;
    const out = try make(vm.a, a.elem, a.len);
    for (0..a.len) |i| {
        const v: Value = if (isFloat(a.elem))
            .{ .float = a.get(i).float + b.get(i).float }
        else if (a.elem == .r32)
            .{ .rat = try rational.add(try frac(a.get(i)), try frac(b.get(i))) }
        else
            .{ .int = std.math.add(i64, a.get(i).int, b.get(i).int) catch return error.OutOfRange };
        try out.set(i, v);
    }
    try vm.push(.{ .array = out });
}
/// ( a x -- b )  every item times x
fn times(vm: *Vm) Error!void {
    const x = try vm.pop();
    const a = try popArray(vm);
    const out = try make(vm.a, a.elem, a.len);
    if (isFloat(a.elem)) {
        if (x != .float and x != .int and x != .rat) return error.TypeMismatch;
        const by = vm_mod.number(x).?;
        for (0..a.len) |i| try out.set(i, .{ .float = a.get(i).float * by });
    } else if (a.elem == .r32) {
        if (x != .int and x != .rat) return error.TypeMismatch;
        const by = try frac(x);
        for (0..a.len) |i| try out.set(i, .{ .rat = try rational.mul(try frac(a.get(i)), by) });
    } else {
        if (x != .int) return error.TypeMismatch;
        for (0..a.len) |i| try out.set(i, .{ .int = std.math.mul(i64, a.get(i).int, x.int) catch return error.OutOfRange });
    }
    try vm.push(.{ .array = out });
}

pub const Entry = struct { []const u8, *const fn (*Vm) Error!void };

pub const words = [_]Entry{
    .{ "mark>array", markArray },
    .{ "mark>buffer", markBuffer },
    .{ "new-buffer", newBuffer },
    .{ "to-array", toArray },
    .{ ">vec", toVec },
    .{ "thaw", thaw },
    .{ "freeze", freeze },
    .{ "set!", setItem },
    .{ "fill!", fill },
    .{ "array+", add },
    .{ "array*", times },
};
