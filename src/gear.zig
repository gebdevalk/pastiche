//! The second gear: `to-zig: name` writes a word, and the words it calls, as Zig
//! functions, builds them, and lets the word run as that. The stack is gone: each place on
//! it is a variable. Numbers, strings and maps of known type are plain Zig; any other
//! value is carried as it is, and what there is no Zig for is done by the interpreter's
//! own word, so the code does what the word did.
const std = @import("std");
const Io = std.Io;
const vm_mod = @import("vm.zig");
const Vm = vm_mod.Vm;
const Value = vm_mod.Value;
const Word = vm_mod.Word;
const Code = vm_mod.Code;
const Map = vm_mod.Map;
const records = vm_mod.records;
const types = @import("types.zig");
const Error = vm_mod.Error;
const native = @import("native.zig");
const abi = @import("abi");
const rt = @import("gear_rt.zig");
const Slot = abi.Slot;
const Kind = rt.Kind;

const rt_src = @embedFile("gear_rt.zig");
const abi_src = @embedFile("native_abi.zig");
const gpa = std.heap.page_allocator;

comptime {
    // a value is carried through the code as gear_rt.Val
    std.debug.assert(@sizeOf(Value) <= @sizeOf(rt.Val) and @alignOf(Value) <= @alignOf(rt.Val));
}

/// translated frames on the machine stack at once; deeper is left to the interpreter
const max_depth = 1500;

/// what the code knows of a value: its type, and for some what it is
const Ty = struct {
    kind: Tag,
    k: Kind = .int,
    v: Kind = .int,
    /// an error or `ok`, as a word that can fail leaves
    outcome: bool = false,
    /// a value written in the word, or a quotation with values curried onto it
    known: ?Value = null,
    curried: u8 = 0,

    const Tag = enum { int, float, boolean, str, map, any };
    const int: Ty = .{ .kind = .int };
    const float: Ty = .{ .kind = .float };
    const flag: Ty = .{ .kind = .boolean };
    const text: Ty = .{ .kind = .str };
    const any: Ty = .{ .kind = .any };

    /// held in the same kind of variable
    fn eql(a: Ty, b: Ty) bool {
        return a.kind == b.kind and (a.kind != .map or (a.k == b.k and a.v == b.v));
    }
    fn zig(t: Ty) []const u8 {
        return switch (t.kind) {
            .int => "i64",
            .float => "f64",
            .boolean => "bool",
            .str => "[]const u8",
            .map => "*const anyopaque",
            .any => "rt.Val",
        };
    }
    /// a tag that keeps variables of different types apart
    fn tag(t: Ty, a: std.mem.Allocator) Error![]const u8 {
        const letters = "ifbsmv";
        if (t.kind != .map) return letters[@intFromEnum(t.kind)..][0..1];
        return std.fmt.allocPrint(a, "m{c}{c}", .{ letters[@intFromEnum(t.k)], letters[@intFromEnum(t.v)] });
    }
    fn scalar(t: Ty) Kind {
        return @enumFromInt(@intFromEnum(t.kind));
    }
    fn of(k: Kind) Ty {
        return .{ .kind = @enumFromInt(@intFromEnum(k)) };
    }
    /// what is known of a value that came either way
    fn join(a: Ty, b: Ty) Ty {
        var t = if (a.eql(b)) a else any;
        t.outcome = a.outcome or b.outcome;
        const kept = a.known != null and b.known != null and std.meta.eql(a.known.?, b.known.?) and a.curried == b.curried;
        t.known = if (kept) a.known else null;
        t.curried = if (kept) a.curried else 0;
        return t;
    }
    fn same(a: Ty, b: Ty) bool {
        return a.eql(b) and a.outcome == b.outcome and (a.known == null) == (b.known == null) and a.curried == b.curried;
    }
};

const Gear = struct {
    /// null while it is still being built
    entry: std.atomic.Value(?Entry_) = .init(null),
    /// where a build in the background puts it
    later: ?*const std.atomic.Value(?Entry_) = null,
    /// the last map each parameter was checked for; being held, its address is not reused
    seen: [abi.max_params]?*const Map = @splat(null),
    in: []const Ty,
    out: []const Ty,
    /// the word as it was, for when the code cannot be used
    plain: *Word,
    /// the words written into the code, as they were then
    deps: []const Dep,
    /// the values and words the code asks for by number
    consts: []const rt.Val,
    calls: []const *Word,
    matches: []const *const vm_mod.Match,
    source: []const u8,
};
const Entry_ = *const fn (*const rt.Host, [*]const rt.Val, [*]rt.Val, u32) callconv(.c) u32;
const Dep = struct { word: *const Word, impl: @FieldType(Word, "impl") };

/// one function to write: a word, for arguments of these types
const Job = struct {
    word: *Word,
    code: *const Code,
    in: []const Ty,
    out: ?[]const Ty = null,
    /// it calls itself, so what it leaves was taken from its signature
    recursed: bool = false,
    /// and that was too narrow: take `num` for any value
    loose: bool = false,
    /// a word of the interpreter's that the code calls, if it calls one
    calls_out: ?[]const u8 = null,
    /// the one that makes the code slower than the compiler's, if any does
    slow: ?[]const u8 = null,
    text: []const u8 = "",
};

const Failed = Error || error{ Underflow, Loosen };

/// what is on the stack, in the locals and marked before an op
const State = struct {
    stack: []const Ty,
    locals: []const ?Ty,
    marks: []const usize = &.{},
};

