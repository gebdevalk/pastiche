//! Threads. Each has a VM and a heap of its own and shares nothing: what a thread is
//! started with, and what it is sent, is copied. So the collector needs no locks, and one
//! thread's collection never stops another.
const std = @import("std");
const Io = std.Io;
const vm_mod = @import("vm.zig");
const Lazy = @import("lazy.zig").Lazy;
const jit = @import("jit.zig");
const root = @import("root.zig");
const prims = @import("prims.zig");
const records = @import("record.zig");
const arrays = @import("arrays.zig");
const gear = @import("gear.zig");
const Heap = @import("heap.zig").Heap;
const Vm = vm_mod.Vm;
const Value = vm_mod.Value;
const Word = vm_mod.Word;
const Code = vm_mod.Code;
const Closure = vm_mod.Closure;
const Error = vm_mod.Error;

const gpa = std.heap.page_allocator;

// ---------------------------------------------------------------- copying --

/// Copies values, and for a new thread code and words, into other memory.
const Copier = struct {
    /// where the copies go
    a: std.mem.Allocator,
    /// the VM they are for; null for a message on its way
    to: ?*Vm,
    /// the VM words are copied from; null for a message, which carries none
    from: ?*Vm = null,
    seen: std.AutoHashMapUnmanaged(usize, *anyopaque) = .empty,
    /// the words copied whose translation is still to be
    geared: std.ArrayList([2]*Word) = .empty,

    fn known(c: *Copier, comptime T: type, p: *const anyopaque) ?*T {
        const q = c.seen.get(@intFromPtr(p)) orelse return null;
        return @ptrCast(@alignCast(q));
    }

    fn note(c: *Copier, p: *const anyopaque, q: *anyopaque) Error!void {
        try c.seen.put(gpa, @intFromPtr(p), q);
    }

    pub fn name(c: *Copier, s: []const u8) Error![]const u8 {
        return if (c.to) |v| v.intern(s) else c.a.dupe(u8, s);
    }

    fn values(c: *Copier, from: []const Value) Error![]Value {
        const out = try c.a.alloc(Value, from.len);
        for (out, from) |*x, v| x.* = try c.value(v);
        return out;
    }

    pub fn value(c: *Copier, v: Value) Error!Value {
        if (!vm_mod.descend()) return error.TooDeep;
        defer vm_mod.ascend();
        return switch (v) {
            .int, .rat, .float, .boolean, .ok, .nil => v,
            .str => |s| .{ .str = try c.a.dupe(u8, s) },
            .kw => |s| .{ .kw = try c.name(s) },
            .@"error" => |s| .{ .@"error" = try c.name(s) },
            .vec => |x| blk: {
                const items = try gpa.alloc(Value, x.len);
                defer gpa.free(items);
                for (items, 0..) |*item, i| item.* = try c.value(x.get(i));
                const out = try c.a.create(vm_mod.Vec);
                out.* = try vm_mod.Vec.fromSlice(c.a, items);
                break :blk .{ .vec = out };
            },
            .map => |m| blk: {
                const pairs = try gpa.alloc(vm_mod.Map.Entry, m.count);
                defer gpa.free(pairs);
                m.copyTo(pairs);
                var out: vm_mod.Map = .empty;
                for (pairs) |e| out = try out.put(c.a, try c.value(e.key), try c.value(e.value));
                const p = try c.a.create(vm_mod.Map);
                p.* = out;
                break :blk .{ .map = p };
            },
            .array => |x| .{ .array = try arrays.copy(c.a, x.*) },
            // like a box: a new thread gets its own, and it is not for sending
            .buffer => |x| blk: {
                if (c.from == null) return error.TypeMismatch;
                if (c.known(arrays.Array, x)) |p| break :blk .{ .buffer = p };
                const p = try arrays.copy(c.a, x.*);
                try c.note(x, p);
                break :blk .{ .buffer = p };
            },
            .set => |s| blk: {
                const members = try gpa.alloc(vm_mod.Map.Entry, s.count);
                defer gpa.free(members);
                s.copyTo(members);
                var out: vm_mod.Map = .empty;
                for (members) |e| out = try out.put(c.a, try c.value(e.key), .ok);
                const p = try c.a.create(vm_mod.Map);
                p.* = out;
                break :blk .{ .set = p };
            },
            .lazy => |s| .{ .lazy = try c.lazy(s) },
            .list => |l| blk: {
                const items = try gpa.alloc(Value, l.len);
                defer gpa.free(items);
                l.copyTo(items);
                for (items) |*item| item.* = try c.value(item.*);
                const p = try c.a.create(vm_mod.List);
                p.* = try vm_mod.List.empty.before(c.a, items);
                break :blk .{ .list = p };
            },
            inline .sorted_map, .sorted_set => |t, tag| blk: {
                const es = try gpa.alloc(vm_mod.Tree.Entry, t.count());
                defer gpa.free(es);
                t.copyTo(es);
                var out: vm_mod.Tree = .empty;
                for (es) |e| out = try out.put(c.a, try c.value(e.key), try c.value(e.value));
                const p = try c.a.create(vm_mod.Tree);
                p.* = out;
                break :blk @unionInit(Value, @tagName(tag), p);
            },
            .record => |r| blk: {
                const out = try c.a.create(records.Record);
                out.* = .{ .type = try c.recordType(r.type), .values = try c.values(r.values), .tag = r.tag };
                break :blk .{ .record = out };
            },
            // the rest are part of one program, and go only to a new thread
            .quot => |q| if (c.from == null) error.TypeMismatch else .{ .quot = try c.closure(q) },
            .word => |w| if (c.from == null) error.TypeMismatch else .{ .word = try c.word(w) },
            .box => |b| blk: {
                if (c.from == null) return error.TypeMismatch;
                if (c.known(Value, b)) |p| break :blk .{ .box = p };
                const p = try c.a.create(Value);
                p.* = .nil;
                try c.note(b, p);
                p.* = try c.value(b.*);
                break :blk .{ .box = p };
            },
        };
    }

    /// Cell by cell, so a long one is not gone into deeply. Only what is worked out can be sent,
    /// as what is not is quotations; a new thread gets those too.
    fn lazy(c: *Copier, from: *Lazy) Error!*Lazy {
        var head: *Lazy = undefined;
        var link = &head;
        var s = from;
        while (true) {
            if (c.known(Lazy, s)) |p| {
                link.* = p;
                return head;
            }
            const p = try c.a.create(Lazy);
            link.* = p;
            p.* = .running;
            try c.note(s, p);
            if (c.from == null and s.* != .item and s.* != .empty) return error.TypeMismatch;
            p.* = switch (s.*) {
                .item => |x| {
                    p.* = .{ .item = .{ .first = try c.value(x.first), .next = p } };
                    link = &p.item.next;
                    s = x.next;
                    continue;
                },
                .empty => .empty,
                .running => return error.TypeMismatch,
                .call => |f| .{ .call = try c.closure(f) },
                .after => |x| .{ .after = .{ .x = try c.value(x.x), .f = try c.closure(x.f) } },
                .vec => |x| .{ .vec = .{ .of = (try c.value(.{ .vec = x.of })).vec, .at = x.at } },
                .array => |x| .{ .array = .{ .of = try arrays.copy(c.a, x.of.*), .at = x.at } },
                inline .map, .filter, .take_while => |x, tag| @unionInit(Lazy, @tagName(tag), .{ .of = (try c.value(.{ .lazy = x.of })).lazy, .f = try c.closure(x.f) }),
                inline .take, .skip => |x, tag| @unionInit(Lazy, @tagName(tag), .{ .of = (try c.value(.{ .lazy = x.of })).lazy, .n = x.n }),
                inline .concat, .zip => |x, tag| @unionInit(Lazy, @tagName(tag), .{ (try c.value(.{ .lazy = x[0] })).lazy, (try c.value(.{ .lazy = x[1] })).lazy }),
            };
            return head;
        }
    }

    pub fn recordType(c: *Copier, t: *const records.Type) Error!*const records.Type {
        if (c.known(records.Type, t)) |p| return p;
        // one the receiver already declares the same way is that one
        if (c.to) |v| if (v.structs.get(t.name)) |have| {
            if (have.same(t) and t.defaults.len == 0) return have;
        };
        const fields = try c.a.alloc([]const u8, t.fields.len);
        for (fields, t.fields) |*f, x| f.* = try c.name(x);
        const of = try c.a.alloc(?*const records.Type, t.of.len);
        for (of, t.of) |*o, x| o.* = if (x) |y| try c.recordType(y) else null;
        const out = try c.a.create(records.Type);
        out.* = .{ .of = of, .name = try c.a.dupe(u8, t.name), .fields = fields, .kinds = try c.a.dupe(records.FieldKind, t.kinds), .is_union = t.is_union };
        try c.note(t, out);
        const defaults = try c.a.alloc(?Value, t.defaults.len);
        for (defaults, t.defaults) |*d, x| d.* = if (x) |y| try c.value(y) else null;
        out.defaults = defaults;
        return out;
    }

    fn closure(c: *Copier, q: *const Closure) Error!*Closure {
        if (c.known(Closure, q)) |p| return p;
        const out = try c.a.create(Closure);
        try c.note(q, out);
        out.* = .{ .code = try c.code(q.code), .curried = try c.values(q.curried) };
        return out;
    }

    fn code(c: *Copier, x: *const Code) Error!*const Code {
        if (c.known(Code, x)) |p| return p;
        const out = try c.a.create(Code);
        try c.note(x, out);
        const ops = try c.a.alloc(vm_mod.Op, x.ops.len);
        out.* = .{ .ops = ops, .nslots = x.nslots, .name = try c.a.dupe(u8, x.name), .quote = x.quote, .file = try c.a.dupe(u8, x.file), .lines = try c.a.dupe(u32, x.lines) };
        for (ops, x.ops) |*o, op| o.* = switch (op) {
            .push => |v| .{ .push = try c.value(v) },
            .call => |w| .{ .call = try c.word(w) },
            .@"try", .local_get, .local_set, .jump, .branch, .loop_top, .back, .for_start, .for_next, .for_back => op,
            .match => |m| .{ .match = try c.match(m) },
        };
        return out;
    }

    pub fn match(c: *Copier, m: *const vm_mod.Match) Error!*vm_mod.Match {
        const arms = try c.a.dupe(vm_mod.Match.Arm, m.arms);
        // variants are compared as interned in the thread that runs them
        for (arms) |*arm| arm.name = (try c.value(.{ .kw = arm.name })).kw;
        const out = try c.a.create(vm_mod.Match);
        out.* = .{ .arms = arms, .other = m.other };
        return out;
    }

    /// The new thread's word for `w`: its own where it has the same one, else a copy.
    pub fn word(c: *Copier, w: *const Word) Error!*Word {
        if (c.known(Word, w)) |p| return p;
        const from = c.from.?;
        const to = c.to.?;
        var vocabs = from.vocabs.valueIterator();
        const vocab_name = while (vocabs.next()) |v| {
            if (v.*.words.get(w.name) == w) break v.*.name;
        } else "kernel";
        const vocab = to.vocabs.get(vocab_name) orelse blk: {
            const v = try to.a.create(vm_mod.Vocab);
            v.* = .{ .name = try to.a.dupe(u8, vocab_name) };
            try to.vocabs.put(to.a, v.name, v);
            break :blk v;
        };
        // built in, or from the prelude and never redefined
        if (w.seq == 0) if (vocab.words.get(w.name)) |have| {
            try c.note(w, have);
            return have;
        };
        const out = try to.wordIn(vocab, w.name);
        // noted first: a word may call itself
        try c.note(w, out);
        out.imm = w.imm;
        out.file = try to.a.dupe(u8, w.file);
        out.line = w.line;
        out.private = w.private;
        out.pure = w.pure;
        out.seq = w.seq;
        out.impl = switch (w.impl) {
            .undefined => .undefined,
            .prim => |p| .{ .prim = p },
            .immediate => |p| .{ .immediate = p },
            .code => |x| .{ .code = try c.code(x) },
            .closure => |q| .{ .closure = try c.closure(q) },
        };
        if (w.gear != null) try c.geared.append(to.a, .{ @constCast(w), out });
        return out;
    }
};

