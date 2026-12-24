//! Structs: named fields of declared kinds, never changed. `struct: note pitch num dur num ;`
//! declares one, `#note{ 60 1/4 }` makes one, `.pitch` reads a field and `assoc` makes a
//! changed copy.
const std = @import("std");
const vm_mod = @import("vm.zig");
const Value = vm_mod.Value;

pub const FieldKind = enum {
    num,
    bool,
    str,
    kw,
    vec,
    map,
    any,

    pub fn admits(k: FieldKind, v: Value) bool {
        return switch (k) {
            .num => v == .int or v == .rat or v == .float,
            .bool => v == .boolean,
            .str => v == .str,
            .kw => v == .kw,
            .vec => v == .vec,
            .map => v == .map,
            .any => true,
        };
    }
};

pub const Type = struct {
    name: []const u8,
    /// interned, so a field is found by its address
    fields: []const []const u8,
    kinds: []const FieldKind,

    pub fn find(t: *const Type, field: []const u8) ?usize {
        for (t.fields, 0..) |f, i| if (f.ptr == field.ptr) return i;
        return null;
    }
};

pub const Record = struct {
    type: *const Type,
    values: []const Value,
};