const Writer = struct {
    vm: *Vm,
    a: std.mem.Allocator,
    /// the word being translated: what it says of itself changes with it
    root: *const Word,
    jobs: std.ArrayList(*Job) = .empty,
    deps: std.ArrayList(Dep) = .empty,
    consts: std.ArrayList(Value) = .empty,
    calls: std.ArrayList(*Word) = .empty,
    matches: std.ArrayList(*const vm_mod.Match) = .empty,
    /// the map of each `{` in a body that holds only constants
    literals: std.AutoHashMapUnmanaged(*const vm_mod.Op, *const Map) = .empty,

    fn refuse(w: *Writer, comptime why: []const u8, args: anytype) Error {
        w.vm.err_token = std.fmt.allocPrint(w.vm.a, "to-zig: " ++ why, args) catch return error.OutOfMemory;
        return error.Failed;
    }

    fn index(w: *Writer, list: anytype, x: anytype) Error!u32 {
        for (list.items, 0..) |had, i| if (std.meta.eql(had, x)) return @intCast(i);
        try list.append(w.a, x);
        return @intCast(list.items.len - 1);
    }

    /// the function for `word` given these arguments, written once
    fn job(w: *Writer, word: *Word, code: *const Code, in: []const Ty) Failed!usize {
        next: for (w.jobs.items, 0..) |j, i| {
            if (j.code != code or j.in.len != in.len) continue;
            for (j.in, in) |x, y| if (!x.eql(y)) continue :next;
            // a word that calls itself is only known by what it says it leaves
            if (j.text.len == 0) {
                j.recursed = true;
                if (j.out == null) j.out = try w.declared(word, false, j.loose);
            }
            return i;
        }
        const j = try w.a.create(Job);
        const plain = try w.a.dupe(Ty, in);
        for (plain) |*t| t.* = .{ .kind = t.kind, .k = t.k, .v = t.v, .outcome = t.outcome };
        j.* = .{ .word = word, .code = code, .in = plain };
        const at = w.jobs.items.len;
        try w.jobs.append(w.a, j);
        errdefer w.jobs.shrinkRetainingCapacity(at);
        while (true) {
            w.body(j, at) catch |e| switch (e) {
                error.Loosen => {
                    w.jobs.shrinkRetainingCapacity(at + 1);
                    if (j.loose) return w.refuse("{s} does not leave what it says", .{word.name});
                    j.loose = true;
                    j.recursed = false;
                    j.out = null;
                    j.calls_out = null;
                    j.slow = null;
                    continue;
                },
                else => return e,
            };
            return at;
        }
    }

    /// The types a signature gives for what a word takes, or leaves. `loose`: a `num`
    /// may be any number, not only a whole one.
    fn declared(w: *Writer, word: *const Word, takes: bool, loose: bool) Error![]const Ty {
        const sig = word.sig orelse return w.refuse("{s} needs a signature such as ( num str -- num )", .{word.name});
        var text = std.mem.trim(u8, sig.text, " \t\r\n");
        if (text.len > 1 and text[0] == '(') text = text[1 .. text.len - 1];
        var out: std.ArrayList(Ty) = .empty;
        var after = false;
        var at: usize = 0;
        while (at < text.len) {
            if (std.ascii.isWhitespace(text[at])) {
                at += 1;
                continue;
            }
            // one type: a word, or all that a bracket holds
            var end = at;
            var depth: u32 = 0;
            while (end < text.len and (depth > 0 or !std.ascii.isWhitespace(text[end]))) : (end += 1) switch (text[end]) {
                '(', '[', '{' => depth += 1,
                ')', ']', '}' => depth -|= 1,
                else => {},
            };
            const t = text[at..end];
            at = end;
            if (std.mem.eql(u8, t, "--")) after = true else if (after != takes) try out.append(w.a, written(t, loose));
        }
        if (out.items.len != if (takes) sig.in.len else sig.out.len) return w.refuse("{s}: its signature {s} is not understood yet", .{ word.name, sig.text });
        return out.items;
    }

    fn written(t: []const u8, loose: bool) Ty {
        const eq = std.mem.eql;
        if (eq(u8, t, "num")) return if (loose) .any else .int;
        if (eq(u8, t, "f64") or eq(u8, t, "f32")) return .float;
        if (eq(u8, t, "bool")) return .flag;
        if (eq(u8, t, "str")) return .text;
        if (eq(u8, t, "ok")) return .{ .kind = .any, .outcome = true };
        if (t.len > 1 and (t[0] == 'i' or t[0] == 'u')) if (std.fmt.parseInt(u8, t[1..], 10)) |_| return .int else |_| {};
        if (t.len > 2 and t[0] == '{') {
            var it = std.mem.tokenizeAny(u8, t[1 .. t.len - 1], " \t\r\n");
            const k = written(it.next() orelse "", loose);
            const v = written(it.next() orelse "", loose);
            if (k.kind != .any and v.kind != .any and k.kind != .map and v.kind != .map) return .{ .kind = .map, .k = k.scalar(), .v = v.scalar() };
        }
        return .any;
    }

    /// Follow the ops until the types before each are known, then write them.
    fn body(w: *Writer, j: *Job, number: usize) Failed!void {
        const ops = j.code.ops;
        const states = try w.a.alloc(?State, ops.len + 1);
        @memset(states, null);
        const leaders = try w.a.alloc(bool, ops.len + 1);
        @memset(leaders, false);
        const locals = try w.a.alloc(?Ty, j.code.nslots);
        @memset(locals, null);
        states[0] = .{ .stack = j.in, .locals = locals };
        var work: std.ArrayList(usize) = .empty;
        try work.append(w.a, 0);
        var vars: std.StringArrayHashMapUnmanaged(Ty) = .empty;

        while (work.pop()) |pc| {
            if (pc == ops.len) continue;
            var step: Step = .{ .w = w, .j = j, .vars = &vars, .states = states };
            try step.run(pc, states[pc].?);
            for (step.next.items) |to| {
                if (to.pc > ops.len) return w.refuse("{s}: a jump out of the word", .{j.word.name});
                if (to.pc != (step.skips_to orelse pc + 1) or !step.falls) leaders[to.pc] = true;
                if (try w.meet(&states[to.pc], to.state, j)) try work.append(w.a, to.pc);
            }
        }
        const end = states[ops.len];
        if (j.recursed) {
            const said = j.out.?;
            if (end) |e| {
                if (said.len != e.stack.len) return w.refuse("{s} does not leave what it says", .{j.word.name});
                for (said, e.stack) |x, y| if (!x.eql(y) and x.kind != .any) return error.Loosen;
            }
        } else j.out = if (end) |e| e.stack else j.out orelse &.{};

        // what goes round gains nothing if every round is the interpreter's
        const around = try w.a.alloc(bool, ops.len);
        @memset(around, false);
        var again = j.recursed;
        for (ops, 0..) |op, pc| {
            const back: u32 = switch (op) {
                .back => |n| n,
                .for_back => |x| x.back,
                .call => |called| {
                    if (called == j.word) again = true;
                    continue;
                },
                else => continue,
            };
            @memset(around[pc + 1 - back .. pc + 1], true);
        }
        if (again) @memset(around, true);

        // the text
        var code: std.ArrayList(u8) = .empty;
        var switched = false;
        for (leaders) |l| {
            if (l) switched = true;
        }
        if (switched) try code.appendSlice(w.a, "    sw: switch (@as(u32, 0)) {\n        0 => {\n");
        var open = true;
        for (0..ops.len + 1) |pc| {
            const state = states[pc] orelse continue;
            var step: Step = .{ .w = w, .j = j, .vars = &vars, .states = states, .final = true, .around = around };
            if (pc != 0 and leaders[pc]) {
                if (open) try code.print(w.a, "            continue :sw {d};\n", .{pc});
                try code.print(w.a, "        }},\n        {d} => {{\n", .{pc});
                open = true;
            }
            if (pc == ops.len) {
                try code.appendSlice(w.a, "            return .{ ");
                for (state.stack, j.out.?, 0..) |t, said, d| {
                    const n = try step.name('s', d, t);
                    try code.print(w.a, "{s}, ", .{try step.convert(n, t, said)});
                }
                try code.appendSlice(w.a, "};\n");
                open = false;
                continue;
            }
            try step.run(pc, state);
            open = step.falls;
            if (step.falls) if (step.after) |now| try step.edge(now, step.skips_to orelse pc + 1);
            try code.appendSlice(w.a, step.text.items);
        }
        // a word that never comes to its end, as one that always fails
        if (switched) try code.appendSlice(w.a, "        },\n        else => unreachable,\n    }\n");

        var head: Step = .{ .w = w, .j = j, .vars = &vars, .states = states, .final = true };
        var out: std.ArrayList(u8) = .empty;
        try out.print(w.a, "\n// {s}\nconst R{d} = struct {{ ", .{ j.word.name, number });
        for (j.out.?) |t| try out.print(w.a, "{s}, ", .{t.zig()});
        try out.print(w.a, "}};\nfn f{d}(h: *const rt.Host, depth: u32", .{number});
        for (j.in, 0..) |t, i| try out.print(w.a, ", a{d}: {s}", .{ i, t.zig() });
        try out.print(w.a, ") rt.Fail!R{d} {{\n    _ = &h;\n", .{number});
        // too deep for the machine stack: the interpreter goes on, on its own
        try out.print(w.a, "    if (depth > {d}) {{\n        const a = [_]rt.Val{{ ", .{max_depth});
        for (j.in, 0..) |t, i| {
            const n = try std.fmt.allocPrint(w.a, "a{d}", .{i});
            try out.print(w.a, "{s}, ", .{try head.convert(n, t, .any)});
        }
        try out.print(w.a, "}};\n        var r: [{d}]rt.Val = undefined;\n        try rt.call(h, {d}, depth, &a, &r, false);\n        return .{{ ", .{ j.out.?.len, try w.index(&w.calls, j.word) });
        for (j.out.?, 0..) |t, i| {
            const n = try std.fmt.allocPrint(w.a, "r[{d}]", .{i});
            try out.print(w.a, "{s}, ", .{try head.convert(n, .any, t)});
        }
        try out.appendSlice(w.a, "};\n    }\n");
        for (j.in, 0..) |t, i| _ = try head.name('s', i, t);
        for (vars.keys(), vars.values()) |name, t| try out.print(w.a, "    var {s}: {s} = undefined;\n    _ = &{s};\n", .{ name, t.zig(), name });
        for (j.in, 0..) |t, i| try out.print(w.a, "    {s} = a{d};\n", .{ try head.name('s', i, t), i });
        try out.appendSlice(w.a, code.items);
        try out.appendSlice(w.a, "}\n");
        j.text = out.items;
    }

    /// Two ways to an op must bring a stack of one depth. A value that differs in type is
    /// carried as any value; a local set only one way is unset.
    fn meet(w: *Writer, at: *?State, new: State, j: *const Job) Error!bool {
        const old = at.* orelse {
            at.* = new;
            return true;
        };
        if (old.stack.len != new.stack.len or !std.mem.eql(usize, old.marks, new.marks))
            return w.refuse("{s}: the stack is not as deep every way here", .{j.word.name});
        var changed = false;
        const stack = try w.a.dupe(Ty, old.stack);
        for (stack, new.stack) |*t, n| {
            const joined = t.join(n);
            if (!joined.same(t.*)) changed = true;
            t.* = joined;
        }
        const locals = try w.a.dupe(?Ty, old.locals);
        for (locals, new.locals) |*l, n| {
            const had = l.* orelse continue;
            const joined: ?Ty = if (n) |x| had.join(x) else null;
            if (joined == null or !joined.?.same(had)) changed = true;
            l.* = joined;
        }
        at.* = .{ .stack = stack, .locals = locals, .marks = old.marks };
        return changed;
    }

    /// how many values a word takes and leaves, when that does not depend on them
    fn arity(w: *Writer, word: *Word) Failed!struct { in: usize, out: usize } {
        if (word.sig) |s| return .{ .in = s.in.len, .out = s.out.len };
        if (w.fromTable(word)) |text| {
            var it = std.mem.tokenizeScalar(u8, text, ' ');
            var n: [2]usize = .{ 0, 0 };
            var side: usize = 0;
            while (it.next()) |t| {
                if (std.mem.eql(u8, t, "--")) side = 1 else n[side] += 1;
            }
            return .{ .in = n[0], .out = n[1] };
        }
        if (word.impl == .code) switch (try types.infer(w.vm, w.a, word)) {
            .effect => |e| return .{ .in = e.in.len, .out = e.out.len },
            else => {},
        };
        return w.refuse("how much {s} takes is not known", .{word.name});
    }

    /// the effect of a kernel word the checker knows by a table, or one of the few more
    fn fromTable(w: *Writer, word: *const Word) ?[]const u8 {
        if (w.vm.kernel.words.get(word.name) == word) {
            if (more.get(word.name)) |t| return t;
            if (types.sigs.get(word.name)) |t| return t;
        }
        const math = w.vm.vocabs.get("math") orelse return null;
        if (math.words.get(word.name) != word) return null;
        return types.math_sigs.get(word.name) orelse if (word.impl == .prim) "n -- n" else null;
    }
};