// --------------------------------------------------------------- mailboxes --

const Message = struct {
    arena: std.heap.ArenaAllocator,
    value: Value,
    next: ?*Message = null,
};

/// One per thread ever started; 0 is the first thread. Kept to the end of the program.
const Box = struct {
    first: ?*Message = null,
    last: ?*Message = null,
    ended: bool = false,
};

/// one lock and one signal for all of it: there are few threads
var lock: std.c.pthread_mutex_t = .{};
var changed: std.c.pthread_cond_t = .{};
var main_box: Box = .{};
var boxes: std.ArrayList(*Box) = .empty;
/// threads that have not ended, not counting the first
var running: usize = 0;

threadlocal var self_id: usize = 0;
threadlocal var parent_id: usize = 0;

fn acquire() void {
    _ = std.c.pthread_mutex_lock(&lock);
}
fn release() void {
    _ = std.c.pthread_mutex_unlock(&lock);
}

/// with the lock held
fn boxOf(id: i64) ?*Box {
    if (id == 0) return &main_box;
    if (id < 0 or id > boxes.items.len) return null;
    return boxes.items[@intCast(id - 1)];
}

/// with the lock held
fn takeFrom(box: *Box) ?*Message {
    const m = box.first orelse return null;
    box.first = m.next;
    if (box.first == null) box.last = null;
    return m;
}

