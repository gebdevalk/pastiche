//! Pastiche: a small Factor-flavoured Forth.
const std = @import("std");
pub const vm = @import("vm.zig");
pub const Vm = vm.Vm;
pub const Value = vm.Value;
pub const Error = vm.Error;
const build_options = @import("build_options");
pub const line = if (build_options.readline) @import("line.zig") else @import("no_line.zig");
pub const version = build_options.version;
pub const Heap = vm.Heap;
pub const How = @import("heap.zig").How;
pub const coverage = vm.coverage;
pub const Found = vm.Found;
pub const fmt = @import("fmt.zig");
pub const visibleWords = @import("prims.zig").visibleWords;
pub const describe = @import("help.zig").describe;
pub const records = vm.records;
pub const background_failures = &vm.background_failures;
pub const readRawLine = @import("prims.zig").readRawLine;

const prelude_src = @embedFile("prelude.pstc");

pub fn loadPrelude(v: *Vm) !void {
    v.evalStatic(prelude_src) catch |e| {
        std.debug.print("prelude failed: {s} near \'{s}\' (line {d})\n", .{ vm.errorMessage(e), v.err_token, lineOf(v.err_src, v.err_offset) });
        return e;
    };
    @import("jit.zig").mark(v);
    try @import("lazy.zig").mark(v);
    try v.enterHome();
    if (coverage.enabled) coverage.seal();
}

fn lineOf(src: []const u8, off: usize) usize {
    return std.mem.count(u8, src[0..@min(off, src.len)], "\n") + 1;
}

/// Say what was wrong with `src`.
pub fn report(v: *Vm, e: vm.Error, name: []const u8, src: []const u8) void {
    // a file says where: name:line:column
    var where: [32]u8 = undefined;
    const at: []const u8 = if (std.mem.eql(u8, name, "error")) "" else blk: {
        const off = @min(v.err_offset, src.len);
        const ln = std.mem.count(u8, src[0..off], "\n") + 1;
        const col = off - (if (std.mem.lastIndexOfScalar(u8, src[0..off], '\n')) |n| n + 1 else 0) + 1;
        break :blk std.fmt.bufPrint(&where, ":{d}:{d}", .{ ln, col }) catch "";
    };
    if (v.type_note.len > 0) {
        v.out.print("{s}{s}: type mismatch in '{s}': {s}\n", .{ name, at, v.err_token, v.type_note }) catch {};
        v.type_note = "";
    } else switch (e) {
        error.UnknownWord, error.UndefinedWord => v.out.print(
            "{s}{s}: {s}: '{s}'\n",
            .{ name, at, vm.errorMessage(e), v.err_token },
        ) catch {},
        else => v.out.print(
            "{s}{s}: {s} (near '{s}')\n",
            .{ name, at, vm.errorMessage(e), v.err_token },
        ) catch {},
    }
    if (v.trace_note.len > 0) v.out.print("{s}\n", .{v.trace_note}) catch {};
    v.trace_note = "";
    v.failed = null;
    if (v.load_note.len > 0) v.out.print("{s}\n", .{v.load_note}) catch {};
}

/// Evaluate `src`, printing any error to the VM's output. Returns false on error
/// (after resetting the VM so it can keep going).
pub fn run(v: *Vm, src: []const u8, name: []const u8) bool {
    const file = v.file;
    // "error" is what the prompt calls its input
    v.file = if (std.mem.eql(u8, name, "error")) "" else name;
    defer v.file = file;
    v.eval(src) catch |e| {
        // the caller ends the program, once what was printed is out
        if (e == error.Quit) {
            v.quit = true;
            return false;
        }
        report(v, e, name, src);
        v.reset();
        return false;
    };
    return true;
}

test {
    _ = @import("rational.zig");
    _ = @import("pvec.zig");
    _ = @import("pmap.zig");
    _ = @import("plist.zig");
    _ = @import("ptree.zig");
    _ = @import("table.zig");
    _ = @import("heap.zig");
    _ = @import("system.zig");
    _ = @import("fmt.zig");
}
pub const help = @import("help.zig");