const more: std.StaticStringMap([]const u8) = .initComptime(.{
    .{ "<", ". . -- b" },     .{ "and", "b b -- b" },  .{ "or", "b b -- b" }, .{ "not", "b -- b" },
    .{ "get", ". . -- ." },   .{ "add", ". . -- ." },  .{ "remove", ". . -- ." },
    .{ "concat", ". . -- ." }, .{ "field", ". . -- ." }, .{ "skip", ". n -- ." },
    .{ "pop", ". -- . ." },   .{ "assoc", ". . . -- ." }, .{ "curry", ". . -- ." },
});

/// words that look at the whole stack or at how they are run
const refused: std.StaticStringMap(void) = .initComptime(.{
    .{"depth"}, .{".s"}, .{"pick"}, .{"spawn"}, .{"time"}, .{"gear-call"},
});

/// One op: what it does to the types, the Zig for it, and where it goes on.
const Step = struct {
    w: *Writer,
    j: *Job,
    vars: *std.StringArrayHashMapUnmanaged(Ty),
    states: []const ?State,
    /// the states will not change any more, so conversions between them can be written
    final: bool = false,
    /// which ops are gone round, known once the states are
    around: []const bool = &.{},
    pc: usize = 0,
    text: std.ArrayList(u8) = .empty,
    next: std.ArrayList(struct { pc: usize, state: State }) = .empty,
    stack: std.ArrayList(Ty) = .empty,
    marks: std.ArrayList(usize) = .empty,
    locals: []?Ty = &.{},
    /// whether the text goes on into the next op
    falls: bool = true,
    /// the state it goes on with
    after: ?State = null,
    /// an op that took the ones after it says where the text goes on
    skips_to: ?usize = null,

    fn name(s: *Step, prefix: u8, i: usize, t: Ty) Failed![]const u8 {
        const n = try std.fmt.allocPrint(s.w.a, "{c}{d}_{s}", .{ prefix, i, try t.tag(s.w.a) });
        try s.vars.put(s.w.a, n, t);
        return n;
    }

    fn line(s: *Step, comptime f: []const u8, args: anytype) Failed!void {
        try s.text.appendSlice(s.w.a, "            ");
        try s.text.print(s.w.a, f ++ "\n", args);
    }

    fn print(s: *Step, comptime f: []const u8, args: anytype) Failed![]const u8 {
        return std.fmt.allocPrint(s.w.a, f, args);
    }

    /// `expression` of type `from` as one of type `to`
    fn convert(s: *Step, expression: []const u8, from: Ty, to: Ty) Failed![]const u8 {
        if (from.eql(to)) return expression;
        if (to.kind == .any) {
            const k = from.scalar();
            return s.print("try rt.box(h, .{s}, {s}({s}))", .{ @tagName(k), boxer(k), expression });
        }
        if (from.kind == .any) {
            const k = to.scalar();
            return s.print("{s}((try rt.unbox(h, {s}, .{s}))){s}", .{ opener(k), expression, @tagName(k), closer(k) });
        }
        // two ways bring a local of types that never meet
        return s.w.refuse("{s}: a {s} where a {s} is needed", .{ s.j.word.name, @tagName(from.kind), @tagName(to.kind) });
    }

    /// before going to `to` with what is in `now`: put it in the variables `to` reads
    fn edge(s: *Step, now: State, to: usize) Failed!void {
        if (!s.final) return;
        const there = s.states[to] orelse return;
        // the end converts for itself, to what the word leaves
        for (now.stack, there.stack, 0..) |x, y, d| if (!x.eql(y)) {
            const from = try s.name('s', d, x);
            try s.line("{s} = {s};", .{ try s.name('s', d, y), try s.convert(from, x, y) });
        };
        for (there.locals, 0..) |l, i| {
            const y = l orelse continue;
            const x = now.locals[i] orelse continue;
            if (x.eql(y)) continue;
            const from = try s.name('l', i, x);
            try s.line("{s} = {s};", .{ try s.name('l', i, y), try s.convert(from, x, y) });
        }
    }

    const Item = struct { name: []const u8, ty: Ty };

    fn pop(s: *Step) Failed!Item {
        const t = s.stack.pop() orelse return error.Underflow;
        return .{ .name = try s.name('s', s.stack.items.len, t), .ty = t };
    }

    fn peek(s: *Step, down: usize) Failed!Ty {
        if (s.stack.items.len <= down) return error.Underflow;
        return s.stack.items[s.stack.items.len - 1 - down];
    }

    /// pop a value the code must have as a `kind`
    fn want(s: *Step, kind: Kind) Failed![]const u8 {
        const x = try s.pop();
        return s.convert(x.name, x.ty, .of(kind));
    }

    /// push the value of `expression`
    fn push(s: *Step, t: Ty, comptime f: []const u8, args: anytype) Failed!void {
        const n = try s.name('s', s.stack.items.len, t);
        try s.stack.append(s.w.a, t);
        try s.line("{s} = " ++ f ++ ";", .{n} ++ args);
    }

    fn snapshot(s: *Step) Failed!State {
        return .{
            .stack = try s.w.a.dupe(Ty, s.stack.items),
            .locals = try s.w.a.dupe(?Ty, s.locals),
            .marks = try s.w.a.dupe(usize, s.marks.items),
        };
    }

    /// go to `pc`, when the text gets here
    fn jump(s: *Step, pc: usize) Failed!void {
        const now = try s.snapshot();
        try s.next.append(s.w.a, .{ .pc = pc, .state = now });
        try s.edge(now, pc);
        try s.line("continue :sw {d};", .{pc});
    }

    /// `if (condition)` go to `pc`
    fn jumpIf(s: *Step, comptime f: []const u8, args: anytype, pc: usize) Failed!void {
        try s.line("if (" ++ f ++ ") {{", args);
        try s.jump(pc);
        try s.line("}}", .{});
    }

    fn run(s: *Step, pc: usize, before: State) Failed!void {
        const a = s.w.a;
        s.pc = pc;
        try s.stack.appendSlice(a, before.stack);
        try s.marks.appendSlice(a, before.marks);
        s.locals = try a.dupe(?Ty, before.locals);
        switch (s.j.code.ops[pc]) {
            .push => |v| try s.literal(v),
            .local_get => |i| {
                if (i >= s.locals.len) return s.w.refuse("{s}: a local from outside", .{s.j.word.name});
                const t = s.locals[i] orelse return s.w.refuse("{s}: a local that may not be set", .{s.j.word.name});
                const from = try s.name('l', i, t);
                try s.push(t, "{s}", .{from});
            },
            .local_set => |i| {
                if (i >= s.locals.len) return s.w.refuse("{s}: a local from outside", .{s.j.word.name});
                const x = try s.pop();
                s.locals[i] = x.ty;
                try s.line("{s} = {s};", .{ try s.name('l', i, x.ty), x.name });
            },
            .call => |word| {
                if (s.w.vm.kernel.words.get("mark") == word and try s.mapWritten(pc)) return;
                try s.call(pc, word);
            },
            .jump => |n| {
                s.falls = false;
                return s.jump(pc + 1 + n);
            },
            .branch => |x| {
                const flag = try s.want(.boolean);
                try s.jumpIf("!({s})", .{flag}, pc + 1 + x.to);
            },
            .loop_top => {},
            .back => |n| {
                s.falls = false;
                return s.jump(pc + 1 - n);
            },
            .for_start => |x| {
                var step: []const u8 = "1";
                if (x.stepped) step = try s.want(.int);
                const limit = try s.want(.int);
                const from = try s.want(.int);
                for ([_][]const u8{ from, limit, step }, x.slot..) |value, slot| {
                    s.locals[slot] = .int;
                    try s.line("{s} = {s};", .{ try s.name('l', slot, .int), value });
                }
                if (x.stepped) try s.line("if ({s} == 0) return error.Range;", .{try s.name('l', x.slot + 2, .int)});
            },
            .for_next => |x| {
                const i = try s.name('l', x.slot, .int);
                const limit = try s.name('l', x.slot + 1, .int);
                const step = try s.name('l', x.slot + 2, .int);
                try s.jumpIf("if ({s} > 0) {s} >= {s} else {s} <= {s}", .{ step, i, limit, i, limit }, pc + 1 + x.exit);
                try s.push(.int, "{s}", .{i});
            },
            .for_back => |x| {
                const i = try s.name('l', x.slot, .int);
                const limit = try s.name('l', x.slot + 1, .int);
                const step = try s.name('l', x.slot + 2, .int);
                s.falls = false;
                // a step past the largest number ends the loop
                try s.line("{s} = std.math.add(i64, {s}, {s}) catch {s};", .{ i, i, step, limit });
                return s.jump(pc + 1 - x.back);
            },
            // leave with an error; `ok` is dropped
            .@"try" => {
                const x = try s.pop();
                if (x.ty.outcome) {
                    const n = try s.convert(x.name, x.ty, .any);
                    try s.stack.append(a, x.ty);
                    try s.jumpIf("rt.failed(h, {s}) catch |e| if (e == error.Type) false else return e", .{n}, s.j.code.ops.len);
                    _ = s.stack.pop();
                } else {
                    try s.stack.append(a, x.ty);
                    if (x.ty.kind == .any) try s.jumpIf("try rt.failed(h, {s})", .{x.name}, s.j.code.ops.len);
                }
            },
            .match => |m| try s.match(pc, m),
        }
        s.after = try s.snapshot();
        if (s.falls) try s.next.append(a, .{ .pc = pc + 1, .state = s.after.? });
    }

    fn literal(s: *Step, v: Value) Failed!void {
        switch (v) {
            .int => |x| try s.push(.int, "@as(i64, {d})", .{x}),
            .float => |x| try s.push(.float, "@as(f64, @bitCast(@as(u64, {d})))", .{@as(u64, @bitCast(x))}),
            .boolean => |x| try s.push(.flag, "{}", .{x}),
            .str => |x| try s.push(.text, "\"{f}\"", .{std.zig.fmtString(x)}),
            .map => |m| try s.constantMap(m),
            else => try s.constant(v, .{ .kind = .any, .outcome = v == .ok or v == .@"error", .known = v }),
        }
    }

    fn constant(s: *Step, v: Value, t: Ty) Failed!void {
        try s.push(t, "h.consts[{d}]", .{try s.w.index(&s.w.consts, v)});
    }

    /// a map written out, of one type of key and one of value, is used as such
    fn constantMap(s: *Step, m: *const Map) Failed!void {
        const plain: Value = .{ .map = m };
        const entries = try s.w.a.alloc(Map.Entry, m.count);
        m.copyTo(entries);
        var t: Ty = .{ .kind = .map };
        for (entries, 0..) |e, i| {
            const k = kindOf(e.key) orelse return s.constant(plain, .any);
            const x = kindOf(e.value) orelse return s.constant(plain, .any);
            if (i > 0 and (k != t.k or x != t.v)) return s.constant(plain, .any);
            t.k = k;
            t.v = x;
        }
        if (entries.len == 0) return s.constant(plain, .any);
        const n = try s.w.index(&s.w.consts, plain);
        try s.push(t, "rt.map(try rt.unbox(h, h.consts[{d}], .map))", .{n});
    }

    /// `{ "a" 1 }` with nothing but constants: mark, the values, mark>map make one map
    fn mapWritten(s: *Step, pc: usize) Failed!bool {
        const vm = s.w.vm;
        const ops = s.j.code.ops;
        var end = pc + 1;
        while (end < ops.len and ops[end] == .push) end += 1;
        const count = end - pc - 1;
        if (end >= ops.len or ops[end] != .call or vm.kernel.words.get("mark>map") != ops[end].call or count == 0 or count % 2 != 0) return false;
        // nothing jumps into the middle of it
        const made = try s.w.literals.getOrPut(s.w.a, &ops[pc]);
        if (!made.found_existing) {
            const m = try vm.a.create(Map);
            m.* = .{};
            var i = pc + 1;
            while (i < end) : (i += 2) {
                if (kindOf(ops[i].push) == null) {
                    _ = s.w.literals.remove(&ops[pc]);
                    return false;
                }
                m.* = try m.put(vm.a, ops[i].push, ops[i + 1].push);
            }
            made.value_ptr.* = m;
        }
        try s.constantMap(made.value_ptr.*);
        s.after = try s.snapshot();
        try s.next.append(s.w.a, .{ .pc = end + 1, .state = s.after.? });
        s.skips_to = end + 1;
        return true;
    }

    fn match(s: *Step, pc: usize, m: *const vm_mod.Match) Failed!void {
        const x = try s.pop();
        // which union it is says what each arm is handed
        var found: ?*const records.Type = null;
        var it = s.w.vm.structs.valueIterator();
        next: while (it.next()) |t| {
            if (!t.*.is_union) continue;
            for (m.arms) |arm| if (t.*.find(arm.name) == null) continue :next;
            if (found != null) return s.w.refuse("{s}: which union `match` takes is not known", .{s.j.word.name});
            found = t.*;
        }
        const of = found orelse return s.w.refuse("{s}: which union `match` takes is not known", .{s.j.word.name});
        const value = try s.convert(x.name, x.ty, .any);
        const n = try s.w.index(&s.w.matches, m);
        s.falls = false;
        const Way = struct { at: u32, hands: u32 };
        var ways: std.ArrayList(Way) = .empty;
        for (m.arms) |arm| try ways.append(s.w.a, .{ .at = arm.at, .hands = if (of.kinds[of.find(arm.name).?] == .none) 0 else 1 });
        if (m.other) |o| try ways.append(s.w.a, .{ .at = o, .hands = 1 });
        const depth = s.stack.items.len;
        try s.line("{{", .{});
        try s.line("var got: rt.Val = undefined;", .{});
        try s.line("var count: u32 = 0;", .{});
        try s.line("switch (try rt.match(h, {d}, {s}, &got, &count)) {{", .{ n, value });
        for (ways.items) |way| {
            try s.line("{d} => {{", .{way.at});
            try s.line("if (count != {d}) return error.Type;", .{way.hands});
            if (way.hands == 1) try s.push(.any, "got", .{});
            try s.jump(pc + 1 + way.at);
            try s.line("}},", .{});
            s.stack.shrinkRetainingCapacity(depth);
        }
        try s.line("else => return error.Type,", .{});
        try s.line("}}", .{});
        try s.line("}}", .{});
    }

    fn call(s: *Step, pc: usize, word: *Word) Failed!void {
        const w = s.w;
        const vm = w.vm;
        const ops = s.j.code.ops;
        if (vm.kernel.words.get(word.name) == word) {
            if (refused.has(word.name)) return w.refuse("{s} uses {s}, which is not translated", .{ s.j.word.name, word.name });
            if (try s.core(word)) return;
        }
        var code = switch (word.impl) {
            .code => |c| c,
            else => return s.outside(word),
        };
        // a word translated before is written again from what it was
        if (isGear(vm, code)) code = gearAt(vm, code).plain.impl.code;
        if (word != w.root and vm.kernel.words.get(word.name) != word) for (w.deps.items) |d| {
            if (d.word == word) break;
        } else try w.deps.append(w.a, .{ .word = word, .impl = word.impl });
        // how much it takes: what its signature says, or as little as it can do with
        var nin: usize = if (word.sig) |sig| sig.in.len else 0;
        const number = while (true) : (nin += 1) {
            if (nin > s.stack.items.len) return s.outside(word);
            const in = try w.a.dupe(Ty, s.stack.items[s.stack.items.len - nin ..]);
            // a word that cannot be written in Zig is left to the interpreter
            break w.job(word, code, in) catch |e| switch (e) {
                error.Underflow => if (word.sig != null) return s.outside(word) else continue,
                error.Failed => return s.outside(word),
                else => return e,
            };
        };
        const callee = w.jobs.items[number];
        if (callee != s.j) {
            if (callee.calls_out) |out| s.callsOut(out, false);
            if (callee.slow) |out| s.j.slow = out;
        }
        const base = s.stack.items.len - nin;
        // the last thing a word does to itself is a loop, however long it goes on
        const last = pc + 1 == ops.len or (ops[pc + 1] == .jump and pc + 2 + ops[pc + 1].jump == ops.len);
        if (callee == s.j and base == 0 and last and s.marks.items.len == 0) {
            s.falls = false;
            return s.jump(0);
        }
        try s.line("{{", .{});
        var args: std.ArrayList(u8) = .empty;
        for (s.stack.items[base..], callee.in, base..) |t, into, d| {
            try args.print(w.a, ", {s}", .{try s.convert(try s.name('s', d, t), t, into)});
        }
        try s.line("    const r = try f{d}(h, depth + 1{s});", .{ number, args.items });
        try s.line("    _ = &r;", .{});
        s.stack.shrinkRetainingCapacity(base);
        for (callee.out.?, 0..) |t, i| try s.push(t, "r[{d}]", .{i});
        try s.line("}}", .{});
    }

    /// have the interpreter run `word` on what is on the stack
    fn outside(s: *Step, word: *Word) Failed!void {
        const w = s.w;
        const n = try w.arity(word);
        var out: std.ArrayList(Ty) = .empty;
        if (word.sig != null) {
            // a `num` it leaves may be any number
            try out.appendSlice(w.a, try w.declared(word, false, true));
        } else if (w.fromTable(word)) |text| {
            var after = false;
            var it = std.mem.tokenizeScalar(u8, text, ' ');
            while (it.next()) |t| {
                if (std.mem.eql(u8, t, "--")) {
                    after = true;
                } else if (after) try out.append(w.a, switch (t[0]) {
                    'b' => .flag,
                    's' => .text,
                    'o' => .{ .kind = .any, .outcome = true },
                    else => .any,
                });
            }
        } else try out.appendNTimes(w.a, .any, n.out);
        try s.invoke(word, n.in, out.items, false);
    }

    fn invoke(s: *Step, word: *Word, nin: usize, out: []const Ty, marked: bool) Failed!void {
        if (nin > s.stack.items.len) return error.Underflow;
        const base = s.stack.items.len - nin;
        // a quotation handed over is run op by op, which the compiler does not do
        var quoted = false;
        for (s.stack.items[base..]) |t| {
            if (t.known) |v| if (v == .quot) {
                quoted = true;
            };
        }
        s.callsOut(word.name, quoted);
        var args: std.ArrayList(u8) = .empty;
        for (s.stack.items[base..], base..) |t, d| try args.print(s.w.a, "{s}, ", .{try s.convert(try s.name('s', d, t), t, .any)});
        try s.line("{{", .{});
        try s.line("    const a = [_]rt.Val{{ {s}}};", .{args.items});
        try s.line("    var r: [{d}]rt.Val = undefined;", .{out.len});
        try s.line("    _ = &r;", .{});
        try s.line("    try rt.call(h, {d}, depth, &a, &r, {});", .{ try s.w.index(&s.w.calls, word), marked });
        s.stack.shrinkRetainingCapacity(base);
        for (out, 0..) |t, i| {
            const r = try s.print("r[{d}]", .{i});
            try s.push(t, "{s}", .{try s.convert(r, .any, t)});
        }
        try s.line("}}", .{});
    }

    /// the code calls `name` of the interpreter's; `costly` wherever it is called
    fn callsOut(s: *Step, called: []const u8, costly: bool) void {
        s.j.calls_out = called;
        const gone_round = s.pc < s.around.len and s.around[s.pc];
        if (costly or gone_round) s.j.slow = called;
    }

    /// how much the quotation `below` the top takes and leaves
    fn quotation(s: *Step, t: Ty) Failed!struct { in: usize, out: usize } {
        const q = if (t.known) |v| (if (v == .quot) v.quot else null) else null;
        const closure = q orelse return s.w.refuse("{s}: a quotation that is not written there", .{s.j.word.name});
        var word: Word = .{ .name = "quotation", .impl = .{ .code = closure.code } };
        const n = switch (try types.infer(s.w.vm, s.w.a, &word)) {
            .effect => |e| e,
            else => return s.w.refuse("{s}: what a quotation takes is not known", .{s.j.word.name}),
        };
        const curried = closure.curried.len + t.curried;
        if (curried > n.in.len) return s.w.refuse("{s}: what a quotation takes is not known", .{s.j.word.name});
        return .{ .in = n.in.len - curried, .out = n.out.len };
    }

    /// a word of the kernel written out here; false for one to be called
    fn core(s: *Step, word: *Word) Failed!bool {
        const a = s.w.a;
        const w = word.name;
        const eq = struct {
            fn f(x: []const u8, y: []const u8) bool {
                return std.mem.eql(u8, x, y);
            }
        }.f;
        if (eq(w, "dup")) {
            const x = try s.pop();
            try s.stack.append(a, x.ty);
            try s.push(x.ty, "{s}", .{x.name});
        } else if (eq(w, "drop")) {
            _ = try s.pop();
        } else if (eq(w, "over")) {
            const t = try s.peek(1);
            try s.push(t, "{s}", .{try s.name('s', s.stack.items.len - 2, t)});
        } else if (eq(w, "swap")) {
            const y = try s.pop();
            const x = try s.pop();
            try s.line("{{", .{});
            try s.line("    const x = {s};", .{x.name});
            try s.line("    const y = {s};", .{y.name});
            try s.push(y.ty, "y", .{});
            try s.push(x.ty, "x", .{});
            try s.line("}}", .{});
        } else if (eq(w, "+") or eq(w, "-") or eq(w, "*") or eq(w, "/") or eq(w, "<") or eq(w, "=")) {
            return s.binary(w);
        } else if (eq(w, "mod")) {
            if ((try s.peek(0)).kind != .int or (try s.peek(1)).kind != .int) return false;
            const y = try s.pop();
            const x = try s.pop();
            try s.push(.int, "try rt.mod({s}, {s})", .{ x.name, y.name });
        } else if (eq(w, "not")) {
            const x = try s.want(.boolean);
            try s.push(.flag, "!({s})", .{x});
        } else if (eq(w, "and") or eq(w, "or")) {
            const y = try s.want(.boolean);
            const x = try s.want(.boolean);
            try s.push(.flag, "({s}) {s} ({s})", .{ x, w, y });
        } else if (eq(w, "mark")) {
            try s.marks.append(a, s.stack.items.len);
        } else if (std.mem.startsWith(u8, w, "mark>")) {
            const mark = s.marks.pop() orelse return s.w.refuse("{s}: a mark from outside", .{s.j.word.name});
            const n = s.stack.items.len - mark;
            if (eq(w, "mark>one")) {
                if (n != 1) return s.w.refuse("{s}: a named field takes one value", .{s.j.word.name});
            } else try s.invoke(word, n, &.{.any}, true);
        } else if (eq(w, "curry")) {
            const t = try s.peek(0);
            try s.invoke(word, 2, &.{.any}, false);
            const made = &s.stack.items[s.stack.items.len - 1];
            made.known = t.known;
            made.curried = t.curried + 1;
        } else if (eq(w, "call")) {
            const t = try s.peek(0);
            const n = try s.quotation(t);
            const out = try a.alloc(Ty, n.out);
            @memset(out, .any);
            try s.invoke(word, n.in + 1, out, false);
        } else if (eq(w, "catch")) {
            const n = try s.quotation(try s.peek(0));
            const x = try s.peek(1);
            // `ok` is dropped and an error handed over: only if both ways end alike
            const left: usize = if (x.outcome) 0 else 1;
            if (n.in != 1 or n.out != left) return s.w.refuse("{s}: what `catch` leaves depends on what it gets", .{s.j.word.name});
            const out = [_]Ty{.any};
            try s.invoke(word, 2, out[0..left], false);
        } else if (eq(w, "variant")) {
            const t = try s.peek(0);
            const of = if (t.known) |v| (if (v == .record) v.record else null) else null;
            const record = of orelse return s.w.refuse("{s}: which variant is not known", .{s.j.word.name});
            const nin: usize = if (record.type.kinds[record.tag] == .none) 1 else 2;
            try s.invoke(word, nin, &.{.any}, false);
        } else if (eq(w, "fail")) {
            try s.invoke(word, 1, &.{}, false);
            try s.line("return error.Type;", .{});
            s.falls = false;
        } else if (eq(w, "length")) {
            const t = try s.peek(0);
            if (t.kind != .str and t.kind != .map) return false;
            const x = try s.pop();
            if (t.kind == .str) try s.push(.int, "@as(i64, @intCast({s}.len))", .{x.name}) else try s.push(.int, "h.map_len({s})", .{x.name});
        } else if (eq(w, "concat")) {
            if ((try s.peek(0)).kind != .str or (try s.peek(1)).kind != .str) return false;
            const y = try s.pop();
            const x = try s.pop();
            try s.push(.text, "try rt.concat(h, {s}, {s})", .{ x.name, y.name });
        } else if (eq(w, "upper")) {
            if ((try s.peek(0)).kind != .str) return false;
            const x = try s.pop();
            try s.push(.text, "try rt.upper(h, {s})", .{x.name});
        } else if (eq(w, ">str")) {
            if ((try s.peek(0)).kind != .int) return false;
            const x = try s.pop();
            try s.push(.text, "try rt.toStr(h, {s})", .{x.name});
        } else if (eq(w, "get") or eq(w, "has?")) {
            const m = try s.peek(1);
            if (m.kind != .map or (try s.peek(0)).kind != Ty.of(m.k).kind) return false;
            const key = try s.pop();
            const map = try s.pop();
            if (eq(w, "has?")) {
                try s.push(.flag, "rt.has(h, {s}, {s}({s}), .{s})", .{ map.name, boxer(m.k), key.name, @tagName(m.k) });
            } else try s.push(.of(m.v), "{s}((try rt.get(h, {s}, {s}({s}), .{s}, .{s}))){s}", .{
                opener(m.v), map.name, boxer(m.k), key.name, @tagName(m.k), @tagName(m.v), closer(m.v),
            });
        } else if (eq(w, "at-or")) {
            const m = try s.peek(2);
            if (m.kind != .map or (try s.peek(1)).kind != Ty.of(m.k).kind or (try s.peek(0)).kind != Ty.of(m.v).kind) return false;
            const other = try s.pop();
            const key = try s.pop();
            const map = try s.pop();
            try s.push(.of(m.v), "{s}((try rt.atOr(h, {s}, {s}({s}), .{s}, .{s}, {s}({s})))){s}", .{
                opener(m.v),   map.name,     boxer(m.k), key.name,   @tagName(m.k),
                @tagName(m.v), boxer(m.v),   other.name, closer(m.v),
            });
        } else if (eq(w, "assoc")) {
            const m = try s.peek(2);
            if (m.kind != .map or (try s.peek(1)).kind != Ty.of(m.k).kind or (try s.peek(0)).kind != Ty.of(m.v).kind) return false;
            const x = try s.pop();
            const key = try s.pop();
            const map = try s.pop();
            try s.push(.{ .kind = .map, .k = m.k, .v = m.v }, "try rt.put(h, {s}, {s}({s}), .{s}, {s}({s}), .{s})", .{
                map.name, boxer(m.k), key.name, @tagName(m.k), boxer(m.v), x.name, @tagName(m.v),
            });
        } else return false;
        return true;
    }

    /// arithmetic and comparison on what is known to be numbers, or strings for `=`
    fn binary(s: *Step, w: []const u8) Failed!bool {
        const y = try s.peek(0);
        const x = try s.peek(1);
        const compares = w[0] == '<' or w[0] == '=';
        const numbers = (x.kind == .int or x.kind == .float) and (y.kind == .int or y.kind == .float);
        const alike = w[0] == '=' and x.kind == y.kind and (x.kind == .str or x.kind == .boolean);
        if (!numbers and !alike) return false;
        const b = try s.pop();
        const a = try s.pop();
        if (alike) {
            if (x.kind == .str) try s.push(.flag, "std.mem.eql(u8, {s}, {s})", .{ a.name, b.name }) else try s.push(.flag, "{s} == {s}", .{ a.name, b.name });
            return true;
        }
        const ints = x.kind == .int and y.kind == .int;
        const l = if (ints or x.kind == .float) a.name else try s.print("rt.float({s})", .{a.name});
        const r = if (ints or y.kind == .float) b.name else try s.print("rt.float({s})", .{b.name});
        if (compares) {
            try s.push(.flag, "{s} {s} {s}", .{ l, if (w[0] == '=') "==" else "<", r });
        } else if (ints) {
            const op: []const u8 = switch (w[0]) {
                '+' => "add",
                '-' => "sub",
                '*' => "mul",
                else => "div",
            };
            try s.push(.int, "try rt.{s}({s}, {s})", .{ op, l, r });
        } else if (w[0] == '/') {
            try s.push(.float, "try rt.fdiv({s}, {s})", .{ l, r });
        } else try s.push(.float, "{s} {s} {s}", .{ l, w, r });
        return true;
    }
};