fn drop(m: *Message) void {
    m.arena.deinit();
    gpa.destroy(m);
}

fn deliver(vm: *Vm, m: *Message) Error!void {
    defer drop(m);
    var c: Copier = .{ .a = vm.a, .to = vm };
    defer c.seen.deinit(gpa);
    try vm.push(try c.value(m.value));
}

// ----------------------------------------------------------------- threads --

const Thread = struct {
    heap: Heap = .{},
    vm: Vm = undefined,
    body: *Closure = undefined,
    id: usize,
    parent: usize,
    clock: i128,
    /// where its random numbers start
    seed: u64,
    out_buf: [4096]u8 = undefined,
    out: union(enum) { file: Io.File.Writer, none: Io.Writer.Discarding } = undefined,

    fn writer(t: *Thread) *Io.Writer {
        return switch (t.out) {
            .file => |*w| &w.interface,
            .none => |*w| &w.writer,
        };
    }

    fn destroy(t: *Thread) void {
        jit.release(&t.vm);
        t.vm.deinit();
        t.heap.deinit();
        gpa.destroy(t);
    }
};

/// A VM for a new thread, holding copies of what `q` needs from `from`.
fn prepare(t: *Thread, from: *Vm, q: *const Closure) !void {
    t.out = if (from.io) |io|
        .{ .file = .initStreaming(.stdout(), io, &t.out_buf) }
    else
        .{ .none = .init(&t.out_buf) };
    const vm = &t.vm;
    vm.* = try Vm.init(t.heap.allocator(), t.writer());
    vm.heap = &t.heap;
    vm.io = from.io;
    vm.data_only = from.data_only;
    try root.loadPrelude(vm);
    vm.dir = try vm.a.dupe(u8, from.dir);
    const args = try vm.a.alloc([]const u8, from.args.len);
    for (args, from.args) |*x, y| x.* = try vm.a.dupe(u8, y);
    vm.args = args;

    // made once and never changed, outside any heap: both may read them
    vm.search = from.search;
    for (from.foreign.items) |f| try vm.foreign.append(vm.a, f);
    for (from.natives.items) |f| try vm.natives.append(vm.a, f);
    vm.bundle = from.bundle;

    var c: Copier = .{ .a = vm.a, .to = vm, .from = from };
    defer c.seen.deinit(gpa);
    var structs = from.structs.iterator();
    while (structs.next()) |e| {
        const copy = try c.recordType(e.value_ptr.*);
        try vm.structs.put(vm.a, copy.name, copy);
    }
    t.body = try c.closure(q);
    // once every word is there, as they name one another; this may bring in more
    while (c.geared.pop()) |pair| pair[1].gear = try gear.copy(&c, pair[0], pair[1]);
}

