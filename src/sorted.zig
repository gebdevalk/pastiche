//! Sorted maps and sets, and lists: `#sorted-map{ 1 :a }`, `#sorted-set{ 3 1 }` and
//! `( 1 2 )`. Like the other collections they never change. The keys of a sorted one
//! stand in the order of `<`, so they are all numbers, or all strings, keywords or vectors
//! of these. The words that work on every collection are in collections.zig and words_at.zig.
const std = @import("std");
const vm_mod = @import("vm.zig");
const prims = @import("prims.zig");
const sets = @import("sets.zig");
const Vm = vm_mod.Vm;
const Value = vm_mod.Value;
const Map = vm_mod.Map;
const Vec = vm_mod.Vec;
const List = vm_mod.List;
const Tree = vm_mod.Tree;
const Error = vm_mod.Error;

/// May `v` be a key here? One that is not a number is in no order.
pub fn isKey(v: Value) bool {
    return switch (v) {
        .int, .rat, .str, .kw => true,
        .float => |f| !std.math.isNan(f),
        .vec => |x| blk: {
            if (!vm_mod.descend()) break :blk false;
            defer vm_mod.ascend();
            break :blk for (0..x.len) |i| {
                if (!isKey(x.get(i))) break false;
            } else true;
        },
        else => false,
    };
}

pub fn mapValue(vm: *Vm, t: Tree) Error!Value {
    const p = try vm.a.create(Tree);
    p.* = t;
    return .{ .sorted_map = p };
}
pub fn setValue(vm: *Vm, t: Tree) Error!Value {
    const p = try vm.a.create(Tree);
    p.* = t;
    return .{ .sorted_set = p };
}
pub fn listValue(vm: *Vm, l: List) Error!Value {
    const p = try vm.a.create(List);
    p.* = l;
    return .{ .list = p };
}

pub fn put(vm: *Vm, t: Tree, key: Value, x: Value) Error!Tree {
    if (!isKey(key)) return error.TypeMismatch;
    return t.put(vm.a, key, x);
}
pub fn without(vm: *Vm, t: Tree, key: Value) Error!Tree {
    if (!isKey(key)) return error.TypeMismatch;
    return t.remove(vm.a, key);
}
/// what is under `key`; null too for a key that is of another kind than those there are
pub fn find(t: *const Tree, key: Value) Error!?Value {
    if (!isKey(key)) return null;
    const e = t.find(key) catch |e| return if (e == error.TypeMismatch) null else e;
    return if (e) |x| x.value else null;
}

pub const Pair = Tree.Entry;

/// the entries of any map or set, those of a sorted one in order; null for anything else
pub fn pairs(vm: *Vm, v: Value) Error!?[]Pair {
    switch (v) {
        .map, .set => |m| {
            const es = try vm.a.alloc(Map.Entry, m.count);
            defer vm.a.free(es);
            m.copyTo(es);
            const out = try vm.a.alloc(Pair, es.len);
            for (out, es) |*o, e| o.* = .{ .key = e.key, .value = e.value };
            return out;
        },
        .sorted_map, .sorted_set => |t| {
            const out = try vm.a.alloc(Pair, t.count());
            t.copyTo(out);
            return out;
        },
        else => return null,
    }
}
pub fn isMap(v: Value) bool {
    return v == .map or v == .sorted_map;
}
pub fn isSet(v: Value) bool {
    return v == .set or v == .sorted_set;
}

/// `t` with the entries of `more`, which win
pub fn merged(vm: *Vm, t: Tree, more: Value) Error!Tree {
    var out = t;
    const es = (try pairs(vm, more)).?;
    defer vm.a.free(es);
    for (es) |e| out = try put(vm, out, e.key, e.value);
    return out;
}

/// the items of a list as a vector
pub fn vecOf(vm: *Vm, l: *const List) Error!*const Vec {
    const items = try vm.a.alloc(Value, l.len);
    defer vm.a.free(items);
    l.copyTo(items);
    const out = try vm.a.create(Vec);
    out.* = try Vec.fromSlice(vm.a, items);
    return out;
}