fn boxer(k: Kind) []const u8 {
    return switch (k) {
        .int => "rt.int",
        .float => "rt.dec",
        .boolean => "rt.flag",
        .str => "rt.str",
        .map => "rt.ref",
    };
}
fn opener(k: Kind) []const u8 {
    return switch (k) {
        .str => "rt.text",
        .map => "rt.map",
        else => "",
    };
}
fn closer(k: Kind) []const u8 {
    return switch (k) {
        .int => ".int",
        .float => ".float",
        .boolean => ".int != 0",
        else => "",
    };
}

fn kindOf(v: Value) ?Kind {
    return switch (v) {
        .int => .int,
        .float => .float,
        .boolean => .boolean,
        .str => .str,
        else => null,
    };
}

// ------------------------------------------------------------- the host --

/// what one run of translated code is given: where it runs, and what stopped it
const Ctx = struct {
    vm: *Vm,
    gear: *const Gear,
    failed: ?Error = null,

    fn of(p: *anyopaque) *Ctx {
        return @ptrCast(@alignCast(p));
    }
    fn stop(c: *Ctx, e: Error) u32 {
        c.failed = e;
        return 1;
    }
};

fn valOf(v: Value) rt.Val {
    var out: rt.Val = .{ .w = @splat(0) };
    @memcpy(std.mem.asBytes(&out)[0..@sizeOf(Value)], std.mem.asBytes(&v));
    return out;
}
fn valueOf(x: *const rt.Val) Value {
    return std.mem.bytesToValue(Value, std.mem.asBytes(x)[0..@sizeOf(Value)]);
}

