//! What Pastiche and a compiled Zig vocabulary share (native.zig, native_shim.zig). Both
//! are built with this file, so a change to it rebuilds every library.

/// bumped when the meaning changes without the shape doing so
pub const version: u32 = 1;

pub const max_params = 16;
pub const max_results = 8;

pub const Tag = enum(u8) { int, float, boolean, str, bytes, array, buffer };

/// the kinds of number a slice may hold, named as in Pastiche
pub const Elem = enum(u8) { none, i8, i16, i32, i64, u4, u7, u8, u16, u32, u64, f32, f64 };

/// One parameter or result of a function.
pub const Type = extern struct {
    tag: Tag,
    elem: Elem = .none,
    optional: bool = false,
};

/// One value crossing: a number or a bool in `int` or `float`, a slice in `ptr` and `len`.
pub const Slot = extern struct {
    int: i64 = 0,
    float: f64 = 0,
    ptr: ?[*]u8 = null,
    len: usize = 0,
    /// a result that is not there: `?T` gave null
    none: bool = false,
};

pub const Status = enum(u32) { ok, failed, out_of_range, out_of_memory };

pub const Call = *const fn (args: [*]const Slot, out: [*]Slot) callconv(.c) Status;

pub const Word = extern struct {
    name: [*]const u8,
    name_len: usize,
    params: [*]const Type,
    nparams: usize,
    results: [*]const Type,
    nresults: usize,
    /// the function returns an error union
    fallible: bool,
    call: Call,
};

/// the library's two symbols
pub const version_symbol = "pastiche_abi";
pub const words_symbol = "pastiche_words";