fn run(t: *Thread) void {
    self_id = t.id;
    parent_id = t.parent;
    prims.setClock(t.clock);
    prims.setSeed(t.seed);
    const vm = &t.vm;
    vm.apply(t.body) catch |e| if (e != error.Quit) {
        vm.noteTrace();
        // the word it happened in, not the last one read while starting up
        vm.err_token = if (vm.failed) |f| f.word else "?";
        vm.out.print("thread {d} ", .{t.id}) catch {};
        root.report(vm, e, "error", "");
        _ = vm_mod.background_failures.fetchAdd(1, .monotonic);
    };
    vm.out.flush() catch {};
    t.destroy();

    acquire();
    defer release();
    const box = boxOf(@intCast(self_id)).?;
    box.ended = true;
    while (takeFrom(box)) |m| drop(m);
    running -= 1;
    _ = std.c.pthread_cond_broadcast(&changed);
}

/// ( quot -- id )  run quot in a thread of its own
fn threadP(vm: *Vm) Error!void {
    const q = try vm.popQuot();
    const box = try gpa.create(Box);
    box.* = .{};

    acquire();
    boxes.append(gpa, box) catch {
        release();
        return error.OutOfMemory;
    };
    const id = boxes.items.len;
    running += 1;
    release();
    errdefer {
        acquire();
        box.ended = true;
        running -= 1;
        release();
    }

    const t = try gpa.create(Thread);
    t.* = .{ .id = id, .parent = self_id, .clock = prims.clock(), .seed = prims.drawSeed() };
    errdefer t.destroy();
    prepare(t, vm, q) catch |e| return switch (e) {
        error.OutOfMemory => error.OutOfMemory,
        else => error.Failed,
    };
    vm.out.flush() catch return error.Failed;
    const handle = std.Thread.spawn(.{}, run, .{t}) catch return error.Failed;
    handle.detach();
    try vm.push(.{ .int = @intCast(id) });
}

