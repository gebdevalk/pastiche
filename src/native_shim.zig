//! The root of a compiled vocabulary: it makes a word of every `pub fn` of the file
//! `vocab`, checking and converting what crosses. Built by native.zig, never by build.zig.
const std = @import("std");
const vocab = @import("vocab");
const abi = @import("abi.zig");

// A safety check still ends the program and says why, without the stack trace, which
// would make every vocabulary take many seconds to build.
pub const panic = std.debug.FullPanic(say);

fn say(message: []const u8, _: ?usize) noreturn {
    const head = "panic in a Zig word: ";
    _ = std.c.write(2, head, head.len);
    _ = std.c.write(2, message.ptr, message.len);
    _ = std.c.write(2, "\n", 1);
    std.c.abort();
}

/// scratch memory for one call: what it returns is read before the next
threadlocal var arena: std.heap.ArenaAllocator = .init(std.heap.c_allocator);

export fn pastiche_abi() u32 {
    return abi.version;
}

export fn pastiche_words(n: *usize) [*]const abi.Word {
    n.* = words.len;
    return &words;
}

fn isWord(comptime name: []const u8) bool {
    if (std.mem.eql(u8, name, "std_options") or std.mem.eql(u8, name, "panic")) return false;
    return @typeInfo(@TypeOf(@field(vocab, name))) == .@"fn";
}

const count = blk: {
    @setEvalBranchQuota(100_000);
    var n: usize = 0;
    for (@typeInfo(vocab).@"struct".decls) |d| {
        if (isWord(d.name)) n += 1;
    }
    break :blk n;
};

const words: [count]abi.Word = blk: {
    @setEvalBranchQuota(100_000);
    var out: [count]abi.Word = undefined;
    var n: usize = 0;
    for (@typeInfo(vocab).@"struct".decls) |d| {
        if (!isWord(d.name)) continue;
        out[n] = describe(d.name);
        n += 1;
    }
    break :blk out;
};

fn refuse(comptime name: []const u8, comptime what: []const u8, comptime T: type) noreturn {
    @compileError("word " ++ name ++ ": " ++ what ++ " of type " ++ @typeName(T) ++
        " cannot cross to Pastiche; if it is no word, do not make it pub");
}

fn elemOf(comptime T: type) ?abi.Elem {
    return switch (T) {
        i8 => .i8,
        i16 => .i16,
        i32 => .i32,
        i64 => .i64,
        u4 => .u4,
        u7 => .u7,
        u8 => .u8,
        u16 => .u16,
        u32 => .u32,
        u64 => .u64,
        f32 => .f32,
        f64 => .f64,
        else => null,
    };
}

fn typeOf(comptime name: []const u8, comptime what: []const u8, comptime T: type, comptime result: bool) abi.Type {
    switch (@typeInfo(T)) {
        .int => |i| if (i.bits <= 64) return .{ .tag = .int },
        .float => if (T == f32 or T == f64) return .{ .tag = .float },
        .bool => return .{ .tag = .boolean },
        .optional => |o| if (result and @typeInfo(o.child) != .optional) {
            var t = typeOf(name, what, o.child, result);
            t.optional = true;
            return t;
        },
        .pointer => |p| if (p.size == .slice and p.sentinel_ptr == null) {
            if (elemOf(p.child)) |e| {
                // bytes are text: a string goes in where they are only read, and comes out
                if (p.child == u8 and (p.is_const or result)) return .{ .tag = if (result) .str else .bytes, .elem = .u8 };
                return .{ .tag = if (p.is_const or result) .array else .buffer, .elem = e };
            }
        },
        else => {},
    }
    refuse(name, what, T);
}

fn wordName(comptime name: []const u8) []const u8 {
    var out: [name.len]u8 = name[0..name.len].*;
    std.mem.replaceScalar(u8, &out, '_', '-');
    const done = out;
    return &done;
}

