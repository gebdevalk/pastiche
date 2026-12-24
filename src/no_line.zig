//! In place of line.zig when built with `-Dreadline=false`: the prompt reads plain lines.
const std = @import("std");
const vm_mod = @import("vm.zig");

pub fn isTty() bool {
    return false;
}

pub fn init(_: *vm_mod.Vm) void {}

pub fn readLine(_: std.mem.Allocator, _: [:0]const u8) !?[]u8 {
    return null;
}