/// ( id x -- )  put a copy of x in that thread's mailbox
fn sendP(vm: *Vm) Error!void {
    const x = try vm.pop();
    const id = try vm.popInt();
    const m = try gpa.create(Message);
    m.* = .{ .arena = .init(gpa), .value = .nil };
    errdefer drop(m);
    var c: Copier = .{ .a = m.arena.allocator(), .to = null };
    defer c.seen.deinit(gpa);
    m.value = try c.value(x);
    vm.out.flush() catch return error.Failed;

    acquire();
    defer release();
    const box = boxOf(id) orelse return error.OutOfRange;
    // nobody will read it
    if (box.ended) return drop(m);
    if (box.last) |last| last.next = m else box.first = m;
    box.last = m;
    _ = std.c.pthread_cond_broadcast(&changed);
}

/// ( -- x )  the oldest message, waiting for one
fn receiveP(vm: *Vm) Error!void {
    vm.out.flush() catch return error.Failed;
    acquire();
    const box = boxOf(@intCast(self_id)).?;
    const m = while (true) {
        if (takeFrom(box)) |m| break m;
        // the first thread, alone: nothing can ever come
        if (self_id == 0 and running == 0) {
            release();
            return vm.push(.{ .@"error" = try vm.intern("no-threads") });
        }
        _ = std.c.pthread_cond_wait(&changed, &lock);
    };
    release();
    try deliver(vm, m);
}

/// ( -- x ? )  a message if there is one
fn pollP(vm: *Vm) Error!void {
    acquire();
    const m = takeFrom(boxOf(@intCast(self_id)).?);
    release();
    if (m) |msg| try deliver(vm, msg) else try vm.push(.nil);
    try vm.push(.{ .boolean = m != null });
}

fn selfP(vm: *Vm) Error!void {
    try vm.push(.{ .int = @intCast(self_id) });
}

fn parentP(vm: *Vm) Error!void {
    try vm.push(.{ .int = @intCast(parent_id) });
}

/// ( id -- )  wait until that thread has ended
fn waitP(vm: *Vm) Error!void {
    const id = try vm.popInt();
    if (id == 0 or id == self_id) return error.OutOfRange;
    vm.out.flush() catch return error.Failed;
    acquire();
    defer release();
    const box = boxOf(id) orelse return error.OutOfRange;
    while (!box.ended) _ = std.c.pthread_cond_wait(&changed, &lock);
}

pub const Entry = struct { []const u8, *const fn (*Vm) Error!void };

pub const entries = [_]Entry{
    .{ "thread", threadP },
    .{ "send", sendP },
    .{ "receive", receiveP },
    .{ "poll", pollP },
    .{ "self", selfP },
    .{ "parent", parentP },
    .{ "wait", waitP },
};