fn toValue(x: Slot, k: Kind) Value {
    return switch (k) {
        .int => .{ .int = x.int },
        .float => .{ .float = x.float },
        .boolean => .{ .boolean = x.int != 0 },
        .str => .{ .str = if (x.ptr) |p| p[0..x.len] else "" },
        .map => .{ .map = @ptrCast(@alignCast(x.ptr.?)) },
    };
}

fn toSlot(v: Value, k: Kind) ?Slot {
    return switch (k) {
        .int => if (v == .int) .{ .int = v.int } else null,
        .float => if (v == .float) .{ .float = v.float } else null,
        .boolean => if (v == .boolean) .{ .int = @intFromBool(v.boolean) } else null,
        .str => if (v == .str) .{ .ptr = @constCast(v.str.ptr), .len = v.str.len } else null,
        .map => if (v == .map) .{ .ptr = @ptrCast(@constCast(v.map)) } else null,
    };
}

fn mapOf(p: *const anyopaque) *const Map {
    return @ptrCast(@alignCast(p));
}
/// Before making something: the translated code's values are on the machine stack and in
/// registers, where the collector looks, so it may run here.
fn making(ctx: *anyopaque) *Vm {
    const vm = Ctx.of(ctx).vm;
    vm.maybeCollect() catch {};
    return vm;
}
fn hBox(_: *anyopaque, k: Kind, x: *const Slot, out: *rt.Val) callconv(.c) u32 {
    out.* = valOf(toValue(x.*, k));
    return 0;
}
fn hUnbox(ctx: *anyopaque, x: *const rt.Val, k: Kind, out: *Slot) callconv(.c) u32 {
    out.* = toSlot(valueOf(x), k) orelse return Ctx.of(ctx).stop(error.TypeMismatch);
    return 0;
}
fn hCall(ctx: *anyopaque, n: u32, depth: u32, args: [*]const rt.Val, nin: u32, out: [*]rt.Val, nout: u32, marked: bool) callconv(.c) u32 {
    const c = Ctx.of(ctx);
    const vm = c.vm;
    const word = c.gear.calls[n];
    const base = vm.stack.items.len;
    const was = vm.gear_depth;
    vm.gear_depth = depth + 1;
    defer vm.gear_depth = was;
    run: {
        if (marked) {
            if (vm.marks.items.len == vm.marks.capacity) return c.stop(error.StackOverflow);
            vm.marks.appendAssumeCapacity(base);
        }
        for (args[0..nin]) |*x| vm.push(valueOf(x)) catch |e| return c.stop(e);
        vm.call(word) catch |e| return c.stop(e);
        if (vm.stack.items.len != base + nout) break :run;
        for (vm.stack.items[base..], out[0..nout]) |v, *x| x.* = valOf(v);
        vm.stack.shrinkRetainingCapacity(base);
        return 0;
    }
    vm.err_token = std.fmt.allocPrint(vm.a, "{s} did not leave what was expected", .{word.name}) catch "";
    return c.stop(error.Failed);
}
fn hOutcome(x: *const rt.Val) callconv(.c) u32 {
    return switch (valueOf(x)) {
        .@"error" => 1,
        .ok => 2,
        else => 0,
    };
}
fn hMatch(ctx: *anyopaque, n: u32, x: *const rt.Val, out: *rt.Val, count: *u32) callconv(.c) u32 {
    const c = Ctx.of(ctx);
    const vm = c.vm;
    const base = vm.stack.items.len;
    const none = std.math.maxInt(u32);
    vm.push(valueOf(x)) catch |e| {
        c.failed = e;
        return none;
    };
    const at = vm.pickArm(c.gear.matches[n]) catch |e| {
        c.failed = e;
        return none;
    };
    count.* = @intCast(vm.stack.items.len - base);
    if (count.* == 1) out.* = valOf(vm.stack.items[base]);
    vm.stack.shrinkRetainingCapacity(base);
    return at;
}
fn hConcat(ctx: *anyopaque, x: *const Slot, y: *const Slot, out: *Slot) callconv(.c) u32 {
    const r = std.mem.concat(making(ctx).a, u8, &.{ rt.text(x.*), rt.text(y.*) }) catch return Ctx.of(ctx).stop(error.OutOfMemory);
    out.* = rt.str(r);
    return 0;
}
fn hUpper(ctx: *anyopaque, x: *const Slot, out: *Slot) callconv(.c) u32 {
    const r = std.ascii.allocUpperString(making(ctx).a, rt.text(x.*)) catch return Ctx.of(ctx).stop(error.OutOfMemory);
    out.* = rt.str(r);
    return 0;
}
fn hToStr(ctx: *anyopaque, x: i64, out: *Slot) callconv(.c) u32 {
    const r = std.fmt.allocPrint(making(ctx).a, "{d}", .{x}) catch return Ctx.of(ctx).stop(error.OutOfMemory);
    out.* = rt.str(r);
    return 0;
}
fn hGet(ctx: *anyopaque, m: *const anyopaque, key: *const Slot, k: Kind, v: Kind, out: *Slot) callconv(.c) u32 {
    const x = mapOf(m).get(toValue(key.*, k)) orelse {
        Ctx.of(ctx).failed = error.OutOfRange;
        return 2;
    };
    out.* = toSlot(x, v) orelse return Ctx.of(ctx).stop(error.TypeMismatch);
    return 0;
}
fn hHas(_: *anyopaque, m: *const anyopaque, key: *const Slot, k: Kind) callconv(.c) u32 {
    return @intFromBool(mapOf(m).get(toValue(key.*, k)) != null);
}
fn hPut(ctx: *anyopaque, m: *const anyopaque, key: *const Slot, k: Kind, x: *const Slot, v: Kind, out: *Slot) callconv(.c) u32 {
    const a = making(ctx).a;
    const made = a.create(Map) catch return Ctx.of(ctx).stop(error.OutOfMemory);
    made.* = mapOf(m).put(a, toValue(key.*, k), toValue(x.*, v)) catch return Ctx.of(ctx).stop(error.OutOfMemory);
    out.* = .{ .ptr = @ptrCast(made) };
    return 0;
}
fn hLen(m: *const anyopaque) callconv(.c) i64 {
    return @intCast(mapOf(m).count);
}

