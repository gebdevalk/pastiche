//! `set`, `rem` and `index`: storing, removing and finding in any collection. The
//! collection lies deepest, and a value comes before where it goes. An index below 0
//! counts from the end, as it does for `get`.
const std = @import("std");
const vm_mod = @import("vm.zig");
const prims = @import("prims.zig");
const sets = @import("sets.zig");
const arrays = @import("arrays.zig");
const Vm = vm_mod.Vm;
const Value = vm_mod.Value;
const Vec = vm_mod.Vec;
const Error = vm_mod.Error;

/// where `key` points in `len` items: -1 is the last
pub fn position(key: Value, len: usize) Error!usize {
    if (key != .int) return error.TypeMismatch;
    const n: i64 = @intCast(len);
    const i = if (key.int < 0) key.int +| n else key.int;
    if (i < 0 or i >= n) return error.OutOfRange;
    return @intCast(i);
}

pub fn field(r: anytype, key: Value) Error!usize {
    if (key != .kw or r.type.is_union) return error.TypeMismatch;
    return r.type.find(key.kw) orelse error.OutOfRange;
}

/// ( c x k -- c' )  a buffer is changed where it is, and left
fn store(vm: *Vm) Error!void {
    const key = try vm.pop();
    const x = try vm.pop();
    switch (try vm.pop()) {
        .vec => |v| try vm.push(try prims.vecValue(vm, try v.set(vm.a, try position(key, v.len), x))),
        .map => |m| {
            if (!vm_mod.isKey(key)) return error.TypeMismatch;
            try vm.push(try prims.mapValue(vm, try m.put(vm.a, key, x)));
        },
        .array => |a| {
            const i = try position(key, a.len);
            const changed = try arrays.copy(vm.a, a.*);
            try changed.set(i, x);
            try vm.push(.{ .array = changed });
        },
        .buffer => |b| {
            try b.set(try position(key, b.len), x);
            try vm.push(.{ .buffer = b });
        },
        .record => |r| {
            const i = try field(r, key);
            try r.type.check(i, x);
            const items = try vm.a.dupe(Value, r.values);
            items[i] = x;
            try vm.push(try prims.recordValue(vm, r.type, items));
        },
        else => return error.TypeMismatch,
    }
}

/// ( c k -- c' )  without the item at an index, the key of a map or the member of a set
fn without(vm: *Vm) Error!void {
    const key = try vm.pop();
    switch (try vm.pop()) {
        .vec => |v| {
            const gone = try position(key, v.len);
            var kept: std.ArrayList(Value) = .empty;
            defer kept.deinit(vm.a);
            for (0..v.len) |i| if (i != gone) try kept.append(vm.a, v.get(i));
            try vm.push(try prims.vecValue(vm, try Vec.fromSlice(vm.a, kept.items)));
        },
        .set => |s| {
            if (!vm_mod.isKey(key)) return error.TypeMismatch;
            try vm.push(try sets.value(vm, try s.remove(vm.a, key)));
        },
        .map => |m| {
            if (!vm_mod.isKey(key)) return error.TypeMismatch;
            try vm.push(try prims.mapValue(vm, try m.remove(vm.a, key)));
        },
        else => return error.TypeMismatch,
    }
}

/// ( c x -- k )  the first index of x, a key that holds it, or where it starts in a string;
/// nil if it is not there
fn find(vm: *Vm) Error!void {
    const x = try vm.pop();
    const found: Value = switch (try vm.pop()) {
        .str => |s| if (x != .str)
            return error.TypeMismatch
        else if (std.mem.indexOf(u8, s, x.str)) |i| .{ .int = @intCast(i) } else .nil,
        .vec => |v| for (0..v.len) |i| {
            if (vm_mod.valuesEqual(v.get(i), x)) break Value{ .int = @intCast(i) };
        } else .nil,
        inline .array, .buffer => |a| for (0..a.len) |i| {
            if (vm_mod.valuesEqual(a.get(i), x)) break Value{ .int = @intCast(i) };
        } else .nil,
        .map => |m| blk: {
            const entries = try vm.a.alloc(vm_mod.Map.Entry, m.count);
            defer vm.a.free(entries);
            m.copyTo(entries);
            break :blk for (entries) |e| {
                if (vm_mod.valuesEqual(e.value, x)) break e.key;
            } else .nil;
        },
        else => return error.TypeMismatch,
    };
    try vm.push(found);
}

pub const Entry = struct { []const u8, *const fn (*Vm) Error!void };

pub const words = [_]Entry{
    .{ "set", store },
    .{ "rem", without },
    .{ "index", find },
};
