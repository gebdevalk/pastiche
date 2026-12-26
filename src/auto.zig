//! `true auto-zig`: find the words a program spends its time in and have them translated to
//! Zig behind its back (gear.zig), one at a time, while it goes on.
//!
//! Time is read from the system's coarse clock, which costs next to nothing and moves every
//! few milliseconds: whoever is running when it has moved is charged for it, as are the
//! words waiting for them. That is as fair as sampling is: a short word is seldom caught,
//! but then for much more than it took.
//!
//! A word is translated once it has been charged enough, at the next call of it: one that
//! is called once would never get to run what is made. What it is given there says what
//! kinds of values the translation is for, so it needs no signature. Should it go on taking
//! time, being given others, there is one made for those too. The outermost such word goes
//! first, as the words it calls are part of its translation; if it cannot be done, or Zig
//! would be slower, those get their turn.
const std = @import("std");
const builtin = @import("builtin");
const vm_mod = @import("vm.zig");
const gear = @import("gear.zig");
const prims = @import("prims.zig");
const Vm = vm_mod.Vm;
const Word = vm_mod.Word;
const Code = vm_mod.Code;
const Error = vm_mod.Error;

/// what a word is charged before it is worth a build, in microseconds
const enough = 50_000;
/// a translation is made while every task sleeps at least this long, in nanoseconds
const quiet = 2 * std.time.ns_per_ms;
/// or without that when there is no such moment for so long
const patience = 100 * std.time.ns_per_ms;

/// and no more than so often, for a word that cannot be, or is given all kinds
const max_tries = 6;
const max_given = @import("abi").max_params;

pub const Heat = struct {
    micros: u32 = 0,
    calls: u16 = 0,
    /// how often `code` was tried
    tries: u8 = 0,
    code: ?*const Code = null,
};

pub const Auto = struct {
    /// the clock when it was last looked at
    last: i64 = 0,
    /// to be translated when there is time, and since when
    want: ?*Word = null,
    since: i64 = 0,
    /// the top of the stack where it was called
    given: [max_given]vm_mod.Value = undefined,
    ngiven: usize = 0,
    /// the word each body belongs to; null for one that is no word's
    owners: std.AutoHashMapUnmanaged(*const Code, ?*Word) = .empty,
};

fn now() i64 {
    if (builtin.os.tag != .linux) return @truncate(prims.nowNs());
    var ts: std.c.timespec = undefined;
    _ = std.c.clock_gettime(.MONOTONIC_COARSE, &ts);
    return @as(i64, ts.sec) * std.time.ns_per_s + ts.nsec;
}

/// What went before is nobody's: a prompt, or a sleep.
pub fn start(vm: *Vm) void {
    vm.auto.?.last = now();
}

/// `w` is about to be called.
pub fn before(vm: *Vm, w: *Word) void {
    w.heat.calls +|= 1;
    if (vm.frames.items.len == 0 and vm.running == null) start(vm) else look(vm, null);
    if (w.heat.micros >= enough) want(vm, w);
}

/// Charge whoever is running for the time that has gone by, and `w`, which has run to its
/// end as compiled code.
pub fn look(vm: *Vm, w: ?*Word) void {
    const a = vm.auto.?;
    const at = now();
    if (at == a.last) return;
    charge(vm, w, at);
}

noinline fn charge(vm: *Vm, w: ?*Word, at: i64) void {
    const a = vm.auto.?;
    const micros: u32 = @intCast(std.math.clamp(@divTrunc(at - a.last, std.time.ns_per_us), 0, std.math.maxInt(u32)));
    a.last = at;
    for (vm.frames.items) |f| {
        if (f.kind != .code and f.kind != .native) continue;
        const word = owner(vm, f.a.code) orelse continue;
        if (word != w) heat(word, micros);
    }
    if (w) |word| heat(word, micros);
}

fn heat(w: *Word, micros: u32) void {
    w.heat.micros +|= micros;
}

fn hot(w: *const Word) bool {
    if (w.heat.micros < enough or w.heat.calls < 2 or w.impl != .code) return false;
    return w.heat.code != w.impl.code or w.heat.tries < max_tries;
}

/// A loop outside any word ran as machine code, which says nothing of the words in it.
/// It is over, but the words may be called again.
pub fn ranBlock(vm: *Vm, code: *const Code) void {
    const a = vm.auto.?;
    const at = now();
    const micros: u32 = @intCast(std.math.clamp(@divTrunc(at - a.last, std.time.ns_per_us), 0, std.math.maxInt(u32)));
    a.last = at;
    for (code.ops) |op| if (op == .call and op.call.impl == .code) {
        op.call.heat.calls +|= 2;
        heat(op.call, micros);
    };
}

