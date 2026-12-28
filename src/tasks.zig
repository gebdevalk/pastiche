//! Tasks: coroutines that take turns. A task runs until it
//! says `yield`, `sleep` or `sleep-until`, or comes to its end; nothing interrupts it.
//! The one whose moment came first runs next, so tasks that only yield go round in turn
//! and tasks that sleep wake in order of time.
//!
//! A task that goes on too long without stopping is interrupted, but only between two
//! passes of a loop or where a word calls itself or another as the last thing it does:
//! what one pass does is never cut in two. That goes for machine code too, which then has
//! a stack of its own (fibers.zig).
//!
//! A task's `time` is the moment it last meant to wake. `sleep` counts from there, not
//! from when the task got to run, so a voice does not drift.
//!
//! There is one data stack. What a task has on it is set aside when it stops, and put
//! back, above what the caller of `run-tasks` has there, when it goes on. Its other
//! stacks are swapped with the VM's, so the primitives need not know about tasks, and
//! meanwhile the task holds those of whoever called `run-tasks`.
const std = @import("std");
const vm_mod = @import("vm.zig");
const prims = @import("prims.zig");
const fibers = @import("fibers.zig");
const auto = @import("auto.zig");
const Vm = vm_mod.Vm;
const Value = vm_mod.Value;
const Error = vm_mod.Error;

const marks_size = 64;
const locals_size = 1024;
const max_depth = 1024;
/// how long a task may go on before it is interrupted
const slice = std.time.ns_per_ms;

/// the parts of the VM each task has for itself, besides what it has on the stack
const own = .{ "marks", "ls", "fp", "frames" };

pub const Task = struct {
    /// what it had on the data stack when it stopped
    set_aside: std.ArrayList(Value) = .empty,
    /// and while it runs, the caller's part of that stack
    below: std.ArrayList(Value) = .empty,
    marks: std.ArrayList(usize) = .empty,
    ls: std.ArrayList(Value) = .empty,
    fp: usize = 0,
    frames: std.ArrayList(vm_mod.Frame) = .empty,
    /// the moment it is due, on the monotonic clock
    wake: i128 = 0,
    /// which of two due at the same moment stopped first
    seq: u64 = 0,
    /// what `sleep` counts from
    time: i128 = 0,
    /// the native code it was in when it stopped
    fiber: ?*fibers.Fiber = null,
};

fn swap(vm: *Vm, t: *Task) void {
    inline for (own) |f| std.mem.swap(@TypeOf(@field(vm, f)), &@field(vm, f), &@field(t, f));
}

/// Let `t` have the stacks. Follow with `leave`, also after an error.
fn enter(vm: *Vm, t: *Task) Error!void {
    swap(vm, t);
    const s = vm.stack;
    t.below = s;
    vm.stack = .initBuffer(s.unusedCapacitySlice());
    if (t.set_aside.items.len > vm.stack.capacity) return error.StackOverflow;
    vm.stack.appendSliceAssumeCapacity(t.set_aside.items);
}

/// Set aside what `t` has on the stack, and go back to the caller's.
fn leave(vm: *Vm, t: *Task) Error!void {
    const has = vm.stack.items;
    vm.stack = t.below;
    t.below = .empty;
    swap(vm, t);
    t.set_aside.clearRetainingCapacity();
    try t.set_aside.appendSlice(vm.a, has);
}

fn schedule(vm: *Vm, t: *Task, wake: i128) void {
    vm.turns += 1;
    t.wake = wake;
    t.seq = vm.turns;
}

/// A new task that will run `q`.
pub fn spawn(vm: *Vm, q: *vm_mod.Closure) Error!void {
    const t = try vm.a.create(Task);
    t.* = .{};
    try t.marks.ensureTotalCapacityPrecise(vm.a, marks_size);
    try t.ls.ensureTotalCapacityPrecise(vm.a, locals_size);
    try t.frames.ensureTotalCapacityPrecise(vm.a, max_depth);
    const called = if (enter(vm, t)) |_| vm.callClosure(q) else |e| e;
    try leave(vm, t);
    try called;
    // one made by a task keeps that task's time
    t.time = if (vm.running) |parent| parent.time else 0;
    schedule(vm, t, prims.nowNs());
    try vm.tasks.append(vm.a, t);
}

/// Stop the running task until `wake`, or behind the others that are due if that has
/// passed.
fn stop(vm: *Vm, t: *Task, wake: i128) Error!void {
    if (vm.fiber != null) {
        // called by translated code, which is left where it is
        if (!roomToStop(vm)) return error.CallDepth;
        schedule(vm, t, @max(wake, prims.nowNs()));
        return fibers.stop(vm);
    }
    schedule(vm, t, @max(wake, prims.nowNs()));
    try vm.pushPause();
}

/// for what `stopNative` puts on
fn roomToStop(vm: *const Vm) bool {
    return vm.frames.capacity - vm.frames.items.len >= 2;
}

