//! Machine code for words that only compute with whole numbers and flags, on x86-64 Linux.
//!
//! A word is compiled when everything it does is arithmetic, comparison, shuffling,
//! locals, `if`, `cond`, `while`, `for`, and calls of words that are the same. Such a
//! word has no effect but what it leaves, so native code never has to report anything:
//! when something is out of the ordinary (a number too large, a division by zero,
//! recursion too deep) it gives up, and the interpreter runs the word again from the
//! start, to the same result or the same error. Nothing the type checker says is relied
//! on: the arguments' tags are looked at on the way in, and every slot's kind is worked
//! out here.
//!
//! Registers: rbx is where the word's arguments start, on a stack of 64-bit slots of
//! our own; r12 the end of that stack; r13 how many calls deeper it may go; r14 the
//! machine stack to unwind to when giving up. A word's locals are on the machine stack.
//! It leaves its results from rbx on.
const std = @import("std");
const builtin = @import("builtin");
const vm_mod = @import("vm.zig");
const types = @import("types.zig");

const Vm = vm_mod.Vm;
const Word = vm_mod.Word;
const Value = vm_mod.Value;
const Code = vm_mod.Code;

pub const supported = builtin.cpu.arch == .x86_64 and builtin.os.tag == .linux;

/// how many operand slots, and locals, one word may use
const max_slots = 60;
const max_locals = 16;
/// calls deep before the interpreter takes over, which allows more
const max_depth = 20_000;
const stack_len = 64 * 1024;
const max_units = 64;

/// A set of bits says which of some slots are flags; the others are whole numbers.
const Kinds = u64;

const Trampoline = *const fn ([*]i64, [*]i64, u64, [*]const u8) callconv(.c) u64;

/// What a word was compiled to, or that it cannot be.
pub const State = union(enum) {
    untried,
    /// this body cannot be compiled
    never: *const Code,
    unit: *const Unit,
};

/// A word as it was when compiled; a redefinition makes the machine code stale.
const Dep = struct { word: *const Word, impl: usize };

pub const Unit = struct {
    enter: Trampoline,
    entry: [*]const u8,
    nin: u32,
    in: Kinds,
    nout: u32,
    out: Kinds,
    deps: []const Dep,
    memory: Memory,
};

fn implOf(w: *const Word) usize {
    return switch (w.impl) {
        .code => |c| @intFromPtr(c),
        .prim => |p| @intFromPtr(p),
        else => 0,
    };
}

/// Run `w` natively if it can be: true when it has been run.
pub fn call(vm: *Vm, w: *Word) bool {
    if (!supported) return false;
    const code = w.impl.code;
    var unit: *const Unit = undefined;
    switch (w.jit) {
        .never => |c| {
            if (c == code) return false;
            w.jit = .untried;
            return call(vm, w);
        },
        .unit => |u| {
            for (u.deps) |d| if (implOf(d.word) != d.impl) {
                // only this word holds it
                unmap(vm, u.memory);
                w.jit = .untried;
                return call(vm, w);
            };
            unit = u;
        },
        .untried => {
            unit = compile(vm, w) catch null orelse {
                // too few values yet to know their kinds: ask again next time
                if (vm.stack.items.len != 0) w.jit = .{ .never = code };
                return false;
            };
            w.jit = .{ .unit = unit };
        },
    }
    const stack = &vm.stack;
    if (stack.items.len < unit.nin) return false;
    const base = stack.items.len - unit.nin;
    if (base + unit.nout > stack.capacity) return false;
    const slots = vm.jit_stack;
    for (stack.items[base..], 0..) |v, i| {
        const flag = unit.in >> @intCast(i) & 1 != 0;
        switch (v) {
            .int => |x| if (!flag) {
                slots[i] = x;
            } else return false,
            .boolean => |b| if (flag) {
                slots[i] = @intFromBool(b);
            } else return false,
            else => return false,
        }
    }
    const depth = @min(max_depth, vm.frames.capacity - vm.frames.items.len);
    if (unit.enter(slots.ptr, slots.ptr + slots.len, depth, unit.entry) != 0) {
        // not tried again: a word that gives up deep down would do so over and over
        w.jit = .{ .never = code };
        return false;
    }
    stack.items.len = base + unit.nout;
    for (stack.items[base..], 0..) |*v, i| {
        v.* = if (unit.out >> @intCast(i) & 1 != 0) .{ .boolean = slots[i] != 0 } else .{ .int = slots[i] };
    }
    return true;
}