fn since(vm: *Vm) Error![]const Value {
    const mark = vm.marks.pop() orelse return error.Syntax;
    if (mark > vm.stack.items.len) return error.StackUnderflow;
    return vm.stack.items[mark..];
}
/// everything since the mark, as a list
fn markList(vm: *Vm) Error!void {
    const items = try since(vm);
    const l = try listValue(vm, try List.empty.before(vm.a, items));
    vm.stack.shrinkRetainingCapacity(vm.stack.items.len - items.len);
    try vm.push(l);
}
fn markMap(vm: *Vm) Error!void {
    const items = try since(vm);
    if (items.len % 2 != 0) return error.OutOfRange;
    var t: Tree = .empty;
    var i: usize = 0;
    while (i < items.len) : (i += 2) t = try put(vm, t, items[i], items[i + 1]);
    const v = try mapValue(vm, t);
    vm.stack.shrinkRetainingCapacity(vm.stack.items.len - items.len);
    try vm.push(v);
}
fn markSet(vm: *Vm) Error!void {
    const items = try since(vm);
    var t: Tree = .empty;
    for (items) |x| t = try put(vm, t, x, .ok);
    const v = try setValue(vm, t);
    vm.stack.shrinkRetainingCapacity(vm.stack.items.len - items.len);
    try vm.push(v);
}

/// ( vec -- list )
fn toList(vm: *Vm) Error!void {
    const v = try vm.pop();
    if (v == .list) return vm.push(v);
    try vm.push(v);
    const all = try prims.popVec(vm);
    const items = try vm.a.alloc(Value, all.len);
    defer vm.a.free(items);
    all.copyTo(items);
    try vm.push(try listValue(vm, try List.empty.before(vm.a, items)));
}
/// ( map -- sorted )
fn toMap(vm: *Vm) Error!void {
    const v = try vm.pop();
    if (!isMap(v)) return error.TypeMismatch;
    try vm.push(if (v == .sorted_map) v else try mapValue(vm, try merged(vm, .empty, v)));
}
/// ( vec|set -- sorted )
fn toSet(vm: *Vm) Error!void {
    const v = try vm.pop();
    if (v == .sorted_set) return vm.push(v);
    if (v == .set) return vm.push(try setValue(vm, try merged(vm, .empty, v)));
    try vm.push(v);
    const items = try prims.popVec(vm);
    var t: Tree = .empty;
    for (0..items.len) |i| t = try put(vm, t, items.get(i), .ok);
    try vm.push(try setValue(vm, t));
}

fn part(vm: *Vm, comptime which: enum { from, after, until }) Error!void {
    const key = try vm.pop();
    const v = try vm.pop();
    const t = switch (v) {
        .sorted_map, .sorted_set => |t| t,
        else => return error.TypeMismatch,
    };
    if (!isKey(key)) return error.TypeMismatch;
    const out = if (which == .until) try t.until(vm.a, key) else try t.from(vm.a, key, which == .after);
    try vm.push(if (v == .sorted_map) try mapValue(vm, out) else try setValue(vm, out));
}
/// ( sorted key -- sorted' )  what is at key or later
fn from(vm: *Vm) Error!void {
    try part(vm, .from);
}
/// ( sorted key -- sorted' )  what is later than key
fn after(vm: *Vm) Error!void {
    try part(vm, .after);
}
/// ( sorted key -- sorted' )  what is before key
fn until(vm: *Vm) Error!void {
    try part(vm, .until);
}

fn edge(vm: *Vm, comptime high: bool) Error!void {
    const t = switch (try vm.pop()) {
        .sorted_map, .sorted_set => |t| t,
        else => return error.TypeMismatch,
    };
    if (t.count() == 0) return error.OutOfRange;
    try vm.push(t.nth(if (high) t.count() - 1 else 0).key);
}
/// ( sorted -- key )
fn lowest(vm: *Vm) Error!void {
    try edge(vm, false);
}
/// ( sorted -- key )
fn highest(vm: *Vm) Error!void {
    try edge(vm, true);
}

pub const Entry = struct { []const u8, *const fn (*Vm) Error!void };

pub const words = [_]Entry{
    .{ "mark>list", markList },
    .{ "mark>sorted-map", markMap },
    .{ "mark>sorted-set", markSet },
    .{ ">list", toList },
    .{ ">sorted-map", toMap },
    .{ ">sorted-set", toSet },
    .{ "from", from },
    .{ "after", after },
    .{ "until", until },
    .{ "lowest", lowest },
    .{ "highest", highest },
};
