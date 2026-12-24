//! Structs: named fields of declared kinds, never changed. `struct: :Note pitch :Num dur :Num ;`
//! declares one, `#Note{ 60 1/4 }` makes one, `.pitch` reads a field and `assoc` makes a
//! changed copy.
//!
//! Tagged unions are one of several variants, each with a value of a declared kind or with
//! none: `union: :Shape circle :Num none ;`, `5 Shape.circle`, and `match` picks by variant.
const std = @import("std");
const vm_mod = @import("vm.zig");
const Value = vm_mod.Value;

/// A type as the language writes it: with a capital, which tells it from a word.
pub fn typeName(tag: anytype) []const u8 {
    return switch (tag) {
        inline else => |t| comptime &[_]u8{std.ascii.toUpper(@tagName(t)[0])} ++ @tagName(t)[1..],
    };
}

pub const FieldKind = enum {
    num,
    bool,
    str,
    kw,
    vec,
    map,
    @"error",
    any,
    /// a union's variant that carries no value; not written
    none,

    pub fn admits(k: FieldKind, v: Value) bool {
        return switch (k) {
            .num => v == .int or v == .rat or v == .float,
            .bool => v == .boolean,
            .str => v == .str,
            .kw => v == .kw,
            .vec => v == .vec,
            .map => v == .map,
            .@"error" => v == .@"error",
            .any => true,
            .none => false,
        };
    }
};

pub const Type = struct {
    name: []const u8,
    /// interned, so a field is found by its address
    fields: []const []const u8,
    kinds: []const FieldKind,
    /// a tagged union: `fields` are its variants
    is_union: bool = false,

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