/// Is a word this loop calls to be translated? Then the interpreter runs the loop, to see
/// what the word is given.
pub fn wanted(vm: *Vm, code: *const Code) bool {
    if (gear.busy.load(.acquire) or gear.no_zig.load(.monotonic)) return false;
    for (code.ops) |op| if (op == .call and hot(op.call) and vm.kernel.words.get(op.call.name) != op.call) return true;
    return false;
}

/// the word whose body `code` is
fn owner(vm: *Vm, code: *const Code) ?*Word {
    if (code.quote) return null;
    const a = vm.auto.?;
    if (a.owners.get(code)) |w| return if (w != null and w.?.impl == .code and w.?.impl.code == code) w else null;
    var it = vm.vocabs.valueIterator();
    const w: ?*Word = search: while (it.next()) |v| {
        // the library's are not translated
        if (v.* == vm.kernel) continue;
        var words_ = v.*.words.valueIterator();
        while (words_.next()) |x| if (x.*.impl == .code and x.*.impl.code == code) break :search x.*;
    } else null;
    a.owners.put(vm.a, code, w) catch {};
    return w;
}

/// `w`, which is about to be called, has taken long enough.
noinline fn want(vm: *Vm, w: *Word) void {
    const a = vm.auto.?;
    if (a.want != null or !hot(w) or gear.busy.load(.acquire) or gear.no_zig.load(.monotonic)) return;
    // the library's are not translated
    if (vm.kernel.words.get(w.name) == w) {
        w.heat.micros = 0;
        return;
    }
    // one that this is part of goes first
    for (vm.frames.items) |f| {
        if (f.kind != .code and f.kind != .native) continue;
        if (owner(vm, f.a.code)) |outer| if (outer != w and hot(outer)) return;
    }
    a.since = a.last;
    a.want = w;
    const stack = vm.stack.items;
    a.ngiven = @min(stack.len, max_given);
    @memcpy(a.given[0..a.ngiven], stack[stack.len - a.ngiven ..]);
    // a task's turn is not to be made longer
    if (vm.running == null) make(vm);
}

/// Between two tasks, the next of which is due at `wake`.
pub fn between(vm: *Vm, wake: i128) void {
    const a = vm.auto.?;
    if (a.want != null and (wake - prims.nowNs() > quiet or now() - a.since > patience)) make(vm);
    start(vm);
}

noinline fn make(vm: *Vm) void {
    const a = vm.auto.?;
    const w = a.want.?;
    a.want = null;
    // defined again since, or being built
    if (!hot(w) or gear.busy.load(.acquire)) return;
    if (w.heat.code != w.impl.code) w.heat.tries = 0;
    w.heat.code = w.impl.code;
    w.heat.tries += 1;
    // from here on it is charged only when that does not run
    w.heat.micros = 0;
    const token = vm.err_token;
    gear.translateWord(vm, w.name, w, .auto, a.given[0..a.ngiven]) catch {
        vm.err_token = token;
    };
    // the time that took is nobody's
    start(vm);
}

/// ( flag -- )
fn autoZig(vm: *Vm) Error!void {
    const on = try vm.popBool();
    // a program made with `pastiche build` has no Zig, and one being made is not run to be fast
    if (!on or vm.bundle != null or vm.found != null or vm.io == null) {
        vm.auto = null;
    } else if (vm.auto == null) {
        const a = try vm.a.create(Auto);
        a.* = .{};
        vm.auto = a;
        start(vm);
    }
    vm.rounds = vm.auto != null or vm.running != null;
}

/// ( -- )
fn zigWords(vm: *Vm) Error!void {
    var it = vm.vocabs.valueIterator();
    while (it.next()) |v| {
        var words_ = v.*.words.valueIterator();
        while (words_.next()) |w| if (gear.current(w.*) and gear.entryOf(w.*.gear.?) != null) {
            vm.out.print("{s} ", .{w.*.name}) catch return error.Failed;
        };
    }
    vm.out.writeAll("\n") catch return error.Failed;
}

pub const Entry = struct { []const u8, *const fn (*Vm) Error!void };
pub const words = [_]Entry{ .{ "auto-zig", autoZig }, .{ "zig-words", zigWords } };