const Memory = []align(std.heap.page_size_min) u8;

fn unmap(vm: *Vm, memory: Memory) void {
    for (vm.jit_code.items, 0..) |m, i| if (m.ptr == memory.ptr) {
        _ = vm.jit_code.swapRemove(i);
        break;
    };
    _ = std.os.linux.munmap(memory.ptr, memory.len);
}

/// The code comes from the system and not the VM's heap: give it back with the VM.
pub fn release(vm: *Vm) void {
    if (!supported) return;
    for (vm.jit_code.items) |m| _ = std.os.linux.munmap(m.ptr, m.len);
    vm.jit_code.clearRetainingCapacity();
}

// ---- what a word is made of ----

const Prim = enum { add, sub, mul, div, mod, eq, lt, @"and", @"or", not, dup, drop, swap, over };
const prim_names = [_]struct { []const u8, Prim }{
    .{ "+", .add },  .{ "-", .sub },      .{ "*", .mul },    .{ "/", .div },
    .{ "mod", .mod }, .{ "=", .eq },      .{ "<", .lt },     .{ "and", .@"and" },
    .{ "or", .@"or" }, .{ "not", .not },  .{ "dup", .dup },  .{ "drop", .drop },
    .{ "swap", .swap }, .{ "over", .over },
};

const Failed = error{ No, OutOfMemory };

/// One word compiled for the kinds of arguments it is given.
const Job = struct {
    word: *Word,
    code: *const Code,
    nin: u32,
    in: Kinds,
    nout: u32,
    /// assumed until the body has been gone through
    out: Kinds = 0,
    at: usize = 0,
};

/// What is known where an op starts.
const Shape = struct {
    depth: u32,
    kinds: Kinds,
    /// each local keeps one kind; `set` says which have been given a value
    set: u32,
};

