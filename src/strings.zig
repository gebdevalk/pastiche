//! Making strings. One never changes, but the block it is in often has room after it: a
//! string that ends where the last one made ends is added to there, and the shorter one
//! goes on seeing only its own part. So a chain of `concat` copies each part once, and
//! text built up in a loop is not copied at every turn.
const std = @import("std");
const vm_mod = @import("vm.zig");
const Vm = vm_mod.Vm;
const Value = vm_mod.Value;
const Error = std.mem.Allocator.Error;

/// The block the last string made is in: `block` keeps it from being given to another.
pub const Tail = struct { block: []u8 = &.{}, used: usize = 0 };

pub fn concat(vm: *Vm, a: []const u8, b: []const u8) align(64) Error![]const u8 {
    if (b.len == 0) return a;
    if (a.len == 0) return b;
    const len = a.len + b.len;
    const t = &vm.tail;
    const last = t.block.len != 0 and a.ptr + a.len == t.block.ptr + t.used;
    if (last and @intFromPtr(a.ptr) >= @intFromPtr(t.block.ptr) and b.len <= t.block.len - t.used) {
        // `b` may be in the same block, but never in the part not used yet
        @memcpy(t.block[t.used..][0..b.len], b);
        t.used += b.len;
        return a.ptr[0..len];
    }
    // the heap gives sixteen bytes at a time; one added to before will be again
    const room = std.mem.alignForward(usize, if (last) len *| 2 else len, 16);
    const block = try vm.a.alloc(u8, room);
    @memcpy(block[0..a.len], a);
    @memcpy(block[a.len..len], b);
    t.* = .{ .block = block, .used = len };
    return block[0..len];
}

/// `v` as `>str` writes it
pub fn of(vm: *Vm, v: Value) align(64) Error![]const u8 {
    // on the machine stack first: a block that grows as it is written stays too large
    var buf: [128]u8 = undefined;
    // the usual one, without the way through everything that can be written
    if (v == .int) return vm.a.dupe(u8, std.fmt.bufPrint(&buf, "{d}", .{v.int}) catch unreachable);
    var w: std.Io.Writer = .fixed(&buf);
    if (vm_mod.writeValue(&w, v, false)) |_| return vm.a.dupe(u8, w.buffered()) else |_| {}
    var aw: std.Io.Writer.Allocating = .init(vm.a);
    vm_mod.writeValue(&aw.writer, v, false) catch return error.OutOfMemory;
    return aw.written();
}