/// The running task has had its share, in code on a stack of its own: let the others go.
pub fn turn(vm: *Vm) void {
    if (!roomToStop(vm)) return;
    schedule(vm, vm.running.?, prims.nowNs());
    fibers.stop(vm);
}

/// `yield`: outside a task there is nothing to do.
pub fn yield(vm: *Vm) Error!void {
    const t = vm.running orelse return;
    t.time = prims.nowNs();
    try stop(vm, t, t.time);
}

/// `sleep` in a task. False outside one.
pub fn sleep(vm: *Vm, ns: i128) Error!bool {
    const t = vm.running orelse return false;
    t.time += ns;
    try stop(vm, t, t.time);
    return true;
}

/// `sleep-until` in a task. False outside one.
pub fn sleepUntil(vm: *Vm, moment: i128) Error!bool {
    const t = vm.running orelse return false;
    t.time = moment;
    try stop(vm, t, moment);
    return true;
}

/// Called where a task may be interrupted: stop it if it has had its share.
pub fn interrupt(vm: *Vm) Error!bool {
    const t = vm.running orelse return false;
    // not under a primitive that waits for a result, nor twice
    if (prims.nowNs() < vm.slice_end) return false;
    if (vm.floor != 0) {
        if (vm.fiber != null) turn(vm);
        return false;
    }
    const frames = vm.frames.items;
    if (frames.len != 0 and frames[frames.len - 1].kind == .pause) return false;
    try stop(vm, t, 0);
    return true;
}

/// Native code of the running task has stopped part of the way, and has said until when:
/// go on with it after the
/// others have had their turn. Should it give up then, `code` is run instead.
pub fn stopNative(vm: *Vm, code: *const vm_mod.Code) Error!void {
    try vm.pushFrame(.{ .kind = .native, .a = .{ .code = code } });
    try vm.pushPause();
}

/// Run the tasks until every one has come to its end.
pub fn runAll(vm: *Vm) Error!void {
    if (vm.running != null) {
        vm.err_token = "run-tasks inside a task";
        return error.Syntax;
    }
    // what was spawned before now starts from the same moment
    const start = prims.nowNs();
    for (vm.tasks.items) |t| t.time = start;
    vm.rounds = true;
    defer vm.rounds = vm.auto != null;
    errdefer {
        auto.gone(vm, null);
        vm.tasks.clearRetainingCapacity();
        for (vm.fibers.items) |f| f.busy = false;
    }
    while (vm.tasks.items.len > 0) {
        var next: usize = 0;
        for (vm.tasks.items, 0..) |t, i| {
            const best = vm.tasks.items[next];
            if (t.wake < best.wake or (t.wake == best.wake and t.seq < best.seq)) next = i;
        }
        const t = vm.tasks.items[next];
        if (vm.auto != null) auto.between(vm, t.wake);
        if (t.wake > prims.nowNs()) {
            try vm.out.flush();
            try vm.idle(t.wake);
            prims.waitNs(t.wake);
        }
        var left: Error!void = {};
        const done = done: {
            vm.running = t;
            const entered = enter(vm, t);
            defer {
                left = leave(vm, t);
                vm.running = null;
            }
            try entered;
            const before = t.seq;
            vm.slice_end = prims.nowNs() + slice;
            const token = vm.err_token;
            if (vm.auto != null) auto.resumed(vm, t);
            defer auto.stopped(vm, t);
            vm.resumeFrames() catch |e| switch (e) {
                error.Quit, error.OutOfMemory => return e,
                // the others go on
                else => {
                    vm.noteTrace();
                    try report(vm, e, token);
                    vm.err_token = token;
                    break :done true;
                },
            };
            if (vm.auto != null) auto.look(vm, null);
            // it came to its end if it did not stop
            break :done t.seq == before;
        };
        try left;
        if (done) {
            auto.gone(vm, t);
            _ = vm.tasks.orderedRemove(next);
            inline for (.{ "set_aside", "marks", "ls", "frames" }) |f| @field(t, f).deinit(vm.a);
            vm.a.destroy(t);
        }
    }
}

/// Say what ended a task, with the word it was about when the error names one.
fn report(vm: *Vm, e: Error, token_before: []const u8) Error!void {
    const about = vm.err_token;
    if (about.ptr == token_before.ptr) {
        vm.out.print("task: {s}\n", .{vm_mod.errorMessage(e)}) catch return error.Failed;
    } else vm.out.print("task: {s} (near '{s}')\n", .{ vm_mod.errorMessage(e), about }) catch return error.Failed;
    if (vm.trace_note.len > 0) vm.out.print("{s}\n", .{vm.trace_note}) catch return error.Failed;
    vm.trace_note = "";
    vm.failed = null;
    _ = vm_mod.background_failures.fetchAdd(1, .monotonic);
}