/// what a value the word takes must be for the code to take it. A map never changes, so
/// one gone through once is not gone through again.
fn fits(vm: *Vm, v: Value, t: Ty, seen: *?*const Map) Error!bool {
    if (t.kind == .any) return true;
    if (toSlot(v, t.scalar()) == null) return false;
    if (t.kind != .map or seen.* == v.map) return true;
    const entries = try vm.a.alloc(Map.Entry, v.map.count);
    v.map.copyTo(entries);
    for (entries) |e| {
        if (kindOf(e.key) != t.k or kindOf(e.value) != t.v) return false;
    }
    seen.* = v.map;
    return true;
}

/// ( args... n -- results... )  what a translated word runs
fn gearCall(vm: *Vm) Error!void {
    const n = try vm.popInt();
    if (n < 0 or n >= vm.gears.items.len) return error.OutOfRange;
    const g: *const Gear = @ptrCast(@alignCast(vm.gears.items[@intCast(n)]));
    // not built yet, or watched, or deep already: run the word as it was
    const entry = g.entry.load(.acquire) orelse (if (g.later) |l| l.load(.acquire) else null) orelse return vm.callWord(g.plain);
    if (vm.gear_depth >= max_depth or vm.running != null or vm.watch != null or vm_mod.coverage.enabled) return vm.callWord(g.plain);
    // a word written into the code and since redefined: the code is out of date
    for (g.deps) |d| if (!std.meta.eql(d.word.impl, d.impl)) return vm.callWord(g.plain);
    if (vm.stack.items.len < g.in.len) return error.StackUnderflow;
    const base = vm.stack.items.len - g.in.len;
    var args: [abi.max_params]rt.Val = undefined;
    for (args[0..g.in.len], g.in, vm.stack.items[base..], 0..) |*x, t, v, i| {
        if (!try fits(vm, v, t, &@constCast(g).seen[i])) return vm.callWord(g.plain);
        // the code takes a typed value apart itself
        x.* = valOf(v);
    }
    var out: [abi.max_results]rt.Val = undefined;
    var ctx: Ctx = .{ .vm = vm, .gear = g };
    const host: rt.Host = .{
        .ctx = &ctx,
        .consts = g.consts.ptr,
        .box = hBox,
        .unbox = hUnbox,
        .call = hCall,
        .outcome = hOutcome,
        .match = hMatch,
        .concat = hConcat,
        .upper = hUpper,
        .to_str = hToStr,
        .map_get = hGet,
        .map_has = hHas,
        .map_put = hPut,
        .map_len = hLen,
    };
    // as the word would have, a failure leaves the values it took gone
    errdefer vm.stack.shrinkRetainingCapacity(@min(base, vm.stack.items.len));
    switch (entry(&host, &args, &out, vm.gear_depth)) {
        0 => {},
        2 => return error.OutOfRange,
        3 => return error.DivideByZero,
        4 => return error.TypeMismatch,
        else => return ctx.failed orelse error.Failed,
    }
    vm.stack.shrinkRetainingCapacity(base);
    for (out[0..g.out.len]) |*x| try vm.push(valueOf(x));
}

