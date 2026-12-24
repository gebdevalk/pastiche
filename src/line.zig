//! Line editing for the REPL on a terminal: history (arrows, Ctrl-R) and Tab completion of
//! the words that can be written now. GNU readline; a program reading a pipe does not use it.
const std = @import("std");
const vm_mod = @import("vm.zig");
const prims = @import("prims.zig");
const c = @cImport({
    @cDefine("_FORTIFY_SOURCE", "0");
    @cInclude("stdio.h");
    @cInclude("stdlib.h");
    @cInclude("string.h");
    @cInclude("readline/readline.h");
    @cInclude("readline/history.h");
});

var the_vm: ?*vm_mod.Vm = null;
var matches: []const []const u8 = &.{};
var next_match: usize = 0;

pub fn isTty() bool {
    return std.c.isatty(0) == 1;
}

/// Tell readline which VM's words to complete.
pub fn init(vm: *vm_mod.Vm) void {
    the_vm = vm;
    c.rl_attempted_completion_function = complete;
    c.rl_basic_word_break_characters = " \t\n";
}

fn complete(text: [*c]const u8, start: c_int, end: c_int) callconv(.c) [*c][*c]u8 {
    _ = start;
    _ = end;
    c.rl_attempted_completion_over = 1; // never file names
    return c.rl_completion_matches(text, generator);
}

fn generator(text: [*c]const u8, state: c_int) callconv(.c) [*c]u8 {
    const vm = the_vm orelse return null;
    const prefix = std.mem.span(text);
    if (state == 0) {
        next_match = 0;
        const all = prims.visibleWords(vm, vm.a) catch return null;
        var kept: std.ArrayList([]const u8) = .empty;
        for (all) |w| {
            if (std.mem.startsWith(u8, w, prefix)) kept.append(vm.a, w) catch return null;
        }
        matches = kept.items;
    }
    if (next_match >= matches.len) return null;
    const w = matches[next_match];
    next_match += 1;
    const out: [*c]u8 = @ptrCast(c.malloc(w.len + 1) orelse return null);
    @memcpy(out[0..w.len], w);
    out[w.len] = 0;
    return out;
}

/// Read a line with the prompt shown; null at end of input. The text is copied into `a`.
pub fn readLine(a: std.mem.Allocator, prompt: [:0]const u8) !?[]u8 {
    const raw = c.readline(prompt.ptr) orelse return null;
    defer c.free(raw);
    const line = std.mem.span(raw);
    if (line.len > 0) c.add_history(raw);
    return try a.dupe(u8, line);
}
