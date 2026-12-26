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
//!
//! Once the translation is there, calls of the word go to it or to what the word was by
//! chance, and each is timed, until it is plain which is faster. That one is kept.
const std = @import("std");
const builtin = @import("builtin");
const vm_mod = @import("vm.zig");
const gear = @import("gear.zig");
const prims = @import("prims.zig");
const tasks = @import("tasks.zig");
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
    /// a translation of it is there, or on its way, that is not judged yet
    open: bool = false,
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
    /// the call being timed; one at a time
    timing: ?Timing = null,
    random: std.Random.Xoroshiro128 = .init(1),
    /// the word each body belongs to; null for one that is no word's
    owners: std.AutoHashMapUnmanaged(*const Code, ?*Word) = .empty,
};

const Timing = struct {
    trial: *gear.Trial,
    word: *Word,
    zig: bool,
    /// when it began, moved on by the time its task was not running
    began: i128,
    /// the task it is in, and when that last stopped
    task: ?*tasks.Task,
    left: i128 = 0,
    /// how many frames there are while it goes on
    depth: usize,
};

/// What a call is to run: the word as it goes, or as it was before it was translated.
pub const Side = enum { any, old };

/// `w` is about to be called: is this call to be timed, and what is it to run? For one that
/// is, a frame is put under it, which `ended` answers to.
pub fn side(vm: *Vm, w: *Word) Side {
    if (!w.heat.open) return .any;
    const a = vm.auto.?;
    if (a.timing) |t| {
        // an error may have cut it short
        if (t.task != vm.running or vm.frames.items.len >= t.depth) return if (t.word == w) .old else .any;
        a.timing = null;
    }
    const trial = gear.openTrial(vm, w) orelse return .any;
    if (vm.frames.capacity - vm.frames.items.len < 4) return .any;
    const zig = a.random.random().boolean();
    vm.pushFrame(.{ .kind = .timed, .ip = 1 }) catch return .any;
    a.timing = .{
        .trial = trial,
        .word = w,
        .zig = zig,
        .task = vm.running,
        .depth = vm.frames.items.len,
        .began = prims.nowNs(),
    };
    return if (zig) .any else .old;
}

/// The timed call has come to its end, and its frame is on top.
pub fn ended(vm: *Vm) void {
    const a = vm.auto orelse return;
    const t = a.timing orelse return;
    if (t.task != vm.running or vm.frames.items.len != t.depth) return;
    a.timing = null;
    const x = t.trial;
    const i = @intFromBool(t.zig);
    x.calls[i] += 1;
    x.nanos[i] += @intCast(@max(0, prims.nowNs() - t.began));
    judge(x);
    if (x.verdict == .open) return;
    var g = t.word.gear;
    t.word.heat.open = while (g) |y| : (g = y.next) {
        if (y.trial) |z| if (z.verdict == .open) break true;
    } else false;
}

/// A collection, which falls to whichever is running, is not the timed call's.
pub fn collected(vm: *Vm, nanos: i128) void {
    if (vm.auto) |a| if (a.timing) |*x| if (x.task == vm.running) {
        x.began += nanos;
    };
}

/// The more alike the two are, the more calls it takes to tell.
fn judge(x: *gear.Trial) void {
    const n = @min(x.calls[0], x.calls[1]);
    if (n < 5) return;
    const old = @as(f64, @floatFromInt(x.nanos[0])) / @as(f64, @floatFromInt(x.calls[0]));
    const zig = @as(f64, @floatFromInt(x.nanos[1])) / @as(f64, @floatFromInt(x.calls[1]));
    const apart = @max(old, zig) / @max(1, @min(old, zig));
    const plain: u32 = if (apart > 3) 5 else if (apart > 1.5) 20 else if (apart > 1.15) 60 else 200;
    if (n >= plain) x.verdict = if (zig < old) .zig else .old;
}

/// `t` goes on, or has stopped: the time between the two is not the timed call's.
pub fn resumed(vm: *Vm, t: *tasks.Task) void {
    if (vm.auto.?.timing) |*x| if (x.task == t and x.left != 0) {
        x.began += prims.nowNs() - x.left;
    };
}
pub fn stopped(vm: *Vm, t: *tasks.Task) void {
    if (vm.auto) |a| if (a.timing) |*x| if (x.task == t) {
        x.left = prims.nowNs();
    };
}
/// `t` has come to its end, or every task if null.
pub fn gone(vm: *Vm, t: ?*tasks.Task) void {
    if (vm.auto) |a| if (a.timing) |x| if (x.task != null and (t == null or x.task == t)) {
        a.timing = null;
    };
}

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
    if (gear.has(w, vm.stack.items)) {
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
    const had = w.gear;
    gear.translateWord(vm, w.name, w, .auto, a.given[0..a.ngiven]) catch {
        vm.err_token = token;
    };
    if (w.gear != had) w.heat.open = true;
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
        while (words_.next()) |w| if (gear.current(w.*) and gear.ready(w.*, w.*.gear.?)) {
            vm.out.print("{s} ", .{w.*.name}) catch return error.Failed;
        };
    }
    vm.out.writeAll("\n") catch return error.Failed;
}

pub const Entry = struct { []const u8, *const fn (*Vm) Error!void };
pub const words = [_]Entry{ .{ "auto-zig", autoZig }, .{ "zig-words", zigWords } };