const Compiler = struct {
    vm: *Vm,
    a: std.mem.Allocator,
    out: std.ArrayList(u8) = .empty,
    jobs: std.ArrayList(Job) = .empty,
    deps: std.ArrayList(Dep) = .empty,
    /// jumps to where native code gives up
    bails: std.ArrayList(usize) = .empty,
    /// calls, and which job each goes to
    calls: std.ArrayList(struct { at: usize, job: usize }) = .empty,

    // ---- bytes ----

    fn bytes(c: *Compiler, b: []const u8) Failed!void {
        try c.out.appendSlice(c.a, b);
    }
    fn imm32(c: *Compiler, x: i64) Failed!void {
        var b: [4]u8 = undefined;
        std.mem.writeInt(i32, &b, std.math.cast(i32, x) orelse return error.No, .little);
        try c.bytes(&b);
    }
    /// an instruction on the operand slot `d`
    fn slot(c: *Compiler, op: []const u8, d: u32) Failed!void {
        try c.bytes(op);
        try c.imm32(@as(i64, d) * 8);
    }
    /// a jump whose target is not known yet: where its four bytes are
    fn jump(c: *Compiler, op: []const u8) Failed!usize {
        try c.bytes(op);
        const at = c.out.items.len;
        try c.imm32(0);
        return at;
    }
    fn patch(c: *Compiler, at: usize, to: usize) void {
        const rel: i32 = @intCast(@as(i64, @intCast(to)) - @as(i64, @intCast(at + 4)));
        std.mem.writeInt(i32, c.out.items[at..][0..4], rel, .little);
    }
    fn bail(c: *Compiler, op: []const u8) Failed!void {
        try c.bails.append(c.a, try c.jump(op));
    }

    // ---- which words ----

    fn primOf(c: *Compiler, w: *const Word) ?Prim {
        if (w.impl != .prim) return null;
        for (prim_names) |p| if (c.vm.kernel.words.get(p[0]) == w) return p[1];
        return null;
    }

    fn depend(c: *Compiler, w: *const Word) Failed!void {
        for (c.deps.items) |d| if (d.word == w) return;
        try c.deps.append(c.a, .{ .word = w, .impl = implOf(w) });
    }

    /// The job for a word given arguments of these kinds, new or not.
    fn job(c: *Compiler, w: *Word, nin: u32, in: Kinds) Failed!usize {
        for (c.jobs.items, 0..) |j, i| if (j.word == w and j.in == in) return i;
        if (c.jobs.items.len == max_units or w.impl != .code) return error.No;
        const effect = try c.arity(w);
        if (effect.in != nin) return error.No;
        try c.depend(w);
        try c.jobs.append(c.a, .{ .word = w, .code = w.impl.code, .nin = nin, .in = in, .nout = effect.out });
        return c.jobs.items.len - 1;
    }

    fn arity(c: *Compiler, w: *Word) Failed!struct { in: u32, out: u32 } {
        const n: struct { usize, usize } = if (w.sig) |s| .{ s.in.len, s.out.len } else switch (try types.infer(c.vm, c.a, w)) {
            .effect => |e| .{ e.in.len, e.out.len },
            else => return error.No,
        };
        if (n[0] > max_slots or n[1] > max_slots) return error.No;
        return .{ .in = @intCast(n[0]), .out = @intCast(n[1]) };
    }

    // ---- one body ----

    const Body = struct {
        /// what is known at each op that is jumped to, and where its code is
        shapes: []?Shape,
        places: []usize,
        jumps: std.ArrayList(struct { at: usize, op: usize }) = .empty,
        /// the kind of each local once it has one
        local_known: u32 = 0,
        local_flags: u32 = 0,
        nlocals: u32,
        frame: u32,
        now: ?Shape,
        max: u32 = 0,
    };

    /// Join what is known here with what is known at op `i`.
    fn meet(b: *Body, i: usize, s: Shape) Failed!void {
        if (b.shapes[i]) |*t| {
            const live = if (s.depth == 64) ~@as(u64, 0) else (@as(u64, 1) << @intCast(s.depth)) - 1;
            if (t.depth != s.depth or (t.kinds ^ s.kinds) & live != 0) return error.No;
            // backwards, the code there is already made: it must ask no more than we have
            if (b.places[i] != std.math.maxInt(usize)) {
                if (t.set & ~s.set != 0) return error.No;
            } else t.set &= s.set;
        } else {
            if (b.places[i] != std.math.maxInt(usize)) return error.No;
            b.shapes[i] = s;
        }
    }

    fn push(b: *Body, flag: bool) Failed!u32 {
        const s = &b.now.?;
        if (s.depth == max_slots) return error.No;
        const d = s.depth;
        const bit = @as(u64, 1) << @intCast(d);
        s.kinds = if (flag) s.kinds | bit else s.kinds & ~bit;
        s.depth += 1;
        b.max = @max(b.max, s.depth);
        return d;
    }

    /// The top slot is taken: where it is, and whether it is a flag.
    fn pop(b: *Body) Failed!struct { d: u32, flag: bool } {
        const s = &b.now.?;
        if (s.depth == 0) return error.No;
        s.depth -= 1;
        return .{ .d = s.depth, .flag = s.kinds >> @intCast(s.depth) & 1 != 0 };
    }

    fn popNum(b: *Body) Failed!u32 {
        const x = try pop(b);
        if (x.flag) return error.No;
        return x.d;
    }

    fn load(c: *Compiler, d: u32) Failed!void { // mov rax, [rbx+d]
        try c.slot(&.{ 0x48, 0x8b, 0x83 }, d);
    }
    fn store(c: *Compiler, d: u32) Failed!void { // mov [rbx+d], rax
        try c.slot(&.{ 0x48, 0x89, 0x83 }, d);
    }
    fn loadLocal(c: *Compiler, i: u32) Failed!void { // mov rax, [rsp+i]
        try c.slot(&.{ 0x48, 0x8b, 0x84, 0x24 }, i);
    }
    fn storeLocal(c: *Compiler, i: u32) Failed!void { // mov [rsp+i], rax
        try c.slot(&.{ 0x48, 0x89, 0x84, 0x24 }, i);
    }
    fn constant(c: *Compiler, x: i64) Failed!void { // mov rax, x
        try c.bytes(&.{ 0x48, 0xb8 });
        var buf: [8]u8 = undefined;
        std.mem.writeInt(i64, &buf, x, .little);
        try c.bytes(&buf);
    }

    fn prim(c: *Compiler, b: *Body, p: Prim) Failed!void {
        switch (p) {
            .add, .sub, .mul => {
                const y = try popNum(b);
                const x = try popNum(b);
                try c.load(x);
                try c.slot(switch (p) {
                    .add => &.{ 0x48, 0x03, 0x83 },
                    .sub => &.{ 0x48, 0x2b, 0x83 },
                    else => &.{ 0x48, 0x0f, 0xaf, 0x83 },
                }, y);
                try c.bail(&.{ 0x0f, 0x80 }); // jo
                try c.store(try push(b, false));
            },
            .div, .mod => {
                const y = try popNum(b);
                const x = try popNum(b);
                try c.load(x);
                try c.slot(&.{ 0x48, 0x8b, 0x8b }, y); // mov rcx, [y]
                try c.bytes(&.{ 0x48, 0x85, 0xc9 }); // test rcx, rcx
                try c.bail(&.{ 0x0f, 0x84 }); // jz
                try c.bytes(&.{ 0x48, 0x83, 0xf9, 0xff }); // cmp rcx, -1
                const ordinary = try c.jump(&.{ 0x0f, 0x85 }); // jnz
                // by -1, which `idiv` cannot do for the smallest number
                if (p == .div) {
                    try c.bytes(&.{ 0x48, 0xf7, 0xd8 }); // neg rax
                    try c.bail(&.{ 0x0f, 0x80 });
                } else try c.bytes(&.{ 0x31, 0xc0 }); // xor eax, eax
                const done = try c.jump(&.{0xe9});
                c.patch(ordinary, c.out.items.len);
                try c.bytes(&.{ 0x48, 0x99, 0x48, 0xf7, 0xf9 }); // cqo; idiv rcx
                if (p == .mod) try c.bytes(&.{ 0x48, 0x89, 0xd0 }); // mov rax, rdx
                c.patch(done, c.out.items.len);
                try c.store(try push(b, false));
            },
            .eq, .lt => {
                const y = try pop(b);
                const x = try pop(b);
                // a number and a flag are never equal, and have no order
                if (x.flag != y.flag or (p == .lt and x.flag)) return error.No;
                try c.load(x.d);
                try c.slot(&.{ 0x48, 0x3b, 0x83 }, y.d); // cmp rax, [y]
                try c.bytes(&.{ 0x0f, if (p == .eq) 0x94 else 0x9c, 0xc0, 0x0f, 0xb6, 0xc0 }); // sete/setl al; movzx
                try c.store(try push(b, true));
            },
            .@"and", .@"or" => {
                const y = try pop(b);
                const x = try pop(b);
                if (x.flag != y.flag) return error.No;
                try c.load(x.d);
                try c.slot(if (p == .@"and") &.{ 0x48, 0x23, 0x83 } else &.{ 0x48, 0x0b, 0x83 }, y.d);
                try c.store(try push(b, x.flag));
            },
            .not => {
                const x = try pop(b);
                try c.load(x.d);
                if (x.flag) try c.bytes(&.{ 0x48, 0x83, 0xf0, 0x01 }) // xor rax, 1
                else try c.bytes(&.{ 0x48, 0xf7, 0xd0 }); // not rax
                try c.store(try push(b, x.flag));
            },
            .dup => {
                const x = try pop(b);
                _ = try push(b, x.flag);
                try c.load(x.d);
                try c.store(try push(b, x.flag));
            },
            .drop => _ = try pop(b),
            .swap => {
                const y = try pop(b);
                const x = try pop(b);
                try c.load(x.d);
                try c.slot(&.{ 0x48, 0x8b, 0x8b }, y.d);
                try c.store(y.d);
                try c.slot(&.{ 0x48, 0x89, 0x8b }, x.d); // mov [x], rcx
                _ = try push(b, y.flag);
                _ = try push(b, x.flag);
            },
            .over => {
                const y = try pop(b);
                const x = try pop(b);
                _ = try push(b, x.flag);
                _ = try push(b, y.flag);
                try c.load(x.d);
                try c.store(try push(b, x.flag));
            },
        }
    }

    /// Is the body nothing but primitives we know, few enough to put in place of a call?
    fn small(c: *Compiler, code: *const Code) bool {
        if (code.nslots != 0 or code.ops.len > 6) return false;
        for (code.ops) |op| switch (op) {
            .call => |w| if (c.primOf(w) == null) return false,
            .push => |v| if (v != .int and v != .boolean) return false,
            else => return false,
        };
        return true;
    }

    fn literal(c: *Compiler, b: *Body, v: Value) Failed!void {
        switch (v) {
            .int => |x| {
                try c.constant(x);
                try c.store(try push(b, false));
            },
            .boolean => |x| {
                try c.constant(@intFromBool(x));
                try c.store(try push(b, true));
            },
            else => return error.No,
        }
    }

    fn leave(c: *Compiler, b: *Body) Failed!void {
        if (b.frame != 0) {
            try c.bytes(&.{ 0x48, 0x81, 0xc4 }); // add rsp
            try c.imm32(b.frame);
        }
        try c.bytes(&.{ 0x49, 0xff, 0xc5 }); // inc r13
    }

    fn callOp(c: *Compiler, b: *Body, w: *Word, tail: bool) Failed!void {
        if (c.primOf(w)) |p| {
            try c.depend(w);
            return c.prim(b, p);
        }
        if (w.impl != .code) return error.No;
        if (c.small(w.impl.code)) {
            try c.depend(w);
            for (w.impl.code.ops) |op| switch (op) {
                .push => |v| try c.literal(b, v),
                .call => |inner| {
                    try c.depend(inner);
                    try c.prim(b, c.primOf(inner).?);
                },
                else => unreachable,
            };
            return;
        }
        const nin = (try c.arity(w)).in;
        const s = b.now.?;
        if (s.depth < nin) return error.No;
        const first = s.depth - nin;
        const in = if (nin == 0) 0 else s.kinds >> @intCast(first) & ((@as(u64, 1) << @intCast(nin)) - 1);
        const i = try c.job(w, nin, in);
        const callee = c.jobs.items[i];
        for (0..nin) |_| _ = try pop(b);
        for (0..callee.nout) |k| _ = try push(b, callee.out >> @intCast(k) & 1 != 0);
        // the last call of a body, with nothing of ours beneath it: go there, so that a
        // word that ends by calling itself runs in constant depth
        if (tail and first == 0) {
            try c.leave(b);
            try c.calls.append(c.a, .{ .at = try c.jump(&.{0xe9}), .job = i });
            b.now = null;
            return;
        }
        if (first != 0) try c.slot(&.{ 0x48, 0x8d, 0x9b }, first); // lea rbx, [rbx+first]
        try c.calls.append(c.a, .{ .at = try c.jump(&.{0xe8}), .job = i });
        if (first != 0) {
            try c.bytes(&.{ 0x48, 0x8d, 0x9b }); // lea rbx, [rbx-first]
            try c.imm32(-@as(i64, first) * 8);
        }
    }

    fn goTo(c: *Compiler, b: *Body, op: []const u8, target: usize) Failed!void {
        try meet(b, target, b.now.?);
        const at = try c.jump(op);
        try b.jumps.append(c.a, .{ .at = at, .op = target });
    }

    fn body(c: *Compiler, j: usize) Failed!void {
        const code = c.jobs.items[j].code;
        const ops = code.ops;
        const nin = c.jobs.items[j].nin;
        if (code.nslots > max_locals) return error.No;
        var b: Compiler.Body = .{
            .shapes = try c.a.alloc(?Shape, ops.len + 1),
            .places = try c.a.alloc(usize, ops.len + 1),
            .nlocals = code.nslots,
            .frame = code.nslots * 8,
            .now = .{ .depth = nin, .kinds = c.jobs.items[j].in, .set = 0 },
            .max = nin,
        };
        @memset(b.shapes, null);
        @memset(b.places, std.math.maxInt(usize));

        c.jobs.items[j].at = c.out.items.len;
        try c.bytes(&.{ 0x49, 0xff, 0xcd }); // dec r13
        try c.bail(&.{ 0x0f, 0x84 }); // jz
        // room for the slots this body uses; how many is filled in at the end
        try c.bytes(&.{ 0x48, 0x8d, 0x83 }); // lea rax, [rbx+max]
        const room = c.out.items.len;
        try c.imm32(0);
        try c.bytes(&.{ 0x4c, 0x39, 0xe0 }); // cmp rax, r12
        try c.bail(&.{ 0x0f, 0x87 }); // ja
        if (b.frame != 0) {
            try c.bytes(&.{ 0x48, 0x81, 0xec }); // sub rsp
            try c.imm32(b.frame);
        }

        var i: usize = 0;
        while (i <= ops.len) : (i += 1) {
            if (b.shapes[i]) |s| {
                if (b.now) |here| try meet(&b, i, here);
                b.now = b.shapes[i] orelse s;
            } else if (b.now != null) b.shapes[i] = b.now;
            b.places[i] = c.out.items.len;
            if (i == ops.len) break;
            if (b.now == null) continue;
            switch (ops[i]) {
                .push => |v| try c.literal(&b, v),
                .call => |w| {
                    const tail = i + 1 == ops.len or (ops[i + 1] == .jump and i + 2 + ops[i + 1].jump == ops.len);
                    // a tail call has to leave what this word leaves
                    const same = tail and w.impl == .code and !c.small(w.impl.code) and (try c.arity(w)).out == c.jobs.items[j].nout;
                    try c.callOp(&b, w, same);
                },
                .local_get => |k| {
                    if (k >= b.nlocals or b.now.?.set >> @intCast(k) & 1 == 0) return error.No;
                    try c.loadLocal(k);
                    try c.store(try push(&b, b.local_flags >> @intCast(k) & 1 != 0));
                },
                .local_set => |k| {
                    const x = try pop(&b);
                    try c.setLocal(&b, k, x.flag);
                    try c.load(x.d);
                    try c.storeLocal(k);
                },
                .jump => |n| {
                    try c.goTo(&b, &.{0xe9}, i + 1 + n);
                    b.now = null;
                },
                .branch => |x| {
                    const flag = try pop(&b);
                    if (!flag.flag) return error.No;
                    try c.load(flag.d);
                    try c.bytes(&.{ 0x48, 0x85, 0xc0 }); // test rax, rax
                    try c.goTo(&b, &.{ 0x0f, 0x84 }, i + 1 + x.to);
                },
                .loop_top => {},
                .back => |n| {
                    try c.goTo(&b, &.{0xe9}, i + 1 - n);
                    b.now = null;
                },
                .for_start => |x| {
                    // three locals: the index, the limit and the step
                    if (x.stepped) {
                        const step = try popNum(&b);
                        try c.load(step);
                        try c.bytes(&.{ 0x48, 0x85, 0xc0 });
                        try c.bail(&.{ 0x0f, 0x84 });
                    } else try c.constant(1);
                    try c.setLocal(&b, x.slot + 2, false);
                    try c.storeLocal(x.slot + 2);
                    for ([_]u32{ x.slot + 1, x.slot }) |k| {
                        const v = try popNum(&b);
                        try c.setLocal(&b, k, false);
                        try c.load(v);
                        try c.storeLocal(k);
                    }
                },
                .for_next => |x| {
                    const target = i + 1 + x.exit;
                    try c.loadLocal(x.slot + 2);
                    try c.bytes(&.{ 0x48, 0x85, 0xc0 });
                    const down = try c.jump(&.{ 0x0f, 0x8e }); // jle
                    try c.loadLocal(x.slot);
                    try c.slot(&.{ 0x48, 0x3b, 0x84, 0x24 }, x.slot + 1); // cmp rax, limit
                    try c.goTo(&b, &.{ 0x0f, 0x8d }, target); // jge
                    const go = try c.jump(&.{0xe9});
                    c.patch(down, c.out.items.len);
                    try c.loadLocal(x.slot);
                    try c.slot(&.{ 0x48, 0x3b, 0x84, 0x24 }, x.slot + 1);
                    try c.goTo(&b, &.{ 0x0f, 0x8e }, target); // jle
                    c.patch(go, c.out.items.len);
                    try c.loadLocal(x.slot);
                    try c.store(try push(&b, false));
                },
                .for_back => |x| {
                    try c.loadLocal(x.slot);
                    try c.slot(&.{ 0x48, 0x03, 0x84, 0x24 }, x.slot + 2); // add rax, step
                    // a step past the largest number ends the loop
                    const fits = try c.jump(&.{ 0x0f, 0x81 }); // jno
                    try c.loadLocal(x.slot + 1);
                    c.patch(fits, c.out.items.len);
                    try c.storeLocal(x.slot);
                    try c.goTo(&b, &.{0xe9}, i + 1 - x.back);
                    b.now = null;
                },
                .@"try", .match => return error.No,
            }
        }

        if (b.now) |end| {
            if (end.depth != c.jobs.items[j].nout) return error.No;
            // results of other kinds than were assumed: note them, and compile again
            const live = (@as(u64, 1) << @intCast(end.depth)) - 1;
            c.jobs.items[j].out = end.kinds & live;
            try c.leave(&b);
            try c.bytes(&.{0xc3});
        }
        for (b.jumps.items) |x| c.patch(x.at, b.places[x.op]);
        std.mem.writeInt(i32, c.out.items[room..][0..4], @intCast(b.max * 8), .little);
    }

    fn setLocal(c: *Compiler, b: *Body, k: u32, flag: bool) Failed!void {
        _ = c;
        if (k >= b.nlocals) return error.No;
        const bit = @as(u32, 1) << @intCast(k);
        if (b.local_known & bit != 0 and (b.local_flags & bit != 0) != flag) return error.No;
        b.local_known |= bit;
        if (flag) b.local_flags |= bit;
        b.now.?.set |= bit;
    }

    // ---- the whole ----

    /// push rbx r12 r13 r14 r15; take the arguments; note the stack; call; say how it went
    const trampoline = [_]u8{
        0x53, 0x41, 0x54, 0x41, 0x55, 0x41, 0x56, 0x41, 0x57,
        0x48, 0x89, 0xfb, 0x49, 0x89, 0xf4, 0x49, 0x89, 0xd5,
        0x49, 0x89, 0xe6, 0xff, 0xd1, 0x31, 0xc0, 0xeb, 0x08,
        // giving up: back to the stack as it was
        0x4c, 0x89, 0xf4, 0xb8, 0x01, 0x00, 0x00, 0x00,
        0x41, 0x5f, 0x41, 0x5e, 0x41, 0x5d, 0x41, 0x5c, 0x5b, 0xc3,
    };
    const give_up = 27;

    /// Compile the first job and all it calls. The kinds a word leaves are found by
    /// assuming them, and going again if the assumption was wrong.
    fn all(c: *Compiler) Failed!void {
        for (0..4) |_| {
            c.out.clearRetainingCapacity();
            c.bails.clearRetainingCapacity();
            c.calls.clearRetainingCapacity();
            try c.bytes(&trampoline);
            var assumed: std.ArrayList(Kinds) = .empty;
            var j: usize = 0;
            while (j < c.jobs.items.len) : (j += 1) {
                while (assumed.items.len < c.jobs.items.len) try assumed.append(c.a, c.jobs.items[assumed.items.len].out);
                try c.body(j);
            }
            while (assumed.items.len < c.jobs.items.len) try assumed.append(c.a, c.jobs.items[assumed.items.len].out);
            const right = for (c.jobs.items, assumed.items) |x, was| {
                if (x.out != was) break false;
            } else true;
            if (!right) continue;
            for (c.calls.items) |x| c.patch(x.at, c.jobs.items[x.job].at);
            for (c.bails.items) |at| c.patch(at, give_up);
            return;
        }
        return error.No;
    }
};