// ---------------------------------------------------------------- building --

/// The library for `source`: its path, and how to make it if it is not there.
const Build = struct {
    lib: [:0]const u8,
    folder: []const u8,
    source: []const u8,
    argv: []const []const u8,
    part: [:0]const u8,

    fn done(b: *const Build, io: Io) bool {
        Io.Dir.cwd().access(io, b.lib, .{}) catch return false;
        return true;
    }

    /// Run zig. Uses no more of the VM than `io`, so it may be on a thread of its own.
    fn run(b: *const Build, a: std.mem.Allocator, io: Io) !void {
        const dir = Io.Dir.cwd();
        try dir.createDirPath(io, b.folder);
        for ([_][2][]const u8{ .{ "gear.zig", b.source }, .{ "rt.zig", rt_src }, .{ "abi.zig", abi_src } }) |f| {
            try dir.writeFile(io, .{ .sub_path = try std.fs.path.join(a, &.{ b.folder, f[0] }), .data = f[1] });
        }
        const r = try std.process.run(a, io, .{ .argv = b.argv });
        if (r.term != .exited or r.term.exited != 0) {
            std.debug.print("{s}", .{r.stderr});
            return error.ZigFailed;
        }
        if (std.c.rename(b.part.ptr, b.lib.ptr) != 0) return error.CannotWrite;
    }

    fn load(b: *const Build) ?Entry_ {
        const handle = std.c.dlopen(b.lib.ptr, .{ .NOW = true }) orelse return null;
        return @ptrCast(@alignCast(std.c.dlsym(handle, "gear_entry") orelse return null));
    }

    fn of(w: *Writer, a: std.mem.Allocator, source: []const u8) Error!Build {
        const zig: []const u8 = if (std.c.getenv("PASTICHE_ZIG")) |z| std.mem.span(z) else "zig";
        var h = std.crypto.hash.sha2.Sha256.init(.{});
        for ([_][]const u8{ zig, source, rt_src, abi_src }) |part| h.update(part);
        const hex = std.fmt.bytesToHex(h.finalResult()[0..16].*, .lower);
        const folder = try std.fs.path.join(a, &.{ try native.cacheFolder(w.vm), &hex });
        const lib = try std.fs.path.joinZ(a, &.{ folder, "gear.so" });
        const part = try std.fmt.allocPrintSentinel(a, "{s}.{d}", .{ lib, std.c.getpid() }, 0);
        const argv = try a.dupe([]const u8, &.{
            try a.dupe(u8, zig),
            "build-lib",
            "-dynamic",
            "-OReleaseSafe",
            "-fstrip",
            "-lc",
            "--dep",
            "rt",
            try std.mem.concat(a, u8, &.{ "-Mroot=", folder, "/gear.zig" }),
            "--dep",
            "abi",
            try std.mem.concat(a, u8, &.{ "-Mrt=", folder, "/rt.zig" }),
            try std.mem.concat(a, u8, &.{ "-Mabi=", folder, "/abi.zig" }),
            "--name",
            "gear",
            try std.mem.concat(a, u8, &.{ "-femit-bin=", part }),
        });
        return .{ .lib = lib, .folder = folder, .source = try a.dupe(u8, source), .argv = argv, .part = part };
    }
};

