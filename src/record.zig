//! Structs: named fields of declared kinds, never changed. `struct Note pitch u7 dur r64 ;`
//! declares one, `#Note{ 60 1/4 }` makes one, `.pitch` reads a field and `assoc` makes a
//! changed copy.
//!
//! Tagged unions are one of several variants, each with a value of a declared kind or with
//! none: `union Shape circle num none ;`, `5 Shape.circle`, and `match` picks by variant.
const std = @import("std");
const vm_mod = @import("vm.zig");
const Value = vm_mod.Value;

/// How a type is written: what holds other things has a capital.
pub fn typeName(tag: anytype) []const u8 {
    return switch (tag) {
        inline else => |t| comptime blk: {
            const n = @tagName(t);
            if (std.mem.eql(u8, n, "list")) break :blk "List";
            if (std.mem.eql(u8, n, "sorted_map")) break :blk "SortedMap";
            if (std.mem.eql(u8, n, "sorted_set")) break :blk "SortedSet";
            if (std.mem.eql(u8, n, "lazy")) break :blk "LazySeq";
            for ([_][]const u8{ "vec", "map", "set", "quot", "box", "array", "buffer" }) |c| {
                if (std.mem.eql(u8, c, n)) break :blk &[_]u8{std.ascii.toUpper(n[0])} ++ n[1..];
            }
            break :blk n;
        },
    };
}

/// What a field or a variant may hold, written as it is here. The sizes are checked when
/// a value is stored; on the stack it is still an `i64` or an `f64`.
pub const FieldKind = enum {
    num,
    bool,
    str,
    kw,
    vec,
    map,
    set,
    quot,
    box,
    array,
    buffer,
    @"error",
    any,
    /// a union's variant that carries no value; not written
    none,
    /// a struct or union of a declared type, written by its name (`Type.of` has it)
    record,
    i8,
    i16,
    i32,
    i64,
    u4,
    u7,
    u8,
    u16,
    u32,
    u64,
    f32,
    f64,
    /// a ratio whose parts each fit in 32 bits
    r64,
    /// any ratio: its parts have 64 bits each
    r128,
    list,
    sorted_map,
    sorted_set,
    lazy,
    /// a ratio whose parts each fit in 16 bits
    r32,

    pub fn check(k: FieldKind, v: Value) error{ TypeMismatch, OutOfRange }!void {
        const ok = switch (k) {
            .num => v == .int or v == .rat or v == .float,
            .bool => v == .boolean,
            .str => v == .str,
            .kw => v == .kw,
            .vec => v == .vec,
            .map => v == .map,
            .set => v == .set,
            .quot => v == .quot,
            .list => v == .list,
            .sorted_map => v == .sorted_map,
            .sorted_set => v == .sorted_set,
            .lazy => v == .lazy,
            .box => v == .box,
            .array => v == .array,
            .buffer => v == .buffer,
            .@"error" => v == .@"error",
            .any => true,
            .none => false,
            .record => v == .record,
            inline .r32, .r64 => |t| blk: {
                if (v != .rat) break :blk false;
                const T = if (t == .r32) i16 else i32;
                if (std.math.cast(T, v.rat.num) == null or std.math.cast(T, v.rat.den) == null) return error.OutOfRange;
                break :blk true;
            },
            .r128 => v == .rat,
            .f64 => v == .float,
            .f32 => blk: {
                if (v != .float) break :blk false;
                if (std.math.isFinite(v.float) and @abs(v.float) > std.math.floatMax(f32)) return error.OutOfRange;
                break :blk true;
            },
            inline .i8, .i16, .i32, .i64, .u4, .u7, .u8, .u16, .u32, .u64 => |t| blk: {
                if (v != .int) break :blk false;
                const T = @Int(if (@tagName(t)[0] == 'i') .signed else .unsigned, std.fmt.parseInt(u16, @tagName(t)[1..], 10) catch unreachable);
                if (std.math.cast(T, v.int) == null) return error.OutOfRange;
                break :blk true;
            },
        };
        if (!ok) return error.TypeMismatch;
    }

    pub fn admits(k: FieldKind, v: Value) bool {
        k.check(v) catch return false;
        return true;
    }
};

pub const Type = struct {
    name: []const u8,
    /// interned, so a field is found by its address
    fields: []const []const u8,
    kinds: []const FieldKind,
    /// a tagged union: `fields` are its variants
    is_union: bool = false,
    /// for a field or variant of kind `record`, the type it takes; null is this type
    /// itself. Declaring a name again leaves this as it was.
    of: []const ?*const Type = &.{},
    /// for each field of a struct, what a literal leaving it out gets; null if it must
    /// be given
    defaults: []const ?Value = &.{},

    /// May field or variant `i` hold `v`?
    pub fn check(t: *const Type, i: usize, v: Value) error{ TypeMismatch, OutOfRange }!void {
        try t.kinds[i].check(v);
        if (t.kinds[i] == .record and !(t.of[i] orelse t).same(v.record.type)) return error.TypeMismatch;
    }

    /// Declared alike: a copy in another thread is, and so is a declaration read twice.
    pub fn same(a: *const Type, b: *const Type) bool {
        if (a == b) return true;
        if (a.is_union != b.is_union or a.fields.len != b.fields.len) return false;
        if (!std.mem.eql(u8, a.name, b.name)) return false;
        for (a.fields, b.fields, a.kinds, b.kinds, 0..) |x, y, k, l, i| {
            if (k != l or !std.mem.eql(u8, x, y)) return false;
            if (k != .record) continue;
            const p = a.of[i];
            const q = b.of[i];
            if (p == null and q == null) continue;
            if (!(p orelse a).same(q orelse b)) return false;
        }
        return true;
    }

    pub fn find(t: *const Type, field: []const u8) ?usize {
        for (t.fields, 0..) |f, i| if (f.ptr == field.ptr) return i;
        return null;
    }
};

pub const Record = struct {
    type: *const Type,
    values: []const Value,
    /// which variant of a union this is
    tag: u32 = 0,
};
