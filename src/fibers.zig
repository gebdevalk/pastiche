//! A machine stack of its own for native code that a task runs, compiled (jit.zig) or
//! translated (gear.zig), so that it can stop part of the way when the task has had its
//! share, and go on from there later. What translated code calls in the interpreter stops
//! along with it.
//! x86-64 Linux only, as the compiler is.
const std = @import("std");
const linux = std.os.linux;
const vm_mod = @import("vm.zig");
const prims = @import("prims.zig");
const tasks = @import("tasks.zig");
const Vm = vm_mod.Vm;

const page = std.heap.page_size_min;
/// as much as the machine's own, of which only what is touched
/// takes memory
const stack_bytes = 8 << 20;
const slot_count = 8 * 1024;
const total = page + stack_bytes + slot_count * 8;
/// passes of a loop between two looks at the clock
const ticks = 256;

pub const Fiber = struct {
    memory: []align(page) u8,
    /// where its stack was left, and that of the one who runs it
    at: usize = 0,
    main: usize = 0,
    /// taken by a task, until the code has come to its end
    busy: bool = false,
    done: bool = false,
    /// what to run, and what came of it
    run: *const fn (*Fiber) void = undefined,
    ran: bool = false,
    unit: *const anyopaque = undefined,
    depth: u64 = 0,
    /// for a translated word: null when it is compiled code
    gear: ?*const anyopaque = null,
    word: *vm_mod.Word = undefined,
    vm: *Vm = undefined,
    failed: ?vm_mod.Error = null,

    fn top(f: *const Fiber) usize {
        return @intFromPtr(f.memory.ptr) + page + stack_bytes;
    }
    pub fn slots(f: *const Fiber) []i64 {
        return @as([*]i64, @ptrFromInt(f.top()))[0..slot_count];
    }

    /// Run it, from the start or from where it stopped. False when it has stopped again.
    pub fn go(f: *Fiber, vm: *Vm) bool {
        const floor = vm.floor;
        const depth = vm.gear_depth;
        vm.fiber = f;
        starting = f;
        switchTo(&f.main, f.at);
        vm.fiber = null;
        vm.floor = floor;
        vm.gear_depth = depth;
        return f.done;
    }

    /// Have `run` called on its own stack by the first `go`.
    pub fn prepare(f: *Fiber) void {
        f.done = false;
        // six registers, and where to return to; the stack as a call would leave it
        const start: [*]usize = @ptrFromInt(f.top() - 8 * 8);
        @memset(start[0..8], 0);
        start[6] = @intFromPtr(&boot);
        f.at = @intFromPtr(start);
    }
};

threadlocal var starting: *Fiber = undefined;

fn boot() callconv(.c) noreturn {
    const f = starting;
    f.run(f);
    f.done = true;
    switchTo(&f.at, f.main);
    unreachable;
}

const switchTo: *const fn (from: *usize, to: usize) callconv(.c) void = @ptrCast(&switchNaked);

/// Leave this stack, noting where, for another that was left in the same way.
fn switchNaked() callconv(.naked) void {
    asm volatile (
        \\pushq %%rbp
        \\pushq %%rbx
        \\pushq %%r12
        \\pushq %%r13
        \\pushq %%r14
        \\pushq %%r15
        \\movq %%rsp, (%%rdi)
        \\movq %%rsi, %%rsp
        \\popq %%r15
        \\popq %%r14
        \\popq %%r13
        \\popq %%r12
        \\popq %%rbx
        \\popq %%rbp
        \\retq
    );
}

/// One that is free, or a new one; null if there is no room for it.
pub fn take(vm: *Vm) ?*Fiber {
    for (vm.fibers.items) |f| if (!f.busy) {
        f.busy = true;
        return f;
    };
    const at = linux.mmap(null, total, .{ .READ = true, .WRITE = true }, .{ .TYPE = .PRIVATE, .ANONYMOUS = true, .NORESERVE = true }, -1, 0);
    if (linux.errno(at) != .SUCCESS) return null;
    const memory = @as([*]align(page) u8, @ptrFromInt(at))[0..total];
    // running off the end is a fault, and not someone else's memory
    _ = linux.mprotect(memory.ptr, page, .{});
    const f = vm.a.create(Fiber) catch return drop(memory);
    f.* = .{ .memory = memory, .busy = true };
    vm.fibers.append(vm.a, f) catch return drop(memory);
    return f;
}

fn drop(memory: []align(page) u8) ?*Fiber {
    _ = linux.munmap(memory.ptr, memory.len);
    return null;
}

pub fn release(vm: *Vm) void {
    for (vm.fibers.items) |f| _ = drop(f.memory);
    vm.fibers.clearRetainingCapacity();
}

/// Called by native code every so many passes of a loop: stop if the task has had its
/// share. With no stack of its own the code gives up instead, which is what 1 says.
pub fn poll(vm: *Vm) callconv(.c) u64 {
    vm.ticks = ticks;
    if (prims.nowNs() < vm.slice_end) return 0;
    if (vm.fiber == null or vm.whole) return 1;
    tasks.turn(vm);
    return 0;
}

/// Leave the stack in use, until the task has its turn again.
pub fn stop(vm: *Vm) void {
    const f = vm.fiber.?;
    const floor = vm.floor;
    const depth = vm.gear_depth;
    switchTo(&f.at, f.main);
    vm.floor = floor;
    vm.gear_depth = depth;
}

/// What the collector has to look at: the stacks and slots of code that has stopped or
/// is running, but the part of a stack in use now.
pub fn roots(vm: *const Vm, list: *std.ArrayList([]const u8)) std.mem.Allocator.Error!void {
    for (vm.fibers.items) |f| if (f.busy) {
        try list.append(std.heap.page_allocator, std.mem.sliceAsBytes(f.slots()));
        if (f != vm.fiber) try list.append(std.heap.page_allocator, @as([*]const u8, @ptrFromInt(f.at))[0 .. f.top() - f.at]);
    };
}

/// For a collection that is asked for on a stack of ours: where that one ends, and where
/// the machine's own was left.
pub fn here(vm: *const Vm) ?struct { usize, usize } {
    const f = vm.fiber orelse return null;
    return .{ f.top(), f.main };
}