/// builds still going on, for `zig-wait`
var pending: std.atomic.Value(u32) = .init(0);

/// What a build in the background holds: nothing of the VM's, which may be gone first.
const Later = struct {
    arena: std.heap.ArenaAllocator,
    build: Build,
    io: Io,
    /// where the code goes when it is there
    entry: *std.atomic.Value(?Entry_),

    fn run(l: *Later) void {
        defer {
            var arena = l.arena;
            arena.deinit();
            _ = pending.fetchSub(1, .release);
        }
        l.build.run(l.arena.allocator(), l.io) catch |e| {
            std.debug.print("zig-later: {s}; the word stays as it is\n", .{@errorName(e)});
            return;
        };
        if (l.build.load()) |f| l.entry.store(f, .release);
    }
};

fn isGear(vm: *const Vm, code: *const Code) bool {
    return code.ops.len == 2 and code.ops[1] == .call and code.ops[1].call == vm.kernel.words.get("gear-call").?;
}

fn gearAt(vm: *const Vm, code: *const Code) *const Gear {
    return @ptrCast(@alignCast(vm.gears.items[@intCast(code.ops[0].push.int)]));
}

/// the whole source: the functions, and the one the host calls
fn whole(w: *Writer, root: usize) Error![]const u8 {
    const j = w.jobs.items[root];
    var src: std.ArrayList(u8) = .empty;
    try src.appendSlice(w.a, "const std = @import(\"std\");\nconst rt = @import(\"rt\");\npub const panic = rt.panic;\n");
    for (w.jobs.items) |x| try src.appendSlice(w.a, x.text);
    try src.appendSlice(w.a, "\nfn run(h: *const rt.Host, args: [*]const rt.Val, out: [*]rt.Val, depth: u32) rt.Fail!void {\n    _ = &h;\n    _ = &args;\n    _ = &out;\n    _ = &std;\n");
    try src.print(w.a, "    const r = try f{d}(h, depth", .{root});
    for (j.in, 0..) |t, i| {
        if (t.kind == .any) {
            try src.print(w.a, ", args[{d}]", .{i});
        } else {
            const k = t.scalar();
            try src.print(w.a, ", {s}((try rt.unbox(h, args[{d}], .{s}))){s}", .{ opener(k), i, @tagName(k), closer(k) });
        }
    }
    try src.appendSlice(w.a, ");\n    _ = &r;\n");
    for (j.out.?, 0..) |t, i| {
        if (t.kind == .any) {
            try src.print(w.a, "    out[{d}] = r[{d}];\n", .{ i, i });
        } else {
            const k = t.scalar();
            try src.print(w.a, "    out[{d}] = try rt.box(h, .{s}, {s}(r[{d}]));\n", .{ i, @tagName(k), boxer(k), i });
        }
    }
    try src.appendSlice(w.a, "}\n\nexport fn gear_entry(h: *const rt.Host, args: [*]const rt.Val, out: [*]rt.Val, depth: u32) callconv(.c) u32 {\n    run(h, args, out, depth) catch |e| return rt.code(e);\n    return 0;\n}\n");
    return src.items;
}

fn translate(vm: *Vm, later: bool, anyway: bool) Error!void {
    const name = try vm.nextWordToken();
    const word = vm.lookup(name) orelse {
        vm.err_token = name;
        return error.UnknownWord;
    };
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    var w: Writer = .{ .vm = vm, .a = arena.allocator(), .root = word };
    const code = switch (word.impl) {
        .code => |c| c,
        else => return w.refuse("{s} is not a word defined with `:`", .{name}),
    };
    if (vm.kernel.words.get(word.name) == word) return w.refuse("{s} is the library's", .{name});
    if (isGear(vm, code)) return;
    const in = try w.declared(word, true, false);
    if (in.len > abi.max_params) return w.refuse("{s} takes too much", .{name});
    const root = w.job(word, code, in) catch |e| switch (e) {
        error.Underflow => return w.refuse("{s} takes more than it says", .{name}),
        error.Loosen => return w.refuse("{s} does not leave what it says", .{name}),
        else => |x| return x,
    };
    if (w.jobs.items[root].slow) |calls| if (!anyway) {
        const why = try std.fmt.allocPrint(vm.a, "to-zig: `{s}` stays with the compiler, as Zig would be slower: it would call the interpreter's `{s}` (`to-zig!:` translates it anyway)", .{ name, calls });
        try vm.warn(if (vm.lex) |lx| lx.tok_start else 0, why);
        return;
    };
    const out = w.jobs.items[root].out.?;
    if (out.len > abi.max_results) return w.refuse("{s} leaves too much", .{name});

    const io = vm.io orelse return w.refuse("no files here", .{});
    var held: std.heap.ArenaAllocator = .init(gpa);
    errdefer held.deinit();
    const source = try whole(&w, root);
    const b = try Build.of(&w, held.allocator(), source);

    const plain = try vm.a.create(Word);
    plain.* = word.*;
    const consts = try vm.a.alloc(rt.Val, w.consts.items.len);
    for (consts, w.consts.items) |*x, v| x.* = valOf(v);
    const g = try vm.a.create(Gear);
    g.* = .{
        .in = try vm.a.dupe(Ty, in),
        .out = try vm.a.dupe(Ty, out),
        .plain = plain,
        .deps = try vm.a.dupe(Dep, w.deps.items),
        .consts = consts,
        .calls = try vm.a.dupe(*Word, w.calls.items),
        .matches = try vm.a.dupe(*const vm_mod.Match, w.matches.items),
        .source = try vm.a.dupe(u8, source),
    };
    // what only the types of a value said is not kept
    for (@constCast(g.in)) |*t| t.known = null;
    for (@constCast(g.out)) |*t| t.known = null;

    // built in the background, the word runs as it was until the code is there
    var thread = false;
    if (!b.done(io)) {
        if (later) {
            // never freed: the thread may outlive the VM
            const cell = try gpa.create(std.atomic.Value(?Entry_));
            cell.* = .init(null);
            const l = try held.allocator().create(Later);
            _ = pending.fetchAdd(1, .acquire);
            l.* = .{ .arena = held, .build = b, .io = io, .entry = cell };
            const t = std.Thread.spawn(.{}, Later.run, .{l}) catch {
                _ = pending.fetchSub(1, .release);
                return w.refuse("cannot start a thread", .{});
            };
            t.detach();
            g.later = cell;
            thread = true;
        } else b.run(held.allocator(), io) catch |e| return w.refuse("zig could not build the translation in {s}: {s} (set PASTICHE_ZIG)", .{ b.folder, @errorName(e) });
    }
    if (!thread) {
        g.entry.store(b.load() orelse return w.refuse("cannot open {s}", .{b.lib}), .release);
        held.deinit();
    }

    const index = vm.gears.items.len;
    try vm.gears.append(vm.a, g);
    const ops = try vm.a.dupe(vm_mod.Op, &.{ .{ .push = .{ .int = @intCast(index) } }, .{ .call = vm.kernel.words.get("gear-call").? } });
    const made = try vm.a.create(Code);
    made.* = .{ .ops = ops, .nslots = 0, .name = word.name };
    word.impl = .{ .code = made };
}

/// `to-zig: name`
fn toZig(vm: *Vm) Error!void {
    try translate(vm, false, false);
}

/// `to-zig!: name` translates even what will be slower
fn toZigAnyway(vm: *Vm) Error!void {
    try translate(vm, false, true);
}

/// `zig-later: name`
fn zigLater(vm: *Vm) Error!void {
    try translate(vm, true, false);
}

/// ( -- )  wait for what `zig-later:` is building
fn zigWait(vm: *Vm) Error!void {
    const io = vm.io orelse return;
    while (pending.load(.acquire) > 0) io.sleep(.fromMilliseconds(5), .awake) catch return;
}

/// `see-zig: name` prints what `to-zig:` wrote
fn seeZig(vm: *Vm) Error!void {
    const name = try vm.nextWordToken();
    if (vm.lookup(name)) |word| if (word.impl == .code and isGear(vm, word.impl.code)) {
        try vm.out.writeAll(gearAt(vm, word.impl.code).source);
        return;
    };
    vm.err_token = try std.fmt.allocPrint(vm.a, "{s} has not been translated", .{name});
    return error.Failed;
}

pub const Entry = struct { []const u8, *const fn (*Vm) Error!void };
pub const words = [_]Entry{ .{ "gear-call", gearCall }, .{ "zig-wait", zigWait } };
pub const immediates = [_]Entry{ .{ "to-zig:", toZig }, .{ "to-zig!:", toZigAnyway }, .{ "zig-later:", zigLater }, .{ "see-zig:", seeZig } };
