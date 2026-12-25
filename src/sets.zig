//! Sets: values with no order, each at most once, never changed. A set is a map from its
//! members, so it shares most of its memory with the set it was made from. Members are
//! what may be a map's key: numbers, bools, strings, keywords and vectors of these.
const std = @import("std");
const vm_mod = @import("vm.zig");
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

fn pop(vm: *Vm) Error!*const Map {
    return switch (try vm.pop()) {
        .set => |s| s,
        else => error.TypeMismatch,
    };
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

/// the members, to be freed by the caller
fn entries(vm: *Vm, s: *const Map) Error![]Map.Entry {
    const out = try vm.a.alloc(Map.Entry, s.count);
    s.copyTo(out);
    return out;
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
    const v = switch (try vm.pop()) {
        .vec => |v| v,
        else => return error.TypeMismatch,
    };
    var s: Map = .empty;
    for (0..v.len) |i| s = try with(vm, s, v.get(i));
    try vm.push(try value(vm, s));
}

/// ( set -- vec )  in no particular order
fn members(vm: *Vm) Error!void {
    const s = try pop(vm);
    const es = try entries(vm, s);
    defer vm.a.free(es);
    const items = try vm.a.alloc(Value, es.len);
    for (items, es) |*item, e| item.* = e.key;
    const v = try vm.a.create(Vec);
    v.* = try Vec.fromSlice(vm.a, items);
    try vm.push(.{ .vec = v });
}

/// ( set x -- set' )  without x
fn disj(vm: *Vm) Error!void {
    const x = try vm.pop();
    const s = try pop(vm);
    if (!vm_mod.isKey(x)) return error.TypeMismatch;
    try vm.push(try value(vm, try s.remove(vm.a, x)));
}

/// ( a b -- set )  in either
fn unionP(vm: *Vm) Error!void {
    const b = try pop(vm);
    const a = try pop(vm);
    // add the fewer to the more
    const big = if (a.count >= b.count) a else b;
    const small = if (a.count >= b.count) b else a;
    var out = big.*;
    const es = try entries(vm, small);
    defer vm.a.free(es);
    for (es) |e| out = try out.put(vm.a, e.key, .ok);
    try vm.push(try value(vm, out));
}

/// those of `a` that are in `b`, or with `keep` false those that are not
fn filtered(vm: *Vm, a: *const Map, b: *const Map, keep: bool) Error!Value {
    var out = a.*;
    const es = try entries(vm, a);
    defer vm.a.free(es);
    for (es) |e| if ((b.get(e.key) != null) != keep) {
        out = try out.remove(vm.a, e.key);
    };
    return value(vm, out);
}

/// ( a b -- set )  in both
fn intersect(vm: *Vm) Error!void {
    const b = try pop(vm);
    const a = try pop(vm);
    try vm.push(try filtered(vm, a, b, true));
}

/// ( a b -- set )  in a and not in b
fn difference(vm: *Vm) Error!void {
    const b = try pop(vm);
    const a = try pop(vm);
    try vm.push(try filtered(vm, a, b, false));
}

/// ( a b -- ? )  is every member of a in b
fn subset(vm: *Vm) Error!void {
    const b = try pop(vm);
    const a = try pop(vm);
    var all = a.count <= b.count;
    if (all) {
        const es = try entries(vm, a);
        defer vm.a.free(es);
        for (es) |e| {
            if (b.get(e.key) == null) {
                all = false;
                break;
            }
        }
    }
    try vm.push(.{ .boolean = all });
}

pub const Entry = struct { []const u8, *const fn (*Vm) Error!void };

pub const words = [_]Entry{
    .{ "mark>set", markSet },
    .{ ">set", toSet },
    .{ "members", members },
    .{ "disj", disj },
    .{ "union", unionP },
    .{ "intersect", intersect },
    .{ "difference", difference },
    .{ "subset?", subset },
};