/// Compile `w` for the kinds of the values now on top of the stack.
fn compile(vm: *Vm, w: *Word) Failed!?*const Unit {
    var arena: std.heap.ArenaAllocator = .init(std.heap.page_allocator);
    defer arena.deinit();
    var c: Compiler = .{ .vm = vm, .a = arena.allocator() };
    const nin = (try c.arity(w)).in;
    const items = vm.stack.items;
    if (items.len < nin) return null;
    var in: Kinds = 0;
    for (items[items.len - nin ..], 0..) |v, i| switch (v) {
        .int => {},
        .boolean => in |= @as(u64, 1) << @intCast(i),
        else => return null,
    };
    _ = try c.job(w, nin, in);
    try c.all();

    const linux = std.os.linux;
    const len = std.mem.alignForward(usize, c.out.items.len, std.heap.page_size_min);
    const at = linux.mmap(null, len, .{ .READ = true, .WRITE = true }, .{ .TYPE = .PRIVATE, .ANONYMOUS = true }, -1, 0);
    if (linux.errno(at) != .SUCCESS) return null;
    const memory = @as([*]align(std.heap.page_size_min) u8, @ptrFromInt(at))[0..len];
    @memcpy(memory[0..c.out.items.len], c.out.items);
    if (linux.errno(linux.mprotect(memory.ptr, len, .{ .READ = true, .EXEC = true })) != .SUCCESS) return null;

    try vm.jit_code.append(vm.a, memory);
    const first = c.jobs.items[0];
    const unit = try vm.a.create(Unit);
    unit.* = .{
        .enter = @ptrCast(memory.ptr),
        .entry = memory.ptr + first.at,
        .nin = first.nin,
        .in = first.in,
        .nout = first.nout,
        .out = first.out,
        // kept where the collector looks, so that a body compiled is not given to another
        .deps = try vm.a.dupe(Dep, c.deps.items),
        .memory = memory,
    };
    if (vm.jit_stack.len == 0) vm.jit_stack = try vm.a.alloc(i64, stack_len);
    return unit;
}
