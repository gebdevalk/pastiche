//! Sets: values with no order, each at most once, never changed. A set is a map from its
//! members, so it shares most of its memory with the set it was made from. Members are
//! what may be a map's key: numbers, bools, strings, keywords and vectors of these.
const std = @import("std");
const vm_mod = @import("vm.zig");
const prims = @import("prims.zig");
const sorted = @import("sorted.zig");
const Vm = vm_mod.Vm;
const Value = vm_mod.Value;
const Map = vm_mod.Map;
const Vec = vm_mod.Vec;
const Error = vm_mod.Error;

pub fn value(vm: *Vm, m: Map) Error!Value {
    const p = try vm.a.create(Map);
    p.* = m;
    return .{ .set = p };
}

/// `s` with `x` in it
pub fn with(vm: *Vm, s: Map, x: Value) Error!Map {
    if (!vm_mod.isKey(x)) return error.TypeMismatch;
    return s.put(vm.a, x, .ok);
}

fn of(vm: *Vm, items: []const Value) Error!Value {
    var s: Map = .empty;
    for (items) |x| s = try with(vm, s, x);
    return value(vm, s);
}

/// the members of any set, to be freed by the caller; of a sorted one, in order
fn membersOf(vm: *Vm, s: Value) Error![]sorted.Pair {
    if (!sorted.isSet(s)) return error.TypeMismatch;
    return (try sorted.pairs(vm, s)).?;
}
fn holds(s: Value, x: Value) Error!bool {
    return switch (s) {
        .set => |m| m.get(x) != null,
        .sorted_set => |t| try sorted.find(t, x) != null,
        else => error.TypeMismatch,
    };
}

/// everything since the mark, as a set
fn markSet(vm: *Vm) Error!void {
    const mark = vm.marks.pop() orelse return error.Syntax;
    if (mark > vm.stack.items.len) return error.StackUnderflow;
    const s = try of(vm, vm.stack.items[mark..]);
    vm.stack.shrinkRetainingCapacity(mark);
    try vm.push(s);
}

/// ( vec -- set )
fn toSet(vm: *Vm) Error!void {
    const v = try prims.popVec(vm);
    var s: Map = .empty;
    for (0..v.len) |i| s = try with(vm, s, v.get(i));
    try vm.push(try value(vm, s));
}

/// ( set -- vec )  in no particular order, but those of a sorted set in theirs
fn members(vm: *Vm) Error!void {
    const es = try membersOf(vm, try vm.pop());
    defer vm.a.free(es);
    const items = try vm.a.alloc(Value, es.len);
    for (items, es) |*item, e| item.* = e.key;
    try vm.push(try prims.vecValue(vm, try Vec.fromSlice(vm.a, items)));
}

/// those of `a` that are in `b`, or with `keep` false those that are not
fn filtered(vm: *Vm, a: Value, b: Value, keep: bool) Error!Value {
    const es = try membersOf(vm, a);
    defer vm.a.free(es);
    if (a == .sorted_set) {
        var out = a.sorted_set.*;
        for (es) |e| if (try holds(b, e.key) != keep) {
            out = try out.remove(vm.a, e.key);
        };
        return sorted.setValue(vm, out);
    }
    var out = a.set.*;
    for (es) |e| if (try holds(b, e.key) != keep) {
        out = try out.remove(vm.a, e.key);
    };
    return value(vm, out);
}

/// ( a b -- set )  in both
fn intersect(vm: *Vm) Error!void {
    const b = try vm.pop();
    const a = try vm.pop();
    if (!sorted.isSet(b)) return error.TypeMismatch;
    try vm.push(try filtered(vm, a, b, true));
}

/// ( a b -- set )  in a and not in b
fn difference(vm: *Vm) Error!void {
    const b = try vm.pop();
    const a = try vm.pop();
    if (!sorted.isSet(b)) return error.TypeMismatch;
    try vm.push(try filtered(vm, a, b, false));
}

/// ( a b -- ? )  is every member of a in b
fn subset(vm: *Vm) Error!void {
    const b = try vm.pop();
    const es = try membersOf(vm, try vm.pop());
    defer vm.a.free(es);
    if (!sorted.isSet(b)) return error.TypeMismatch;
    try vm.push(.{ .boolean = for (es) |e| {
        if (!try holds(b, e.key)) break false;
    } else true });
}

pub const Entry = struct { []const u8, *const fn (*Vm) Error!void };

pub const words = [_]Entry{
    .{ "mark>set", markSet },
    .{ ">set", toSet },
    .{ "members", members },
    .{ "intersect", intersect },
    .{ "difference", difference },
    .{ "subset?", subset },
};
