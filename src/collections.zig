//! The words that work on every collection: `get`, `has?`, `add`, `remove` and `concat`.
//! Each does what fits the collection it is given.
const std = @import("std");
const vm_mod = @import("vm.zig");
const prims = @import("prims.zig");
const sets = @import("sets.zig");
const at = @import("words_at.zig");
const sorted = @import("sorted.zig");
const lazy = @import("lazy.zig");
const arrays = @import("arrays.zig");
const Vm = vm_mod.Vm;
const Value = vm_mod.Value;
const Vec = vm_mod.Vec;
const Map = vm_mod.Map;
const Error = vm_mod.Error;

/// ( coll key -- x )  what is at a position, under a key or in a field; an error if nothing
fn get(vm: *Vm) Error!void {
    const key = try vm.pop();
    const x: Value = switch (try vm.pop()) {
        .vec => |v| v.get(try at.position(key, v.len)),
        .list => |l| l.get(try at.position(key, l.len)),
        .lazy => |s| if (key == .int) try lazy.get(vm, s, key.int) else return error.TypeMismatch,
        .sorted_map => |t| (try sorted.find(t, key)) orelse return if (sorted.isKey(key)) error.OutOfRange else error.TypeMismatch,
        inline .array, .buffer => |a| a.get(try at.position(key, a.len)),
        .map => |m| blk: {
            if (!vm_mod.isKey(key)) return error.TypeMismatch;
            break :blk m.get(key) orelse return error.OutOfRange;
        },
        .record => |r| blk: {
            break :blk r.values[try at.field(r, key)];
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
        .lazy => |s| try lazy.find(vm, s, x) != null,
        .vec => |v| for (0..v.len) |i| {
            if (try lazy.same(vm, v.get(i), x)) break true;
        } else false,
        inline .array, .buffer, .list => |a| for (0..a.len) |i| {
            if (try lazy.same(vm, a.get(i), x)) break true;
        } else false,
        .set, .map => |m| vm_mod.isKey(x) and m.get(x) != null,
        .sorted_set, .sorted_map => |t| try sorted.find(t, x) != null,
        else => return error.TypeMismatch,
    };
    try vm.push(.{ .boolean = found });
}

/// ( coll x -- coll' )  x at the end of a vector, at the front of a list, or in a set
fn add(vm: *Vm) Error!void {
    if (lazy.below(vm, 1)) return lazy.adds(vm);
    const x = try vm.pop();
    switch (try vm.pop()) {
        .vec => |v| try vm.push(try prims.vecValue(vm, try v.push(vm.a, x))),
        .set => |s| try vm.push(try sets.value(vm, try sets.with(vm, s.*, x))),
        .list => |l| try vm.push(try sorted.listValue(vm, try l.push(vm.a, x))),
        .sorted_set => |t| try vm.push(try sorted.setValue(vm, try sorted.put(vm, t.*, x, .ok))),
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
                if (!try lazy.same(vm, item, x)) try kept.append(vm.a, item);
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
        .list => |l| {
            var kept: std.ArrayList(Value) = .empty;
            defer kept.deinit(vm.a);
            const items = try vm.a.alloc(Value, l.len);
            defer vm.a.free(items);
            l.copyTo(items);
            for (items) |item| if (!try lazy.same(vm, item, x)) try kept.append(vm.a, item);
            try vm.push(try sorted.listValue(vm, try vm_mod.List.empty.before(vm.a, kept.items)));
        },
        .sorted_set => |t| try vm.push(try sorted.setValue(vm, try sorted.without(vm, t.*, x))),
        .sorted_map => |t| try vm.push(try sorted.mapValue(vm, try sorted.without(vm, t.*, x))),
        else => return error.TypeMismatch,
    }
}

/// `base` with the entries of `more`, which win
fn merged(vm: *Vm, base: Map, more: Value) Error!Map {
    const entries = (try sorted.pairs(vm, more)).?;
    defer vm.a.free(entries);
    var out = base;
    for (entries) |e| out = try out.put(vm.a, e.key, e.value);
    return out;
}

/// ( a b -- c )  two of a kind joined: strings, vectors or lists, arrays, maps or sets. What it
/// makes is as the first: sorted, or a list, if that is
fn concat(vm: *Vm) Error!void {
    if (lazy.below(vm, 0) or lazy.below(vm, 1)) return lazy.concats(vm);
    const b = try vm.pop();
    const a = try vm.pop();
    switch (a) {
        .str => |x| {
            if (b != .str) return error.TypeMismatch;
            try vm.push(.{ .str = try @import("strings.zig").concat(vm, x, b.str) });
        },
        .vec => |x| {
            const more = switch (b) {
                .vec => |v| v,
                .list => |l| try sorted.vecOf(vm, l),
                else => return error.TypeMismatch,
            };
            var out = x.*;
            for (0..more.len) |i| out = try out.push(vm.a, more.get(i));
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
            if (!sorted.isMap(b)) return error.TypeMismatch;
            try vm.push(try prims.mapValue(vm, try merged(vm, x.*, b)));
        },
        .set => |x| {
            if (!sorted.isSet(b)) return error.TypeMismatch;
            try vm.push(try sets.value(vm, try merged(vm, x.*, b)));
        },
        .sorted_map => |t| {
            if (!sorted.isMap(b)) return error.TypeMismatch;
            try vm.push(try sorted.mapValue(vm, try sorted.merged(vm, t.*, b)));
        },
        .sorted_set => |t| {
            if (!sorted.isSet(b)) return error.TypeMismatch;
            try vm.push(try sorted.setValue(vm, try sorted.merged(vm, t.*, b)));
        },
        .list => |l| {
            const items = try vm.a.alloc(Value, l.len);
            defer vm.a.free(items);
            l.copyTo(items);
            // it shares a list that comes after it
            const more: vm_mod.List = switch (b) {
                .list => |x| x.*,
                .vec => |v| blk: {
                    const last = try vm.a.alloc(Value, v.len);
                    defer vm.a.free(last);
                    v.copyTo(last);
                    break :blk try vm_mod.List.empty.before(vm.a, last);
                },
                else => return error.TypeMismatch,
            };
            try vm.push(try sorted.listValue(vm, try more.before(vm.a, items)));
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