fn describe(comptime name: []const u8) abi.Word {
    const info = @typeInfo(@TypeOf(@field(vocab, name))).@"fn";
    if (info.is_generic or info.is_var_args) @compileError("word " ++ name ++
        ": a generic function cannot be a word; if it is no word, do not make it pub");
    const takes_allocator = info.params.len > 0 and info.params[0].type.? == std.mem.Allocator;
    const first = @intFromBool(takes_allocator);
    const nparams = info.params.len - first;
    if (nparams > abi.max_params) @compileError("word " ++ name ++ ": too many parameters");

    var params: [nparams]abi.Type = undefined;
    for (&params, info.params[first..]) |*p, q| p.* = typeOf(name, "a parameter", q.type.?, false);

    const Return = info.return_type.?;
    const fallible = @typeInfo(Return) == .error_union;
    const Payload = if (fallible) @typeInfo(Return).error_union.payload else Return;
    const tuple = switch (@typeInfo(Payload)) {
        .@"struct" => |s| s.is_tuple,
        else => false,
    };
    const nresults = if (Payload == void) 0 else if (tuple) @typeInfo(Payload).@"struct".fields.len else 1;
    if (nresults > abi.max_results) @compileError("word " ++ name ++ ": too many results");
    var results: [nresults]abi.Type = undefined;
    if (tuple) {
        for (&results, @typeInfo(Payload).@"struct".fields) |*r, f| r.* = typeOf(name, "a result", f.type, true);
    } else if (nresults == 1) results[0] = typeOf(name, "a result", Payload, true);

    const Wrapper = struct {
        fn call(args: [*]const abi.Slot, out: [*]abi.Slot) callconv(.c) abi.Status {
            _ = arena.reset(.retain_capacity);
            var given: std.meta.ArgsTuple(@TypeOf(@field(vocab, name))) = undefined;
            if (takes_allocator) given[0] = arena.allocator();
            inline for (first..info.params.len) |i| {
                given[i] = take(info.params[i].type.?, args[i - first]) catch |e| return status(e);
            }
            // a slice that had to be copied to be aligned goes back, whatever happens
            defer inline for (first..info.params.len) |i| giveBack(info.params[i].type.?, given[i], args[i - first]);
            const returned = @call(.auto, @field(vocab, name), given);
            const value: Payload = if (fallible) returned catch |e| {
                const text = @errorName(e);
                out[0] = .{ .ptr = @constCast(text.ptr), .len = text.len };
                return .failed;
            } else returned;
            if (tuple) {
                inline for (0..nresults) |i| out[i] = give(value[i]) catch |e| return status(e);
            } else if (nresults == 1) out[0] = give(value) catch |e| return status(e);
            return .ok;
        }
    };
    const word = wordName(name);
    const fixed_params = params;
    const fixed_results = results;
    return .{
        .name = word.ptr,
        .name_len = word.len,
        .params = &fixed_params,
        .nparams = nparams,
        .results = &fixed_results,
        .nresults = nresults,
        .fallible = fallible,
        .call = Wrapper.call,
    };
}

const Bad = error{ OutOfRange, OutOfMemory };

fn status(e: Bad) abi.Status {
    return switch (e) {
        error.OutOfRange => .out_of_range,
        error.OutOfMemory => .out_of_memory,
    };
}

fn aligned(comptime T: type, ptr: ?[*]u8) bool {
    return @intFromPtr(ptr) % @alignOf(T) == 0;
}

fn take(comptime T: type, x: abi.Slot) Bad!T {
    switch (@typeInfo(T)) {
        .int => return std.math.cast(T, x.int) orelse error.OutOfRange,
        .float => return @floatCast(x.float),
        .bool => return x.int != 0,
        .pointer => |p| {
            if (x.len == 0) return &.{};
            const E = p.child;
            if (aligned(E, x.ptr)) return @as([*]E, @ptrCast(@alignCast(x.ptr.?)))[0..x.len];
            const copy = try arena.allocator().alloc(E, x.len);
            @memcpy(std.mem.sliceAsBytes(copy), x.ptr.?[0 .. x.len * @sizeOf(E)]);
            return copy;
        },
        else => unreachable,
    }
}

fn giveBack(comptime T: type, value: T, x: abi.Slot) void {
    switch (@typeInfo(T)) {
        .pointer => |p| if (!p.is_const and x.len != 0 and !aligned(p.child, x.ptr)) {
            @memcpy(x.ptr.?[0 .. x.len * @sizeOf(p.child)], std.mem.sliceAsBytes(value));
        },
        else => {},
    }
}

fn give(value: anytype) Bad!abi.Slot {
    const T = @TypeOf(value);
    switch (@typeInfo(T)) {
        .int => return .{ .int = std.math.cast(i64, value) orelse return error.OutOfRange },
        .float => return .{ .float = value },
        .bool => return .{ .int = @intFromBool(value) },
        .optional => return if (value) |v| give(v) else .{ .none = true },
        .pointer => return .{ .ptr = @ptrCast(@constCast(value.ptr)), .len = value.len },
        else => unreachable,
    }
}
