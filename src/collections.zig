//! The words that work on every collection: `get`, `has?`, `add`, `remove` and `concat`.
//! Each does what fits the collection it is given.
const std = @import("std");
const vm_mod = @import("vm.zig");
const prims = @import("prims.zig");
const sets = @import("sets.zig");
const arrays = @import("arrays.zig");
const Vm = vm_mod.Vm;
const Value = vm_mod.Value;
const Vec = vm_mod.Vec;
const Map = vm_mod.Map;
const Error = vm_mod.Error;

fn position(key: Value, len: usize) Error!usize {
    if (key != .int) return error.TypeMismatch;
    if (key.int < 0 or key.int >= len) return error.OutOfRange;
    return @intCast(key.int);
}

/// ( coll key -- x )  what is at a position, under a key or in a field; an error if nothing
fn get(vm: *Vm) Error!void {
    const key = try vm.pop();
    const x: Value = switch (try vm.pop()) {
        .vec => |v| v.get(try position(key, v.len)),
        inline .array, .buffer => |a| a.get(try position(key, a.len)),
        .map => |m| blk: {
            if (!vm_mod.isKey(key)) return error.TypeMismatch;
            break :blk m.get(key) orelse return error.OutOfRange;
        },
        .record => |r| blk: {
            if (key != .kw or r.type.is_union) return error.TypeMismatch;
            break :blk r.values[r.type.find(key.kw) orelse return error.OutOfRange];
        },
        else => return error.TypeMismatch,
    };
    try vm.push(x);
}

/// ( coll x -- ? )  a member of a vector, set or array, a key of a map, a part of a string
fn has(vm: *Vm) Error!void {
    const x = try vm.pop();
    const found = switch (try vm.pop()) {
        .str => |s| if (x == .str) std.mem.indexOf(u8, s, x.str) != null else return error.TypeMismatch,
        .vec => |v| for (0..v.len) |i| {
            if (vm_mod.valuesEqual(v.get(i), x)) break true;
        } else false,
        inline .array, .buffer => |a| for (0..a.len) |i| {
            if (vm_mod.valuesEqual(a.get(i), x)) break true;
        } else false,
        .set, .map => |m| vm_mod.isKey(x) and m.get(x) != null,
        else => return error.TypeMismatch,
    };
    try vm.push(.{ .boolean = found });
}

/// ( coll x -- coll' )  x at the end of a vector, or in a set
fn add(vm: *Vm) Error!void {
    const x = try vm.pop();
    switch (try vm.pop()) {
        .vec => |v| try vm.push(try prims.vecValue(vm, try v.push(vm.a, x))),
        .set => |s| try vm.push(try sets.value(vm, try sets.with(vm, s.*, x))),
        else => return error.TypeMismatch,
    }
}

/// ( coll x -- coll' )  without the member of a set, the key of a map, or every item of a
/// vector equal to x
fn remove(vm: *Vm) Error!void {
    const x = try vm.pop();
    switch (try vm.pop()) {
        .vec => |v| {
            var kept: std.ArrayList(Value) = .empty;
            defer kept.deinit(vm.a);
            for (0..v.len) |i| {
                const item = v.get(i);
                if (!vm_mod.valuesEqual(item, x)) try kept.append(vm.a, item);
            }
            try vm.push(try prims.vecValue(vm, try Vec.fromSlice(vm.a, kept.items)));
        },
        .set => |s| {
            if (!vm_mod.isKey(x)) return error.TypeMismatch;
            try vm.push(try sets.value(vm, try s.remove(vm.a, x)));
        },
        .map => |m| {
            if (!vm_mod.isKey(x)) return error.TypeMismatch;
            try vm.push(try prims.mapValue(vm, try m.remove(vm.a, x)));
        },
        else => return error.TypeMismatch,
    }
}

/// `base` with the entries of `more`, which win
fn merged(vm: *Vm, base: Map, more: *const Map) Error!Map {
    const entries = try vm.a.alloc(Map.Entry, more.count);
    defer vm.a.free(entries);
    more.copyTo(entries);
    var out = base;
    for (entries) |e| out = try out.put(vm.a, e.key, e.value);
    return out;
}

/// ( a b -- c )  two of a kind joined: strings, vectors, arrays, maps or sets
fn concat(vm: *Vm) Error!void {
    const b = try vm.pop();
    const a = try vm.pop();
    switch (a) {
        .str => |x| {
            if (b != .str) return error.TypeMismatch;
            try vm.push(.{ .str = try @import("strings.zig").concat(vm, x, b.str) });
        },
        .vec => |x| {
            if (b != .vec) return error.TypeMismatch;
            var out = x.*;
            for (0..b.vec.len) |i| out = try out.push(vm.a, b.vec.get(i));
            try vm.push(try prims.vecValue(vm, out));
        },
        .array => |x| {
            if (b != .array or b.array.elem != x.elem) return error.TypeMismatch;
            const len = std.math.add(usize, x.len, b.array.len) catch return error.OutOfRange;
            const out = try arrays.make(vm.a, x.elem, len);
            const first = x.items();
            @memcpy(out.bytes[0..first.len], first);
            @memcpy(out.bytes[first.len..], b.array.items());
            try vm.push(.{ .array = out });
        },
        .map => |x| {
            if (b != .map) return error.TypeMismatch;
            try vm.push(try prims.mapValue(vm, try merged(vm, x.*, b.map)));
        },
        .set => |x| {
            if (b != .set) return error.TypeMismatch;
            try vm.push(try sets.value(vm, try merged(vm, x.*, b.set)));
        },
        else => return error.TypeMismatch,
    }
}

pub const Entry = struct { []const u8, *const fn (*Vm) Error!void };

pub const words = [_]Entry{
    .{ "get", get },
    .{ "has?", has },
    .{ "add", add },
    .{ "remove", remove },
    .{ "concat", concat },
};
